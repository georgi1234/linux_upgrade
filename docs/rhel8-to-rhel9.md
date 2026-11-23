# RHEL 8 to RHEL 9 In-Place Upgrade

This repository includes `scripts/rhel8-to-rhel9.sh`, a guarded Bash wrapper around Red Hat Leapp.

> **Important:** This is an administrative helper, not a replacement for the Red Hat upgrade documentation or the Leapp assessment. Validate the supported source/target minor releases, hardware, workloads, third-party drivers and repository configuration for each host. Test on a clone before production.

## Requirements and preparation

- Supported RHEL 8 source release and architecture, with a supported RHEL 9 target.
- Root access and working DNF repositories.
- A tested full backup or recoverable VM snapshot.
- Out-of-band/console access and an approved maintenance window.
- Enough free space on the filesystems required by Leapp.
- All required RHEL 8 and RHEL 9 repositories available. For Satellite-managed hosts, publish/enable the appropriate Content Views and repositories before starting.
- Review third-party repositories and software (for example EPEL, Salt, Splunk, monitoring agents and custom kernel modules) against Red Hat's supported upgrade path.

## Conflicting Leapp packages and DNF excludes

A host previously upgraded from RHEL 7 to RHEL 8 can retain EL7 Leapp packages such as `leapp-upgrade-el7toel8`, `python2-leapp` and an old `leapp` package. These can conflict with the RHEL 8 -> RHEL 9 packages.

Some hosts may also contain a non-standard/custom package named `leapp-deps-el8`. If it declares that it obsoletes the standard `leapp-deps` package, it can prevent DNF from installing the matching Red Hat Leapp framework dependencies. The helper therefore checks for these exact known conflicting package names during `--prepare`:

- `leapp-upgrade-el7toel8`
- `python2-leapp`
- `leapp`
- `leapp-deps-el8`

If any are installed, the helper displays the installed package versions and a DNF removal preview. DNF may propose removing dependent packages too (for example a corresponding `leapp-repository-deps-el8`). **Review the entire preview carefully.** The helper proceeds only after the exact confirmation `REPLACE-CONFLICTING-LEAPP-STACK`. Cancel if DNF proposes removing unrelated or business-critical packages. The helper does not use `rpm -e --nodeps` or `dnf --allowerasing`.

After the cleanup, the helper runs `dnf check` and installs `leapp` and `leapp-upgrade-el8toel9`.

The helper installs the RHEL 8 -> RHEL 9 packages with `dnf --disableexcludes=all` for that single installation transaction. This handles environments where a DNF `exclude=leapp*` rule filters the package. It does not edit or permanently disable any DNF exclude configuration.

If the host was previously upgraded from RHEL 7 to RHEL 8, Red Hat also documents checking for leftover Leapp repository data under `/usr/share/leapp-repository/repositories`. Review the current Red Hat instructions before cleaning that directory; this helper deliberately does not delete it automatically.

## Workflow

Run each stage separately:

```bash
chmod 700 scripts/rhel8-to-rhel9.sh

# 1. Read-only baseline checks
sudo ./scripts/rhel8-to-rhel9.sh --check

# 2. Review/remove conflicting Leapp packages and install supported packages
sudo ./scripts/rhel8-to-rhel9.sh --prepare

# 3. Update RHEL 8 fully, reboot, then assess
sudo dnf update -y
sudo reboot
sudo ./scripts/rhel8-to-rhel9.sh --preupgrade

# 4. Review the complete assessment
less /var/log/leapp/leapp-report.txt
less /var/log/leapp/answerfile

# 5. Resolve every inhibitor and rerun the assessment
sudo ./scripts/rhel8-to-rhel9.sh --preupgrade

# 6. Start the upgrade in an approved maintenance window
sudo ./scripts/rhel8-to-rhel9.sh --upgrade

# 7. Reboot manually only after reviewing Leapp output
sudo reboot
```

You can optionally specify a target minor release if it is supported for the host and available in the configured repositories:

```bash
sudo env TARGET_VERSION=9.x ./scripts/rhel8-to-rhel9.sh --preupgrade
```

Replace `9.x` with a target release explicitly supported by the current Red Hat upgrade documentation and your repository content. Do not assume a target minor release is supported.

## Logs and validation

- Wrapper log: `/var/log/rhel8-to-rhel9-upgrade.log`
- Leapp report: `/var/log/leapp/leapp-report.txt`
- Leapp answer file: `/var/log/leapp/answerfile`

After the upgrade and reboot:

```bash
cat /etc/redhat-release
uname -r
rpm -qa | grep -i leapp
systemctl --failed
dnf repolist --enabled
```

Also validate application services, monitoring, backup agents, storage mounts, network interfaces, security controls and Satellite registration.

## Safety behavior

- The script refuses to run on non-RHEL 8 systems and non-x86_64 architectures.
- It does not automatically reboot.
- It requires an explicit confirmation before removing known conflicting Leapp package names; review the full DNF transaction preview because dependencies may also be removed.
- It requires explicit confirmation of backup/console access before assessment and upgrade.
- It requires explicit confirmation that Leapp inhibitors have been resolved before starting the upgrade.
- It does not automatically disable repositories, edit Leapp answer files or suppress inhibitors.

## Official documentation

Consult the current Red Hat documentation: [Upgrading from RHEL 8 to RHEL 9](https://docs.redhat.com/en/documentation/red_hat_enterprise_linux/9/html/upgrading_from_rhel_8_to_rhel_9/).
