# Regression tests: profile generation & initialization order.
# Run from anywhere:  pwsh -File tests/ProfileOrder.Tests.ps1
$ErrorActionPreference = 'Stop'
$Root = Split-Path $PSScriptRoot -Parent

$failures = [System.Collections.Generic.List[string]]::new()
$script:passes = 0

function Check([string]$Name, [bool]$Condition, [string]$Detail) {
    if ($Condition) {
        $script:passes++
        Write-Host "  [PASS] $Name" -ForegroundColor Green
    } else {
        $script:failures.Add("$Name - $Detail")
        Write-Host "  [FAIL] $Name - $Detail" -ForegroundColor Red
    }
}

function New-SandboxHome {
    $dir = Join-Path ([System.IO.Path]::GetTempPath()) ('wt-tests-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
    New-Item -ItemType Directory -Path $dir -Force | Out-Null
    Set-Variable HOME $dir -Force
    $env:LOCALAPPDATA = $dir
    return $dir
}

Write-Host '== syntax checks =='
foreach ($f in @('install.ps1',
                 'pwsh\pwsh7.Microsoft.PowerShell_profile.ps1',
                 'pwsh\ps5.1.Microsoft.PowerShell_profile.ps1',
                 'pwsh\legacy.WindowsPowerShell.CurrentUserAllHosts.profile.ps1')) {
    $path = Join-Path $Root $f
    $errs = $null
    [System.Management.Automation.Language.Parser]::ParseFile($path, [ref]$null, [ref]$errs) | Out-Null
    Check "${f} parses cleanly" ($errs.Count -eq 0) "errors: $($errs -join '; ')"
}

Write-Host '== profile initialization order =='
foreach ($profile in @('pwsh7.Microsoft.PowerShell_profile.ps1', 'ps5.1.Microsoft.PowerShell_profile.ps1')) {
    $text = Get-Content -Raw (Join-Path $Root "pwsh\$profile")
    $posOmp = $text.IndexOf('oh-my-posh init')
    $posZoxide = $text.IndexOf('zoxide init')
    $posPsrl = $text.IndexOf('Import-Module PSReadLine')
    $posAtuin = $text.IndexOf('atuin init powershell')
    $atuinBlockStart = $text.LastIndexOf('if ($Host.Name -eq')

    $inOrder = ($posOmp -lt $posZoxide) -and ($posZoxide -lt $posPsrl) -and ($posPsrl -lt $atuinBlockStart)
    Check "${profile}: omp -> zoxide -> PSReadLine -> Atuin order" $inOrder "omp=$posOmp zoxide=$posZoxide psrl=$posPsrl atuinBlock=$atuinBlockStart"

    $posFastfetch = $text.IndexOf('# Launch fastfetch')
    $ffBefore = $posFastfetch -lt $posAtuin
    Check "${profile}: fastfetch step precedes Atuin" $ffBefore

    $atuinCount = [regex]::Matches($text, 'atuin init powershell').Count
    Check "${profile}: Atuin initializes exactly once" ($atuinCount -eq 1) "count=$atuinCount"

    $tail = $text.Substring($atuinBlockStart)
    $noPsrlAfter = ($tail -notmatch 'Import-Module PSReadLine') -and
                   ($tail -notmatch 'Remove-Module PSReadLine') -and
                   ($tail -notmatch 'Set-PSReadLineOption') -and
                   ($tail -notmatch 'Set-PSReadLineKeyHandler')
    Check "${profile}: no PSReadLine mutation after Atuin" $noPsrlAfter

    $guarded = ($tail -match 'ConsoleHost') -and ($tail -match 'IsOutputRedirected') -and ($tail -match 'Write-Warning')
    Check "${profile}: Atuin block is console-guarded with try/catch" $guarded

    $hasMinVer = $text -match 'MinimumVersion 2.2.0'
    Check "${profile}: PSReadLine >= 2.2 required (5.1-safe)" $hasMinVer
}

$legacy = Get-Content -Raw (Join-Path $Root 'pwsh\legacy.WindowsPowerShell.CurrentUserAllHosts.profile.ps1')
$legacyOk = ([regex]::Matches($legacy, 'atuin init powershell').Count -eq 1) -and
            ($legacy.IndexOf('atuin init') -gt $legacy.IndexOf('Import-Module PSReadLine'))
Check 'legacy profile: exactly one Atuin init, after PSReadLine' $legacyOk

Write-Host '== atuin repo config =='
$cfg = Get-Content -Raw (Join-Path $Root 'atuin\config.toml')
Check 'template ships no [sync] section' ($cfg -notmatch '(?m)^\[sync\]')
Check 'template ships no records key' ($cfg -notmatch '(?m)^\s*records\s*=')
Check 'template disables auto_sync (local-only)' ($cfg -match '(?m)^auto_sync = false')

Write-Host '== Install-AtuinConfig merge =='
$script:Stamp = 'test'
$scriptText = Get-Content -Raw (Join-Path $Root 'install.ps1')
$fnStart = $scriptText.IndexOf('function Install-AtuinConfig {')
$fnEnd = $scriptText.IndexOf('function Install-GitConfigWithIdentity {')
Invoke-Expression $scriptText.Substring($fnStart, $fnEnd - $fnStart)

$src = Join-Path $Root 'atuin\config.toml'
$home1 = New-SandboxHome
$dst = Join-Path $home1 'config.toml'

$state = Install-AtuinConfig -Src $src -Dst $dst
Check 'fresh install copies template' ($state -eq 'installed') "got $state"
Check 'fresh install has no records key' (-not ((Get-Content -Raw $dst) -match '(?m)^\s*records\s*='))
$state = Install-AtuinConfig -Src $src -Dst $dst
Check 'rerun on identical template is no-op' ($state -eq 'identical') "got $state"

$legacyCfg = @"
auto_sync = true
sync_address = "https://atuin.example.com"
data_dir = "D:\mydata"
search_mode = "skim"

[sync]
records = true

[stats]
ignored_commands = ["cd"]

[theme]
name = "marine"
"@
Set-Content -LiteralPath $dst -Value $legacyCfg -Encoding UTF8
$state = Install-AtuinConfig -Src $src -Dst $dst
Check 'legacy config replaced with backup' ($state -eq 'replaced') "got $state"
$baks = @(Get-ChildItem -Path "$dst.bak-*" -ErrorAction SilentlyContinue)
Check 'legacy backup exists' ($baks.Count -ge 1) 
$merged = Get-Content -Raw $dst
Check 'obsolete records key pruned' ($merged -notmatch '(?m)^\s*records\s*=')
Check 'user auto_sync preserved over template' ($merged -match '(?m)^auto_sync = true')
Check 'user sync_address preserved' ($merged -match 'sync_address = "https://atuin.example.com"')
Check 'user data_dir preserved' ($merged -match 'data_dir = "D:\\mydata"')
Check 'user search_mode preserved' ($merged -match 'search_mode = "skim"')
Check 'user [stats] keys preserved' ($merged -match 'ignored_commands = \["cd"\]')
Check 'unknown custom [theme] section preserved' ($merged -match '(?m)^\[theme\]')
$dupCount = ($merged.Split("`n") | Where-Object { $_ -match '^\s*auto_sync\s*=' }).Count
Check 'no duplicate auto_sync keys in merged output' ($dupCount -eq 1) "count=$dupCount"
$state = Install-AtuinConfig -Src $src -Dst $dst
Check 'merged result is idempotent' ($state -eq 'identical') "got $state"

$dst2 = Join-Path $home1 'config2.toml'
Set-Content -LiteralPath $dst2 -Value "[sync]`nrecords = true" -Encoding UTF8
$state = Install-AtuinConfig -Src $src -Dst $dst2
$pruned = ($state -eq 'replaced') -and -not ((Get-Content -Raw $dst2) -match '\[sync\]')
Check 'empty sync-only config pruned clean' $pruned "got $state"

Write-Host '== scope summary =='
$hasScopeFn = $scriptText.IndexOf('function Write-ScopeSummary {') -ge 0
Check 'install.ps1 defines Write-ScopeSummary' $hasScopeFn
Check 'Write-ScopeSummary called from the install path' ($scriptText -match '(?m)^Write-ScopeSummary')
Check 'NOT-covered copy names the AHK hotkey file' ($scriptText -match 'omarchy-windows-hotkeys\.ahk')
Check 'NOT-covered copy points at the full winget export' ($scriptText -match 'full-machine-export\.json')
Check 'NOT-covered copy covers default profile, git identity, atuin history' (($scriptText -match 'default profile') -and ($scriptText -match 'user\.name') -and ($scriptText -match 'history contents'))

$scopeStart = $scriptText.IndexOf('function Write-ScopeSummary {')
$scopeEnd = $scriptText.IndexOf('function Get-SnapshotTargets {')
Invoke-Expression $scriptText.Substring($scopeStart, $scopeEnd - $scopeStart)
$rendered = Write-ScopeSummary 6>&1 | Out-String
Check 'scope summary renders the covers block' ($rendered -match 'What this backup covers')
Check 'scope summary renders the NOT-covered block' ($rendered -match 'does NOT cover')
Check 'scope summary lists live package IDs' ($rendered -match '\(\d+\): Microsoft\.WindowsTerminal')
Check 'scope summary lists the live font count' ($rendered -match '\d+ faces, per-user')

Write-Host ''
if ($failures.Count -eq 0) {
    Write-Host "ALL $script:passes CHECKS PASSED" -ForegroundColor Green
    exit 0
}
Write-Host "$($failures.Count) FAILED ($script:passes passed)" -ForegroundColor Red
$failures | ForEach-Object { Write-Host "  - $_" }
exit 1
