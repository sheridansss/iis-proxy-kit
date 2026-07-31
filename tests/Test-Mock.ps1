<#
.SYNOPSIS
    Self-test of the mock SOAP backend. No IIS and no admin rights required.

.EXAMPLE
    .\Test-Mock.ps1
#>
[CmdletBinding()]
param(
    [int]$Port = 9191,
    [string]$PythonExe = 'python'
)

Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'

$mockPath = (Resolve-Path (Join-Path $PSScriptRoot '..\mock\soap_mock.py')).Path
$base = "http://localhost:$Port"
$outLog = Join-Path $env:TEMP 'mock_selftest.out.log'
$errLog = Join-Path $env:TEMP 'mock_selftest.err.log'

$mock = Start-Process -FilePath $PythonExe `
    -ArgumentList @('-u', ('"{0}"' -f $mockPath), '--port', $Port) `
    -WindowStyle Hidden -PassThru `
    -RedirectStandardOutput $outLog -RedirectStandardError $errLog

$failures = 0

function Invoke-Check {
    param([string]$Name, [scriptblock]$Body)
    try {
        & $Body
        Write-Host ("  PASS  {0}" -f $Name) -ForegroundColor Green
    } catch {
        $script:failures++
        Write-Host ("  FAIL  {0}  :: {1}" -f $Name, $_.Exception.Message) -ForegroundColor Red
    }
}

function Assert-That {
    param([bool]$Condition, [string]$Message)
    if (-not $Condition) { throw $Message }
}

try {
    $ready = $false
    for ($i = 0; $i -lt 20; $i++) {
        try { $null = Invoke-WebRequest "$base/health" -UseBasicParsing -TimeoutSec 2; $ready = $true; break }
        catch { Start-Sleep -Milliseconds 500 }
    }
    if (-not $ready) {
        Get-Content $errLog -ErrorAction SilentlyContinue | Write-Host
        throw "mock did not start on $base"
    }

    Invoke-Check 'WSDL contains advertised URL' {
        $r = Invoke-WebRequest "$base/soap?wsdl" -UseBasicParsing
        Assert-That ($r.StatusCode -eq 200) "status $($r.StatusCode)"
        Assert-That ($r.Content -match [regex]::Escape("$base/soap")) 'advertised URL missing'
    }

    Invoke-Check 'gzips response when client sends Accept-Encoding' {
        $r = Invoke-WebRequest "$base/soap?wsdl" -Headers @{ 'Accept-Encoding' = 'gzip' } -UseBasicParsing
        Assert-That ("$($r.Headers['Content-Encoding'])" -eq 'gzip') 'response is not gzip-compressed'
    }

    Invoke-Check 'redirect carries absolute backend Location' {
        $req = [System.Net.WebRequest]::Create("$base/soap/redirect")
        $req.AllowAutoRedirect = $false
        $resp = $req.GetResponse()
        try { $location = "$($resp.Headers['Location'])" } finally { $resp.Close() }
        Assert-That ($location.StartsWith($base)) "Location: $location"
    }

    Invoke-Check 'upload reports received byte count' {
        $bytes = New-Object byte[] (2097152)
        $r = Invoke-WebRequest "$base/soap/upload" -Method Post -Body $bytes -ContentType 'application/octet-stream' -UseBasicParsing
        Assert-That ($r.Content -match '<receivedBytes>2097152</receivedBytes>') "unexpected body: $($r.Content)"
    }

    Invoke-Check 'large endpoint returns requested size' {
        $r = Invoke-WebRequest "$base/soap/large?mb=2" -UseBasicParsing
        Assert-That ($r.RawContentLength -ge 2MB) "got only $($r.RawContentLength) bytes"
    }

    Invoke-Check 'SOAP POST responds with document URL' {
        $r = Invoke-WebRequest "$base/soap" -Method Post -Body '<e/>' -ContentType 'text/xml' -UseBasicParsing
        Assert-That ($r.Content -match 'documentUrl') 'no documentUrl in response'
    }

    Invoke-Check 'headers endpoint echoes request headers' {
        $r = Invoke-WebRequest "$base/soap/headers" -UseBasicParsing
        Assert-That ($r.Content -imatch 'User-Agent') 'User-Agent not echoed'
    }
} finally {
    Stop-Process -Id $mock.Id -Force -ErrorAction SilentlyContinue
}

if ($failures -gt 0) {
    Write-Host "$failures check(s) FAILED" -ForegroundColor Red
    exit 1
}
Write-Host 'Mock selftest passed.' -ForegroundColor Green
exit 0
