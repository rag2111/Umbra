#Requires -Version 7.0
if ($env:TF_STUB_LOG) { Add-Content -LiteralPath $env:TF_STUB_LOG -Value "terraform $($args -join ' ')" }
$command = $args | Where-Object { $_ -in @('init', 'plan', 'apply', 'output', 'state') } | Select-Object -First 1
switch ($command) {
    'init' { exit 0 }
    'apply' { exit 0 }
    'plan' { if ($env:TF_STUB_PLAN_EXIT) { exit ([int]$env:TF_STUB_PLAN_EXIT) }; exit 0 }
    'state' {
        if ($env:TF_STUB_STATE) {
            if (-not (Test-Path -LiteralPath $env:TF_STUB_STATE)) { [Console]::Error.WriteLine("Failed to load state: $($env:TF_STUB_STATE) not found"); exit 1 }
            [Console]::Out.Write([IO.File]::ReadAllText($env:TF_STUB_STATE)); exit 0
        }
        [Console]::Error.WriteLine('No state file was found!'); exit 1
    }
    'output' { [Console]::Out.Write([IO.File]::ReadAllText((Join-Path $PSScriptRoot '..\..\tf-outputs.json'))); exit 0 }
    default { [Console]::Error.WriteLine("Unexpected Terraform test command: $($args -join ' ')"); exit 3 }
}
