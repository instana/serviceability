<#
(c) Copyright IBM Corp. 2026
#>
<#
Replace the Instana agent key in ONE backend configuration file.

  - Only the "key=" line of one com.instana.agent.main.sender.Backend*.cfg file
    is changed. The download key (etc\mvn-settings.xml) is never touched.
  - The agent service is not restarted. It reads the file while it is running.
  - Nothing is written until every check has passed. Use -DryRun first.

Written for the Windows PowerShell 4.0 feature set (Windows Server 2012 R2 and
Windows 8.1 are the oldest supported systems). It must not use anything added in
PowerShell 5.0 or later. Run  .\Replace-AgentKey.ps1 -Help  for the options.

The arguments are parsed by hand (not with a param block) so that every
mistake exits with code 2 and the same messages as the Linux and AIX scripts.
#>

$ScriptName = 'Replace-AgentKey.ps1'
$Version = '1.0.0'
$PlatformName = 'Windows'
$BackendPrefix = 'com.instana.agent.main.sender.Backend'
$BackendPattern = $BackendPrefix + '*.cfg'

# Exit codes (see the section "Exit codes" in -Help).
$EX_OK = 0
$EX_USAGE = 2
$EX_ENV = 3
$EX_NOTFOUND = 4
$EX_CONTENT = 5
$EX_FS = 6

$script:LogFile = ''
$script:Changed = $false
$script:TmpFile = ''
$script:IsWin = ([Environment]::OSVersion.Platform -eq [PlatformID]::Win32NT)
$script:Latin1 = [Text.Encoding]::GetEncoding(28591)   # one byte <-> one char, so every byte is kept as it was
$script:Utf8NoBom = New-Object Text.UTF8Encoding $false
$script:RunUser = [Environment]::UserName

# ---------------------------------------------------------------------------
# Output and logging. A key is never passed to these functions.
# ---------------------------------------------------------------------------
function Write-Log([string]$Text) {
    if ($script:LogFile -eq '') { return }
    try {
        $line = (Get-Date -Format 'yyyy-MM-dd HH:mm:ss') + ' ' + $script:RunUser + ' ' + $Text + "`r`n"
        [IO.File]::AppendAllText($script:LogFile, $line, $script:Utf8NoBom)
    } catch { }
}
function Out-Line([string]$Text) { [Console]::Out.WriteLine($Text); Write-Log $Text }
function Err-Line([string]$Text) { [Console]::Error.WriteLine($Text); Write-Log $Text }
function Out-Check([string]$Text) { if ($script:VerboseOn) { Out-Line ('  [check] ' + $Text) } }
function Out-Dry([string]$Text) { Out-Line ('[DRY RUN] ' + $Text) }

# Stop-Run CODE LINE1 [LINE2 ...]   The first line gets the "ERROR: " prefix.
function Stop-Run([int]$Code, [string[]]$Lines) {
    $first = $true
    foreach ($l in $Lines) {
        if ($first) { Err-Line ('ERROR: ' + $l); $first = $false } else { Err-Line $l }
    }
    if (-not $script:Changed) { Err-Line 'No changes were made.' }
    throw ('AKR_EXIT:' + $Code)
}
function Stop-Usage([string]$Text) {
    Stop-Run $EX_USAGE @($Text, ('Run  .\' + $ScriptName + ' -Help  to see the options.'))
}

function Show-Usage {
@"
Usage: .\$ScriptName -KeyFile FILE [-BackendFile NAME] [options]

Replaces the Instana AGENT key in one backend configuration file
(com.instana.agent.main.sender.Backend*.cfg). The DOWNLOAD key
(etc\mvn-settings.xml) is NOT changed. The agent is not restarted: it reads
the file while it is running. If it is not running, the new key is used at the
next start.

Run it locally on the agent host, in an elevated PowerShell (Run as
administrator), or as the account that owns the agent directory.
Try it first with -DryRun.

Key (use exactly one):
  -KeyFile FILE        Read the new key from the first line of FILE. Recommended.
                       FILE must not be readable by non-administrators.
  -Key VALUE           Pass the new key as an argument (text or SecureString).
                       Not recommended: it can end up in the PowerShell history.
  INSTANA_NEW_AGENT_KEY  Environment variable holding the new key.

Target:
  -BackendFile NAME    The file to change, for example
                       com.instana.agent.main.sender.Backend.cfg. Required if
                       the agent has more than one backend file. Run the script
                       once per backend file, with the key for that backend.
  -AgentHome PATH      The agent directory (the one that contains etc\ and bin\).
                       Default: the folder from the registry value
                       HKLM\Software\Instana\Agent\SetupPath plus instana-agent
                       (set by the MSI installer). Required for zip installs
                       or any other location.

Other options:
  -DryRun              Run every check, show what would change, write nothing.
  -BackupDir PATH      Where to save the original file. Default: a directory
                       named agent-key-backup next to the agent home. It must be
                       outside etc\instana. The backup gets the access rules of
                       the original and contains the OLD key, so delete it after
                       you have verified the result.
  -NoBackup            Do not save the original file.
  -LogFile PATH        Also write the output to PATH. It never contains a key.
  -Verbose             Show every check as it runs.
  -Help                Show this text.
  -Version             Show the version.

Example, one agent with two backends:
  .\$ScriptName -KeyFile .\key-a -BackendFile com.instana.agent.main.sender.Backend.cfg
  .\$ScriptName -KeyFile .\key-b -BackendFile com.instana.agent.main.sender.Backend-2.cfg

If the key line uses an environment variable (key=`${env:INSTANA_KEY}) the
script stops and changes nothing: it cannot update such a key automatically.

Exit codes:
  0  Key replaced, already up to date, or dry-run succeeded.
  2  Invalid usage or key (unknown option, missing or conflicting key source,
     invalid key, key file readable by others).
  3  The key line uses an environment variable.
  4  Agent directory or backend file not found, or several backend files and
     none chosen with -BackendFile.
  5  Unexpected file content (no key line, more than one, or a line continuation).
  6  File system or permission error (including running as the wrong user).
     The original file is left in place.
"@ | ForEach-Object { [Console]::Out.WriteLine($_) }
}

# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------
function Get-FullPath([string]$Path) {
    # .NET resolves relative paths against the process directory, which is not the
    # PowerShell location (for example C:\Windows\System32 in an elevated window).
    if (-not [IO.Path]::IsPathRooted($Path)) { $Path = Join-Path (Get-Location).ProviderPath $Path }
    $p = [IO.Path]::GetFullPath($Path)
    $root = [IO.Path]::GetPathRoot($p)
    if ($p.Length -gt $root.Length) { $p = $p.TrimEnd([char]'\', [char]'/') }
    return $p
}
function Get-PathComparison {
    if ($script:IsWin) { return [StringComparison]::OrdinalIgnoreCase }
    return [StringComparison]::Ordinal
}
function Test-PathInside([string]$Path, [string]$Dir) {
    $cmp = Get-PathComparison
    if ([string]::Equals($Path, $Dir, $cmp)) { return $true }
    $prefix = $Dir.TrimEnd([char]'\', [char]'/') + [IO.Path]::DirectorySeparatorChar
    return $Path.StartsWith($prefix, $cmp)
}

# "key of N characters". Only the length is shown, never any part of the key.
function Describe-Key([string]$Value) {
    if ($Value.Length -eq 0) { return 'empty value' }
    return ('key of ' + $Value.Length + ' characters')
}

# Reads a file as bytes and splits it into lines that keep their own line ending.
# Returns a hashtable: Bom (string), Lines (array of @{Text; Eol}), Bytes.
function Read-CfgFile([string]$Path) {
    $bytes = [IO.File]::ReadAllBytes($Path)
    if ($bytes.Length -ge 2 -and (($bytes[0] -eq 0xFF -and $bytes[1] -eq 0xFE) -or ($bytes[0] -eq 0xFE -and $bytes[1] -eq 0xFF))) {
        return @{ Utf16 = $true }
    }
    $text = $script:Latin1.GetString($bytes)
    $bom = ''
    if ($bytes.Length -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF) {
        $bom = $text.Substring(0, 3)
        $text = $text.Substring(3)
    }
    $lines = New-Object Collections.ArrayList
    if ($text.Length -gt 0) {
        $parts = [regex]::Split($text, '(?<=\n)')
        foreach ($part in $parts) {
            if ($part.Length -eq 0) { continue }
            $content = [regex]::Replace($part, '\r?\n\z', '')
            $eol = $part.Substring($content.Length)
            [void]$lines.Add(@{ Text = $content; Eol = $eol })
        }
    }
    return @{ Utf16 = $false; Bom = $bom; Lines = $lines }
}

$KeyLineRegex = '^[ \t]*key[ \t]*[=:][ \t]*'
function Test-KeyLine([string]$Text) { return [regex]::IsMatch($Text, '^[ \t]*key[ \t]*[=:]') }
function Get-KeyValue([string]$Text) {
    $v = [regex]::Replace($Text, $KeyLineRegex, '')
    return [regex]::Replace($v, '[ \t]+\z', '')
}
function Get-CfgField($Cfg, [string]$Name) {
    foreach ($l in $Cfg.Lines) {
        $m = [regex]::Match($l.Text, '^[ \t]*' + $Name + '[ \t]*[=:][ \t]*(.*)$')
        if ($m.Success) { return $m.Groups[1].Value.Trim() }
    }
    return ''
}

function Get-Sha256([byte[]]$Bytes) {
    $sha = [Security.Cryptography.SHA256]::Create()
    try { return [BitConverter]::ToString($sha.ComputeHash($Bytes)) } finally { $sha.Dispose() }
}

function Test-Elevated {
    if (-not $script:IsWin) { return ([Environment]::UserName -eq 'root') }
    $id = [Security.Principal.WindowsIdentity]::GetCurrent()
    $p = New-Object Security.Principal.WindowsPrincipal($id)
    return $p.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

# True if the current user can open the file for writing.
function Test-FileWritable([string]$Path) {
    try {
        $fs = [IO.File]::Open($Path, [IO.FileMode]::Open, [IO.FileAccess]::ReadWrite, ([IO.FileShare]::ReadWrite -bor [IO.FileShare]::Delete))
        $fs.Close()
        return $true
    } catch { return $false }
}

# Windows only: access rules of a file as text, and its owner.
function Get-AccessText([string]$Path) {
    if (-not $script:IsWin) { return '' }
    return (Get-Acl -LiteralPath $Path).GetSecurityDescriptorSddlForm('Access')
}
function Get-OwnerText([string]$Path) {
    if (-not $script:IsWin) { return '' }
    return (Get-Acl -LiteralPath $Path).Owner
}

# Windows only: true if Everyone, Authenticated Users or Users can read the file.
function Test-ReadableByOthers([string]$Path) {
    if (-not $script:IsWin) { return $false }
    $others = @('S-1-1-0', 'S-1-5-11', 'S-1-5-32-545')
    $readBits = [int]([Security.AccessControl.FileSystemRights]::ReadData)
    foreach ($rule in (Get-Acl -LiteralPath $Path).Access) {
        if ($rule.AccessControlType -ne [Security.AccessControl.AccessControlType]::Allow) { continue }
        try { $sid = $rule.IdentityReference.Translate([Security.Principal.SecurityIdentifier]).Value } catch { continue }
        if (($others -contains $sid) -and ((([int]$rule.FileSystemRights) -band $readBits) -ne 0)) { return $true }
    }
    return $false
}

# Windows only: give $Target the same access rules as $Source.
function Copy-AccessRules([string]$Source, [string]$Target) {
    if (-not $script:IsWin) { return }
    $sddl = (Get-Acl -LiteralPath $Source).GetSecurityDescriptorSddlForm('Access')
    $acl = Get-Acl -LiteralPath $Target
    $acl.SetSecurityDescriptorSddlForm($sddl, [Security.AccessControl.AccessControlSections]::Access)
    Set-Acl -LiteralPath $Target -AclObject $acl
}

# Runs the whole job. Returns the exit code. Throws AKR_EXIT:n through Stop-Run.
function Invoke-Main([object[]]$Arguments) {
    $keyArg = $null; $keyArgSet = $false
    $keyFile = ''; $keyFileSet = $false
    $backendArg = ''; $agentHome = ''; $backupDir = ''
    $noBackup = $false; $dryRun = $false
    $script:VerboseOn = $false
    $wantHelp = $false; $wantVersion = $false

    Out-Line ($ScriptName + ' ' + $Version + ' (' + $PlatformName + ')')

    # ---- parse the arguments by hand ---------------------------------------
    $i = 0
    while ($i -lt $Arguments.Count) {
        $raw = $Arguments[$i]
        $name = ''
        $inline = $null
        if ($raw -is [string] -and $raw.StartsWith('-')) {
            $name = $raw.TrimStart('-')
            $c = $name.IndexOf(':')
            if ($c -gt 0) { $inline = $name.Substring($c + 1); $name = $name.Substring(0, $c) }
            $name = $name.ToLower()
        } else {
            Stop-Usage 'Unexpected argument. Options start with a dash, for example -KeyFile FILE.'
        }
        $takesValue = @('key', 'keyfile', 'backendfile', 'agenthome', 'backupdir', 'logfile') -contains $name
        $value = $null
        if ($takesValue) {
            if ($null -ne $inline) { $value = $inline; $i++ }
            elseif ($i + 1 -lt $Arguments.Count) { $value = $Arguments[$i + 1]; $i += 2 }
            else { Stop-Usage ('-' + $name + ' needs a value.') }
        } else { $i++ }
        switch ($name) {
            'key'         { $keyArg = $value; $keyArgSet = $true }
            'keyfile'     { $keyFile = [string]$value; $keyFileSet = $true }
            'backendfile' { $backendArg = [string]$value }
            'agenthome'   { $agentHome = [string]$value }
            'backupdir'   { $backupDir = [string]$value }
            'logfile'     { $script:LogFile = [string]$value }
            'nobackup'    { $noBackup = $true }
            'dryrun'      { $dryRun = $true }
            'verbose'     { $script:VerboseOn = $true }
            'help'        { $wantHelp = $true }
            'version'     { $wantVersion = $true }
            default       { Stop-Usage ('Unknown option: ' + $raw) }
        }
    }
    if ($wantVersion) { return $EX_OK }
    if ($wantHelp) { Show-Usage; return $EX_OK }

    if ($script:LogFile -ne '') { $script:LogFile = Get-FullPath $script:LogFile }
    if ($script:LogFile -ne '') {
        try { [IO.File]::AppendAllText($script:LogFile, '', $script:Utf8NoBom) }
        catch { Stop-Run $EX_FS @(('Cannot write to the log file: ' + $script:LogFile)) }
        Write-Log ($ScriptName + ' ' + $Version + ' (' + $PlatformName + ')')
    }
    if ($dryRun) { Out-Dry 'Dry-run: every check runs, nothing is written.' }

    # ---- check 1: the new key ----------------------------------------------
    Out-Check 'key source'
    $envKey = [Environment]::GetEnvironmentVariable('INSTANA_NEW_AGENT_KEY')
    $sources = 0
    if ($keyArgSet) { $sources++ }
    if ($keyFileSet) { $sources++ }
    if ($null -ne $envKey) { $sources++ }
    if ($sources -eq 0) { Stop-Usage 'No key given. Use -KeyFile FILE (recommended), -Key VALUE or the INSTANA_NEW_AGENT_KEY environment variable.' }
    if ($sources -gt 1) { Stop-Usage 'More than one key source given (-Key, -KeyFile, INSTANA_NEW_AGENT_KEY). Use exactly one.' }

    $newKey = ''
    if ($keyArgSet) {
        if ($keyArg -is [Security.SecureString]) {
            $bstr = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($keyArg)
            try { $newKey = [Runtime.InteropServices.Marshal]::PtrToStringBSTR($bstr) }
            finally { [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($bstr) }
        } else {
            $newKey = [string]$keyArg
            Err-Line 'NOTICE: -Key can leave the key in the PowerShell history. Prefer -KeyFile.'
        }
    } elseif ($keyFileSet) {
        $keyFile = Get-FullPath $keyFile
        if (-not (Test-Path -LiteralPath $keyFile -PathType Leaf)) { Stop-Usage ('Key file not found or not a regular file: ' + $keyFile) }
        if (Test-ReadableByOthers $keyFile) {
            Stop-Usage ('Key file must not be readable by non-administrators: ' + $keyFile)
        }
        try { $content = [IO.File]::ReadAllText($keyFile) }
        catch {
            Stop-Run $EX_USAGE @(('Key file is not readable: ' + $keyFile),
                ('Check that your account can open it:  Get-Content ''' + $keyFile + ''''),
                ('If it cannot, give your account read access:  icacls ''' + $keyFile + ''' /grant "${env:USERNAME}:(R)"'),
                ('Run  .\' + $ScriptName + ' -Help  to see the options.'))
        }
        $newKey = (($content -split "`n")[0]).TrimEnd("`r")
    } else {
        $newKey = $envKey
    }
    if ($newKey.Length -eq 0) { Stop-Usage 'The new key is empty.' }

    # ---- check 2: agent home ------------------------------------------------
    Out-Check 'agent home'
    if ($agentHome -eq '') {
        $setup = $null
        if ($script:IsWin) {
            try {
                $base = [Microsoft.Win32.RegistryKey]::OpenBaseKey([Microsoft.Win32.RegistryHive]::LocalMachine, [Microsoft.Win32.RegistryView]::Registry64)
                $sub = $base.OpenSubKey('Software\Instana\Agent')
                if ($null -ne $sub) { $setup = $sub.GetValue('SetupPath'); $sub.Close() }
                $base.Close()
            } catch { $setup = $null }
        }
        if ([string]::IsNullOrEmpty($setup)) {
            Stop-Run $EX_NOTFOUND @('No default agent directory found: the registry value HKLM\Software\Instana\Agent\SetupPath is not set.',
                'If the agent is installed from a zip file or somewhere else, use -AgentHome PATH.')
        }
        $agentHome = Join-Path $setup 'instana-agent'
    }
    if (-not (Test-Path -LiteralPath $agentHome -PathType Container)) {
        Stop-Run $EX_NOTFOUND @(('Agent directory not found: ' + $agentHome),
            'If the agent is installed somewhere else (for example from a zip file), use -AgentHome PATH.')
    }
    $home_ = Get-FullPath $agentHome
    $etcDir = Join-Path (Join-Path $home_ 'etc') 'instana'
    if (-not (Test-Path -LiteralPath $etcDir -PathType Container)) {
        Stop-Run $EX_NOTFOUND @(('This does not look like an Instana agent directory: ' + $etcDir + ' does not exist.'),
            'Use -AgentHome with the directory that contains etc\ and bin\.')
    }

    # ---- check 3: which backend file ---------------------------------------
    Out-Check 'backend files'
    $found = @(Get-ChildItem -LiteralPath $etcDir -Force | Where-Object { (-not $_.PSIsContainer) -and ($_.Name -like $BackendPattern) } | Sort-Object Name)
    if ($found.Count -eq 0) {
        Stop-Run $EX_NOTFOUND @(('No backend configuration file (' + $BackendPattern + ') found in ' + $etcDir + '.'))
    }
    $targetPath = ''
    if ($backendArg -ne '') {
        $beName = $backendArg
        if ($backendArg.IndexOfAny([char[]]@('\', '/')) -ge 0) {
            $beDir = Get-FullPath (Split-Path -Parent $backendArg)
            if (-not [string]::Equals($beDir, $etcDir, (Get-PathComparison))) {
                Stop-Run $EX_NOTFOUND @(('The backend file must be inside ' + $etcDir + ': ' + $backendArg))
            }
            $beName = Split-Path -Leaf $backendArg
        }
        if (-not ($beName -like $BackendPattern)) {
            Stop-Run $EX_NOTFOUND @(('Only ' + $BackendPattern + ' can be changed, not: ' + $beName))
        }
        $match = @($found | Where-Object { [string]::Equals($_.Name, $beName, (Get-PathComparison)) })
        if ($match.Count -eq 0) { Stop-Run $EX_NOTFOUND @(('Backend file not found: ' + (Join-Path $etcDir $beName))) }
        $targetPath = $match[0].FullName
    } elseif ($found.Count -eq 1) {
        $targetPath = $found[0].FullName
    } else {
        Err-Line ('ERROR: Found ' + $found.Count + ' backend configuration files in ' + $etcDir + ':')
        $lastName = ''
        foreach ($f in $found) {
            $cfg = Read-CfgFile $f.FullName
            if ($cfg.Utf16) { $h = ''; $p = '' } else { $h = Get-CfgField $cfg 'host'; $p = Get-CfgField $cfg 'port' }
            Err-Line ('  ' + $f.Name + '     (host=' + $h + ', port=' + $p + ')')
            $lastName = $f.Name
        }
        Err-Line 'One key cannot be applied to more than one backend. Run this script once for'
        Err-Line 'each backend file, using the key for that backend, and choose the file with'
        Err-Line '-BackendFile. For example:'
        Err-Line ('  .\' + $ScriptName + ' -KeyFile .\key-for-' + $lastName + ' -BackendFile ' + $lastName)
        Err-Line 'No changes were made.'
        return $EX_NOTFOUND
    }
    $targetName = Split-Path -Leaf $targetPath
    Out-Check ('target: ' + $targetName)

    # ---- check 4: the key line in that file --------------------------------
    Out-Check 'key line'
    $item = Get-Item -LiteralPath $targetPath -Force
    if (($item.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) {
        Stop-Run $EX_CONTENT @(($targetName + ' is a symbolic link. Replacing it would break the link, so it is not changed.'))
    }
    try { $cfg = Read-CfgFile $targetPath }
    catch { Stop-Run $EX_FS @(('Cannot read ' + $targetPath + ' (running as ' + $script:RunUser + ').')) }
    if ($cfg.Utf16) {
        Stop-Run $EX_CONTENT @(($targetName + ' is saved as UTF-16. The script only handles ANSI and UTF-8 files, so it is not changed.'))
    }
    $keyIdx = New-Object Collections.ArrayList
    for ($n = 0; $n -lt $cfg.Lines.Count; $n++) {
        if (Test-KeyLine $cfg.Lines[$n].Text) { [void]$keyIdx.Add($n) }
    }
    if ($keyIdx.Count -eq 1) {
        $oldValue = Get-KeyValue $cfg.Lines[$keyIdx[0]].Text
        if ($oldValue.Contains('${')) {
            Stop-Run $EX_ENV @('We''ve detected you are using environment variables for the agent key',
                ('(file: ' + $targetName + '), so we can''t update your'),
                'keys automatically.',
                ('Please reach out to Instana support.'))
        }
    } else {
        # an environment reference on any key line is reported first, as on Linux and AIX
        foreach ($ix in $keyIdx) {
            if ((Get-KeyValue $cfg.Lines[$ix].Text).Contains('${')) {
                Stop-Run $EX_ENV @('We''ve detected you are using environment variables for the agent key',
                    ('(file: ' + $targetName + '), so we can''t update your'),
                    'keys automatically.',
                    ('Please reach out to Instana support.'))
            }
        }
    }
    if ($keyIdx.Count -eq 0) { Stop-Run $EX_CONTENT @(('No key= line found in ' + $targetName + '.')) }
    if ($keyIdx.Count -gt 1) { Stop-Run $EX_CONTENT @(('More than one key= line found in ' + $targetName + '. Not guessing which one to change.')) }
    if ($oldValue.EndsWith('\')) {
        Stop-Run $EX_CONTENT @(('The key= line in ' + $targetName + ' continues on the next line (ends with a backslash). Not changed.'))
    }
    $keyLineNo = $keyIdx[0] + 1

    # ---- check 5: already up to date? --------------------------------------
    if ($oldValue -ceq $newKey) {
        Out-Line ('The agent key in ' + $targetPath + ' is already up to date. No changes were made.')
        return $EX_OK
    }

    # ---- check 6: right user, writable, backup location usable -------------
    Out-Check 'user and permissions'
    $origAccess = Get-AccessText $targetPath
    $origOwner = Get-OwnerText $targetPath
    $elevated = Test-Elevated
    if (-not (Test-FileWritable $targetPath)) {
        $who = $origOwner; if ($who -eq '') { $who = 'unknown' }
        if (-not $elevated) {
            Stop-Run $EX_FS @(('No permission to change ' + $targetName + ' (wrong user?). You are ' + $script:RunUser + ' and the file owner is ' + $who + '.'),
                'Run this script in an elevated PowerShell (Run as administrator), or as the account that owns the agent directory.')
        }
        Stop-Run $EX_FS @(('No permission to change ' + $targetName + ' (running as ' + $script:RunUser + ', file owner is ' + $who + ').'))
    }

    $canonBackup = ''
    if (-not $noBackup) {
        if ($backupDir -eq '') { $backupDir = Join-Path (Split-Path -Parent $home_) 'agent-key-backup' }
        $canonBackup = Get-FullPath $backupDir
        if (Test-PathInside $canonBackup $etcDir) {
            Stop-Run $EX_FS @(('The backup directory must be outside ' + $etcDir + ', because the agent watches that directory: ' + $backupDir))
        }
        if (Test-Path -LiteralPath $canonBackup -PathType Container) {
            # Writability of an existing backup directory is checked without leaving a file behind.
            $probePath = Join-Path $canonBackup ('.write-test.' + $PID)
            try {
                $pfs = New-Object IO.FileStream($probePath, [IO.FileMode]::CreateNew, [IO.FileAccess]::Write, [IO.FileShare]::None, 4096, [IO.FileOptions]::DeleteOnClose)
                $pfs.Close()
            } catch {
                Stop-Run $EX_FS @(('The backup directory is not writable: ' + $canonBackup), 'Use -BackupDir PATH, or -NoBackup.')
            }
        } else {
            $bkParent = Split-Path -Parent $canonBackup
            if ([string]::IsNullOrEmpty($bkParent) -or -not (Test-Path -LiteralPath $bkParent -PathType Container)) {
                Stop-Run $EX_FS @(('Cannot create the backup directory ' + $canonBackup + ' (its parent is missing).'), 'Use -BackupDir PATH, or -NoBackup.')
            }
        }
    }

    # ---- dry run stops here -------------------------------------------------
    if ($dryRun) {
        Out-Dry ('File:    ' + $targetPath)
        Out-Dry ('Line:    ' + $keyLineNo + ' (key=)')
        Out-Dry ('Current: ' + (Describe-Key $oldValue))
        Out-Dry ('New:     ' + (Describe-Key $newKey))
        if ($noBackup) { Out-Dry 'Backup:  none (-NoBackup)' } else { Out-Dry ('Backup:  would be saved to ' + $canonBackup + '\') }
        Out-Dry 'No changes were made.'
        return $EX_OK
    }

    # ---- write: back up, build the new file next to the old one, verify, swap
    $backupFile = ''
    if ($noBackup) {
        Err-Line 'WARNING: -NoBackup was used. The original file cannot be recovered.'
    } else {
        try {
            if (-not (Test-Path -LiteralPath $canonBackup -PathType Container)) { [void](New-Item -ItemType Directory -Path $canonBackup) }
            # The backup name must never end in .cfg (the agent could load it).
            $stamp = (Get-Date -Format 'yyyyMMddHHmmss') + '.' + $PID
            $backupFile = Join-Path $canonBackup ($targetName + '.' + $stamp + '.bak')
            Copy-Item -LiteralPath $targetPath -Destination $backupFile
            Copy-AccessRules $targetPath $backupFile
            $b1 = [IO.File]::ReadAllBytes($targetPath); $b2 = [IO.File]::ReadAllBytes($backupFile)
            if ((Get-Sha256 $b1) -ne (Get-Sha256 $b2)) { throw 'backup differs' }
        } catch {
            Stop-Run $EX_FS @(('Backup failed: ' + $canonBackup), 'Use -BackupDir PATH, or -NoBackup.')
        }
        Out-Check 'backup saved'
    }

    $kl = $keyIdx[0]
    $sb = New-Object Text.StringBuilder
    [void]$sb.Append($cfg.Bom)
    for ($n = 0; $n -lt $cfg.Lines.Count; $n++) {
        $text = $cfg.Lines[$n].Text
        if ($n -eq $kl) {
            $m = [regex]::Match($text, $KeyLineRegex)
            $text = $m.Value + $newKey
        }
        [void]$sb.Append($text)
        [void]$sb.Append($cfg.Lines[$n].Eol)
    }
    $newBytes = $script:Latin1.GetBytes($sb.ToString())

    # The temp file also must not end in .cfg.
    $script:TmpFile = Join-Path $etcDir ('.' + $targetName + '.keyupdate.' + $PID + '.tmp')
    try { [IO.File]::WriteAllBytes($script:TmpFile, $newBytes); Copy-AccessRules $targetPath $script:TmpFile }
    catch {
        Stop-Run $EX_FS @('Writing the temporary file failed.', ('The original file was not changed.' + $(if ($backupFile -ne '') { ' Backup: ' + $backupFile } else { '' })))
    }

    Out-Check 'verify temporary file'
    $chk = Read-CfgFile $script:TmpFile
    $fail = ''
    if ($chk.Lines.Count -ne $cfg.Lines.Count) { $fail = 'the line count differs' }
    else {
        for ($n = 0; $n -lt $cfg.Lines.Count; $n++) {
            if ($n -eq $kl) {
                if ((Get-KeyValue $chk.Lines[$n].Text) -cne $newKey -or $chk.Lines[$n].Eol -ne $cfg.Lines[$n].Eol) { $fail = 'the new key was not written correctly' }
            } elseif ($chk.Lines[$n].Text -cne $cfg.Lines[$n].Text -or $chk.Lines[$n].Eol -ne $cfg.Lines[$n].Eol) {
                $fail = 'a line other than the key line differs'
            }
            if ($fail -ne '') { break }
        }
        if ($fail -eq '' -and $chk.Bom -ne $cfg.Bom) { $fail = 'the byte order mark differs' }
    }
    if ($fail -ne '') { Stop-Run $EX_FS @(('Verification failed: ' + $fail + '. The original file was not changed.')) }

    # [NullString]::Value passes a real null (a plain $null is turned into an empty string and rejected).
    try { [IO.File]::Replace($script:TmpFile, $targetPath, [NullString]::Value) }
    catch { Stop-Run $EX_FS @(('Replacing ' + $targetPath + ' failed. The original file was not changed.')) }
    $script:TmpFile = ''
    $script:Changed = $true

    # Final check on the real file. There is no automatic rollback (see -Help).
    Out-Check 'verify result'
    $after = Read-CfgFile $targetPath
    if ((Get-KeyValue $after.Lines[$kl].Text) -cne $newKey) {
        Stop-Run $EX_FS @(('Verification failed after the swap: ' + $targetPath + ' does not hold the new key.'),
            ('Restore it by hand' + $(if ($backupFile -ne '') { ' from ' + $backupFile } else { '' }) + '.'))
    }
    if ($script:IsWin) {
        if ((Get-AccessText $targetPath) -ne $origAccess -or (Get-OwnerText $targetPath) -ne $origOwner) {
            Stop-Run $EX_FS @(('The owner or the access rules of ' + $targetName + ' changed.'),
                ('Fix them by hand' + $(if ($backupFile -ne '') { ' or restore from ' + $backupFile } else { '' }) + '.'))
        }
    }

    Out-Line ('Updated: ' + $targetPath)
    Out-Line ('Line:    ' + $keyLineNo + ' (key=)')
    Out-Line ('Old:     ' + (Describe-Key $oldValue))
    Out-Line ('New:     ' + (Describe-Key $newKey))
    if ($backupFile -ne '') {
        Out-Line ('Backup:  ' + $backupFile)
        Out-Line '         It contains the OLD key. Delete it once you have verified the result.'
    }
    Out-Line 'The download key (etc\mvn-settings.xml) was not changed.'
    Out-Line 'The agent reads this file while it is running, so no restart is needed.'
    Out-Line 'If the agent is not running, the new key is used at the next start.'

    if ($backendArg -ne '' -and $found.Count -gt 1) {
        $others = @($found | Where-Object { $_.FullName -ne $targetPath } | ForEach-Object { $_.Name })
        Out-Line (($found.Count - 1).ToString() + ' other backend file(s) were not changed: ' + ($others -join ' '))
    }
    return $EX_OK
}

# ---------------------------------------------------------------------------
# Entry point: turn every outcome into an exit code, always remove the temp file.
# ---------------------------------------------------------------------------
$exitCode = $EX_FS
try {
    # Select-Object -Last 1: the exit code is the last value returned, even if a stray value leaked.
    $exitCode = [int](Invoke-Main $args | Select-Object -Last 1)
} catch {
    $msg = $_.Exception.Message
    if ($msg -like 'AKR_EXIT:*') {
        $exitCode = [int]($msg.Substring(9))
    } else {
        # Unexpected error. The text can contain paths but never a key.
        Err-Line ('ERROR: Unexpected error: ' + $msg)
        if (-not $script:Changed) { Err-Line 'No changes were made.' }
        $exitCode = $EX_FS
    }
} finally {
    if ($script:TmpFile -ne '') { Remove-Item -LiteralPath $script:TmpFile -Force -ErrorAction SilentlyContinue }
}
exit $exitCode
