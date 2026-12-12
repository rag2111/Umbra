#Requires -Version 7.0
<#
.SYNOPSIS
    umbra config validate - native structural validation of config/umbra.config.yaml (PowerShell twin of
    scripts/bash/config-validate.sh).
.DESCRIPTION
    Validates the configuration against the rules of config/umbra.schema.json: required sections and keys, candidate
    fields per type, enums, numeric ranges, patterns, unique candidate ids and unknown keys. No az needed.
.EXAMPLE
    ./umbra.ps1 config validate -Config config/umbra.config.example.yaml
#>
[CmdletBinding()]
param(
    [Alias('c')][string]$Config = '',
    [Alias('o')][ValidateSet('table', 'json', 'records')][string]$Output = 'table',
    [switch]$NoColor,
    [Alias('h')][switch]$Help
)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'lib/Common.psm1') -Force

$usage = @'
Usage: ./umbra.ps1 config validate [-Config <file>] [-Output table|json]

Validates the configuration file natively (no Python, no yq) against the rules of config/umbra.schema.json:
required sections and keys, candidate fields per type, enums, numeric ranges (e.g. sampling_percent 0-100),
patterns, unique candidate ids and unknown keys. Warns about placeholders and unpriced models.

Parameters (kebab-case forms such as --config are accepted through ./umbra.ps1)
  -Config <file>   Configuration file (default config/umbra.config.yaml, env UMBRA_CONFIG)
  -Output <fmt>    table | json
  -NoColor         Disable colours
  -Help            This help

Exit codes: 0 valid (warnings allowed), 1 invalid, 2 file missing / unparsable
'@
if ($Help) { [Console]::Out.WriteLine($usage); exit 0 }

function Format-ConfigPath { param([string]$Path) return ($Path -replace '\.([0-9]+)(?=\.|$)', '[$1]') }
function Add-ValidationFailure { param([string]$Key, [string]$Message) Add-UmbraResult FAIL config (Format-ConfigPath $Key) $Message }
function Add-ValidationWarning { param([string]$Key, [string]$Message) Add-UmbraResult WARN config (Format-ConfigPath $Key) $Message }
function Test-IsMap { param([string]$Key) return (Get-UmbraConfigKind $Key) -eq 'map' }
function Test-IsList { param([string]$Key) return (Get-UmbraConfigKind $Key) -eq 'list' }
function Test-Present { param([string]$Key) return (Test-UmbraConfigKey $Key) -and (Get-UmbraConfigKind $Key) -ne 'null' }

function Assert-Required {
    param([string[]]$Keys)
    foreach ($k in $Keys) {
        if (-not (Test-Present $k) -or ((Get-UmbraConfigKind $k) -eq 'scalar' -and -not (Get-UmbraConfigValue $k))) {
            Add-ValidationFailure $k 'required key is missing'
        }
    }
}

function Assert-AllowedKey {
    param([AllowEmptyString()][string]$Path, [string[]]$Allowed)
    if (-not (Test-IsMap $Path)) { return }
    foreach ($k in (Get-UmbraConfigChild $Path)) {
        if ($Allowed -cnotcontains $k) {
            $full = if ($Path) { "$Path.$k" } else { $k }
            Add-ValidationFailure $full 'unknown key (not in config/umbra.schema.json)'
        }
    }
}

function Assert-Enum {
    param([string]$Key, [string[]]$Values)
    if (-not (Test-Present $Key)) { return }
    $v = Get-UmbraConfigValue $Key
    if ($Values -cnotcontains $v) { Add-ValidationFailure $Key "invalid value '$v' (allowed: $([string]::Join(', ', $Values)))" }
}

function Assert-Range {
    param([string]$Key, [string]$Min, [string]$Max, [string]$Kind = 'number', [switch]$ExclusiveMin)
    if (-not (Test-Present $Key)) { return }
    $v = Get-UmbraConfigValue $Key
    if ($Kind -eq 'int') {
        if (-not (Test-UmbraInteger $v)) { Add-ValidationFailure $Key "must be an integer (got '$v')"; return }
    } elseif (-not (Test-UmbraNumber $v)) { Add-ValidationFailure $Key "must be a number (got '$v')"; return }
    if ($Min -ne '-') {
        if ($ExclusiveMin) {
            if (Test-UmbraLessOrEqual $v $Min) { Add-ValidationFailure $Key "must be greater than $Min (got $v)"; return }
        } elseif (-not (Test-UmbraLessOrEqual $Min $v)) { Add-ValidationFailure $Key "must be >= $Min (got $v)"; return }
    }
    if ($Max -ne '-' -and -not (Test-UmbraLessOrEqual $v $Max)) { Add-ValidationFailure $Key "must be <= $Max (got $v)" }
}

function Assert-Pattern {
    param([string]$Key, [string]$Regex, [string]$Description)
    if (-not (Test-Present $Key)) { return }
    $v = Get-UmbraConfigValue $Key
    if ($v -cnotmatch $Regex) { Add-ValidationFailure $Key "invalid value '$v' ($Description)" }
}

function Assert-Boolean {
    param([string]$Key)
    if (-not (Test-Present $Key)) { return }
    $v = Get-UmbraConfigValue $Key
    if ($v.ToLowerInvariant() -notin @('true', 'false')) { Add-ValidationFailure $Key "must be true or false (got '$v')" }
}

function Assert-Mapping {
    param([string]$Key)
    if ((Test-Present $Key) -and -not (Test-IsMap $Key)) { Add-ValidationFailure $Key 'must be a mapping' }
}

function Test-Placeholder {
    param([string]$Key)
    if (-not (Test-Present $Key)) { return }
    $v = Get-UmbraConfigValue $Key
    if (($v.StartsWith('<') -and $v.EndsWith('>')) -or $v -eq 'REPLACE_ME') {
        Add-ValidationWarning $Key "placeholder value '$v' - replace it before deploying"
    }
}

function Assert-Pricing {
    param([string]$ModelPath)
    $p = "$ModelPath.pricing"
    if (-not (Test-Present $p)) { Add-ValidationFailure $p 'required key is missing'; return }
    if (-not (Test-IsMap $p)) { Add-ValidationFailure $p 'must be a mapping'; return }
    Assert-AllowedKey $p @('input_per_1m', 'output_per_1m', 'cached_input_per_1m', 'per_hour', 'currency')
    foreach ($k in @('input_per_1m', 'output_per_1m', 'cached_input_per_1m', 'per_hour')) { Assert-Range "$p.$k" '0' '-' }
    Assert-Pattern "$p.currency" '^[A-Z]{3}$' '3-letter ISO currency code'
    if (-not ((Test-Present "$p.input_per_1m") -and (Test-Present "$p.output_per_1m")) -and -not (Test-Present "$p.per_hour")) {
        Add-ValidationFailure $p 'needs input_per_1m + output_per_1m, or per_hour'
        return
    }
    $in = Get-UmbraConfigValue "$p.input_per_1m" '0'; $out = Get-UmbraConfigValue "$p.output_per_1m" '0'; $ph = Get-UmbraConfigValue "$p.per_hour" '0'
    if ((Test-UmbraNumber $in) -and (Test-UmbraNumber $out) -and (Test-UmbraNumber $ph) -and
        (Test-UmbraLessOrEqual $in '0') -and (Test-UmbraLessOrEqual $out '0') -and (Test-UmbraLessOrEqual $ph '0')) {
        Add-ValidationWarning $p 'all prices are 0 - the model is reported as unpriced'
    }
}

function Assert-DryRun {
    param([string]$ModelPath)
    $p = "$ModelPath.dry_run"
    if (-not (Test-Present $p)) { return }
    if (-not (Test-IsMap $p)) { Add-ValidationFailure $p 'must be a mapping'; return }
    Assert-AllowedKey $p @('quality', 'latency_ms', 'tokens_per_second', 'error_rate')
    Assert-Range "$p.quality" '0' '1'
    Assert-Range "$p.latency_ms" '0' '-'
    Assert-Range "$p.tokens_per_second" '0' '-' -ExclusiveMin
    Assert-Range "$p.error_rate" '0' '1'
}

function Invoke-Validation {
    Assert-AllowedKey '' @('umbra', 'production', 'apim', 'candidates', 'judge', 'capture', 'dispatcher', 'evaluation')
    foreach ($s in @('umbra', 'production', 'apim', 'candidates', 'judge', 'capture')) {
        if (-not (Test-Present $s)) { Add-ValidationFailure $s 'required section is missing' }
    }
    foreach ($s in @('umbra', 'production', 'apim', 'judge', 'capture', 'dispatcher', 'evaluation')) { Assert-Mapping $s }

    if (Test-IsMap 'umbra') {
        Assert-AllowedKey 'umbra' @('environment', 'location', 'resource_group', 'name_prefix', 'subscription_id', 'tags')
        Assert-Required @('umbra.environment', 'umbra.location', 'umbra.resource_group')
        Assert-Pattern 'umbra.environment' '^[a-z0-9-]{1,12}$' "1-12 lowercase letters, digits or '-'"
        if (Test-Present 'umbra.resource_group') {
            if (Test-IsMap 'umbra.resource_group') {
                Assert-AllowedKey 'umbra.resource_group' @('create', 'name')
                Assert-Required @('umbra.resource_group.name')
                Assert-Boolean 'umbra.resource_group.create'
            } else {
                Add-ValidationFailure 'umbra.resource_group' 'must be a mapping { create, name }'
            }
        }
        Assert-Pattern 'umbra.name_prefix' '^[a-z][a-z0-9]{2,9}$' '3-10 lowercase letters/digits, starting with a letter'
        Assert-Mapping 'umbra.tags'
    }

    if (Test-IsMap 'production') {
        Assert-AllowedKey 'production' @('type', 'foundry_account_name', 'foundry_resource_group', 'project_name', 'location', 'create',
            'deployment_name', 'model_name', 'model_format', 'model_version', 'sku', 'capacity', 'api_version', 'base_url', 'api_key_secret',
            'pricing', 'dry_run')
        Assert-Required @('production.deployment_name', 'production.model_name')
        Assert-Enum 'production.type' @('foundry', 'external')
        Assert-Boolean 'production.create'
        Assert-Range 'production.capacity' '1' '-' 'int'
        if ((Get-UmbraConfigValue 'production.type' 'foundry') -eq 'external') {
            Assert-Required @('production.base_url')
            Assert-Pattern 'production.base_url' '^https?://' 'must start with http:// or https://'
        } else {
            Assert-Required @('production.foundry_account_name', 'production.foundry_resource_group')
        }
        Assert-Pricing 'production'
        Assert-DryRun 'production'
    }

    if (Test-IsMap 'apim') {
        Assert-AllowedKey 'apim' @('mode', 'name', 'resource_group', 'sku', 'sku_capacity', 'publisher_email', 'publisher_name', 'api_path', 'shadow')
        Assert-Required @('apim.mode', 'apim.name', 'apim.resource_group', 'apim.api_path')
        Assert-Enum 'apim.mode' @('existing', 'new')
        Assert-Enum 'apim.sku' @('Developer', 'Basic', 'BasicV2', 'Standard', 'StandardV2', 'Premium', 'Consumption')
        Assert-Range 'apim.sku_capacity' '1' '-' 'int'
        Assert-Pattern 'apim.publisher_email' '^[^@\s]+@[^@\s]+\.[^@\s]+$' 'must be an e-mail address'
        Assert-Pattern 'apim.api_path' '^[a-zA-Z0-9][a-zA-Z0-9/_-]*$' "letters, digits, '/', '_' or '-', no leading '/'"
        if ((Get-UmbraConfigValue 'apim.mode') -eq 'new') { Assert-Required @('apim.sku', 'apim.publisher_email') }
        if (Test-Present 'apim.shadow') {
            if (Test-IsMap 'apim.shadow') {
                Assert-AllowedKey 'apim.shadow' @('enabled', 'mode', 'sampling_percent', 'include_operations', 'redact_pii', 'max_body_chars')
                Assert-Boolean 'apim.shadow.enabled'
                Assert-Boolean 'apim.shadow.redact_pii'
                Assert-Enum 'apim.shadow.mode' @('eventhub', 'apim-fanout')
                Assert-Range 'apim.shadow.sampling_percent' '0' '100'
                Assert-Range 'apim.shadow.max_body_chars' '1000' '180000' 'int'
                if (Test-Present 'apim.shadow.include_operations') {
                    if (-not (Test-IsList 'apim.shadow.include_operations') -or (Get-UmbraConfigLength 'apim.shadow.include_operations') -lt 1) {
                        Add-ValidationFailure 'apim.shadow.include_operations' 'must be a non-empty list'
                    }
                }
            } else {
                Add-ValidationFailure 'apim.shadow' 'must be a mapping'
            }
        }
    }

    $deps = [System.Collections.Generic.Dictionary[string, string]]::new()
    if ((Get-UmbraConfigValue 'production.type' 'foundry') -ceq 'foundry') {
        $deps["$(Get-UmbraConfigValue 'production.foundry_account_name')/$(Get-UmbraConfigValue 'production.deployment_name')"] = 'production'
    }
    $seen = @{}
    if (Test-Present 'candidates') {
        if (-not (Test-IsList 'candidates')) {
            Add-ValidationFailure 'candidates' 'must be a list'
        } else {
            $n = Get-UmbraCandidateCount
            if ($n -lt 1) { Add-ValidationFailure 'candidates' 'at least one candidate is required' }
            for ($i = 0; $i -lt $n; $i++) {
                $p = "candidates.$i"
                if (-not (Test-IsMap $p)) { Add-ValidationFailure $p 'must be a mapping'; continue }
                Assert-AllowedKey $p @('id', 'type', 'enabled', 'display_name', 'model', 'base_url', 'api_key_secret', 'auth', 'foundry_account_name',
                    'foundry_resource_group', 'project_name', 'location', 'deployment_name', 'model_name', 'create', 'model_format', 'model_version',
                    'sku', 'capacity', 'api_version', 'timeout_seconds', 'retries', 'max_concurrency', 'min_max_tokens', 'drop_params', 'request_overrides',
                    'pricing', 'dry_run', 'marketplace', 'account_id')
                Assert-Required @("$p.id", "$p.type")
                $id = Get-UmbraConfigValue "$p.id"; $type = Get-UmbraConfigValue "$p.type"
                Assert-Pattern "$p.id" '^[a-z0-9][a-z0-9-]{0,39}$' "1-40 lowercase letters, digits or '-'"
                if ($id) {
                    if ($seen.ContainsKey($id)) { Add-ValidationFailure "$p.id" "duplicate candidate id '$id'" }
                    $seen[$id] = $true
                }
                Assert-Enum "$p.type" (Get-UmbraCandidateTypeList)
                Assert-Boolean "$p.enabled"; Assert-Boolean "$p.create"
                Assert-Pattern "$p.base_url" '^https?://' 'must start with http:// or https://'
                Assert-Enum "$p.sku" @('Standard', 'GlobalStandard', 'DataZoneStandard', 'ProvisionedManaged', 'GlobalProvisionedManaged',
                    'DataZoneProvisionedManaged', 'GlobalBatch')
                Assert-Range "$p.capacity" '1' '-' 'int'
                Assert-Range "$p.timeout_seconds" '1' '600'
                Assert-Range "$p.retries" '0' '10' 'int'
                Assert-Range "$p.max_concurrency" '1' '256' 'int'
                Assert-Range "$p.min_max_tokens" '0' '-' 'int'
                if ((Test-Present "$p.drop_params") -and -not (Test-IsList "$p.drop_params")) { Add-ValidationFailure "$p.drop_params" 'must be a list' }
                Assert-Mapping "$p.request_overrides"
                if (Test-Present "$p.auth") {
                    if (Test-IsMap "$p.auth") {
                        Assert-AllowedKey "$p.auth" @('header', 'secret', 'prefix')
                        Assert-Required @("$p.auth.header")
                    } else {
                        Assert-Enum "$p.auth" @('managed_identity', 'key', 'none')
                    }
                }
                if (Test-Present "$p.marketplace") {
                    if (Test-IsMap "$p.marketplace") {
                        Assert-AllowedKey "$p.marketplace" @('publisher', 'offer', 'plan')
                        Assert-Required @("$p.marketplace.publisher", "$p.marketplace.offer", "$p.marketplace.plan")
                    } else {
                        Add-ValidationFailure "$p.marketplace" 'must be a mapping { publisher, offer, plan }'
                    }
                }
                switch -CaseSensitive ($type) {
                    { $_ -in @('foundry', 'fireworks-foundry', 'baseten-foundry') } {
                        Assert-Required @("$p.deployment_name", "$p.model_name")
                        if (-not (Get-UmbraCandidateAccount $i) -or -not (Get-UmbraCandidateResourceGroup $i)) {
                            Add-ValidationFailure "$p.foundry_account_name" 'required (with foundry_resource_group) when production is not type foundry'
                        }
                        foreach ($k in @('base_url', 'model')) {
                            if (Test-Present "$p.$k") { Add-ValidationWarning "$p.$k" "ignored for type $type (called through the Foundry deployment)" }
                        }
                    }
                    'custom-foundry' {
                        if (Test-Present "$p.base_url") { Assert-Required @("$p.model") }
                        else {
                            Assert-Required @("$p.deployment_name")
                            if (-not (Get-UmbraCandidateAccount $i)) { Add-ValidationFailure "$p.foundry_account_name" 'required when production is not type foundry' }
                        }
                    }
                    'external' { Assert-Required @("$p.base_url", "$p.model") }
                }
                if ($type -ceq 'custom-foundry' -or $type -ceq 'external') {
                    if ((Get-UmbraConfigBool "$p.create" 'false') -eq 'true') {
                        Add-ValidationFailure "$p.create" "create: true applies only to foundry / fireworks-foundry / baseten-foundry (type $type is never created)"
                    }
                    foreach ($k in @('project_name', 'location', 'model_format', 'model_version', 'sku', 'capacity')) {
                        if (Test-Present "$p.$k") { Add-ValidationWarning "$p.$k" "ignored for type $type (never created)" }
                    }
                }
                if ((Test-UmbraCandidateEnabled $i) -and (Test-UmbraCandidateProvisioned $i) -and (Get-UmbraCandidateValue $i 'deployment_name')) {
                    $dkey = "$(Get-UmbraCandidateAccount $i)/$(Get-UmbraCandidateValue $i 'deployment_name')"
                    if ($deps.ContainsKey($dkey)) { Add-ValidationFailure "$p.deployment_name" "deployment $dkey is already used by $($deps[$dkey])" }
                    $deps[$dkey] = $id
                }
                Test-Placeholder "$p.model"; Test-Placeholder "$p.base_url"; Test-Placeholder "$p.deployment_name"
                Assert-Pricing $p
                Assert-DryRun $p
            }
        }
    }

    if (Test-IsMap 'judge') {
        Assert-AllowedKey 'judge' @('type', 'foundry_account_name', 'foundry_resource_group', 'project_name', 'location', 'create',
            'deployment_name', 'model_name', 'model_format', 'model_version', 'sku', 'capacity', 'model', 'endpoint', 'api_version',
            'api_key_env', 'embeddings_deployment', 'rubric', 'temperature', 'workers', 'pricing')
        if (Test-Present 'judge.pricing') { Assert-Pricing 'judge' }
        Assert-Required @('judge.type')
        Assert-Enum 'judge.type' @('foundry', 'azure', 'openai', 'mock')
        Assert-Boolean 'judge.create'
        Assert-Range 'judge.capacity' '1' '-' 'int'
        Assert-Enum 'judge.sku' @('Standard', 'GlobalStandard', 'DataZoneStandard', 'ProvisionedManaged', 'GlobalProvisionedManaged',
            'DataZoneProvisionedManaged', 'GlobalBatch')
        if ((Get-UmbraConfigValue 'judge.type') -ceq 'foundry') {
            if (-not (Get-UmbraJudgeAccount) -or -not (Get-UmbraJudgeResourceGroup)) {
                Add-ValidationFailure 'judge.foundry_account_name' 'required (with foundry_resource_group) when production is not type foundry'
            }
        } else {
            foreach ($k in @('foundry_resource_group', 'project_name', 'location', 'create', 'model_name', 'model_format', 'model_version', 'sku', 'capacity')) {
                if (Test-Present "judge.$k") { Add-ValidationWarning "judge.$k" 'only used with judge.type foundry' }
            }
        }
        Assert-Range 'judge.temperature' '0' '2'
        Assert-Range 'judge.workers' '1' '-' 'int'
        switch (Get-UmbraConfigValue 'judge.type') {
            { $_ -in @('foundry', 'azure') } { Assert-Required @('judge.deployment_name') }
            'openai' { Assert-Required @('judge.endpoint') }
        }
        $rub = Get-UmbraConfigValue 'judge.rubric'
        if ($rub) {
            $full = if ([IO.Path]::IsPathRooted($rub)) { $rub } else { Join-Path (Get-UmbraRoot) $rub }
            if (-not (Test-Path -LiteralPath $full -PathType Leaf)) { Add-ValidationWarning 'judge.rubric' "rubric file not found: $rub" }
        }
        $prodAcct = Get-UmbraConfigValue 'production.foundry_account_name'
        if ((Get-UmbraConfigValue 'judge.type') -eq 'foundry' -and (Get-UmbraConfigValue 'judge.deployment_name') -and
            (Get-UmbraConfigValue 'judge.deployment_name') -eq (Get-UmbraConfigValue 'production.deployment_name') -and
            (Get-UmbraConfigValue 'judge.foundry_account_name' $prodAcct) -eq $prodAcct) {
            Add-ValidationWarning 'judge.deployment_name' 'judge uses the production deployment - use a different model to limit self-preference bias'
        }
    }

    if (Test-IsMap 'capture') {
        Assert-AllowedKey 'capture' @('sink', 'retention_days', 'results_store', 'event_hub')
        Assert-Required @('capture.sink')
        Assert-Enum 'capture.sink' @('eventhub', 'storage', 'appinsights')
        Assert-Range 'capture.retention_days' '1' '365' 'int'
        Assert-Enum 'capture.results_store' @('blob', 'cosmos', 'table')
        if (Test-Present 'capture.event_hub') {
            if (Test-IsMap 'capture.event_hub') {
                Assert-AllowedKey 'capture.event_hub' @('sku', 'partitions', 'name')
                Assert-Enum 'capture.event_hub.sku' @('Basic', 'Standard', 'Premium')
                Assert-Range 'capture.event_hub.partitions' '1' '32' 'int'
            } else {
                Add-ValidationFailure 'capture.event_hub' 'must be a mapping'
            }
        }
    }

    if (Test-IsMap 'dispatcher') {
        Assert-AllowedKey 'dispatcher' @('hosting', 'default_timeout_seconds', 'default_retries', 'default_max_concurrency', 'stream', 'image')
        Assert-Enum 'dispatcher.hosting' @('function', 'containerapp_job')
        Assert-Range 'dispatcher.default_timeout_seconds' '1' '-'
        Assert-Range 'dispatcher.default_retries' '0' '-' 'int'
        Assert-Range 'dispatcher.default_max_concurrency' '1' '-' 'int'
        Assert-Boolean 'dispatcher.stream'
    }
    if (Test-IsMap 'evaluation') {
        Assert-AllowedKey 'evaluation' @('monthly_requests', 'output_dir')
        if ((Test-Present 'evaluation.monthly_requests') -and (Get-UmbraConfigValue 'evaluation.monthly_requests') -ne 'auto') {
            Assert-Range 'evaluation.monthly_requests' '1' '-' 'int'
        }
    }
}

Initialize-UmbraCommand -Command 'config validate' -Config $Config -Output $Output -NoColor:$NoColor
Write-UmbraSection "Configuration $(Get-UmbraConfigPath)"
if (-not (Import-UmbraConfig)) { exit (Complete-UmbraCommand) }
Invoke-Validation
if ((Get-UmbraStatusCount 'FAIL') -eq 0) {
    $n = Get-UmbraCandidateCount
    $types = [System.Collections.Generic.List[string]]::new()
    for ($i = 0; $i -lt $n; $i++) {
        $t = Get-UmbraCandidateValue $i 'type'
        if (-not $types.Contains($t)) { $types.Add($t) }
    }
    Add-UmbraResult PASS config 'schema' "configuration is valid: $n candidate(s) ($([string]::Join(', ', $types))), apim.mode $(Get-UmbraConfigValue 'apim.mode'), shadow.mode $(Get-UmbraConfigValue 'apim.shadow.mode' 'eventhub')"
}
exit (Complete-UmbraCommand)
