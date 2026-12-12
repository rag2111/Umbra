#Requires -Version 7.0
<#
.SYNOPSIS
    umbra check provider - readiness of a provider family (PowerShell twin of scripts/bash/check-provider.sh).
.EXAMPLE
    ./umbra.ps1 check provider -Provider fireworks
#>
[CmdletBinding()]
param(
    [string]$Provider = '',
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
Usage: ./umbra.ps1 check provider -Provider fireworks|baseten|external [-Vault <name>] [-Config <file>] [-Output table|json]

Provider families: fireworks = fireworks-foundry candidates + external candidates on api.fireworks.ai;
baseten = baseten-foundry candidates + external candidates on *.baseten.co; external = every other external candidate.
  fireworks   Microsoft.CognitiveServices registration, subscription feature Fireworks.EnableDeploy (needed for
              fireworks-foundry candidates, or production / judge with model_format Fireworks) and every feature
              containing "Fireworks"
  baseten     same with the subscription feature Baseten.EnableDeploy (baseten-foundry, model_format Baseten)
  all         Marketplace terms (az term show) when a candidate has marketplace: { publisher, offer, plan },
              otherwise "N/A (no Marketplace offer configured)"; API key present in Key Vault (secret from
              api_key_secret / auth.secret; WARN when it still holds REPLACE_ME); endpoint reachability and auth:
              az rest --skip-authorization-header GET <base_url>/models (the key is read from Key Vault, sent
              through a temporary 600 headers file and never printed) - external endpoints only
Key Vault resolution: -Vault, env UMBRA_KEYVAULT_NAME, .umbra/outputs.json (Terraform), vault tagged umbra.
Without a vault the key is taken from FIREWORKS_API_KEY / BASETEN_API_KEY / EXTERNAL_API_KEY.

Parameters (kebab-case forms such as --provider / --vault are accepted through ./umbra.ps1)
  -Provider <name>   fireworks | baseten | external (required)
  -Vault <name>      Key Vault holding the provider API keys
  -Config <file>     Configuration file (default config/umbra.config.yaml, env UMBRA_CONFIG)
  -Output <fmt>      table | json
  -NoColor           Disable colours
  -Help              This help

Exit codes: 0 OK, 1 blocking problem, 2 az missing or not signed in
'@
if ($Help) { [Console]::Out.WriteLine($usage); exit 0 }
if (-not $Provider) { Write-UmbraUsageError '-Provider is required'; exit 2 }
$Provider = $Provider.ToLowerInvariant()
if ($Provider -notin @('fireworks', 'baseten', 'external')) { Write-UmbraUsageError "unsupported provider '$Provider' (fireworks | baseten | external)"; exit 2 }

Initialize-UmbraCommand -Command 'check provider' -Config $Config -Output $Output -NoColor:$NoColor
if (-not (Import-UmbraConfig)) { exit (Complete-UmbraCommand) }
Write-UmbraSection "Provider $Provider"
if (-not (Assert-UmbraAz)) { exit (Complete-UmbraCommand) }

$direct = [System.Collections.Generic.List[int]]::new()
$hosted = [System.Collections.Generic.List[int]]::new()
$n = Get-UmbraCandidateCount
for ($i = 0; $i -lt $n; $i++) {
    if ((Get-UmbraCandidateProvider $i) -ne $Provider) { continue }
    if (Test-UmbraCandidateProvisioned $i) { $hosted.Add($i) } else { $direct.Add($i) }
}
if ($direct.Count + $hosted.Count -eq 0) {
    Add-UmbraResult INFO provider 'candidates' "no $Provider candidate in the configuration"
} else {
    Add-UmbraResult INFO provider 'candidates' "$($direct.Count) direct, $($hosted.Count) on Foundry"
}

# Azure resource provider / feature --------------------------------------------------------------------------------
if ($Provider -eq 'fireworks' -or $Provider -eq 'baseten') {
    $need = $hosted.Count -gt 0
    $label = Get-UmbraProviderLabel $Provider; $feat = Get-UmbraProviderFeature $Provider
    # production / judge deployed from a Fireworks / Baseten model also need the feature
    foreach ($tg in (Get-UmbraFoundryTarget)) { if ($tg.Format.ToLowerInvariant() -eq $Provider) { $need = $true } }
    $ps = Invoke-UmbraAz @('provider', 'show', '-n', 'Microsoft.CognitiveServices', '--query', 'registrationState', '-o', 'json')
    if ($ps.Ok) {
        $st = ConvertTo-UmbraText $ps.Data
        if ($st -eq 'Registered') { Add-UmbraResult PASS provider 'azure provider' 'Microsoft.CognitiveServices Registered' }
        elseif ($need) { Add-UmbraResult FAIL provider 'azure provider' "Microsoft.CognitiveServices $st - run: ./umbra.sh provider register --provider $Provider" }
        else { Add-UmbraResult WARN provider 'azure provider' "Microsoft.CognitiveServices $st" }
    } else {
        Add-UmbraResult WARN provider 'azure provider' "could not read Microsoft.CognitiveServices: $(Get-UmbraAzErrorSummary $ps)"
    }
    $fs = Invoke-UmbraAz @('feature', 'show', '--namespace', 'Microsoft.CognitiveServices', '--name', $feat, '--query', 'properties.state', '-o', 'json')
    $st = if ($fs.Ok) { ConvertTo-UmbraText $fs.Data } else { 'NotRegistered' }
    if ($st -eq 'Registered') {
        Add-UmbraResult PASS provider "feature $feat" 'Registered'
    } elseif ($st -in @('Registering', 'Pending')) {
        if ($need) { Add-UmbraResult WARN provider "feature $feat" "$st - run: ./umbra.sh provider register --provider $Provider --wait" }
        else { Add-UmbraResult INFO provider "feature $feat" "$st (only needed for $Provider-foundry candidates)" }
    } else {
        if ($need) { Add-UmbraResult FAIL provider "feature $feat" "$st - required for $label models on Foundry ($Provider-foundry): ./umbra.sh provider register --provider $Provider --wait" }
        else { Add-UmbraResult INFO provider "feature $feat" "$st (only needed for $Provider-foundry candidates)" }
    }
    Add-UmbraTable "$label features (Microsoft.CognitiveServices)" @('Feature', 'State')
    $fl = Invoke-UmbraAz @('feature', 'list', '--namespace', 'Microsoft.CognitiveServices', '--query', "[?contains(name, '$label')].[name, properties.state]", '-o', 'json')
    if ($fl.Ok) {
        foreach ($row in (ConvertTo-UmbraRow $fl.Data)) { if (Get-UmbraCell $row 0) { Add-UmbraTableRow @((Get-UmbraCell $row 0), (Get-UmbraCell $row 1)) } }
    }
} else {
    Add-UmbraResult INFO provider 'azure provider' "N/A (no Azure resource provider for $Provider)"
}

# Marketplace --------------------------------------------------------------------------------------------------------
$anyMp = $false
foreach ($i in @($direct) + @($hosted)) {
    $pub = Get-UmbraCandidateValue $i 'marketplace.publisher'; $off = Get-UmbraCandidateValue $i 'marketplace.offer'; $plan = Get-UmbraCandidateValue $i 'marketplace.plan'
    if (-not ($pub -and $off -and $plan)) { continue }
    $anyMp = $true; $id = Get-UmbraCandidateValue $i 'id'
    $t = Invoke-UmbraAz @('term', 'show', '--publisher', $pub, '--product', $off, '--plan', $plan, '--query', 'accepted', '-o', 'json')
    if ($t.Ok) {
        if ((ConvertTo-UmbraText $t.Data).ToLowerInvariant() -eq 'true') { Add-UmbraResult PASS provider "marketplace $id" "terms accepted for $pub/$off/$plan" }
        else { Add-UmbraResult FAIL provider "marketplace $id" "terms not accepted for $pub/$off/$plan - run: ./umbra.sh provider register --provider $Provider" }
    } else {
        Add-UmbraResult FAIL provider "marketplace $id" "could not read Marketplace terms for $pub/$off/${plan}: $(Get-UmbraAzErrorSummary $t)"
    }
}
if (-not $anyMp) { Add-UmbraResult INFO provider 'marketplace' 'N/A (no Marketplace offer configured)' }

# Key Vault + endpoint -----------------------------------------------------------------------------------------------
foreach ($i in $hosted) {
    Add-UmbraResult INFO provider "endpoint $(Get-UmbraCandidateValue $i 'id')" "$(Get-UmbraProviderLabel $Provider) on Foundry deployment $(Get-UmbraCandidateValue $i 'deployment_name') - checked by: ./umbra.sh check foundry"
}
if ($direct.Count -eq 0) { exit (Complete-UmbraCommand) }

$envName = Get-UmbraProviderKeyEnv $Provider
$vaultInfo = Resolve-UmbraVault -Vault $Vault
if ($vaultInfo) {
    Add-UmbraResult INFO provider 'key vault' "$($vaultInfo.Name) (from $($vaultInfo.Source))"
} else {
    Add-UmbraResult WARN provider 'key vault' "UMBRA Key Vault not found (not deployed yet?) - pass --vault or set UMBRA_KEYVAULT_NAME; using `$$envName for the endpoint check"
}

foreach ($i in $direct) {
    $id = Get-UmbraCandidateValue $i 'id'
    $secret = Get-UmbraCandidateSecret $i; $header = Get-UmbraCandidateAuthHeader $i; $prefix = Get-UmbraCandidateAuthPrefix $i
    $authMode = if ((Get-UmbraConfigKind "candidates.$i.auth") -eq 'map') { '' } else { Get-UmbraCandidateValue $i 'auth' }
    $key = ''
    if ($header.ToLowerInvariant() -eq 'none' -or $authMode -eq 'none') {
        Add-UmbraResult INFO provider "secret $id" 'no authentication configured (auth: none)'
        $header = 'none'
    } elseif (-not $secret) {
        Add-UmbraResult INFO provider "secret $id" 'no authentication configured (auth: none)'
        $header = 'none'
    } elseif ($vaultInfo) {
        $s = Get-UmbraSecret -Vault $vaultInfo.Name -Name $secret
        switch ($s.Status) {
            0 {
                if (Test-UmbraPlaceholderSecret $s.Value) {
                    Add-UmbraResult WARN provider "secret $id" "secret $secret in $($vaultInfo.Name) holds a placeholder (REPLACE_ME) - run: ./umbra.sh provider register --provider $Provider"
                } else {
                    Add-UmbraResult PASS provider "secret $id" "secret $secret present in $($vaultInfo.Name) ($(Protect-UmbraSecret $s.Value))"
                    $key = $s.Value
                }
            }
            1 { Add-UmbraResult FAIL provider "secret $id" "secret $secret not found in $($vaultInfo.Name) - run: ./umbra.sh provider register --provider $Provider" }
            default { Add-UmbraResult WARN provider "secret $id" "could not read secret $secret from $($vaultInfo.Name): $(Get-UmbraAzErrorSummary $s.Result)" }
        }
    }
    $envKey = Get-UmbraEnvValue $envName
    if (-not $key -and $header -ne 'none' -and $envKey) {
        $key = $envKey
        Add-UmbraResult INFO provider "secret $id" "using `$$envName from the environment for the endpoint check"
    }
    $base = (Get-UmbraCandidateValue $i 'base_url' (Get-UmbraProviderBaseUrl $Provider)).TrimEnd('/')
    if ($header -ne 'none' -and -not $key) {
        Add-UmbraResult WARN provider "endpoint $id" "skipped $base/models - no usable API key"
        continue
    }
    $model = Get-UmbraCandidateValue $i 'model'
    $r = Invoke-UmbraRestExternal -Method get -Url "$base/models" -HeaderName $header -HeaderValue "$prefix$key" -Arguments @('--query', 'data[].id', '-o', 'json')
    if ($r.Ok) {
        $ids = @((ConvertTo-UmbraList $r.Data) | Where-Object { $_ })
        Add-UmbraResult PASS provider "endpoint $id" "$base reachable, authentication accepted, $($ids.Count) model(s) listed"
        if ($model -and $ids.Count -gt 0 -and $ids -cnotcontains $model) {
            Add-UmbraResult WARN provider "model $id" "model '$model' is not in the /models list of $base (dedicated deployments may not be listed)"
        }
    } else {
        $status = Get-UmbraHttpStatus $r
        switch ($status) {
            { $_ -in @('401', '403') } { Add-UmbraResult FAIL provider "endpoint $id" "$base rejected the API key (HTTP $status) - update it: ./umbra.sh provider register --provider $Provider" }
            '404' { Add-UmbraResult WARN provider "endpoint $id" "$base reachable but GET /models is not exposed (HTTP 404) - use: ./umbra.sh candidates test --id $id" }
            default { Add-UmbraResult FAIL provider "endpoint $id" "$base unreachable: $(Get-UmbraAzErrorSummary $r)" }
        }
    }
}
exit (Complete-UmbraCommand)
