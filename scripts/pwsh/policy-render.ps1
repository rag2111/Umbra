#Requires -Version 7.0
<#
.SYNOPSIS
    umbra policy render - renders the APIM policy templates of infra/terraform/policies with every placeholder
    substituted (PowerShell twin of scripts/bash/policy-render.sh).
.EXAMPLE
    ./umbra.ps1 policy render -Mode apim-fanout -Out ./policies
#>
[CmdletBinding()]
param(
    [string]$Mode = '',
    [string]$Out = '',
    [Alias('c')][string]$Config = '',
    [Alias('o')][ValidateSet('table', 'json', 'records')][string]$Output = 'table',
    [switch]$NoColor,
    [Alias('h')][switch]$Help
)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'lib/Common.psm1') -Force

$usage = @'
Usage: ./umbra.ps1 policy render [-Mode eventhub|apim-fanout] [-Out <dir>] [-Config <file>] [-Output table|json]

Renders infra/terraform/policies/*.xml (env UMBRA_POLICY_DIR overrides the source directory):
  __PRODUCTION_BACKEND_ID__  -> umbra-production
  __CANDIDATE_CALLS__        -> eventhub: a comment (the Shadow Dispatcher calls the candidates)
                                apim-fanout: one send-one-way-request per enabled candidate (umbra-candidate-call.xml)
  __AUTH_CHOOSE__            -> one <when> per candidate (managed identity for Foundry, Key Vault backed named value
                                umbra-cand-<id>-key in the configured header otherwise)
APIM named values ({{umbra-...}}) are kept: Terraform creates them. Each output is checked: no placeholder left,
well-formed XML once the C# policy expressions are blanked, single policy inside <backend>.

Parameters (kebab-case forms such as --mode / --out are accepted through ./umbra.ps1)
  -Mode <mode>     eventhub | apim-fanout (default apim.shadow.mode)
  -Out <dir>       Output directory (default .umbra/policies/<mode>)
  -Config <file>   Configuration file (default config/umbra.config.yaml, env UMBRA_CONFIG)
  -Output <fmt>    table | json
  -NoColor         Disable colours
  -Help            This help

Exit codes: 0 rendered and valid, 1 invalid output, 2 templates / config missing
'@
if ($Help) { [Console]::Out.WriteLine($usage); exit 0 }

function Get-SortedUnique {
    <# distinct regex match values in ordinal order (same as LC_ALL=C sort -u in the Bash script) #>
    param([System.Text.RegularExpressions.MatchCollection]$MatchList)
    $set = [System.Collections.Generic.SortedSet[string]]::new([StringComparer]::Ordinal)
    foreach ($m in $MatchList) { $null = $set.Add($m.Value) }
    return , [string[]]@($set)
}

function ConvertTo-XmlEscaped { param([string]$Text) return $Text.Replace('&', '&amp;').Replace('<', '&lt;').Replace('>', '&gt;').Replace('"', '&quot;') }

function Get-CandidateCall {
    param([string]$PolicyDir, [string]$ApiPath)
    $tplFile = Join-Path $PolicyDir 'umbra-candidate-call.xml'
    if (-not (Test-Path -LiteralPath $tplFile)) { Add-UmbraResult FAIL policy 'candidate template' "missing $tplFile"; return '' }
    $tpl = [IO.File]::ReadAllText($tplFile).TrimEnd("`n")
    $calls = [System.Collections.Generic.List[string]]::new()
    $n = Get-UmbraCandidateCount
    for ($i = 0; $i -lt $n; $i++) {
        if (-not (Test-UmbraCandidateEnabled $i)) { continue }
        $id = Get-UmbraCandidateValue $i 'id'; $type = Get-UmbraCandidateValue $i 'type'
        $model = if (Test-UmbraCandidateFoundry $i) { Get-UmbraCandidateValue $i 'deployment_name' } else { Get-UmbraCandidateValue $i 'model' }
        $timeout = (Get-UmbraCandidateValue $i 'timeout_seconds' (Get-UmbraConfigValue 'dispatcher.default_timeout_seconds' '120')).Split('.')[0]
        $json = if ((Get-UmbraConfigKind "candidates.$i.request_overrides") -eq 'map') { ConvertTo-UmbraConfigJson "candidates.$i.request_overrides" } else { '{}' }
        $b64 = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($json))
        $floor = Get-UmbraCandidateValue $i 'min_max_tokens' '0'
        if ((Get-UmbraCandidateValue $i 'base_url').StartsWith('http://')) {
            Add-UmbraResult WARN policy "candidate $id" 'base_url is plain http - APIM backends should use https'
        }
        $model = $model.Replace('\', '\\').Replace('"', '\"')
        $t = $tpl.Replace('__CANDIDATE_ID__', $id).Replace('__PROVIDER_TYPE__', $type).Replace('__MODEL__', (ConvertTo-XmlEscaped $model))
        $t = $t.Replace('__TIMEOUT__', $timeout).Replace('__CANDIDATES_PATH__', "$ApiPath-candidates").Replace('__OVERRIDES_B64__', $b64).Replace('__MIN_MAX_TOKENS__', $floor)
        $calls.Add($t)
    }
    return [string]::Join("`n", $calls)
}

function Get-AuthChoose {
    $sb = [System.Text.StringBuilder]::new()
    $tab3 = "`t`t`t"; $tab4 = "`t`t`t`t"; $tab5 = "`t`t`t`t`t"
    $n = Get-UmbraCandidateCount
    for ($i = 0; $i -lt $n; $i++) {
        if (-not (Test-UmbraCandidateEnabled $i)) { continue }
        $id = Get-UmbraCandidateValue $i 'id'
        $cond = "@(context.Variables.GetValueOrDefault<string>(`"umbraCandidateId`", `"`") == `"$id`")"
        [void]$sb.Append("$tab3<when condition=`"$cond`">`n")
        if (Test-UmbraCandidateFoundry $i) {
            [void]$sb.Append("$tab4<authentication-managed-identity resource=`"https://cognitiveservices.azure.com`" />`n")
        } else {
            $header = Get-UmbraCandidateAuthHeader $i; $prefix = Get-UmbraCandidateAuthPrefix $i
            $authMode = if ((Get-UmbraConfigKind "candidates.$i.auth") -eq 'map') { '' } else { Get-UmbraCandidateValue $i 'auth' }
            if ($header.ToLowerInvariant() -eq 'none' -or $authMode -eq 'none') {
                [void]$sb.Append("$tab4<set-header name=`"Authorization`" exists-action=`"delete`" />`n")
            } else {
                [void]$sb.Append("$tab4<set-header name=`"$(ConvertTo-XmlEscaped $header)`" exists-action=`"override`">`n")
                [void]$sb.Append("$tab5<value>$(ConvertTo-XmlEscaped $prefix){{umbra-cand-$id-key}}</value>`n")
                [void]$sb.Append("$tab4</set-header>`n")
            }
        }
        [void]$sb.Append("$tab3</when>`n")
    }
    [void]$sb.Append("$tab3<otherwise>`n$tab4<return-response><set-status code=`"404`" reason=`"Unknown UMBRA candidate`" /></return-response>`n$tab3</otherwise>")
    return $sb.ToString()
}

Initialize-UmbraCommand -Command 'policy render' -Config $Config -Output $Output -NoColor:$NoColor
if (-not (Import-UmbraConfig)) { exit (Complete-UmbraCommand) }
if (-not $Mode) { $Mode = Get-UmbraConfigValue 'apim.shadow.mode' 'eventhub' }
if ($Mode -notin @('eventhub', 'apim-fanout')) { Write-UmbraUsageError '--mode must be eventhub or apim-fanout'; exit 2 }
$polDir = if ($env:UMBRA_POLICY_DIR) { $env:UMBRA_POLICY_DIR } else { Join-Path (Get-UmbraRoot) 'infra/terraform/policies' }
if (-not $Out) { $Out = Join-Path (Get-UmbraStateDir) "policies/$Mode" }
$Out = Resolve-UmbraPath -Path $Out
$apiPath = Get-UmbraConfigValue 'apim.api_path' 'umbra/openai'
Write-UmbraSection "Render APIM policies ($Mode)"
$templates = @(Get-ChildItem -Path $polDir -Filter '*.xml' -File -ErrorAction SilentlyContinue | Sort-Object Name)
if ($templates.Count -eq 0) {
    Add-UmbraPrerequisiteFailure 'policies' "no policy templates in $polDir"
    exit (Complete-UmbraCommand)
}
$null = New-Item -ItemType Directory -Path $Out -Force

$calls = ''; $auth = ''
if ($Mode -eq 'apim-fanout') {
    $calls = Get-CandidateCall -PolicyDir $polDir -ApiPath $apiPath
    $auth = Get-AuthChoose
} else {
    $calls = "`t`t`t`t`t<!-- shadow.mode eventhub: the request is logged to Event Hubs by umbra-capture-log and the UMBRA Shadow Dispatcher calls the candidates -->"
}

Add-UmbraTable "Rendered policies ($Mode)" @('File', 'Placeholders', 'XML', 'Backend policies')
$all = [System.Text.StringBuilder]::new()
foreach ($f in $templates) {
    $name = $f.Name
    if ($name -eq 'umbra-candidate-call.xml') { continue }
    if ($name -eq 'umbra-candidates-api-policy.xml' -and $Mode -ne 'apim-fanout') {
        Add-UmbraResult INFO policy $name 'not used in eventhub mode - skipped'
        continue
    }
    $text = [IO.File]::ReadAllText($f.FullName).TrimEnd("`n")
    $text = $text.Replace('__PRODUCTION_BACKEND_ID__', 'umbra-production').Replace('__CANDIDATE_CALLS__', $calls).Replace('__AUTH_CHOOSE__', $auth)
    $dest = Join-Path $Out $name
    [IO.File]::WriteAllText($dest, $text + "`n")
    [void]$all.Append($text)
    $left = [string]::Join(' ', (Get-SortedUnique ([regex]::Matches((Remove-UmbraXmlComment $text), '__[A-Z][A-Z0-9_]*__'))))
    $stripped = Remove-UmbraXmlExpression $text
    $xml = Test-UmbraXml $stripped
    $xmlText = if ($xml.Ok) { 'ok' } else { "invalid: $($xml.Error)" }
    $be = Get-UmbraBackendPolicyCount $stripped
    $leftText = if ($left) { $left } else { 'none' }
    Add-UmbraTableRow @($name, $leftText, $xmlText, "$be")
    if ($left) { Add-UmbraResult FAIL policy $name "placeholders left: $left" }
    elseif (-not $xml.Ok) { Add-UmbraResult FAIL policy $name "not well-formed XML ($($xml.Error))" }
    elseif ($be -gt 1) { Add-UmbraResult FAIL policy $name "<backend> holds $be policies - APIM allows a single policy there" }
    else { Add-UmbraResult PASS policy $name $dest }
}
$nv = [string]::Join(' ', (Get-SortedUnique ([regex]::Matches($all.ToString(), '\{\{[a-zA-Z0-9-]+\}\}'))))
$nvText = if ($nv) { "$nv " } else { 'none' }
Add-UmbraResult INFO policy 'named values' "referenced (created by Terraform): $nvText"
Add-UmbraResult INFO policy 'paste' 'fragments -> APIM > Policy fragments (umbra-shadow-capture, umbra-capture-log, umbra-capture-error); existing-api-snippet.xml -> your LLM API policy'
exit (Complete-UmbraCommand)
