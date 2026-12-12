#Requires -Version 7.0
<#
.SYNOPSIS
    umbra preflight - runs every readiness check, prints a READY / NOT READY verdict and saves
    reports/preflight-<yyyy-MM-dd-HHmmss>.json (PowerShell twin of scripts/bash/preflight.sh).
.DESCRIPTION
    Each check runs in a child pwsh process with -Output records (one line per result / table row) so the
    checks stay isolated exactly like the Bash version.
.EXAMPLE
    ./umbra.ps1 preflight
#>
[CmdletBinding()]
param(
    [string]$Vault = '',
    [switch]$NoReport,
    [Alias('c')][string]$Config = '',
    [Alias('o')][ValidateSet('table', 'json', 'records')][string]$Output = 'table',
    [switch]$NoColor,
    [Alias('h')][switch]$Help
)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'lib/Common.psm1') -Force

$usage = @'
Usage: ./umbra.ps1 preflight [-Vault <name>] [-NoReport] [-Config <file>] [-Output table|json]

Runs, in order:
  1. config validate
  2. check permissions
  3. check apim
  4. check foundry for the production account, every Foundry candidate account and the judge account
     (accounts deploy will create - create: true - are reported as INFO with a catalog check of their deployments)
  5. check quota -Brief for umbra.location and the region of every Foundry account (existing or to create): free
     quota for the production, candidate and judge deployments deploy would create
  6. check provider for every provider family in the configuration (fireworks / baseten: *-foundry candidates,
     production / judge with model_format Fireworks / Baseten, and external endpoints on their APIs - this checks the
     subscription feature Fireworks.EnableDeploy / Baseten.EnableDeploy; external: other external candidates)
then prints a per-area summary and the verdict READY (no FAIL) or NOT READY, and writes
reports/preflight-<yyyy-MM-dd-HHmmss>.json: { timestamp, config, subscription, verdict, checks: [{status, area,
check, detail}], tables: [{title, header, rows}] }.

Parameters (kebab-case forms such as --vault / --no-report are accepted through ./umbra.ps1)
  -Vault <name>    Key Vault holding provider API keys (forwarded to check provider)
  -NoReport        Do not write the JSON report
  -Config <file>   Configuration file (default config/umbra.config.yaml, env UMBRA_CONFIG)
  -Output <fmt>    table | json
  -NoColor         Disable colours
  -Help            This help

Exit codes: 0 READY, 1 NOT READY (at least one FAIL), 2 prerequisites missing (az not installed / not signed in)
'@
if ($Help) { [Console]::Out.WriteLine($usage); exit 0 }

$script:ChildPrereq = $false
$script:Pwsh = (Get-Process -Id $PID).Path
$us = [string][char]0x1f

function Invoke-Child {
    param([string]$Title, [string]$Script, [string[]]$Arguments = @())
    Write-UmbraSection $Title
    $path = Join-Path $PSScriptRoot $Script
    $before = (Get-UmbraResult).Count
    $ErrorActionPreference = 'Continue'
    $lines = & $script:Pwsh -NoProfile -NonInteractive -File $path -Config (Get-UmbraConfigPath) -Output records @Arguments
    $rc = $LASTEXITCODE
    foreach ($line in @($lines)) {
        $l = [string]$line
        if (-not $l) { continue }
        $parts = $l.Split("`t")
        switch ($parts[0]) {
            'R' { if ($parts.Count -ge 5) { Add-UmbraResult $parts[1] $parts[2] $parts[3] ([string]::Join(' ', $parts[4..($parts.Count - 1)])) } }
            'T' { Add-UmbraTable $parts[1] ([string[]]$parts[2].Split($us)) }
            'W' { Add-UmbraTableRow ([object[]]$parts[1].Split($us)) }
        }
    }
    if ($rc -eq 2) { $script:ChildPrereq = $true }
    if ($rc -ne 0 -and (Get-UmbraResult).Count -eq $before) {
        Add-UmbraResult FAIL preflight $Script "exited with code $rc without reporting a result"
    }
}

function Complete-Preflight {
    if ($script:ChildPrereq) { Set-UmbraPrerequisiteFailed }
    $code = Get-UmbraExitCode
    $verdict = if ($code -eq 0) { 'READY' } else { 'NOT READY' }
    Set-UmbraExtra 'verdict' $verdict
    Write-UmbraSection 'Summary'
    $results = Get-UmbraResult
    $areas = [System.Collections.Generic.List[string]]::new()
    foreach ($r in $results) { if (-not $areas.Contains($r.Area)) { $areas.Add($r.Area) } }
    Add-UmbraTable 'Preflight summary' @('Area', 'PASS', 'WARN', 'FAIL', 'INFO')
    foreach ($a in $areas) {
        $p = 0; $w = 0; $f = 0; $n = 0
        foreach ($r in $results) {
            if ($r.Area -ne $a) { continue }
            switch ($r.Status) { 'PASS' { $p++ } 'WARN' { $w++ } 'FAIL' { $f++ } default { $n++ } }
        }
        Add-UmbraTableRow @($a, "$p", "$w", "$f", "$n")
    }
    $report = ''
    if (-not $NoReport) {
        $dir = Get-UmbraReportsDir
        $null = New-Item -ItemType Directory -Path $dir -Force
        $report = Join-Path $dir ("preflight-{0}.json" -f (Get-Date -Format 'yyyy-MM-dd-HHmmss'))
        [IO.File]::WriteAllText($report, (Get-UmbraJsonDocument -ExitCode $code))
    }
    switch (Get-UmbraOutputMode) {
        'json' { [Console]::Out.Write((Get-UmbraJsonDocument -ExitCode $code)) }
        'records' { Write-UmbraPendingTable; [Console]::Out.WriteLine("E`t$code") }
        default {
            Write-UmbraPendingTable
            $e = [char]27
            $color = ''; $bold = ''; $reset = ''
            if (-not $NoColor -and -not $env:NO_COLOR -and -not [Console]::IsOutputRedirected -and $env:TERM -ne 'dumb') {
                $bold = "$e[1m"; $reset = "$e[0m"; $color = if ($verdict -eq 'READY') { "$e[32m" } else { "$e[31m" }
            }
            [Console]::Out.WriteLine('')
            [Console]::Out.WriteLine(('{0}Summary:{1} {2} PASS, {3} WARN, {4} FAIL, {5} INFO' -f $bold, $reset,
                    (Get-UmbraStatusCount 'PASS'), (Get-UmbraStatusCount 'WARN'), (Get-UmbraStatusCount 'FAIL'), (Get-UmbraStatusCount 'INFO')))
            [Console]::Out.WriteLine("$bold${color}Verdict: $verdict$reset")
            if ($report) { [Console]::Out.WriteLine("Report:  $report") }
        }
    }
    Clear-UmbraTempFile
    return $code
}

Initialize-UmbraCommand -Command 'preflight' -Config $Config -Output $Output -NoColor:$NoColor
if (-not (Import-UmbraConfig)) { exit (Complete-UmbraCommand) }

Invoke-Child 'Configuration' 'config-validate.ps1'

Write-UmbraSection 'Azure CLI'
if (-not (Test-UmbraAzCli)) {
    Add-UmbraResult FAIL prereq 'azure-cli' 'Azure CLI (az) not found on PATH - install it: https://aka.ms/installazurecli'
    Set-UmbraPrerequisiteFailed
    Set-UmbraExtra 'subscription' ''
    exit (Complete-Preflight)
}
if (-not (Test-UmbraAzLogin)) {
    Add-UmbraResult FAIL prereq 'az-login' "not signed in to the Azure CLI - run: az login ($(Get-UmbraAzErrorSummary (Get-UmbraLastAzResult)))"
    Set-UmbraPrerequisiteFailed
    Set-UmbraExtra 'subscription' ''
    exit (Complete-Preflight)
}
$az = Get-UmbraAzAccount
Set-UmbraExtra 'subscription' "$($az.SubscriptionName) ($($az.SubscriptionId))"
Add-UmbraResult PASS prereq 'az-login' "$($az.User) on $($az.SubscriptionName) ($($az.SubscriptionId))"

Invoke-Child 'Permissions' 'check-permissions.ps1'
Invoke-Child 'API Management' 'check-apim.ps1'

# Foundry accounts: production, candidates, judge -------------------------------------------------------------------
$accts = [System.Collections.Generic.List[string]]::new()
$addAcct = { param($a, $g) if ($a -and $g -and -not $accts.Contains("$a|$g")) { $accts.Add("$a|$g") } }
if ((Get-UmbraConfigValue 'production.type' 'foundry') -eq 'foundry') {
    & $addAcct (Get-UmbraConfigValue 'production.foundry_account_name') (Get-UmbraConfigValue 'production.foundry_resource_group')
}
$n = Get-UmbraCandidateCount
for ($i = 0; $i -lt $n; $i++) {
    if (Test-UmbraCandidateFoundry $i) { & $addAcct (Get-UmbraCandidateAccount $i) (Get-UmbraCandidateResourceGroup $i) }
}
if ((Get-UmbraConfigValue 'judge.type') -eq 'foundry') {
    & $addAcct (Get-UmbraJudgeAccount) (Get-UmbraJudgeResourceGroup)
}
foreach ($a in $accts) {
    $parts = $a.Split('|')
    Invoke-Child "Foundry account $($parts[0])" 'check-foundry.ps1' @('-Name', $parts[0], '-ResourceGroup', $parts[1])
}

# Quota: umbra.location + every Foundry account region ----------------------------------------------------------------
$regions = [System.Collections.Generic.List[string]]::new()
$loc = Get-UmbraConfigValue 'umbra.location'
if ($loc) { $regions.Add($loc.ToLowerInvariant()) }
$targets = Get-UmbraFoundryTarget
foreach ($a in $accts) {
    $parts = $a.Split('|')
    $l = Get-UmbraAccountLocation -Name $parts[0] -ResourceGroup $parts[1]
    if (-not $l) {
        # not created yet: the region deploy will create it in
        foreach ($t in $targets) { if ("$($t.Account)|$($t.ResourceGroup)" -ceq $a) { $l = $t.Location; break } }
    }
    if ($l -and -not $regions.Contains($l.ToLowerInvariant())) { $regions.Add($l.ToLowerInvariant()) }
}
foreach ($r in $regions) { Invoke-Child "Quota $r" 'check-quota.ps1' @('-Region', $r, '-Brief') }

# Providers -----------------------------------------------------------------------------------------------------------
$provs = [System.Collections.Generic.List[string]]::new()
for ($i = 0; $i -lt $n; $i++) {
    $t = Get-UmbraCandidateProvider $i
    if ($t -eq 'foundry') { continue }
    if (-not $provs.Contains($t)) { $provs.Add($t) }
}
foreach ($tg in $targets) {
    # production / judge deployed from Fireworks or Baseten models
    $f = $tg.Format.ToLowerInvariant()
    if ($f -in @('fireworks', 'baseten') -and -not $provs.Contains($f)) { $provs.Add($f) }
}
foreach ($t in $provs) {
    $childArgs = [System.Collections.Generic.List[string]]::new([string[]]@('-Provider', $t))
    if ($Vault) { $childArgs.Add('-Vault'); $childArgs.Add($Vault) }
    Invoke-Child "Provider $t" 'check-provider.ps1' $childArgs.ToArray()
}
exit (Complete-Preflight)
