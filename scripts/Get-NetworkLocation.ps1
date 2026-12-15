#Requires -Version 5.1
<#
.SYNOPSIS
    Quest ODMAD Custom Action - prove WHERE a device is on the network (on-prem / VPN / off-network) and whether it
    can reach the source and target domains. Read-only. Uploads its report to odm-reports/logs/ like the other actions.

.DESCRIPTION
    Built for BT-CutoverPreflight failures:
      Result 36  - source domain name not resolved via existing DNS / source SYSVOL unreachable
      Result 128 - target domain name not resolved via existing DNS
    Evidence collected:
      - Adapters: IPv4, gateway, DNS servers, connection profile (DomainAuthenticated = Windows itself detected the domain)
      - VPN adapters up (Fortinet / FortiClient, Cisco Secure Client / AnyConnect, other)
      - Wi-Fi SSID, public IP
      - Per domain (source + target): DNS SRV lookup for DCs, DC TCP 53/88/389/445, SYSVOL reachable, nltest site
      - Verdict: ON-PREM / VPN / OFF-NETWORK, plus which domain(s) are reachable
    Always exits 0.

.NOTES
    Marco Technologies - Migration Engineering. Pure ASCII. Runs as SYSTEM via the generic bootstrap
    (RepoScript = Get-NetworkLocation.ps1). Domains: env ODMAD_SOURCE_AD_DOMAIN / ODMAD_TARGET_AD_DOMAIN, else defaults below.
#>

$SourceDomain = if ($env:ODMAD_SOURCE_AD_DOMAIN) { $env:ODMAD_SOURCE_AD_DOMAIN } else { 'red.hi.corp' }
$TargetDomain = if ($env:ODMAD_TARGET_AD_DOMAIN) { $env:ODMAD_TARGET_AD_DOMAIN } else { 'dezurik.net' }
$GitHubToken  = if ($env:ODMAD_GH_TOKEN) { $env:ODMAD_GH_TOKEN } else { '' }
$RepoOwner = 'patloner'; $RepoName = 'odm-reports'; $Branch = 'main'

$ErrorActionPreference = 'Continue'
$ts  = Get-Date -Format 'yyyyMMdd_HHmmss'
$buf = [System.Text.StringBuilder]::new()
function L { param([string]$m = '') [void]$buf.AppendLine($m) }   # buffered; emitted once at the end (keeps function return values clean)

L '===================================================================='
L " Get-NetworkLocation - $(Get-Date -Format s)   Host: $env:COMPUTERNAME"
L " Source: $SourceDomain   Target: $TargetDomain"
L '===================================================================='

# ---------------------------------------------------------------- machine
$cs = Get-CimInstance Win32_ComputerSystem -ErrorAction SilentlyContinue
L ''
L "[Machine] Domain=$($cs.Domain)  PartOfDomain=$($cs.PartOfDomain)"

# ---------------------------------------------------------------- adapters
L ''
L '[Adapters]'
$profiles = @{}
try { foreach ($p in Get-NetConnectionProfile -ErrorAction Stop) { $profiles[[int]$p.InterfaceIndex] = $p } } catch { }
$cfgs = @(Get-NetIPConfiguration -ErrorAction SilentlyContinue | Where-Object { $_.NetAdapter.Status -eq 'Up' })
$vpnUp = @(); $domainAuth = @()
foreach ($c in $cfgs) {
    $desc = [string]$c.NetAdapter.InterfaceDescription
    $ip   = ($c.IPv4Address | ForEach-Object { "$($_.IPAddress)/$($_.PrefixLength)" }) -join ','
    $gw   = ($c.IPv4DefaultGateway | ForEach-Object { $_.NextHop }) -join ','
    $dns  = ($c.DNSServer | Where-Object { $_.AddressFamily -eq 2 } | ForEach-Object { $_.ServerAddresses }) -join ','
    $prof = $profiles[[int]$c.InterfaceIndex]
    $cat  = if ($prof) { "$($prof.NetworkCategory) ($($prof.Name))" } else { '-' }
    $isVpn = $desc -match 'Fortinet|FortiClient|Fortissl|Cisco|AnyConnect|Secure Client|VPN|WireGuard|TAP-Windows|PANGP|GlobalProtect|Zscaler'
    if ($isVpn) { $vpnUp += $desc }
    if ($prof -and [string]$prof.NetworkCategory -eq 'DomainAuthenticated') { $domainAuth += "$($c.InterfaceAlias) -> $($prof.Name)" }
    L ("  {0} | {1}{2}" -f $c.InterfaceAlias, $desc, $(if ($isVpn) { '  [VPN]' } else { '' }))
    L ("      IPv4={0}  GW={1}  DNS={2}" -f $ip, $gw, $dns)
    L ("      Profile={0}" -f $cat)
}
$ssid = ''
try { $w = (& netsh wlan show interfaces) -match '^\s*SSID\s*:'; if ($w) { $ssid = (($w | Select-Object -First 1) -split ':', 2)[1].Trim() } } catch { }
L "  Wi-Fi SSID: $(if ($ssid) { $ssid } else { '(none / wired)' })"

$publicIp = ''
foreach ($u in 'https://api.ipify.org', 'https://ifconfig.me/ip') {
    try { $publicIp = (Invoke-RestMethod -Uri $u -TimeoutSec 8 -UseBasicParsing -ErrorAction Stop).ToString().Trim(); if ($publicIp) { break } } catch { }
}
L "  Public IP: $(if ($publicIp) { $publicIp } else { 'unknown' })"

# ---------------------------------------------------------------- per domain
function Test-Domain {
    param([string]$Domain, [string]$Label)
    L ''
    L "[$Label domain: $Domain]"
    $r = [ordered]@{ Resolves = $false; DcFound = ''; Ldap = $false; Smb = $false; Sysvol = $false; Site = '' }
    $srv = @()
    try { $srv = @(Resolve-DnsName -Name "_ldap._tcp.dc._msdcs.$Domain" -Type SRV -DnsOnly -QuickTimeout -ErrorAction Stop | Where-Object { $_.Type -eq 'SRV' }) } catch { L "  DC SRV lookup FAILED: $($_.Exception.Message)" }
    if ($srv.Count -gt 0) {
        $r.Resolves = $true
        L "  DC SRV records: $(($srv | ForEach-Object { $_.NameTarget } | Select-Object -Unique) -join ', ')"
    } else {
        try { $a = @(Resolve-DnsName -Name $Domain -DnsOnly -QuickTimeout -ErrorAction Stop | Where-Object { $_.IPAddress }); if ($a) { L "  Domain A records only (public DNS answers for the name; no DC records - not domain DNS): $(($a.IPAddress) -join ', ')" } } catch { L "  Domain name does not resolve via current DNS" }
    }
    $dcs = @($srv | Sort-Object Priority, Weight | ForEach-Object { $_.NameTarget } | Select-Object -Unique -First 2)
    foreach ($dc in $dcs) {
        $p = @{}
        foreach ($port in 53, 88, 389, 445) {
            $ok = $false
            try { $tc = New-Object Net.Sockets.TcpClient; $iar = $tc.BeginConnect($dc, $port, $null, $null); $ok = $iar.AsyncWaitHandle.WaitOne(2000) -and $tc.Connected; $tc.Close() } catch { }
            $p[$port] = $ok
        }
        L ("  {0}: 53={1} 88={2} 389={3} 445={4}" -f $dc, $p[53], $p[88], $p[389], $p[445])
        if ($p[389]) { $r.Ldap = $true; if (-not $r.DcFound) { $r.DcFound = $dc } }
        if ($p[445]) { $r.Smb = $true }
    }
    try { $r.Sysvol = Test-Path -LiteralPath "\\$Domain\SYSVOL" -ErrorAction Stop } catch { }
    L "  SYSVOL \\$Domain\SYSVOL reachable: $($r.Sysvol)"
    try { $n = & nltest /dsgetsite 2>&1; if ($LASTEXITCODE -eq 0 -and $Domain -ieq [string]$cs.Domain) { $r.Site = ($n | Select-Object -First 1).ToString().Trim(); L "  AD site: $($r.Site)" } } catch { }
    return [pscustomobject]$r
}
$src = Test-Domain -Domain $SourceDomain -Label 'Source'
$tgt = Test-Domain -Domain $TargetDomain -Label 'Target'

# ---------------------------------------------------------------- verdict
$where = if ($vpnUp.Count -gt 0 -and ($src.Ldap -or $tgt.Ldap)) { 'VPN' }
         elseif ($domainAuth.Count -gt 0 -or $src.Ldap -or $tgt.Ldap) { 'ON-PREM' }
         elseif ($vpnUp.Count -gt 0) { 'VPN ADAPTER UP BUT NO DC REACHABLE' }
         else { 'OFF-NETWORK (no VPN, no domain controller reachable)' }
L ''
L '===================================================================='
L " VERDICT   : $where"
L " Source    : resolves=$($src.Resolves) DC/LDAP=$($src.Ldap) SYSVOL=$($src.Sysvol)   -> preflight 36 expected: $(-not ($src.Resolves -and $src.Sysvol))"
L " Target    : resolves=$($tgt.Resolves) DC/LDAP=$($tgt.Ldap)                  -> preflight 128 expected: $(-not $tgt.Resolves)"
L " DomainAuth: $(if ($domainAuth) { $domainAuth -join '; ' } else { 'none - Windows does not see a domain network' })"
L " VPN up    : $(if ($vpnUp) { $vpnUp -join '; ' } else { 'none' })"
L " Public IP : $publicIp   SSID: $ssid"
L '===================================================================='

# ---------------------------------------------------------------- output, save + upload
Write-Output $buf.ToString()
try {
    $dir = Join-Path $env:ProgramData 'Marco\ODMAD'; if (-not (Test-Path $dir)) { New-Item $dir -ItemType Directory -Force | Out-Null }
    [IO.File]::WriteAllText((Join-Path $dir "NetLocation_${env:COMPUTERNAME}_$ts.txt"), $buf.ToString(), [Text.UTF8Encoding]::new($false))
} catch { }
if ($GitHubToken) {
    try {
        [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
        $path = "logs/NetLocation_${env:COMPUTERNAME}_$ts.txt"
        $body = @{ message = "Net location: $env:COMPUTERNAME $where"; content = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($buf.ToString())); branch = $Branch } | ConvertTo-Json
        $h = @{ Authorization = "Bearer $GitHubToken"; Accept = 'application/vnd.github+json'; 'User-Agent' = 'Marco-ODMAD-Toolkit' }
        $null = Invoke-RestMethod -Uri "https://api.github.com/repos/$RepoOwner/$RepoName/contents/$path" -Method Put -Headers $h -Body $body -ContentType 'application/json' -ErrorAction Stop
        Write-Output "LOG UPLOAD OK -> $path"
    } catch { Write-Output "LOG UPLOAD FAILED: $($_.Exception.Message)" }
}
exit 0
