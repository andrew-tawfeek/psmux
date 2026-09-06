#requires -Version 7.0
<#
.SYNOPSIS
Build and stage a private local psmux with source and binary provenance.
.DESCRIPTION
Does not replace an installation, change PATH, or invoke psmux. The three
aliases are copies of one canonical executable, kept in a separate directory.
#>
[CmdletBinding()]
param([string]$OutputDirectory)
$ErrorActionPreference = 'Stop'
$repoRoot = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..'))
Push-Location $repoRoot
try {
    $commit = (& git rev-parse HEAD).Trim()
    if ($LASTEXITCODE -ne 0) { throw 'Cannot identify the source commit' }
    $status = @(& git status --porcelain --untracked-files=normal)
    $sourcePaths = @(& git ls-files --cached --others --exclude-standard -- src crates assets Cargo.toml Cargo.lock build.rs .cargo rust-toolchain.toml | Sort-Object -Unique)
    if ($LASTEXITCODE -ne 0) { throw 'Cannot enumerate source files' }
    $sourceRecords = @(foreach ($path in $sourcePaths) {
        if (Test-Path -LiteralPath $path -PathType Leaf) {
            [pscustomobject]@{ Path = $path; SHA256 = (Get-FileHash -LiteralPath $path).Hash }
        }
    })
    if (-not $OutputDirectory) {
        $OutputDirectory = Join-Path $repoRoot ('target\local-fork\' + $commit.Substring(0,12) + '-' + (Get-Date -Format 'yyyyMMdd-HHmmss'))
    }
    $OutputDirectory = [IO.Path]::GetFullPath($OutputDirectory)
    if (Test-Path -LiteralPath $OutputDirectory) { throw "Output directory already exists: $OutputDirectory" }
    $executable = $null
    & cargo build --locked --release --bin psmux --message-format=json-render-diagnostics | ForEach-Object {
        $message = $_ | ConvertFrom-Json
        if ($message.reason -eq 'compiler-artifact' -and $message.target.name -eq 'psmux' -and $message.executable) {
            $executable = $message.executable
        }
    }
    if ($LASTEXITCODE -ne 0) { throw 'Cargo build failed; no installation changed' }
    # Refuse to label a binary with a source snapshot that changed mid-build.
    if ((& git rev-parse HEAD).Trim() -ne $commit) { throw 'HEAD changed during the build; run again' }
    $afterPaths = @(& git ls-files --cached --others --exclude-standard -- src crates assets Cargo.toml Cargo.lock build.rs .cargo rust-toolchain.toml | Sort-Object -Unique)
    if (Compare-Object $sourcePaths $afterPaths) { throw 'Source file set changed during the build; run again' }
    foreach ($record in $sourceRecords) {
        if (-not (Test-Path -LiteralPath $record.Path) -or (Get-FileHash -LiteralPath $record.Path).Hash -ne $record.SHA256) {
            throw "Source changed during the build: $($record.Path); run again"
        }
    }
    # Use Cargo's actual artifact, including build.target/CARGO_TARGET_DIR.
    # Guessing target/release can accidentally stage a stale earlier build.
    if (-not $executable -or [IO.Path]::GetFileName($executable) -ne 'psmux.exe' -or -not (Test-Path -LiteralPath $executable)) {
        throw 'Cargo did not report a Windows psmux.exe artifact'
    }
    New-Item -ItemType Directory -Path $OutputDirectory | Out-Null
    foreach ($alias in @('psmux','tmux','pmux')) { Copy-Item -LiteralPath $executable -Destination (Join-Path $OutputDirectory ($alias + '.exe')) }
    # Preserve untracked/modified sources too; hashes alone cannot reconstruct them.
    $snapshotDir = Join-Path $OutputDirectory 'source'
    foreach ($record in $sourceRecords) {
        $destination = Join-Path $snapshotDir $record.Path
        New-Item -ItemType Directory -Path (Split-Path -Parent $destination) -Force | Out-Null
        Copy-Item -LiteralPath $record.Path -Destination $destination
        if ((Get-FileHash -LiteralPath $destination).Hash -ne $record.SHA256) {
            throw "Source snapshot changed during staging: $($record.Path); discard this output and build again"
        }
    }
    $diff = @(& git diff --binary HEAD -- src crates assets Cargo.toml Cargo.lock build.rs .cargo rust-toolchain.toml)
    [IO.File]::WriteAllLines((Join-Path $OutputDirectory 'source-changes.patch'), [string[]]$diff, [Text.UTF8Encoding]::new($false))
    $manifest = [ordered]@{
        BuiltUtc = [DateTime]::UtcNow.ToString('o'); Repository = $repoRoot; Commit = $commit
        Branch = (& git branch --show-current).Trim(); StatusBeforeBuild = $status
        Rust = (& rustc -Vv | Out-String).Trim(); Cargo = (& cargo -V | Out-String).Trim()
        Command = 'cargo build --locked --release --bin psmux --message-format=json-render-diagnostics'
        SourceFiles = $sourceRecords
        Binaries = @(Get-ChildItem -LiteralPath $OutputDirectory -Filter '*.exe' | ForEach-Object {
            [pscustomobject]@{ Name = $_.Name; Bytes = $_.Length; SHA256 = (Get-FileHash -LiteralPath $_.FullName).Hash }
        })
    }
    $manifest | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath (Join-Path $OutputDirectory 'build-manifest.json') -Encoding utf8NoBOM
    Write-Output "Staged local build: $OutputDirectory"
    Write-Output 'Run with a unique -L namespace and an explicit isolated PSMUX_DATA_DIR for development.'
} finally { Pop-Location }
