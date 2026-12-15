#Requires -Version 5.1
<#
.SYNOPSIS
    Quest ODMAD Custom Action - escrow the OS-volume BitLocker recovery key to the TARGET directory
    after a domain-to-domain (ODJ) cutover.

.DESCRIPTION
    Backs up every RecoveryPassword protector on the OS volume to:
      - target Active Directory (manage-bde -adbackup) when the device is domain joined and a DC answers
      - target Entra ID (BackupToAAD-BitLockerKeyProtector) when the device is Entra / hybrid joined
    Safe to re-run: re-escrowing an existing key is a no-op on the directory side.
    Read-only apart from the escrow calls. Always exits 0 so it never aborts the ODM sequence.

    Run AFTER the cutover reboot (domain join complete). For hybrid escrow, re-run after the device
    shows AzureAdJoined=YES (after Entra Connect syncs the computer object and the device registers).

.NOTES
    Marco Technologies - Migration Engineering. Pure ASCII. Runs as SYSTEM via the generic bootstrap
    (RepoScript = Backup-BitLockerKeyToTarget.ps1). Verify in AD:
      Get-ADObject -SearchBase (Get-ADComputer <name>).DistinguishedName -Filter 'objectClass -eq "msFVE-RecoveryInformation"'
#>

$ErrorActionPreference = 'Continue'
$markerLog = Join-Path $env:WINDIR 'Logs\Marco-BitLockerEscrow.log'   # read by Get-PostCutoverHealth.ps1
function Out-Line {
    param([string]$Level, [string]$Msg)
    $line = "[{0}] {1}" -f $Level, $Msg
    Write-Output $line
    try { Add-Content -LiteralPath $markerLog -Value ("{0} {1}" -f (Get-Date -Format s), $line) -Encoding ASCII -ErrorAction Stop } catch { }
}

Out-Line 'INFO' "Backup-BitLockerKeyToTarget on $env:COMPUTERNAME $(Get-Date -Format s)"

$mount = $env:SystemDrive
try { $vol = Get-BitLockerVolume -MountPoint $mount -ErrorAction Stop }
catch { Out-Line 'WARN' "Get-BitLockerVolume failed: $($_.Exception.Message)"; exit 0 }

if ($vol.VolumeStatus -eq 'FullyDecrypted') {
    Out-Line 'INFO' "$mount is not encrypted - nothing to escrow."; exit 0
}

$rp = @($vol.KeyProtector | Where-Object { $_.KeyProtectorType -eq 'RecoveryPassword' })
if ($rp.Count -eq 0) { Out-Line 'FAIL' "$mount is encrypted but has NO RecoveryPassword protector. Add one: manage-bde -protectors -add $mount -RecoveryPassword"; exit 0 }

# Join state
$cs = Get-CimInstance Win32_ComputerSystem -ErrorAction SilentlyContinue
$domainJoined = [bool]$cs.PartOfDomain
$aadJoined = $false
try { $aadJoined = ((& dsregcmd /status) -match '^\s*AzureAdJoined\s*:\s*YES').Count -gt 0 } catch { }
Out-Line 'INFO' ("Domain: {0}  DomainJoined={1}  AzureAdJoined={2}  RecoveryPasswords={3}" -f $cs.Domain, $domainJoined, $aadJoined, $rp.Count)

$dcOk = $false
if ($domainJoined) {
    try { $null = & nltest /dsgetdc:$($cs.Domain) 2>&1; $dcOk = ($LASTEXITCODE -eq 0) } catch { }
    if (-not $dcOk) { Out-Line 'WARN' "No domain controller for $($cs.Domain) reachable - AD escrow skipped (VPN / on-site needed). Re-run later." }
}

foreach ($p in $rp) {
    $id = $p.KeyProtectorId
    if ($domainJoined -and $dcOk) {
        $o = & manage-bde -protectors -adbackup $mount -id $id 2>&1
        if ($LASTEXITCODE -eq 0) { Out-Line 'PASS' "AD escrow OK for $id" }
        else { Out-Line 'FAIL' "AD escrow failed for $id : $(($o | Out-String).Trim())" }
    }
    if ($aadJoined) {
        try { BackupToAAD-BitLockerKeyProtector -MountPoint $mount -KeyProtectorId $id -ErrorAction Stop | Out-Null; Out-Line 'PASS' "Entra escrow OK for $id" }
        catch { Out-Line 'FAIL' "Entra escrow failed for $id : $($_.Exception.Message)" }
    } else {
        Out-Line 'INFO' "Not Entra/hybrid joined yet - Entra escrow skipped. Re-run after hybrid join if Entra escrow is required."
    }
}
Out-Line 'INFO' 'Done.'
exit 0
