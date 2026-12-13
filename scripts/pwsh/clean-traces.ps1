#Requires -Version 7.0
<#
.SYNOPSIS
    umbra clean traces - deletes the captured traffic (umbra-capture/v1 blobs written by the Shadow Dispatcher) so the
    next ./umbra.ps1 evaluate starts from a clean set of captures (PowerShell twin of scripts/bash/clean-traces.sh).
.EXAMPLE
    ./umbra.ps1 clean traces -Local -Yes
#>
[CmdletBinding()]
param(
    [string]$Prefix = 'captures/',
    [switch]$Local,
    [Alias('y')][switch]$Yes,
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
Usage: ./umbra.ps1 clean traces [-Prefix <prefix>] [-Local] [-Yes] [-DryRun] [-Config <file>] [-Output table|json]

Deletes the captures (traces) the Shadow Dispatcher wrote, so the next ./umbra.ps1 evaluate starts from scratch.
  1. Counts the capture blobs: az storage blob list --auth-mode login --account-name $UMBRA_RESULTS_ACCOUNT
     --container-name $UMBRA_RESULTS_CONTAINER --prefix <prefix> --num-results '*' --query 'length(@)' -o tsv
  2. Asks for confirmation (type the environment name) unless -Yes
  3. az storage blob delete-batch --auth-mode login --account-name $UMBRA_RESULTS_ACCOUNT
     --source $UMBRA_RESULTS_CONTAINER --pattern '<prefix>*'
  4. -Local: also removes the downloaded copies in .umbra/captures/
Values come from .umbra/env (./umbra.ps1 env). Only capture.results_store blob is supported. Stop the traffic and
let the dispatcher drain Event Hubs first: events still queued are written again after the clean. Application
Insights telemetry and the reports in results/<run-id> are never deleted.

Parameters (kebab-case forms such as --prefix / --local / --yes / --dry-run are accepted through ./umbra.ps1)
  -Prefix <prefix>   Blob name prefix to delete (default captures/, e.g. captures/2026/12/)
  -Local             Also remove the downloaded captures in .umbra/captures/
  -Yes               Do not ask for confirmation (required when not running in a terminal)
  -DryRun            Print the commands without running them
  -Config <file>     Configuration file (default config/umbra.config.yaml, env UMBRA_CONFIG)
  -Output <fmt>      table | json
  -NoColor           Disable colours
  -Help              This help

Exit codes: 0 cleaned (or nothing to clean), 1 failed / not confirmed, 2 prerequisites missing
'@
if ($Help) { [Console]::Out.WriteLine($usage); exit 0 }
if (-not $Prefix) { Write-UmbraUsageError '--prefix requires a value'; exit 2 }
if ($Prefix.IndexOfAny([char[]]'*?[') -ge 0) { Write-UmbraUsageError "--prefix is a literal blob name prefix (no '*', '?' or '[')"; exit 2 }

Initialize-UmbraCommand -Command 'clean traces' -Config $Config -Output $Output -NoColor:$NoColor
if (-not (Import-UmbraConfig)) { exit (Complete-UmbraCommand) }
Write-UmbraSection 'Clean traces'
$store = Get-UmbraConfigValue 'capture.results_store' 'blob'
if ($store -ne 'blob') {
    Add-UmbraPrerequisiteFailure 'results store' "capture.results_store is $store - clean traces only deletes blob captures"
    exit (Complete-UmbraCommand)
}
$null = Import-UmbraEnvFile
$account = Get-UmbraEnvValue 'UMBRA_RESULTS_ACCOUNT'
$container = if ($env:UMBRA_RESULTS_CONTAINER) { $env:UMBRA_RESULTS_CONTAINER } else { 'captures' }
if (-not $account) {
    Add-UmbraPrerequisiteFailure 'env' 'UMBRA_RESULTS_ACCOUNT not set - run ./umbra.sh env'
    exit (Complete-UmbraCommand)
}
$target = "$account/$container/$Prefix"
Add-UmbraResult INFO clean 'target' "$target*"

$localDir = Join-Path (Get-UmbraStateDir) 'captures'
$nLocal = 0
if ($Local -and (Test-Path -LiteralPath $localDir -PathType Container)) {
    $nLocal = @(Get-ChildItem -LiteralPath $localDir -Recurse -File -Force).Count
}
$listCmd = [string[]]@('az', 'storage', 'blob', 'list', '--auth-mode', 'login', '--account-name', $account, '--container-name', $container,
    '--prefix', $Prefix, '--num-results', '*', '--query', 'length(@)', '-o', 'tsv')
$delCmd = [string[]]@('az', 'storage', 'blob', 'delete-batch', '--auth-mode', 'login', '--account-name', $account, '--source', $container,
    '--pattern', "$Prefix*")

if ($DryRun) {
    Add-UmbraResult INFO clean 'list' (Format-UmbraCommandLine $listCmd)
    Add-UmbraResult INFO clean 'delete' (Format-UmbraCommandLine $delCmd)
    if ($Local) { Add-UmbraResult INFO clean 'local captures' "would remove $nLocal file(s) from $localDir" }
    Add-UmbraResult INFO clean 'dry run' 'nothing was executed'
    exit (Complete-UmbraCommand)
}

if (-not (Assert-UmbraAz)) { exit (Complete-UmbraCommand) }
$r = Invoke-UmbraAz @($listCmd[1..($listCmd.Count - 1)])
if (-not $r.Ok) {
    Add-UmbraResult FAIL clean 'list' "az storage blob list failed: $(Get-UmbraAzErrorSummary $r)"
    exit (Complete-UmbraCommand)
}
$countText = $r.Text.Trim()
$nBlob = 0
if (-not [int]::TryParse($countText, [ref]$nBlob)) {
    Add-UmbraResult FAIL clean 'list' "unexpected blob count from az storage blob list: '$countText'"
    exit (Complete-UmbraCommand)
}
if ($nBlob -eq 0) { Add-UmbraResult INFO clean 'captures' "no capture blob under $target - nothing to delete" }
else { Add-UmbraResult INFO clean 'captures' "$nBlob capture blob(s) under $target" }
if ($Local) { Add-UmbraResult INFO clean 'local captures' "$nLocal file(s) in $localDir" }
if ($nBlob -eq 0 -and $nLocal -eq 0) { exit (Complete-UmbraCommand) }

$envName = Get-UmbraConfigValue 'umbra.environment' 'dev'
if (-not $Yes) {
    if (-not [Console]::IsInputRedirected) {
        Write-UmbraPendingTable
        $ans = Read-Host -Prompt "Type the environment name '$envName' to delete $nBlob capture blob(s) and $nLocal local file(s)"
        if ($ans -cne $envName) {
            Add-UmbraResult FAIL clean 'confirm' 'not confirmed - nothing deleted'
            exit (Complete-UmbraCommand)
        }
    } else {
        Add-UmbraResult FAIL clean 'confirm' 'not running in a terminal - pass --yes to delete'
        exit (Complete-UmbraCommand)
    }
}

if ($nBlob -gt 0) {
    $r = Invoke-UmbraAz (@($delCmd[1..($delCmd.Count - 1)]) + @('-o', 'none'))
    if ($r.Ok) {
        Add-UmbraResult PASS clean 'delete' "$nBlob capture blob(s) deleted from $target*"
    } else {
        Add-UmbraResult FAIL clean 'delete' "az storage blob delete-batch failed: $(Get-UmbraAzErrorSummary $r)"
        exit (Complete-UmbraCommand)
    }
}
if ($nLocal -gt 0) {
    Remove-Item -LiteralPath $localDir -Recurse -Force
    Add-UmbraResult PASS clean 'local captures' "removed $nLocal file(s) from $localDir"
}
Add-UmbraResult INFO clean 'next' 'events still queued in Event Hubs are captured again; Application Insights telemetry is kept'
exit (Complete-UmbraCommand)
