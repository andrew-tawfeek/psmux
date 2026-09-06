#requires -Version 7.0
<#
.SYNOPSIS
Collect local psmux evidence without invoking a psmux executable or cleaning state.
.DESCRIPTION
Old psmux clients run destructive startup cleanup even for ls and -V. This
collector reads files and the process table directly. -Probe sends only AUTH
and session-info to loopback, with bounded reads. Keys and pane contents are
never included. Reports still contain private local paths and session names.
#>
[CmdletBinding()]
param(
    [string]$DataDir,
    [string]$OutputPath,
    [switch]$Probe,
    [ValidateRange(100, 10000)][int]$TimeoutMs = 1500
)
$ErrorActionPreference = 'Stop'
if (-not $DataDir) {
    $DataDir = if ($env:PSMUX_DATA_DIR) { $env:PSMUX_DATA_DIR } else { Join-Path $env:USERPROFILE '.psmux' }
}
$DataDir = [IO.Path]::GetFullPath($DataDir)
$collectionErrors = [Collections.Generic.List[string]]::new()

function Read-RegistryText {
    param([string]$Path)
    try {
        if ((Get-Item -LiteralPath $Path).Length -gt 4096) { throw 'Registry value oversized' }
        return [IO.File]::ReadAllText($Path).Trim()
    } catch {
        $collectionErrors.Add("Registry read ($Path): " + $_.Exception.Message)
        return $null
    }
}

# CIM and Process.Path may omit an elevated server's executable even when the
# narrower Windows query right is available. Do not interpret that as death.
if (-not ('PsmuxDiagnostic.NativeProcess' -as [type])) {
    Add-Type -TypeDefinition @'
using System;
using System.Text;
using System.Runtime.InteropServices;
namespace PsmuxDiagnostic {
    public static class NativeProcess {
        [DllImport("kernel32.dll", SetLastError=true)]
        public static extern IntPtr OpenProcess(uint access, bool inherit, uint pid);
        [DllImport("kernel32.dll", CharSet=CharSet.Unicode, SetLastError=true)]
        public static extern bool QueryFullProcessImageName(IntPtr process, uint flags, StringBuilder name, ref uint size);
        [DllImport("kernel32.dll")]
        public static extern bool CloseHandle(IntPtr handle);
    }
}
'@
}

function Get-ProcessImagePath {
    param([uint32]$ProcessId)
    $handle = [PsmuxDiagnostic.NativeProcess]::OpenProcess(0x1000, $false, $ProcessId)
    if ($handle -eq [IntPtr]::Zero) { return $null }
    try {
        $buffer = [Text.StringBuilder]::new(32768)
        [uint32]$length = 32768
        if ([PsmuxDiagnostic.NativeProcess]::QueryFullProcessImageName($handle, 0, $buffer, [ref]$length)) {
            return $buffer.ToString()
        }
        return $null
    } finally { [void][PsmuxDiagnostic.NativeProcess]::CloseHandle($handle) }
}

function Read-BoundedLine {
    param([IO.Stream]$Stream, [int]$Limit = 16384)
    $bytes = [Collections.Generic.List[byte]]::new()
    $timer = [Diagnostics.Stopwatch]::StartNew()
    while ($bytes.Count -lt $Limit) {
        $remaining = $TimeoutMs - [int]$timer.ElapsedMilliseconds
        if ($remaining -le 0) { throw 'Response deadline exceeded' }
        $Stream.ReadTimeout = $remaining
        $b = $Stream.ReadByte()
        if ($b -lt 0) { throw 'Peer closed before a complete response line' }
        if ($b -eq 10) { return [Text.Encoding]::UTF8.GetString($bytes.ToArray()).TrimEnd("`r") }
        $bytes.Add([byte]$b)
    }
    throw 'Response exceeded 16 KiB'
}

function Get-SessionProbe {
    param([string]$BasePath, [int]$Port)
    $client = $null
    $timer = [Diagnostics.Stopwatch]::StartNew()
    $stage = 'key'
    try {
        $keyPath = $BasePath + '.key'
        if (-not (Test-Path -LiteralPath $keyPath)) { throw 'Key file missing' }
        if ((Get-Item -LiteralPath $keyPath).Length -gt 4096) { throw 'Key file oversized' }
        $key = [IO.File]::ReadAllText($keyPath).Trim()
        if (-not $key -or $key -match '[\r\n\x00]') { throw 'Key file malformed' }
        $stage = 'connect'
        $client = [Net.Sockets.TcpClient]::new()
        if (-not $client.ConnectAsync('127.0.0.1', $Port).Wait($TimeoutMs)) { throw 'Connect deadline exceeded' }
        $stream = $client.GetStream()
        $stream.WriteTimeout = $TimeoutMs
        $stage = 'authentication'
        $authBytes = [Text.Encoding]::UTF8.GetBytes("AUTH $key`n")
        $stream.Write($authBytes, 0, $authBytes.Length)
        $key = $null
        if ((Read-BoundedLine $stream) -ne 'OK') { throw 'Authentication rejected or unexpected reply' }
        $stage = 'session-info'
        $query = [Text.Encoding]::UTF8.GetBytes("session-info`n")
        $stream.Write($query, 0, $query.Length)
        $reply = Read-BoundedLine $stream
        if (-not $reply -or $reply.StartsWith('ERROR')) { throw 'Empty or error session-info reply' }
        return [pscustomobject]@{ Status = 'responsive'; Response = $reply; ElapsedMs = $timer.ElapsedMilliseconds }
    } catch {
        return [pscustomobject]@{ Status = 'inconclusive'; Stage = $stage; Error = $_.Exception.Message; ElapsedMs = $timer.ElapsedMilliseconds }
    } finally {
        $key = $null
        if ($client) { $client.Dispose() }
    }
}

$executables = @(foreach ($command in (Get-Command psmux,tmux,pmux -All -ErrorAction SilentlyContinue)) {
    if ($command.CommandType -ne 'Application') {
        [pscustomobject]@{ Name = $command.Name; Type = [string]$command.CommandType; Source = $command.Source }
        continue
    }
    try {
        $item = Get-Item -LiteralPath $command.Source
        [pscustomobject]@{
            Name = $command.Name; Type = 'Application'; Path = $item.FullName
            Bytes = $item.Length; ModifiedUtc = $item.LastWriteTimeUtc
            SHA256 = (Get-FileHash -LiteralPath $item.FullName -Algorithm SHA256).Hash
            ProductVersion = $item.VersionInfo.ProductVersion
        }
    } catch {
        $collectionErrors.Add("Executable read ($($command.Source)): " + $_.Exception.Message)
    }
})
try {
    $processes = @(Get-CimInstance Win32_Process | Where-Object Name -match '^(psmux|tmux|pmux)\.exe$' |
        Select-Object ProcessId,ParentProcessId,Name,ExecutablePath,CreationDate)
    foreach ($process in $processes) {
        if (-not $process.ExecutablePath) { $process.ExecutablePath = Get-ProcessImagePath $process.ProcessId }
    }
} catch { $processes = @(); $collectionErrors.Add('Process inventory: ' + $_.Exception.Message) }
try {
    $listeners = @(Get-NetTCPConnection -State Listen | Where-Object OwningProcess -in $processes.ProcessId |
        Select-Object LocalAddress,LocalPort,OwningProcess)
} catch { $listeners = @(); $collectionErrors.Add('Listener inventory: ' + $_.Exception.Message) }

try {
    $files = if (Test-Path -LiteralPath $DataDir) { @(Get-ChildItem -LiteralPath $DataDir -File) } else { @() }
} catch { $files = @(); $collectionErrors.Add('Registry enumeration: ' + $_.Exception.Message) }
$bases = @($files | Where-Object Extension -in '.port','.pid','.sid','.key' | Select-Object -ExpandProperty BaseName -Unique | Sort-Object)
$sessions = @(foreach ($base in $bases) {
    $basePath = Join-Path $DataDir $base
    $port = 0
    $serverPid = 0
    $hasPort = Test-Path -LiteralPath ($basePath + '.port')
    $portValid = $hasPort -and [int]::TryParse((Read-RegistryText ($basePath + '.port')), [ref]$port) -and $port -gt 0 -and $port -le 65535
    $hasPid = Test-Path -LiteralPath ($basePath + '.pid')
    if ($hasPid) { [void][int]::TryParse(((Read-RegistryText ($basePath + '.pid')) -split ':')[0], [ref]$serverPid) }
    $processPresent = @($processes | Where-Object ProcessId -eq $serverPid).Count -gt 0
    $ownedListener = @($listeners | Where-Object { $_.LocalPort -eq $port -and $_.OwningProcess -eq $serverPid }).Count -gt 0
    $result = if ($Probe -and $portValid) { Get-SessionProbe $basePath $port } else { $null }
    [pscustomobject]@{
        Name = $base; InternalWarm = ($base -eq '__warm__' -or $base.EndsWith('____warm__'))
        HasPort = $hasPort; PortValid = $portValid; Port = $(if ($portValid) { $port } else { $null })
        HasKey = (Test-Path -LiteralPath ($basePath + '.key')); HasPid = $hasPid
        HasSid = (Test-Path -LiteralPath ($basePath + '.sid')); RecordedPid = $serverPid
        PidSeenInMuxProcessTable = $processPresent; PortOwnedByRecordedPid = $ownedListener; Probe = $result
    }
})
$report = [ordered]@{
    CollectedUtc = [DateTime]::UtcNow.ToString('o'); DataDir = $DataDir
    Method = 'Read-only files/process table; no psmux executable invoked; optional AUTH + session-info only'
    Caveats = @('A missing executable path means unavailable access, not a dead process.', 'Inventory is a point-in-time snapshot; inconclusive probes do not prove a crash.')
    Environment = @{}; ExecutablesInResolutionOrder = $executables
    Processes = $processes; Listeners = $listeners; Sessions = $sessions
    Counts = @{ RegistryBases = $bases.Count; PortFiles = @($files | Where-Object Extension -eq '.port').Count; BasesWithoutPort = @($sessions | Where-Object { -not $_.HasPort }).Count }
    Errors = $collectionErrors.ToArray()
}
foreach ($name in @('USERPROFILE','HOME','PSMUX_DATA_DIR','PSMUX_SOCKET_NAME','PSMUX_SESSION','PSMUX_TARGET_SESSION','PSMUX_TARGET_FULL','TMUX','TMUX_PANE')) {
    $report.Environment[$name] = [Environment]::GetEnvironmentVariable($name)
}
$json = $report | ConvertTo-Json -Depth 9
if ($OutputPath) {
    $OutputPath = [IO.Path]::GetFullPath($OutputPath)
    New-Item -ItemType Directory -Path ([IO.Path]::GetDirectoryName($OutputPath)) -Force | Out-Null
    [IO.File]::WriteAllText($OutputPath, $json, [Text.UTF8Encoding]::new($false))
    Write-Output $OutputPath
} else { $json }
