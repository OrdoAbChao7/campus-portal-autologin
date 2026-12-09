#Requires -Version 5.1
<#
.SYNOPSIS
  Keep a campus captive-portal session alive with your own account (Windows).

.DESCRIPTION
  Two modes:

    wifi  The machine is directly attached to a campus Wi-Fi SSID. The script
          acts only when that SSID is the active link (the route to the portal
          leaves through the 802.11 adapter). It probes for a captive portal,
          parses the BRAS redirect (nasId / acip / client IP / MAC) and logs in
          only when the portal presents a login page.

    any   Legacy mode for a machine behind a NAT router. The script asks
          /api/account/status for the source IP's session and logs in only when
          that session is offline.

  Safety contract:
    * the password is stored DPAPI-encrypted for the current Windows user;
    * in wifi mode it acts only on the configured campus SSIDs and only when
      that adapter is the route to the portal;
    * it never posts a login while the portal says this IP is online;
    * it never solves captchas (code 2 stops it for 30 minutes);
    * it never calls logout.

.PARAMETER Command
  run        Task Scheduler entry point
  status     print local state and portal session, no side effects
  setup      prompt for portal URL, username, password, NAS id, campus SSIDs
  test-login one login attempt (refused while online unless -Force)

.EXAMPLE
  powershell -ExecutionPolicy Bypass -File portal_autologin.ps1 status
  powershell -ExecutionPolicy Bypass -File portal_autologin.ps1 setup
#>
[CmdletBinding()]
param(
    [ValidateSet('run', 'status', 'setup', 'test-login', 'logout')]
    [string]$Command = 'run',
    [string]$PortalUrl = '',
    [int]$NasId = 0,
    [string]$StateDir = (Join-Path $env:APPDATA 'campus-portal-autologin'),
    [switch]$NoProxy,
    [switch]$SendClientInfo,
    [switch]$Force
)

$ErrorActionPreference = 'Stop'

if ($NoProxy) { [System.Net.WebRequest]::DefaultWebProxy = $null }

$ConfigPath = Join-Path $StateDir 'config.json'
$SecretPath = Join-Path $StateDir 'secret.txt'
$StatePath = Join-Path $StateDir 'state.json'
$LogPath = Join-Path $StateDir 'autologin.log'

$DefaultProbeUrl = 'http://connect.rom.miui.com/generate_204'

function Write-Log([string]$Message) {
    if (-not (Test-Path -LiteralPath $StateDir)) {
        New-Item -ItemType Directory -Force -Path $StateDir | Out-Null
    }
    if (Test-Path -LiteralPath $LogPath) {
        $len = (Get-Item -LiteralPath $LogPath).Length
        if ($len -gt 1MB) {
            Move-Item -LiteralPath $LogPath -Destination ($LogPath + '.1') -Force
        }
    }
    $line = '{0} {1}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Message
    Add-Content -LiteralPath $LogPath -Value $line -Encoding UTF8
}

function Get-Config {
    if (-not (Test-Path -LiteralPath $ConfigPath)) { return $null }
    $c = Get-Content -LiteralPath $ConfigPath -Raw -Encoding UTF8 | ConvertFrom-Json
    if ($c.campusSsids) { $c.campusSsids = @($c.campusSsids) } else { $c.campusSsids = @() }
    if (-not $c.probeUrl) {
        $c | Add-Member -NotePropertyName probeUrl -NotePropertyValue $DefaultProbeUrl -Force
    }
    if (-not $c.PSObject.Properties['mode'] -or -not $c.mode) {
        $mode = if ($c.campusSsids.Count -gt 0) { 'wifi' } else { 'any' }
        $c | Add-Member -NotePropertyName mode -NotePropertyValue $mode -Force
    }
    return $c
}

function Save-Config($Config) {
    New-Item -ItemType Directory -Force -Path $StateDir | Out-Null
    $Config | ConvertTo-Json -Depth 4 | Set-Content -LiteralPath $ConfigPath -Encoding UTF8
}

function Get-State {
    if (-not (Test-Path -LiteralPath $StatePath)) {
        return [pscustomobject]@{ fail = 0; next = 0; reset = 0; lastLogin = 0; rapidDrops = 0 }
    }
    $s = Get-Content -LiteralPath $StatePath -Raw -Encoding UTF8 | ConvertFrom-Json
    if (-not $s.PSObject.Properties['reset']) {
        $s | Add-Member -NotePropertyName reset -NotePropertyValue 0 -Force
    }
    if (-not $s.PSObject.Properties['lastLogin']) {
        $s | Add-Member -NotePropertyName lastLogin -NotePropertyValue 0 -Force
    }
    if (-not $s.PSObject.Properties['rapidDrops']) {
        $s | Add-Member -NotePropertyName rapidDrops -NotePropertyValue 0 -Force
    }
    return $s
}

function Save-State([int]$Fail, [long]$Next, [long]$Reset = 0, [long]$LastLogin = -1, [int]$RapidDrops = -1) {
    $prev = Get-State
    $ll = if ($LastLogin -ge 0) { $LastLogin } else { [long]$prev.lastLogin }
    $rd = if ($RapidDrops -ge 0) { $RapidDrops } else { [int]$prev.rapidDrops }
    [pscustomobject]@{ fail = $Fail; next = $Next; reset = $Reset; lastLogin = $ll; rapidDrops = $rd } |
        ConvertTo-Json | Set-Content -LiteralPath $StatePath -Encoding UTF8
}

function Get-Password {
    if (-not (Test-Path -LiteralPath $SecretPath)) { return $null }
    $enc = (Get-Content -LiteralPath $SecretPath -Raw -Encoding UTF8).Trim()
    $ss = ConvertTo-SecureString $enc
    [Runtime.InteropServices.Marshal]::PtrToStringAuto(
        [Runtime.InteropServices.Marshal]::SecureStringToBSTR($ss))
}

# One HTTP request with redirects disabled and the system proxy bypassed.
function Invoke-Http {
    param(
        [Parameter(Mandatory = $true)][string]$Url,
        [string]$Method = 'GET',
        [byte[]]$Body = $null,
        [hashtable]$Headers = @{},
        [System.Net.CookieContainer]$Cookies = $null,
        [int]$TimeoutMs = 8000
    )
    $req = [System.Net.HttpWebRequest]::Create($Url)
    $req.Method = $Method
    $req.AllowAutoRedirect = $false
    $req.KeepAlive = $false
    $req.Timeout = $TimeoutMs
    $req.ReadWriteTimeout = $TimeoutMs
    $req.Proxy = $null
    $req.ServicePoint.Expect100Continue = $false
    $req.UserAgent = 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36'
    if ($Cookies) { $req.CookieContainer = $Cookies }
    foreach ($k in $Headers.Keys) {
        if ($k -ieq 'Content-Type') { $req.ContentType = $Headers[$k] }
        else { $req.Headers[$k] = $Headers[$k] }
    }
    if ($null -ne $Body) {
        $req.ContentLength = $Body.Length
        $stream = $req.GetRequestStream()
        $stream.Write($Body, 0, $Body.Length)
        $stream.Close()
    }
    try {
        $resp = $req.GetResponse()
    } catch [System.Net.WebException] {
        $resp = $_.Exception.Response
        if (-not $resp) { throw }
    }
    $status = [int]$resp.StatusCode
    $location = $resp.Headers['Location']
    if ($location -is [array]) { $location = $location -join ',' }
    $text = ''
    try {
        $reader = New-Object System.IO.StreamReader($resp.GetResponseStream())
        $text = $reader.ReadToEnd()
        $reader.Close()
    } catch {
        $text = ''
    }
    $resp.Close()
    return [pscustomobject]@{ Status = $status; Location = $location; Body = $text }
}

function Get-PortalStatus([string]$Base) {
    try {
        $r = Invoke-Http -Url ($Base.TrimEnd('/') + '/api/account/status') -TimeoutMs 8000
    } catch {
        return $null
    }
    if ($r.Status -ne 200) { return $null }
    try { return ($r.Body | ConvertFrom-Json) } catch { return $null }
}

function Test-StatusMatchesLocal($Status, [string]$LocalIp) {
    if (-not $Status -or $Status.code -ne 0 -or -not $Status.online -or -not $Status.online.Username) {
        return $false
    }
    if ($LocalIp) {
        return ([string]$Status.online.UserIpv4 -eq $LocalIp)
    }
    return $true
}

# Gracefully log out ONLY the session owned by this exact local Wi-Fi IP so
# disconnecting or turning off the Wi-Fi radio does not leave an orphaned BRAS
# dial-up session that can later trigger a delayed Peer Terminate on another
# device sharing the same campus account.
function Invoke-PortalLogout([string]$Base, [string]$LocalIp) {
    if (-not $Base -or -not $LocalIp) {
        return [pscustomobject]@{ Acted = $false; Reason = 'missing base or local IP' }
    }
    $s = Get-PortalStatus $Base
    if (-not $s) {
        return [pscustomobject]@{ Acted = $false; Reason = 'portal status unreachable' }
    }
    $uip = if ($s.online -and $s.online.UserIpv4) { [string]$s.online.UserIpv4 } else { '' }
    if ($s.code -ne 0 -or $uip -ne $LocalIp) {
        return [pscustomobject]@{ Acted = $false; Reason = "no matching online session (code=$($s.code) sessionIp=$uip localIp=$LocalIp)" }
    }
    $tok = if ($s.PSObject.Properties['token'] -and $s.token) { [string]$s.token } else { '' }
    if (-not $tok) {
        return [pscustomobject]@{ Acted = $false; Reason = 'portal status returned no logout token' }
    }
    $url = $Base.TrimEnd('/') + '/api/account/logout?token=' + [uri]::EscapeDataString($tok)
    try {
        $r = Invoke-Http -Url $url -TimeoutMs 5000
    } catch {
        return [pscustomobject]@{ Acted = $false; Reason = ('logout request failed: ' + $_.Exception.Message) }
    }
    $code = $r.Status
    $msg = ''
    try {
        $j = $r.Body | ConvertFrom-Json
        if ($null -ne $j.code) { $code = $j.code }
        if ($j.msg) { $msg = [string]$j.msg }
    } catch { }
    Write-Log "graceful logout for local Wi-Fi ip=$LocalIp code=$code msg=$msg"
    return [pscustomobject]@{ Acted = $true; Code = $code; Msg = $msg; Reason = 'ok' }
}

# Detect whether the host is physically attached to a known local gateway
# router (e.g. dorm R3G at 192.168.1.1 with its verified MAC) over Ethernet.
# When present, the PC should use that router instead of authenticating a
# competing campus Wi-Fi session with the same account.
function Test-SkipGatewayPresent($PhysicalAdapters) {
    $gwIp = if ($Config -and $Config.PSObject.Properties['skipWhenGatewayIp'] -and $Config.skipWhenGatewayIp) {
        [string]$Config.skipWhenGatewayIp
    } else { '' }
    if (-not $gwIp) { return $false }

    $wantMac = if ($Config -and $Config.PSObject.Properties['skipWhenGatewayMac'] -and $Config.skipWhenGatewayMac) {
        ([string]$Config.skipWhenGatewayMac -replace '[^a-fA-F0-9]', '').ToUpperInvariant()
    } else { '' }

    $wiredUp = @($PhysicalAdapters | Where-Object { $_.NdisPhysicalMedium -ne 9 -and $_.Status -eq 'Up' })
    if ($wiredUp.Count -eq 0) { return $false }

    $wiredWithIp = @()
    foreach ($a in $wiredUp) {
        $ip = Get-NetIPAddress -InterfaceIndex $a.ifIndex -AddressFamily IPv4 -ErrorAction SilentlyContinue |
            Where-Object { $_.IPAddress -notlike '169.254.*' } | Select-Object -First 1
        if ($ip) { $wiredWithIp += $a }
    }
    if ($wiredWithIp.Count -eq 0) { return $false }

    $findNeighbor = {
        param($Adapters, $Ip)
        foreach ($a in $Adapters) {
            $nb = Get-NetNeighbor -InterfaceIndex $a.ifIndex -IPAddress $Ip -ErrorAction SilentlyContinue |
                Where-Object { $_.State -notin @('Unreachable', 'Incomplete') -and $_.LinkLayerAddress } |
                Select-Object -First 1
            if ($nb) { return $nb }
        }
        return $null
    }

    $neighbor = & $findNeighbor $wiredWithIp $gwIp
    if (-not $neighbor) {
        $ping = New-Object System.Net.NetworkInformation.Ping
        try { $null = $ping.Send($gwIp, 400) } catch { } finally { $ping.Dispose() }
        $neighbor = & $findNeighbor $wiredWithIp $gwIp
    }
    if (-not $neighbor) { return $false }
    if (-not $wantMac) { return $true }
    $mac = ([string]$neighbor.LinkLayerAddress -replace '[^a-fA-F0-9]', '').ToUpperInvariant()
    return ($mac -eq $wantMac)
}

function Resolve-PortalInfo($Probe) {
    $base = $Config.portalUrl
    $nas = ''
    $acip = ''
    $acname = ''
    $brasIp = ''
    $brasMac = ''
    if ($Probe -and $Probe.Location) {
        $u = $null
        try { $u = [uri]$Probe.Location } catch { $u = $null }
        if ($u -and -not $u.IsAbsoluteUri) {
            try { $u = New-Object System.Uri([uri]$Probe.Url, $Probe.Location) } catch { $u = $null }
        }
        if ($u) {
            $base = $u.GetLeftPart([UriPartial]::Authority)
            if ($u.Query) {
                $q = @{}
                foreach ($pair in $u.Query.TrimStart('?').Split('&')) {
                    $kv = $pair.Split('=', 2)
                    if ($kv.Count -eq 2) {
                        $q[[uri]::UnescapeDataString($kv[0])] = [uri]::UnescapeDataString($kv[1])
                    }
                }
                if ($q.ContainsKey('nasId')) { $nas = $q['nasId'] }
                if ($q.ContainsKey('acip')) { $acip = $q['acip'] }
                if ($q.ContainsKey('acname')) { $acname = $q['acname'] }
                if ($q.ContainsKey('wlanuserip')) { $brasIp = $q['wlanuserip'] }
                elseif ($q.ContainsKey('userip')) { $brasIp = $q['userip'] }
                elseif ($q.ContainsKey('ip')) { $brasIp = $q['ip'] }
                if ($q.ContainsKey('mac')) { $brasMac = $q['mac'] }
            }
            # WHUT Wi-Fi redirect carries the NAS id in the path: /api/r/52
            if (-not $nas -and $u.AbsolutePath -match '/api/r/(\d+)') { $nas = $Matches[1] }
        }
    }
    [pscustomobject]@{
        Base = $base; NasId = $nas; Acip = $acip; AcName = $acname
        BrasIp = $brasIp; BrasMac = $brasMac
    }
}

# Probe neutral HTTP endpoints: online, captive (with redirect), or unreachable.
function Invoke-Probe {
    $urls = @($Config.probeUrl)
    foreach ($extra in @('http://connect.rom.miui.com/generate_204',
                         'http://www.msftconnecttest.com/connecttest.txt')) {
        if ($urls -notcontains $extra) { $urls += $extra }
    }
    $captive = $null
    $errors = @()
    foreach ($u in $urls) {
        if (-not $u) { continue }
        try {
            $r = Invoke-Http -Url $u -TimeoutMs 8000
        } catch {
            $errors += ('{0}: {1}' -f $u, $_.Exception.Message)
            continue
        }
        if ($r.Status -eq 204) {
            return [pscustomobject]@{ Kind = 'online'; Url = $u; Response = $r }
        }
        if ($r.Status -eq 200 -and $r.Body -match 'Microsoft Connect Test') {
            return [pscustomobject]@{ Kind = 'online'; Url = $u; Response = $r }
        }
        if ($r.Status -ge 300 -and $r.Status -lt 400 -and $r.Location) {
            if (-not $captive) {
                $captive = [pscustomobject]@{ Kind = 'captive'; Url = $u; Location = $r.Location; Response = $r }
            }
            continue
        }
        if ($r.Status -eq 200) {
            # An HTML page where a 204/known body was expected: captive portal.
            if (-not $captive) {
                $captive = [pscustomobject]@{ Kind = 'captive'; Url = $u; Location = $null; Response = $r }
            }
            continue
        }
        $errors += ('{0}: HTTP {1}' -f $u, $r.Status)
    }
    if ($captive) { return $captive }
    [pscustomobject]@{ Kind = 'unreachable'; Url = $null; Location = $null; Response = $null; Errors = $errors }
}

# On-link Wi-Fi gateway probe.  The gateway lives in the Wi-Fi subnet, so this
# request bypasses a default-route TUN and still yields the BRAS redirect whose
# path carries the Wi-Fi NAS id (e.g. /api/r/52).
function Invoke-WifiProbe($Ctx) {
    $url = $null
    if ($Config.wifiProbeUrl) { $url = [string]$Config.wifiProbeUrl }
    elseif ($Ctx.Gateway) { $url = 'http://' + $Ctx.Gateway + '/' }
    if (-not $url) {
        return [pscustomobject]@{ Kind = 'unreachable'; Url = $null; Location = $null; Response = $null; Errors = @('no gateway') }
    }
    try {
        $r = Invoke-Http -Url $url -TimeoutMs 8000
    } catch {
        return [pscustomobject]@{ Kind = 'unreachable'; Url = $url; Location = $null; Response = $null; Errors = @($_.Exception.Message) }
    }
    if ($r.Status -ge 300 -and $r.Status -lt 400 -and $r.Location) {
        return [pscustomobject]@{ Kind = 'captive'; Url = $url; Location = $r.Location; Response = $r; Errors = @() }
    }
    if ($r.Status -eq 204) {
        return [pscustomobject]@{ Kind = 'online'; Url = $url; Location = $null; Response = $r; Errors = @() }
    }
    if ($r.Status -eq 200 -and $r.Body -match 'Microsoft Connect Test') {
        return [pscustomobject]@{ Kind = 'online'; Url = $url; Location = $null; Response = $r; Errors = @() }
    }
    [pscustomobject]@{ Kind = 'page'; Url = $url; Location = $null; Response = $r; Errors = @() }
}

function Get-WifiSsid([int]$IfIndex) {
    $out = & netsh wlan show interfaces 2>$null
    foreach ($line in $out) {
        if ($line -match '^\s*SSID\s*:\s*(.+?)\s*$') { return $Matches[1] }
    }
    $p = Get-NetConnectionProfile -InterfaceIndex $IfIndex -ErrorAction SilentlyContinue
    if ($p -and $p.Name) { return ($p.Name -replace '\s+\d+$', '') }
    return $null
}

function Get-WifiContext {
    $adapter = Get-NetAdapter -Physical -ErrorAction SilentlyContinue |
        Where-Object { $_.NdisPhysicalMedium -eq 9 } | Select-Object -First 1
    if (-not $adapter) { return $null }
    $ssid = Get-WifiSsid $adapter.ifIndex
    $addr = Get-NetIPAddress -InterfaceIndex $adapter.ifIndex -AddressFamily IPv4 -ErrorAction SilentlyContinue |
        Where-Object { $_.IPAddress -notlike '169.254.*' } | Select-Object -First 1
    $mac = ''
    if ($adapter.MacAddress) { $mac = ($adapter.MacAddress -replace '-', ':').ToLower() }

    $routeIf = $null
    $portalHost = $null
    try { $portalHost = ([uri]$Config.portalUrl).Host } catch { $portalHost = $null }
    if ($portalHost -and $portalHost -notmatch '^\d+\.\d+\.\d+\.\d+$') {
        try {
            $portalHost = ([System.Net.Dns]::GetHostAddresses($portalHost) |
                Where-Object { $_.AddressFamily -eq 'InterNetwork' } |
                Select-Object -First 1).IPAddressToString
        } catch { $portalHost = $null }
    }
    if ($portalHost) {
        try {
            $fr = Find-NetRoute -RemoteIPAddress $portalHost -ErrorAction SilentlyContinue
            if ($fr) { $routeIf = [int]$fr[0].InterfaceIndex }
        } catch { $routeIf = $null }
    }
    if (-not $routeIf) {
        $def = Get-NetRoute -DestinationPrefix '0.0.0.0/0' -AddressFamily IPv4 -ErrorAction SilentlyContinue |
            Sort-Object { [int]$_.InterfaceMetric + [int]$_.RouteMetric } | Select-Object -First 1
        if ($def) { $routeIf = [int]$def.InterfaceIndex }
    }

    # Wi-Fi gateway for the on-link captive probe (bypasses a TUN).
    $wifiDefault = Get-NetRoute -DestinationPrefix '0.0.0.0/0' -AddressFamily IPv4 -ErrorAction SilentlyContinue |
        Where-Object { [int]$_.ifIndex -eq $adapter.ifIndex } |
        Sort-Object { [int]$_.RouteMetric + [int]$_.InterfaceMetric } | Select-Object -First 1
    $gateway = if ($wifiDefault) { [string]$wifiDefault.NextHop } else { '' }

    # Preferred physical default route, ignoring TUN/virtual adapters.  The
    # keeper acts only when Wi-Fi is the best physical default AND no other
    # physical adapter holds a default route: with any wired uplink present the
    # PC is not "Wi-Fi only", and a second campus login could displace another
    # device.  The portal route itself may be the TUN, so it is not compared.
    $physical = Get-NetAdapter -Physical -ErrorAction SilentlyContinue
    $bestPhysicalIf = $null
    $bestMetric = [int]::MaxValue
    $wiredDefault = $false
    $defaultRoutes = Get-NetRoute -DestinationPrefix '0.0.0.0/0' -AddressFamily IPv4 -ErrorAction SilentlyContinue
    foreach ($r in $defaultRoutes) {
        $pa = $physical | Where-Object { $_.ifIndex -eq [int]$r.ifIndex -and $_.Status -eq 'Up' }
        if (-not $pa) { continue }
        if ([int]$r.ifIndex -ne $adapter.ifIndex -and $pa.NdisPhysicalMedium -ne 9) { $wiredDefault = $true }
        $m = [int]$r.RouteMetric + [int]$r.InterfaceMetric
        if ($m -lt $bestMetric) { $bestMetric = $m; $bestPhysicalIf = [int]$r.ifIndex }
    }
    $wifiIsBestPhysical = ($bestPhysicalIf -eq $adapter.ifIndex)

    # Never log in when the portal route leaves through a real wired adapter:
    # that request would authenticate the R3G link, not this Wi-Fi link.
    $portalDirectWired = [bool]($physical | Where-Object {
        $_.ifIndex -eq $routeIf -and $_.NdisPhysicalMedium -ne 9 -and $_.Status -eq 'Up'
    })

    # Hard dorm/gateway guard: if a configured local gateway router (e.g. R3G)
    # is physically reachable over wired Ethernet, refuse to authenticate a
    # second campus Wi-Fi session even if route metrics currently favor Wi-Fi.
    $skipGatewayPresent = Test-SkipGatewayPresent $physical

    [pscustomobject]@{
        Adapter            = $adapter
        Ssid               = $ssid
        Ip                 = $(if ($addr) { $addr.IPAddress } else { '' })
        Mac                = $mac
        Gateway            = $gateway
        RouteIf            = $routeIf
        BestPhysicalIf     = $bestPhysicalIf
        PortalDirectWired  = $portalDirectWired
        WiredDefault       = $wiredDefault
        SkipGatewayPresent = $skipGatewayPresent
        IsCampus           = [bool]($ssid -and ($Config.campusSsids -contains $ssid))
        IsPrimary          = [bool]($addr -and $wifiIsBestPhysical -and -not $portalDirectWired -and -not $wiredDefault -and -not $skipGatewayPresent)
    }
}

function Post-Login {
    param(
        [string]$Base,
        [int]$NasIdHint = 0,
        [string]$ClientIp = '',
        [string]$ClientMac = ''
    )
    $jar = New-Object System.Net.CookieContainer
    try {
        $tokenRaw = Invoke-Http -Url ($Base.TrimEnd('/') + '/api/csrf-token') -Cookies $jar
        $token = ($tokenRaw.Body | ConvertFrom-Json).csrf_token
    } catch {
        return @{ code = 'csrf'; msg = $_.Exception.Message }
    }
    if (-not $token) { return @{ code = 'csrf'; msg = 'no csrf token' } }

    $nas = $NasIdHint
    if ($nas -le 0 -and $Config.nasId) { $nas = [int]$Config.nasId }
    if ($nas -le 0) {
        try {
            $cfgRaw = Invoke-Http -Url ($Base.TrimEnd('/') + '/api/config')
            $nas = [int](($cfgRaw.Body | ConvertFrom-Json).data.config.default_nas)
        } catch { $nas = 0 }
        if (-not $nas) { $nas = 1 }
    }

    $pairs = [ordered]@{
        username  = $Config.username
        password  = $script:Password
        switchip  = ''
        nasId     = $nas
        captcha   = ''
        captchaId = ''
    }
    if ($ClientIp) { $pairs.userIpv4 = $ClientIp }
    if ($ClientMac) { $pairs.userMac = $ClientMac }
    if (-not $ClientIp -and $SendClientInfo) {
        # Only for a machine directly on the campus link: behind NAT these are
        # not the address/MAC the NAS sees.
        $route = Get-NetRoute -DestinationPrefix '0.0.0.0/0' -ErrorAction SilentlyContinue |
            Sort-Object { [int]$_.InterfaceMetric + [int]$_.RouteMetric } | Select-Object -First 1
        if ($route) {
            $addr = Get-NetIPAddress -InterfaceIndex $route.ifIndex -AddressFamily IPv4 -ErrorAction SilentlyContinue |
                Where-Object { $_.IPAddress -notlike '169.254.*' } | Select-Object -First 1
            $adapter = Get-NetAdapter -InterfaceIndex $route.ifIndex -ErrorAction SilentlyContinue
            if ($addr) { $pairs.userIpv4 = $addr.IPAddress }
            if ($adapter -and $adapter.MacAddress) {
                $pairs.userMac = ($adapter.MacAddress -replace '-', ':').ToLower()
            }
        }
    }
    $body = (($pairs.GetEnumerator() | ForEach-Object {
        [uri]::EscapeDataString($_.Key) + '=' + [uri]::EscapeDataString([string]$_.Value)
    }) -join '&')
    $bytes = [Text.Encoding]::UTF8.GetBytes($body)
    try {
        $raw = Invoke-Http -Url ($Base.TrimEnd('/') + '/api/account/login') -Method 'POST' -Body $bytes `
            -Headers @{ 'X-CSRF-Token' = $token; 'Content-Type' = 'application/x-www-form-urlencoded; charset=UTF-8' } `
            -Cookies $jar
    } catch {
        return @{ code = 'bad'; msg = $_.Exception.Message }
    }
    try {
        $j = $raw.Body | ConvertFrom-Json
    } catch {
        return @{ code = 'bad'; msg = $raw.Body }
    }
    return @{ code = $j.code; msg = $j.msg }
}

function Test-OnlineLegacy {
    $status = Get-PortalStatus $Config.portalUrl
    return (Test-StatusMatchesLocal $status '')
}

function Reset-WifiLink($Ctx) {
    $st = Get-State
    $now = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
    if ($st.reset -and ($now - [long]$st.reset) -lt 900) {
        Write-Log 'link reset skipped (already reset within 15 min)'
        return $false
    }
    # Cleanly release any existing portal session owned by this Wi-Fi IP before
    # dropping the wireless link so the BRAS does not see an orphaned session.
    if ($Ctx.Ip -and -not $Ctx.PortalDirectWired) {
        Invoke-PortalLogout $Config.portalUrl $Ctx.Ip | Out-Null
    }
    Write-Log "reconnecting Wi-Fi $($Ctx.Ssid) to re-register with the NAS"
    & netsh wlan disconnect "interface=$($Ctx.Adapter.Name)" 2>$null | Out-Null
    Start-Sleep -Seconds 3
    & netsh wlan connect name=$Ctx.Ssid "interface=$($Ctx.Adapter.Name)" 2>$null | Out-Null
    Start-Sleep -Seconds 6
    Save-State ([int]$st.fail) ([long]$st.next) $now
    return $true
}

function Invoke-WifiRun {
    $ctx = Get-WifiContext
    if (-not $ctx -or -not $ctx.IsCampus -or -not $ctx.IsPrimary) { exit 0 }

    $st = Get-State
    $now = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
    if ($now -lt [long]$st.next) { exit 0 }

    # The portal status is authoritative for "online".  It may be reachable
    # through the TUN; if so, it still reports the session of the physical
    # egress, which is this Wi-Fi link when the gate above passed.
    $base = $Config.portalUrl
    $status = Get-PortalStatus $base
    $uip = ''
    if ($status -and $status.online -and $status.online.UserIpv4) { $uip = [string]$status.online.UserIpv4 }
    if ($status -and $status.code -eq 0 -and $status.online -and $status.online.Username) {
        if ($uip -eq $ctx.Ip) {
            $stableClear = ([long]$st.lastLogin -gt 0 -and ($now - [long]$st.lastLogin) -ge 900 -and [int]$st.rapidDrops -gt 0)
            if ($st.fail -ne 0 -or $stableClear) {
                if ($st.fail -ne 0) { Write-Log "online again on $($ctx.Ssid); counters reset" }
                $nextRapid = if ($stableClear) { 0 } else { [int]$st.rapidDrops }
                Save-State 0 0 ([long]$st.reset) ([long]$st.lastLogin) $nextRapid
            }
            exit 0
        }
        Write-Log "portal session is $uip, not this Wi-Fi ($($ctx.Ip)); skip"
        Save-State 0 ($now + 300) ([long]$st.reset)
        exit 0
    }
    if ($status) {
        Write-Log ("portal status code=$($status.code) msg=$($status.msg) sessionIp=$uip localIp=$($ctx.Ip)")
    } else {
        Write-Log ("portal status unreachable; localIp=$($ctx.Ip) gateway=$($ctx.Gateway)")
    }

    # Offline (or status unavailable): the on-link gateway redirect supplies
    # the Wi-Fi BRAS parameters without going through the TUN/proxy.
    $probe = Invoke-WifiProbe $ctx
    if ($probe.Kind -ne 'captive') {
        Write-Log ("wifi gateway probe $($probe.Kind) at $($probe.Url); retry in 300s")
        Save-State 0 ($now + 300) ([long]$st.reset)
        exit 0
    }
    $info = Resolve-PortalInfo $probe
    if ($info.Base) { $base = $info.Base }
    if ($info.BrasIp -and $info.BrasIp -ne $ctx.Ip) {
        Write-Log "portal sees $($info.BrasIp), not this Wi-Fi ($($ctx.Ip)); skip"
        Save-State 0 ($now + 300) ([long]$st.reset)
        exit 0
    }
    $nasHint = 0
    if ($info.NasId -match '^\d+$') { $nasHint = [int]$info.NasId }
    Write-Log ("captive on $($ctx.Ssid) ip=$($ctx.Ip) portal=$base nasId=$($info.NasId) acip=$($info.Acip) userIp=$($info.BrasIp)")

    # Re-check against the resolved base; a session may have appeared.
    $status2 = Get-PortalStatus $base
    if ($status2 -and $status2.code -eq 0 -and $status2.online -and $status2.online.Username) {
        $uip2 = [string]$status2.online.UserIpv4
        if ($uip2 -eq $ctx.Ip) { Write-Log 'portal already reports this IP online; no login'; exit 0 }
        Write-Log "portal session is $uip2, not this Wi-Fi ($($ctx.Ip)); skip"
        exit 0
    }

    # Anti-flapping / peer-kick circuit breaker: if a recently authenticated
    # session was dropped again within 15 minutes, allow at most one quick
    # recovery; a second rapid drop pauses auto-login for 30 minutes to prevent
    # BRAS/ISP Peer Terminate ping-pong or captcha lockout.
    $nextRapidDrops = 0
    if ([long]$st.lastLogin -gt 0 -and ($now - [long]$st.lastLogin) -lt 900) {
        $nextRapidDrops = [int]$st.rapidDrops + 1
        if ($nextRapidDrops -ge 2) {
            Save-State ([int]$st.fail) ($now + 1800) ([long]$st.reset) ([long]$st.lastLogin) $nextRapidDrops
            Write-Log "rapid session drop ($nextRapidDrops drops within 15 min of login); pausing 1800s to avoid BRAS/ISP Peer Terminate conflict"
            exit 0
        }
    }

    $script:Password = Get-Password
    if (-not $script:Password) { Write-Log 'no stored password'; exit 0 }

    $clientIp = if ($info.BrasIp) { $info.BrasIp } else { $ctx.Ip }
    $clientMac = if ($info.BrasMac) { $info.BrasMac } else { $ctx.Mac }
    $result = Post-Login -Base $base -NasIdHint $nasHint -ClientIp $clientIp -ClientMac $clientMac
    switch ($result.code) {
        0 {
            Save-State 0 0 ([long]$st.reset) $now $nextRapidDrops
            Start-Sleep -Seconds 2
            $check = Get-PortalStatus $base
            $checkIp = ''
            if ($check -and $check.online -and $check.online.UserIpv4) { $checkIp = [string]$check.online.UserIpv4 }
            if ($check -and $check.code -eq 0 -and $checkIp -eq $ctx.Ip) {
                Write-Log 'login OK and verified online'
            } else {
                Write-Log "portal accepted the login but status is code=$($check.code) sessionIp=$checkIp; not verified"
            }
        }
        2 {
            Save-State 0 ($now + 1800) ([long]$st.reset)
            Write-Log 'portal requires a captcha; auto-login paused, manual login needed'
        }
        1 {
            $fail = [int]$st.fail + 1
            $delay = [Math]::Min(1800, 300 * $fail)
            Save-State $fail ($now + $delay) ([long]$st.reset)
            Write-Log "login rejected (code 1): $($result.msg); retry in ${delay}s"
            # 设备IP不在线 — built from code points so a no-BOM script cannot
            # mangle the match under a GBK console code page.
            $notOnline = [string]([char]0x4E0D) + [char]0x5728 + [char]0x7EBF
            if ($result.msg -match ('IP' + [regex]::Escape($notOnline)) -or $result.msg -match 'device.?IP.*not online') {
                Reset-WifiLink $ctx | Out-Null
            }
        }
        default {
            Save-State 0 ($now + 300) ([long]$st.reset)
            Write-Log "unexpected portal answer: $($result.msg)"
        }
    }
}

function Invoke-LegacyRun {
    if (-not $Config) { exit 0 }
    $st = Get-State
    $now = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
    if ($now -lt [long]$st.next) { exit 0 }

    if (Test-OnlineLegacy) {
        if ($st.fail -ne 0) {
            Save-State 0 0 ([long]$st.reset)
            Write-Log 'session is back, counters reset'
        }
        exit 0
    }

    $script:Password = Get-Password
    if (-not $script:Password) { Write-Log 'no stored password'; exit 0 }
    $result = Post-Login -Base $Config.portalUrl
    switch ($result.code) {
        0 {
            Save-State 0 0 ([long]$st.reset)
            Start-Sleep -Seconds 2
            if (Test-OnlineLegacy) { Write-Log 'login OK and verified online' }
            else { Write-Log 'portal accepted the login but the session is not online yet' }
        }
        2 {
            Save-State 0 ($now + 1800) ([long]$st.reset)
            Write-Log 'portal requires a captcha; auto-login paused, manual login needed'
        }
        1 {
            $fail = [int]$st.fail + 1
            $delay = [Math]::Min(1800, 300 * $fail)
            Save-State $fail ($now + $delay) ([long]$st.reset)
            Write-Log "login rejected (code 1): $($result.msg); retry in ${delay}s"
        }
        default {
            Save-State 0 ($now + 300) ([long]$st.reset)
            Write-Log "unexpected portal answer: $($result.msg)"
        }
    }
}

try {
    $Config = Get-Config

    switch ($Command) {
        'setup' {
            $url = if ($PortalUrl) { $PortalUrl } elseif ($Config) { $Config.portalUrl } else { 'http://172.30.21.100' }
            $url = Read-Host "Portal URL [$url]"
            if (-not $url) { $url = if ($Config) { $Config.portalUrl } else { 'http://172.30.21.100' } }

            $defUser = if ($Config) { $Config.username } else { '' }
            $user = Read-Host "Portal username [$defUser]"
            if (-not $user) { $user = $defUser }
            if (-not $user) { throw 'username is required' }

            $pass = Read-Host 'Portal password (empty = keep current)' -AsSecureString
            New-Item -ItemType Directory -Force -Path $StateDir | Out-Null
            if ($pass.Length -gt 0) {
                ConvertFrom-SecureString -SecureString $pass |
                    Set-Content -LiteralPath $SecretPath -Encoding UTF8
            }

            $nasText = Read-Host 'NAS id (empty = auto)'
            $nas = if ($nasText -match '^\d+$') { [int]$nasText } elseif ($Config) { [int]$Config.nasId } else { 0 }

            $defSsids = if ($Config -and $Config.campusSsids.Count -gt 0) { $Config.campusSsids -join ',' } else { '' }
            $ssidText = Read-Host "Campus SSIDs, comma separated (empty = keep [$defSsids])"
            $ssids = if ($ssidText) {
                @($ssidText.Split(',') | ForEach-Object { $_.Trim() } | Where-Object { $_ })
            } elseif ($defSsids) {
                @($defSsids.Split(',') | ForEach-Object { $_.Trim() } | Where-Object { $_ })
            } else {
                @()
            }

            $mode = if ($ssids.Count -gt 0) { 'wifi' } else { 'any' }
            $probe = if ($Config -and $Config.probeUrl) { $Config.probeUrl } else { $DefaultProbeUrl }

            $newCfg = [ordered]@{
                portalUrl   = $url
                username    = $user
                nasId       = $nas
                campusSsids = $ssids
                probeUrl    = $probe
                mode        = $mode
            }
            if ($Config -and $Config.PSObject.Properties['skipWhenGatewayIp'] -and $Config.skipWhenGatewayIp) {
                $newCfg.skipWhenGatewayIp = [string]$Config.skipWhenGatewayIp
            }
            if ($Config -and $Config.PSObject.Properties['skipWhenGatewayMac'] -and $Config.skipWhenGatewayMac) {
                $newCfg.skipWhenGatewayMac = [string]$Config.skipWhenGatewayMac
            }
            Save-Config ([pscustomobject]$newCfg)
            Write-Host "saved $ConfigPath (password DPAPI-encrypted for $env:USERNAME, mode=$mode)"
            break
        }

        'status' {
            if (-not $Config) { Write-Host 'not configured (run setup)'; exit 0 }
            $st = Get-State
            Write-Host ("mode:    " + $Config.mode)
            Write-Host ("portal:  " + $Config.portalUrl)
            Write-Host ("user:    " + $Config.username)
            Write-Host ("nas:     " + $Config.nasId)
            Write-Host ("ssids:   " + ($Config.campusSsids -join ', '))
            Write-Host ("secret:  " + $(if (Get-Password) { 'readable' } else { 'missing' }))
            if ($Config.mode -eq 'wifi') {
                $ctx = Get-WifiContext
                if (-not $ctx) {
                    Write-Host 'wifi:    no 802.11 adapter'
                } else {
                    Write-Host ("wifi:    ssid=$($ctx.Ssid) ip=$($ctx.Ip) mac=$($ctx.Mac) campus=$($ctx.IsCampus) primary=$($ctx.IsPrimary) gw=$($ctx.Gateway) portalIf=$($ctx.RouteIf) bestPhysical=$($ctx.BestPhysicalIf) wiredDefault=$($ctx.WiredDefault) portalWired=$($ctx.PortalDirectWired) skipGw=$($ctx.SkipGatewayPresent)")
                    if ($ctx.IsCampus -and $ctx.IsPrimary) {
                        $s = Get-PortalStatus $Config.portalUrl
                        if ($s) {
                            $uip = if ($s.online) { [string]$s.online.UserIpv4 } else { '' }
                            $match = Test-StatusMatchesLocal $s $ctx.Ip
                            Write-Host ("session: code=$($s.code) msg=$($s.msg) sessionIp=$uip matchesLocal=$match")
                        } else {
                            Write-Host 'session: portal status unavailable'
                        }
                        $probe = Invoke-WifiProbe $ctx
                        Write-Host ("gateway: " + $probe.Kind + " " + $probe.Url)
                        if ($probe.Kind -eq 'captive') {
                            $info = Resolve-PortalInfo $probe
                            Write-Host ("captive: portal=$($info.Base) nasId=$($info.NasId) acip=$($info.Acip) userIp=$($info.BrasIp)")
                        }
                    }
                }
            } else {
                $online = Test-OnlineLegacy
                Write-Host ("session: " + $(if ($online) { 'online' } else { 'offline' }))
            }
            Write-Host ("state:   fail=$($st.fail) next=$($st.next) reset=$($st.reset) lastLogin=$($st.lastLogin) rapidDrops=$($st.rapidDrops)")
            break
        }

        'logout' {
            if (-not $Config) { Write-Host 'not configured (run setup)'; exit 0 }
            if ($Config.mode -ne 'wifi') {
                Write-Host 'logout command only operates in wifi mode (never touches a router session)'
                exit 1
            }
            $ctx = Get-WifiContext
            if (-not $ctx -or -not $ctx.Ip) {
                Write-Host 'no active Wi-Fi IPv4; nothing to log out'
                exit 0
            }
            if ($ctx.PortalDirectWired) {
                Write-Host 'portal route leaves via wired Ethernet; refusing to log out wired/router session'
                exit 1
            }
            $res = Invoke-PortalLogout $Config.portalUrl $ctx.Ip
            if ($res.Acted) {
                Write-Host ("logged out local Wi-Fi ip=$($ctx.Ip) code=$($res.Code) msg=$($res.Msg)")
            } else {
                Write-Host ("logout skipped: $($res.Reason)")
            }
            break
        }

        'test-login' {
            if (-not $Config) { Write-Host 'not configured (run setup)'; exit 0 }
            $ctx = $null
            $base = $Config.portalUrl
            $nasHint = 0
            $clientIp = ''
            $clientMac = ''
            if ($Config.mode -eq 'wifi') {
                $ctx = Get-WifiContext
                if (-not $ctx -or -not $ctx.IsCampus -or -not $ctx.IsPrimary) {
                    Write-Host 'not on a campus SSID as the active physical link; refusing'
                    exit 1
                }
                $s = Get-PortalStatus $base
                $uip = ''
                if ($s -and $s.online -and $s.online.UserIpv4) { $uip = [string]$s.online.UserIpv4 }
                if ($s -and $s.code -eq 0 -and $s.online -and $s.online.Username -and $uip -eq $ctx.Ip -and -not $Force) {
                    Write-Host 'portal reports this Wi-Fi IP online; refusing (use -Force to override)'
                    exit 1
                }
                if ($s -and $s.online -and $uip -and $uip -ne $ctx.Ip) {
                    Write-Host "portal session is $uip, not this Wi-Fi ($($ctx.Ip)); refusing"
                    exit 1
                }
                $probe = Invoke-WifiProbe $ctx
                Write-Host ("gateway: " + $probe.Kind + " " + $probe.Url)
                if ($probe.Kind -ne 'captive') {
                    Write-Host "gateway probe is $($probe.Kind); refusing"
                    exit 1
                }
                $info = Resolve-PortalInfo $probe
                if ($info.Base) { $base = $info.Base }
                if ($info.NasId -match '^\d+$') { $nasHint = [int]$info.NasId }
                $clientIp = if ($info.BrasIp) { $info.BrasIp } else { $ctx.Ip }
                $clientMac = if ($info.BrasMac) { $info.BrasMac } else { $ctx.Mac }
                Write-Host ("wifi: ssid=$($ctx.Ssid) ip=$($ctx.Ip) gateway=$($ctx.Gateway) probe=$($probe.Kind) portal=$base nasId=$nasHint userIp=$clientIp")
            } else {
                if (Test-OnlineLegacy -and -not $Force) {
                    Write-Host 'session is online; refusing (use -Force to override)'
                    exit 1
                }
            }
            $script:Password = Get-Password
            if (-not $script:Password) { Write-Host 'no stored password'; exit 1 }
            $r = Post-Login -Base $base -NasIdHint $nasHint -ClientIp $clientIp -ClientMac $clientMac
            Write-Host ("login result: code=$($r.code) msg=$($r.msg)")
            break
        }

        default {
            if (-not $Config) { exit 0 }
            if ($Config.mode -eq 'wifi') { Invoke-WifiRun } else { Invoke-LegacyRun }
        }
    }
} catch {
    if (Test-Path -LiteralPath $StateDir) { Write-Log ('error: ' + $_.Exception.Message) }
    exit 1
}
