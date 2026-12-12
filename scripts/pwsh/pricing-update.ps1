#Requires -Version 7.0
<#
.SYNOPSIS
    umbra pricing update - official Azure retail prices (Azure Retail Prices API) of the Foundry models used by
    production, the Foundry candidates and the judge, written into the configuration file (comments preserved).
    PowerShell twin of scripts/bash/pricing-update.sh.
.EXAMPLE
    ./umbra.ps1 pricing update -DryRun
#>
[CmdletBinding()]
param(
    [Parameter(Position = 0)][string]$Action = '',
    [switch]$DryRun,
    [Alias('c')][string]$Config = '',
    [Alias('o')][ValidateSet('table', 'json', 'records')][string]$Output = 'table',
    [switch]$NoColor,
    [Alias('h')][switch]$Help
)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'lib/Common.psm1') -Force

$usage = @'
Usage: ./umbra.ps1 pricing update [-DryRun] [-Config <file>] [-Output table|json]

Looks up the official pay-as-you-go token prices of the Foundry models used by
  production (type foundry), candidates of type foundry / fireworks-foundry / baseten-foundry, and the judge
  (type foundry)
in the Azure Retail Prices API (GET https://prices.azure.com/api/retail/prices, serviceName 'Foundry Models', the
region of the Foundry account - existing, or the location deploy creates it in -, currency
production.pricing.currency, default USD) and writes input_per_1m, output_per_1m and cached_input_per_1m into the
pricing block of each of them in the configuration file. Comments, layout and the other pricing keys are kept;
a judge without a pricing block gets one (informational: the judge cost is not part of candidate savings).
Meters are matched on the catalog model name (and the version, e.g. 2024-11-20 -> 1120, from model_version, the
existing deployment or the catalog default), the deployment type of the sku (GlobalStandard -> global,
DataZoneStandard -> data zone, Standard -> regional) and the token kind; batch, fine-tuning, audio, realtime and
hosting meters are ignored. A missing cached-input price leaves cached_input_per_1m unchanged.
Skipped (INFO): custom-foundry and external candidates, provisioned / batch SKUs, pricing with per_hour.
Not found in the price list (WARN): the entry is left unchanged.

Parameters (kebab-case forms such as --dry-run / --config are accepted through ./umbra.ps1)
  -DryRun          Show official vs configured prices without writing the file
  -Config <file>   Configuration file (default config/umbra.config.yaml, env UMBRA_CONFIG)
  -Output <fmt>    table | json
  -NoColor         Disable colours
  -Help            This help

Exit codes: 0 OK (warnings allowed), 1 price list unreachable / file not updated, 2 az missing / invalid usage
'@
if ($Help) { [Console]::Out.WriteLine($usage); exit 0 }
if ($Action -and $Action -ne 'update') { Write-UmbraUsageError "unknown argument: $Action"; exit 2 }

$script:PricesUrl = 'https://prices.azure.com/api/retail/prices'
$script:Prices = @{}
$script:Inv = [System.Globalization.CultureInfo]::InvariantCulture
$script:TokenKeys = @('input_per_1m', 'output_per_1m', 'cached_input_per_1m')

function ConvertTo-Number {
    <# awk numeric value of a string (non-numeric -> 0) #>
    param([AllowEmptyString()][string]$Text)
    $v = 0.0
    if ([double]::TryParse($Text.Trim(), [System.Globalization.NumberStyles]::Float, $script:Inv, [ref]$v)) { return $v }
    return 0.0
}

function Test-NumLe { param([string]$A, [string]$B) return ((ConvertTo-Number $A) -le (ConvertTo-Number $B)) }

function ConvertTo-PriceRow {
    <# price_classify: token price of a serverless deployment -> { Desc; Kind; Type; Price; Eff }, $null otherwise #>
    param([string[]]$Row)
    $meter = Get-UmbraCell $Row 0; $unit = Get-UmbraCell $Row 1; $price = Get-UmbraCell $Row 2; $eff = Get-UmbraCell $Row 3
    switch ($unit.ToLowerInvariant()) {
        '1k' { $mult = 1000 }
        '1m' { $mult = 1 }
        default { return $null }
    }
    $lm = $meter.ToLowerInvariant()
    if (-not $lm.Contains('tokens')) { return $null }
    $kind = ''; $type = ''; $desc = ''; $data = $false; $zone = $false
    foreach ($t in ($lm.Replace('-', ' ').Replace('_', ' ') -split '[ \t\n]+')) {
        switch -CaseSensitive ($t) {
            { $_ -in @('batch', 'ft', 'training', 'trng', 'hosting', 'hstng', 'aud', 'audio', 'rt', 'realtime', 'transcribe', 'tts',
                    'image', 'img', 'mm', 'grdr', 'mdl', 'dev', 'provisioned', 'pages', 'tkn', 'ptu', 'pp') } { return $null }
            { $_ -in @('cached', 'cchd', 'cache', 'cd', 'ch', 'cachd') } { $kind = 'cached'; break }
            { $_ -in @('inp', 'input', 'in', 'inpt') } { if ($kind -ne 'cached') { $kind = 'input' }; break }
            { $_ -in @('outp', 'output', 'opt', 'out', 'outpt') } { $kind = 'output'; break }
            { $_ -in @('glbl', 'global', 'gl') } { $type = 'global'; break }
            { $_ -in @('dz', 'dzone', 'dzn') } { $type = 'datazone'; break }
            { $_ -in @('regnl', 'regional', 'rgnl') } { $type = 'regional'; break }
            'data' { $data = $true; break }
            'zone' { $zone = $true; break }
            { $_ -in @('tokens', '1m', '1k', '') } { break }
            default { $desc += $t }
        }
    }
    if ($data -and $zone) { $type = 'datazone' }
    if (-not $kind -or -not $desc) { return $null }
    # num_calc: awk prints integral values as integers, others with %.6g
    $v = (ConvertTo-Number $price) * $mult
    if ($v -ne [math]::Floor($v)) { $v = [double]::Parse($v.ToString('G6', $script:Inv), $script:Inv) }
    return [pscustomobject]@{ Desc = $desc; Kind = $kind; Type = $type; Price = $v; Eff = $eff }
}

function Get-PriceRow {
    <# prices_load: classified meters of a region / currency (cached); { Rows; Error } #>
    param([string]$Region, [string]$Currency)
    $key = "$Region|$Currency"
    if (-not $script:Prices.ContainsKey($key)) {
        $rows = [System.Collections.Generic.List[object]]::new(); $err = ''; $skip = 0
        while ($true) {
            $r = Invoke-UmbraAz @('rest', '--skip-authorization-header', '--method', 'get', '--url', $script:PricesUrl, '--uri-parameters',
                "`$filter=serviceName eq 'Foundry Models' and armRegionName eq '$Region' and type eq 'Consumption'",
                "currencyCode=$Currency", "`$skip=$skip",
                '--query', 'Items[].[meterName, unitOfMeasure, to_string(retailPrice), effectiveStartDate]', '-o', 'json')
            if (-not $r.Ok) { $err = Get-UmbraAzErrorSummary $r; break }
            $n = 0
            foreach ($row in (ConvertTo-UmbraRow $r.Data)) {
                $n++
                $pr = ConvertTo-PriceRow $row
                if ($null -ne $pr) { $rows.Add($pr) }
            }
            if ($n -lt 1000) { break }
            $skip += $n
        }
        $script:Prices[$key] = [pscustomobject]@{ Rows = $rows; Error = $err }
    }
    return $script:Prices[$key]
}

function ConvertTo-ModelKey { param([string]$Model) return $Model.ToLowerInvariant().Replace('-', '').Replace('_', '').Replace(' ', '') }

function Format-Price {
    <# price_fmt: 2.5 -> 2.50, 0.075 -> 0.075, 10 -> 10.00 #>
    param([double]$Value)
    $s = $Value.ToString('F6', $script:Inv).TrimEnd('0')
    $p = $s.Split('.')
    $frac = if ($p.Count -gt 1) { $p[1] } else { '' }
    while ($frac.Length -lt 2) { $frac += '0' }
    return "$($p[0]).$frac"
}

function Find-Price {
    <# price_match: { In; Out; Cached; Desc; Note } ($null values = not published) or $null when not found #>
    param([System.Collections.Generic.List[object]]$Rows, [string]$Model, [AllowEmptyString()][string]$Version, [string]$Want)
    $base = ConvertTo-ModelKey $Model
    $tag = ''
    if ($Version -cmatch '^[0-9]{4}-([0-9]{2})-([0-9]{2})$') { $tag = $Matches[1] + $Matches[2] }
    $names = [System.Collections.Generic.List[string]]::new(); $names.Add($base)
    $v = $base
    if ($v.StartsWith('b10', [StringComparison]::Ordinal)) { $v = $v.Substring(3) }
    if ($v.StartsWith('mistral', [StringComparison]::Ordinal)) { $v = $v.Substring(7) }
    if ($v.EndsWith('instruct', [StringComparison]::Ordinal)) { $v = $v.Substring(0, $v.Length - 8) }
    if ($v -cne $base) { $names.Add($v) }
    $tries = [System.Collections.Generic.List[string]]::new()
    foreach ($nm in $names) { if ($tag) { $tries.Add("$nm$tag") }; $tries.Add($nm) }
    if (-not $tag) {
        # unknown version: newest dated variant (name + MMDD)
        $latest = ''; $latestEff = ''
        foreach ($row in $Rows) {
            foreach ($nm in $names) {
                if ($row.Desc -cmatch ('^' + $nm.Replace('.', '\.') + '[0-9]{4}$') -and [string]::CompareOrdinal($row.Eff, $latestEff) -gt 0) {
                    $latest = $row.Desc; $latestEff = $row.Eff
                }
            }
        }
        if ($latest) { $tries.Add($latest) }
    }
    foreach ($d in $tries) {
        $bestP = @{}; $bestE = @{}
        foreach ($row in $Rows) {
            if ($row.Desc -cne $d) { continue }
            # deployment type: exact, or a meter without one (single-tier price lists) for global deployments
            $type = $row.Type
            if ($type -ceq $Want) { }
            elseif (-not $type -and $Want -ceq 'global') { $type = "$Want-default" }
            else { continue }
            $k = "$($row.Kind)|$type"
            if (-not $bestE.ContainsKey($k) -or [string]::CompareOrdinal($row.Eff, $bestE[$k]) -gt 0) { $bestE[$k] = $row.Eff; $bestP[$k] = $row.Price }
        }
        $found = @{}
        foreach ($kind in @('input', 'output', 'cached')) {
            foreach ($tk in @("$kind|$Want", "$kind|$Want-default")) {
                if ($bestP.ContainsKey($tk)) { $found[$kind] = $bestP[$tk]; break }
            }
        }
        if ($found.ContainsKey('input') -and $found.ContainsKey('output')) {
            $note = ''
            if (-not $tag -and $d -ceq $tries[$tries.Count - 1] -and $d -cmatch '[0-9]{4}$' -and -not $names.Contains($d)) {
                $note = "version unknown - newest priced version ($d) used"
            }
            $cached = if ($found.ContainsKey('cached')) { $found['cached'] } else { $null }
            return [pscustomobject]@{ In = $found['input']; Out = $found['output']; Cached = $cached; Desc = $d; Note = $note }
        }
    }
    return $null
}

function Get-SkuType {
    <# sku -> global | datazone | regional | '' (no token price: provisioned, batch) #>
    param([AllowEmptyString()][string]$Sku)
    switch -CaseSensitive ($Sku) {
        'GlobalStandard' { return 'global' }
        'DataZoneStandard' { return 'datazone' }
        'Standard' { return 'regional' }
        default { return '' }
    }
}

# ------------------------------------------------------------------------------------------------------------------
# YAML text edit of one pricing block ($script:L = file lines)
# ------------------------------------------------------------------------------------------------------------------
function Get-Indent { param([string]$Line) return ([regex]::Match($Line, '^\s*')).Length }
function Test-Content { param([string]$Line) return ($Line.Trim().Length -gt 0 -and $Line -notmatch '^\s*#') }

function Get-BlockRange {
    <# block_range: { BS; BE; BIND } of production | judge | candidates.<id>, $null when not found #>
    param([string]$Section)
    $L = $script:L; $n = $L.Count
    if ($Section.StartsWith('candidates.')) {
        $id = $Section.Substring(11)
        $cs = -1
        for ($i = 0; $i -lt $n; $i++) { if ($L[$i] -cmatch '^candidates:\s*(#.*)?$') { $cs = $i; break } }
        if ($cs -lt 0) { return $null }
        $ce = $n; $itemInd = ''
        for ($i = $cs + 1; $i -lt $n; $i++) { if ($L[$i] -cmatch '^[^\s#]') { $ce = $i; break } }
        $starts = [System.Collections.Generic.List[int]]::new()
        for ($i = $cs + 1; $i -lt $ce; $i++) {
            $m = [regex]::Match($L[$i], '^(\s*)-\s+(.*)$')
            if ($m.Success) {
                if (-not $itemInd) { $itemInd = $m.Groups[1].Value }
                if ($m.Groups[1].Value -ceq $itemInd) { $starts.Add($i) }
            }
        }
        for ($j = 0; $j -lt $starts.Count; $j++) {
            $s = $starts[$j]; $e = if ($j + 1 -lt $starts.Count) { $starts[$j + 1] } else { $ce }
            for ($i = $s; $i -lt $e; $i++) {
                $m = [regex]::Match($L[$i], '^\s*(-\s+)?id:\s*["'']?([a-z0-9-]+)["'']?\s*(#.*)?$')
                if ($m.Success -and $m.Groups[2].Value -ceq $id) {
                    return [pscustomobject]@{ BS = $s; BE = $e; BIND = $itemInd.Length + 2 }
                }
            }
        }
        return $null
    }
    $bs = -1; $be = $n; $bind = 2
    for ($i = 0; $i -lt $n; $i++) { if ($L[$i] -cmatch ('^' + $Section + ':\s*(#.*)?$')) { $bs = $i; break } }
    if ($bs -lt 0) { return $null }
    for ($i = $bs + 1; $i -lt $n; $i++) { if ($L[$i] -cmatch '^[^\s#]') { $be = $i; break } }
    for ($i = $bs + 1; $i -lt $be; $i++) { if (Test-Content $L[$i]) { $bind = Get-Indent $L[$i]; break } }
    return [pscustomobject]@{ BS = $bs; BE = $be; BIND = $bind }
}

function Set-PricingBlock {
    <# pricing_set: edits $script:L; $false when the section cannot be located #>
    param([string]$Section, [string]$In, [string]$Out, [AllowEmptyString()][string]$Cached)
    $b = Get-BlockRange $Section
    if ($null -eq $b) { return $false }
    $L = $script:L
    $pad = ' ' * $b.BIND
    $pl = -1; $last = -1
    for ($i = $b.BS; $i -lt $b.BE; $i++) {
        if (Test-Content $L[$i]) { $last = $i }
        if ($L[$i] -cmatch ('^' + $pad + '(-\s+)?pricing:(.*)$')) { $pl = $i }
    }
    $keys = $script:TokenKeys; $vals = @($In, $Out, $Cached)
    if ($pl -lt 0) {
        # no pricing block: add one after the last line of the section
        $flow = "input_per_1m: $In, output_per_1m: $Out"
        if ($Cached) { $flow += ", cached_input_per_1m: $Cached" }
        $L.Insert($last + 1, "${pad}pricing: { $flow }")
        return $true
    }
    $at0 = $L[$pl].IndexOf('pricing:')
    $rest = $L[$pl].Substring($at0 + 8)
    $m = [regex]::Match($rest, '^\s*\{([^}]*)\}(\s*#.*)?\s*$')
    if ($m.Success) {
        # flow map
        $comment = $m.Groups[2].Value
        $pk = [System.Collections.Generic.List[string]]::new(); $pv = [System.Collections.Generic.List[string]]::new()
        foreach ($part in $m.Groups[1].Value.Split(',')) {
            $p = $part.Trim()
            if (-not $p) { continue }
            $ci = $p.IndexOf(':')
            if ($ci -ge 0) { $pk.Add($p.Substring(0, $ci).Trim()); $pv.Add($p.Substring($ci + 1).Trim()) }
            else { $pk.Add($p); $pv.Add($p) }
        }
        for ($j = 0; $j -lt 3; $j++) {
            if (-not $vals[$j]) { continue }
            $found = $false
            for ($i = 0; $i -lt $pk.Count; $i++) { if ($pk[$i] -ceq $keys[$j]) { $pv[$i] = $vals[$j]; $found = $true } }
            if (-not $found) {
                # keep the token keys together, before currency / others
                $ins = -1
                for ($i = 0; $i -lt $pk.Count; $i++) { if ($keys -cnotcontains $pk[$i]) { $ins = $i; break } }
                if ($ins -lt 0) { $pk.Add($keys[$j]); $pv.Add($vals[$j]) }
                else { $pk.Insert($ins, $keys[$j]); $pv.Insert($ins, $vals[$j]) }
            }
        }
        $out = [string]::Join(', ', [string[]]@(for ($i = 0; $i -lt $pk.Count; $i++) { "$($pk[$i]): $($pv[$i])" }))
        $L[$pl] = $L[$pl].Substring(0, $at0) + "pricing: { $out }$comment"
        return $true
    }
    # block map: children with a deeper indent
    $cind = $b.BIND + 2; $cend = $pl
    for ($i = $pl + 1; $i -lt $b.BE; $i++) {
        if (-not (Test-Content $L[$i])) { continue }
        if ((Get-Indent $L[$i]) -le $b.BIND) { break }
        if ($cend -eq $pl) { $cind = Get-Indent $L[$i] }
        $cend = $i
    }
    $cpad = ' ' * $cind
    for ($j = 0; $j -lt 3; $j++) {
        if (-not $vals[$j]) { continue }
        $cl = -1; $cm = $null
        for ($i = $pl + 1; $i -le $cend; $i++) {
            $cm = [regex]::Match($L[$i], '^' + $cpad + $keys[$j] + ':(\s*)([^#\s]*)(.*)$')
            if ($cm.Success) { $cl = $i; break }
        }
        if ($cl -ge 0) {
            $L[$cl] = "$cpad$($keys[$j]):$($cm.Groups[1].Value)$($vals[$j])$($cm.Groups[3].Value)"
        } else {
            $at = $cend
            for ($i = $pl + 1; $i -le $cend; $i++) {
                if ($L[$i] -cmatch ('^' + $cpad + '(input_per_1m|output_per_1m|cached_input_per_1m):')) { $at = $i }
            }
            $L.Insert($at + 1, "$cpad$($keys[$j]): $($vals[$j])")
            $cend++
        }
    }
    return $true
}

function Get-PricingPath {
    param([string]$Section)
    if ($Section.StartsWith('candidates.')) { return "candidates.$(Find-UmbraCandidate $Section.Substring(11))" }
    return $Section
}

Initialize-UmbraCommand -Command 'pricing update' -Config $Config -Output $Output -NoColor:$NoColor
if (-not (Import-UmbraConfig)) { exit (Complete-UmbraCommand) }
$cfgPath = Get-UmbraConfigPath
Write-UmbraSection "Official Foundry prices ($cfgPath)"
if (-not (Assert-UmbraAzCli)) { exit (Complete-UmbraCommand) }

$currency = Get-UmbraConfigValue 'production.pricing.currency' 'USD'
$targets = [System.Collections.Generic.List[object]]::new()
$addTarget = {
    param($Sec, $Label, $Model, $Ver, $Sku, $Acct, $Rg, $Loc, $Dep, $Fmt)
    $targets.Add([pscustomobject]@{ Sec = $Sec; Label = $Label; Model = $Model; Ver = $Ver; Sku = $Sku; Acct = $Acct; Rg = $Rg; Loc = $Loc; Dep = $Dep; Fmt = $Fmt })
}
if ((Get-UmbraConfigValue 'production.type' 'foundry') -ceq 'foundry') {
    & $addTarget 'production' 'production' (Get-UmbraConfigValue 'production.model_name') (Get-UmbraConfigValue 'production.model_version') `
    (Get-UmbraConfigValue 'production.sku' 'GlobalStandard') (Get-UmbraConfigValue 'production.foundry_account_name') `
    (Get-UmbraConfigValue 'production.foundry_resource_group') (Get-UmbraProductionLocation) (Get-UmbraConfigValue 'production.deployment_name') `
    (Get-UmbraConfigValue 'production.model_format' 'OpenAI')
} else {
    Add-UmbraResult INFO pricing 'production' 'type external - not a Foundry model, pricing left unchanged'
}
$n = Get-UmbraCandidateCount
for ($i = 0; $i -lt $n; $i++) {
    $id = Get-UmbraCandidateValue $i 'id'; $t = Get-UmbraCandidateValue $i 'type'
    if (Test-UmbraCandidateProvisioned $i) {
        & $addTarget "candidates.$id" "candidate $id" (Get-UmbraCandidateValue $i 'model_name') (Get-UmbraCandidateValue $i 'model_version') `
        (Get-UmbraCandidateValue $i 'sku' 'GlobalStandard') (Get-UmbraCandidateAccount $i) (Get-UmbraCandidateResourceGroup $i) `
        (Get-UmbraCandidateLocation $i) (Get-UmbraCandidateValue $i 'deployment_name') (Get-UmbraCandidateFormat $i)
    } else {
        Add-UmbraResult INFO pricing "candidate $id" "type $t - no official Foundry price list, pricing left unchanged"
    }
}
if ((Get-UmbraConfigValue 'judge.type') -ceq 'foundry') {
    $jdep = Get-UmbraConfigValue 'judge.deployment_name'
    & $addTarget 'judge' 'judge' (Get-UmbraConfigValue 'judge.model_name' (Get-UmbraConfigValue 'judge.model' $jdep)) (Get-UmbraConfigValue 'judge.model_version') `
    (Get-UmbraConfigValue 'judge.sku' 'GlobalStandard') (Get-UmbraJudgeAccount) (Get-UmbraJudgeResourceGroup) `
    (Get-UmbraConfigValue 'judge.location' (Get-UmbraProductionLocation)) $jdep (Get-UmbraConfigValue 'judge.model_format' 'OpenAI')
} else {
    Add-UmbraResult INFO pricing 'judge' "type $(Get-UmbraConfigValue 'judge.type' 'mock') - not a Foundry model, no pricing"
}

Add-UmbraTable "Official prices per 1M tokens ($currency)" @('Model', 'Used by', 'Region', 'Type', 'Input', 'Cached input', 'Output', 'Result')
$edits = [System.Collections.Generic.List[object]]::new()
foreach ($tg in $targets) {
    $label = $tg.Label; $model = $tg.Model; $ver = $tg.Ver
    $path = Get-PricingPath $tg.Sec
    if (Get-UmbraConfigValue "$path.pricing.per_hour") {
        Add-UmbraResult INFO pricing $label 'pricing uses per_hour (fixed cost) - left unchanged'; continue
    }
    $want = Get-SkuType $tg.Sku
    if (-not $want) {
        Add-UmbraResult INFO pricing $label "sku $($tg.Sku) has no pay-as-you-go token price - left unchanged"; continue
    }
    if (-not $model) { Add-UmbraResult WARN pricing $label 'no model_name - left unchanged'; continue }
    $region = ''
    if ($tg.Acct -and $tg.Rg) { $region = Get-UmbraAccountLocation -Name $tg.Acct -ResourceGroup $tg.Rg }
    if (-not $region) { $region = $tg.Loc }
    $region = $region.ToLowerInvariant()
    # version: configured, else the deployed one, else the catalog default
    if (-not $ver -and $tg.Acct -and $tg.Dep) {
        $r = Invoke-UmbraAz @('cognitiveservices', 'account', 'deployment', 'show', '-n', $tg.Acct, '-g', $tg.Rg, '--deployment-name', $tg.Dep,
            '--query', 'properties.model.version', '-o', 'json')
        if ($r.Ok) { $ver = ConvertTo-UmbraText $r.Data }
    }
    if (-not $ver) {
        $cat = Get-UmbraCatalog -Region $region
        if ($cat.Ok) {
            $best = ''
            foreach ($row in $cat.Rows) {
                if ((Get-UmbraCell $row 1).ToLowerInvariant() -ne $model.ToLowerInvariant()) { continue }
                if ($tg.Fmt -and (Get-UmbraCell $row 0).ToLowerInvariant() -ne $tg.Fmt.ToLowerInvariant()) { continue }
                if ((Get-UmbraCell $row 4).ToLowerInvariant() -eq 'true') { $best = Get-UmbraCell $row 2; break }
                if (-not $best -or [string]::CompareOrdinal((Get-UmbraCell $row 2), $best) -gt 0) { $best = Get-UmbraCell $row 2 }
            }
            $ver = $best
        }
    }
    $priceList = Get-PriceRow -Region $region -Currency $currency
    if ($priceList.Error) {
        Add-UmbraResult FAIL pricing $label "could not read the Azure price list for ${region}: $($priceList.Error)"
        continue
    }
    $mv = if ($ver) { "$model $ver" } else { $model }
    $pm = Find-Price -Rows $priceList.Rows -Model $model -Version $ver -Want $want
    if ($null -eq $pm) {
        Add-UmbraResult WARN pricing $label "no official $want price for $mv in $region - left unchanged"
        Add-UmbraTableRow @($mv, $label, $region, $want, '-', '-', '-', 'not found')
        continue
    }
    if ($pm.Note) { Add-UmbraResult WARN pricing $label "$($pm.Note) - set model_version to pin it" }
    $pin = Format-Price $pm.In; $pout = Format-Price $pm.Out
    $pc = if ($null -ne $pm.Cached) { Format-Price $pm.Cached } else { '' }
    $curIn = Get-UmbraConfigValue "$path.pricing.input_per_1m"; $curOut = Get-UmbraConfigValue "$path.pricing.output_per_1m"
    $curC = Get-UmbraConfigValue "$path.pricing.cached_input_per_1m"
    $changed = $false
    if (-not $curIn -or -not (Test-NumLe $curIn $pin) -or -not (Test-NumLe $pin $curIn)) { $changed = $true }
    if (-not $curOut -or -not (Test-NumLe $curOut $pout) -or -not (Test-NumLe $pout $curOut)) { $changed = $true }
    if ($pc -and (-not $curC -or -not (Test-NumLe $curC $pc) -or -not (Test-NumLe $pc $curC))) { $changed = $true }
    $inText = if ($curIn) { $curIn } else { 'unset' }; $outText = if ($curOut) { $curOut } else { 'unset' }
    $detail = "in $inText -> $pin, out $outText -> $pout"
    if ($pc) { $cText = if ($curC) { $curC } else { 'unset' }; $detail += ", cached $cText -> $pc" } else { $detail += ', no cached-input price published' }
    $pcCell = if ($pc) { $pc } else { '-' }
    if ($changed) {
        $edits.Add([pscustomobject]@{ Sec = $tg.Sec; In = $pin; Out = $pout; Cached = $pc })
        if ($DryRun) { Add-UmbraResult INFO pricing $label "$mv ($region, $want): $detail (dry run)" }
        else { Add-UmbraResult PASS pricing $label "$mv ($region, $want): $detail" }
        $res = if ($DryRun) { 'would update' } else { 'updated' }
        Add-UmbraTableRow @($mv, $label, $region, $want, $pin, $pcCell, $pout, $res)
    } else {
        $cNote = if ($pc) { ", cached $pc" } else { '' }
        Add-UmbraResult PASS pricing $label "$mv ($region, $want): already the official price (in $pin, out $pout$cNote)"
        Add-UmbraTableRow @($mv, $label, $region, $want, $pin, $pcCell, $pout, 'unchanged')
    }
}

if ($edits.Count -eq 0) {
    Add-UmbraResult INFO pricing 'config' "nothing to update in $cfgPath"
    exit (Complete-UmbraCommand)
}
if ($DryRun) {
    Add-UmbraResult INFO pricing 'config' "dry run - $cfgPath not modified ($($edits.Count) pricing block(s) would change)"
    exit (Complete-UmbraCommand)
}
$script:L = [System.Collections.Generic.List[string]]::new()
foreach ($x in [IO.File]::ReadAllLines($cfgPath)) { $script:L.Add($x.TrimEnd("`r")) }
foreach ($e in $edits) {
    if (-not (Set-PricingBlock -Section $e.Sec -In $e.In -Out $e.Out -Cached $e.Cached)) {
        Add-UmbraResult FAIL pricing 'config' "could not locate the $($e.Sec) block in $cfgPath - edit it by hand"
        exit (Complete-UmbraCommand)
    }
}
$tmp = "$cfgPath.umbra-edit.$PID"
[IO.File]::WriteAllText($tmp, [string]::Join("`n", $script:L) + "`n")
Move-Item -LiteralPath $tmp -Destination $cfgPath -Force
# read back: every edited value must be in the file
$bad = -not (Read-UmbraYaml -Path $cfgPath)
if (-not $bad) {
    foreach ($e in $edits) {
        $path = Get-PricingPath $e.Sec
        if ((Get-UmbraConfigValue "$path.pricing.input_per_1m") -cne $e.In -or (Get-UmbraConfigValue "$path.pricing.output_per_1m") -cne $e.Out) { $bad = $true }
        if ($e.Cached -and (Get-UmbraConfigValue "$path.pricing.cached_input_per_1m") -cne $e.Cached) { $bad = $true }
    }
}
if ($bad) {
    Add-UmbraResult FAIL pricing 'config' "$cfgPath was written but the new prices could not be read back - check the file"
} else {
    Add-UmbraResult PASS pricing 'config' "$($edits.Count) pricing block(s) updated in $cfgPath"
}
exit (Complete-UmbraCommand)
