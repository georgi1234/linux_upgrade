#!/usr/bin/env bash
#
# rhel7to8.sh - in-place upgrade of RHEL 7.9 to RHEL 8 using Red Hat Leapp
#
# Workflow (run in this order, as root, preferably from a console / iLO / hypervisor):
#   1. rhel7to8.sh check        read-only sanity checks
#   2. rhel7to8.sh prepare      update to latest 7.9, enable repos, install leapp
#   3. rhel7to8.sh preupgrade   run "leapp preupgrade", report inhibitors
#   4. rhel7to8.sh upgrade      run "leapp upgrade" + reboot (point of no return)
#   5. rhel7to8.sh post         verification, run on RHEL 8 after the upgrade
#
# Notes:
#   * Supported by Red Hat only for RHEL (not CentOS/Rocky/Alma - use ELevate there).
#   * ALWAYS take a full backup / VM snapshot before step 4. There is no rollback.
#   * Compatible with bash 4.2 (RHEL 7 default).

set -Eeuo pipefail
export LC_ALL=C

readonly SCRIPT_NAME="${0##*/}"
readonly LOG_FILE="/var/log/rhel7to8-upgrade.log"
readonly LOCK_FILE="/var/run/rhel7to8.lock"
readonly STATE_POINTER="/root/.rhel7to8-state-dir"
readonly LEAPP_REPORT="/var/log/leapp/leapp-report.txt"
readonly DEFAULT_TARGET="8.10"
readonly MIN_FREE_VAR_MB=5120
readonly MIN_FREE_BOOT_MB=100

TARGET="$DEFAULT_TARGET"
ASSUME_YES=0
AUTO_REBOOT=0
FIX_KNOWN=0

# --------------------------------------------------------------------------
# Logging helpers
# --------------------------------------------------------------------------
log() {
    local level=$1
    shift
    local line
    line=$(printf '%s [%-5s] %s' "$(date '+%F %T')" "$level" "$*")
    printf '%s\n' "$line" >&2
    printf '%s\n' "$line" >> "$LOG_FILE" 2>/dev/null || true
}

info() { log INFO "$@"; }
warn() { log WARN "$@"; }
die()  { log ERROR "$@"; exit 1; }

trap 'rc=$?; log ERROR "Command failed at line ${LINENO} (exit code ${rc})"' ERR

usage() {
    cat <<EOF
Usage: ${SCRIPT_NAME} <command> [options]

Commands:
  check       Read-only sanity checks (OS, arch, subscription, disk space)
  prepare     Update to latest RHEL 7.9, enable repos, install Leapp
  preupgrade  Run "leapp preupgrade" and summarise inhibitors (no system changes)
  upgrade     Run "leapp upgrade" (point of no return) and reboot into RHEL 8
  post        Post-upgrade verification (run on RHEL 8 after the upgrade)

Options:
  -t, --target VER   Target RHEL 8 minor version (default: ${DEFAULT_TARGET})
  -y, --yes          Do not ask for confirmation
  -r, --reboot       Reboot automatically when required
      --fix-known    Auto-remediate well-known Leapp inhibitors
                     (explicit PermitRootLogin, pam_pkcs11 removal answer)
  -h, --help         Show this help
EOF
}

confirm() {
    if (( ASSUME_YES )); then
        return 0
    fi
    [[ -t 0 ]] || die "Not running on a terminal - use --yes for non-interactive mode"
    local answer
    read -r -p "$1 [y/N] " answer
    [[ $answer =~ ^[Yy]$ ]] || die "Aborted by user"
}

reboot_now() {
    if (( AUTO_REBOOT )); then
        info "Rebooting in 10 seconds (Ctrl+C to abort)..."
        sleep 10
        systemctl reboot
    else
        warn "Reboot required. Run 'systemctl reboot' when ready."
    fi
}

# --------------------------------------------------------------------------
# Checks
# --------------------------------------------------------------------------
os_release_value() {
    awk -F= -v key="$1" '$1 == key { gsub(/"/, "", $2); print $2 }' /etc/os-release
}

check_os() {
    [[ -r /etc/os-release ]] || die "/etc/os-release not found"
    local id version_id
    id=$(os_release_value ID)
    version_id=$(os_release_value VERSION_ID)

    case "$id" in
        rhel) ;;
        centos|ol|rocky|almalinux)
            die "Detected '${id}'. Leapp from Red Hat supports RHEL only - use AlmaLinux ELevate for CentOS/Oracle/Rocky." ;;
        *)
            die "Unsupported distribution: '${id}'" ;;
    esac

    [[ $version_id == 7.* ]] || die "This script upgrades RHEL 7 only (found ${version_id})"
    info "OS check OK: RHEL ${version_id}"
}

require_79() {
    local version_id
    version_id=$(os_release_value VERSION_ID)
    [[ $version_id == "7.9" ]] || die "RHEL 7.9 is required (found ${version_id}). Run '${SCRIPT_NAME} prepare' first."
}

check_arch() {
    local arch
    arch=$(uname -m)
    case "$arch" in
        x86_64|ppc64le|s390x) info "Architecture check OK: ${arch}" ;;
        *) die "Unsupported architecture for the 7->8 Leapp upgrade: ${arch}" ;;
    esac
}

check_subscription() {
    command -v subscription-manager >/dev/null 2>&1 || die "subscription-manager is not installed"
    subscription-manager identity >/dev/null 2>&1 \
        || die "System is not registered. Run: subscription-manager register --auto-attach"
    info "Subscription check OK"
}

check_space() {
    local free_var free_boot
    free_var=$(df -Pm /var | awk 'NR==2 {print $4}')
    free_boot=$(df -Pm /boot | awk 'NR==2 {print $4}')
    if (( free_var < MIN_FREE_VAR_MB )); then
        die "/var has ${free_var} MB free, at least ${MIN_FREE_VAR_MB} MB required"
    fi
    if (( free_boot < MIN_FREE_BOOT_MB )); then
        die "/boot has ${free_boot} MB free, at least ${MIN_FREE_BOOT_MB} MB required"
    fi
    info "Disk space check OK (/var: ${free_var} MB, /boot: ${free_boot} MB free)"
}

require_leapp() {
    command -v leapp >/dev/null 2>&1 || die "leapp is not installed - run '${SCRIPT_NAME} prepare'"
}

# --------------------------------------------------------------------------
# State snapshot (used by the "post" command for comparison)
# --------------------------------------------------------------------------
save_state() {
    local stamp dir
    stamp=$(date +%Y%m%d-%H%M%S)
    dir="/root/rhel7-state-${stamp}"
    mkdir -p "$dir"

    info "Saving pre-upgrade state to ${dir}"
    rpm -qa --qf '%{NAME}-%{VERSION}-%{RELEASE}.%{ARCH}\n' | sort > "${dir}/rpm-qa.txt"
    systemctl list-unit-files --state=enabled --no-legend --no-pager \
        | awk '{print $1}' | sort > "${dir}/enabled-units.txt"
    ss -tln | awk 'NR>1 {print $4}' | sort -u > "${dir}/listening.txt"
    ip -o addr show > "${dir}/ip-addr.txt"
    mount > "${dir}/mounts.txt"
    cp -a /etc/fstab "${dir}/fstab"
    tar -czf "${dir}/etc-backup.tar.gz" -C / etc 2>/dev/null \
        || warn "tar of /etc reported warnings (files changed while reading?)"

    printf '%s\n' "$dir" > "$STATE_POINTER"
}

# --------------------------------------------------------------------------
# Leapp report handling
# --------------------------------------------------------------------------
count_inhibitors() {
    [[ -s $LEAPP_REPORT ]] || die "Leapp report ${LEAPP_REPORT} is missing or empty"
    grep -c 'Risk Factor: high (inhibitor)' "$LEAPP_REPORT" || true
}

show_inhibitors() {
    warn "Inhibitors found - the upgrade cannot start until they are resolved:"
    grep -A1 'Risk Factor: high (inhibitor)' "$LEAPP_REPORT" \
        | grep '^Title:' | sed 's/^/    /' >&2 || true
    warn "Full report: ${LEAPP_REPORT}"
}

run_preupgrade() {
    local rc=0
    info "Running: leapp preupgrade --target ${TARGET}"
    leapp preupgrade --target "$TARGET" 2>&1 | tee -a "$LOG_FILE" || rc=$?
    info "leapp preupgrade finished (exit code ${rc})"
}

fix_permit_root_login() {
    local cfg=/etc/ssh/sshd_config
    if grep -Eq '^[[:space:]]*PermitRootLogin[[:space:]]' "$cfg"; then
        return 0
    fi
    warn "Adding explicit 'PermitRootLogin yes' to ${cfg} (RHEL 7 default behaviour)."
    warn "Review this setting after the upgrade - RHEL 8 default is 'prohibit-password'."
    cp -a "$cfg" "${cfg}.bak-$(date +%s)"
    printf '\n# Added by %s: explicit value required by Leapp\nPermitRootLogin yes\n' \
        "$SCRIPT_NAME" >> "$cfg"
}

apply_known_fixes() {
    info "Applying known remediations (--fix-known)"
    if grep -qi 'remote login using root' "$LEAPP_REPORT"; then
        fix_permit_root_login
    fi
    if grep -qi 'pam_pkcs11' "$LEAPP_REPORT"; then
        warn "Confirming removal of the pam_pkcs11 module (not available in RHEL 8)"
        leapp answer --section remove_pam_pkcs11_module_check.confirm=True
    fi
}

# --------------------------------------------------------------------------
# Commands
# --------------------------------------------------------------------------
cmd_check() {
    check_os
    check_arch
    check_subscription
    check_space
    info "All sanity checks passed"
}

cmd_prepare() {
    check_os
    check_arch
    check_subscription
    check_space
    confirm "Make sure you have a full backup/snapshot. Continue with prepare?"

    info "Releasing minor-version lock and enabling required repositories"
    subscription-manager release --unset
    subscription-manager repos \
        --enable=rhel-7-server-rpms \
        --enable=rhel-7-server-extras-rpms

    info "Updating the system to the latest RHEL 7.9 packages"
    yum -y install yum-utils
    yum -y update

    if ! needs-restarting -r >/dev/null 2>&1; then
        warn "A reboot is required after the update. Re-run '${SCRIPT_NAME} prepare' afterwards."
        reboot_now
        return 0
    fi

    require_79
    info "Installing Leapp"
    yum -y install leapp-upgrade
    info "Prepare finished. Next step: ${SCRIPT_NAME} preupgrade"
}

cmd_preupgrade() {
    check_os
    require_79
    check_arch
    check_space
    require_leapp

    run_preupgrade
    local inhibitors
    inhibitors=$(count_inhibitors)

    if (( inhibitors > 0 && FIX_KNOWN )); then
        apply_known_fixes
        run_preupgrade
        inhibitors=$(count_inhibitors)
    fi

    if (( inhibitors > 0 )); then
        show_inhibitors
        exit 2
    fi
    info "No inhibitors. Review ${LEAPP_REPORT} for remaining warnings, then run '${SCRIPT_NAME} upgrade'."
}

cmd_upgrade() {
    check_os
    require_79
    check_arch
    check_subscription
    check_space
    require_leapp

    warn "POINT OF NO RETURN: in-place upgrade to RHEL ${TARGET}. There is no rollback."
    confirm "Do you have a verified backup/snapshot and console access?"

    save_state

    info "Running: leapp upgrade --target ${TARGET}"
    leapp upgrade --target "$TARGET" 2>&1 | tee -a "$LOG_FILE"

    info "Leapp phase 1 finished. The actual upgrade runs during the next boot."
    info "The server reboots into the upgrade initramfs and then once more - this can take 30+ minutes."
    info "Do not interrupt it; watch via console. Afterwards run: ${SCRIPT_NAME} post"
    reboot_now
}

cmd_post() {
    local version_id
    version_id=$(os_release_value VERSION_ID)
    [[ $version_id == 8.* ]] || die "Not running RHEL 8 (VERSION_ID=${version_id})"
    info "Running $(os_release_value PRETTY_NAME), kernel $(uname -r)"

    local failed
    failed=$(systemctl --failed --no-legend --no-pager | wc -l)
    if (( failed > 0 )); then
        warn "${failed} failed unit(s):"
        systemctl --failed --no-legend --no-pager >&2
    else
        info "No failed systemd units"
    fi

    info "SELinux mode: $(getenforce 2>/dev/null || echo unknown)"

    local leftovers
    leftovers=$(rpm -qa | grep -E '\.el7' | grep -v '^gpg-pubkey' || true)
    if [[ -n $leftovers ]]; then
        warn "Leftover el7 packages (review, remove with dnf where appropriate):"
        printf '%s\n' "$leftovers" | sed 's/^/    /' >&2
    fi

    if [[ -r $STATE_POINTER ]]; then
        local dir
        dir=$(<"$STATE_POINTER")
        if [[ -d $dir ]]; then
            info "Comparing with pre-upgrade state in ${dir}"
            local lost_units lost_ports
            lost_units=$(comm -23 "${dir}/enabled-units.txt" \
                <(systemctl list-unit-files --state=enabled --no-legend --no-pager \
                    | awk '{print $1}' | sort) || true)
            lost_ports=$(comm -23 "${dir}/listening.txt" \
                <(ss -tln | awk 'NR>1 {print $4}' | sort -u) || true)
            if [[ -n $lost_units ]]; then
                warn "Units enabled before the upgrade but not now:"
                printf '%s\n' "$lost_units" | sed 's/^/    /' >&2
            fi
            if [[ -n $lost_ports ]]; then
                warn "Listening sockets present before the upgrade but not now:"
                printf '%s\n' "$lost_ports" | sed 's/^/    /' >&2
            fi
        fi
    fi

    info "Also review: ${LEAPP_REPORT}, /var/log/leapp/leapp-upgrade.log, 'dnf update', old kernels (rpm -q kernel)."
}

# --------------------------------------------------------------------------
# Main
# --------------------------------------------------------------------------
main() {
    if [[ $# -lt 1 ]]; then
        usage >&2
        exit 1
    fi

    local cmd=$1
    shift
    case "$cmd" in
        -h|--help|help) usage; exit 0 ;;
    esac

    while [[ $# -gt 0 ]]; do
        case "$1" in
            -t|--target)
                [[ $# -ge 2 ]] || die "Option $1 requires an argument"
                TARGET=$2
                shift 2 ;;
            -y|--yes)    ASSUME_YES=1; shift ;;
            -r|--reboot) AUTO_REBOOT=1; shift ;;
            --fix-known) FIX_KNOWN=1; shift ;;
            -h|--help)   usage; exit 0 ;;
            *)           usage >&2; die "Unknown option: $1" ;;
        esac
    done

    [[ $TARGET =~ ^8\.[0-9]+$ ]] || die "Invalid target version '${TARGET}' (expected e.g. 8.10)"
    [[ $EUID -eq 0 ]] || die "Must be run as root"

    umask 077
    touch "$LOG_FILE"

    exec 9>"$LOCK_FILE"
    flock -n 9 || die "Another instance of ${SCRIPT_NAME} is already running"

    info "=== ${SCRIPT_NAME} ${cmd} (target ${TARGET}) started ==="
    case "$cmd" in
        check)      cmd_check ;;
        prepare)    cmd_prepare ;;
        preupgrade) cmd_preupgrade ;;
        upgrade)    cmd_upgrade ;;
        post)       cmd_post ;;
        *)          usage >&2; die "Unknown command: ${cmd}" ;;
    esac
    info "=== ${SCRIPT_NAME} ${cmd} finished ==="
}

main "$@"
