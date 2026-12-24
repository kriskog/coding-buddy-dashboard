# PSScriptAnalyzer settings for tools\dev\Lint.ps1.
@{
    Severity     = @('Error', 'Warning')
    ExcludeRules = @(
        'PSAvoidUsingWriteHost',                       # console scripts: Write-Host is the intended output
        'PSUseShouldProcessForStateChangingFunctions', # test helpers, not cmdlets
        'PSUseSingularNouns',                          # test helper names
        'PSUseBOMForUnicodeEncodedFile',               # PowerShell 7 only, UTF-8 without BOM is fine
        'PSReviewUnusedParameter'                      # false positives: script params read inside functions
    )
}
