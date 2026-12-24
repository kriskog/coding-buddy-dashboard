<#
.SYNOPSIS
    Renders the bar-chart favicon to www\favicon.ico (16, 32, 48 px) and www\icon-192.png.

.DESCRIPTION
    Browsers show favicon.svg in the tab, but bookmarks, the favorites bar and pinned tiles
    often look for /favicon.ico or a large PNG. This script draws the same shapes as
    www\favicon.svg (a 32x32 grid) with System.Drawing, so no SVG renderer is needed.
    Run it again after a change to favicon.svg, and keep the shapes below in step with it.
#>
[CmdletBinding()]
param(
    [string]$OutDir = (Join-Path (Split-Path -Parent (Split-Path -Parent $PSScriptRoot)) 'www')
)

$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.Drawing

# x, y, width, height, corner radius, colour: the same values as favicon.svg.
$shapes = @(
    @(0, 0, 32, 32, 4, '#232220'),
    @(6, 17, 4, 9, 1, '#9887ef'),
    @(12, 11, 4, 15, 1, '#bcb8b0'),
    @(18, 6, 4, 20, 1, '#e76624'),
    @(24, 14, 3, 12, 1, '#bcb8b0')
)

function New-RoundedRectPath([float]$x, [float]$y, [float]$w, [float]$h, [float]$r) {
    $p = [System.Drawing.Drawing2D.GraphicsPath]::new()
    $d = 2 * $r
    $p.AddArc($x, $y, $d, $d, 180, 90)
    $p.AddArc($x + $w - $d, $y, $d, $d, 270, 90)
    $p.AddArc($x + $w - $d, $y + $h - $d, $d, $d, 0, 90)
    $p.AddArc($x, $y + $h - $d, $d, $d, 90, 90)
    $p.CloseFigure()
    return $p
}

function Get-IconPng([int]$size) {
    $bmp = [System.Drawing.Bitmap]::new($size, $size, [System.Drawing.Imaging.PixelFormat]::Format32bppArgb)
    $g = [System.Drawing.Graphics]::FromImage($bmp)
    try {
        $g.SmoothingMode = [System.Drawing.Drawing2D.SmoothingMode]::AntiAlias
        $g.PixelOffsetMode = [System.Drawing.Drawing2D.PixelOffsetMode]::HighQuality
        $g.Clear([System.Drawing.Color]::Transparent)
        $k = $size / 32.0
        foreach ($s in $shapes) {
            $path = New-RoundedRectPath ($s[0] * $k) ($s[1] * $k) ($s[2] * $k) ($s[3] * $k) ($s[4] * $k)
            $brush = [System.Drawing.SolidBrush]::new([System.Drawing.ColorTranslator]::FromHtml($s[5]))
            $g.FillPath($brush, $path)
            $brush.Dispose(); $path.Dispose()
        }
        $ms = [IO.MemoryStream]::new()
        $bmp.Save($ms, [System.Drawing.Imaging.ImageFormat]::Png)
        return , $ms.ToArray()
    }
    finally { $g.Dispose(); $bmp.Dispose() }
}

# ICO with PNG-encoded entries (supported by Windows Vista+ and all current browsers).
$sizes = 16, 32, 48
$pngs = foreach ($n in $sizes) { , (Get-IconPng $n) }
$ms = [IO.MemoryStream]::new()
$bw = [IO.BinaryWriter]::new($ms)
$bw.Write([uint16]0); $bw.Write([uint16]1); $bw.Write([uint16]$sizes.Count)
$offset = 6 + 16 * $sizes.Count
for ($i = 0; $i -lt $sizes.Count; $i++) {
    $bw.Write([byte]$sizes[$i]); $bw.Write([byte]$sizes[$i]); $bw.Write([byte]0); $bw.Write([byte]0)
    $bw.Write([uint16]1); $bw.Write([uint16]32)
    $bw.Write([uint32]$pngs[$i].Length); $bw.Write([uint32]$offset)
    $offset += $pngs[$i].Length
}
foreach ($p in $pngs) { $bw.Write($p) }
$bw.Flush()
[IO.File]::WriteAllBytes((Join-Path $OutDir 'favicon.ico'), $ms.ToArray())
[IO.File]::WriteAllBytes((Join-Path $OutDir 'icon-192.png'), (Get-IconPng 192))
Write-Output "Wrote favicon.ico and icon-192.png to $OutDir"
