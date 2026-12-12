#Requires -Version 7.0
<#
.SYNOPSIS
    UMBRA operator CLI - shared PowerShell module (mirror of scripts/bash/lib/common.sh).
.DESCRIPTION
    Colours, logging, result collection (PASS/WARN/FAIL/INFO), table / JSON / records rendering, Azure CLI
    wrappers with error capture, a YAML-subset parser (same flattened keys as the Bash parser), config getters,
    candidate helpers, Key Vault helpers, the model-catalog check shared by `check foundry` / `check quota`,
    policy XML helpers and runtime helpers. Requires PowerShell 7 and the Azure CLI. No Python, no Node.
    Output goes straight to the process stdout / stderr ([Console]) so it is identical to the Bash scripts and
    is captured by redirection. Functions never call `exit`: scripts end with `exit (Complete-UmbraCommand)`.
#>
Set-StrictMode -Version Latest

$script:UmbraVersion = '1.0.0'
$script:Root = if ($env:UMBRA_ROOT) { $env:UMBRA_ROOT } else { [IO.Path]::GetFullPath((Join-Path $PSScriptRoot '../../..')) }
$script:StateDir = if ($env:UMBRA_STATE_DIR) { $env:UMBRA_STATE_DIR } else { Join-Path $script:Root '.umbra' }
$script:ReportsDir = if ($env:UMBRA_REPORTS_DIR) { $env:UMBRA_REPORTS_DIR } else { Join-Path $script:Root 'reports' }
$script:TmpDir = Join-Path $script:StateDir 'tmp'
$script:TfDir = Join-Path $script:Root 'infra/terraform'
$script:Invariant = [System.Globalization.CultureInfo]::InvariantCulture
$script:US = [string][char]0x1f
$script:RS = [string][char]0x1e
$script:EuRegions = @('northeurope', 'westeurope', 'swedencentral', 'swedensouth', 'francecentral', 'francesouth',
    'germanywestcentral', 'germanynorth', 'italynorth', 'polandcentral', 'spaincentral', 'norwayeast', 'norwaywest',
    'switzerlandnorth', 'switzerlandwest', 'belgiumcentral', 'austriaeast', 'denmarkeast')
$script:UsRegions = @('eastus', 'eastus2', 'westus', 'westus2', 'westus3', 'centralus', 'northcentralus',
    'southcentralus', 'westcentralus')

function Reset-UmbraState {
    $script:Output = 'table'
    $script:ConfigPath = ''
    $script:Command = 'umbra'
    $script:Timestamp = ''
    $script:PrereqFailed = $false
    $script:Results = [System.Collections.Generic.List[object]]::new()
    $script:Tables = [System.Collections.Generic.List[object]]::new()
    $script:TablesFlushed = 0
    $script:Extra = [ordered]@{}
    $script:Colors = @{ PASS = ''; WARN = ''; FAIL = ''; INFO = ''; Bold = ''; Reset = '' }
    $script:ErrColors = @{ Err = ''; Warn = ''; Info = ''; Reset = '' }
    $script:Az = [pscustomobject]@{ LoggedIn = $false; SubscriptionId = ''; SubscriptionName = ''; Tenant = ''; User = ''; UserType = ''; State = '' }
    $script:AccountLocations = @{}
    $script:Catalog = @{}
    $script:FeatureStates = [System.Collections.Generic.Dictionary[string, string]]::new()
    $script:TempFiles = [System.Collections.Generic.List[string]]::new()
    $script:LastAz = $null
    Reset-UmbraConfig
}

function Reset-UmbraConfig {
    $script:Cfg = [System.Collections.Generic.Dictionary[string, string]]::new()
    $script:CfgQ = [System.Collections.Generic.Dictionary[string, bool]]::new()
    $script:CfgKind = [System.Collections.Generic.Dictionary[string, string]]::new()
    $script:CfgLen = [System.Collections.Generic.Dictionary[string, int]]::new()
    $script:CfgChildren = [System.Collections.Generic.Dictionary[string, System.Collections.Generic.List[string]]]::new()
    $script:CfgKeys = [System.Collections.Generic.List[string]]::new()
    $script:YamlErrors = [System.Collections.Generic.List[string]]::new()
    $script:CfgKind['@'] = 'map'
}

Reset-UmbraState

# ------------------------------------------------------------------------------------------------------------------
# Paths, colours, logging
# ------------------------------------------------------------------------------------------------------------------
function Get-UmbraRoot { return $script:Root }
function Get-UmbraStateDir { return $script:StateDir }
function Get-UmbraReportsDir { return $script:ReportsDir }
function Get-UmbraTerraformDir { return $script:TfDir }
function Get-UmbraVersion { return $script:UmbraVersion }
function Get-UmbraOutputMode { return $script:Output }
function Get-UmbraConfigPath { return $script:ConfigPath }

function Initialize-UmbraColor {
    param([switch]$NoColor)
    $script:Colors = @{ PASS = ''; WARN = ''; FAIL = ''; INFO = ''; Bold = ''; Reset = '' }
    $script:ErrColors = @{ Err = ''; Warn = ''; Info = ''; Reset = '' }
    if ($NoColor -or $env:NO_COLOR -or $env:TERM -eq 'dumb') { return }
    $e = [char]27
    if (-not [Console]::IsOutputRedirected -and $script:Output -eq 'table') {
        $script:Colors = @{ PASS = "$e[32m"; WARN = "$e[33m"; FAIL = "$e[31m"; INFO = "$e[36m"; Bold = "$e[1m"; Reset = "$e[0m" }
    }
    if (-not [Console]::IsErrorRedirected) {
        $script:ErrColors = @{ Err = "$e[31m"; Warn = "$e[33m"; Info = "$e[2m"; Reset = "$e[0m" }
    }
}

function Write-UmbraOut {
    param([AllowEmptyString()][string]$Text = '')
    [Console]::Out.WriteLine($Text)
}

function Write-UmbraLog {
    param([ValidateSet('Info', 'Warn', 'Error')][string]$Level = 'Info', [AllowEmptyString()][string]$Message = '')
    switch ($Level) {
        'Error' { [Console]::Error.WriteLine("$($script:ErrColors.Err)error: $Message$($script:ErrColors.Reset)") }
        'Warn' { [Console]::Error.WriteLine("$($script:ErrColors.Warn)warning: $Message$($script:ErrColors.Reset)") }
        default { [Console]::Error.WriteLine("$($script:ErrColors.Info)$Message$($script:ErrColors.Reset)") }
    }
}

function Write-UmbraUsageError {
    param([string]$Message)
    Write-UmbraLog -Level Error -Message $Message
    [Console]::Error.WriteLine('Run with -Help for usage.')
}

# ------------------------------------------------------------------------------------------------------------------
# Command lifecycle
# ------------------------------------------------------------------------------------------------------------------
function Initialize-UmbraCommand {
    param(
        [Parameter(Mandatory)][string]$Command,
        [AllowEmptyString()][string]$Config = '',
        [ValidateSet('table', 'json', 'records')][string]$Output = 'table',
        [switch]$NoColor
    )
    Reset-UmbraState
    $script:Command = $Command
    $script:Output = $Output
    if (-not $Config) { $Config = if ($env:UMBRA_CONFIG) { $env:UMBRA_CONFIG } else { Join-Path $script:Root 'config/umbra.config.yaml' } }
    $script:ConfigPath = Resolve-UmbraPath -Path $Config
    $script:Timestamp = Get-UmbraTimestamp
    Initialize-UmbraColor -NoColor:$NoColor
}

function Resolve-UmbraPath {
    param([Parameter(Mandatory)][string]$Path)
    return [IO.Path]::GetFullPath($Path, (Get-Location).ProviderPath)
}

function Get-UmbraTimestamp { return [DateTime]::UtcNow.ToString("yyyy-MM-dd'T'HH:mm:ss'Z'", $script:Invariant) }

function Get-UmbraToday {
    if ($env:UMBRA_TODAY) { return $env:UMBRA_TODAY }
    return [DateTime]::UtcNow.ToString('yyyy-MM-dd', $script:Invariant)
}

function Add-UmbraDay {
    param([string]$Date, [int]$Days)
    try {
        return [DateTime]::ParseExact($Date, 'yyyy-MM-dd', $script:Invariant).AddDays($Days).ToString('yyyy-MM-dd', $script:Invariant)
    } catch { return '' }
}

# ------------------------------------------------------------------------------------------------------------------
# Text helpers
# ------------------------------------------------------------------------------------------------------------------
function ConvertTo-UmbraSanitized {
    param([AllowNull()][object]$Text)
    if ($null -eq $Text) { return '' }
    $s = [string]$Text
    return $s.Replace("`r", '').Replace("`n", ' ').Replace("`t", ' ').Replace($script:US, ' ').Replace($script:RS, ' ')
}

function ConvertTo-UmbraText {
    <# Normalises a value coming from az JSON / config to the text the Bash scripts see. #>
    param([AllowNull()][object]$Value)
    if ($null -eq $Value) { return '' }
    if ($Value -is [bool]) { if ($Value) { return 'true' } else { return 'false' } }
    # ConvertFrom-Json turns ISO-8601 strings into dates: give back the text az printed
    if ($Value -is [datetime]) {
        $d = if ($Value.Kind -eq [DateTimeKind]::Local) { $Value.ToUniversalTime() } else { $Value }
        return $d.ToString("yyyy-MM-dd'T'HH:mm:ss'Z'", $script:Invariant)
    }
    if ($Value -is [datetimeoffset]) { return $Value.UtcDateTime.ToString("yyyy-MM-dd'T'HH:mm:ss'Z'", $script:Invariant) }
    if ($Value -is [double] -or $Value -is [float] -or $Value -is [decimal] -or $Value -is [int] -or $Value -is [long]) {
        return Format-UmbraDouble -Value ([double]$Value)
    }
    $s = [string]$Value
    if ($s -eq 'None' -or $s -eq 'null') { return '' }
    return $s
}

function Format-UmbraDouble {
    param([double]$Value)
    if ($Value -eq [math]::Floor($Value) -and [math]::Abs($Value) -lt 1e15) { return $Value.ToString('0', $script:Invariant) }
    return $Value.ToString('G6', $script:Invariant)
}

function Format-UmbraNumber {
    <# fmt_num: 10.0 -> 10, None/null -> '' #>
    param([AllowNull()][object]$Value)
    $v = ConvertTo-UmbraText -Value $Value
    if ($v -match '^-?[0-9]+\.0+$') { $v = $v.Substring(0, $v.IndexOf('.')) }
    return $v
}

function Test-UmbraNumber { param([AllowNull()][string]$Value) return [bool]($Value -match '^-?[0-9]+(\.[0-9]+)?([eE][-+]?[0-9]+)?$') }
function Test-UmbraInteger { param([AllowNull()][string]$Value) return [bool]($Value -match '^-?[0-9]+$') }

function ConvertTo-UmbraDouble {
    param([AllowNull()][string]$Value)
    if (-not $Value) { return 0.0 }
    return [double]::Parse($Value, $script:Invariant)
}

function Test-UmbraLessOrEqual {
    param([string]$Left, [string]$Right)
    return (ConvertTo-UmbraDouble $Left) -le (ConvertTo-UmbraDouble $Right)
}

function Protect-UmbraSecret {
    <# never print a secret: only its length #>
    param([AllowEmptyString()][string]$Secret)
    return "masked, $($Secret.Length) chars"
}

function ConvertTo-UmbraJsonString {
    param([AllowNull()][AllowEmptyString()][string]$Text)
    if ($null -eq $Text) { $Text = '' }
    $s = $Text.Replace('\', '\\').Replace('"', '\"').Replace("`n", '\n').Replace("`r", '\r').Replace("`t", '\t')
    $s = $s.Replace([string][char]8, '\b').Replace([string][char]12, '\f').Replace([string][char]27, '\u001b')
    $s = $s.Replace($script:US, '\u001f').Replace($script:RS, '\u001e')
    return '"' + $s + '"'
}

function Get-UmbraJsonValue {
    <# json_get: dotted path (choices.0.message.content) -> scalar text or compact JSON; '' when absent #>
    param([AllowEmptyString()][string]$Json, [string]$Path)
    try { $node = $Json | ConvertFrom-Json -NoEnumerate -Depth 64 } catch { return '' }
    if ($Path) {
        foreach ($seg in $Path.Split('.')) {
            if ($null -eq $node) { return '' }
            if ($node -is [System.Collections.IList]) {
                if ($seg -notmatch '^[0-9]+$') { return '' }
                $i = [int]$seg
                if ($i -ge $node.Count) { return '' }
                $node = $node[$i]
            } elseif ($node -is [pscustomobject]) {
                $prop = $node.PSObject.Properties[$seg]
                if ($null -eq $prop) { return '' }
                $node = $prop.Value
            } else { return '' }
        }
    }
    if ($null -eq $node) { return '' }
    if ($node -is [pscustomobject] -or $node -is [System.Collections.IList]) { return (ConvertTo-Json -InputObject $node -Compress -Depth 64) }
    return ConvertTo-UmbraText -Value $node
}

# ------------------------------------------------------------------------------------------------------------------
# Results and tables (results print immediately; tables print at the next section or at the end)
# ------------------------------------------------------------------------------------------------------------------
function Add-UmbraResult {
    param(
        [Parameter(Mandatory, Position = 0)][ValidateSet('PASS', 'WARN', 'FAIL', 'INFO')][string]$Status,
        [Parameter(Mandatory, Position = 1)][string]$Area,
        [Parameter(Mandatory, Position = 2)][string]$Check,
        [Parameter(Position = 3)][AllowEmptyString()][string]$Detail = ''
    )
    $r = [pscustomobject]@{
        Status = $Status
        Area = ConvertTo-UmbraSanitized $Area
        Check = ConvertTo-UmbraSanitized $Check
        Detail = ConvertTo-UmbraSanitized $Detail
    }
    $script:Results.Add($r)
    switch ($script:Output) {
        'table' {
            $c = $script:Colors[$Status]
            [Console]::Out.WriteLine(('{0}{1}{2}  {3} {4} {5}' -f $c, $Status.PadRight(4), $script:Colors.Reset, $r.Area.PadRight(12), $r.Check.PadRight(30), $r.Detail))
        }
        'records' { [Console]::Out.WriteLine("R`t$Status`t$($r.Area)`t$($r.Check)`t$($r.Detail)") }
    }
}

function Add-UmbraTable {
    param([Parameter(Mandatory, Position = 0)][string]$Title, [Parameter(Mandatory, Position = 1)][string[]]$Header)
    $h = [string[]]@($Header | ForEach-Object { ConvertTo-UmbraSanitized $_ })
    $script:Tables.Add([pscustomobject]@{ Title = (ConvertTo-UmbraSanitized $Title); Header = $h; Rows = [System.Collections.Generic.List[string[]]]::new() })
}

function Add-UmbraTableRow {
    param([Parameter(Position = 0)][AllowEmptyCollection()][AllowNull()][object[]]$Cells = @())
    if ($script:Tables.Count -eq 0) { return }
    $row = [string[]]@(foreach ($c in $Cells) {
            $s = ConvertTo-UmbraSanitized $c
            if ($s -eq '') { '-' } else { $s }
        })
    $script:Tables[$script:Tables.Count - 1].Rows.Add($row)
}

function Get-UmbraLastTableRowCount {
    if ($script:Tables.Count -eq 0) { return 0 }
    return $script:Tables[$script:Tables.Count - 1].Rows.Count
}

function Write-UmbraTable {
    param([object]$Table)
    $hdr = $Table.Header
    $n = $hdr.Count
    $w = [int[]]::new($n)
    for ($k = 0; $k -lt $n; $k++) { $w[$k] = $hdr[$k].Length }
    foreach ($row in $Table.Rows) {
        for ($k = 0; $k -lt $n; $k++) {
            $cell = if ($k -lt $row.Count) { $row[$k] } else { '' }
            if ($cell.Length -gt $w[$k]) { $w[$k] = $cell.Length }
        }
    }
    $last = $n - 1
    [Console]::Out.WriteLine('')
    [Console]::Out.WriteLine("$($script:Colors.Bold)$($Table.Title)$($script:Colors.Reset)")
    $line = ''; $sep = ''
    for ($k = 0; $k -le $last; $k++) {
        $d = ''.PadRight($w[$k], '-')
        if ($k -lt $last) { $line += $hdr[$k].PadRight($w[$k]) + '  '; $sep += $d + '  ' } else { $line += $hdr[$k]; $sep += $d }
    }
    [Console]::Out.WriteLine($line)
    [Console]::Out.WriteLine($sep)
    if ($Table.Rows.Count -eq 0) { [Console]::Out.WriteLine('(none)') }
    foreach ($row in $Table.Rows) {
        $line = ''
        for ($k = 0; $k -le $last; $k++) {
            $cell = if ($k -lt $row.Count) { $row[$k] } else { '' }
            if ($k -lt $last) { $line += $cell.PadRight($w[$k]) + '  ' } else { $line += $cell }
        }
        [Console]::Out.WriteLine($line)
    }
}

function Write-UmbraPendingTable {
    while ($script:TablesFlushed -lt $script:Tables.Count) {
        $t = $script:Tables[$script:TablesFlushed]
        switch ($script:Output) {
            'table' { Write-UmbraTable -Table $t }
            'records' {
                [Console]::Out.WriteLine("T`t$($t.Title)`t$([string]::Join($script:US, $t.Header))")
                foreach ($r in $t.Rows) { [Console]::Out.WriteLine("W`t$([string]::Join($script:US, $r))") }
            }
        }
        $script:TablesFlushed++
    }
}

function Set-UmbraExtra {
    param([string]$Key, [AllowEmptyString()][string]$Value)
    $script:Extra[$Key] = $Value
    if ($script:Output -eq 'records') { [Console]::Out.WriteLine("X`t$Key`t$Value") }
}

function Write-UmbraSection {
    param([string]$Title)
    Write-UmbraPendingTable
    if ($script:Output -eq 'table') {
        [Console]::Out.WriteLine('')
        [Console]::Out.WriteLine("$($script:Colors.Bold)== $Title ==$($script:Colors.Reset)")
    }
}

function Get-UmbraStatusCount {
    param([string]$Status)
    return @($script:Results | Where-Object { $_.Status -eq $Status }).Count
}

function Get-UmbraResult { return , $script:Results }

function Get-UmbraExitCode {
    if ($script:PrereqFailed) { return 2 }
    if ((Get-UmbraStatusCount 'FAIL') -gt 0) { return 1 }
    return 0
}

function Set-UmbraPrerequisiteFailed { $script:PrereqFailed = $true }

function Get-UmbraJsonDocument {
    param([int]$ExitCode = 0)
    $np = Get-UmbraStatusCount 'PASS'; $nw = Get-UmbraStatusCount 'WARN'; $nf = Get-UmbraStatusCount 'FAIL'; $ni = Get-UmbraStatusCount 'INFO'
    $overall = 'PASS'
    if ($nw -gt 0) { $overall = 'WARN' }
    if ($nf -gt 0) { $overall = 'FAIL' }
    $sb = [System.Text.StringBuilder]::new()
    $j = { param($s) ConvertTo-UmbraJsonString $s }
    [void]$sb.Append("{`n")
    [void]$sb.Append("  `"command`": $(& $j $script:Command),`n")
    [void]$sb.Append("  `"timestamp`": $(& $j $script:Timestamp),`n")
    [void]$sb.Append("  `"config`": $(& $j $script:ConfigPath),`n")
    foreach ($k in $script:Extra.Keys) { [void]$sb.Append("  $(& $j $k): $(& $j $script:Extra[$k]),`n") }
    [void]$sb.Append("  `"status`": $(& $j $overall),`n")
    [void]$sb.Append("  `"exit_code`": $ExitCode,`n")
    [void]$sb.Append("  `"summary`": { `"pass`": $np, `"warn`": $nw, `"fail`": $nf, `"info`": $ni },`n")
    [void]$sb.Append('  "checks": [')
    $first = $true
    foreach ($r in $script:Results) {
        if (-not $first) { [void]$sb.Append(',') }
        $first = $false
        [void]$sb.Append("`n    { `"status`": $(& $j $r.Status), `"area`": $(& $j $r.Area), `"check`": $(& $j $r.Check), `"detail`": $(& $j $r.Detail) }")
    }
    if ($first) { [void]$sb.Append(']') } else { [void]$sb.Append("`n  ]") }
    [void]$sb.Append(",`n  `"tables`": [")
    $first = $true
    foreach ($t in $script:Tables) {
        if (-not $first) { [void]$sb.Append(',') }
        $first = $false
        $h = [string]::Join(', ', [string[]]@($t.Header | ForEach-Object { & $j $_ }))
        $rows = [string]::Join(', ', [string[]]@(foreach ($r in $t.Rows) {
                    $cells = for ($k = 0; $k -lt $t.Header.Count; $k++) { & $j $(if ($k -lt $r.Count) { $r[$k] } else { '' }) }
                    '[' + [string]::Join(', ', [string[]]@($cells)) + ']'
                }))
        [void]$sb.Append("`n    { `"title`": $(& $j $t.Title), `"header`": [$h], `"rows`": [$rows] }")
    }
    if ($first) { [void]$sb.Append(']') } else { [void]$sb.Append("`n  ]") }
    [void]$sb.Append("`n}`n")
    return $sb.ToString()
}

function Complete-UmbraCommand {
    <# Renders the summary / JSON / records end marker and returns the exit code (0 / 1 / 2). #>
    $code = Get-UmbraExitCode
    Write-UmbraPendingTable
    switch ($script:Output) {
        'table' {
            if ($script:Results.Count -gt 0) {
                [Console]::Out.WriteLine('')
                [Console]::Out.WriteLine(('{0}Summary:{1} {2} PASS, {3} WARN, {4} FAIL, {5} INFO' -f $script:Colors.Bold, $script:Colors.Reset,
                        (Get-UmbraStatusCount 'PASS'), (Get-UmbraStatusCount 'WARN'), (Get-UmbraStatusCount 'FAIL'), (Get-UmbraStatusCount 'INFO')))
            }
        }
        'json' { [Console]::Out.Write((Get-UmbraJsonDocument -ExitCode $code)) }
        'records' { [Console]::Out.WriteLine("E`t$code") }
    }
    Clear-UmbraTempFile
    return $code
}

function Add-UmbraPrerequisiteFailure {
    <# prereq_fail: records FAIL and marks exit code 2; caller then does: exit (Complete-UmbraCommand) #>
    param([string]$Check, [string]$Detail)
    Add-UmbraResult FAIL prereq $Check $Detail
    $script:PrereqFailed = $true
}

# ------------------------------------------------------------------------------------------------------------------
# Temporary files (never /tmp: .umbra/tmp with restrictive permissions)
# ------------------------------------------------------------------------------------------------------------------
function New-UmbraTempFile {
    [CmdletBinding(SupportsShouldProcess)]
    param([string]$Label = 'tmp')
    if (-not (Test-Path -LiteralPath $script:TmpDir)) {
        $null = New-Item -ItemType Directory -Path $script:TmpDir -Force
        if (-not $IsWindows) { try { [IO.File]::SetUnixFileMode($script:TmpDir, [IO.UnixFileMode]'UserRead, UserWrite, UserExecute') } catch { Write-Verbose 'chmod 700 not supported' } }
    }
    $path = Join-Path $script:TmpDir ('{0}.{1}.{2}' -f $Label, $PID, [Guid]::NewGuid().ToString('N').Substring(0, 8))
    if ($PSCmdlet.ShouldProcess($path, 'create')) {
        [IO.File]::WriteAllText($path, '')
        if (-not $IsWindows) { try { [IO.File]::SetUnixFileMode($path, [IO.UnixFileMode]'UserRead, UserWrite') } catch { Write-Verbose 'chmod 600 not supported' } }
        $script:TempFiles.Add($path)
    }
    return $path
}

function Clear-UmbraTempFile {
    foreach ($f in $script:TempFiles) { Remove-Item -LiteralPath $f -Force -ErrorAction SilentlyContinue }
    $script:TempFiles.Clear()
}

function Set-UmbraFilePrivate {
    [CmdletBinding(SupportsShouldProcess)]
    param([string]$Path)
    if ($IsWindows) { return }
    if ($PSCmdlet.ShouldProcess($Path, 'chmod 600')) {
        try { [IO.File]::SetUnixFileMode($Path, [IO.UnixFileMode]'UserRead, UserWrite') } catch { Write-Verbose 'chmod 600 not supported' }
    }
}

# ------------------------------------------------------------------------------------------------------------------
# Azure CLI wrappers
# ------------------------------------------------------------------------------------------------------------------
function Invoke-UmbraAz {
    <#
    .SYNOPSIS
        Runs az with --only-show-errors; returns { Ok, ExitCode, Text, ErrorText, Data } (Data = parsed JSON when the
        call used -o json). stderr is captured separately and never mixed with stdout.
    #>
    param([Parameter(Mandatory, Position = 0)][string[]]$Arguments)
    $errFile = New-UmbraTempFile -Label 'az-err'
    $ErrorActionPreference = 'Continue'
    $PSNativeCommandUseErrorActionPreference = $false
    $lines = & az @Arguments --only-show-errors 2> $errFile
    $code = $LASTEXITCODE
    $text = if ($null -eq $lines) { '' } else { ([string[]]@($lines) -join "`n") }
    $text = $text.Replace("`r", '')
    $errText = ''
    if (Test-Path -LiteralPath $errFile) { $errText = [IO.File]::ReadAllText($errFile); Remove-Item -LiteralPath $errFile -Force -ErrorAction SilentlyContinue }
    $data = $null
    $isJson = $false
    for ($i = 0; $i -lt $Arguments.Count - 1; $i++) { if (($Arguments[$i] -eq '-o' -or $Arguments[$i] -eq '--output') -and $Arguments[$i + 1] -eq 'json') { $isJson = $true } }
    if ($isJson -and $code -eq 0 -and $text.Trim()) {
        try { $data = $text | ConvertFrom-Json -NoEnumerate -Depth 64 } catch { $data = $null }
    }
    return [pscustomobject]@{ Ok = ($code -eq 0); ExitCode = $code; Text = $text; ErrorText = $errText; Data = $data }
}

function ConvertTo-UmbraList {
    <# JSON array of scalars (or a scalar) -> string[] of normalised text (az_lines equivalent) #>
    param([AllowNull()][object]$Data)
    $out = [System.Collections.Generic.List[string]]::new()
    if ($null -eq $Data) { return , $out.ToArray() }
    if ($Data -is [System.Collections.IList]) { foreach ($v in $Data) { $out.Add((ConvertTo-UmbraText $v)) } }
    else { $out.Add((ConvertTo-UmbraText $Data)) }
    return , $out.ToArray()
}

function ConvertTo-UmbraRow {
    <# JSON array of arrays -> List[string[]] (split_tsv equivalent) #>
    param([AllowNull()][object]$Data)
    $rows = [System.Collections.Generic.List[string[]]]::new()
    if ($null -eq $Data) { return , $rows }
    foreach ($r in @($Data)) {
        if ($r -is [System.Collections.IList]) {
            $rows.Add([string[]]@(foreach ($c in $r) { ConvertTo-UmbraText $c }))
        } else {
            $rows.Add([string[]]@(ConvertTo-UmbraText $r))
        }
    }
    return , $rows
}

function Get-UmbraCell {
    param([string[]]$Row, [int]$Index)
    if ($null -eq $Row -or $Index -ge $Row.Count) { return '' }
    return [string]$Row[$Index]
}

function Get-UmbraAzErrorSummary {
    param([object]$Result)
    $out = ''
    foreach ($l in ([string]$Result.ErrorText).Split("`n")) {
        $t = $l.Trim()
        if (-not $t) { continue }
        $out = if ($t.StartsWith('ERROR: ')) { $t.Substring(7) } else { $t }
        break
    }
    if (-not $out) { $out = "az exited with code $($Result.ExitCode)" }
    if ($out.Length -gt 220) { $out = $out.Substring(0, 217) + '...' }
    return $out
}

function Test-UmbraAzNotFound {
    param([object]$Result)
    return [bool]($Result.ErrorText -match '(ResourceNotFound|ResourceGroupNotFound|NotFound|was not found|could not be found|does not exist)')
}

function Get-UmbraHttpStatus {
    param([object]$Result)
    $e = [string]$Result.ErrorText
    if ($e -cmatch '(Unauthorized|401)') { return '401' }
    if ($e -cmatch '(Forbidden|403)') { return '403' }
    if ($e -cmatch '(Not Found|NotFound|404)') { return '404' }
    if ($e -cmatch '(Too Many Requests|429)') { return '429' }
    if ($e -cmatch '(Bad Request|400)') { return '400' }
    if ($e -cmatch '([5][0-9][0-9])') { return $Matches[1] }
    return '0'
}

function Test-UmbraAzCli {
    return [bool](Get-Command -Name az -CommandType Application, Function, Alias, ExternalScript -ErrorAction SilentlyContinue)
}

function Assert-UmbraAzCli {
    <# require_az_cli: $false (and FAIL prereq) when az is not installed #>
    if (Test-UmbraAzCli) { return $true }
    Add-UmbraPrerequisiteFailure 'azure-cli' 'Azure CLI (az) not found on PATH - install it: https://aka.ms/installazurecli'
    return $false
}

function Test-UmbraAzLogin {
    <# az_try_login: $true when signed in (account details stored, see Get-UmbraAzAccount) #>
    $r = Invoke-UmbraAz @('account', 'show', '--query', '[id, name, tenantId, user.name, user.type, state]', '-o', 'json')
    $script:LastAz = $r
    if (-not $r.Ok) { $script:Az.LoggedIn = $false; return $false }
    $l = ConvertTo-UmbraList $r.Data
    $script:Az = [pscustomobject]@{
        LoggedIn = $true
        SubscriptionId = (Get-UmbraCell $l 0); SubscriptionName = (Get-UmbraCell $l 1); Tenant = (Get-UmbraCell $l 2)
        User = (Get-UmbraCell $l 3); UserType = (Get-UmbraCell $l 4); State = (Get-UmbraCell $l 5)
    }
    return $true
}

function Get-UmbraAzAccount { return $script:Az }
function Get-UmbraLastAzResult { return $script:LastAz }

function Assert-UmbraAz {
    <# require_az: $false (FAIL prereq, exit code 2) when az is missing, not signed in or on the wrong subscription #>
    if (-not (Assert-UmbraAzCli)) { return $false }
    if (-not (Test-UmbraAzLogin)) {
        Add-UmbraPrerequisiteFailure 'az-login' "not signed in to the Azure CLI - run: az login ($(Get-UmbraAzErrorSummary $script:LastAz))"
        return $false
    }
    $want = Get-UmbraConfigValue 'umbra.subscription_id'
    if ($want -and $want -ne $script:Az.SubscriptionId) {
        Add-UmbraPrerequisiteFailure 'subscription' "active subscription $($script:Az.SubscriptionId) differs from umbra.subscription_id $want - run: az account set --subscription $want"
        return $false
    }
    return $true
}

# ------------------------------------------------------------------------------------------------------------------
# YAML subset parser (same algorithm and flattened keys as common.sh)
# ------------------------------------------------------------------------------------------------------------------
function Join-UmbraYamlPath { param([string]$Parent, [string]$Key) if ($Parent) { return "$Parent.$Key" } return $Key }

function Add-UmbraYamlChild {
    param([string]$Parent, [string]$Key)
    $p = if ($Parent) { $Parent } else { '@' }
    if ($p -ne '@' -and (-not $script:CfgKind.ContainsKey($p) -or $script:CfgKind[$p] -eq 'null')) { $script:CfgKind[$p] = 'map' }
    if (-not $script:CfgChildren.ContainsKey($p)) { $script:CfgChildren[$p] = [System.Collections.Generic.List[string]]::new() }
    if (-not $script:CfgChildren[$p].Contains($Key)) { $script:CfgChildren[$p].Add($Key) }
}

function Remove-UmbraYamlComment {
    param([string]$Text)
    if (-not $Text.Contains('#')) { return $Text }
    $q = ''; $prev = ' '
    for ($i = 0; $i -lt $Text.Length; $i++) {
        $c = [string]$Text[$i]
        if ($q) {
            if ($q -eq '"' -and $c -eq '\') { $i++; $prev = 'x'; continue }
            if ($c -eq $q) { $q = '' }
        } elseif (($c -eq '"' -or $c -eq "'") -and $prev -match '[\s:\[\{,-]') {
            $q = $c
        } elseif ($c -eq '#' -and $prev -match '\s') {
            return $Text.Substring(0, $i)
        }
        $prev = $c
    }
    return $Text
}

function ConvertFrom-UmbraYamlScalar {
    param([AllowEmptyString()][string]$Value)
    $v = $Value
    if ($v.Length -ge 2 -and $v[0] -eq '"' -and $v[$v.Length - 1] -eq '"') {
        $v = $v.Substring(1, $v.Length - 2)
        $sb = [System.Text.StringBuilder]::new()
        for ($i = 0; $i -lt $v.Length; $i++) {
            $c = $v[$i]
            if ($c -eq '\' -and ($i + 1) -lt $v.Length) {
                $i++; $c = $v[$i]
                switch -CaseSensitive ([string]$c) { 'n' { [void]$sb.Append("`n") } 't' { [void]$sb.Append("`t") } 'r' { [void]$sb.Append("`r") } default { [void]$sb.Append($c) } }
            } else { [void]$sb.Append($c) }
        }
        return [pscustomobject]@{ Value = $sb.ToString(); Quoted = $true }
    }
    if ($v.Length -ge 2 -and $v[0] -eq "'" -and $v[$v.Length - 1] -eq "'") {
        return [pscustomobject]@{ Value = $v.Substring(1, $v.Length - 2).Replace("''", "'"); Quoted = $true }
    }
    return [pscustomobject]@{ Value = $v; Quoted = $false }
}

function Set-UmbraYamlScalar {
    param([string]$Path, [AllowEmptyString()][string]$Raw)
    $u = ConvertFrom-UmbraYamlScalar $Raw
    if (-not $script:Cfg.ContainsKey($Path)) { $script:CfgKeys.Add($Path) }
    $script:Cfg[$Path] = $u.Value
    $script:CfgQ[$Path] = $u.Quoted
    $script:CfgKind[$Path] = 'scalar'
}

function Split-UmbraYamlKeyValue {
    param([string]$Text)
    $s = $Text
    if ($s.StartsWith('"') -or $s.StartsWith("'")) {
        $q = $s[0]; $rest = $s.Substring(1)
        $idx = $rest.IndexOf($q)
        if ($idx -lt 0) { return $null }
        $k = $rest.Substring(0, $idx); $rest = $rest.Substring($idx + 1)
        if (-not $rest.StartsWith(':')) { return $null }
        $rest = $rest.Substring(1)
        if ($rest.Length -gt 0 -and -not $rest.StartsWith(' ')) { return $null }
    } elseif ($s.StartsWith('{') -or $s.StartsWith('[')) {
        return $null
    } else {
        $i = $s.IndexOf(': ')
        if ($i -ge 0) { $k = $s.Substring(0, $i); $rest = $s.Substring($i + 2) }
        elseif ($s.EndsWith(':')) { $k = $s.Substring(0, $s.Length - 1); $rest = '' }
        else { return $null }
    }
    $k = $k.Trim()
    if (-not $k) { return $null }
    return [pscustomobject]@{ Key = $k; Value = $rest.Trim() }
}

function Skip-UmbraFlowSpace { while ($script:FP -lt $script:FS.Length -and [char]::IsWhiteSpace($script:FS[$script:FP])) { $script:FP++ } }

function Read-UmbraFlowScalar {
    param([string]$Stop)
    Skip-UmbraFlowSpace
    $start = $script:FP
    $c = if ($script:FP -lt $script:FS.Length) { [string]$script:FS[$script:FP] } else { '' }
    if ($c -eq '"' -or $c -eq "'") {
        $q = $c; $script:FP++
        while ($script:FP -lt $script:FS.Length) {
            $c = [string]$script:FS[$script:FP]
            if ($q -eq '"' -and $c -eq '\') { $script:FP += 2; continue }
            if ($c -eq $q) {
                if ($q -eq "'" -and ($script:FP + 1) -lt $script:FS.Length -and $script:FS[$script:FP + 1] -eq "'") { $script:FP += 2; continue }
                $script:FP++; break
            }
            $script:FP++
        }
        return $script:FS.Substring($start, [Math]::Min($script:FP, $script:FS.Length) - $start)
    }
    while ($script:FP -lt $script:FS.Length) {
        if ($Stop.Contains([string]$script:FS[$script:FP])) { break }
        $script:FP++
    }
    return $script:FS.Substring($start, $script:FP - $start).Trim()
}

function Read-UmbraFlowValue {
    param([string]$Path)
    Skip-UmbraFlowSpace
    $c = if ($script:FP -lt $script:FS.Length) { [string]$script:FS[$script:FP] } else { '' }
    if ($c -eq '{') {
        $script:FP++; $script:CfgKind[$Path] = 'map'
        while ($script:FP -lt $script:FS.Length) {
            Skip-UmbraFlowSpace
            if ($script:FP -lt $script:FS.Length -and $script:FS[$script:FP] -eq '}') { $script:FP++; return $true }
            $key = (ConvertFrom-UmbraYamlScalar (Read-UmbraFlowScalar ':,}')).Value
            Skip-UmbraFlowSpace
            if ($script:FP -ge $script:FS.Length -or $script:FS[$script:FP] -ne ':') { $script:YamlErrors.Add("flow map: expected ':' after '$key'"); return $false }
            $script:FP++
            Add-UmbraYamlChild $Path $key
            if (-not (Read-UmbraFlowValue (Join-UmbraYamlPath $Path $key))) { return $false }
            Skip-UmbraFlowSpace
            $c = if ($script:FP -lt $script:FS.Length) { [string]$script:FS[$script:FP] } else { '' }
            $script:FP++
            if ($c -eq ',') { continue }
            if ($c -eq '}') { return $true }
            $script:YamlErrors.Add("flow map: expected ',' or '}'"); return $false
        }
        $script:YamlErrors.Add("flow map: missing '}'"); return $false
    }
    if ($c -eq '[') {
        $script:FP++; $script:CfgKind[$Path] = 'list'
        if (-not $script:CfgLen.ContainsKey($Path)) { $script:CfgLen[$Path] = 0 }
        while ($script:FP -lt $script:FS.Length) {
            Skip-UmbraFlowSpace
            if ($script:FP -lt $script:FS.Length -and $script:FS[$script:FP] -eq ']') { $script:FP++; return $true }
            $idx = $script:CfgLen[$Path]; $script:CfgLen[$Path] = $idx + 1
            if (-not (Read-UmbraFlowValue "$Path.$idx")) { return $false }
            Skip-UmbraFlowSpace
            $c = if ($script:FP -lt $script:FS.Length) { [string]$script:FS[$script:FP] } else { '' }
            $script:FP++
            if ($c -eq ',') { continue }
            if ($c -eq ']') { return $true }
            $script:YamlErrors.Add("flow list: expected ',' or ']'"); return $false
        }
        $script:YamlErrors.Add("flow list: missing ']'"); return $false
    }
    Set-UmbraYamlScalar $Path (Read-UmbraFlowScalar ',]}')
    return $true
}

function Set-UmbraYamlValue {
    param([string]$Path, [string]$Value)
    if ($Value.StartsWith('{') -or $Value.StartsWith('[')) {
        $script:FS = $Value; $script:FP = 0
        if (-not (Read-UmbraFlowValue $Path)) { $script:YamlErrors.Add("line $($script:YLine): invalid flow collection for '$Path'") }
    } else {
        Set-UmbraYamlScalar $Path $Value
    }
}

function Pop-UmbraYamlFrame {
    param([int]$Indent)
    while ($script:YMin.Count -gt 1 -and $Indent -lt $script:YMin[$script:YMin.Count - 1]) {
        $script:YMin.RemoveAt($script:YMin.Count - 1)
        $script:YPath.RemoveAt($script:YPath.Count - 1)
    }
}

function Add-UmbraYamlKeyValue {
    param([int]$Indent, [string]$Parent, [string]$Key, [AllowEmptyString()][string]$Value)
    Add-UmbraYamlChild $Parent $Key
    $p = Join-UmbraYamlPath $Parent $Key
    if (-not $Value) {
        if (-not $script:CfgKind.ContainsKey($p)) { $script:CfgKind[$p] = 'null' }
        $script:YMin.Add($Indent + 1); $script:YPath.Add($p)
    } else {
        Set-UmbraYamlValue $p $Value
    }
}

function Read-UmbraYaml {
    <# yaml_load: parses a YAML-subset file into the module config state; $false when errors were found #>
    param([Parameter(Mandatory)][string]$Path)
    Reset-UmbraConfig
    $script:YMin = [System.Collections.Generic.List[int]]::new(); $script:YMin.Add(0)
    $script:YPath = [System.Collections.Generic.List[string]]::new(); $script:YPath.Add('')
    $script:YLine = 0
    foreach ($raw0 in [IO.File]::ReadAllLines($Path)) {
        $script:YLine++
        $raw = $raw0.TrimEnd("`r")
        if ($raw -match '^[ \t]*\t') { $script:YamlErrors.Add("line $($script:YLine): tab characters are not allowed in indentation"); continue }
        $line = (Remove-UmbraYamlComment $raw).TrimEnd()
        if ($line.Trim().Length -eq 0) { continue }
        if ($line -eq '---' -or $line -eq '...') { continue }
        $content = $line.TrimStart(' ')
        $indent = $line.Length - $content.Length
        if ($content -eq '-' -or $content.StartsWith('- ')) {
            Pop-UmbraYamlFrame ($indent + 1)
            $path = $script:YPath[$script:YPath.Count - 1]
            if (-not $path) { $script:YamlErrors.Add("line $($script:YLine): the document root must be a mapping"); continue }
            if ($script:CfgKind.ContainsKey($path) -and $script:CfgKind[$path] -eq 'map' -and $script:CfgChildren.ContainsKey($path) -and $script:CfgChildren[$path].Count -gt 0) {
                $script:YamlErrors.Add("line $($script:YLine): list item where a mapping key was expected"); continue
            }
            $script:CfgKind[$path] = 'list'
            $idx = if ($script:CfgLen.ContainsKey($path)) { $script:CfgLen[$path] } else { 0 }
            $script:CfgLen[$path] = $idx + 1
            $ip = "$path.$idx"
            $rest = $content.Substring(1)
            $rest2 = $rest.TrimStart(' ')
            $col = $indent + 1 + $rest.Length - $rest2.Length
            $kv = if ($rest2) { Split-UmbraYamlKeyValue $rest2 } else { $null }
            if (-not $rest2) {
                $script:CfgKind[$ip] = 'null'
                $script:YMin.Add($indent + 1); $script:YPath.Add($ip)
            } elseif ($null -ne $kv) {
                $script:CfgKind[$ip] = 'map'
                $script:YMin.Add($col); $script:YPath.Add($ip)
                Add-UmbraYamlKeyValue $col $ip $kv.Key $kv.Value
            } else {
                Set-UmbraYamlValue $ip $rest2
            }
        } else {
            Pop-UmbraYamlFrame $indent
            $path = $script:YPath[$script:YPath.Count - 1]
            $pk = if ($path) { $path } else { '@' }
            if ($script:CfgKind.ContainsKey($pk) -and $script:CfgKind[$pk] -eq 'list') {
                $script:YamlErrors.Add("line $($script:YLine): mapping key inside a list without '- '"); continue
            }
            $kv = Split-UmbraYamlKeyValue $content
            if ($null -eq $kv) { $script:YamlErrors.Add("line $($script:YLine): expected 'key: value' (got '$content')"); continue }
            Add-UmbraYamlKeyValue $indent $path $kv.Key $kv.Value
        }
    }
    return ($script:YamlErrors.Count -eq 0)
}

function Get-UmbraYamlError { return , $script:YamlErrors.ToArray() }
function Get-UmbraConfigKey { return , $script:CfgKeys.ToArray() }

# --- config getters ------------------------------------------------------------------------------------------------
function Get-UmbraConfigValue {
    param([Parameter(Mandatory, Position = 0)][string]$Key, [Parameter(Position = 1)][AllowEmptyString()][string]$Default = '')
    if ($Key -and $script:Cfg.ContainsKey($Key)) {
        $v = $script:Cfg[$Key]
        if (-not $script:CfgQ[$Key] -and ($v -eq 'null' -or $v -eq '~')) { $v = '' }
        if ($v) { return $v }
    }
    return $Default
}

function Get-UmbraConfigRaw {
    <# raw scalar (no default handling), $null when absent - used for values that may legitimately be blank #>
    param([string]$Key)
    if ($script:Cfg.ContainsKey($Key)) { return $script:Cfg[$Key] }
    return $null
}

function Test-UmbraConfigKey {
    param([string]$Key)
    return [bool]($Key -and ($script:Cfg.ContainsKey($Key) -or $script:CfgKind.ContainsKey($Key)))
}

function Get-UmbraConfigKind {
    param([AllowEmptyString()][string]$Key)
    $k = if ($Key) { $Key } else { '@' }
    if ($script:CfgKind.ContainsKey($k)) { return $script:CfgKind[$k] }
    return ''
}

function Get-UmbraConfigLength {
    param([string]$Key)
    if ($script:CfgLen.ContainsKey($Key)) { return $script:CfgLen[$Key] }
    return 0
}

function Get-UmbraConfigBool {
    param([Parameter(Mandatory, Position = 0)][string]$Key, [Parameter(Position = 1)][string]$Default = 'false')
    $v = (Get-UmbraConfigValue $Key $Default).ToLowerInvariant()
    if ($v -in @('true', 'yes', 'on', '1')) { return 'true' }
    return 'false'
}

function Get-UmbraConfigChild {
    param([AllowEmptyString()][string]$Key)
    $k = if ($Key) { $Key } else { '@' }
    if ($script:CfgChildren.ContainsKey($k)) { return , $script:CfgChildren[$k].ToArray() }
    return , [string[]]@()
}

function Get-UmbraConfigList {
    param([string]$Key)
    $n = Get-UmbraConfigLength $Key
    return , [string[]]@(for ($i = 0; $i -lt $n; $i++) { Get-UmbraConfigValue "$Key.$i" })
}

function ConvertTo-UmbraConfigJson {
    <# cfg_to_json: compact JSON of a config subtree (identical output to common.sh) #>
    param([string]$Path)
    $kind = Get-UmbraConfigKind $Path
    switch ($kind) {
        'map' {
            $parts = foreach ($k in (Get-UmbraConfigChild $Path)) { (ConvertTo-UmbraJsonString $k) + ':' + (ConvertTo-UmbraConfigJson "$Path.$k") }
            return '{' + [string]::Join(',', [string[]]@($parts)) + '}'
        }
        'list' {
            $n = Get-UmbraConfigLength $Path
            $parts = for ($i = 0; $i -lt $n; $i++) { ConvertTo-UmbraConfigJson "$Path.$i" }
            return '[' + [string]::Join(',', [string[]]@($parts)) + ']'
        }
        'scalar' {
            $v = $script:Cfg[$Path]
            if ($script:CfgQ[$Path]) { return ConvertTo-UmbraJsonString $v }
            if ($v -cmatch '^(true|false|null)$' -or (Test-UmbraNumber $v)) { return $v }
            if ($v -eq '~') { return 'null' }
            return ConvertTo-UmbraJsonString $v
        }
        default { return 'null' }
    }
}

function Import-UmbraConfig {
    <# cfg_load: $false (FAIL prereq -> exit 2) when the file is missing or cannot be parsed #>
    if (-not (Test-Path -LiteralPath $script:ConfigPath -PathType Leaf)) {
        Add-UmbraPrerequisiteFailure 'config' "configuration file not found: $($script:ConfigPath) (copy config/umbra.config.example.yaml)"
        return $false
    }
    if (-not (Read-UmbraYaml -Path $script:ConfigPath)) {
        foreach ($e in $script:YamlErrors) { Add-UmbraResult FAIL config 'yaml' $e }
        Add-UmbraPrerequisiteFailure 'config' "could not parse $($script:ConfigPath) (YAML subset: block maps/lists, flow {..} [..], quoted strings, comments)"
        return $false
    }
    return $true
}

# ------------------------------------------------------------------------------------------------------------------
# Candidate helpers
# ------------------------------------------------------------------------------------------------------------------
function Get-UmbraCandidateCount { return Get-UmbraConfigLength 'candidates' }

function Get-UmbraCandidateValue {
    param([Parameter(Mandatory, Position = 0)][int]$Index, [Parameter(Mandatory, Position = 1)][string]$Field, [Parameter(Position = 2)][AllowEmptyString()][string]$Default = '')
    return Get-UmbraConfigValue "candidates.$Index.$Field" $Default
}

function Find-UmbraCandidate {
    param([string]$Id)
    $n = Get-UmbraCandidateCount
    for ($i = 0; $i -lt $n; $i++) { if ((Get-UmbraCandidateValue $i 'id') -eq $Id) { return $i } }
    return -1
}

function Test-UmbraCandidateEnabled { param([int]$Index) return (Get-UmbraConfigBool "candidates.$Index.enabled" 'true') -eq 'true' }

# Candidate types: foundry | fireworks-foundry | baseten-foundry (Foundry deployments UMBRA can create),
# custom-foundry (existing Foundry deployment, or managed compute endpoint with base_url) and external.
$script:CandidateTypes = [string[]]@('foundry', 'fireworks-foundry', 'baseten-foundry', 'custom-foundry', 'external')
$script:FoundryProvisionedTypes = [string[]]@('foundry', 'fireworks-foundry', 'baseten-foundry')

function Get-UmbraCandidateTypeList { return , [string[]]$script:CandidateTypes }
function Get-UmbraProvisionedTypeList { return , [string[]]$script:FoundryProvisionedTypes }

function Test-UmbraCandidateProvisioned {
    param([int]$Index)
    return ($script:FoundryProvisionedTypes -ccontains (Get-UmbraCandidateValue $Index 'type'))
}

function Test-UmbraCandidateFoundry {
    <# called through a Foundry account (deployment name as model) #>
    param([int]$Index)
    if (Test-UmbraCandidateProvisioned $Index) { return $true }
    return ((Get-UmbraCandidateValue $Index 'type') -ceq 'custom-foundry' -and -not (Get-UmbraCandidateValue $Index 'base_url'))
}

function Get-UmbraCandidateAccount { param([int]$Index) return Get-UmbraCandidateValue $Index 'foundry_account_name' (Get-UmbraConfigValue 'production.foundry_account_name') }
function Get-UmbraCandidateResourceGroup { param([int]$Index) return Get-UmbraCandidateValue $Index 'foundry_resource_group' (Get-UmbraConfigValue 'production.foundry_resource_group') }
function Get-UmbraCandidateProject { param([int]$Index) return Get-UmbraCandidateValue $Index 'project_name' (Get-UmbraConfigValue 'production.project_name') }
function Get-UmbraCandidateLocation { param([int]$Index) return Get-UmbraCandidateValue $Index 'location' (Get-UmbraProductionLocation) }
function Get-UmbraProductionLocation { return Get-UmbraConfigValue 'production.location' (Get-UmbraConfigValue 'umbra.location') }

function Test-UmbraCandidateCreate {
    <# create: true (default) lets deploy create missing Foundry resources (provisioned types only) #>
    param([int]$Index)
    return ((Test-UmbraCandidateProvisioned $Index) -and (Get-UmbraConfigBool "candidates.$Index.create" 'true') -eq 'true')
}

function Get-UmbraCandidateFormat {
    <# catalog model format (model_format, else per type) #>
    param([int]$Index)
    $f = Get-UmbraCandidateValue $Index 'model_format'
    if ($f) { return $f }
    switch -CaseSensitive (Get-UmbraCandidateValue $Index 'type') {
        'fireworks-foundry' { return 'Fireworks' }
        'baseten-foundry' { return 'Baseten' }
        default { return 'OpenAI' }
    }
}

function Get-UmbraCandidateProvider {
    <# provider family: fireworks | baseten | external | foundry #>
    param([int]$Index)
    $u = (Get-UmbraCandidateValue $Index 'base_url').ToLowerInvariant()
    switch -CaseSensitive (Get-UmbraCandidateValue $Index 'type') {
        'fireworks-foundry' { return 'fireworks' }
        'baseten-foundry' { return 'baseten' }
        'external' {
            if ($u.Contains('fireworks.ai')) { return 'fireworks' }
            if ($u.Contains('baseten.co')) { return 'baseten' }
            return 'external'
        }
        default { return 'foundry' }
    }
}

function Get-UmbraCandidateSecret {
    <# Key Vault secret name holding the candidate's API key ('' = keyless / no auth); same rules as Terraform #>
    param([int]$Index)
    $auth = Get-UmbraCandidateValue $Index 'auth'
    if (Test-UmbraCandidateFoundry $Index) {
        if ($auth -ceq 'key') { return Get-UmbraCandidateValue $Index 'api_key_secret' "$(Get-UmbraCandidateValue $Index 'id')-api-key" }
        return ''
    }
    if ($auth -ceq 'none') { return '' }
    $s = ''
    if ((Get-UmbraConfigKind "candidates.$Index.auth") -eq 'map') {
        if ((Get-UmbraCandidateValue $Index 'auth.header').ToLowerInvariant() -eq 'none') { return '' }
        $s = Get-UmbraCandidateValue $Index 'auth.secret'
    }
    if (-not $s) { $s = Get-UmbraCandidateValue $Index 'api_key_secret' }
    if (-not $s) { $s = "$(Get-UmbraCandidateValue $Index 'id')-api-key" }
    return $s
}

function Get-UmbraCandidateAuthHeader {
    param([int]$Index)
    if ((Get-UmbraConfigKind "candidates.$Index.auth") -eq 'map') { return Get-UmbraCandidateValue $Index 'auth.header' 'Authorization' }
    return 'Authorization'
}

function Get-UmbraCandidateAuthPrefix {
    param([int]$Index)
    if ((Get-UmbraConfigKind "candidates.$Index.auth") -eq 'map') {
        $raw = Get-UmbraConfigRaw "candidates.$Index.auth.prefix"
        if ($null -ne $raw) { return $raw }
    }
    return 'Bearer '
}

function Get-UmbraCandidateModel {
    param([int]$Index)
    if (Test-UmbraCandidateFoundry $Index) { return Get-UmbraCandidateValue $Index 'deployment_name' (Get-UmbraCandidateValue $Index 'model') }
    return Get-UmbraCandidateValue $Index 'model'
}

function Get-UmbraProviderBaseUrl {
    param([string]$Provider)
    switch ($Provider) {
        'fireworks' { return 'https://api.fireworks.ai/inference/v1' }
        'baseten' { return 'https://inference.baseten.co/v1' }
        default { return '' }
    }
}

function Get-UmbraProviderKeyEnv {
    param([string]$Provider)
    switch ($Provider) {
        'fireworks' { return 'FIREWORKS_API_KEY' }
        'baseten' { return 'BASETEN_API_KEY' }
        'external' { return 'EXTERNAL_API_KEY' }
        default { return '' }
    }
}

function Get-UmbraProviderLabel {
    param([string]$Provider)
    switch -CaseSensitive ($Provider) {
        'fireworks' { return 'Fireworks' }
        'baseten' { return 'Baseten' }
        default { return $Provider }
    }
}

function Get-UmbraProviderFeature {
    <# subscription feature for <provider>-foundry #>
    param([string]$Provider)
    return "$(Get-UmbraProviderLabel $Provider).EnableDeploy"
}

function Get-UmbraEnvValue {
    param([string]$Name)
    if (-not $Name) { return '' }
    $v = [Environment]::GetEnvironmentVariable($Name)
    if ($null -eq $v) { return '' }
    return $v
}

function Get-UmbraPricingLabel {
    param([string]$Path)
    $cur = Get-UmbraConfigValue "$Path.pricing.currency" (Get-UmbraConfigValue 'production.pricing.currency' 'USD')
    $ph = Get-UmbraConfigValue "$Path.pricing.per_hour"
    if ($ph) { return "$ph $cur/hour" }
    $in = Get-UmbraConfigValue "$Path.pricing.input_per_1m"; $out = Get-UmbraConfigValue "$Path.pricing.output_per_1m"
    if (-not $in -and -not $out) { return 'unpriced' }
    if (-not $in) { $in = '0' }
    if (-not $out) { $out = '0' }
    return "in $in / out $out $cur per 1M"
}

# ------------------------------------------------------------------------------------------------------------------
# Terraform outputs and Key Vault
# ------------------------------------------------------------------------------------------------------------------
function Get-UmbraTerraformOutput {
    <# first non-empty value among the given output names in .umbra/outputs.json, '' otherwise #>
    param([Parameter(Mandatory)][string[]]$Name)
    $f = Join-Path $script:StateDir 'outputs.json'
    if (-not (Test-Path -LiteralPath $f)) { return '' }
    $body = [IO.File]::ReadAllText($f)
    foreach ($n in $Name) {
        $v = Get-UmbraJsonValue -Json $body -Path "$n.value"
        if ($v) { return $v }
    }
    return ''
}

function Resolve-UmbraVault {
    <# vault_resolve: --vault, UMBRA_KEYVAULT_NAME, .umbra/outputs.json, vault tagged umbra; $null when not found #>
    param([AllowEmptyString()][string]$Vault = '')
    if ($Vault) { return [pscustomobject]@{ Name = $Vault; Source = '--vault' } }
    if ($env:UMBRA_KEYVAULT_NAME) { return [pscustomobject]@{ Name = $env:UMBRA_KEYVAULT_NAME; Source = 'UMBRA_KEYVAULT_NAME' } }
    $v = Get-UmbraTerraformOutput -Name @('key_vault_name', 'keyvault_name', 'kv_name')
    if ($v) { return [pscustomobject]@{ Name = $v; Source = '.umbra/outputs.json' } }
    $r = Invoke-UmbraAz @('keyvault', 'list', '--query', "[?tags.umbra != null || tags.project == 'umbra'].name", '-o', 'json')
    if ($r.Ok) {
        $l = ConvertTo-UmbraList $r.Data
        if ($l.Count -gt 0 -and $l[0]) { return [pscustomobject]@{ Name = $l[0]; Source = 'tag umbra' } }
    }
    return $null
}

function Get-UmbraSecret {
    <# kv_secret_get: { Status = 0 ok | 1 not found | 2 other error; Value; Result } - the value is never printed #>
    param([string]$Vault, [string]$Name)
    $r = Invoke-UmbraAz @('keyvault', 'secret', 'show', '--vault-name', $Vault, '--name', $Name, '--query', 'value', '-o', 'json')
    if ($r.Ok) { return [pscustomobject]@{ Status = 0; Value = (ConvertTo-UmbraText $r.Data); Result = $r } }
    if ($r.ErrorText -match '(SecretNotFound|NotFound|not found)') { return [pscustomobject]@{ Status = 1; Value = ''; Result = $r } }
    return [pscustomobject]@{ Status = 2; Value = ''; Result = $r }
}

function Test-UmbraPlaceholderSecret {
    param([AllowEmptyString()][string]$Value)
    return (-not $Value -or $Value -eq 'REPLACE_ME' -or ($Value.StartsWith('<') -and $Value.EndsWith('>')) -or $Value -eq 'changeme')
}

function New-UmbraHeaderFile {
    <# headers_file: JSON headers file (mode 600, removed at the end) so secrets never appear on a command line #>
    param([AllowEmptyString()][string]$Name, [AllowEmptyString()][string]$Value)
    $f = New-UmbraTempFile -Label 'headers'
    if ($Name -and $Name.ToLowerInvariant() -ne 'none') {
        $json = '{' + (ConvertTo-UmbraJsonString $Name) + ': ' + (ConvertTo-UmbraJsonString $Value) + ', "Content-Type": "application/json"}'
    } else {
        $json = '{"Content-Type": "application/json"}'
    }
    [IO.File]::WriteAllText($f, $json)
    return $f
}

function Invoke-UmbraRestExternal {
    <# rest_external: az rest --skip-authorization-header with the credential in a temporary headers file #>
    param([string]$Method, [string]$Url, [AllowEmptyString()][string]$HeaderName, [AllowEmptyString()][string]$HeaderValue, [string[]]$Arguments = @())
    $h = New-UmbraHeaderFile -Name $HeaderName -Value $HeaderValue
    try {
        return Invoke-UmbraAz (@('rest', '--skip-authorization-header', '--method', $Method, '--url', $Url, '--headers', "@$h") + $Arguments)
    } finally {
        Remove-Item -LiteralPath $h -Force -ErrorAction SilentlyContinue
    }
}

# ------------------------------------------------------------------------------------------------------------------
# Regions, accounts, model catalog
# ------------------------------------------------------------------------------------------------------------------
function Test-UmbraEuRegion { param([string]$Region) return ($script:EuRegions -contains $Region.ToLowerInvariant()) }
function Test-UmbraUsRegion { param([string]$Region) return ($script:UsRegions -contains $Region.ToLowerInvariant()) }

function Get-UmbraAccountLocation {
    param([string]$Name, [string]$ResourceGroup)
    $key = "$Name|$ResourceGroup"
    if (-not $script:AccountLocations.ContainsKey($key)) {
        $r = Invoke-UmbraAz @('cognitiveservices', 'account', 'show', '-n', $Name, '-g', $ResourceGroup, '--query', 'location', '-o', 'json')
        $script:AccountLocations[$key] = if ($r.Ok) { ConvertTo-UmbraText $r.Data } else { '' }
    }
    return $script:AccountLocations[$key]
}

$script:CatalogQuery = "[].[model.format, model.name, model.version, model.lifecycleStatus, to_string(model.isDefaultVersion), to_string(model.deprecation.inference), join(',', not_null(model.skus[].name, ``[]``)), join(',', not_null(model.skus[].to_string(capacity.default), ``[]``)), join(',', not_null(model.skus[].to_string(capacity.maximum), ``[]``)), join(',', not_null(model.skus[].to_string(deprecationDate), ``[]``)), join(',', not_null(model.skus[].to_string(usageName), ``[]``))]"

function Get-UmbraCatalog {
    <# catalog_load: { Ok; Error; Rows } (rows of 11 text fields, see common.sh) - cached per region #>
    param([string]$Region)
    $r = $Region.ToLowerInvariant()
    if (-not $script:Catalog.ContainsKey($r)) {
        $res = Invoke-UmbraAz @('cognitiveservices', 'model', 'list', '-l', $r, '--query', $script:CatalogQuery, '-o', 'json')
        if ($res.Ok) {
            $script:Catalog[$r] = [pscustomobject]@{ Ok = $true; Error = ''; Rows = (ConvertTo-UmbraRow $res.Data) }
        } else {
            $script:Catalog[$r] = [pscustomobject]@{ Ok = $false; Error = (Get-UmbraAzErrorSummary $res); Rows = [System.Collections.Generic.List[string[]]]::new() }
        }
    }
    return $script:Catalog[$r]
}

function Get-UmbraListItem {
    param([AllowEmptyString()][string]$List, [int]$Index)
    $a = @(if ($List) { $List.Split(',') })
    if ($Index -ge $a.Count) { return '' }
    $v = $a[$Index]
    if ($v -eq 'null' -or $v -eq 'None') { return '' }
    return $v
}

function Find-UmbraListIndex {
    param([AllowEmptyString()][string]$List, [string]$Value)
    if (-not $List) { return -1 }
    $a = $List.Split(',')
    for ($i = 0; $i -lt $a.Count; $i++) { if ($a[$i].ToLowerInvariant() -eq $Value.ToLowerInvariant()) { return $i } }
    return -1
}

function Test-UmbraCatalogModel {
    <#
    .SYNOPSIS
        catalog_check - reference readiness rules, generalised: model in region catalog (format / version), SKU offered,
        retirement, capacity <= max, EU Data Boundary warning, DataZone US/EU-only.
        Returns { Blocking; Pool; Capacity; Version }.
    #>
    param([string]$Area, [string]$Label, [string]$Region, [string]$Model, [AllowEmptyString()][string]$Format = '',
        [AllowEmptyString()][string]$Version = '', [AllowEmptyString()][string]$Sku = '', [AllowEmptyString()][string]$Capacity = '', [switch]$Quiet)
    $region = $Region.ToLowerInvariant()
    if (-not $Sku) { $Sku = 'GlobalStandard' }
    $res = [pscustomobject]@{ Blocking = $true; Pool = ''; Capacity = $Capacity; Version = '' }
    $emit = { param($s, $c, $d) if (-not $Quiet) { Add-UmbraResult $s $Area $c $d } }
    $cat = Get-UmbraCatalog -Region $region
    if (-not $cat.Ok) {
        & $emit WARN "$Label catalog" "could not list the model catalog in ${region}: $($cat.Error)"
        return $res
    }
    $candRows = [System.Collections.Generic.List[string[]]]::new()
    $versions = [System.Collections.Generic.List[string]]::new()
    foreach ($row in $cat.Rows) {
        if ((Get-UmbraCell $row 1).ToLowerInvariant() -ne $Model.ToLowerInvariant()) { continue }
        if ($Format -and (Get-UmbraCell $row 0).ToLowerInvariant() -ne $Format.ToLowerInvariant()) { continue }
        $candRows.Add($row); $versions.Add((Get-UmbraCell $row 2))
    }
    if ($candRows.Count -eq 0) {
        $fmtNote = if ($Format) { " (format $Format)" } else { '' }
        & $emit FAIL "$Label model" "model '$Model'$fmtNote is not in the $region catalog (az cognitiveservices model list -l $region)"
        return $res
    }
    $best = $null; $bestv = ''
    foreach ($row in $candRows) {
        if ($Version) {
            if ((Get-UmbraCell $row 2) -eq $Version) { $best = $row; break }
        } else {
            if ((Get-UmbraCell $row 4).ToLowerInvariant() -eq 'true') { $best = $row; break }
            if (-not $bestv -or [string]::CompareOrdinal((Get-UmbraCell $row 2), $bestv) -gt 0) { $bestv = Get-UmbraCell $row 2; $best = $row }
        }
    }
    if ($null -eq $best) {
        & $emit FAIL "$Label version" "version $Version of '$Model' is not available in $region (available: $([string]::Join(', ', $versions)))"
        return $res
    }
    $fmt = Get-UmbraCell $best 0; $ver = Get-UmbraCell $best 2; $life = Get-UmbraCell $best 3; $mdep = Get-UmbraCell $best 5
    $skus = Get-UmbraCell $best 6; $defs = Get-UmbraCell $best 7; $maxs = Get-UmbraCell $best 8; $sdeps = Get-UmbraCell $best 9; $pools = Get-UmbraCell $best 10
    $res.Version = $ver
    $si = Find-UmbraListIndex $skus $Sku
    if ($si -lt 0) {
        $offered = if ($skus) { $skus } else { 'none' }
        & $emit FAIL "$Label sku" "SKU $Sku is not offered for $Model $ver in $region (offered: $offered)"
        return $res
    }
    $blocking = $false
    $def = Format-UmbraNumber (Get-UmbraListItem $defs $si); $max = Format-UmbraNumber (Get-UmbraListItem $maxs $si)
    $sdep = Get-UmbraListItem $sdeps $si
    if ($mdep -eq 'null') { $mdep = '' }
    $cap = if ($Capacity) { $Capacity } else { $def }
    $res.Capacity = $cap
    $res.Pool = Get-UmbraListItem $pools $si
    if (-not $res.Pool) { $res.Pool = "$fmt.$Sku.$Model" }
    $dep = if ($sdep) { $sdep } else { $mdep }
    if ($dep.Length -gt 10) { $dep = $dep.Substring(0, 10) }
    $today = Get-UmbraToday
    if ($dep) {
        $soon = Add-UmbraDay $today 90
        if ([string]::CompareOrdinal($dep, $today) -le 0) {
            & $emit FAIL "$Label retirement" "$Model $ver ($Sku) retired on $dep"
            $blocking = $true
        } elseif ($soon -and [string]::CompareOrdinal($dep, $soon) -le 0) {
            & $emit WARN "$Label retirement" "$Model $ver ($Sku) retires on $dep (within 90 days)"
        }
    }
    if ($cap -and $max -and -not (Test-UmbraLessOrEqual $cap $max)) {
        & $emit FAIL "$Label capacity" "requested capacity $cap exceeds the maximum $max for $Sku in $region"
        $blocking = $true
    }
    if (-not $blocking) {
        $capText = if ($cap) { $cap } else { 'default' }
        $maxText = if ($max) { $max } else { 'n/a' }
        $lifeText = if ($life) { " [$life]" } else { '' }
        & $emit PASS "$Label catalog" "$Model $ver ($fmt) $Sku capacity $capText (max $maxText) available in $region$lifeText"
    }
    $isFw = ($fmt.ToLowerInvariant() -eq 'fireworks' -or $Model.StartsWith('FW-') -or $Model.StartsWith('fw-'))
    if (Test-UmbraEuRegion $region) {
        if ($isFw) {
            & $emit WARN "$Label data boundary" "Fireworks models on Foundry are excluded from the EU Data Boundary ($region)"
        } elseif ($Sku.StartsWith('Global')) {
            & $emit WARN "$Label data boundary" "$Sku may process data outside the EU Data Boundary - use DataZoneStandard or Standard to stay in the EU"
        }
    }
    if ($Sku.StartsWith('DataZone')) {
        if ($isFw -and -not (Test-UmbraUsRegion $region)) {
            & $emit FAIL "$Label data zone" "DataZone deployments of Fireworks models are US-only ($region is not a US region)"
            $blocking = $true
        } elseif (-not (Test-UmbraUsRegion $region) -and -not (Test-UmbraEuRegion $region)) {
            & $emit FAIL "$Label data zone" "DataZone SKUs exist only in US and EU data zones ($region)"
            $blocking = $true
        }
    }
    $res.Blocking = $blocking
    return $res
}

# ------------------------------------------------------------------------------------------------------------------
# Foundry provisioning (production type foundry, foundry / fireworks-foundry / baseten-foundry candidates and the
# judge type foundry)
# ------------------------------------------------------------------------------------------------------------------
function Get-UmbraJudgeAccount { return Get-UmbraConfigValue 'judge.foundry_account_name' (Get-UmbraConfigValue 'production.foundry_account_name') }
function Get-UmbraJudgeResourceGroup { return Get-UmbraConfigValue 'judge.foundry_resource_group' (Get-UmbraConfigValue 'production.foundry_resource_group') }

function Get-UmbraFoundryTarget {
    <#
    .SYNOPSIS
        foundry_targets_load: list (production, provisioned candidates, judge) of { Role; Address; ResourceGroup;
        Account; Project; Location; Deployment; Model; Format; Version; Sku; Capacity; Create ('true'|'false') }.
        Address = Terraform address of the deployment when UMBRA owns it.
    #>
    $targets = [System.Collections.Generic.List[object]]::new()
    if ((Get-UmbraConfigValue 'production.type' 'foundry') -ceq 'foundry') {
        $targets.Add([pscustomobject]@{
                Role = 'production'; Address = 'azurerm_cognitive_deployment.production[0]'
                ResourceGroup = (Get-UmbraConfigValue 'production.foundry_resource_group'); Account = (Get-UmbraConfigValue 'production.foundry_account_name')
                Project = (Get-UmbraConfigValue 'production.project_name'); Location = (Get-UmbraProductionLocation)
                Deployment = (Get-UmbraConfigValue 'production.deployment_name'); Model = (Get-UmbraConfigValue 'production.model_name')
                Format = (Get-UmbraConfigValue 'production.model_format' 'OpenAI'); Version = (Get-UmbraConfigValue 'production.model_version')
                Sku = (Get-UmbraConfigValue 'production.sku' 'GlobalStandard'); Capacity = (Get-UmbraConfigValue 'production.capacity' '1')
                Create = (Get-UmbraConfigBool 'production.create' 'true')
            })
    }
    $n = Get-UmbraCandidateCount
    for ($i = 0; $i -lt $n; $i++) {
        if (-not (Test-UmbraCandidateEnabled $i) -or -not (Test-UmbraCandidateProvisioned $i)) { continue }
        $id = Get-UmbraCandidateValue $i 'id'
        $targets.Add([pscustomobject]@{
                Role = "candidate $id"; Address = "module.candidates.azurerm_cognitive_deployment.candidate[`"$id`"]"
                ResourceGroup = (Get-UmbraCandidateResourceGroup $i); Account = (Get-UmbraCandidateAccount $i)
                Project = (Get-UmbraCandidateProject $i); Location = (Get-UmbraCandidateLocation $i)
                Deployment = (Get-UmbraCandidateValue $i 'deployment_name'); Model = (Get-UmbraCandidateValue $i 'model_name')
                Format = (Get-UmbraCandidateFormat $i); Version = (Get-UmbraCandidateValue $i 'model_version')
                Sku = (Get-UmbraCandidateValue $i 'sku' 'GlobalStandard'); Capacity = (Get-UmbraCandidateValue $i 'capacity' '50')
                Create = $(if (Test-UmbraCandidateCreate $i) { 'true' } else { 'false' })
            })
    }
    # Judge: skipped when it uses the same deployment as production or a candidate (that target covers it).
    if ((Get-UmbraConfigValue 'judge.type') -ceq 'foundry') {
        $jacct = Get-UmbraJudgeAccount; $jdep = Get-UmbraConfigValue 'judge.deployment_name'
        foreach ($t in $targets) { if ("$($t.Account)/$($t.Deployment)" -ceq "$jacct/$jdep") { return , $targets } }
        $targets.Add([pscustomobject]@{
                Role = 'judge'; Address = 'azurerm_cognitive_deployment.judge[0]'
                ResourceGroup = (Get-UmbraJudgeResourceGroup); Account = $jacct
                Project = (Get-UmbraConfigValue 'judge.project_name' (Get-UmbraConfigValue 'production.project_name'))
                Location = (Get-UmbraConfigValue 'judge.location' (Get-UmbraProductionLocation)); Deployment = $jdep
                Model = (Get-UmbraConfigValue 'judge.model_name' (Get-UmbraConfigValue 'judge.model' $jdep))
                Format = (Get-UmbraConfigValue 'judge.model_format' 'OpenAI'); Version = (Get-UmbraConfigValue 'judge.model_version')
                Sku = (Get-UmbraConfigValue 'judge.sku' 'GlobalStandard'); Capacity = (Get-UmbraConfigValue 'judge.capacity' '50')
                Create = (Get-UmbraConfigBool 'judge.create' 'true')
            })
    }
    return , $targets
}

function Get-UmbraFormatFeature {
    <# format_feature: subscription feature needed to deploy a model format on Foundry ('' = none) #>
    param([AllowEmptyString()][string]$Format)
    switch ($Format.ToLowerInvariant()) {
        'fireworks' { return 'Fireworks.EnableDeploy' }
        'baseten' { return 'Baseten.EnableDeploy' }
        default { return '' }
    }
}

function Test-UmbraFoundryFeature {
    <# foundry_feature_check: PASS when the feature is Registered ($true), FAIL otherwise ($false); state cached per feature #>
    param([string]$Area, [string]$Feature, [string]$Label)
    if (-not $script:FeatureStates.ContainsKey($Feature)) {
        $r = Invoke-UmbraAz @('feature', 'show', '--namespace', 'Microsoft.CognitiveServices', '--name', $Feature, '--query', 'properties.state', '-o', 'json')
        $script:FeatureStates[$Feature] = if ($r.Ok) { ConvertTo-UmbraText $r.Data } else { 'NotRegistered' }
    }
    $st = $script:FeatureStates[$Feature]
    $prov = $Feature.Split('.')[0].ToLowerInvariant()
    if ($st -ceq 'Registered') {
        Add-UmbraResult PASS $Area "feature $Feature" "Registered - needed by $Label"
        return $true
    }
    $stText = if ($st) { $st } else { 'NotRegistered' }
    Add-UmbraResult FAIL $Area "feature $Feature" "$stText - needed by ${Label}: ./umbra.sh provider register --provider $prov --wait"
    return $false
}

function Test-UmbraFoundryCreateAllowed {
    <# _fp_create_allowed: any target whose <Field> equals <Value> (and, when given, whose account is <Account>) has create: true #>
    param([object]$Targets, [string]$Field, [AllowEmptyString()][string]$Value, [AllowEmptyString()][string]$Account = '')
    foreach ($t in $Targets) {
        if ($t.$Field -ceq $Value -and $t.Create -eq 'true' -and (-not $Account -or $t.Account -ceq $Account)) { return $true }
    }
    return $false
}

function ConvertTo-UmbraJsonList {
    <# _fp_json_list: ["a", "b"] #>
    param([AllowNull()][AllowEmptyCollection()][string[]]$Item)
    if ($null -eq $Item) { $Item = @() }
    return '[' + [string]::Join(', ', [string[]]@(foreach ($x in $Item) { ConvertTo-UmbraJsonString $x })) + ']'
}

function Get-FpValue {
    param([System.Collections.Generic.Dictionary[string, string]]$Dict, [string]$Key)
    if ($Dict.ContainsKey($Key)) { return $Dict[$Key] }
    return ''
}

function Invoke-UmbraFoundryProvisionPlan {
    <#
    .SYNOPSIS
        foundry_provision_plan: checks every resource group, account, project and deployment of the Foundry targets.
        Existing ones are reused (Terraform only reads them), ones already in the Terraform state stay owned by UMBRA,
        missing ones are created by Terraform when their target has create: true (FAIL otherwise). Missing deployments
        are validated against the region's model catalog. Writes {"foundry_provision": {...}} to -Path (same text as
        common.sh). Returns { Ok; New } (New = resources to create now).
    #>
    param([Parameter(Mandatory)][string]$Path, [AllowEmptyString()][string]$State = '')
    $area = 'provision'
    $res = [pscustomobject]@{ Ok = $false; New = 0 }
    $targets = Get-UmbraFoundryTarget
    $inState = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    foreach ($l in ($State -split "`r?`n")) { if ($l) { $null = $inState.Add($l) } }

    $ok = $true
    foreach ($t in $targets) {
        if (-not $t.ResourceGroup -or -not $t.Account -or -not $t.Deployment -or -not $t.Model) {
            Add-UmbraResult FAIL $area $t.Role 'needs foundry_resource_group, foundry_account_name, deployment_name and model_name'
            $ok = $false
        }
    }
    if (-not $ok) { return $res }

    $new = 0
    $cRg = [System.Collections.Generic.List[string]]::new(); $cAcct = [System.Collections.Generic.List[string]]::new()
    $cProj = [System.Collections.Generic.List[string]]::new(); $cDep = [System.Collections.Generic.List[string]]::new()
    $vers = [System.Collections.Generic.List[string[]]]::new()
    $rgSt = [System.Collections.Generic.Dictionary[string, string]]::new(); $acctSt = [System.Collections.Generic.Dictionary[string, string]]::new()
    $acctLoc = [System.Collections.Generic.Dictionary[string, string]]::new(); $acctPm = [System.Collections.Generic.Dictionary[string, string]]::new()
    $projSt = [System.Collections.Generic.Dictionary[string, string]]::new(); $depSt = [System.Collections.Generic.Dictionary[string, string]]::new()
    $umbraRg = Get-UmbraConfigValue 'umbra.resource_group.name'
    $gone = @('create', 'missing', 'error')

    # resource groups -------------------------------------------------------------------------------------------
    foreach ($t in $targets) {
        $rg = $t.ResourceGroup
        if ($rgSt.ContainsKey($rg)) { continue }
        if ($rg -ceq $umbraRg) {
            $rgSt[$rg] = 'umbra'; Add-UmbraResult INFO $area "resource group $rg" 'UMBRA resource group (umbra.resource_group)'
            continue
        }
        if ($inState.Contains("azurerm_resource_group.foundry[`"$rg`"]")) {
            $rgSt[$rg] = 'managed'; $cRg.Add($rg); Add-UmbraResult INFO $area "resource group $rg" 'created by UMBRA (Terraform state) - kept'
            continue
        }
        $r = Invoke-UmbraAz @('group', 'exists', '-n', $rg, '-o', 'json')
        if (-not $r.Ok) {
            Add-UmbraResult FAIL $area "resource group $rg" "could not check: $(Get-UmbraAzErrorSummary $r)"; $ok = $false; $rgSt[$rg] = 'error'
        } elseif ((ConvertTo-UmbraText $r.Data).ToLowerInvariant() -eq 'true') {
            $rgSt[$rg] = 'existing'; Add-UmbraResult PASS $area "resource group $rg" 'exists - reused'
        } elseif (Test-UmbraFoundryCreateAllowed $targets 'ResourceGroup' $rg) {
            $rgSt[$rg] = 'create'; $cRg.Add($rg); $new++
            Add-UmbraResult INFO $area "resource group $rg" "missing - Terraform will create it in $($t.Location)"
        } else {
            $rgSt[$rg] = 'missing'; Add-UmbraResult FAIL $area "resource group $rg" 'not found and create: false - create it or set create: true'; $ok = $false
        }
    }

    # accounts --------------------------------------------------------------------------------------------------
    foreach ($t in $targets) {
        $acct = $t.Account; $rg = $t.ResourceGroup
        if ($acctSt.ContainsKey($acct)) { continue }
        if ($inState.Contains("azurerm_cognitive_account.foundry[`"$acct`"]")) {
            $acctSt[$acct] = 'managed'; $acctLoc[$acct] = $t.Location; $acctPm[$acct] = 'true'; $cAcct.Add($acct)
            Add-UmbraResult INFO $area "account $acct" 'created by UMBRA (Terraform state) - kept'
            continue
        }
        if ((Get-FpValue $rgSt $rg) -notin $gone) {
            $r = Invoke-UmbraAz @('cognitiveservices', 'account', 'show', '-n', $acct, '-g', $rg, '--query', '[location, to_string(properties.allowProjectManagement)]', '-o', 'json')
            if ($r.Ok) {
                $l = ConvertTo-UmbraList $r.Data
                $acctSt[$acct] = 'existing'; $acctLoc[$acct] = Get-UmbraCell $l 0; $acctPm[$acct] = (Get-UmbraCell $l 1).ToLowerInvariant()
                Add-UmbraResult PASS $area "account $acct" "exists in $rg ($($acctLoc[$acct])) - reused unchanged"
                continue
            }
            if (-not (Test-UmbraAzNotFound $r)) {
                Add-UmbraResult FAIL $area "account $acct" "could not read $acct in ${rg}: $(Get-UmbraAzErrorSummary $r)"; $ok = $false; $acctSt[$acct] = 'error'
                continue
            }
        }
        if (Test-UmbraFoundryCreateAllowed $targets 'Account' $acct) {
            $acctSt[$acct] = 'create'; $acctLoc[$acct] = $t.Location; $acctPm[$acct] = 'true'; $cAcct.Add($acct); $new++
            Add-UmbraResult INFO $area "account $acct" "missing - Terraform will create it in $rg ($($t.Location), kind AIServices, custom subdomain $acct)"
        } else {
            $acctSt[$acct] = 'missing'; Add-UmbraResult FAIL $area "account $acct" "not found in $rg and create: false - create it or set create: true"; $ok = $false
        }
    }

    # projects --------------------------------------------------------------------------------------------------
    foreach ($t in $targets) {
        $proj = $t.Project; $acct = $t.Account; $rg = $t.ResourceGroup
        if (-not $proj) { continue }
        $key = "$acct/$proj"
        if ($projSt.ContainsKey($key)) { continue }
        if ($inState.Contains("azurerm_cognitive_account_project.foundry[`"$key`"]")) {
            $projSt[$key] = 'managed'; $cProj.Add($key); Add-UmbraResult INFO $area "project $key" 'created by UMBRA (Terraform state) - kept'
            continue
        }
        if ((Get-FpValue $acctSt $acct) -notin $gone) {
            $r = Invoke-UmbraAz @('resource', 'show', '-g', $rg, '--namespace', 'Microsoft.CognitiveServices', '--parent', "accounts/$acct",
                '--resource-type', 'projects', '-n', $proj, '--query', 'id', '-o', 'json')
            if ($r.Ok) {
                $projSt[$key] = 'existing'; Add-UmbraResult PASS $area "project $key" 'exists - reused'
                continue
            }
            if (-not (Test-UmbraAzNotFound $r)) {
                Add-UmbraResult FAIL $area "project $key" "could not read: $(Get-UmbraAzErrorSummary $r)"; $ok = $false; $projSt[$key] = 'error'
                continue
            }
        }
        $projSt[$key] = 'missing'
        if (-not (Test-UmbraFoundryCreateAllowed $targets 'Project' $proj $acct)) {
            Add-UmbraResult FAIL $area "project $key" 'not found and create: false - create it, remove project_name or set create: true'; $ok = $false
        } elseif ((Get-FpValue $acctPm $acct) -ne 'true') {
            Add-UmbraResult FAIL $area "project $key" "missing, but account $acct does not allow projects (allowProjectManagement false) - enable it, use another account or remove project_name"; $ok = $false
        } else {
            $projSt[$key] = 'create'; $cProj.Add($key); $new++
            Add-UmbraResult INFO $area "project $key" 'missing - Terraform will create it'
        }
    }

    # deployments -----------------------------------------------------------------------------------------------
    foreach ($t in $targets) {
        $acct = $t.Account; $rg = $t.ResourceGroup; $dep = $t.Deployment; $key = "$acct/$dep"; $role = $t.Role
        if ($depSt.ContainsKey($key)) {
            Add-UmbraResult FAIL $area "deployment $key" "${role}: deployment already used by another model - deployment names must be distinct"; $ok = $false
            continue
        }
        if ($inState.Contains($t.Address)) {
            $depSt[$key] = 'managed'; $cDep.Add($key)
            if (-not $t.Version) {
                $r = Invoke-UmbraAz @('cognitiveservices', 'account', 'deployment', 'show', '-n', $acct, '-g', $rg, '--deployment-name', $dep,
                    '--query', 'properties.model.version', '-o', 'json')
                if ($r.Ok) {
                    $ver = ConvertTo-UmbraText $r.Data
                    if ($ver) { $vers.Add([string[]]@($key, $ver)) }
                }
            }
            Add-UmbraResult INFO $area "deployment $key" "${role}: created by UMBRA (Terraform state) - kept"
            continue
        }
        if ((Get-FpValue $acctSt $acct) -notin $gone) {
            $r = Invoke-UmbraAz @('cognitiveservices', 'account', 'deployment', 'show', '-n', $acct, '-g', $rg, '--deployment-name', $dep,
                '--query', 'properties.provisioningState', '-o', 'json')
            if ($r.Ok) {
                $depSt[$key] = 'existing'; $st = ConvertTo-UmbraText $r.Data
                if ($st -ceq 'Failed') {
                    Add-UmbraResult FAIL $area "deployment $key" "${role}: exists but provisioning state is Failed - fix or delete it (UMBRA never modifies existing deployments)"; $ok = $false
                } elseif ($st -and $st -cne 'Succeeded') {
                    Add-UmbraResult WARN $area "deployment $key" "${role}: exists, provisioning state $st - reused unchanged"
                } else {
                    Add-UmbraResult PASS $area "deployment $key" "${role}: exists - reused unchanged"
                }
                continue
            }
            if (-not (Test-UmbraAzNotFound $r)) {
                Add-UmbraResult FAIL $area "deployment $key" "${role}: could not read: $(Get-UmbraAzErrorSummary $r)"; $ok = $false; $depSt[$key] = 'error'
                continue
            }
        }
        $depSt[$key] = 'missing'
        if ($t.Create -ne 'true') {
            Add-UmbraResult FAIL $area "deployment $key" "${role}: not found and create: false - create it or set create: true"; $ok = $false
            continue
        }
        if (-not (Test-UmbraInteger $t.Capacity) -or -not (Test-UmbraLessOrEqual '1' $t.Capacity)) {
            Add-UmbraResult FAIL $area "deployment $key" "${role}: capacity must be an integer >= 1"; $ok = $false
            continue
        }
        $feat = Get-UmbraFormatFeature $t.Format
        if ($feat -and -not (Test-UmbraFoundryFeature -Area $area -Feature $feat -Label "$role ($key)")) {
            $ok = $false
            continue
        }
        $loc = Get-FpValue $acctLoc $acct
        if (-not $loc) { $loc = $t.Location }
        $cat = Test-UmbraCatalogModel -Area $area -Label "$role $dep" -Region $loc -Model $t.Model -Format $t.Format -Version $t.Version -Sku $t.Sku -Capacity $t.Capacity
        if ($cat.Blocking -or -not $cat.Version) {
            Add-UmbraResult FAIL $area "deployment $key" "${role}: cannot be created - resolve the catalog errors above"; $ok = $false
            continue
        }
        $depSt[$key] = 'create'; $cDep.Add($key); $new++
        if (-not $t.Version) { $vers.Add([string[]]@($key, $cat.Version)) }
        Add-UmbraResult INFO $area "deployment $key" "${role}: missing - Terraform will create $($t.Model) $($cat.Version) ($($t.Format)) $($t.Sku) capacity $($t.Capacity)"
    }

    $vjson = [string]::Join(', ', [string[]]@(foreach ($v in $vers) { (ConvertTo-UmbraJsonString $v[0]) + ': ' + (ConvertTo-UmbraJsonString $v[1]) }))
    $text = "{`n  `"foundry_provision`": {`n" +
    "    `"resource_groups`": $(ConvertTo-UmbraJsonList $cRg.ToArray()),`n" +
    "    `"accounts`": $(ConvertTo-UmbraJsonList $cAcct.ToArray()),`n" +
    "    `"projects`": $(ConvertTo-UmbraJsonList $cProj.ToArray()),`n" +
    "    `"deployments`": $(ConvertTo-UmbraJsonList $cDep.ToArray()),`n" +
    "    `"model_versions`": {$vjson}`n  }`n}`n"
    $dir = Split-Path -Parent $Path
    if ($dir -and -not (Test-Path -LiteralPath $dir)) { $null = New-Item -ItemType Directory -Path $dir -Force }
    [IO.File]::WriteAllText($Path, $text, [System.Text.UTF8Encoding]::new($false))
    if ($ok) {
        if ($new -gt 0) { Add-UmbraResult INFO $area 'summary' "$new Foundry resource(s) to create - written to $Path" }
        else { Add-UmbraResult PASS $area 'summary' "every Foundry resource exists - written to $Path" }
    }
    $res.Ok = $ok; $res.New = $new
    return $res
}

# ------------------------------------------------------------------------------------------------------------------
# Policy XML helpers (reference render_policies.py equivalent)
# ------------------------------------------------------------------------------------------------------------------
function Remove-UmbraXmlExpression {
    <# blanks APIM C# expressions @(...) / @{...} (not well-formed XML), like tests/policies/test_policies.py #>
    param([string]$Text)
    $sb = [System.Text.StringBuilder]::new()
    $i = 0
    while ($i -lt $Text.Length) {
        if ($Text[$i] -eq '@' -and ($i + 1) -lt $Text.Length -and ($Text[$i + 1] -eq '(' -or $Text[$i + 1] -eq '{')) {
            $open = $Text[$i + 1]
            $close = if ($open -eq '(') { ')' } else { '}' }
            $depth = 0; $j = $i + 1; $inStr = $false
            while ($j -lt $Text.Length) {
                $ch = $Text[$j]
                if ($inStr) {
                    if ($ch -eq '\') { $j += 2; continue }
                    if ($ch -eq '"') { $inStr = $false }
                } elseif ($ch -eq '"') { $inStr = $true }
                elseif ($ch -eq $open) { $depth++ }
                elseif ($ch -eq $close) { $depth--; if ($depth -eq 0) { break } }
                $j++
            }
            [void]$sb.Append('EXPR')
            $i = $j + 1
        } else {
            [void]$sb.Append($Text[$i])
            $i++
        }
    }
    return $sb.ToString()
}

function Remove-UmbraXmlComment {
    param([string]$Text)
    return [regex]::Replace($Text, '<!--[\s\S]*?-->', '')
}

function Test-UmbraXml {
    <# well-formedness of a policy once expressions are blanked: { Ok; Error } #>
    param([string]$Text)
    try {
        $doc = [System.Xml.XmlDocument]::new()
        $doc.LoadXml($Text)
        return [pscustomobject]@{ Ok = $true; Error = '' }
    } catch {
        $msg = $_.Exception.Message
        if ($null -ne $_.Exception.InnerException) { $msg = $_.Exception.InnerException.Message }
        return [pscustomobject]@{ Ok = $false; Error = $msg }
    }
}

function Get-UmbraBackendPolicyCount {
    <# max number of child elements inside any <backend> (APIM allows a single policy there) #>
    param([string]$Text)
    $t = Remove-UmbraXmlComment $Text
    $max = 0
    foreach ($m in [regex]::Matches($t, '<backend>([\s\S]*?)</backend>')) {
        $inner = $m.Groups[1].Value
        $depth = 0; $cnt = 0
        foreach ($tag in [regex]::Matches($inner, '<([^<>]*)>')) {
            $v = $tag.Groups[1].Value
            if ($v.StartsWith('/')) { $depth-- }
            elseif ($v.EndsWith('/')) { if ($depth -eq 0) { $cnt++ } }
            else { if ($depth -eq 0) { $cnt++ }; $depth++ }
        }
        if ($cnt -gt $max) { $max = $cnt }
    }
    return $max
}

# ------------------------------------------------------------------------------------------------------------------
# External tools (terraform, emulator, evaluator)
# ------------------------------------------------------------------------------------------------------------------
function Invoke-UmbraTool {
    <# run_cmd: runs a native command; its output goes to stdout in table mode, stderr otherwise. Returns the exit code. #>
    param([Parameter(Mandatory)][string[]]$Command)
    $exe = $Command[0]
    $rest = if ($Command.Count -gt 1) { $Command[1..($Command.Count - 1)] } else { @() }
    $ErrorActionPreference = 'Continue'
    $PSNativeCommandUseErrorActionPreference = $false
    if ($script:Output -eq 'table') {
        & $exe @rest 2>&1 | ForEach-Object { [Console]::Out.WriteLine([string]$_) }
    } else {
        & $exe @rest 2>&1 | ForEach-Object { [Console]::Error.WriteLine([string]$_) }
    }
    return $LASTEXITCODE
}

function Format-UmbraCommandLine {
    param([string[]]$Command)
    $parts = foreach ($a in $Command) {
        if ($a -match '^[A-Za-z0-9_./:=@,+-]+$') { $a } else { "'" + $a.Replace("'", "'\''") + "'" }
    }
    return [string]::Join(' ', [string[]]@($parts))
}

function Test-UmbraTerraform {
    <# require_terraform: $false (FAIL prereq) when terraform or the configuration is missing #>
    if (-not (Get-Command -Name terraform -CommandType Application -ErrorAction SilentlyContinue)) {
        Add-UmbraPrerequisiteFailure 'terraform' 'Terraform not found on PATH - install it: https://developer.hashicorp.com/terraform/install'
        return $false
    }
    if (-not (Get-ChildItem -Path $script:TfDir -Filter '*.tf' -ErrorAction SilentlyContinue)) {
        Add-UmbraPrerequisiteFailure 'terraform' "no Terraform configuration in $($script:TfDir)"
        return $false
    }
    return $true
}

function Get-UmbraRuntime {
    <# pick_runtime: { Lang; Python } or $null when the requested runtime is not available #>
    param([AllowEmptyString()][string]$Lang = '')
    $py = ''
    foreach ($c in @('python3', 'python')) {
        if (Get-Command -Name $c -CommandType Application, Function -ErrorAction SilentlyContinue) { $py = $c; break }
    }
    $hasDotnet = [bool](Get-Command -Name dotnet -CommandType Application, Function -ErrorAction SilentlyContinue)
    switch ($Lang.ToLowerInvariant()) {
        'python' { if ($py) { return [pscustomobject]@{ Lang = 'python'; Python = $py } } }
        'dotnet' { if ($hasDotnet) { return [pscustomobject]@{ Lang = 'dotnet'; Python = $py } } }
        '' {
            if ($py) { return [pscustomobject]@{ Lang = 'python'; Python = $py } }
            if ($hasDotnet) { return [pscustomobject]@{ Lang = 'dotnet'; Python = $py } }
        }
    }
    return $null
}

function Get-UmbraComponentCommand {
    <# component_cmd: command prefix for the emulator / evaluator (PYTHONPATH is set for Python) #>
    param([ValidateSet('emulator', 'evaluator')][string]$Component, [object]$Runtime)
    $sep = [IO.Path]::PathSeparator
    if ($Runtime.Lang -eq 'python') {
        $sub = if ($Component -eq 'emulator') { 'emulator/python/src' } else { 'evaluator/python/src' }
        $pp = Join-Path $script:Root $sub
        $env:PYTHONPATH = if ($env:PYTHONPATH) { "$pp$sep$($env:PYTHONPATH)" } else { $pp }
        $mod = if ($Component -eq 'emulator') { 'umbra_emulator' } else { 'umbra_evaluator' }
        return , [string[]]@($Runtime.Python, '-m', $mod)
    }
    if ($Component -eq 'emulator') {
        $proj = Join-Path $script:Root 'emulator/dotnet/src/Umbra.Emulator'
    } else {
        $proj = Join-Path $script:Root 'evaluator/dotnet/src/Umbra.Evaluator.Cli'
    }
    return , [string[]]@('dotnet', 'run', '--project', $proj, '--')
}

function Get-UmbraMonthlyRequestArgument {
    <# monthly_requests_arg: @('--monthly-requests', N) when evaluation.monthly_requests is numeric, else @() #>
    $m = Get-UmbraConfigValue 'evaluation.monthly_requests'
    if ($m -match '^[0-9]+$') { return , [string[]]@('--monthly-requests', $m) }
    return , [string[]]@()
}

function Import-UmbraEnvFile {
    <# load_env_file: loads .umbra/env (written by `umbra env`) into the process environment; $false when absent #>
    param([AllowEmptyString()][string]$Path = '')
    $f = if ($Path) { $Path } else { Join-Path $script:StateDir 'env' }
    if (-not (Test-Path -LiteralPath $f)) { return $false }
    foreach ($line in [IO.File]::ReadAllLines($f)) {
        if ($line -match "^export ([A-Za-z_][A-Za-z0-9_]*)='(.*)'$") {
            [Environment]::SetEnvironmentVariable($Matches[1], $Matches[2].Replace("'\''", "'"))
        }
    }
    return $true
}

Export-ModuleMember -Function *-Umbra*
