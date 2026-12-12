#Requires -Version 7.0
<#
.SYNOPSIS
    Fake Azure CLI for the Pester tests on Windows (PowerShell port of scripts/tests/fixtures/bin/az).
.DESCRIPTION
    On Linux / macOS the Bash stub scripts/tests/fixtures/bin/az is found on PATH by pwsh and used directly. On Windows
    az.cmd (next to this file) forwards to this script. A distinct basename keeps PowerShell from invoking it in-process.
    Same lookup table (scripts/tests/fixtures/az-map*.tsv), same
    fixtures, same JSON conversion of .tsv fixtures (rows / list / scalar / raw).
#>
Set-StrictMode -Version Latest
$fix = Split-Path -Parent (Split-Path -Parent $PSScriptRoot)
$argList = @($args | ForEach-Object { [string]$_ })
$joined = [string]::Join(' ', $argList)
if ($env:AZ_STUB_LOG) { Add-Content -LiteralPath $env:AZ_STUB_LOG -Value $joined }
$fmt = 'json'
for ($i = 0; $i -lt $argList.Count - 1; $i++) { if ($argList[$i] -in @('-o', '--output')) { $fmt = $argList[$i + 1] } }

function ConvertTo-StubJson {
    param([string]$Text, [string]$Shape)
    $lines = @($Text -split "`r?`n" | Where-Object { $_ -ne '' })
    switch ($Shape) {
        'scalar' { return (ConvertTo-Json -InputObject ([string]($lines | Select-Object -First 1)) -Compress) }
        'list' { return (ConvertTo-Json -InputObject ([string[]]$lines) -Compress) }
        'rows' {
            $rows = foreach ($l in $lines) { , ([string[]]$l.Split("`t")) }
            return (ConvertTo-Json -InputObject @($rows) -Compress -Depth 5)
        }
        default { return $Text }
    }
}

function Write-Fixture {
    param([string]$Fixture, [string]$Shape)
    if ($Fixture.StartsWith('!')) { [Console]::Error.WriteLine("ERROR: $($Fixture.Substring(1))"); exit 1 }
    if ($Fixture.StartsWith('=')) {
        $lit = $Fixture.Substring(1).Replace('\t', "`t").Replace('\n', "`n")
        if ($fmt -eq 'tsv' -or $Shape -eq 'raw' -or -not $Shape) { [Console]::Out.WriteLine($lit) } else { [Console]::Out.WriteLine((ConvertTo-StubJson $lit $Shape)) }
        exit 0
    }
    $tsv = Join-Path $fix "$Fixture.tsv"; $json = Join-Path $fix "$Fixture.json"
    if ($fmt -eq 'tsv' -and (Test-Path $tsv)) { [Console]::Out.Write([IO.File]::ReadAllText($tsv)); exit 0 }
    if ($fmt -ne 'tsv' -and (Test-Path $json)) { [Console]::Out.Write([IO.File]::ReadAllText($json)); exit 0 }
    if (Test-Path $tsv) { [Console]::Out.WriteLine((ConvertTo-StubJson ([IO.File]::ReadAllText($tsv)) $Shape)); exit 0 }
    if (Test-Path $json) { [Console]::Out.Write([IO.File]::ReadAllText($json)); exit 0 }
    [Console]::Error.WriteLine("ERROR: az stub: fixture $Fixture not found"); exit 3
}

$scenario = if ($env:AZ_STUB_SCENARIO) { $env:AZ_STUB_SCENARIO } else { 'none' }
foreach ($map in @((Join-Path $fix "az-map.$scenario.tsv"), (Join-Path $fix 'az-map.tsv'))) {
    if (-not (Test-Path $map)) { continue }
    foreach ($entry in [IO.File]::ReadAllLines($map)) {
        if (-not $entry -or $entry.StartsWith('#')) { continue }
        $parts = $entry -split ' \| ', 3
        $pattern = $parts[0]; $fixture = if ($parts.Count -gt 1) { $parts[1] } else { '' }; $shape = if ($parts.Count -gt 2) { $parts[2] } else { '' }
        if ($joined -clike $pattern) { Write-Fixture $fixture $shape }
    }
}
[Console]::Error.WriteLine("ERROR: (ResourceNotFound) az stub: no fixture for: $joined")
exit 3
