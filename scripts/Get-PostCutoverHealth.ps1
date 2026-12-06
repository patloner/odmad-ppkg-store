#Requires -Version 5.1
<#
.SYNOPSIS
    Quest ODMAD Custom Action - Post-cutover health check for Domain-to-Entra cutovers.
    Reports PASS / WARN / FAIL per check and optionally uploads the log to GitHub.

.DESCRIPTION
    Assumes the Quest ODMAD cutover has COMPLETED and the device has rebooted into
    its Entra-joined state. Checks for red flags that indicate a degraded or incomplete
    cutover before you close out for the night.

    Grounded in Quest On Demand Migration Active Directory (ODMAD) documentation:
      - Entra-Joined Devices Quick Start Guide (TOPIC-2311203: Validating your Device)
      - Entra-Joined Devices QSG FAQ (black screen / IdentityStore, Autopilot flap)
      - KB 4377117 (CloudDomainJoin registry set), KB 4377957 / 4377470 (registered vs joined)
      - Intune, Autopilot, and BitLocker Cleanup Quick Start Guide

    Checks and verdicts:
      FAIL  AzureAdJoined != YES        -- join did not complete (Quest QSG step 1)
      FAIL  Still domain-joined         -- domain leave incomplete after cutover
      FAIL  MmpcEnrollmentFlag = 2      -- known root cause for 0x80190190
      FAIL  BitLocker: no recovery key  -- encrypted with no RecoveryPassword protector (skipped if $IntuneManagesBitLocker)
      WARN  Hybrid residue              -- AzureAdJoined=YES but still PartOfDomain (WMI)
      WARN  Domain name in WMI          -- Win32_ComputerSystem still shows a domain
      WARN  GPO tattoo orphan           -- on-prem GPO history present but not domain-joined
      WARN  Stale device certificate    -- MS-Organization-Access for wrong deviceId
      WARN  Residual MAM enrollment     -- EnrollmentType=5 still present (should be cleared)
      WARN  Profile .bak SID            -- duplicate profile SID in ProfileList
      WARN  IdentityStore cache         -- source-tenant identity cache (black screen risk)
      WARN  Autopilot conflict          -- Autopilot profile assigned to a different tenant
      WARN  BitLocker suspended         -- protection disabled on OS volume
      WARN  BitLocker escrow pending    -- BackupBitlockerKeyToADD evidence not confirmed
      WARN  Connectivity                -- login.microsoftonline.com:443 unreachable
      WARN  Clock skew                  -- local time differs from NTP by more than 5 min
      PASS  Everything else             -- check completed cleanly

    Runs as SYSTEM via Quest ODM custom action AFTER the Entra cutover reboot.
    Always exits 0 -- this check must never abort a subsequent ODM step.

    When $GitHubToken is set, the log is uploaded to odm-reports/logs/ as:
        PostCutoverHealth_<ComputerName>_<timestamp>.txt

.NOTES
    Marco Technologies - Migration Engineering
    Paste into Quest ODM -> Custom Actions -> PowerShell.
    Set this action to run AFTER the Entra cutover / device reboot step.
    Exit 0 = ODM proceeds. This script is READ-ONLY and does not modify any state.

    References:
      Quest ODMAD Entra-Joined Devices Quick Start Guide (TOPIC-2311203)
      Quest ODMAD Entra-Joined Devices QSG FAQ (TOPIC-1883733)
      Quest ODMAD Intune, Autopilot and BitLocker Cleanup Quick Start Guide
      Get-CutoverState collectors (Get-AadJoinState, Get-DomainLeaveResidue,
        Get-StaleTenantRefs, Get-BitLockerState, Get-WamTokenState)
#>

# ===========================================================================
# CONFIG - values injected by the ODM bootstrap at runtime via environment variables.
# When run standalone (not via bootstrap), set the env vars before running or
# edit the fallback values below.
#   $env:ODMAD_GH_TOKEN         = 'ghp_...'   # PAT with contents:write on odm-reports
#   $env:ODMAD_INTUNE_BITLOCKER = 'true'       # set if client has Intune BitLocker config profile
# ===========================================================================
$GitHubToken = if ($env:ODMAD_GH_TOKEN) { $env:ODMAD_GH_TOKEN } else { '' }
$RepoOwner   = 'patloner'
$RepoName    = 'odm-reports'
$Branch      = 'main'
$IntuneManagesBitLocker = ($env:ODMAD_INTUNE_BITLOCKER -eq 'true')
# Domain-to-domain (ODJ) engagements: the target AD domain FQDN. When set and the device is
# joined to it, the check runs in DOMAIN mode (target-domain join = success; Entra/hybrid join
# is informational). Leave empty for Domain-to-Entra cutovers.
#   $env:ODMAD_TARGET_AD_DOMAIN = 'dezurik.net'
$TargetAdDomain = if ($env:ODMAD_TARGET_AD_DOMAIN) { $env:ODMAD_TARGET_AD_DOMAIN.Trim() } else { '' }
# ===========================================================================

$ErrorActionPreference = 'Continue'
Set-StrictMode -Off

# ---------------------------------------------------------------------------
# Logging helpers
# ---------------------------------------------------------------------------

$logBuffer    = [System.Text.StringBuilder]::new()
$runTimestamp = Get-Date -Format 'yyyyMMdd_HHmmss'

function Write-Log {
    param([string]$Message)
    Write-Output $Message
    [void]$logBuffer.AppendLine($Message)
}

# ---------------------------------------------------------------------------
# Check result tracking
# ---------------------------------------------------------------------------

$checkResults = [System.Collections.Generic.List[object]]::new()
$passCount    = 0
$warnCount    = 0
$failCount    = 0

function Add-CheckResult {
    param(
        [string]$Name,
        [string]$Verdict,    # PASS, WARN, FAIL
        [string]$Detail,
        [string]$Action = ''
    )
    $checkResults.Add([PSCustomObject]@{
        Name    = $Name
        Verdict = $Verdict
        Detail  = $Detail
        Action  = $Action
    })

    $symbol = switch ($Verdict) {
        'PASS' { '[PASS]' }
        'WARN' { '[WARN]' }
        'FAIL' { '[FAIL]' }
        default { '[???]' }
    }

    Write-Log ("  {0,-6} {1,-35} {2}" -f $symbol, $Name, $Detail)
    if ($Action -and $Verdict -ne 'PASS') {
        Write-Log ("         {0,-35}  -> {1}" -f '', $Action)
    }

    switch ($Verdict) {
        'PASS' { $script:passCount++ }
        'WARN' { $script:warnCount++ }
        'FAIL' { $script:failCount++ }
    }
}

# ---------------------------------------------------------------------------
# Registry helper (from Get-AadJoinState pattern)
# ---------------------------------------------------------------------------

function Get-RegValue {
    param([string]$Path, [string]$Name)
    try {
        $p = Get-ItemProperty -Path $Path -ErrorAction Stop
        if ($p -and ($p.PSObject.Properties.Name -contains $Name)) { return $p.$Name }
    } catch { }
    return $null
}

# ---------------------------------------------------------------------------
# Header
# ---------------------------------------------------------------------------

Write-Log "===================================================================="
Write-Log " Get-PostCutoverHealth - $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')"
Write-Log " Host: $env:COMPUTERNAME"
Write-Log " Quest ODMAD Post-Cutover Health Check (Domain->Entra)"
Write-Log " Reference: Quest ODMAD Entra-Joined Devices QSG TOPIC-2311203"
Write-Log "===================================================================="
Write-Log ""

# ===========================================================================
# CHECK GROUP 1: Entra Join State  (Quest QSG step 1 - primary verification)
# Reference: ODMAD Entra-Joined Devices Quick Start Guide TOPIC-2311203
# Source: dsregcmd /status + Win32_ComputerSystem
# ===========================================================================

Write-Log "[1/6] Entra Join State"
Write-Log "      (Quest ODMAD QSG TOPIC-2311203: Verify device is Microsoft Entra ID Joined)"
Write-Log ""

$kv = @{}
try {
    $dsreg = & dsregcmd.exe /status 2>$null
    if ($dsreg) {
        foreach ($line in $dsreg) {
            if ($line -match '^\s*([A-Za-z0-9_]+)\s*:\s*(.+?)\s*$') {
                $kv[$matches[1]] = $matches[2].Trim()
            }
        }
    }
} catch { }

function Get-Kv { param([string]$Key) if ($kv.ContainsKey($Key)) { return $kv[$Key] } else { return 'unknown' } }

$aadJoined    = Get-Kv 'AzureAdJoined'
$domJoined    = Get-Kv 'DomainJoined'
$tenantName   = Get-Kv 'TenantName'
$tenantId     = Get-Kv 'TenantId'
$deviceId     = Get-Kv 'DeviceId'
$azureAdPrt   = Get-Kv 'AzureAdPrt'
$wamDefaultSet = Get-Kv 'WamDefaultSet'

# WMI domain membership check (cross-reference dsregcmd - Win32_ComputerSystem is authoritative)
$partOfDomain = $false
$wmiDomain    = ''
try {
    $cs = Get-CimInstance -ClassName Win32_ComputerSystem -ErrorAction Stop
    $partOfDomain = [bool]$cs.PartOfDomain
    $wmiDomain    = "$($cs.Domain)"
} catch {
    try {
        $cs = Get-WmiObject -Class Win32_ComputerSystem -ErrorAction Stop
        $partOfDomain = [bool]$cs.PartOfDomain
        $wmiDomain    = "$($cs.Domain)"
    } catch { }
}


# Auto-detect a domain-to-domain (ODJ) cutover when no target domain was configured:
# still domain-joined (Entra/hybrid join state does not matter) and NetSetup.LOG shows a recent
# offline domain join. A device that is already hybrid joined to the target tenant is the best case.
$domainModeSource = if ($TargetAdDomain) { 'configured' } else { '' }
if (-not $TargetAdDomain -and $partOfDomain) {
    try {
        $ns = Join-Path $env:WINDIR 'debug\NetSetup.LOG'
        if ((Test-Path -LiteralPath $ns) -and (Get-Item -LiteralPath $ns).LastWriteTime -gt (Get-Date).AddDays(-14)) {
            $tail = @(Get-Content -LiteralPath $ns -Tail 600 -ErrorAction Stop)
            if ($tail -match 'RequestOfflineDomainJoin|OfflineDomainJoin|NetpProvision') {
                $TargetAdDomain = $wmiDomain; $domainModeSource = 'auto-detected (recent offline domain join in NetSetup.LOG)'
            }
        }
    } catch { }
}

$domainMode = $false; $inSourceDomain = $false
if ($TargetAdDomain -and $partOfDomain) {
    if ($wmiDomain -ieq $TargetAdDomain -or $wmiDomain -ilike "*.$TargetAdDomain") { $domainMode = $true }
    else { $inSourceDomain = $true }
}

# Entra join: must be YES (Quest QSG primary validation step)
if ($TargetAdDomain) {
    if ($domainMode) {
        Add-CheckResult -Name 'TargetDomainJoin' -Verdict 'PASS' -Detail "Joined to target AD domain $wmiDomain (domain-to-domain cutover complete)."
    } elseif ($inSourceDomain) {
        Add-CheckResult -Name 'TargetDomainJoin' -Verdict 'FAIL' -Detail "Still joined to $wmiDomain, not the target domain $TargetAdDomain." `
            -Action 'ODMAD cutover did not process. Verify the ODJ task completed, the agent is online, and the device rebooted.'
    } else {
        Add-CheckResult -Name 'TargetDomainJoin' -Verdict 'FAIL' -Detail "Not joined to any domain (expected $TargetAdDomain)." `
            -Action 'ODJ blob not applied or domain join lost. Check the ODMAD task log; rejoin with the offline join blob.'
    }
    if ($aadJoined -eq 'YES') {
        Add-CheckResult -Name 'HybridJoin' -Verdict 'PASS' -Detail "Hybrid joined. TenantId=$tenantId $tenantName"
    } else {
        Add-CheckResult -Name 'HybridJoin' -Verdict 'PASS' -Detail "Not hybrid joined yet - expected until Entra Connect syncs the computer object and the device re-registers (usually after the next sign-in / reboot). Informational."
    }
} elseif ($aadJoined -eq 'YES') {
    Add-CheckResult -Name 'AzureAdJoined' -Verdict 'PASS' `
        -Detail "AzureAdJoined=YES  TenantName=$tenantName"
} elseif ($aadJoined -eq 'NO') {
    Add-CheckResult -Name 'AzureAdJoined' -Verdict 'FAIL' `
        -Detail "AzureAdJoined=NO - cutover did not complete the Entra join." `
        -Action "Verify reboot occurred. Check ODM task log for 0x8018000A/0xCAA2000C/0x801c001d. Run Get-CutoverState.ps1 for full diagnostics."
} else {
    Add-CheckResult -Name 'AzureAdJoined' -Verdict 'WARN' `
        -Detail "AzureAdJoined=$aadJoined (dsregcmd returned unexpected value)" `
        -Action "Re-run dsregcmd /status manually to confirm join state."
}

# Domain leave: should be NO post-cutover (Domain-to-Entra only)
if ($TargetAdDomain) {
    # covered by TargetDomainJoin above
} elseif ($domJoined -eq 'NO') {
    Add-CheckResult -Name 'DomainJoined' -Verdict 'PASS' -Detail "DomainJoined=NO - domain leave complete."
} elseif ($domJoined -eq 'YES' -and $aadJoined -eq 'YES') {
    Add-CheckResult -Name 'DomainJoined' -Verdict 'FAIL' `
        -Detail "DomainJoined=YES AND AzureAdJoined=YES - hybrid residue, domain leave did not complete." `
        -Action "Domain leave did not complete. Contact Quest support; manual unjoin from domain may be required. See Get-DomainLeaveResidue collector."
} elseif ($domJoined -eq 'YES' -and $aadJoined -eq 'NO') {
    Add-CheckResult -Name 'DomainJoined' -Verdict 'FAIL' `
        -Detail "DomainJoined=YES AND AzureAdJoined=NO - machine is still domain-joined; cutover did not execute." `
        -Action "ODMAD cutover did not process. Verify the ODM task completed, agent is online, and retry the cutover."
} else {
    Add-CheckResult -Name 'DomainJoined' -Verdict 'WARN' `
        -Detail "DomainJoined=$domJoined (unexpected value from dsregcmd)" `
        -Action "Re-run dsregcmd /status manually to confirm."
}

if ($TargetAdDomain) {
    # covered by TargetDomainJoin above
} elseif ($partOfDomain) {
    Add-CheckResult -Name 'WMI-DomainMembership' -Verdict 'WARN' `
        -Detail "Win32_ComputerSystem.PartOfDomain=True, Domain=$wmiDomain" `
        -Action "WMI still shows domain membership. If dsregcmd shows DomainJoined=NO this may be stale WMI cache; reboot and re-check. If both show domain-joined, domain leave is incomplete."
} else {
    Add-CheckResult -Name 'WMI-DomainMembership' -Verdict 'PASS' -Detail "Win32_ComputerSystem.PartOfDomain=False"
}

# ---------------------------------------------------------------------------
# Primary Refresh Token (PRT)
#
# CONTEXT TRAP: AzureAdPrt lives in the SSO State section of dsregcmd /status,
# which reflects the CALLING USER's token - not the device. ODM custom actions
# run as SYSTEM, and SYSTEM never holds a user PRT, so dsregcmd reports
# AzureAdPrt : NO on a perfectly healthy device. Evaluating that as a fault would
# WARN on every machine in the fleet.
#
# So: only assess PRT when running interactively. Under SYSTEM, report that it is
# not assessable and say how to check it. A check that cannot see the truth should
# say so rather than guess.
# ---------------------------------------------------------------------------

$runningAsSystem  = $false
$currentIdentity  = 'unknown'
$currentUserSid   = ''
$isEntraPrincipal = $false
try {
    $wid = [System.Security.Principal.WindowsIdentity]::GetCurrent()
    $currentIdentity = $wid.Name
    $currentUserSid  = $wid.User.Value
    $runningAsSystem = ($currentUserSid -eq 'S-1-5-18')
    # Entra ID accounts get an S-1-12-1-* SID. A local or on-prem domain account
    # (S-1-5-21-*) legitimately has NO Primary Refresh Token, so evaluating PRT
    # for one would WARN on a perfectly healthy device - e.g. any time this is run
    # interactively from a local admin session or via runas.
    $isEntraPrincipal = ($currentUserSid -like 'S-1-12-1-*')
} catch { }

if ($runningAsSystem) {
    Add-CheckResult -Name 'AzureAdPrt' -Verdict 'PASS' `
        -Detail "Not assessable - running as SYSTEM ($currentIdentity), and dsregcmd SSO State reports the calling user's PRT, not the device's. Reported value ($azureAdPrt) is meaningless here. To check: have the signed-in user run 'dsregcmd /status' and read AzureAdPrt under SSO State."
} elseif (-not $isEntraPrincipal) {
    Add-CheckResult -Name 'AzureAdPrt' -Verdict 'PASS' `
        -Detail "Not assessable - running as $currentIdentity (SID $currentUserSid), which is a local or on-prem account, not an Entra identity. Such accounts never hold a PRT, so the reported value ($azureAdPrt) says nothing about device health. Run as the migrated Entra user to assess."
} elseif ($aadJoined -ne 'YES') {
    # The join already FAILed above. A missing PRT is a consequence of that, not an
    # independent finding - do not report the same root cause twice.
    Add-CheckResult -Name 'AzureAdPrt' -Verdict 'PASS' `
        -Detail "Not assessed - device is not Entra joined, so PRT absence is expected and already reported by the AzureAdJoined check."
} elseif ($azureAdPrt -eq 'YES') {
    Add-CheckResult -Name 'AzureAdPrt' -Verdict 'PASS' `
        -Detail "AzureAdPrt=YES for $currentIdentity - user has a valid Primary Refresh Token, SSO to Entra resources is working."
} elseif ($azureAdPrt -eq 'NO') {
    Add-CheckResult -Name 'AzureAdPrt' -Verdict 'WARN' `
        -Detail "AzureAdPrt=NO for $currentIdentity despite the device being Entra joined - this user has no Primary Refresh Token." `
        -Action "SSO to Entra resources will fail and the user may be prompted repeatedly. Check Connectivity-Login below, confirm the account is licensed and not blocked by Conditional Access, then sign out and back in. If it persists, check WamDefaultSet ($wamDefaultSet) and the device certificate."
} else {
    Add-CheckResult -Name 'AzureAdPrt' -Verdict 'PASS' `
        -Detail "AzureAdPrt not reported by dsregcmd (value: $azureAdPrt) - informational, no conclusion drawn."
}

Write-Log ""

# ===========================================================================
# CHECK GROUP 2: Enrollment State and Residual Artifacts
# Reference: Get-AadJoinState collector, MmpcEnrollmentFlag KB root cause
# ===========================================================================

Write-Log "[2/6] Enrollment State and Residual Artifacts"
Write-Log ""

# MmpcEnrollmentFlag: 2 = known blocker (0x80190190). Should be absent or 0 post-cutover.
$enrollRoot   = 'HKLM:\SOFTWARE\Microsoft\Enrollments'
$mmpcFlag     = Get-RegValue -Path $enrollRoot -Name 'MmpcEnrollmentFlag'
if ($null -eq $mmpcFlag) {
    try {
        foreach ($sk in @(Get-ChildItem -Path $enrollRoot -ErrorAction SilentlyContinue)) {
            $v = Get-RegValue -Path $sk.PSPath -Name 'MmpcEnrollmentFlag'
            if ($null -ne $v) { $mmpcFlag = $v; break }
        }
    } catch { }
}
if ($mmpcFlag -eq 2) {
    Add-CheckResult -Name 'MmpcEnrollmentFlag' -Verdict 'FAIL' `
        -Detail "MmpcEnrollmentFlag=2 - known root cause for 0x80190190 join failure." `
        -Action "Clear flag: Remove-ItemProperty HKLM:\SOFTWARE\Microsoft\Enrollments -Name MmpcEnrollmentFlag. Or run Reset-Entra.ps1 and retry join."
} elseif ($null -ne $mmpcFlag -and $mmpcFlag -ne 0) {
    Add-CheckResult -Name 'MmpcEnrollmentFlag' -Verdict 'WARN' `
        -Detail "MmpcEnrollmentFlag=$mmpcFlag (non-standard value, expected absent/0)" `
        -Action "Investigate this value before the next cutover attempt."
} else {
    Add-CheckResult -Name 'MmpcEnrollmentFlag' -Verdict 'PASS' `
        -Detail "MmpcEnrollmentFlag absent or 0 - no 0x80190190 blocker."
}

# Residual MAM enrollments (should have been cleared by Remove-ConflictingEnrollments)
$mamCount = 0
if (Test-Path $enrollRoot) {
    try {
        foreach ($sk in @(Get-ChildItem -Path $enrollRoot -ErrorAction SilentlyContinue)) {
            $etype = Get-RegValue -Path $sk.PSPath -Name 'EnrollmentType'
            $prov  = Get-RegValue -Path $sk.PSPath -Name 'ProviderID'
            if ($etype -eq 5 -or $prov -eq 'MAM SyncML Server') { $mamCount++ }
        }
    } catch { }
}
if ($mamCount -eq 0) {
    Add-CheckResult -Name 'MAM-Enrollments' -Verdict 'PASS' -Detail "No residual MAM enrollments found."
} else {
    Add-CheckResult -Name 'MAM-Enrollments' -Verdict 'WARN' `
        -Detail "Found $mamCount MAM enrollment(s) still present (EnrollmentType=5)." `
        -Action "MAM enrollments should have been removed by Remove-ConflictingEnrollments pre-flight. Remove manually from HKLM:\SOFTWARE\Microsoft\Enrollments."
}

Write-Log ""

# ===========================================================================
# CHECK GROUP 3: Domain Leave Residue
# Reference: Get-DomainLeaveResidue collector, Quest ODMAD cleanup guidance
# ===========================================================================

Write-Log "[3/6] Domain Leave Residue"
Write-Log ""

# GPO tattoo check: on-prem GPO history present but device no longer domain-joined
$gpoHistoryRoot = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Group Policy\History'
$gpoCount       = 0
$gpoDomains     = [System.Collections.Generic.List[string]]::new()

if (-not $partOfDomain -and (Test-Path $gpoHistoryRoot)) {
    try {
        foreach ($k in @(Get-ChildItem -Path $gpoHistoryRoot -Recurse -ErrorAction SilentlyContinue)) {
            $ds = Get-RegValue -Path $k.PSPath -Name 'DSPath'
            $fs = Get-RegValue -Path $k.PSPath -Name 'FileSysPath'
            if ($ds -or $fs) {
                $gpoCount++
                $dom = ''
                if ($ds -and ("$ds" -match '((?:DC=[^,]+,?)+)')) {
                    $parts = ($matches[1] -split ',') | Where-Object { $_ -match '^DC=' }
                    $dom = ($parts | ForEach-Object { $_ -replace '^DC=','' }) -join '.'
                } elseif ($fs -and ("$fs" -match '^\\\\([^\\]+)\\')) {
                    $dom = $matches[1]
                }
                if ($dom -and -not $gpoDomains.Contains($dom)) { [void]$gpoDomains.Add($dom) }
            }
        }
    } catch { }
}

$domainLabel = if ($gpoDomains.Count -gt 0) { ($gpoDomains -join ', ') } else { '' }

if (-not $partOfDomain -and $gpoCount -gt 0) {
    Add-CheckResult -Name 'GPO-Tattoo-Orphan' -Verdict 'WARN' `
        -Detail "On-prem GPO settings tattooed from $domainLabel ($gpoCount polic(ies)) - no longer updating." `
        -Action "Stale GPO registry settings persist. Baseline via Intune/Autopilot policy or clean manually. No immediate blocker but may cause configuration drift."
} elseif ($domainMode) {
    Add-CheckResult -Name 'GPO-Tattoo-Orphan' -Verdict 'PASS' -Detail "Domain-managed by $wmiDomain - GPO applies from the target domain."
} elseif ($partOfDomain) {
    Add-CheckResult -Name 'GPO-Tattoo-Orphan' -Verdict 'WARN' `
        -Detail "Still domain-joined - GPO tattoo check deferred (domain leave must complete first)." `
        -Action "Re-run this check after the domain leave is complete."
} else {
    Add-CheckResult -Name 'GPO-Tattoo-Orphan' -Verdict 'PASS' -Detail "No orphaned GPO tattoo (no GPO history or still domain-managed)."
}

# OnPremTgt / CloudTgt from dsregcmd (Entra Kerberos state)
$onPremTgt = Get-Kv 'OnPremTgt'
$cloudTgt  = Get-Kv 'CloudTgt'
if ($onPremTgt -ne 'unknown' -or $cloudTgt -ne 'unknown') {
    Add-CheckResult -Name 'Entra-Kerberos' -Verdict 'PASS' `
        -Detail "OnPremTgt=$onPremTgt  CloudTgt=$cloudTgt (informational)"
}

Write-Log ""

# ===========================================================================
# CHECK GROUP 4: Stale Identity Artifacts
# Reference: Get-StaleTenantRefs, Get-IdentityProfile, Quest QSG FAQ (black screen)
# Quest ODMAD QSG FAQ TOPIC-2293745: black screen after cutover = IdentityStore cache
# ===========================================================================

Write-Log "[4/6] Stale Identity Artifacts"
Write-Log ""

# Stale MS-Organization-Access device certificate (deviceId mismatch)
$staleCertCount = 0
if ($deviceId -ne 'unknown' -and $deviceId -ne '') {
    try {
        foreach ($c in @(Get-ChildItem -Path 'Cert:\LocalMachine\My' -ErrorAction SilentlyContinue)) {
            if ("$($c.Issuer)" -match 'MS-Organization-Access') {
                $cn = ''
                if ("$($c.Subject)" -match 'CN=([0-9a-fA-F\-]{36})') { $cn = $matches[1] }
                if ($cn -ne '' -and $cn -ine $deviceId) { $staleCertCount++ }
            }
        }
    } catch { }
}
if ($staleCertCount -gt 0) {
    Add-CheckResult -Name 'Stale-Device-Cert' -Verdict 'WARN' `
        -Detail "$staleCertCount MS-Organization-Access cert(s) with non-matching deviceId found." `
        -Action "Remove stale cert(s) from Cert:\LocalMachine\My (keep the one with CN=$deviceId). May appear in Quest Intune/BitLocker Cleanup QSG cleanup phase."
} elseif ($domainMode -and ($deviceId -eq 'unknown' -or $deviceId -eq '')) {
    Add-CheckResult -Name 'Stale-Device-Cert' -Verdict 'PASS' -Detail 'Not applicable until the device is hybrid joined (no DeviceId yet).'
} elseif ($deviceId -eq 'unknown' -or $deviceId -eq '') {
    Add-CheckResult -Name 'Stale-Device-Cert' -Verdict 'WARN' `
        -Detail "Cannot check - DeviceId unknown from dsregcmd (AzureAdJoined may be NO)." `
        -Action "Resolve the join state first, then re-check certificates."
} else {
    Add-CheckResult -Name 'Stale-Device-Cert' -Verdict 'PASS' -Detail "No stale MS-Organization-Access certificates found."
}

# IdentityStore cache - only flag SIDs from foreign domains/machines
# Quest ODMAD Entra-Joined Devices QSG FAQ TOPIC-2293745: black screen on first logon
# after cutover is caused by source-domain user SIDs in the cache, not SYSTEM entries.
# SYSTEM (S-1-5-18) and other well-known SIDs rebuild immediately after the cache is cleared
# and are harmless. Only flag S-1-5-21-* SIDs that belong to a DIFFERENT machine/domain.
$idStoreRoot = 'HKLM:\SOFTWARE\Microsoft\IdentityStore\Cache'
$staleCacheSids = [System.Collections.Generic.List[string]]::new()
$systemOnlySids = @('S-1-5-18', 'S-1-5-19', 'S-1-5-20')

# Determine local machine SID prefix to exclude local-account entries
$machineSidPrefix = $null
try {
    $localAcct = Get-WmiObject -Class Win32_UserAccount `
        -Filter "LocalAccount=True AND SID LIKE 'S-1-5-21-%'" `
        -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($localAcct) {
        $machineSidPrefix = $localAcct.SID -replace '-\d+$', ''
    }
} catch { }

if (Test-Path $idStoreRoot) {
    try {
        foreach ($sk in @(Get-ChildItem -Path $idStoreRoot -ErrorAction SilentlyContinue)) {
            $sid = $sk.PSChildName
            if ($systemOnlySids -contains $sid) { continue }
            # Trailing '-' so a domain prefix that merely starts with the same
            # characters as the machine prefix is not silently excluded.
            if ($machineSidPrefix -and $sid.StartsWith($machineSidPrefix + '-')) { continue }
            if ($sid -like 'S-1-5-21-*') {
                [void]$staleCacheSids.Add($sid)
            }
        }
    } catch { }
}

# Has a migrated (Entra) user actually signed in yet? Entra user profiles are
# keyed by an S-1-12-1-* SID in ProfileList. This is what makes the check below
# state-aware instead of an always-fires reminder:
#
#   No Entra profile yet  -> source SIDs in the cache are the EXPECTED pre-logon
#                            state on any device that ever had domain users.
#                            Reporting that as WARN on every machine buries the
#                            real failures in noise.
#   Entra profile present -> a migrated user has signed in and stale SIDs are
#                            STILL cached. That is the genuinely dangerous state:
#                            the black screen has either occurred or will recur.
$entraProfileSids = [System.Collections.Generic.List[string]]::new()
$plRootForCache   = 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\ProfileList'
if (Test-Path $plRootForCache) {
    try {
        foreach ($sk in @(Get-ChildItem -Path $plRootForCache -ErrorAction SilentlyContinue)) {
            if ($sk.PSChildName -like 'S-1-12-1-*') { [void]$entraProfileSids.Add($sk.PSChildName) }
        }
    } catch { }
}
$targetUserHasLoggedIn = ($entraProfileSids.Count -gt 0)

if ($staleCacheSids.Count -eq 0) {
    Add-CheckResult -Name 'IdentityStore-Cache' -Verdict 'PASS' `
        -Detail "No foreign-domain SIDs in IdentityStore cache (SYSTEM entries are normal and harmless)."
} elseif (-not $machineSidPrefix) {
    # The local machine SID prefix could not be determined, so local account SIDs
    # were NOT excluded above and may be misclassified as foreign. Do not WARN on
    # data we know is unreliable - say the check could not be trusted instead.
    Add-CheckResult -Name 'IdentityStore-Cache' -Verdict 'PASS' `
        -Detail "Not assessed reliably - could not determine the local machine SID prefix (Win32_UserAccount query returned nothing), so local account SIDs cannot be distinguished from source-domain ones. Raw S-1-5-21 entries found: $($staleCacheSids.Count)."
} elseif ($targetUserHasLoggedIn) {
    # Wording is deliberately factual. An S-1-12-1-* profile key proves an Entra
    # profile EXISTS - it does not prove the migrated user interactively signed in.
    # The key can predate the cutover (IT admin cloud account, kiosk account,
    # Autopilot pre-provisioning) or be written by the remap tooling at cutover
    # time. Claiming more than the evidence supports is how a check loses trust.
    Add-CheckResult -Name 'IdentityStore-Cache' -Verdict 'WARN' `
        -Detail "$($entraProfileSids.Count) Entra profile(s) exist on this device AND $($staleCacheSids.Count) source-domain SID(s) are still cached: $($staleCacheSids -join ', ')." `
        -Action "Per Quest ODMAD QSG TOPIC-2293745: run Repair-IdentityStoreCache.ps1. If a migrated user has already signed in, black screen / taskbar flicker may have occurred and can recur on the next sign-in."
} else {
    # Verdict must stay PASS/WARN/FAIL - the summary reader parses those three and
    # Add-CheckResult suppresses the Action line on PASS, so the guidance goes in
    # Detail or it disappears from the report entirely.
    Add-CheckResult -Name 'IdentityStore-Cache' -Verdict 'PASS' `
        -Detail "$($staleCacheSids.Count) source-domain SID(s) cached, no migrated user signed in yet - expected pre-logon state, not a fault. Clear via Repair-IdentityStoreCache.ps1 before first target-user logon. Cached: $($staleCacheSids -join ', ')"
}

# Profile .bak SID check (Quest QSG: verify profile is same as source user - TOPIC-2311203 step 3)
$profileListRoot = 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\ProfileList'
$bakSids         = [System.Collections.Generic.List[string]]::new()
$orphanProfiles  = [System.Collections.Generic.List[string]]::new()
if (Test-Path $profileListRoot) {
    try {
        foreach ($sk in @(Get-ChildItem -Path $profileListRoot -ErrorAction SilentlyContinue)) {
            $sid = $sk.PSChildName
            if ($sid -match '\.bak$') {
                [void]$bakSids.Add($sid)
            } else {
                $pip = Get-RegValue -Path $sk.PSPath -Name 'ProfileImagePath'
                if ($pip -and -not (Test-Path -LiteralPath "$pip")) {
                    [void]$orphanProfiles.Add($sid)
                }
            }
        }
    } catch { }
}

if ($bakSids.Count -gt 0) {
    Add-CheckResult -Name 'Profile-BakSid' -Verdict 'WARN' `
        -Detail "Found $($bakSids.Count) .bak SID(s) in ProfileList - profile was not cleanly remapped." `
        -Action "Quest ODMAD ReACL/DUA should remap the profile. If .bak persists, resolve manually: rename SID in ProfileList so the migrated user gets the correct profile."
} else {
    Add-CheckResult -Name 'Profile-BakSid' -Verdict 'PASS' -Detail "No .bak SIDs in ProfileList."
}

if ($orphanProfiles.Count -gt 0) {
    Add-CheckResult -Name 'Profile-Orphan' -Verdict 'WARN' `
        -Detail "Found $($orphanProfiles.Count) ProfileList entry(ies) with no matching folder on disk." `
        -Action "Stale profile registration. Verify the profile path; clean up the orphan if stale."
} else {
    Add-CheckResult -Name 'Profile-Orphan' -Verdict 'PASS' -Detail "No orphaned ProfileList entries."
}

# Autopilot preload flap check (Quest QSG FAQ: device joined then removed)
# Quest: if a pre-staged Autopilot profile points to a DIFFERENT tenant, it flaps the join (0x801c03f2)
$apAssignedTenant = ''
$apCacheFiles = @(
    (Join-Path $env:WINDIR 'ServiceState\wmansvc\AutopilotDDSZTDFile.json'),
    (Join-Path $env:WINDIR 'Provisioning\Autopilot\AutopilotDDSZTDFile.json')
)
foreach ($f in $apCacheFiles) {
    if (Test-Path -LiteralPath $f) {
        try {
            $j = (Get-Content -LiteralPath $f -Raw -ErrorAction Stop) | ConvertFrom-Json
            $jt = $null
            if ($j.PSObject.Properties.Name -contains 'CloudAssignedTenantId') { $jt = $j.CloudAssignedTenantId }
            elseif ($j.PSObject.Properties.Name -contains 'CloudAssignedTenantDomain') { $jt = $j.CloudAssignedTenantDomain }
            if ($jt) { $apAssignedTenant = "$jt"; break }
        } catch { }
    }
}

if ($apAssignedTenant -ne '') {
    $apMatch = ($tenantId -ne 'unknown' -and $tenantId -ne '' -and ($apAssignedTenant -ieq $tenantId -or $apAssignedTenant -ieq $tenantName))
    if ($apMatch) {
        Add-CheckResult -Name 'Autopilot-Cache' -Verdict 'PASS' `
            -Detail "Autopilot profile cached for the CURRENT tenant ($apAssignedTenant) - benign."
    } else {
        Add-CheckResult -Name 'Autopilot-Cache' -Verdict 'WARN' `
            -Detail "Autopilot profile cached for a DIFFERENT tenant ($apAssignedTenant) - 0x801c03f2 risk." `
            -Action "Per Quest: delete ODMAD-Cutover-tagged device object in Entra before any re-join attempt. Never pre-stage target Autopilot hashes on in-place Quest cutovers."
    }
} else {
    Add-CheckResult -Name 'Autopilot-Cache' -Verdict 'PASS' -Detail "No assigned Autopilot profile cached."
}

Write-Log ""

# ===========================================================================
# CHECK GROUP 5: BitLocker
# Reference: Quest ODMAD Intune, Autopilot and BitLocker Cleanup Quick Start Guide
# Get-BitLockerState collector: OsVolumeRisk, EscrowEvidence
# ===========================================================================

Write-Log "[5/6] BitLocker State"
if ($IntuneManagesBitLocker) {
    Write-Log "  [INFO] IntuneManagesBitLocker=true - BitLocker checks suppressed."
    Write-Log "         Intune configuration profile will handle resume, key protectors,"
    Write-Log "         and escrow via MDM channel. Verify in Entra portal after first sync."
    Add-CheckResult -Name 'BitLocker-Intune' -Verdict 'PASS' `
        -Detail "Intune manages BitLocker for this engagement. Policy will apply on next MDM sync." `
        -Action "Verify escrow in Entra portal: Devices -> machine -> BitLocker keys tab after sync."
} else {
Write-Log ""

$blStatus       = 'unknown'
$blProtectors   = @()
$hasRecoveryPw  = $false
$blSuspended    = $false

# Try Get-BitLockerVolume (available on Win10/11 with BitLocker feature, PS5.1+)
try {
    $blVol = Get-BitLockerVolume -MountPoint $env:SystemDrive -ErrorAction Stop
    $blStatus = "$($blVol.VolumeStatus)"
    $blSuspended = ($blVol.ProtectionStatus -eq 'Off')
    $blProtectors = @($blVol.KeyProtector)
    $hasRecoveryPw = ($blProtectors | Where-Object { $_.KeyProtectorType -eq 'RecoveryPassword' }).Count -gt 0
} catch {
    # Fallback: manage-bde status parsing
    try {
        $mbde = & manage-bde.exe -status $env:SystemDrive 2>$null
        if ($mbde) {
            $blStatus = ($mbde | Where-Object { $_ -match 'Conversion Status' } | Select-Object -First 1)
            $blStatus = if ($blStatus) { ($blStatus -replace '.*:\s*','').Trim() } else { 'unknown' }
            $isSuspended = ($mbde | Where-Object { $_ -match 'Protection\s+Status.*Off' }).Count -gt 0
            $blSuspended = $isSuspended
            $hasRecoveryPw = ($mbde | Where-Object { $_ -match 'Numerical Password' }).Count -gt 0
        }
    } catch { }
}

$isEncrypted = $blStatus -match 'FullyEncrypted|EncryptionInProgress|EncryptedWithXtsAes'

if (-not $isEncrypted -and $blStatus -ne 'unknown') {
    Add-CheckResult -Name 'BitLocker-Encrypted' -Verdict 'PASS' `
        -Detail "OS volume not encrypted ($blStatus) - no BitLocker escrow required."
} elseif ($blStatus -eq 'unknown') {
    Add-CheckResult -Name 'BitLocker-Encrypted' -Verdict 'WARN' `
        -Detail "Could not determine BitLocker status (manage-bde and Get-BitLockerVolume unavailable)." `
        -Action "Verify BitLocker status manually: manage-bde -status C:"
} elseif ($isEncrypted -and -not $hasRecoveryPw) {
    Add-CheckResult -Name 'BitLocker-NoRecoveryKey' -Verdict 'FAIL' `
        -Detail "OS volume ENCRYPTED with NO RecoveryPassword protector - lockout risk." `
        -Action "Add a recovery password: manage-bde -protectors -add -RecoveryPassword $env:SystemDrive, then escrow to Entra: BackupToAAD-BitLockerKeyProtector."
} else {
    Add-CheckResult -Name 'BitLocker-Encrypted' -Verdict 'PASS' `
        -Detail "OS volume encrypted with RecoveryPassword protector present."
}

if ($isEncrypted -and $blSuspended) {
    Add-CheckResult -Name 'BitLocker-Suspended' -Verdict 'WARN' `
        -Detail "BitLocker protection is suspended (off) on the OS volume." `
        -Action "Resume protection: manage-bde -protectors -enable $env:SystemDrive. May occur if Intune device object was deleted during cutover."
}

# BitLocker escrow evidence: Quest BackupBitlockerKeyToADD log + BitlockerBackupToEntraID scheduled task
$escrowLogPath  = "$env:WINDIR\Logs\BackupBitlockerKeyToADD.log"
$escrowTaskName = 'BitlockerBackupToEntraID'
$escrowEvidence = 'no-evidence'

if (Test-Path -LiteralPath $escrowLogPath) {
    try {
        $logLines = @(Get-Content -LiteralPath $escrowLogPath -ErrorAction Stop | Select-Object -Last 20)
        if ($logLines | Where-Object { $_ -match 'Success|succeeded|backed up|complete' }) {
            $escrowEvidence = 'confirmed'
        } elseif ($logLines | Where-Object { $_ -match 'fail|error|0x' }) {
            $escrowEvidence = 'failed'
        } else {
            $escrowEvidence = 'log-present'
        }
    } catch { }
}

$taskPresent = $false
try {
    $taskPresent = ($null -ne (Get-ScheduledTask -TaskName $escrowTaskName -ErrorAction Stop))
} catch { }

if ($taskPresent -and $escrowEvidence -ne 'confirmed') {
    $escrowEvidence = 'pending'
}

# Domain-to-domain: Backup-BitLockerKeyToTarget.ps1 writes Marco-BitLockerEscrow.log. A PASS line for a
# protector that is still on the volume confirms AD/Entra escrow.
$marcoEscrowLog = Join-Path $env:WINDIR 'Logs\Marco-BitLockerEscrow.log'
$marcoEscrowOk = $false; $marcoEscrowFail = $false
if (Test-Path -LiteralPath $marcoEscrowLog) {
    try {
        $mLines = @(Get-Content -LiteralPath $marcoEscrowLog -Tail 200 -ErrorAction Stop)
        $curIds = @()
        try { $curIds = @((Get-BitLockerVolume -MountPoint $env:SystemDrive -ErrorAction Stop).KeyProtector | Where-Object { $_.KeyProtectorType -eq 'RecoveryPassword' } | ForEach-Object { $_.KeyProtectorId }) } catch { }
        foreach ($id in $curIds) {
            if ($mLines -match ([regex]::Escape("escrow OK for $id"))) { $marcoEscrowOk = $true }
        }
        $marcoEscrowFailLine = ''
        if (-not $marcoEscrowOk -and ($mLines -match '\[FAIL\].*escrow failed')) { $marcoEscrowFail = $true; $marcoEscrowFailLine = (@($mLines -match '\[FAIL\]') | Select-Object -Last 1) -replace '^\S+\s+\[FAIL\]\s*', '' }
    } catch { }
}
if ($marcoEscrowOk) { $escrowEvidence = 'confirmed-marco' }
elseif ($marcoEscrowFail -and $escrowEvidence -ne 'confirmed') { $escrowEvidence = 'failed-marco' }

if ($isEncrypted) {
    switch ($escrowEvidence) {
        'confirmed-marco' {
            Add-CheckResult -Name 'BitLocker-Escrow' -Verdict 'PASS' `
                -Detail "BitLocker recovery key escrow confirmed by Backup-BitLockerKeyToTarget (Marco-BitLockerEscrow.log)."
        }
        'failed-marco' {
            Add-CheckResult -Name 'BitLocker-Escrow' -Verdict 'FAIL' `
                -Detail "Backup-BitLockerKeyToTarget reported an escrow FAILURE: $($marcoEscrowFailLine.Substring(0, [Math]::Min(220, $marcoEscrowFailLine.Length)))" `
                -Action '0x8031005A / policy does not permit = target GPO does not allow AD backup for this OU (enable "Store BitLocker recovery information in AD DS"). No DC reachable = re-run on-site or on VPN.'
        }
        'confirmed' {
            Add-CheckResult -Name 'BitLocker-Escrow' -Verdict 'PASS' `
                -Detail "BitLocker key escrow to Entra confirmed (BackupBitlockerKeyToADD.log shows success)."
        }
        'failed' {
            Add-CheckResult -Name 'BitLocker-Escrow' -Verdict 'FAIL' `
                -Detail "BitLocker escrow log shows FAILURE - recovery key may not be in the target Entra tenant." `
                -Action "Re-trigger escrow at next user logon, or escrow manually: BackupToAAD-BitLockerKeyProtector."
        }
        'pending' {
            Add-CheckResult -Name 'BitLocker-Escrow' -Verdict 'WARN' `
                -Detail "BitlockerBackupToEntraID scheduled task still present - escrow pending first target-user logon." `
                -Action "Have the target user log in to trigger the escrow task. Confirm it self-cleans after success."
        }
        'no-evidence' {
            if ($domainMode) {
                Add-CheckResult -Name 'BitLocker-Escrow' -Verdict 'WARN' `
                    -Detail "Domain-to-domain cutover: recovery key escrow to $TargetAdDomain AD / target Entra not confirmed from the device." `
                    -Action 'Confirm the key on the computer object in target AD (BitLocker Recovery tab) or the target Entra device after hybrid join. If absent: manage-bde -protectors -adbackup C: -id <RecoveryPasswordId>.'
                break
            }
            Add-CheckResult -Name 'BitLocker-Escrow' -Verdict 'WARN' `
                -Detail "No escrow log or task found. Cannot confirm key was escrowed to the target Entra tenant." `
                -Action "Verify recovery key exists on the device object in the TARGET Entra portal. If absent, escrow manually."
        }
        default {
            Add-CheckResult -Name 'BitLocker-Escrow' -Verdict 'WARN' `
                -Detail "Escrow log present but result indeterminate ($escrowEvidence)." `
                -Action "Check $escrowLogPath manually to confirm success or failure."
        }
    }
}

} # end if -not $IntuneManagesBitLocker

Write-Log ""

# ===========================================================================
# CHECK GROUP 6: Network and Clock
# Reference: Get-Connectivity collector - endpoints required for Entra auth
# ===========================================================================

Write-Log "[6/6] Network and Clock"
Write-Log ""

# Connectivity: login.microsoftonline.com:443 must be reachable post-join
$loginEndpoint   = 'login.microsoftonline.com'
$loginReachable  = $false
try {
    $tcp = [System.Net.Sockets.TcpClient]::new()
    $ar  = $tcp.BeginConnect($loginEndpoint, 443, $null, $null)
    $ok  = $ar.AsyncWaitHandle.WaitOne(3000, $false)
    if ($ok -and $tcp.Connected) { $loginReachable = $true }
    $tcp.Close()
} catch { }

if ($loginReachable) {
    Add-CheckResult -Name 'Connectivity-Login' -Verdict 'PASS' `
        -Detail "login.microsoftonline.com:443 reachable."
} else {
    Add-CheckResult -Name 'Connectivity-Login' -Verdict 'WARN' `
        -Detail "login.microsoftonline.com:443 NOT reachable within 3 seconds." `
        -Action "Check network/proxy/firewall. Device cannot authenticate to Entra without this endpoint. May explain a failed PRT or sign-in failure on first logon."
}

# Clock skew: >300 seconds (5 min) breaks Kerberos and token validation
$skewSeconds = $null
try {
    $w32 = & w32tm.exe /query /status 2>$null
    if ($w32) {
        $offsetLine = $w32 | Where-Object { $_ -match '^Last Successful.*:|^Source:|Offset' } | Select-Object -Last 1
        if ($offsetLine -and $offsetLine -match '([-+]?\d+[\.,]\d+)s') {
            $skewSeconds = [Math]::Abs([double]($matches[1] -replace ',', '.'))
        }
    }
} catch { }

if ($null -eq $skewSeconds) {
    Add-CheckResult -Name 'Clock-Skew' -Verdict 'PASS' `
        -Detail "Clock skew check inconclusive (w32tm output not parseable) - informational."
} elseif ($skewSeconds -gt 300) {
    Add-CheckResult -Name 'Clock-Skew' -Verdict 'WARN' `
        -Detail "Clock skew is approximately $([Math]::Round($skewSeconds,1)) seconds (>300s threshold)." `
        -Action "Resync time: w32tm /resync /force. Excessive skew breaks token validation and Kerberos auth."
} else {
    Add-CheckResult -Name 'Clock-Skew' -Verdict 'PASS' `
        -Detail "Clock skew approximately $([Math]::Round($skewSeconds,1)) seconds (within 5-minute threshold)."
}

Write-Log ""

# ===========================================================================
# Summary
# ===========================================================================

Write-Log "===================================================================="
Write-Log " SUMMARY  Host: $env:COMPUTERNAME"
Write-Log " $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')"
Write-Log ""

$totalChecks = $passCount + $warnCount + $failCount
Write-Log ("  PASS: {0,3}   WARN: {1,3}   FAIL: {2,3}   Total: {3,3}" -f $passCount, $warnCount, $failCount, $totalChecks)
Write-Log ""

if ($failCount -gt 0) {
    Write-Log " OVERALL: ACTION REQUIRED - $failCount check(s) need resolution before closing out."
    $checkResults | Where-Object { $_.Verdict -eq 'FAIL' } | ForEach-Object {
        Write-Log "   FAIL -> $($_.Name): $($_.Detail)"
        if ($_.Action) { Write-Log "           -> $($_.Action)" }
    }
} elseif ($warnCount -gt 0) {
    Write-Log " OVERALL: REVIEW RECOMMENDED - $warnCount warning(s) flagged for follow-up."
} else {
    Write-Log " OVERALL: CLEAN - No issues detected. Cutover appears healthy."
}

Write-Log ""
if ($TargetAdDomain) { Write-Log " Mode              : Domain-to-domain (target $TargetAdDomain, $domainModeSource)  Current domain: $(if ($partOfDomain) { $wmiDomain } else { 'none' })" }
Write-Log " Entra Join State  : AzureAdJoined=$aadJoined  DomainJoined=$domJoined"
Write-Log " Target Tenant     : $tenantName ($tenantId)"
Write-Log " DeviceId (Entra)  : $deviceId"
Write-Log ""
Write-Log " Reference: Quest ODMAD Entra-Joined Devices QSG TOPIC-2311203"
Write-Log " For full diagnostics on failed machines: run Get-CutoverState.ps1 (SinceHours 12)"
Write-Log "===================================================================="
# ===========================================================================
# Local copy - written BEFORE the upload and OUTSIDE the token guard.
# The ODM custom action stdout is otherwise the only record of this run, so if
# the PAT is dead or the network blips this file is the evidence you collect
# off the box. Never let a reporting failure destroy the report.
# ===========================================================================

try {
    $localLogDir  = Join-Path $env:ProgramData 'Marco\ODMAD'
    $localLogPath = Join-Path $localLogDir "PostCutoverHealth_${env:COMPUTERNAME}_${runTimestamp}.txt"
    if (-not (Test-Path -LiteralPath $localLogDir)) {
        New-Item -Path $localLogDir -ItemType Directory -Force -ErrorAction Stop | Out-Null
    }
    # UTF8 without BOM - byte-identical to what the upload sends, so the local
    # copy and the GitHub copy never diverge. Set-Content -Encoding ASCII would
    # silently substitute '?' for localized error text or non-ASCII tenant names,
    # and PS 5.1's -Encoding UTF8 would prepend a BOM.
    $utf8NoBom = [System.Text.UTF8Encoding]::new($false)
    [System.IO.File]::WriteAllText($localLogPath, ($logBuffer.ToString()), $utf8NoBom)
    Write-Output "Local copy saved: $localLogPath"
} catch {
    Write-Output "Local copy FAILED: $($_.Exception.Message)"
    Write-Output "(Log content is still in the ODM task output above.)"
}


# ===========================================================================
# GitHub log upload
# ===========================================================================

if ($GitHubToken) {
    Write-Output ""
    Write-Output "Uploading log to $RepoOwner/$RepoName/logs/ ..."

    try {
        [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

        $logFileName = "logs/PostCutoverHealth_${env:COMPUTERNAME}_${runTimestamp}.txt"
        $apiUrl      = "https://api.github.com/repos/$RepoOwner/$RepoName/contents/$logFileName"
        $encoded     = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($logBuffer.ToString()))

        $headers = @{
            'Authorization'        = "Bearer $GitHubToken"
            'Accept'               = 'application/vnd.github+json'
            'X-GitHub-Api-Version' = '2022-11-28'
            'User-Agent'           = 'Marco-ODMAD-Toolkit'
        }

        $body = @{
            message = "Post-cutover health: $env:COMPUTERNAME ($runTimestamp) PASS=$passCount WARN=$warnCount FAIL=$failCount"
            content = $encoded
            branch  = $Branch
        } | ConvertTo-Json -Depth 3

        $response = Invoke-RestMethod -Uri $apiUrl -Method Put `
            -Headers $headers -Body $body `
            -ContentType 'application/json' -ErrorAction Stop

        $shortSha = $response.commit.sha.Substring(0, 8)
        Write-Output "LOG UPLOAD OK  -> $logFileName  (commit: $shortSha)"
        Write-Output "Review all machines: https://github.com/$RepoOwner/$RepoName/tree/$Branch/logs"
    } catch {
        Write-Output "LOG UPLOAD FAILED: $($_.Exception.Message)"
        Write-Output "(Check token or network - ODM task log still captures the output above.)"
    }
} else {
    Write-Output ""
    Write-Output "(Log upload skipped - set GitHubToken in config block to enable.)"
}

# Always exit 0 - this is a read-only health check and must not abort any subsequent ODM step.
exit 0
