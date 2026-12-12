#Requires -Version 7.0
<#
.SYNOPSIS
    umbra candidates list|add|remove|test - manage candidates in the configuration (comment-preserving text edits)
    and send a test chat completion (PowerShell twin of scripts/bash/candidates.sh).
.EXAMPLE
    ./umbra.ps1 candidates add -Id fw-qwen -Type external -Model accounts/fireworks/models/qwen3-235b-a22b -BaseUrl https://api.fireworks.ai/inference/v1 -InputPrice 0.22 -OutputPrice 0.88
.EXAMPLE
    ./umbra.ps1 candidates test -Id foundry-mini -Prompt "Say hi"
#>
[CmdletBinding()]
param(
    [Parameter(Position = 0)][string]$Action = '',
    [string]$Id = '',
    [string]$Type = '',
    [string]$Model = '',
    [string]$BaseUrl = '',
    [string]$Deployment = '',
    [string]$Account = '',
    [string]$AccountRg = '',
    [string]$ApiKeySecret = '',
    [string]$InputPrice = '',
    [string]$OutputPrice = '',
    [string]$PerHour = '',
    [switch]$NoCreate,
    [string]$Project = '',
    [string]$Location = '',
    [string]$ModelName = '',
    [string]$ModelVersion = '',
    [string]$ModelFormat = '',
    [string]$Sku = '',
    [string]$Capacity = '',
    [switch]$Disabled,
    [string]$Prompt = 'Reply with one short sentence: are you ready?',
    [string]$MaxTokens = '64',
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
Usage: ./umbra.ps1 candidates list   [-Config <file>] [-Output table|json]
       ./umbra.ps1 candidates add    -Id <id> -Type foundry|fireworks-foundry|baseten-foundry|custom-foundry|external [options]
       ./umbra.ps1 candidates remove -Id <id>
       ./umbra.ps1 candidates test   -Id <id> [-Prompt "..."] [-MaxTokens 64] [-Vault <name>]

list     Table of candidates: id, type, model / deployment, enabled, pricing.
add      Appends a candidate block at the end of the candidates list (comments are preserved; fails when the
         id already exists). Options:
           -Model <name>             Endpoint model id (external; custom-foundry with -BaseUrl)
           -BaseUrl <url>            OpenAI-compatible base URL (external; custom-foundry managed compute endpoint)
           -Deployment <name>        Foundry deployment name (foundry / fireworks-foundry / baseten-foundry;
                                     custom-foundry existing deployment)
           -Account <name>           Foundry account (default production.foundry_account_name)
           -AccountRg <rg>           Foundry account resource group (default production.foundry_resource_group)
           -Project <name>           Foundry project (default production.project_name)
           -Location <region>        Region for resources deploy creates (default production.location / umbra.location)
           -ApiKeySecret <name>      Key Vault secret with the API key (external / custom-foundry endpoint;
                                     default <id>-api-key)
           -InputPrice <n>           Price per 1M input tokens
           -OutputPrice <n>          Price per 1M output tokens
           -PerHour <n>              Fixed hosting cost per hour (instead of token prices)
           -NoCreate                 create: false - account, project and deployment must already exist
           -ModelName <name>         Catalog model name (Foundry types; default = -Model, else the deployment)
           -ModelVersion <v>         Catalog model version (used when deploy creates the deployment)
           -ModelFormat <f>          Catalog model format (default OpenAI | Fireworks | Baseten per type)
           -Sku <sku>                Deployment SKU (default GlobalStandard)
           -Capacity <n>             Capacity in thousands of TPM or PTU (default 50)
           -Disabled                 Add the candidate with enabled: false
remove   Removes the candidate block (and the comment lines attached to it). The last candidate cannot be removed.
test     Sends one chat completion and prints status, latency (ms), tokens, cost estimate and the first 200
         characters of the answer (Foundry: az rest --resource https://cognitiveservices.azure.com; others:
         az rest --skip-authorization-header with the key from Key Vault or FIREWORKS_API_KEY / BASETEN_API_KEY /
         EXTERNAL_API_KEY by provider family, passed through a temporary 600 headers file).

Kebab-case forms (--id, --type, --base-url, --input-price, ...) are accepted through ./umbra.ps1.
Common parameters: -Config <file>, -Output table|json, -NoColor, -Help
Exit codes: 0 OK, 1 failure (id exists / not found / test call failed), 2 invalid usage or prerequisites missing
'@
if ($Help) { [Console]::Out.WriteLine($usage); exit 0 }
if (-not $Action) { Write-UmbraUsageError 'an action is required: list | add | remove | test'; exit 2 }
$Action = $Action.ToLowerInvariant()
if ($Action -notin @('list', 'add', 'remove', 'test')) { Write-UmbraUsageError "unknown action '$Action' (list | add | remove | test)"; exit 2 }
$Type = $Type.ToLowerInvariant()

function ConvertTo-YamlScalar {
    param([string]$Value)
    if ($Value -cmatch '^[A-Za-z0-9_./@+-][A-Za-z0-9_./:@+-]*$' -and $Value -cnotmatch '^(true|false|null|yes|no|on|off|~)$' -and -not (Test-UmbraNumber $Value)) {
        return $Value
    }
    return '"' + $Value.Replace('\', '\\').Replace('"', '\"') + '"'
}

function Find-CandidateBlock {
    <# -> { Cs; Ce; Lc; Ind } or $null when there is no candidates key #>
    param([System.Collections.Generic.List[string]]$Lines)
    $n = $Lines.Count
    $cs = -1
    for ($i = 0; $i -lt $n; $i++) {
        if ($Lines[$i] -match '^candidates:\s*(#.*)?$') { $cs = $i; break }
        if ($Lines[$i] -match '^candidates:\s*[^\s#]') { return 'flow' }
    }
    if ($cs -lt 0) { return $null }
    $ce = $n
    for ($i = $cs + 1; $i -lt $n; $i++) { if ($Lines[$i] -match '^[^\s#-]') { $ce = $i; break } }
    $lc = $cs
    for ($i = $ce - 1; $i -gt $cs; $i--) { if ($Lines[$i].Trim() -and $Lines[$i] -match '^[\s-]') { $lc = $i; break } }
    $ind = '  '
    for ($i = $cs + 1; $i -lt $ce; $i++) { if ($Lines[$i] -match '^(\s*)-\s') { $ind = $Matches[1]; break } }
    return [pscustomobject]@{ Cs = $cs; Ce = $ce; Lc = $lc; Ind = $ind }
}

function Save-ConfigLine {
    param([System.Collections.Generic.List[string]]$Lines)
    $path = Get-UmbraConfigPath
    $tmp = "$path.umbra-edit.$PID"
    [IO.File]::WriteAllText($tmp, [string]::Join("`n", $Lines) + "`n")
    Move-Item -LiteralPath $tmp -Destination $path -Force
}

function Read-ConfigLine {
    $l = [System.Collections.Generic.List[string]]::new()
    foreach ($x in [IO.File]::ReadAllLines((Get-UmbraConfigPath))) { $l.Add($x.TrimEnd("`r")) }
    return , $l
}

function Invoke-List {
    if (-not (Import-UmbraConfig)) { return }
    $n = Get-UmbraCandidateCount
    Add-UmbraTable "Candidates ($(Get-UmbraConfigPath))" @('ID', 'Type', 'Model / deployment', 'Enabled', 'Pricing')
    for ($i = 0; $i -lt $n; $i++) {
        $t = Get-UmbraCandidateValue $i 'type'
        Add-UmbraTableRow @((Get-UmbraCandidateValue $i 'id'), $t, (Get-UmbraCandidateModel $i), (Get-UmbraConfigBool "candidates.$i.enabled" 'true'), (Get-UmbraPricingLabel "candidates.$i"))
    }
    Add-UmbraResult INFO candidates 'list' "$n candidate(s); production: $(Get-UmbraConfigValue 'production.deployment_name') ($(Get-UmbraPricingLabel 'production'))"
}

function Invoke-Add {
    if (-not $Id) { Write-UmbraUsageError '--id is required'; return 2 }
    if (-not $Type) { Write-UmbraUsageError '--type is required'; return 2 }
    $types = Get-UmbraCandidateTypeList
    if ($types -cnotcontains $Type) { Write-UmbraUsageError "--type must be one of: $([string]::Join(' ', $types))"; return 2 }
    if ($Id -cnotmatch '^[a-z0-9][a-z0-9-]{0,39}$') { Write-UmbraUsageError "--id must be 1-40 lowercase letters, digits or '-'"; return 2 }
    foreach ($v in @($InputPrice, $OutputPrice, $PerHour, $Capacity)) {
        if ($v -and -not (Test-UmbraNumber $v)) { Write-UmbraUsageError "prices and capacity must be numbers (got '$v')"; return 2 }
    }
    # mode: provisioned (Foundry deployment deploy may create) | deployment (existing custom-foundry) | endpoint
    $mode = 'endpoint'
    if ((Get-UmbraProvisionedTypeList) -ccontains $Type) { $mode = 'provisioned' }
    elseif ($Type -ceq 'custom-foundry' -and -not $BaseUrl) { $mode = 'deployment' }
    $url = $BaseUrl
    if ($mode -ne 'endpoint') {
        if (-not $Deployment) {
            $alt = if ($url) { ' (or --base-url + --model for custom-foundry)' } else { '' }
            Write-UmbraUsageError "--deployment is required for $Type candidates$alt"; return 2
        }
    } else {
        if (-not $Model) { Write-UmbraUsageError "--model is required for $Type candidates with --base-url"; return 2 }
        if (-not $url) { Write-UmbraUsageError "--base-url is required for $Type candidates"; return 2 }
        if ($url -cnotmatch '^https?://') { Write-UmbraUsageError '--base-url must start with http:// or https://'; return 2 }
    }
    if ($mode -ne 'provisioned' -and ($NoCreate -or $Project -or $Location -or $ModelVersion -or $ModelFormat -or $Sku -or $Capacity)) {
        Write-UmbraUsageError '--no-create, --project, --location, --model-version/format, --sku and --capacity only apply to foundry / fireworks-foundry / baseten-foundry'; return 2
    }
    if ($mode -eq 'endpoint' -and ($Account -or $AccountRg)) { Write-UmbraUsageError "--account / --account-rg do not apply to $Type candidates with --base-url"; return 2 }

    if (-not (Import-UmbraConfig)) { return -1 }
    if ((Find-UmbraCandidate $Id) -ge 0) {
        Add-UmbraResult FAIL candidates 'add' "candidate '$Id' already exists in $(Get-UmbraConfigPath)"
        return -1
    }
    $lines = Read-ConfigLine
    $blk = Find-CandidateBlock $lines
    if ($blk -is [string]) {
        Add-UmbraResult FAIL candidates 'config' 'candidates is written as a flow collection - convert it to a block list (- id: ...) first'
        return -1
    }
    if ($null -eq $blk) { $lines.Add(''); $lines.Add('candidates:'); $blk = Find-CandidateBlock $lines }
    $ind = $blk.Ind; $k = "$ind  "
    $b = [System.Collections.Generic.List[string]]::new()
    $b.Add("$ind- id: $Id")
    $b.Add("${k}type: $Type")
    if ($Disabled) { $b.Add("${k}enabled: false") }
    if ($mode -ne 'endpoint') {
        if ($AccountRg) { $b.Add("${k}foundry_resource_group: $(ConvertTo-YamlScalar $AccountRg)") }
        if ($Account) { $b.Add("${k}foundry_account_name: $(ConvertTo-YamlScalar $Account)") }
        if ($Project) { $b.Add("${k}project_name: $(ConvertTo-YamlScalar $Project)") }
        if ($Location) { $b.Add("${k}location: $(ConvertTo-YamlScalar $Location)") }
        $b.Add("${k}deployment_name: $(ConvertTo-YamlScalar $Deployment)")
        if ($mode -eq 'provisioned') {
            $mn = if ($ModelName) { $ModelName } elseif ($Model) { $Model } else { $Deployment }
            $b.Add("${k}model_name: $(ConvertTo-YamlScalar $mn)")
            if ($NoCreate) { $b.Add("${k}create: false") }
            if ($ModelFormat) { $b.Add("${k}model_format: $(ConvertTo-YamlScalar $ModelFormat)") }
            if ($ModelVersion) { $b.Add("${k}model_version: `"$ModelVersion`"") }
            if ($Sku) { $b.Add("${k}sku: $Sku") }
            if ($Capacity) { $b.Add("${k}capacity: $Capacity") }
        } elseif ($ModelName) {
            $b.Add("${k}model_name: $(ConvertTo-YamlScalar $ModelName)")
        }
    } else {
        $b.Add("${k}model: $(ConvertTo-YamlScalar $Model)")
        $b.Add("${k}base_url: $(ConvertTo-YamlScalar $url)")
        if ($ApiKeySecret) { $b.Add("${k}api_key_secret: $(ConvertTo-YamlScalar $ApiKeySecret)") }
    }
    if ($PerHour) {
        $b.Add("${k}pricing: { per_hour: $PerHour }")
    } else {
        $in = if ($InputPrice) { $InputPrice } else { '0' }
        $outp = if ($OutputPrice) { $OutputPrice } else { '0' }
        $b.Add("${k}pricing: { input_per_1m: $in, output_per_1m: $outp }")
    }
    $out = [System.Collections.Generic.List[string]]::new()
    for ($i = 0; $i -le $blk.Lc; $i++) { $out.Add($lines[$i]) }
    if ($lines[$blk.Lc].Trim() -and $blk.Lc -ne $blk.Cs) { $out.Add('') }
    $out.AddRange($b)
    for ($i = $blk.Lc + 1; $i -lt $lines.Count; $i++) { $out.Add($lines[$i]) }
    Save-ConfigLine $out
    if ((Read-UmbraYaml -Path (Get-UmbraConfigPath)) -and (Find-UmbraCandidate $Id) -ge 0) {
        Add-UmbraResult PASS candidates 'add' "candidate '$Id' ($Type) added to $(Get-UmbraConfigPath)"
    } else {
        Add-UmbraResult FAIL candidates 'add' "the file was written but '$Id' could not be read back - check $(Get-UmbraConfigPath)"
    }
    if (-not $PerHour -and -not $InputPrice -and -not $OutputPrice) {
        Add-UmbraResult WARN candidates 'pricing' "no price given - '$Id' is reported as unpriced (use --input-price/--output-price or --per-hour)"
    }
    if ($mode -eq 'endpoint') {
        $fam = Get-UmbraCandidateProvider (Find-UmbraCandidate $Id)
        if ($fam -eq 'foundry') { $fam = 'external' }
        Add-UmbraResult INFO candidates 'next steps' "./umbra.sh provider register --provider $fam ; ./umbra.sh candidates test --id $Id ; ./umbra.sh deploy"
    } else {
        Add-UmbraResult INFO candidates 'next steps' "./umbra.sh check foundry ; ./umbra.sh candidates test --id $Id ; ./umbra.sh deploy"
    }
    return -1
}

function Invoke-Remove {
    if (-not $Id) { Write-UmbraUsageError '--id is required'; return 2 }
    if (-not (Import-UmbraConfig)) { return -1 }
    if ((Find-UmbraCandidate $Id) -lt 0) {
        Add-UmbraResult FAIL candidates 'remove' "candidate '$Id' not found in $(Get-UmbraConfigPath)"
        return -1
    }
    if ((Get-UmbraCandidateCount) -le 1) {
        Add-UmbraResult FAIL candidates 'remove' 'cannot remove the last candidate - at least one is required'
        return -1
    }
    $lines = Read-ConfigLine
    $blk = Find-CandidateBlock $lines
    $il = $blk.Ind.Length
    $starts = [System.Collections.Generic.List[int]]::new()
    $itemRe = '^' + [regex]::Escape($blk.Ind) + '-\s'
    for ($i = $blk.Cs + 1; $i -le $blk.Lc; $i++) { if ($lines[$i] -match $itemRe) { $starts.Add($i) } }
    $idRe = '^\s*(-\s+)?id:\s*["'']?([a-z0-9-]+)["'']?\s*(#.*)?$'
    $s = -1; $e = -1
    for ($j = 0; $j -lt $starts.Count -and $s -lt 0; $j++) {
        $st = $starts[$j]
        $en = if ($j + 1 -lt $starts.Count) { $starts[$j + 1] } else { $blk.Lc + 1 }
        for ($i = $st; $i -lt $en; $i++) {
            if ($lines[$i] -match $idRe -and $Matches[2] -ceq $Id) { $s = $st; $e = $en; break }
        }
    }
    if ($s -lt 0) {
        Add-UmbraResult FAIL candidates 'remove' "could not locate the block of '$Id' (unusual layout) - edit $(Get-UmbraConfigPath) by hand"
        return -1
    }
    $indentOf = { param($x) $x.Length - $x.TrimStart().Length }
    $isBlank = { param($x) -not $x.Trim() }
    $isComment = { param($x) $x -match '^\s*#' }
    while ($e - 1 -gt $s -and ((& $isBlank $lines[$e - 1]) -or ((& $isComment $lines[$e - 1]) -and (& $indentOf $lines[$e - 1]) -le $il))) { $e-- }
    while ($s - 1 -gt $blk.Cs -and (& $isComment $lines[$s - 1]) -and (& $indentOf $lines[$s - 1]) -le $il -and $lines[$s - 1] -match '^\s') { $s-- }
    $out = [System.Collections.Generic.List[string]]::new()
    for ($i = 0; $i -lt $s; $i++) { $out.Add($lines[$i]) }
    for ($i = $e; $i -lt $lines.Count; $i++) { $out.Add($lines[$i]) }
    if ($s -gt 0 -and $s -lt $out.Count -and (& $isBlank $out[$s - 1]) -and (& $isBlank $out[$s])) { $out.RemoveAt($s) }
    Save-ConfigLine $out
    if ((Read-UmbraYaml -Path (Get-UmbraConfigPath)) -and (Find-UmbraCandidate $Id) -lt 0) {
        Add-UmbraResult PASS candidates 'remove' "candidate '$Id' removed from $(Get-UmbraConfigPath) ($(Get-UmbraCandidateCount) left)"
    } else {
        Add-UmbraResult FAIL candidates 'remove' "'$Id' is still present or the file no longer parses - check $(Get-UmbraConfigPath)"
    }
    return -1
}

function Invoke-Test {
    if (-not $Id) { Write-UmbraUsageError '--id is required'; return 2 }
    if ($MaxTokens -notmatch '^[0-9]+$') { Write-UmbraUsageError '--max-tokens must be an integer'; return 2 }
    if (-not (Import-UmbraConfig)) { return -1 }
    $i = Find-UmbraCandidate $Id
    if ($i -lt 0) {
        Add-UmbraResult FAIL candidates 'test' "candidate '$Id' not found in $(Get-UmbraConfigPath)"
        return -1
    }
    Write-UmbraSection "Test call to $Id"
    if (-not (Assert-UmbraAz)) { return -1 }
    $type = Get-UmbraCandidateValue $i 'type'
    if (Test-UmbraCandidateFoundry $i) {
        $mdl = Get-UmbraCandidateModel $i
        if (-not $mdl) { $mdl = Get-UmbraCandidateValue $i 'deployment_name' }
    } else {
        $mdl = Get-UmbraCandidateValue $i 'model'
    }
    $body = '{"model": ' + (ConvertTo-UmbraJsonString $mdl) + ', "messages": [{"role": "user", "content": ' + (ConvertTo-UmbraJsonString $Prompt) + '}], "max_tokens": ' + $MaxTokens + '}'
    $bf = New-UmbraTempFile -Label 'body'
    [IO.File]::WriteAllText($bf, $body)
    $sw = [System.Diagnostics.Stopwatch]::new()
    if (Test-UmbraCandidateFoundry $i) {
        $url = "https://$(Get-UmbraCandidateAccount $i).openai.azure.com/openai/v1/chat/completions"
        $sw.Start()
        $r = Invoke-UmbraAz @('rest', '--method', 'post', '--resource', 'https://cognitiveservices.azure.com', '--url', $url, '--body', "@$bf", '--headers', 'Content-Type=application/json', '-o', 'json')
        $sw.Stop()
    } else {
        $key = ''
        $secret = Get-UmbraCandidateSecret $i; $header = Get-UmbraCandidateAuthHeader $i; $prefix = Get-UmbraCandidateAuthPrefix $i
        $authMode = if ((Get-UmbraConfigKind "candidates.$i.auth") -eq 'map') { '' } else { Get-UmbraCandidateValue $i 'auth' }
        $envName = Get-UmbraProviderKeyEnv (Get-UmbraCandidateProvider $i)
        if (-not $envName) { $envName = 'EXTERNAL_API_KEY' }
        if ($authMode -eq 'none') { $header = 'none' }
        if ($header.ToLowerInvariant() -ne 'none') {
            $key = Get-UmbraEnvValue $envName
            if (-not $key -and $secret) {
                $vaultInfo = Resolve-UmbraVault -Vault $Vault
                if ($vaultInfo) {
                    $s = Get-UmbraSecret -Vault $vaultInfo.Name -Name $secret
                    if ($s.Status -eq 0 -and -not (Test-UmbraPlaceholderSecret $s.Value)) { $key = $s.Value }
                }
            }
            if (-not $key) {
                $secretText = if ($secret) { $secret } else { '?' }
                Add-UmbraResult FAIL candidates "test $Id" "no usable API key (Key Vault secret $secretText or `$$envName) - run: ./umbra.sh provider register --provider $($envName.Split('_')[0].ToLowerInvariant())"
                Remove-Item -LiteralPath $bf -Force -ErrorAction SilentlyContinue
                return -1
            }
        }
        $url = (Get-UmbraCandidateValue $i 'base_url').TrimEnd('/') + '/chat/completions'
        $sw.Start()
        $r = Invoke-UmbraRestExternal -Method post -Url $url -HeaderName $header -HeaderValue "$prefix$key" -Arguments @('--body', "@$bf", '-o', 'json')
        $sw.Stop()
    }
    Remove-Item -LiteralPath $bf -Force -ErrorAction SilentlyContinue
    $ms = [long]$sw.ElapsedMilliseconds
    Add-UmbraTable "Test call $Id" @('Status', 'Latency (ms)', 'Prompt tokens', 'Completion tokens', 'Cost', 'Answer (first 200 chars)')
    if (-not $r.Ok) {
        $st = Get-UmbraHttpStatus $r
        if ($st -eq '0') { $st = 'error' }
        Add-UmbraTableRow @($st, "$ms", '-', '-', '-', (Get-UmbraAzErrorSummary $r))
        Add-UmbraResult FAIL candidates "test $Id" "HTTP $st after $ms ms calling ${url}: $(Get-UmbraAzErrorSummary $r)"
        return -1
    }
    $content = Get-UmbraJsonValue -Json $r.Text -Path 'choices.0.message.content'
    $pt = Get-UmbraJsonValue -Json $r.Text -Path 'usage.prompt_tokens'; if (-not $pt) { $pt = '0' }
    $ct = Get-UmbraJsonValue -Json $r.Text -Path 'usage.completion_tokens'; if (-not $ct) { $ct = '0' }
    $finish = Get-UmbraJsonValue -Json $r.Text -Path 'choices.0.finish_reason'
    $cur = Get-UmbraConfigValue "candidates.$i.pricing.currency" (Get-UmbraConfigValue 'production.pricing.currency' 'USD')
    $ph = Get-UmbraConfigValue "candidates.$i.pricing.per_hour"
    if ($ph) {
        $cost = "fixed $ph $cur/hour"
    } else {
        $in = ConvertTo-UmbraDouble (Get-UmbraConfigValue "candidates.$i.pricing.input_per_1m" '0')
        $outp = ConvertTo-UmbraDouble (Get-UmbraConfigValue "candidates.$i.pricing.output_per_1m" '0')
        $c = ((ConvertTo-UmbraDouble $pt) * $in + (ConvertTo-UmbraDouble $ct) * $outp) / 1000000
        $cost = $c.ToString('F6', [System.Globalization.CultureInfo]::InvariantCulture) + " $cur"
    }
    $short = ConvertTo-UmbraSanitized $content
    if ($short.Length -gt 200) { $short = $short.Substring(0, 200) }
    $finishText = if ($finish) { $finish } else { 'n/a' }
    Add-UmbraTableRow @('200', "$ms", $pt, $ct, $cost, $short)
    Add-UmbraResult PASS candidates "test $Id" "HTTP 200 in $ms ms, $pt prompt + $ct completion tokens, cost $cost, finish_reason $finishText"
    Add-UmbraResult INFO candidates 'answer' $short
    return -1
}

Initialize-UmbraCommand -Command "candidates $Action" -Config $Config -Output $Output -NoColor:$NoColor
$rc = -1
switch ($Action) {
    'list' { Invoke-List }
    'add' { $rc = Invoke-Add }
    'remove' { $rc = Invoke-Remove }
    'test' { $rc = Invoke-Test }
}
if ($rc -ge 0) { exit $rc }
exit (Complete-UmbraCommand)
