#!/bin/bash
# Prepare a RHEL 8, 9 or 10 template VM for HVM. Install the VM and set the temporary IP first (steps 1 and 2 of
# the procedure), fill in the setting below, copy this file to your home directory on the VM
# (not to /tmp, a restart empties it) and run it there:
#   sudo bash prepare-rhel.sh prepare    packages, cloud-init, disk growth, mount options, updates. Then restart the VM
#   sudo bash prepare-rhel.sh check      only the checks, changes nothing
#   sudo bash prepare-rhel.sh seal       checks, then removes the IP, host keys and machine ID (and this file).
#                                       Then Actions > Stop Server in the VME Manager. Do not start the VM again
# The VM must already reach its package repositories, on the internet or local. The script uses the ones that are set and
# does not check them.
MANAGER_FQDN='<VME_MANAGER_FQDN>'

set -euo pipefail
BOOT=/var/lib/os-prep.boot      # boot ID of the prepare run, shows whether the VM was restarted after it
C=/etc/cloud/cloud.cfg.d
die() { echo "STOPPED: $*"; exit 1; }
BAD=0
check() { local T=$1; shift; if "$@" >/dev/null 2>&1; then echo "OK      $T"; else echo "FAILED  $T"; BAD=$((BAD+1)); fi; }
has_opts() { local O; O=",$(findmnt -no OPTIONS "$1"),"; shift; for X; do [[ $O == *",$X,"* ]] || return 1; done; }
starts() { for U; do systemctl is-enabled "$U" || return 1; done; }
lvm_root() { lvs "$(findmnt -no SOURCE /)" >/dev/null 2>&1; }
own() { awk -v m="$1" '$1 !~ /^#/ && $2 == m {f=1} END {exit !f}' /etc/fstab; }      # has its own line in /etc/fstab
off() { for U; do [ "$(systemctl is-enabled "$U")" != enabled ] || return 1; done; }

preflight() {
  [ "$(id -u)" = 0 ] || die "run it with sudo"
  . /etc/os-release
  MAJOR=${VERSION_ID%%.*}
  [[ $ID =~ ^(rhel|ol)$ && $MAJOR =~ ^(8|9|10)$ ]] || die "this is not RHEL 8, 9 or 10"   # ol: Oracle Linux, for tests
  ! grep -qE "^[A-Z_]+='<" "$0" || die "fill in the setting at the top of this file"
}
PY=/usr/libexec/platform-python; [ -x $PY ] || PY=python3      # RHEL 8 has no python3 by default

prepare() {
  mkdir -p $C
  dnf -y update
  dnf -y install cloud-init cloud-utils-growpart qemu-guest-agent $(command -v curl >/dev/null || echo curl)
  systemctl enable qemu-guest-agent
  systemctl start qemu-guest-agent

  # Not on the template VM itself: at the restart cloud-init would remove its IP address and turn SSH passwords off.
  # seal removes this file
  touch /etc/cloud/cloud-init.disabled

  # cloud-init: data source of the VME Manager, no package run at the first boot
  echo 'datasource_list: [ NoCloud, None ]' > $C/90-datasource.cfg
  $PY - <<'PY'
import yaml
mods = yaml.safe_load(open("/etc/cloud/cloud.cfg"))["cloud_final_modules"]
name = lambda m: (m if isinstance(m, str) else m[0]).replace("-", "_")
keep = [m for m in mods if name(m) != "package_update_upgrade_install"]
yaml.safe_dump({"cloud_final_modules": keep}, open("/etc/cloud/cloud.cfg.d/99-no-packages.cfg", "w"), default_flow_style=False)
PY

  # / on LVM: the disk grows at boot into the volume group, the volumes keep their size.
  # / not on LVM: nothing to do, cloud-init grows the partition of / itself
  if lvm_root; then
    printf 'growpart:\n  mode: "off"\nresize_rootfs: false\n' > $C/98-no-growpart.cfg
    cat > /usr/local/sbin/grow-os-disk.sh <<'SH'
#!/bin/bash
# Grow the PV of the VG that holds / into new disk space. Free extents stay in the VG.
set -u
ROOTVG=$(lvs --noheadings -o vg_name "$(findmnt -no SOURCE /)" 2>/dev/null | tr -d ' ')
[ -n "$ROOTVG" ] || exit 0
PV=$(pvs --noheadings -o pv_name --select vg_name="$ROOTVG" | awk 'NR==1{print $1}')
[ -n "$PV" ] || exit 0
DISK=/dev/$(lsblk -dno pkname "$PV")     # -d: the PV only, not its LV children
PART=$(cat /sys/class/block/$(basename "$PV")/partition)
growpart "$DISK" "$PART"            # exit 1 = NOCHANGE, fine
pvresize "$PV"
exit 0
SH
    chmod 755 /usr/local/sbin/grow-os-disk.sh
    restorecon /usr/local/sbin/grow-os-disk.sh 2>/dev/null || true
    cat > /etc/systemd/system/grow-os-disk.service <<'UNIT'
[Unit]
Description=Grow the volume group of / into new disk space
After=local-fs.target
Before=cloud-init.target

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/grow-os-disk.sh

[Install]
WantedBy=multi-user.target
UNIT
    systemctl daemon-reload
    systemctl enable grow-os-disk.service
  fi

  # Mount options, for the ones that are separate file systems
  for X in /home:nodev,nosuid /tmp:nodev,nosuid /var/log:nodev,nosuid,noexec; do
    M=${X%%:*}; own "$M" || continue
    F=$(awk -v m="$M" -v add="${X#*:}" '$1 !~ /^#/ && $2 == m {n = split(add, a, ","); for (i = 1; i <= n; i++) if (index("," $4 ",", "," a[i] ",") == 0) $4 = $4 "," a[i]} {print}' /etc/fstab)
    printf '%s\n' "$F" > /etc/fstab
    systemctl daemon-reload
    mount -o remount "$M"
  done

  # No background metadata download, SELinux permissive (VME documentation, cloud-init images)
  systemctl disable --now dnf-makecache.timer
  sed -i 's/^SELINUX=.*/SELINUX=permissive/' /etc/selinux/config
  setenforce 0 || true
}

no_packages() { grep -qE 'scripts.user' $C/99-no-packages.cfg && ! grep -qE 'package.update' $C/99-no-packages.cfg; }
valid_yaml() { for F in /etc/cloud/cloud.cfg $C/9*.cfg; do $PY -c 'import sys, yaml; yaml.safe_load(open(sys.argv[1]))' "$F" || return 1; done; }
checks() {
  check "VME Manager answers on 443"               bash -c "curl -sk --max-time 10 'https://$MANAGER_FQDN/ping' | grep -q MORPHEUS"
  check "qemu-guest-agent runs"                    systemctl is-active qemu-guest-agent
  check "cloud-init starts at boot"                starts cloud-init-local cloud-config cloud-final
  check "cloud-init installs no packages"          no_packages
  if lvm_root; then
    check "disk growth: script works"              /usr/local/sbin/grow-os-disk.sh
    check "disk growth: starts at boot"            starts grow-os-disk.service
  fi
  ! own /home    || check "/home: nodev,nosuid"             has_opts /home nodev nosuid
  ! own /tmp     || check "/tmp: nodev,nosuid"              has_opts /tmp nodev nosuid
  ! own /var/log || check "/var/log: nodev,nosuid,noexec"   has_opts /var/log nodev nosuid noexec
  check "cloud-init configuration is valid"        valid_yaml
  check "SELinux permissive"                       bash -c '[ "$(getenforce)" = Permissive ] && grep -q ^SELINUX=permissive /etc/selinux/config'
  check "background updates off"                   off dnf-makecache.timer
}

seal() {
  dnf clean all
  truncate -s 0 /etc/machine-id
  rm -f /var/lib/dbus/machine-id /etc/ssh/ssh_host_*
  rm -f /etc/NetworkManager/system-connections/*.nmconnection
  find /etc/sysconfig/network-scripts -name 'ifcfg-*' ! -name ifcfg-lo -delete 2>/dev/null || true      # RHEL 8
  rm -f /etc/lvm/devices/system.devices      # ties LVM to the disk ID of the template VM
  rm -f /etc/cloud/cloud-init.disabled
  cloud-init clean --logs >/dev/null
  rm -f /root/.bash_history /home/*/.bash_history $BOOT "$0"
  sync
}

case "${1:-}" in
prepare) preflight; prepare; cat /proc/sys/kernel/random/boot_id > $BOOT; echo; echo "== Checks"; checks
         [ $BAD = 0 ] && echo "== All OK. Now restart the VM, then run: sudo bash $0 check" || die "$BAD check(s) FAILED" ;;
check)   preflight; checks; [ $BAD = 0 ] && echo "== All OK. Now run: sudo bash $0 seal" || die "$BAD check(s) FAILED" ;;
seal)    preflight
         [ -f $BOOT ] || die "run prepare first"
         [ "$(cat $BOOT)" != "$(cat /proc/sys/kernel/random/boot_id)" ] || die "restart the VM first"
         checks; [ $BAD = 0 ] || die "$BAD check(s) FAILED, nothing was removed"
         seal; echo "== Sealed. Close the console, then Actions > Stop Server in the VME Manager. Do not start the VM again" ;;
*)       echo "usage: sudo bash $0 prepare | check | seal"; exit 2 ;;
esac
