# Browser choice for opening the dashboard. Dot-source it: . .\tools\lib\Browser.ps1
# A browser is 'default' (or empty) for the system default, a name such as edge, chrome, firefox or waterfox,
# or the full path to the browser's .exe.

$script:BrowserAliases = @{ edge = 'msedge'; 'microsoft edge' = 'msedge'; 'google chrome' = 'chrome' }
$script:AppPathsRoots = @(
    'HKCU:\SOFTWARE\Microsoft\Windows\CurrentVersion\App Paths',
    'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\App Paths',
    'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\App Paths'
)

<#
.SYNOPSIS
    Returns the .exe path for a browser, or $null for the system default. Throws when it cannot be found.
#>
function Resolve-Browser {
    param([string]$Browser, [string[]]$AppPathsRoots = $script:AppPathsRoots)
    $b = "$Browser".Trim().Trim('"')
    if (-not $b -or $b -ieq 'default') { return $null }

    if ($b -match '[\\/]') {
        if (Test-Path -LiteralPath $b -PathType Leaf) { return $b }
        throw "Browser not found: $b"
    }

    $name = $b.ToLowerInvariant()
    if ($script:BrowserAliases.ContainsKey($name)) { $name = $script:BrowserAliases[$name] }
    if (-not $name.EndsWith('.exe')) { $name += '.exe' }

    # Installers register their exe under App Paths; that is also how Start-Process finds 'msedge' and the like.
    foreach ($root in $AppPathsRoots) {
        $key = Join-Path $root $name
        if (Test-Path -LiteralPath $key) {
            $p = (Get-ItemProperty -LiteralPath $key -ErrorAction SilentlyContinue).'(default)'
            if ($p) { $p = $p.Trim('"') }
            if ($p -and (Test-Path -LiteralPath $p -PathType Leaf)) { return $p }
        }
    }
    $cmd = Get-Command $name -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($cmd) { return $cmd.Source }
    throw "Browser '$b' not found. Use edge, chrome, firefox, waterfox, 'default', or the full path to the browser's .exe."
}

<#
.SYNOPSIS
    Opens a URL in the given browser (see Resolve-Browser). Does not print the URL.
#>
function Open-Url {
    param([Parameter(Mandatory)][string]$Url, [string]$Browser)
    $exe = Resolve-Browser $Browser
    if ($exe) { Start-Process -FilePath $exe -ArgumentList "`"$Url`"" }
    else { Start-Process $Url }
}
