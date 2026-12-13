#Requires -Version 7.0
<#
.SYNOPSIS
    UMBRA operator CLI (PowerShell 7). Dispatches to scripts/pwsh/<command>.ps1 - every script also runs on its own.
.DESCRIPTION
    Same commands, flags and output as ./umbra.sh. Flags can be written PowerShell style (-Provider baseten,
    -ResourceGroup rg) or Bash style (--provider baseten, --resource-group rg, --rg rg, --plan-only); both are
    translated to the PascalCase parameters of the target script.
    This entrypoint deliberately has no param() block: it reads the raw $args so that double-dash flags reach the
    translator instead of the PowerShell parameter binder.
.EXAMPLE
    ./umbra.ps1 check foundry -Name my-foundry -ResourceGroup rg-ai-prod
.EXAMPLE
    ./umbra.ps1 provider models --provider baseten --region northeurope
#>
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$umbraVersion = '1.0.0'
$scriptsDir = Join-Path $PSScriptRoot 'scripts/pwsh'
$env:UMBRA_ROOT = if ($env:UMBRA_ROOT) { $env:UMBRA_ROOT } else { $PSScriptRoot }

$usageText = @'
UMBRA - shadow-test open-weight models on your real AI traffic (operator CLI)

Usage: ./umbra.ps1 <command> [subcommand] [flags]

Readiness
  preflight                      Run every check below and print a READY / NOT READY verdict (+ JSON report)
  check permissions              Signed-in identity, subscription, RBAC on target scopes, resource providers
  check apim                     API Management: SKU, platform, VNet, identity, APIs, backends, loggers
  check foundry                  Foundry account: kind, endpoint, auth, deployments vs configuration
  check quota                    Region quota per pool and model catalog (requested vs free capacity)
  check provider                 Fireworks / Baseten / self-hosted: features, Marketplace, Key Vault key, endpoint
  config validate                Structural validation of config/umbra.config.yaml

Providers and candidates
  provider register              Register RPs / Fireworks.EnableDeploy, accept Marketplace terms, store API key
  provider models                List models available from a provider (+ Fireworks-on-Foundry catalog/quota)
  candidates list|add|remove|test  Manage candidates in the config, send a test chat completion
  pricing update                 Write official Azure prices of the Foundry models (production, candidates, judge) into the config

Lifecycle
  deploy                         terraform init / plan / apply (runs preflight first)
  env                            Write .umbra/env and .umbra/env.ps1 from Terraform outputs
  smoke                          Replay the dataset through the deployed APIM (emulator)
  evaluate                       Download captures and run the evaluator (scoreboard)
  clean traces                   Delete the captured traffic (capture blobs) to start a clean analysis
  demo -DryRun                   Emulator dry-run + evaluator with mock judge, no Azure at all
  policy render                  Render the APIM policy XML to paste into an existing APIM
  destroy                        terraform destroy (UMBRA-created resources only)
  version | help

Common flags (every command; -Config or --config, -Output or --output, ...)
  -Config <file>      Configuration file (default config/umbra.config.yaml, env UMBRA_CONFIG)
  -Output <fmt>       table (default) | json
  -NoColor            Disable colours (NO_COLOR is honoured too; colours are off when not a TTY)
  -Help               Command help

Exit codes: 0 OK (warnings allowed) | 1 at least one FAIL | 2 prerequisites missing or invalid usage

Examples
  ./umbra.ps1 preflight
  ./umbra.ps1 check foundry -Name my-foundry -ResourceGroup rg-ai-prod
  ./umbra.ps1 provider register -Provider fireworks
  ./umbra.ps1 provider models --provider baseten --region northeurope
  ./umbra.ps1 demo --dry-run
'@

$shortFlags = @{ n = 'Name'; g = 'ResourceGroup'; rg = 'ResourceGroup'; o = 'Output'; c = 'Config'; h = 'Help'; l = 'Region'; y = 'Yes' }

function ConvertTo-PascalName {
    param([string]$Token)
    $t = $Token.TrimStart('-')
    if ($shortFlags.ContainsKey($t.ToLowerInvariant())) { return $shortFlags[$t.ToLowerInvariant()] }
    $parts = foreach ($p in $t.Split('-')) { if ($p) { $p.Substring(0, 1).ToUpperInvariant() + $p.Substring(1) } }
    return [string]::Join('', [string[]]@($parts))
}

function Invoke-UmbraScript {
    param([string]$ScriptName, [object[]]$Arguments, [string[]]$Positional = @())
    $path = Join-Path $scriptsDir $ScriptName
    if (-not (Test-Path -LiteralPath $path)) { [Console]::Error.WriteLine("error: missing script $path"); exit 2 }
    $cmd = Get-Command -Name $path
    $index = @{}
    foreach ($p in $cmd.Parameters.Values) {
        $index[$p.Name.ToLowerInvariant()] = $p.Name
        foreach ($a in $p.Aliases) { $index[$a.ToLowerInvariant()] = $p.Name }
    }
    $splat = @{}
    $pos = [System.Collections.Generic.List[string]]::new()
    foreach ($x in $Positional) { $pos.Add($x) }
    $i = 0
    while ($i -lt $Arguments.Count) {
        $tok = [string]$Arguments[$i]
        if ($tok -match '^--?[A-Za-z]') {
            $nameTok = $tok; $value = $null
            if ($tok -match '^(--?[^=:]+)[=:](.*)$') { $nameTok = $Matches[1]; $value = $Matches[2] }
            $pascal = ConvertTo-PascalName $nameTok
            $key = $pascal.ToLowerInvariant()
            if (-not $index.ContainsKey($key)) {
                [Console]::Error.WriteLine("error: unknown argument: $tok")
                [Console]::Error.WriteLine('Run with --help for usage.')
                exit 2
            }
            $canonical = $index[$key]
            if ($cmd.Parameters[$canonical].ParameterType -eq [System.Management.Automation.SwitchParameter]) {
                $splat[$canonical] = if ($null -ne $value) { $value -notin @('false', '0', '$false') } else { $true }
            } else {
                if ($null -eq $value) {
                    $i++
                    if ($i -ge $Arguments.Count) {
                        [Console]::Error.WriteLine("error: $tok requires a value")
                        [Console]::Error.WriteLine('Run with --help for usage.')
                        exit 2
                    }
                    $value = [string]$Arguments[$i]
                }
                $splat[$canonical] = $value
            }
        } else {
            $pos.Add($tok)
        }
        $i++
    }
    try {
        $posArgs = $pos.ToArray()
        & $path @splat @posArgs
        exit $LASTEXITCODE
    } catch [System.Management.Automation.ParameterBindingException] {
        [Console]::Error.WriteLine("error: $($_.Exception.Message)")
        exit 2
    }
}

function Show-SubUsage {
    param([string]$Command, [string]$Choices)
    [Console]::Error.WriteLine("Usage: ./umbra.ps1 $Command <$Choices> [flags]   (run ./umbra.ps1 $Command <subcommand> --help)")
    exit 2
}

$all = @($args)
$command = if ($all.Count -gt 0) { [string]$all[0] } else { 'help' }
$rest = @(if ($all.Count -gt 1) { $all[1..($all.Count - 1)] })
$sub = if ($rest.Count -gt 0) { [string]$rest[0] } else { '' }
$afterSub = @(if ($rest.Count -gt 1) { $rest[1..($rest.Count - 1)] })

try {
    switch ($command.ToLowerInvariant()) {
        { $_ -in @('help', '-h', '--help', '-help') } { [Console]::Out.WriteLine($usageText); exit 0 }
        { $_ -in @('version', '-v', '--version', '-version') } { [Console]::Out.WriteLine("umbra $umbraVersion (pwsh)"); exit 0 }
        'preflight' { Invoke-UmbraScript 'preflight.ps1' $rest }
        'check' {
            if ($sub -in @('permissions', 'apim', 'foundry', 'quota', 'provider')) { Invoke-UmbraScript "check-$sub.ps1" $afterSub }
            if ($sub -and $sub -notin @('-h', '--help', '-Help')) { [Console]::Error.WriteLine("error: unknown check '$sub'") }
            Show-SubUsage 'check' 'permissions|apim|foundry|quota|provider'
        }
        'provider' {
            if ($sub -in @('register', 'models')) { Invoke-UmbraScript "provider-$sub.ps1" $afterSub }
            Show-SubUsage 'provider' 'register|models'
        }
        { $_ -in @('candidates', 'candidate') } {
            if ($sub -in @('list', 'add', 'remove', 'test')) { Invoke-UmbraScript 'candidates.ps1' $afterSub @($sub) }
            if ($sub -in @('-h', '--help', '-Help')) { Invoke-UmbraScript 'candidates.ps1' @('-Help') }
            Show-SubUsage 'candidates' 'list|add|remove|test'
        }
        'config' {
            if ($sub -eq 'validate') { Invoke-UmbraScript 'config-validate.ps1' $afterSub }
            Show-SubUsage 'config' 'validate'
        }
        'pricing' {
            if ($sub -eq 'update') { Invoke-UmbraScript 'pricing-update.ps1' $afterSub @('update') }
            Show-SubUsage 'pricing' 'update'
        }
        'policy' {
            if ($sub -eq 'render') { Invoke-UmbraScript 'policy-render.ps1' $afterSub }
            Show-SubUsage 'policy' 'render'
        }
        'clean' {
            if ($sub -eq 'traces') { Invoke-UmbraScript 'clean-traces.ps1' $afterSub }
            Show-SubUsage 'clean' 'traces'
        }
        { $_ -in @('deploy', 'env', 'smoke', 'evaluate', 'demo', 'destroy') } { Invoke-UmbraScript "$($command.ToLowerInvariant()).ps1" $rest }
        default {
            [Console]::Error.WriteLine("error: unknown command '$command'")
            [Console]::Error.WriteLine($usageText)
            exit 2
        }
    }
} catch {
    [Console]::Error.WriteLine("error: $($_.Exception.Message)")
    exit 1
}
