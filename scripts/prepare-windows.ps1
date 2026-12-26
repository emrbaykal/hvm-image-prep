# Prepare a Windows Server 2022 or 2025 template VM for HVM. Install the VM, the VirtIO tools and the temporary IP first
# (steps 1 and 2 of the procedure) and copy the .msu file(s) of the cumulative update into C:\Updates. Fill in the
# setting below, copy this file to C:\ and run it in an elevated PowerShell on the console of the VM:
#   powershell -ExecutionPolicy Bypass -File C:\prepare-windows.ps1 prepare   recovery partition, update, settings. Then restart
#   powershell -ExecutionPolicy Bypass -File C:\prepare-windows.ps1 check     only the checks
#   powershell -ExecutionPolicy Bypass -File C:\prepare-windows.ps1 seal      checks, removes the IP, runs sysprep.
#                                       Then Actions > Stop Server in the VME Manager. Do not start the VM again
param([ValidateSet('prepare', 'check', 'seal')][string]$Step)
$ManagerFqdn = '<VME_MANAGER_FQDN>'

$ErrorActionPreference = 'Stop'
$State = 'C:\Windows\Temp\os-prep.json'      # update number and start time of Windows at the prepare run
$Au    = 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\WindowsUpdate\AU'
$Ts    = 'HKLM:\System\CurrentControlSet\Control\Terminal Server'
$script:Bad = 0
function Stop-Here($Text) { Write-Host "STOPPED: $Text"; exit 1 }
function Get-Boot { (Get-CimInstance Win32_OperatingSystem).LastBootUpTime.ToString('s') }
function Test-Item($Text, [scriptblock]$Test) {
    try { $ok = [bool](& $Test) } catch { $ok = $false }
    if ($ok) { Write-Host "OK      $Text" } else { Write-Host "FAILED  $Text"; $script:Bad++ }
}
function Invoke-Tool($File, $Arguments, $Good) {
    $p = Start-Process $File -ArgumentList $Arguments -Wait -PassThru -NoNewWindow
    if ($p.ExitCode -notin $Good) { Stop-Here "$File $Arguments ended with code $($p.ExitCode)" }
}

function Invoke-Prepare {
    $msu = Get-ChildItem C:\Updates\*.msu -ErrorAction SilentlyContinue |
        Sort-Object { [int]([regex]::Match($_.Name, '(?i)kb(\d+)').Groups[1].Value) } | Select-Object -Last 1
    if (-not $msu) { Stop-Here 'no .msu file in C:\Updates' }
    $kb = [regex]::Match($msu.Name, '(?i)kb\d+').Value.ToUpper()

    # Recovery environment into C:, its partition would stand between C: and space added later
    $rec = Get-Partition -DiskNumber 0 | Where-Object Type -eq 'Recovery'
    if ($rec) {
        Invoke-Tool reagentc.exe '/disable' @(0, 2)      # 2: it was disabled already
        if (-not (Test-Path C:\Windows\System32\Recovery\Winre.wim)) { Stop-Here 'Winre.wim is not on C:, the recovery partition was not deleted' }
        $rec | Remove-Partition -Confirm:$false
        Resize-Partition -DriveLetter C -Size (Get-PartitionSupportedSize -DriveLetter C).SizeMax
        Invoke-Tool reagentc.exe '/enable' @(0)
    }

    # Cumulative update, the newest one in the folder. 3010: restart needed
    Write-Host "Installing $($msu.Name), this takes a while"
    if ([Environment]::OSVersion.Version.Build -ge 26100) {
        Invoke-Tool dism.exe "/Online /Add-Package /PackagePath:`"$($msu.FullName)`" /NoRestart" @(0, 3010)
    } else {
        Invoke-Tool wusa.exe "`"$($msu.FullName)`" /quiet /norestart" @(0, 3010, 2359302)      # 2359302: installed already
    }

    # No automatic updates, remote desktop on
    New-Item -Path $Au -Force | Out-Null
    Set-ItemProperty -Path $Au -Name NoAutoUpdate -Value 1 -Type DWord
    Set-ItemProperty -Path $Ts -Name fDenyTSConnections -Value 0
    Enable-NetFirewallRule -Group '@FirewallAPI.dll,-28752'      # Remote Desktop, in every display language

    @{ Kb = $kb; Boot = Get-Boot } | ConvertTo-Json | Set-Content $State
    Write-Host '== Done. Now restart the VM, then run this file with: check'
}

function Invoke-Check {
    if (-not (Test-Path $State)) { Stop-Here 'run prepare first' }
    $s = Get-Content $State -Raw | ConvertFrom-Json
    if ($s.Boot -eq (Get-Boot)) { Stop-Here 'restart the VM first' }
    Test-Item 'VME Manager answers on 443'      { (Test-NetConnection $ManagerFqdn -Port 443 -WarningAction SilentlyContinue).TcpTestSucceeded }
    Test-Item "update $($s.Kb) is installed"    { Get-HotFix -Id $s.Kb }
    Test-Item 'every device has a driver'       { -not (Get-PnpDevice -PresentOnly | Where-Object { $_.Status -ne 'OK' -and $_.InstanceId -notlike 'PCI\VEN_8086&DEV_2415*' }) }      # except the sound card of HVM, Windows has no driver for it
    Test-Item 'QEMU guest agent runs'           { (Get-Service QEMU-GA).Status -eq 'Running' }
    Test-Item 'no recovery partition'           { -not (Get-Partition -DiskNumber 0 | Where-Object Type -eq 'Recovery') }
    Test-Item 'recovery environment is on'      { (Get-Content C:\Windows\System32\Recovery\ReAgent.xml -Raw) -match '<InstallState state="1"' }
    Test-Item 'automatic updates off'           { (Get-ItemProperty $Au).NoAutoUpdate -eq 1 }
    Test-Item 'remote desktop on'               { (Get-ItemProperty $Ts).fDenyTSConnections -eq 0 }
    Test-Item 'firewall on'                     { -not (Get-NetFirewallProfile | Where-Object Enabled -ne 'True') }
    if ($script:Bad) { Stop-Here "$($script:Bad) check(s) FAILED" }
}

function Invoke-Seal {
    if ($env:SSH_CONNECTION -or $env:SESSIONNAME -like 'RDP*') { Stop-Here 'run seal on the console of the VME Manager, the IP address is removed' }
    Invoke-Check
    Remove-Item C:\Updates -Recurse -Force -ErrorAction SilentlyContinue
    foreach ($n in (Get-NetAdapter -Physical).Name) {
        Remove-NetRoute -InterfaceAlias $n -Confirm:$false -ErrorAction SilentlyContinue
        Remove-NetIPAddress -InterfaceAlias $n -Confirm:$false -ErrorAction SilentlyContinue
        Set-NetIPInterface -InterfaceAlias $n -Dhcp Enabled
        Set-DnsClientServerAddress -InterfaceAlias $n -ResetServerAddresses
    }
    # /quit, not /shutdown: the VME Manager starts a VM again that was shut down from inside
    Start-Process C:\Windows\System32\Sysprep\sysprep.exe -ArgumentList '/generalize /oobe /quit' -Wait
    if (-not (Test-Path C:\Windows\System32\Sysprep\Sysprep_succeeded.tag)) {
        Stop-Here 'sysprep failed, see C:\Windows\System32\Sysprep\Panther\setuperr.log'
    }
    Remove-Item $State, $PSCommandPath
    Write-Host '== Sealed. Close the console, then Actions > Stop Server in the VME Manager. Do not start the VM again'
}

if (-not $Step) { Write-Host 'usage: prepare-windows.ps1 prepare | check | seal'; exit 2 }
if (-not ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) { Stop-Here 'run it in an elevated PowerShell' }
if ([Environment]::OSVersion.Version.Build -notin 20348, 26100) { Stop-Here 'this is not Windows Server 2022 or 2025' }
if ($ManagerFqdn -match '<') { Stop-Here 'fill in the setting at the top of this file' }
switch ($Step) {
    'prepare' { Invoke-Prepare }
    'check'   { Invoke-Check; Write-Host '== All OK. Now run this file with: seal' }
    'seal'    { Invoke-Seal }
}
