# HVM image prep

Procedures and scripts to build golden images for **HPE Morpheus VM Essentials (VME)** on HVM clusters: Ubuntu, Red Hat
Enterprise Linux and Windows Server. A VM created from one of these images comes up with its own hostname and static
IP and with the agent installed, and runs no package installation during provisioning.

> Community material, not an HPE product and not supported by HPE. Try it on a test cluster first.

## What is here

| Operating system | Procedure | Script |
|---|---|---|
| Ubuntu 24.04, 26.04 | [ubuntu_hvm_image_procedure.md](ubuntu_hvm_image_procedure.md) | [scripts/prepare-ubuntu.sh](scripts/prepare-ubuntu.sh) |
| RHEL 8, 9, 10 | [rhel_hvm_image_procedure.md](rhel_hvm_image_procedure.md) | [scripts/prepare-rhel.sh](scripts/prepare-rhel.sh) |
| Windows Server 2022, 2025 | [windows_server_hvm_image_procedure.md](windows_server_hvm_image_procedure.md) | [scripts/prepare-windows.ps1](scripts/prepare-windows.ps1) |

Each procedure has the same seven steps, and each step ends with a check:

1. Template VM, installed from the ISO
2. Temporary IP
3. Prepare the VM with the script: `prepare`, restart, `check`
4. `seal`, then Stop Server
5. Import as Image
6. Image settings
7. Acceptance test with a new VM

## The scripts

Each script has one setting, the name of the VME Manager at the top of the file, and three modes.

| Mode | What it does |
|---|---|
| `prepare` | Installs what the image needs and sets up cloud-init (Linux), or removes the recovery partition and sets Windows up (Windows). It does not update the operating system |
| `check` | Runs the checks and changes nothing |
| `seal` | Runs the checks again and stops if one fails. Otherwise it removes the IP configuration, host keys and machine ID (Linux) or runs sysprep (Windows), and deletes itself |

`seal` refuses to run before `prepare` and before the VM was restarted after it.

The scripts do not set up package repositories and do not check them. The VM has to reach its repositories, public or
local, before `prepare`. The Linux scripts do not expect a partition layout either: where `/` is on LVM they grow the
volume group at boot, and they add mount options only to `/home`, `/tmp` and `/var/log` when these are separate file
systems.

## Tested

Tested on VME Manager 9.0.2 (HVM cluster of layout 1.3) and on 9.1. In these tests `prepare` also updated the operating
system; that step was removed on 2026-12-30.

| System | Script on a VM | Image and a new VM from it |
|---|---|---|
| Ubuntu 24.04 | yes | yes |
| Ubuntu 26.04 | yes | yes |
| Oracle Linux 8.10, 9.5, 10.3 (standing in for RHEL) | yes | yes |
| RHEL 9.6 | yes | yes |
| Windows Server 2022 | yes | yes |
| Windows Server 2025 | yes | yes |

Results from other versions are welcome as issues.

## Licence

Apache 2.0, see [LICENSE](LICENSE).
