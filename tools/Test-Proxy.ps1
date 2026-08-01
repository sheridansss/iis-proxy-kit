<#
.SYNOPSIS
    Smoke-tests an IIS reverse-proxy site created by Apply-ProxyConfig.ps1.

.DESCRIPTION
    Starts the mock SOAP backend (mock\soap_mock.py), then sends requests THROUGH
    the proxy and verifies:
      - WSDL is served and backend URLs are rewritten to the public ones
      - SOAP POST works and URLs inside the response body are rewritten
      - a client sending Accept-Encoding: gzip still gets a rewritten response
        (proves the Accept-Encoding strip works; otherwise HTTP 500.52)
      - Location header of redirects is rewritten
      - large responses pass through and are rewritten
      - large request bodies pass (40 MB > default 30 MB IIS limit)
      - slow backend responses are not killed by the proxy timeout
      - X-Forwarded-* headers reach the backend

    Does not require administrator rights.

.EXAMPLE
    .\Test-Proxy.ps1 -ProfilePath ..\profiles\demo.json
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)]
    [string]$ProfilePath,

    [switch]$SkipMock,
    [switch]$KeepMock,
    [string]$PythonExe = 'python',
    [int]$LargeResponseMB = 5,
    [int]$UploadMB = 40,
    [int]$SlowSeconds = 3
)

Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'

function Get-ConfValue {
    param($Object, [string]$Name, $Default)
    if ($null -ne $Object) {
        $p = $Object.PSObject.Properties[$Name]
        if ($null -ne $p -and $null -ne $p.Value) { return $p.Value }
    }
    return $Default
}

# --- profile -----------------------------------------------------------------

$prof = Get-Content -LiteralPath $ProfilePath -Raw -Encoding UTF8 | ConvertFrom-Json

$binding = Get-ConfValue $prof 'binding' $null
$port = [int](Get-ConfValue $binding 'port' 80)
$protocol = [string](Get-ConfValue $binding 'protocol' 'http')
$hostName = [string](Get-ConfValue $binding 'hostName' '')
if ($hostName) {
    Write-Warning "Profile binds host name '$hostName'; tests connect to localhost:$port. Make sure the site also answers on localhost, or add a hosts-file entry."
}
$proxyBase = '{0}://localhost:{1}' -f $protocol, $port

$backend = Get-ConfValue $prof 'backend' $null
$backendUrl = ([string](Get-ConfValue $backend 'url' '')).TrimEnd('/')
if (-not $backendUrl) { throw 'Profile has no backend.url' }
$backendUri = [Uri]$backendUrl
$advertise = $backendUri.GetLeftPart([System.UriPartial]::Authority)
$forwardHeaders = [bool](Get-ConfValue $backend 'forwardHeaders' $true)

$rewriteCfg = Get-ConfValue $prof 'responseRewrite' $null
$map = @(Get-ConfValue $rewriteCfg 'map' @())
if ($map.Count -eq 0) { throw 'Profile has no responseRewrite.map - nothing to verify.' }
$mapFrom = [string](Get-ConfValue $map[0] 'from' '')
$mapTo = [string](Get-ConfValue $map[0] 'to' '')

$setCookie = Get-ConfValue $rewriteCfg 'setCookieDomain' $null
$cookieFrom = ''
$cookieTo = ''
if ($null -ne $setCookie) {
    $cookieFrom = [string](Get-ConfValue $setCookie 'from' '')
    $cookieTo = [string](Get-ConfValue $setCookie 'to' '')
}

$farm = Get-ConfValue $backend 'farm' $null
$farmTimeout = $null
if ($null -ne $farm) { $farmTimeout = Get-ConfValue $farm 'timeoutSeconds' $null }

Write-Host ''
Write-Host ("Proxy   : {0}" -f $proxyBase)
Write-Host ("Backend : {0}  (mock advertises {1})" -f $backendUrl, $advertise)
Write-Host ("Rewrite : {0}  ->  {1}" -f $mapFrom, $mapTo)
Write-Host ''

# --- mock backend ------------------------------------------------------------

$mockProc = $null
$mockOut = Join-Path $env:TEMP 'soap_mock.out.log'
$mockErr = Join-Path $env:TEMP 'soap_mock.err.log'

if (-not $SkipMock) {
    if ($backendUri.Host -notin @('localhost', '127.0.0.1')) {
        throw "backend.url points to '$($backendUri.Host)' - start that backend yourself and re-run with -SkipMock."
    }
    $mockPath = (Resolve-Path (Join-Path $PSScriptRoot '..\mock\soap_mock.py')).Path
    $mockArgs = @('-u', ('"{0}"' -f $mockPath),
                  '--port', $backendUri.Port,
                  '--advertise', ('"{0}"' -f $advertise))
    $mockProc = Start-Process -FilePath $PythonExe -ArgumentList $mockArgs `
        -WindowStyle Hidden -PassThru `
        -RedirectStandardOutput $mockOut -RedirectStandardError $mockErr
    Write-Host ("Mock backend started (pid {0}), logs: {1}" -f $mockProc.Id, $mockOut)
}

# 127.0.0.1 rather than localhost: no IPv6/DNS ambiguity on CI runners.
$healthUrl = '{0}://127.0.0.1:{1}/health' -f $backendUri.Scheme, $backendUri.Port
$ready = $false
for ($i = 0; $i -lt 30; $i++) {
    try {
        $r = Invoke-WebRequest -Uri $healthUrl -UseBasicParsing -TimeoutSec 2
        if ($r.StatusCode -eq 200) { $ready = $true; break }
    } catch { Start-Sleep -Seconds 1 }
}
if (-not $ready) {
    $pythonCmd = Get-Command $PythonExe -ErrorAction SilentlyContinue
    Write-Host ("python resolved to: {0}" -f $(if ($pythonCmd) { $pythonCmd.Source } else { 'NOT FOUND' }))
    if ($mockProc) {
        Write-Host ("mock process exited: {0}; exit code: {1}" -f $mockProc.HasExited, $(if ($mockProc.HasExited) { $mockProc.ExitCode } else { 'n/a' }))
        Write-Host '--- mock stdout ---'
        try { Get-Content $mockOut -ErrorAction Stop | Write-Host } catch { Write-Host "stdout read failed: $($_.Exception.Message)" }
        Write-Host '--- mock stderr ---'
        try { Get-Content $mockErr -ErrorAction Stop | Write-Host } catch { Write-Host "stderr read failed: $($_.Exception.Message)" }
        Stop-Process -Id $mockProc.Id -Force -ErrorAction SilentlyContinue
    }
    throw "Backend did not answer on $healthUrl"
}

# --- test harness ------------------------------------------------------------

$results = New-Object System.Collections.Generic.List[object]

function Invoke-Check {
    param([string]$Name, [scriptblock]$Body)
    try {
        $detail = & $Body
        $results.Add([pscustomobject]@{ Test = $Name; Result = 'PASS'; Details = "$detail" })
        Write-Host ("  PASS  {0}" -f $Name) -ForegroundColor Green
    } catch {
        $results.Add([pscustomobject]@{ Test = $Name; Result = 'FAIL'; Details = $_.Exception.Message })
        Write-Host ("  FAIL  {0}  :: {1}" -f $Name, $_.Exception.Message) -ForegroundColor Red
    }
}

function Assert-That {
    param([bool]$Condition, [string]$Message)
    if (-not $Condition) { throw $Message }
}

# --- tests -------------------------------------------------------------------

try {
    Invoke-Check 'backend answers directly (bypassing proxy)' {
        $r = Invoke-WebRequest -Uri "$advertise/soap?wsdl" -UseBasicParsing -TimeoutSec 15
        Assert-That ($r.Content -match [regex]::Escape($mapFrom)) "backend WSDL does not contain '$mapFrom' - responseRewrite.map does not match reality"
        'backend WSDL contains the URL to be rewritten'
    }

    Invoke-Check 'WSDL through proxy: URLs rewritten' {
        $r = Invoke-WebRequest -Uri "$proxyBase/?wsdl" -UseBasicParsing -TimeoutSec 30
        Assert-That ($r.StatusCode -eq 200) "status $($r.StatusCode)"
        Assert-That ($r.Content -match [regex]::Escape($mapTo)) "response does not contain '$mapTo'"
        Assert-That ($r.Content -notmatch [regex]::Escape($mapFrom)) "backend URL '$mapFrom' leaked into the response"
        'soap:address and imports point to the public URL'
    }

    Invoke-Check 'SOAP POST through proxy: body URLs rewritten' {
        $envelope = '<?xml version="1.0" encoding="utf-8"?><soap:Envelope xmlns:soap="http://schemas.xmlsoap.org/soap/envelope/"><soap:Body><Echo xmlns="urn:mock-soap">ping</Echo></soap:Body></soap:Envelope>'
        $r = Invoke-WebRequest -Uri "$proxyBase/" -Method Post -Body $envelope `
            -ContentType 'text/xml; charset=utf-8' `
            -Headers @{ SOAPAction = '"urn:mock-soap/Echo"' } -UseBasicParsing -TimeoutSec 30
        Assert-That ($r.StatusCode -eq 200) "status $($r.StatusCode)"
        Assert-That ($r.Content -match [regex]::Escape("$mapTo/files/report.pdf")) 'documentUrl in SOAP body was not rewritten'
        Assert-That ($r.Content -match '<receivedBytes>\d+</receivedBytes>') 'backend did not report received bytes'
        'documentUrl rewritten to public host'
    }

    Invoke-Check 'client with Accept-Encoding: gzip (500.52 guard)' {
        $r = Invoke-WebRequest -Uri "$proxyBase/?wsdl" -Headers @{ 'Accept-Encoding' = 'gzip' } -UseBasicParsing -TimeoutSec 30
        Assert-That ($r.StatusCode -eq 200) "status $($r.StatusCode) - if 500.52, Accept-Encoding strip is not working"
        Assert-That ($r.Content -match [regex]::Escape($mapTo)) 'response was not rewritten'
        'Accept-Encoding stripped before backend, outbound rules applied'
    }

    Invoke-Check 'redirect: Location header rewritten' {
        # HttpWebRequest with AllowAutoRedirect=false: a 302 does not throw,
        # unlike Invoke-WebRequest -MaximumRedirection 0 on PowerShell 5.1.
        $req = [System.Net.WebRequest]::Create("$proxyBase/redirect")
        $req.AllowAutoRedirect = $false
        $req.Timeout = 30000
        $resp = $req.GetResponse()
        try { $location = "$($resp.Headers['Location'])" } finally { $resp.Close() }
        Assert-That ($location.StartsWith($mapTo)) "Location is '$location', expected it to start with '$mapTo'"
        "Location: $location"
    }

    Invoke-Check "large response ($LargeResponseMB MB) passes and is rewritten" {
        $r = Invoke-WebRequest -Uri "$proxyBase/large?mb=$LargeResponseMB" -UseBasicParsing -TimeoutSec 180
        Assert-That ($r.StatusCode -eq 200) "status $($r.StatusCode)"
        $mb = [math]::Round($r.RawContentLength / 1MB, 1)
        Assert-That ($r.RawContentLength -ge ($LargeResponseMB * 1MB * 0.9)) "got only $mb MB"
        Assert-That ($r.Content -notmatch [regex]::Escape($mapFrom)) 'backend URL leaked into large response'
        "received $mb MB, all URLs rewritten"
    }

    Invoke-Check "large request body ($UploadMB MB > default 30 MB limit)" {
        $bytes = New-Object byte[] ($UploadMB * 1MB)
        $r = Invoke-WebRequest -Uri "$proxyBase/upload" -Method Post -Body $bytes `
            -ContentType 'application/octet-stream' -UseBasicParsing -TimeoutSec 300
        Assert-That ($r.StatusCode -eq 200) "status $($r.StatusCode) - if 404.13, maxAllowedContentLength was not applied"
        Assert-That ($r.Content -match "<receivedBytes>$($bytes.Length)</receivedBytes>") "backend received wrong byte count: $($r.Content)"
        "$UploadMB MB accepted and fully delivered to backend"
    }

    Invoke-Check "slow backend response ($SlowSeconds s) survives" {
        $r = Invoke-WebRequest -Uri "$proxyBase/slow?seconds=$SlowSeconds" -UseBasicParsing -TimeoutSec ($SlowSeconds + 120)
        Assert-That ($r.StatusCode -eq 200) "status $($r.StatusCode) - proxy timeout killed the request?"
        Assert-That ($r.Content -match 'sleptSeconds') 'unexpected body'
        "backend slept $SlowSeconds s, proxy waited"
    }

    Invoke-Check 'X-Forwarded-* headers reach the backend' {
        $r = Invoke-WebRequest -Uri "$proxyBase/headers" -UseBasicParsing -TimeoutSec 30
        Assert-That ($r.Content -imatch 'X-Forwarded-For') 'X-Forwarded-For not seen by backend (added by ARR automatically)'
        if ($forwardHeaders) {
            Assert-That ($r.Content -imatch 'X-Forwarded-Host') 'X-Forwarded-Host not seen by backend'
            Assert-That ($r.Content -imatch 'X-Forwarded-Proto') 'X-Forwarded-Proto not seen by backend'
        }
        'forwarded headers present'
    }

    if ($cookieFrom) {
        Invoke-Check 'Set-Cookie: Domain attribute rewritten/stripped' {
            $r = Invoke-WebRequest -Uri "$proxyBase/cookie" -UseBasicParsing -TimeoutSec 30
            $setCookieHeader = "$($r.Headers['Set-Cookie'])"
            Assert-That ($setCookieHeader -match 'mocksession=') "no Set-Cookie in response (got: '$setCookieHeader')"
            Assert-That ($setCookieHeader -inotmatch ('domain=' + [regex]::Escape($cookieFrom))) "backend cookie domain '$cookieFrom' leaked through: $setCookieHeader"
            if ($cookieTo) {
                Assert-That ($setCookieHeader -imatch ('domain=' + [regex]::Escape($cookieTo))) "expected Domain=$cookieTo in: $setCookieHeader"
            }
            "Set-Cookie: $setCookieHeader"
        }
    }

    if ($null -ne $farmTimeout) {
        Invoke-Check "farm timeout enforced (request longer than $farmTimeout s gets 5xx)" {
            $seconds = [int]$farmTimeout + 4
            $status = 0
            try {
                $r = Invoke-WebRequest -Uri "$proxyBase/slow?seconds=$seconds" -UseBasicParsing -TimeoutSec ($seconds + 120)
                $status = [int]$r.StatusCode
            } catch {
                $resp = $null
                if ($_.Exception -is [System.Net.WebException]) { $resp = $_.Exception.Response }
                if ($null -eq $resp) { throw }
                $status = [int]$resp.StatusCode
            }
            Assert-That ($status -ge 500) "expected 5xx once the farm timeout fires, got HTTP $status"
            "proxy cut the request with HTTP $status as expected"
        }
    }
}
finally {
    if ($mockProc -and -not $KeepMock) {
        Stop-Process -Id $mockProc.Id -Force -ErrorAction SilentlyContinue
        Write-Host "`nMock backend stopped."
    } elseif ($mockProc) {
        Write-Host "`nMock backend left running (pid $($mockProc.Id))."
    }
}

# --- summary -----------------------------------------------------------------

Write-Host ''
$results | Format-Table -AutoSize | Out-String | Write-Host
$failed = @($results | Where-Object { $_.Result -eq 'FAIL' }).Count
if ($failed -gt 0) {
    Write-Host "$failed of $($results.Count) test(s) FAILED" -ForegroundColor Red
    exit 1
}
Write-Host "All $($results.Count) tests passed." -ForegroundColor Green
exit 0
