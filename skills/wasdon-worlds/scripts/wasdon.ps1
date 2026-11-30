# Find the Wasdon CLI and run it: scripts/wasdon.ps1 <wasdon arguments>
#   -Where    print the executable that would run
#   -Install  install the release CLI (SHA-256 verified), then print it
# Lookup: $env:WASDON_CLI; Unity project Library/Wasdon/cli-path.txt and
# Library/Wasdon/SDK/bin/wasdon.exe; wasdon on PATH; %LOCALAPPDATA%\Wasdon\SDK.
param([switch]$Where, [switch]$Install, [Parameter(ValueFromRemainingArguments = $true)] $Rest)
$ErrorActionPreference = 'Stop'
$here = Split-Path -Parent $MyInvocation.MyCommand.Path

function Get-UnityRoot {
    $dir = (Get-Location).Path
    while ($dir) {
        if ((Test-Path (Join-Path $dir 'Assets')) -and (Test-Path (Join-Path $dir 'ProjectSettings'))) { return $dir }
        $parent = Split-Path -Parent $dir
        if ($parent -eq $dir) { break }
        $dir = $parent
    }
    return $null
}
function Test-Cli($p) {
    if (-not $p -or -not (Test-Path $p)) { return $false }
    & $p version *> $null
    return $LASTEXITCODE -eq 0
}
function Find-Cli {
    if (Test-Cli $env:WASDON_CLI) { return $env:WASDON_CLI }
    $root = Get-UnityRoot
    if ($root) {
        $pointer = Join-Path $root 'Library\Wasdon\cli-path.txt'
        if (Test-Path $pointer) { $p = (Get-Content $pointer -TotalCount 1); if (Test-Cli $p) { return $p } }
        $p = Join-Path $root 'Library\Wasdon\SDK\bin\wasdon.exe'
        if (Test-Cli $p) { return $p }
    }
    $cmd = Get-Command wasdon -ErrorAction SilentlyContinue
    if ($cmd -and (Test-Cli $cmd.Source)) { return $cmd.Source }
    $p = Join-Path $env:LOCALAPPDATA 'Wasdon\SDK\bin\wasdon.exe'
    if (Test-Cli $p) { return $p }
    return $null
}
function Install-Cli {
    $root = Get-UnityRoot
    $version = if ($env:WASDON_VERSION) { $env:WASDON_VERSION } else { 'latest' }
    if ($root) {
        $manifest = Join-Path $root 'Packages\vpm-manifest.json'
        if (-not $env:WASDON_VERSION -and (Test-Path $manifest)) {
            $json = Get-Content $manifest -Raw | ConvertFrom-Json
            $pkg = $json.dependencies.'io.github.anosatsuk124.wasdon'
            if ($pkg -and $pkg.version) { $version = 'v' + $pkg.version }
        }
        $prefix = Join-Path $root 'Library\Wasdon\SDK'
        & (Join-Path $here 'install-cli.ps1') -Prefix $prefix -Version $version | Write-Host
        Set-Content (Join-Path $root 'Library\Wasdon\cli-path.txt') (Join-Path $prefix 'bin\wasdon.exe')
    } else {
        & (Join-Path $here 'install-cli.ps1') -Version $version | Write-Host
    }
    return Find-Cli
}

if ($Where) { $c = Find-Cli; if (-not $c) { Write-Error "Wasdon CLI not found. Run: $PSCommandPath -Install"; exit 3 }; $c; exit 0 }
if ($Install) { Install-Cli; exit 0 }
$cli = Find-Cli
if (-not $cli) {
    if ($env:WASDON_AUTO_INSTALL -eq '1') { $cli = Install-Cli }
    else { Write-Error "Wasdon CLI not found. Install it (SHA-256 verified) with: $PSCommandPath -Install"; exit 3 }
}
& $cli @Rest
exit $LASTEXITCODE
