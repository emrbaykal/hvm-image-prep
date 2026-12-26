# Windows Server 2022 and 2025 image for HVM

One procedure for both releases; the image of each release is built separately.

Each step ends with a check. If a check fails, stop and fix it before going on.

Placeholders used below:

| Placeholder | Meaning |
|---|---|
| `<YEAR>` | Windows Server release: 2022 or 2025 |
| `<IP>`, `<GATEWAY>` | temporary address and gateway of the template VM |
| `<DNS1>`, `<DNS2>` | DNS servers |
| `<IF>` | interface alias of the template VM's NIC (`Get-NetAdapter`) |
| `<VME_MANAGER_FQDN>` | name of the VME Manager |

Notes:
- For an image flagged as sysprepped, the VME Manager generates an unattend.xml and attaches it to the VM as a CD-ROM.
  It sets the host name, the IP address, the Administrator password and installs the agent.
- Cloudbase-Init is not used and Cloud-Init stays off on the image. With Cloud-Init on, the unattend.xml is not
  delivered.
- The VM must resolve `<VME_MANAGER_FQDN>` and reach it on 443/tcp. Without this the agent is not installed.
- Import as Image turns the UEFI flag of the image off. Step 6 turns it on again.
- The VM needs no internet access. The cumulative update is brought in as a file (step 3).

Prerequisites:
- The Windows Server <YEAR> ISO and this month's cumulative update for Windows Server <YEAR> (`.msu`, Microsoft Update
  Catalog), downloaded on a computer with internet access.
- Administration > Settings > Provisioning > Windows Settings > Administrator Password is set. The generated
  unattend.xml sets this password on the built-in Administrator and needs it for the agent installation.
- Infrastructure > Clouds > the cloud > Edit > Advanced Options > Agent Install Mode is "Cloud Init / Unattend (when
  available)".

## 1. Template VM and installation

ISO files and images are stored on the disk of the VME Manager. Check that it has enough free space first.

1. Library > Virtual Images > + ADD > ISO. Name `windows-server-<YEAR>-iso`, Operating System Windows Server <YEAR>. In the
   Advanced section turn every checkbox off except VirtIO Drivers Loaded. Upload the ISO, wait until the upload is
   complete, SAVE CHANGES.
2. Provisioning > Instances > + ADD > HVM. Choose the group, the cloud and a name. On the Configure tab: Image = the
   ISO, a plan with at least 2 cores and 4 GB memory, Resource Pool = the cluster, one disk of 100 GiB on the datastore, the
   VM network, the host. In Advanced Options turn UEFI and Attach VirtIO Drivers on. COMPLETE.
3. Actions > Open Console. If the VM does not start from the ISO, restart it and press a key when asked. On 2025
   choose Install Windows Server in Select setup option first. Choose Windows Server <YEAR> Datacenter (Desktop
   Experience), installation type Custom. If Setup asks for a product key, select I don't have a product key. The disk
   is not listed until the storage driver is loaded: Load driver > Browse > the VirtIO CD > `vioscsi\2k22\amd64`
   (2022) or `vioscsi\2k25\amd64` (2025).
4. Select the unallocated 100 GiB disk and let Setup create the partitions. Set the Administrator password
   when asked. It is replaced at provisioning by the password in the Windows Settings.

The plan's root disk cannot be smaller than the image, so plans used with this image need at least 100 GiB.
If the plan disk is larger, the extra space stays unallocated behind C: until you extend C: (see Afterwards).

Check: Windows starts and you can log on from the console.

## 2. VirtIO drivers and temporary IP (template VM only, removed in step 4)

Run `virtio-win-guest-tools` from the VirtIO CD with the default selection. It adds the network and other VirtIO
drivers and the QEMU guest agent. Then, in an elevated PowerShell:

```powershell
Get-NetAdapter                                                     # interface alias, e.g. Ethernet
New-NetIPAddress -InterfaceAlias '<IF>' -IPAddress <IP> -PrefixLength 24 -DefaultGateway <GATEWAY>
Set-DnsClientServerAddress -InterfaceAlias '<IF>' -ServerAddresses <DNS1>,<DNS2>
```

Check:
```powershell
Get-PnpDevice -PresentOnly | Where-Object Status -ne 'OK'          # only the HVM sound card (Multimedia Audio Controller)
Get-NetAdapter | Select-Object Name, InterfaceDescription, Status  # Red Hat VirtIO Ethernet Adapter, Up
Test-NetConnection <GATEWAY>                                       # PingSucceeded : True
Test-NetConnection <VME_MANAGER_FQDN> -Port 443                    # TcpTestSucceeded : True
Get-Service QEMU-GA                                                # Running
```

Then on the instance page: Actions > Eject Disks, for both CDs.

## 3. Prepare the VM

Copy the `.msu` file of the cumulative update into `C:\Updates` on the VM (from a file share). 2025: if the
catalog lists more than one `.msu` for the update, copy all of them. Copy
`scripts/prepare-windows.ps1` to `C:\` and write the name of the VME Manager into `$ManagerFqdn` at the top of the
file. In an elevated PowerShell:

```powershell
powershell -ExecutionPolicy Bypass -File C:\prepare-windows.ps1 prepare
Restart-Computer
powershell -ExecutionPolicy Bypass -File C:\prepare-windows.ps1 check
```

`prepare`:
- moves the recovery environment into C: and deletes the recovery partition. Setup places it after C:, where it would
  stand between C: and any space added later
- installs the newest cumulative update in `C:\Updates`
- turns the automatic updates off and remote desktop on

The firewall stays on.

Check: `check` ends with `== All OK`.

## 4. Seal and stop

On the console of the VME Manager (the IP address is removed), in an elevated PowerShell:

```powershell
powershell -ExecutionPolicy Bypass -File C:\prepare-windows.ps1 seal
```

`seal` runs the checks again, removes `C:\Updates` and the IP address, runs sysprep (`/generalize /oobe /quit`) and
removes itself. No answer file is given to sysprep, the VME Manager supplies one at provisioning.

Close the console. On the instance page: Actions > Stop Server. Do not shut the VM down from inside the guest and do
not start it again, or it runs the first-boot setup and the image has to be made again.

Check: `seal` ends with `== Sealed` (if sysprep fails, the reason is in `C:\Windows\System32\Sysprep\Panther\setuperr.log`)
and the instance shows as stopped in the VME Manager.

## 5. Create the image

The VM must have no snapshot, so delete any first. The size check below shows whether the disk was copied: with a
snapshot on the VM I got an Active image of 827 bytes (VME Manager 9.0.2).

On the instance page: Actions > Import as Image, name `windows-server-<YEAR>-template`.

Check: in Library > Virtual Images the status of the image is Active. Do not use it before that. `GET /api/virtual-images/<id>`
shows a `rawSize` of several GB.

## 6. Image settings

Library > Virtual Images > the image > Edit:
- Operating System: Windows Server <YEAR>
- Sysprepped/Generalized Image: on
- Cloud-Init Enabled: off
- Install Agent: on
- VirtIO Drivers Loaded: on
- VM Tools Installed: on
- UEFI: on (without it the VM does not boot)
- Force Guest Customization: off. Import as Image sets it on. With it on, the VME Manager customizes the guest a
  second time through the QEMU guest agent, which a prepared image does not need (Setup stops with "Windows could not complete the installation",
  seen on VME Manager 9.0.2 and 9.1)
- Username and Password: empty (the password comes from the Windows Settings, see Prerequisites)

## 7. Acceptance test

Create an instance of type HVM from the image with a static IP. The hostname, static IP, DNS and time zone should be
set and the agent installed. Write down how long provisioning took. Then log on through the console or remote
desktop and run in PowerShell:

```powershell
hostname                                                           # the instance name
Get-NetIPConfiguration | Select-Object InterfaceAlias, IPv4Address, IPv4DefaultGateway, DNSServer   # values of the VM network
Resolve-DnsName <VME_MANAGER_FQDN>                                   # address of the VME Manager
Get-Service -DisplayName 'Morpheus*' | Select-Object Name, Status  # Running
Get-NetFirewallProfile | Select-Object Name, Enabled               # True for all three
Get-Partition -DriveLetter C | Select-Object Size                  # about 99.8 GiB, as in the image
Get-Disk -Number 0 | Select-Object Size, AllocatedSize             # Size - AllocatedSize = plan root size - 100 GiB (about)
reagentc /info                                                     # Windows RE status: Enabled
```

Test with a freshly provisioned VM. Running sysprep again on an existing VM does not repeat what happens at
provisioning.

## Afterwards

To give unallocated space to C: (works online):

```powershell
Get-Disk -Number 0 | Select-Object Size, AllocatedSize             # free = Size - AllocatedSize
Resize-Partition -DriveLetter C -Size ((Get-Partition -DriveLetter C).Size + 10GB)   # or (Get-PartitionSupportedSize -DriveLetter C).SizeMax
```

The image is installed without a product key, so VMs start unactivated and the activation model is decided
separately. A key can be set on a VM with `slmgr /ipk <key>` and `slmgr /ato`.

The generated answer file stays on the VM as `C:\Windows\Panther\unattend.xml`. It holds the agent download key,
so remove it as part of hardening.

VMs built from this image do not update themselves, so plan patching in a maintenance window. To update the
image, create a VM from it, copy the new `.msu` into `C:\Updates`, repeat steps 3 to 7, and delete the old image
only after the new one passes the acceptance test.
