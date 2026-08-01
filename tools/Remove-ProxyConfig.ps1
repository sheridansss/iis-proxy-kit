<#
.SYNOPSIS
    Removes a proxy site created by Apply-ProxyConfig.ps1.

.DESCRIPTION
    Deletes the IIS site and (if unused by other sites) its application pool.
    Server-level ARR settings (system.webServer/proxy, allowedServerVariables)
    are shared between all proxies on the machine and are left untouched.

.EXAMPLE
    .\Remove-ProxyConfig.ps1 -ProfilePath ..\profiles\demo.json -WhatIf
    .\Remove-ProxyConfig.ps1 -ProfilePath ..\profiles\demo.json -DeleteFiles
#>
[CmdletBinding(SupportsShouldProcess = $true)]
param(
    [Parameter(Mandatory = $true)]
    [string]$ProfilePath,

    # Also delete the site's physical directory (with the generated web.config).
    [switch]$DeleteFiles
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

$identity = [Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()
if (-not $identity.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    throw 'Administrator rights are required.'
}

$prof = Get-Content -LiteralPath $ProfilePath -Raw -Encoding UTF8 | ConvertFrom-Json
$siteName = [string](Get-ConfValue $prof 'siteName' '')
if (-not $siteName) { throw 'Profile has no siteName.' }
$appPoolName = [string](Get-ConfValue $prof 'appPoolName' '')
if (-not $appPoolName) { $appPoolName = $siteName }
$physicalPath = [string](Get-ConfValue $prof 'physicalPath' '')
if (-not $physicalPath) {
    $physicalPath = Join-Path (Join-Path $env:SystemDrive 'inetpub\proxy-sites') $siteName
}

Import-Module WebAdministration -ErrorAction Stop
$appcmd = Join-Path $env:windir 'System32\inetsrv\appcmd.exe'

# The ipSecurity allow-list lives in a <location> tag in applicationHost.config
# (see Apply-ProxyConfig.ps1). Clear it BEFORE deleting the site - appcmd
# addresses the location by site name.
$securityCfg = Get-ConfValue $prof 'security' $null
$allowIPs = @(Get-ConfValue $securityCfg 'allowIPs' @())
if ($allowIPs.Count -gt 0) {
    if ($PSCmdlet.ShouldProcess("site $siteName", 'clear ipSecurity <location>')) {
        $out = ((& $appcmd clear config $siteName '-section:system.webServer/security/ipSecurity' '/commit:apphost') | Out-String)
        if ($LASTEXITCODE -ne 0) { Write-Warning "appcmd clear ipSecurity: $($out.Trim())" }
        else { Write-Host "ipSecurity <location> for '$siteName' cleared." }
    }
}

$site = Get-Website | Where-Object { $_.Name -eq $siteName }
if ($site) {
    if ($PSCmdlet.ShouldProcess("site $siteName", 'remove')) {
        Remove-Website -Name $siteName
        Write-Host "Site '$siteName' removed."
    }
} else {
    Write-Host "Site '$siteName' does not exist."
}

if (Test-Path ("IIS:\AppPools\" + $appPoolName)) {
    $usedBy = @(Get-Website | Where-Object { $_.applicationPool -eq $appPoolName })
    if ($usedBy.Count -gt 0) {
        Write-Warning ("App pool '{0}' is still used by: {1} - not removed." -f $appPoolName, (($usedBy | ForEach-Object { $_.Name }) -join ', '))
    } elseif ($PSCmdlet.ShouldProcess("app pool $appPoolName", 'remove')) {
        Remove-WebAppPool -Name $appPoolName
        Write-Host "App pool '$appPoolName' removed."
    }
} else {
    Write-Host "App pool '$appPoolName' does not exist."
}

$backendCfg = Get-ConfValue $prof 'backend' $null
$farm = Get-ConfValue $backendCfg 'farm' $null
if ($null -ne $farm) {
    $farmName = [string](Get-ConfValue $farm 'name' '')
    if (-not $farmName) { $farmName = (($siteName -replace '[^A-Za-z0-9-]', '-') + '-farm') }
    # webFarms are managed via appcmd (see Apply-ProxyConfig.ps1 for why).
    $farmsXml = ((& $appcmd list config '-section:webFarms') | Out-String)
    if ($farmsXml -match ('<webFarm name="{0}"' -f [regex]::Escape($farmName))) {
        if ($PSCmdlet.ShouldProcess("webFarm $farmName", 'remove')) {
            $out = (& $appcmd set config '-section:webFarms' ("/-[name='{0}']" -f $farmName) '/commit:apphost') | Out-String
            if ($LASTEXITCODE -ne 0) { Write-Warning "appcmd remove farm: $($out.Trim())" }
            else { Write-Host "Server farm '$farmName' removed." }
        }
    } else {
        Write-Host "Server farm '$farmName' does not exist."
    }
}

$httpsCfg = Get-ConfValue $prof 'https' $null
if ($null -ne $httpsCfg) {
    $httpsPort = [int](Get-ConfValue $httpsCfg 'port' 443)
    $sslPath = "IIS:\SslBindings\0.0.0.0!$httpsPort"
    if (Test-Path $sslPath) {
        if ($PSCmdlet.ShouldProcess("SSL binding 0.0.0.0:$httpsPort", 'remove')) {
            Remove-Item $sslPath -Confirm:$false
            Write-Host "SSL binding for port $httpsPort removed. Certificates are kept in Cert:\LocalMachine\My (self-signed ones have FriendlyName 'iis-proxy-kit: $siteName')."
        }
    } else {
        Write-Host "SSL binding for port $httpsPort does not exist."
    }
}

if ($DeleteFiles -and (Test-Path -LiteralPath $physicalPath)) {
    if ($PSCmdlet.ShouldProcess($physicalPath, 'delete directory')) {
        Remove-Item -LiteralPath $physicalPath -Recurse -Force -Confirm:$false
        Write-Host "Directory '$physicalPath' deleted."
    }
}

Write-Host 'Server-level ARR settings were left untouched (shared between proxies).'
