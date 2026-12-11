#Requires -Version 7.0
<#
.SYNOPSIS
    umbra check foundry - Foundry / Azure OpenAI account readiness and deployments vs configuration (PowerShell twin
    of scripts/bash/check-foundry.sh).
.EXAMPLE
    ./umbra.ps1 check foundry -Name my-foundry -ResourceGroup rg-ai-prod
#>
[CmdletBinding()]
param(
    [Alias('n')][string]$Name = '',
    [Alias('g', 'Rg')][string]$ResourceGroup = '',
    [Alias('c')][string]$Config = '',
    [Alias('o')][ValidateSet('table', 'json', 'records')][string]$Output = 'table',
    [switch]$NoColor,
    [Alias('h')][switch]$Help
)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'lib/Common.psm1') -Force

$usage = @'
Usage: ./umbra.ps1 check foundry [-Name <account>] [-ResourceGroup <resource-group>] [-Config <file>] [-Output table|json]

Checks a Foundry (AIServices) / Azure OpenAI account (default: production.foundry_account_name /
production.foundry_resource_group): exists, region, kind, endpoint, local auth disabled, public network access,
and every deployment (model name / version / format, SKU type, capacity in TPM x1000 or PTU, RAI policy).
Verifies that the production deployment, the foundry candidates (and Fireworks-on-Foundry candidates) and the
judge configured on this account exist; candidates with create: true are checked against the region's model
catalog instead (format, version, SKU, retirement, capacity <= max, EU Data Boundary, DataZone).

Parameters (kebab-case forms such as --name / --rg / --resource-group are accepted through ./umbra.ps1)
  -Name, -n <account>                 Foundry / Azure OpenAI account name
  -ResourceGroup, -Rg, -g <rg>        Resource group of the account
  -Config <file>                      Configuration file (default config/umbra.config.yaml, env UMBRA_CONFIG)
  -Output <fmt>                       table | json
  -NoColor                            Disable colours
  -Help                               This help

Example
  ./umbra.ps1 check foundry -Name my-foundry -ResourceGroup rg-ai-prod

Exit codes: 0 OK, 1 blocking problem, 2 az missing or not signed in
'@
if ($Help) { [Console]::Out.WriteLine($usage); exit 0 }

function Format-Capacity {
    param([string]$Sku, [string]$Capacity)
    if (-not $Capacity -or $Capacity -eq 'null') { return '-' }
    if ($Sku -like '*Provisioned*') { return "$Capacity PTU" }
    $whole = $Capacity.Split('.')[0]
    if (Test-UmbraInteger $whole) { return "$Capacity ($([long]$whole * 1000) TPM)" }
    return $Capacity
}

Initialize-UmbraCommand -Command 'check foundry' -Config $Config -Output $Output -NoColor:$NoColor
if (-not (Import-UmbraConfig)) { exit (Complete-UmbraCommand) }
if (-not $Name) { $Name = Get-UmbraConfigValue 'production.foundry_account_name' }
if (-not $ResourceGroup) { $ResourceGroup = Get-UmbraConfigValue 'production.foundry_resource_group' }
if (-not $Name -or -not $ResourceGroup) {
    Write-UmbraUsageError 'account name and resource group are required (-Name/-ResourceGroup or production.foundry_*)'
    exit 2
}
Write-UmbraSection "Foundry account $Name ($ResourceGroup)"
if (-not (Assert-UmbraAz)) { exit (Complete-UmbraCommand) }

$show = Invoke-UmbraAz @('cognitiveservices', 'account', 'show', '-n', $Name, '-g', $ResourceGroup, '--query',
    '[location, kind, properties.endpoint, to_string(properties.disableLocalAuth), properties.publicNetworkAccess, properties.provisioningState, sku.name, properties.customSubDomainName]', '-o', 'json')
if (-not $show.Ok) {
    if (Test-UmbraAzNotFound $show) {
        Add-UmbraResult FAIL foundry 'exists' "$Name not found in $ResourceGroup - UMBRA never creates Foundry accounts (check production.foundry_* / foundry_account_name)"
    } else {
        Add-UmbraResult FAIL foundry 'exists' "could not read $Name in ${ResourceGroup}: $(Get-UmbraAzErrorSummary $show)"
    }
    exit (Complete-UmbraCommand)
}
$l = ConvertTo-UmbraList $show.Data
$loc = Get-UmbraCell $l 0; $kind = Get-UmbraCell $l 1; $endpoint = Get-UmbraCell $l 2; $dla = Get-UmbraCell $l 3; $pna = Get-UmbraCell $l 4
$state = Get-UmbraCell $l 5; $asku = Get-UmbraCell $l 6; $subdomain = Get-UmbraCell $l 7
$askuText = if ($asku) { $asku } else { 'n/a' }
$stateText = if ($state) { $state } else { 'unknown' }
Add-UmbraResult PASS foundry 'exists' "$Name in $ResourceGroup ($loc), sku $askuText, provisioning state $stateText"
if ($kind -in @('AIServices', 'OpenAI')) { Add-UmbraResult PASS foundry 'kind' $kind }
else {
    $kindText = if ($kind) { $kind } else { 'unknown' }
    Add-UmbraResult WARN foundry 'kind' "kind $kindText - UMBRA expects AIServices (Foundry) or OpenAI"
}
$endpointText = if ($endpoint) { $endpoint } else { 'n/a' }
$subText = if ($subdomain) { " (custom subdomain $subdomain)" } else { '' }
Add-UmbraResult INFO foundry 'endpoint' "$endpointText$subText"
if ($dla.ToLowerInvariant() -eq 'true') {
    Add-UmbraResult PASS foundry 'local auth' 'disabled - keyless access through managed identities (recommended)'
} else {
    Add-UmbraResult INFO foundry 'local auth' 'API keys enabled - UMBRA uses managed identities; consider disableLocalAuth: true'
}
$pnaText = if ($pna) { $pna } else { 'Enabled' }
if ($pnaText -eq 'Disabled') {
    Add-UmbraResult WARN foundry 'public network' 'publicNetworkAccess Disabled - APIM and the Shadow Dispatcher need private endpoint connectivity'
} else {
    Add-UmbraResult PASS foundry 'public network' "publicNetworkAccess $pnaText"
}

# deployments ----------------------------------------------------------------------------------------------------
$deps = [ordered]@{}
Add-UmbraTable "Deployments in $Name" @('Deployment', 'Model', 'Version', 'Format', 'SKU', 'Capacity', 'RAI policy', 'State')
$dl = Invoke-UmbraAz @('cognitiveservices', 'account', 'deployment', 'list', '-n', $Name, '-g', $ResourceGroup, '--query',
    '[].[name, properties.model.name, properties.model.version, properties.model.format, sku.name, to_string(sku.capacity), properties.raiPolicyName, properties.provisioningState]', '-o', 'json')
if (-not $dl.Ok) {
    Add-UmbraResult FAIL foundry 'deployments' "could not list deployments: $(Get-UmbraAzErrorSummary $dl)"
    exit (Complete-UmbraCommand)
}
foreach ($row in (ConvertTo-UmbraRow $dl.Data)) {
    $d = Get-UmbraCell $row 0
    if (-not $d) { continue }
    $cap = Format-UmbraNumber (Get-UmbraCell $row 5)
    $deps[$d] = [pscustomobject]@{ Model = (Get-UmbraCell $row 1); Version = (Get-UmbraCell $row 2); Format = (Get-UmbraCell $row 3); Sku = (Get-UmbraCell $row 4); Capacity = $cap; State = (Get-UmbraCell $row 7) }
    Add-UmbraTableRow @($d, (Get-UmbraCell $row 1), (Get-UmbraCell $row 2), (Get-UmbraCell $row 3), (Get-UmbraCell $row 4), (Format-Capacity (Get-UmbraCell $row 4) $cap), (Get-UmbraCell $row 6), (Get-UmbraCell $row 7))
}
Add-UmbraResult INFO foundry 'deployments' "$($deps.Count) deployment(s) on $Name"

# expected deployments -------------------------------------------------------------------------------------------
$expected = [System.Collections.Generic.List[object]]::new()
$addExpected = {
    param($Role, $Dep, $Model, $Create, $Fmt, $Ver, $Sku, $Cap)
    $expected.Add([pscustomobject]@{ Role = $Role; Dep = $Dep; Model = $Model; Create = $Create; Format = $Fmt; Version = $Ver; Sku = $Sku; Capacity = $Cap })
}
$lname = $Name.ToLowerInvariant()
if ((Get-UmbraConfigValue 'production.type' 'foundry') -eq 'foundry' -and (Get-UmbraConfigValue 'production.foundry_account_name').ToLowerInvariant() -eq $lname) {
    & $addExpected 'production' (Get-UmbraConfigValue 'production.deployment_name') (Get-UmbraConfigValue 'production.model_name') 'false' '' '' '' ''
}
$n = Get-UmbraCandidateCount
for ($i = 0; $i -lt $n; $i++) {
    if (-not (Test-UmbraCandidateFoundry $i)) { continue }
    if ((Get-UmbraCandidateAccount $i).ToLowerInvariant() -ne $lname) { continue }
    $fmt = Get-UmbraCandidateValue $i 'model_format'
    if (-not $fmt -and (Get-UmbraCandidateValue $i 'type') -eq 'fireworks') { $fmt = 'Fireworks' }
    & $addExpected "candidate $(Get-UmbraCandidateValue $i 'id')" (Get-UmbraCandidateValue $i 'deployment_name') (Get-UmbraCandidateValue $i 'model_name' (Get-UmbraCandidateValue $i 'model')) `
    (Get-UmbraConfigBool "candidates.$i.create" 'false') $fmt (Get-UmbraCandidateValue $i 'model_version') (Get-UmbraCandidateValue $i 'sku') (Get-UmbraCandidateValue $i 'capacity')
}
$prodAcct = Get-UmbraConfigValue 'production.foundry_account_name'
if ((Get-UmbraConfigValue 'judge.type') -eq 'foundry' -and (Get-UmbraConfigValue 'judge.foundry_account_name' $prodAcct).ToLowerInvariant() -eq $lname) {
    if (Get-UmbraConfigValue 'judge.deployment_name') { & $addExpected 'judge' (Get-UmbraConfigValue 'judge.deployment_name') '' 'false' '' '' '' '' }
    if (Get-UmbraConfigValue 'judge.embeddings_deployment') { & $addExpected 'judge embeddings' (Get-UmbraConfigValue 'judge.embeddings_deployment') '' 'false' '' '' '' '' }
}
if ($expected.Count -eq 0) { Add-UmbraResult INFO foundry 'configuration' "no configured deployment uses $Name" }

foreach ($e in $expected) {
    $dep = $e.Dep; $role = $e.Role
    if ($deps.Contains($dep)) {
        $x = $deps[$dep]
        $detail = "${role}: $dep -> $($x.Model) $($x.Version) ($($x.Format)) $($x.Sku) $(Format-Capacity $x.Sku $x.Capacity)"
        if ($x.State -and $x.State -ne 'Succeeded') {
            Add-UmbraResult WARN foundry "deployment $dep" "$detail - provisioning state $($x.State)"
        } elseif ($e.Model -and $e.Model.ToLowerInvariant() -ne $x.Model.ToLowerInvariant()) {
            Add-UmbraResult WARN foundry "deployment $dep" "$detail - config says model '$($e.Model)' (reports and pricing use the config value)"
        } else {
            Add-UmbraResult PASS foundry "deployment $dep" $detail
        }
    } elseif ($e.Create -eq 'true') {
        Add-UmbraResult INFO foundry "deployment $dep" "${role}: not deployed yet - Terraform will create it (create: true)"
        $null = Test-UmbraCatalogModel -Area foundry -Label $dep -Region $loc -Model $e.Model -Format $e.Format -Version $e.Version -Sku $e.Sku -Capacity $e.Capacity
    } elseif ($role -eq 'production') {
        Add-UmbraResult FAIL foundry "deployment $dep" "production deployment not found on $Name - UMBRA never creates or changes the production deployment"
    } else {
        Add-UmbraResult FAIL foundry "deployment $dep" "${role}: deployment not found on $Name - create it or set create: true (with model_name, sku, capacity)"
    }
}
exit (Complete-UmbraCommand)
