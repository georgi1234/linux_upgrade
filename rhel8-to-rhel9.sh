#!/usr/bin/env bash
#
# RHEL 8 -> RHEL 9 in-place upgrade helper
# Uses Red Hat Leapp. Review the official support matrix before use.
#
# Usage:
#   sudo ./scripts/rhel8-to-rhel9.sh --check
#   sudo ./scripts/rhel8-to-rhel9.sh --prepare
#   sudo ./scripts/rhel8-to-rhel9.sh --preupgrade
#   sudo ./scripts/rhel8-to-rhel9.sh --upgrade
#
# --prepare detects conflicting legacy/custom Leapp packages and displays
# a DNF removal preview. Removal requires an explicit confirmation.
# DNF excludes are bypassed for the Leapp install transaction only.
# This script deliberately does NOT reboot automatically.

set -Eeuo pipefail
umask 077

LOG_FILE="/var/log/rhel8-to-rhel9-upgrade.log"
REPORT_FILE="/var/log/leapp/leapp-report.txt"
TARGET_VERSION="${TARGET_VERSION:-}"

if [[ $EUID -ne 0 ]]; then
    echo "ERROR: Run this script as root." >&2
    exit 1
fi

mkdir -p "$(dirname "$LOG_FILE")"
touch "$LOG_FILE"
exec > >(tee -a "$LOG_FILE") 2>&1

log()  { printf '[%s] INFO: %s\n' "$(date '+%F %T')" "$*"; }
warn() { printf '[%s] WARNING: %s\n' "$(date '+%F %T')" "$*" >&2; }
die()  { printf '[%s] ERROR: %s\n' "$(date '+%F %T')" "$*" >&2; exit 1; }

usage() {
    cat <<'EOF'
RHEL 8 to RHEL 9 Leapp helper

Commands:
  --check       Read-only system and repository checks
  --prepare     Review conflicting Leapp packages and install supported packages
  --preupgrade  Run Leapp compatibility assessment
  --upgrade     Run Leapp upgrade (does not reboot)

Optional target minor release:
  TARGET_VERSION=9.x ./rhel8-to-rhel9.sh --preupgrade

Run one command at a time and review the Leapp report before --upgrade.
EOF
}

check_platform() {
    [[ -r /etc/os-release ]] || die "/etc/os-release not found"
    # shellcheck disable=SC1091
    source /etc/os-release

    [[ "${ID:-}" == "rhel" ]] || die "This helper supports RHEL only (detected: ${PRETTY_NAME:-unknown})."
    [[ "${VERSION_ID:-}" == 8.* ]] || die "Source OS must be RHEL 8 (detected: ${VERSION_ID:-unknown})."
    [[ "$(uname -m)" == "x86_64" ]] || die "Only x86_64 is handled by this helper."

    log "Detected ${PRETTY_NAME}; architecture $(uname -m)."
}

show_baseline() {
    log "System baseline"
    hostnamectl || true
    printf '\n-- release --\n'
    cat /etc/redhat-release
    printf '\n-- kernel --\n'
    uname -r
    printf '\n-- filesystems --\n'
    df -hT / /boot /var 2>/dev/null || df -hT
    printf '\n-- memory --\n'
    free -h
    printf '\n-- enabled repositories --\n'
    dnf repolist --enabled
    printf '\n-- pending package updates (summary) --\n'
    local rc=0
    dnf check-update || rc=$?
    if [[ "$rc" -gt 100 ]]; then
        die "dnf check-update failed with exit code $rc"
    fi
}

check_backup_and_access() {
    warn "A tested full backup or recoverable VM snapshot is required."
    warn "Ensure out-of-band/console access is available before the upgrade."
    read -r -p "Confirm backup AND console access are verified (yes/no): " answer
    [[ "$answer" == "yes" ]] || die "Precondition not confirmed; stopping."
}

run_leapp() {
    local action="$1"
    if [[ -n "$TARGET_VERSION" ]]; then
        log "Running: leapp $action --target $TARGET_VERSION"
        leapp "$action" --target "$TARGET_VERSION"
    else
        log "Running: leapp $action (Leapp default target)"
        leapp "$action"
    fi
}

check_leapp_packages() {
    rpm -q leapp >/dev/null 2>&1 || die "Package 'leapp' is not installed."
    rpm -q leapp-upgrade-el8toel9 >/dev/null 2>&1 || die "Package 'leapp-upgrade-el8toel9' is not installed."
}

remove_conflicting_leapp_packages() {
    # These exact package names are known to conflict with the supported
    # RHEL 8 -> RHEL 9 Leapp stack in the reported mixed EL7/custom EL8 state.
    # DNF may also remove dependent packages (for example a matching
    # leapp-repository-deps-el8 package); the complete preview must be reviewed.
    local candidates=(
        leapp-upgrade-el7toel8
        python2-leapp
        leapp
        leapp-deps-el8
    )
    local installed=()
    local package

    for package in "${candidates[@]}"; do
        if rpm -q "$package" >/dev/null 2>&1; then
            installed+=("$package")
        fi
    done

    if [[ ${#installed[@]} -eq 0 ]]; then
        log "No known conflicting legacy/custom Leapp packages are installed."
        return 0
    fi

    warn "Detected packages that conflict with the supported RHEL 8 -> RHEL 9 Leapp stack:"
    rpm -q "${installed[@]}" || true
    warn "DNF may propose removing dependent packages as well."
    warn "Review the complete transaction preview; do not proceed if it includes unrelated or business-critical packages."

    printf '\n-- DNF removal transaction preview (no changes will be made) --\n'
    dnf remove "${installed[@]}" --assumeno || true

    read -r -p "Type exactly REPLACE-CONFLICTING-LEAPP-STACK to approve this DNF removal transaction: " answer
    [[ "$answer" == "REPLACE-CONFLICTING-LEAPP-STACK" ]] || die "Conflicting Leapp package removal cancelled."

    dnf remove -y "${installed[@]}"

    for package in "${installed[@]}"; do
        if rpm -q "$package" >/dev/null 2>&1; then
            die "Conflicting package $package is still installed after DNF removal."
        fi
    done

    log "Known conflicting Leapp packages have been removed."
}

do_check() {
    show_baseline
    log "Read-only checks completed. Confirm the system is fully updated and rebooted before continuing."
}

do_prepare() {
    show_baseline
    log "Refreshing DNF metadata"
    dnf clean all
    dnf makecache

    # Remove only explicitly identified conflicting package names, and only
    # after an interactive review/approval of DNF's complete transaction.
    remove_conflicting_leapp_packages

    log "Checking DNF package consistency after Leapp cleanup"
    dnf check

    log "Installing RHEL 8 -> RHEL 9 Leapp packages"
    warn "DNF excludes are bypassed for this install transaction only."
    dnf --disableexcludes=all install -y leapp leapp-upgrade-el8toel9

    check_leapp_packages
    log "Leapp packages installed."
    warn "Update RHEL 8 fully, reboot into the latest supported RHEL 8 kernel, and run --check/--preupgrade."
    warn "For Satellite-managed hosts, ensure the required RHEL 8 and RHEL 9 repositories/content views are available."
}

do_preupgrade() {
    check_leapp_packages
    check_backup_and_access
    run_leapp preupgrade

    printf '\nLeapp report: %s\n' "$REPORT_FILE"
    printf 'Answer file:  /var/log/leapp/answerfile\n'
    [[ -f "$REPORT_FILE" ]] || warn "Expected report was not found at $REPORT_FILE; inspect /var/log/leapp/."

    warn "Read the complete Leapp report and answerfile. Resolve every inhibitor before running --upgrade."
    warn "Do not treat this script's exit status alone as approval to upgrade."
}

do_upgrade() {
    check_leapp_packages
    [[ -s "$REPORT_FILE" ]] || die "No Leapp report found. Run --preupgrade first."

    warn "The pre-upgrade report may be stale. Re-run --preupgrade after any system/repository/configuration change."
    printf '\nReview the report now: %s\n' "$REPORT_FILE"
    read -r -p "Have you reviewed it and resolved ALL inhibitors? (yes/no): " reviewed
    [[ "$reviewed" == "yes" ]] || die "Upgrade cancelled."

    check_backup_and_access

    read -r -p "Type exactly UPGRADE to start Leapp: " confirmation
    [[ "$confirmation" == "UPGRADE" ]] || die "Upgrade cancelled."

    run_leapp upgrade

    log "Leapp upgrade command completed."
    warn "Inspect Leapp logs and verify the generated upgrade boot entry."
    warn "Reboot manually during an approved maintenance window; this script will not reboot."
    warn "After reboot, verify /etc/redhat-release, uname -r, systemctl --failed and application health."
}

main() {
    case "${1:-}" in
        --check)      check_platform; do_check ;;
        --prepare)    check_platform; do_prepare ;;
        --preupgrade) check_platform; do_preupgrade ;;
        --upgrade)    check_platform; do_upgrade ;;
        -h|--help)    usage ;;
        *)            usage; exit 2 ;;
    esac
}

main "$@"
