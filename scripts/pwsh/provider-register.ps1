#Requires -Version 7.0
<#
.SYNOPSIS
    umbra provider register - provider onboarding: resource provider + Fireworks.EnableDeploy / Baseten.EnableDeploy
    feature (models on Foundry), Marketplace terms and the API key in Key Vault (PowerShell twin of
    scripts/bash/provider-register.sh).
.EXAMPLE
    ./umbra.ps1 provider register -Provider fireworks
#>
[CmdletBinding()]
param(
    [string]$Provider = '',
    [string]$Vault = '',
    [switch]$Wait,
    [int]$TimeoutMinutes = 40,
    [switch]$SkipKey,
    [Alias('c')][string]$Config = '',
    [Alias('o')][ValidateSet('table', 'json', 'records')][string]$Output = 'table',
    [switch]$NoColor,
    [Alias('h')][switch]$Help
)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'lib/Common.psm1') -Force

$usage = @'
Usage: ./umbra.ps1 provider register -Provider fireworks|baseten|external [-Wait] [-TimeoutMinutes 40]
                                     [-Vault <name>] [-SkipKey] [-Config <file>] [-Output table|json]

Provider families: fireworks = fireworks-foundry + external candidates on api.fireworks.ai; baseten =
baseten-foundry + external candidates on *.baseten.co; external = every other external candidate.
  1. Azure side (fireworks / baseten): registers Microsoft.CognitiveServices and the subscription feature
     Microsoft.CognitiveServices/Fireworks.EnableDeploy or Baseten.EnableDeploy (models on Foundry). With -Wait
     the feature state is polled every 30 s for up to 40 minutes, then the resource provider is re-registered so
     the feature propagates (reference readiness-check behaviour). external: N/A.
  2. Marketplace: az term accept for every candidate with marketplace: { publisher, offer, plan }.
  3. API key (external endpoints of the family): read from FIREWORKS_API_KEY / BASETEN_API_KEY / EXTERNAL_API_KEY
     or prompted securely (Read-Host -AsSecureString), written with az keyvault secret set --file <temp file,
     mode 600, deleted afterwards> to every secret named by those candidates (api_key_secret / auth.secret,
     default <id>-api-key). Never printed. *-foundry candidates use managed identities and need no key.
Idempotent: registered features, accepted terms and unchanged secrets are left as they are.

Parameters (kebab-case forms such as --provider / --wait / --timeout-minutes are accepted through ./umbra.ps1)
  -Provider <name>        fireworks | baseten | external (required)
  -Wait                   Poll the EnableDeploy feature registration until Registered (max -TimeoutMinutes)
  -TimeoutMinutes <n>     Polling timeout (default 40)
  -Vault <name>           Key Vault (default: UMBRA_KEYVAULT_NAME, .umbra/outputs.json, vault tagged umbra)
  -SkipKey                Do not store an API key
  -Config <file>          Configuration file (default config/umbra.config.yaml, env UMBRA_CONFIG)
  -Output <fmt>           table | json
  -NoColor                Disable colours
  -Help                   This help

Example
  ./umbra.ps1 provider register -Provider fireworks

Exit codes: 0 OK, 1 a step failed, 2 az missing or not signed in
'@
if ($Help) { [Console]::Out.WriteLine($usage); exit 0 }
if (-not $Provider) { Write-UmbraUsageError '-Provider is required'; exit 2 }
$Provider = $Provider.ToLowerInvariant()
if ($Provider -notin @('fireworks', 'baseten', 'external')) { Write-UmbraUsageError "unsupported provider '$Provider' (fireworks | baseten | external)"; exit 2 }

Initialize-UmbraCommand -Command 'provider register' -Config $Config -Output $Output -NoColor:$NoColor
if (-not (Import-UmbraConfig)) { exit (Complete-UmbraCommand) }
Write-UmbraSection "Register provider $Provider"
if (-not (Assert-UmbraAz)) { exit (Complete-UmbraCommand) }

# 1. Azure resource provider + feature ------------------------------------------------------------------------------
if ($Provider -eq 'fireworks' -or $Provider -eq 'baseten') {
    $ns = 'Microsoft.CognitiveServices'; $feat = Get-UmbraProviderFeature $Provider
    $r = Invoke-UmbraAz @('provider', 'show', '-n', $ns, '--query', 'registrationState', '-o', 'json')
    $st = ConvertTo-UmbraText $r.Data
    if ($st -eq 'Registered') {
        Add-UmbraResult PASS provider 'azure provider' "$ns already Registered"
    } else {
        $reg = Invoke-UmbraAz @('provider', 'register', '-n', $ns)
        $was = if ($st) { $st } else { 'unknown' }
        if ($reg.Ok) { Add-UmbraResult PASS provider 'azure provider' "$ns registration requested (was $was)" }
        else { Add-UmbraResult FAIL provider 'azure provider' "could not register ${ns}: $(Get-UmbraAzErrorSummary $reg)" }
    }
    $r = Invoke-UmbraAz @('feature', 'show', '--namespace', $ns, '--name', $feat, '--query', 'properties.state', '-o', 'json')
    $st = ConvertTo-UmbraText $r.Data
    if ($st -eq 'Registered') {
        Add-UmbraResult PASS provider "feature $feat" 'already Registered'
    } else {
        $fr = Invoke-UmbraAz @('feature', 'register', '--namespace', $ns, '--name', $feat, '--query', 'properties.state', '-o', 'json')
        if ($fr.Ok) {
            $st = ConvertTo-UmbraText $fr.Data
            $stText = if ($st) { $st } else { 'Registering' }
            Add-UmbraResult INFO provider "feature $feat" "registration requested (state $stText)"
        } else {
            Add-UmbraResult FAIL provider "feature $feat" "could not register the feature: $(Get-UmbraAzErrorSummary $fr)"
            $st = ''
        }
        if ($st -and $st -ne 'Registered' -and $Wait) {
            $interval = if ($env:UMBRA_POLL_SECONDS) { [int]$env:UMBRA_POLL_SECONDS } else { 30 }
            if ($interval -lt 1) { $interval = 1 }
            $waited = 0; $limit = $TimeoutMinutes * 60
            Write-UmbraLog -Message "Waiting for $feat (polling every ${interval}s, up to $TimeoutMinutes minutes) ..."
            while ($st -ne 'Registered' -and $waited -lt $limit) {
                Start-Sleep -Seconds $interval
                $waited += $interval
                $p = Invoke-UmbraAz @('feature', 'show', '--namespace', $ns, '--name', $feat, '--query', 'properties.state', '-o', 'json')
                if ($p.Ok) { $st = ConvertTo-UmbraText $p.Data }
                Write-UmbraLog -Message "  ${feat}: $st after ${waited}s"
            }
        }
        if ($st -eq 'Registered') {
            $rr = Invoke-UmbraAz @('provider', 'register', '-n', $ns)
            if ($rr.Ok) { Add-UmbraResult PASS provider "feature $feat" "Registered - $ns re-registered so the feature propagates" }
            else { Add-UmbraResult WARN provider "feature $feat" "Registered, but re-registering $ns failed: $(Get-UmbraAzErrorSummary $rr)" }
        } elseif ($Wait) {
            $stText = if ($st) { $st } else { 'unknown' }
            Add-UmbraResult FAIL provider "feature $feat" "still $stText after $TimeoutMinutes minutes - rerun later with --wait"
        } elseif ($st) {
            Add-UmbraResult WARN provider "feature $feat" "state $st - approval can take up to 40 minutes: rerun with --wait (the provider is re-registered afterwards)"
        }
    }
} else {
    Add-UmbraResult INFO provider 'azure provider' "N/A (no Azure resource provider for $Provider)"
}

# 2. Marketplace terms ---------------------------------------------------------------------------------------------
$anyMp = $false
$direct = [System.Collections.Generic.List[int]]::new()
$n = Get-UmbraCandidateCount
for ($i = 0; $i -lt $n; $i++) {
    if ((Get-UmbraCandidateProvider $i) -ne $Provider) { continue }
    if (-not (Test-UmbraCandidateProvisioned $i)) { $direct.Add($i) }
    $pub = Get-UmbraCandidateValue $i 'marketplace.publisher'; $off = Get-UmbraCandidateValue $i 'marketplace.offer'; $plan = Get-UmbraCandidateValue $i 'marketplace.plan'
    if (-not ($pub -and $off -and $plan)) { continue }
    $anyMp = $true; $id = Get-UmbraCandidateValue $i 'id'
    $t = Invoke-UmbraAz @('term', 'show', '--publisher', $pub, '--product', $off, '--plan', $plan, '--query', 'accepted', '-o', 'json')
    if ($t.Ok -and (ConvertTo-UmbraText $t.Data).ToLowerInvariant() -eq 'true') {
        Add-UmbraResult PASS provider "marketplace $id" "terms already accepted for $pub/$off/$plan"
    } else {
        $a = Invoke-UmbraAz @('term', 'accept', '--publisher', $pub, '--product', $off, '--plan', $plan)
        if ($a.Ok) { Add-UmbraResult PASS provider "marketplace $id" "terms accepted for $pub/$off/$plan" }
        else { Add-UmbraResult FAIL provider "marketplace $id" "could not accept terms for $pub/$off/${plan}: $(Get-UmbraAzErrorSummary $a)" }
    }
}
if (-not $anyMp) { Add-UmbraResult INFO provider 'marketplace' 'N/A (no Marketplace offer configured)' }

# 3. API key in Key Vault ------------------------------------------------------------------------------------------
if ($SkipKey) {
    Add-UmbraResult INFO provider 'api key' 'skipped (--skip-key)'
    exit (Complete-UmbraCommand)
}
$secrets = [System.Collections.Generic.List[string]]::new()
foreach ($i in $direct) {
    $s = Get-UmbraCandidateSecret $i
    if ($s -and -not $secrets.Contains($s)) { $secrets.Add($s) }
}
if ($secrets.Count -eq 0) {
    if ($direct.Count -eq 0 -and $n -gt 0 -and $Provider -ne 'external') {
        Add-UmbraResult INFO provider 'api key' "no external $(Get-UmbraProviderLabel $Provider) candidate - $Provider-foundry uses managed identities, no key needed"
        exit (Complete-UmbraCommand)
    }
    $secrets.Add("$Provider-api-key")
    Add-UmbraResult INFO provider 'api key' "no api_key_secret configured - using the default secret name $Provider-api-key"
}
$vaultInfo = Resolve-UmbraVault -Vault $Vault
if (-not $vaultInfo) {
    Add-UmbraResult FAIL provider 'key vault' 'UMBRA Key Vault not found - deploy first (./umbra.sh deploy) or pass --vault / set UMBRA_KEYVAULT_NAME'
    exit (Complete-UmbraCommand)
}
Add-UmbraResult INFO provider 'key vault' "$($vaultInfo.Name) (from $($vaultInfo.Source))"

$envName = Get-UmbraProviderKeyEnv $Provider
$key = Get-UmbraEnvValue $envName
if ($key) {
    Add-UmbraResult INFO provider 'api key' "read from `$$envName"
} elseif (-not [Console]::IsInputRedirected -and [Environment]::UserInteractive) {
    $secure = Read-Host -Prompt "Enter the $Provider API key (input hidden)" -AsSecureString
    $key = [System.Net.NetworkCredential]::new('', $secure).Password
}
if (-not $key) {
    Add-UmbraResult WARN provider 'api key' "no key provided - set `$$envName or run interactively; secrets left unchanged"
    exit (Complete-UmbraCommand)
}
foreach ($s in $secrets) {
    $cur = Get-UmbraSecret -Vault $vaultInfo.Name -Name $s
    if ($cur.Status -eq 0 -and $cur.Value -ceq $key) {
        Add-UmbraResult PASS provider "secret $s" "unchanged in $($vaultInfo.Name) ($(Protect-UmbraSecret $key))"
        continue
    }
    $f = New-UmbraTempFile -Label 'secret'
    try {
        [IO.File]::WriteAllText($f, $key)
        $w = Invoke-UmbraAz @('keyvault', 'secret', 'set', '--vault-name', $vaultInfo.Name, '--name', $s, '--file', $f, '--encoding', 'utf-8', '--query', 'id', '-o', 'json')
        if ($w.Ok) { Add-UmbraResult PASS provider "secret $s" "stored in $($vaultInfo.Name) ($(Protect-UmbraSecret $key))" }
        else { Add-UmbraResult FAIL provider "secret $s" "could not write the secret to $($vaultInfo.Name): $(Get-UmbraAzErrorSummary $w)" }
    } finally {
        Remove-Item -LiteralPath $f -Force -ErrorAction SilentlyContinue
    }
}
$key = ''
exit (Complete-UmbraCommand)
