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

if ($DeleteFiles -and (Test-Path -LiteralPath $physicalPath)) {
    if ($PSCmdlet.ShouldProcess($physicalPath, 'delete directory')) {
        Remove-Item -LiteralPath $physicalPath -Recurse -Force -Confirm:$false
        Write-Host "Directory '$physicalPath' deleted."
    }
}

Write-Host 'Server-level ARR settings were left untouched (shared between proxies).'
