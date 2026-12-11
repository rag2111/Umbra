#Requires -Version 7.0
#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.0.0' }
<#
.SYNOPSIS
    Pester 5 suite for the UMBRA PowerShell CLI - mirrors scripts/tests/run-bash-tests.sh.
.DESCRIPTION
    Runs fully offline with a fake Azure CLI:
      * Linux / macOS: scripts/tests/fixtures/bin/az (the Bash stub) is put first on PATH; pwsh finds it as "az".
      * Windows:       scripts/tests/fixtures/bin/windows/az.cmd -> az.ps1 (PowerShell port of the stub).
    Both read the same lookup table (fixtures/az-map*.tsv) and fixtures. Scratch files go to scripts/tests/.out-pester
    (never the system temp directory). When bash is available, the parity block also runs the Bash CLI and checks that
    both produce the same output (timestamps removed).

    Invoke-Pester -Path scripts/tests/Umbra.Tests.ps1 -Output Detailed
#>

BeforeAll {
    $script:Root = (Resolve-Path (Join-Path $PSScriptRoot '../..')).Path
    $script:Umbra = Join-Path $script:Root 'umbra.ps1'
    $script:Fix = Join-Path $PSScriptRoot 'fixtures'
    $script:Out = Join-Path $PSScriptRoot '.out-pester'
    if (Test-Path $script:Out) { Remove-Item -LiteralPath $script:Out -Recurse -Force }
    $null = New-Item -ItemType Directory -Path $script:Out -Force
    $script:StubDir = if ($IsWindows) { Join-Path $script:Fix 'bin/windows' } else { Join-Path $script:Fix 'bin' }
    $script:OrigPath = $env:PATH
    $env:PATH = $script:StubDir + [IO.Path]::PathSeparator + $env:PATH
    $env:UMBRA_STATE_DIR = Join-Path $script:Out 'state'
    $env:UMBRA_REPORTS_DIR = Join-Path $script:Out 'reports'
    $env:UMBRA_TODAY = '2026-06-01'
    $env:NO_COLOR = '1'
    $env:AZ_STUB_LOG = Join-Path $script:Out 'az-calls.log'
    foreach ($v in @('UMBRA_CONFIG', 'UMBRA_KEYVAULT_NAME', 'FIREWORKS_API_KEY', 'BASETEN_API_KEY', 'SELFHOSTED_API_KEY', 'FIREWORKS_ACCOUNT_ID', 'AZ_STUB_SCENARIO')) {
        [Environment]::SetEnvironmentVariable($v, $null)
    }
    $script:Pwsh = (Get-Process -Id $PID).Path

    function Invoke-Umbra {
        param([string[]]$ArgList, [hashtable]$Environment = @{})
        $saved = @{}
        foreach ($k in $Environment.Keys) { $saved[$k] = [Environment]::GetEnvironmentVariable($k); [Environment]::SetEnvironmentVariable($k, $Environment[$k]) }
        try {
            $text = & $script:Pwsh -NoProfile -NonInteractive -File $script:Umbra @ArgList 2>&1
            $code = $LASTEXITCODE
        } finally {
            foreach ($k in $saved.Keys) { [Environment]::SetEnvironmentVariable($k, $saved[$k]) }
        }
        return [pscustomobject]@{ Code = $code; Text = ([string[]]@($text | ForEach-Object { [string]$_ }) -join "`n") }
    }

    function Copy-Config {
        param([string]$Source, [string]$Name)
        $dest = Join-Path $script:Out $Name
        Copy-Item -LiteralPath (Join-Path $script:Root $Source) -Destination $dest -Force
        return $dest
    }
}

AfterAll {
    $env:PATH = $script:OrigPath
    if (-not $env:KEEP_TEST_OUTPUT) { Remove-Item -LiteralPath $script:Out -Recurse -Force -ErrorAction SilentlyContinue }
}

Describe 'help and dispatch' {
    It 'prints usage for <Cmd>' -ForEach @(
        @{ Cmd = 'preflight' }, @{ Cmd = 'check permissions' }, @{ Cmd = 'check apim' }, @{ Cmd = 'check foundry' },
        @{ Cmd = 'check quota' }, @{ Cmd = 'check provider' }, @{ Cmd = 'provider register' }, @{ Cmd = 'provider models' },
        @{ Cmd = 'candidates list' }, @{ Cmd = 'deploy' }, @{ Cmd = 'env' }, @{ Cmd = 'smoke' }, @{ Cmd = 'evaluate' },
        @{ Cmd = 'demo' }, @{ Cmd = 'destroy' }, @{ Cmd = 'config validate' }, @{ Cmd = 'policy render' }
    ) {
        $r = Invoke-Umbra (@($Cmd.Split(' ')) + '--help')
        $r.Code | Should -Be 0
        $r.Text | Should -Match '(?m)^Usage: '
        $r2 = Invoke-Umbra (@($Cmd.Split(' ')) + '-Help')
        $r2.Code | Should -Be 0
    }
    It 'prints the command list and the version' {
        (Invoke-Umbra @('help')).Text | Should -Match 'provider register'
        (Invoke-Umbra @('version')).Text | Should -Match '^umbra '
    }
    It 'runs a script on its own' {
        $text = & $script:Pwsh -NoProfile -File (Join-Path $script:Root 'scripts/pwsh/check-apim.ps1') -Help
        $LASTEXITCODE | Should -Be 0
        ($text -join "`n") | Should -Match 'Usage: '
    }
    It 'rejects unknown commands and flags with exit 2' {
        (Invoke-Umbra @('frobnicate')).Code | Should -Be 2
        (Invoke-Umbra @('check', 'apim', '--bogus')).Code | Should -Be 2
    }
    It 'accepts --flag=value' {
        (Invoke-Umbra @('config', 'validate', '--output=table')).Code | Should -Be 0
    }
}

Describe 'YAML parser and JSON helpers' {
    BeforeAll {
        Import-Module (Join-Path $script:Root 'scripts/pwsh/lib/Common.psm1') -Force
        $edge = Join-Path $script:Out 'edge.yaml'
        @'
a:
  b: "x # not a comment"   # comment
  'c d': 'it''s'
  e: [1, "two, three", {f: g, h: [i, j]}]
list:
- x
- y: 1
  z:
    - p
    - q: r
      s: t
url: https://a.b/c?d=e#frag
'@ | Set-Content -LiteralPath $edge -NoNewline
        $script:Parsed = Read-UmbraYaml -Path $edge
    }
    It 'parses the subset' { $script:Parsed | Should -BeTrue }
    It 'flattens <Key> to <Value>' -ForEach @(
        @{ Key = 'a.b'; Value = 'x # not a comment' }, @{ Key = 'a.c d'; Value = "it's" }, @{ Key = 'a.e.1'; Value = 'two, three' },
        @{ Key = 'a.e.2.h.1'; Value = 'j' }, @{ Key = 'list.1.z.1.s'; Value = 't' }, @{ Key = 'url'; Value = 'https://a.b/c?d=e#frag' }
    ) {
        Get-UmbraConfigValue $Key | Should -BeExactly $Value
    }
    It 'serialises a subtree to the same JSON as Bash' {
        ConvertTo-UmbraConfigJson 'a.e' | Should -BeExactly '[1,"two, three",{"f":"g","h":["i","j"]}]'
    }
    It 'extracts JSON values' {
        Get-UmbraJsonValue -Json '{"a":[{"b":"x\"y"},{"c":{"d":42,"e":null}}]}' -Path 'a.1.c.d' | Should -Be '42'
        Get-UmbraJsonValue -Json '{"u":"\u00e9t\u00e9"}' -Path 'u' | Should -Be 'été'
    }
}

Describe 'config validate' {
    It 'accepts the example configuration' {
        $r = Invoke-Umbra @('config', 'validate', '--config', (Join-Path $script:Root 'config/umbra.config.example.yaml'))
        $r.Code | Should -Be 0
        $r.Text | Should -Match '(?m)^PASS +config +schema'
        $r.Text | Should -Match "placeholder value '<baseten-model-id-or-slug>'"
    }
    It 'rejects a broken configuration' {
        $bad = Copy-Config 'config/umbra.config.yaml' 'bad.yaml'
        $t = [IO.File]::ReadAllText($bad).Replace('sampling_percent: 100', 'sampling_percent: 150').Replace('mode: existing', 'mode: sideways').Replace('- id: bt-qwen', '- id: fw-llama').Replace('sink: eventhub', 'sink: kafka')
        [IO.File]::WriteAllText($bad, $t)
        $r = Invoke-Umbra @('config', 'validate', '-Config', $bad)
        $r.Code | Should -Be 1
        $r.Text | Should -Match 'apim.shadow.sampling_percent'
        $r.Text | Should -Match "invalid value 'sideways'"
        $r.Text | Should -Match "duplicate candidate id 'fw-llama'"
    }
    It 'returns 2 for a missing file' {
        (Invoke-Umbra @('config', 'validate', '--config', (Join-Path $script:Out 'nope.yaml'))).Code | Should -Be 2
    }
    It 'emits valid JSON' {
        $r = Invoke-Umbra @('config', 'validate', '-Output', 'json')
        { $r.Text | ConvertFrom-Json } | Should -Not -Throw
    }
}

Describe 'prerequisites' {
    # -Skip is evaluated at discovery, before BeforeAll puts the stub on PATH: skip only when a real az is installed
    It 'returns 2 when az is not installed' -Skip:([bool](Get-Command az -CommandType Application -ErrorAction SilentlyContinue)) {
        $r = Invoke-Umbra @('check', 'apim') @{ PATH = $script:OrigPath }
        $r.Code | Should -Be 2
        $r.Text | Should -Match 'Azure CLI \(az\) not found'
    }
    It 'returns 2 when not signed in' {
        $r = Invoke-Umbra @('check', 'foundry') @{ AZ_STUB_SCENARIO = 'loggedout' }
        $r.Code | Should -Be 2
        $r.Text | Should -Match 'az login'
    }
}

Describe 'checks against fixtures' {
    It 'check permissions' {
        $r = Invoke-Umbra @('check', 'permissions')
        $r.Code | Should -Be 0
        $r.Text | Should -Match '(?m)^PASS +permissions +deploy scope +Owner'
    }
    It 'check apim' {
        $r = Invoke-Umbra @('check', 'apim')
        $r.Code | Should -Be 0
        $r.Text | Should -Match '(?m)^PASS +apim +identity'
        $r.Text | Should -Match 'customer-llm'
    }
    It 'check foundry -Name my-foundry -ResourceGroup rg-ai-prod' {
        $r = Invoke-Umbra @('check', 'foundry', '-Name', 'my-foundry', '-ResourceGroup', 'rg-ai-prod')
        $r.Code | Should -Be 0
        $r.Text | Should -Match '(?m)^PASS +foundry +deployment gpt-4o-prod'
        $r.Text | Should -Match '150 \(150000 TPM\)'
    }
    It 'check foundry with kebab-case flags' {
        (Invoke-Umbra @('check', 'foundry', '--name', 'my-foundry', '--rg', 'rg-ai-prod')).Code | Should -Be 0
    }
    It 'check quota' {
        $r = Invoke-Umbra @('check', 'quota', '--region', 'swedencentral', '--filter', 'gpt-4.1')
        $r.Code | Should -Be 0
        $r.Text | Should -Match 'GlobalStandard 50/500'
    }
    It 'check provider <P>' -ForEach @(@{ P = 'fireworks' }, @{ P = 'baseten' }, @{ P = 'selfhosted' }) {
        $r = Invoke-Umbra @('check', 'provider', '-Provider', $P)
        $r.Code | Should -Be 0
        $r.Text | Should -Not -Match 'bt-test-key-123456'
    }
    It 'sums requested capacity per pool and fails when it exceeds free quota' {
        $cfg = Copy-Config 'config/umbra.config.yaml' 'quota.yaml'
        (Invoke-Umbra @('candidates', 'add', '-Config', $cfg, '-Id', 'nano', '-Type', 'foundry', '-Deployment', 'gpt-4.1-nano-umbra',
            '-ModelName', 'gpt-4.1-nano', '-Create', '-Sku', 'GlobalStandard', '-Capacity', '150', '-InputPrice', '0.1', '-OutputPrice', '0.4')).Code | Should -Be 0
        $r = Invoke-Umbra @('check', 'quota', '-Config', $cfg, '-Region', 'swedencentral', '-Brief')
        $r.Code | Should -Be 0
        $r.Text | Should -Match 'pool OpenAI.GlobalStandard.gpt-4.1-nano +requested 150 <= free 200'
        [IO.File]::WriteAllText($cfg, [IO.File]::ReadAllText($cfg).Replace('capacity: 150', 'capacity: 300'))
        (Invoke-Umbra @('check', 'quota', '-Config', $cfg, '-Region', 'swedencentral', '-Brief')).Code | Should -Be 1
    }
}

Describe 'preflight' {
    It 'is READY with the fixtures and writes a report' {
        $r = Invoke-Umbra @('preflight')
        $r.Code | Should -Be 0
        $r.Text | Should -Match 'Verdict: READY'
        $report = Get-ChildItem -Path $env:UMBRA_REPORTS_DIR -Filter 'preflight-*.json' | Sort-Object LastWriteTime | Select-Object -Last 1
        $report.Name | Should -Match '^preflight-\d{4}-\d{2}-\d{2}-\d{6}\.json$'
        $doc = Get-Content -LiteralPath $report.FullName -Raw | ConvertFrom-Json
        $doc.verdict | Should -Be 'READY'
        $doc.subscription | Should -Be 'Contoso Dev (00000000-0000-0000-0000-000000000000)'
        @($doc.checks).Count | Should -BeGreaterThan 10
        @($doc.tables).Count | Should -BeGreaterThan 3
    }
    It 'is NOT READY without permissions' {
        $r = Invoke-Umbra @('preflight', '--no-report') @{ AZ_STUB_SCENARIO = 'noperm' }
        $r.Code | Should -Be 1
        $r.Text | Should -Match 'Verdict: NOT READY'
    }
}

Describe 'providers' {
    It 'provider models --provider baseten --region northeurope (kebab-case through umbra.ps1)' {
        $r = Invoke-Umbra @('provider', 'models', '--provider', 'baseten', '--region', 'northeurope')
        $r.Code | Should -Be 0
        $r.Text | Should -Match 'northeurope: N/A \(not exposed by provider\)'
        $r.Text | Should -Match 'deepseek-ai/DeepSeek-V3-0324'
    }
    It 'provider models -Provider baseten -Region northeurope (PascalCase)' {
        (Invoke-Umbra @('provider', 'models', '-Provider', 'baseten', '-Region', 'northeurope')).Code | Should -Be 0
    }
    It 'provider register --provider fireworks stores the key without printing it' {
        $r = Invoke-Umbra @('provider', 'register', '--provider', 'fireworks') @{ FIREWORKS_API_KEY = 'fw-secret-value-0001' }
        $r.Code | Should -Be 0
        $r.Text | Should -Match 'stored in kv-umbra-test'
        $r.Text | Should -Not -Match 'fw-secret-value-0001'
        Get-Content -LiteralPath $env:AZ_STUB_LOG -Raw | Should -Not -Match 'fw-secret-value-0001'
    }
}

Describe 'candidates' {
    It 'add + remove round-trip keeps the file byte-identical' {
        $cfg = Copy-Config 'config/umbra.config.example.yaml' 'cand.yaml'
        (Invoke-Umbra @('candidates', 'add', '--config', $cfg, '--id', 'fw-qwen', '--type', 'fireworks', '--model', 'accounts/fireworks/models/qwen3-235b-a22b',
            '--input-price', '0.22', '--output-price', '0.88')).Code | Should -Be 0
        (Invoke-Umbra @('candidates', 'add', '--config', $cfg, '--id', 'fw-qwen', '--type', 'fireworks', '--model', 'x')).Code | Should -Be 1
        (Invoke-Umbra @('candidates', 'list', '--config', $cfg)).Text | Should -Match 'qwen3-235b-a22b'
        (Invoke-Umbra @('candidates', 'remove', '--config', $cfg, '--id', 'fw-qwen')).Code | Should -Be 0
        [IO.File]::ReadAllText($cfg) | Should -BeExactly ([IO.File]::ReadAllText((Join-Path $script:Root 'config/umbra.config.example.yaml')))
    }
    It 'tests a Foundry candidate' {
        $r = Invoke-Umbra @('candidates', 'test', '-Id', 'foundry-mini')
        $r.Code | Should -Be 0
        $r.Text | Should -Match '12 prompt \+ 14 completion tokens, cost 0.000027 USD'
    }
}

Describe 'policy render' {
    It 'renders well-formed XML in <Mode> mode' -ForEach @(@{ Mode = 'eventhub' }, @{ Mode = 'apim-fanout' }) {
        $dir = Join-Path $script:Out "pol-$Mode"
        (Invoke-Umbra @('policy', 'render', '--mode', $Mode, '--out', $dir)).Code | Should -Be 0
        Import-Module (Join-Path $script:Root 'scripts/pwsh/lib/Common.psm1') -Force
        foreach ($f in Get-ChildItem -Path $dir -Filter '*.xml') {
            $text = Get-Content -LiteralPath $f.FullName -Raw
            $text | Should -Not -Match '__(CANDIDATE_CALLS|AUTH_CHOOSE|PRODUCTION_BACKEND_ID|CANDIDATE_ID|MODEL|TIMEOUT|OVERRIDES_B64)__'
            { [xml](Remove-UmbraXmlExpression $text) } | Should -Not -Throw
        }
    }
}

Describe 'env / evaluate / deploy' {
    It 'writes .umbra/env and .umbra/env.ps1 and masks the key' {
        $r = Invoke-Umbra @('env', '--outputs', (Join-Path $script:Fix 'tf-outputs.json'))
        $r.Code | Should -Be 0
        $r.Text | Should -Not -Match 'apim-test-key-0123456789'
        $envPs = Get-Content -LiteralPath (Join-Path $env:UMBRA_STATE_DIR 'env.ps1') -Raw
        $envPs | Should -Match "\`$env:UMBRA_GATEWAY_URL = 'https://apim-contoso.azure-api.net'"
        $envPs | Should -Match "\`$env:UMBRA_ENDPOINT = 'https://apim-contoso.azure-api.net/umbra/openai'"
        $envPs | Should -Match "\`$env:UMBRA_RESULTS_CONTAINER = 'captures'"
        $envPs | Should -Match "\`$env:UMBRA_SCOREBOARD_ACCOUNT = 'stumbraweb01'"
        $envPs | Should -Match "\`$env:UMBRA_APIM_SUBSCRIPTION = 'umbra-clients'"
        Get-Content -LiteralPath $env:AZ_STUB_LOG -Raw | Should -Match 'service/apim-contoso/subscriptions/umbra-clients/listSecrets'
    }
    It 'evaluate --dry-run prints the commands' {
        $r = Invoke-Umbra @('evaluate', '--dry-run', '--run-id', 'r1', '--publish')
        $r.Code | Should -Be 0
        $r.Text | Should -Match 'download-batch --auth-mode login'
        $r.Text | Should -Match "--account-name stumbraweb01 --container-name '\$web'"
    }
    It 'demo --dry-run runs the real Python emulator and evaluator' -Skip:(-not (Get-Command python3 -CommandType Application -ErrorAction SilentlyContinue)) {
        $cfg = Join-Path $script:Out 'demo-real.yaml'
        $t = [IO.File]::ReadAllText((Join-Path $script:Root 'config/umbra.config.yaml'))
        $t = $t.Replace('output_dir: results', "output_dir: $(Join-Path $script:Out 'results-real')").Replace('monthly_requests: auto', 'monthly_requests: 1500000')
        [IO.File]::WriteAllText($cfg, $t)
        $r = Invoke-Umbra @('demo', '--dry-run', '--run-id', 'real1', '--lang', 'python', '--config', $cfg)
        $r.Code | Should -Be 0
        $r.Text | Should -Match '--monthly-requests 1500000'
        foreach ($f in @('scoreboard.html', 'results.json')) { Join-Path $script:Out "results-real/real1/$f" | Should -Exist }
        { Get-Content -LiteralPath (Join-Path $script:Out 'results-real/real1/results.json') -Raw | ConvertFrom-Json } | Should -Not -Throw
    }
    It 'deploy without terraform returns 2' -Skip:([bool](Get-Command terraform -ErrorAction SilentlyContinue)) {
        (Invoke-Umbra @('deploy', '--plan-only')).Code | Should -Be 2
    }
}

Describe 'Bash / PowerShell output parity' -Skip:(-not (Get-Command bash -CommandType Application -ErrorAction SilentlyContinue) -or $IsWindows) {
    It 'produces the same output for <Cmd>' -ForEach @(
        @{ Cmd = 'config validate' }, @{ Cmd = 'check apim' }, @{ Cmd = 'check foundry' }, @{ Cmd = 'check permissions' },
        @{ Cmd = 'candidates list' }, @{ Cmd = 'provider models --provider baseten --region northeurope' },
        @{ Cmd = 'check foundry --output json' }, @{ Cmd = 'policy render --mode apim-fanout' }
    ) {
        $a = @($Cmd.Split(' '))
        $ps = Invoke-Umbra $a
        $sh = & bash (Join-Path $script:Root 'umbra.sh') @a 2>&1
        $norm = { param($t) ($t -replace '"timestamp": "[^"]*"', '"timestamp": "-"').TrimEnd() }
        (& $norm $ps.Text) | Should -BeExactly (& $norm (([string[]]@($sh | ForEach-Object { [string]$_ })) -join "`n"))
        $ps.Code | Should -Be $LASTEXITCODE
    }
}
