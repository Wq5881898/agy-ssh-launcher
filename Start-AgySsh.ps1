#requires -Version 5.1
$agyArguments = @($args)
$ErrorActionPreference = 'Stop'
$configPath = Join-Path $PSScriptRoot 'config.json'
if (-not (Test-Path -LiteralPath $configPath -PathType Leaf)) { throw 'Run Install.ps1 first.' }
$settings = Get-Content -LiteralPath $configPath -Raw -Encoding UTF8 | ConvertFrom-Json

function Resolve-Executable([string]$preferred, [string]$command) {
    if ($preferred) {
        if (-not (Test-Path -LiteralPath $preferred -PathType Leaf)) { throw "File not found: $preferred" }
        return (Get-Item -LiteralPath $preferred).FullName
    }
    (Get-Command -Name $command -CommandType Application -ErrorAction Stop | Select-Object -First 1).Source
}

$agyDefault = Join-Path $env:LOCALAPPDATA 'agy\bin\agy.exe'
$sshDefault = Join-Path $env:SystemRoot 'System32\OpenSSH\ssh.exe'
$agyExe = Resolve-Executable $(if ($settings.AgyPath) { $settings.AgyPath } elseif (Test-Path -LiteralPath $agyDefault) { $agyDefault }) 'agy.exe'
$sshExe = Resolve-Executable $(if (Test-Path -LiteralPath $sshDefault) { $sshDefault }) 'ssh.exe'
$xrayExe = Resolve-Executable $settings.XrayPath 'xray.exe'
if ($settings.SshHost -notmatch '^[a-zA-Z0-9][a-zA-Z0-9.-]*\z' -or $settings.SshUser -notmatch '^[a-zA-Z0-9_][a-zA-Z0-9_.-]*\z' -or [int]$settings.SshPort -lt 1 -or [int]$settings.SshPort -gt 65535) {
    throw 'Invalid SSH host, user, or port in config.json.'
}

$identity = ''
if ($settings.IdentityFile) {
    $key = (Get-Item -LiteralPath $settings.IdentityFile).FullName
    if (-not (Test-Path -LiteralPath $key -PathType Leaf)) { throw 'IdentityFile is not a file.' }
    $identity = '-o IdentitiesOnly=yes -i "{0}"' -f $key
}

function Get-LoopbackPorts {
    $a = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback, 0)
    $b = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback, 0)
    try { $a.Start(); $b.Start(); $a.LocalEndpoint.Port; $b.LocalEndpoint.Port }
    finally { $b.Stop(); $a.Stop() }
}

function Watch-ProxyChildren {
    param($ssh, $sshArgs, $xray, $bridgeConfig, $socksPort, $httpPort, $stop, $ready, $logPath)
    $ErrorActionPreference = 'Stop'

    function Write-ProxyLog([string]$message) {
        Add-Content -LiteralPath $logPath -Encoding UTF8 -Value "$(Get-Date -Format o) $message"
    }

    function Start-Child($exe, $arguments, $inputText) {
        $p = [Diagnostics.Process]::new()
        $p.StartInfo.FileName = $exe
        $p.StartInfo.Arguments = $arguments
        $p.StartInfo.UseShellExecute = $false
        $p.StartInfo.CreateNoWindow = $true
        $p.StartInfo.RedirectStandardInput = $true
        $p.StartInfo.RedirectStandardError = $true
        $p.StartInfo.RedirectStandardOutput = $true
        $started = $false
        try {
            $started = $p.Start()
            if (-not $started) { throw "Could not start $exe" }
            $err = $p.StandardError.ReadToEndAsync()
            $out = $p.StandardOutput.ReadToEndAsync()
            if ($inputText) { $p.StandardInput.WriteLine($inputText) }
            $p.StandardInput.Close()
            [pscustomobject]@{ Process = $p; ErrorOutput = $err; Output = $out }
        } catch {
            try { if ($started -and -not $p.HasExited) { $p.Kill() } } finally { $p.Dispose() }
            throw
        }
    }

    function Test-Listener($child, [int]$port) {
        if (-not $child -or $child.Process.HasExited) { return $false }
        [bool](Get-NetTCPConnection -State Listen -LocalAddress '127.0.0.1' -LocalPort $port -OwningProcess $child.Process.Id -ErrorAction SilentlyContinue)
    }

    function Wait-Listener($child, [int]$port, [string]$name) {
        $timer = [Diagnostics.Stopwatch]::StartNew()
        do {
            if ($child.Process.HasExited) { throw "$name exited before listening on port $port." }
            if (Test-Listener $child $port) { return }
            if ($stop.WaitOne(250)) { throw 'Proxy startup cancelled.' }
        } while ($timer.Elapsed.TotalSeconds -lt 12)
        throw "$name did not start listening on port $port."
    }

    function Stop-Child($child, [string]$name, [string]$reason) {
        if (-not $child) { return }
        try {
            if (-not $child.Process.HasExited) {
                try { $child.Process.Kill() } catch { if (-not $child.Process.HasExited) { throw } }
                if (-not $child.Process.WaitForExit(3000)) { throw "$name did not stop." }
            }
            Write-ProxyLog "$name pid=$($child.Process.Id) $reason exit=$($child.Process.ExitCode)"
            if ($reason -ne 'session cleanup') {
                $detail = if ($child.ErrorOutput.Wait(500)) { $child.ErrorOutput.Result.Trim() }
                if (-not $detail -and $name -eq 'HTTP' -and $child.Output.Wait(500)) { $detail = $child.Output.Result.Trim() }
                if ($detail) {
                    $last = @($detail -split '\r?\n' | Select-Object -Last 10) -join ' | '
                    if ($last.Length -gt 3000) { $last = $last.Substring($last.Length - 3000) }
                    Write-ProxyLog "$name diagnostics: $last"
                }
            }
        } finally { $child.Process.Dispose() }
    }

    $tunnel = $null
    $bridge = $null
    $delay = 1
    try {
        Write-ProxyLog "session start socks=$socksPort http=$httpPort"
        while (-not $stop.WaitOne(0)) {
            try {
                if ($tunnel -and $tunnel.Process.HasExited) {
                    $exited = $tunnel; $tunnel = $null
                    Stop-Child $exited 'SSH' 'unexpected exit; reconnecting'
                }
                if ($bridge -and $bridge.Process.HasExited) {
                    $exited = $bridge; $bridge = $null
                    Stop-Child $exited 'HTTP' 'unexpected exit; restarting'
                }
                if (-not $tunnel) {
                    $tunnel = Start-Child $ssh $sshArgs $null
                    Wait-Listener $tunnel $socksPort 'SSH tunnel'
                    Write-ProxyLog "SSH ready pid=$($tunnel.Process.Id) socks=$socksPort"
                }
                if (-not $bridge) {
                    $bridge = Start-Child $xray 'run -c stdin:' $bridgeConfig
                    Wait-Listener $bridge $httpPort 'HTTP proxy'
                    Write-ProxyLog "HTTP ready pid=$($bridge.Process.Id) http=$httpPort"
                }
                $null = $ready.Set()
                $delay = 1
                $null = $stop.WaitOne(500)
            } catch {
                if ($stop.WaitOne(0)) { break }
                Write-ProxyLog "proxy startup failed; retry in ${delay}s: $($_.Exception.Message)"
                if ($tunnel -and -not (Test-Listener $tunnel $socksPort)) {
                    $failed = $tunnel; $tunnel = $null
                    Stop-Child $failed 'SSH' 'failed startup'
                }
                if ($bridge -and -not (Test-Listener $bridge $httpPort)) {
                    $failed = $bridge; $bridge = $null
                    Stop-Child $failed 'HTTP' 'failed startup'
                }
                $null = $stop.WaitOne($delay * 1000)
                $delay = [Math]::Min(20, $delay * 2)
            }
        }
    } finally {
        try { Stop-Child $bridge 'HTTP' 'session cleanup' } finally { Stop-Child $tunnel 'SSH' 'session cleanup' }
    }
}

$socksPort, $httpPort = Get-LoopbackPorts
$bridgeConfig = @{
    log = @{ access = 'none'; loglevel = 'warning' }
    inbounds = @(@{ listen = '127.0.0.1'; port = $httpPort; protocol = 'http'; settings = @{} })
    outbounds = @(@{ protocol = 'socks'; settings = @{ servers = @(@{ address = '127.0.0.1'; port = $socksPort }) } })
} | ConvertTo-Json -Depth 12 -Compress
$sshArgs = '-F none -NT -D 127.0.0.1:{0} -p {1} {2} -o BatchMode=yes -o StrictHostKeyChecking=yes -o ExitOnForwardFailure=yes -o ConnectTimeout=7 -o ServerAliveInterval=15 -o ServerAliveCountMax=2 {3}@{4}' -f $socksPort, [int]$settings.SshPort, $identity, $settings.SshUser, $settings.SshHost
$logDir = Join-Path $PSScriptRoot 'logs'
$null = [IO.Directory]::CreateDirectory($logDir)
$logPath = Join-Path $logDir ('proxy-{0}-{1}-{2}.log' -f (Get-Date -Format yyyyMMdd-HHmmss), $PID, $httpPort)
$stop = [Threading.ManualResetEvent]::new($false)
$ready = [Threading.ManualResetEvent]::new($false)
$worker = [PowerShell]::Create()
$run = $null
$saved = @{}
try {
    $null = $worker.AddScript(${function:Watch-ProxyChildren}.ToString())
    foreach ($arg in $sshExe, $sshArgs, $xrayExe, $bridgeConfig, $socksPort, $httpPort, $stop, $ready, $logPath) { $null = $worker.AddArgument($arg) }
    $run = $worker.BeginInvoke()
    if ([Threading.WaitHandle]::WaitAny(@($ready, $run.AsyncWaitHandle), 25000) -ne 0) { throw "SSH proxy did not start. See $logPath" }
    $proxy = "http://127.0.0.1:$httpPort"
    $values = @{ HTTP_PROXY = $proxy; HTTPS_PROXY = $proxy; NO_PROXY = 'localhost,127.0.0.1,::1'; ALL_PROXY = $null }
    foreach ($name in $values.Keys) {
        $saved[$name] = [Environment]::GetEnvironmentVariable($name, 'Process')
        [Environment]::SetEnvironmentVariable($name, $values[$name], 'Process')
    }
    & $agyExe @agyArguments
    $code = $LASTEXITCODE
} finally {
    $null = $stop.Set()
    try {
        foreach ($name in $saved.Keys) { [Environment]::SetEnvironmentVariable($name, $saved[$name], 'Process') }
    } finally {
        try { if ($run) { $null = $worker.EndInvoke($run) } }
        finally { $worker.Dispose(); $ready.Dispose(); $stop.Dispose() }
    }
}
exit $code
