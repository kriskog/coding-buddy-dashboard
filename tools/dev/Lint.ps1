#Requires -Version 7.2
<#
.SYNOPSIS
    Lints the PowerShell scripts (PSScriptAnalyzer) and the dashboard UI (ESLint).
.DESCRIPTION
    Settings: PSScriptAnalyzerSettings.psd1 and eslint.config.mjs in the repo root.
    The C# core has no separate linter: Add-Type compiles it on every start and test run.
    Needs:  Install-Module PSScriptAnalyzer -Scope CurrentUser
            npm install -g eslint
    Exit code 1 when any linter reports a problem or is missing.
#>
[CmdletBinding()]
param()

$root = Split-Path -Parent (Split-Path -Parent $PSScriptRoot)
$failed = $false

if (Get-Module -ListAvailable PSScriptAnalyzer) {
    Write-Host '== PSScriptAnalyzer' -ForegroundColor Cyan
    $found = Invoke-ScriptAnalyzer -Path $root -Recurse -Settings (Join-Path $root 'PSScriptAnalyzerSettings.psd1')
    if ($found) {
        $found | Format-Table -AutoSize -Wrap @{ n = 'File'; e = { $_.ScriptName } }, Line, Severity, RuleName, Message | Out-Host
        $failed = $true
    } else { Write-Host 'No problems.' }
} else {
    Write-Warning 'PSScriptAnalyzer is missing: Install-Module PSScriptAnalyzer -Scope CurrentUser'
    $failed = $true
}

if (Get-Command eslint -ErrorAction SilentlyContinue) {
    Write-Host '== ESLint' -ForegroundColor Cyan
    Push-Location $root
    try {
        eslint --max-warnings 0 www
        if ($LASTEXITCODE -ne 0) { $failed = $true } else { Write-Host 'No problems.' }
    } finally { Pop-Location }
} else {
    Write-Warning 'ESLint is missing: npm install -g eslint'
    $failed = $true
}

if ($failed) { exit 1 }
