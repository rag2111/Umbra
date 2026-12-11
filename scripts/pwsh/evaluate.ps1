#Requires -Version 7.0
<#
.SYNOPSIS
    umbra evaluate - downloads the captures from blob storage and runs the UMBRA evaluator; -Publish uploads the
    scoreboard to the static website (PowerShell twin of scripts/bash/evaluate.sh).
.EXAMPLE
    ./umbra.ps1 evaluate -Lang python -RunId run-001
#>
[CmdletBinding()]
param(
    [string]$Lang = '',
    [string]$RunId = '',
    [Alias('Input')][string]$InputPath = 'blob',
    [string]$Pattern = '',
    [string]$Rubric = '',
    [switch]$MockJudge,
    [switch]$Publish,
    [switch]$DryRun,
    [Alias('c')][string]$Config = '',
    [Alias('o')][ValidateSet('table', 'json', 'records')][string]$Output = 'table',
    [switch]$NoColor,
    [Alias('h')][switch]$Help
)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'lib/Common.psm1') -Force

$usage = @'
Usage: ./umbra.ps1 evaluate [-Lang python|dotnet] [-RunId <id>] [-Input <file.jsonl|dir|blob>] [-Pattern <glob>]
                            [-Rubric <file>] [-MockJudge] [-Publish] [-DryRun] [-Config <file>] [-Output table|json]

  1. -Input blob (default): az storage blob download-batch --auth-mode login --account-name $UMBRA_RESULTS_ACCOUNT
     --source $UMBRA_RESULTS_CONTAINER [--pattern <glob>] --destination .umbra/captures/<run-id>/
  2. python: PYTHONPATH=evaluator/python/src python -m umbra_evaluator run --config <cfg> --input <captures>
             --out results/<run-id> --run-id <run-id> [--rubric <file>] [--mock-judge] [--monthly-requests <n>]
     dotnet: dotnet run --project evaluator/dotnet/src/Umbra.Evaluator.Cli -- run <same arguments>
  3. -Publish: az storage blob upload --auth-mode login --container-name '$web' (runs/<run-id>/index.html and
     index.html) to the scoreboard static website account $UMBRA_SCOREBOARD_ACCOUNT
     (Terraform output scoreboard_storage_account).
Values come from .umbra/env (./umbra.ps1 env). The output directory is evaluation.output_dir (default results).

Parameters (kebab-case forms such as --lang / --run-id / --input / --mock-judge / --dry-run are accepted through ./umbra.ps1)
  -Lang <lang>       python | dotnet (default: python when available, else dotnet)
  -RunId <id>        Run id (default UTC yyyyMMdd-HHmmss)
  -Input <src>       blob (default), a captures .jsonl file or a directory
  -Pattern <glob>    Blob name pattern for download-batch
  -Rubric <file>     Rubric override (default judge.rubric)
  -MockJudge         Deterministic mock judge (no LLM calls)
  -Publish           Upload scoreboard.html to the static website
  -DryRun            Print the commands without running them
  -Config <file>     Configuration file (default config/umbra.config.yaml, env UMBRA_CONFIG)
  -Output <fmt>      table | json
  -NoColor           Disable colours
  -Help              This help

Exit codes: 0 evaluated, 1 download / evaluator / publish failed, 2 prerequisites missing
'@
if ($Help) { [Console]::Out.WriteLine($usage); exit 0 }
$Lang = $Lang.ToLowerInvariant()
if ($Lang -and $Lang -notin @('python', 'dotnet')) { Write-UmbraUsageError '--lang must be python or dotnet'; exit 2 }
if (-not $RunId) { $RunId = [DateTime]::UtcNow.ToString('yyyyMMdd-HHmmss') }
if ($RunId -notmatch '^[A-Za-z0-9._-]+$') { Write-UmbraUsageError "--run-id may only contain letters, digits, '.', '_' and '-'"; exit 2 }

Initialize-UmbraCommand -Command 'evaluate' -Config $Config -Output $Output -NoColor:$NoColor
if (-not (Import-UmbraConfig)) { exit (Complete-UmbraCommand) }
Write-UmbraSection "Evaluate run $RunId"
$null = Import-UmbraEnvFile
$outDir = Get-UmbraConfigValue 'evaluation.output_dir' 'results'
if (-not [IO.Path]::IsPathRooted($outDir)) { $outDir = Join-Path (Get-UmbraRoot) $outDir }
$outDir = Join-Path $outDir $RunId

# 1. captures --------------------------------------------------------------------------------------------------------
$src = $InputPath
if ($src -eq 'blob') {
    $account = Get-UmbraEnvValue 'UMBRA_RESULTS_ACCOUNT'
    $container = if ($env:UMBRA_RESULTS_CONTAINER) { $env:UMBRA_RESULTS_CONTAINER } else { 'captures' }
    $dest = Join-Path (Get-UmbraStateDir) "captures/$RunId"
    if (-not $account) {
        Add-UmbraPrerequisiteFailure 'env' 'UMBRA_RESULTS_ACCOUNT not set - run ./umbra.sh env (or pass --input <file>)'
        exit (Complete-UmbraCommand)
    }
    $dl = [System.Collections.Generic.List[string]]::new([string[]]@('az', 'storage', 'blob', 'download-batch', '--auth-mode', 'login', '--account-name', $account, '--source', $container, '--destination', $dest))
    if ($Pattern) { $dl.AddRange([string[]]@('--pattern', $Pattern)) }
    if ($DryRun) {
        Add-UmbraResult INFO evaluate 'download' (Format-UmbraCommandLine $dl.ToArray())
    } else {
        if (-not (Assert-UmbraAz)) { exit (Complete-UmbraCommand) }
        $null = New-Item -ItemType Directory -Path $dest -Force
        $r = Invoke-UmbraAz (@($dl.ToArray()[1..($dl.Count - 1)]) + @('-o', 'none'))
        if ($r.Ok) {
            $cnt = @(Get-ChildItem -Path $dest -Recurse -File).Count
            if ($cnt -eq 0) {
                $pn = if ($Pattern) { " ($Pattern)" } else { '' }
                Add-UmbraResult FAIL evaluate 'download' "no capture found in $account/$container$pn"
                exit (Complete-UmbraCommand)
            }
            Add-UmbraResult PASS evaluate 'download' "$cnt file(s) from $account/$container to $dest"
        } else {
            Add-UmbraResult FAIL evaluate 'download' "az storage blob download-batch failed: $(Get-UmbraAzErrorSummary $r)"
            exit (Complete-UmbraCommand)
        }
    }
    $src = $dest
} else {
    $src = Resolve-UmbraPath -Path $src
    if (-not (Test-Path -LiteralPath $src) -and -not $DryRun) {
        Add-UmbraPrerequisiteFailure 'input' "captures not found: $src"
        exit (Complete-UmbraCommand)
    }
}

# 2. evaluator --------------------------------------------------------------------------------------------------------
$rt = Get-UmbraRuntime -Lang $Lang
if (-not $rt) {
    if ($DryRun) {
        $rt = [pscustomobject]@{ Lang = $(if ($Lang) { $Lang } else { 'python' }); Python = 'python3' }
    } else {
        $want = if ($Lang) { $Lang } else { 'python or dotnet' }
        Add-UmbraPrerequisiteFailure 'runtime' "$want not found on PATH"
        exit (Complete-UmbraCommand)
    }
}
$cmd = [System.Collections.Generic.List[string]]::new([string[]](Get-UmbraComponentCommand -Component evaluator -Runtime $rt))
$cmd.AddRange([string[]]@('run', '--config', (Get-UmbraConfigPath), '--input', $src, '--out', $outDir, '--run-id', $RunId))
if ($Rubric) { $cmd.AddRange([string[]]@('--rubric', (Resolve-UmbraPath -Path $Rubric))) }
if ($MockJudge) { $cmd.Add('--mock-judge') }
$cmd.AddRange((Get-UmbraMonthlyRequestArgument))
if ($DryRun) {
    Add-UmbraResult INFO evaluate 'evaluator' (Format-UmbraCommandLine $cmd.ToArray())
} else {
    Add-UmbraResult INFO evaluate 'command' (Format-UmbraCommandLine $cmd.ToArray())
    if ((Invoke-UmbraTool $cmd.ToArray()) -eq 0) {
        Add-UmbraResult PASS evaluate 'evaluator' "$($rt.Lang) evaluator wrote $outDir"
        if (Test-Path -LiteralPath (Join-Path $outDir 'scoreboard.html')) { Add-UmbraResult INFO evaluate 'scoreboard' (Join-Path $outDir 'scoreboard.html') }
    } else {
        Add-UmbraResult FAIL evaluate 'evaluator' "$($rt.Lang) evaluator failed"
        exit (Complete-UmbraCommand)
    }
}

# 3. publish ---------------------------------------------------------------------------------------------------------
if ($Publish) {
    $acc = Get-UmbraEnvValue 'UMBRA_SCOREBOARD_ACCOUNT'
    if (-not $acc) {
        Add-UmbraPrerequisiteFailure 'env' 'UMBRA_SCOREBOARD_ACCOUNT (Terraform output scoreboard_storage_account) not set - run ./umbra.sh env'
        exit (Complete-UmbraCommand)
    }
    $board = Join-Path $outDir 'scoreboard.html'
    foreach ($name in @("runs/$RunId/index.html", 'index.html')) {
        $up = [string[]]@('az', 'storage', 'blob', 'upload', '--auth-mode', 'login', '--account-name', $acc, '--container-name', '$web', '--name', $name,
            '--file', $board, '--overwrite', '--content-type', 'text/html')
        if ($DryRun) {
            Add-UmbraResult INFO evaluate 'publish' (Format-UmbraCommandLine $up)
        } elseif (-not (Test-Path -LiteralPath $board)) {
            Add-UmbraResult FAIL evaluate 'publish' "$board not found"
            break
        } else {
            if (-not (Assert-UmbraAz)) { exit (Complete-UmbraCommand) }
            $r = Invoke-UmbraAz (@($up[1..($up.Count - 1)]) + @('-o', 'none'))
            if ($r.Ok) {
                $site = if ($env:UMBRA_SCOREBOARD_URL) { $env:UMBRA_SCOREBOARD_URL } else { "https://$acc.z*.web.core.windows.net" }
                Add-UmbraResult PASS evaluate 'publish' "$name -> $($site.TrimEnd('/'))/$name"
            } else {
                Add-UmbraResult FAIL evaluate 'publish' "upload of $name failed: $(Get-UmbraAzErrorSummary $r)"
            }
        }
    }
}
if ($DryRun) { Add-UmbraResult INFO evaluate 'dry run' 'nothing was executed' }
exit (Complete-UmbraCommand)
