#Requires -Version 7.0
<#
.SYNOPSIS
    umbra check permissions - signed-in identity, subscription, RBAC on every scope UMBRA touches and the resource
    providers UMBRA needs (PowerShell twin of scripts/bash/check-permissions.sh).
.EXAMPLE
    ./umbra.ps1 check permissions
#>
[CmdletBinding()]
param(
    [string]$Assignee = '',
    [Alias('c')][string]$Config = '',
    [Alias('o')][ValidateSet('table', 'json', 'records')][string]$Output = 'table',
    [switch]$NoColor,
    [Alias('h')][switch]$Help
)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'lib/Common.psm1') -Force

$usage = @'
Usage: ./umbra.ps1 check permissions [-Assignee <object-id>] [-Config <file>] [-Output table|json]

Checks the signed-in identity (az account show, az ad signed-in-user show / az ad sp show), the subscription,
RBAC on the UMBRA resource group (or the subscription when resource_group.create is true), the APIM resource
group and every Foundry resource group (az role assignment list --include-inherited --include-groups):
  - deployment scope: Owner, or Contributor + User Access Administrator / Role Based Access Control Administrator
  - Key Vault: Key Vault Secrets Officer (or Owner, who can grant it) to store provider API keys
  - APIM: API Management Service Contributor (or Contributor / Owner) on the existing APIM resource group
  - Foundry: Contributor (or Cognitive Services Contributor) to create missing accounts / projects / deployments
    (create: true; a missing resource group is checked on the subscription), rights to grant roles to managed
    identities, and Cognitive Services OpenAI User / User for keyless test calls and the judge
and that the resource providers are registered.

Parameters (kebab-case forms such as --assignee are accepted through ./umbra.ps1)
  -Assignee <id>   Object id to check instead of the signed-in identity
  -Config <file>   Configuration file (default config/umbra.config.yaml, env UMBRA_CONFIG)
  -Output <fmt>    table | json
  -NoColor         Disable colours
  -Help            This help

Exit codes: 0 OK, 1 missing permission / provider, 2 az missing or not signed in
'@
if ($Help) { [Console]::Out.WriteLine($usage); exit 0 }

$script:Roles = [System.Collections.Generic.List[string]]::new()
$script:LastRoleResult = $null

function Test-Role { param([string]$Name) foreach ($r in $script:Roles) { if ($r.ToLowerInvariant() -eq $Name.ToLowerInvariant()) { return $true } }; return $false }
function Test-AnyRole { param([string[]]$Names) foreach ($n in $Names) { if (Test-Role $n) { return $true } }; return $false }

function Get-RoleAt {
    param([string]$Oid, [string]$Scope)
    $script:Roles.Clear()
    $r = Invoke-UmbraAz @('role', 'assignment', 'list', '--assignee', $Oid, '--scope', $Scope, '--include-inherited', '--include-groups',
        '--query', '[].roleDefinitionName', '-o', 'json')
    $script:LastRoleResult = $r
    if (-not $r.Ok) { return $false }
    foreach ($l in (ConvertTo-UmbraList $r.Data)) { if ($l -and -not (Test-Role $l)) { $script:Roles.Add($l) } }
    return $true
}

function Get-RoleLabel { if ($script:Roles.Count -eq 0) { return 'no roles' }; return [string]::Join(', ', $script:Roles) }

Initialize-UmbraCommand -Command 'check permissions' -Config $Config -Output $Output -NoColor:$NoColor
if (-not (Import-UmbraConfig)) { exit (Complete-UmbraCommand) }
Write-UmbraSection 'Permissions'
if (-not (Assert-UmbraAz)) { exit (Complete-UmbraCommand) }
$az = Get-UmbraAzAccount

$oid = $Assignee
$idResult = $null
if (-not $oid) {
    if ($az.UserType -eq 'user') {
        $idResult = Invoke-UmbraAz @('ad', 'signed-in-user', 'show', '--query', 'id', '-o', 'json')
    } else {
        $idResult = Invoke-UmbraAz @('ad', 'sp', 'show', '--id', $az.User, '--query', 'id', '-o', 'json')
    }
    if ($idResult.Ok) { $oid = ConvertTo-UmbraText $idResult.Data }
}
if ($oid) {
    Add-UmbraResult PASS permissions 'identity' "$($az.UserType) $($az.User) (object id $oid)"
} else {
    Add-UmbraResult WARN permissions 'identity' "$($az.UserType) $($az.User) - object id not resolvable ($(Get-UmbraAzErrorSummary $idResult)); pass --assignee <object-id>"
}
$subState = if ($az.State) { $az.State } else { 'Enabled' }
if ($subState -eq 'Enabled') {
    Add-UmbraResult PASS permissions 'subscription' "$($az.SubscriptionName) ($($az.SubscriptionId)), tenant $($az.Tenant)"
} else {
    Add-UmbraResult FAIL permissions 'subscription' "$($az.SubscriptionName) ($($az.SubscriptionId)) is $($az.State)"
}

$sub = "/subscriptions/$($az.SubscriptionId)"
$rg = Get-UmbraConfigValue 'umbra.resource_group.name'
$create = Get-UmbraConfigBool 'umbra.resource_group.create' 'true'
$apimRg = Get-UmbraConfigValue 'apim.resource_group'
$apimMode = Get-UmbraConfigValue 'apim.mode' 'existing'
if ($create -eq 'true') { $deployScope = $sub; $deployLabel = "subscription (creates $rg)" }
else { $deployScope = "$sub/resourceGroups/$rg"; $deployLabel = "resource group $rg" }

Add-UmbraTable "Role assignments ($($az.User))" @('Scope', 'Purpose', 'Roles')

if ($oid) {
    if (Get-RoleAt $oid $deployScope) {
        Add-UmbraTableRow @($deployScope, 'UMBRA resources', (Get-RoleLabel))
        if (Test-Role 'Owner') {
            Add-UmbraResult PASS permissions 'deploy scope' "Owner on $deployLabel"
        } elseif ((Test-Role 'Contributor') -and (Test-AnyRole @('User Access Administrator', 'Role Based Access Control Administrator'))) {
            Add-UmbraResult PASS permissions 'deploy scope' "Contributor + role assignment rights on $deployLabel"
        } elseif (Test-Role 'Contributor') {
            Add-UmbraResult FAIL permissions 'deploy scope' "Contributor on $deployLabel but no User Access Administrator / Role Based Access Control Administrator - Terraform cannot create the managed identity role assignments"
        } else {
            Add-UmbraResult FAIL permissions 'deploy scope' "$(Get-RoleLabel) on $deployLabel - needs Owner, or Contributor + User Access Administrator"
        }
        if (Test-AnyRole @('Key Vault Secrets Officer', 'Key Vault Administrator')) {
            Add-UmbraResult PASS permissions 'key vault secrets' "Key Vault Secrets Officer/Administrator on $deployLabel"
        } elseif (Test-AnyRole @('Owner', 'User Access Administrator', 'Role Based Access Control Administrator')) {
            Add-UmbraResult INFO permissions 'key vault secrets' 'no Key Vault Secrets Officer yet - you can grant it (needed by provider register to store API keys)'
        } else {
            Add-UmbraResult WARN permissions 'key vault secrets' "no Key Vault Secrets Officer (or Owner) on $deployLabel - provider register cannot store API keys"
        }
    } else {
        if ($create -ne 'true' -and (Test-UmbraAzNotFound $script:LastRoleResult)) {
            Add-UmbraResult FAIL permissions 'deploy scope' "resource group $rg not found (resource_group.create is false)"
        } else {
            Add-UmbraResult WARN permissions 'deploy scope' "could not list role assignments on ${deployScope}: $(Get-UmbraAzErrorSummary $script:LastRoleResult)"
        }
    }

    $apimScope = "$sub/resourceGroups/$apimRg"
    $apimName = Get-UmbraConfigValue 'apim.name'
    if (Get-RoleAt $oid $apimScope) {
        Add-UmbraTableRow @($apimScope, "API Management ($apimMode)", (Get-RoleLabel))
        if ($apimMode -eq 'existing') {
            if (Test-AnyRole @('Owner', 'Contributor', 'API Management Service Contributor')) {
                Add-UmbraResult PASS permissions 'apim scope' "$(Get-RoleLabel) on $apimRg - can add UMBRA objects to $apimName"
            } else {
                Add-UmbraResult FAIL permissions 'apim scope' "$(Get-RoleLabel) on $apimRg - needs API Management Service Contributor (or Contributor) on the existing APIM"
            }
        } else {
            if (Test-AnyRole @('Owner', 'Contributor')) {
                Add-UmbraResult PASS permissions 'apim scope' "$(Get-RoleLabel) on $apimRg - can create $apimName"
            } else {
                Add-UmbraResult FAIL permissions 'apim scope' "$(Get-RoleLabel) on $apimRg - needs Contributor (or Owner) to create the APIM"
            }
        }
    } else {
        if ($apimMode -eq 'new' -and $create -eq 'true' -and $apimRg -eq $rg) {
            Add-UmbraResult INFO permissions 'apim scope' "APIM resource group $apimRg will be created (covered by the subscription scope)"
        } else {
            Add-UmbraResult WARN permissions 'apim scope' "could not list role assignments on ${apimScope}: $(Get-UmbraAzErrorSummary $script:LastRoleResult)"
        }
    }

    $frgs = [System.Collections.Generic.List[string]]::new()
    $fcreate = [System.Collections.Generic.List[string]]::new()
    $addFrg = { param($x) if ($x -and -not $frgs.Contains($x)) { $frgs.Add($x) } }
    foreach ($t in (Get-UmbraFoundryTarget)) {
        & $addFrg $t.ResourceGroup
        if ($t.Create -eq 'true') { $fcreate.Add($t.ResourceGroup) }
    }
    $n = Get-UmbraCandidateCount
    for ($i = 0; $i -lt $n; $i++) {
        if (Test-UmbraCandidateFoundry $i) { & $addFrg (Get-UmbraCandidateResourceGroup $i) }
    }
    if ((Get-UmbraConfigValue 'judge.type') -eq 'foundry') { & $addFrg (Get-UmbraJudgeResourceGroup) }
    foreach ($r in $frgs) {
        $fscope = "$sub/resourceGroups/$r"
        if (-not (Get-RoleAt $oid $fscope)) {
            if ((Test-UmbraAzNotFound $script:LastRoleResult) -and $fcreate.Contains($r)) {
                # Missing resource group deploy will create: the roles that count are the subscription ones.
                $fscope = $sub
                if (-not (Get-RoleAt $oid $fscope)) {
                    Add-UmbraResult WARN permissions "foundry $r" "could not list role assignments on ${fscope}: $(Get-UmbraAzErrorSummary $script:LastRoleResult)"
                    continue
                }
                Add-UmbraResult INFO permissions "foundry $r" 'resource group not found - deploy creates it; checking roles on the subscription'
            } else {
                Add-UmbraResult WARN permissions "foundry $r" "could not list role assignments on ${fscope}: $(Get-UmbraAzErrorSummary $script:LastRoleResult)"
                continue
            }
        }
        Add-UmbraTableRow @($fscope, 'Foundry', (Get-RoleLabel))
        if ($fcreate.Contains($r)) {
            if (Test-AnyRole @('Owner', 'Contributor', 'Cognitive Services Contributor')) {
                Add-UmbraResult PASS permissions "foundry $r" "$(Get-RoleLabel) - can create missing Foundry accounts, projects and deployments (create: true)"
            } else {
                Add-UmbraResult FAIL permissions "foundry $r" "$(Get-RoleLabel) - create: true needs Contributor (or Cognitive Services Contributor when only deployments are missing)"
            }
        } elseif ($script:Roles.Count -gt 0) {
            Add-UmbraResult PASS permissions "foundry $r" "$(Get-RoleLabel) - can read the Foundry accounts and deployments"
        } else {
            Add-UmbraResult FAIL permissions "foundry $r" "no roles on $r - UMBRA must at least read the Foundry accounts"
        }
        if (Test-AnyRole @('Owner', 'User Access Administrator', 'Role Based Access Control Administrator')) {
            Add-UmbraResult PASS permissions "foundry $r grants" 'can grant Cognitive Services User to the APIM / dispatcher managed identities'
        } else {
            Add-UmbraResult FAIL permissions "foundry $r grants" "cannot create role assignments on $r - Terraform must grant Cognitive Services User to the APIM / dispatcher identities (needs Owner, User Access Administrator or RBAC Administrator)"
        }
        if (Test-AnyRole @('Owner', 'Cognitive Services OpenAI User', 'Cognitive Services OpenAI Contributor', 'Cognitive Services User', 'Azure AI Developer', 'Azure AI User')) {
            Add-UmbraResult PASS permissions "foundry $r data" 'data-plane access for candidates test and the keyless judge'
        } else {
            Add-UmbraResult WARN permissions "foundry $r data" 'no Cognitive Services OpenAI User / Cognitive Services User - candidates test and the keyless judge will get 401/403'
        }
    }
}

# resource providers ------------------------------------------------------------------------------------------------
$reqRp = [System.Collections.Generic.List[string]]::new([string[]]@('Microsoft.ApiManagement', 'Microsoft.CognitiveServices', 'Microsoft.EventHub',
        'Microsoft.KeyVault', 'Microsoft.Storage', 'Microsoft.OperationalInsights', 'Microsoft.Insights'))
$optRp = [System.Collections.Generic.List[string]]::new()
if ((Get-UmbraConfigValue 'dispatcher.hosting' 'function') -eq 'containerapp_job') { $reqRp.Add('Microsoft.App'); $optRp.Add('Microsoft.Web') }
else { $reqRp.Add('Microsoft.Web'); $optRp.Add('Microsoft.App') }
if ((Get-UmbraConfigValue 'capture.results_store' 'blob') -eq 'cosmos') { $reqRp.Add('Microsoft.DocumentDB') } else { $optRp.Add('Microsoft.DocumentDB') }
$pr = Invoke-UmbraAz @('provider', 'list', '--query', '[].[namespace, registrationState]', '-o', 'json')
if ($pr.Ok) {
    $state = @{}
    foreach ($row in (ConvertTo-UmbraRow $pr.Data)) { $state[(Get-UmbraCell $row 0).ToLowerInvariant()] = Get-UmbraCell $row 1 }
    Add-UmbraTable 'Resource providers' @('Namespace', 'Required', 'State')
    foreach ($ns in @($reqRp) + @($optRp)) {
        $st = if ($state.ContainsKey($ns.ToLowerInvariant()) -and $state[$ns.ToLowerInvariant()]) { $state[$ns.ToLowerInvariant()] } else { 'NotRegistered' }
        if ($reqRp.Contains($ns)) {
            Add-UmbraTableRow @($ns, 'yes', $st)
            switch ($st) {
                'Registered' { Add-UmbraResult PASS permissions "rp $ns" 'Registered' }
                'Registering' { Add-UmbraResult WARN permissions "rp $ns" 'Registering - wait until Registered' }
                default { Add-UmbraResult FAIL permissions "rp $ns" "$st - run: az provider register -n $ns" }
            }
        } else {
            Add-UmbraTableRow @($ns, 'no', $st)
            Add-UmbraResult INFO permissions "rp $ns" "$st (not needed with the current configuration)"
        }
    }
} else {
    Add-UmbraResult FAIL permissions 'resource providers' "could not list resource providers: $(Get-UmbraAzErrorSummary $pr)"
}
exit (Complete-UmbraCommand)
