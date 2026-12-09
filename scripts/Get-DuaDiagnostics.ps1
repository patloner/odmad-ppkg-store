#Requires -Version 5.1
<#
.SYNOPSIS
    Quest ODMAD Custom Action - Desktop Update Agent (DUA) diagnostics for "unable to get information from Quest" /
    "no active configuration tasks". Read-only. Uploads its report to odm-reports/logs/ like the other actions.

.DESCRIPTION
    Runs as SYSTEM via the generic bootstrap (RepoScript = Get-DuaDiagnostics.ps1) - no remote session needed.
    Collects:
      1. DUA install: version, service, config file and every URL found in it (the region endpoints the agent uses)
      2. Tenant Restrictions: TRv2 GPO payload (HKLM\...\TenantRestrictions) - blocks the Quest Entra tenant if set
      3. Proxy: WinHTTP proxy, each signed-in/profiled user's WinINET proxy / PAC settings
      4. Connectivity: DNS + TCP 443 + TLS handshake to the DUA config URLs, Quest API hosts and Microsoft sign-in hosts
      5. DUA user logs: newest log in each profile under AppData\Roaming\Quest Software Inc\On Demand Migration
         Desktop Update Agent (last 80 lines), plus any AADSTS / error lines found
      6. Verdict hints: TR present, blocked hosts, AADSTS500021 (Quest tenant denied), proxy/SSL issues
    Always exits 0.

.NOTES
    Marco Technologies - Migration Engineering. Pure ASCII.
    Tests run as SYSTEM: a user-only proxy (PAC/WinINET) can make results differ from the user's session - the report
    shows each user's proxy settings so you can tell.
#>

$GitHubToken = if ($env:ODMAD_GH_TOKEN) { $env:ODMAD_GH_TOKEN } else { '' }
$RepoOwner = 'patloner'; $RepoName = 'odm-reports'; $Branch = 'main'
$QuestTenantId = '91c369b5-1c9e-439c-989c-1867ec606603'

$ErrorActionPreference = 'Continue'
$ts  = Get-Date -Format 'yyyyMMdd_HHmmss'
$buf = [System.Text.StringBuilder]::new()
function L { param([string]$m = '') [void]$buf.AppendLine($m) }
$hints = New-Object System.Collections.Generic.List[string]

L '===================================================================='
L " Get-DuaDiagnostics - $(Get-Date -Format s)   Host: $env:COMPUTERNAME"
L '===================================================================='

# ---------------------------------------------------------------- 1. DUA install
L ''; L '[1] Desktop Update Agent install'
$duaApp = $null
foreach ($k in 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*', 'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*') {
    if (-not $duaApp) { $duaApp = Get-ItemProperty $k -ErrorAction SilentlyContinue | Where-Object { $_.DisplayName -like '*Desktop Update Agent*' } | Select-Object -First 1 }
}
L ("  Installed : {0}  Version={1}" -f [bool]$duaApp, $(if ($duaApp) { $duaApp.DisplayVersion } else { 'n/a' }))
$svc = Get-CimInstance Win32_Service -ErrorAction SilentlyContinue | Where-Object { $_.DisplayName -like '*Desktop Update*' -or $_.PathName -like '*Desktop Update Agent*' -or $_.Name -like 'OnDemand*' }
foreach ($s in $svc) { L ("  Service   : {0} ({1}) State={2} Start={3}" -f $s.Name, $s.DisplayName, $s.State, $s.StartMode) }
$cfgUrls = @()
foreach ($dir in 'C:\Program Files (x86)\Quest\On Demand Migration Desktop Update Agent', 'C:\Program Files\Quest\On Demand Migration Desktop Update Agent') {
    if (-not (Test-Path -LiteralPath $dir)) { continue }
    foreach ($cf in @(Get-ChildItem -LiteralPath $dir -Filter '*.config' -File -ErrorAction SilentlyContinue)) {
        $txt = Get-Content -LiteralPath $cf.FullName -Raw -ErrorAction SilentlyContinue
        $u = @([regex]::Matches([string]$txt, 'https?://[A-Za-z0-9\.\-]+(?:/[^\s"<]*)?') | ForEach-Object { $_.Value } | Sort-Object -Unique)
        if ($u) { L "  Config    : $($cf.FullName)"; $u | ForEach-Object { L "              $_" }; $cfgUrls += $u }
        $lvl = [regex]::Match([string]$txt, '<value>(Verbose|Debug|Information|Warning|Error)</value>').Groups[1].Value
        if ($lvl) { L "  Log level : $lvl (set Verbose in this file for more detail)" }
    }
}

# ---------------------------------------------------------------- 2. Tenant Restrictions
L ''; L '[2] Tenant Restrictions (blocks sign-in to tenants not on the allow list)'
$tr = Get-ItemProperty 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\TenantRestrictions\Payload' -ErrorAction SilentlyContinue
if ($tr) {
    L '  TRv2 GPO payload PRESENT:'
    $tr.PSObject.Properties | Where-Object { $_.Name -notlike 'PS*' } | ForEach-Object { L ("    {0} = {1}" -f $_.Name, ([string]$_.Value).Substring(0, [Math]::Min(200, ([string]$_.Value).Length))) }
    $hints.Add("Tenant Restrictions v2 is configured by GPO. Unless the Quest tenant ($QuestTenantId) is allowed in DEZURIK's cross-tenant access policy, DUA sign-in to Quest is blocked.")
} else { L '  No TRv2 GPO payload (HKLM\SOFTWARE\Policies\Microsoft\Windows\TenantRestrictions\Payload).' }
L '  Note: tenant restrictions injected by a proxy/web filter (Restrict-Access-To-Tenants header) cannot be seen from the device - see AADSTS500021 in the DUA log.'

# ---------------------------------------------------------------- 3. Proxy
L ''; L '[3] Proxy'
try { (& netsh winhttp show proxy) | Where-Object { $_ -match '\S' } | ForEach-Object { L "  WinHTTP: $($_.Trim())" } } catch { }
foreach ($hk in @(Get-ChildItem 'Registry::HKEY_USERS' -ErrorAction SilentlyContinue | Where-Object { $_.PSChildName -match '^S-1-5-21-[\d-]+$' })) {
    $is = Get-ItemProperty "Registry::$($hk.Name)\Software\Microsoft\Windows\CurrentVersion\Internet Settings" -ErrorAction SilentlyContinue
    if (-not $is) { continue }
    $acct = try { (New-Object Security.Principal.SecurityIdentifier $hk.PSChildName).Translate([Security.Principal.NTAccount]).Value } catch { $hk.PSChildName }
    L ("  User {0}: ProxyEnable={1} ProxyServer={2} AutoConfigURL={3}" -f $acct, $is.ProxyEnable, $is.ProxyServer, $is.AutoConfigURL)
    if ($is.ProxyEnable -eq 1 -or $is.AutoConfigURL) { $hints.Add("User $acct has a proxy/PAC configured - DUA traffic goes through it; the proxy must allow *.quest-on-demand.com and Microsoft sign-in without SSL inspection.") }
}

# ---------------------------------------------------------------- 4. Connectivity
L ''; L '[4] Connectivity (as SYSTEM)'
$hosts = @('us.qmmp.migration.api.quest-on-demand.com', 'quest-on-demand.com', 'login.microsoftonline.com', 'login.windows.net', 'graph.microsoft.com', 'aadcdn.msftauth.net')
$hosts += @($cfgUrls | ForEach-Object { ([uri]$_).Host } | Where-Object { $_ -and $_ -notin 'localhost', '127.0.0.1' })
$hosts = @($hosts | Where-Object { $_ } | Sort-Object -Unique)
foreach ($h in $hosts) {
    $dns = try { (@(Resolve-DnsName $h -Type A -ErrorAction Stop | Where-Object IPAddress | Select-Object -ExpandProperty IPAddress) -join ',') } catch { 'DNS FAILED' }
    $tcp = $false; $tls = 'n/a'
    if ($dns -ne 'DNS FAILED') {
        try {
            $c = New-Object Net.Sockets.TcpClient; $iar = $c.BeginConnect($h, 443, $null, $null)
            if ($iar.AsyncWaitHandle.WaitOne(4000) -and $c.Connected) {
                $tcp = $true
                try {
                    $ssl = New-Object Net.Security.SslStream($c.GetStream(), $false, { $true })
                    $ssl.AuthenticateAsClient($h)
                    $cert = New-Object Security.Cryptography.X509Certificates.X509Certificate2 $ssl.RemoteCertificate
                    $tls = "OK issuer=$($cert.Issuer -replace '^.*?CN=([^,]+).*$','$1')"
                    $ssl.Dispose()
                } catch { $tls = "FAILED: $($_.Exception.Message)" }
            }
            $c.Close()
        } catch { }
    }
    L ("  {0,-48} DNS={1,-30} TCP443={2,-5} TLS={3}" -f $h, $dns.Substring(0, [Math]::Min(30, $dns.Length)), $tcp, $tls)
    if (-not $tcp) { $hints.Add("Cannot reach $h on 443 - firewall/proxy block (or SYSTEM has no route; compare with the user proxy above).") }
    elseif ($tls -like 'OK*' -and ($tls -replace '^OK issuer=','') -notmatch '^(Microsoft|DigiCert|Amazon|GlobalSign|Sectigo|Let.s Encrypt|Baltimore|Entrust|Go Daddy|GeoTrust|ISRG|Google Trust|GTS)|^[RYWE][0-9]+$|^[YW][RE][0-9]+$') { $hints.Add("TLS to $h is issued by '$($tls -replace '^OK issuer=','')' - looks like SSL inspection; exempt Quest/Microsoft sign-in hosts.") }
}

# ---------------------------------------------------------------- 5. DUA user logs
L ''; L '[5] DUA user logs'
$found = $false
foreach ($prof in @(Get-ChildItem 'C:\Users' -Directory -ErrorAction SilentlyContinue | Where-Object { $_.Name -notin 'Public', 'Default', 'Default User', 'All Users' })) {
    foreach ($root in @("$($prof.FullName)\AppData\Roaming\Quest Software Inc", "$($prof.FullName)\AppData\Local\Quest Software Inc")) {
        if (-not (Test-Path -LiteralPath $root)) { continue }
        $logs = @(Get-ChildItem -LiteralPath $root -Recurse -File -Include *.log, *.txt -ErrorAction SilentlyContinue | Sort-Object LastWriteTime -Descending)
        if (-not $logs) { continue }
        $found = $true
        $f = $logs[0]
        L "  --- $($prof.Name): $($f.FullName)  ($($f.LastWriteTime))"
        $lines = @(Get-Content -LiteralPath $f.FullName -Tail 80 -ErrorAction SilentlyContinue)
        $lines | ForEach-Object { L "    $_" }
        $all = @(Get-Content -LiteralPath $f.FullName -ErrorAction SilentlyContinue)
        $err = @($all | Where-Object { $_ -match 'AADSTS\d+|Exception|Error|denied|unauthori[sz]ed|proxy|SSL|TLS|timed? ?out' } | Select-Object -Last 15)
        if ($err) { L '    >> error lines:'; $err | ForEach-Object { L "    >> $_" } }
        if ($all -match 'AADSTS500021') { $hints.Add("$($prof.Name): AADSTS500021 - access to the Quest tenant is DENIED by tenant restrictions. Allow tenant $QuestTenantId.") }
        elseif ($all -match 'AADSTS\d+') { $hints.Add("$($prof.Name): Entra sign-in error $((($all -match 'AADSTS\d+') | Select-Object -Last 1) -replace '^.*?(AADSTS\d+).*$','$1') in DUA log.") }
    }
}
if (-not $found) { L '  No DUA user logs found under any profile (agent never ran for a user, or logs elsewhere).' }

# ---------------------------------------------------------------- verdict
L ''; L '===================================================================='
L ' FINDINGS'
if ($hints.Count) { $hints | Select-Object -Unique | ForEach-Object { L " - $_" } } else { L ' - No network/tenant blocker detected from SYSTEM. Check the DUA log lines above for the actual error.' }
L '===================================================================='

Write-Output $buf.ToString()
try {
    $dir = Join-Path $env:ProgramData 'Marco\ODMAD'; if (-not (Test-Path $dir)) { New-Item $dir -ItemType Directory -Force | Out-Null }
    [IO.File]::WriteAllText((Join-Path $dir "DuaDiag_${env:COMPUTERNAME}_$ts.txt"), $buf.ToString(), [Text.UTF8Encoding]::new($false))
} catch { }
if ($GitHubToken) {
    try {
        [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
        $path = "logs/DuaDiag_${env:COMPUTERNAME}_$ts.txt"
        $body = @{ message = "DUA diagnostics: $env:COMPUTERNAME"; content = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($buf.ToString())); branch = $Branch } | ConvertTo-Json
        $h = @{ Authorization = "Bearer $GitHubToken"; Accept = 'application/vnd.github+json'; 'User-Agent' = 'Marco-ODMAD-Toolkit' }
        for ($i = 1; $i -le 3; $i++) {
            try { $null = Invoke-RestMethod -Uri "https://api.github.com/repos/$RepoOwner/$RepoName/contents/$path" -Method Put -Headers $h -Body $body -ContentType 'application/json' -ErrorAction Stop; Write-Output "LOG UPLOAD OK -> $path"; break }
            catch { if ($i -eq 3) { Write-Output "LOG UPLOAD FAILED: $($_.Exception.Message)" } else { Start-Sleep -Seconds (Get-Random -Minimum 2 -Maximum 8) } }
        }
    } catch { Write-Output "LOG UPLOAD FAILED: $($_.Exception.Message)" }
}
if (-not $GitHubToken) { Write-Output 'LOG UPLOAD SKIPPED: ODMAD_GH_TOKEN not received (tick Global Variables + Load Script Framework in the action). Local copy: C:\ProgramData\Marco\ODMAD' }
exit 0
