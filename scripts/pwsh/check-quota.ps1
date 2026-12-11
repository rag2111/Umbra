#Requires -Version 7.0
<#
.SYNOPSIS
    umbra check quota - quota per usage pool and model catalog of a region, with the capacity requested by
    candidates with create: true summed per pool (PowerShell twin of scripts/bash/check-quota.sh).
.EXAMPLE
    ./umbra.ps1 check quota -Region swedencentral -Filter gpt-4.1
#>
[CmdletBinding()]
param(
    [Alias('l', 'Location')][string]$Region = '',
    [string]$Filter = '',
    [switch]$Brief,
    [Alias('c')][string]$Config = '',
    [Alias('o')][ValidateSet('table', 'json', 'records')][string]$Output = 'table',
    [switch]$NoColor,
    [Alias('h')][switch]$Help
)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'lib/Common.psm1') -Force

$usage = @'
Usage: ./umbra.ps1 check quota [-Region <region>] [-Filter <text>] [-Brief] [-Config <file>] [-Output table|json]

Lists the quota of a region (az cognitiveservices usage list: usage name, current value, limit, unit) and its
model catalog (az cognitiveservices model list: name, version, format, SKUs, capacity default/max, retirement),
then sums the capacity requested by candidates with create: true on accounts in that region per usage pool
(e.g. OpenAI.GlobalStandard.gpt-4.1-mini) and compares it with the free quota (limit - current).

Parameters (kebab-case forms such as --region / --location are accepted through ./umbra.ps1)
  -Region, -Location, -l <r>   Azure region (default umbra.location)
  -Filter <text>               Only show quota lines / models containing <text> (case-insensitive)
  -Brief                       Skip the full quota and catalog tables (used by preflight)
  -Config <file>               Configuration file (default config/umbra.config.yaml, env UMBRA_CONFIG)
  -Output <fmt>                table | json
  -NoColor                     Disable colours
  -Help                        This help

Exit codes: 0 OK, 1 not enough quota / model not available, 2 az missing or not signed in
'@
if ($Help) { [Console]::Out.WriteLine($usage); exit 0 }

function Test-FilterMatch { param([string]$Text) return (-not $Filter -or $Text.ToLowerInvariant().Contains($Filter.ToLowerInvariant())) }

$script:Deployed = @{}
function Get-DeployedName {
    param([string]$Account, [string]$Rg)
    $key = "$Account|$Rg"
    if (-not $script:Deployed.ContainsKey($key)) {
        $r = Invoke-UmbraAz @('cognitiveservices', 'account', 'deployment', 'list', '-n', $Account, '-g', $Rg, '--query', '[].name', '-o', 'json')
        $script:Deployed[$key] = if ($r.Ok) { ConvertTo-UmbraList $r.Data } else { [string[]]@() }
    }
    return , $script:Deployed[$key]
}

Initialize-UmbraCommand -Command 'check quota' -Config $Config -Output $Output -NoColor:$NoColor
if (-not (Import-UmbraConfig)) { exit (Complete-UmbraCommand) }
if (-not $Region) { $Region = Get-UmbraConfigValue 'umbra.location' }
if (-not $Region) { Write-UmbraUsageError '-Region is required (or set umbra.location)'; exit 2 }
$Region = $Region.ToLowerInvariant()
Write-UmbraSection "Quota and model catalog in $Region"
if (-not (Assert-UmbraAz)) { exit (Complete-UmbraCommand) }

# usage ------------------------------------------------------------------------------------------------------------
$q = @{}
$ul = Invoke-UmbraAz @('cognitiveservices', 'usage', 'list', '-l', $Region, '--query', '[].[name.value, currentValue, limit, unit]', '-o', 'json')
if (-not $ul.Ok) {
    Add-UmbraResult FAIL quota 'usage' "could not list quota in ${Region}: $(Get-UmbraAzErrorSummary $ul)"
    exit (Complete-UmbraCommand)
}
$usageRows = ConvertTo-UmbraRow $ul.Data
$nUsage = 0
foreach ($row in $usageRows) {
    $nm = Get-UmbraCell $row 0
    if (-not $nm) { continue }
    $used = Format-UmbraNumber (Get-UmbraCell $row 1); if (-not $used) { $used = '0' }
    $limit = Format-UmbraNumber (Get-UmbraCell $row 2); if (-not $limit) { $limit = '0' }
    $q[$nm.ToLowerInvariant()] = [pscustomobject]@{ Name = $nm; Used = $used; Limit = $limit; Unit = (Get-UmbraCell $row 3) }
    $nUsage++
}

# requested capacity per pool --------------------------------------------------------------------------------------
$req = [ordered]@{}
$n = Get-UmbraCandidateCount
for ($i = 0; $i -lt $n; $i++) {
    if (-not (Test-UmbraCandidateFoundry $i)) { continue }
    if ((Get-UmbraConfigBool "candidates.$i.create" 'false') -ne 'true') { continue }
    $id = Get-UmbraCandidateValue $i 'id'; $acct = Get-UmbraCandidateAccount $i; $arg = Get-UmbraCandidateResourceGroup $i
    $loc = Get-UmbraAccountLocation -Name $acct -ResourceGroup $arg
    if (-not $loc) { Add-UmbraResult WARN quota $id "account $acct ($arg) not found - cannot determine its region"; continue }
    if ($loc.ToLowerInvariant() -ne $Region) { continue }
    $dep = Get-UmbraCandidateValue $i 'deployment_name'
    if ((Get-DeployedName $acct $arg) -contains $dep) {
        Add-UmbraResult INFO quota $id "deployment $dep already exists on $acct - its capacity is already counted in current usage"
        continue
    }
    $fmt = Get-UmbraCandidateValue $i 'model_format'
    if (-not $fmt -and (Get-UmbraCandidateValue $i 'type') -eq 'fireworks') { $fmt = 'Fireworks' }
    $cat = Test-UmbraCatalogModel -Area quota -Label $id -Region $Region -Model (Get-UmbraCandidateValue $i 'model_name' (Get-UmbraCandidateValue $i 'model')) `
        -Format $fmt -Version (Get-UmbraCandidateValue $i 'model_version') -Sku (Get-UmbraCandidateValue $i 'sku') -Capacity (Get-UmbraCandidateValue $i 'capacity') -Quiet:$Brief
    if (-not $cat.Pool) {
        if ($Brief) { Add-UmbraResult WARN quota $id "model not resolvable in the $Region catalog - see check foundry" }
        continue
    }
    $pk = $cat.Pool.ToLowerInvariant()
    if (-not $req.Contains($pk)) {
        $pn = if ($q.ContainsKey($pk)) { $q[$pk].Name } else { $cat.Pool }
        $req[$pk] = [pscustomobject]@{ Name = $pn; Amount = 0.0; Ids = [System.Collections.Generic.List[string]]::new() }
    }
    $capValue = if ($cat.Capacity) { $cat.Capacity } else { '0' }
    $req[$pk].Amount += (ConvertTo-UmbraDouble $capValue)
    $req[$pk].Ids.Add($id)
}

foreach ($pk in $req.Keys) {
    $r = $req[$pk]
    $amount = Format-UmbraDouble $r.Amount
    $ids = [string]::Join(', ', $r.Ids)
    if (-not $q.ContainsKey($pk)) {
        Add-UmbraResult WARN quota "pool $($r.Name)" "no quota line for this pool in $Region (requested $amount by $ids) - the SKU may not be offered here"
        continue
    }
    $x = $q[$pk]
    $free = Format-UmbraDouble ((ConvertTo-UmbraDouble $x.Limit) - (ConvertTo-UmbraDouble $x.Used))
    if (Test-UmbraLessOrEqual $amount $free) {
        Add-UmbraResult PASS quota "pool $($r.Name)" "requested $amount <= free $free (used $($x.Used) / limit $($x.Limit)) for $ids"
    } else {
        Add-UmbraResult FAIL quota "pool $($r.Name)" "requested $amount > free $free (used $($x.Used) / limit $($x.Limit)) for $ids - lower capacity or request quota: https://aka.ms/oai/quotaincrease"
    }
}
if ($req.Count -eq 0) { Add-UmbraResult INFO quota 'requested capacity' "no deployments to create (create: true) in $Region" }

# tables -----------------------------------------------------------------------------------------------------------
if ($Brief) {
    if ($req.Count -gt 0) {
        Add-UmbraTable "Requested quota in $Region" @('Usage name', 'Requested', 'Used', 'Limit', 'Free', 'Unit')
        foreach ($pk in $req.Keys) {
            $r = $req[$pk]
            if ($q.ContainsKey($pk)) {
                $x = $q[$pk]
                Add-UmbraTableRow @($r.Name, (Format-UmbraDouble $r.Amount), $x.Used, $x.Limit, (Format-UmbraDouble ((ConvertTo-UmbraDouble $x.Limit) - (ConvertTo-UmbraDouble $x.Used))), $x.Unit)
            } else {
                Add-UmbraTableRow @($r.Name, (Format-UmbraDouble $r.Amount), '-', '-', '-', '-')
            }
        }
    }
    Add-UmbraResult INFO quota 'summary' "$nUsage quota line(s) in $Region"
    exit (Complete-UmbraCommand)
}

$filterNote = if ($Filter) { " (filter: $Filter)" } else { '' }
Add-UmbraTable "Quota in $Region$filterNote" @('Usage name', 'Used', 'Limit', 'Free', 'Unit')
foreach ($row in $usageRows) {
    $nm = Get-UmbraCell $row 0
    if (-not $nm -or -not (Test-FilterMatch $nm)) { continue }
    $u = Format-UmbraNumber (Get-UmbraCell $row 1); if (-not $u) { $u = '0' }
    $lim = Format-UmbraNumber (Get-UmbraCell $row 2); if (-not $lim) { $lim = '0' }
    Add-UmbraTableRow @($nm, $u, $lim, (Format-UmbraDouble ((ConvertTo-UmbraDouble $lim) - (ConvertTo-UmbraDouble $u))), (Get-UmbraCell $row 3))
}

$nModels = 0
Add-UmbraTable "Model catalog in $Region$filterNote" @('Model', 'Version', 'Format', 'Lifecycle', 'SKU capacity (default/max)', 'Retirement')
$cat = Get-UmbraCatalog -Region $Region
if ($cat.Ok) {
    foreach ($row in $cat.Rows) {
        if (-not (Test-FilterMatch "$(Get-UmbraCell $row 1) $(Get-UmbraCell $row 0)")) { continue }
        $sk = if (Get-UmbraCell $row 6) { (Get-UmbraCell $row 6).Split(',') } else { @() }
        $caps = [System.Collections.Generic.List[string]]::new()
        for ($j = 0; $j -lt $sk.Count; $j++) {
            $caps.Add("$($sk[$j]) $(Format-UmbraNumber (Get-UmbraListItem (Get-UmbraCell $row 7) $j))/$(Format-UmbraNumber (Get-UmbraListItem (Get-UmbraCell $row 8) $j))")
        }
        $dep = Get-UmbraCell $row 5
        if ($dep.Length -gt 10) { $dep = $dep.Substring(0, 10) }
        Add-UmbraTableRow @((Get-UmbraCell $row 1), (Get-UmbraCell $row 2), (Get-UmbraCell $row 0), (Get-UmbraCell $row 3), [string]::Join('; ', $caps), $dep)
        $nModels++
    }
} else {
    Add-UmbraResult WARN quota 'catalog' "could not list the model catalog in ${Region}: $($cat.Error)"
}
Add-UmbraResult INFO quota 'summary' "$nUsage quota line(s), $nModels catalog model version(s) shown in $Region"
exit (Complete-UmbraCommand)
