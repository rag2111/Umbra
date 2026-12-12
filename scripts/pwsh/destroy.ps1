#Requires -Version 7.0
<#
.SYNOPSIS
    umbra destroy - terraform destroy with the same configuration; only UMBRA-created resources are destroyed (including
    Foundry resources deploy created; PowerShell twin of scripts/bash/destroy.sh).
.EXAMPLE
    ./umbra.ps1 destroy -Yes -Purge
#>
[CmdletBinding()]
param(
    [Alias('y')][switch]$Yes,
    [switch]$Purge,
    [Alias('c')][string]$Config = '',
    [Alias('o')][ValidateSet('table', 'json', 'records')][string]$Output = 'table',
    [switch]$NoColor,
    [Alias('h')][switch]$Help
)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'lib/Common.psm1') -Force

$usage = @'
Usage: ./umbra.ps1 destroy [-Yes] [-Purge] [-Config <file>] [-Output table|json]

  1. Lists the resources in the Terraform state (terraform state list, data sources excluded) = what will be destroyed
  2. Asks for confirmation (type the environment name) unless -Yes
  3. terraform -chdir=infra/terraform destroy -input=false -auto-approve -var config_path=<absolute config path>
     -var subscription_id=<active az subscription> [-var-file=.umbra/foundry-provision.tfvars.json]
  4. -Purge: purges the soft-deleted UMBRA Key Vault (az keyvault purge) and, with apim.mode new, the soft-deleted
     APIM (az apim deletedservice purge) so the names can be reused immediately
  5. Removes .umbra/outputs.json, .umbra/env, .umbra/env.ps1 and .umbra/foundry-provision.tfvars.json (stale)
Foundry resource groups / accounts (purged, so the name can be reused) / projects / deployments created by deploy
are destroyed. Pre-existing resources (apim.mode existing, Foundry resources that already existed) never are.

Parameters (kebab-case forms such as --yes / --purge are accepted through ./umbra.ps1)
  -Yes             Do not ask for confirmation (required when not running in a terminal)
  -Purge           Purge soft-deleted Key Vault / APIM after destroy
  -Config <file>   Configuration file (default config/umbra.config.yaml, env UMBRA_CONFIG)
  -Output <fmt>    table | json
  -NoColor         Disable colours
  -Help            This help

Exit codes: 0 destroyed (or nothing to destroy), 1 failed / not confirmed, 2 prerequisites missing
'@
if ($Help) { [Console]::Out.WriteLine($usage); exit 0 }

Initialize-UmbraCommand -Command 'destroy' -Config $Config -Output $Output -NoColor:$NoColor
if (-not (Import-UmbraConfig)) { exit (Complete-UmbraCommand) }
Write-UmbraSection 'Destroy UMBRA resources'
if (-not (Test-UmbraTerraform)) { exit (Complete-UmbraCommand) }
if (-not (Assert-UmbraAz)) { exit (Complete-UmbraCommand) }
$tf = Get-UmbraTerraformDir
$cfgPath = Get-UmbraConfigPath

$ErrorActionPreference = 'Continue'
$state = & terraform "-chdir=$tf" state list 2>$null
$src = $LASTEXITCODE
$ErrorActionPreference = 'Stop'
if ($src -ne 0) {
    Add-UmbraResult INFO destroy 'state' "no Terraform state in $tf - nothing to destroy"
    exit (Complete-UmbraCommand)
}
$res = [System.Collections.Generic.List[string]]::new()
Add-UmbraTable 'Resources that will be destroyed (terraform state)' @('Address')
foreach ($line in @($state)) {
    $l = [string]$line
    if (-not $l -or $l.StartsWith('data.') -or $l.Contains('.data.')) { continue }
    $res.Add($l); Add-UmbraTableRow @($l)
}
if ($res.Count -eq 0) {
    Add-UmbraResult INFO destroy 'state' 'the Terraform state holds no UMBRA resource - nothing to destroy'
    exit (Complete-UmbraCommand)
}
Add-UmbraResult INFO destroy 'scope' "$($res.Count) UMBRA resource(s), including Foundry resource groups / accounts / projects / deployments deploy created; pre-existing APIM and Foundry resources are data sources and stay untouched"

$ErrorActionPreference = 'Continue'
$kv = [string](& terraform "-chdir=$tf" output -raw key_vault_name 2>$null)
if ($LASTEXITCODE -ne 0) { $kv = Get-UmbraTerraformOutput -Name @('key_vault_name', 'keyvault_name') }
$ErrorActionPreference = 'Stop'
$envName = Get-UmbraConfigValue 'umbra.environment' 'dev'
if (-not $Yes) {
    if (-not [Console]::IsInputRedirected) {
        Write-UmbraPendingTable
        $ans = Read-Host -Prompt "Type the environment name '$envName' to destroy $($res.Count) resource(s)"
        if ($ans -cne $envName) {
            Add-UmbraResult FAIL destroy 'confirm' 'not confirmed - nothing destroyed'
            exit (Complete-UmbraCommand)
        }
    } else {
        Add-UmbraResult FAIL destroy 'confirm' 'not running in a terminal - pass --yes to destroy'
        exit (Complete-UmbraCommand)
    }
}
$sd = Get-UmbraStateDir
$provision = Join-Path $sd 'foundry-provision.tfvars.json'
$tfVars = [System.Collections.Generic.List[string]]::new([string[]]@('-var', "config_path=$cfgPath", '-var', "subscription_id=$((Get-UmbraAzAccount).SubscriptionId)"))
if (Test-Path -LiteralPath $provision -PathType Leaf) { $tfVars.Add("-var-file=$provision") }
if ((Invoke-UmbraTool (@('terraform', "-chdir=$tf", 'destroy', '-input=false', '-auto-approve') + $tfVars.ToArray())) -ne 0) {
    Add-UmbraResult FAIL destroy 'terraform destroy' 'failed - rerun ./umbra.sh destroy (idempotent)'
    exit (Complete-UmbraCommand)
}
Add-UmbraResult PASS destroy 'terraform destroy' "$($res.Count) resource(s) destroyed"

if ($Purge) {
    if ($kv) {
        $r = Invoke-UmbraAz @('keyvault', 'purge', '--name', $kv)
        if ($r.Ok) { Add-UmbraResult PASS destroy 'purge key vault' "$kv purged" }
        else { Add-UmbraResult WARN destroy 'purge key vault' "${kv}: $(Get-UmbraAzErrorSummary $r)" }
    } else {
        Add-UmbraResult INFO destroy 'purge key vault' 'Key Vault name unknown - nothing purged'
    }
    if ((Get-UmbraConfigValue 'apim.mode' 'existing') -eq 'new') {
        $apim = Get-UmbraConfigValue 'apim.name'; $loc = Get-UmbraConfigValue 'umbra.location'
        $r = Invoke-UmbraAz @('apim', 'deletedservice', 'purge', '--service-name', $apim, '--location', $loc)
        if ($r.Ok) { Add-UmbraResult PASS destroy 'purge apim' "$apim purged" }
        else { Add-UmbraResult WARN destroy 'purge apim' "${apim}: $(Get-UmbraAzErrorSummary $r)" }
    }
}
foreach ($f in @('outputs.json', 'env', 'env.ps1', 'foundry-provision.tfvars.json')) { Remove-Item -LiteralPath (Join-Path $sd $f) -Force -ErrorAction SilentlyContinue }
Add-UmbraResult INFO destroy 'local files' 'removed .umbra/outputs.json, .umbra/env, .umbra/env.ps1, .umbra/foundry-provision.tfvars.json'
exit (Complete-UmbraCommand)
