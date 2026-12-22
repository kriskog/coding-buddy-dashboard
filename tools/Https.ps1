#Requires -Version 7.2
# Optional HTTPS for the dashboard (Setup.ps1 -Https). Dot-source it: . .\tools\Https.ps1
# A localhost port has no owner: while the dashboard does not run, another account can listen on it. With HTTPS the
# browser can tell the two apart, because only SYSTEM and Administrators can use the private key of the certificate.
# Three things on the computer belong to this feature, and need administrator rights to make or remove:
# - a certificate for the name localhost, in the computer's personal store and (public part) in its trusted roots,
# - the binding of that certificate to the port in http.sys, marked with a fixed application id,
# - the reservation of https://localhost:<port>/ for the user, so no other account can listen there.
# Any other reservation for the port (a wildcard host, a subpath, plain http) is refused everywhere: http.sys could
# send requests behind the certificate to the account that it names.

$script:HttpsSubject = 'CN=Coding Buddy Dashboard localhost'
$script:HttpsAppId = '{b7c1d7f4-5a0e-4b0f-9d53-6c1a2e8f4a31}'

# Used here and in the elevated command, so the tests cover what the elevated part runs. Plain text, and it also runs
# in Windows PowerShell 5.1. netsh prints its labels in the language of Windows, so only the values are read.
$script:HttpsShared = @'
# In the text of 'netsh http show sslcert': the certificate hash of the dashboard's binding on a port, 'other' for a
# binding of another program, or nothing.
function Find-DashBinding([string]$Text, [int]$Port, [string]$AppId) {
    $m = [regex]::Match($Text, '(?<![\d.])' + [regex]::Escape("0.0.0.0:$Port") + '\s')
    if (-not $m.Success) { return }
    $block = ($Text.Substring($m.Index) -split '\r?\n\s*\r?\n')[0]
    $h = [regex]::Match($block, '\b[0-9A-Fa-f]{40}\b')
    if (-not $h.Success) { return }
    if ($block.IndexOf($AppId, [StringComparison]::OrdinalIgnoreCase) -lt 0) { return 'other' }
    $h.Value.ToUpperInvariant()
}
# All certificate hashes in that text, in upper case.
function Find-DashBoundHash([string]$Text) {
    [regex]::Matches($Text, '\b[0-9A-Fa-f]{40}\b') | ForEach-Object { $_.Value.ToUpperInvariant() }
}
# In the text of 'netsh http show urlacl': 'ours' when the address is reserved for this account and no other,
# 'other' for another reservation, or nothing.
function Find-DashReservation([string]$Text, [int]$Port, [string]$Sid) {
    $m = [regex]::Match($Text, [regex]::Escape("https://localhost:$Port/") + '\s', 'IgnoreCase')
    if (-not $m.Success) { return }
    $s = [regex]::Match($Text.Substring($m.Index), 'D:(\([^()\s]+\))+')
    if (-not $s.Success) { return 'other' }
    try { $aces = @((New-Object Security.AccessControl.RawSecurityDescriptor $s.Value).DiscretionaryAcl) } catch { return 'other' }
    # 0x20000000 is the right to listen (GX).
    if ($aces.Count -eq 1 -and "$($aces[0].AceType)" -eq 'AccessAllowed' -and $aces[0].AccessMask -eq 0x20000000 -and "$($aces[0].SecurityIdentifier)" -eq $Sid) { 'ours' } else { 'other' }
}
# In the text of all reservations: every reserved address on a port, http or https, any host name (also + and *)
# and any path, but not https://localhost:<port>/ itself. '?' when the text names no address at all: Windows
# always has some, so the list was not read.
function Find-DashOtherReservation([string]$Text, [int]$Port) {
    $urls = @([regex]::Matches($Text, '(?i)https?://[^\s/]+:\d+/\S*') | ForEach-Object { $_.Value })
    if (-not $urls.Count) { return '?' }
    foreach ($u in $urls) {
        if ($u -match '(?i)\Ahttps?://[^/]+:(\d+)/' -and $Matches[1] -eq "$Port" -and $u -ne "https://localhost:$Port/") { $u }
    }
}
function Get-DashBinding([int]$Port, [string]$AppId) {
    $exe = Join-Path ([Environment]::SystemDirectory) 'netsh.exe'
    Find-DashBinding (& $exe http show sslcert "ipport=0.0.0.0:$Port" | Out-String) $Port $AppId
}
function Get-DashReservation([int]$Port, [string]$Sid) {
    $exe = Join-Path ([Environment]::SystemDirectory) 'netsh.exe'
    Find-DashReservation (& $exe http show urlacl "url=https://localhost:$Port/" | Out-String) $Port $Sid
}
function Get-DashOtherReservation([int]$Port) {
    $exe = Join-Path ([Environment]::SystemDirectory) 'netsh.exe'
    Find-DashOtherReservation (& $exe http show urlacl | Out-String) $Port
}
'@
. ([scriptblock]::Create($script:HttpsShared))

# The part that runs as administrator. It reads $port, $sid, $oldPort, $oldThumb, $remove, $subject and $appId, which
# Get-HttpsElevatedCommand puts in front of it. It touches only what this feature made: a binding with the fixed
# application id, a reservation for this account alone, and a certificate with the fixed subject.
# The order closes the time in which another account could take the address: reserve it first (a reservation of ours
# stays), then hold the address in this process while the certificate is bound, and remove old parts last.
$script:HttpsElevatedBody = @'
& {
    $ErrorActionPreference = 'Stop'
    $netsh = Join-Path ([Environment]::SystemDirectory) 'netsh.exe'
    $url = "https://localhost:$port/"
    function Remove-DashCert([string[]]$Thumbs, [string]$Keep) {
        foreach ($t in $Thumbs | Where-Object { $_ -match '^[0-9A-Fa-f]{40}$' -and $_ -ne $Keep } | Select-Object -Unique) {
            foreach ($store in 'My', 'Root') {
                $path = "Cert:\LocalMachine\$store\$t"
                $cert = Get-Item -LiteralPath $path -ErrorAction SilentlyContinue
                if (-not $cert -or $cert.Subject -ne $subject) { continue }
                if ($store -eq 'My') { Remove-Item -LiteralPath $path -DeleteKey } else { Remove-Item -LiteralPath $path }
            }
        }
    }
    function Remove-DashHttps([int]$Port, [string]$Thumb) {
        $bound = Get-DashBinding $Port $appId
        $thumbs = @($Thumb)
        if ($bound -and $bound -ne 'other') {
            & $netsh http delete sslcert "ipport=0.0.0.0:$Port" | Out-Null
            $thumbs += $bound
        }
        if ((Get-DashReservation $Port $sid) -eq 'ours') { & $netsh http delete urlacl "url=https://localhost:$Port/" | Out-Null }
        Remove-DashCert $thumbs ''
    }
    if ($remove) {
        if ($oldPort) { Remove-DashHttps $oldPort $oldThumb }
        Remove-DashHttps $port $oldThumb
        # Also certificates of this feature that no port uses: a run that stopped half way left them.
        $all = (& $netsh http show sslcert | Out-String)
        if ($LASTEXITCODE -eq 0) {
            $used = @(Find-DashBoundHash $all)
            foreach ($store in 'My', 'Root') {
                $stray = @(Get-ChildItem -LiteralPath "Cert:\LocalMachine\$store" | Where-Object { $_.Subject -eq $subject -and $used -notcontains $_.Thumbprint })
                foreach ($c in $stray) { Remove-DashCert @($c.Thumbprint) '' }
            }
        }
        return
    }
    $bound = Get-DashBinding $port $appId
    if ($bound -eq 'other') { throw "Port $port has a certificate binding of another program. Nothing was changed. Choose another port." }
    $others = @(Get-DashOtherReservation $port)
    if ($others -contains '?') { throw 'The address reservations could not be read (netsh http show urlacl). Nothing was changed.' }
    if ($others.Count) { throw "Port $port has another address reservation: $($others -join ', '). The account that it names could listen behind the certificate. Nothing was changed. Look at it with: netsh http show urlacl. Choose another port, or delete it (netsh http delete urlacl url=...) if you know what made it." }
    $reserved = Get-DashReservation $port $sid
    if ($reserved -eq 'other') { throw "$url is reserved for another account. Nothing was changed. Look at it with: netsh http show urlacl url=$url. Choose another port." }
    $made = $false
    if ($reserved -ne 'ours') {
        & $netsh http add urlacl "url=$url" "sddl=D:(A;;GX;;;$sid)" | Out-Null
        if ($LASTEXITCODE -or (Get-DashReservation $port $sid) -ne 'ours') { throw "netsh did not reserve $url." }
        $made = $true
    }
    $probe = $null; $cert = $null
    try {
        # A program that took the address before it was reserved would get the certificate. So nothing may listen
        # on the port now, and this process holds the address until the certificate is bound.
        $busy = @([Net.NetworkInformation.IPGlobalProperties]::GetIPGlobalProperties().GetActiveTcpListeners() | Where-Object { $_.Port -eq $port })
        if ($busy.Count) { throw "A program listens on port $port. Stop the dashboard and every other program on that port, then run this again. No certificate was bound." }
        $probe = New-Object Net.HttpListener
        $probe.Prefixes.Add($url)
        try { $probe.Start() }
        catch {
            $e = $_.Exception.GetBaseException()
            # 5 = this administrator account may not listen there itself. Then the port check above must do.
            if ($e -isnot [Net.HttpListenerException] -or $e.ErrorCode -ne 5) { throw "Another program has the address $url ($($e.Message)). No certificate was bound." }
            $probe = $null
        }
        # For the name localhost only, for servers only, not a certificate authority ({hex}3000 is "CA: no"), and the
        # private key stays on this computer, where only SYSTEM and Administrators can use it.
        $cert = New-SelfSignedCertificate -Subject $subject -DnsName 'localhost' -CertStoreLocation 'Cert:\LocalMachine\My' `
            -KeyExportPolicy NonExportable -KeyAlgorithm RSA -KeyLength 2048 -HashAlgorithm SHA256 -KeyUsage DigitalSignature, KeyEncipherment `
            -NotAfter (Get-Date).AddYears(5) -TextExtension @('2.5.29.37={text}1.3.6.1.5.5.7.3.1', '2.5.29.19={critical}{hex}3000')
        # The public part only goes to the trusted roots.
        $public = New-Object Security.Cryptography.X509Certificates.X509Certificate2 (, $cert.RawData)
        $roots = [Security.Cryptography.X509Certificates.X509Store]::new('Root', [Security.Cryptography.X509Certificates.StoreLocation]::LocalMachine)
        $roots.Open([Security.Cryptography.X509Certificates.OpenFlags]::ReadWrite)
        try { $roots.Add($public) } finally { $roots.Close() }
        if ($bound) { & $netsh http delete sslcert "ipport=0.0.0.0:$port" | Out-Null }
        & $netsh http add sslcert "ipport=0.0.0.0:$port" "certhash=$($cert.Thumbprint)" "appid=$appId" 'certstorename=MY' | Out-Null
        if ($LASTEXITCODE) {
            # The old certificate is still there: put its binding back.
            if ($bound) { & $netsh http add sslcert "ipport=0.0.0.0:$port" "certhash=$bound" "appid=$appId" 'certstorename=MY' | Out-Null }
            throw "netsh did not bind the certificate to port $port."
        }
    }
    catch {
        if ($cert) { Remove-DashCert @($cert.Thumbprint) '' }
        if ($made) { & $netsh http delete urlacl "url=$url" | Out-Null }
        throw
    }
    finally { if ($probe) { $probe.Close() } }
    # Last, when the new parts work: the old certificate, and after a port change the parts of the old port.
    Remove-DashCert @("$bound", $oldThumb) $cert.Thumbprint
    if ($oldPort) { Remove-DashHttps $oldPort $oldThumb }
}
'@

function ConvertTo-HttpsPort($Port) {
    $n = 0
    if ("$Port" -cnotmatch '\A[0-9]{4,5}\z' -or -not [int]::TryParse("$Port", [ref]$n) -or $n -lt 1024 -or $n -gt 65535) { throw 'The port must be a whole number from 1024 to 65535.' }
    $n
}

# The "https" setting of a config that was read as a hashtable. Only true and false are taken, as in the C# core:
# a value such as "true" in quotes must not turn the check on here and leave the server on plain HTTP.
function Get-HttpsSetting($Config) {
    if (-not $Config.ContainsKey('https')) { return $false }
    if ($Config['https'] -isnot [bool]) { throw '"https" in the config must be true or false, without quotes.' }
    $Config['https']
}

<#
.SYNOPSIS
    The text of the command that runs as administrator: it makes the certificate, the binding and the reservation for a
    port, or (-Remove) takes them away. Built from constants and checked values only, so it runs no file of the dashboard folder.
.PARAMETER OldPort
    A port whose binding and reservation go away too (after a port change). 0 = none.
.PARAMETER OldThumbprint
    The certificate that setup saved before; it is removed. Empty = none.
.PARAMETER Compact
    Without comment lines and indentation: the same commands, short enough for one command line.
#>
function Get-HttpsElevatedCommand {
    param([Parameter(Mandatory)]$Port, [Parameter(Mandatory)][string]$Sid, $OldPort = 0, [string]$OldThumbprint = '', [switch]$Remove, [switch]$Compact)
    $p = ConvertTo-HttpsPort $Port
    $o = if ("$OldPort" -ceq '0' -or "$OldPort" -ceq '') { 0 } else { ConvertTo-HttpsPort $OldPort }
    # A user account: local or domain (S-1-5-21-...) or Microsoft Entra (S-1-12-1-...).
    if ($Sid -cnotmatch '\AS-1-(5-21|12-1)(-[0-9]{1,10}){4}\z') { throw 'The SID is not the SID of a user account.' }
    if ($OldThumbprint -and $OldThumbprint -cnotmatch '\A[0-9A-Fa-f]{40}\z') { throw 'The thumbprint must be 40 hexadecimal characters.' }
    $head = @(
        "`$port = $p"
        "`$sid = '$Sid'"
        "`$oldPort = $o"
        "`$oldThumb = '$($OldThumbprint.ToUpperInvariant())'"
        "`$remove = `$$(if ($Remove) { 'true' } else { 'false' })"
        "`$subject = '$script:HttpsSubject'"
        "`$appId = '$script:HttpsAppId'"
    )
    $text = (($head -join "`n") + "`n" + $script:HttpsShared + "`n" + $script:HttpsElevatedBody) -replace "`r`n", "`n"
    if (-not $Compact) { return $text }
    (($text -split "`n") | ForEach-Object { $_.Trim() } | Where-Object { $_ -and $_ -notmatch '^#' }) -join "`n"
}

# What is not as setup makes it in a certificate of this feature, or nothing.
function Get-HttpsCertProblem([Security.Cryptography.X509Certificates.X509Certificate2]$Cert) {
    if ($Cert.Subject -cne $script:HttpsSubject -or $Cert.Issuer -cne $script:HttpsSubject) { return 'it has another subject or issuer' }
    $names = @($Cert.Extensions | Where-Object { $_.Oid.Value -eq '2.5.29.17' })
    # One name, shown as '<label>=localhost'. The label is in the language of Windows.
    if ($names.Count -ne 1 -or $names[0].Format($false) -notmatch '\A[^=,]+=localhost\z') { return 'it is not for the name localhost only' }
    $usage = @($Cert.Extensions | Where-Object { $_ -is [Security.Cryptography.X509Certificates.X509EnhancedKeyUsageExtension] })
    if ($usage.Count -ne 1 -or (@($usage[0].EnhancedKeyUsages | ForEach-Object Value) -join ',') -cne '1.3.6.1.5.5.7.3.1') { return 'it is not for server authentication only' }
    $basic = @($Cert.Extensions | Where-Object { $_ -is [Security.Cryptography.X509Certificates.X509BasicConstraintsExtension] })
    if ($basic.Count -ne 1 -or $basic[0].CertificateAuthority) { return 'it can sign other certificates' }
}

# The state of the HTTPS parts from what was found. Bound: the hash of the dashboard's binding, 'other' or nothing.
# Reserved: 'ours', 'other' or nothing. Cert: the certificate with the saved thumbprint, or nothing. Others: the other
# reserved addresses on the port ('?' when the list was not read).
# 'ok', or 'expiring' (30 days ahead) and 'expired', or what is missing. With every other state, another account could
# be behind the address, so the dashboard does not start.
function Resolve-HttpsState {
    param([string]$Thumbprint, $Bound, $Reserved, $Cert, [bool]$Trusted, $Others, [datetime]$Now = [datetime]::Now)
    if (-not $Bound) { return 'no-binding' }
    if ($Thumbprint -notmatch '\A[0-9A-Fa-f]{40}\z' -or $Bound -ne $Thumbprint) { return 'other-binding' }
    if (-not $Cert) { return 'no-certificate' }
    if (Get-HttpsCertProblem $Cert) { return 'bad-certificate' }
    if (-not $Trusted) { return 'not-trusted' }
    if ($Reserved -ne 'ours') { return 'no-reservation' }
    if (@($Others | Where-Object { $_ }).Count) { return 'other-reservation' }
    if ($Cert.NotAfter -le $Now) { return 'expired' }
    if ($Cert.NotAfter -le $Now.AddDays(30)) { return 'expiring' }
    'ok'
}

# The public part of a certificate in a store of the computer ('My' or 'Root'), or nothing. Needs no special rights.
function Get-HttpsCert([string]$Store, [string]$Thumbprint) {
    if ($Thumbprint -notmatch '\A[0-9A-Fa-f]{40}\z') { return }
    Get-HttpsStoreCert $Store | Where-Object { $_.Thumbprint -eq $Thumbprint } | Select-Object -First 1
}
function Get-HttpsStoreCert([string]$Store) {
    $s = [Security.Cryptography.X509Certificates.X509Store]::new($Store, [Security.Cryptography.X509Certificates.StoreLocation]::LocalMachine)
    try {
        $s.Open([Security.Cryptography.X509Certificates.OpenFlags]'ReadOnly, OpenExistingOnly')
        $s.Certificates
    }
    catch { return }
    finally { $s.Dispose() }
}

# The thumbprints of certificates with this feature's subject that no port uses: a setup that stopped half way, or a
# removal that was not finished. Nothing when the bindings cannot be listed.
function Get-HttpsStrayCert {
    $exe = Join-Path ([Environment]::SystemDirectory) 'netsh.exe'
    $text = (& $exe http show sslcert | Out-String)
    if ($LASTEXITCODE -ne 0) { return }
    Select-HttpsStray @(Find-DashBoundHash $text) @(Get-HttpsStoreCert 'My') @(Get-HttpsStoreCert 'Root')
}
function Select-HttpsStray([string[]]$Used, [object[]]$Mine, [object[]]$Roots) {
    @($Mine) + @($Roots) | Where-Object { $_ -and $_.Subject -ceq $script:HttpsSubject -and $Used -notcontains $_.Thumbprint } |
        ForEach-Object { $_.Thumbprint } | Select-Object -Unique
}

# The thumbprint of the dashboard's own binding on a port, or nothing. After the elevated step, setup learns the new
# certificate from it.
function Get-HttpsBoundThumbprint([int]$Port) {
    $bound = Get-DashBinding $Port $script:HttpsAppId
    if ($bound -and $bound -ne 'other') { $bound }
}

# The state for a port and the saved thumbprint, with the end date of the certificate and, for 'other-reservation',
# the addresses.
function Get-HttpsState([int]$Port, [string]$Thumbprint) {
    $sid = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value
    $cert = Get-HttpsCert 'My' $Thumbprint
    $others = @(Get-DashOtherReservation $Port)
    $state = Resolve-HttpsState -Thumbprint $Thumbprint -Bound (Get-DashBinding $Port $script:HttpsAppId) -Reserved (Get-DashReservation $Port $sid) `
        -Cert $cert -Trusted ([bool](Get-HttpsCert 'Root' $Thumbprint)) -Others $others
    [pscustomobject]@{ State = $state; NotAfter = $(if ($cert) { $cert.NotAfter }); Detail = ($others -join ', ') }
}

# True when nothing of this feature is left for a port and a saved thumbprint.
function Test-HttpsRemoved([int]$Port, [string]$Thumbprint) {
    $sid = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value
    -not (Get-HttpsBoundThumbprint $Port) -and (Get-DashReservation $Port $sid) -ne 'ours' -and
    -not (Get-HttpsOwnCert 'My' $Thumbprint) -and -not (Get-HttpsOwnCert 'Root' $Thumbprint)
}
# A certificate counts as this feature's only with the fixed subject.
function Get-HttpsOwnCert([string]$Store, [string]$Thumbprint) {
    Get-HttpsCert $Store $Thumbprint | Where-Object { $_.Subject -ceq $script:HttpsSubject }
}

# The line of Setup.ps1 -Check for a state: the level (OK, OPTION or MISSING) and the text.
function Get-HttpsCheckLine([string]$State, [int]$Port, $NotAfter, [string]$Detail = '') {
    $text = Get-HttpsStateText $State $Port $NotAfter $Detail
    switch ($State) {
        'ok' { @{ Level = 'OK'; Text = "HTTPS is on: $text" } }
        'expiring' { @{ Level = 'OPTION'; Text = "HTTPS is on, but $text. -Https makes a new one." } }
        'expired' { @{ Level = 'MISSING'; Text = "HTTPS is on, but $text, so the browser refuses it. -Https makes a new one." } }
        'other-reservation' { @{ Level = 'MISSING'; Text = "HTTPS is on, but $text. The dashboard does not start. Choose another port (-Port), or delete that reservation as administrator if you know what made it." } }
        default { @{ Level = 'MISSING'; Text = "HTTPS is on, but $text. The dashboard does not start. -Https repairs it." } }
    }
}

# One state in words, for the check and for the message of a dashboard that does not start.
function Get-HttpsStateText([string]$State, [int]$Port, $NotAfter, [string]$Detail = '') {
    $day = if ($NotAfter) { ([datetime]$NotAfter).ToString('yyyy-MM-dd') } else { '?' }
    switch ($State) {
        'ok' { "the certificate for localhost is valid until $day" }
        'expiring' { "the certificate expires on $day" }
        'expired' { "the certificate expired on $day" }
        'no-binding' { "port $Port has no certificate binding of the dashboard" }
        'other-binding' { "the certificate on port $Port is not the one that setup saved" }
        'no-certificate' { "the saved certificate is not in the computer's certificate store" }
        'bad-certificate' { 'the saved certificate is not as setup makes it' }
        'not-trusted' { "the certificate is not in the computer's trusted roots" }
        'no-reservation' { "https://localhost:$Port/ is not reserved for your account alone" }
        'other-reservation' {
            if ($Detail -eq '?') { 'the address reservations of Windows could not be read (netsh http show urlacl)' }
            else { "port $Port has another address reservation ($Detail), so the account that it names could listen behind the certificate. Look at it with: netsh http show urlacl" }
        }
        default { "the state is not known ($State)" }
    }
}
