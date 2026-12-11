#Requires -Version 7.0
<#
.SYNOPSIS
    umbra env - writes .umbra/env and .umbra/env.ps1 from the Terraform outputs, including the APIM subscription
    key (PowerShell twin of scripts/bash/env.sh). Both files are mode 600.
.EXAMPLE
    ./umbra.ps1 env
    . ./.umbra/env.ps1
#>
[CmdletBinding()]
param(
    [string]$Outputs = '',
    [string]$ApimSubscription = '',
    [switch]$SkipKey,
    [Alias('c')][string]$Config = '',
    [Alias('o')][ValidateSet('table', 'json', 'records')][string]$Output = 'table',
    [switch]$NoColor,
    [Alias('h')][switch]$Help
)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'lib/Common.psm1') -Force

$usage = @'
Usage: ./umbra.ps1 env [-Outputs <file>] [-ApimSubscription <name>] [-SkipKey] [-Config <file>] [-Output table|json]

Reads the Terraform outputs (terraform output -json, saved to .umbra/outputs.json; or -Outputs <file>) and
writes .umbra/env and .umbra/env.ps1 with (Terraform output -> variable; outputs from infra/terraform/outputs.tf):
  apim_gateway_url -> UMBRA_GATEWAY_URL           umbra_api_path -> UMBRA_API_PATH
  umbra_api_base_url -> UMBRA_ENDPOINT            resource_group_name -> UMBRA_RESOURCE_GROUP
  key_vault_name -> UMBRA_KEYVAULT_NAME           key_vault_uri -> UMBRA_KEYVAULT_URI
  results_storage_account -> UMBRA_RESULTS_ACCOUNT  results_container -> UMBRA_RESULTS_CONTAINER (default captures)
  results_store -> UMBRA_RESULTS_STORE            cosmos_endpoint -> UMBRA_COSMOS_ENDPOINT
  scoreboard_url -> UMBRA_SCOREBOARD_URL          scoreboard_storage_account -> UMBRA_SCOREBOARD_ACCOUNT
  event_hub_namespace -> UMBRA_EVENTHUB_NAMESPACE   event_hub_name -> UMBRA_EVENTHUB_NAME
  dispatcher_name -> UMBRA_DISPATCHER_NAME        dispatcher_hosting -> UMBRA_DISPATCHER_HOSTING
  shadow_mode -> UMBRA_SHADOW_MODE                application_insights_name -> UMBRA_APPINSIGHTS_NAME
  plus UMBRA_CONFIG, UMBRA_APIM_NAME / UMBRA_APIM_RESOURCE_GROUP (from the config), UMBRA_APIM_SUBSCRIPTION and
  UMBRA_APIM_KEY = primary key of the APIM subscription umbra-clients (az rest POST
  .../service/<apim>/subscriptions/umbra-clients/listSecrets, as in the subscription_key_instructions output).
Missing outputs fall back to the configuration where possible.
Load the file with:  . ./.umbra/env.ps1      (Bash:  source .umbra/env)

Parameters (kebab-case forms such as --outputs / --apim-subscription / --skip-key are accepted through ./umbra.ps1)
  -Outputs <file>            Terraform outputs JSON (default: refresh from terraform, else .umbra/outputs.json)
  -ApimSubscription <name>   APIM subscription whose key is retrieved (default umbra-clients)
  -SkipKey                   Do not retrieve the APIM subscription key
  -Config <file>             Configuration file (default config/umbra.config.yaml, env UMBRA_CONFIG)
  -Output <fmt>              table | json
  -NoColor                   Disable colours
  -Help                      This help

Exit codes: 0 written, 1 gateway URL missing / write failed, 2 no Terraform outputs or az missing
'@
if ($Help) { [Console]::Out.WriteLine($usage); exit 0 }

function Get-FirstValue {
    param([string[]]$Names, [AllowEmptyString()][string]$Fallback = '')
    $v = Get-UmbraTerraformOutput -Name $Names
    if ($v) { return $v }
    return $Fallback
}

Initialize-UmbraCommand -Command 'env' -Config $Config -Output $Output -NoColor:$NoColor
if (-not (Import-UmbraConfig)) { exit (Complete-UmbraCommand) }
Write-UmbraSection 'Environment files'
$state = Get-UmbraStateDir
$null = New-Item -ItemType Directory -Path $state -Force
$saved = Join-Path $state 'outputs.json'
$tf = Get-UmbraTerraformDir
$refreshed = $false
if ($Outputs) {
    if (-not (Test-Path -LiteralPath $Outputs -PathType Leaf)) {
        Add-UmbraPrerequisiteFailure 'outputs' "file not found: $Outputs"
        exit (Complete-UmbraCommand)
    }
    if ((Resolve-UmbraPath -Path $Outputs) -ne (Resolve-UmbraPath -Path $saved)) {
        Copy-Item -LiteralPath $Outputs -Destination $saved -Force
        Set-UmbraFilePrivate -Path $saved
    }
    Add-UmbraResult INFO env 'outputs' "from $Outputs"
} else {
    if ((Get-Command -Name terraform -CommandType Application -ErrorAction SilentlyContinue) -and
        ((Test-Path -LiteralPath (Join-Path $tf '.terraform')) -or (Test-Path -LiteralPath (Join-Path $tf 'terraform.tfstate')))) {
        $ErrorActionPreference = 'Continue'
        $json = & terraform "-chdir=$tf" output -json 2>$null
        $orc = $LASTEXITCODE
        $ErrorActionPreference = 'Stop'
        $text = ([string[]]@($json) -join "`n").Trim()
        if ($orc -eq 0 -and $text -and $text -ne '{}') {
            [IO.File]::WriteAllText($saved, $text + "`n")
            Set-UmbraFilePrivate -Path $saved
            $refreshed = $true
            Add-UmbraResult INFO env 'outputs' 'refreshed from terraform output -json'
        }
    }
    if (-not $refreshed) {
        if (Test-Path -LiteralPath $saved) {
            Add-UmbraResult INFO env 'outputs' "from $saved"
        } else {
            Add-UmbraPrerequisiteFailure 'outputs' 'no Terraform outputs - run ./umbra.sh deploy first (or pass --outputs <file>)'
            exit (Complete-UmbraCommand)
        }
    }
}

$vars = [ordered]@{}
$gw = (Get-FirstValue @('apim_gateway_url')).TrimEnd('/')
$api = Get-FirstValue @('umbra_api_path') (Get-UmbraConfigValue 'apim.api_path' 'umbra/openai')
$ep = (Get-FirstValue @('umbra_api_base_url') $(if ($gw) { "$gw/$api" } else { '' })).TrimEnd('/')
$vars['UMBRA_CONFIG'] = Get-UmbraConfigPath
$vars['UMBRA_GATEWAY_URL'] = $gw
$vars['UMBRA_API_PATH'] = $api
$vars['UMBRA_ENDPOINT'] = $ep
$vars['UMBRA_APIM_NAME'] = Get-UmbraConfigValue 'apim.name'
$vars['UMBRA_APIM_RESOURCE_GROUP'] = Get-UmbraConfigValue 'apim.resource_group'
$vars['UMBRA_RESOURCE_GROUP'] = Get-FirstValue @('resource_group_name') (Get-UmbraConfigValue 'umbra.resource_group.name')
$vars['UMBRA_KEYVAULT_NAME'] = Get-FirstValue @('key_vault_name')
$vars['UMBRA_KEYVAULT_URI'] = Get-FirstValue @('key_vault_uri')
$vars['UMBRA_RESULTS_ACCOUNT'] = Get-FirstValue @('results_storage_account')
$vars['UMBRA_RESULTS_CONTAINER'] = Get-FirstValue @('results_container') 'captures'
$vars['UMBRA_RESULTS_STORE'] = Get-FirstValue @('results_store') (Get-UmbraConfigValue 'capture.results_store' 'blob')
$vars['UMBRA_COSMOS_ENDPOINT'] = Get-FirstValue @('cosmos_endpoint')
$vars['UMBRA_SCOREBOARD_URL'] = Get-FirstValue @('scoreboard_url')
$vars['UMBRA_SCOREBOARD_ACCOUNT'] = Get-FirstValue @('scoreboard_storage_account')
$vars['UMBRA_EVENTHUB_NAMESPACE'] = Get-FirstValue @('event_hub_namespace')
$vars['UMBRA_EVENTHUB_NAME'] = Get-FirstValue @('event_hub_name') (Get-UmbraConfigValue 'capture.event_hub.name')
$vars['UMBRA_DISPATCHER_NAME'] = Get-FirstValue @('dispatcher_name')
$vars['UMBRA_DISPATCHER_HOSTING'] = Get-FirstValue @('dispatcher_hosting') (Get-UmbraConfigValue 'dispatcher.hosting' 'function')
$vars['UMBRA_SHADOW_MODE'] = Get-FirstValue @('shadow_mode') (Get-UmbraConfigValue 'apim.shadow.mode' 'eventhub')
$vars['UMBRA_APPINSIGHTS_NAME'] = Get-FirstValue @('application_insights_name')
if (-not $ApimSubscription) { $ApimSubscription = 'umbra-clients' }
$vars['UMBRA_APIM_SUBSCRIPTION'] = $ApimSubscription

if (-not $gw) { Add-UmbraResult FAIL env 'gateway' 'no apim_gateway_url in the Terraform outputs' }
else { Add-UmbraResult PASS env 'gateway' $ep }

$key = ''
if ($SkipKey) {
    Add-UmbraResult INFO env 'apim key' 'skipped (--skip-key)'
} else {
    if (-not (Assert-UmbraAz)) { exit (Complete-UmbraCommand) }
    $az = Get-UmbraAzAccount
    $url = "https://management.azure.com/subscriptions/$($az.SubscriptionId)/resourceGroups/$($vars['UMBRA_APIM_RESOURCE_GROUP'])/providers/Microsoft.ApiManagement/service/$($vars['UMBRA_APIM_NAME'])/subscriptions/$ApimSubscription/listSecrets?api-version=2022-08-01"
    $r = Invoke-UmbraAz @('rest', '--method', 'post', '--url', $url, '--query', 'primaryKey', '-o', 'json')
    if ($r.Ok) {
        $key = ConvertTo-UmbraText $r.Data
        Add-UmbraResult PASS env 'apim key' "primary key of APIM subscription '$ApimSubscription' retrieved ($(Protect-UmbraSecret $key))"
    } else {
        Add-UmbraResult WARN env 'apim key' "could not read the key of APIM subscription '$ApimSubscription': $(Get-UmbraAzErrorSummary $r)"
    }
}
$vars['UMBRA_APIM_KEY'] = $key

$f = Join-Path $state 'env'; $fp = Join-Path $state 'env.ps1'
$header = "# UMBRA environment - generated by ./umbra.sh env on $(Get-UmbraTimestamp). Contains a secret: do not commit."
$sh = [System.Text.StringBuilder]::new(); $ps = [System.Text.StringBuilder]::new()
[void]$sh.Append("$header`n"); [void]$ps.Append("$header`n")
foreach ($k in $vars.Keys) {
    $v = [string]$vars[$k]
    [void]$sh.Append("export $k='" + $v.Replace("'", "'\''") + "'`n")
    [void]$ps.Append("`$env:$k = '" + $v.Replace("'", "''") + "'`n")
}
try {
    foreach ($pair in @(@($f, $sh), @($fp, $ps))) {
        [IO.File]::WriteAllText($pair[0], '')
        Set-UmbraFilePrivate -Path $pair[0]
        [IO.File]::WriteAllText($pair[0], $pair[1].ToString())
    }
} catch {
    Add-UmbraResult FAIL env 'write' "could not write $f"
    exit (Complete-UmbraCommand)
}
Add-UmbraTable "Environment ($f)" @('Variable', 'Value')
foreach ($k in $vars.Keys) {
    if ($k -eq 'UMBRA_APIM_KEY' -and $vars[$k]) { Add-UmbraTableRow @($k, (Protect-UmbraSecret $vars[$k])) }
    else { Add-UmbraTableRow @($k, [string]$vars[$k]) }
}
Add-UmbraResult PASS env 'files' "$f and $fp written (mode 600)"
Add-UmbraResult INFO env 'usage' 'source .umbra/env   |   PowerShell: . ./.umbra/env.ps1'
exit (Complete-UmbraCommand)
