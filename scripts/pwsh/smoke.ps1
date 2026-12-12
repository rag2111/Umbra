#Requires -Version 7.0
<#
.SYNOPSIS
    umbra smoke - replays the dataset through the deployed APIM with the UMBRA emulator (PowerShell twin of
    scripts/bash/smoke.sh). The script stays az + PowerShell; it only launches the emulator executable.
.EXAMPLE
    ./umbra.ps1 smoke -Concurrency 4 -Repeat 1
#>
[CmdletBinding()]
param(
    [int]$Concurrency = 4,
    [int]$Repeat = 1,
    [string]$Limit = '',
    [string]$Lang = '',
    [string]$TokenLimitParam = '',
    [string]$Dataset = '',
    [Alias('c')][string]$Config = '',
    [Alias('o')][ValidateSet('table', 'json', 'records')][string]$Output = 'table',
    [switch]$NoColor,
    [Alias('h')][switch]$Help
)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'lib/Common.psm1') -Force

$usage = @'
Usage: ./umbra.ps1 smoke [-Concurrency 4] [-Repeat 1] [-Limit <n>] [-Lang python|dotnet]
                         [-TokenLimitParam max_tokens|max_completion_tokens]
                         [-Dataset <file.jsonl>] [-Config <file>] [-Output table|json]

Loads .umbra/env (./umbra.ps1 env) and runs the emulator against $UMBRA_ENDPOINT (Terraform output umbra_api_base_url):
  python:  PYTHONPATH=emulator/python/src python -m umbra_emulator run --config <cfg> --endpoint <url> --dataset <file>
           --api-key-env UMBRA_APIM_KEY --concurrency <n> --repeat <n> --token-limit-param <p> [--limit <n>]
  dotnet:  dotnet run --project emulator/dotnet/src/Umbra.Emulator -- run <same arguments>
The APIM subscription key (umbra-clients subscription) reaches the emulator through the environment variable
UMBRA_APIM_KEY (--api-key-env UMBRA_APIM_KEY), never on the command line. Python is used when available, .NET otherwise (-Lang forces one).

Parameters (kebab-case forms such as --concurrency / --repeat / --limit / --lang / --dataset are accepted through ./umbra.ps1)
  -Concurrency <n>   Parallel requests (default 4)
  -Repeat <n>        Replays of the dataset (default 1)
  -Limit <n>         Only the first <n> cases
  -Lang <lang>       python | dotnet
  -TokenLimitParam <p>  max_tokens | max_completion_tokens (default max_completion_tokens for a foundry
                     production, required by GPT-5 / o-series; max_tokens for external)
  -Dataset <file>    Dataset (default datasets/contoso-customer-support/cases.jsonl)
  -Config <file>     Configuration file (default config/umbra.config.yaml, env UMBRA_CONFIG)
  -Output <fmt>      table | json
  -NoColor           Disable colours
  -Help              This help

Exit codes: 0 emulator succeeded, 1 emulator failed, 2 .umbra/env / runtime missing
'@
if ($Help) { [Console]::Out.WriteLine($usage); exit 0 }
if ($Limit -and -not (Test-UmbraInteger $Limit)) { Write-UmbraUsageError '--concurrency, --repeat and --limit must be integers'; exit 2 }
$Lang = $Lang.ToLowerInvariant()
if ($Lang -and $Lang -notin @('python', 'dotnet')) { Write-UmbraUsageError '--lang must be python or dotnet'; exit 2 }
if ($TokenLimitParam -and $TokenLimitParam -cnotin @('max_tokens', 'max_completion_tokens')) { Write-UmbraUsageError '--token-limit-param must be max_tokens or max_completion_tokens'; exit 2 }

Initialize-UmbraCommand -Command 'smoke' -Config $Config -Output $Output -NoColor:$NoColor
if (-not (Import-UmbraConfig)) { exit (Complete-UmbraCommand) }
# Azure OpenAI accepts max_completion_tokens for every current model (GPT-5 / o-series reject max_tokens); the
# shadow fragment rewrites it to max_tokens for the candidates.
if (-not $TokenLimitParam) {
    $TokenLimitParam = if ((Get-UmbraConfigValue 'production.type' 'foundry') -eq 'foundry') { 'max_completion_tokens' } else { 'max_tokens' }
}
if (-not $Dataset) { $Dataset = Join-Path (Get-UmbraRoot) 'datasets/contoso-customer-support/cases.jsonl' }
$Dataset = Resolve-UmbraPath -Path $Dataset
Write-UmbraSection 'Smoke test through APIM'
if (-not (Import-UmbraEnvFile)) {
    Add-UmbraPrerequisiteFailure 'env' "$(Join-Path (Get-UmbraStateDir) 'env') not found - run ./umbra.sh env (after ./umbra.sh deploy)"
    exit (Complete-UmbraCommand)
}
if (-not $env:UMBRA_GATEWAY_URL) {
    Add-UmbraPrerequisiteFailure 'env' "UMBRA_GATEWAY_URL is empty in $(Join-Path (Get-UmbraStateDir) 'env')"
    exit (Complete-UmbraCommand)
}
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
$apiPath = if ($env:UMBRA_API_PATH) { $env:UMBRA_API_PATH } else { Get-UmbraConfigValue 'apim.api_path' 'umbra/openai' }
$endpoint = if ($env:UMBRA_ENDPOINT) { $env:UMBRA_ENDPOINT } else { "$($env:UMBRA_GATEWAY_URL.TrimEnd('/'))/$apiPath" }
$cmd = [System.Collections.Generic.List[string]]::new([string[]](Get-UmbraComponentCommand -Component emulator -Runtime $rt))
$cmd.AddRange([string[]]@('run', '--config', (Get-UmbraConfigPath), '--endpoint', $endpoint, '--dataset', $Dataset, '--api-key-env', 'UMBRA_APIM_KEY', '--concurrency', "$Concurrency", '--repeat', "$Repeat", '--token-limit-param', $TokenLimitParam))
if ($Limit) { $cmd.AddRange([string[]]@('--limit', $Limit)) }
Add-UmbraResult INFO smoke 'command' (Format-UmbraCommandLine $cmd.ToArray())
if ((Invoke-UmbraTool $cmd.ToArray()) -eq 0) {
    Add-UmbraResult PASS smoke 'emulator' "$($rt.Lang) emulator replayed $(Split-Path -Leaf $Dataset) against $endpoint"
    Add-UmbraResult INFO smoke 'next steps' "wait for the Shadow Dispatcher, then: ./umbra.sh evaluate --lang $($rt.Lang)"
} else {
    Add-UmbraResult FAIL smoke 'emulator' "$($rt.Lang) emulator failed against $endpoint"
}
exit (Complete-UmbraCommand)
