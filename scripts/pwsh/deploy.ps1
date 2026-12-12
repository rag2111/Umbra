#Requires -Version 7.0
<#
.SYNOPSIS
    umbra deploy - preflight, terraform init / plan / apply, .umbra/outputs.json and .umbra/env
    (PowerShell twin of scripts/bash/deploy.sh). Terraform is the only non-az tool the operator scripts call.
.EXAMPLE
    ./umbra.ps1 deploy -PlanOnly
#>
[CmdletBinding()]
param(
    [switch]$PlanOnly,
    [switch]$AutoApprove,
    [switch]$SkipPreflight,
    [string]$DispatcherPackage = '',
    [Alias('c')][string]$Config = '',
    [Alias('o')][ValidateSet('table', 'json', 'records')][string]$Output = 'table',
    [switch]$NoColor,
    [Alias('h')][switch]$Help
)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'lib/Common.psm1') -Force

$usage = @'
Usage: ./umbra.ps1 deploy [-PlanOnly] [-AutoApprove] [-SkipPreflight] [-DispatcherPackage <zip>]
                          [-Config <file>] [-Output table|json]

  1. ./umbra.ps1 preflight (unless -SkipPreflight); stops on NOT READY
  2. terraform -chdir=infra/terraform init -input=false
  3. Foundry check: the resource group, account, project and deployment of production (type foundry) and of every
     foundry / fireworks-foundry / baseten-foundry candidate. Existing ones are reused unchanged; missing ones
     (create: true, the default) are catalog-validated and handed to Terraform to create; with create: false they
     must exist. Written to .umbra/foundry-provision.tfvars.json (resources already in the Terraform state stay owned).
  4. terraform -chdir=infra/terraform plan -input=false -var config_path=<absolute config path>
     -var subscription_id=<active az subscription> -var-file=.umbra/foundry-provision.tfvars.json
     [-var dispatcher_package_path=<zip>] -out tfplan
  5. terraform -chdir=infra/terraform apply -input=false tfplan  (asks for confirmation unless -AutoApprove)
  6. terraform output -json > .umbra/outputs.json (mode 600) and ./umbra.ps1 env
Idempotent: re-running applies only the differences. Pre-existing APIM / Foundry resources are Terraform data
sources and are never modified beyond the UMBRA objects; Foundry resources created by deploy are owned by
Terraform and removed by ./umbra.ps1 destroy. -PlanOnly never creates anything.

Parameters (kebab-case forms such as --plan-only / --auto-approve / --skip-preflight are accepted through ./umbra.ps1)
  -PlanOnly        Stop after the plan (tfplan is kept in infra/terraform)
  -AutoApprove     Apply without asking (required when not running in a terminal)
  -SkipPreflight   Do not run preflight first
  -DispatcherPackage <zip>  Pre-built Shadow Dispatcher zip (Terraform variable dispatcher_package_path)
  -Config <file>   Configuration file (default config/umbra.config.yaml, env UMBRA_CONFIG)
  -Output <fmt>    table | json (Terraform output then goes to stderr)
  -NoColor         Disable colours
  -Help            This help

Exit codes: 0 deployed (or planned), 1 preflight NOT READY / Terraform failed / not confirmed, 2 prerequisites missing
'@
if ($Help) { [Console]::Out.WriteLine($usage); exit 0 }

Initialize-UmbraCommand -Command 'deploy' -Config $Config -Output $Output -NoColor:$NoColor
if (-not (Import-UmbraConfig)) { exit (Complete-UmbraCommand) }
$cfgPath = Get-UmbraConfigPath
$tf = Get-UmbraTerraformDir
Write-UmbraSection "Deploy UMBRA ($cfgPath)"
if (-not (Test-UmbraTerraform)) { exit (Complete-UmbraCommand) }
if (-not (Assert-UmbraAz)) { exit (Complete-UmbraCommand) }
$pwsh = (Get-Process -Id $PID).Path

if (-not $SkipPreflight) {
    $rc = Invoke-UmbraTool @($pwsh, '-NoProfile', '-File', (Join-Path $PSScriptRoot 'preflight.ps1'), '-Config', $cfgPath)
    if ($rc -eq 2) { Add-UmbraPrerequisiteFailure 'preflight' 'prerequisites missing (see above)'; exit (Complete-UmbraCommand) }
    if ($rc -ne 0) {
        Add-UmbraResult FAIL deploy 'preflight' 'NOT READY - fix the FAIL lines above or rerun with --skip-preflight'
        exit (Complete-UmbraCommand)
    }
    Add-UmbraResult PASS deploy 'preflight' 'READY'
} else {
    Add-UmbraResult INFO deploy 'preflight' 'skipped (--skip-preflight)'
}

if ((Invoke-UmbraTool @('terraform', "-chdir=$tf", 'init', '-input=false')) -ne 0) {
    Add-UmbraResult FAIL deploy 'terraform init' "failed in $tf"
    exit (Complete-UmbraCommand)
}
Add-UmbraResult PASS deploy 'terraform init' $tf

$provision = Join-Path (Get-UmbraStateDir) 'foundry-provision.tfvars.json'
$stErr = New-UmbraTempFile -Label 'tf-state-err'
$ErrorActionPreference = 'Continue'
$stateLines = & terraform "-chdir=$tf" state list 2> $stErr
$src = $LASTEXITCODE
$ErrorActionPreference = 'Stop'
$tfState = if ($null -eq $stateLines) { '' } else { ([string[]]@($stateLines) -join "`n").Replace("`r", '') }
if ($src -ne 0) {
    # Without the real state list, resources UMBRA owns would look "existing" and Terraform would plan to delete them.
    $errLines = @([IO.File]::ReadAllLines($stErr))
    if (($errLines -join "`n") -match 'No state file was found') { $tfState = '' }
    else {
        $head = [string]::Join('', [string[]]@($errLines | Select-Object -First 3 | ForEach-Object { "$_ " }))
        Add-UmbraResult FAIL deploy 'terraform state' "terraform state list failed: $head"
        exit (Complete-UmbraCommand)
    }
}
Write-UmbraSection 'Foundry resources'
$plan = Invoke-UmbraFoundryProvisionPlan -Path $provision -State $tfState
if (-not $plan.Ok) {
    Add-UmbraResult FAIL deploy 'foundry' 'resolve the FAIL lines above (or set create: true) and rerun ./umbra.sh deploy'
    exit (Complete-UmbraCommand)
}
$tfVars = [System.Collections.Generic.List[string]]::new([string[]]@('-var', "config_path=$cfgPath", '-var', "subscription_id=$((Get-UmbraAzAccount).SubscriptionId)", "-var-file=$provision"))
if ($DispatcherPackage) {
    if (-not (Test-Path -LiteralPath $DispatcherPackage -PathType Leaf)) {
        Add-UmbraPrerequisiteFailure 'dispatcher package' "file not found: $DispatcherPackage"
        exit (Complete-UmbraCommand)
    }
    $tfVars.AddRange([string[]]@('-var', "dispatcher_package_path=$(Resolve-UmbraPath -Path $DispatcherPackage)"))
}
$prc = Invoke-UmbraTool (@('terraform', "-chdir=$tf", 'plan', '-input=false', '-detailed-exitcode') + $tfVars.ToArray() + @('-out', 'tfplan'))
switch ($prc) {
    0 { Add-UmbraResult PASS deploy 'terraform plan' 'no changes - infrastructure matches the configuration' }
    2 { Add-UmbraResult PASS deploy 'terraform plan' "changes planned - saved to $tf/tfplan" }
    default { Add-UmbraResult FAIL deploy 'terraform plan' "failed (exit $prc)"; exit (Complete-UmbraCommand) }
}
if ($PlanOnly) {
    Add-UmbraResult INFO deploy 'apply' 'skipped (--plan-only) - apply later with: ./umbra.sh deploy --skip-preflight'
    exit (Complete-UmbraCommand)
}
if ($prc -eq 2 -and -not $AutoApprove) {
    if (-not [Console]::IsInputRedirected) {
        $ans = Read-Host -Prompt 'Apply this plan? [y/N]'
        if ($ans.ToLowerInvariant() -notin @('y', 'yes')) {
            Add-UmbraResult FAIL deploy 'apply' 'not confirmed - nothing changed'
            exit (Complete-UmbraCommand)
        }
    } else {
        Add-UmbraResult FAIL deploy 'apply' 'not running in a terminal - pass --auto-approve to apply'
        exit (Complete-UmbraCommand)
    }
}
if ((Invoke-UmbraTool @('terraform', "-chdir=$tf", 'apply', '-input=false', 'tfplan')) -ne 0) {
    Add-UmbraResult FAIL deploy 'terraform apply' 'failed - fix the error and rerun ./umbra.sh deploy (idempotent)'
    exit (Complete-UmbraCommand)
}
Add-UmbraResult PASS deploy 'terraform apply' 'applied'
$state = Get-UmbraStateDir
$null = New-Item -ItemType Directory -Path $state -Force
$outFile = Join-Path $state 'outputs.json'
$ErrorActionPreference = 'Continue'
$json = & terraform "-chdir=$tf" output -json
$orc = $LASTEXITCODE
$ErrorActionPreference = 'Stop'
if ($orc -eq 0) {
    [IO.File]::WriteAllText($outFile, ([string[]]@($json) -join "`n") + "`n")
    Set-UmbraFilePrivate -Path $outFile
    Add-UmbraResult PASS deploy 'outputs' "$outFile (mode 600, may contain sensitive values)"
} else {
    Add-UmbraResult WARN deploy 'outputs' 'terraform output -json failed'
}
$erc = Invoke-UmbraTool @($pwsh, '-NoProfile', '-File', (Join-Path $PSScriptRoot 'env.ps1'), '-Config', $cfgPath, '-Outputs', $outFile)
if ($erc -eq 0) { Add-UmbraResult PASS deploy 'env' "$state/env and env.ps1 written" }
else { Add-UmbraResult WARN deploy 'env' './umbra.sh env failed - rerun it after fixing the error' }
Add-UmbraResult INFO deploy 'next steps' './umbra.sh provider register --provider <fireworks|baseten|external> ; ./umbra.sh smoke ; ./umbra.sh evaluate'
exit (Complete-UmbraCommand)
