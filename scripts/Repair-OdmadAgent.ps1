#Requires -Version 5.1
<#
.SYNOPSIS
    One-shot fix for a Quest ODMAD AD agent registered under an OLD hostname (device renamed after install).
    Uninstall -> delete leftover ODMAD_AD registry key -> reinstall MSI -> fast register. For RMM backstage / elevated prompt.

.DESCRIPTION
    Symptom (Application log, source 'Quest ODM Active...'):
      "No objects found for Device '<old name>' ... Device must be read from Directory Sync before it can be registered"
    Cause: the agent keeps the name it had at first install in HKLM\SOFTWARE\WOW6432Node\Quest\...\ODMAD_AD
    (DeviceName/Hostname). Uninstall does NOT remove that key, so a plain reinstall/upgrade re-registers under the OLD name.
    Merges Reset-OdmadAgent + Install-ODMAD-LocalMsi + Invoke-OdmadFastRegister.

    NO SECRETS IN THIS FILE (the repo is public). Supply the AUTHKEY at run time: -AuthKey or $env:ODMAD_AUTHKEY.
    The MSI is NOT in the repo: put it at -MsiPath (default C:\Temp\ODMAD_AD_Agent_current.msi) or pass -MsiUrl.

    Quest side: if the device only ever sat in Not Ready (registration failed), there is no old record - nothing to reset.
    If it HAD registered under the old name, do Status Reset + Reconcile in Quest first (see MWH-QuestRename-Runbook).

.PARAMETER Force      Run even if the registry name already matches the hostname.
.PARAMETER NoRegister Skip the fast-register step (agent registers on its own within ~4 h).
.EXAMPLE
    $env:ODMAD_AUTHKEY = '<key>'; .\Repair-OdmadAgent.ps1 -WhatIf
    $env:ODMAD_AUTHKEY = '<key>'; .\Repair-OdmadAgent.ps1
.NOTES
    Marco Technologies. Pure ASCII. Exit: 0 ok | 5 name already matches (no change) | 2 pending rename | 1603 uninstall/install failed
      | 1619 MSI missing | 4 installed but no registration event | 6 no AuthKey.
    Log: C:\Windows\Temp\MarcoMigration\Repair-OdmadAgent.log (AuthKey is never logged).
#>
[CmdletBinding(SupportsShouldProcess)]
param(
    [string]$AuthKey    = $env:ODMAD_AUTHKEY,
    [string]$ServiceUrl = 'https://us.odmad.quest-on-demand.com/api/ADM',
    [string]$MsiPath    = 'C:\Temp\ODMAD_AD_Agent_current.msi',
    [string]$MsiUrl,
    [int]$WaitMinutes   = 15,
    [switch]$Force, [switch]$NoRegister
)
$ErrorActionPreference = 'Stop'
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
$WorkDir = 'C:\Windows\Temp\MarcoMigration'; $null = New-Item $WorkDir -ItemType Directory -Force
$Log = Join-Path $WorkDir 'Repair-OdmadAgent.log'
function Write-Log { param([string]$M,[string]$L='INFO'); $x='{0} [{1}] {2}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'),$L,$M; Write-Host $x; Add-Content $Log $x }
$reg = 'HKLM:\SOFTWARE\WOW6432Node\Quest\On Demand Migration For Active Directory\ODMAD_AD'
$svcName = 'ODMActiveDirectory'; $me = $env:COMPUTERNAME

Write-Log "=== Repair-OdmadAgent on $me ==="
if (-not ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) { Write-Log 'Run elevated.' 'ERROR'; exit 1 }
if (-not $AuthKey) { Write-Log 'No AuthKey (-AuthKey or $env:ODMAD_AUTHKEY).' 'ERROR'; exit 6 }

# 1. Name checks
$active = (Get-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Control\ComputerName\ActiveComputerName' -ErrorAction SilentlyContinue).ComputerName
$pend   = (Get-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Control\ComputerName\ComputerName' -ErrorAction SilentlyContinue).ComputerName
if ($active -and $pend -and $active -ine $pend) { Write-Log "Rename pending reboot (active '$active', new '$pend'). Reboot first." 'ERROR'; exit 2 }
$old = $null
if (Test-Path -LiteralPath $reg) { $p = Get-ItemProperty -LiteralPath $reg; $old = [string]$p.DeviceName
    Write-Log ("Registry DeviceName '{0}' Hostname '{1}' DeviceId '{2}' AgentVersion '{3}'" -f $p.DeviceName,$p.Hostname,$p.DeviceId,$p.AgentVersion) }
if (-not $Force -and $old -and ($old -ieq $me) -and ([string]$p.Hostname -ieq $me)) { Write-Log 'Registry name already matches hostname - nothing to fix. Use -Force to reinstall anyway.' 'WARN'; exit 5 }

# 2. MSI present?
if (-not (Test-Path $MsiPath)) {
    if ($MsiUrl) { $null = New-Item (Split-Path $MsiPath) -ItemType Directory -Force; Write-Log "Downloading MSI from $MsiUrl"; Invoke-WebRequest $MsiUrl -OutFile $MsiPath -UseBasicParsing }
    else { Write-Log "MSI not found at $MsiPath (copy it there via backstage or pass -MsiUrl)." 'ERROR'; exit 1619 }
}
if ((Get-Item $MsiPath).Length -lt 1MB) { Write-Log 'MSI too small - bad copy.' 'ERROR'; exit 1619 }
Write-Log ("MSI: {0} ({1} bytes)" -f $MsiPath,(Get-Item $MsiPath).Length)

# 3. Uninstall + clear identity
$hit = $null
foreach ($r in 'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall','HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall') {
    foreach ($k in (Get-ChildItem $r -ErrorAction SilentlyContinue)) { $q = Get-ItemProperty $k.PSPath -ErrorAction SilentlyContinue
        if ([string]$q.DisplayName -match 'On Demand Migration.*Active Directory.*Agent|ODMAD' -and [string]$q.DisplayName -notmatch 'Desktop Update') { $hit = [pscustomobject]@{N=$q.DisplayName;V=$q.DisplayVersion;C=$k.PSChildName}; break } }
    if ($hit) { break } }
if ($PSCmdlet.ShouldProcess($me,'Uninstall, clear ODMAD_AD key, reinstall')) {
    if ($hit) {
        if ($hit.C -notmatch '^\{[0-9A-Fa-f-]{36}\}$') { Write-Log "Unexpected product code $($hit.C)" 'ERROR'; exit 1603 }
        Write-Log "Uninstalling $($hit.N) $($hit.V)"
        $rc = (Start-Process msiexec.exe -ArgumentList @('/x',$hit.C,'/qn','/norestart','/l*v',"`"$WorkDir\Repair-uninstall.log`"") -Wait -PassThru).ExitCode
        if ($rc -notin 0,3010,1605) { Write-Log "Uninstall failed exit $rc (see Repair-uninstall.log)" 'ERROR'; exit 1603 }
    } else { Write-Log 'Agent not in installed programs - continuing to clean + install.' 'WARN' }
    Get-Service $svcName -ErrorAction SilentlyContinue | Where-Object Status -ne 'Stopped' | Stop-Service -Force -ErrorAction SilentlyContinue
    if (Test-Path -LiteralPath $reg) { Remove-Item -LiteralPath $reg -Recurse -Force; Write-Log "Removed ODMAD_AD key (old DeviceName '$old')." }

    # 4. Install (key is passed to msiexec but never logged by us; msi log is deleted after)
    $msiLog = "$WorkDir\Repair-install.log"
    $rc = (Start-Process msiexec.exe -ArgumentList @('/q','/i',"`"$MsiPath`"","SERVICEURL=`"$ServiceUrl`"","AUTHKEY=`"$AuthKey`"",'/l*v',"`"$msiLog`"") -Wait -PassThru).ExitCode
    if (Test-Path $msiLog) { (Get-Content $msiLog) -replace [regex]::Escape($AuthKey),'<AUTHKEY>' | Set-Content "$msiLog.txt"; Remove-Item $msiLog -Force }
    if ($rc -notin 0,3010) { Write-Log "Install failed exit $rc. See $msiLog.txt" 'ERROR'; exit 1603 }
    Write-Log "Install OK (exit $rc)."

    # 5. Verify identity + fast register
    $dl = (Get-Date).AddMinutes($WaitMinutes)
    while (-not ((Get-Service $svcName -ErrorAction SilentlyContinue) -and (Test-Path -LiteralPath $reg))) { if ((Get-Date) -gt $dl) { Write-Log 'Service/registry key did not appear.' 'ERROR'; exit 1603 }; Start-Sleep 10 }
    $n = Get-ItemProperty -LiteralPath $reg
    Write-Log ("New registry DeviceName '{0}' Hostname '{1}'" -f $n.DeviceName,$n.Hostname)
    if ($n.DeviceName -ine $me) { Write-Log 'Registered name still differs from hostname.' 'ERROR'; exit 1603 }
    if ($NoRegister) { Write-Log 'Done (-NoRegister). Agent registers within ~4 h.'; exit 0 }
    $orig = if ($n.PollIntervalSeconds) { [int]$n.PollIntervalSeconds } else { 14400 }; $t0 = Get-Date
    Set-ItemProperty -LiteralPath $reg -Name PollIntervalSeconds -Value 120 -Type DWord
    Restart-Service $svcName -Force; Write-Log 'Poll interval 120, service restarted; waiting for registration event.'
    $ok = $false
    while ((Get-Date) -lt $dl) {
        $ev = Get-WinEvent -FilterHashtable @{LogName='Application';StartTime=$t0} -ErrorAction SilentlyContinue | Where-Object { $_.Message -match "Device '.+' has been registered" } | Select-Object -First 1
        if ($ev) { Write-Log $ev.Message; $ok = $true; break }
        $er = Get-WinEvent -FilterHashtable @{LogName='Application';StartTime=$t0;Level=2} -ErrorAction SilentlyContinue | Where-Object { $_.ProviderName -like 'Quest*' } | Select-Object -First 1
        if ($er) { Write-Log ('Agent error: ' + (($er.Message -replace '\s+',' ')).Substring(0,[Math]::Min(300,$er.Message.Length))) 'WARN' }
        Start-Sleep 10 }
    Set-ItemProperty -LiteralPath $reg -Name PollIntervalSeconds -Value $orig -Type DWord
    if ($ok) { Write-Log "$me RESULT=REGISTERED (run Workflow Read in Quest, confirm in Ready Devices)"; exit 0 }
    Write-Log "$me RESULT=INSTALLED-NOT-REGISTERED (is the object in Quest directory sync under '$me'? check TCP 443)" 'WARN'; exit 4
}
exit 0
