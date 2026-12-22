#Requires -Version 7.2
# Optional HTTPS for the dashboard (Setup.ps1 -Https). Dot-source it: . .\tools\Https.ps1
# A localhost port has no owner: while the dashboard does not run, another account can listen on it. With HTTPS the
# browser can tell the two apart, because only SYSTEM and Administrators can use the private key of the certificate.
# Three things on the computer belong to this feature, and need administrator rights to make or remove:
# - a certificate for the name localhost, in the computer's personal store and (public part) in its trusted roots,
# - the binding of that certificate to the port in http.sys, marked with a fixed application id,
# - the reservation of https://localhost:<port>/ for the user, so no other account can listen there.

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
function Get-DashBinding([int]$Port, [string]$AppId) {
    $exe = Join-Path ([Environment]::SystemDirectory) 'netsh.exe'
    Find-DashBinding (& $exe http show sslcert "ipport=0.0.0.0:$Port" | Out-String) $Port $AppId
}
function Get-DashReservation([int]$Port, [string]$Sid) {
    $exe = Join-Path ([Environment]::SystemDirectory) 'netsh.exe'
    Find-DashReservation (& $exe http show urlacl "url=https://localhost:$Port/" | Out-String) $Port $Sid
}
'@
. ([scriptblock]::Create($script:HttpsShared))

# The part that runs as administrator. It reads $port, $sid, $oldPort, $oldThumb, $remove, $subject and $appId, which
# Get-HttpsElevatedCommand puts in front of it. It touches only what this feature made: a binding with the fixed
# application id, a reservation for this account alone, and a certificate with the saved or bound hash and the fixed subject.
$script:HttpsElevatedBody = @'
& {
    $ErrorActionPreference = 'Stop'
    $netsh = Join-Path ([Environment]::SystemDirectory) 'netsh.exe'
    function Remove-DashHttps([int]$Port, [string]$Thumb) {
        $bound = Get-DashBinding $Port $appId
        $thumbs = @($Thumb)
        if ($bound -and $bound -ne 'other') {
            & $netsh http delete sslcert "ipport=0.0.0.0:$Port" | Out-Null
            $thumbs += $bound
        }
        if ((Get-DashReservation $Port $sid) -eq 'ours') { & $netsh http delete urlacl "url=https://localhost:$Port/" | Out-Null }
        foreach ($t in $thumbs | Where-Object { $_ -match '^[0-9A-Fa-f]{40}$' } | Select-Object -Unique) {
            foreach ($store in 'My', 'Root') {
                $path = "Cert:\LocalMachine\$store\$t"
                $cert = Get-Item -LiteralPath $path -ErrorAction SilentlyContinue
                if (-not $cert -or $cert.Subject -ne $subject) { continue }
                if ($store -eq 'My') { Remove-Item -LiteralPath $path -DeleteKey } else { Remove-Item -LiteralPath $path }
            }
        }
    }
    if (-not $remove) {
        if ((Get-DashBinding $port $appId) -eq 'other') { throw "Port $port has a certificate binding of another program. Nothing was changed. Choose another port." }
        if ((Get-DashReservation $port $sid) -eq 'other') { throw "https://localhost:$port/ is reserved by another program or for another account. Nothing was changed. Choose another port." }
    }
    if ($oldPort) { Remove-DashHttps $oldPort $oldThumb }
    Remove-DashHttps $port $oldThumb
    if ($remove) { return }
    # For the name localhost only, for servers only, not a certificate authority ({hex}3000 is "CA: no"), and the
    # private key stays on this computer, where only SYSTEM and Administrators can use it.
    $cert = New-SelfSignedCertificate -Subject $subject -DnsName 'localhost' -CertStoreLocation 'Cert:\LocalMachine\My' `
        -KeyExportPolicy NonExportable -KeyAlgorithm RSA -KeyLength 2048 -HashAlgorithm SHA256 -KeyUsage DigitalSignature, KeyEncipherment `
        -NotAfter (Get-Date).AddYears(5) -TextExtension @('2.5.29.37={text}1.3.6.1.5.5.7.3.1', '2.5.29.19={critical}{hex}3000')
    try {
        # The public part only goes to the trusted roots.
        $public = New-Object Security.Cryptography.X509Certificates.X509Certificate2 (, $cert.RawData)
        $roots = [Security.Cryptography.X509Certificates.X509Store]::new('Root', [Security.Cryptography.X509Certificates.StoreLocation]::LocalMachine)
        $roots.Open([Security.Cryptography.X509Certificates.OpenFlags]::ReadWrite)
        try { $roots.Add($public) } finally { $roots.Close() }
        & $netsh http add sslcert "ipport=0.0.0.0:$port" "certhash=$($cert.Thumbprint)" "appid=$appId" 'certstorename=MY' | Out-Null
        if ($LASTEXITCODE) { throw "netsh did not bind the certificate to port $port." }
        & $netsh http add urlacl "url=https://localhost:$port/" "sddl=D:(A;;GX;;;$sid)" | Out-Null
        if ($LASTEXITCODE) { throw "netsh did not reserve https://localhost:$port/." }
    }
    catch { Remove-DashHttps $port $cert.Thumbprint; throw }
}
'@

function ConvertTo-HttpsPort($Port) {
    $n = 0
    if ("$Port" -cnotmatch '\A[0-9]{4,5}\z' -or -not [int]::TryParse("$Port", [ref]$n) -or $n -lt 1024 -or $n -gt 65535) { throw 'The port must be a whole number from 1024 to 65535.' }
    $n
}

<#
.SYNOPSIS
    The text of the command that runs as administrator: it makes the certificate, the binding and the reservation for a
    port, or (-Remove) takes them away. Built from constants and checked values only, so it runs no file of the dashboard folder.
.PARAMETER OldPort
    A port whose binding and reservation go away too (after a port change). 0 = none.
.PARAMETER OldThumbprint
    The certificate that setup saved before; it is removed. Empty = none.
#>
function Get-HttpsElevatedCommand {
    param([Parameter(Mandatory)]$Port, [Parameter(Mandatory)][string]$Sid, $OldPort = 0, [string]$OldThumbprint = '', [switch]$Remove)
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
    (($head -join "`n") + "`n" + $script:HttpsShared + "`n" + $script:HttpsElevatedBody) -replace "`r`n", "`n"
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
# Reserved: 'ours', 'other' or nothing. Cert: the certificate with the saved thumbprint, or nothing.
# 'ok', or 'expiring' (30 days ahead) and 'expired', or what is missing.
function Resolve-HttpsState {
    param([string]$Thumbprint, $Bound, $Reserved, $Cert, [bool]$Trusted, [datetime]$Now = [datetime]::Now)
    if (-not $Bound) { return 'no-binding' }
    if ($Thumbprint -notmatch '\A[0-9A-Fa-f]{40}\z' -or $Bound -ne $Thumbprint) { return 'other-binding' }
    if (-not $Cert) { return 'no-certificate' }
    if (Get-HttpsCertProblem $Cert) { return 'bad-certificate' }
    if (-not $Trusted) { return 'not-trusted' }
    if ($Reserved -ne 'ours') { return 'no-reservation' }
    if ($Cert.NotAfter -le $Now) { return 'expired' }
    if ($Cert.NotAfter -le $Now.AddDays(30)) { return 'expiring' }
    'ok'
}

# The public part of a certificate in a store of the computer ('My' or 'Root'), or nothing. Needs no special rights.
function Get-HttpsCert([string]$Store, [string]$Thumbprint) {
    if ($Thumbprint -notmatch '\A[0-9A-Fa-f]{40}\z') { return }
    $s = [Security.Cryptography.X509Certificates.X509Store]::new($Store, [Security.Cryptography.X509Certificates.StoreLocation]::LocalMachine)
    try {
        $s.Open([Security.Cryptography.X509Certificates.OpenFlags]'ReadOnly, OpenExistingOnly')
        $s.Certificates.Find([Security.Cryptography.X509Certificates.X509FindType]::FindByThumbprint, $Thumbprint, $false) | Select-Object -First 1
    }
    catch { return }
    finally { $s.Dispose() }
}

# The thumbprint of the dashboard's own binding on a port, or nothing. After the elevated step, setup learns the new
# certificate from it.
function Get-HttpsBoundThumbprint([int]$Port) {
    $bound = Get-DashBinding $Port $script:HttpsAppId
    if ($bound -and $bound -ne 'other') { $bound }
}

# The state for a port and the saved thumbprint, with the end date of the certificate.
function Get-HttpsState([int]$Port, [string]$Thumbprint) {
    $sid = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value
    $cert = Get-HttpsCert 'My' $Thumbprint
    $state = Resolve-HttpsState -Thumbprint $Thumbprint -Bound (Get-DashBinding $Port $script:HttpsAppId) -Reserved (Get-DashReservation $Port $sid) `
        -Cert $cert -Trusted ([bool](Get-HttpsCert 'Root' $Thumbprint))
    [pscustomobject]@{ State = $state; NotAfter = $(if ($cert) { $cert.NotAfter }) }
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
function Get-HttpsCheckLine([string]$State, [int]$Port, $NotAfter) {
    $text = Get-HttpsStateText $State $Port $NotAfter
    switch ($State) {
        'ok' { @{ Level = 'OK'; Text = "HTTPS is on: $text" } }
        'expiring' { @{ Level = 'OPTION'; Text = "HTTPS is on, but $text. -Https makes a new one." } }
        'expired' { @{ Level = 'MISSING'; Text = "HTTPS is on, but $text, so the browser refuses it. -Https makes a new one." } }
        default { @{ Level = 'MISSING'; Text = "HTTPS is on, but $text. The dashboard does not start. -Https repairs it." } }
    }
}

# One state in words, for the check and for the message of a dashboard that does not start.
function Get-HttpsStateText([string]$State, [int]$Port, $NotAfter) {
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
        default { "the state is not known ($State)" }
    }
}
