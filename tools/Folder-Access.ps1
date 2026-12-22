#Requires -Version 7.2
# Who can change the files of the dashboard? The scheduled tasks and the status line run them as this user, so another
# account that can change them can run code as this user. Used by Setup.ps1.

# This user, SYSTEM, Administrators and TrustedInstaller. CREATOR OWNER and OWNER RIGHTS stand for the owner of a file.
function Get-TrustedSid {
    [Security.Principal.WindowsIdentity]::GetCurrent().User.Value
    'S-1-5-18', 'S-1-5-32-544', 'S-1-5-80-956008885-3418522649-1831038044-1853292631-2271478464', 'S-1-3-0', 'S-1-3-4'
}

# The accounts, as SIDs, that have one of these rights on a file or folder. The owner counts too: an owner can always
# change the permissions. '?' when this user cannot read the permissions.
function Get-OtherWriter([string]$Path, [int]$Rights, [switch]$SkipInheritOnly) {
    $trusted = @(Get-TrustedSid)
    try { $acl = Get-Acl -LiteralPath $Path -ErrorAction Stop } catch { return '?' }
    $sids = @($acl.GetOwner([Security.Principal.SecurityIdentifier]).Value)
    foreach ($r in $acl.GetAccessRules($true, $true, [Security.Principal.SecurityIdentifier])) {
        if ($r.AccessControlType -ne 'Allow' -or -not ([int]$r.FileSystemRights -band $Rights)) { continue }
        if ($SkipInheritOnly -and $r.PropagationFlags.HasFlag([Security.AccessControl.PropagationFlags]::InheritOnly)) { continue }
        $sids += $r.IdentityReference.Value
    }
    $sids | Where-Object { $_ -and $_ -notin $trusted } | Select-Object -Unique
}

# WriteData, AppendData, DeleteSubdirectoriesAndFiles, Delete, ChangePermissions, TakeOwnership, and generic write and all.
# -1 in place of these: any access at all, for a folder that must be private.
$script:changeRights = 0x2 -bor 0x4 -bor 0x40 -bor 0x10000 -bor 0x40000 -bor 0x80000 -bor 0x40000000 -bor 0x10000000

# Where a junction or symbolic link leads in the end, or null when the path is no link.
function Get-LinkEnd([string]$Path) {
    $item = Get-Item -LiteralPath $Path -Force -ErrorAction SilentlyContinue
    if (-not $item -or -not $item.LinkTarget) { return }
    $end = $item.ResolveLinkTarget($true)
    if ($end) { $end.FullName }
}

# The folder and all files in it, and where links in it lead. Not data\: Start-Dashboard.ps1 makes that private. Not the
# object store of Git: it is large, and its folder is checked.
function Get-GuardedPath([string]$Root, [switch]$All) {
    $end = Get-LinkEnd $Root
    if ($end) { $Root = $end }
    $Root
    foreach ($top in Get-ChildItem -LiteralPath $Root -Force -ErrorAction SilentlyContinue | Where-Object { $All -or $_.Name -ne 'data' }) {
        $items = @($top)
        if ($top.PSIsContainer -and -not $top.LinkTarget) {
            $inside = @(Get-ChildItem -LiteralPath $top.FullName -Force -ErrorAction SilentlyContinue)
            $items += $inside
            foreach ($d in $inside) {
                if ($d.PSIsContainer -and -not $d.LinkTarget -and -not ($top.Name -eq '.git' -and $d.Name -eq 'objects')) {
                    $items += @(Get-ChildItem -LiteralPath $d.FullName -Recurse -Force -ErrorAction SilentlyContinue)
                }
            }
        }
        foreach ($i in $items) {
            $i.FullName
            if ($i.LinkTarget) { Get-LinkEnd $i.FullName }
        }
    }
}

# The files and folders that another account can change, or whose permissions cannot be read.
# With -All and rights -1: for the data folder, where no other account may read either.
function Get-OpenPath([string]$Root, [int]$Rights = $script:changeRights, [switch]$All) {
    Get-GuardedPath $Root -All:$All | Where-Object { @(Get-OtherWriter $_ $Rights).Count }
}

# The folders above this one. Behind a link on the way, also the folders above the place that it leads to.
function Get-ParentPath([string]$Root) {
    $todo = [Collections.Queue]::new(); $seen = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    $end = Get-LinkEnd $Root
    if ($end) { $Root; $todo.Enqueue([IO.Path]::GetDirectoryName($end)) }
    $todo.Enqueue([IO.Path]::GetDirectoryName($Root))
    while ($todo.Count) {
        for ($p = $todo.Dequeue(); $p -and $seen.Add($p); $p = [IO.Path]::GetDirectoryName($p)) {
            $p
            $end = Get-LinkEnd $p
            if ($end) { $todo.Enqueue($end) }
        }
    }
}

# The first folder above that another account can rename (it could then put its own folder in this place), or null.
# With -Unknown: the first one whose permissions cannot be read.
function Get-OpenParent([string]$Root, [switch]$Unknown) {
    foreach ($p in Get-ParentPath $Root) {
        $rights = 0x40 -bor 0x40000 -bor 0x80000 -bor 0x10000000
        if ([IO.Path]::GetDirectoryName($p)) { $rights = $rights -bor 0x10000 }   # the top of a drive cannot be renamed
        $others = @(Get-OtherWriter $p $rights -SkipInheritOnly)
        if ($others.Count -and ($others[0] -eq '?') -eq [bool]$Unknown) { return $p }
    }
}

# True when the folder does not take rules from its parent and no other account has any access to it or its files.
function Test-PrivateFolder([string]$Path) {
    try { (Get-Acl -LiteralPath $Path -ErrorAction Stop).AreAccessRulesProtected -and -not @(Get-OpenPath $Path -1 -All).Count }
    catch { $false }   # not readable: not known to be private
}

# Only this user, SYSTEM and Administrators keep access. Rules that deny access stay.
function Protect-Folder([string]$Root, [int]$Rights = $script:changeRights, [switch]$All) {
    $sid = [Security.Principal.SecurityIdentifier]
    $me = [Security.Principal.WindowsIdentity]::GetCurrent().User
    $inherit = [Security.AccessControl.InheritanceFlags]'ContainerInherit, ObjectInherit'
    $end = Get-LinkEnd $Root
    if ($end) { $Root = $end }
    $now = $Root
    try {
        $old = Get-Acl -LiteralPath $Root -ErrorAction Stop
        $new = [Security.AccessControl.DirectorySecurity]::new()
        $new.SetAccessRuleProtection($true, $false)
        foreach ($r in $old.GetAccessRules($true, $true, $sid)) { if ($r.AccessControlType -eq 'Deny') { $new.AddAccessRule($r) } }
        foreach ($id in $me, $sid::new('S-1-5-18'), $sid::new('S-1-5-32-544')) {
            $new.AddAccessRule([Security.AccessControl.FileSystemAccessRule]::new($id, 'FullControl', $inherit, 'None', 'Allow'))
        }
        if ($old.GetOwner($sid).Value -notin @(Get-TrustedSid)) { $new.SetOwner($me) }
        # Windows passes the new rules on to everything inside that inherits.
        [IO.FileSystemAclExtensions]::SetAccessControl([IO.DirectoryInfo]::new($Root), $new)

        # What is still open has rules or an owner of its own. It gets the rules of the folder instead. Links and what is
        # outside the folder stay as they are: a link can lead to anything.
        foreach ($p in @(Get-OpenPath $Root $Rights -All:$All)) {
            $item = Get-Item -LiteralPath $p -Force
            if ($item.LinkTarget -or -not $p.StartsWith($Root.TrimEnd('\') + '\', [StringComparison]::OrdinalIgnoreCase)) { continue }
            $now = $p
            $acl = Get-Acl -LiteralPath $p -ErrorAction Stop
            foreach ($o in @(Get-OtherWriter $p $Rights)) { $acl.PurgeAccessRules($sid::new($o)) }
            $acl.SetAccessRuleProtection($false, $false)
            if ($acl.GetOwner($sid).Value -notin @(Get-TrustedSid)) { $acl.SetOwner($me) }
            [IO.FileSystemAclExtensions]::SetAccessControl($item, $acl)
        }
    }
    catch {
        $user = [Security.Principal.WindowsIdentity]::GetCurrent().Name
        throw "Windows did not let you change the permissions of $now ($($_.Exception.Message)). If it was made as administrator, run this once in an elevated PowerShell, then try again: icacls `"$Root`" /setowner `"$user`" /T"
    }
    $left = @(Get-OpenPath $Root $Rights -All:$All)
    if ($left.Count) { throw "Other accounts still have access to $($left[0]), or its permissions cannot be read. It may be behind a link, or the drive does not support permissions. A folder in your user profile does not have this problem." }
}
