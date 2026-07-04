<#
.SYNOPSIS
  Reap orphaned / duplicate psmux server process trees (interim leak safety net).

.DESCRIPTION
  psmux runs one server process per session name (psmux/pmux/tmux `.exe server -s <NAME>`),
  each on a loopback TCP port tracked in ~/.psmux/<NAME>.port. A check->spawn race and
  the lack of a live-orphan reaper let duplicate/orphaned servers accumulate (each dragging
  a pwsh pane + conhost), eventually exhausting Windows desktop-heap/handles and taking
  down every terminal session at once.

  This script keeps only servers that are (a) listening on a currently-tracked port, or
  (b) hosting a live claude.exe, or (c) an ancestor of THIS script, or (d) younger than
  -MinAgeSeconds (avoids racing a legitimate just-started server). Everything else — the
  leaked duplicates and orphans — has its whole process tree terminated.

.PARAMETER WhatIf
  Preview what would be killed without terminating anything.

.PARAMETER MinAgeSeconds
  Don't reap servers younger than this (default 30) to avoid racing a fresh spawn.

.EXAMPLE
  pwsh -File scripts\reap-orphan-psmux.ps1 -WhatIf
  pwsh -File scripts\reap-orphan-psmux.ps1
#>
[CmdletBinding()]
param(
  [switch]$WhatIf,
  [int]$MinAgeSeconds = 30,
  # Only reap disposable `__warm__` standby duplicates; never touch a named
  # session server. Safe for unattended/scheduled use.
  [switch]$WarmOnly
)

$ErrorActionPreference = 'SilentlyContinue'
$serverImages = @('psmux.exe','pmux.exe','tmux.exe')

# --- snapshot process table ---
$all  = Get-CimInstance Win32_Process
$byId = @{}; $all | ForEach-Object { $byId[[int]$_.ProcessId] = $_ }

# --- preserve THIS caller's ancestry (never kill ourselves) ---
$preserve = New-Object System.Collections.Generic.HashSet[int]
$cur = $PID
while ($cur -and $byId.ContainsKey($cur)) { [void]$preserve.Add([int]$cur); $cur = [int]$byId[$cur].ParentProcessId; if ($cur -eq 0) { break } }

# --- tracked ports from the psmux registry ---
$tracked = @{}
Get-ChildItem "$env:USERPROFILE\.psmux" -Filter *.port -File | ForEach-Object {
  $p = (Get-Content $_.FullName -Raw).Trim()
  if ($p) { $tracked[$p] = $_.BaseName }
}

# --- helpers ---
$children = @{}
$all | ForEach-Object { $pp = [int]$_.ParentProcessId; if (-not $children.ContainsKey($pp)) { $children[$pp] = @() }; $children[$pp] += [int]$_.ProcessId }
function Get-Subtree([int]$root) {
  $out = @(); $q = [System.Collections.Queue]::new(); $q.Enqueue($root)
  while ($q.Count) { $n = $q.Dequeue(); if ($children.ContainsKey($n)) { foreach ($c in $children[$n]) { $out += $c; $q.Enqueue($c) } } }
  ,$out
}

$servers = $all | Where-Object { $serverImages -contains $_.Name -and $_.CommandLine -match '\bserver\b' }
$killSet = New-Object System.Collections.Generic.HashSet[int]
$report  = @()

foreach ($s in $servers) {
  $spid = [int]$s.ProcessId
  $ports = @((Get-NetTCPConnection -State Listen -OwningProcess $spid).LocalPort | Sort-Object -Unique)
  $sub   = @(Get-Subtree $spid)
  $sname = if ($s.CommandLine -match '-s\s+(\S+)') { $matches[1] } else { '?' }
  $ageSec = [int]((Get-Date) - $s.CreationDate).TotalSeconds

  $isTracked  = @($ports | Where-Object { $tracked.ContainsKey("$_") }).Count -gt 0
  $hasClaude  = @($sub  | Where-Object { $byId[$_].Name -eq 'claude.exe' }).Count -gt 0
  $isMine     = $preserve.Contains($spid) -or (@($sub | Where-Object { $preserve.Contains($_) }).Count -gt 0)
  $tooYoung   = $ageSec -lt $MinAgeSeconds

  $keep = $isTracked -or $hasClaude -or $isMine -or $tooYoung -or ($WarmOnly -and $sname -ne '__warm__')
  $report += [PSCustomObject]@{ PID=$spid; Sess=$sname; Port=($ports -join ','); Age_s=$ageSec; Tracked=$isTracked; Claude=$hasClaude; Mine=$isMine; Action=$(if($keep){'keep'}else{'REAP'}) }
  if (-not $keep) {
    [void]$killSet.Add($spid)
    foreach ($c in $sub) { if (-not $preserve.Contains($c)) { [void]$killSet.Add($c) } }
  }
}

$report | Sort-Object Action, Sess | Format-Table -AutoSize | Out-String | Write-Host
$killPids = @($killSet) | Where-Object { -not $preserve.Contains($_) } | Sort-Object -Unique

if ($killPids.Count -eq 0) { Write-Host "Nothing to reap. $($servers.Count) server(s), all kept." -ForegroundColor Green; return }

$byName = $killPids | ForEach-Object { $byId[$_].Name } | Group-Object | ForEach-Object { "$($_.Name)=$($_.Count)" }
Write-Host "Reaping $($killPids.Count) pids ($($byName -join ' ')) across $(@($report|?{$_.Action -eq 'REAP'}).Count) server tree(s)." -ForegroundColor Yellow

if ($WhatIf) { Write-Host "(-WhatIf: nothing terminated)" -ForegroundColor Cyan; return }
foreach ($k in $killPids) { Stop-Process -Id $k -Force -ErrorAction SilentlyContinue }
Start-Sleep -Milliseconds 500
$remaining = @(Get-CimInstance Win32_Process | Where-Object { $serverImages -contains $_.Name -and $_.CommandLine -match '\bserver\b' }).Count
Write-Host "Done. psmux server processes remaining: $remaining" -ForegroundColor Green
