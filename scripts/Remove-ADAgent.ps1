#Requires -Version 5.1
<#
.SYNOPSIS
    Removes the Quest ODMAD Active Directory (device) Agent and/or the On Demand Migration
    Desktop Update Agent (DUA) from this device. Project-closeout tool: no Quest agent should
    be left on client devices. Works from client RMM, Marco RMM, locally, or as an ODMAD
    custom action ("Remove Quest Agents").

.DESCRIPTION
    NO param()/[CmdletBinding()] block, by design: ODM invokes custom actions with its own named
    arguments, and a param block makes the action fail before it starts. Options are read from
    $args instead, so the same file works everywhere:

        .\Remove-ADAgent.ps1                      preview only (default) - changes nothing
        .\Remove-ADAgent.ps1 -Apply               remove both agents
        .\Remove-ADAgent.ps1 -Apply -Agent DUA    remove only one: Both (default) | ODMAD | DUA
        -Agent X    Both (default: ODMAD+DUA) | ODMAD | DUA | ScreenConnect | All
        -ScHost H   relay host a ScreenConnect client must point at to be removed (default webconnect.marconet.com)
        -Force      proceed even if a name pattern matches more than one program (otherwise exit 2)
        -NoDefer    never defer the ODMAD uninstall (see below)

    WHY THE ODMAD UNINSTALL IS DEFERRED INSIDE AN ODM ACTION
    A custom action runs under the ODMAD agent itself. Uninstalling the agent stops the service
    that is running the task, so the task could be killed half way (registry deleted, MSI still
    installed) and ODM would never get a result. When this runs from an ODM action
    (ODMAD_CLIENT is set by the bootstrap) with -Apply, the DUA is removed inline and the ODMAD
    uninstall is handed to a one-time SYSTEM scheduled task (Marco-RemoveQuestAgent) that starts
    ~2 minutes later, outside the agent, and deletes itself when finished. The action reports
    "scheduled"; the result is in the log. From RMM or a console there is no deferral.

    ODMAD removal follows Quest's documented order: stop the service, delete
    HKLM\SOFTWARE\Quest\Agent (both hives), then uninstall the MSI by ProductCode. The registry
    key is deleted for ODMAD only. A missing agent is a no-op (idempotent).

    RUN ORDER AT PROJECT CLOSEOUT: ODMAD Cleanup / Cleanup Share jobs Completed (they remove the
    source SIDs; they do NOT remove the agent) -> this script -> Invoke-ProjectCloseoutCleanup.ps1
    for the Entra/Quest tenant objects.

.NOTES
    v1.4 2026-12-30: run summary + GitHub upload. Every exit path writes a RESULT line (first line of the upload) and uploads the log to
                     patloner/odm-reports/logs/ using $env:ODMAD_GH_TOKEN (ODM Global Variable via the bootstrap). Local log always kept.
                     The deferred ODMAD task receives the token transiently on its command line (task is deleted when it finishes).
    v1.3 2026-12-30: -Agent ScreenConnect|All - removes ScreenConnect clients installed from Marco's web link (only those whose service
                     points at webconnect.marconet.com). Do NOT run it from inside a ScreenConnect session: the session drops mid-uninstall.
    v1.2 2026-12-30: no-param/$args, ODM action support with deferred ODMAD uninstall.
    v1.1 2026-12-30: DUA support, per-agent discovery, post-removal verify.
    Marco Technologies - ODMAD toolkit. Run elevated (SYSTEM is fine). Windows PowerShell 5.1. ASCII only.
    Exit codes: 0 success/no-op/scheduled, 1 error or agent still present, 2 ambiguous match (needs -Force).
    Log: C:\ProgramData\Marco\Logs\Remove-ADAgent_*.log  (+ GitHub odm-reports/logs/Remove-ADAgent_<host>_<ts>_<Mode>.txt when ODMAD_GH_TOKEN is set)
    ODM custom actions always exit 0 from the bootstrap - read the task output for the real result.
#>

# ---------- options (from $args - no param block) ----------
$Apply = $false; $Force = $false; $NoDefer = $false; $Agent = 'Both'; $ScHost = 'webconnect.marconet.com'
for ($i = 0; $i -lt $args.Count; $i++) {
    switch -regex ([string]$args[$i]) {
        '^-Apply$'   { $Apply = $true }
        '^-Force$'   { $Force = $true }
        '^-NoDefer$' { $NoDefer = $true }
        '^-Agent$'   { $i++; if ($i -lt $args.Count) { $Agent = [string]$args[$i] } }
        '^-ScHost$'  { $i++; if ($i -lt $args.Count) { $ScHost = [string]$args[$i] } }
    }
}

$AgentNamePattern   = 'On Demand Migration for Active Directory|Active Directory Agent'
$ServiceNamePattern = 'On Demand Migration for Active Directory|Active Directory Agent|Quest On Demand'
$DuaNamePattern     = 'Desktop Update Agent'
$DuaServicePattern  = 'Desktop Update'
$RegistryKeys       = @('HKLM:\SOFTWARE\Quest\Agent', 'HKLM:\SOFTWARE\WOW6432Node\Quest\Agent')
$LogPath            = 'C:\ProgramData\Marco\Logs'
$DeferTaskName      = 'Marco-RemoveQuestAgent'
$ErrorActionPreference = 'Stop'

# ---------- logging ----------
$script:Buf = New-Object System.Text.StringBuilder
$script:Summary = [ordered]@{}
$script:RunStamp = Get-Date -Format 'yyyyMMdd_HHmmss'
$RepoOwner = 'patloner'; $RepoName = 'odm-reports'; $Branch = 'main'
try { if (-not (Test-Path $LogPath)) { New-Item -ItemType Directory -Force -Path $LogPath | Out-Null } } catch {}
$script:LogFile = Join-Path $LogPath ('Remove-ADAgent_{0}.log' -f (Get-Date -Format 'yyyyMMdd_HHmmss'))
function Write-Log {
    param([string]$Message, [string]$Level = 'INFO')
    $line = '{0} [{1}] {2}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Level, $Message
    Write-Host $line
    [void]$script:Buf.AppendLine($line)
    try { Add-Content -Path $script:LogFile -Value $line -ErrorAction SilentlyContinue } catch {}
}

function Complete-Run {
    param([int]$Code, [string]$Result)
    $mode = if ($Apply) { 'Apply' } else { 'Preview' }
    $agents = (($script:Summary.GetEnumerator() | ForEach-Object { '{0}={1}' -f $_.Key, $_.Value }) -join '; ')
    if (-not $agents) { $agents = '(none evaluated)' }
    $client = if ($env:ODMAD_CLIENT) { $env:ODMAD_CLIENT } else { '-' }
    $summary = 'RESULT: {0} | Mode={1} | Agent={2} | Host={3} | Client={4} | Exit={5} | {6}' -f $Result, $mode, $Agent, $env:COMPUTERNAME, $client, $Code, $agents
    $lvl = if ($Code -ne 0) { 'ERROR' } else { 'INFO' }
    Write-Log $summary $lvl
    Write-Host ('Local log: {0}' -f $script:LogFile)
    $tok = $env:ODMAD_GH_TOKEN
    if ($tok) {
        try {
            [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
            $name = 'logs/Remove-ADAgent_{0}_{1}_{2}.txt' -f $env:COMPUTERNAME, $script:RunStamp, $mode
            $url  = 'https://api.github.com/repos/{0}/{1}/contents/{2}' -f $RepoOwner, $RepoName, $name
            $text = $summary + "`r`n`r`n" + $script:Buf.ToString()
            $msg  = 'Remove-ADAgent: {0} ({1}) {2} {3} Client={4} {5}' -f $env:COMPUTERNAME, $script:RunStamp, $Result, $mode, $client, $agents
            if ($msg.Length -gt 250) { $msg = $msg.Substring(0, 250) }
            $hdr = @{ 'Authorization' = "Bearer $tok"; 'Accept' = 'application/vnd.github+json'; 'X-GitHub-Api-Version' = '2022-11-28'; 'User-Agent' = 'Marco-ODMAD-Toolkit' }
            $body = @{ message = $msg; content = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($text)); branch = $Branch } | ConvertTo-Json -Depth 3
            $r = Invoke-RestMethod -Uri $url -Method Put -Headers $hdr -Body $body -ContentType 'application/json' -ErrorAction Stop
            Write-Host ('LOG UPLOAD OK  -> {0} (commit {1})' -f $name, $r.commit.sha.Substring(0, 8))
        } catch { Write-Host ('LOG UPLOAD FAILED: {0} (local log is still on the device)' -f $_.Exception.Message) }
    } else { Write-Host '(Log upload skipped - ODMAD_GH_TOKEN not set; local log only.)' }
    exit $Code
}

if ($Agent -notin @('Both', 'ODMAD', 'DUA', 'ScreenConnect', 'All')) { Write-Log ('Invalid -Agent value: {0} (use Both, ODMAD, DUA, ScreenConnect or All)' -f $Agent) 'ERROR'; Complete-Run 1 'INVALID_ARGS' }

$uninstallHives = @('HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*',
                    'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*')
function Get-Installed([string]$Pattern) {
    @(Get-ItemProperty $uninstallHives -ErrorAction SilentlyContinue |
        Where-Object { $_.DisplayName -match $Pattern } |
        Select-Object DisplayName, DisplayVersion, PSChildName)
}

$underOdm = [bool]$env:ODMAD_CLIENT        # set by Bootstrap-OdmadAction.ps1 => running inside an ODM custom action
Write-Log ('Remove-ADAgent v1.4 starting. Agent={0} Apply={1} Force={2} NoDefer={3} UnderOdm={4} Host={5}' -f $Agent, $Apply, $Force, $NoDefer, $underOdm, $env:COMPUTERNAME)

# ---------- build the work list ----------
$targets = @()
if ($Agent -in 'Both', 'All', 'ODMAD') { $targets += [pscustomobject]@{ Label = 'ODMAD'; NamePattern = $AgentNamePattern; SvcPattern = $ServiceNamePattern; DeleteKeys = $true } }
if ($Agent -in 'Both', 'All', 'DUA')   { $targets += [pscustomobject]@{ Label = 'DUA';   NamePattern = $DuaNamePattern;   SvcPattern = $DuaServicePattern;  DeleteKeys = $false } }
if ($Agent -in 'All', 'ScreenConnect') { $targets += [pscustomobject]@{ Label = 'ScreenConnect'; NamePattern = '^ScreenConnect Client'; SvcPattern = '^ScreenConnect Client'; DeleteKeys = $false } }

$plan = @()
foreach ($t in $targets) {
    $found = Get-Installed $t.NamePattern
    if (-not $found) { Write-Log ('[{0}] Not installed. Nothing to remove (idempotent no-op).' -f $t.Label); $script:Summary[$t.Label] = 'NotInstalled'; continue }
    Write-Log ('[{0}] Matched {1} program(s):' -f $t.Label, $found.Count)
    foreach ($f in $found) { Write-Log ('  - {0} {1}  ProductCode={2}' -f $f.DisplayName, $f.DisplayVersion, $f.PSChildName) }
    if ($found.Count -gt 1 -and -not $Force) {
        Write-Log ('[{0}] Multiple matches. Refusing to act without -Force. Tighten the name pattern.' -f $t.Label) 'WARN'
        $script:Summary[$t.Label] = 'Ambiguous'
        Complete-Run 2 'AMBIGUOUS'
    }
    $svc = @(Get-Service -ErrorAction SilentlyContinue | Where-Object { $_.DisplayName -match $t.SvcPattern })
    $scIds = @()
    if ($t.Label -eq 'ScreenConnect') {
        # Only remove ScreenConnect clients whose service connects to OUR relay host (default webconnect.marconet.com).
        # A client-owned ScreenConnect (or any other relay) is left alone.
        $keepF = @(); $keepS = @()
        foreach ($f in $found) {
            $id = if ($f.DisplayName -match '\(([0-9a-fA-F]+)\)') { $Matches[1] } else { '' }
            $mySvc = @($svc | Where-Object { $id -and $_.Name -like ('*' + $id + '*') })
            $path = ''
            foreach ($m in $mySvc) { $c = Get-CimInstance Win32_Service -Filter ("Name='{0}'" -f ($m.Name -replace "'", "''")) -ErrorAction SilentlyContinue; if ($c) { $path = [string]$c.PathName } }
            if ($id -and $path -match [regex]::Escape($ScHost)) { $keepF += $f; $keepS += $mySvc; $scIds += $id; Write-Log ('  [ScreenConnect] instance {0} connects to {1} - in scope.' -f $id, $ScHost) }
            else { Write-Log ('  [ScreenConnect] SKIPPED {0}: its service does not point at {1} (not ours, or service missing).' -f $f.DisplayName, $ScHost) 'WARN' }
        }
        $found = $keepF; $svc = $keepS
        if (-not $found) { Write-Log ('[ScreenConnect] No client connected to {0}. Nothing to remove.' -f $ScHost); $script:Summary[$t.Label] = 'NoneInScope'; continue }
    }
    foreach ($s in $svc) { Write-Log ('  Service: {0} ({1}) Status={2}' -f $s.Name, $s.DisplayName, $s.Status) }
    $keys = @()
    if ($t.DeleteKeys) { $keys = @($RegistryKeys | Where-Object { Test-Path $_ }); foreach ($k in $keys) { Write-Log ('  Registry present: {0}' -f $k) } }
    $plan += [pscustomobject]@{ Target = $t; Found = $found; Svc = $svc; Keys = $keys; Ids = $scIds }
    $script:Summary[$t.Label] = 'Present'
}

if (-not $plan) { Write-Log 'Nothing to remove on this device. Done.'; Complete-Run 0 'NOTHING_FOUND' }

if (-not $Apply) {
    Write-Log 'PREVIEW only. Re-run with -Apply to: stop service(s), delete ODMAD registry key(s), uninstall.' 'PREVIEW'
    Complete-Run 0 'PREVIEW'
}

# ---------- remove one agent (stop service, registry first for ODMAD, MSI uninstall, verify) ----------
function Remove-OneAgent($e) {
    $lbl = $e.Target.Label; $bad = $false
    foreach ($s in $e.Svc) {
        try { Write-Log ('[{0}] Stopping service {1}' -f $lbl, $s.Name); Stop-Service -Name $s.Name -Force -ErrorAction Stop }
        catch { Write-Log ('[{0}] Could not stop {1}: {2}' -f $lbl, $s.Name, $_.Exception.Message) 'WARN' }
    }
    foreach ($k in $e.Keys) {
        try { Write-Log ('[{0}] Deleting registry {1}' -f $lbl, $k); Remove-Item -Path $k -Recurse -Force -ErrorAction Stop }
        catch { Write-Log ('[{0}] Failed to delete {1}: {2}' -f $lbl, $k, $_.Exception.Message) 'ERROR' }
    }
    foreach ($f in $e.Found) {
        Write-Log ('[{0}] Uninstalling {1} ({2})' -f $lbl, $f.DisplayName, $f.PSChildName)
        $p = Start-Process msiexec.exe -ArgumentList ('/x {0} /qn /norestart' -f $f.PSChildName) -Wait -PassThru
        if (@(0, 3010, 1641) -contains $p.ExitCode) { Write-Log ('[{0}] Uninstall OK (exit {1})' -f $lbl, $p.ExitCode) }
        else { Write-Log ('[{0}] Uninstall FAILED (exit {1})' -f $lbl, $p.ExitCode) 'ERROR'; $bad = $true }
    }
    if ($lbl -eq 'ScreenConnect') {
        foreach ($id in $e.Ids) {
            foreach ($root in @($env:ProgramFiles, ${env:ProgramFiles(x86)})) {
                $d = Join-Path $root ('ScreenConnect Client ({0})' -f $id)
                if ($root -and (Test-Path -LiteralPath $d)) { try { Remove-Item -LiteralPath $d -Recurse -Force -ErrorAction Stop; Write-Log ('[{0}] Removed leftover folder {1}' -f $lbl, $d) } catch { Write-Log ('[{0}] Could not remove {1}: {2}' -f $lbl, $d, $_.Exception.Message) 'WARN' } }
            }
        }
    }
    $left = Get-Installed $e.Target.NamePattern
    if ($lbl -eq 'ScreenConnect') { $left = @($left | Where-Object { $n = $_.DisplayName; @($e.Ids | Where-Object { $n -like ('*' + $_ + '*') }).Count -gt 0 }) }
    if ($left) { Write-Log ('[{0}] VERIFY: still installed: {1}' -f $lbl, (($left | ForEach-Object { $_.DisplayName }) -join '; ')) 'ERROR'; $bad = $true }
    else { Write-Log ('[{0}] VERIFY: not present.' -f $lbl) }
    return $bad
}

# ---------- ACT ----------
$failed = $false
foreach ($e in $plan) {
    $defer = ($e.Target.Label -eq 'ODMAD') -and $underOdm -and (-not $NoDefer)
    if (-not $defer) { $bad = Remove-OneAgent $e; $script:Summary[$e.Target.Label] = $(if ($bad) { 'FAILED' } else { 'Removed' }); if ($bad) { $failed = $true }; continue }

    # Running INSIDE the ODMAD agent: hand the ODMAD uninstall to a detached SYSTEM task.
    try {
        $dir = 'C:\ProgramData\Marco'; if (-not (Test-Path $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
        $copy = Join-Path $dir 'Remove-ADAgent.ps1'
        Copy-Item -Path $PSCommandPath -Destination $copy -Force
        $fa = if ($Force) { ' -Force' } else { '' }
        $tok = $env:ODMAD_GH_TOKEN
        if ($tok -and $tok -match '^[A-Za-z0-9_\-]+$') {
            # token reaches the detached run only so it can upload its result; the task (and its command line) is deleted when it finishes
            $cl = ([string]$env:ODMAD_CLIENT) -replace '[^A-Za-z0-9_ \-]', ''
            $argStr = '-ExecutionPolicy Bypass -NoProfile -Command "& {{ $env:ODMAD_GH_TOKEN=''{0}''; $env:ODMAD_CLIENT=''{1}''; & ''{2}'' -Apply -Agent ODMAD -NoDefer{3} }}"' -f $tok, $cl, $copy, $fa
        } else {
            $argStr = '-ExecutionPolicy Bypass -NoProfile -File "{0}" -Apply -Agent ODMAD -NoDefer{1}' -f $copy, $fa
        }
        $act  = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument $argStr
        $trg  = New-ScheduledTaskTrigger -Once -At (Get-Date).AddMinutes(2)
        $pri  = New-ScheduledTaskPrincipal -UserId 'SYSTEM' -LogonType ServiceAccount -RunLevel Highest
        $set  = New-ScheduledTaskSettingsSet -StartWhenAvailable -ExecutionTimeLimit (New-TimeSpan -Minutes 30)
        Register-ScheduledTask -TaskName $DeferTaskName -Action $act -Trigger $trg -Principal $pri -Settings $set -Force | Out-Null
        $script:Summary['ODMAD'] = 'Scheduled'
        Write-Log ('[ODMAD] Uninstall SCHEDULED in ~2 minutes as SYSTEM task {0} (the agent cannot remove itself while running this action). Result: see {1}\Remove-ADAgent_*.log on the device. This device will stop checking in to Quest once it completes.' -f $DeferTaskName, $LogPath)
    } catch {
        Write-Log ('[ODMAD] Could not schedule deferred removal: {0}. Run again from RMM, or pass -NoDefer at your own risk.' -f $_.Exception.Message) 'ERROR'
        $script:Summary['ODMAD'] = 'ScheduleFailed'
        $failed = $true
    }
}

# deferred run finished: remove our own one-time task
if ($NoDefer -and $Agent -eq 'ODMAD') {
    try { Unregister-ScheduledTask -TaskName $DeferTaskName -Confirm:$false -ErrorAction Stop; Write-Log ('Removed scheduled task {0}.' -f $DeferTaskName) } catch {}
}

if ($failed) { Write-Log 'Completed with errors.' 'ERROR'; Complete-Run 1 'ERRORS' }
Write-Log 'Remove-ADAgent completed successfully.'
$res = if ($script:Summary.Values -contains 'Scheduled') { 'OK_SCHEDULED' } else { 'OK' }
Complete-Run 0 $res
