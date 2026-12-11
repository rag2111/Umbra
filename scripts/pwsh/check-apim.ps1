#Requires -Version 7.0
<#
.SYNOPSIS
    umbra check apim - API Management readiness (PowerShell twin of scripts/bash/check-apim.sh).
.EXAMPLE
    ./umbra.ps1 check apim -Name apim-contoso -ResourceGroup rg-integration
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
Usage: ./umbra.ps1 check apim [-Name <apim>] [-ResourceGroup <resource-group>] [-Config <file>] [-Output table|json]

Checks the API Management service UMBRA uses (defaults: apim.name / apim.resource_group from the config):
exists (apim.mode new and missing -> INFO "will be created" + name availability), SKU / tier and capacity,
region, platform version (stv1 / stv2 / mtv1, v2 tiers), VNet mode (None / External / Internal), gateway URL,
system-assigned identity, existing APIs (az apim api list), backends and loggers (az rest, api-version
2024-05-01) and UMBRA objects that already exist.

Parameters (kebab-case forms such as --name / --rg / --resource-group are accepted through ./umbra.ps1)
  -Name, -n <apim>                    APIM service name
  -ResourceGroup, -Rg, -g <rg>        Resource group of the APIM service
  -Config <file>                      Configuration file (default config/umbra.config.yaml, env UMBRA_CONFIG)
  -Output <fmt>                       table | json
  -NoColor                            Disable colours
  -Help                               This help

Exit codes: 0 OK, 1 blocking problem, 2 az missing or not signed in
'@
if ($Help) { [Console]::Out.WriteLine($usage); exit 0 }

$apiVersion = '2024-05-01'
Initialize-UmbraCommand -Command 'check apim' -Config $Config -Output $Output -NoColor:$NoColor
if (-not (Import-UmbraConfig)) { exit (Complete-UmbraCommand) }
if (-not $Name) { $Name = Get-UmbraConfigValue 'apim.name' }
if (-not $ResourceGroup) { $ResourceGroup = Get-UmbraConfigValue 'apim.resource_group' }
if (-not $Name -or -not $ResourceGroup) {
    Write-UmbraUsageError 'APIM name and resource group are required (-Name/-ResourceGroup or apim.name/apim.resource_group)'
    exit 2
}
$mode = Get-UmbraConfigValue 'apim.mode' 'existing'
$shadowMode = Get-UmbraConfigValue 'apim.shadow.mode' 'eventhub'
$apiPath = Get-UmbraConfigValue 'apim.api_path' 'umbra/openai'
$cfgSku = Get-UmbraConfigValue 'apim.sku' 'Developer'
Write-UmbraSection "API Management $Name ($ResourceGroup)"
if (-not (Assert-UmbraAz)) { exit (Complete-UmbraCommand) }
$az = Get-UmbraAzAccount

$show = Invoke-UmbraAz @('apim', 'show', '-n', $Name, '-g', $ResourceGroup, '--query',
    '[sku.name, to_string(sku.capacity), location, platformVersion, virtualNetworkType, gatewayUrl, identity.type, identity.principalId, provisioningState, publicNetworkAccess, id]', '-o', 'json')
if (-not $show.Ok) {
    if (Test-UmbraAzNotFound $show) {
        if ($mode -eq 'new') {
            Add-UmbraResult INFO apim 'exists' "$Name not found in $ResourceGroup - will be created by Terraform (apim.mode = new)"
            $body = '{"name": ' + (ConvertTo-UmbraJsonString $Name) + ', "type": "Microsoft.ApiManagement/service"}'
            $na = Invoke-UmbraAz @('rest', '--method', 'post', '--url',
                "https://management.azure.com/subscriptions/$($az.SubscriptionId)/providers/Microsoft.ApiManagement/checkNameAvailability?api-version=$apiVersion",
                '--body', $body, '--query', '[to_string(nameAvailable), reason, message]', '-o', 'json')
            if ($na.Ok) {
                $l = ConvertTo-UmbraList $na.Data
                if ((Get-UmbraCell $l 0).ToLowerInvariant() -eq 'true') {
                    Add-UmbraResult PASS apim 'name availability' "$Name is available ($Name.azure-api.net)"
                } else {
                    Add-UmbraResult FAIL apim 'name availability' "$Name is not available: $(Get-UmbraCell $l 1) $(Get-UmbraCell $l 2)"
                }
            } else {
                Add-UmbraResult WARN apim 'name availability' "could not check name availability: $(Get-UmbraAzErrorSummary $na)"
            }
            Add-UmbraResult INFO apim 'sku' "$cfgSku x$(Get-UmbraConfigValue 'apim.sku_capacity' '1') will be created (v2 tiers deploy in minutes, classic tiers take 30-45 minutes)"
            if ($cfgSku -eq 'Consumption' -and $shadowMode -eq 'eventhub') {
                Add-UmbraResult WARN apim 'logger' 'Consumption tier: verify Event Hubs logger (log-to-eventhub) support and throughput limits before using shadow.mode eventhub'
            }
        } else {
            Add-UmbraResult FAIL apim 'exists' "$Name not found in $ResourceGroup - fix apim.name / apim.resource_group or set apim.mode: new"
        }
    } else {
        Add-UmbraResult FAIL apim 'exists' "could not read $Name in ${ResourceGroup}: $(Get-UmbraAzErrorSummary $show)"
    }
    exit (Complete-UmbraCommand)
}

$l = ConvertTo-UmbraList $show.Data
$sku = Get-UmbraCell $l 0; $cap = Get-UmbraCell $l 1; $loc = Get-UmbraCell $l 2; $plat = Get-UmbraCell $l 3; $vnet = Get-UmbraCell $l 4
$gw = Get-UmbraCell $l 5; $idt = Get-UmbraCell $l 6; $principal = Get-UmbraCell $l 7; $state = Get-UmbraCell $l 8; $pna = Get-UmbraCell $l 9; $id = Get-UmbraCell $l 10
$capText = if ($cap) { $cap } else { '1' }
$stateText = if ($state) { $state } else { 'unknown' }
Add-UmbraResult PASS apim 'exists' "$Name in $ResourceGroup ($loc), provisioning state $stateText"
if ($mode -eq 'new') {
    Add-UmbraResult INFO apim 'mode' "apim.mode = new but $Name already exists - fine when a previous umbra deploy created it, otherwise set apim.mode: existing"
}
switch ($sku) {
    'Consumption' { Add-UmbraResult WARN apim 'sku' 'Consumption (serverless): no capacity units; check Event Hubs logger and send-one-way-request support before relying on it' }
    'Developer' { Add-UmbraResult PASS apim 'sku' "Developer x$capText (no SLA - fine for pilots, use Basic/Standard/Premium or a v2 tier in production)" }
    default { Add-UmbraResult PASS apim 'sku' "$sku x$capText" }
}
if ($sku.EndsWith('V2')) {
    Add-UmbraResult PASS apim 'platform' "v2 tier ($sku) - platform managed by Azure"
} else {
    $p = $plat.ToLowerInvariant()
    if ($p.StartsWith('stv2') -or $p -eq 'mtv1') { Add-UmbraResult PASS apim 'platform' "platform version $plat" }
    elseif ($p -eq 'stv1') { Add-UmbraResult FAIL apim 'platform' 'platform version stv1 is retired - migrate the service to stv2 before adding UMBRA' }
    elseif (-not $p) { Add-UmbraResult INFO apim 'platform' 'platform version not reported' }
    else { Add-UmbraResult INFO apim 'platform' "platform version $plat" }
}
$vnetMode = if ($vnet) { $vnet } else { 'None' }
switch ($vnetMode) {
    'None' { Add-UmbraResult PASS apim 'network' 'no VNet integration (virtualNetworkType None)' }
    'External' { Add-UmbraResult PASS apim 'network' 'External VNet mode - gateway is public, backends reachable through the VNet' }
    'Internal' { Add-UmbraResult WARN apim 'network' 'Internal VNet mode - the gateway is reachable only inside the VNet; Event Hubs and the Shadow Dispatcher must be reachable from it' }
    default { Add-UmbraResult INFO apim 'network' "virtualNetworkType $vnet" }
}
if ($pna -eq 'Disabled') {
    Add-UmbraResult WARN apim 'public access' 'publicNetworkAccess Disabled - clients, emulator and smoke tests must run inside the network'
}
if ($gw) { Add-UmbraResult INFO apim 'gateway' "$gw (UMBRA API: $gw/$apiPath)" } else { Add-UmbraResult WARN apim 'gateway' 'gateway URL not reported' }
if ($idt -like '*SystemAssigned*') {
    Add-UmbraResult PASS apim 'identity' "system-assigned managed identity present (principal $principal)"
} else {
    $idtText = if ($idt) { $idt } else { 'None' }
    Add-UmbraResult FAIL apim 'identity' "no system-assigned managed identity (identity: $idtText) - required for keyless Foundry calls and Key Vault named values: az apim update -n $Name -g $ResourceGroup --set identity.type=SystemAssigned"
}

# APIs ---------------------------------------------------------------------------------------------------------------
$umbraApi = [System.Collections.Generic.List[string]]::new()
$pathOwner = ''; $nApi = 0
Add-UmbraTable "APIs in $Name" @('Name', 'Path', 'Display name')
$apis = Invoke-UmbraAz @('apim', 'api', 'list', '--service-name', $Name, '-g', $ResourceGroup, '--query', '[].[name, path, displayName]', '-o', 'json')
if ($apis.Ok) {
    foreach ($row in (ConvertTo-UmbraRow $apis.Data)) {
        $an = Get-UmbraCell $row 0
        if (-not $an) { continue }
        Add-UmbraTableRow @($an, (Get-UmbraCell $row 1), (Get-UmbraCell $row 2))
        $nApi++
        if ($an.StartsWith('umbra')) { $umbraApi.Add($an) }
        if ((Get-UmbraCell $row 1) -eq $apiPath) { $pathOwner = $an }
    }
    if ($pathOwner -and -not $pathOwner.StartsWith('umbra')) {
        Add-UmbraResult FAIL apim 'api path' "path /$apiPath is already used by API '$pathOwner' - change apim.api_path"
    } elseif ($pathOwner) {
        Add-UmbraResult INFO apim 'api path' "/$apiPath belongs to UMBRA API '$pathOwner' (will be updated in place)"
    } else {
        Add-UmbraResult PASS apim 'api path' "/$apiPath is free ($nApi existing APIs)"
    }
} else {
    Add-UmbraResult WARN apim 'apis' "could not list APIs: $(Get-UmbraAzErrorSummary $apis)"
}

# backends -----------------------------------------------------------------------------------------------------------
$umbraBe = 0
Add-UmbraTable "Backends in $Name" @('Name', 'URL')
$be = Invoke-UmbraAz @('rest', '--method', 'get', '--url', "https://management.azure.com$id/backends?api-version=$apiVersion", '--query', 'value[].[name, properties.url]', '-o', 'json')
if ($be.Ok) {
    foreach ($row in (ConvertTo-UmbraRow $be.Data)) {
        $bn = Get-UmbraCell $row 0
        if (-not $bn) { continue }
        Add-UmbraTableRow @($bn, (Get-UmbraCell $row 1))
        if ($bn.StartsWith('umbra')) { $umbraBe++ }
    }
} else {
    Add-UmbraResult WARN apim 'backends' "could not list backends: $(Get-UmbraAzErrorSummary $be)"
}

# loggers ------------------------------------------------------------------------------------------------------------
$hasLogger = $false; $nEh = 0
Add-UmbraTable "Loggers in $Name" @('Name', 'Type')
$lg = Invoke-UmbraAz @('rest', '--method', 'get', '--url', "https://management.azure.com$id/loggers?api-version=$apiVersion", '--query', 'value[].[name, properties.loggerType]', '-o', 'json')
if ($lg.Ok) {
    foreach ($row in (ConvertTo-UmbraRow $lg.Data)) {
        $ln = Get-UmbraCell $row 0
        if (-not $ln) { continue }
        Add-UmbraTableRow @($ln, (Get-UmbraCell $row 1))
        if ($ln -eq 'umbra-capture-logger') { $hasLogger = $true }
        if ((Get-UmbraCell $row 1).ToLowerInvariant() -eq 'azureeventhub') { $nEh++ }
    }
    if ($hasLogger) {
        Add-UmbraResult INFO apim 'logger' 'umbra-capture-logger exists (will be updated in place)'
    } elseif ($shadowMode -eq 'eventhub' -or (Get-UmbraConfigValue 'capture.sink' 'eventhub') -eq 'eventhub') {
        Add-UmbraResult PASS apim 'logger' "umbra-capture-logger (azureEventHub) will be created ($nEh Event Hubs logger(s) already present)"
    }
    if ($sku -eq 'Consumption') {
        Add-UmbraResult WARN apim 'logger' 'Consumption tier: verify Event Hubs logger (log-to-eventhub) support and throughput limits before using shadow.mode eventhub'
    }
} else {
    Add-UmbraResult WARN apim 'loggers' "could not list loggers: $(Get-UmbraAzErrorSummary $lg)"
}

# UMBRA objects (idempotency) ----------------------------------------------------------------------------------------
$nNv = 0; $nFr = 0
$nv = Invoke-UmbraAz @('rest', '--method', 'get', '--url', "https://management.azure.com$id/namedValues?api-version=$apiVersion", '--query', "value[?starts_with(name, 'umbra-')].name", '-o', 'json')
if ($nv.Ok) { $nNv = @((ConvertTo-UmbraList $nv.Data) | Where-Object { $_ }).Count }
$fr = Invoke-UmbraAz @('rest', '--method', 'get', '--url', "https://management.azure.com$id/policyFragments?api-version=$apiVersion", '--query', "value[?starts_with(name, 'umbra-')].name", '-o', 'json')
if ($fr.Ok) { $nFr = @((ConvertTo-UmbraList $fr.Data) | Where-Object { $_ }).Count }
if ($umbraApi.Count -eq 0 -and $umbraBe -eq 0 -and -not $hasLogger -and $nNv -eq 0 -and $nFr -eq 0) {
    Add-UmbraResult INFO apim 'umbra objects' 'none yet - fresh install'
} else {
    $apiText = if ($umbraApi.Count -gt 0) { [string]::Join(', ', $umbraApi) } else { 'none' }
    $loggerText = if ($hasLogger) { 'yes' } else { 'no' }
    Add-UmbraResult INFO apim 'umbra objects' "already present: APIs $apiText, $umbraBe backend(s), logger $loggerText, $nNv named value(s), $nFr fragment(s) - deploy updates them in place"
}
exit (Complete-UmbraCommand)
