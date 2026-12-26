# Red Hat Enterprise Linux 8, 9 and 10 image for HVM

One procedure for the three releases; the image of each release is built separately.

Each step ends with a check. If a check fails, stop and fix it before going on.

Placeholders used below:

| Placeholder | Meaning |
|---|---|
| `<N>` | RHEL release: 8, 9 or 10 |
| `<IP>`, `<GATEWAY>` | temporary address and gateway of the template VM |
| `<DNS1>`, `<DNS2>` | DNS servers |
| `<VME_MANAGER_FQDN>` | name of the VME Manager |

Notes:
- The VM must resolve `<VME_MANAGER_FQDN>` and reach it on 443/tcp. Without this the agent is not installed.
- Import as Image turns the UEFI flag of the image off. Step 6 turns it on again.
- Before step 3 the VM must reach its package repositories (BaseOS and AppStream), on the internet or local.
- RHEL 10 only: it needs an x86-64-v3 CPU (AVX2). With the CPU model `host-passthrough` the VM gets it from the host; `grep -c avx2 /proc/cpuinfo` in the VM must not be 0.

Prerequisite, once: Infrastructure > Clouds > the cloud > Edit > Advanced Options > Agent Install Mode is
"Cloud Init / Unattend (when available)".

## 1. Template VM

ISO files and images are stored on the disk of the VME Manager. Check that it has enough free space first.

1. Library > Virtual Images > + ADD > ISO. Name `rhel-<N>-iso`, Operating System Red Hat 64-bit. In the
   Advanced section turn every checkbox off except VirtIO Drivers Loaded. Upload the ISO, wait until the upload is
   complete, SAVE CHANGES.
2. Provisioning > Instances > + ADD > HVM. Choose the group, the cloud and a name. On the Configure tab: Image = the
   ISO, a plan with at least 2 cores and 4 GB memory, Resource Pool = the cluster, one disk of 100 GiB on the datastore, the
   VM network, the host. In Advanced Options turn UEFI on. COMPLETE.
3. Actions > Open Console. Install from the DVD with Software Selection "Minimal Install" and Installation
   Destination "Custom" (GPT, UEFI). Registration with Red Hat is skipped:

   | Partition / LV | Size in the image | Filesystem | Mount | Options |
   |---|---|---|---|---|
   | sda1 | 1 GiB | EFI System Partition | /boot/efi | defaults |
   | sda2 | 2 GiB | xfs | /boot | defaults |
   | sda3 | rest (about 97 GiB) | LVM PV, VG `vg0` | - | - |
   | vg0/home | 10 GiB | xfs | /home | nodev,nosuid |
   | vg0/var_log | 20 GiB | xfs | /var/log | nodev,nosuid,noexec |
   | vg0/tmp | 10 GiB | xfs | /tmp | nodev,nosuid |
   | vg0/swap | 16 GiB | swap | - | - |
   | vg0/root | rest of the VG (about 41 GiB), created last | xfs | / | defaults |

   This layout is an example. Another one can be used, the script of step 3 works with what it finds.
   If you use it, name the volume group `vg0` (the installer suggests `rhel`) and keep the installer's LV names
   (root, home, var_log, tmp, swap). Set a root password and create the install user as administrator.
4. When the installer asks for a restart: Actions > Eject Disks, then restart.

The plan's root disk cannot be smaller than the image, so plans used with this image need at least 100 GiB.
If the plan disk is larger, the extra space is added to the volume group at boot (step 3) and stays free until you give it
to an LV with `lvextend -r` (see Afterwards).

Check: the VM boots from disk and `lsblk -f` shows the layout you chose.

## 2. Temporary IP (template VM only, removed in step 4)

```bash
nmcli -t -f NAME,DEVICE con show               # connection name, e.g. ens3
sudo nmcli con mod "<CONN>" ipv4.method manual ipv4.addresses <IP>/24 ipv4.gateway <GATEWAY> \
  ipv4.dns "<DNS1> <DNS2>" connection.autoconnect yes
sudo nmcli con up "<CONN>"
```

Check: `ping -c 3 <GATEWAY>` gets replies and `getent hosts <VME_MANAGER_FQDN>` shows the address of the VME Manager.

## 3. Prepare the VM

Copy `scripts/prepare-rhel.sh` to your home directory on the VM (not to `/tmp`, a restart empties it) and write the name
of the VME Manager into `MANAGER_FQDN` at the top of the file.

```bash
sudo bash prepare-rhel.sh prepare
sudo reboot
sudo bash prepare-rhel.sh check
```

`prepare`:
- updates the packages and installs cloud-init, cloud-utils-growpart, qemu-guest-agent and curl
- cloud-init: data source NoCloud (the VME Manager), no package run at the first boot of a new VM. On the template VM
  cloud-init stays off until `seal`: at a restart it would remove the IP address
- `/` on LVM: a service grows the volume group into new disk space at every boot, the volumes keep their size.
  `/` not on LVM: nothing is added, cloud-init grows `/` itself, which only works when it is the last partition
- adds `nodev,nosuid` to `/home` and `/tmp` and `nodev,nosuid,noexec` to `/var/log`, where they are separate file systems
- turns the background metadata download off and sets SELinux to permissive (VME documentation, cloud-init images)

The firewall (firewalld) stays on.

Check: `prepare` and `check` both end with `== All OK`.

## 4. Seal and stop

```bash
sudo bash prepare-rhel.sh seal
```

`seal` runs the checks again, then removes the IP configuration, the SSH host keys, the machine ID, the cloud-init
state and the script itself.

Close the console. On the instance page: Actions > Stop Server. Do not shut the VM down from inside the guest and do
not start it again.

Check: `seal` ends with `== Sealed` and the instance shows as stopped in the VME Manager.

## 5. Create the image

The VM must have no snapshot, so delete any first. The size check below shows whether the disk was copied: with a
snapshot on the VM I got an Active image of 827 bytes (VME Manager 9.0.2).

On the instance page: Actions > Import as Image, name `rhel-<N>-template`.

Check: in Library > Virtual Images the status of the image is Active. Do not use it before that. `GET /api/virtual-images/<id>`
shows a `rawSize` of several GB.

## 6. Image settings

Library > Virtual Images > the image > Edit:
- Operating System: Red Hat <N> (the closest Red Hat entry if it is not listed)
- Cloud-Init Enabled: on
- Install Agent: on
- VirtIO Drivers Loaded: on
- VM Tools Installed: on
- UEFI: on (without it the VM does not boot)
- Force Guest Customization: off. Import as Image sets it on. With it on, the VME Manager customizes the guest a
  second time through the QEMU guest agent, which a prepared image does not need (the instance ends as failed with "Guest Ready Status Failed",
  seen on VME Manager 9.0.2 and 9.1)

## 7. Acceptance test

Create an instance of type HVM from the image and leave USER DATA empty. The hostname and static IP should be
set, the agent installed, and no package step should run during provisioning. Write down how long
provisioning took.

```bash
cloud-init query ds 2>/dev/null || grep -m1 -i datasource /var/log/cloud-init.log   # NoCloud
grep -ci "package.update.upgrade.install" /var/log/cloud-init.log    # 0
getent hosts <VME_MANAGER_FQDN>                    # address of the VME Manager
getenforce                                       # Permissive
systemctl is-active firewalld                    # active
systemctl is-active morpheus-morphd             # active
systemctl is-active qemu-guest-agent             # active
systemctl status grow-os-disk.service --no-pager   # / on LVM: exited 0
sudo vgs                                     # / on LVM: VFree = plan root size - 100 GiB (about)
df -h / /home /var/log /tmp                      # sizes as on the template VM
swapon --show                                    # swap as on the template VM
```

Test with a freshly provisioned VM. Running `cloud-init clean` and rebooting an existing VM does not repeat
what happens at provisioning.

## Afterwards

To give free space in the volume group to an LV (names of the layout above; works online, the xfs filesystem grows with it):

```bash
sudo vgs vg0                                      # VFree
sudo lvextend -r -L +10G /dev/vg0/var_log         # or root, home, tmp
```

xfs cannot be shrunk, so add space in small steps.

VMs built from this image do not update themselves, so plan patching in a maintenance window. To update the
image, create a VM from it, repeat steps 3 to 7, and delete the old image only after the new one passes the
acceptance test.
