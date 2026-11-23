# Ansible: RHEL 8 to RHEL 9 In-Place Upgrade

This Ansible workflow orchestrates Red Hat Leapp on a controlled batch of RHEL 8 hosts.

## Safety model

- Targets only x86_64 RHEL 8 hosts.
- Uses `serial: 1` and `max_fail_percentage: 0`: one host at a time; stop the play on failure.
- Separates preflight, Leapp package preparation, pre-upgrade assessment and upgrade into tags.
- The upgrade stage is disabled unless `rhel_upgrade_confirm=true` is explicitly supplied.
- Does not reboot hosts. The operator schedules and performs the reboot after reviewing Leapp output.
- Does not automatically suppress inhibitors, edit answer files, disable third-party repositories or change Satellite Content Views.

**Production warning:** An in-place OS upgrade is disruptive and can make a host unbootable. Test on a clone first. Require a tested backup/snapshot, console access, an approved change window and application-owner validation.

## Files

- Playbook: `ansible/rhel8-to-rhel9.yml`
- Example inventory: `ansible/inventory/hosts.example.yml`

## Prerequisites

Run Ansible from a control node with a supported Ansible version and SSH access to the managed hosts. The remote account needs sudo/become privileges.

Before running:
1. Confirm each host is on a Red Hat-supported RHEL 8 source release and architecture.
2. Update RHEL 8 fully and reboot into the latest supported RHEL 8 kernel.
3. For Satellite-managed hosts, ensure the correct RHEL 8 and RHEL 9 repositories are available through the assigned Content View and lifecycle environment. Do not assume repository names or Content View labels; use your organization's configuration.
4. Review third-party repositories and software (EPEL, Salt, Splunk, monitoring/backup agents, custom kernel modules, storage/network drivers).
5. Confirm backup, console access, free space and application compatibility.

## Run

From the repository root:

```bash
# Validate syntax
ansible-playbook --syntax-check ansible/rhel8-to-rhel9.yml

# Read-only preflight
ansible-playbook -i ansible/inventory/hosts.example.yml \
  ansible/rhel8-to-rhel9.yml --tags preflight

# Install Leapp packages
ansible-playbook -i ansible/inventory/hosts.example.yml \
  ansible/rhel8-to-rhel9.yml --tags prepare

# Run Leapp assessment
ansible-playbook -i ansible/inventory/hosts.example.yml \
  ansible/rhel8-to-rhel9.yml --tags preupgrade
```

Review `/var/log/leapp/leapp-report.txt` and `/var/log/leapp/answerfile` on **every host**. Resolve all inhibitors and rerun preupgrade after making changes.

Only after explicit change approval and manual report review:

```bash
ansible-playbook -i ansible/inventory/hosts.example.yml \
  ansible/rhel8-to-rhel9.yml --tags upgrade \
  -e rhel_upgrade_confirm=true
```

The upgrade command prepares the Leapp upgrade environment. It does not reboot the host. Reboot manually in the approved maintenance window after checking Leapp output and console access.

## Limit scope

Use an explicit inventory group or limit to a small canary first:

```bash
ansible-playbook -i inventory/hosts.yml ansible/rhel8-to-rhel9.yml \
  --limit rhel8-canary --tags preupgrade
```

The playbook uses `serial: 1` even when multiple hosts are selected. Expand rollout only after the canary has upgraded and passed application, monitoring, storage, network, security and Satellite registration checks.

## Notes

- The playbook's filesystem check is a basic guard, not a substitute for the detailed free-space requirements in the current Red Hat documentation.
- `--check` cannot simulate the Leapp upgrade process. Do not interpret check mode as a successful upgrade rehearsal.
- Set `leapp_target_release` only when a specific target minor release is supported and available in the configured repositories. Leave it empty to use Leapp's configured default.
- Review current official guidance: https://docs.redhat.com/en/documentation/red_hat_enterprise_linux/9/html/upgrading_from_rhel_8_to_rhel_9/
