#Requires -Version 7.2
# Optional HTTPS for the dashboard (Setup.ps1 -Https). Dot-source it: . .\tools\lib\Https.ps1
# A localhost port has no owner: while the dashboard does not run, another account can listen on it. With HTTPS the
# browser can tell the two apart, because only SYSTEM and Administrators can use the private key of the certificate.
# Three things on the computer belong to this feature, and need administrator rights to make or remove:
# - a certificate for the name localhost, in the computer's personal store and (public part) in its trusted roots,
# - the binding of that certificate to the port in http.sys, marked with a fixed application id,
# - the reservation of https://localhost:<port>/, https://127.0.0.1:<port>/ and https://[::1]:<port>/ for the user, so
#   no other account can listen there. The two loopback addresses are reserved too, because http.sys lets every
#   account listen on a loopback address that has no reservation, and a reservation for one host does not cover another.
# Any other reservation for the port (a wildcard host, a subpath, plain http) is refused everywhere: http.sys could
# send requests behind the certificate to the account that it names.
# A port belongs to the account that its addresses are reserved for. A port of another account is never changed.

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
# In that text: every binding of the dashboard, as '<port> <hash>'.
function Find-DashBindingAll([string]$Text, [string]$AppId) {
    foreach ($block in ($Text -split '\r?\n\s*\r?\n')) {
        $m = [regex]::Match($block, '(?<![\d.])0\.0\.0\.0:(\d{4,5})\s')
        $h = [regex]::Match($block, '\b[0-9A-Fa-f]{40}\b')
        if ($m.Success -and $h.Success -and $block.IndexOf($AppId, [StringComparison]::OrdinalIgnoreCase) -ge 0) { $m.Groups[1].Value + ' ' + $h.Value.ToUpperInvariant() }
    }
}
# All certificate hashes in that text, in upper case.
function Find-DashBoundHash([string]$Text) {
    [regex]::Matches($Text, '\b[0-9A-Fa-f]{40}\b') | ForEach-Object { $_.Value.ToUpperInvariant() }
}
# The certificates of -Thumbs that no port uses, from that text. A certificate that is still bound, on any port and by
# any program, stays: it can be the certificate of another account, whose thumbprint came here with a copied config.
function Select-DashUnbound([string[]]$Thumbs, [string]$Text) {
    $used = @(Find-DashBoundHash $Text)
    $Thumbs | Where-Object { $_ -match '^[0-9A-Fa-f]{40}$' -and $used -notcontains $_ } | Select-Object -Unique
}
# The three addresses of a port that belong to this feature: the name, and the two loopback addresses.
function Get-DashUrl([int]$Port) { "https://localhost:$Port/"; "https://127.0.0.1:$Port/"; "https://[::1]:$Port/" }
# In the text of 'netsh http show urlacl': 'ours' when the address is reserved for this account and no other,
# 'other' for another reservation, or nothing.
function Find-DashReservation([string]$Text, [string]$Url, [string]$Sid) {
    $m = [regex]::Match($Text, '(?<!\S)' + [regex]::Escape($Url) + '\s', 'IgnoreCase')
    if (-not $m.Success) { return }
    $s = [regex]::Match($Text.Substring($m.Index), 'D:(\([^()\s]+\))+')
    if (-not $s.Success) { return 'other' }
    try { $aces = @((New-Object Security.AccessControl.RawSecurityDescriptor $s.Value).DiscretionaryAcl) } catch { return 'other' }
    # 0x20000000 is the right to listen (GX).
    if ($aces.Count -eq 1 -and "$($aces[0].AceType)" -eq 'AccessAllowed' -and $aces[0].AccessMask -eq 0x20000000 -and "$($aces[0].SecurityIdentifier)" -eq $Sid) { 'ours' } else { 'other' }
}
# In the text of all reservations: every reserved address on a port, http or https, any host name (also + and *)
# and any path, but not the three addresses of this feature. http.sys also knows addresses with an IP address after
# the port (https://localhost:8787:127.0.0.1/): those count too. '?' when the text names no address at all: Windows
# always has some, so the list was not read.
function Find-DashOtherReservation([string]$Text, [int]$Port) {
    $urls = @([regex]::Matches($Text, '(?i)https?://[^\s/]+/\S*') | ForEach-Object { $_.Value })
    if (-not $urls.Count) { return '?' }
    $own = @(Get-DashUrl $Port)
    foreach ($u in $urls) {
        if ($u -match '(?i)\Ahttps?://(?:\[[^\]/]*\]|[^:/\[\]]+):(\d+)(?::[^/]*)?/' -and $Matches[1] -eq "$Port" -and $own -notcontains $u) { $u }
    }
}
# The three addresses together, from the state of each: 'ours' when all are reserved for this account alone, 'other'
# when one has another reservation (the port is another account's), 'part' when only some are ours and the rest are
# free (version 1.1.0 reserved only the name), or nothing.
function Resolve-DashReserved([string[]]$States) {
    if ($States -contains 'other') { return 'other' }
    $n = @($States | Where-Object { $_ -eq 'ours' }).Count
    if ($n -and $n -eq $States.Count) { 'ours' } elseif ($n) { 'part' }
}
# The text of 'netsh http show ...'. $LASTEXITCODE is not 0 when netsh failed, and also when a single entry is not there.
function Show-DashHttp([string[]]$What) {
    $exe = Join-Path ([Environment]::SystemDirectory) 'netsh.exe'
    & $exe http show @What | Out-String
}
function Get-DashBinding([int]$Port, [string]$AppId) {
    Find-DashBinding (Show-DashHttp 'sslcert', "ipport=0.0.0.0:$Port") $Port $AppId
}
function Get-DashReservation([string]$Url, [string]$Sid) {
    Find-DashReservation (Show-DashHttp 'urlacl', "url=$Url") $Url $Sid
}
function Get-DashReserved([int]$Port, [string]$Sid) {
    Resolve-DashReserved @(Get-DashUrl $Port | ForEach-Object { "$(Get-DashReservation $_ $Sid)" })
}
function Get-DashOtherReservation([int]$Port) {
    Find-DashOtherReservation (Show-DashHttp 'urlacl') $Port
}
'@
. ([scriptblock]::Create($script:HttpsShared))

# The part that runs as administrator. It reads $port, $sid, $oldPort, $oldThumb, $remove, $all, $subject and $appId,
# which Get-HttpsElevatedCommand puts in front of it. It touches only what this feature made: a binding with the fixed
# application id, a reservation for this account alone, and a certificate with the fixed subject. And only on a port of
# this account: where an address is reserved for another account, the binding and its certificate stay.
# The order closes the time in which another account could take an address: reserve all three first (a reservation of
# ours stays), then hold the address in this process while the certificate is bound, and remove old parts last.
$script:HttpsElevatedBody = @'
& {
    $ErrorActionPreference = 'Stop'
    $netsh = Join-Path ([Environment]::SystemDirectory) 'netsh.exe'
    $urls = @(Get-DashUrl $port)
    $url = $urls[0]
    # Not a certificate that a port still uses. So the binding of an own old part is deleted before this is called.
    function Remove-DashCert([string[]]$Thumbs, [string]$Keep) {
        $bindings = Show-DashHttp 'sslcert'
        # Without the list, every certificate would look unused.
        if ($LASTEXITCODE -ne 0) { return }
        foreach ($t in Select-DashUnbound $Thumbs $bindings | Where-Object { $_ -ne $Keep }) {
            foreach ($store in 'My', 'Root') {
                $path = "Cert:\LocalMachine\$store\$t"
                $cert = Get-Item -LiteralPath $path -ErrorAction SilentlyContinue
                if (-not $cert -or $cert.Subject -ne $subject) { continue }
                if ($store -eq 'My') { Remove-Item -LiteralPath $path -DeleteKey } else { Remove-Item -LiteralPath $path }
            }
        }
    }
    function Remove-DashHttps([int]$Port, [string]$Thumb) {
        $own = @(Get-DashUrl $Port | Where-Object { (Get-DashReservation $_ $sid) -eq 'ours' })
        $thumbs = @()
        # A port with an address that is reserved for another account is that account's: its binding and certificate stay.
        if ((Get-DashReserved $Port $sid) -ne 'other') {
            $thumbs += $Thumb
            $bound = Get-DashBinding $Port $appId
            if ($bound -and $bound -ne 'other') {
                & $netsh http delete sslcert "ipport=0.0.0.0:$Port" | Out-Null
                $thumbs += $bound
            }
        }
        foreach ($u in $own) { & $netsh http delete urlacl "url=$u" | Out-Null }
        Remove-DashCert $thumbs ''
    }
    # The parts on other ports than $port. After a port was changed by hand in the config, the old port still has
    # them, and only the saved certificate names that port: so every port that has it bound. With $all, every port
    # with a binding of the dashboard. Remove-DashHttps leaves the ports of other accounts alone.
    function Remove-DashElsewhere {
        $text = Show-DashHttp 'sslcert'
        if ($LASTEXITCODE -ne 0) { return }
        foreach ($b in @(Find-DashBindingAll $text $appId)) {
            $n, $hash = $b -split ' '
            if ([int]$n -ne $port -and ($all -or ($oldThumb -and $hash -eq $oldThumb))) { Remove-DashHttps ([int]$n) $hash }
        }
    }
    if ($remove) {
        if ($oldPort) { Remove-DashHttps $oldPort $oldThumb }
        Remove-DashHttps $port $oldThumb
        Remove-DashElsewhere
        # Also certificates of this feature that no port uses: a run that stopped half way left them.
        $bindings = Show-DashHttp 'sslcert'
        if ($LASTEXITCODE -eq 0) {
            $used = @(Find-DashBoundHash $bindings)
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
    foreach ($u in $urls) {
        if ((Get-DashReservation $u $sid) -eq 'other') { throw "$u is reserved for another account. Nothing was changed. Look at it with: netsh http show urlacl url=$u. Choose another port." }
    }
    $made = @(); $probe = $null; $cert = $null
    try {
        # All three addresses, before the certificate is bound. On a failure, those that were made here go away again.
        foreach ($u in $urls) {
            if ((Get-DashReservation $u $sid) -ne 'ours') {
                $made += $u
                & $netsh http add urlacl "url=$u" "sddl=D:(A;;GX;;;$sid)" | Out-Null
                if ($LASTEXITCODE -or (Get-DashReservation $u $sid) -ne 'ours') { throw "netsh did not reserve $u. No certificate was bound." }
            }
        }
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
        foreach ($u in $made) { & $netsh http delete urlacl "url=$u" | Out-Null }
        throw
    }
    finally { if ($probe) { $probe.Close() } }
    # Last, when the new parts work: the old certificate, and after a port change the parts of the old port. A
    # certificate that another port still uses stays here, and goes with that port when the port is ours.
    Remove-DashCert @("$bound", $oldThumb) $cert.Thumbprint
    if ($oldPort) { Remove-DashHttps $oldPort $oldThumb }
    Remove-DashElsewhere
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
    The text of the command that runs as administrator: it makes the certificate, the binding and the three reservations for
    a port, or (-Remove) takes them away. Built from constants and checked values only, so it runs no file of the dashboard folder.
.PARAMETER OldPort
    A port whose binding and reservations go away too (after a port change). 0 = none.
.PARAMETER OldThumbprint
    The certificate that setup saved before; it is removed. Empty = none.
.PARAMETER All
    Also removes the parts on every other port that has a binding of the dashboard and is not another account's.
    Without it, only the other ports that have the certificate -OldThumbprint bound.
.PARAMETER Compact
    Without comment lines and indentation: the same commands, short enough for one command line.
#>
function Get-HttpsElevatedCommand {
    param([Parameter(Mandatory)]$Port, [Parameter(Mandatory)][string]$Sid, $OldPort = 0, [string]$OldThumbprint = '', [switch]$Remove, [switch]$All, [switch]$Compact)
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
        "`$all = `$$(if ($All) { 'true' } else { 'false' })"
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
# Reserved: 'ours', 'other', 'part' or nothing, for the three addresses together (Resolve-DashReserved). Cert: the certificate with the saved thumbprint, or nothing. Others: the other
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
    if ($Reserved -eq 'part') { return 'part-reservation' }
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
    $text = Show-DashHttp 'sslcert'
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
    $state = Resolve-HttpsState -Thumbprint $Thumbprint -Bound (Get-DashBinding $Port $script:HttpsAppId) -Reserved (Get-DashReserved $Port $sid) `
        -Cert $cert -Trusted ([bool](Get-HttpsCert 'Root' $Thumbprint)) -Others $others
    [pscustomobject]@{ State = $state; NotAfter = $(if ($cert) { $cert.NotAfter }); Detail = ($others -join ', ') }
}

# The addresses of a port that are reserved for this account alone.
function Get-HttpsOwnUrl([int]$Port) {
    $sid = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value
    Get-DashUrl $Port | Where-Object { (Get-DashReservation $_ $sid) -eq 'ours' }
}
# What is left of this feature for a port and a saved thumbprint, in words (Resolve-HttpsRemains).
function Get-HttpsRemains([int]$Port, [string]$Thumbprint) {
    $sid = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value
    $states = @(Get-DashUrl $Port | ForEach-Object { "$(Get-DashReservation $_ $sid)" })
    $cert = [bool](Get-HttpsOwnCert 'My' $Thumbprint) -or [bool](Get-HttpsOwnCert 'Root' $Thumbprint)
    $kept = $cert -and (Test-HttpsCertKept $Thumbprint (Show-DashHttp 'sslcert'))
    Resolve-HttpsRemains $Port $Thumbprint $states (Get-HttpsBoundThumbprint $Port) $cert $kept
}
# True when a port uses the certificate and no binding with it is this account's to remove: a port of another account,
# or a binding of another program. -Reserved as in Get-HttpsLeftover.
function Test-HttpsCertKept([string]$Thumbprint, [string]$Text, [hashtable]$Reserved = $null) {
    @(Find-DashBoundHash $Text) -contains $Thumbprint -and
    -not @(Get-HttpsLeftover -Port 0 -Named $false -Text $Text -Reserved $Reserved | Where-Object { $_.Thumbprint -eq $Thumbprint }).Count
}
# Removable: what the step as administrator removes. Stays: what it leaves alone. Where one of the addresses is
# reserved for another account, the port is that account's: its binding stays, and a certificate that is in use there.
# States: the state of each of the three addresses.
function Resolve-HttpsRemains([int]$Port, [string]$Thumbprint, [string[]]$States, $Bound, [bool]$Cert, [bool]$Kept) {
    $urls = @(Get-DashUrl $Port)
    $ours = @(for ($i = 0; $i -lt $urls.Count; $i++) { if ($States[$i] -eq 'ours') { $urls[$i] } })
    $foreign = $States -contains 'other'
    $binding = "the certificate binding of port $Port (certificate $Bound)"
    $stored = "the certificate $Thumbprint in the computer's certificate stores"
    [pscustomobject]@{
        Removable = @(
            if ($ours.Count) { "the reservation for your account of $($ours -join ', ')" }
            if ($Bound -and -not $foreign) { $binding }
            if ($Cert -and -not $Kept) { $stored }
        )
        Stays     = @(
            if ($Bound -and $foreign) { $binding }
            if ($Cert -and $Kept) { $stored }
        )
    }
}
# True when nothing of this feature is left for a port and a saved thumbprint.
function Test-HttpsRemoved([int]$Port, [string]$Thumbprint) {
    $r = Get-HttpsRemains $Port $Thumbprint
    -not $r.Removable.Count -and -not $r.Stays.Count
}
# The ports with a binding of the dashboard that this account could remove (no address there is reserved for another
# account), with the bound certificate. Not -Port when -Named: the config names that one. Nothing when the bindings
# cannot be listed. -Text and -Reserved (port = state of its addresses) stand in for the questions to Windows.
function Get-HttpsLeftover {
    param([int]$Port, [bool]$Named, $Text = $null, [hashtable]$Reserved = $null)
    if ($null -eq $Text) {
        $Text = Show-DashHttp 'sslcert'
        if ($LASTEXITCODE -ne 0) { return }
    }
    $sid = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value
    foreach ($b in @(Find-DashBindingAll $Text $script:HttpsAppId)) {
        $n, $hash = $b -split ' '
        if ($Named -and [int]$n -eq $Port) { continue }
        $state = if ($null -ne $Reserved) { $Reserved[[int]$n] } else { Get-DashReserved ([int]$n) $sid }
        if ($state -ne 'other') { [pscustomobject]@{ Port = [int]$n; Thumbprint = $hash } }
    }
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

# Why a dashboard with this config (a hashtable) would not start because of HTTPS, as lines to print, or nothing. For a
# start in a hidden console, where nobody sees the message of Start-Dashboard.ps1.
function Get-HttpsStartProblem([hashtable]$Config) {
    try { if (-not (Get-HttpsSetting $Config)) { return } } catch { return $_.Exception.Message }
    $port = if ($Config['port']) { [int]$Config['port'] } else { 8787 }
    $s = Get-HttpsState $port ([string]$Config['httpsThumbprint'])
    if ($s.State -in 'ok', 'expiring', 'expired') { return }
    (Get-HttpsCheckLine $s.State $port $s.NotAfter $s.Detail).Text
    # -Https refuses a port with another reservation, so it is no repair for that.
    if ($s.State -ne 'other-reservation') { 'To repair it, run: pwsh -File .\Setup.ps1 -Https' }
}

# Why the step as administrator would refuse this port, or nothing. Setup asks before it asks for the rights: the message
# of that step is in a hidden window. The step checks it again itself.
function Get-HttpsPortProblem([int]$Port, [string]$Sid) {
    $look = 'Look at it with: netsh http show urlacl. Choose another port (-Port).'
    if ((Get-DashReserved $Port $Sid) -eq 'other') { return "HTTPS cannot be set up on port ${Port}: the port is reserved for another account. $look" }
    if ((Get-DashBinding $Port $script:HttpsAppId) -eq 'other') { return "HTTPS cannot be set up: port $Port has a certificate binding of another program. Choose another port (-Port)." }
    $others = @(Get-DashOtherReservation $Port)
    if ($others -contains '?') { return 'HTTPS cannot be set up: the address reservations of Windows could not be read (netsh http show urlacl).' }
    if ($others.Count) { return "HTTPS cannot be set up: port $Port has another address reservation: $($others -join ', '). The account that it names could listen behind the certificate. $look" }
}

function Get-HttpsUrlText([int]$Port) { $u = @(Get-DashUrl $Port); "$($u[0]), $($u[1]) and $($u[2])" }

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
        'no-reservation' { "the addresses $(Get-HttpsUrlText $Port) are not reserved for your account alone" }
        'part-reservation' { "not all of the addresses $(Get-HttpsUrlText $Port) are reserved for your account, so another account could listen on the others (version 1.1.0 reserved only the first)" }
        'other-reservation' {
            if ($Detail -eq '?') { 'the address reservations of Windows could not be read (netsh http show urlacl)' }
            else { "port $Port has another address reservation ($Detail), so the account that it names could listen behind the certificate. Look at it with: netsh http show urlacl" }
        }
        default { "the state is not known ($State)" }
    }
}
