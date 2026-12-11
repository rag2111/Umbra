#Requires -Version 7.0
<#
.SYNOPSIS
    umbra demo - end-to-end demo. -DryRun: emulator dry-run -> evaluator with the mock judge -> scoreboard, no Azure
    at all. Without -DryRun: smoke + evaluate against the deployed environment (PowerShell twin of scripts/bash/demo.sh).
.EXAMPLE
    ./umbra.ps1 demo -DryRun
.EXAMPLE
    ./umbra.ps1 demo --dry-run
#>
[CmdletBinding()]
param(
    [switch]$DryRun,
    [string]$Lang = '',
    [string]$Dataset = '',
    [string]$RunId = '',
    [string]$Limit = '',
    [string]$Concurrency = '',
    [string]$Repeat = '',
    [Alias('c')][string]$Config = '',
    [Alias('o')][ValidateSet('table', 'json', 'records')][string]$Output = 'table',
    [switch]$NoColor,
    [Alias('h')][switch]$Help
)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'lib/Common.psm1') -Force

$usage = @'
Usage: ./umbra.ps1 demo -DryRun [-Lang python|dotnet] [-Dataset <file.jsonl>] [-RunId <id>] [-Limit <n>]
       ./umbra.ps1 demo [-Lang python|dotnet] [-Concurrency 4] [-Repeat 1] [-Limit <n>]

-DryRun (no Azure at all):
  1. python -m umbra_emulator dry-run --config <cfg> --dataset <file> --out .umbra/captures/<run-id>/captures.jsonl
  2. python -m umbra_evaluator run --config <cfg> --input <captures> --dataset <file> --out results/<run-id>
     --run-id <run-id> --mock-judge [--monthly-requests <evaluation.monthly_requests when numeric>]
  (PYTHONPATH emulator/python/src and evaluator/python/src)
  (.NET: dotnet run --project emulator/dotnet/src/Umbra.Emulator -- ... / evaluator/dotnet/src/Umbra.Evaluator.Cli -- ...)
Without -DryRun: ./umbra.ps1 smoke, then ./umbra.ps1 evaluate (captures downloaded from blob storage).

Parameters (kebab-case forms such as --dry-run / --lang / --run-id are accepted through ./umbra.ps1)
  -DryRun             Local, Azure-free pipeline test
  -Lang <lang>        python | dotnet (default: python when available, else dotnet)
  -Dataset <file>     Dataset (default datasets/contoso-customer-support/cases.jsonl)
  -RunId <id>         Run id (default dryrun-<UTC yyyyMMdd-HHmmss> / UTC yyyyMMdd-HHmmss)
  -Limit <n>          Only the first <n> cases
  -Concurrency <n>    Forwarded to smoke (live demo)
  -Repeat <n>         Forwarded to smoke (live demo)
  -Config <file>      Configuration file (default config/umbra.config.yaml, env UMBRA_CONFIG)
  -Output <fmt>       table | json
  -NoColor            Disable colours
  -Help               This help

Exit codes: 0 scoreboard produced, 1 a step failed, 2 runtime / dataset missing
'@
if ($Help) { [Console]::Out.WriteLine($usage); exit 0 }
$Lang = $Lang.ToLowerInvariant()
if ($Lang -and $Lang -notin @('python', 'dotnet')) { Write-UmbraUsageError '--lang must be python or dotnet'; exit 2 }
if ($Limit -and -not (Test-UmbraInteger $Limit)) { Write-UmbraUsageError '--limit must be an integer'; exit 2 }

Initialize-UmbraCommand -Command 'demo' -Config $Config -Output $Output -NoColor:$NoColor
if (-not (Import-UmbraConfig)) { exit (Complete-UmbraCommand) }
$cfgPath = Get-UmbraConfigPath
$pwsh = (Get-Process -Id $PID).Path

if (-not $DryRun) {
    Write-UmbraSection 'Live demo'
    $common = [System.Collections.Generic.List[string]]::new([string[]]@($pwsh, '-NoProfile', '-File'))
    $sargs = [System.Collections.Generic.List[string]]::new($common)
    $sargs.AddRange([string[]]@((Join-Path $PSScriptRoot 'smoke.ps1'), '-Config', $cfgPath))
    if ($Lang) { $sargs.AddRange([string[]]@('-Lang', $Lang)) }
    if ($Concurrency) { $sargs.AddRange([string[]]@('-Concurrency', $Concurrency)) }
    if ($Repeat) { $sargs.AddRange([string[]]@('-Repeat', $Repeat)) }
    if ($Limit) { $sargs.AddRange([string[]]@('-Limit', $Limit)) }
    $rc = Invoke-UmbraTool $sargs.ToArray()
    if ($rc -eq 2) { Add-UmbraPrerequisiteFailure 'smoke' 'smoke prerequisites missing (see above)'; exit (Complete-UmbraCommand) }
    if ($rc -ne 0) { Add-UmbraResult FAIL demo 'smoke' 'smoke failed'; exit (Complete-UmbraCommand) }
    Add-UmbraResult PASS demo 'smoke' 'dataset replayed through APIM'
    $eargs = [System.Collections.Generic.List[string]]::new($common)
    $eargs.AddRange([string[]]@((Join-Path $PSScriptRoot 'evaluate.ps1'), '-Config', $cfgPath))
    if ($Lang) { $eargs.AddRange([string[]]@('-Lang', $Lang)) }
    if ($RunId) { $eargs.AddRange([string[]]@('-RunId', $RunId)) }
    $rc = Invoke-UmbraTool $eargs.ToArray()
    if ($rc -eq 2) { Add-UmbraPrerequisiteFailure 'evaluate' 'evaluate prerequisites missing (see above)'; exit (Complete-UmbraCommand) }
    if ($rc -eq 0) { Add-UmbraResult PASS demo 'evaluate' 'scoreboard produced' } else { Add-UmbraResult FAIL demo 'evaluate' 'evaluate failed' }
    exit (Complete-UmbraCommand)
}

if (-not $RunId) { $RunId = 'dryrun-' + [DateTime]::UtcNow.ToString('yyyyMMdd-HHmmss') }
if (-not $Dataset) { $Dataset = Join-Path (Get-UmbraRoot) 'datasets/contoso-customer-support/cases.jsonl' }
$Dataset = Resolve-UmbraPath -Path $Dataset
Write-UmbraSection "Dry-run demo $RunId (no Azure)"
if (-not (Test-Path -LiteralPath $Dataset -PathType Leaf)) {
    Add-UmbraPrerequisiteFailure 'dataset' "dataset not found: $Dataset"
    exit (Complete-UmbraCommand)
}
$rt = Get-UmbraRuntime -Lang $Lang
if (-not $rt) {
    $want = if ($Lang) { $Lang } else { 'python or dotnet' }
    Add-UmbraPrerequisiteFailure 'runtime' "$want not found on PATH"
    exit (Complete-UmbraCommand)
}
$capDir = Join-Path (Get-UmbraStateDir) "captures/$RunId"
$captures = Join-Path $capDir 'captures.jsonl'
$outDir = Get-UmbraConfigValue 'evaluation.output_dir' 'results'
if (-not [IO.Path]::IsPathRooted($outDir)) { $outDir = Join-Path (Get-UmbraRoot) $outDir }
$outDir = Join-Path $outDir $RunId
$null = New-Item -ItemType Directory -Path $capDir -Force

$emu = [System.Collections.Generic.List[string]]::new([string[]](Get-UmbraComponentCommand -Component emulator -Runtime $rt))
$emu.AddRange([string[]]@('dry-run', '--config', $cfgPath, '--dataset', $Dataset, '--out', $captures))
if ($Limit) { $emu.AddRange([string[]]@('--limit', $Limit)) }
Add-UmbraResult INFO demo 'emulator' (Format-UmbraCommandLine $emu.ToArray())
if ((Invoke-UmbraTool $emu.ToArray()) -ne 0) {
    Add-UmbraResult FAIL demo 'emulator' "$($rt.Lang) emulator dry-run failed"
    exit (Complete-UmbraCommand)
}
if (-not (Test-Path -LiteralPath $captures) -or (Get-Item -LiteralPath $captures).Length -eq 0) {
    Add-UmbraResult FAIL demo 'emulator' "no captures written to $captures"
    exit (Complete-UmbraCommand)
}
$records = @([IO.File]::ReadAllLines($captures)).Count
Add-UmbraResult PASS demo 'emulator' "$records capture record(s) in $captures"

$ev = [System.Collections.Generic.List[string]]::new([string[]](Get-UmbraComponentCommand -Component evaluator -Runtime $rt))
$ev.AddRange([string[]]@('run', '--config', $cfgPath, '--input', $captures, '--dataset', $Dataset, '--out', $outDir, '--run-id', $RunId, '--mock-judge'))
$ev.AddRange((Get-UmbraMonthlyRequestArgument))
Add-UmbraResult INFO demo 'evaluator' (Format-UmbraCommandLine $ev.ToArray())
if ((Invoke-UmbraTool $ev.ToArray()) -ne 0) {
    Add-UmbraResult FAIL demo 'evaluator' "$($rt.Lang) evaluator failed"
    exit (Complete-UmbraCommand)
}
Add-UmbraResult PASS demo 'evaluator' "results in $outDir"
$board = Join-Path $outDir 'scoreboard.html'
if ((Test-Path -LiteralPath $board) -and (Test-Path -LiteralPath (Join-Path $outDir 'results.json'))) { Add-UmbraResult PASS demo 'scoreboard' $board }
else { Add-UmbraResult WARN demo 'scoreboard' "evaluator finished but $board or results.json was not found" }
exit (Complete-UmbraCommand)
