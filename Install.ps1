#requires -Version 5.1
[CmdletBinding()]
param(
    [string]$SshHost,
    [string]$SshUser,
    [ValidateRange(1,65535)][int]$SshPort = 22,
    [string]$IdentityFile,
    [string]$XrayPath,
    [string]$AgyPath,
    [string]$InstallDir = (Join-Path $env:LOCALAPPDATA 'agy-ssh-launcher'),
    [switch]$NoPath
)
$ErrorActionPreference = 'Stop'

function Resolve-File([string]$path, [string]$label) {
    $path = [Environment]::ExpandEnvironmentVariables($path.Trim().Trim('"'))
    $item = Get-Item -LiteralPath $path
    if ($item.PSIsContainer) { throw "$label must be a file: $path" }
    $item.FullName
}

$InstallDir = [IO.Path]::GetFullPath($InstallDir)
if ($InstallDir.Contains(';')) { throw 'InstallDir cannot contain a semicolon.' }
$configPath = Join-Path $InstallDir 'config.json'
$reconfigure = -not (Test-Path -LiteralPath $configPath) -or $PSBoundParameters.ContainsKey('SshHost')

if ($reconfigure) {
    $interactive = -not $SshHost
    if (-not $SshHost) { $SshHost = Read-Host 'SSH host (Tailscale IP or DNS name)' }
    if (-not $SshUser) { $SshUser = Read-Host 'SSH username' }
    $SshHost = $SshHost.Trim()
    $SshUser = $SshUser.Trim()
    if ($SshHost -notmatch '^[a-zA-Z0-9][a-zA-Z0-9.-]*\z' -or $SshUser -notmatch '^[a-zA-Z0-9_][a-zA-Z0-9_.-]*\z') { throw 'Invalid SSH host or username.' }
    if (-not $XrayPath) {
        $xray = Get-Command xray.exe -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
        if ($xray) { $XrayPath = $xray.Source }
        else { $XrayPath = Read-Host 'Full path to xray.exe' }
    }
    if ($interactive -and -not $PSBoundParameters.ContainsKey('IdentityFile')) {
        $IdentityFile = Read-Host 'SSH private key path (Enter to use OpenSSH defaults)'
    }
    $XrayPath = Resolve-File $XrayPath 'XrayPath'
    if ($AgyPath) { $AgyPath = Resolve-File $AgyPath 'AgyPath' }
    if ($IdentityFile) { $IdentityFile = Resolve-File $IdentityFile 'IdentityFile' }
    $settings = [ordered]@{ SshHost=$SshHost; SshUser=$SshUser; SshPort=$SshPort; IdentityFile=$IdentityFile; XrayPath=$XrayPath; AgyPath=$AgyPath }
} else {
    foreach ($name in 'SshUser','SshPort','IdentityFile','XrayPath','AgyPath') {
        if ($PSBoundParameters.ContainsKey($name)) { throw 'Specify -SshHost when replacing the existing connection settings.' }
    }
}

$null = [IO.Directory]::CreateDirectory($InstallDir)
if ($PSScriptRoot -ine $InstallDir) {
    foreach ($file in 'Start-AgySsh.ps1','agy-ssh.cmd') {
        Copy-Item -LiteralPath (Join-Path $PSScriptRoot $file) -Destination (Join-Path $InstallDir $file) -Force
    }
}
if ($reconfigure) {
    $settings | ConvertTo-Json | Set-Content -LiteralPath $configPath -Encoding UTF8
}
if (-not $NoPath) {
    $userPath = [Environment]::GetEnvironmentVariable('Path', 'User')
    $entries = @($userPath -split ';' | Where-Object { $_ })
    if ($InstallDir -inotin $entries) {
        [Environment]::SetEnvironmentVariable('Path', (($entries + $InstallDir) -join ';'), 'User')
    }
    Write-Host 'Open a new terminal to use agy-ssh from PATH.'
}
Write-Host "Launcher: $(Join-Path $InstallDir 'agy-ssh.cmd')"
