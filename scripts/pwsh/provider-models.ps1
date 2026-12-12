#Requires -Version 7.0
<#
.SYNOPSIS
    umbra provider models - models a provider offers (and, for Fireworks / Baseten on Foundry, the region catalog and
    quota); region / rate limits / quota the API does not expose are reported
    as "N/A (not exposed by provider)" (PowerShell twin of scripts/bash/provider-models.sh).
.EXAMPLE
    ./umbra.ps1 provider models -Provider baseten -Region northeurope
.EXAMPLE
    ./umbra.ps1 provider models --provider baseten --region northeurope
#>
[CmdletBinding()]
param(
    [string]$Provider = '',
    [Alias('l', 'Location')][string]$Region = '',
    [string]$AccountId = '',
    [string]$Filter = '',
    [string]$Vault = '',
    [Alias('c')][string]$Config = '',
    [Alias('o')][ValidateSet('table', 'json', 'records')][string]$Output = 'table',
    [switch]$NoColor,
    [Alias('h')][switch]$Help
)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'lib/Common.psm1') -Force

$usage = @'
Usage: ./umbra.ps1 provider models -Provider fireworks|baseten [-Region <region>] [-AccountId <id>]
                                   [-Filter <text>] [-Vault <name>] [-Config <file>] [-Output table|json]

  fireworks   Serverless models: GET https://api.fireworks.ai/inference/v1/models; with an account id
              (-AccountId, candidates[].account_id or FIREWORKS_ACCOUNT_ID) also
              GET https://api.fireworks.ai/v1/accounts/<id>/models and /deployments.
              Fireworks on Foundry (fireworks-foundry): az cognitiveservices model list -l <region> filtered on
              format Fireworks / name FW-* (version, SKUs, capacity default/max, retirement) and the matching
              quota lines of az cognitiveservices usage list.
  baseten     Model APIs: GET https://inference.baseten.co/v1/models (Authorization: Bearer <key>) and
              dedicated models: GET https://api.baseten.co/v1/models (Authorization: Api-Key <key>).
              Baseten does not expose serving regions through its API: reported as N/A, models still listed.
              Baseten on Foundry (baseten-foundry): region catalog filtered on format Baseten / name B10-* and quota.
All calls use az rest --skip-authorization-header. The API key comes from FIREWORKS_API_KEY / BASETEN_API_KEY
or from Key Vault (secret of the provider's first external candidate, default <provider>-api-key); never printed.

Parameters (kebab-case forms such as --provider / --region / --account-id are accepted through ./umbra.ps1)
  -Provider <name>             fireworks | baseten (required)
  -Region, -Location <r>       Region (Foundry catalog/quota; default umbra.location)
  -AccountId <id>              Fireworks account id
  -Filter <text>               Only models containing <text>
  -Vault <name>                Key Vault holding the API key
  -Config <file>               Configuration file (default config/umbra.config.yaml, env UMBRA_CONFIG)
  -Output <fmt>                table | json
  -NoColor                     Disable colours
  -Help                        This help

Example
  ./umbra.ps1 provider models --provider baseten --region northeurope

Exit codes: 0 OK, 1 a provider API call failed, 2 az missing / invalid usage
'@
if ($Help) { [Console]::Out.WriteLine($usage); exit 0 }
if (-not $Provider) { Write-UmbraUsageError '-Provider is required'; exit 2 }
$Provider = $Provider.ToLowerInvariant()
if ($Provider -notin @('fireworks', 'baseten')) { Write-UmbraUsageError "unsupported provider '$Provider' (fireworks | baseten)"; exit 2 }

$na = 'N/A (not exposed by provider)'
function Test-FilterMatch { param([string]$Text) return (-not $Filter -or $Text.ToLowerInvariant().Contains($Filter.ToLowerInvariant())) }
function Add-RestError {
    param([string]$Check, [string]$Url, [object]$Result)
    $status = Get-UmbraHttpStatus $Result
    if ($status -in @('401', '403')) {
        Add-UmbraResult FAIL provider $Check "$Url rejected the API key (HTTP $status) - update it: ./umbra.sh provider register --provider $Provider"
    } else {
        Add-UmbraResult FAIL provider $Check "$Url failed: $(Get-UmbraAzErrorSummary $Result)"
    }
}

function Invoke-FoundryCatalogAndQuota {
    <# Fireworks / Baseten on Foundry: region catalog (format Fireworks|Baseten, name FW-*|B10-*) + quota lines #>
    param([string]$Region)
    $label = Get-UmbraProviderLabel $Provider; $fmtName = $label.ToLowerInvariant()
    $prefix = if ($Provider -eq 'fireworks') { 'FW-' } else { 'B10-' }
    if (-not $loggedIn) {
        Add-UmbraResult WARN provider 'foundry catalog' "not signed in to Azure (az login) - $label on Foundry catalog and quota skipped"
        return
    }
    Add-UmbraTable "$label models on Foundry in $Region" @('Model', 'Version', 'Lifecycle', 'SKU capacity (default/max)', 'Retirement')
    $cat = Get-UmbraCatalog -Region $Region
    if ($cat.Ok) {
        $cnt = 0
        foreach ($row in $cat.Rows) {
            $fmt = Get-UmbraCell $row 0; $m = Get-UmbraCell $row 1
            if (-not ($fmt.ToLowerInvariant() -eq $fmtName -or $m.StartsWith($prefix, [StringComparison]::Ordinal))) { continue }
            if (-not (Test-FilterMatch $m)) { continue }
            $sk = @(if (Get-UmbraCell $row 6) { (Get-UmbraCell $row 6).Split(',') })
            $caps = [System.Collections.Generic.List[string]]::new()
            for ($j = 0; $j -lt $sk.Count; $j++) {
                $caps.Add("$($sk[$j]) $(Format-UmbraNumber (Get-UmbraListItem (Get-UmbraCell $row 7) $j))/$(Format-UmbraNumber (Get-UmbraListItem (Get-UmbraCell $row 8) $j))")
            }
            $dep = Get-UmbraCell $row 5
            if ($dep.Length -gt 10) { $dep = $dep.Substring(0, 10) }
            Add-UmbraTableRow @($m, (Get-UmbraCell $row 2), (Get-UmbraCell $row 3), [string]::Join('; ', $caps), $dep)
            $cnt++
        }
        if ($cnt -gt 0) { Add-UmbraResult PASS provider 'foundry catalog' "$cnt $label model version(s) in the $Region catalog" }
        else { Add-UmbraResult INFO provider 'foundry catalog' "no $label models in the $Region catalog" }
    } else {
        Add-UmbraResult WARN provider 'foundry catalog' "could not list the model catalog in ${Region}: $($cat.Error)"
    }
    Add-UmbraTable "$label quota on Foundry in $Region" @('Usage name', 'Used', 'Limit', 'Free', 'Unit')
    $ul = Invoke-UmbraAz @('cognitiveservices', 'usage', 'list', '-l', $Region, '--query', '[].[name.value, currentValue, limit, unit]', '-o', 'json')
    if ($ul.Ok) {
        $cnt = 0
        foreach ($row in (ConvertTo-UmbraRow $ul.Data)) {
            $nm = Get-UmbraCell $row 0
            $lnm = $nm.ToLowerInvariant()
            if (-not ($lnm.Contains($fmtName) -or $lnm.Contains($prefix.ToLowerInvariant()))) { continue }
            $u = Format-UmbraNumber (Get-UmbraCell $row 1); if (-not $u) { $u = '0' }
            $lim = Format-UmbraNumber (Get-UmbraCell $row 2); if (-not $lim) { $lim = '0' }
            Add-UmbraTableRow @($nm, $u, $lim, (Format-UmbraDouble ((ConvertTo-UmbraDouble $lim) - (ConvertTo-UmbraDouble $u))), (Get-UmbraCell $row 3)); $cnt++
        }
        Add-UmbraResult INFO provider 'foundry quota' "$cnt $label quota line(s) in $Region"
    } else {
        Add-UmbraResult WARN provider 'foundry quota' "could not list quota in ${Region}: $(Get-UmbraAzErrorSummary $ul)"
    }
}

Initialize-UmbraCommand -Command 'provider models' -Config $Config -Output $Output -NoColor:$NoColor
if (-not (Import-UmbraConfig)) { exit (Complete-UmbraCommand) }
$regionGiven = $Region.ToLowerInvariant()
$Region = if ($regionGiven) { $regionGiven } else { Get-UmbraConfigValue 'umbra.location' }
Write-UmbraSection "Models from $Provider"
if (-not (Assert-UmbraAzCli)) { exit (Complete-UmbraCommand) }
$loggedIn = Test-UmbraAzLogin

$envName = Get-UmbraProviderKeyEnv $Provider
$secret = ''
$n = Get-UmbraCandidateCount
for ($i = 0; $i -lt $n; $i++) {
    if ((Get-UmbraCandidateProvider $i) -eq $Provider -and -not (Test-UmbraCandidateProvisioned $i)) {
        if (-not $secret) { $secret = Get-UmbraCandidateSecret $i }
        if (-not $AccountId -and $Provider -eq 'fireworks') { $AccountId = Get-UmbraCandidateValue $i 'account_id' }
    }
}
if (-not $secret) { $secret = "$Provider-api-key" }
if (-not $AccountId) { $AccountId = Get-UmbraEnvValue 'FIREWORKS_ACCOUNT_ID' }
$key = Get-UmbraEnvValue $envName
if ($key) {
    Add-UmbraResult INFO provider 'api key' "from `$$envName"
} else {
    $vaultInfo = if ($loggedIn) { Resolve-UmbraVault -Vault $Vault } else { $null }
    if ($vaultInfo) {
        $s = Get-UmbraSecret -Vault $vaultInfo.Name -Name $secret
        if ($s.Status -eq 0 -and -not (Test-UmbraPlaceholderSecret $s.Value)) {
            $key = $s.Value
            Add-UmbraResult INFO provider 'api key' "from Key Vault $($vaultInfo.Name) secret $secret"
        } else {
            Add-UmbraResult WARN provider 'api key' "secret $secret in $($vaultInfo.Name) is missing or a placeholder - run: ./umbra.sh provider register --provider $Provider"
        }
    } else {
        Add-UmbraResult WARN provider 'api key' "no API key: set `$$envName or deploy the UMBRA Key Vault (./umbra.sh provider register --provider $Provider)"
    }
}

if ($Provider -eq 'baseten') {
    if ($regionGiven) {
        Add-UmbraResult INFO provider 'region' "${regionGiven}: $na - Baseten does not report serving regions through its API; models are listed regardless"
    } else {
        Add-UmbraResult INFO provider 'region' $na
    }
    Add-UmbraResult INFO provider 'rate limits / quota' $na
    if ($key) {
        $url = 'https://inference.baseten.co/v1/models'
        Add-UmbraTable 'Baseten Model APIs (inference.baseten.co)' @('Model', 'Owner', 'Region')
        $r = Invoke-UmbraRestExternal -Method get -Url $url -HeaderName 'Authorization' -HeaderValue "Bearer $key" -Arguments @('--query', 'data[].[id, owned_by]', '-o', 'json')
        if ($r.Ok) {
            $cnt = 0
            foreach ($row in (ConvertTo-UmbraRow $r.Data)) {
                $m = Get-UmbraCell $row 0
                if (-not $m -or -not (Test-FilterMatch $m)) { continue }
                Add-UmbraTableRow @($m, (Get-UmbraCell $row 1), 'N/A'); $cnt++
            }
            Add-UmbraResult PASS provider 'model apis' "$cnt model(s) from $url"
        } else { Add-RestError 'model apis' $url $r }
        $url = 'https://api.baseten.co/v1/models'
        Add-UmbraTable 'Baseten dedicated models (api.baseten.co)' @('Model id', 'Name', 'Deployments', 'Instance type', 'Region')
        $r = Invoke-UmbraRestExternal -Method get -Url $url -HeaderName 'Authorization' -HeaderValue "Api-Key $key" -Arguments @('--query', 'models[].[id, name, to_string(deployments_count), instance_type_name]', '-o', 'json')
        if ($r.Ok) {
            $cnt = 0
            foreach ($row in (ConvertTo-UmbraRow $r.Data)) {
                $m = Get-UmbraCell $row 0
                if (-not $m -or -not (Test-FilterMatch "$m $(Get-UmbraCell $row 1)")) { continue }
                Add-UmbraTableRow @($m, (Get-UmbraCell $row 1), (Format-UmbraNumber (Get-UmbraCell $row 2)), (Get-UmbraCell $row 3), 'N/A'); $cnt++
            }
            Add-UmbraResult PASS provider 'dedicated models' "$cnt model(s) from $url"
        } else { Add-RestError 'dedicated models' $url $r }
    }
    Invoke-FoundryCatalogAndQuota -Region $Region
    exit (Complete-UmbraCommand)
}

# Fireworks -----------------------------------------------------------------------------------------------------------
Add-UmbraResult INFO provider 'region' "serverless: $na"
Add-UmbraResult INFO provider 'rate limits / quota' "serverless: $na"
if ($key) {
    $url = 'https://api.fireworks.ai/inference/v1/models'
    Add-UmbraTable 'Fireworks serverless models (api.fireworks.ai)' @('Model', 'Owner', 'Context length')
    $r = Invoke-UmbraRestExternal -Method get -Url $url -HeaderName 'Authorization' -HeaderValue "Bearer $key" -Arguments @('--query', 'data[].[id, owned_by, to_string(context_length)]', '-o', 'json')
    if ($r.Ok) {
        $cnt = 0
        foreach ($row in (ConvertTo-UmbraRow $r.Data)) {
            $m = Get-UmbraCell $row 0
            if (-not $m -or -not (Test-FilterMatch $m)) { continue }
            Add-UmbraTableRow @($m, (Get-UmbraCell $row 1), (Get-UmbraCell $row 2)); $cnt++
        }
        Add-UmbraResult PASS provider 'serverless models' "$cnt model(s) from $url"
    } else { Add-RestError 'serverless models' $url $r }
    if ($AccountId) {
        $url = "https://api.fireworks.ai/v1/accounts/$AccountId/models"
        Add-UmbraTable "Fireworks account models ($AccountId)" @('Model', 'Display name', 'State', 'Kind')
        $r = Invoke-UmbraRestExternal -Method get -Url $url -HeaderName 'Authorization' -HeaderValue "Bearer $key" -Arguments @('--query', 'models[].[name, displayName, state, kind]', '-o', 'json')
        if ($r.Ok) {
            $cnt = 0
            foreach ($row in (ConvertTo-UmbraRow $r.Data)) {
                $m = Get-UmbraCell $row 0
                if (-not $m -or -not (Test-FilterMatch $m)) { continue }
                Add-UmbraTableRow @($m, (Get-UmbraCell $row 1), (Get-UmbraCell $row 2), (Get-UmbraCell $row 3)); $cnt++
            }
            Add-UmbraResult PASS provider 'account models' "$cnt model(s) in account $AccountId"
        } else { Add-RestError 'account models' $url $r }
        $url = "https://api.fireworks.ai/v1/accounts/$AccountId/deployments"
        Add-UmbraTable "Fireworks deployments ($AccountId)" @('Deployment', 'Base model', 'State', 'Min replicas', 'Max replicas')
        $r = Invoke-UmbraRestExternal -Method get -Url $url -HeaderName 'Authorization' -HeaderValue "Bearer $key" -Arguments @('--query', 'deployments[].[name, baseModel, state, to_string(minReplicaCount), to_string(maxReplicaCount)]', '-o', 'json')
        if ($r.Ok) {
            $cnt = 0
            foreach ($row in (ConvertTo-UmbraRow $r.Data)) {
                $m = Get-UmbraCell $row 0
                if (-not $m -or -not (Test-FilterMatch "$m $(Get-UmbraCell $row 1)")) { continue }
                Add-UmbraTableRow @($m, (Get-UmbraCell $row 1), (Get-UmbraCell $row 2), (Get-UmbraCell $row 3), (Get-UmbraCell $row 4)); $cnt++
            }
            Add-UmbraResult PASS provider 'deployments' "$cnt deployment(s) in account $AccountId"
        } else { Add-RestError 'deployments' $url $r }
    } else {
        Add-UmbraResult INFO provider 'account models' 'N/A (no Fireworks account id: --account-id, candidates[].account_id or FIREWORKS_ACCOUNT_ID)'
    }
}

Invoke-FoundryCatalogAndQuota -Region $Region
exit (Complete-UmbraCommand)
