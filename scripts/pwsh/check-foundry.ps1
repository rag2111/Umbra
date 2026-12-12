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
Verifies the production deployment, the foundry / fireworks-foundry / baseten-foundry / custom-foundry candidates,
the judge and their projects on this account. With create: true (default) a missing account, project or deployment
of production, of a foundry / fireworks-foundry / baseten-foundry candidate or of the judge is reported as INFO
(./umbra.ps1 deploy creates it); missing deployments are checked against the region's model catalog (format,
version, SKU, retirement, capacity <= max, EU Data Boundary, DataZone) and, for Fireworks / Baseten models, the
subscription feature Fireworks.EnableDeploy / Baseten.EnableDeploy must be Registered. custom-foundry deployments,
the judge embeddings deployment and everything with create: false must exist.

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

# Foundry targets on this account (production + foundry / fireworks-foundry / baseten-foundry candidates)
$lname = $Name.ToLowerInvariant()
$targets = Get-UmbraFoundryTarget
$tk = [System.Collections.Generic.List[object]]::new()
foreach ($t in $targets) {
    if ($t.Account.ToLowerInvariant() -eq $lname -and $t.ResourceGroup.ToLowerInvariant() -eq $ResourceGroup.ToLowerInvariant()) { $tk.Add($t) }
}

$show = Invoke-UmbraAz @('cognitiveservices', 'account', 'show', '-n', $Name, '-g', $ResourceGroup, '--query',
    '[location, kind, properties.endpoint, to_string(properties.disableLocalAuth), properties.publicNetworkAccess, properties.provisioningState, sku.name, properties.customSubDomainName, to_string(properties.allowProjectManagement)]', '-o', 'json')
if (-not $show.Ok) {
    if (-not (Test-UmbraAzNotFound $show)) {
        Add-UmbraResult FAIL foundry 'exists' "could not read $Name in ${ResourceGroup}: $(Get-UmbraAzErrorSummary $show)"
        exit (Complete-UmbraCommand)
    }
    if (-not @($tk | Where-Object { $_.Create -eq 'true' })) {
        Add-UmbraResult FAIL foundry 'exists' "$Name not found in $ResourceGroup - create it, fix foundry_account_name / foundry_resource_group, or set create: true"
        exit (Complete-UmbraCommand)
    }
    $newLoc = $tk[0].Location
    Add-UmbraResult INFO foundry 'exists' "$Name not found in $ResourceGroup - ./umbra.sh deploy will create it ($newLoc, kind AIServices) with its projects and deployments"
    foreach ($t in $tk) {
        if ($t.Create -eq 'true') {
            $feat = Get-UmbraFormatFeature $t.Format
            if ($feat) { $null = Test-UmbraFoundryFeature -Area foundry -Feature $feat -Label "$($t.Role) ($($t.Deployment))" }
            $null = Test-UmbraCatalogModel -Area foundry -Label $t.Deployment -Region $newLoc -Model $t.Model -Format $t.Format -Version $t.Version -Sku $t.Sku -Capacity $t.Capacity
        } else {
            Add-UmbraResult FAIL foundry "deployment $($t.Deployment)" "$($t.Role): create: false, but the account it needs does not exist"
        }
    }
    exit (Complete-UmbraCommand)
}
$l = ConvertTo-UmbraList $show.Data
$loc = Get-UmbraCell $l 0; $kind = Get-UmbraCell $l 1; $endpoint = Get-UmbraCell $l 2; $dla = Get-UmbraCell $l 3; $pna = Get-UmbraCell $l 4
$state = Get-UmbraCell $l 5; $asku = Get-UmbraCell $l 6; $subdomain = Get-UmbraCell $l 7; $apm = (Get-UmbraCell $l 8).ToLowerInvariant()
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

# projects -------------------------------------------------------------------------------------------------------
$seenProj = [System.Collections.Generic.List[string]]::new()
foreach ($t in $tk) {
    $proj = $t.Project
    if (-not $proj -or $seenProj.Contains($proj)) { continue }
    $seenProj.Add($proj)
    $pr = Invoke-UmbraAz @('resource', 'show', '-g', $ResourceGroup, '--namespace', 'Microsoft.CognitiveServices', '--parent', "accounts/$Name",
        '--resource-type', 'projects', '-n', $proj, '--query', 'id', '-o', 'json')
    if ($pr.Ok) {
        Add-UmbraResult PASS foundry "project $proj" "exists on $Name"
    } elseif (-not (Test-UmbraAzNotFound $pr)) {
        Add-UmbraResult FAIL foundry "project $proj" "could not read: $(Get-UmbraAzErrorSummary $pr)"
    } elseif (-not (Test-UmbraFoundryCreateAllowed $targets 'Project' $proj $t.Account)) {
        Add-UmbraResult FAIL foundry "project $proj" "not found on $Name and create: false - create it or remove project_name"
    } elseif ($apm -ne 'true') {
        Add-UmbraResult FAIL foundry "project $proj" "missing and $Name does not allow projects (allowProjectManagement false) - enable it or remove project_name"
    } else {
        Add-UmbraResult INFO foundry "project $proj" "not found on $Name - ./umbra.sh deploy will create it"
    }
}

# expected deployments -------------------------------------------------------------------------------------------
$expected = [System.Collections.Generic.List[object]]::new()
$addExpected = {
    param($Role, $Dep, $Model, $Create, $Fmt, $Ver, $Sku, $Cap)
    $expected.Add([pscustomobject]@{ Role = $Role; Dep = $Dep; Model = $Model; Create = $Create; Format = $Fmt; Version = $Ver; Sku = $Sku; Capacity = $Cap })
}
foreach ($t in $tk) { & $addExpected $t.Role $t.Deployment $t.Model $t.Create $t.Format $t.Version $t.Sku $t.Capacity }
$n = Get-UmbraCandidateCount
for ($i = 0; $i -lt $n; $i++) {
    if ((Get-UmbraCandidateValue $i 'type') -cne 'custom-foundry' -or -not (Test-UmbraCandidateFoundry $i)) { continue }
    if ((Get-UmbraCandidateAccount $i).ToLowerInvariant() -ne $lname) { continue }
    & $addExpected "candidate $(Get-UmbraCandidateValue $i 'id') (custom-foundry)" (Get-UmbraCandidateValue $i 'deployment_name') (Get-UmbraCandidateValue $i 'model_name') 'false' '' '' '' ''
}
if ((Get-UmbraConfigValue 'judge.type') -eq 'foundry' -and (Get-UmbraJudgeAccount).ToLowerInvariant() -eq $lname) {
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
        Add-UmbraResult INFO foundry "deployment $dep" "${role}: not deployed yet - ./umbra.sh deploy will create it (create: true)"
        $feat = Get-UmbraFormatFeature $e.Format
        if ($feat) { $null = Test-UmbraFoundryFeature -Area foundry -Feature $feat -Label "$role ($dep)" }
        $null = Test-UmbraCatalogModel -Area foundry -Label $dep -Region $loc -Model $e.Model -Format $e.Format -Version $e.Version -Sku $e.Sku -Capacity $e.Capacity
    } elseif ($role.Contains('custom-foundry') -or $role.StartsWith('judge')) {
        Add-UmbraResult FAIL foundry "deployment $dep" "${role}: deployment not found on $Name - UMBRA never creates it; deploy it first"
    } else {
        Add-UmbraResult FAIL foundry "deployment $dep" "${role}: deployment not found on $Name and create: false - create it or set create: true"
    }
}
exit (Complete-UmbraCommand)
