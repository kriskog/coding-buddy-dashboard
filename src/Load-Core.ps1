#Requires -Version 7.2
# Compiles the dashboard core (src/*.cs) into the current PowerShell session.
# Safe to dot-source more than once: the types are only added if missing.
if (-not ('CcDash.Store' -as [type])) {
    # Add-Type takes one compilation unit, so hoist the using directives of all files to the top.
    $usingRx = '(?m)^using\s+[A-Za-z_.]+;\s*$'
    $bodies = Get-ChildItem -LiteralPath $PSScriptRoot -Filter *.cs | Sort-Object Name | ForEach-Object { Get-Content -Raw -LiteralPath $_.FullName }
    $usings = $bodies | ForEach-Object { [regex]::Matches($_, $usingRx).Value.Trim() } | Sort-Object -Unique
    $src = @($usings) + @($bodies | ForEach-Object { [regex]::Replace($_, $usingRx, '') })
    $refs = @(
        'System.Collections', 'System.Linq', 'System.Text.Json', 'System.Text.Encodings.Web', 'System.Memory',
        'System.Net.HttpListener', 'System.Net.Primitives', 'System.Diagnostics.Process', 'System.ComponentModel.Primitives',
        'System.Text.RegularExpressions', 'System.Console', 'System.Runtime', 'System.Collections.Concurrent', 'System.Threading',
        'System.Collections.Specialized', 'System.Net.WebHeaderCollection', 'System.Private.Uri',
        'System.Security.Cryptography', 'System.Threading.ThreadPool', 'System.Threading.Thread', 'System.Text.Encoding.Extensions',
        'System.IO.FileSystem.DriveInfo'
    )
    Add-Type -TypeDefinition ($src -join "`n") -ReferencedAssemblies $refs -Language CSharp -IgnoreWarnings
}
