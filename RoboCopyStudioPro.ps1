<#
.SYNOPSIS
    RoboCopy Studio Pro — a portable WPF front end for Robocopy.
.DESCRIPTION
    Portable: no installer, no service, no registry. Jobs, settings, history and logs live in a
    "RoboCopyStudioPro-Data" folder next to this script. Scheduled jobs are Windows scheduled tasks
    that run this script with -RunJob <id>.

    Run:           powershell.exe -ExecutionPolicy Bypass -File .\RoboCopyStudioPro.ps1
    Scheduled run: powershell.exe -File .\RoboCopyStudioPro.ps1 -RunJob 101   (used by Task Scheduler)

    Works on Windows PowerShell 5.1 and PowerShell 7 (Windows).
.NOTES
    Version and release date: $script:AppVersion / $script:AppReleaseDate below. Every change is listed in CHANGELOG.md.
.PARAMETER RunJob
    Run one saved job without the UI (used by scheduled tasks). Exit code = robocopy's exit code.
.PARAMETER LibraryOnly
    Load the functions only (used internally by background runspaces).
#>
[CmdletBinding()]
param(
    [int]$RunJob = 0,
    [switch]$LibraryOnly,
    [string]$DataDir = '',
    [switch]$Elevated          # set on the relaunch that asked for administrator rights, so it never asks again
)

# Get rid of the console window at the very first moment, but only when this process owns it alone (double-click,
# "Run with PowerShell", a shortcut). A terminal you already had open is left alone.
#  - Classic console: hide it.
#  - Windows Terminal (default on Windows 11): it can't be hidden from inside, so relaunch with no window at all
#    (conhost --headless) and exit; the Terminal window closes immediately.
# Compiling C# with Add-Type runs the compiler (1-3 s each, more where antivirus scans it). The portable exe
# carries these helpers precompiled and writes them next to this script; the file name holds a hash of the C#
# sources below, so a stale copy is never used. Without it (plain .ps1), they're compiled in memory as before.
$script:RcsNativeHash = '9ec93d8a93e14ecb'
function Import-RcsCompiledType([string]$TypeName, [string]$Source) {
    if ($TypeName -as [type]) { return }
    try {
        $dll = Join-Path $PSScriptRoot ('RoboCopyStudioPro.Native-' + $script:RcsNativeHash + '.dll')
        if ($PSScriptRoot -and (Test-Path -LiteralPath $dll)) { Add-Type -Path $dll -ErrorAction Stop }
    } catch {}
    if (-not ($TypeName -as [type])) { Add-Type -TypeDefinition $Source }
}

# Started from the portable exe there's no console at all, so this step is skipped.
if (-not $LibraryOnly -and $RunJob -le 0 -and -not $env:RCS_LAUNCHER) {
    try {
        if (-not ('RcsEarlyConsole' -as [type])) {
            Import-RcsCompiledType 'RcsEarlyConsole' 'using System;using System.Runtime.InteropServices;public static class RcsEarlyConsole{[DllImport("kernel32.dll")]static extern IntPtr GetConsoleWindow();[DllImport("kernel32.dll")]static extern uint GetConsoleProcessList(uint[] l,uint c);[DllImport("user32.dll")]static extern bool ShowWindow(IntPtr h,int n);public static bool Owned(){uint[] l=new uint[8];return GetConsoleWindow()!=IntPtr.Zero && GetConsoleProcessList(l,8)==1;}public static void Hide(){ShowWindow(GetConsoleWindow(),0);}}'
        }
        if ([RcsEarlyConsole]::Owned()) {
            $conhost = Join-Path $env:SystemRoot 'System32\conhost.exe'
            if ($env:WT_SESSION -and (Test-Path -LiteralPath $conhost) -and [Environment]::OSVersion.Version.Build -ge 17763) {
                $self = (Get-Process -Id $PID).Path
                $relaunch = '--headless "' + $self + '" -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File "' + $PSCommandPath + '"'
                if ($DataDir) { $relaunch += ' -DataDir "' + $DataDir + '"' }
                if ($Elevated) { $relaunch += ' -Elevated' }
                $env:WT_SESSION = $null      # the child must not think it's in Windows Terminal (would relaunch forever)
                Start-Process -FilePath $conhost -ArgumentList $relaunch
                exit
            }
            [RcsEarlyConsole]::Hide()
        }
    } catch {}
}

#region ===== Core: paths, storage, secrets =====
$script:AppName    = 'RoboCopy Studio Pro'
# ---- VERSION: the single source of truth. Change both lines together and add a matching CHANGELOG.md entry
# ---- ("## [X.Y.Z] - YYYY-MM-DD") in CHANGELOG.md. Change both together.
$script:AppVersion     = '1.4.7'
$script:AppReleaseDate = '2026-12-27'
function Get-RcsVersionText { return "v$script:AppVersion ($script:AppReleaseDate)" }
$script:IsPS5      = $PSVersionTable.PSVersion.Major -lt 6

function Get-RcsScriptPath {
    if ($script:RcsScriptPath) { return $script:RcsScriptPath }
    if ($PSCommandPath) { return $PSCommandPath }
    return $MyInvocation.ScriptName
}

function Test-RcsWritable([string]$Dir) {
    try {
        if (-not (Test-Path -LiteralPath $Dir)) { New-Item -ItemType Directory -Path $Dir -Force -ErrorAction Stop | Out-Null }
        $probe = Join-Path $Dir ('.write-test-' + [guid]::NewGuid().ToString('N'))
        [IO.File]::WriteAllText($probe, 'x')
        Remove-Item -LiteralPath $probe -Force -ErrorAction SilentlyContinue
        return $true
    } catch { return $false }
}

function Initialize-RcsDataDir([string]$Override = '') {
    # Portable: data lives next to the script. Falls back to %LOCALAPPDATA% if that folder is read-only.
    # Scheduled tasks pass -DataDir so they always read the same folder the UI used.
    if ($Override) {
        $script:DataDir = $Override
        if (-not (Test-Path -LiteralPath $Override)) { New-Item -ItemType Directory -Path $Override -Force | Out-Null }
    } else {
        $scriptDir = Split-Path -Parent (Get-RcsScriptPath)
        $portable  = Join-Path $scriptDir 'RoboCopyStudioPro-Data'
        if (Test-RcsWritable $portable) { $script:DataDir = $portable }
    else {
        $script:DataDir = Join-Path $env:LOCALAPPDATA 'RoboCopyStudioPro'
        New-Item -ItemType Directory -Path $script:DataDir -Force | Out-Null
        }
    }
    $script:JobsFile     = Join-Path $script:DataDir 'jobs.json'
    $script:HistoryFile  = Join-Path $script:DataDir 'history.json'
    $script:SettingsFile = Join-Path $script:DataDir 'settings.json'
    $script:LockFile     = Join-Path $script:DataDir 'data.lock'
}

# Cross-process lock so the UI and scheduled (headless) runs never write the JSON files at the same time.
function Invoke-RcsWithDataLock([scriptblock]$Body) {
    $name = 'RCSPro_Data_' + ([BitConverter]::ToString([Security.Cryptography.SHA1]::Create().ComputeHash([Text.Encoding]::UTF8.GetBytes($script:DataDir.ToLowerInvariant()))) -replace '-','').Substring(0,16)
    $m = New-RcsNamedObject 'Mutex' $name
    $got = $false
    try {
        try { $got = $m.WaitOne(15000) } catch [System.Threading.AbandonedMutexException] { $got = $true }
        & $Body
    } finally {
        if ($got) { try { $m.ReleaseMutex() } catch {} }
        $m.Dispose()
    }
}

function Read-RcsJsonFile([string]$Path) {
    if (-not (Test-Path -LiteralPath $Path)) { return $null }
    $text = $null
    for ($i = 1; $i -le 5; $i++) {
        try { $text = [IO.File]::ReadAllText($Path, [Text.Encoding]::UTF8); break }
        catch [System.IO.IOException] { if ($i -eq 5) { throw }; Start-Sleep -Milliseconds (100 * $i) }
    }
    if ([string]::IsNullOrWhiteSpace($text)) { return $null }
    return ($text | ConvertFrom-Json)
}

function Write-RcsJsonFile([string]$Path, $Object) {
    $json = ConvertTo-Json -InputObject $Object -Depth 12
    $tmp = "$Path.$PID.$([guid]::NewGuid().ToString('N')).tmp"
    [IO.File]::WriteAllText($tmp, $json, (New-Object Text.UTF8Encoding($false)))
    for ($i = 1; $i -le 5; $i++) {
        try {
            # [NullString]::Value: PowerShell would turn $null into "" here, which File.Replace rejects.
            if (Test-Path -LiteralPath $Path) { [IO.File]::Replace($tmp, $Path, [NullString]::Value) } else { [IO.File]::Move($tmp, $Path) }
            return
        } catch [System.IO.IOException] {
            if ($i -eq 5) { Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue; throw }
            Start-Sleep -Milliseconds (150 * $i)
        } catch [System.UnauthorizedAccessException] {
            if ($i -eq 5) { Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue; throw }
            Start-Sleep -Milliseconds (150 * $i)
        }
    }
}

# ---- secrets (DPAPI) ----
Add-Type -AssemblyName System.Security
function Protect-RcsSecret([string]$Plain) {
    if ([string]::IsNullOrEmpty($Plain)) { return '' }
    $scope = [Security.Cryptography.DataProtectionScope]::CurrentUser
    if ($script:Settings -and $script:Settings.SecretScope -eq 'LocalMachine') { $scope = [Security.Cryptography.DataProtectionScope]::LocalMachine }
    $bytes = [Security.Cryptography.ProtectedData]::Protect([Text.Encoding]::UTF8.GetBytes($Plain), $null, $scope)
    $prefix = 'U:'; if ($scope -eq [Security.Cryptography.DataProtectionScope]::LocalMachine) { $prefix = 'M:' }
    return $prefix + [Convert]::ToBase64String($bytes)
}
function Unprotect-RcsSecret([string]$Enc) {
    if ([string]::IsNullOrEmpty($Enc)) { return '' }
    $scope = [Security.Cryptography.DataProtectionScope]::CurrentUser
    if ($Enc.StartsWith('M:')) { $scope = [Security.Cryptography.DataProtectionScope]::LocalMachine }
    $data = [Convert]::FromBase64String($Enc.Substring(2))
    try {
        return [Text.Encoding]::UTF8.GetString([Security.Cryptography.ProtectedData]::Unprotect($data, $null, $scope))
    } catch {
        throw "A saved password can't be read by $([Environment]::UserDomainName)\$([Environment]::UserName). It was saved for one Windows account only. Open the job as the account that saved it and use the advisor's 'Let scheduled runs read them' fix, or in Settings > General set 'Saved passwords can be read by' to 'Any account on this computer' and re-enter it."
    }
}

# Re-protect a secret so any account on this computer (Local System, a service account) can read it.
# Only works for the account that saved it; returns the input unchanged if it's already machine-wide.
function ConvertTo-RcsMachineSecret([string]$Enc) {
    if ([string]::IsNullOrEmpty($Enc) -or -not $Enc.StartsWith('U:')) { return $Enc }
    $data = [Convert]::FromBase64String($Enc.Substring(2))
    $plain = [Security.Cryptography.ProtectedData]::Unprotect($data, $null, [Security.Cryptography.DataProtectionScope]::CurrentUser)
    $bytes = [Security.Cryptography.ProtectedData]::Protect($plain, $null, [Security.Cryptography.DataProtectionScope]::LocalMachine)
    [Array]::Clear($plain, 0, $plain.Length)
    return 'M:' + [Convert]::ToBase64String($bytes)
}
# True when scheduled runs use an account other than the one running this app.
# The next time (today or tomorrow) at the same time of day as $At.
function Get-RcsNextAt([datetime]$At) {
    $t = (Get-Date).Date + $At.TimeOfDay
    if ($t -le (Get-Date).AddMinutes(1)) { $t = $t.AddDays(1) }
    return $t
}
# Start elevated? Ticked/unticked in Settings wins; until then, yes whenever a job has a schedule (saving one needs it).
function Test-RcsWantAdmin {
    if ($script:Settings.StartElevated -ne $false) { return $true }
    # Automatic: only when a job has a schedule that runs as Local System or another account (your own schedules don't need it).
    if (-not (Test-RcsTaskNeedsAdmin)) { return $false }
    try { return [bool](@(Import-RcsJobs | Where-Object { $_.ScheduleType -and $_.ScheduleType -ne 'Manual' }).Count) } catch { return $false }
}
function Get-RcsMyAccount { return "$([Environment]::UserDomainName)\$([Environment]::UserName)" }
# How scheduled runs log on: SYSTEM, Interactive (that user, only while signed in, no password) or Password (that user, any time).
function Get-RcsTaskLogon {
    $acct = ([string]$script:Settings.TaskAccount).Trim()
    if (-not $acct -or $acct -eq 'SYSTEM') { return 'SYSTEM' }
    if ($script:Settings.TaskOnlySignedIn) { return 'Interactive' }
    return 'Password'
}
function Get-RcsTaskAccountText {
    $acct = ([string]$script:Settings.TaskAccount).Trim()
    switch (Get-RcsTaskLogon) {
        'SYSTEM'      { 'Local System (shares are reached as the computer account)' }
        'Interactive' { "$acct, only while signed in" }
        default       { "$acct, even when signed out" }
    }
}
function Test-RcsTaskRunsAsOtherAccount {
    $acct = ([string]$script:Settings.TaskAccount).Trim()
    if (-not $acct -or $acct -eq 'SYSTEM') { return $true }
    $me = "$([Environment]::UserDomainName)\$([Environment]::UserName)"
    $short = ($acct -split '\\')[-1]
    if ($acct -ieq $me) { return $false }
    if ($acct -notmatch '\\' -and $short -ieq [Environment]::UserName) { return $false }
    if ($acct -match '^\.\\' -and $short -ieq [Environment]::UserName) { return $false }
    return $true
}

# ---- settings ----
function New-RcsDefaultSettings {
    [pscustomobject][ordered]@{
        SchemaVersion        = 1
        LogFolder            = (Join-Path $script:DataDir 'Logs')
        MaxConcurrent        = 3
        DefaultThreads       = 8
        DefaultRetries       = 3
        DefaultWait          = 5
        DefaultIpg           = 0
        Theme                = 'Light'
        SecretScope          = 'CurrentUser'
        TaskAccount          = 'SYSTEM'
        TaskOnlySignedIn     = $true     # for a user account: run only while it's signed in (no password stored)
        SameDestinationGuard = $true
        StartElevated        = $true     # ask to start as administrator on every launch (off: only when a schedule needs it)
        CheckUpdates         = $true     # look for a newer release on GitHub when the app opens
        SkipVersion          = ''        # a release the user chose to skip
        HistoryKeepDays      = 365
        AutoBackupDays       = 0
        BackupFolder         = (Join-Path $script:DataDir 'Backups')
        LastAutoBackup       = ''
        SmtpServers          = @()
        Credentials          = @()
    }
}

function Merge-RcsDefaults($Obj, $Defaults) {
    if ($null -eq $Obj) { return $Defaults }
    foreach ($p in $Defaults.PSObject.Properties) {
        if (-not ($Obj.PSObject.Properties.Name -contains $p.Name)) {
            $Obj | Add-Member -NotePropertyName $p.Name -NotePropertyValue $p.Value
        }
    }
    return $Obj
}

function Import-RcsSettings {
    $s = Merge-RcsDefaults (Read-RcsJsonFile $script:SettingsFile) (New-RcsDefaultSettings)
    $s.SmtpServers = @($s.SmtpServers | Where-Object { $_ })
    $s.Credentials = @($s.Credentials | Where-Object { $_ })
    if ([int]$s.MaxConcurrent -lt 1) { $s.MaxConcurrent = 1 }
    $script:Settings = $s
    return $s
}
function Save-RcsSettings { Invoke-RcsWithDataLock { Write-RcsJsonFile $script:SettingsFile $script:Settings } }
#endregion

#region ===== Jobs =====
function New-RcsJob {
    $s = $script:Settings
    [pscustomobject][ordered]@{
        Id = 0; Name = 'New job'; Description = ''; Enabled = $true
        Source = ''; Destination = ''; SourceCred = ''; DestCred = ''; CopyAsRoot = $false
        Mode = 'Changes'          # Changes | Mirror | Move | Structure | All
        Compare = 'Default'       # Default | SkipNewer | NewOnly
        Ntfs = 'None'             # None | Files | All
        Threads = [int]$s.DefaultThreads
        EmptyFolders = $true; FolderTimestamps = $true; Attributes = $true; SecFix = $false
        Vss = $false; CopyTemp = $false; Monitor = $false; Verify = $false; Compress = $false
        StopIfUnreachable = $true; Restartable = $false; SkipJunctions = $true; Unbuffered = $false
        MaxAgeDays = 0; MinAgeDays = 0; MaxSizeMB = 0; MinSizeMB = 0; Depth = 0
        Retries = [int]$s.DefaultRetries; WaitSec = [int]$s.DefaultWait; IpgMs = [int]$s.DefaultIpg
        Filters = @()             # { Type: Folder|File ; Pattern ; Rule: Include|Exclude }
        ScheduleType = 'Manual'   # Manual | Once | Daily | Weekly | Hourly
        ScheduleStart = (Get-Date).Date.AddDays(1).AddHours(22).ToString('yyyy-MM-ddTHH:mm', [Globalization.CultureInfo]::InvariantCulture)
        ScheduleDays = @('Friday'); ScheduleEnd = ''
        Concurrency = 'Alongside' # Alongside | Exclusive
        EmailEnabled = $false; EmailOnSuccess = $true; EmailOnWarning = $true; EmailOnFailure = $true
        EmailServer = ''; EmailTo = ''; EmailCc = ''; EmailAttachLog = $false
        LogLevel = 'Standard'     # Standard | Minimal | Verbose
        LogPath = ''; LogAppend = $true; LogMaxMB = 100; LogKeepDays = 90
        PreScript = ''; PostScript = ''; PostWhen = 'Success'   # Success | Always | Failure
        ExtraSwitches = ''
        AlwaysSimulate = $false   # 'Simulate job': every run is a dry run (/L)
        KeepLog = $true           # 'Log job progress': keep the log file after the run
        LastRun = ''; LastResult = ''; LastExit = $null; LastLog = ''
        DeleteApproval = $null    # set when a Mirror/Move delete review was approved with 'Don't ask again' (see Test-RcsDeleteApproved)
    }
}

function Import-RcsJobs {
    $raw = $null
    Invoke-RcsWithDataLock { $script:RcsTmpRead = Read-RcsJsonFile $script:JobsFile }
    $raw = $script:RcsTmpRead; $script:RcsTmpRead = $null
    $list = New-Object System.Collections.ArrayList
    foreach ($j in @($raw | Where-Object { $_ })) {
        $j = Merge-RcsDefaults $j (New-RcsJob)
        $j.Filters = @($j.Filters | Where-Object { $_ })
        $j.ScheduleDays = @($j.ScheduleDays | Where-Object { $_ })
        [void]$list.Add($j)
    }
    return ,$list
}
function Save-RcsJobs($Jobs) { Invoke-RcsWithDataLock { Write-RcsJsonFile $script:JobsFile @($Jobs) } }

function Get-RcsNextJobId($Jobs) {
    $max = 100
    foreach ($j in $Jobs) { if ([int]$j.Id -gt $max) { $max = [int]$j.Id } }
    return $max + 1
}

function Copy-RcsJob($Job) { return ($Job | ConvertTo-Json -Depth 8 | ConvertFrom-Json) }

# What a delete approval is tied to: everything that decides what a run copies or deletes. Name, notes, schedule,
# email, enabled state and run results don't count, so renaming a job or changing its schedule keeps the approval.
function Get-RcsJobFingerprint($Job) {
    $skip = '^(Id|Name|Description|Enabled|LastRun|LastResult|LastExit|LastLog|DeleteApproval|Schedule.*|Email.*)$'
    $o = [ordered]@{}
    foreach ($p in @($Job.PSObject.Properties | Sort-Object Name)) {
        if ($p.Name -match $skip) { continue }
        $v = $p.Value
        # A saved list of one comes back from JSON as a single object, and an empty list as nothing: treat them the same.
        if ($v -is [System.Collections.IEnumerable] -and $v -isnot [string]) { $v = @($v) }
        elseif ($v -is [System.Management.Automation.PSCustomObject]) { $v = @($v) }
        if ($v -is [array] -and $v.Count -eq 0) { $v = $null }
        if ($v -is [array]) {   # list items (filters): same fields in any order give the same result
            $v = @($v | ForEach-Object {
                if ($_ -is [System.Management.Automation.PSCustomObject]) { $it = [ordered]@{}; foreach ($q in @($_.PSObject.Properties | Sort-Object Name)) { $it[$q.Name] = $q.Value }; [pscustomobject]$it } else { $_ } })
        }
        $o[$p.Name] = $v
    }
    $json = [pscustomobject]$o | ConvertTo-Json -Depth 8 -Compress
    $sha = [Security.Cryptography.SHA256]::Create()
    return (-join ($sha.ComputeHash([Text.Encoding]::UTF8.GetBytes($json))[0..11] | ForEach-Object { $_.ToString('x2') }))
}

# Start may skip the delete review when: a Mirror would delete nothing, or the job was approved with these same
# settings and this run deletes at most 100 more items than were approved (or 10% more, for big approvals).
# Callers must only pass a count they actually know (the preview's summary was read).
function Test-RcsDeleteApproved($Job, [long]$Deletes) {
    if ($Job.Mode -eq 'Mirror' -and $Deletes -le 0) { return $true }
    $a = $Job.PSObject.Properties['DeleteApproval']
    if (-not $a -or -not $a.Value) { return $false }
    $a = $a.Value
    if ([string]$a.Fingerprint -ne (Get-RcsJobFingerprint $Job)) { return $false }
    $limit = [math]::Max([long]$a.Count + 100, [long][math]::Ceiling([long]$a.Count * 1.1))
    return ($Deletes -le $limit)
}

function Update-RcsJobResult([int]$JobId, [hashtable]$Values) {
    Invoke-RcsWithDataLock {
        $jobs = New-Object System.Collections.ArrayList
        foreach ($x in @(Read-RcsJsonFile $script:JobsFile | Where-Object { $_ })) { [void]$jobs.Add($x) }
        $j = $jobs | Where-Object { [int]$_.Id -eq $JobId } | Select-Object -First 1
        if ($j) {
            foreach ($k in $Values.Keys) { $j.$k = $Values[$k] }
            Write-RcsJsonFile $script:JobsFile @($jobs)
        }
    }
}
#endregion

#region ===== History =====
function Import-RcsHistory {
    Invoke-RcsWithDataLock { $script:RcsTmpRead = Read-RcsJsonFile $script:HistoryFile }
    $h = @($script:RcsTmpRead | Where-Object { $_ }); $script:RcsTmpRead = $null
    return $h
}
function Add-RcsHistory($Entry) {
    Invoke-RcsWithDataLock {
        $h = New-Object System.Collections.ArrayList
        foreach ($x in @(Read-RcsJsonFile $script:HistoryFile | Where-Object { $_ })) { [void]$h.Add($x) }
        $existing = $h | Where-Object { $_.RunId -eq $Entry.RunId } | Select-Object -First 1
        if ($existing -and [string]$existing.Start -eq [string]$Entry.Start -and [string]$existing.End -eq [string]$Entry.End -and [string]$existing.Copied -eq [string]$Entry.Copied) { [void]$h.Remove($existing) }   # same run saved again
        elseif ($existing) {
            # a different run of the same job that started in the same second: keep both
            $n = 2; $base = [string]$Entry.RunId
            while (@($h | Where-Object { $_.RunId -eq "$base-$n" }).Count) { $n++ }
            $Entry.RunId = "$base-$n"
        }
        [void]$h.Insert(0, $Entry)
        $cut = (Get-Date).AddDays(-[int]$script:Settings.HistoryKeepDays)
        $keep = @($h | Where-Object { try { [datetime]$_.Start -ge $cut } catch { $true } })
        Write-RcsJsonFile $script:HistoryFile $keep
    }
}
function New-RcsRunId([int]$JobId) {
    # Readable and unique: date-time-job, plus -2, -3... if this process already used that id
    # (the same job started twice in one second). History also de-duplicates across processes.
    if (-not $script:RcsIssuedRunIds) { $script:RcsIssuedRunIds = @{} }
    $id = '{0}-{1}' -f (Get-Date).ToString('yyMMdd-HHmmss'), $JobId
    $base = $id; $n = 2
    while ($script:RcsIssuedRunIds.ContainsKey($id)) { $id = "$base-$n"; $n++ }
    $script:RcsIssuedRunIds[$id] = $true
    return $id
}
#endregion

#region ===== Robocopy capabilities =====
function Get-RcsCapabilities {
    if ($script:Caps) { return $script:Caps }
    $caps = [ordered]@{ Found = $false; Path = ''; Version = ''; Compress = $false; HelpText = '' }
    try {
        $exe = Join-Path $env:SystemRoot 'System32\robocopy.exe'
        if (Test-Path -LiteralPath $exe) {
            $caps.Found = $true; $caps.Path = $exe
            $caps.Version = (Get-Item -LiteralPath $exe).VersionInfo.ProductVersion
            $help = (& $exe '/?' 2>&1 | Out-String)
            $caps.HelpText = $help
            $caps.Compress = ($help -match '/COMPRESS')
        }
    } catch {}
    $script:Caps = [pscustomobject]$caps
    return $script:Caps
}
#endregion

#region ===== Path helpers =====
function Get-RcsNormalizedPath([string]$Path) {
    if ([string]::IsNullOrWhiteSpace($Path)) { return '' }
    $p = $Path.Trim().Trim('"').Replace('/', '\')
    if ($p.Length -gt 3 -or $p.StartsWith('\\')) { $p = $p.TrimEnd('\') }
    return $p.ToLowerInvariant()
}

function Get-RcsEffectiveDestination($Job) {
    $dst = ([string]$Job.Destination).Trim().Trim('"')
    if (-not $Job.CopyAsRoot -or [string]::IsNullOrWhiteSpace($dst)) { return $dst }
    $src = ([string]$Job.Source).Trim().Trim('"').TrimEnd('\')
    $leaf = Split-Path -Leaf $src
    if ([string]::IsNullOrWhiteSpace($leaf) -or $leaf -match '^[A-Za-z]:$') { $leaf = ($src -replace '[:\\]', '') }
    if ($leaf -match '^[A-Za-z]:') { $leaf = $leaf.Substring(0,1) }
    $base = $dst; if ($base.Length -gt 3 -or $base.StartsWith('\\')) { $base = $base.TrimEnd('\') }
    return [IO.Path]::Combine($base, $leaf)
}

function Test-RcsPathInside([string]$Child, [string]$Parent) {
    $c = (Get-RcsNormalizedPath $Child).TrimEnd('\') + '\'
    $p = (Get-RcsNormalizedPath $Parent).TrimEnd('\') + '\'
    return $c.StartsWith($p)
}

function Test-RcsProtectedPath([string]$Path) {
    $n = Get-RcsNormalizedPath $Path
    if ($n -match '^[a-z]:\\?$') { return 'a drive root' }
    $sys = @($env:SystemRoot, $env:ProgramFiles, ${env:ProgramFiles(x86)}, $env:ProgramData, (Join-Path $env:SystemDrive 'Users')) | Where-Object { $_ }
    foreach ($s in $sys) {
        $sn = Get-RcsNormalizedPath $s
        if ($n -eq $sn -or (Test-RcsPathInside $n $sn)) { return 'a Windows system folder' }
    }
    if ($n -match '^\\\\[^\\]+\\[a-z]\$$') { return 'an administrative drive share' }
    return $null
}

# Quote one argument for the Windows command line (CRT rules: backslashes before a closing quote are doubled).
function Format-RcsArg([string]$Arg) {
    if ($Arg -eq '') { return '""' }
    if ($Arg -notmatch '[\s"]') { return $Arg }
    $a = $Arg -replace '"', '\"'
    $a = $a -replace '(\\+)$', '$1$1'
    return '"' + $a + '"'
}
#endregion

#region ===== Extra switch validation =====
$script:RcsAllowedSwitchPatterns = @(
    '^/(A|M|S|E|Z|B|ZB|J|SEC|COPYALL|NOCOPY|TIMFIX|FAT|256|XX|XL|IS|IT|XC|XN|XO|XJ|XJD|XJF|FFT|DST|SL|SJ|NODCOPY|NOOFFLOAD|COMPRESS|V|TS|FP|BYTES|NS|NC|NJH|NJS|ETA|IM|UNICODE)$',
    '^/(LEV|IPG|MAX|MIN|MAXAGE|MINAGE|MAXLAD|MINLAD|R|W):\d+$',
    '^/(COPY|DCOPY):[DATSOUXE]+$',
    '^/(IA|XA):[RASHCNETOPLUB]+$',
    '^/A[+-]:[RASHCNET]+$',
    '^/RH:\d{4}-\d{4}$'
)
$script:RcsBlockedSwitches = @{
    '/MIR' = 'Use Copy mode "Mirror" instead, so the delete review applies.'
    '/PURGE' = 'Use Copy mode "Mirror" instead, so the delete review applies.'
    '/MOV' = 'Use Copy mode "Move" instead.'
    '/MOVE' = 'Use Copy mode "Move" instead.'
    '/L' = 'Use the Preview button for a dry run.'
    '/MT' = 'Set threads with the Threads control.'
    '/XF' = 'Add file filters on the Filters tab.'
    '/XD' = 'Add folder filters on the Filters tab.'
    '/CREATE' = 'Not allowed: it can replace existing files with empty ones.'
    '/MON' = 'Use the "Real-time sync" option instead.'
    '/MOT' = 'Use the "Real-time sync" option instead.'
    '/UNICODE' = 'The app already manages output encoding.'
}

function Split-RcsSwitchText([string]$Text) {
    $out = New-Object System.Collections.ArrayList
    if ([string]::IsNullOrWhiteSpace($Text)) { return ,$out }
    foreach ($m in [regex]::Matches($Text, '"[^"]*"|\S+')) { [void]$out.Add($m.Value) }
    return ,$out
}

function Test-RcsExtraSwitches([string]$Text) {
    $problems = @()
    foreach ($tok in (Split-RcsSwitchText $Text)) {
        $u = $tok.ToUpperInvariant()
        $base = ($u -split ':')[0]
        if ($script:RcsBlockedSwitches.ContainsKey($base)) { $problems += "$tok — $($script:RcsBlockedSwitches[$base])"; continue }
        if ($base -match '^/(UNI)?LOG\+?$') { $problems += "$tok — logging is set on the Logging tab."; continue }
        $ok = $false
        foreach ($pat in $script:RcsAllowedSwitchPatterns) { if ($u -match $pat) { $ok = $true; break } }
        if (-not $ok) { $problems += "$tok — not a recognised Robocopy switch." }
    }
    return $problems
}
#endregion

#region ===== Command builder =====
function Get-RcsLogPath($Job) {
    if (-not [string]::IsNullOrWhiteSpace($Job.LogPath)) { $p = [string]$Job.LogPath }
    else {
        $safe = ([string]$Job.Name) -replace '[\\/:*?"<>|]', '_'
        $p = Join-Path (Join-Path $script:Settings.LogFolder $safe) '%date%.log'
    }
    $p = $p.Replace('%date%', (Get-Date).ToString('yyyy-MM-dd_HHmmss'))
    return [Environment]::ExpandEnvironmentVariables($p)
}

# Returns @{ Source; Destination; Args = [string[]] } — Args excludes source/destination.
function Get-RcsCommand($Job, [switch]$Simulate, [string]$LogPath = '', [string]$SourceOverride = '') {
    $a = New-Object System.Collections.ArrayList
    $src = ([string]$Job.Source).Trim().Trim('"')
    if ($SourceOverride) { $src = $SourceOverride }
    $dst = Get-RcsEffectiveDestination $Job

    $includes = @($Job.Filters | Where-Object { $_.Type -eq 'File' -and $_.Rule -eq 'Include' -and $_.Pattern } | ForEach-Object { $_.Pattern })
    foreach ($i in $includes) { [void]$a.Add($i) }

    $sub = '/S'; if ($Job.EmptyFolders) { $sub = '/E' }
    switch ($Job.Mode) {
        'Mirror'    { [void]$a.Add('/MIR') }
        'Move'      { [void]$a.Add($sub); [void]$a.Add('/MOVE') }
        'Structure' { [void]$a.Add('/E') }
        'All'       { [void]$a.Add($sub); [void]$a.Add('/IS'); [void]$a.Add('/IT') }
        default     { [void]$a.Add($sub) }
    }
    switch ($Job.Compare) {
        'SkipNewer' { [void]$a.Add('/XO') }
        'NewOnly'   { [void]$a.Add('/XC'); [void]$a.Add('/XN'); [void]$a.Add('/XO') }
    }
    if ($Job.Ntfs -eq 'All') { [void]$a.Add('/COPYALL') }
    else {
        $f = 'D'; if ($Job.Attributes) { $f += 'A' }; $f += 'T'; if ($Job.Ntfs -eq 'Files') { $f += 'S' }
        [void]$a.Add("/COPY:$f")
    }
    if ($Job.FolderTimestamps) { if ($Job.Attributes) { [void]$a.Add('/DCOPY:DAT') } else { [void]$a.Add('/DCOPY:DT') } }
    if ($Job.SecFix)            { [void]$a.Add('/SECFIX') }
    if ([int]$Job.Depth -gt 0)  { [void]$a.Add("/LEV:$([int]$Job.Depth)") }
    if ([int]$Job.MaxAgeDays -gt 0) { [void]$a.Add("/MAXAGE:$([int]$Job.MaxAgeDays)") }
    if ([int]$Job.MinAgeDays -gt 0) { [void]$a.Add("/MINAGE:$([int]$Job.MinAgeDays)") }
    if ([double]$Job.MaxSizeMB -gt 0) { [void]$a.Add("/MAX:$([long]([double]$Job.MaxSizeMB * 1MB))") }
    if ([double]$Job.MinSizeMB -gt 0) { [void]$a.Add("/MIN:$([long]([double]$Job.MinSizeMB * 1MB))") }
    if ($Job.Monitor -and -not $Simulate) { [void]$a.Add('/MON:1'); [void]$a.Add('/MOT:5') }
    if ($Job.Compress)      { [void]$a.Add('/COMPRESS') }
    if ($Job.Restartable)   { [void]$a.Add('/ZB') }
    if ($Job.SkipJunctions) { [void]$a.Add('/XJ') }
    if ($Job.Unbuffered)    { [void]$a.Add('/J') }
    if ([int]$Job.Threads -gt 1) { [void]$a.Add("/MT:$([int]$Job.Threads)") }
    if ([int]$Job.IpgMs -gt 0)   { [void]$a.Add("/IPG:$([int]$Job.IpgMs)") }
    [void]$a.Add("/R:$([int]$Job.Retries)")
    [void]$a.Add("/W:$([int]$Job.WaitSec)")

    $xd = @($Job.Filters | Where-Object { $_.Type -eq 'Folder' -and $_.Rule -eq 'Exclude' -and $_.Pattern } | ForEach-Object { $_.Pattern })
    if ($xd.Count) { [void]$a.Add('/XD'); foreach ($x in $xd) { [void]$a.Add($x) } }
    $xf = @($Job.Filters | Where-Object { $_.Type -eq 'File' -and $_.Rule -eq 'Exclude' -and $_.Pattern } | ForEach-Object { $_.Pattern })
    if ($Job.Mode -eq 'Structure') { $xf = @('*') }
    elseif (-not $Job.CopyTemp) { $xf += @('~*.tmp', 'Thumbs.db', 'desktop.ini') }
    if ($xf.Count) { [void]$a.Add('/XF'); foreach ($x in $xf) { [void]$a.Add($x) } }

    foreach ($t in (Split-RcsSwitchText $Job.ExtraSwitches)) { [void]$a.Add($t.Trim('"')) }

    if ($Simulate) { [void]$a.Add('/L') }
    switch ($Job.LogLevel) {
        'Minimal' { [void]$a.Add('/NFL'); [void]$a.Add('/NDL') }
        'Verbose' { [void]$a.Add('/V') }
    }
    [void]$a.Add('/FP'); [void]$a.Add('/NP'); [void]$a.Add('/BYTES')
    if ($LogPath) {
        if ($Job.LogAppend) { [void]$a.Add("/UNILOG+:$LogPath") } else { [void]$a.Add("/UNILOG:$LogPath") }
        [void]$a.Add('/TEE')
    }
    return [pscustomobject]@{ Source = $src; Destination = $dst; Args = [string[]]$a.ToArray() }
}

function Get-RcsCommandLine($Cmd) {
    $parts = @((Format-RcsArg $Cmd.Source), (Format-RcsArg $Cmd.Destination))
    foreach ($x in $Cmd.Args) {
        if ($x -match '^(/UNILOG\+?:)(.*)$') { $parts += ($Matches[1] + (Format-RcsArg $Matches[2])) }
        else { $parts += (Format-RcsArg $x) }
    }
    return ($parts -join ' ')
}
#endregion

#region ===== Advisor =====
function New-RcsIssue([string]$Level, [string]$Title, [string]$Body, [string]$FixLabel = '', [scriptblock]$Fix = $null) {
    [pscustomobject]@{ Level = $Level; Title = $Title; Body = $Body; FixLabel = $FixLabel; Fix = $Fix }
}

# -ForRun: checks made just before a run starts. Schedule-time checks (a Run once time in the past) only matter while editing.
function Get-RcsIssues($Job, [switch]$ForRun) {
    $I = New-Object System.Collections.ArrayList
    $src = ([string]$Job.Source).Trim()
    $dst = ([string]$Job.Destination).Trim()
    $caps = Get-RcsCapabilities
    if (-not $caps.Found) { [void]$I.Add((New-RcsIssue 'Error' 'robocopy.exe not found' 'Robocopy wasn''t found in System32 on this computer.')) }
    if (-not $src) { [void]$I.Add((New-RcsIssue 'Error' 'Choose a source folder' 'Set where files come from.')) }
    if (-not $dst) { [void]$I.Add((New-RcsIssue 'Error' 'Choose a destination folder' 'Set where files go.')) }
    if ($src -and $dst) {
        $eff = Get-RcsEffectiveDestination $Job
        if ((Get-RcsNormalizedPath $src) -eq (Get-RcsNormalizedPath $eff)) {
            [void]$I.Add((New-RcsIssue 'Error' 'Source and destination are the same' 'Pick a different destination.'))
        } elseif ((Test-RcsPathInside $eff $src) -or (Test-RcsPathInside $src $eff)) {
            [void]$I.Add((New-RcsIssue 'Error' 'Source and destination overlap' 'One folder is inside the other. This can copy endlessly or delete the source.'))
        }
        if ($Job.Mode -in @('Mirror','Move')) {
            $pd = Test-RcsProtectedPath $eff
            if ($pd) { [void]$I.Add((New-RcsIssue 'Error' "Destination is $pd" "$($Job.Mode) can delete files, so it is blocked on $pd.")) }
            if ($Job.Mode -eq 'Move') { $ps = Test-RcsProtectedPath $src; if ($ps) { [void]$I.Add((New-RcsIssue 'Error' "Source is $ps" 'Move deletes source files, so it is blocked here.')) } }
        }
        if ($src -notmatch '^(\\\\|[A-Za-z]:)') { [void]$I.Add((New-RcsIssue 'Error' 'Source must be a full path' 'Use a drive path (D:\Data) or a share (\\server\share).')) }
        if ($dst -notmatch '^(\\\\|[A-Za-z]:)') { [void]$I.Add((New-RcsIssue 'Error' 'Destination must be a full path' 'Use a drive path (D:\Data) or a share (\\server\share).')) }
    }
    if ($Job.SecFix -and $Job.Ntfs -eq 'None') {
        [void]$I.Add((New-RcsIssue 'Error' 'Fix security needs NTFS security on' 'Choose "Files + folders" or "+ Owner, audit".' 'Turn on Files + folders' { param($j) $j.Ntfs = 'Files' }))
    }
    if ($Job.Mode -eq 'Move' -and $Job.Monitor) {
        [void]$I.Add((New-RcsIssue 'Error' 'Real-time sync can''t be used with Move' 'It would keep deleting new source files.' 'Turn off real-time sync' { param($j) $j.Monitor = $false }))
    }
    if ([int]$Job.IpgMs -gt 0 -and [int]$Job.Threads -gt 1) {
        [void]$I.Add((New-RcsIssue 'Error' 'Throttle and threads can''t be combined' 'Robocopy doesn''t allow /IPG with /MT.' 'Use 1 thread' { param($j) $j.Threads = 1 }))
    }
    if ([int]$Job.Threads -lt 1 -or [int]$Job.Threads -gt 128) {
        [void]$I.Add((New-RcsIssue 'Error' 'Threads must be 1–128' 'Robocopy supports 1 to 128 threads.' 'Use 8' { param($j) $j.Threads = 8 }))
    } elseif ([int]$Job.Threads -gt 32) {
        [void]$I.Add((New-RcsIssue 'Warning' "$($Job.Threads) threads is a lot" 'Beyond about 2× the CPU cores, more threads often slow things down.' 'Use 16' { param($j) $j.Threads = 16 }))
    }
    if ($Job.Vss -and $src -match '^\\\\') {
        [void]$I.Add((New-RcsIssue 'Error' 'Open-file copy needs a local source' 'Shadow copies only work on this computer''s own disks. Run the job on the file server with a local path (D:\...).' 'Turn off open-file copy' { param($j) $j.Vss = $false }))
    }
    if ($Job.Compress -and -not $caps.Compress) {
        [void]$I.Add((New-RcsIssue 'Error' 'SMB compression isn''t supported here' 'This robocopy.exe has no /COMPRESS (needs Windows Server 2022 / Windows 11 or later).' 'Turn off compression' { param($j) $j.Compress = $false }))
    }
    $bad = @(Test-RcsExtraSwitches $Job.ExtraSwitches)
    if ($bad.Count) { [void]$I.Add((New-RcsIssue 'Error' 'Extra switches rejected' ($bad -join "`n"))) }

    if ($Job.Mode -eq 'Mirror') { [void]$I.Add((New-RcsIssue 'Warning' 'Deletes files in the destination' 'Anything not in the source is removed. Preview first; you''ll confirm the delete list before it runs.')) }
    if ($Job.Mode -eq 'Move')   { [void]$I.Add((New-RcsIssue 'Warning' 'Deletes files from the source' 'Each file is removed after it copies. There is no undo.')) }
    if ($Job.Ntfs -eq 'All' -or $Job.Restartable) { [void]$I.Add((New-RcsIssue 'Warning' 'Needs backup rights' 'Owner, auditing and backup mode need Backup Operators (or admin) rights on both ends. Running elevated alone isn''t proof of access.')) }
    if ($Job.Vss -and $src -notmatch '^\\\\') {
        $admin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
        if (-not $admin) { [void]$I.Add((New-RcsIssue 'Warning' 'Open-file copy needs admin' 'Creating a shadow copy requires running as administrator.')) }
    }
    if ($Job.Verify -and $Job.LogLevel -eq 'Minimal') { [void]$I.Add((New-RcsIssue 'Warning' 'Checksums need the file list' 'Minimal logging hides file names, so verification will be skipped.' 'Use Standard logging' { param($j) $j.LogLevel = 'Standard' })) }
    if (@($Job.Filters | Where-Object { $_.Type -eq 'Folder' -and $_.Rule -eq 'Include' }).Count) { [void]$I.Add((New-RcsIssue 'Warning' 'Folder include rules are ignored' 'Robocopy can only exclude folders. Point the source at the folder you want instead.')) }
    if ([int]$Job.Retries -gt 10 -or [int]$Job.WaitSec -gt 60) { [void]$I.Add((New-RcsIssue 'Warning' 'Long retry settings' 'A locked file could hold up the job for a long time. 3 retries and 5 seconds is typical.' 'Use 3 / 5 s' { param($j) $j.Retries = 3; $j.WaitSec = 5 })) }
    if ($Job.EmailEnabled -and -not @($script:Settings.SmtpServers).Count) { [void]$I.Add((New-RcsIssue 'Warning' 'No email server set up' 'Add one in Settings, or no email will be sent.')) }
    if ($Job.Monitor) { [void]$I.Add((New-RcsIssue 'Info' 'Real-time sync keeps running' 'The job won''t finish on its own; stop it when you''re done. It''s skipped in a preview.')) }
    if ($Job.Mode -eq 'All') { [void]$I.Add((New-RcsIssue 'Info' 'Everything is recopied' 'Unchanged files are copied again, so every run takes as long as the first.')) }
    if ($Job.Verify -and $Job.Mode -eq 'Move') { [void]$I.Add((New-RcsIssue 'Info' 'Move: only existence and size are checked' 'The source file is gone after a move, so checksums can''t be compared.')) }
    elseif ($Job.Verify) { [void]$I.Add((New-RcsIssue 'Info' 'Checksums add time' 'Each copied file is read again on both sides.')) }
    if ($Job.ScheduleType -eq 'Once' -and -not $ForRun) {
        $at = $null; try { $at = ConvertFrom-RcsScheduleText ([string]$Job.ScheduleStart) } catch {}
        if ($at -and $at -le (Get-Date)) {
            $next = Get-RcsNextAt $at
            [void]$I.Add((New-RcsIssue 'Error' 'Run once time has already passed' "It's set for $($at.ToString('ddd M/d h:mm tt')), which is in the past, so Windows would start it straight away. Pick a later date or time." "Move to $($next.ToString('ddd M/d h:mm tt'))" {
                param($j)
                $a = ConvertFrom-RcsScheduleText ([string]$j.ScheduleStart)
                $j.ScheduleStart = (Get-RcsNextAt $a).ToString('yyyy-MM-ddTHH:mm', [Globalization.CultureInfo]::InvariantCulture)
            }))
        }
    }
    if ($Job.ScheduleType -ne 'Manual' -and (Test-RcsTaskRunsAsOtherAccount)) {
        $credNames = @($Job.SourceCred, $Job.DestCred) | Where-Object { $_ }
        $userScoped = @($script:Settings.Credentials | Where-Object { $credNames -contains $_.Name -and ([string]$_.PasswordEnc).StartsWith('U:') })
        $smtp = $null; if ($Job.EmailEnabled) { $smtp = Get-RcsSmtpServer $Job.EmailServer }
        $smtpUser = [bool]($smtp -and ([string]$smtp.PasswordEnc).StartsWith('U:'))
        if ($userScoped.Count -or $smtpUser) {
            $who = $(if ([string]$script:Settings.TaskAccount -in @('', 'SYSTEM')) { 'Local System' } else { [string]$script:Settings.TaskAccount })
            $names = @($userScoped | ForEach-Object { $_.Name }); if ($smtpUser) { $names += "email server $($smtp.Name)" }
            [void]$I.Add((New-RcsIssue 'Warning' 'Scheduled run can''t read your saved passwords' "Schedules run as $who, but $($names -join ', ') can only be read by your account, so the scheduled run would fail. The fix re-saves them so any account on this computer can read them." 'Let scheduled runs read them' {
                param($j)
                $script:Settings.SecretScope = 'LocalMachine'
                $cn = @($j.SourceCred, $j.DestCred) | Where-Object { $_ }
                foreach ($c in @($script:Settings.Credentials)) { if ($cn -contains $c.Name) { $c.PasswordEnc = ConvertTo-RcsMachineSecret ([string]$c.PasswordEnc) } }
                if ($j.EmailEnabled) { $m = Get-RcsSmtpServer $j.EmailServer; if ($m) { $m.PasswordEnc = ConvertTo-RcsMachineSecret ([string]$m.PasswordEnc) } }
                Save-RcsSettings
            }))
        }
        if ([string]$script:Settings.TaskAccount -in @('', 'SYSTEM')) {
            $bare = @()
            if ($src -match '^\\\\' -and -not $Job.SourceCred) { $bare += 'source' }
            if ($dst -match '^\\\\' -and -not $Job.DestCred) { $bare += 'destination' }
            if ($bare.Count) { [void]$I.Add((New-RcsIssue 'Warning' 'Scheduled run won''t have your access to the share' "Schedules run as Local System, so the $($bare -join ' and ') share sees the computer account (DOMAIN\$env:COMPUTERNAME`$), not you, and the run usually fails with 'Source isn't reachable'. The fix runs schedules as your own account while you're signed in (Settings > Scheduled runs has more choices)." 'Run schedules as me' {
                param($j)
                $script:Settings.TaskAccount = Get-RcsMyAccount; $script:Settings.TaskOnlySignedIn = $true
                Save-RcsSettings
                $script:RcsRunAsChanged = $true
            })) }
        }
    }
    return $I.ToArray()   # callers wrap in @(); returning the array (not ,$I) keeps .Count / indexing correct
}

function Get-RcsSummary($Job) {
    $copies = switch ($Job.Mode) { 'Structure' { 'Folder tree only, no files' } 'All' { 'Every file, changed or not' } default { if ($Job.Compare -eq 'NewOnly') { 'Only files missing from the destination' } else { 'New and changed files' } } }
    $deletes = switch ($Job.Mode) { 'Mirror' { 'Destination files not in the source' } 'Move' { 'Source files after they copy' } default { 'Nothing' } }
    $keeps = switch ($Job.Ntfs) { 'All' { 'Data, dates, NTFS permissions, owner, auditing' } 'Files' { 'Data, dates, NTFS permissions' } default { 'Data and dates (no permissions)' } }
    $runs = switch ($Job.ScheduleType) { 'Manual' { 'When you press Start' } 'Once' { "Once at $($Job.ScheduleStart)" } default { "$($Job.ScheduleType) from $($Job.ScheduleStart)" } }
    return @(
        [pscustomobject]@{ K = 'Copies';  V = $copies },
        [pscustomobject]@{ K = 'Deletes'; V = $deletes },
        [pscustomobject]@{ K = 'Keeps';   V = $keeps },
        [pscustomobject]@{ K = 'Runs';    V = $runs }
    )
}
#endregion

#region ===== Exit codes =====
function Get-RcsExitInfo([int]$Code) {
    if ($Code -lt 0) { return [pscustomobject]@{ Code = $Code; Result = 'Failed'; Meaning = 'did not start' } }
    $parts = @()
    if ($Code -eq 0) { $parts += 'nothing to copy' }
    if ($Code -band 1)  { $parts += 'files copied' }
    if ($Code -band 2)  { $parts += 'extra files in destination' }
    if ($Code -band 4)  { $parts += 'mismatches' }
    if ($Code -band 8)  { $parts += 'some files failed' }
    if ($Code -band 16) { $parts += 'fatal error' }
    $result = 'Successful'
    if ($Code -band 4) { $result = 'Warnings' }
    if ($Code -ge 8) { $result = 'Failed' }
    return [pscustomobject]@{ Code = $Code; Result = $result; Meaning = ($parts -join ', ') }
}
#endregion

#region ===== Native helpers (WNet connections, suspend/resume) =====
if (-not ('RcsNative' -as [type]) -or -not ([type]'RcsNative').GetMethod('WriteBytes')) {
Import-RcsCompiledType 'RcsNative' @'
using System;
using System.Runtime.InteropServices;
public static class RcsNative {
    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    public class NETRESOURCE {
        public int dwScope = 0; public int dwType = 1; public int dwDisplayType = 0; public int dwUsage = 0;
        public string lpLocalName = null; public string lpRemoteName; public string lpComment = null; public string lpProvider = null;
    }
    [DllImport("mpr.dll", CharSet = CharSet.Unicode)]
    public static extern int WNetAddConnection2(NETRESOURCE netResource, string password, string username, int flags);
    [DllImport("mpr.dll", CharSet = CharSet.Unicode)]
    public static extern int WNetCancelConnection2(string name, int flags, bool force);
    [DllImport("ntdll.dll")] public static extern int NtSuspendProcess(IntPtr processHandle);
    [DllImport("ntdll.dll")] public static extern int NtResumeProcess(IntPtr processHandle);
    [StructLayout(LayoutKind.Sequential)]
    public struct IO_COUNTERS { public ulong ReadOps, WriteOps, OtherOps, ReadBytes, WriteBytes, OtherBytes; }
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern bool GetProcessIoCounters(IntPtr hProcess, out IO_COUNTERS counters);
    // Bytes a process has written so far (all files, including ones still being copied); -1 if unavailable.
    public static long WriteBytes(IntPtr process) { IO_COUNTERS c; return GetProcessIoCounters(process, out c) ? (long)c.WriteBytes : -1; }
    // Process-wide reference counts so one run never disconnects a share another run (or the user) is using.
    private static readonly System.Collections.Generic.Dictionary<string,int> refs = new System.Collections.Generic.Dictionary<string,int>(StringComparer.OrdinalIgnoreCase);
    public static int Connect(string remote, string user, string password) {
        lock (refs) {
            int n;
            if (refs.TryGetValue(remote, out n) && n > 0) { refs[remote] = n + 1; return 0; }
            NETRESOURCE nr = new NETRESOURCE(); nr.lpRemoteName = remote;
            int rc = WNetAddConnection2(nr, password, user, 0);
            if (rc == 0) refs[remote] = 1;          // we created it, so we own it
            return rc;
        }
    }
    public static void Release(string remote) {
        lock (refs) {
            int n;
            if (!refs.TryGetValue(remote, out n)) return;   // not ours: leave it alone
            if (n > 1) { refs[remote] = n - 1; return; }
            refs.Remove(remote);
            WNetCancelConnection2(remote, 0, false);
        }
    }
}
'@
}

function Get-RcsShareRoot([string]$Path) {
    if ($Path -match '^(\\\\[^\\]+\\[^\\]+)') { return $Matches[1] }
    return $null
}
#endregion

#region ===== Slots (global, shared by the app and scheduled runs) =====
# Global\ objects with an ACL that lets every signed-in account share them, so the UI (your session) and
# scheduled runs (session 0 / SYSTEM) see the same locks and slot counts.
function New-RcsNamedObject([string]$Kind, [string]$Name, [int]$Count = 1) {
    $full = 'Global\' + $Name
    $auth = New-Object System.Security.Principal.SecurityIdentifier([System.Security.Principal.WellKnownSidType]::AuthenticatedUserSid, $null)
    $sys  = New-Object System.Security.Principal.SecurityIdentifier([System.Security.Principal.WellKnownSidType]::LocalSystemSid, $null)
    $created = $false
    try {
        if ($Kind -eq 'Semaphore') {
            if ('System.Security.AccessControl.SemaphoreSecurity' -as [type]) {
                $sec = New-Object System.Security.AccessControl.SemaphoreSecurity
                foreach ($sid in $auth, $sys) { $sec.AddAccessRule((New-Object System.Security.AccessControl.SemaphoreAccessRule($sid, [System.Security.AccessControl.SemaphoreRights]'Synchronize, Modify', 'Allow'))) }
                if ($script:IsPS5) { return [System.Threading.Semaphore]::new($Count, $Count, $full, [ref]$created, $sec) }
                if ('System.Threading.SemaphoreAcl' -as [type]) { return [System.Threading.SemaphoreAcl]::Create($Count, $Count, $full, [ref]$created, $sec) }
            }
            return New-Object System.Threading.Semaphore($Count, $Count, $full)
        } else {
            if ('System.Security.AccessControl.MutexSecurity' -as [type]) {
                $sec = New-Object System.Security.AccessControl.MutexSecurity
                foreach ($sid in $auth, $sys) { $sec.AddAccessRule((New-Object System.Security.AccessControl.MutexAccessRule($sid, [System.Security.AccessControl.MutexRights]'Synchronize, Modify', 'Allow'))) }
                if ($script:IsPS5) { return [System.Threading.Mutex]::new($false, $full, [ref]$created, $sec) }
                if ('System.Threading.MutexAcl' -as [type]) { return [System.Threading.MutexAcl]::Create($false, $full, [ref]$created, $sec) }
            }
            return New-Object System.Threading.Mutex($false, $full)
        }
    } catch {
        # Last resort: a session-local object. Limits then apply per Windows session only.
        $script:RcsLockWarning = "Couldn't open the shared lock $full ($($_.Exception.Message)); limits apply to this session only."
        if ($Kind -eq 'Semaphore') { return New-Object System.Threading.Semaphore($Count, $Count, ('Local\' + $Name)) }
        return New-Object System.Threading.Mutex($false, ('Local\' + $Name))
    }
}

function Get-RcsHash8([string]$Text) {
    $sha = [Security.Cryptography.SHA1]::Create()
    return (([BitConverter]::ToString($sha.ComputeHash([Text.Encoding]::UTF8.GetBytes($Text.ToLowerInvariant())))) -replace '-','').Substring(0,12)
}

# Waits on a handle while honouring Stop. Returns $true when acquired.
function Wait-RcsHandle($Run, [System.Threading.WaitHandle]$Handle) {
    while ($true) {
        if ($Run.StopRequested) { return $false }
        try { if ($Handle.WaitOne(1000)) { return $true } }
        catch [System.Threading.AbandonedMutexException] { return $true }
    }
}
#endregion

#region ===== Run object =====
function New-RcsRun($Job, [bool]$Simulate) {
    $run = [hashtable]::Synchronized(@{})
    $run.RunId = New-RcsRunId ([int]$Job.Id)
    $run.JobId = [int]$Job.Id
    $run.JobName = [string]$Job.Name
    $run.Simulate = ($Simulate -or [bool]$Job.AlwaysSimulate)
    $run.State = 'Queued'
    $run.StateText = 'Waiting for a free slot'
    $run.Lines = New-Object 'System.Collections.Concurrent.ConcurrentQueue[string]'
    $run.Process = $null
    $run.Paused = $false
    $run.StopRequested = $false
    $run.ExitCode = $null
    $run.Copied = 0; $run.Extras = 0; $run.Failed = 0; $run.Retries = 0; $run.Bytes = [long]0; $run.NewDirs = 0
    $run.NewFiles = 0; $run.Updated = 0; $run.OlderFiles = 0; $run.SameFiles = 0   # what a preview found, by kind
    $run.Mode = [string]$Job.Mode
    $run.ExtraItems = New-Object System.Collections.ArrayList
    $run.CopiedFiles = New-Object System.Collections.ArrayList
    $run.Errors = New-Object System.Collections.ArrayList
    $run.Started = $null; $run.Ended = $null
    $run.LogPath = ''
    $run.CommandLine = ''
    $run.Result = ''; $run.Meaning = ''; $run.MailStatus = 'Not sent'; $run.VerifyText = ''
    $run.Done = $false
    $run.Error = ''
    # Size estimate (a /L dry run before the copy) and live transfer rate
    $run.TotalFiles = -1; $run.TotalBytes = [long]-1; $run.SkipEstimate = $false; $run.EstimateProcess = $null
    $run.CopyStarted = $null; $run.LiveBytes = [long]0; $run.Rate = [double]0; $run.LastPct = [double]-1; $run.IoBase = $null; $run.Samples = New-Object System.Collections.ArrayList
    $run.RunBy = "$([Environment]::UserDomainName)\$([Environment]::UserName)"
    return $run
}

function Write-RcsRunLine($Run, [string]$Line) {
    if ($Run.NoQueue) { return }               # headless: nobody reads the queue; the log file has everything
    $Run.Lines.Enqueue($Line)
    if ($Run.Lines.Count -gt 200000) { $drop = $null; [void]$Run.Lines.TryDequeue([ref]$drop) }
}

$script:RcsCopyClasses = 'New File|Newer|Older|Changed|Tweaked|Modified|Same'
function Read-RcsOutputLine($Run, [string]$Line, [string]$SrcRoot, [string]$DstRoot) {
    if ($Line -match ('^\s*(?<cls>' + $script:RcsCopyClasses + ')\s+(?<size>\d+)\s+(?<path>\S.*?)\s*$')) {
        switch ($Matches.cls) {
            'New File' { $Run.NewFiles++ }
            'Older'    { $Run.OlderFiles++ }   # the destination's copy is newer; robocopy still overwrites it
            'Same'     { $Run.SameFiles++ }
            default    { $Run.Updated++ }
        }
        if ($Matches.cls -ne 'Same') {
            $Run.Copied++
            $Run.Bytes += [long]$Matches.size
            if ($Run.CopiedFiles.Count -lt 200000) { [void]$Run.CopiedFiles.Add($Matches.path) }
        }
        return
    }
    if ($Line -match '^\s*\*EXTRA (?<kind>File|Dir)\s+(?<size>-?\d+)?\s*(?<path>\S.*?)\s*$') {
        $Run.Extras++
        if ($Run.ExtraItems.Count -lt 100000) { [void]$Run.ExtraItems.Add([pscustomobject]@{ Kind = $Matches.kind; Size = [long]("0" + ($Matches.size -replace '-','')); Path = $Matches.path }) }
        return
    }
    if ($Line -match '^\s*New Dir\s+') { $Run.NewDirs++; return }
    # Footer table:  "Files :  Total  Copied  Skipped  Mismatch  FAILED  Extras" (exact counts from robocopy itself)
    if ($Line -match '^\s*(?<row>Dirs|Files|Bytes)\s*:\s*(?<t>\d+)\s+(?<c>\d+)\s+(?<s>\d+)\s+(?<m>\d+)\s+(?<f>\d+)\s+(?<x>\d+)\s*$') {
        $Run["Footer$($Matches.row)"] = [pscustomobject]@{ Total = [long]$Matches.t; Copied = [long]$Matches.c; Skipped = [long]$Matches.s; Mismatch = [long]$Matches.m; Failed = [long]$Matches.f; Extras = [long]$Matches.x }
        return
    }
    if ($Line -match 'ERROR (\d+) \((0x[0-9A-Fa-f]+)\)') {
        if ($Run.Errors.Count -lt 5000) { [void]$Run.Errors.Add($Line.Trim()) }
        return
    }
    if ($Line -match 'Waiting \d+ seconds\.\.\.\s*Retrying') { $Run.Retries++; return }
    if ($Line -match 'RETRY LIMIT EXCEEDED') { $Run.Failed++; return }
}
#endregion

# Robocopy prints characters outside the console code page as '?'. In a non-literal path '?' matches any one
# character, so the real file can be found again. Returns the input unchanged when there's nothing to resolve.
function Resolve-RcsLossyPath([string]$Path) {
    if ($Path -notmatch '\?' -or (Test-Path -LiteralPath $Path)) { return $Path }
    $pattern = $Path -replace '([\[\]\*`])', '`$1'
    $hit = @(Get-Item -Path $pattern -Force -ErrorAction SilentlyContinue)
    if ($hit.Count -eq 1) { return $hit[0].FullName }
    return $Path
}

#region ===== Preflight, credentials, VSS =====
function Connect-RcsCredential([string]$CredName, [string]$Path, $Run) {
    if ([string]::IsNullOrWhiteSpace($CredName)) { return $null }
    $root = Get-RcsShareRoot $Path
    if (-not $root) { Write-RcsRunLine $Run "Note: '$CredName' is only used for \\server\share paths."; return $null }
    $cred = @($script:Settings.Credentials | Where-Object { $_.Name -eq $CredName }) | Select-Object -First 1
    if (-not $cred) { throw "Saved credential '$CredName' was not found." }
    $pw = Unprotect-RcsSecret $cred.PasswordEnc
    $rc = [RcsNative]::Connect($root, [string]$cred.User, $pw)
    $pw = $null
    if ($rc -eq 1219) { throw "Windows is already connected to $root with a different account (error 1219). Disconnect it (net use $root /delete) or use 'Logged-in user'." }
    if ($rc -ne 0 -and $rc -ne 85) { throw "Couldn't connect to $root as $($cred.User): $(New-Object ComponentModel.Win32Exception($rc) | ForEach-Object Message)" }
    Write-RcsRunLine $Run "Connected to $root as $($cred.User)"
    return $root
}

function New-RcsShadowSource([string]$Source, $Run) {
    $full = [IO.Path]::GetFullPath($Source)
    $vol = [IO.Path]::GetPathRoot($full)
    Write-RcsRunLine $Run "Creating a shadow copy of $vol ..."
    $r = Invoke-CimMethod -ClassName Win32_ShadowCopy -MethodName Create -Arguments @{ Volume = $vol; Context = 'ClientAccessible' }
    if ($r.ReturnValue -ne 0) { throw "Shadow copy failed (code $($r.ReturnValue)). Run as administrator; the Volume Shadow Copy service must be running." }
    $sc = Get-CimInstance -ClassName Win32_ShadowCopy | Where-Object { $_.ID -eq $r.ShadowID } | Select-Object -First 1
    $link = Join-Path $env:TEMP ('RCS_VSS_' + ($r.ShadowID -replace '[{}]', ''))
    $out = cmd.exe /c "mklink /d `"$link`" `"$($sc.DeviceObject)\`"" 2>&1
    if (-not (Test-Path -LiteralPath $link)) { Remove-CimInstance -InputObject $sc; throw "Couldn't link to the shadow copy: $out" }
    $rel = $full.Substring($vol.Length)
    Write-RcsRunLine $Run "Copying from snapshot $($sc.DeviceObject)"
    return [pscustomobject]@{ ShadowId = $r.ShadowID; Link = $link; Source = [IO.Path]::Combine($link, $rel) }
}

function Remove-RcsShadowSource($Shadow) {
    if (-not $Shadow) { return }
    try { cmd.exe /c "rmdir `"$($Shadow.Link)`"" 2>&1 | Out-Null } catch {}
    try { Get-CimInstance -ClassName Win32_ShadowCopy | Where-Object { $_.ID -eq $Shadow.ShadowId } | Remove-CimInstance } catch {}
}

function Invoke-RcsHookScript([string]$Path, $Run, $Job, [string]$Stage) {
    if ([string]::IsNullOrWhiteSpace($Path)) { return 0 }
    $p = [Environment]::ExpandEnvironmentVariables($Path.Trim().Trim('"'))
    if (-not (Test-Path -LiteralPath $p)) { throw "$Stage script not found: $p" }
    Write-RcsRunLine $Run "Running $Stage script: $p"
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    if ($p -match '\.ps1$') { $psi.FileName = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'; $psi.Arguments = '-NoProfile -NonInteractive -ExecutionPolicy Bypass -File ' + (Format-RcsArg $p) }
    else { $psi.FileName = Join-Path $env:SystemRoot 'System32\cmd.exe'; $psi.Arguments = '/c "' + $p + '"' }
    $psi.UseShellExecute = $false; $psi.CreateNoWindow = $true; $psi.RedirectStandardOutput = $true; $psi.RedirectStandardError = $true
    # Per-process environment: concurrent runs can't overwrite each other's values.
    $vars = @{ RCS_JOB_NAME = [string]$Job.Name; RCS_JOB_ID = [string]$Job.Id; RCS_EXIT_CODE = [string]$Run.ExitCode; RCS_RESULT = [string]$Run.Result
               RCS_LOG = [string]$Run.LogPath; RCS_SOURCE = [string]$Job.Source; RCS_DESTINATION = [string](Get-RcsEffectiveDestination $Job) }
    foreach ($k in $vars.Keys) { $psi.EnvironmentVariables[$k] = $vars[$k] }
    $proc = [System.Diagnostics.Process]::Start($psi)
    $errTask = $proc.StandardError.ReadToEndAsync()
    $stdout = $proc.StandardOutput.ReadToEnd()
    $proc.WaitForExit()
    $code = $proc.ExitCode
    foreach ($l in (($stdout + $errTask.Result) -split "`r?`n")) { if ($l) { Write-RcsRunLine $Run ("  " + $l) } }
    Write-RcsRunLine $Run "$Stage script exit code: $code"
    return $code
}
#endregion

#region ===== The run itself =====
# Counts what a job will copy by running robocopy /L with the same switches (no logging, no file list).
# Sets $Run.TotalFiles / $Run.TotalBytes; leaves them at -1 if skipped, stopped or unreadable.
function Invoke-RcsEstimate($Run, $Cmd) {
    $Run.State = 'Estimating'; $Run.StateText = 'Counting what needs to be copied'
    $args2 = New-Object System.Collections.ArrayList
    foreach ($x in $Cmd.Args) { if ($x -notmatch '^/(UNILOG\+?:.*|LOG\+?:.*|TEE|V|R:\d+|W:\d+|NFL|NDL|NJH|NJS|FP|NP)$') { [void]$args2.Add($x) } }
    foreach ($x in '/L', '/NFL', '/NDL', '/NJH', '/NP', '/R:0', '/W:0') { [void]$args2.Add($x) }
    $estCmd = [pscustomobject]@{ Source = $Cmd.Source; Destination = $Cmd.Destination; Args = [string[]]$args2.ToArray() }
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = (Get-RcsCapabilities).Path
    $psi.Arguments = Get-RcsCommandLine $estCmd
    $psi.UseShellExecute = $false; $psi.RedirectStandardOutput = $true; $psi.RedirectStandardError = $true; $psi.CreateNoWindow = $true
    $t0 = Get-Date
    Write-RcsRunLine $Run 'Counting what needs to be copied (a dry run with the same settings; nothing is changed)...'
    try {
        $p = [System.Diagnostics.Process]::Start($psi)
        $Run.EstimateProcess = $p
        $outTask = $p.StandardOutput.ReadToEndAsync(); $errTask = $p.StandardError.ReadToEndAsync()
        while (-not $p.WaitForExit(250)) {
            if ($Run.StopRequested -or $Run.SkipEstimate) { try { $p.Kill() } catch {}; break }
        }
        $p.WaitForExit()
        $out = $outTask.Result
        $Run.EstimateProcess = $null
        if ($Run.StopRequested) { throw 'STOPPED' }
        if ($Run.SkipEstimate) { Write-RcsRunLine $Run 'Estimate skipped.'; return }
        $files = $null; $bytes = $null
        foreach ($l in ($out -split "`r?`n")) {
            if ($l -match '^\s*Files\s*:\s*(\d+)\s+(\d+)\s+(\d+)') { $files = [long]$Matches[2] }
            if ($l -match '^\s*Bytes\s*:\s*(\d+)\s+(\d+)\s+(\d+)') { $bytes = [long]$Matches[2] }
        }
        if ($null -ne $files -and $null -ne $bytes) {
            $Run.TotalFiles = $files; $Run.TotalBytes = $bytes
            Write-RcsRunLine $Run ("To copy: {0:N0} files, {1} (counted in {2})." -f $files, (Format-RcsBytes $bytes), (Format-RcsDuration ((Get-Date) - $t0)))
        } else {
            Write-RcsRunLine $Run 'Could not read the estimate; progress will show activity only.'
        }
    } catch {
        if ($_.Exception.Message -eq 'STOPPED') { throw }
        Write-RcsRunLine $Run "Estimate unavailable: $($_.Exception.Message)"
    } finally { $Run.EstimateProcess = $null }
}

# Samples how many bytes robocopy has really written (including files still in progress) and keeps a 10-second
# rolling rate. Called from the UI timer; cheap. Falls back to finished-file bytes when counters aren't available
# (for example server-side copies between folders on the same file server).
function Update-RcsRunRate($Run) {
    if ($Run.State -ne 'Running' -or -not $Run.Process) { if ($Run.State -eq 'Paused') { $Run.Rate = 0 }; return }
    $now = [DateTime]::UtcNow
    $last = $null; if ($Run.Samples.Count) { $last = $Run.Samples[$Run.Samples.Count - 1] }
    if ($last -and ($now - $last.T).TotalMilliseconds -lt 900) { return }
    $wb = -1
    try { $wb = [RcsNative]::WriteBytes($Run.Process.Handle) } catch {}
    $done = [long]$Run.Bytes
    if ($wb -ge 0) {
        if ($null -eq $Run.IoBase) { $Run.IoBase = $wb }
        $live = [Math]::Max($done, [long]($wb - $Run.IoBase))
    } else { $live = $done }
    if ([long]$Run.TotalBytes -gt 0) { $live = [Math]::Min($live, [long]$Run.TotalBytes) }
    $Run.LiveBytes = [Math]::Max([long]$Run.LiveBytes, $live)
    [void]$Run.Samples.Add([pscustomobject]@{ T = $now; B = [long]$Run.LiveBytes })
    while ($Run.Samples.Count -gt 2 -and ($now - $Run.Samples[0].T).TotalSeconds -gt 10) { $Run.Samples.RemoveAt(0) }
    $first = $Run.Samples[0]
    $dt = ($now - $first.T).TotalSeconds
    if ($dt -ge 1.5) { $Run.Rate = [double]([long]$Run.LiveBytes - $first.B) / $dt }
}

# Percent done (0-100) from the estimate, or -1 when there is no estimate.
function Get-RcsRunPercent($Run) {
    if ($Run.Done) { return 100 }
    $tb = [long]$Run.TotalBytes; $tf = [long]$Run.TotalFiles
    $b = [Math]::Max([long]$Run.LiveBytes, [long]$Run.Bytes)
    if ($tb -gt 0) { return [Math]::Min(99.5, 100.0 * $b / $tb) }
    if ($tf -gt 0) { return [Math]::Min(99.5, 100.0 * [long]$Run.Copied / $tf) }
    if ($tf -eq 0 -and $tb -eq 0) { return 99.5 }   # estimate says nothing to copy
    return -1
}

# Seconds left, or -1 when unknown.
function Get-RcsRunSecondsLeft($Run) {
    $tb = [long]$Run.TotalBytes
    if ($tb -le 0 -or $Run.Done -or -not $Run.CopyStarted) { return -1 }
    $b = [Math]::Max([long]$Run.LiveBytes, [long]$Run.Bytes)
    $rate = [double]$Run.Rate
    $el = ((Get-Date) - $Run.CopyStarted).TotalSeconds
    if ($rate -le 0 -and $el -gt 3 -and $b -gt 0) { $rate = $b / $el }
    if ($rate -le 0) { return -1 }
    return [Math]::Max(0, ($tb - $b) / $rate)
}

function Invoke-RcsRunCore($Run, $Job) {
    $slotHandles = @(); $destMutex = $null; $exMutex = $null; $connected = @(); $shadow = $null; $sem = $null
    try {
        $Run.State = 'Queued'
        # 1. same-destination guard
        $eff = Get-RcsEffectiveDestination $Job
        if ($script:Settings.SameDestinationGuard) {
            $destMutex = New-RcsNamedObject 'Mutex' ('RCSPro_Dest_' + (Get-RcsHash8 (Get-RcsNormalizedPath $eff)))
            $Run.StateText = 'Waiting: another job is writing to the same destination'
            if (-not (Wait-RcsHandle $Run $destMutex)) { $destMutex.Dispose(); $destMutex = $null; throw 'STOPPED' }
        }
        # 2. job slots
        $max = [Math]::Max(1, [int]$script:Settings.MaxConcurrent)
        $sem = New-RcsNamedObject 'Semaphore' ("RCSPro_Slots_$max") $max
        if ($Job.Concurrency -eq 'Exclusive') {
            $exMutex = New-RcsNamedObject 'Mutex' 'RCSPro_Exclusive'
            $Run.StateText = 'Waiting for other jobs to finish'
            if (-not (Wait-RcsHandle $Run $exMutex)) { $exMutex.Dispose(); $exMutex = $null; throw 'STOPPED' }
            for ($i = 0; $i -lt $max; $i++) { if (-not (Wait-RcsHandle $Run $sem)) { throw 'STOPPED' }; $slotHandles += $sem }
        } else {
            $Run.StateText = 'Waiting for a free job slot'
            if (-not (Wait-RcsHandle $Run $sem)) { throw 'STOPPED' }
            $slotHandles += $sem
        }

        $Run.State = 'Starting'; $Run.StateText = 'Preparing'
        $Run.Started = Get-Date
        $issues = @(@(Get-RcsIssues $Job -ForRun) | Where-Object { $_.Level -eq 'Error' })
        if ($issues.Count) { throw ('Blocked by the advisor: ' + (($issues | ForEach-Object Title) -join '; ')) }

        # 3. credentials + preflight
        $r1 = Connect-RcsCredential $Job.SourceCred $Job.Source $Run; if ($r1) { $connected += $r1 }
        $r2 = Connect-RcsCredential $Job.DestCred $Job.Destination $Run; if ($r2 -and $r2 -ne $r1) { $connected += $r2 }
        $src = ([string]$Job.Source).Trim().Trim('"')
        if (-not (Test-Path -LiteralPath $src)) {
            if ($Job.StopIfUnreachable) { throw "Source isn't reachable: $src" }
            Write-RcsRunLine $Run "Warning: source not reachable right now: $src"
        }
        $droot = Get-RcsShareRoot $eff
        if ($Job.StopIfUnreachable -and $droot -and -not (Test-Path -LiteralPath $droot)) { throw "Destination share isn't reachable: $droot" }

        # 4. pre-run script
        if ($Job.PreScript -and -not $Run.Simulate) {
            $pc = Invoke-RcsHookScript $Job.PreScript $Run $Job 'Pre-run'
            if ($pc -ne 0) { throw "Pre-run script failed (exit $pc); the copy did not start." }
        }

        # 5. VSS
        $srcOverride = ''
        if ($Job.Vss -and -not $Run.Simulate) { $shadow = New-RcsShadowSource $src $Run; $srcOverride = $shadow.Source }

        # 6. log + command
        $Run.LogPath = Get-RcsLogPath $Job
        $logDir = Split-Path -Parent $Run.LogPath
        if (-not (Test-Path -LiteralPath $logDir)) { New-Item -ItemType Directory -Path $logDir -Force | Out-Null }
        if ($Job.LogAppend -and (Test-Path -LiteralPath $Run.LogPath) -and [int]$Job.LogMaxMB -gt 0 -and (Get-Item -LiteralPath $Run.LogPath).Length -gt ([long]$Job.LogMaxMB * 1MB)) {
            Rename-Item -LiteralPath $Run.LogPath -NewName ((Split-Path -Leaf $Run.LogPath) + '.' + (Get-Date).ToString('yyyyMMddHHmmss') + '.old')
        }
        $cmd = Get-RcsCommand $Job -Simulate:([bool]$Run.Simulate) -LogPath $Run.LogPath -SourceOverride $srcOverride
        $argLine = Get-RcsCommandLine $cmd
        $Run.CommandLine = "robocopy $argLine"
        Write-RcsRunLine $Run $Run.CommandLine

        # 7a. estimate: a dry run with the same settings counts exactly what will be copied, so progress can show
        #     a percentage and time left. Skipped for simulations, real-time jobs and unattended (scheduled) runs.
        if (-not $Run.Simulate -and -not $Job.Monitor -and -not $Run.NoQueue -and -not $Run.SkipEstimate -and [long]$Run.TotalBytes -lt 0) {
            Invoke-RcsEstimate $Run $cmd
        }

        # 7. launch
        $psi = New-Object System.Diagnostics.ProcessStartInfo
        $psi.FileName = (Get-RcsCapabilities).Path
        $psi.Arguments = $argLine
        $psi.UseShellExecute = $false
        $psi.RedirectStandardOutput = $true
        $psi.RedirectStandardError = $true
        $psi.CreateNoWindow = $true
        # Robocopy's console output (and, on current builds, even /UNILOG) uses the OEM code page: characters it can't
        # show become '?'. Counts come from robocopy's own footer; Resolve-RcsLossyPath maps '?' names back to real files.
        $oem = [Text.Encoding]::GetEncoding([Globalization.CultureInfo]::CurrentCulture.TextInfo.OEMCodePage)
        $psi.StandardOutputEncoding = $oem; $psi.StandardErrorEncoding = $oem
        if ($Run.StopRequested) { throw 'STOPPED' }
        $proc = [System.Diagnostics.Process]::Start($psi)
        $Run.Process = $proc
        $Run.CopyStarted = Get-Date
        $Run.State = 'Running'; $Run.StateText = 'Running'
        $errTask = $proc.StandardError.ReadToEndAsync()
        $srcRoot = $cmd.Source; $dstRoot = $cmd.Destination
        while ($null -ne ($line = $proc.StandardOutput.ReadLine())) {
            if ($line.Length) { Write-RcsRunLine $Run $line; Read-RcsOutputLine $Run $line $srcRoot $dstRoot }
        }
        $proc.WaitForExit()
        $stderr = $errTask.Result
        if ($stderr) { Write-RcsRunLine $Run $stderr }
        $Run.ExitCode = $proc.ExitCode
        $Run.Process = $null


        $ff = $Run['FooterFiles']
        if ($ff) {
            $Run.Copied = [int]$ff.Copied; $Run.Failed = [int]$ff.Failed + [int]$ff.Mismatch
            $fd = $Run['FooterDirs']; $Run.Extras = [int]$ff.Extras + $(if ($fd) { [int]$fd.Extras } else { 0 })
            $fb = $Run['FooterBytes']; if ($fb) { $Run.Bytes = [long]$fb.Copied }
        }
        if ($Run.StopRequested) {
            $Run.State = 'Cancelled'; $Run.Result = 'Stopped'; $Run.Meaning = 'stopped by user; files already copied stay copied'
        } else {
            $info = Get-RcsExitInfo $Run.ExitCode
            $Run.Result = $info.Result; $Run.Meaning = $info.Meaning
            if ($info.Code -ge 8) { $Run.State = 'Failed' } else { $Run.State = 'Completed' }
            if ($Run.Failed -eq 0 -and $info.Code -ge 8) { $Run.Failed = [Math]::Max(1, @($Run.Errors).Count) }
        }

        # 8. verify
        if (-not $Run.Simulate -and -not $Run.StopRequested -and $Job.Verify -and $Job.LogLevel -ne 'Minimal' -and $Run.CopiedFiles.Count) {
            $Run.StateText = 'Verifying checksums'
            Write-RcsRunLine $Run "Verifying $($Run.CopiedFiles.Count) copied files (SHA-256)..."
            $bad = 0; $checked = 0
            $sr = $srcRoot.TrimEnd('\'); $dr = $dstRoot.TrimEnd('\')
            foreach ($f0 in @($Run.CopiedFiles)) {
                if ($Run.StopRequested) { break }
                $f = $f0
                if ($Job.Mode -ne 'Move') { $f = Resolve-RcsLossyPath $f0 }
                if (-not $f.StartsWith($sr, [StringComparison]::OrdinalIgnoreCase)) { continue }
                $d = $dr + $f.Substring($sr.Length)
                if ($Job.Mode -eq 'Move') { $d = Resolve-RcsLossyPath $d }
                try {
                    if ($Job.Mode -eq 'Move') {
                        # source is gone after a move: confirm the file arrived
                        $checked++
                        if (-not (Test-Path -LiteralPath $d)) { $bad++; Write-RcsRunLine $Run "MISSING AFTER MOVE: $d" }
                        continue
                    }
                    $a = (Get-FileHash -LiteralPath $f -Algorithm SHA256 -ErrorAction Stop).Hash
                    $b = (Get-FileHash -LiteralPath $d -Algorithm SHA256 -ErrorAction Stop).Hash
                    $checked++
                    if ($a -ne $b) { $bad++; Write-RcsRunLine $Run "CHECKSUM MISMATCH: $d" }
                } catch { $bad++; Write-RcsRunLine $Run "Could not verify $d : $($_.Exception.Message)" }
            }
            $Run.VerifyText = "$checked verified, $bad problems"
            Write-RcsRunLine $Run "Verification: $($Run.VerifyText)"
            if ($bad -gt 0 -and $Run.Result -eq 'Successful') { $Run.Result = 'Warnings'; $Run.Meaning += ', checksum problems' }
        }
    }
    catch {
        $msg = $_.Exception.Message
        if ($msg -eq 'STOPPED' -or $Run.StopRequested) {
            $Run.State = 'Cancelled'; $Run.Result = 'Stopped'; $Run.Meaning = 'stopped before it started'
        } else {
            $Run.State = 'Failed'; $Run.Result = 'Failed'; $Run.Error = $msg; $Run.Meaning = $msg
            Write-RcsRunLine $Run "ERROR: $msg"
        }
        if ($null -eq $Run.ExitCode) { $Run.ExitCode = -1 }
    }
    finally {
        if ($Run.Process) { try { if (-not $Run.Process.HasExited) { $Run.Process.Kill() } } catch {} ; $Run.Process = $null }
        Remove-RcsShadowSource $shadow
        foreach ($c in $connected) { try { [RcsNative]::Release($c) } catch {} }
        foreach ($h in $slotHandles) { try { [void]$h.Release() } catch {} }
        if ($sem) { $sem.Dispose() }
        if ($exMutex) { try { $exMutex.ReleaseMutex() } catch {}; $exMutex.Dispose() }
        if ($destMutex) { try { $destMutex.ReleaseMutex() } catch {}; $destMutex.Dispose() }
        $Run.Ended = Get-Date
    }

    # 9. post-run script, history, email (after slots are released)
    try {
        if ($Job.PostScript -and -not $Run.Simulate -and $Run.Started) {
            $ok = ($Run.Result -in @('Successful','Warnings'))
            $doIt = ($Job.PostWhen -eq 'Always') -or ($Job.PostWhen -eq 'Success' -and $ok) -or ($Job.PostWhen -eq 'Failure' -and -not $ok)
            if ($doIt) { [void](Invoke-RcsHookScript $Job.PostScript $Run $Job 'Post-run') }
        }
    } catch { Write-RcsRunLine $Run "Post-run script error: $($_.Exception.Message)" }

    if (-not $Run.Simulate) {
        try { $Run.MailStatus = Send-RcsJobMail $Job $Run } catch { $Run.MailStatus = "Failed: $($_.Exception.Message)"; Write-RcsRunLine $Run "Email failed: $($_.Exception.Message)" }
        try { Save-RcsRunResult $Run $Job } catch { Write-RcsRunLine $Run "Couldn't save history: $($_.Exception.Message)" }
        try { Remove-RcsOldLogs $Job } catch {}
    }
    $Run.Done = $true
    return $Run
}

function Save-RcsRunResult($Run, $Job) {
    $start = $Run.Started; if (-not $start) { $start = Get-Date }
    $dur = ''
    if ($Run.Started -and $Run.Ended) { $ts = $Run.Ended - $Run.Started; $dur = '{0}h {1:00}m {2:00}s' -f [int][Math]::Floor($ts.TotalHours), $ts.Minutes, $ts.Seconds }
    $entry = [pscustomobject][ordered]@{
        RunId = $Run.RunId; JobId = $Run.JobId; JobName = $Run.JobName
        Start = $start.ToString('s'); End = $(if ($Run.Ended) { $Run.Ended.ToString('s') } else { '' }); Duration = $dur
        RunBy = $Run.RunBy; AppVersion = $script:AppVersion; Result = $Run.Result; ExitCode = $Run.ExitCode; Meaning = $Run.Meaning
        Copied = $Run.Copied; Failed = $Run.Failed; Extras = $Run.Extras; Bytes = $Run.Bytes
        Verify = $Run.VerifyText; Mail = $Run.MailStatus; Log = $Run.LogPath; Command = $Run.CommandLine
    }
    if ($Job -and $Job.PSObject.Properties['KeepLog'] -and -not $Job.KeepLog -and $Run.LogPath -and -not $Run.Simulate) {
        # 'Log job progress' is off: the log was only needed while the run was live.
        Remove-Item -LiteralPath $Run.LogPath -Force -ErrorAction SilentlyContinue
        $entry.Log = ''; $Run.LogPath = ''
    }
    Add-RcsHistory $entry
    Update-RcsJobResult $Run.JobId @{ LastRun = $start.ToString('s'); LastResult = $Run.Result; LastExit = $Run.ExitCode; LastLog = $Run.LogPath }
}

function Remove-RcsOldLogs($Job) {
    # Only prunes logs this app names with a %date% stamp; never touches other files in the folder.
    if ([int]$Job.LogKeepDays -le 0) { return }
    $template = [string]$Job.LogPath
    if ([string]::IsNullOrWhiteSpace($template)) {
        $safe = ([string]$Job.Name) -replace '[\\/:*?"<>|]', '_'
        $template = Join-Path (Join-Path $script:Settings.LogFolder $safe) '%date%.log'
    }
    if ($template -notmatch '%date%') { return }
    $template = [Environment]::ExpandEnvironmentVariables($template)
    $dir = Split-Path -Parent $template
    $leaf = Split-Path -Leaf $template
    if ($leaf -notmatch '%date%' -or -not (Test-Path -LiteralPath $dir)) { return }
    $rx = '^' + [regex]::Escape($leaf).Replace('%date%', '\d{4}-\d{2}-\d{2}_\d{6}') + '(\.\d{14}\.old)?$'
    $cut = (Get-Date).AddDays(-[int]$Job.LogKeepDays)
    Get-ChildItem -LiteralPath $dir -File -ErrorAction SilentlyContinue | Where-Object { $_.Name -match $rx -and $_.LastWriteTime -lt $cut } | Remove-Item -Force -ErrorAction SilentlyContinue
}

function Stop-RcsRun($Run) {
    if ($Run.External) { $Run.StopRequested = $true; $Run.StateText = 'Stopping'; Send-RcsLiveControl $Run 'stop'; return }
    $Run.StopRequested = $true
    $Run.StateText = 'Stopping'
    $p = $Run.Process
    if ($p) {
        try { if ($Run.Paused) { [void][RcsNative]::NtResumeProcess($p.Handle); $Run.Paused = $false } } catch {}
        try { if (-not $p.HasExited) { $p.Kill() } } catch {}
    }
}

function Suspend-RcsRun($Run) {
    if ($Run.External) { Send-RcsLiveControl $Run 'pause'; return $true }
    $p = $Run.Process
    if (-not $p -or $Run.Paused) { return $false }
    if ([RcsNative]::NtSuspendProcess($p.Handle) -eq 0) { $Run.Paused = $true; $Run.State = 'Paused'; $Run.StateText = 'Paused'; return $true }
    return $false
}
function Resume-RcsRun($Run) {
    if ($Run.External) { Send-RcsLiveControl $Run 'resume'; return $true }
    $p = $Run.Process
    if (-not $p -or -not $Run.Paused) { return $false }
    if ([RcsNative]::NtResumeProcess($p.Handle) -eq 0) { $Run.Paused = $false; $Run.State = 'Running'; $Run.StateText = 'Running'; return $true }
    return $false
}
#endregion

#region ===== Background runner (UI) =====
# Each run gets its own runspace that dot-sources this script in library mode, so the UI never blocks.
function Start-RcsBackgroundRun($Job, [bool]$Simulate, $KnownTotals = $null, $Run = $null) {
    $run = $(if ($Run) { $Run } else { New-RcsRun $Job $Simulate })
    # Totals already counted (the review dry run before a Mirror or Move): no need to count again.
    if ($KnownTotals) { $run.TotalFiles = [long]$KnownTotals.Files; $run.TotalBytes = [long]$KnownTotals.Bytes }
    $iss = [System.Management.Automation.Runspaces.InitialSessionState]::CreateDefault()
    try { $iss.ExecutionPolicy = [Microsoft.PowerShell.ExecutionPolicy]::Bypass } catch {}
    $rs = [runspacefactory]::CreateRunspace($iss)
    $rs.ApartmentState = 'MTA'
    $rs.Open()
    $ps = [powershell]::Create()
    $ps.Runspace = $rs
    $jobJson = ($Job | ConvertTo-Json -Depth 8)
    [void]$ps.AddScript({
        param($ScriptPath, $Run, $JobJson, $DataDir)
        . $ScriptPath -LibraryOnly -DataDir $DataDir
        $job = $JobJson | ConvertFrom-Json
        $job.Filters = @($job.Filters | Where-Object { $_ })
        try { Invoke-RcsRunCore $Run $job | Out-Null }
        catch { $Run.Error = $_.Exception.Message; $Run.State = 'Failed'; $Run.Result = 'Failed'; $Run.Done = $true }
    }).AddArgument((Get-RcsScriptPath)).AddArgument($run).AddArgument($jobJson).AddArgument($script:DataDir)
    $run.PowerShell = $ps
    $run.Runspace = $rs
    $run.AsyncResult = $ps.BeginInvoke()
    return $run
}

function Complete-RcsBackgroundRun($Run) {
    try {
        if ($Run.PowerShell) {
            try { $Run.PowerShell.EndInvoke($Run.AsyncResult) } catch {}
            foreach ($e in $Run.PowerShell.Streams.Error) { $Run.Lines.Enqueue("Background error: $e") }
            $Run.PowerShell.Dispose(); $Run.PowerShell = $null
        }
        if ($Run.Runspace) { $Run.Runspace.Close(); $Run.Runspace.Dispose(); $Run.Runspace = $null }
    } catch {}
}
#endregion

#region ===== Live status for runs started outside the window (scheduled runs) =====
# A scheduled run is a separate process. It writes live\<job id>.json about once a second, so an open window can show it as
# running, with the same progress window as its own runs. The window sends stop/pause/resume/skip through live\<job id>.ctl.
$script:RcsLiveSkip = @('Process','PowerShell','Runspace','AsyncResult','Lines','EstimateProcess','IoBase','Samples','ExtraItems','CopiedFiles','Errors','JobSnapshot','UiLines','Job')
$script:RcsLiveDates = @('Started','Ended','CopyStarted','Updated')
function Get-RcsLiveDir { return (Join-Path $script:DataDir 'live') }

function Write-RcsLiveStatus($Run, $Tail, [long]$Seq) {
    $o = [ordered]@{}
    foreach ($k in @($Run.Keys)) {
        if ($script:RcsLiveSkip -contains $k) { continue }
        $v = $Run[$k]
        if ($null -eq $v -or $v -is [string] -or $v -is [bool] -or $v -is [int] -or $v -is [long] -or $v -is [double]) { $o[$k] = $v }
        elseif ($v -is [datetime]) { $o[$k] = $v.ToString('o') }
        elseif ($k -like 'Footer*') { $o[$k] = $v }
    }
    $o.HostPid = $PID; $o.Updated = (Get-Date).ToString('o'); $o.LineSeq = $Seq; $o.Tail = @($Tail)
    $dir = Get-RcsLiveDir
    if (-not (Test-Path -LiteralPath $dir)) { [void](New-Item -ItemType Directory -Path $dir -Force) }
    $f = Join-Path $dir ("{0}.json" -f [int]$Run.JobId); $tmp = "$f.tmp"
    [IO.File]::WriteAllText($tmp, ($o | ConvertTo-Json -Depth 4 -Compress), [Text.Encoding]::UTF8)
    try { [IO.File]::Copy($tmp, $f, $true) } finally { Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue }
}

# Runs the job in a background runspace and publishes its live status until it finishes (used for scheduled runs).
function Invoke-RcsWatchedRun($Run, $Job) {
    $Run.Headless = $true
    $Run = Start-RcsBackgroundRun $Job $false $null $Run
    $tail = New-Object System.Collections.Generic.Queue[string]; $seq = [long]0
    $ctl = Join-Path (Get-RcsLiveDir) ("{0}.ctl" -f [int]$Job.Id)
    Remove-Item -LiteralPath $ctl -Force -ErrorAction SilentlyContinue
    $drain = { $l = $null; while ($Run.Lines.TryDequeue([ref]$l)) { $script:RcsSeq++; $tail.Enqueue($l); if ($tail.Count -gt 300) { [void]$tail.Dequeue() } } }
    $script:RcsSeq = [long]0
    while (-not $Run.AsyncResult.IsCompleted) {
        & $drain
        try { Update-RcsRunRate $Run } catch {}
        if (Test-Path -LiteralPath $ctl) {
            $c = ''; try { $c = ([IO.File]::ReadAllText($ctl)).Trim() } catch {}
            Remove-Item -LiteralPath $ctl -Force -ErrorAction SilentlyContinue
            switch ($c) { 'stop' { Stop-RcsRun $Run } 'pause' { [void](Suspend-RcsRun $Run) } 'resume' { [void](Resume-RcsRun $Run) } 'skip' { $Run.SkipEstimate = $true } }
        }
        try { Write-RcsLiveStatus $Run $tail $script:RcsSeq } catch {}
        Start-Sleep -Milliseconds 700
    }
    Complete-RcsBackgroundRun $Run
    & $drain
    if (-not $Run.Done) { $Run.Done = $true; if (-not $Run.Result) { $Run.Result = 'Failed'; $Run.State = 'Failed' } }
    try { Write-RcsLiveStatus $Run $tail $script:RcsSeq } catch {}
    return $Run
}

function Send-RcsLiveControl($Run, [string]$Command) {
    $dir = Get-RcsLiveDir
    try { [IO.File]::WriteAllText((Join-Path $dir ("{0}.ctl" -f [int]$Run.JobId)), $Command) } catch {}
}

# Window side: pick up scheduled runs from live\*.json. Returns $true when the list of runs changed.
function Sync-RcsExternalRuns {
    $dir = Get-RcsLiveDir
    if (-not (Test-Path -LiteralPath $dir)) { return $false }
    $changed = $false
    foreach ($f in @(Get-ChildItem -LiteralPath $dir -Filter '*.json' -File -ErrorAction SilentlyContinue)) {
        $s = $null; try { $s = [IO.File]::ReadAllText($f.FullName) | ConvertFrom-Json } catch { continue }
        if (-not $s -or -not $s.JobId) { continue }
        $id = [int]$s.JobId
        $upd = $s.Updated; if ($upd -isnot [datetime]) { try { $upd = [datetime]::Parse([string]$upd, $null, [Globalization.DateTimeStyles]::RoundtripKind) } catch { $upd = $f.LastWriteTime } }
        $alive = $false; try { $alive = [bool](Get-Process -Id ([int]$s.HostPid) -ErrorAction Stop) } catch {}
        $r = $script:Runs[$id]
        $mine = $r -and $r.External -and $r.RunId -eq $s.RunId
        if ($r -and -not $r.External -and -not $r.Finalized) { continue }       # this window is running the job itself
        if (-not $s.Done -and (-not $alive -or ((Get-Date) - $upd).TotalMinutes -gt 3)) {
            Remove-Item -LiteralPath $f.FullName -Force -ErrorAction SilentlyContinue       # left behind by a run that crashed
            if ($mine -and -not $r.Finalized) { $r.Done = $true; if (-not $r.Result) { $r.Result = 'Failed'; $r.State = 'Failed'; $r.Meaning = 'the scheduled run stopped unexpectedly' } }
            continue
        }
        if ($s.Done -and -not $mine) {
            if (((Get-Date) - $upd).TotalMinutes -gt 2) { Remove-Item -LiteralPath $f.FullName -Force -ErrorAction SilentlyContinue }
            continue
        }
        if (-not $mine) {
            $r = [hashtable]::Synchronized(@{})
            $r.External = $true; $r.LineSeq = [long]0; $r.Finalized = $false
            $r.Lines = New-Object 'System.Collections.Concurrent.ConcurrentQueue[string]'
            $script:Runs[$id] = $r; $changed = $true
        }
        foreach ($p in $s.PSObject.Properties) {
            if ($p.Name -in @('Tail','LineSeq','Updated','HostPid')) { continue }
            $v = $p.Value
            if ($script:RcsLiveDates -contains $p.Name -and $v -and $v -isnot [datetime]) { try { $v = [datetime]::Parse([string]$v, $null, [Globalization.DateTimeStyles]::RoundtripKind).ToLocalTime() } catch { $v = $null } }
            $r[$p.Name] = $v
        }
        $tail = @($s.Tail); $new = [long]$s.LineSeq - [long]$r.LineSeq
        if ($new -gt 0) { foreach ($l in @($tail | Select-Object -Last ([int][Math]::Min($new, $tail.Count)))) { $r.Lines.Enqueue([string]$l) } }
        $r.LineSeq = [long]$s.LineSeq
        if ($s.Done) { Remove-Item -LiteralPath $f.FullName -Force -ErrorAction SilentlyContinue; $changed = $true }
    }
    return $changed
}
#endregion

#region ===== Email =====
function Get-RcsSmtpServer([string]$Name) {
    $list = @($script:Settings.SmtpServers)
    if ($Name) { $s = $list | Where-Object { $_.Name -eq $Name } | Select-Object -First 1; if ($s) { return $s } }
    $d = $list | Where-Object { $_.IsDefault } | Select-Object -First 1
    if ($d) { return $d }
    return ($list | Select-Object -First 1)
}

function Send-RcsMail($Server, [string]$To, [string]$Cc, [string]$Subject, [string]$Body, [string]$Attachment = '') {
    if (-not $Server) { throw 'No email server is set up (Settings > Email servers).' }
    if ([string]::IsNullOrWhiteSpace($To)) { $To = [string]$Server.DefaultTo }
    if ([string]::IsNullOrWhiteSpace($To)) { throw 'No recipient address.' }
    $msg = New-Object System.Net.Mail.MailMessage
    $client = $null
    try {
        $msg.From = New-Object System.Net.Mail.MailAddress([string]$Server.From)
        foreach ($a in ($To -split '[;,]')) { if ($a.Trim()) { $msg.To.Add($a.Trim()) } }
        foreach ($a in ([string]$Cc -split '[;,]')) { if ($a.Trim()) { $msg.CC.Add($a.Trim()) } }
        $msg.Subject = $Subject
        $msg.Body = $Body
        $msg.IsBodyHtml = $true
        if ($Attachment -and (Test-Path -LiteralPath $Attachment)) {
            $fi = Get-Item -LiteralPath $Attachment
            if ($fi.Length -lt 10MB) { $msg.Attachments.Add((New-Object System.Net.Mail.Attachment($Attachment))) }
        }
        $client = New-Object System.Net.Mail.SmtpClient([string]$Server.Host, [int]$Server.Port)
        $client.EnableSsl = ($Server.Security -eq 'STARTTLS')
        $client.Timeout = 30000
        switch ($Server.Auth) {
            'Password' { $client.Credentials = New-Object System.Net.NetworkCredential([string]$Server.User, (Unprotect-RcsSecret $Server.PasswordEnc)) }
            'Windows'  { $client.UseDefaultCredentials = $true }
            default    { $client.UseDefaultCredentials = $false }
        }
        [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
        $client.Send($msg)
    } finally {
        $msg.Dispose()
        if ($client) { $client.Dispose() }
    }
}

function ConvertTo-RcsHtml([string]$s) { return [Net.WebUtility]::HtmlEncode([string]$s) }

function Send-RcsJobMail($Job, $Run) {
    if (-not $Job.EmailEnabled) { return 'Not sent' }
    $want = switch ($Run.Result) { 'Successful' { [bool]$Job.EmailOnSuccess } 'Warnings' { [bool]$Job.EmailOnWarning } default { [bool]$Job.EmailOnFailure } }
    if (-not $want) { return 'Not sent' }
    $server = Get-RcsSmtpServer $Job.EmailServer
    $color = switch ($Run.Result) { 'Successful' { '#1A7F37' } 'Warnings' { '#8A4B00' } default { '#A4262C' } }
    $rows = @(
        @('Job', $Job.Name), @('Result', "$($Run.Result) — $($Run.Meaning)"), @('Exit code', $Run.ExitCode),
        @('Source', $Job.Source), @('Destination', (Get-RcsEffectiveDestination $Job)),
        @('Started', $Run.Started), @('Finished', $Run.Ended), @('Files copied', $Run.Copied), @('Failed', $Run.Failed),
        @('Extras', $Run.Extras), @('Bytes copied', ('{0:N0}' -f $Run.Bytes)), @('Checksums', $Run.VerifyText),
        @('Computer', $env:COMPUTERNAME), @('Run by', $Run.RunBy), @('Log', $Run.LogPath)
    )
    $tr = ($rows | ForEach-Object { "<tr><td style='padding:4px 12px 4px 0;color:#555'>$(ConvertTo-RcsHtml $_[0])</td><td style='padding:4px 0'>$(ConvertTo-RcsHtml $_[1])</td></tr>" }) -join ''
    $errs = ''
    if (@($Run.Errors).Count) { $errs = '<h4>First errors</h4><pre style="font-size:12px">' + (ConvertTo-RcsHtml ((@($Run.Errors) | Select-Object -First 20) -join "`n")) + '</pre>' }
    $body = "<div style='font-family:Segoe UI,Arial,sans-serif;font-size:14px'><h3 style='color:$color;margin:0 0 8px'>$(ConvertTo-RcsHtml $Run.Result): $(ConvertTo-RcsHtml $Job.Name)</h3><table>$tr</table>$errs<p style='color:#777;font-size:12px'>Sent by $script:AppName $(Get-RcsVersionText)</p></div>"
    $att = ''; if ($Job.EmailAttachLog) { $att = $Run.LogPath }
    Send-RcsMail $server $Job.EmailTo $Job.EmailCc "[$($Run.Result)] $($Job.Name) — $script:AppName" $body $att
    return 'Sent'
}
#endregion

#region ===== Scheduling (Windows Task Scheduler) =====
function Get-RcsTaskName($Job) { return "RoboCopy Studio Pro - $($Job.Id) - $(([string]$Job.Name) -replace '[\\/:*?""<>|]', '_')" }
$script:RcsTaskPath = '\RoboCopy Studio Pro\'

# Task Scheduler is read through its own COM interface. Get-ScheduledTask can return nothing at all for a folder
# (without an error) when it can't convert one of its tasks, which made saved schedules look missing.
function Get-RcsTaskFolder([string]$Path = '') {
    if (-not $Path) { $Path = $script:RcsTaskPath.TrimEnd('\') }
    $svc = New-Object -ComObject Schedule.Service
    $svc.Connect()
    try { return $svc.GetFolder($Path) } catch { return $null }
}
function Test-RcsElevated { return ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator) }
# Creating this schedule needs admin rights only when it runs as Local System or as someone else.
function Test-RcsTaskNeedsAdmin {
    $acct = ([string]$script:Settings.TaskAccount).Trim()
    if (-not $acct -or $acct -eq 'SYSTEM') { return $true }
    return -not ($acct -ieq (Get-RcsMyAccount))
}
function Get-RcsTaskList {
    $tasks = @()
    $f = Get-RcsTaskFolder
    if ($f) { $tasks += @($f.GetTasks(1)) }
    $root = Get-RcsTaskFolder '\'
    if ($root) { $tasks += @($root.GetTasks(1) | Where-Object { $_.Name -like 'RoboCopy Studio Pro - *' }) }
    $out = @()
    foreach ($t in $tasks) {
        $next = $null; $last = $null
        try { if ($t.NextRunTime.Year -gt 2000) { $next = [datetime]$t.NextRunTime } } catch {}
        try { if ($t.LastRunTime.Year -gt 2000) { $last = [datetime]$t.LastRunTime } } catch {}
        $state = switch ([int]$t.State) { 1 { 'Disabled' } 2 { 'Queued' } 3 { 'Ready' } 4 { 'Running' } default { 'Unknown' } }
        if (-not $t.Enabled) { $state = 'Disabled' }
        $out += [pscustomobject]@{ TaskName = $t.Name; TaskPath = $script:RcsTaskPath; State = $state; Enabled = [bool]$t.Enabled; NextRunTime = $next; LastRunTime = $last; Com = $t }
    }
    return $out
}
function Unregister-RcsJobTask($Job) {
    foreach ($f in @((Get-RcsTaskFolder), (Get-RcsTaskFolder '\'))) {
        if (-not $f) { continue }
        foreach ($t in @($f.GetTasks(1))) { if ($t.Name -like "RoboCopy Studio Pro - $($Job.Id) - *") { $f.DeleteTask($t.Name, 0) } }
    }
}

# $Credential: required when the task runs as a named account (not SYSTEM).
function Register-RcsJobTask($Job, [pscredential]$Credential = $null) {
    # Task Scheduler cmdlets report most failures without stopping; make every one stop so the caller can show why.
    $ErrorActionPreference = 'Stop'
    Unregister-RcsJobTask $Job
    if ($Job.ScheduleType -eq 'Manual' -or -not $Job.Enabled) { return $null }
    $start = ConvertFrom-RcsScheduleText $Job.ScheduleStart
    switch ($Job.ScheduleType) {
        'Once'   { $trigger = New-ScheduledTaskTrigger -Once -At $start }
        'Daily'  { $trigger = New-ScheduledTaskTrigger -Daily -At $start }
        'Weekly' {
            $days = @($Job.ScheduleDays); if (-not $days.Count) { $days = @($start.DayOfWeek.ToString()) }
            $trigger = New-ScheduledTaskTrigger -Weekly -DaysOfWeek $days -At $start
        }
        'Hourly' { $trigger = New-ScheduledTaskTrigger -Once -At $start -RepetitionInterval (New-TimeSpan -Hours 1) -RepetitionDuration (New-TimeSpan -Days 3650) }
        default  { throw "Unknown schedule type $($Job.ScheduleType)" }
    }
    $exe = Join-Path $PSHOME 'powershell.exe'
    if (-not (Test-Path -LiteralPath $exe)) { $exe = Join-Path $PSHOME 'pwsh.exe' }
    $arg = '-NoProfile -NonInteractive -ExecutionPolicy Bypass -WindowStyle Hidden -File "{0}" -RunJob {1} -DataDir "{2}"' -f (Get-RcsScriptPath), [int]$Job.Id, $script:DataDir
    $action = New-ScheduledTaskAction -Execute $exe -Argument $arg -WorkingDirectory (Split-Path -Parent (Get-RcsScriptPath))
    $settings = New-ScheduledTaskSettingsSet -MultipleInstances IgnoreNew -StartWhenAvailable -ExecutionTimeLimit ([TimeSpan]::Zero) -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries
    $name = Get-RcsTaskName $Job
    $desc = "Runs '$($Job.Name)' with $script:AppName from $(Get-RcsScriptPath). Moving the script breaks this task; re-save the job's schedule after moving."
    $acct = ([string]$script:Settings.TaskAccount).Trim()
    $logon = Get-RcsTaskLogon
    $lvl = $(if (Test-RcsElevated) { 'Highest' } else { 'Limited' })   # 'Highest' needs admin rights; your own tasks don't
    if ($logon -eq 'SYSTEM') {
        $principal = New-ScheduledTaskPrincipal -UserId 'SYSTEM' -LogonType ServiceAccount -RunLevel Highest
        $task = New-ScheduledTask -Action $action -Trigger $trigger -Settings $settings -Principal $principal -Description $desc
        return Register-RcsTaskInFolder @{ TaskName = $name; InputObject = $task; Force = $true }
    }
    if ($logon -eq 'Interactive') {
        # Runs in that user's own session with their own access to shares; no password is stored. A tiny launcher keeps the console hidden.
        $vbs = Write-RcsHiddenLauncher $exe
        $action = New-ScheduledTaskAction -Execute (Join-Path $env:SystemRoot 'System32\wscript.exe') -Argument ('//B //Nologo "{0}" {1}' -f $vbs, [int]$Job.Id) -WorkingDirectory (Split-Path -Parent (Get-RcsScriptPath))
        $principal = New-ScheduledTaskPrincipal -UserId $acct -LogonType Interactive -RunLevel $lvl
        $task = New-ScheduledTask -Action $action -Trigger $trigger -Settings $settings -Principal $principal -Description ($desc + ' Runs only while ' + $acct + ' is signed in.')
        return Register-RcsTaskInFolder @{ TaskName = $name; InputObject = $task; Force = $true }
    }
    if (-not $Credential) { throw "A password for $acct is needed to schedule this job." }
    # Windows Task Scheduler stores the password; this app never does.
    return Register-RcsTaskInFolder @{ TaskName = $name; Action = $action; Trigger = $trigger; Settings = $settings; Description = $desc
        User = $Credential.UserName; Password = ($Credential.GetNetworkCredential().Password); RunLevel = $lvl; Force = $true }
}

# Registers in the app's Task Scheduler folder. Without admin rights Windows may not let you create that folder;
# then the task goes in the top level (still named "RoboCopy Studio Pro - ..."), where you may create tasks for yourself.
function Register-RcsTaskInFolder([hashtable]$P) {
    try { return Register-ScheduledTask @P -TaskPath $script:RcsTaskPath -ErrorAction Stop }
    catch {
        if (Test-RcsElevated) { throw }
        return Register-ScheduledTask @P -TaskPath '\' -ErrorAction Stop
    }
}

# Starts a scheduled run with no console window flashing up (used for tasks that run in a signed-in user's session).
function Write-RcsHiddenLauncher([string]$Exe) {
    $p = Join-Path $script:DataDir 'run-hidden.vbs'
    $cmd = ('"{0}" -NoProfile -NonInteractive -ExecutionPolicy Bypass -WindowStyle Hidden -File "{1}" -RunJob ' -f $Exe, (Get-RcsScriptPath)) -replace '"', '""'
    $dd = ([string]$script:DataDir) -replace '"', '""'
    $lines = @(
        "' $script:AppName starts a scheduled job without a console window. Rewritten each time a schedule is saved.",
        'If WScript.Arguments.Count < 1 Then WScript.Quit 2',
        ('WScript.Quit CreateObject("WScript.Shell").Run("{0}" & CLng(WScript.Arguments(0)) & " -DataDir ""{1}""", 0, True)' -f $cmd, $dd)
    )
    [IO.File]::WriteAllText($p, (($lines -join "`r`n") + "`r`n"), [Text.Encoding]::Unicode)
    return $p
}

function ConvertFrom-RcsScheduleText([string]$Text) {
    $inv = [Globalization.CultureInfo]::InvariantCulture
    $d = [datetime]::MinValue
    if ([datetime]::TryParseExact($Text, 'yyyy-MM-ddTHH:mm', $inv, [Globalization.DateTimeStyles]::None, [ref]$d)) { return $d }
    return [datetime]::Parse($Text, $inv)
}

# One Task Scheduler query per refresh instead of one per job.
function Update-RcsTaskCache {
    $script:RcsTaskCache = @(Get-RcsTaskList)
}
function Get-RcsJobTask($Job) {
    $list = $script:RcsTaskCache
    if ($null -eq $list) { $list = @(Get-RcsTaskList) }
    $list | Where-Object { $_.TaskName -like "RoboCopy Studio Pro - $($Job.Id) - *" } | Select-Object -First 1
}

# True when Users / Authenticated Users / Everyone can write to the path (a SYSTEM task would then run code anyone can change).
function Test-RcsWritableByNonAdmins([string]$Path) {
    if ([string]::IsNullOrWhiteSpace($Path) -or -not (Test-Path -LiteralPath $Path)) { return $false }
    $risky = @('S-1-5-32-545', 'S-1-5-11', 'S-1-1-0', 'S-1-5-4')   # Users, Authenticated Users, Everyone, Interactive
    $write = [System.Security.AccessControl.FileSystemRights]'Write, Modify, FullControl, CreateFiles, AppendData'
    try {
        $acl = Get-Acl -LiteralPath $Path
        foreach ($r in $acl.Access) {
            if ($r.AccessControlType -ne 'Allow') { continue }
            $sid = $null
            try { $sid = $r.IdentityReference.Translate([System.Security.Principal.SecurityIdentifier]).Value } catch { continue }
            if ($risky -contains $sid -and ($r.FileSystemRights -band $write)) { return $true }
        }
    } catch {}
    return $false
}
function Get-RcsNextRunText($Job) {
    if ($Job.ScheduleType -eq 'Manual') { return '' }
    try {
        $t = Get-RcsJobTask $Job
        if (-not $t) { return 'Not scheduled' }
        if ($t.State -eq 'Disabled') { return 'Paused' }
        $i = $t
        if ($t.State -eq 'Running') { return 'Running now' }
        if ($i.NextRunTime) { return $i.NextRunTime.ToString('ddd M/d h:mm tt') }
        if ($Job.ScheduleType -eq 'Once') {
            $ran = $i.LastRunTime -and $i.LastRunTime -le (Get-Date)
            return $(if ($ran) { 'Done (one time)' } else { 'Waiting to start' })
        }
        return '—'
    } catch { return '' }
}
function Set-RcsAllTasksEnabled([bool]$Enabled) {
    $tasks = @(Get-RcsTaskList)
    foreach ($t in $tasks) { $t.Com.Enabled = $Enabled }
    return @($tasks).Count
}
#endregion

#region ===== Backup / restore of jobs and settings =====
function Backup-RcsData([string]$Folder = '') {
    if (-not $Folder) { $Folder = [string]$script:Settings.BackupFolder }
    if (-not (Test-Path -LiteralPath $Folder)) { New-Item -ItemType Directory -Path $Folder -Force | Out-Null }
    $zip = Join-Path $Folder ('RoboCopyStudioPro-backup-' + (Get-Date).ToString('yyyyMMdd-HHmmss') + '.zip')
    $files = @($script:JobsFile, $script:SettingsFile, $script:HistoryFile) | Where-Object { Test-Path -LiteralPath $_ }
    Compress-Archive -LiteralPath $files -DestinationPath $zip -Force
    $script:Settings.LastAutoBackup = (Get-Date).ToString('s')
    Save-RcsSettings
    return $zip
}
function Restore-RcsData([string]$Zip) {
    $tmp = Join-Path $env:TEMP ('rcs-restore-' + [guid]::NewGuid().ToString('N'))
    Expand-Archive -LiteralPath $Zip -DestinationPath $tmp -Force
    Invoke-RcsWithDataLock {
        foreach ($n in 'jobs.json', 'settings.json', 'history.json') {
            $f = Join-Path $tmp $n
            if (Test-Path -LiteralPath $f) { Copy-Item -LiteralPath $f -Destination (Join-Path $script:DataDir $n) -Force }
        }
    }
    Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue
}
function Invoke-RcsAutoBackup {
    $days = [int]$script:Settings.AutoBackupDays
    if ($days -le 0) { return }
    $last = [datetime]::MinValue
    if ($script:Settings.LastAutoBackup) { try { $last = [datetime]$script:Settings.LastAutoBackup } catch {} }
    if (((Get-Date) - $last).TotalDays -ge $days) { try { [void](Backup-RcsData) } catch {} }
}
#endregion

#region ===== Job files (.rcsjob): move jobs between computers =====
$script:RcsJobFileFormat = 'RoboCopyStudioPro.Jobs'
$script:RcsJobFileVersion = 1
# Fields that describe this computer's runs, not the job itself.
$script:RcsJobRuntimeFields = @('LastRun', 'LastResult', 'LastExit', 'LastLog', 'DeleteApproval')

function Export-RcsJobFile($Jobs, [string]$Path) {
    $list = foreach ($j in @($Jobs)) {
        $c = Copy-RcsJob $j
        foreach ($f in $script:RcsJobRuntimeFields) { $c.PSObject.Properties.Remove($f) }
        $c
    }
    $doc = [pscustomobject][ordered]@{
        Format = $script:RcsJobFileFormat; FormatVersion = $script:RcsJobFileVersion
        AppVersion = $script:AppVersion; Exported = (Get-Date).ToString('s'); ExportedFrom = $env:COMPUTERNAME
        Note = 'Passwords are never included. Saved credentials and mail servers are referenced by name only.'
        Jobs = @($list)
    }
    [IO.File]::WriteAllText($Path, (ConvertTo-Json -InputObject $doc -Depth 12), (New-Object Text.UTF8Encoding($false)))
}

# Reads a .rcsjob file and returns the jobs it holds, cleaned up and ready to add (new IDs, disabled).
# Throws a readable message if the file isn't a job file.
function Read-RcsJobFile([string]$Path, $ExistingJobs) {
    $raw = [IO.File]::ReadAllText($Path)
    try { $doc = $raw | ConvertFrom-Json } catch { throw "This file isn't a RoboCopy Studio Pro job file (it isn't valid JSON)." }
    if (-not $doc -or $doc.Format -ne $script:RcsJobFileFormat) { throw "This file isn't a RoboCopy Studio Pro job file." }
    if ([int]$doc.FormatVersion -gt $script:RcsJobFileVersion) { throw "This file was made by a newer version (v$($doc.AppVersion)). Update RoboCopy Studio Pro to import it." }
    $template = New-RcsJob
    $names = @($ExistingJobs | ForEach-Object { $_.Name })
    $all = New-Object System.Collections.ArrayList; foreach ($e in @($ExistingJobs)) { [void]$all.Add($e) }
    $out = New-Object System.Collections.ArrayList
    foreach ($src in @($doc.Jobs | Where-Object { $_ })) {
        $j = New-RcsJob
        foreach ($p in $template.PSObject.Properties) {
            if ($p.Name -in $script:RcsJobRuntimeFields -or $p.Name -eq 'Id') { continue }
            if (-not ($src.PSObject.Properties.Name -contains $p.Name) -or $null -eq $src.($p.Name)) { continue }
            $v = $src.($p.Name); $cur = $p.Value
            try {
                if ($cur -is [bool]) { $j.($p.Name) = [bool]$v }
                elseif ($cur -is [int] -or $cur -is [double] -or $cur -is [long]) {
                    # keep fractions (e.g. 0.5 MB size limits); whole numbers stay whole
                    $d = [double]$v; $j.($p.Name) = $(if ($d -eq [Math]::Floor($d)) { [int]$d } else { $d })
                }
                elseif ($cur -is [array]) { $j.($p.Name) = @($v | Where-Object { $null -ne $_ }) }
                else { $j.($p.Name) = [string]$v }
            } catch {}
        }
        $j.Filters = @($j.Filters | Where-Object { $_ -and $_.Pattern } | ForEach-Object { [pscustomobject]@{ Type = $(if ($_.Type -eq 'Folder') { 'Folder' } else { 'File' }); Rule = $(if ($_.Rule -eq 'Include') { 'Include' } else { 'Exclude' }); Pattern = [string]$_.Pattern } })
        if ($j.Mode -notin @('Changes','Mirror','Move','Structure','All')) { $j.Mode = 'Changes' }
        if ($j.ScheduleType -notin @('Manual','Once','Daily','Weekly','Hourly')) { $j.ScheduleType = 'Manual' }
        $base = $j.Name; $n = 2
        while ($names -contains $j.Name) { $j.Name = "$base ($n)"; $n++ }
        $names += $j.Name
        $j.Id = Get-RcsNextJobId $all
        $j.Enabled = $false        # nothing runs until it has been reviewed on this computer
        [void]$all.Add($j); [void]$out.Add($j)
    }
    return @{ Jobs = $out.ToArray(); From = [string]$doc.ExportedFrom; AppVersion = [string]$doc.AppVersion; Exported = [string]$doc.Exported }
}

# What needs attention after an import on this computer.
function Get-RcsImportNotes($Jobs) {
    $credNames = @($script:Settings.Credentials | ForEach-Object { $_.Name })
    $mailNames = @($script:Settings.SmtpServers | ForEach-Object { $_.Name })
    $creds = @($Jobs | ForEach-Object { $_.SourceCred; $_.DestCred } | Where-Object { $_ -and ($credNames -notcontains $_) } | Sort-Object -Unique)
    $mail = @($Jobs | Where-Object { $_.EmailEnabled -and $_.EmailServer -and ($mailNames -notcontains $_.EmailServer) } | ForEach-Object { $_.EmailServer } | Sort-Object -Unique)
    return @{
        MissingCreds = $creds; MissingMail = $mail
        Scheduled = @($Jobs | Where-Object { $_.ScheduleType -ne 'Manual' } | ForEach-Object { $_.Name })
        Scripts = @($Jobs | Where-Object { $_.PreScript -or $_.PostScript } | ForEach-Object { $_.Name })
    }
}
#endregion

#region ===== CSV import / export, PowerShell script export =====
function Export-RcsJobsCsv($Jobs, [string]$Path) {
    $Jobs | Select-Object Id, Name, Description, Enabled, Source, Destination, Mode, Compare, Ntfs, Threads, Retries, WaitSec, ScheduleType, ScheduleStart, EmailEnabled, EmailTo |
        Export-Csv -LiteralPath $Path -NoTypeInformation -Encoding UTF8
}
function Import-RcsJobsCsv([string]$Path, $Jobs) {
    $added = 0
    foreach ($r in (Import-Csv -LiteralPath $Path)) {
        if (-not $r.Source -or -not $r.Destination) { continue }
        $j = New-RcsJob
        foreach ($p in $r.PSObject.Properties) {
            if ($p.Name -eq 'Id' -or -not ($j.PSObject.Properties.Name -contains $p.Name) -or $p.Value -eq '') { continue }
            $cur = $j.($p.Name)
            if ($cur -is [bool]) { $j.($p.Name) = ($p.Value -match '^(true|1|yes)$') }
            elseif ($cur -is [int]) { $j.($p.Name) = [int]$p.Value }
            else { $j.($p.Name) = [string]$p.Value }
        }
        if ($j.Mode -notin @('Changes','Mirror','Move','Structure','All')) { $j.Mode = 'Changes' }
        $j.Id = Get-RcsNextJobId $Jobs
        $j.Enabled = $false   # imported jobs start disabled so nothing runs unreviewed
        [void]$Jobs.Add($j); $added++
    }
    return $added
}
function Export-RcsJobScript($Job, [string]$Path) {
    $cmd = Get-RcsCommand $Job -LogPath (Get-RcsLogPath $Job)
    $lines = @(
        "# $($Job.Name) — generated by $script:AppName $(Get-RcsVersionText) on $((Get-Date).ToString('s'))",
        "# Review before running. Exit codes 0-7 = no failures, 8+ = at least one failure.",
        '$robocopyArgs = @('
    )
    $lines += "    '" + ($cmd.Source -replace "'", "''") + "'"
    $lines += "    '" + ($cmd.Destination -replace "'", "''") + "'"
    foreach ($x in $cmd.Args) { $lines += "    '" + ($x -replace "'", "''") + "'" }
    $lines += ')'
    $lines += '& robocopy.exe @robocopyArgs'
    $lines += 'exit $LASTEXITCODE'
    [IO.File]::WriteAllText($Path, ($lines -join "`r`n"), (New-Object Text.UTF8Encoding($true)))
}
#endregion

#region ===== Headless (scheduled) run =====
function Invoke-RcsHeadless([int]$JobId) {
    $jobs = Import-RcsJobs
    $job = $jobs | Where-Object { [int]$_.Id -eq $JobId } | Select-Object -First 1
    if (-not $job) { Write-Error "Job $JobId not found in $script:JobsFile"; return 99 }
    if (-not $job.Enabled) { [Console]::WriteLine("Job $JobId is disabled; nothing to do."); return 0 }
    if ($job.Mode -eq 'Mirror') {
        # Unattended mirror safety net: dry run first, refuse if the source looks empty or the delete is huge.
        $sim = New-RcsRun $job $true; $sim.NoQueue = $true
        $sim = Invoke-RcsRunCore $sim $job
        $ff = $sim['FooterFiles']
        $reason = ''
        if ($sim.State -ne 'Completed') { $reason = "the dry run failed ($($sim.Meaning))" }
        elseif ($ff -and $ff.Total -eq 0 -and $sim.Extras -gt 0) { $reason = "the source has no files but the destination does (empty or wrong source?)" }
        elseif ($ff -and $sim.Extras -gt 1000 -and $sim.Extras -gt (($ff.Total + $sim.Extras) / 2)) { $reason = "it would delete $($sim.Extras) items, more than half of the destination" }
        if ($reason) {
            $blocked = New-RcsRun $job $false
            $blocked.State = 'Failed'; $blocked.Result = 'Failed'; $blocked.ExitCode = 16; $blocked.Started = Get-Date; $blocked.Ended = Get-Date
            $blocked.Meaning = "Safety stop: scheduled mirror not run because $reason. Review and run it from the app."
            try { $blocked.MailStatus = Send-RcsJobMail $job $blocked } catch { $blocked.MailStatus = "Failed: $($_.Exception.Message)" }
            Save-RcsRunResult $blocked $job
            return 16
        }
    }
    $run = New-RcsRun $job $false
    if ($job.Mode -eq 'Mirror' -and $sim -and $sim['FooterFiles'] -and $sim['FooterBytes']) { $run.TotalFiles = [long]$sim['FooterFiles'].Copied; $run.TotalBytes = [long]$sim['FooterBytes'].Copied }
    $run = Invoke-RcsWatchedRun $run $job      # runs in the background and publishes live progress for an open window
    if ($null -eq $run.ExitCode) { return 99 }
    return [int]$run.ExitCode
}
#endregion

#region ===== XAML: shared styles (theme brushes are DynamicResource so light/dark can swap) =====
# Inner content only; New-RcsWindow injects it into <Window.Resources> before parsing so StaticResource works.
$script:RcsStylesXaml = @'
  <FontFamily x:Key="UiFont">Segoe UI Variable Text, Segoe UI</FontFamily>
  <FontFamily x:Key="MonoFont">Cascadia Mono, Consolas</FontFamily>

  <Style TargetType="{x:Type Window}">
    <Setter Property="FontFamily" Value="{StaticResource UiFont}"/>
    <Setter Property="FontSize" Value="13"/>
    <Setter Property="Background" Value="{DynamicResource BgBrush}"/>
    <Setter Property="Foreground" Value="{DynamicResource TextBrush}"/>
  </Style>
  <Style TargetType="{x:Type TextBlock}">
    <Setter Property="Foreground" Value="{DynamicResource TextBrush}"/>
  </Style>
  <Style x:Key="Muted" TargetType="{x:Type TextBlock}">
    <Setter Property="Foreground" Value="{DynamicResource MutedBrush}"/>
    <Setter Property="FontSize" Value="12"/>
  </Style>
  <Style x:Key="H2" TargetType="{x:Type TextBlock}">
    <Setter Property="FontSize" Value="15"/>
    <Setter Property="FontWeight" Value="SemiBold"/>
    <Setter Property="Foreground" Value="{DynamicResource TextBrush}"/>
    <Setter Property="Margin" Value="0,0,0,8"/>
  </Style>
  <Style x:Key="Card" TargetType="{x:Type Border}">
    <Setter Property="Background" Value="{DynamicResource SurfaceBrush}"/>
    <Setter Property="BorderBrush" Value="{DynamicResource LineBrush}"/>
    <Setter Property="BorderThickness" Value="1"/>
    <Setter Property="CornerRadius" Value="10"/>
    <Setter Property="Padding" Value="14"/>
  </Style>

  <Style TargetType="{x:Type Button}">
    <Setter Property="Foreground" Value="{DynamicResource TextBrush}"/>
    <Setter Property="Background" Value="{DynamicResource SurfaceBrush}"/>
    <Setter Property="BorderBrush" Value="{DynamicResource InputLineBrush}"/>
    <Setter Property="BorderThickness" Value="1"/>
    <Setter Property="Padding" Value="12,0"/>
    <Setter Property="Height" Value="32"/>
    <Setter Property="Cursor" Value="Hand"/>
    <Setter Property="FocusVisualStyle" Value="{x:Null}"/>
    <Setter Property="Template">
      <Setter.Value>
        <ControlTemplate TargetType="{x:Type Button}">
          <Border x:Name="b" Background="{TemplateBinding Background}" BorderBrush="{TemplateBinding BorderBrush}" BorderThickness="{TemplateBinding BorderThickness}" CornerRadius="6" Padding="{TemplateBinding Padding}" SnapsToDevicePixels="True">
            <ContentPresenter HorizontalAlignment="Center" VerticalAlignment="Center"/>
          </Border>
          <ControlTemplate.Triggers>
            <Trigger Property="IsMouseOver" Value="True"><Setter TargetName="b" Property="Background" Value="{DynamicResource HoverBrush}"/></Trigger>
            <Trigger Property="IsPressed" Value="True"><Setter TargetName="b" Property="Background" Value="{DynamicResource PressedBrush}"/></Trigger>
            <Trigger Property="IsKeyboardFocused" Value="True"><Setter TargetName="b" Property="BorderBrush" Value="{DynamicResource AccentBrush}"/></Trigger>
            <Trigger Property="IsEnabled" Value="False"><Setter TargetName="b" Property="Opacity" Value="0.45"/></Trigger>
          </ControlTemplate.Triggers>
        </ControlTemplate>
      </Setter.Value>
    </Setter>
  </Style>
  <Style x:Key="Primary" TargetType="{x:Type Button}" BasedOn="{StaticResource {x:Type Button}}">
    <Setter Property="Background" Value="{DynamicResource AccentBrush}"/>
    <Setter Property="BorderBrush" Value="{DynamicResource AccentBrush}"/>
    <Setter Property="Foreground" Value="White"/>
    <Setter Property="FontWeight" Value="SemiBold"/>
    <Setter Property="Template">
      <Setter.Value>
        <ControlTemplate TargetType="{x:Type Button}">
          <Border x:Name="b" Background="{TemplateBinding Background}" CornerRadius="6" Padding="{TemplateBinding Padding}">
            <ContentPresenter HorizontalAlignment="Center" VerticalAlignment="Center"/>
          </Border>
          <ControlTemplate.Triggers>
            <Trigger Property="IsMouseOver" Value="True"><Setter TargetName="b" Property="Background" Value="{DynamicResource AccentHoverBrush}"/></Trigger>
            <Trigger Property="IsPressed" Value="True"><Setter TargetName="b" Property="Opacity" Value="0.85"/></Trigger>
            <Trigger Property="IsEnabled" Value="False"><Setter TargetName="b" Property="Opacity" Value="0.45"/></Trigger>
          </ControlTemplate.Triggers>
        </ControlTemplate>
      </Setter.Value>
    </Setter>
  </Style>
  <Style x:Key="Outline" TargetType="{x:Type Button}" BasedOn="{StaticResource {x:Type Button}}">
    <Setter Property="BorderBrush" Value="{DynamicResource AccentBrush}"/>
    <Setter Property="Foreground" Value="{DynamicResource AccentBrush}"/>
    <Setter Property="FontWeight" Value="SemiBold"/>
  </Style>
  <Style x:Key="Danger" TargetType="{x:Type Button}" BasedOn="{StaticResource {x:Type Button}}">
    <Setter Property="BorderBrush" Value="{DynamicResource DangerBrush}"/>
    <Setter Property="Foreground" Value="{DynamicResource DangerBrush}"/>
  </Style>
  <!-- toolbar button: a soft filled pill, so the commands read as buttons -->
  <Style x:Key="Tool" TargetType="{x:Type Button}" BasedOn="{StaticResource {x:Type Button}}">
    <Setter Property="Background" Value="{DynamicResource SegBgBrush}"/>
    <Setter Property="BorderBrush" Value="{DynamicResource LineBrush}"/>
    <Setter Property="Padding" Value="9,0"/>
    <Setter Property="Margin" Value="0,0,5,0"/>
    <Setter Property="Template">
      <Setter.Value>
        <ControlTemplate TargetType="{x:Type Button}">
          <Border x:Name="b" Background="{TemplateBinding Background}" BorderBrush="{TemplateBinding BorderBrush}" BorderThickness="1" CornerRadius="6" Padding="{TemplateBinding Padding}" SnapsToDevicePixels="True">
            <ContentPresenter HorizontalAlignment="Center" VerticalAlignment="Center"/>
          </Border>
          <ControlTemplate.Triggers>
            <Trigger Property="IsMouseOver" Value="True"><Setter TargetName="b" Property="Background" Value="{DynamicResource PressedBrush}"/><Setter TargetName="b" Property="BorderBrush" Value="{DynamicResource InputLineBrush}"/></Trigger>
            <Trigger Property="IsPressed" Value="True"><Setter TargetName="b" Property="Background" Value="{DynamicResource SelectBrush}"/></Trigger>
            <Trigger Property="IsKeyboardFocused" Value="True"><Setter TargetName="b" Property="BorderBrush" Value="{DynamicResource AccentBrush}"/></Trigger>
            <Trigger Property="IsEnabled" Value="False"><Setter TargetName="b" Property="Opacity" Value="0.45"/></Trigger>
          </ControlTemplate.Triggers>
        </ControlTemplate>
      </Setter.Value>
    </Setter>
  </Style>
  <Style x:Key="Ghost" TargetType="{x:Type Button}" BasedOn="{StaticResource {x:Type Button}}">
    <Setter Property="Background" Value="Transparent"/>
    <Setter Property="BorderBrush" Value="Transparent"/>
    <Setter Property="Padding" Value="8,0"/>
  </Style>

  <Style TargetType="{x:Type TextBox}">
    <Setter Property="Foreground" Value="{DynamicResource TextBrush}"/>
    <Setter Property="Background" Value="{DynamicResource InputBrush}"/>
    <Setter Property="BorderBrush" Value="{DynamicResource InputLineBrush}"/>
    <Setter Property="CaretBrush" Value="{DynamicResource TextBrush}"/>
    <Setter Property="BorderThickness" Value="1"/>
    <Setter Property="Padding" Value="6,0"/>
    <Setter Property="MinHeight" Value="30"/>
    <Setter Property="VerticalContentAlignment" Value="Center"/>
    <Setter Property="Template">
      <Setter.Value>
        <ControlTemplate TargetType="{x:Type TextBox}">
          <Border x:Name="b" Background="{TemplateBinding Background}" BorderBrush="{TemplateBinding BorderBrush}" BorderThickness="{TemplateBinding BorderThickness}" CornerRadius="6" SnapsToDevicePixels="True">
            <ScrollViewer x:Name="PART_ContentHost" Margin="{TemplateBinding Padding}" VerticalAlignment="{TemplateBinding VerticalContentAlignment}"/>
          </Border>
          <ControlTemplate.Triggers>
            <Trigger Property="IsKeyboardFocused" Value="True"><Setter TargetName="b" Property="BorderBrush" Value="{DynamicResource AccentBrush}"/></Trigger>
            <Trigger Property="IsEnabled" Value="False"><Setter TargetName="b" Property="Opacity" Value="0.5"/></Trigger>
          </ControlTemplate.Triggers>
        </ControlTemplate>
      </Setter.Value>
    </Setter>
  </Style>
  <Style x:Key="Mono" TargetType="{x:Type TextBox}" BasedOn="{StaticResource {x:Type TextBox}}">
    <Setter Property="FontFamily" Value="{StaticResource MonoFont}"/>
  </Style>
  <Style TargetType="{x:Type PasswordBox}">
    <Setter Property="MinHeight" Value="30"/>
    <Setter Property="VerticalContentAlignment" Value="Center"/>
    <Setter Property="Padding" Value="6,0"/>
    <Setter Property="Background" Value="{DynamicResource InputBrush}"/>
    <Setter Property="Foreground" Value="{DynamicResource TextBrush}"/>
    <Setter Property="BorderBrush" Value="{DynamicResource InputLineBrush}"/>
  </Style>
  <Style TargetType="{x:Type ComboBox}">
    <Setter Property="MinHeight" Value="30"/>
    <Setter Property="VerticalContentAlignment" Value="Center"/>
    <Setter Property="Padding" Value="8,4"/>
  </Style>
  <Style TargetType="{x:Type CheckBox}">
    <Setter Property="Foreground" Value="{DynamicResource TextBrush}"/>
    <Setter Property="VerticalContentAlignment" Value="Center"/>
    <Setter Property="Margin" Value="0,3,12,3"/>
    <Setter Property="Cursor" Value="Hand"/>
  </Style>
  <Style TargetType="{x:Type RadioButton}">
    <Setter Property="Foreground" Value="{DynamicResource TextBrush}"/>
    <Setter Property="VerticalContentAlignment" Value="Center"/>
    <Setter Property="Margin" Value="0,3,16,3"/>
  </Style>
  <Style TargetType="{x:Type Label}">
    <Setter Property="Foreground" Value="{DynamicResource MutedBrush}"/>
    <Setter Property="Padding" Value="0,0,0,3"/>
    <Setter Property="FontWeight" Value="SemiBold"/>
    <Setter Property="FontSize" Value="12"/>
  </Style>

  <!-- segmented control item -->
  <Style x:Key="Seg" TargetType="{x:Type RadioButton}">
    <Setter Property="Foreground" Value="{DynamicResource TextBrush}"/>
    <Setter Property="Cursor" Value="Hand"/>
    <Setter Property="Margin" Value="0"/>
    <Setter Property="Template">
      <Setter.Value>
        <ControlTemplate TargetType="{x:Type RadioButton}">
          <Border x:Name="b" Background="Transparent" CornerRadius="5" Padding="12,5" Margin="1">
            <ContentPresenter HorizontalAlignment="Center" VerticalAlignment="Center"/>
          </Border>
          <ControlTemplate.Triggers>
            <Trigger Property="IsMouseOver" Value="True"><Setter TargetName="b" Property="Background" Value="{DynamicResource HoverBrush}"/></Trigger>
            <Trigger Property="IsChecked" Value="True">
              <Setter TargetName="b" Property="Background" Value="{DynamicResource SurfaceBrush}"/>
              <Setter Property="Foreground" Value="{DynamicResource AccentBrush}"/>
              <Setter Property="FontWeight" Value="SemiBold"/>
            </Trigger>
            <Trigger Property="IsKeyboardFocused" Value="True"><Setter TargetName="b" Property="BorderBrush" Value="{DynamicResource AccentBrush}"/><Setter TargetName="b" Property="BorderThickness" Value="1"/></Trigger>
          </ControlTemplate.Triggers>
        </ControlTemplate>
      </Setter.Value>
    </Setter>
  </Style>
  <Style x:Key="SegHost" TargetType="{x:Type Border}">
    <Setter Property="Background" Value="{DynamicResource SegBgBrush}"/>
    <Setter Property="CornerRadius" Value="7"/>
    <Setter Property="Padding" Value="2"/>
  </Style>

  <!-- top navigation tab -->
  <Style x:Key="NavTab" TargetType="{x:Type RadioButton}">
    <Setter Property="Foreground" Value="{DynamicResource MutedBrush}"/>
    <Setter Property="FontSize" Value="14"/>
    <Setter Property="Cursor" Value="Hand"/>
    <Setter Property="Template">
      <Setter.Value>
        <ControlTemplate TargetType="{x:Type RadioButton}">
          <Border x:Name="b" BorderThickness="0,0,0,3" BorderBrush="Transparent" Padding="14,0" Background="Transparent">
            <ContentPresenter VerticalAlignment="Center"/>
          </Border>
          <ControlTemplate.Triggers>
            <Trigger Property="IsMouseOver" Value="True"><Setter Property="Foreground" Value="{DynamicResource AccentBrush}"/></Trigger>
            <Trigger Property="IsChecked" Value="True">
              <Setter TargetName="b" Property="BorderBrush" Value="{DynamicResource AccentBrush}"/>
              <Setter Property="Foreground" Value="{DynamicResource AccentBrush}"/>
              <Setter Property="FontWeight" Value="SemiBold"/>
            </Trigger>
          </ControlTemplate.Triggers>
        </ControlTemplate>
      </Setter.Value>
    </Setter>
  </Style>

  <Style TargetType="{x:Type TabControl}">
    <Setter Property="Background" Value="Transparent"/>
    <Setter Property="BorderThickness" Value="0"/>
    <Setter Property="Padding" Value="0,10,0,0"/>
  </Style>
  <Style TargetType="{x:Type TabItem}">
    <Setter Property="Foreground" Value="{DynamicResource MutedBrush}"/>
    <Setter Property="Template">
      <Setter.Value>
        <ControlTemplate TargetType="{x:Type TabItem}">
          <Border x:Name="b" BorderThickness="0,0,0,2" BorderBrush="Transparent" Padding="12,7" Background="Transparent" Cursor="Hand">
            <ContentPresenter ContentSource="Header"/>
          </Border>
          <ControlTemplate.Triggers>
            <Trigger Property="IsSelected" Value="True">
              <Setter TargetName="b" Property="BorderBrush" Value="{DynamicResource AccentBrush}"/>
              <Setter Property="Foreground" Value="{DynamicResource AccentBrush}"/>
              <Setter Property="FontWeight" Value="SemiBold"/>
            </Trigger>
            <Trigger Property="IsMouseOver" Value="True"><Setter Property="Foreground" Value="{DynamicResource AccentBrush}"/></Trigger>
          </ControlTemplate.Triggers>
        </ControlTemplate>
      </Setter.Value>
    </Setter>
  </Style>

  <Style TargetType="{x:Type DataGrid}">
    <Setter Property="Background" Value="{DynamicResource SurfaceBrush}"/>
    <Setter Property="Foreground" Value="{DynamicResource TextBrush}"/>
    <Setter Property="BorderBrush" Value="{DynamicResource LineBrush}"/>
    <Setter Property="BorderThickness" Value="1"/>
    <Setter Property="RowBackground" Value="{DynamicResource SurfaceBrush}"/>
    <Setter Property="AlternatingRowBackground" Value="{DynamicResource SurfaceBrush}"/>
    <Setter Property="GridLinesVisibility" Value="Horizontal"/>
    <Setter Property="HorizontalGridLinesBrush" Value="{DynamicResource LineBrush}"/>
    <Setter Property="HeadersVisibility" Value="Column"/>
    <Setter Property="AutoGenerateColumns" Value="False"/>
    <Setter Property="CanUserAddRows" Value="False"/>
    <Setter Property="CanUserDeleteRows" Value="False"/>
    <Setter Property="IsReadOnly" Value="True"/>
    <Setter Property="SelectionMode" Value="Extended"/>
    <Setter Property="RowHeight" Value="44"/>
    <Setter Property="EnableRowVirtualization" Value="True"/>
  </Style>
  <Style TargetType="{x:Type DataGridColumnHeader}">
    <Setter Property="Background" Value="{DynamicResource SurfaceBrush}"/>
    <Setter Property="Foreground" Value="{DynamicResource MutedBrush}"/>
    <Setter Property="FontWeight" Value="SemiBold"/>
    <Setter Property="FontSize" Value="12"/>
    <Setter Property="Padding" Value="10,8"/>
    <Setter Property="BorderBrush" Value="{DynamicResource LineBrush}"/>
    <Setter Property="BorderThickness" Value="0,0,0,1"/>
  </Style>
  <Style TargetType="{x:Type DataGridCell}">
    <Setter Property="BorderThickness" Value="0"/>
    <Setter Property="Padding" Value="10,0"/>
    <Setter Property="FocusVisualStyle" Value="{x:Null}"/>
    <Setter Property="Template">
      <Setter.Value>
        <ControlTemplate TargetType="{x:Type DataGridCell}">
          <Border Background="{TemplateBinding Background}" Padding="{TemplateBinding Padding}">
            <ContentPresenter VerticalAlignment="Center"/>
          </Border>
        </ControlTemplate>
      </Setter.Value>
    </Setter>
    <Style.Triggers>
      <Trigger Property="IsSelected" Value="True">
        <Setter Property="Background" Value="{DynamicResource SelectBrush}"/>
        <Setter Property="Foreground" Value="{DynamicResource TextBrush}"/>
      </Trigger>
    </Style.Triggers>
  </Style>
  <Style TargetType="{x:Type DataGridRow}">
    <Style.Triggers>
      <Trigger Property="IsMouseOver" Value="True"><Setter Property="Background" Value="{DynamicResource HoverBrush}"/></Trigger>
    </Style.Triggers>
  </Style>
  <Style TargetType="{x:Type ToolTip}">
    <Setter Property="MaxWidth" Value="360"/>
    <Setter Property="ContentTemplate">
      <Setter.Value>
        <DataTemplate><TextBlock Text="{Binding}" TextWrapping="Wrap" Foreground="Black"/></DataTemplate>
      </Setter.Value>
    </Setter>
  </Style>
  <Style TargetType="{x:Type ProgressBar}">
    <Setter Property="Height" Value="6"/>
    <Setter Property="Foreground" Value="{DynamicResource AccentBrush}"/>
    <Setter Property="Background" Value="{DynamicResource SegBgBrush}"/>
    <Setter Property="BorderThickness" Value="0"/>
  </Style>
'@

$script:RcsThemes = @{
    Light = @{
        BgBrush = '#F3F4F6'; SurfaceBrush = '#FFFFFF'; LineBrush = '#E3E6EA'; InputLineBrush = '#C9CED6'; InputBrush = '#FFFFFF'
        TextBrush = '#1B1F24'; MutedBrush = '#4A5562'; AccentBrush = '#0F6CBD'; AccentHoverBrush = '#0C5598'; AccentSoftBrush = '#E8F1FB'
        HoverBrush = '#EEF2F7'; PressedBrush = '#E2E8F0'; SelectBrush = '#DCEAF8'; SegBgBrush = '#EDEFF2'
        DangerBrush = '#A4262C'; DangerSoftBrush = '#FDECEE'; WarnBrush = '#8A4B00'; WarnSoftBrush = '#FFF4E0'
        OkBrush = '#1A7F37'; OkSoftBrush = '#E7F4EA'; ConsoleBrush = '#111827'; ConsoleTextBrush = '#E6EAF2'
    }
    Dark = @{
        BgBrush = '#0F1420'; SurfaceBrush = '#171E2C'; LineBrush = '#263045'; InputLineBrush = '#36425C'; InputBrush = '#111827'
        TextBrush = '#E6EAF2'; MutedBrush = '#A3AEC2'; AccentBrush = '#4C9AFF'; AccentHoverBrush = '#6AACFF'; AccentSoftBrush = '#16304F'
        HoverBrush = '#1F2840'; PressedBrush = '#26314D'; SelectBrush = '#1D3557'; SegBgBrush = '#222B3D'
        DangerBrush = '#FF8A94'; DangerSoftBrush = '#3A1A20'; WarnBrush = '#FFC46B'; WarnSoftBrush = '#3A2E17'
        OkBrush = '#6FD592'; OkSoftBrush = '#163223'; ConsoleBrush = '#070B14'; ConsoleTextBrush = '#D8DEEA'
    }
}

function Set-RcsTheme($Element, [string]$Name) {
    $t = $script:RcsThemes[$Name]; if (-not $t) { $t = $script:RcsThemes.Light }
    $conv = New-Object System.Windows.Media.BrushConverter
    foreach ($k in $t.Keys) {
        $b = $conv.ConvertFromString($t[$k]); $b.Freeze()
        $Element.Resources[$k] = $b
    }
}

function New-RcsWindow([string]$Xaml) {
    $open = $Xaml.IndexOf('<Window')
    $end = $Xaml.IndexOf('>', $open)
    $full = $Xaml.Substring(0, $end + 1) + "`n<Window.Resources>`n" + $script:RcsStylesXaml + "`n</Window.Resources>`n" + $Xaml.Substring($end + 1)
    $win = [Windows.Markup.XamlReader]::Parse($full)
    Set-RcsTheme $win $script:Settings.Theme
    if ($script:RcsIcon) { $win.Icon = $script:RcsIcon }
    return $win
}

#endregion

#region ===== XAML: main window =====
$script:RcsMainXaml = @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Title="RoboCopy Studio Pro" Width="1240" Height="760" MinWidth="980" MinHeight="600"
        WindowStartupLocation="CenterScreen" FontFamily="Segoe UI Variable Text, Segoe UI" FontSize="13"
        Background="{DynamicResource BgBrush}" Foreground="{DynamicResource TextBrush}" UseLayoutRounding="True" TextOptions.TextFormattingMode="Display">
  <Grid>
  <DockPanel>
    <!-- header -->
    <Border DockPanel.Dock="Top" Background="{DynamicResource SurfaceBrush}" BorderBrush="{DynamicResource LineBrush}" BorderThickness="0,0,0,1" Height="48">
      <DockPanel Margin="16,0" LastChildFill="False">
        <Button x:Name="BtnLogo" Style="{StaticResource Ghost}" Padding="2,0" Height="40" VerticalAlignment="Center" ToolTip="About RoboCopy Studio Pro">
          <StackPanel Orientation="Horizontal">
            <Image x:Name="ImgLogo" Width="28" Height="28" RenderOptions.BitmapScalingMode="HighQuality"/>
            <TextBlock FontWeight="Bold" FontSize="14.5" VerticalAlignment="Center" Margin="9,0,0,0"><Run Text="RoboCopy Studio"/><Run Text=" Pro" Foreground="{DynamicResource AccentBrush}"/></TextBlock>
          </StackPanel>
        </Button>
        <Border Width="18"/>
        <RadioButton x:Name="NavJobs" Style="{StaticResource NavTab}" Content="Jobs" GroupName="nav" IsChecked="True"/>
        <RadioButton x:Name="NavHistory" Style="{StaticResource NavTab}" Content="History" GroupName="nav"/>
        <RadioButton x:Name="NavSettings" Style="{StaticResource NavTab}" Content="Settings" GroupName="nav"/>
        <Button x:Name="BtnAbout" DockPanel.Dock="Right" Style="{StaticResource Ghost}" ToolTip="About" VerticalAlignment="Center" Width="36" Height="34">
          <Viewbox Width="18" Height="18">
            <Canvas Width="24" Height="24">
              <Ellipse Canvas.Left="2.5" Canvas.Top="2.5" Width="19" Height="19" Stroke="{DynamicResource MutedBrush}" StrokeThickness="1.9"/>
              <Path Data="M 12,10.5 L 12,17 M 12,7 L 12,7.2" Stroke="{DynamicResource MutedBrush}" StrokeThickness="2.2" StrokeStartLineCap="Round" StrokeEndLineCap="Round"/>
            </Canvas>
          </Viewbox>
        </Button>
        <Button x:Name="BtnTheme" DockPanel.Dock="Right" Style="{StaticResource Ghost}" ToolTip="Switch to dark theme" VerticalAlignment="Center" Width="36" Height="34">
          <Viewbox Width="18" Height="18">
            <Grid Width="24" Height="24">
              <!-- moon: shown in light mode -->
              <Path x:Name="IcoMoon" Data="M 20.5,14.5 A 8.5,8.5 0 1 1 9.5,3.5 A 6.8,6.8 0 0 0 20.5,14.5 Z"
                    Stroke="{DynamicResource MutedBrush}" StrokeThickness="1.9" StrokeLineJoin="Round"/>
              <!-- sun: shown in dark mode -->
              <Canvas x:Name="IcoSun" Visibility="Collapsed">
                <Ellipse Canvas.Left="7.5" Canvas.Top="7.5" Width="9" Height="9" Stroke="{DynamicResource MutedBrush}" StrokeThickness="1.9"/>
                <Path Data="M 12,1.8 L 12,4.2 M 12,19.8 L 12,22.2 M 1.8,12 L 4.2,12 M 19.8,12 L 22.2,12 M 4.8,4.8 L 6.5,6.5 M 17.5,17.5 L 19.2,19.2 M 4.8,19.2 L 6.5,17.5 M 17.5,6.5 L 19.2,4.8"
                      Stroke="{DynamicResource MutedBrush}" StrokeThickness="1.9" StrokeStartLineCap="Round" StrokeEndLineCap="Round"/>
              </Canvas>
            </Grid>
          </Viewbox>
        </Button>
        <Button x:Name="BtnUpdate" DockPanel.Dock="Right" Visibility="Collapsed" VerticalAlignment="Center" Margin="0,0,12,0" Height="30" Padding="10,0,12,0" Cursor="Hand" ToolTip="See what's new and install it">
          <Button.Template>
            <ControlTemplate TargetType="{x:Type Button}">
              <Border x:Name="b" CornerRadius="15" BorderThickness="1" BorderBrush="{DynamicResource AccentBrush}" Background="{DynamicResource AccentSoftBrush}" Padding="{TemplateBinding Padding}">
                <ContentPresenter VerticalAlignment="Center"/>
              </Border>
              <ControlTemplate.Triggers>
                <Trigger Property="IsMouseOver" Value="True"><Setter TargetName="b" Property="Background" Value="{DynamicResource SelectBrush}"/></Trigger>
              </ControlTemplate.Triggers>
            </ControlTemplate>
          </Button.Template>
          <StackPanel Orientation="Horizontal">
            <Viewbox Width="15" Height="15" Margin="0,0,7,0"><Canvas Width="24" Height="24">
              <Path Data="M 12,4 L 12,15 M 7,10 L 12,15 L 17,10 M 5,20 L 19,20" Stroke="{DynamicResource AccentBrush}" StrokeThickness="2.4" StrokeStartLineCap="Round" StrokeEndLineCap="Round" StrokeLineJoin="Round"/>
            </Canvas></Viewbox>
            <TextBlock x:Name="TxtUpdateBtn" Text="Update available" FontWeight="SemiBold" Foreground="{DynamicResource AccentBrush}" VerticalAlignment="Center"/>
          </StackPanel>
        </Button>
        <TextBlock x:Name="TxtHeaderStatus" DockPanel.Dock="Right" Style="{StaticResource Muted}" VerticalAlignment="Center" Margin="0,0,12,0"/>
      </DockPanel>
    </Border>

    <Grid>
      <!-- ============ JOBS ============ -->
      <DockPanel x:Name="PageJobs">
        <Border DockPanel.Dock="Top" Background="{DynamicResource SurfaceBrush}" BorderBrush="{DynamicResource LineBrush}" BorderThickness="0,0,0,1" Padding="16,10">
          <DockPanel LastChildFill="False">
            <Button x:Name="BtnNewJob" Style="{StaticResource Primary}" Content="+  New job" Margin="0,0,10,0"/>
            <Button x:Name="BtnStart" Style="{StaticResource Tool}" Content="▶  Start" ToolTip="Start the selected jobs (Enter)"/>
            <Button x:Name="BtnStop" Style="{StaticResource Tool}" Content="■  Stop"/>
            <Button x:Name="BtnPause" Style="{StaticResource Tool}" Content="❚❚  Pause / resume"/>
            <Button x:Name="BtnSimulate" Style="{StaticResource Tool}" Content="Preview" ToolTip="Preview (dry run): shows what would be copied and deleted, changes nothing"/>
            <Button x:Name="BtnProgress" Style="{StaticResource Tool}" Content="Show progress"/>
            <Button x:Name="BtnEdit" Style="{StaticResource Tool}" Content="Edit"/>
            <Button x:Name="BtnToggle" Style="{StaticResource Tool}" Content="Enable / disable" ToolTip="Turn the selected jobs on or off. A disabled job doesn't run on its schedule or from Start."/>
            <Border Width="1" Height="20" Background="{DynamicResource LineBrush}" Margin="4,0,10,0"/>
            <Button x:Name="BtnImportJobs" Style="{StaticResource Tool}" Content="Import…" ToolTip="Add jobs from a .rcsjob file exported on this or another computer"/>
            <Button x:Name="BtnExportJobs" Style="{StaticResource Tool}" Content="Export…" ToolTip="Save the selected jobs (or all jobs) to a .rcsjob file to use on another computer"/>
            <Grid DockPanel.Dock="Right" Width="190">
              <TextBox x:Name="TxtSearch" ToolTip="Search jobs and paths"/>
              <TextBlock Text="Search jobs…" Margin="10,0,0,0" VerticalAlignment="Center" IsHitTestVisible="False" Foreground="{DynamicResource MutedBrush}">
                <TextBlock.Style>
                  <Style TargetType="{x:Type TextBlock}">
                    <Setter Property="Visibility" Value="Collapsed"/>
                    <Style.Triggers>
                      <DataTrigger Binding="{Binding Text, ElementName=TxtSearch}" Value=""><Setter Property="Visibility" Value="Visible"/></DataTrigger>
                    </Style.Triggers>
                  </Style>
                </TextBlock.Style>
              </TextBlock>
            </Grid>
            <Border DockPanel.Dock="Right" Background="{DynamicResource SegBgBrush}" CornerRadius="6" Padding="9,0" Margin="0,0,8,0" Height="30">
              <TextBlock x:Name="TxtSlots" VerticalAlignment="Center" FontSize="12.5"/>
            </Border>
          </DockPanel>
        </Border>
        <Border DockPanel.Dock="Bottom" Background="{DynamicResource SurfaceBrush}" BorderBrush="{DynamicResource LineBrush}" BorderThickness="0,1,0,0" Padding="16,7">
          <DockPanel>
            <TextBlock x:Name="TxtJobsFooter" Style="{StaticResource Muted}"/>
            <TextBlock DockPanel.Dock="Right" Style="{StaticResource Muted}" HorizontalAlignment="Right" Text="Double-click a job to edit · right-click for more · data is stored next to the script (portable)"/>
          </DockPanel>
        </Border>
        <Grid Margin="16,12">
          <DataGrid x:Name="GridJobs" RowHeight="46">
            <DataGrid.Columns>
              <DataGridTextColumn Header="ID" Binding="{Binding Id}" Width="50"/>
              <DataGridTemplateColumn Header="Enabled" Width="76" SortMemberPath="Job.Enabled">
                <DataGridTemplateColumn.CellTemplate><DataTemplate>
                  <Border Width="26" Height="26" CornerRadius="13" Background="{Binding EnabledBg}" HorizontalAlignment="Center" VerticalAlignment="Center" ToolTip="{Binding EnabledTip}">
                    <TextBlock Text="{Binding EnabledMark}" Foreground="{Binding EnabledFg}" FontSize="15" FontWeight="Bold" HorizontalAlignment="Center" VerticalAlignment="Center"/>
                  </Border>
                </DataTemplate></DataGridTemplateColumn.CellTemplate>
              </DataGridTemplateColumn>
              <DataGridTemplateColumn Header="Job" Width="2.3*">
                <DataGridTemplateColumn.CellTemplate><DataTemplate>
                  <StackPanel VerticalAlignment="Center">
                    <StackPanel Orientation="Horizontal">
                      <Ellipse Width="8" Height="8" Fill="{Binding Dot}" Margin="0,0,7,0" VerticalAlignment="Center"/>
                      <TextBlock Text="{Binding Name}" FontWeight="SemiBold"/>
                    </StackPanel>
                    <TextBlock Text="{Binding Description}" Style="{StaticResource Muted}" Margin="15,1,0,0" TextTrimming="CharacterEllipsis"/>
                  </StackPanel>
                </DataTemplate></DataGridTemplateColumn.CellTemplate>
              </DataGridTemplateColumn>
              <DataGridTemplateColumn Header="Source → Destination" Width="2.9*">
                <DataGridTemplateColumn.CellTemplate><DataTemplate>
                  <StackPanel VerticalAlignment="Center">
                    <TextBlock Text="{Binding Source}" FontFamily="Cascadia Mono, Consolas" FontSize="12" TextTrimming="CharacterEllipsis"/>
                    <TextBlock Text="{Binding DestText}" FontFamily="Cascadia Mono, Consolas" FontSize="12" Style="{StaticResource Muted}" TextTrimming="CharacterEllipsis"/>
                  </StackPanel>
                </DataTemplate></DataGridTemplateColumn.CellTemplate>
              </DataGridTemplateColumn>
              <DataGridTemplateColumn Header="Mode" Width="90">
                <DataGridTemplateColumn.CellTemplate><DataTemplate>
                  <Border Background="{Binding ModeBg}" CornerRadius="5" Padding="7,2" HorizontalAlignment="Left">
                    <TextBlock Text="{Binding ModeText}" Foreground="{Binding ModeFg}" FontSize="12" FontWeight="SemiBold"/>
                  </Border>
                </DataTemplate></DataGridTemplateColumn.CellTemplate>
              </DataGridTemplateColumn>
              <DataGridTextColumn Header="Last run" Binding="{Binding LastRunText}" Width="150" MinWidth="130"><DataGridTextColumn.ElementStyle><Style TargetType="TextBlock"><Setter Property="TextTrimming" Value="CharacterEllipsis"/><Setter Property="VerticalAlignment" Value="Center"/><Setter Property="ToolTip" Value="{Binding Text, RelativeSource={RelativeSource Self}}"/></Style></DataGridTextColumn.ElementStyle></DataGridTextColumn>
              <DataGridTextColumn Header="Next run" Binding="{Binding NextRunText}" Width="175" MinWidth="150"><DataGridTextColumn.ElementStyle><Style TargetType="TextBlock"><Setter Property="TextTrimming" Value="CharacterEllipsis"/><Setter Property="VerticalAlignment" Value="Center"/><Setter Property="ToolTip" Value="{Binding Text, RelativeSource={RelativeSource Self}}"/></Style></DataGridTextColumn.ElementStyle></DataGridTextColumn>
              <DataGridTemplateColumn Header="Progress" Width="170">
                <DataGridTemplateColumn.CellTemplate><DataTemplate>
                  <StackPanel VerticalAlignment="Center">
                    <ProgressBar Value="{Binding ProgressValue}" IsIndeterminate="{Binding Busy}" Foreground="{Binding Dot}" Maximum="100"/>
                    <TextBlock Text="{Binding StateText}" Foreground="{Binding Dot}" FontSize="12" FontWeight="SemiBold" Margin="0,3,0,0" TextTrimming="CharacterEllipsis"/>
                  </StackPanel>
                </DataTemplate></DataGridTemplateColumn.CellTemplate>
              </DataGridTemplateColumn>
              <DataGridTemplateColumn Header="Log" Width="70">
                <DataGridTemplateColumn.CellTemplate><DataTemplate>
                  <TextBlock><Hyperlink Tag="{Binding Id}"><Run Text="{Binding LogLinkText, Mode=OneWay}"/></Hyperlink></TextBlock>
                </DataTemplate></DataGridTemplateColumn.CellTemplate>
              </DataGridTemplateColumn>
            </DataGrid.Columns>
            <DataGrid.ContextMenu>
              <ContextMenu x:Name="JobMenu">
                <MenuItem x:Name="MnuNew" Header="Create new job"/>
                <Separator/>
                <MenuItem x:Name="MnuStart" Header="Start now" InputGestureText="Enter"/>
                <MenuItem x:Name="MnuStop" Header="Stop"/>
                <MenuItem x:Name="MnuPause" Header="Pause / resume"/>
                <MenuItem x:Name="MnuProgress" Header="Show progress"/>
                <MenuItem x:Name="MnuSimulate" Header="Preview (dry run)"/>
                <Separator/>
                <MenuItem x:Name="MnuEdit" Header="Edit job" InputGestureText="F2"/>
                <MenuItem x:Name="MnuDuplicate" Header="Duplicate job" InputGestureText="Ctrl+D"/>
                <MenuItem x:Name="MnuToggle" Header="Enable / disable job"/>
                <Separator/>
                <MenuItem x:Name="MnuScript" Header="Generate PowerShell script…"/>
                <MenuItem x:Name="MnuCopyCmd" Header="Copy command line"/>
                <MenuItem x:Name="MnuExportJobs" Header="Export jobs (all settings)…"/>
                <MenuItem x:Name="MnuImportJobs" Header="Import jobs…"/>
                <MenuItem x:Name="MnuExport" Header="Export list to CSV…"/>
                <MenuItem x:Name="MnuImport" Header="Import list from CSV…"/>
                <MenuItem x:Name="MnuReplace" Header="Find and replace in paths…"/>
                <MenuItem x:Name="MnuRefresh" Header="Refresh" InputGestureText="F5"/>
                <Separator/>
                <MenuItem x:Name="MnuDelete" Header="Delete job" InputGestureText="Del"/>
              </ContextMenu>
            </DataGrid.ContextMenu>
          </DataGrid>
          <StackPanel x:Name="EmptyJobs" VerticalAlignment="Center" HorizontalAlignment="Center" Visibility="Collapsed">
            <TextBlock Text="No jobs yet" FontSize="18" FontWeight="SemiBold" HorizontalAlignment="Center"/>
            <TextBlock Style="{StaticResource Muted}" FontSize="13" Margin="0,6,0,14" HorizontalAlignment="Center" Text="Create a job to copy, sync or migrate folders with Robocopy."/>
            <StackPanel Orientation="Horizontal" HorizontalAlignment="Center">
              <Button x:Name="BtnNewJob2" Style="{StaticResource Primary}" Content="+  New job"/>
              <Button x:Name="BtnImportJobs2" Content="Import jobs…" Margin="8,0,0,0" ToolTip="Add jobs exported from another computer (.rcsjob)"/>
            </StackPanel>
          </StackPanel>
        </Grid>
      </DockPanel>

      <!-- ============ HISTORY ============ -->
      <DockPanel x:Name="PageHistory" Visibility="Collapsed">
        <Border DockPanel.Dock="Top" Background="{DynamicResource SurfaceBrush}" BorderBrush="{DynamicResource LineBrush}" BorderThickness="0,0,0,1" Padding="16,10">
          <DockPanel LastChildFill="False">
            <Grid Width="220">
              <TextBox x:Name="TxtHistSearch" ToolTip="Search job name or path"/>
              <TextBlock Text="Search history…" Margin="10,0,0,0" VerticalAlignment="Center" IsHitTestVisible="False" Foreground="{DynamicResource MutedBrush}">
                <TextBlock.Style>
                  <Style TargetType="{x:Type TextBlock}">
                    <Setter Property="Visibility" Value="Collapsed"/>
                    <Style.Triggers>
                      <DataTrigger Binding="{Binding Text, ElementName=TxtHistSearch}" Value=""><Setter Property="Visibility" Value="Visible"/></DataTrigger>
                    </Style.Triggers>
                  </Style>
                </TextBlock.Style>
              </TextBlock>
            </Grid>
            <ComboBox x:Name="CmbHistRange" Width="130" Margin="8,0,0,0" SelectedIndex="1">
              <ComboBoxItem Content="Last 24 hours"/><ComboBoxItem Content="Last 7 days"/><ComboBoxItem Content="Last 30 days"/><ComboBoxItem Content="All"/>
            </ComboBox>
            <ComboBox x:Name="CmbHistResult" Width="130" Margin="8,0,0,0" SelectedIndex="0">
              <ComboBoxItem Content="All results"/><ComboBoxItem Content="Successful"/><ComboBoxItem Content="Warnings"/><ComboBoxItem Content="Failed"/><ComboBoxItem Content="Stopped"/>
            </ComboBox>
            <Button x:Name="BtnHistPurge" DockPanel.Dock="Right" Style="{StaticResource Danger}" Content="Purge history…" Margin="8,0,0,0"/>
            <Button x:Name="BtnHistHtml" DockPanel.Dock="Right" Content="Export HTML report" Margin="8,0,0,0"/>
            <Button x:Name="BtnHistCsv" DockPanel.Dock="Right" Content="Export CSV"/>
          </DockPanel>
        </Border>
        <Border DockPanel.Dock="Bottom" Padding="18,6"><TextBlock Style="{StaticResource Muted}" Text="Exit codes are bit flags: 1 copied · 2 extra files · 4 mismatches · 8 some failed · 16 fatal. 0–7 means no failures; 8 and up means at least one."/></Border>
        <DataGrid x:Name="GridHistory" Margin="16,12,16,0" RowHeight="36">
          <DataGrid.Columns>
            <DataGridTextColumn Header="Job" Binding="{Binding JobName}" Width="5*" MinWidth="160"/>
            <DataGridTextColumn Header="Started" Binding="{Binding StartText}" Width="125"/>
            <DataGridTextColumn Header="Duration" Binding="{Binding Duration}" Width="95"/>
            <DataGridTextColumn Header="Run by" Binding="{Binding RunBy}" Width="125"/>
            <DataGridTemplateColumn Header="Result" Width="100">
              <DataGridTemplateColumn.CellTemplate><DataTemplate>
                <Border Background="{Binding ResultBg}" CornerRadius="9" Padding="8,2" HorizontalAlignment="Left">
                  <TextBlock Text="{Binding Result}" Foreground="{Binding ResultFg}" FontSize="12" FontWeight="SemiBold"/>
                </Border>
              </DataTemplate></DataGridTemplateColumn.CellTemplate>
            </DataGridTemplateColumn>
            <DataGridTextColumn Header="Exit" Binding="{Binding ExitCode}" Width="45"/>
            <DataGridTextColumn Header="Meaning" Binding="{Binding Meaning}" Width="4*" MinWidth="140"/>
            <DataGridTextColumn Header="Copied" Binding="{Binding Copied}" Width="60"/>
            <DataGridTextColumn Header="Failed" Binding="{Binding Failed}" Width="50"/>
            <DataGridTextColumn Header="Email" Binding="{Binding Mail}" Width="80"/>
            <DataGridTextColumn Header="Version" Binding="{Binding AppVersion}" Width="60"/>
            <DataGridTextColumn Header="Run ID" Binding="{Binding RunId}" Width="145"/>
          </DataGrid.Columns>
          <DataGrid.ContextMenu>
            <ContextMenu>
              <MenuItem x:Name="MnuHistLog" Header="Open log"/>
              <MenuItem x:Name="MnuHistCmd" Header="Copy command line"/>
              <MenuItem x:Name="MnuHistRefresh" Header="Refresh"/>
            </ContextMenu>
          </DataGrid.ContextMenu>
        </DataGrid>
      </DockPanel>

      <!-- ============ SETTINGS ============ -->
      <Grid x:Name="PageSettings" Visibility="Collapsed" Margin="16,14">
        <Grid.Resources>
          <Style x:Key="SideTab" TargetType="{x:Type TabItem}">
            <Setter Property="Foreground" Value="{DynamicResource TextBrush}"/>
            <Setter Property="Template">
              <Setter.Value>
                <ControlTemplate TargetType="{x:Type TabItem}">
                  <Border x:Name="b" BorderThickness="3,0,0,0" BorderBrush="Transparent" CornerRadius="6" Padding="14,9" Margin="0,0,0,2" Background="Transparent" Cursor="Hand">
                    <ContentPresenter ContentSource="Header"/>
                  </Border>
                  <ControlTemplate.Triggers>
                    <Trigger Property="IsSelected" Value="True">
                      <Setter TargetName="b" Property="BorderBrush" Value="{DynamicResource AccentBrush}"/>
                      <Setter TargetName="b" Property="Background" Value="{DynamicResource AccentSoftBrush}"/>
                      <Setter Property="Foreground" Value="{DynamicResource AccentBrush}"/>
                      <Setter Property="FontWeight" Value="SemiBold"/>
                    </Trigger>
                    <Trigger Property="IsMouseOver" Value="True"><Setter Property="Foreground" Value="{DynamicResource AccentBrush}"/></Trigger>
                  </ControlTemplate.Triggers>
                </ControlTemplate>
              </Setter.Value>
            </Setter>
          </Style>
        </Grid.Resources>
        <Grid.ColumnDefinitions><ColumnDefinition Width="200"/><ColumnDefinition Width="*"/></Grid.ColumnDefinitions>
        <TabControl x:Name="TabsSettings" Grid.ColumnSpan="2" TabStripPlacement="Left" Padding="16,0,0,0" HorizontalContentAlignment="Stretch" VerticalContentAlignment="Stretch">
          <TabControl.Resources><Style TargetType="{x:Type TabPanel}"><Setter Property="Width" Value="200"/></Style></TabControl.Resources>
          <TabItem Header="General" Style="{StaticResource SideTab}">
            <ScrollViewer VerticalScrollBarVisibility="Auto" HorizontalScrollBarVisibility="Disabled">
              <Grid Margin="0,0,8,0"><Grid.ColumnDefinitions><ColumnDefinition Width="*" MaxWidth="820"/></Grid.ColumnDefinitions><StackPanel>
<Border Style="{StaticResource Card}">
              <StackPanel>
                <TextBlock Style="{StaticResource H2}" Text="Defaults"/>
                <Grid>
                  <Grid.ColumnDefinitions><ColumnDefinition Width="230"/><ColumnDefinition Width="*"/></Grid.ColumnDefinitions>
                  <Grid.RowDefinitions><RowDefinition/><RowDefinition/><RowDefinition/><RowDefinition/><RowDefinition/><RowDefinition/><RowDefinition/><RowDefinition/><RowDefinition/><RowDefinition/></Grid.RowDefinitions>
                  <TextBlock Grid.Row="0" Text="Run up to this many jobs at once" VerticalAlignment="Center"/>
                  <StackPanel Grid.Row="0" Grid.Column="1" Orientation="Horizontal" Margin="0,3">
                    <TextBox x:Name="TxtMaxConc" Width="60"/><TextBlock Style="{StaticResource Muted}" VerticalAlignment="Center" Margin="8,0,0,0" Text="applies to manual and scheduled runs"/>
                  </StackPanel>
                  <TextBlock Grid.Row="1" Text="Default copy threads (/MT)" VerticalAlignment="Center"/>
                  <TextBox Grid.Row="1" Grid.Column="1" x:Name="TxtDefThreads" Width="60" HorizontalAlignment="Left" Margin="0,3"/>
                  <TextBlock Grid.Row="2" Text="Default retries / wait (s)" VerticalAlignment="Center"/>
                  <StackPanel Grid.Row="2" Grid.Column="1" Orientation="Horizontal" Margin="0,3"><TextBox x:Name="TxtDefRetries" Width="60"/><TextBlock Text=" / " VerticalAlignment="Center"/><TextBox x:Name="TxtDefWait" Width="60"/></StackPanel>
                  <TextBlock Grid.Row="3" Text="Default bandwidth throttle (/IPG ms)" VerticalAlignment="Center"/>
                  <StackPanel Grid.Row="3" Grid.Column="1" Orientation="Horizontal" Margin="0,3"><TextBox x:Name="TxtDefIpg" Width="60"/><TextBlock Style="{StaticResource Muted}" VerticalAlignment="Center" Margin="8,0,0,0" Text="0 = off"/></StackPanel>
                  <TextBlock Grid.Row="4" Text="Default log folder" VerticalAlignment="Center"/>
                  <DockPanel Grid.Row="4" Grid.Column="1" Margin="0,3"><Button x:Name="BtnLogFolder" DockPanel.Dock="Right" Content="Browse…" Margin="6,0,0,0"/><TextBox x:Name="TxtLogFolder" FontFamily="Cascadia Mono, Consolas"/></DockPanel>
                  <TextBlock Grid.Row="5" Text="Keep run history for (days)" VerticalAlignment="Center"/>
                  <TextBox Grid.Row="5" Grid.Column="1" x:Name="TxtHistDays" Width="60" HorizontalAlignment="Left" Margin="0,3"/>
                  <TextBlock Grid.Row="6" Text="Saved passwords can be read by" VerticalAlignment="Center"/>
                  <ComboBox Grid.Row="6" Grid.Column="1" x:Name="CmbSecretScope" Margin="0,3">
                    <ComboBoxItem Content="Only my Windows account (most secure)"/>
                    <ComboBoxItem Content="Any account on this computer (needed if scheduled jobs run as another account)"/>
                  </ComboBox>
                  <CheckBox Grid.Row="7" Grid.ColumnSpan="2" x:Name="ChkDestGuard" Content="Never run two jobs that write to the same destination at the same time"/>
                  <CheckBox Grid.Row="8" Grid.ColumnSpan="2" x:Name="ChkAlwaysAdmin" Margin="0,6,0,0" Content="Start as administrator (recommended: Windows asks each time the app opens, and schedules can always be saved). Off: only when a schedule runs as Local System or another account."/>
                  <StackPanel Grid.Row="9" Grid.ColumnSpan="2" Margin="0,6,0,0">
                    <CheckBox x:Name="ChkCheckUpdates" Content="Check GitHub for a new version when the app opens (reads only the public release list; nothing about you or your jobs is sent)"/>
                    <StackPanel x:Name="PanelSkipped" Orientation="Horizontal" Margin="24,2,0,0" Visibility="Collapsed">
                      <TextBlock x:Name="TxtSkipped" Style="{StaticResource Muted}" VerticalAlignment="Center"/>
                      <TextBlock x:Name="LnkUnskip" Text="Show it again" Margin="8,0,0,0" VerticalAlignment="Center" Cursor="Hand" Foreground="{DynamicResource AccentBrush}" TextDecorations="Underline"/>
                    </StackPanel>
                  </StackPanel>
                </Grid>
              </StackPanel>
            </Border>
              </StackPanel></Grid>
            </ScrollViewer>
          </TabItem>
          <TabItem Header="Scheduled runs" Style="{StaticResource SideTab}">
            <ScrollViewer VerticalScrollBarVisibility="Auto" HorizontalScrollBarVisibility="Disabled">
              <Grid Margin="0,0,8,0"><Grid.ColumnDefinitions><ColumnDefinition Width="*" MaxWidth="820"/></Grid.ColumnDefinitions><StackPanel>
<Border Style="{StaticResource Card}">
              <StackPanel>
                <TextBlock Style="{StaticResource H2}" Text="Background runs (Task Scheduler)"/>
                <TextBlock Style="{StaticResource Muted}" TextWrapping="Wrap" Margin="0,0,0,8" Text="Portable: no service is installed. Scheduled jobs are Windows scheduled tasks that start this script in the background. If you move the script, open each scheduled job and save it again."/>
                <TextBlock Text="Run scheduled jobs as" FontWeight="SemiBold" Margin="0,0,0,4"/>
                <RadioButton x:Name="RbTaskMe" GroupName="acct" Margin="0,0,0,4"/>
                <RadioButton x:Name="RbTaskUser" GroupName="acct" Margin="0,0,0,4">
                  <StackPanel Orientation="Horizontal">
                    <TextBlock Text="Another account:" VerticalAlignment="Center" Margin="0,0,6,0"/>
                    <TextBox x:Name="TxtTaskAccount" Width="220" FontFamily="Cascadia Mono, Consolas" ToolTip="DOMAIN\account, for example a service account"/>
                  </StackPanel>
                </RadioButton>
                <RadioButton x:Name="RbTaskSystem" Content="Local System" GroupName="acct" Margin="0,0,0,6"/>
                <CheckBox x:Name="ChkTaskSignedIn" Margin="22,0,0,0" Content="Only while that account is signed in (no password needed)"/>
                <TextBlock Style="{StaticResource Muted}" TextWrapping="Wrap" Margin="0,6,0,8" Text="A job's 'Logged-in user' credential means the account the schedule runs as. Choose your own account to use your access to shares. Untick 'Only while signed in' to run even when you're signed out; Windows then asks for that account's password once and keeps it, not this app. Local System reaches shares as the computer account (DOMAIN\COMPUTER$), which often has no access."/>
                <DockPanel>
                  <TextBlock x:Name="TxtTaskStatus" VerticalAlignment="Center" Style="{StaticResource Muted}"/>
                  <Button x:Name="BtnTasksOff" DockPanel.Dock="Right" Content="Pause all schedules" Margin="8,0,0,0"/>
                  <Button x:Name="BtnTasksOn" DockPanel.Dock="Right" Content="Resume all schedules" HorizontalAlignment="Right"/>
                </DockPanel>
              </StackPanel>
            </Border>
              </StackPanel></Grid>
            </ScrollViewer>
          </TabItem>
          <TabItem Header="Email servers" Style="{StaticResource SideTab}">
            <ScrollViewer VerticalScrollBarVisibility="Auto" HorizontalScrollBarVisibility="Disabled">
              <Grid Margin="0,0,8,0"><Grid.ColumnDefinitions><ColumnDefinition Width="*" MaxWidth="820"/></Grid.ColumnDefinitions><StackPanel>
<Border Style="{StaticResource Card}">
              <StackPanel>
                <DockPanel>
                  <Button x:Name="BtnSmtpAdd" DockPanel.Dock="Right" Style="{StaticResource Primary}" Content="+ Add email server"/>
                  <TextBlock Style="{StaticResource H2}" Text="Email servers (SMTP)"/>
                </DockPanel>
                <TextBlock Style="{StaticResource Muted}" TextWrapping="Wrap" Margin="0,0,0,8" Text="Saved servers can be picked per job. The default is used when a job doesn't pick one."/>
                <ListBox x:Name="LstSmtp" MinHeight="40" MaxHeight="130" BorderBrush="{DynamicResource LineBrush}" Background="{DynamicResource SurfaceBrush}" Foreground="{DynamicResource TextBrush}" DisplayMemberPath="Display"/>
                <StackPanel Orientation="Horizontal" HorizontalAlignment="Right" Margin="0,6,0,0">
                  <Button x:Name="BtnSmtpEdit" Content="Edit" Margin="0,0,6,0"/>
                  <Button x:Name="BtnSmtpDefault" Content="Make default" Margin="0,0,6,0"/>
                  <Button x:Name="BtnSmtpRemove" Style="{StaticResource Danger}" Content="Remove"/>
                </StackPanel>
                <Border x:Name="SmtpForm" Visibility="Collapsed" BorderBrush="{DynamicResource AccentBrush}" BorderThickness="1.5" CornerRadius="8" Padding="12" Margin="0,10,0,0">
                  <StackPanel>
                    <TextBlock x:Name="TxtSmtpFormTitle" FontWeight="SemiBold" FontSize="14" Margin="0,0,0,8" Text="New email server"/>
                    <Grid>
                      <Grid.ColumnDefinitions><ColumnDefinition/><ColumnDefinition Width="10"/><ColumnDefinition/></Grid.ColumnDefinitions>
                      <Grid.RowDefinitions><RowDefinition/><RowDefinition/><RowDefinition/><RowDefinition/><RowDefinition/></Grid.RowDefinitions>
                      <StackPanel Grid.Row="0" Grid.Column="0" Margin="0,0,0,6"><Label Content="Name"/><TextBox x:Name="TxtSmtpName"/></StackPanel>
                      <StackPanel Grid.Row="0" Grid.Column="2" Margin="0,0,0,6"><Label Content="SMTP server"/><TextBox x:Name="TxtSmtpHost" FontFamily="Cascadia Mono, Consolas"/></StackPanel>
                      <StackPanel Grid.Row="1" Grid.Column="0" Margin="0,0,0,6"><Label Content="Port"/><TextBox x:Name="TxtSmtpPort" Text="587"/></StackPanel>
                      <StackPanel Grid.Row="1" Grid.Column="2" Margin="0,0,0,6"><Label Content="Security"/>
                        <ComboBox x:Name="CmbSmtpSec"><ComboBoxItem Content="STARTTLS"/><ComboBoxItem Content="None (internal relay)"/></ComboBox></StackPanel>
                      <StackPanel Grid.Row="2" Grid.Column="0" Margin="0,0,0,6"><Label Content="Sign in"/>
                        <ComboBox x:Name="CmbSmtpAuth"><ComboBoxItem Content="Username and password"/><ComboBoxItem Content="No sign-in (anonymous relay)"/><ComboBoxItem Content="Current Windows account"/></ComboBox></StackPanel>
                      <StackPanel Grid.Row="2" Grid.Column="2" Margin="0,0,0,6"><Label Content="Username"/><TextBox x:Name="TxtSmtpUser"/></StackPanel>
                      <StackPanel Grid.Row="3" Grid.Column="0" Margin="0,0,0,6"><Label Content="Password (leave blank to keep)"/><PasswordBox x:Name="PwdSmtp"/></StackPanel>
                      <StackPanel Grid.Row="3" Grid.Column="2" Margin="0,0,0,6"><Label Content="From address"/><TextBox x:Name="TxtSmtpFrom"/></StackPanel>
                      <StackPanel Grid.Row="4" Grid.ColumnSpan="3"><Label Content="Default recipients (separate with ;)"/><TextBox x:Name="TxtSmtpTo"/></StackPanel>
                    </Grid>
                    <TextBlock Style="{StaticResource Muted}" TextWrapping="Wrap" Margin="0,8" Text="The password is encrypted with Windows DPAPI and never written to job files or logs. Port 465 (implicit SSL) isn't supported by .NET's mail client; use 587 with STARTTLS."/>
                    <DockPanel>
                      <TextBlock x:Name="TxtSmtpTest" VerticalAlignment="Center" TextWrapping="Wrap" FontSize="12" Width="200"/>
                      <StackPanel Orientation="Horizontal" HorizontalAlignment="Right">
                        <Button x:Name="BtnSmtpTest" Style="{StaticResource Outline}" Content="Send test email" Margin="0,0,6,0"/>
                        <Button x:Name="BtnSmtpCancel" Content="Cancel" Margin="0,0,6,0"/>
                        <Button x:Name="BtnSmtpSave" Style="{StaticResource Primary}" Content="Save server"/>
                      </StackPanel>
                    </DockPanel>
                  </StackPanel>
                </Border>
              </StackPanel>
            </Border>
              </StackPanel></Grid>
            </ScrollViewer>
          </TabItem>
          <TabItem Header="Credentials" Style="{StaticResource SideTab}">
            <ScrollViewer VerticalScrollBarVisibility="Auto" HorizontalScrollBarVisibility="Disabled">
              <Grid Margin="0,0,8,0"><Grid.ColumnDefinitions><ColumnDefinition Width="*" MaxWidth="820"/></Grid.ColumnDefinitions><StackPanel>
<Border Style="{StaticResource Card}">
              <StackPanel>
                <DockPanel>
                  <Button x:Name="BtnCredAdd" DockPanel.Dock="Right" Style="{StaticResource Primary}" Content="+ Add credential"/>
                  <TextBlock Style="{StaticResource H2}" Text="Saved credentials (Connect as)"/>
                </DockPanel>
                <TextBlock Style="{StaticResource Muted}" TextWrapping="Wrap" Margin="0,0,0,8" Text="Used to connect to \\server\share paths with another account. Passwords are encrypted with Windows DPAPI."/>
                <ListBox x:Name="LstCreds" MinHeight="40" MaxHeight="120" BorderBrush="{DynamicResource LineBrush}" Background="{DynamicResource SurfaceBrush}" Foreground="{DynamicResource TextBrush}" DisplayMemberPath="Display"/>
                <Button x:Name="BtnCredRemove" Style="{StaticResource Danger}" Content="Remove" HorizontalAlignment="Right" Margin="0,6,0,0"/>
              </StackPanel>
            </Border>
              </StackPanel></Grid>
            </ScrollViewer>
          </TabItem>
          <TabItem Header="Backup and about" Style="{StaticResource SideTab}">
            <ScrollViewer VerticalScrollBarVisibility="Auto" HorizontalScrollBarVisibility="Disabled">
              <Grid Margin="0,0,8,0"><Grid.ColumnDefinitions><ColumnDefinition Width="*" MaxWidth="820"/></Grid.ColumnDefinitions><StackPanel>
<Border Style="{StaticResource Card}">
              <StackPanel>
                <TextBlock Style="{StaticResource H2}" Text="Back up jobs and settings"/>
                <StackPanel Orientation="Horizontal" Margin="0,0,0,6">
                  <TextBlock Text="Automatic backup every" VerticalAlignment="Center"/>
                  <TextBox x:Name="TxtBackupDays" Width="50" Margin="8,0"/>
                  <TextBlock Text="days (0 = off), when the app opens" VerticalAlignment="Center"/>
                </StackPanel>
                <DockPanel Margin="0,0,0,8"><Button x:Name="BtnBackupFolder" DockPanel.Dock="Right" Content="Browse…" Margin="6,0,0,0"/><TextBox x:Name="TxtBackupFolder" FontFamily="Cascadia Mono, Consolas"/></DockPanel>
                <StackPanel Orientation="Horizontal" HorizontalAlignment="Right">
                  <Button x:Name="BtnBackupNow" Content="Back up now" Margin="0,0,8,0"/>
                  <Button x:Name="BtnRestore" Content="Restore…"/>
                </StackPanel>
                <TextBlock x:Name="TxtAbout" Style="{StaticResource Muted}" TextWrapping="Wrap" Margin="0,10,0,0"/>
              </StackPanel>
            </Border>
              </StackPanel></Grid>
            </ScrollViewer>
          </TabItem>
        </TabControl>
        <StackPanel Grid.Column="0" Panel.ZIndex="1" VerticalAlignment="Bottom" Margin="0,0,16,0">
          <Button x:Name="BtnSaveSettings" Style="{StaticResource Primary}" Content="Save settings" ToolTip="Saves General, Scheduled runs and Backup settings"/>
        </StackPanel>
      </Grid>
    </Grid>
  </DockPanel>
  <!-- notice bar: short messages that need no answer; fades on its own, click to close -->
  <Border x:Name="ToastBar" Visibility="Collapsed" HorizontalAlignment="Center" VerticalAlignment="Bottom" Margin="0,0,0,24"
          Padding="14,10" CornerRadius="8" MaxWidth="640" Background="{DynamicResource SurfaceBrush}" BorderBrush="{DynamicResource LineBrush}" BorderThickness="1" Cursor="Hand">
    <Border.Effect><DropShadowEffect BlurRadius="18" ShadowDepth="2" Opacity="0.28"/></Border.Effect>
    <DockPanel>
      <TextBlock x:Name="ToastGlyph" DockPanel.Dock="Left" FontWeight="Bold" FontSize="14" Margin="0,0,10,0" VerticalAlignment="Top"/>
      <TextBlock x:Name="ToastText" TextWrapping="Wrap" VerticalAlignment="Center"/>
    </DockPanel>
  </Border>
  </Grid>
</Window>
'@
#endregion

#region ===== XAML: job editor (one-screen layout) =====
$script:RcsEditorXaml = @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Title="Copy Job Configuration — RoboCopy Studio Pro" Width="1200" Height="880" MinWidth="980" MinHeight="560"
        WindowStartupLocation="CenterScreen" FontFamily="Segoe UI Variable Text, Segoe UI" FontSize="13"
        Background="{DynamicResource BgBrush}" Foreground="{DynamicResource TextBrush}" UseLayoutRounding="True" TextOptions.TextFormattingMode="Display">
  <DockPanel Margin="14,12,14,10">
  <DockPanel.Resources>
    <Style x:Key="Sec" TargetType="{x:Type Border}">
      <Setter Property="Background" Value="{DynamicResource SurfaceBrush}"/>
      <Setter Property="BorderBrush" Value="{DynamicResource LineBrush}"/>
      <Setter Property="BorderThickness" Value="1"/>
      <Setter Property="CornerRadius" Value="8"/>
      <Setter Property="Padding" Value="12,6,12,8"/>
      <Setter Property="Margin" Value="0,0,0,8"/>
    </Style>
    <Style x:Key="SecTitle" TargetType="{x:Type TextBlock}">
      <Setter Property="Foreground" Value="{DynamicResource AccentBrush}"/>
      <Setter Property="FontWeight" Value="SemiBold"/>
      <Setter Property="Margin" Value="0,0,0,4"/>
    </Style>
    <Style x:Key="FieldLabel" TargetType="{x:Type TextBlock}">
      <Setter Property="Foreground" Value="{DynamicResource TextBrush}"/>
      <Setter Property="VerticalAlignment" Value="Center"/>
    </Style>
    <!-- Edge-style tabs: rounded tabs on top; the selected tab joins its page -->
    <Style x:Key="EdgeTabs" TargetType="{x:Type TabControl}">
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="{x:Type TabControl}">
            <Grid>
              <Grid.RowDefinitions><RowDefinition Height="Auto"/><RowDefinition Height="*"/></Grid.RowDefinitions>
              <Border Grid.Row="0" Background="{DynamicResource SegBgBrush}" CornerRadius="8,8,0,0" Padding="4,4,4,0">
                <TabPanel IsItemsHost="True" Panel.ZIndex="1" Margin="0,0,0,-1"/>
              </Border>
              <Border Grid.Row="1" Background="{DynamicResource SurfaceBrush}" BorderBrush="{DynamicResource LineBrush}" BorderThickness="1" CornerRadius="0,0,8,8" Padding="8,7,8,5">
                <ContentPresenter ContentSource="SelectedContent"/>
              </Border>
            </Grid>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>
    <Style x:Key="EdgeTab" TargetType="{x:Type TabItem}">
      <Setter Property="Foreground" Value="{DynamicResource MutedBrush}"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="{x:Type TabItem}">
            <Border x:Name="b" CornerRadius="8,8,0,0" Padding="14,7,16,7" Margin="0,0,2,0" Background="Transparent" BorderBrush="Transparent" BorderThickness="1,1,1,0" Cursor="Hand">
              <ContentPresenter ContentSource="Header" VerticalAlignment="Center"/>
            </Border>
            <ControlTemplate.Triggers>
              <Trigger Property="IsMouseOver" Value="True">
                <Setter TargetName="b" Property="Background" Value="{DynamicResource HoverBrush}"/>
                <Setter Property="Foreground" Value="{DynamicResource TextBrush}"/>
              </Trigger>
              <Trigger Property="IsSelected" Value="True">
                <Setter TargetName="b" Property="Background" Value="{DynamicResource SurfaceBrush}"/>
                <Setter TargetName="b" Property="BorderBrush" Value="{DynamicResource LineBrush}"/>
                <Setter Property="Foreground" Value="{DynamicResource TextBrush}"/>
                <Setter Property="FontWeight" Value="SemiBold"/>
              </Trigger>
            </ControlTemplate.Triggers>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>
  </DockPanel.Resources>

    <!-- advisor bar + buttons -->
    <Grid DockPanel.Dock="Bottom" Margin="0,2,0,0">
      <Grid.ColumnDefinitions><ColumnDefinition Width="*"/><ColumnDefinition Width="Auto"/></Grid.ColumnDefinitions>
      <Border Grid.Column="0" Background="{DynamicResource SurfaceBrush}" BorderBrush="{DynamicResource LineBrush}" BorderThickness="1" CornerRadius="8" Padding="10,6" Margin="0,0,12,0">
        <DockPanel>
          <Border x:Name="BdgStatus" CornerRadius="9" Padding="9,2" VerticalAlignment="Center"><TextBlock x:Name="TxtStatus" FontSize="12" FontWeight="SemiBold"/></Border>
          <ToggleButton x:Name="TglDetails" DockPanel.Dock="Right" Content="Advisor &amp; command ▴" Padding="10,3" Cursor="Hand" Background="Transparent" BorderBrush="{DynamicResource InputLineBrush}"/>
          <TextBlock x:Name="TxtStatusLine" VerticalAlignment="Center" Margin="10,0" TextTrimming="CharacterEllipsis"/>
        </DockPanel>
      </Border>
      <StackPanel Grid.Column="1" Orientation="Horizontal" VerticalAlignment="Center">
        <Button x:Name="BtnSimulate" Style="{StaticResource Outline}" Content="Preview" MinWidth="96" Margin="0,0,6,0" ToolTip="Save, then preview (dry run): shows what would happen, changes nothing"/>
        <Button x:Name="BtnSaveRun" Style="{StaticResource Outline}" Content="Save and run" MinWidth="96" Margin="0,0,6,0"/>
        <Button x:Name="BtnSave" Style="{StaticResource Primary}" Content="Save" MinWidth="96" Margin="0,0,6,0"/>
        <Button x:Name="BtnCancel" Content="Cancel" MinWidth="96" IsCancel="True"/>
      </StackPanel>
      <Popup x:Name="PopDetails" PlacementTarget="{Binding ElementName=TglDetails}" Placement="Top" StaysOpen="True" AllowsTransparency="True"
             IsOpen="{Binding IsChecked, ElementName=TglDetails}" HorizontalOffset="-560" VerticalOffset="-6">
        <Border Width="720" Background="{DynamicResource SurfaceBrush}" BorderBrush="{DynamicResource LineBrush}" BorderThickness="1" CornerRadius="10" Padding="0" Margin="0,0,0,8">
          <Border.Effect><DropShadowEffect BlurRadius="18" ShadowDepth="3" Opacity="0.25"/></Border.Effect>
          <Grid>
            <Grid.ColumnDefinitions><ColumnDefinition Width="*"/><ColumnDefinition Width="300"/></Grid.ColumnDefinitions>
            <ScrollViewer Grid.Column="0" MaxHeight="380" VerticalScrollBarVisibility="Auto">
              <ItemsControl x:Name="LstIssues">
                <ItemsControl.ItemTemplate><DataTemplate>
                  <Border BorderBrush="{DynamicResource LineBrush}" BorderThickness="0,0,0,1" Padding="12,8">
                    <DockPanel>
                      <Border DockPanel.Dock="Left" Width="18" Height="18" CornerRadius="9" Background="{Binding Bg}" VerticalAlignment="Top" Margin="0,1,8,0">
                        <TextBlock Text="{Binding Glyph}" Foreground="{Binding Fg}" FontWeight="Bold" FontSize="11" HorizontalAlignment="Center" VerticalAlignment="Center"/>
                      </Border>
                      <StackPanel>
                        <TextBlock Text="{Binding Title}" FontWeight="SemiBold" TextWrapping="Wrap"/>
                        <TextBlock Text="{Binding Body}" Style="{StaticResource Muted}" TextWrapping="Wrap" Margin="0,1,0,0"/>
                        <Button Content="{Binding FixLabel}" Tag="{Binding Index}" Visibility="{Binding FixVisibility}" HorizontalAlignment="Left" Height="26" Margin="0,5,0,0" FontSize="12" Style="{StaticResource Outline}"/>
                      </StackPanel>
                    </DockPanel>
                  </Border>
                </DataTemplate></ItemsControl.ItemTemplate>
              </ItemsControl>
            </ScrollViewer>
            <Border Grid.Column="1" Background="{DynamicResource ConsoleBrush}" CornerRadius="0,10,10,0" Padding="12,10">
              <DockPanel>
                <DockPanel DockPanel.Dock="Top">
                  <Button x:Name="BtnCopyCmd" DockPanel.Dock="Right" Content="Copy" Height="24" FontSize="11.5" Background="Transparent" Foreground="{DynamicResource ConsoleTextBrush}" BorderBrush="#334155"/>
                  <TextBlock Text="COMMAND" FontSize="11.5" FontWeight="SemiBold" Foreground="#A9B4C8" VerticalAlignment="Center"/>
                </DockPanel>
                <ItemsControl x:Name="LstSummary" DockPanel.Dock="Bottom" Margin="0,8,0,0">
                  <ItemsControl.ItemTemplate><DataTemplate>
                    <DockPanel Margin="0,2">
                      <TextBlock Text="{Binding K}" Width="58" FontWeight="SemiBold" Foreground="#A9B4C8" FontSize="12"/>
                      <TextBlock Text="{Binding V}" TextWrapping="Wrap" FontSize="12" Foreground="{DynamicResource ConsoleTextBrush}"/>
                    </DockPanel>
                  </DataTemplate></ItemsControl.ItemTemplate>
                </ItemsControl>
                <TextBox x:Name="TxtCmd" IsReadOnly="True" TextWrapping="Wrap" Background="Transparent" BorderThickness="0" Foreground="{DynamicResource ConsoleTextBrush}" FontFamily="Cascadia Mono, Consolas" FontSize="12" Margin="0,6,0,0" VerticalScrollBarVisibility="Auto" Padding="0" VerticalContentAlignment="Top" MaxHeight="230"/>
              </DockPanel>
            </Border>
          </Grid>
        </Border>
      </Popup>
    </Grid>

    <ScrollViewer x:Name="BodyScroll" VerticalScrollBarVisibility="Auto" HorizontalScrollBarVisibility="Disabled" Margin="0,0,0,8">
    <Grid MinHeight="{Binding ViewportHeight, RelativeSource={RelativeSource AncestorType={x:Type ScrollViewer}}}">
    <Grid.RowDefinitions><RowDefinition Height="Auto"/><RowDefinition Height="*" MinHeight="200"/><RowDefinition Height="Auto"/></Grid.RowDefinitions>
    <StackPanel Grid.Row="0">
      <!-- job name -->
      <DockPanel Margin="0,0,0,8">
        <TextBlock Text="Job name" Width="189" Style="{StaticResource FieldLabel}" FontWeight="SemiBold"/>
        <TextBox x:Name="TxtName" FontWeight="SemiBold" FontSize="14"/>
      </DockPanel>

      <!-- source / destination -->
      <Border Style="{StaticResource Sec}">
        <Grid>
          <Grid.ColumnDefinitions><ColumnDefinition Width="175"/><ColumnDefinition Width="*"/><ColumnDefinition Width="Auto"/></Grid.ColumnDefinitions>
          <Grid.RowDefinitions><RowDefinition/><RowDefinition/><RowDefinition Height="10"/><RowDefinition/><RowDefinition/></Grid.RowDefinitions>
          <TextBlock Grid.Row="0" Text="Source location" Style="{StaticResource FieldLabel}"/>
          <TextBox Grid.Row="0" Grid.Column="1" x:Name="TxtSource" FontFamily="Cascadia Mono, Consolas"/>
          <Button Grid.Row="0" Grid.Column="2" x:Name="BtnSrcBrowse" Content="Select Folder…" Margin="6,0,0,0" Width="120"/>
          <TextBlock Grid.Row="1" Text="Connect to source as" Style="{StaticResource FieldLabel}" Margin="0,6,0,0"/>
          <StackPanel Grid.Row="1" Grid.Column="1" Grid.ColumnSpan="2" Orientation="Horizontal" Margin="0,6,0,0">
            <ComboBox x:Name="CmbSrcCred" Width="220"/>
            <Button x:Name="BtnSrcCredAdd" Content="+ Add New" Margin="6,0,0,0"/>
            <Button x:Name="BtnSrcCredEdit" Content="Modify Existing" Margin="6,0,0,0"/>
            <CheckBox x:Name="ChkRoot" Content="Copy as root folder" Margin="18,0,0,0" ToolTip="Creates the source folder itself inside the destination instead of copying only its contents."/>
          </StackPanel>
          <TextBlock Grid.Row="3" Text="Destination location" Style="{StaticResource FieldLabel}"/>
          <TextBox Grid.Row="3" Grid.Column="1" x:Name="TxtDest" FontFamily="Cascadia Mono, Consolas"/>
          <Button Grid.Row="3" Grid.Column="2" x:Name="BtnDstBrowse" Content="Select Folder…" Margin="6,0,0,0" Width="120"/>
          <TextBlock Grid.Row="4" Text="Connect to destination as" Style="{StaticResource FieldLabel}" Margin="0,6,0,0"/>
          <StackPanel Grid.Row="4" Grid.Column="1" Grid.ColumnSpan="2" Orientation="Horizontal" Margin="0,6,0,0">
            <ComboBox x:Name="CmbDstCred" Width="220"/>
            <Button x:Name="BtnDstCredAdd" Content="+ Add New" Margin="6,0,0,0"/>
            <Button x:Name="BtnDstCredEdit" Content="Modify Existing" Margin="6,0,0,0"/>
            <TextBlock x:Name="TxtLandsIn" Style="{StaticResource Muted}" VerticalAlignment="Center" Margin="18,0,0,0" TextTrimming="CharacterEllipsis" MaxWidth="420"/>
          </StackPanel>
        </Grid>
      </Border>

      <!-- copy options -->
      <Border Style="{StaticResource Sec}">
        <StackPanel>
          <TextBlock Text="Copy Options" Style="{StaticResource SecTitle}"/>
          <UniformGrid Columns="5">
            <RadioButton x:Name="RbChanges" GroupName="mode" Content="Copy changes only" ToolTip="Copies new and changed files. Deletes nothing.  (/E)"/>
            <RadioButton x:Name="RbMirror" GroupName="mode" Content="Mirror (sync target)" ToolTip="Makes the destination match the source and deletes extras there.  (/MIR)"/>
            <RadioButton x:Name="RbMove" GroupName="mode" Content="Move" ToolTip="Copies, then deletes files (and emptied folders) from the source.  (/MOVE)"/>
            <RadioButton x:Name="RbStructure" GroupName="mode" Content="Folders only (structure)" ToolTip="Recreates the folder tree without files.  (/E /XF *)"/>
            <RadioButton x:Name="RbAll" GroupName="mode" Content="Copy all" ToolTip="Copies everything again, even unchanged files.  (/IS /IT)"/>
          </UniformGrid>
        </StackPanel>
      </Border>

      <!-- copy flags -->
      <Border Style="{StaticResource Sec}">
        <StackPanel>
          <TextBlock Text="Copy Flag" Style="{StaticResource SecTitle}"/>
          <Grid>
            <Grid.ColumnDefinitions><ColumnDefinition/><ColumnDefinition/><ColumnDefinition/><ColumnDefinition/></Grid.ColumnDefinitions>
            <StackPanel Grid.Column="0" Margin="0,0,12,0">
              <DockPanel Margin="0,2,0,4"><TextBlock Text="File compare" Width="96" Style="{StaticResource FieldLabel}"/>
                <ComboBox x:Name="CmbCompare" ToolTip="How Robocopy decides a file has changed">
                  <ComboBoxItem Content="Timestamp + size"/><ComboBoxItem Content="Skip newer in destination (/XO)"/><ComboBoxItem Content="New files only (/XC /XN /XO)"/>
                </ComboBox></DockPanel>
              <DockPanel Margin="0,0,0,4"><TextBlock Text="NTFS security" Width="96" Style="{StaticResource FieldLabel}"/>
                <ComboBox x:Name="CmbNtfs">
                  <ComboBoxItem Content="None" ToolTip="/COPY:DAT"/><ComboBoxItem Content="Files and folders" ToolTip="/COPY:DATS"/><ComboBoxItem Content="Files, folders, owner, auditing" ToolTip="/COPYALL — needs backup rights"/>
                </ComboBox></DockPanel>
              <CheckBox x:Name="ChkVss" Content="Locked / open files" ToolTip="Copies from a shadow-copy snapshot (VSS). Source must be a local disk on this computer; needs admin."/>
              <CheckBox x:Name="ChkDirTime" Content="Folder timestamp" ToolTip="Keeps each folder's dates and attributes (/DCOPY:DAT)."/>
            </StackPanel>
            <StackPanel Grid.Column="1" Margin="0,0,12,0">
              <StackPanel Orientation="Horizontal" Margin="0,2,0,1">
                <CheckBox x:Name="ChkDepth" Content="Folder depth level" ToolTip="Only go this many folder levels deep (/LEV)."/>
                <TextBox x:Name="TxtDepth" Width="46" Margin="0,0,0,0" TextAlignment="Center"/>
              </StackPanel>
              <CheckBox x:Name="ChkSecFix" Content="Skipped files' NTFS security (slow)" ToolTip="Re-applies permissions even to unchanged files (/SECFIX)."/>
              <CheckBox x:Name="ChkTemp" Content="Copy temp files" ToolTip="Off skips ~*.tmp, Thumbs.db and desktop.ini."/>
              <CheckBox x:Name="ChkEmpty" Content="Copy empty folders" ToolTip="Off copies only folders that contain files (/S instead of /E)."/>
              <CheckBox x:Name="ChkXJ" Content="Skip junction points" ToolTip="Avoids loops through junctions such as 'Application Data' (/XJ)."/>
            </StackPanel>
            <StackPanel Grid.Column="2" Margin="0,0,12,0">
              <CheckBox x:Name="ChkAgeSize" Content="Date and size filter" ToolTip="Only copy files within the age and size limits set on the Advanced Features tab (/MAXAGE /MINAGE /MAX /MIN)."/>
              <CheckBox x:Name="ChkMon" Content="Real time" ToolTip="Keeps running and copies again when files change (/MON:1 /MOT:5). Stop it when done."/>
              <CheckBox x:Name="ChkVerify" Content="Verify file checksum" ToolTip="Hashes every copied file on both sides after copying (SHA-256). Adds read time."/>
              <CheckBox x:Name="ChkAttr" Content="File / folder attributes" ToolTip="Read-only, hidden, archive and so on (A in /COPY)."/>
              <CheckBox x:Name="ChkZB" Content="Resume interrupted files" ToolTip="Restartable mode, falls back to backup mode on access denied (/ZB). Needs backup rights."/>
            </StackPanel>
            <StackPanel Grid.Column="3">
              <CheckBox x:Name="ChkJ" Content="Unbuffered I/O (large files)" ToolTip="Faster for very large files like VHDX or backups (/J)."/>
              <CheckBox x:Name="ChkBlock" Content="Block level (delta copy)" IsEnabled="False" ToolTip="Not available: Robocopy always copies whole files."/>
              <CheckBox x:Name="ChkCompress" Content="SMB compression" ToolTip="Compresses over the network (/COMPRESS). Windows Server 2022 / Windows 11 or later."/>
              <CheckBox x:Name="ChkUnreach" Content="Terminate job if machine unreachable" ToolTip="Checks both paths before starting and fails fast instead of retrying."/>
            </StackPanel>
          </Grid>
        </StackPanel>
      </Border>
    </StackPanel>

    <!-- bottom row: scheduling / threads / status -->
    <Grid Grid.Row="2">
      <Grid.ColumnDefinitions><ColumnDefinition Width="Auto" MinWidth="470"/><ColumnDefinition Width="*"/></Grid.ColumnDefinitions>
      <Border Grid.Column="0" Style="{StaticResource Sec}" Margin="0,0,10,0">
        <StackPanel>
          <TextBlock Text="Job Scheduling" Style="{StaticResource SecTitle}"/>
          <RadioButton x:Name="RbSchManual" GroupName="sch" Content="Run manually"/>
          <StackPanel Orientation="Horizontal">
            <RadioButton x:Name="RbSchOnce" GroupName="sch" Content="Run once" Width="115"/>
            <DatePicker x:Name="DpOnce" Width="120"/>
            <TextBlock Text="at" VerticalAlignment="Center" Margin="6,0,4,0"/>
            <ComboBox x:Name="CmbOnceHour" Width="52" ToolTip="Hour"/>
            <TextBlock Text=":" VerticalAlignment="Center" Margin="3,0"/>
            <ComboBox x:Name="CmbOnceMin" Width="56" IsEditable="True" ToolTip="Minutes: pick or type any minute"/>
            <ComboBox x:Name="CmbOnceAmPm" Width="58" Margin="4,0,0,0"/>
          </StackPanel>
          <StackPanel Orientation="Horizontal">
            <RadioButton x:Name="RbSchRepeat" GroupName="sch" Content="Run on schedule" Width="115"/>
            <Button x:Name="BtnSetSchedule" Content="Set Schedule…" Height="28"/>
            <TextBlock x:Name="TxtSchSummary" Style="{StaticResource Muted}" VerticalAlignment="Center" Margin="8,0,0,0" TextTrimming="CharacterEllipsis" MaxWidth="200"/>
          </StackPanel>
        </StackPanel>
      </Border>
      <Border Grid.Column="1" Style="{StaticResource Sec}" Margin="0">
        <Grid>
          <Grid.ColumnDefinitions><ColumnDefinition Width="Auto"/><ColumnDefinition Width="*"/></Grid.ColumnDefinitions>
          <Grid.RowDefinitions><RowDefinition/><RowDefinition/><RowDefinition/></Grid.RowDefinitions>
          <TextBlock Text="Copy threads" Style="{StaticResource FieldLabel}" Width="100" ToolTip="How many files copy at once (/MT). Many small files: higher. Huge files or a slow link: lower."/>
          <StackPanel Grid.Column="1" Orientation="Horizontal" Margin="0,2">
            <ComboBox x:Name="CmbThreads" IsEditable="True" Width="80" ToolTip="Pick or type 1–128. Robocopy's default is 8.">
              <ComboBoxItem Content="1"/><ComboBoxItem Content="2"/><ComboBoxItem Content="4"/><ComboBoxItem Content="8"/><ComboBoxItem Content="12"/><ComboBoxItem Content="16"/>
              <ComboBoxItem Content="24"/><ComboBoxItem Content="32"/><ComboBoxItem Content="48"/><ComboBoxItem Content="64"/><ComboBoxItem Content="96"/><ComboBoxItem Content="128"/>
            </ComboBox>
            <TextBlock x:Name="TxtThreadHint" Style="{StaticResource Muted}" VerticalAlignment="Center" Margin="10,0,0,0" TextTrimming="CharacterEllipsis"/>
          </StackPanel>
          <CheckBox Grid.Row="1" Grid.ColumnSpan="2" x:Name="ChkSimOnly" Content="Preview only (every run is a dry run: lists what would happen, changes nothing)" Margin="0,6,0,2"/>
          <TextBlock Grid.Row="2" Text="Job status" Style="{StaticResource FieldLabel}" Width="100" Margin="0,4,0,0"/>
          <ComboBox Grid.Row="2" Grid.Column="1" x:Name="CmbStatus" Width="150" HorizontalAlignment="Left" Margin="0,4,0,0">
            <ComboBoxItem Content="Enabled"/><ComboBoxItem Content="Disabled"/>
          </ComboBox>
        </Grid>
      </Border>
    </Grid>

    <!-- middle: filter / email / advanced tabs + log group -->
    <Grid Grid.Row="1" Margin="0,0,0,8">
      <Grid.ColumnDefinitions><ColumnDefinition Width="*"/><ColumnDefinition Width="370"/></Grid.ColumnDefinitions>
      <Border Grid.Column="0" Margin="0,0,10,0">
        <TabControl x:Name="Tabs" Style="{StaticResource EdgeTabs}" ItemContainerStyle="{StaticResource EdgeTab}">
          <TabItem>
            <TabItem.Header><StackPanel Orientation="Horizontal"><TextBlock Text="&#xE8B7;" FontFamily="Segoe Fluent Icons, Segoe MDL2 Assets" FontSize="14" VerticalAlignment="Center" Margin="0,1,8,0"/><TextBlock Text="Folder Filter" VerticalAlignment="Center"/></StackPanel></TabItem.Header>
            <DockPanel>
              <StackPanel DockPanel.Dock="Right" Width="150" Margin="8,0,0,0">
                <TextBox x:Name="TxtFolderPattern" Margin="0,0,0,4" ToolTip="Folder name, wildcard or full path, e.g. $RECYCLE.BIN, Temp*, D:\Data\Old"/>
                <Button x:Name="BtnFolderBrowse" Content="Browse folder…" Margin="0,0,0,4"/>
                <Button x:Name="BtnFolderAdd" Style="{StaticResource Primary}" Content="+ Exclude folder" Margin="0,0,0,4"/>
                <Button x:Name="BtnFolderRemove" Content="Remove"/>
              </StackPanel>
              <DataGrid x:Name="GridFolderFilters" RowHeight="26" SelectionMode="Single">
                <DataGrid.Columns>
                  <DataGridTextColumn Header="Folder path or pattern" Binding="{Binding Pattern}" Width="*"/>
                  <DataGridTextColumn Header="Inclusion / exclusion" Binding="{Binding Rule}" Width="150"/>
                </DataGrid.Columns>
              </DataGrid>
            </DockPanel>
          </TabItem>
          <TabItem>
            <TabItem.Header><StackPanel Orientation="Horizontal"><TextBlock Text="&#xE71C;" FontFamily="Segoe Fluent Icons, Segoe MDL2 Assets" FontSize="14" VerticalAlignment="Center" Margin="0,1,8,0"/><TextBlock Text="File Filter" VerticalAlignment="Center"/></StackPanel></TabItem.Header>
            <DockPanel>
              <StackPanel DockPanel.Dock="Right" Width="150" Margin="8,0,0,0">
                <TextBox x:Name="TxtFilePattern" Margin="0,0,0,4" ToolTip="File name or wildcard, e.g. *.bak, ~*.tmp, report?.xlsx"/>
                <ComboBox x:Name="CmbFileRule" SelectedIndex="1" Margin="0,0,0,4"><ComboBoxItem Content="Include"/><ComboBoxItem Content="Exclude"/></ComboBox>
                <Button x:Name="BtnFileAdd" Style="{StaticResource Primary}" Content="+ Add rule" Margin="0,0,0,4"/>
                <Button x:Name="BtnFileRemove" Content="Remove"/>
              </StackPanel>
              <DataGrid x:Name="GridFileFilters" RowHeight="26" SelectionMode="Single">
                <DataGrid.Columns>
                  <DataGridTextColumn Header="File name or pattern" Binding="{Binding Pattern}" Width="*"/>
                  <DataGridTextColumn Header="Inclusion / exclusion" Binding="{Binding Rule}" Width="150"/>
                </DataGrid.Columns>
              </DataGrid>
            </DockPanel>
          </TabItem>
          <TabItem>
            <TabItem.Header><StackPanel Orientation="Horizontal"><TextBlock Text="&#xE715;" FontFamily="Segoe Fluent Icons, Segoe MDL2 Assets" FontSize="14" VerticalAlignment="Center" Margin="0,1,8,0"/><TextBlock Text="Email Notification" VerticalAlignment="Center"/></StackPanel></TabItem.Header>
            <StackPanel Margin="2,4">
              <WrapPanel>
                <CheckBox x:Name="ChkMail" Content="Send email" FontWeight="SemiBold"/>
                <CheckBox x:Name="ChkMailOk" Content="on success"/>
                <CheckBox x:Name="ChkMailWarn" Content="on warnings"/>
                <CheckBox x:Name="ChkMailFail" Content="on failure or stop"/>
                <CheckBox x:Name="ChkMailLog" Content="attach log (under 10 MB)"/>
              </WrapPanel>
              <Grid Margin="0,6,0,0">
                <Grid.ColumnDefinitions><ColumnDefinition/><ColumnDefinition Width="10"/><ColumnDefinition/><ColumnDefinition Width="10"/><ColumnDefinition/></Grid.ColumnDefinitions>
                <StackPanel Grid.Column="0"><Label Content="Mail server"/><ComboBox x:Name="CmbMailServer"/></StackPanel>
                <StackPanel Grid.Column="2"><Label Content="To (blank = server default)"/><TextBox x:Name="TxtMailTo"/></StackPanel>
                <StackPanel Grid.Column="4"><Label Content="Cc"/><TextBox x:Name="TxtMailCc"/></StackPanel>
              </Grid>
              <TextBlock Style="{StaticResource Muted}" Margin="0,6,0,0" Text="Mail servers are added in Settings › Email servers."/>
            </StackPanel>
          </TabItem>
          <TabItem>
            <TabItem.Header><StackPanel Orientation="Horizontal"><TextBlock Text="&#xE713;" FontFamily="Segoe Fluent Icons, Segoe MDL2 Assets" FontSize="14" VerticalAlignment="Center" Margin="0,1,8,0"/><TextBlock Text="Advanced Features" VerticalAlignment="Center"/></StackPanel></TabItem.Header>
            <Grid Margin="2,0,2,0">
              <Grid.ColumnDefinitions>
                <ColumnDefinition Width="Auto"/><ColumnDefinition Width="*"/><ColumnDefinition Width="Auto"/><ColumnDefinition Width="*"/>
                <ColumnDefinition Width="Auto"/><ColumnDefinition Width="*"/><ColumnDefinition Width="Auto"/><ColumnDefinition Width="1.6*"/>
              </Grid.ColumnDefinitions>
              <Grid.RowDefinitions><RowDefinition Height="Auto"/><RowDefinition Height="Auto"/><RowDefinition Height="Auto"/><RowDefinition Height="Auto"/></Grid.RowDefinitions>
                <TextBlock Grid.Row="0" Grid.Column="0" Text="Retries (/R)" Style="{StaticResource FieldLabel}" Margin="0,0,6,0" ToolTip="Retries per failed file"/>
                <TextBox Grid.Row="0" Grid.Column="1" x:Name="TxtRetries" Margin="0,0,0,5"/>
                <TextBlock Grid.Row="0" Grid.Column="2" Text="Wait (s)" Style="{StaticResource FieldLabel}" Margin="12,0,6,0" ToolTip="Seconds between retries (/W)"/>
                <TextBox Grid.Row="0" Grid.Column="3" x:Name="TxtWait" Margin="0,0,0,5"/>
                <TextBlock Grid.Row="0" Grid.Column="4" Text="Throttle (ms)" Style="{StaticResource FieldLabel}" Margin="12,0,6,0" ToolTip="Inter-packet gap (/IPG). 0 = off. Can't be combined with more than 1 thread."/>
                <TextBox Grid.Row="0" Grid.Column="5" x:Name="TxtIpg" Margin="0,0,0,5" ToolTip="0 = off. Can't be combined with more than 1 thread."/>
                <TextBlock Grid.Row="0" Grid.Column="6" Text="Other jobs" Style="{StaticResource FieldLabel}" Margin="12,0,6,0"/>
                <ComboBox Grid.Row="0" Grid.Column="7" x:Name="CmbConcurrency" Margin="0,0,0,5" ToolTip="What to do if other jobs are running"><ComboBoxItem Content="Run together" ToolTip="Run alongside other jobs (uses a job slot)"/><ComboBoxItem Content="Wait for all" ToolTip="Wait until every other job has finished, then run alone"/></ComboBox>
                <TextBlock Grid.Row="1" Grid.Column="0" Text="Changed in (days)" Style="{StaticResource FieldLabel}" Margin="0,0,6,0" ToolTip="Only files changed in the last N days (/MAXAGE). Used when Date and size filter is ticked."/>
                <TextBox Grid.Row="1" Grid.Column="1" x:Name="TxtMaxAge" Margin="0,0,0,5" ToolTip="/MAXAGE"/>
                <TextBlock Grid.Row="1" Grid.Column="2" Text="Older than (days)" Style="{StaticResource FieldLabel}" Margin="12,0,6,0" ToolTip="/MINAGE"/>
                <TextBox Grid.Row="1" Grid.Column="3" x:Name="TxtMinAge" Margin="0,0,0,5" ToolTip="/MINAGE"/>
                <TextBlock Grid.Row="1" Grid.Column="4" Text="Max size (MB)" Style="{StaticResource FieldLabel}" Margin="12,0,6,0" ToolTip="/MAX"/>
                <TextBox Grid.Row="1" Grid.Column="5" x:Name="TxtMaxSize" Margin="0,0,0,5" ToolTip="/MAX"/>
                <TextBlock Grid.Row="1" Grid.Column="6" Text="Min size (MB)" Style="{StaticResource FieldLabel}" Margin="12,0,6,0" ToolTip="/MIN"/>
                <TextBox Grid.Row="1" Grid.Column="7" x:Name="TxtMinSize" Margin="0,0,0,5" ToolTip="/MIN"/>
                <TextBlock Grid.Row="2" Grid.Column="0" Text="Pre-run script" Style="{StaticResource FieldLabel}" Margin="0,0,6,0" ToolTip=".ps1, .cmd or .bat to run before the copy"/>
                <TextBox Grid.Row="2" Grid.Column="1" Grid.ColumnSpan="3" x:Name="TxtPre" FontFamily="Cascadia Mono, Consolas" Margin="0,0,0,5"/>
                <TextBlock Grid.Row="2" Grid.Column="4" Text="Post-run" Style="{StaticResource FieldLabel}" Margin="12,0,6,0"/>
                <DockPanel Grid.Row="2" Grid.Column="5" Grid.ColumnSpan="3" Margin="0,0,0,5">
                  <ComboBox x:Name="CmbPostWhen" DockPanel.Dock="Right" Width="100" Margin="6,0,0,0"><ComboBoxItem Content="On success"/><ComboBoxItem Content="Always"/><ComboBoxItem Content="On failure"/></ComboBox>
                  <TextBox x:Name="TxtPost" FontFamily="Cascadia Mono, Consolas"/>
                </DockPanel>
                <TextBlock Grid.Row="3" Grid.Column="0" Text="Extra switches" Style="{StaticResource FieldLabel}" Margin="0,0,6,0" ToolTip="Checked by the advisor; risky or conflicting switches are rejected"/>
                <TextBox Grid.Row="3" Grid.Column="1" Grid.ColumnSpan="7" x:Name="TxtExtra" FontFamily="Cascadia Mono, Consolas" ToolTip="Checked by the advisor; risky or conflicting switches are rejected"/>
            </Grid>
          </TabItem>
        </TabControl>
      </Border>
      <Border Grid.Column="1" Style="{StaticResource Sec}" Margin="0">
        <StackPanel>
          <CheckBox x:Name="ChkLog" Content="Log job progress" FontWeight="SemiBold" Margin="0,0,0,4"/>
          <DockPanel Margin="0,0,0,6">
            <TextBlock Text="Log file path" Width="96" Style="{StaticResource FieldLabel}"/>
            <Button x:Name="BtnLogBrowse" DockPanel.Dock="Right" Content="…" Width="32" Margin="4,0,0,0" Padding="0"/>
            <TextBox x:Name="TxtLogPath" FontFamily="Cascadia Mono, Consolas" FontSize="12" ToolTip="Blank = default log folder. %date% becomes the run's date and time."/>
          </DockPanel>
          <DockPanel Margin="0,0,0,6">
            <TextBlock Text="Log level" Width="96" Style="{StaticResource FieldLabel}"/>
            <ComboBox x:Name="CmbLogLevel"><ComboBoxItem Content="Standard"/><ComboBoxItem Content="Minimal (/NFL /NDL)"/><ComboBoxItem Content="Verbose (/V)"/></ComboBox>
          </DockPanel>
          <Grid Margin="0,0,0,6">
            <Grid.ColumnDefinitions><ColumnDefinition Width="Auto"/><ColumnDefinition Width="*"/><ColumnDefinition Width="Auto"/><ColumnDefinition Width="*"/></Grid.ColumnDefinitions>
            <CheckBox x:Name="ChkLogSize" Content="Log size (MB)" VerticalAlignment="Center" Margin="0,0,6,0" ToolTip="Start a new log file when it grows past this size"/>
            <TextBox Grid.Column="1" x:Name="TxtLogMax"/>
            <TextBlock Grid.Column="2" Text="Keep (days)" Style="{StaticResource FieldLabel}" Margin="12,0,6,0" ToolTip="Delete this job's dated logs older than this"/>
            <TextBox Grid.Column="3" x:Name="TxtLogKeep"/>
          </Grid>
          <CheckBox x:Name="ChkLogAppend" Content="Log append (keep existing logs)"/>
        </StackPanel>
      </Border>
    </Grid>
    </Grid>
    </ScrollViewer>
  </DockPanel>
</Window>
'@

$script:RcsScheduleXaml = @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Title="Set Schedule" Width="560" SizeToContent="Height" ResizeMode="NoResize"
        WindowStartupLocation="CenterOwner" FontFamily="Segoe UI Variable Text, Segoe UI" FontSize="13"
        Background="{DynamicResource BgBrush}" Foreground="{DynamicResource TextBrush}">
  <StackPanel Margin="18">
    <TextBlock Text="Run this job on a schedule" FontWeight="SemiBold" FontSize="15" Margin="0,0,0,10"/>
    <StackPanel Orientation="Horizontal" Margin="0,0,0,8">
      <TextBlock Text="Repeat" Width="90" VerticalAlignment="Center"/>
      <ComboBox x:Name="CmbRepeat" Width="140"><ComboBoxItem Content="One time"/><ComboBoxItem Content="Daily"/><ComboBoxItem Content="Weekly"/><ComboBoxItem Content="Hourly"/></ComboBox>
    </StackPanel>
    <StackPanel Orientation="Horizontal" Margin="0,0,0,8">
      <TextBlock Text="Date" Width="90" VerticalAlignment="Center" ToolTip="For a repeating schedule, the first day it runs"/>
      <DatePicker x:Name="DpStart" Width="140"/>
      <TextBlock Text="at" VerticalAlignment="Center" Margin="8,0,6,0"/>
      <ComboBox x:Name="CmbHour" Width="58" ToolTip="Hour"/>
      <TextBlock Text=":" VerticalAlignment="Center" Margin="3,0"/>
      <ComboBox x:Name="CmbMin" Width="62" IsEditable="True" ToolTip="Minutes: pick or type any minute"/>
      <ComboBox x:Name="CmbAmPm" Width="62" Margin="4,0,0,0"/>
    </StackPanel>
    <StackPanel x:Name="PnlDays" Orientation="Horizontal" Margin="90,0,0,8">
      <CheckBox x:Name="ChkMon1" Content="Mon"/><CheckBox x:Name="ChkTue" Content="Tue"/><CheckBox x:Name="ChkWed" Content="Wed"/><CheckBox x:Name="ChkThu" Content="Thu"/><CheckBox x:Name="ChkFri" Content="Fri"/><CheckBox x:Name="ChkSat" Content="Sat"/><CheckBox x:Name="ChkSun" Content="Sun"/>
    </StackPanel>
    <StackPanel Orientation="Horizontal" Margin="0,6,0,4">
      <TextBlock Text="Run as" Width="90" VerticalAlignment="Center"/>
      <ComboBox x:Name="CmbRunAs" Width="390"/>
    </StackPanel>
    <TextBlock x:Name="TxtNote" Style="{StaticResource Muted}" TextWrapping="Wrap" Margin="90,2,0,12"/>
    <StackPanel Orientation="Horizontal" HorizontalAlignment="Right">
      <Button x:Name="BtnCancel" Content="Cancel" IsCancel="True" Margin="0,0,6,0" Width="90"/>
      <Button x:Name="BtnOk" Style="{StaticResource Primary}" Content="OK" IsDefault="True" Width="90"/>
    </StackPanel>
  </StackPanel>
</Window>
'@
#endregion

#region ===== XAML: progress window =====
$script:RcsProgressXaml = @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Title="Progress — RoboCopy Studio Pro" Width="1000" Height="640" MinWidth="760" MinHeight="480"
        WindowStartupLocation="CenterOwner" FontFamily="Segoe UI Variable Text, Segoe UI" FontSize="13"
        Background="{DynamicResource BgBrush}" Foreground="{DynamicResource TextBrush}" UseLayoutRounding="True">
  <DockPanel Margin="16">
    <DockPanel DockPanel.Dock="Top" Margin="0,0,0,12">
      <StackPanel DockPanel.Dock="Right" Orientation="Horizontal" VerticalAlignment="Center">
        <Button x:Name="BtnSkipEst" Content="Skip counting" Margin="0,0,6,0" Visibility="Collapsed" ToolTip="Start copying now without a total; progress then shows activity instead of a percentage"/>
        <Button x:Name="BtnOpenLog" Content="Open log" Margin="0,0,6,0"/>
        <Button x:Name="BtnPause" Content="Pause" Margin="0,0,6,0"/>
        <Button x:Name="BtnStop" Style="{StaticResource Danger}" Content="Stop"/>
      </StackPanel>
      <StackPanel>
        <StackPanel Orientation="Horizontal">
          <TextBlock x:Name="TxtJob" FontSize="19" FontWeight="Bold"/>
          <Border x:Name="BdgState" CornerRadius="9" Padding="9,2" Margin="10,0,0,0" VerticalAlignment="Center"><TextBlock x:Name="TxtState" FontSize="12" FontWeight="SemiBold"/></Border>
        </StackPanel>
        <TextBlock x:Name="TxtPaths" Style="{StaticResource Muted}" FontFamily="Cascadia Mono, Consolas" Margin="0,4,0,0" TextTrimming="CharacterEllipsis"/>
      </StackPanel>
    </DockPanel>
    <Border DockPanel.Dock="Top" Style="{StaticResource Card}" Margin="0,0,0,12">
      <StackPanel>
        <DockPanel>
          <TextBlock x:Name="TxtPct" DockPanel.Dock="Right" FontSize="13" FontWeight="SemiBold" Margin="10,0,0,0" VerticalAlignment="Center" MinWidth="42" TextAlignment="Right"/>
          <ProgressBar x:Name="Bar" IsIndeterminate="True" Height="8" Maximum="100" VerticalAlignment="Center"/>
        </DockPanel>
        <Grid Margin="0,12,0,0">
          <Grid.ColumnDefinitions><ColumnDefinition Width="0.9*"/><ColumnDefinition Width="0.9*"/><ColumnDefinition Width="1.5*"/><ColumnDefinition Width="2.2*"/><ColumnDefinition Width="1.3*"/><ColumnDefinition Width="0.7*"/><ColumnDefinition Width="0.7*"/><ColumnDefinition Width="0.7*"/></Grid.ColumnDefinitions>
          <StackPanel Grid.Column="0" Margin="0,0,10,0"><TextBlock Style="{StaticResource Muted}" Text="Elapsed"/><TextBlock x:Name="TxtElapsed" FontSize="18" FontWeight="Bold"/></StackPanel>
          <StackPanel Grid.Column="1" Margin="0,0,10,0"><TextBlock Style="{StaticResource Muted}" Text="Time left"/><TextBlock x:Name="TxtLeft" FontSize="18" FontWeight="Bold" Foreground="{DynamicResource AccentBrush}"/></StackPanel>
          <StackPanel Grid.Column="2" Margin="0,0,10,0"><TextBlock x:Name="LblCopied" Style="{StaticResource Muted}" Text="Files copied"/><TextBlock x:Name="TxtCopied" FontSize="18" FontWeight="Bold" Foreground="{DynamicResource OkBrush}" TextTrimming="CharacterEllipsis" ToolTip="{Binding Text, RelativeSource={RelativeSource Self}}"/></StackPanel>
          <StackPanel Grid.Column="3" Margin="0,0,10,0"><TextBlock x:Name="LblBytes" Style="{StaticResource Muted}" Text="Data copied"/><TextBlock x:Name="TxtBytes" FontSize="18" FontWeight="Bold" TextTrimming="CharacterEllipsis" ToolTip="{Binding Text, RelativeSource={RelativeSource Self}}"/></StackPanel>
          <StackPanel Grid.Column="4" Margin="0,0,10,0"><TextBlock Style="{StaticResource Muted}" Text="Speed"/><TextBlock x:Name="TxtSpeed" FontSize="18" FontWeight="Bold" ToolTip="Current speed over the last 10 seconds, measured from what Robocopy is writing (including files still in progress)"/></StackPanel>
          <StackPanel Grid.Column="5" Margin="0,0,10,0"><TextBlock x:Name="LblExtras" Style="{StaticResource Muted}" Text="Extras" ToolTip="Items that are in the destination but not in the source"/><TextBlock x:Name="TxtExtras" FontSize="18" FontWeight="Bold"/></StackPanel>
          <StackPanel Grid.Column="6" Margin="0,0,10,0"><TextBlock Style="{StaticResource Muted}" Text="Retries"/><TextBlock x:Name="TxtRetries" FontSize="18" FontWeight="Bold" Foreground="{DynamicResource WarnBrush}"/></StackPanel>
          <StackPanel Grid.Column="7" Margin="0,0,10,0"><TextBlock Style="{StaticResource Muted}" Text="Failed"/><TextBlock x:Name="TxtFailed" FontSize="18" FontWeight="Bold" Foreground="{DynamicResource DangerBrush}"/></StackPanel>
        </Grid>
        <TextBlock x:Name="TxtNote" Style="{StaticResource Muted}" Margin="0,8,0,0" TextWrapping="Wrap" Text=""/>
      </StackPanel>
    </Border>
    <Border Background="{DynamicResource ConsoleBrush}" CornerRadius="10">
      <DockPanel>
        <DockPanel DockPanel.Dock="Top" Margin="10,8">
          <TextBox x:Name="TxtFilter" DockPanel.Dock="Right" Width="220" ToolTip="Filter the output (e.g. ERROR)"/>
          <CheckBox x:Name="ChkErrorsOnly" DockPanel.Dock="Right" Content="Errors only" Foreground="{DynamicResource ConsoleTextBrush}" Margin="0,0,10,0"/>
          <TextBlock Text="Live output" Foreground="{DynamicResource ConsoleTextBrush}" FontWeight="SemiBold" VerticalAlignment="Center"/>
        </DockPanel>
        <ListBox x:Name="LstOut" Background="Transparent" BorderThickness="0" Foreground="{DynamicResource ConsoleTextBrush}" FontFamily="Cascadia Mono, Consolas" FontSize="12"
                 VirtualizingStackPanel.IsVirtualizing="True" VirtualizingStackPanel.VirtualizationMode="Recycling" ScrollViewer.HorizontalScrollBarVisibility="Auto"/>
      </DockPanel>
    </Border>
  </DockPanel>
</Window>
'@
#endregion

#region ===== XAML: destructive review =====
$script:RcsReviewXaml = @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Title="Review before running — RoboCopy Studio Pro" Width="900" Height="640" MinWidth="700" MinHeight="480"
        WindowStartupLocation="CenterOwner" FontFamily="Segoe UI Variable Text, Segoe UI" FontSize="13"
        Background="{DynamicResource BgBrush}" Foreground="{DynamicResource TextBrush}" UseLayoutRounding="True">
  <DockPanel Margin="16">
    <Border DockPanel.Dock="Top" Background="{DynamicResource DangerSoftBrush}" BorderBrush="{DynamicResource DangerBrush}" BorderThickness="1" CornerRadius="10" Padding="14" Margin="0,0,0,12">
      <StackPanel>
        <TextBlock x:Name="TxtHeadline" FontSize="18" FontWeight="Bold" TextWrapping="Wrap"/>
        <TextBlock x:Name="TxtExplain" TextWrapping="Wrap" Margin="0,6,0,0"/>
      </StackPanel>
    </Border>
    <UniformGrid DockPanel.Dock="Top" Columns="4" Margin="0,0,0,12">
      <Border Style="{StaticResource Card}" Margin="0,0,8,0"><StackPanel><TextBlock Style="{StaticResource Muted}" Text="Will copy"/><TextBlock x:Name="TxtWillCopy" FontSize="20" FontWeight="Bold"/></StackPanel></Border>
      <Border Style="{StaticResource Card}" Margin="0,0,8,0"><StackPanel><TextBlock Style="{StaticResource Muted}" Text="Will delete"/><TextBlock x:Name="TxtWillDelete" FontSize="20" FontWeight="Bold" Foreground="{DynamicResource DangerBrush}"/></StackPanel></Border>
      <Border Style="{StaticResource Card}" Margin="0,0,8,0"><StackPanel><TextBlock Style="{StaticResource Muted}" Text="Delete size"/><TextBlock x:Name="TxtDeleteSize" FontSize="20" FontWeight="Bold"/></StackPanel></Border>
      <Border Style="{StaticResource Card}"><StackPanel><TextBlock Style="{StaticResource Muted}" Text="Preview exit code"/><TextBlock x:Name="TxtExit" FontSize="20" FontWeight="Bold"/></StackPanel></Border>
    </UniformGrid>
    <Border DockPanel.Dock="Bottom" Style="{StaticResource Card}" Margin="0,12,0,0">
      <StackPanel>
        <CheckBox x:Name="ChkAck" Content="I reviewed this list and have a verified backup."/>
        <CheckBox x:Name="ChkRemember" IsChecked="True" Margin="0,4,12,0" Content="Don't ask again for this job: Start runs straight away unless far more would be deleted (changing the job's folders or options asks again)."/>
        <TextBlock x:Name="TxtTypeLabel" Style="{StaticResource Muted}" Margin="0,6,0,4"/>
        <DockPanel>
          <StackPanel DockPanel.Dock="Right" Orientation="Horizontal" Margin="8,0,0,0">
            <Button x:Name="BtnExportList" Content="Export list (CSV)" Margin="0,0,6,0"/>
            <Button x:Name="BtnBack" Content="Cancel" Margin="0,0,6,0" IsCancel="True"/>
            <Button x:Name="BtnGo" Content="Run" Background="{DynamicResource DangerBrush}" Foreground="White" BorderBrush="{DynamicResource DangerBrush}" IsEnabled="False" FontWeight="SemiBold"/>
          </StackPanel>
          <TextBox x:Name="TxtConfirm" FontFamily="Cascadia Mono, Consolas"/>
        </DockPanel>
      </StackPanel>
    </Border>
    <DataGrid x:Name="GridItems" RowHeight="26">
      <DataGrid.Columns>
        <DataGridTextColumn Header="Type" Binding="{Binding Kind}" Width="70"/>
        <DataGridTextColumn Header="Path" Binding="{Binding Path}" Width="*"/>
        <DataGridTextColumn Header="Size" Binding="{Binding SizeText}" Width="100"/>
      </DataGrid.Columns>
    </DataGrid>
  </DockPanel>
</Window>
'@
#endregion

#region ===== XAML: small input dialog (credentials, find/replace) =====
$script:RcsInputXaml = @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Title="RoboCopy Studio Pro" Width="440" SizeToContent="Height" ResizeMode="NoResize"
        WindowStartupLocation="CenterOwner" FontFamily="Segoe UI Variable Text, Segoe UI" FontSize="13"
        Background="{DynamicResource BgBrush}" Foreground="{DynamicResource TextBrush}">
  <StackPanel Margin="18">
    <TextBlock x:Name="TxtPrompt" FontWeight="SemiBold" FontSize="14" TextWrapping="Wrap" Margin="0,0,0,10"/>
    <Label x:Name="Lbl1"/><TextBox x:Name="Txt1" Margin="0,0,0,8"/>
    <Label x:Name="Lbl2"/><TextBox x:Name="Txt2" Margin="0,0,0,8"/>
    <Label x:Name="Lbl3"/><PasswordBox x:Name="Pwd3" Margin="0,0,0,8"/>
    <StackPanel Orientation="Horizontal" HorizontalAlignment="Right" Margin="0,6,0,0">
      <Button x:Name="BtnCancel" Content="Cancel" IsCancel="True" Margin="0,0,6,0"/>
      <Button x:Name="BtnOk" Style="{StaticResource Primary}" Content="OK" IsDefault="True"/>
    </StackPanel>
  </StackPanel>
</Window>
'@
#endregion

#region ===== Branding: icon, logo, splash, About =====
# The mark: a blue gradient tile with a back folder, a front folder and a copy arrow. Drawn in code so the
# single .ps1 needs no image files; rendered at any size and saved as a multi-size .ico for shortcuts.
function New-RcsMarkBitmap([int]$Size = 256) {
    Add-Type -AssemblyName PresentationCore, WindowsBase
    $M = [System.Windows.Media.Color]
    $dv = New-Object System.Windows.Media.DrawingVisual
    $dc = $dv.RenderOpen()
    $k = $Size / 256.0
    $dc.PushTransform((New-Object System.Windows.Media.ScaleTransform($k, $k)))
    # tile
    $bg = New-Object System.Windows.Media.LinearGradientBrush ($M::FromRgb(43, 140, 255)), ($M::FromRgb(10, 72, 160)), 55
    $dc.DrawRoundedRectangle($bg, $null, (New-Object System.Windows.Rect(8, 8, 240, 240)), 56, 56)
    # soft top sheen
    $sheen = New-Object System.Windows.Media.LinearGradientBrush ($M::FromArgb(56, 255, 255, 255)), ($M::FromArgb(0, 255, 255, 255)), 90
    $dc.DrawRoundedRectangle($sheen, $null, (New-Object System.Windows.Rect(8, 8, 240, 120)), 56, 56)
    $folder = 'M 0,14 Q 0,0 14,0 L 52,0 Q 58,0 62,5 L 72,18 L 128,18 Q 142,18 142,32 L 142,104 Q 142,118 128,118 L 14,118 Q 0,118 0,104 Z'
    # back folder (source)
    $g1 = [System.Windows.Media.Geometry]::Parse($folder).Clone(); $g1.Transform = New-Object System.Windows.Media.TranslateTransform(44, 52)
    $dc.DrawGeometry((New-Object System.Windows.Media.SolidColorBrush ($M::FromArgb(110, 255, 255, 255))), $null, $g1)
    # front folder (destination)
    $g2 = [System.Windows.Media.Geometry]::Parse($folder).Clone(); $g2.Transform = New-Object System.Windows.Media.TranslateTransform(72, 88)
    $shadow = [System.Windows.Media.Geometry]::Parse($folder).Clone(); $shadow.Transform = New-Object System.Windows.Media.TranslateTransform(72, 94)
    $dc.DrawGeometry((New-Object System.Windows.Media.SolidColorBrush ($M::FromArgb(60, 0, 30, 80))), $null, $shadow)
    $dc.DrawGeometry([System.Windows.Media.Brushes]::White, $null, $g2)
    # copy arrow on the front folder
    $pen = New-Object System.Windows.Media.Pen ((New-Object System.Windows.Media.SolidColorBrush ($M::FromRgb(15, 108, 189)))), 15
    $pen.StartLineCap = 'Round'; $pen.EndLineCap = 'Round'; $pen.LineJoin = 'Round'
    $dc.DrawGeometry($null, $pen, [System.Windows.Media.Geometry]::Parse('M 106,150 L 170,150 M 148,128 L 172,150 L 148,172'))
    $dc.Pop()
    $dc.Close()
    $bmp = New-Object System.Windows.Media.Imaging.RenderTargetBitmap $Size, $Size, 96, 96, ([System.Windows.Media.PixelFormats]::Pbgra32)
    $bmp.Render($dv)
    $bmp.Freeze()
    return $bmp
}

function Get-RcsAppIcon {
    if (-not $script:RcsMark256) { $script:RcsMark256 = New-RcsMarkBitmap 256 }
    return [System.Windows.Media.Imaging.BitmapFrame]::Create($script:RcsMark256)
}

# Multi-size .ico (PNG-compressed entries, supported since Windows Vista) for desktop / Start shortcuts.
function Save-RcsIconFile([string]$Path) {
    $sizes = 16, 24, 32, 48, 64, 128, 256
    $pngs = foreach ($s in $sizes) {
        $enc = New-Object System.Windows.Media.Imaging.PngBitmapEncoder
        $enc.Frames.Add([System.Windows.Media.Imaging.BitmapFrame]::Create((New-RcsMarkBitmap $s)))
        $ms = New-Object IO.MemoryStream; $enc.Save($ms); , $ms.ToArray()
    }
    $fs = [IO.File]::Create($Path)
    try {
        $bw = New-Object IO.BinaryWriter $fs
        $bw.Write([uint16]0); $bw.Write([uint16]1); $bw.Write([uint16]$sizes.Count)
        $offset = 6 + 16 * $sizes.Count
        for ($i = 0; $i -lt $sizes.Count; $i++) {
            $s = $sizes[$i]; $b = [byte]($s % 256)
            $bw.Write($b); $bw.Write($b); $bw.Write([byte]0); $bw.Write([byte]0)
            $bw.Write([uint16]1); $bw.Write([uint16]32); $bw.Write([uint32]$pngs[$i].Length); $bw.Write([uint32]$offset)
            $offset += $pngs[$i].Length
        }
        foreach ($p in $pngs) { $bw.Write($p) }
        $bw.Flush()
    } finally { $fs.Dispose() }
}

# Desktop shortcut with the app's icon. Starts hidden (the app also hides its own console).
function New-RcsDesktopShortcut {
    $ico = Join-Path $script:DataDir 'RoboCopyStudioPro.ico'
    Save-RcsIconFile $ico
    $lnk = Join-Path ([Environment]::GetFolderPath('Desktop')) 'RoboCopy Studio Pro.lnk'
    $sh = New-Object -ComObject WScript.Shell
    $sc = $sh.CreateShortcut($lnk)
    $l = Get-RcsHiddenLaunch
    $sc.TargetPath = $l.File
    $sc.Arguments = $l.Args
    $sc.WorkingDirectory = Split-Path -Parent (Get-RcsScriptPath)
    $sc.IconLocation = "$ico,0"
    $sc.WindowStyle = 7
    $sc.Description = "$script:AppName — portable Robocopy GUI"
    $sc.Save()
    [void][Runtime.InteropServices.Marshal]::ReleaseComObject($sh)
    return $lnk
}

# Command that starts this app with no console window at all. conhost --headless (Windows 10 1809+ / 11) runs
# PowerShell without ever drawing a window; older systems fall back to -WindowStyle Hidden (a brief flash).
function Get-RcsHiddenLaunch([switch]$ForRestart) {
    # -ForRestart: the relaunch that asks for administrator rights (marked so it never asks again).
    # Started from the portable exe: go through it, so Windows' prompt shows RoboCopy Studio Pro.
    if ($env:RCS_LAUNCHER -and (Test-Path -LiteralPath $env:RCS_LAUNCHER)) { return [pscustomobject]@{ File = $env:RCS_LAUNCHER; Args = $(if ($ForRestart) { '--elevated' } else { '' }) } }
    $ps = (Get-Process -Id $PID).Path
    if ($ps -notmatch '(?i)(powershell|pwsh)\.exe$') { $ps = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe' }
    $psArgs = '-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File "' + (Get-RcsScriptPath) + '" -DataDir "' + $script:DataDir + '"' + $(if ($ForRestart) { ' -Elevated' } else { '' })   # same data folder (the portable exe keeps it beside the exe)
    $conhost = Join-Path $env:SystemRoot 'System32\conhost.exe'
    $build = [Environment]::OSVersion.Version.Build
    if ((Test-Path -LiteralPath $conhost) -and $build -ge 17763) {
        return [pscustomobject]@{ File = $conhost; Args = '--headless "' + $ps + '" ' + $psArgs }
    }
    return [pscustomobject]@{ File = $ps; Args = $psArgs }
}

# Relaunch this same script elevated (UAC prompt), then close this copy. No launcher files needed.
function Restart-RcsAsAdmin {
    if (@($script:Runs.Values | Where-Object { -not $_.Finalized }).Count) {
        Show-RcsToast 'Jobs are running. Stop them or let them finish before restarting as administrator.' 'Warn'; return
    }
    $l = Get-RcsHiddenLaunch -ForRestart
    try { Start-Process -FilePath $l.File -ArgumentList $l.Args -Verb RunAs -WindowStyle Hidden | Out-Null }
    catch { Show-RcsToast 'Restart as administrator was cancelled.'; return }
    $script:Main.Close()
}

$script:RcsSplashXaml = @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Title="RoboCopy Studio Pro" Width="560" Height="320" WindowStyle="None" AllowsTransparency="True" Background="Transparent"
        ResizeMode="NoResize" WindowStartupLocation="CenterScreen" ShowInTaskbar="False" Topmost="True" FontFamily="Segoe UI Variable Text, Segoe UI">
  <Border CornerRadius="16" Margin="14">
    <Border.Background>
      <LinearGradientBrush StartPoint="0,0" EndPoint="1,1">
        <GradientStop Color="#0B1B33" Offset="0"/><GradientStop Color="#0F2F5C" Offset="0.6"/><GradientStop Color="#124A8C" Offset="1"/>
      </LinearGradientBrush>
    </Border.Background>
    <Border.Effect><DropShadowEffect BlurRadius="24" ShadowDepth="4" Opacity="0.45"/></Border.Effect>
    <Grid Margin="34,30">
      <Grid.RowDefinitions><RowDefinition Height="*"/><RowDefinition Height="Auto"/></Grid.RowDefinitions>
      <StackPanel Orientation="Horizontal" VerticalAlignment="Center">
        <Image x:Name="ImgMark" Width="92" Height="92" RenderOptions.BitmapScalingMode="HighQuality"/>
        <StackPanel Margin="22,0,0,0" VerticalAlignment="Center">
          <TextBlock Foreground="White" FontSize="30" FontWeight="Bold"><Run Text="RoboCopy Studio"/><Run Text=" Pro" Foreground="#6FB4FF"/></TextBlock>
          <TextBlock Foreground="#A9C2E6" FontSize="14" Margin="0,4,0,0" Text="Robust file copy, made clear."/>
          <TextBlock x:Name="TxtVer" Foreground="#7F9CC6" FontSize="12" Margin="0,14,0,0"/>
        </StackPanel>
      </StackPanel>
      <StackPanel Grid.Row="1">
        <TextBlock x:Name="TxtStatus" Foreground="#A9C2E6" FontSize="12" Text="Starting…" Margin="0,0,0,8"/>
        <ProgressBar IsIndeterminate="True" Height="3" Background="#22FFFFFF" Foreground="#6FB4FF" BorderThickness="0"/>
      </StackPanel>
    </Grid>
  </Border>
</Window>
'@

function Show-RcsSplash {
    try {
        $s = [Windows.Markup.XamlReader]::Parse($script:RcsSplashXaml)
        $s.FindName('ImgMark').Source = (Get-RcsAppIcon)
        $s.FindName('TxtVer').Text = "Version $(Get-RcsVersionText)  ·  portable  ·  PowerShell $($PSVersionTable.PSVersion.Major).$($PSVersionTable.PSVersion.Minor)"
        $s.Show()
        $script:Splash = $s
        Update-RcsSplash 'Loading jobs and settings…'
    } catch { $script:Splash = $null }
}
function Update-RcsSplash([string]$Text) {
    if (-not $script:Splash) { return }
    $script:Splash.FindName('TxtStatus').Text = $Text
    # let WPF paint the splash before the next slow step
    $script:Splash.Dispatcher.Invoke([Action]{}, [System.Windows.Threading.DispatcherPriority]::Background)
}
function Close-RcsSplash {
    if ($script:Splash) { try { $script:Splash.Close() } catch {}; $script:Splash = $null }
}

$script:RcsAboutXaml = @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Title="About RoboCopy Studio Pro" Width="600" SizeToContent="Height" ResizeMode="NoResize"
        WindowStartupLocation="CenterOwner" FontFamily="Segoe UI Variable Text, Segoe UI" FontSize="13"
        Background="{DynamicResource BgBrush}" Foreground="{DynamicResource TextBrush}" UseLayoutRounding="True">
  <StackPanel>
    <Border CornerRadius="0" Padding="28,24">
      <Border.Background>
        <LinearGradientBrush StartPoint="0,0" EndPoint="1,1">
          <GradientStop Color="#0B1B33" Offset="0"/><GradientStop Color="#0F2F5C" Offset="0.6"/><GradientStop Color="#124A8C" Offset="1"/>
        </LinearGradientBrush>
      </Border.Background>
      <StackPanel Orientation="Horizontal">
        <Image x:Name="ImgMark" Width="72" Height="72" RenderOptions.BitmapScalingMode="HighQuality"/>
        <StackPanel Margin="18,0,0,0" VerticalAlignment="Center">
          <TextBlock Foreground="White" FontSize="24" FontWeight="Bold"><Run Text="RoboCopy Studio"/><Run Text=" Pro" Foreground="#6FB4FF"/></TextBlock>
          <TextBlock Foreground="#A9C2E6" Margin="0,3,0,0" Text="Robust file copy, made clear."/>
          <TextBlock x:Name="TxtVer" Foreground="#7F9CC6" FontSize="12" Margin="0,8,0,0"/>
        </StackPanel>
      </StackPanel>
    </Border>
    <Grid Margin="28,18,28,6">
      <Grid.ColumnDefinitions><ColumnDefinition Width="130"/><ColumnDefinition/></Grid.ColumnDefinitions>
      <Grid.RowDefinitions><RowDefinition/><RowDefinition/><RowDefinition/><RowDefinition/><RowDefinition/></Grid.RowDefinitions>
      <TextBlock Grid.Row="0" Style="{StaticResource Muted}" FontSize="13" Text="PowerShell" Margin="0,3"/>
      <TextBlock Grid.Row="0" Grid.Column="1" x:Name="TxtPs" Margin="0,3"/>
      <TextBlock Grid.Row="1" Style="{StaticResource Muted}" FontSize="13" Text="Robocopy" Margin="0,3"/>
      <TextBlock Grid.Row="1" Grid.Column="1" x:Name="TxtRc" Margin="0,3"/>
      <TextBlock Grid.Row="2" Style="{StaticResource Muted}" FontSize="13" Text="Computer / user" Margin="0,3"/>
      <TextBlock Grid.Row="2" Grid.Column="1" x:Name="TxtWho" Margin="0,3"/>
      <TextBlock Grid.Row="3" Style="{StaticResource Muted}" FontSize="13" Text="App file" Margin="0,3"/>
      <TextBlock Grid.Row="3" Grid.Column="1" x:Name="TxtApp" FontFamily="Cascadia Mono, Consolas" FontSize="12" TextWrapping="Wrap" Margin="0,3"/>
      <TextBlock Grid.Row="4" Style="{StaticResource Muted}" FontSize="13" Text="Data folder" Margin="0,3"/>
      <TextBlock Grid.Row="4" Grid.Column="1" x:Name="TxtData" FontFamily="Cascadia Mono, Consolas" FontSize="12" TextWrapping="Wrap" Margin="0,3"/>
    </Grid>
    <TextBlock Margin="28,8,28,0" Style="{StaticResource Muted}" TextWrapping="Wrap"
               Text="Portable: no installer, service or registry. A front end for Microsoft Robocopy; Robocopy is not a backup and can't undo deletions."/>
    <StackPanel Margin="28,16,28,22">
      <WrapPanel>
        <Button x:Name="BtnCheckUpdates" Style="{StaticResource Outline}" Content="Check for updates" Margin="0,0,8,8"/>
        <Button x:Name="BtnShortcut" Content="Create desktop shortcut" Margin="0,0,8,8"/>
        <Button x:Name="BtnData" Content="Open data folder" Margin="0,0,8,8"/>
        <Button x:Name="BtnElevate" Content="Restart as administrator" Margin="0,0,0,8" ToolTip="Needed to create scheduled jobs and for open-file (VSS) copies"/>
      </WrapPanel>
      <Button x:Name="BtnClose" HorizontalAlignment="Right" Width="100" Margin="0,4,0,0" Style="{StaticResource Primary}" Content="Close" IsCancel="True" IsDefault="True"/>
    </StackPanel>
  </StackPanel>
</Window>
'@

function Show-RcsAbout {
    $w = New-RcsWindow $script:RcsAboutXaml
    $w.Owner = $script:Main
    $w.FindName('ImgMark').Source = (Get-RcsAppIcon)
    $w.FindName('TxtVer').Text = "Version $(Get-RcsVersionText)  ·  portable"
    $w.FindName('TxtPs').Text = "$($PSVersionTable.PSVersion) ($($PSVersionTable.PSEdition))"
    $caps = Get-RcsCapabilities
    $w.FindName('TxtRc').Text = $(if ($caps.Found) { "$($caps.Version)" + $(if ($caps.Compress) { '  ·  SMB compression available' } else { '' }) } else { 'not found' })
    $w.FindName('TxtWho').Text = "$env:COMPUTERNAME  ·  $([Environment]::UserDomainName)\$([Environment]::UserName)" + $(if (Test-RcsIsAdmin) { '  (administrator)' } else { '' })
    $w.FindName('TxtApp').Text = (Get-RcsScriptPath)
    $w.FindName('TxtData').Text = $script:DataDir
    $w.FindName('BtnData').Add_Click({ Start-Process explorer.exe -ArgumentList ('"' + $script:DataDir + '"') })
    $w.FindName('BtnCheckUpdates').Add_Click({ ([System.Windows.Window]::GetWindow($this)).Close(); Show-RcsToast 'Checking GitHub for a new version…'; Start-RcsUpdateCheck $true })
    $w.FindName('BtnShortcut').Add_Click({ Invoke-RcsUi { $p = New-RcsDesktopShortcut; Show-RcsToast "Desktop shortcut created: $p" 'Ok' } })
    if (Test-RcsIsAdmin) { $w.FindName('BtnElevate').Visibility = 'Collapsed' }
    $w.FindName('BtnElevate').Add_Click({ ([System.Windows.Window]::GetWindow($this)).Close(); Restart-RcsAsAdmin })
    $w.FindName('BtnClose').Add_Click({ ([System.Windows.Window]::GetWindow($this)).Close() })
    [void]$w.ShowDialog()
}
#endregion

#region ===== Updates: check GitHub, show what's new, download, swap and restart =====
# The check reads the public release list of the GitHub repository (nothing about the user or their jobs is sent).
# It runs in the background, so the window never waits on it, and a failure (offline, blocked) stays silent
# unless the user asked. Install downloads the same kind of file that is running (the portable exe or the .ps1),
# checks it, swaps it in (the old one kept as .old until the new version has started), and restarts.
$script:RcsRepo = 'mzemaita/RoboCopy-Studio-Pro'

# For testing only: a file "update-feed.txt" in the data folder can point the check at another release list
# (for example a file:// URL). Normal use never has this file.
function Get-RcsUpdateFeedUrl {
    try {
        $f = Join-Path $script:DataDir 'update-feed.txt'
        if (Test-Path -LiteralPath $f) { $u = ([string](Get-Content -LiteralPath $f -TotalCount 1)).Trim(); if ($u) { return $u } }
    } catch {}
    return "https://api.github.com/repos/$script:RcsRepo/releases?per_page=30"
}

function ConvertTo-RcsVersion([string]$Text) {
    $t = ([string]$Text).Trim() -replace '^[vV]', ''
    if ($t -match '^(\d+(\.\d+){1,3})') { try { return [version]$Matches[1] } catch {} }
    return $null
}

# What to replace: the portable exe when started from it, otherwise this script.
function Get-RcsUpdateTarget {
    if ($env:RCS_LAUNCHER -and (Test-Path -LiteralPath $env:RCS_LAUNCHER)) {
        return [pscustomobject]@{ Kind = 'exe'; Path = $env:RCS_LAUNCHER; Asset = 'RoboCopyStudioPro.exe' }
    }
    return [pscustomobject]@{ Kind = 'ps1'; Path = (Get-RcsScriptPath); Asset = 'RoboCopyStudioPro.ps1' }
}

# Picks the newest published release that is newer than Current and has the file we need; collects the notes of
# every release newer than Current, newest first. Returns $null when there's nothing newer.
function Select-RcsUpdate($Releases, [string]$Current, [string]$AssetName, [switch]$RequireGitHub) {
    $cur = ConvertTo-RcsVersion $Current
    if (-not $cur) { return $null }
    $newer = @(@($Releases) | Where-Object { $_ -and -not $_.draft -and -not $_.prerelease } |
        ForEach-Object { $v = ConvertTo-RcsVersion ([string]$_.tag_name); if ($v -and $v -gt $cur) { [pscustomobject]@{ V = $v; R = $_ } } } |
        Sort-Object V -Descending)
    if (-not $newer.Count) { return $null }
    $pick = $null; $asset = $null
    foreach ($n in $newer) {
        $a = @($n.R.assets) | Where-Object { [string]$_.name -eq $AssetName } | Select-Object -First 1
        if ($a) { $pick = $n; $asset = $a; break }
    }
    if (-not $pick) { return $null }
    $notes = foreach ($n in $newer) {
        if ($n.V -gt $pick.V) { continue }
        $d = ''; try { $d = ([datetime]$n.R.published_at).ToLocalTime().ToString('MMM d, yyyy') } catch {}
        [pscustomobject]@{ Version = $n.V.ToString(); Date = $d; Body = (ConvertFrom-RcsReleaseMarkdown ([string]$n.R.body)) }
    }
    $digest = ''
    if ($asset.PSObject.Properties['digest'] -and ([string]$asset.digest) -match '^sha256:([0-9a-fA-F]{64})$') { $digest = $Matches[1].ToLower() }
    if ($RequireGitHub) {   # the real feed: the file must come from GitHub and have a checksum to compare with
        $u = $null; try { $u = [uri][string]$asset.browser_download_url } catch {}
        if (-not $digest -or -not $u -or $u.Scheme -ne 'https' -or $u.Host -notmatch '^(github\.com|([a-z0-9-]+\.)?githubusercontent\.com)$') { return $null }
    }
    return [pscustomobject]@{
        Version = $pick.V.ToString(); Tag = [string]$pick.R.tag_name; Url = [string]$pick.R.html_url
        Date = (@($notes)[0]).Date; Notes = @($notes)
        AssetName = $AssetName; AssetUrl = [string]$asset.browser_download_url; AssetSize = [long]$asset.size; AssetSha256 = $digest
    }
}

# Release notes are Markdown; show them as plain text.
function ConvertFrom-RcsReleaseMarkdown([string]$Text) {
    $lines = foreach ($l in (([string]$Text) -replace "`r", '') -split "`n") {
        $x = $l -replace '\*\*', '' -replace '`', '' -replace '(?<![\w*])\*([^*\n]+)\*', '$1'
        $x = $x -replace '\[([^\]]+)\]\([^)]+\)', '$1'
        if ($x -match '^\s*#+\s*(.+)$') { $x = $Matches[1].Trim() }
        elseif ($x -match '^(\s*)[-*]\s+(.*)$') { $x = $Matches[1] + '•  ' + $Matches[2] }
        $x
    }
    return (($lines -join "`n") -replace "`n{3,}", "`n`n").Trim()
}

# Runs in a background runspace: fetch text from a URL, or download it to a file. WebClient handles https and file://
# and uses the system proxy with the user's own sign-in.
$script:RcsWebBlock = {
    param([string]$Url, [string]$OutFile)
    try { [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12 } catch {}
    $wc = New-Object System.Net.WebClient
    try {
        $wc.Headers['User-Agent'] = 'RoboCopyStudioPro-UpdateCheck'
        if ($Url -match '^https://api\.github\.com/') { $wc.Headers['Accept'] = 'application/vnd.github+json' }
        try { if ($wc.Proxy) { $wc.Proxy.Credentials = [Net.CredentialCache]::DefaultNetworkCredentials } } catch {}
        $wc.Encoding = [Text.Encoding]::UTF8
        if ($OutFile) { $wc.DownloadFile($Url, $OutFile); return @{ Ok = $true } }
        return @{ Ok = $true; Text = $wc.DownloadString($Url) }
    } catch {
        $m = $_.Exception.Message; if ($_.Exception.InnerException) { $m = $_.Exception.InnerException.Message }
        return @{ Ok = $false; Error = $m }
    } finally { $wc.Dispose() }
}

function Start-RcsBackgroundWeb([string]$Url, [string]$OutFile = '') {
    $ps = [powershell]::Create()
    [void]$ps.AddScript($script:RcsWebBlock).AddArgument($Url).AddArgument($OutFile)
    return [pscustomobject]@{ PS = $ps; Handle = $ps.BeginInvoke(); OutFile = $OutFile }
}
function Receive-RcsBackgroundWeb($Job) {
    try { $r = @($Job.PS.EndInvoke($Job.Handle)) | Select-Object -Last 1 } catch { $r = @{ Ok = $false; Error = $_.Exception.Message } }
    finally { try { $Job.PS.Dispose() } catch {} }
    if (-not $r) { $r = @{ Ok = $false; Error = 'No answer.' } }
    return $r
}

# Starts a check. Manual (About > Check for updates): always opens the result, even "up to date" or an error.
function Start-RcsUpdateCheck([bool]$Manual = $false) {
    if ($script:RcsUpdateCheck) { if ($Manual) { $script:RcsUpdateCheck.Manual = $true }; return }   # one already running: it answers
    $script:RcsUpdateCheck = [pscustomobject]@{ Job = (Start-RcsBackgroundWeb (Get-RcsUpdateFeedUrl)); Manual = $Manual }
    if (-not $script:RcsUpdateTimer) {
        $script:RcsUpdateTimer = New-Object System.Windows.Threading.DispatcherTimer
        $script:RcsUpdateTimer.Interval = [TimeSpan]::FromMilliseconds(400)
        $script:RcsUpdateTimer.Add_Tick({ try { Complete-RcsUpdateCheck } catch { $script:RcsUpdateCheck = $null; $script:RcsUpdateTimer.Stop() } })
    }
    $script:RcsUpdateTimer.Start()
}

function Complete-RcsUpdateCheck {
    $c = $script:RcsUpdateCheck
    if (-not $c) { $script:RcsUpdateTimer.Stop(); return }
    if (-not $c.Job.Handle.IsCompleted) { return }
    $script:RcsUpdateTimer.Stop(); $script:RcsUpdateCheck = $null
    $r = Receive-RcsBackgroundWeb $c.Job
    if (-not $r.Ok) { if ($c.Manual) { Show-RcsToast "Couldn't check for updates: $($r.Error)" 'Warn' }; return }
    $info = $null
    $official = ((Get-RcsUpdateFeedUrl) -like 'https://api.github.com/*')
    try { $info = Select-RcsUpdate ($r.Text | ConvertFrom-Json) $script:AppVersion (Get-RcsUpdateTarget).Asset -RequireGitHub:$official }
    catch { if ($c.Manual) { Show-RcsToast "Couldn't read the release list: $($_.Exception.Message)" 'Warn' }; return }
    $script:RcsUpdateInfo = $info
    if (-not $info) {
        if ($script:M -and $script:M['BtnUpdate']) { $script:M.BtnUpdate.Visibility = 'Collapsed' }
        if ($c.Manual) { Show-RcsToast "You're on the latest version ($script:AppVersion)." 'Ok' }
        return
    }
    $skipped = ([string]$script:Settings.SkipVersion -eq $info.Version)
    if ($c.Manual) { Show-RcsUpdateDialog; return }
    if ($skipped) { return }
    $script:M.TxtUpdateBtn.Text = "Update available: $($info.Version)"
    $script:M.BtnUpdate.Visibility = 'Visible'
    Show-RcsToast "Version $($info.Version) is available (you have $script:AppVersion). Click Update available at the top to see what's new." 'Info' 8
}

$script:RcsUpdateXaml = @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Title="Update available — RoboCopy Studio Pro" Width="720" Height="640" MinWidth="560" MinHeight="460"
        WindowStartupLocation="CenterOwner" ResizeMode="CanResizeWithGrip" ShowInTaskbar="False">
  <DockPanel Margin="22">
    <DockPanel DockPanel.Dock="Top" Margin="0,0,0,14">
      <Border Width="44" Height="44" CornerRadius="10" Background="{DynamicResource AccentSoftBrush}" Margin="0,0,14,0" VerticalAlignment="Top">
        <Viewbox Width="24" Height="24"><Canvas Width="24" Height="24">
          <Path Data="M 12,4 L 12,15 M 7,10 L 12,15 L 17,10 M 5,20 L 19,20" Stroke="{DynamicResource AccentBrush}" StrokeThickness="2.2" StrokeStartLineCap="Round" StrokeEndLineCap="Round" StrokeLineJoin="Round"/>
        </Canvas></Viewbox>
      </Border>
      <StackPanel>
        <TextBlock x:Name="TxtUpTitle" FontSize="19" FontWeight="Bold" TextWrapping="Wrap" Text="A new version of RoboCopy Studio Pro is available"/>
        <TextBlock x:Name="TxtUpVersions" Style="{StaticResource Muted}" FontSize="13" Margin="0,2,0,0" TextWrapping="Wrap"/>
      </StackPanel>
    </DockPanel>
    <DockPanel DockPanel.Dock="Bottom" Margin="0,14,0,0">
      <Button x:Name="BtnUpSkip" DockPanel.Dock="Left" Content="Skip this version"/>
      <StackPanel DockPanel.Dock="Right" Orientation="Horizontal" HorizontalAlignment="Right">
        <Button x:Name="BtnUpLater" Content="Later" MinWidth="90" Margin="0,0,8,0" IsCancel="True"/>
        <Button x:Name="BtnUpInstall" Style="{StaticResource Primary}" Content="Download and install" MinWidth="170"/>
      </StackPanel>
      <Border/>
    </DockPanel>
    <Border DockPanel.Dock="Bottom" Style="{StaticResource Card}" Margin="0,12,0,0">
      <StackPanel>
        <StackPanel x:Name="PanelUpAbout">
          <TextBlock FontWeight="SemiBold" Text="What Download and install does"/>
          <TextBlock x:Name="TxtUpWhat" Style="{StaticResource Muted}" FontSize="13" TextWrapping="Wrap" Margin="0,3,0,0"/>
        </StackPanel>
        <StackPanel x:Name="PanelUpProgress" Visibility="Collapsed">
          <ProgressBar x:Name="PbUp" Minimum="0" Maximum="100" Margin="0,2,0,10"/>
          <TextBlock x:Name="TxtUpStep1" Margin="0,2"/>
          <TextBlock x:Name="TxtUpStep2" Margin="0,2"/>
          <TextBlock x:Name="TxtUpStep3" Margin="0,2"/>
          <TextBlock x:Name="TxtUpStep4" Margin="0,2"/>
        </StackPanel>
        <TextBlock x:Name="TxtUpError" Visibility="Collapsed" Foreground="{DynamicResource DangerBrush}" TextWrapping="Wrap" Margin="0,8,0,0"/>
      </StackPanel>
    </Border>
    <Border Style="{StaticResource Card}" Padding="0">
      <DockPanel>
        <DockPanel DockPanel.Dock="Top" Margin="16,10,16,10">
          <TextBlock x:Name="LnkUpGitHub" DockPanel.Dock="Right" VerticalAlignment="Center" FontSize="12" Cursor="Hand" Foreground="{DynamicResource AccentBrush}" TextDecorations="Underline" Text="View on GitHub"/>
          <TextBlock FontWeight="SemiBold" FontSize="14" Text="What's new"/>
        </DockPanel>
        <Border DockPanel.Dock="Top" Height="1" Background="{DynamicResource LineBrush}"/>
        <ScrollViewer VerticalScrollBarVisibility="Auto" Padding="16,10,16,12">
          <ItemsControl x:Name="ListUpNotes">
            <ItemsControl.ItemTemplate>
              <DataTemplate>
                <StackPanel Margin="0,0,0,14">
                  <TextBlock FontWeight="Bold" Foreground="{DynamicResource AccentBrush}" Text="{Binding Heading}"/>
                  <TextBlock Text="{Binding Body}" TextWrapping="Wrap" Margin="0,4,0,0" LineHeight="19"/>
                </StackPanel>
              </DataTemplate>
            </ItemsControl.ItemTemplate>
          </ItemsControl>
        </ScrollViewer>
      </DockPanel>
    </Border>
  </DockPanel>
</Window>
'@

function Show-RcsUpdateDialog {
    $info = $script:RcsUpdateInfo
    if (-not $info -or $script:RcsInstallBusy) { return }
    $w = New-RcsWindow $script:RcsUpdateXaml
    $w.Owner = $script:Main
    $w.Add_Closing({ param($s, $e) if ($script:RcsInstallBusy) { $e.Cancel = $true } })   # not while it's downloading or swapping
    $w.FindName('TxtUpVersions').Text = "You have $script:AppVersion  →  latest is $($info.Version)" + $(if ($info.Date) { " (released $($info.Date))" } else { '' })
    $w.FindName('ListUpNotes').ItemsSource = @($info.Notes | ForEach-Object { [pscustomobject]@{ Heading = "$($_.Version)" + $(if ($_.Date) { "  ·  $($_.Date)" } else { '' }); Body = $(if ($_.Body) { $_.Body } else { 'No notes for this version.' }) } })
    $size = $(if ($info.AssetSize -gt 0) { " ($(Format-RcsBytes $info.AssetSize))" } else { '' })
    $w.FindName('TxtUpWhat').Text = "Downloads $($info.AssetName)$size from the GitHub release, checks it, replaces the one you're running, closes this window and opens the new version. Your jobs, settings and history stay as they are; scheduled jobs use the new version from their next run."
    $w.FindName('LnkUpGitHub').Add_MouseLeftButtonUp({ if ($script:RcsUpdateInfo.Url) { Start-Process $script:RcsUpdateInfo.Url } })
    $w.FindName('BtnUpSkip').Add_Click({
        $script:Settings.SkipVersion = $script:RcsUpdateInfo.Version; Save-RcsSettings
        $script:M.BtnUpdate.Visibility = 'Collapsed'
        Show-RcsToast "Skipped $($script:RcsUpdateInfo.Version). You'll be told when a newer version comes out." 'Ok'
        ([System.Windows.Window]::GetWindow($this)).Close()
    })
    $w.FindName('BtnUpLater').Add_Click({ ([System.Windows.Window]::GetWindow($this)).Close() })
    $w.FindName('BtnUpInstall').Add_Click({ Install-RcsUpdate ([System.Windows.Window]::GetWindow($this)) })
    [void]$w.ShowDialog()
}

function Set-RcsUpdateStep($W, [int]$N, [string]$State, [string]$Text) {
    $g = switch ($State) { 'done' { '✓  ' } 'now' { '●  ' } 'fail' { '✕  ' } default { '○  ' } }
    $tb = $W.FindName("TxtUpStep$N"); $tb.Text = $g + $Text
    $tb.FontWeight = $(if ($State -eq 'now') { 'SemiBold' } else { 'Normal' })
    $key = switch ($State) { 'done' { 'OkBrush' } 'fail' { 'DangerBrush' } 'now' { 'TextBrush' } default { 'MutedBrush' } }
    $b = $W.TryFindResource($key); if ($b) { $tb.Foreground = $b }
}

function Stop-RcsUpdateInstall($W, [string]$Why) {
    $script:RcsInstallBusy = $false
    $e = $W.FindName('TxtUpError'); $e.Text = $Why; $e.Visibility = 'Visible'
    foreach ($n in 'BtnUpInstall', 'BtnUpLater', 'BtnUpSkip') { $W.FindName($n).IsEnabled = $true }
    $W.FindName('BtnUpInstall').Content = 'Try again'
}

# Step 1 (download) runs in the background; a timer shows progress and moves on when it's done.
function Install-RcsUpdate($W) {
    $info = $script:RcsUpdateInfo
    if (@($script:Runs.Values | Where-Object { -not $_.Finalized }).Count) {
        Stop-RcsUpdateInstall $W 'Jobs are running in this window. Let them finish or stop them, then click Download and install again.'; return
    }
    $t = Get-RcsUpdateTarget
    $dir = Split-Path -Parent $t.Path
    if (-not (Test-RcsWritable $dir)) {
        Stop-RcsUpdateInstall $W "Can't write to $dir, so the update can't be installed here. Download $($info.AssetName) from the release page (View on GitHub) and replace the file yourself, or start the app as administrator."; return
    }
    if ($script:RcsInstallBusy) { return }
    $script:RcsInstallBusy = $true
    foreach ($n in 'BtnUpInstall', 'BtnUpLater', 'BtnUpSkip') { $W.FindName($n).IsEnabled = $false }
    $W.FindName('TxtUpError').Visibility = 'Collapsed'
    $W.FindName('PanelUpAbout').Visibility = 'Collapsed'; $W.FindName('PanelUpProgress').Visibility = 'Visible'
    $W.Title = "Installing $($info.Version) — RoboCopy Studio Pro"
    Set-RcsUpdateStep $W 1 'now' "Downloading $($info.AssetName)…"
    Set-RcsUpdateStep $W 2 'todo' 'Check the file'
    Set-RcsUpdateStep $W 3 'todo' 'Replace the old file'
    Set-RcsUpdateStep $W 4 'todo' 'Restart with the new version'
    $tmp = $t.Path + '.download'
    Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue
    $script:RcsInstall = [pscustomobject]@{ W = $W; Target = $t; Tmp = $tmp; Job = (Start-RcsBackgroundWeb $info.AssetUrl $tmp) }
    $timer = New-Object System.Windows.Threading.DispatcherTimer
    $timer.Interval = [TimeSpan]::FromMilliseconds(250)
    $timer.Add_Tick({
        $i = $script:RcsInstall
        try {
            $len = 0; try { $len = (Get-Item -LiteralPath $i.Tmp -ErrorAction Stop).Length } catch {}
            if ($script:RcsUpdateInfo.AssetSize -gt 0) { $i.W.FindName('PbUp').Value = [math]::Min(60, 60 * $len / $script:RcsUpdateInfo.AssetSize) }
            if (-not $i.Job.Handle.IsCompleted) { return }
            $this.Stop()
            Complete-RcsUpdateInstall
        } catch { $this.Stop(); Stop-RcsUpdateInstall $i.W "The update failed: $($_.Exception.Message)" }
    })
    $timer.Start()
}

# Checks a downloaded file before it's used: size and SHA-256 from GitHub when known, and the version it claims.
function Test-RcsUpdateFile([string]$Path, $Info, [string]$Kind) {
    if (-not (Test-Path -LiteralPath $Path)) { return 'the download is missing' }
    $len = (Get-Item -LiteralPath $Path).Length
    if ($len -lt 50KB) { return "the download is too small ($len bytes)" }
    if ($Info.AssetSize -gt 0 -and $len -ne $Info.AssetSize) { return "the download is $len bytes, GitHub lists $($Info.AssetSize)" }
    if ($Info.AssetSha256) {
        $h = (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash.ToLower()
        if ($h -ne $Info.AssetSha256) { return "its SHA-256 doesn't match GitHub's" }
    }
    if ($Kind -eq 'exe') {
        $fv = [Diagnostics.FileVersionInfo]::GetVersionInfo($Path)
        $v = ConvertTo-RcsVersion ([string]$fv.ProductVersion)
        if (-not $v -or $v -ne (ConvertTo-RcsVersion $Info.Version)) { return "it says it's version '$($fv.ProductVersion)', not $($Info.Version)" }
    } else {
        $head = [IO.File]::ReadAllText($Path)
        if ($head -notmatch "\`$script:AppVersion\s*=\s*'$([regex]::Escape($Info.Version))'") { return "it doesn't say it's version $($Info.Version)" }
    }
    return ''
}

# Swaps NewFile in for Target, keeping the old one as Target.old. Puts the old one back if anything fails.
function Install-RcsUpdateFile([string]$Target, [string]$NewFile) {
    $old = $Target + '.old'
    if (Test-Path -LiteralPath $old) { Remove-Item -LiteralPath $old -Force -ErrorAction Stop }
    Move-Item -LiteralPath $Target -Destination $old -ErrorAction Stop
    try { Move-Item -LiteralPath $NewFile -Destination $Target -ErrorAction Stop }
    catch {
        if (-not (Test-Path -LiteralPath $Target) -and (Test-Path -LiteralPath $old)) { Move-Item -LiteralPath $old -Destination $Target -ErrorAction SilentlyContinue }
        throw
    }
    return $old
}

function Complete-RcsUpdateInstall {
    $i = $script:RcsInstall; $W = $i.W; $info = $script:RcsUpdateInfo
    $r = Receive-RcsBackgroundWeb $i.Job
    if (-not $r.Ok) {
        Remove-Item -LiteralPath $i.Tmp -Force -ErrorAction SilentlyContinue
        Set-RcsUpdateStep $W 1 'fail' "Download failed"
        Stop-RcsUpdateInstall $W "Couldn't download $($info.AssetName): $($r.Error). Nothing was changed."; return
    }
    Set-RcsUpdateStep $W 1 'done' "Downloaded $($info.AssetName) ($(Format-RcsBytes (Get-Item -LiteralPath $i.Tmp).Length))"
    Set-RcsUpdateStep $W 2 'now' 'Checking the file…'; $W.FindName('PbUp').Value = 70
    $bad = Test-RcsUpdateFile $i.Tmp $info $i.Target.Kind
    if ($bad) {
        Remove-Item -LiteralPath $i.Tmp -Force -ErrorAction SilentlyContinue
        Set-RcsUpdateStep $W 2 'fail' 'The file failed its check'
        Stop-RcsUpdateInstall $W "The downloaded file can't be used: $bad. It was deleted and nothing was changed."; return
    }
    Set-RcsUpdateStep $W 2 'done' $(if ($info.AssetSha256) { "Checked: SHA-256 matches GitHub, version $($info.Version)" } else { "Checked: size and version $($info.Version)" })
    if (@($script:Runs.Values | Where-Object { -not $_.Finalized }).Count) {   # a job started during the download
        Remove-Item -LiteralPath $i.Tmp -Force -ErrorAction SilentlyContinue
        Set-RcsUpdateStep $W 3 'fail' 'Waiting: a job is running'
        Stop-RcsUpdateInstall $W 'A job started while the update was downloading. Let it finish or stop it, then click Try again. Nothing was changed.'; return
    }
    Set-RcsUpdateStep $W 3 'now' 'Replacing the old file…'; $W.FindName('PbUp').Value = 85
    try { $old = Install-RcsUpdateFile $i.Target.Path $i.Tmp }
    catch {
        Remove-Item -LiteralPath $i.Tmp -Force -ErrorAction SilentlyContinue
        Set-RcsUpdateStep $W 3 'fail' 'Could not replace the file'
        Stop-RcsUpdateInstall $W "Couldn't replace $($i.Target.Path): $($_.Exception.Message). Your current version is unchanged."; return
    }
    # The new version reads this when it opens, deletes the .old file and says it was updated.
    try { @{ From = $script:AppVersion; To = $info.Version; Old = $old; At = (Get-Date).ToString('s') } | ConvertTo-Json | Set-Content -LiteralPath (Join-Path $script:DataDir 'update-done.json') -Encoding UTF8 } catch {}
    Set-RcsUpdateStep $W 3 'done' "Replaced (the old file is kept as $(Split-Path -Leaf $old) until the new version starts)"
    Set-RcsUpdateStep $W 4 'now' 'Restarting with the new version…'; $W.FindName('PbUp').Value = 100
    $W.Dispatcher.Invoke([action]{}, 'Render')
    # The new copy decides about administrator rights for itself, like a fresh start.
    Remove-Item Env:RCS_NO_ELEVATE -ErrorAction SilentlyContinue; Remove-Item Env:RCS_LAUNCHER -ErrorAction SilentlyContinue
    try {
        if ($i.Target.Kind -eq 'exe') { Start-Process -FilePath $i.Target.Path -WorkingDirectory (Split-Path -Parent $i.Target.Path) }
        else { $l = Get-RcsHiddenLaunch; Start-Process -FilePath $l.File -ArgumentList $l.Args -WindowStyle Hidden }
    } catch {
        Stop-RcsUpdateInstall $W "The new version is installed but didn't start: $($_.Exception.Message). Close this window and open RoboCopy Studio Pro again."; return
    }
    $script:RcsInstallBusy = $false
    $W.Close()
    $script:Main.Close()
}

# Called by the new version once its window is up: deletes the old file kept by the update and says so.
function Complete-RcsUpdateAfterRestart {
    $f = Join-Path $script:DataDir 'update-done.json'
    if (-not (Test-Path -LiteralPath $f)) { return $null }
    $d = $null; try { $d = Get-Content -LiteralPath $f -Raw | ConvertFrom-Json } catch {}
    if (-not $d -or (ConvertTo-RcsVersion ([string]$d.To)) -ne (ConvertTo-RcsVersion $script:AppVersion)) { return $null }   # another version started: keep the backup
    if ($d.Old -and (Test-Path -LiteralPath $d.Old)) { Remove-Item -LiteralPath $d.Old -Force -ErrorAction SilentlyContinue }
    Remove-Item -LiteralPath $f -Force -ErrorAction SilentlyContinue
    if ([string]$script:Settings.SkipVersion) { $script:Settings.SkipVersion = ''; try { Save-RcsSettings } catch {} }
    return $d
}
#endregion

#region ===== UI helpers =====
function Get-RcsBrush([string]$Key) {
    $w = $script:Main
    if ($w -and $w.Resources.Contains($Key)) { return $w.Resources[$Key] }
    $t = $script:RcsThemes[$script:Settings.Theme]; if (-not $t) { $t = $script:RcsThemes.Light }
    return (New-Object System.Windows.Media.BrushConverter).ConvertFromString($t[$Key])
}

function Show-RcsMessage([string]$Text, [string]$Title = 'RoboCopy Studio Pro', [string]$Buttons = 'OK', [string]$Icon = 'Information', $Owner = $null) {
    if (-not $Owner) { $Owner = $script:Main }
    try { return [System.Windows.MessageBox]::Show($Owner, $Text, $Title, $Buttons, $Icon) }
    catch { return [System.Windows.MessageBox]::Show($Text, $Title, $Buttons, $Icon) }
}

# Non-blocking notice at the bottom of the main window, for messages that need no answer.
# Kind: Info, Ok or Warn. Falls back to a message box when the main window isn't there.
function Show-RcsToast([string]$Text, [string]$Kind = 'Info', [double]$Seconds = 0) {
    $M = $script:M
    if (-not $M -or -not $M['ToastBar'] -or -not $script:Main) {
        [void](Show-RcsMessage $Text 'RoboCopy Studio Pro' 'OK' $(if ($Kind -eq 'Warn') { 'Warning' } else { 'Information' })); return
    }
    if ($Seconds -le 0) { $Seconds = [math]::Min(10, [math]::Max(3.5, $Text.Length / 16)) }
    $glyph, $key = switch ($Kind) { 'Ok' { '✓', 'OkBrush' } 'Warn' { '!', 'WarnBrush' } default { 'i', 'AccentBrush' } }
    # A notice that's still showing isn't lost: the new one is added under it (last few kept); a warning keeps the warning look.
    if ($M.ToastBar.Visibility -eq 'Visible' -and $script:RcsToastTimer -and $script:RcsToastTimer.IsEnabled -and $M.ToastText.Text -ne $Text) {
        $old = @(([string]$M.ToastText.Text) -split "`n" | Select-Object -Last 3)
        $Text = (@($old) + $Text) -join "`n"
        if ($script:RcsToastKind -eq 'Warn' -and $Kind -ne 'Warn') { $Kind = 'Warn'; $glyph = '!'; $key = 'WarnBrush' }
        $Seconds = [math]::Max($Seconds, 6)
    }
    $script:RcsToastKind = $Kind
    $M.ToastText.Text = $Text
    $M.ToastGlyph.Text = $glyph
    $b = $script:Main.TryFindResource($key); if ($b) { $M.ToastGlyph.Foreground = $b }
    $M.ToastBar.Visibility = 'Visible'
    if (-not $script:RcsToastTimer) {
        $script:RcsToastTimer = New-Object System.Windows.Threading.DispatcherTimer
        $script:RcsToastTimer.Add_Tick({ $script:RcsToastTimer.Stop(); $script:M.ToastBar.Visibility = 'Collapsed' })
    }
    $script:RcsToastTimer.Stop()
    $script:RcsToastTimer.Interval = [TimeSpan]::FromSeconds($Seconds)
    $script:RcsToastTimer.Start()
}

function Invoke-RcsUi([scriptblock]$Body) {
    try { & $Body }
    catch { Show-RcsMessage ("Something went wrong:`n`n" + $_.Exception.Message) 'RoboCopy Studio Pro' 'OK' 'Error' | Out-Null }
}

function Select-RcsFolder([string]$Start = '', [string]$Title = 'Choose a folder') {
    $d = New-Object System.Windows.Forms.FolderBrowserDialog
    $d.Description = $Title
    $d.ShowNewFolderButton = $true
    if ($Start -and (Test-Path -LiteralPath $Start -ErrorAction SilentlyContinue)) { $d.SelectedPath = $Start }
    if ($d.ShowDialog() -eq [System.Windows.Forms.DialogResult]::OK) { return $d.SelectedPath }
    return $null
}

function Select-RcsSaveFile([string]$Filter, [string]$Name) {
    $d = New-Object Microsoft.Win32.SaveFileDialog
    $d.Filter = $Filter; $d.FileName = $Name
    if ($d.ShowDialog($script:Main)) { return $d.FileName }
    return $null
}
function Select-RcsOpenFile([string]$Filter) {
    $d = New-Object Microsoft.Win32.OpenFileDialog
    $d.Filter = $Filter
    if ($d.ShowDialog($script:Main)) { return $d.FileName }
    return $null
}

function Set-RcsClipboard([string]$Text) {
    try { [System.Windows.Clipboard]::SetText($Text) } catch { Show-RcsToast "Couldn't copy to the clipboard: $($_.Exception.Message)" 'Warn' }
}

function Format-RcsBytes([double]$B) {
    if ($B -ge 1TB) { return '{0:N2} TB' -f ($B / 1TB) }
    if ($B -ge 1GB) { return '{0:N2} GB' -f ($B / 1GB) }
    if ($B -ge 1MB) { return '{0:N1} MB' -f ($B / 1MB) }
    if ($B -ge 1KB) { return '{0:N0} KB' -f ($B / 1KB) }
    return '{0:N0} B' -f $B
}

function Format-RcsDuration([TimeSpan]$T) {
    if ($T.TotalHours -ge 1) { return '{0}h {1:00}m' -f [int][Math]::Floor($T.TotalHours), $T.Minutes }
    return '{0}m {1:00}s' -f $T.Minutes, $T.Seconds
}

# Generic input dialog. Fields: @{ Prompt; Label1; Value1; Label2; Value2; Label3 (password) }
function Show-RcsInput([hashtable]$F, $Owner = $null) {
    $w = New-RcsWindow $script:RcsInputXaml
    if (-not $Owner) { $Owner = $script:Main }
    $w.Owner = $Owner
    $w.FindName('TxtPrompt').Text = $F.Prompt
    foreach ($i in 1, 2) {
        $lbl = $w.FindName("Lbl$i"); $txt = $w.FindName("Txt$i")
        if ($F["Label$i"]) { $lbl.Content = $F["Label$i"]; $txt.Text = [string]$F["Value$i"] }
        else { $lbl.Visibility = 'Collapsed'; $txt.Visibility = 'Collapsed' }
    }
    if ($F.Label3) { $w.FindName('Lbl3').Content = $F.Label3 } else { $w.FindName('Lbl3').Visibility = 'Collapsed'; $w.FindName('Pwd3').Visibility = 'Collapsed' }
    $w.FindName('BtnOk').Add_Click({ $win = [System.Windows.Window]::GetWindow($this); $win.DialogResult = $true })
    $w.Add_ContentRendered({ $t = $this.FindName('Txt1'); if ($t.Visibility -eq 'Visible') { [void]$t.Focus() } })
    if ($w.ShowDialog()) {
        return @{ Value1 = $w.FindName('Txt1').Text; Value2 = $w.FindName('Txt2').Text; Value3 = $w.FindName('Pwd3').Password }
    }
    return $null
}

# Moon in light mode (click for dark), sun in dark mode (click for light).
function Update-RcsThemeIcon {
    $M = $script:M; if (-not $M -or -not $M.IcoMoon) { return }
    $dark = ($script:Settings.Theme -eq 'Dark')
    $M.IcoMoon.Visibility = $(if ($dark) { 'Collapsed' } else { 'Visible' })
    $M.IcoSun.Visibility = $(if ($dark) { 'Visible' } else { 'Collapsed' })
    $M.BtnTheme.ToolTip = $(if ($dark) { 'Switch to light theme' } else { 'Switch to dark theme' })
}

function Set-RcsThemeEverywhere([string]$Name) {
    $script:Settings.Theme = $Name
    foreach ($w in @($script:Main) + @($script:ProgressWindows.Values)) { if ($w) { Set-RcsTheme $w $Name } }
    Update-RcsThemeIcon
    Save-RcsSettings
    Update-RcsJobsGrid -Full
}

function Test-RcsIsAdmin {
    return ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}
#endregion

#region ===== Job editor =====
# Returns @{ Job = <saved job>; Action = 'Save'|'Run'|'Simulate' } or $null when cancelled.
function Show-RcsJobEditor($Job) {
    $isNew = $false
    if (-not $Job) { $Job = New-RcsJob; $Job.Id = Get-RcsNextJobId $script:Jobs; $isNew = $true }
    $w = New-RcsWindow $script:RcsEditorXaml
    $w.Owner = $script:Main
    # Fit the screen it opens on (RDP sessions and laptops are often under 900 px tall).
    # The body scrolls if the screen is very small; the advisor bar and buttons always stay visible.
    $wa = [System.Windows.SystemParameters]::WorkArea
    $w.Width = [Math]::Min($w.Width, $wa.Width - 16); $w.Height = [Math]::Min($w.Height, $wa.Height - 8)
    $w.MinWidth = [Math]::Min($w.MinWidth, $w.Width); $w.MinHeight = [Math]::Min($w.MinHeight, $w.Height)
    $E = @{ Win = $w; Job = (Copy-RcsJob $Job); IsNew = $isNew; Result = $null; Loading = $true; Issues = @() }
    $E.Job.Filters = @($E.Job.Filters | Where-Object { $_ })
    $script:Ed = $E
    $names = 'TxtName','CmbStatus','TxtSource','TxtDest','ChkRoot','CmbSrcCred','CmbDstCred','TxtLandsIn','RbChanges','RbMirror','RbMove','RbStructure','RbAll',
             'CmbCompare','CmbNtfs','CmbThreads','TxtThreadHint','ChkEmpty','ChkDirTime','ChkAttr','ChkSecFix','ChkVss','ChkTemp','ChkMon','ChkVerify','ChkDepth','ChkAgeSize','ChkSimOnly',
             'ChkCompress','ChkUnreach','ChkZB','ChkXJ','ChkJ','GridFolderFilters','GridFileFilters','TxtFolderPattern','TxtFilePattern','CmbFileRule',
             'RbSchManual','RbSchOnce','RbSchRepeat','DpOnce','CmbOnceHour','CmbOnceMin','CmbOnceAmPm','TxtSchSummary','CmbConcurrency',
             'ChkMail','ChkMailOk','ChkMailWarn','ChkMailFail','ChkMailLog','CmbMailServer','TxtMailTo','TxtMailCc',
             'ChkLog','TxtLogPath','CmbLogLevel','ChkLogAppend','ChkLogSize','TxtLogMax','TxtLogKeep',
             'TxtRetries','TxtWait','TxtDepth','TxtIpg','TxtMaxAge','TxtMinAge','TxtMaxSize','TxtMinSize','TxtPre','TxtPost','CmbPostWhen','TxtExtra',
             'LstIssues','TxtStatus','TxtStatusLine','BdgStatus','TxtCmd','LstSummary','TglDetails'
    foreach ($n in $names) { $E[$n] = $w.FindName($n) }
    $w.Title = $(if ($isNew) { 'New Copy Job — RoboCopy Studio Pro' } else { "Copy Job Configuration — $($Job.Name) — RoboCopy Studio Pro" })

    # combo sources
    Update-RcsEditorCredList
    $E.CmbMailServer.ItemsSource = @('(default server)') + @($script:Settings.SmtpServers | ForEach-Object { $_.Name })
    $E.FolderRows = New-Object System.Collections.ObjectModel.ObservableCollection[object]
    $E.FileRows = New-Object System.Collections.ObjectModel.ObservableCollection[object]
    $E.GridFolderFilters.ItemsSource = $E.FolderRows
    $E.GridFileFilters.ItemsSource = $E.FileRows

    Write-RcsEditorFromJob $E.Job
    $E.Loading = $false
    Update-RcsEditorPreview

    # change tracking → live advisor
    $refresh = { if (-not $script:Ed.Loading) { Update-RcsEditorPreview } }
    foreach ($n in $names) {
        if ($n -in @('TxtCmd', 'TglDetails', 'TxtFolderPattern', 'TxtFilePattern', 'CmbThreads', 'TxtThreadHint')) { continue }
        $c = $E[$n]
        if ($c -is [System.Windows.Controls.TextBox]) { $c.Add_TextChanged($refresh) }
        elseif ($c -is [System.Windows.Controls.Primitives.ToggleButton]) { $c.Add_Checked($refresh); $c.Add_Unchecked($refresh) }
        elseif ($c -is [System.Windows.Controls.ComboBox]) { $c.Add_SelectionChanged($refresh) }
        elseif ($c -is [System.Windows.Controls.DatePicker]) { $c.Add_SelectedDateChanged($refresh) }
    }

    # threads: an editable dropdown; TextChanged covers both picking and typing
    $E.CmbThreads.AddHandler([System.Windows.Controls.Primitives.TextBoxBase]::TextChangedEvent, [System.Windows.Controls.TextChangedEventHandler]{ if (-not $script:Ed.Loading) { Update-RcsEditorPreview } })
    $E.CmbThreads.Add_LostKeyboardFocus({ $v = Get-RcsThreadValue $script:Ed.CmbThreads.Text; if ($script:Ed.CmbThreads.Text -ne [string]$v) { $script:Ed.CmbThreads.Text = [string]$v } })
    $w.FindName('BtnSrcBrowse').Add_Click({ $p = Select-RcsFolder $script:Ed.TxtSource.Text 'Copy from (source)'; if ($p) { $script:Ed.TxtSource.Text = $p } })
    $w.FindName('BtnDstBrowse').Add_Click({ $p = Select-RcsFolder $script:Ed.TxtDest.Text 'Copy to (destination)'; if ($p) { $script:Ed.TxtDest.Text = $p } })
    $w.FindName('BtnLogBrowse').Add_Click({
        $d = New-Object Microsoft.Win32.SaveFileDialog; $d.Filter = 'Log files (*.log)|*.log'; $d.FileName = 'robocopy.log'
        if ($d.ShowDialog($script:Ed.Win)) { $script:Ed.TxtLogPath.Text = $d.FileName }
    })

    # credentials: add / modify right here, without going to Settings
    $w.FindName('BtnSrcCredAdd').Add_Click({ $n = Add-RcsCredentialUi $script:Ed.Win; if ($n) { Update-RcsEditorCredList; $script:Ed.CmbSrcCred.SelectedItem = $n } })
    $w.FindName('BtnDstCredAdd').Add_Click({ $n = Add-RcsCredentialUi $script:Ed.Win; if ($n) { Update-RcsEditorCredList; $script:Ed.CmbDstCred.SelectedItem = $n } })
    $w.FindName('BtnSrcCredEdit').Add_Click({ Edit-RcsCredentialUi ([string]$script:Ed.CmbSrcCred.SelectedItem) $script:Ed.CmbSrcCred.SelectedIndex $script:Ed.Win })
    $w.FindName('BtnDstCredEdit').Add_Click({ Edit-RcsCredentialUi ([string]$script:Ed.CmbDstCred.SelectedItem) $script:Ed.CmbDstCred.SelectedIndex $script:Ed.Win })

    # folder / file filters
    $w.FindName('BtnFolderBrowse').Add_Click({ $p = Select-RcsFolder $script:Ed.TxtSource.Text 'Folder to exclude'; if ($p) { $script:Ed.TxtFolderPattern.Text = $p } })
    $w.FindName('BtnFolderAdd').Add_Click({
        $E = $script:Ed; $pat = $E.TxtFolderPattern.Text.Trim().Trim('"'); if (-not $pat) { return }
        $E.FolderRows.Add([pscustomobject]@{ Type = 'Folder'; Rule = 'Exclude'; Pattern = $pat }); $E.TxtFolderPattern.Text = ''; Update-RcsEditorPreview
    })
    $w.FindName('BtnFolderRemove').Add_Click({ $s = $script:Ed.GridFolderFilters.SelectedItem; if ($s) { [void]$script:Ed.FolderRows.Remove($s); Update-RcsEditorPreview } })
    $w.FindName('BtnFileAdd').Add_Click({
        $E = $script:Ed; $pat = $E.TxtFilePattern.Text.Trim().Trim('"'); if (-not $pat) { return }
        $E.FileRows.Add([pscustomobject]@{ Type = 'File'; Rule = $E.CmbFileRule.SelectedItem.Content; Pattern = $pat }); $E.TxtFilePattern.Text = ''; Update-RcsEditorPreview
    })
    $w.FindName('BtnFileRemove').Add_Click({ $s = $script:Ed.GridFileFilters.SelectedItem; if ($s) { [void]$script:Ed.FileRows.Remove($s); Update-RcsEditorPreview } })
    $E.TxtFolderPattern.Add_KeyDown({ param($s, $e) if ($e.Key -eq 'Return') { $script:Ed.Win.FindName('BtnFolderAdd').RaiseEvent((New-Object System.Windows.RoutedEventArgs ([System.Windows.Controls.Primitives.ButtonBase]::ClickEvent))); $e.Handled = $true } })
    $E.TxtFilePattern.Add_KeyDown({ param($s, $e) if ($e.Key -eq 'Return') { $script:Ed.Win.FindName('BtnFileAdd').RaiseEvent((New-Object System.Windows.RoutedEventArgs ([System.Windows.Controls.Primitives.ButtonBase]::ClickEvent))); $e.Handled = $true } })

    # schedule
    # Run once: while the date is today or tomorrow, it follows the time you pick (the next time that time comes round).
    # Picking a date yourself turns that off.
    $E.DpOnce.Add_SelectedDateChanged({ if (-not $script:Ed.Loading -and -not $script:Ed.SettingOnceDate) { $script:Ed.OnceDateAuto = $false } })
    $followTime = {
        $E = $script:Ed
        if ($E.Loading -or -not $E.OnceDateAuto) { return }
        $t = Get-RcsTimePickerValue $E.CmbOnceHour $E.CmbOnceMin $E.CmbOnceAmPm
        if ($null -eq $t) { return }
        $E.SettingOnceDate = $true
        try { $E.DpOnce.SelectedDate = (Get-RcsNextAt ([datetime]::Today + $t)).Date } finally { $E.SettingOnceDate = $false }
    }
    $E.CmbOnceHour.Add_SelectionChanged($followTime); $E.CmbOnceAmPm.Add_SelectionChanged($followTime)
    $E.CmbOnceMin.Add_SelectionChanged($followTime); $E.CmbOnceMin.Add_LostFocus($followTime)
    $w.FindName('BtnSetSchedule').Add_Click({ $r = @(Show-RcsScheduleDialog)[-1]; if ($r -is [string] -and $r -eq 'Once') { $script:Ed.RbSchOnce.IsChecked = $true } elseif ($r) { $script:Ed.RbSchRepeat.IsChecked = $true }; Update-RcsEditorPreview })
    $E.RbSchRepeat.Add_PreviewMouseLeftButtonDown({ $script:Ed.PrevSch = $(if ($script:Ed.RbSchOnce.IsChecked) { 'Once' } elseif ($script:Ed.RbSchRepeat.IsChecked) { 'Repeat' } else { 'Manual' }) })
    $E.RbSchRepeat.Add_Click({ if ($script:Ed.Sched.Type -notin @('Daily','Weekly','Hourly')) { $r = @(Show-RcsScheduleDialog)[-1]; if ($r -is [string] -and $r -eq 'Once') { $script:Ed.RbSchOnce.IsChecked = $true } elseif (-not $r) { if ($script:Ed.PrevSch -eq 'Once') { $script:Ed.RbSchOnce.IsChecked = $true } else { $script:Ed.RbSchManual.IsChecked = $true } }; Update-RcsEditorPreview } })

    $w.FindName('BtnCopyCmd').Add_Click({ Set-RcsClipboard $script:Ed.TxtCmd.Text })
    $w.Add_LocationChanged({ $p = $script:Ed.Win.FindName('PopDetails'); if ($p.IsOpen) { $p.HorizontalOffset += 0.01; $p.HorizontalOffset -= 0.01 } })
    $w.Add_Deactivated({ $script:Ed.TglDetails.IsChecked = $false })
    $E.LstIssues.AddHandler([System.Windows.Controls.Primitives.ButtonBase]::ClickEvent, [System.Windows.RoutedEventHandler]{
        param($sender, $e)
        $btn = $e.OriginalSource
        if ($btn -is [System.Windows.Controls.Button] -and $null -ne $btn.Tag) {
            $issue = $script:Ed.Issues[[int]$btn.Tag]
            if ($issue -and $issue.Fix) {
                $j = Read-RcsEditorToJob
                & $issue.Fix $j
                $script:Ed.Loading = $true; Write-RcsEditorFromJob $j; $script:Ed.Loading = $false
                Update-RcsEditorPreview
            }
        }
    })

    $save = {
        param([string]$Action)
        $E = $script:Ed
        $E.TglDetails.IsChecked = $false
        $j = Read-RcsEditorToJob
        # A Run once time in the past would start the moment it's saved: never save that.
        $past = @(@(Get-RcsIssues $j) | Where-Object { $_.Title -match 'already passed' })
        if ($past.Count) {
            Show-RcsMessage ("$($past[0].Body)`n`nUse '$($past[0].FixLabel)' in the advisor, or pick a later date or time.") 'Run once time has passed' 'OK' 'Warning' $E.Win | Out-Null
            return
        }
        $errs = @(@(Get-RcsIssues $j -ForRun) | Where-Object { $_.Level -eq 'Error' })
        if ($errs.Count -and $Action -ne 'Save') {
            Show-RcsMessage ("Fix these first:`n`n- " + (($errs | ForEach-Object Title) -join "`n- ")) 'Can''t run yet' 'OK' 'Warning' $E.Win | Out-Null
            return
        }
        $script:RcsSavedWithErrors = $(if ($errs.Count -and $Action -eq 'Save') { @($errs | ForEach-Object Title) } else { $null })   # saved; a notice says what to fix
        if ($j.ScheduleType -ne 'Manual') {
            try { [void](ConvertFrom-RcsScheduleText $j.ScheduleStart) } catch { Show-RcsMessage 'Enter a valid start date and time (e.g. 22:00).' 'Schedule' 'OK' 'Warning' $E.Win | Out-Null; return }
        }
        $E.Result = @{ Job = $j; Action = $Action }
        $E.Win.DialogResult = $true
    }
    $E.SaveBlock = $save
    $w.FindName('BtnSave').Add_Click({ & $script:Ed.SaveBlock 'Save' })
    $w.FindName('BtnSaveRun').Add_Click({ & $script:Ed.SaveBlock 'Run' })
    $w.FindName('BtnSimulate').Add_Click({ & $script:Ed.SaveBlock 'Simulate' })
    $w.Add_ContentRendered({ [void]$script:Ed.TxtName.Focus(); $script:Ed.TxtName.SelectAll() })

    [void]$w.ShowDialog()
    $r = $script:Ed.Result
    $script:Ed = $null
    return $r
}

function Update-RcsEditorCredList {
    $E = $script:Ed
    $src = [string]$E.CmbSrcCred.SelectedItem; $dst = [string]$E.CmbDstCred.SelectedItem
    $items = @('Logged-in user') + @($script:Settings.Credentials | ForEach-Object { $_.Name })
    $E.CmbSrcCred.ItemsSource = $items; $E.CmbDstCred.ItemsSource = $items
    if ($src) { $E.CmbSrcCred.SelectedItem = $src }; if ($E.CmbSrcCred.SelectedIndex -lt 0) { $E.CmbSrcCred.SelectedIndex = 0 }
    if ($dst) { $E.CmbDstCred.SelectedItem = $dst }; if ($E.CmbDstCred.SelectedIndex -lt 0) { $E.CmbDstCred.SelectedIndex = 0 }
}

# Returns the new credential's name, or $null.
function Add-RcsCredentialUi($Owner) {
    $r = Show-RcsInput @{ Prompt = 'Save a credential for connecting to \\server\share paths'; Label1 = 'Name (shown in the job editor)'; Value1 = 'Service account'; Label2 = 'Username (DOMAIN\user)'; Label3 = 'Password' } $Owner
    if (-not $r) { return $null }
    $name = ([string]$r.Value1).Trim()
    if (-not $name -or -not $r.Value2 -or -not $r.Value3) { Show-RcsMessage 'Name, username and password are all required.' 'Credential' 'OK' 'Warning' $Owner | Out-Null; return $null }
    if ($name -eq 'Logged-in user' -or @($script:Settings.Credentials | Where-Object { $_.Name -eq $name }).Count) { Show-RcsMessage "A credential named '$name' already exists." 'Credential' 'OK' 'Warning' $Owner | Out-Null; return $null }
    $script:Settings.Credentials = @($script:Settings.Credentials) + @([pscustomobject]@{ Name = $name; User = ([string]$r.Value2).Trim(); PasswordEnc = (Protect-RcsSecret $r.Value3) })
    Save-RcsSettings
    if ($script:M -and (Get-Command Update-RcsSettingsUi -ErrorAction SilentlyContinue)) { try { Update-RcsSettingsUi } catch {} }
    return $name
}

function Edit-RcsCredentialUi([string]$Name, [int]$Index, $Owner) {
    if ($Index -le 0) { Show-RcsMessage 'Pick a saved credential in the list first ("Logged-in user" uses your own Windows sign-in and has nothing to modify).' 'Modify credential' 'OK' 'Information' $Owner | Out-Null; return }
    $c = @($script:Settings.Credentials | Where-Object { $_.Name -eq $Name }) | Select-Object -First 1
    if (-not $c) { return }
    $r = Show-RcsInput @{ Prompt = "Modify '$Name'. Leave the password blank to keep the current one."; Label2 = 'Username (DOMAIN\user)'; Value2 = $c.User; Label3 = 'New password (optional)' } $Owner
    if (-not $r) { return }
    if (-not ([string]$r.Value2).Trim()) { Show-RcsMessage 'Username is required.' 'Credential' 'OK' 'Warning' $Owner | Out-Null; return }
    $c.User = ([string]$r.Value2).Trim()
    if ($r.Value3) { $c.PasswordEnc = Protect-RcsSecret $r.Value3 }
    Save-RcsSettings
    if ($script:M -and (Get-Command Update-RcsSettingsUi -ErrorAction SilentlyContinue)) { try { Update-RcsSettingsUi } catch {} }
}

# Schedule dialog. Returns 'Once' (Run once boxes filled in), $true (repeat schedule in $script:Ed.Sched) or $false.
function Show-RcsScheduleDialog {
    $E = $script:Ed
    $w = New-RcsWindow $script:RcsScheduleXaml
    $w.Owner = $E.Win
    $S = $E.Sched
    $cmb = $w.FindName('CmbRepeat')
    $start = $S.Start
    if ($E.RbSchOnce.IsChecked) {
        # editing a one-time run: start from what the Run once boxes show
        $cmb.SelectedIndex = 0
        $d = $E.DpOnce.SelectedDate; $t = Get-RcsTimePickerValue $E.CmbOnceHour $E.CmbOnceMin $E.CmbOnceAmPm
        if ($d -and $null -ne $t) { $start = $d.Date + $t }
    } else { $cmb.SelectedIndex = $(switch ($S.Type) { 'Weekly' { 2 } 'Hourly' { 3 } default { 1 } }) }
    if ($start -le (Get-Date)) { $start = Get-RcsNextAt $start }
    $w.FindName('DpStart').SelectedDate = $start.Date
    Initialize-RcsTimePicker $w.FindName('CmbHour') $w.FindName('CmbMin') $w.FindName('CmbAmPm') $start
    # One time: while the date is today or tomorrow it follows the time picked; choosing a date yourself turns that off.
    $w.Resources['DateAuto'] = ($start.Date -le [datetime]::Today.AddDays(1)); $w.Resources['SettingDate'] = $false
    $w.FindName('DpStart').Add_SelectedDateChanged({ $win = [System.Windows.Window]::GetWindow($this); if ($win -and -not $win.Resources['SettingDate']) { $win.Resources['DateAuto'] = $false } })
    $follow = {
        $win = [System.Windows.Window]::GetWindow($this)
        if (-not $win -or -not $win.Resources['DateAuto'] -or $win.FindName('CmbRepeat').SelectedIndex -ne 0) { return }
        $t = Get-RcsTimePickerValue $win.FindName('CmbHour') $win.FindName('CmbMin') $win.FindName('CmbAmPm')
        if ($null -eq $t) { return }
        $win.Resources['SettingDate'] = $true
        try { $win.FindName('DpStart').SelectedDate = (Get-RcsNextAt ([datetime]::Today + $t)).Date } finally { $win.Resources['SettingDate'] = $false }
    }
    foreach ($n in 'CmbHour','CmbMin','CmbAmPm') { $w.FindName($n).Add_SelectionChanged($follow) }
    $w.FindName('CmbMin').Add_LostFocus($follow)
    $map = [ordered]@{ ChkMon1 = 'Monday'; ChkTue = 'Tuesday'; ChkWed = 'Wednesday'; ChkThu = 'Thursday'; ChkFri = 'Friday'; ChkSat = 'Saturday'; ChkSun = 'Sunday' }
    foreach ($k in $map.Keys) { $w.FindName($k).IsChecked = (@($S.Days) -contains $map[$k]) }
    # Run as: the same choice as Settings > Scheduled runs, shown here because it decides which shares the job can reach.
    $me = Get-RcsMyAccount
    $acct = ([string]$script:Settings.TaskAccount).Trim()
    $opts = New-Object System.Collections.ArrayList
    [void]$opts.Add(@{ Text = "Me ($me), only while I'm signed in"; Acct = $me; Signed = $true
        Note = "Runs as you, with your access to shares, whenever you're signed in to this computer (a locked screen or disconnected remote session counts). No password is stored." })
    [void]$opts.Add(@{ Text = "Me ($me), even when I'm signed out"; Acct = $me; Signed = $false
        Note = "Runs as you, with your access to shares, signed in or not. Windows asks for your password once and keeps it, not this app; update the schedule when your password changes." })
    [void]$opts.Add(@{ Text = 'Local System (the computer account)'; Acct = 'SYSTEM'; Signed = $true
        Note = "Runs whether anyone is signed in or not. Network shares see the computer account (DOMAIN\$env:COMPUTERNAME`$), which often has no access to user shares." })
    if ($acct -and $acct -ne 'SYSTEM' -and $acct -ine $me) {
        [void]$opts.Add(@{ Text = "$acct (from Settings)" + $(if ($script:Settings.TaskOnlySignedIn) { ", only while signed in" } else { '' }); Acct = $acct; Signed = [bool]$script:Settings.TaskOnlySignedIn
            Note = "Runs as $acct with that account's access to shares." })
    }
    $ra = $w.FindName('CmbRunAs')
    foreach ($o in $opts) { [void]$ra.Items.Add($o.Text) }
    $cur = 2
    for ($i = 0; $i -lt $opts.Count; $i++) {
        $o = $opts[$i]
        if (($o.Acct -ieq $acct -or ($o.Acct -eq 'SYSTEM' -and -not $acct)) -and ($o.Acct -eq 'SYSTEM' -or $o.Signed -eq [bool]$script:Settings.TaskOnlySignedIn)) { $cur = $i; break }
    }
    $ra.SelectedIndex = $cur
    $w.Tag = $opts
    $setNote = { param($win) $o = $win.Tag[[Math]::Max(0, $win.FindName('CmbRunAs').SelectedIndex)]; $win.FindName('TxtNote').Text = $o.Note + ' This applies to all scheduled jobs.' }
    & $setNote $w
    $ra.Add_SelectionChanged({ $win = [System.Windows.Window]::GetWindow($this); $o = $win.Tag[[Math]::Max(0, $this.SelectedIndex)]; $win.FindName('TxtNote').Text = $o.Note + ' This applies to all scheduled jobs.' })
    $upd = { $win = [System.Windows.Window]::GetWindow($this); $win.FindName('PnlDays').Visibility = $(if ($win.FindName('CmbRepeat').SelectedIndex -eq 2) { 'Visible' } else { 'Collapsed' }) }
    $cmb.Add_SelectionChanged($upd)
    $w.FindName('PnlDays').Visibility = $(if ($cmb.SelectedIndex -eq 2) { 'Visible' } else { 'Collapsed' })
    $w.FindName('BtnOk').Add_Click({
        $win = [System.Windows.Window]::GetWindow($this)
        $t = Get-RcsTimePickerValue $win.FindName('CmbHour') $win.FindName('CmbMin') $win.FindName('CmbAmPm')
        if ($null -eq $t) { Show-RcsMessage 'Pick an hour, minutes (0-59) and AM or PM.' 'Schedule' 'OK' 'Warning' $win | Out-Null; return }
        $dd = $win.FindName('DpStart').SelectedDate; if (-not $dd) { $dd = (Get-Date).Date }
        if ($win.FindName('CmbRepeat').SelectedIndex -eq 0 -and ($dd.Date + $t) -le (Get-Date)) {
            Show-RcsMessage 'That date and time has already passed. Pick a later one.' 'Schedule' 'OK' 'Warning' $win | Out-Null; return
        }
        if ($win.FindName('CmbRepeat').SelectedIndex -eq 2 -and -not @('ChkMon1','ChkTue','ChkWed','ChkThu','ChkFri','ChkSat','ChkSun' | Where-Object { $win.FindName($_).IsChecked }).Count) {
            Show-RcsMessage 'Pick at least one day.' 'Schedule' 'OK' 'Warning' $win | Out-Null; return
        }
        $win.DialogResult = $true
    })
    if (-not $w.ShowDialog()) { return $false }
    $d = $w.FindName('DpStart').SelectedDate; if (-not $d) { $d = (Get-Date).Date }
    $when = $d.Date + (Get-RcsTimePickerValue $w.FindName('CmbHour') $w.FindName('CmbMin') $w.FindName('CmbAmPm'))
    $kind = @('Once','Daily','Weekly','Hourly')[[Math]::Max(0, $cmb.SelectedIndex)]
    if ($kind -eq 'Once') {
        # one-time runs live in the editor's Run once boxes
        $E.DpOnce.SelectedDate = $when.Date; Initialize-RcsTimePicker $E.CmbOnceHour $E.CmbOnceMin $E.CmbOnceAmPm $when
    } else {
        $S.Type = $kind; $S.Start = $when
        $S.Days = @($map.Keys | Where-Object { $w.FindName($_).IsChecked } | ForEach-Object { $map[$_] })
    }
    $o = $opts[[Math]::Max(0, $ra.SelectedIndex)]
    if ($o.Acct -ne $acct -or [bool]$o.Signed -ne [bool]$script:Settings.TaskOnlySignedIn) {
        $script:Settings.TaskAccount = $o.Acct; $script:Settings.TaskOnlySignedIn = [bool]$o.Signed
        Save-RcsSettings
        $script:RcsRunAsChanged = $true   # other scheduled jobs are offered a refresh after this job is saved
    }
    return $(if ($kind -eq 'Once') { 'Once' } else { $true })
}

# Hour (1-12), minutes (pick 00-55 or type any) and AM/PM.
function Initialize-RcsTimePicker($Hour, $Minute, $AmPm, [datetime]$Value) {
    if (-not $Hour.Items.Count) { 1..12 | ForEach-Object { [void]$Hour.Items.Add([string]$_) } }
    if (-not $Minute.Items.Count) { 0..11 | ForEach-Object { [void]$Minute.Items.Add(('{0:00}' -f ($_ * 5))) } }
    if (-not $AmPm.Items.Count) { [void]$AmPm.Items.Add('AM'); [void]$AmPm.Items.Add('PM') }
    $h12 = $Value.Hour % 12; if ($h12 -eq 0) { $h12 = 12 }
    $Hour.SelectedIndex = $h12 - 1
    $Minute.Text = $Value.ToString('mm')
    $AmPm.SelectedIndex = $(if ($Value.Hour -ge 12) { 1 } else { 0 })
}
function Get-RcsTimePickerValue($Hour, $Minute, $AmPm) {
    if ($Hour.SelectedIndex -lt 0 -or $AmPm.SelectedIndex -lt 0) { return $null }
    $mt = ([string]$Minute.Text).Trim()
    if ($mt -notmatch '^\d{1,2}$' -or [int]$mt -gt 59) { return $null }
    $h = ($Hour.SelectedIndex + 1) % 12
    if ($AmPm.SelectedIndex -eq 1) { $h += 12 }
    return New-Object TimeSpan $h, ([int]$mt), 0
}

# "22:00", "9" (= 09:00), "9:30 PM" → TimeSpan, or $null.
function ConvertFrom-RcsTimeText([string]$Text) {
    $tt = ([string]$Text).Trim()
    if ($tt -match '^\d{1,2}$' -and [int]$tt -le 23) { return [TimeSpan]::FromHours([int]$tt) }
    if ($tt -match '^(\d{1,2}):(\d{2})$' -and [int]$Matches[1] -le 23 -and [int]$Matches[2] -le 59) { return New-Object TimeSpan ([int]$Matches[1]), ([int]$Matches[2]), 0 }
    $dt = [datetime]::MinValue
    if ([datetime]::TryParse($tt, [Globalization.CultureInfo]::CurrentCulture, [Globalization.DateTimeStyles]::NoCurrentDateDefault, [ref]$dt)) { return $dt.TimeOfDay }
    return $null
}

function Get-RcsScheduleText($S) {
    switch ($S.Type) {
        'Daily'  { "Daily at $($S.Start.ToString('h:mm tt'))" }
        'Hourly' { "Hourly from $($S.Start.ToString('h:mm tt'))" }
        'Weekly' { $d = @($S.Days | ForEach-Object { $_.Substring(0, 3) }) -join ' '; "$d at $($S.Start.ToString('h:mm tt'))" }
        default  { 'Not set' }
    }
}

function Write-RcsEditorFromJob($j) {
    $E = $script:Ed
    $E.TxtName.Text = $j.Name; $E.CmbStatus.SelectedIndex = $(if ($j.Enabled) { 0 } else { 1 })
    $E.TxtSource.Text = $j.Source; $E.TxtDest.Text = $j.Destination; $E.ChkRoot.IsChecked = [bool]$j.CopyAsRoot
    $E.CmbSrcCred.SelectedItem = $(if ($j.SourceCred) { $j.SourceCred } else { 'Logged-in user' })
    $E.CmbDstCred.SelectedItem = $(if ($j.DestCred) { $j.DestCred } else { 'Logged-in user' })
    if ($E.CmbSrcCred.SelectedIndex -lt 0) { $E.CmbSrcCred.SelectedIndex = 0 }
    if ($E.CmbDstCred.SelectedIndex -lt 0) { $E.CmbDstCred.SelectedIndex = 0 }
    switch ($j.Mode) { 'Mirror' { $E.RbMirror.IsChecked = $true } 'Move' { $E.RbMove.IsChecked = $true } 'Structure' { $E.RbStructure.IsChecked = $true } 'All' { $E.RbAll.IsChecked = $true } default { $E.RbChanges.IsChecked = $true } }
    $E.CmbCompare.SelectedIndex = $(switch ($j.Compare) { 'SkipNewer' { 1 } 'NewOnly' { 2 } default { 0 } })
    $E.CmbNtfs.SelectedIndex = $(switch ($j.Ntfs) { 'Files' { 1 } 'All' { 2 } default { 0 } })
    $E.CmbThreads.Text = [string](Get-RcsThreadValue $j.Threads)
    $E.ChkEmpty.IsChecked = [bool]$j.EmptyFolders; $E.ChkDirTime.IsChecked = [bool]$j.FolderTimestamps; $E.ChkAttr.IsChecked = [bool]$j.Attributes
    $E.ChkSecFix.IsChecked = [bool]$j.SecFix; $E.ChkVss.IsChecked = [bool]$j.Vss; $E.ChkTemp.IsChecked = [bool]$j.CopyTemp
    $E.ChkMon.IsChecked = [bool]$j.Monitor; $E.ChkVerify.IsChecked = [bool]$j.Verify
    $E.ChkCompress.IsChecked = [bool]$j.Compress; $E.ChkUnreach.IsChecked = [bool]$j.StopIfUnreachable; $E.ChkZB.IsChecked = [bool]$j.Restartable
    $E.ChkXJ.IsChecked = [bool]$j.SkipJunctions; $E.ChkJ.IsChecked = [bool]$j.Unbuffered
    $E.ChkDepth.IsChecked = ([int]$j.Depth -gt 0); $E.TxtDepth.Text = $(if ([int]$j.Depth -gt 0) { [string]$j.Depth } else { '1' })
    $E.ChkAgeSize.IsChecked = ([int]$j.MaxAgeDays -gt 0 -or [int]$j.MinAgeDays -gt 0 -or [double]$j.MaxSizeMB -gt 0 -or [double]$j.MinSizeMB -gt 0)
    $E.ChkSimOnly.IsChecked = [bool]$j.AlwaysSimulate
    $E.FolderRows.Clear(); $E.FileRows.Clear()
    foreach ($f in @($j.Filters)) {
        if (-not $f) { continue }
        $row = [pscustomobject]@{ Type = $f.Type; Rule = $f.Rule; Pattern = $f.Pattern }
        if ($f.Type -eq 'Folder') { $E.FolderRows.Add($row) } else { $E.FileRows.Add($row) }
    }
    # schedule
    $dt = (Get-Date).Date.AddDays(1).AddHours(22)
    try { $dt = ConvertFrom-RcsScheduleText ([string]$j.ScheduleStart) } catch {}
    $E.Sched = @{ Type = $(if ($j.ScheduleType -in @('Daily','Weekly','Hourly')) { $j.ScheduleType } else { '' }); Start = $dt; Days = @($j.ScheduleDays) }
    if (-not @($E.Sched.Days).Count) { $E.Sched.Days = @('Friday') }
    switch ($j.ScheduleType) { 'Once' { $E.RbSchOnce.IsChecked = $true } { $_ -in 'Daily','Weekly','Hourly' } { $E.RbSchRepeat.IsChecked = $true } default { $E.RbSchManual.IsChecked = $true } }
    $once = $dt; if ($once -le (Get-Date)) { $once = Get-RcsNextAt $dt }   # an old saved date would make 'Run once' fire straight away
    $E.DpOnce.SelectedDate = $once.Date; Initialize-RcsTimePicker $E.CmbOnceHour $E.CmbOnceMin $E.CmbOnceAmPm $once
    $E.OnceDateAuto = ($once.Date -le [datetime]::Today.AddDays(1))
    $E.CmbConcurrency.SelectedIndex = $(if ($j.Concurrency -eq 'Exclusive') { 1 } else { 0 })
    $E.ChkMail.IsChecked = [bool]$j.EmailEnabled; $E.ChkMailOk.IsChecked = [bool]$j.EmailOnSuccess; $E.ChkMailWarn.IsChecked = [bool]$j.EmailOnWarning
    $E.ChkMailFail.IsChecked = [bool]$j.EmailOnFailure; $E.ChkMailLog.IsChecked = [bool]$j.EmailAttachLog
    $E.CmbMailServer.SelectedItem = $(if ($j.EmailServer) { $j.EmailServer } else { '(default server)' })
    if ($E.CmbMailServer.SelectedIndex -lt 0) { $E.CmbMailServer.SelectedIndex = 0 }
    $E.TxtMailTo.Text = $j.EmailTo; $E.TxtMailCc.Text = $j.EmailCc
    $E.ChkLog.IsChecked = ($null -eq $j.KeepLog -or [bool]$j.KeepLog)
    $E.TxtLogPath.Text = $j.LogPath
    $E.CmbLogLevel.SelectedIndex = $(switch ($j.LogLevel) { 'Minimal' { 1 } 'Verbose' { 2 } default { 0 } })
    $E.ChkLogAppend.IsChecked = [bool]$j.LogAppend
    $E.ChkLogSize.IsChecked = ([int]$j.LogMaxMB -gt 0); $E.TxtLogMax.Text = $(if ([int]$j.LogMaxMB -gt 0) { [string]$j.LogMaxMB } else { '100' })
    $E.TxtLogKeep.Text = [string]$j.LogKeepDays
    $E.TxtRetries.Text = [string]$j.Retries; $E.TxtWait.Text = [string]$j.WaitSec; $E.TxtIpg.Text = [string]$j.IpgMs
    $E.TxtMaxAge.Text = [string]$j.MaxAgeDays; $E.TxtMinAge.Text = [string]$j.MinAgeDays; $E.TxtMaxSize.Text = [string]$j.MaxSizeMB; $E.TxtMinSize.Text = [string]$j.MinSizeMB
    $E.TxtPre.Text = $j.PreScript; $E.TxtPost.Text = $j.PostScript
    $E.CmbPostWhen.SelectedIndex = $(switch ($j.PostWhen) { 'Always' { 1 } 'Failure' { 2 } default { 0 } })
    $E.TxtExtra.Text = $j.ExtraSwitches
}

# Robocopy /MT accepts 1–128; blank or nonsense falls back to the default of 8.
function Get-RcsThreadValue($Text) {
    $v = 0
    if (-not [int]::TryParse(([string]$Text).Trim(), [ref]$v)) { return 8 }
    return [Math]::Max(1, [Math]::Min(128, $v))
}

function ConvertTo-RcsInt([string]$Text, [int]$Default = 0) {
    $v = 0
    if ([int]::TryParse(([string]$Text).Trim(), [ref]$v)) { return $v }
    return $Default
}
function ConvertTo-RcsDouble([string]$Text) {
    $v = 0.0
    $t = ([string]$Text).Trim()
    if ([double]::TryParse($t, [Globalization.NumberStyles]::Float, [Globalization.CultureInfo]::CurrentCulture, [ref]$v) -or
        [double]::TryParse($t, [Globalization.NumberStyles]::Float, [Globalization.CultureInfo]::InvariantCulture, [ref]$v)) { return $v }
    return 0.0
}

function Read-RcsEditorToJob {
    $E = $script:Ed
    $j = Copy-RcsJob $E.Job
    $j.Name = $E.TxtName.Text.Trim(); if (-not $j.Name) { $j.Name = 'Untitled job' }
    $j.Enabled = ($E.CmbStatus.SelectedIndex -ne 1)
    $j.Source = $E.TxtSource.Text.Trim().Trim('"'); $j.Destination = $E.TxtDest.Text.Trim().Trim('"'); $j.CopyAsRoot = [bool]$E.ChkRoot.IsChecked
    $j.SourceCred = $(if ($E.CmbSrcCred.SelectedIndex -gt 0) { [string]$E.CmbSrcCred.SelectedItem } else { '' })
    $j.DestCred = $(if ($E.CmbDstCred.SelectedIndex -gt 0) { [string]$E.CmbDstCred.SelectedItem } else { '' })
    $j.Mode = $(if ($E.RbMirror.IsChecked) { 'Mirror' } elseif ($E.RbMove.IsChecked) { 'Move' } elseif ($E.RbStructure.IsChecked) { 'Structure' } elseif ($E.RbAll.IsChecked) { 'All' } else { 'Changes' })
    $j.Compare = $(switch ($E.CmbCompare.SelectedIndex) { 1 { 'SkipNewer' } 2 { 'NewOnly' } default { 'Default' } })
    $j.Ntfs = $(switch ($E.CmbNtfs.SelectedIndex) { 1 { 'Files' } 2 { 'All' } default { 'None' } })
    $j.Threads = Get-RcsThreadValue $E.CmbThreads.Text
    $j.EmptyFolders = [bool]$E.ChkEmpty.IsChecked; $j.FolderTimestamps = [bool]$E.ChkDirTime.IsChecked; $j.Attributes = [bool]$E.ChkAttr.IsChecked
    $j.SecFix = [bool]$E.ChkSecFix.IsChecked; $j.Vss = [bool]$E.ChkVss.IsChecked; $j.CopyTemp = [bool]$E.ChkTemp.IsChecked
    $j.Monitor = [bool]$E.ChkMon.IsChecked; $j.Verify = [bool]$E.ChkVerify.IsChecked; $j.Compress = [bool]$E.ChkCompress.IsChecked
    $j.StopIfUnreachable = [bool]$E.ChkUnreach.IsChecked; $j.Restartable = [bool]$E.ChkZB.IsChecked; $j.SkipJunctions = [bool]$E.ChkXJ.IsChecked; $j.Unbuffered = [bool]$E.ChkJ.IsChecked
    $j.AlwaysSimulate = [bool]$E.ChkSimOnly.IsChecked
    $j.Filters = @(@($E.FolderRows) + @($E.FileRows) | Where-Object { $_ } | ForEach-Object { [pscustomobject]@{ Type = $_.Type; Rule = $_.Rule; Pattern = $_.Pattern } })
    # schedule
    if ($E.RbSchOnce.IsChecked) {
        $j.ScheduleType = 'Once'
        $date = $E.DpOnce.SelectedDate; if (-not $date) { $date = (Get-Date).Date }
        $t = Get-RcsTimePickerValue $E.CmbOnceHour $E.CmbOnceMin $E.CmbOnceAmPm; if ($null -eq $t) { $t = [TimeSpan]::FromHours(22) }
        $j.ScheduleStart = ($date.Date + $t).ToString('yyyy-MM-ddTHH:mm', [Globalization.CultureInfo]::InvariantCulture)
    } elseif ($E.RbSchRepeat.IsChecked -and $E.Sched.Type) {
        $j.ScheduleType = $E.Sched.Type
        $j.ScheduleStart = $E.Sched.Start.ToString('yyyy-MM-ddTHH:mm', [Globalization.CultureInfo]::InvariantCulture)
        $j.ScheduleDays = @($E.Sched.Days)
    } else { $j.ScheduleType = 'Manual' }
    $j.Concurrency = $(if ($E.CmbConcurrency.SelectedIndex -eq 1) { 'Exclusive' } else { 'Alongside' })
    $j.EmailEnabled = [bool]$E.ChkMail.IsChecked; $j.EmailOnSuccess = [bool]$E.ChkMailOk.IsChecked; $j.EmailOnWarning = [bool]$E.ChkMailWarn.IsChecked
    $j.EmailOnFailure = [bool]$E.ChkMailFail.IsChecked; $j.EmailAttachLog = [bool]$E.ChkMailLog.IsChecked
    $j.EmailServer = $(if ($E.CmbMailServer.SelectedIndex -gt 0) { [string]$E.CmbMailServer.SelectedItem } else { '' })
    $j.EmailTo = $E.TxtMailTo.Text.Trim(); $j.EmailCc = $E.TxtMailCc.Text.Trim()
    $j.KeepLog = [bool]$E.ChkLog.IsChecked
    $j.LogPath = $E.TxtLogPath.Text.Trim()
    $j.LogLevel = $(switch ($E.CmbLogLevel.SelectedIndex) { 1 { 'Minimal' } 2 { 'Verbose' } default { 'Standard' } })
    $j.LogAppend = [bool]$E.ChkLogAppend.IsChecked
    $j.LogMaxMB = $(if ($E.ChkLogSize.IsChecked) { ConvertTo-RcsInt $E.TxtLogMax.Text 100 } else { 0 })
    $j.LogKeepDays = ConvertTo-RcsInt $E.TxtLogKeep.Text 90
    $j.Retries = ConvertTo-RcsInt $E.TxtRetries.Text 3; $j.WaitSec = ConvertTo-RcsInt $E.TxtWait.Text 5
    $j.Depth = $(if ($E.ChkDepth.IsChecked) { [Math]::Max(1, (ConvertTo-RcsInt $E.TxtDepth.Text 1)) } else { 0 })
    $j.IpgMs = ConvertTo-RcsInt $E.TxtIpg.Text 0
    if ($E.ChkAgeSize.IsChecked) {
        $j.MaxAgeDays = ConvertTo-RcsInt $E.TxtMaxAge.Text 0; $j.MinAgeDays = ConvertTo-RcsInt $E.TxtMinAge.Text 0
        $j.MaxSizeMB = ConvertTo-RcsDouble $E.TxtMaxSize.Text; $j.MinSizeMB = ConvertTo-RcsDouble $E.TxtMinSize.Text
    } else { $j.MaxAgeDays = 0; $j.MinAgeDays = 0; $j.MaxSizeMB = 0; $j.MinSizeMB = 0 }
    $j.PreScript = $E.TxtPre.Text.Trim(); $j.PostScript = $E.TxtPost.Text.Trim()
    $j.PostWhen = $(switch ($E.CmbPostWhen.SelectedIndex) { 1 { 'Always' } 2 { 'Failure' } default { 'Success' } })
    $j.ExtraSwitches = $E.TxtExtra.Text.Trim()
    return $j
}

function Update-RcsEditorPreview {
    $E = $script:Ed
    if (-not $E -or $E.Loading) { return }
    try {
        $j = Read-RcsEditorToJob
        $issues = @(Get-RcsIssues $j)
        $E.Issues = $issues
        $rows = New-Object System.Collections.ArrayList
        for ($i = 0; $i -lt $issues.Count; $i++) {
            $x = $issues[$i]
            $bg = switch ($x.Level) { 'Error' { 'DangerSoftBrush' } 'Warning' { 'WarnSoftBrush' } default { 'AccentSoftBrush' } }
            $fg = switch ($x.Level) { 'Error' { 'DangerBrush' } 'Warning' { 'WarnBrush' } default { 'AccentBrush' } }
            [void]$rows.Add([pscustomobject]@{ Title = $x.Title; Body = $x.Body; Glyph = $(if ($x.Level -eq 'Info') { 'i' } else { '!' })
                Bg = $E.Win.Resources[$bg]; Fg = $E.Win.Resources[$fg]; FixLabel = $x.FixLabel; Index = $i
                FixVisibility = $(if ($x.Fix) { 'Visible' } else { 'Collapsed' }) })
        }
        if (-not $rows.Count) { [void]$rows.Add([pscustomobject]@{ Title = 'No known problems'; Body = 'This doesn''t guarantee success. Preview to see exactly what will happen.'; Glyph = '✓'; Bg = $E.Win.Resources['OkSoftBrush']; Fg = $E.Win.Resources['OkBrush']; FixLabel = ''; Index = -1; FixVisibility = 'Collapsed' }) }
        $E.LstIssues.ItemsSource = $rows
        $errs = @($issues | Where-Object { $_.Level -eq 'Error' }).Count
        $warns = @($issues | Where-Object { $_.Level -eq 'Warning' }).Count
        if ($errs) { $E.TxtStatus.Text = "Fix $errs"; $E.BdgStatus.Background = $E.Win.Resources['DangerSoftBrush']; $E.TxtStatus.Foreground = $E.Win.Resources['DangerBrush'] }
        elseif ($warns) { $E.TxtStatus.Text = "Review $warns"; $E.BdgStatus.Background = $E.Win.Resources['WarnSoftBrush']; $E.TxtStatus.Foreground = $E.Win.Resources['WarnBrush'] }
        else { $E.TxtStatus.Text = 'Ready'; $E.BdgStatus.Background = $E.Win.Resources['OkSoftBrush']; $E.TxtStatus.Foreground = $E.Win.Resources['OkBrush'] }

        $cmd = Get-RcsCommand $j -Simulate:([bool]$j.AlwaysSimulate) -LogPath (Get-RcsLogPath $j)
        $E.TxtCmd.Text = 'robocopy ' + (Get-RcsCommandLine $cmd)
        $E.LstSummary.ItemsSource = @(Get-RcsSummary $j)
        $eff = Get-RcsEffectiveDestination $j
        $E.TxtLandsIn.Text = $(if ($eff) { "Files land in  $eff" } else { '' })
        # what the thread count means
        $t = [int]$j.Threads
        $E.TxtThreadHint.Text = $(if ($t -eq 1) { 'One file at a time (best for a few huge files or a slow link)' }
            elseif ($t -le 4) { 'Light: large files, slow links or busy servers' }
            elseif ($t -le 16) { $(if ($t -eq 8) { 'Robocopy default: good for most jobs' } else { 'Balanced: good for most jobs' }) }
            elseif ($t -le 32) { 'Heavy: many small files on fast storage' }
            else { 'Very heavy: many small files on fast disks and network only' })
        # enable/disable dependent fields
        $E.TxtDepth.IsEnabled = [bool]$E.ChkDepth.IsChecked
        $E.TxtLogMax.IsEnabled = [bool]$E.ChkLogSize.IsChecked
        foreach ($n in 'TxtMaxAge','TxtMinAge','TxtMaxSize','TxtMinSize') { $E[$n].IsEnabled = [bool]$E.ChkAgeSize.IsChecked }
        foreach ($n in 'DpOnce','CmbOnceHour','CmbOnceMin','CmbOnceAmPm') { $E[$n].IsEnabled = [bool]$E.RbSchOnce.IsChecked }
        $E.TxtSchSummary.Text = $(if ($E.Sched.Type) { Get-RcsScheduleText $E.Sched } else { '' })
        # one-line advisor summary for the bottom bar
        $first = @($issues | Where-Object { $_.Level -eq 'Error' }) + @($issues | Where-Object { $_.Level -eq 'Warning' })
        $E.TxtStatusLine.Text = $(if ($first.Count) { $first[0].Title + $(if ($first.Count -gt 1) { "   (+$($first.Count - 1) more)" } else { '' }) } else { ($cmd.Source + '  →  ' + $cmd.Destination) })
    } catch {
        $E.TxtCmd.Text = "Preview error: $($_.Exception.Message)"
    }
}
#endregion

#region ===== Jobs page =====
$script:Runs = @{}              # JobId -> current/last run in this session
$script:ProgressWindows = @{}   # RunId -> window

function Get-RcsSelectedJobs {
    $sel = @($script:M.GridJobs.SelectedItems)
    return @($sel | ForEach-Object { $_.Job })
}

function Get-RcsRowState($Job) {
    $run = $script:Runs[[int]$Job.Id]
    $st = @{ Text = ''; Brush = 'MutedBrush'; Busy = $false; Value = 0 }
    if ($run -and -not $run.Finalized) {
        switch ($run.State) {
            'Queued'   { $st.Text = $run.StateText; $st.Brush = 'AccentBrush' }
            'Starting' { $st.Text = 'Starting'; $st.Brush = 'AccentBrush'; $st.Busy = $true }
            'Estimating' { $st.Text = 'Counting files'; $st.Brush = 'AccentBrush'; $st.Busy = $true }
            'Running'  {
                $pct = Get-RcsRunPercent $run
                if ($pct -ge 0 -and -not $run.Simulate) {
                    $left = Get-RcsRunSecondsLeft $run
                    $st.Text = ('{0:0}%' -f [Math]::Floor($pct)) + $(if ($left -ge 0) { ' · ' + (Format-RcsDuration ([TimeSpan]::FromSeconds([Math]::Ceiling($left)))) + ' left' } else { '' })
                    $st.Value = $pct
                } else { $st.Text = $(if ($run['CheckOnly']) { 'Checking' } elseif ($run.Simulate) { 'Previewing' } else { 'Running' }) + " · $($run.Copied) files"; $st.Busy = $true }
                $st.Brush = 'AccentBrush'
            }
            'Paused'   { $st.Text = "Paused · $($run.Copied) files"; $st.Brush = 'WarnBrush' }
            default    { $st.Text = $run.StateText; $st.Brush = 'AccentBrush'; $st.Busy = $true }
        }
        if ($run.StopRequested) { $st.Text = 'Stopping'; $st.Brush = 'DangerBrush' }
        return $st
    }
    if (-not $Job.Enabled) { $st.Text = 'Disabled'; return $st }
    switch ($Job.LastResult) {
        'Successful' { $st.Text = 'Successful'; $st.Brush = 'OkBrush'; $st.Value = 100 }
        'Warnings'   { $st.Text = 'Completed with warnings'; $st.Brush = 'WarnBrush'; $st.Value = 100 }
        'Failed'     { $st.Text = "Failed (exit $($Job.LastExit))"; $st.Brush = 'DangerBrush'; $st.Value = 100 }
        'Stopped'    { $st.Text = 'Stopped'; $st.Brush = 'WarnBrush'; $st.Value = 100 }
        default      { $st.Text = 'Not run yet' }
    }
    return $st
}

function New-RcsJobRow($Job) {
    $mode = switch ($Job.Mode) { 'Changes' { 'Changes' } 'Structure' { 'Folders' } 'All' { 'Copy all' } default { $Job.Mode } }
    $danger = $Job.Mode -in @('Mirror','Move')
    $row = [pscustomobject]@{
        Job = $Job; Id = $Job.Id; Name = $Job.Name; Description = $Job.Description
        Source = $Job.Source; DestText = '→ ' + (Get-RcsEffectiveDestination $Job)
        ModeText = $mode; ModeBg = (Get-RcsBrush $(if ($danger) { 'DangerSoftBrush' } else { 'AccentSoftBrush' })); ModeFg = (Get-RcsBrush $(if ($danger) { 'DangerBrush' } else { 'AccentBrush' }))
        LastRunText = ''; NextRunText = (Get-RcsNextRunText $Job); StateText = ''; Dot = $null; Busy = $false; ProgressValue = 0
        LogLinkText = ''; EnabledMark = ''; EnabledFg = $null; EnabledBg = $null; EnabledTip = ''
    }
    Update-RcsJobRow $row
    return $row
}

# Next run comes from Task Scheduler; refreshed after a schedule is saved and every 30 seconds.
function Update-RcsNextRunTexts {
    try { Update-RcsTaskCache } catch { $script:RcsTaskCache = @() }
    $changed = $false
    foreach ($r in @($script:JobRows)) {
        $t = Get-RcsNextRunText $r.Job
        if ($t -ne $r.NextRunText) { $r.NextRunText = $t; $changed = $true }
    }
    if ($changed) { $script:M.GridJobs.Items.Refresh() }
}

function Update-RcsJobRow($Row) {
    $j = $Row.Job
    $st = Get-RcsRowState $j
    $Row.StateText = $st.Text; $Row.Dot = Get-RcsBrush $st.Brush; $Row.Busy = $st.Busy; $Row.ProgressValue = $st.Value
    $Row.LastRunText = ''
    if ($j.LastRun) { try { $Row.LastRunText = ([datetime]$j.LastRun).ToString('M/d h:mm tt') } catch {} }
    $Row.LogLinkText = $(if ($j.LastLog) { 'Open' } else { '' })
    if ($j.Enabled) { $Row.EnabledMark = [string][char]0x2713; $Row.EnabledFg = Get-RcsBrush 'OkBrush'; $Row.EnabledBg = Get-RcsBrush 'OkSoftBrush'; $Row.EnabledTip = 'Enabled: runs on its schedule and can be started' }
    else { $Row.EnabledMark = [string][char]0x2715; $Row.EnabledFg = Get-RcsBrush 'DangerBrush'; $Row.EnabledBg = Get-RcsBrush 'DangerSoftBrush'; $Row.EnabledTip = 'Disabled: won''t run on its schedule or from Start (right-click > Enable / disable job)' }
}

function Import-RcsJobsUi {
    $script:Jobs = Import-RcsJobs
    try { Update-RcsTaskCache } catch { $script:RcsTaskCache = @() }
    $rows = New-Object System.Collections.ObjectModel.ObservableCollection[object]
    foreach ($j in ($script:Jobs | Sort-Object { [int]$_.Id })) { $rows.Add((New-RcsJobRow $j)) }
    $script:JobRows = $rows
    $script:M.GridJobs.ItemsSource = $rows
    $view = [System.Windows.Data.CollectionViewSource]::GetDefaultView($rows)
    $view.Filter = [Predicate[object]]{
        param($o)
        $q = $script:M.TxtSearch.Text
        if ([string]::IsNullOrWhiteSpace($q)) { return $true }
        $q = $q.Trim()
        foreach ($v in @($o.Name, $o.Source, $o.DestText, $o.Description, [string]$o.Id)) {
            if ($v -and ([string]$v).IndexOf($q, [StringComparison]::OrdinalIgnoreCase) -ge 0) { return $true }
        }
        return $false
    }
    $script:M.EmptyJobs.Visibility = $(if ($rows.Count) { 'Collapsed' } else { 'Visible' })
    Update-RcsJobsFooter
}

function Update-RcsJobsGrid([switch]$Full) {
    if ($Full) { $sel = @(Get-RcsSelectedJobs | ForEach-Object { $_.Id }); Import-RcsJobsUi
        foreach ($r in $script:JobRows) { if ($sel -contains $r.Id) { [void]$script:M.GridJobs.SelectedItems.Add($r) } }
        return }
    $sig = ''
    foreach ($r in $script:JobRows) { Update-RcsJobRow $r; $sig += "$($r.Id):$($r.StateText)|" }
    if ($sig -ne $script:LastGridSig) { $script:LastGridSig = $sig; $script:M.GridJobs.Items.Refresh() }
    Update-RcsJobsFooter
}

function Update-RcsJobsFooter {
    $active = @($script:Runs.Values | Where-Object { -not $_.Finalized })
    $running = @($active | Where-Object { $_.State -in @('Starting','Running','Paused') }).Count
    $queued = @($active | Where-Object { $_.State -eq 'Queued' }).Count
    $max = [int]$script:Settings.MaxConcurrent
    $script:M.TxtSlots.Text = "$running of $max running" + $(if ($queued) { " · $queued waiting" } else { '' })
    $script:M.TxtJobsFooter.Text = "$(@($script:Jobs).Count) jobs · $running running · $queued waiting"
    $caps = Get-RcsCapabilities
    $script:M.TxtHeaderStatus.Text = $(if ($caps.Found) { "robocopy $($caps.Version)" } else { 'robocopy.exe not found' }) + $(if (Test-RcsIsAdmin) { ' · administrator' } else { '' })
}

function Save-RcsJobsUi { Save-RcsJobs $script:Jobs }

function Export-RcsJobsUi {
    $sel = @(Get-RcsSelectedJobs)
    if (-not $sel.Count) { $sel = @($script:Jobs) }
    if (-not $sel.Count) { Show-RcsToast 'There are no jobs to export yet.'; return }
    $name = $(if ($sel.Count -eq 1) { ([string]$sel[0].Name -replace '[\\/:*?"<>|]', '_') } else { "RoboCopy jobs $($env:COMPUTERNAME)" })
    $p = Select-RcsSaveFile 'RoboCopy Studio Pro jobs (*.rcsjob)|*.rcsjob' "$name.rcsjob"
    if (-not $p) { return }
    Export-RcsJobFile $sel $p
    $what = $(if ($sel.Count -eq 1) { "'$($sel[0].Name)'" } else { "$($sel.Count) jobs" })
    Show-RcsToast "Exported $what to $p. On the other computer, click Import…; passwords aren't included." 'Ok'
}

function Import-RcsJobFileUi {
    $p = Select-RcsOpenFile 'RoboCopy Studio Pro jobs (*.rcsjob)|*.rcsjob|All files (*.*)|*.*'
    if (-not $p) { return }
    try { $r = Read-RcsJobFile $p $script:Jobs }
    catch { Show-RcsToast $_.Exception.Message 'Warn'; return }
    $new = @($r.Jobs)
    if (-not $new.Count) { Show-RcsToast 'That file has no jobs in it.' 'Warn'; return }
    $script:Jobs = Import-RcsJobs                   # reload so a concurrent save isn't lost
    foreach ($j in $new) { $j.Id = Get-RcsNextJobId $script:Jobs; [void]$script:Jobs.Add($j) }
    Save-RcsJobsUi; Update-RcsJobsGrid -Full
    $n = Get-RcsImportNotes $new
    $msg = "Added $($new.Count) job$(if ($new.Count -ne 1) { 's' }) from $(if ($r.From) { $r.From } else { 'the file' })$(if ($r.AppVersion) { " (made with v$($r.AppVersion))" }). They start disabled, so nothing runs until you've checked them; set Job status to Enabled in each job."
    if ($n.MissingCreds.Count) { $msg += "`n`nAdd these credentials on this computer (Settings › Credentials, or + Add New in the job): $($n.MissingCreds -join ', '). Until then the jobs connect as you." }
    if ($n.MissingMail.Count) { $msg += "`n`nAdd these mail servers (Settings › Email servers): $($n.MissingMail -join ', '). Until then the default server is used." }
    if ($n.Scheduled.Count) { $msg += "`n`nScheduled jobs need their Windows task created here: open each one and click Save. ($($n.Scheduled -join ', '))" }
    if ($n.Scripts.Count) { $msg += "`n`nThese jobs run pre- or post-run scripts; check the script paths exist here before enabling: $($n.Scripts -join ', ')." }
    # Only keep the dialog when there's something to do on this computer; otherwise a notice is enough.
    if ($n.MissingCreds.Count -or $n.MissingMail.Count -or $n.Scheduled.Count -or $n.Scripts.Count) { Show-RcsMessage $msg 'Import jobs' | Out-Null } else { Show-RcsToast $msg 'Ok' }
}

function Start-RcsJobsUi($Jobs, [bool]$Simulate) {
    $askedSim = $Simulate
    foreach ($job in @($Jobs)) {
        $Simulate = $askedSim
        $existing = $script:Runs[[int]$job.Id]
        if ($existing -and -not $existing.Finalized) { Show-RcsToast "'$($job.Name)' is already running or waiting."; continue }
        if (-not $Simulate -and -not $job.Enabled) { Show-RcsToast "'$($job.Name)' is disabled. Turn it on with Enable / disable first." 'Warn'; continue }
        $errs = @(@(Get-RcsIssues $job -ForRun) | Where-Object { $_.Level -eq 'Error' })
        if ($errs.Count) { Show-RcsToast ("'$($job.Name)' can't run yet: " + (($errs | ForEach-Object Title) -join '; ') + '. Open it to fix.') 'Warn'; continue }
        if ($job.AlwaysSimulate) { $Simulate = $true }   # 'Simulate job' is ticked: never a real run
        $destructive = $job.Mode -in @('Mirror','Move')
        if ($destructive -and -not $Simulate) {
            # Fresh dry run first; the review dialog decides whether the real run starts. It always lists every item and
            # prints robocopy's summary (whatever the job's log settings), so the delete count is known, never guessed.
            $check = Copy-RcsJob $job
            if ($check.LogLevel -eq 'Minimal') { $check.LogLevel = 'Standard' }
            $check.ExtraSwitches = ([string]$check.ExtraSwitches -replace '(?i)(^|\s)/(NJS|NJH|NFL|NDL)(?=\s|$)', ' ').Trim()
            $run = Start-RcsBackgroundRun $check $true
            $run.ThenReview = $true
            $run.JobSnapshot = ($job | ConvertTo-Json -Depth 8 -Compress)
            $run.CheckOnly = $true   # shown as "Checking" in the list; no window (Show progress opens one)
            $script:Runs[[int]$job.Id] = $run
        } else {
            $run = Start-RcsBackgroundRun $job $Simulate
            $script:Runs[[int]$job.Id] = $run
            if ($Simulate) { Show-RcsProgress $run }
        }
    }
    Update-RcsJobsGrid
}

function Stop-RcsJobsUi($Jobs) {
    foreach ($job in @($Jobs)) {
        $run = $script:Runs[[int]$job.Id]
        if ($run -and -not $run.Finalized) { Stop-RcsRun $run }
    }
    Update-RcsJobsGrid
}

function Switch-RcsPauseUi($Jobs) {
    foreach ($job in @($Jobs)) {
        $run = $script:Runs[[int]$job.Id]
        if (-not $run -or $run.Finalized) { continue }
        if ($run.Paused) { [void](Resume-RcsRun $run) }
        elseif ($run.State -eq 'Running') {
            if (-not (Suspend-RcsRun $run)) { Show-RcsToast "Couldn't pause '$($job.Name)'." 'Warn' }
        }
    }
    Update-RcsJobsGrid
}

function Edit-RcsJobUi($Job) {
    if ($Job) {
        $run = $script:Runs[[int]$Job.Id]
        if ($run -and -not $run.Finalized) { Show-RcsToast "'$($Job.Name)' is running. Changes apply from its next run." }
    }
    $script:RcsSavedWithErrors = $null
    $r = Show-RcsJobEditor $Job
    if (-not $r) { return }
    $j = $r.Job
    # replace or add
    $idx = -1
    for ($i = 0; $i -lt $script:Jobs.Count; $i++) { if ([int]$script:Jobs[$i].Id -eq [int]$j.Id) { $idx = $i; break } }
    if ($idx -ge 0) { $script:Jobs[$idx] = $j } else { [void]$script:Jobs.Add($j) }
    Save-RcsJobsUi
    if ($script:RcsRunAsChanged) { $script:RcsTaskCredKeep = $true }   # the password typed for this job is reused for the others
    try { Sync-RcsSchedule $j } finally { $script:RcsTaskCredKeep = $false }
    if ($script:RcsRunAsChanged) { $script:RcsRunAsChanged = $false; if ($script:RcsSyncOk) { Update-RcsAllSchedulesUi $j } }
    $script:RcsTaskCred = $null
    Update-RcsNextRunTexts
    Update-RcsJobsGrid -Full
    if ($script:RcsSavedWithErrors) {
        Show-RcsToast ("Saved. '$($j.Name)' won't run until this is fixed: " + ($script:RcsSavedWithErrors -join '; ') + '.') 'Warn'
        $script:RcsSavedWithErrors = $null
    }
    if ($r.Action -eq 'Run') { Start-RcsJobsUi @($j) $false }
    elseif ($r.Action -eq 'Simulate') { Start-RcsJobsUi @($j) $true }
}

function Sync-RcsSchedule($Job) {
    $script:RcsSyncOk = $false   # set when the schedule really exists afterwards (callers that loop stop on a failure)
    try {
        if ($Job.ScheduleType -eq 'Manual') { Unregister-RcsJobTask $Job; $script:RcsSyncOk = $true; return }
        if (-not (Test-RcsIsAdmin) -and (Test-RcsTaskNeedsAdmin)) {
            $ans = Show-RcsMessage "The job was saved, but its schedule runs as $(Get-RcsTaskAccountText), and creating that needs administrator rights.`n`nRestart RoboCopy Studio Pro as administrator now? Then open the job and save it again.`n`nTip: schedules that run as you (Set Schedule > Run as: Me) need no administrator rights." 'Schedule not created' 'YesNo' 'Warning'
            if ($ans -eq 'Yes') { Restart-RcsAsAdmin }
            return
        }
        $cred = $null
        $acct = ([string]$script:Settings.TaskAccount).Trim()
        $logon = Get-RcsTaskLogon
        if ($logon -eq 'Password' -and $Job.Enabled) {
            if ($script:RcsTaskCred -and $script:RcsTaskCred.UserName -ieq $acct) { $cred = $script:RcsTaskCred }
            else {
                $in = Show-RcsInput @{ Prompt = "Password for $acct, so this schedule can run even when it's signed out. Windows Task Scheduler stores it; RoboCopy Studio Pro does not.`n`nTo skip this, tick 'Only while that account is signed in' in Settings > Scheduled runs."; Label3 = 'Password' }
                if (-not $in -or -not $in.Value3) { Show-RcsToast 'No password entered, so the schedule was not created.' 'Warn'; return }
                $cred = New-Object System.Management.Automation.PSCredential($acct, (ConvertTo-SecureString $in.Value3 -AsPlainText -Force))
                if ($script:RcsTaskCredKeep) { $script:RcsTaskCred = $cred }
            }
        }
        if ($logon -eq 'SYSTEM') {
            # A SYSTEM task runs this script, its data and hook scripts with full rights: they must not be editable by ordinary users.
            $paths = @((Get-RcsScriptPath), $script:DataDir, $script:JobsFile) + @($Job.PreScript, $Job.PostScript | Where-Object { $_ })
            $open = @($paths | Where-Object { Test-RcsWritableByNonAdmins ([Environment]::ExpandEnvironmentVariables($_)) })
            if ($open.Count) {
                $ans = Show-RcsMessage ("These can be changed by non-admin users, and the schedule would run them as Local System:`n`n- " + ($open -join "`n- ") + "`n`nKeep the app in an admin-only folder (for example C:\Tools\RoboCopyStudioPro), or run schedules as a service account. Create the schedule anyway?") 'Security check' 'YesNo' 'Warning'
                if ($ans -ne 'Yes') { return }
            }
        }
        $reg = Register-RcsJobTask $Job $cred
        $made = @(Get-RcsTaskList | Where-Object { $_.TaskName -like "RoboCopy Studio Pro - $($Job.Id) - *" })
        if ($made.Count) { $script:RcsSyncOk = $true }
        else {
            # Say exactly what happened, so it can be fixed: what Windows returned, and what the Task Scheduler folder holds.
            $d = New-Object System.Collections.Generic.List[string]
            $d.Add("Schedule: $($Job.ScheduleType) $($Job.ScheduleStart)  ·  enabled: $($Job.Enabled)  ·  run as: $(Get-RcsTaskAccountText)")
            $d.Add("Admin: $(Test-RcsIsAdmin)  ·  user: $(Get-RcsMyAccount)")
            if ($null -eq $reg) { $d.Add('Windows returned nothing when asked to create it.') }
            else { foreach ($t in @($reg)) { $d.Add("Windows returned: '$($t.TaskPath)$($t.TaskName)', state $($t.State)") } }
            try {
                $svc = New-Object -ComObject Schedule.Service; $svc.Connect()
                $names = @(); try { $names = @($svc.GetFolder($script:RcsTaskPath.TrimEnd('\')).GetTasks(1) | ForEach-Object { $_.Name }) } catch { $d.Add("Task Scheduler folder: $($_.Exception.Message)") }
                $d.Add("Tasks in $($script:RcsTaskPath): " + $(if ($names.Count) { $names -join '; ' } else { 'none' }))
            } catch { $d.Add("Couldn't read Task Scheduler: $($_.Exception.Message)") }
            $all = @(Get-ScheduledTask -ErrorAction SilentlyContinue | Where-Object { $_.TaskName -like "RoboCopy Studio Pro - $($Job.Id) - *" })
            if ($all.Count) { $d.Add('Found elsewhere: ' + (($all | ForEach-Object { "$($_.TaskPath)$($_.TaskName)" }) -join '; ')) }
            $text = $d -join "`n"
            try { Add-Content -LiteralPath (Join-Path $script:DataDir 'schedule-errors.log') -Value ("{0}  job {1}: schedule missing after save`n{2}" -f (Get-Date).ToString('s'), $Job.Id, $text) -Encoding UTF8 } catch {}
            Show-RcsMessage "The job was saved, but its schedule wasn't found afterwards.`n`n$text`n`nThis is also in schedule-errors.log in the data folder. Press Ctrl+C to copy this message." 'Schedule' 'OK' 'Warning' | Out-Null
        }
    } catch {
        $why = $_.Exception.Message
        if (-not (Test-RcsIsAdmin) -and ($why -match 'denied|0x80070005' -or $_.Exception.HResult -eq -2147024891)) {
            # Usually a task made earlier by an administrator window, which a normal window may not change; or a PC that only lets admins create tasks.
            $ans = Show-RcsMessage "Windows didn't let this window change the schedule (access is denied). That happens when the job's schedule was created earlier by an administrator window, or when this PC only lets administrators create scheduled tasks.`n`nRestart RoboCopy Studio Pro as administrator now? Then open the job and save it again." 'Schedule needs administrator rights' 'YesNo' 'Warning'
            try { Add-Content -LiteralPath (Join-Path $script:DataDir 'schedule-errors.log') -Value ("{0}  job {1} ({2}): {3}" -f (Get-Date).ToString('s'), $Job.Id, $Job.Name, $why) -Encoding UTF8 } catch {}
            if ($ans -eq 'Yes') { Restart-RcsAsAdmin }
            return
        }
        try { Add-Content -LiteralPath (Join-Path $script:DataDir 'schedule-errors.log') -Value ("{0}  job {1} ({2}), run as {3}: {4}" -f (Get-Date).ToString('s'), $Job.Id, $Job.Name, (Get-RcsTaskAccountText), $why) -Encoding UTF8 } catch {}
        Show-RcsMessage "The job was saved, but Windows refused its schedule:`n`n$why`n`nRun as: $(Get-RcsTaskAccountText). The details are also in schedule-errors.log in the data folder." 'Schedule' 'OK' 'Warning' | Out-Null
    }
}

# After the run-as account changes, existing schedules still use the old one until they're created again.
function Update-RcsAllSchedulesUi($Except = $null) {
    $jobs = @($script:Jobs | Where-Object { $_.ScheduleType -ne 'Manual' -and $_.Enabled -and (-not $Except -or [int]$_.Id -ne [int]$Except.Id) })
    if (-not $jobs.Count) { return }
    $script:RcsTaskCredKeep = $true
    $ok = 0
    try {
        foreach ($j in $jobs) {
            Sync-RcsSchedule $j
            if (-not $script:RcsSyncOk) { break }   # cancelled or refused: don't ask again for every other job
            $ok++
        }
    } finally { $script:RcsTaskCredKeep = $false; $script:RcsTaskCred = $null }
    Update-RcsTaskCache; Update-RcsJobsGrid -Full
    $s = { param($n) "$n other schedule$(if ($n -ne 1) { 's' })" }
    if ($ok -eq $jobs.Count) { Show-RcsToast "Updated $(& $s $ok) to run as $(Get-RcsTaskAccountText)." 'Ok' }
    else { Show-RcsToast "Updated $(& $s $ok); $($jobs.Count - $ok) still run as the previous account. Open each one and click Save to update it." 'Warn' }
}

function Remove-RcsJobsUi($Jobs) {
    $Jobs = @($Jobs); if (-not $Jobs.Count) { return }
    $names = ($Jobs | ForEach-Object { "- $($_.Name)" }) -join "`n"
    if ((Show-RcsMessage "Delete these jobs?`n`n$names`n`nTheir schedules are removed too. History and logs are kept." 'Delete jobs' 'YesNo' 'Warning') -ne 'Yes') { return }
    foreach ($j in $Jobs) {
        $run = $script:Runs[[int]$j.Id]
        if ($run -and -not $run.Finalized) { Show-RcsToast "'$($j.Name)' is running; stop it first." 'Warn'; continue }
        try { Unregister-RcsJobTask $j } catch {}
        $item = $script:Jobs | Where-Object { [int]$_.Id -eq [int]$j.Id } | Select-Object -First 1
        if ($item) { [void]$script:Jobs.Remove($item) }
    }
    Save-RcsJobsUi; Update-RcsJobsGrid -Full
}

function Copy-RcsJobUi($Job) {
    if (-not $Job) { return }
    $c = Copy-RcsJob $Job
    $c.Id = Get-RcsNextJobId $script:Jobs
    $c.Name = "Copy of $($Job.Name)"; $c.Enabled = $false; $c.ScheduleType = 'Manual'
    if ($c.PSObject.Properties['DeleteApproval']) { $c.DeleteApproval = $null }
    $c.LastRun = ''; $c.LastResult = ''; $c.LastExit = $null; $c.LastLog = ''
    [void]$script:Jobs.Add($c); Save-RcsJobsUi; Update-RcsJobsGrid -Full
}

function Switch-RcsEnabledUi($Jobs) {
    foreach ($j in @($Jobs)) {
        $j.Enabled = -not $j.Enabled
        try {
            $script:RcsTaskCache = $null
            $t = Get-RcsJobTask $j
            if ($t) { $t.Com.Enabled = [bool]$j.Enabled }
            elseif ($j.Enabled -and $j.ScheduleType -ne 'Manual') { Sync-RcsSchedule $j }   # saved while disabled: no task yet
        } catch {}
    }
    Save-RcsJobsUi; Update-RcsNextRunTexts; Update-RcsJobsGrid -Full
}

function Open-RcsLog([string]$Path, $Entry = $null) {
    if ($Path -and (Test-Path -LiteralPath $Path)) { Start-Process -FilePath 'notepad.exe' -ArgumentList ('"' + $Path + '"'); return }
    if ($Entry -and $Entry.Meaning) {
        $tip = $(if ([string]$Entry.RunBy -match 'SYSTEM$' -and [string]$Entry.Meaning -match 'reachable') { "`n`nThis run was made as Local System, which reaches shares as the computer account. To use your own access, set Settings > Scheduled runs to your account (or use 'Run as' in the job's Set Schedule dialog)." } else { '' })
        Show-RcsMessage ("This run stopped before Robocopy started, so there's no log file.`n`n$($Entry.Meaning)`n`nRun by: $($Entry.RunBy)" + $tip) 'Run details' | Out-Null
        return
    }
    Show-RcsToast 'No log file yet for this job.'
}
#endregion

#region ===== Progress window =====
function Show-RcsProgress($Run) {
    if (-not $Run) { Show-RcsToast 'This job hasn''t run in this session yet. The History tab has earlier runs.'; return }
    $existing = $script:ProgressWindows[$Run.RunId]
    if ($existing) { $existing.Activate() | Out-Null; return }
    $w = New-RcsWindow $script:RcsProgressXaml
    $w.Owner = $script:Main
    $w.Tag = $Run
    $w.Title = "$($Run.JobName) — " + $(if ($Run.Simulate) { 'Preview' } else { 'Progress' })
    $w.FindName('TxtJob').Text = $Run.JobName + $(if ($Run.Simulate) { '  (preview — nothing is changed)' } else { '' })
    # A preview copies nothing, so its numbers are what Start *would* do.
    if ($Run.Simulate) {
        $w.FindName('LblCopied').Text = 'Files to copy'; $w.FindName('LblBytes').Text = 'Data to copy'
        $w.FindName('LblExtras').Text = $(if ($Run.Mode -eq 'Mirror') { 'Would delete' } else { 'Dest. only' })
    } else {
        $w.FindName('LblExtras').Text = $(if ($Run.Mode -eq 'Mirror') { 'Deleted' } else { 'Dest. only' })
    }
    $job = $script:Jobs | Where-Object { [int]$_.Id -eq [int]$Run.JobId } | Select-Object -First 1
    if ($job) { $w.FindName('TxtPaths').Text = "$($job.Source)   →   $(Get-RcsEffectiveDestination $job)" }
    $lines = New-Object System.Collections.ObjectModel.ObservableCollection[string]
    if ($Run.UiLines) { foreach ($l in $Run.UiLines) { $lines.Add($l) } }
    $w.FindName('LstOut').ItemsSource = $lines
    $w.Resources['RcsLines'] = $lines
    $view = [System.Windows.Data.CollectionViewSource]::GetDefaultView($lines)
    # Closure over this window only (no $script: access inside), so each progress window filters its own output.
    $fWin = $w
    $pred = {
        param($o)
        $f = $fWin.FindName('TxtFilter').Text
        if ($fWin.FindName('ChkErrorsOnly').IsChecked -and ($o -notmatch 'ERROR|FAILED|RETRY|MISMATCH')) { return $false }
        if ([string]::IsNullOrWhiteSpace($f)) { return $true }
        return (([string]$o).IndexOf($f, [StringComparison]::OrdinalIgnoreCase) -ge 0)
    }.GetNewClosure()
    $view.Filter = [Predicate[object]]$pred
    $applyFilter = {
        $win = [System.Windows.Window]::GetWindow($this)
        [System.Windows.Data.CollectionViewSource]::GetDefaultView($win.Resources['RcsLines']).Refresh()
    }
    $w.FindName('TxtFilter').Add_TextChanged($applyFilter)
    $w.FindName('ChkErrorsOnly').Add_Checked($applyFilter); $w.FindName('ChkErrorsOnly').Add_Unchecked($applyFilter)
    $w.FindName('BtnStop').Add_Click({
        $win = [System.Windows.Window]::GetWindow($this); $r = $win.Tag
        if ($r.Finalized) { return }
        Stop-RcsRun $r   # no confirmation: files already copied stay copied, and the job can simply be started again
    })
    $w.FindName('BtnPause').Add_Click({
        $win = [System.Windows.Window]::GetWindow($this); $r = $win.Tag
        if ($r.Paused) { [void](Resume-RcsRun $r) } else { [void](Suspend-RcsRun $r) }
    })
    $w.FindName('BtnOpenLog').Add_Click({ $r = ([System.Windows.Window]::GetWindow($this)).Tag; Open-RcsLog $r.LogPath })
    $w.FindName('BtnSkipEst').Add_Click({ $r = ([System.Windows.Window]::GetWindow($this)).Tag; $r.SkipEstimate = $true; if ($r.External) { Send-RcsLiveControl $r 'skip' }; $this.IsEnabled = $false })
    $w.Add_Closed({ $r = $this.Tag; $script:ProgressWindows.Remove($r.RunId) })
    $script:ProgressWindows[$Run.RunId] = $w
    Update-RcsProgressWindow $w
    $w.Show()
}

function Update-RcsProgressWindow($W) {
    $r = $W.Tag
    $lines = $W.Resources['RcsLines']
    $state = $r.State
    $label = switch ($state) {
        'Queued' { $r.StateText } 'Starting' { 'Starting' } 'Estimating' { 'Counting files' } 'Running' { $(if ($r.Simulate) { 'Previewing' } else { 'Running' }) } 'Paused' { 'Paused' }
        'Completed' { $(if ($r.Simulate) { 'Preview finished' } else { $r.Result }) } 'Failed' { 'Failed' } 'Cancelled' { 'Stopped' } default { $state }
    }
    if ($r.StopRequested -and -not $r.Done) { $label = 'Stopping' }
    $W.FindName('TxtState').Text = $label
    $key = switch ($state) { 'Completed' { $(if ($r.Result -eq 'Warnings') { 'Warn' } else { 'Ok' }) } 'Failed' { 'Danger' } 'Cancelled' { 'Warn' } 'Paused' { 'Warn' } default { 'Accent' } }
    $W.FindName('BdgState').Background = $W.Resources["$($key)SoftBrush"]
    $W.FindName('TxtState').Foreground = $W.Resources["$($key)Brush"]
    $el = [TimeSpan]::Zero
    if ($r.Started) { $end = $r.Ended; if (-not $end) { $end = Get-Date }; $el = $end - $r.Started }
    $W.FindName('TxtElapsed').Text = Format-RcsDuration $el
    $tf = [long]$r.TotalFiles; $tb = [long]$r.TotalBytes
    $shownBytes = $(if ($r.Done) { [long]$r.Bytes } else { [Math]::Max([long]$r.LiveBytes, [long]$r.Bytes) })
    $W.FindName('TxtCopied').Text = $(if ($tf -ge 0 -and -not $r.Done) { '{0:N0} of {1:N0}' -f $r.Copied, $tf } else { '{0:N0}' -f $r.Copied })
    $W.FindName('TxtBytes').Text = $(if ($tb -ge 0 -and -not $r.Done) { (Format-RcsBytes $shownBytes) + ' of ' + (Format-RcsBytes $tb) } else { Format-RcsBytes $shownBytes })
    $copyEl = $(if ($r.CopyStarted) { $end = $r.Ended; if (-not $end) { $end = Get-Date }; ($end - $r.CopyStarted).TotalSeconds } else { 0 })
    $avg = $(if ($copyEl -gt 2 -and $shownBytes -gt 0) { $shownBytes / $copyEl } else { 0 })
    $W.FindName('TxtSpeed').Text = $(if ($r.Done) { $(if ($avg -gt 0) { (Format-RcsBytes $avg) + '/s avg' } else { '—' }) }
        elseif ($state -eq 'Paused') { 'Paused' }
        elseif ([double]$r.Rate -gt 0) { (Format-RcsBytes ([double]$r.Rate)) + '/s' }
        elseif ($avg -gt 0) { (Format-RcsBytes $avg) + '/s' } else { '—' })
    $left = Get-RcsRunSecondsLeft $r
    $W.FindName('TxtLeft').Text = $(if ($r.Done) { 'Done' } elseif ($state -eq 'Estimating') { 'Counting…' } elseif ($state -eq 'Paused') { 'Paused' }
        elseif ($left -ge 0) { Format-RcsDuration ([TimeSpan]::FromSeconds([Math]::Ceiling($left))) } else { '—' })
    $skip = $W.FindName('BtnSkipEst')
    $skip.Visibility = $(if ($state -eq 'Estimating' -and -not $r.Done) { 'Visible' } else { 'Collapsed' })
    $W.FindName('TxtExtras').Text = '{0:N0}' -f $r.Extras
    $W.FindName('TxtRetries').Text = '{0:N0}' -f $r.Retries
    $W.FindName('TxtFailed').Text = '{0:N0}' -f $r.Failed
    $bar = $W.FindName('Bar'); $pctText = $W.FindName('TxtPct')
    $pct = Get-RcsRunPercent $r
    if ($r.Finalized -or $r.Done) {
        $bar.IsIndeterminate = $false
        if ($state -eq 'Completed') { $bar.Value = 100; $pctText.Text = '100%' }
        elseif ($r.LastPct -ge 0) { $bar.Value = $r.LastPct; $pctText.Text = ('{0:0}%' -f [Math]::Floor($r.LastPct)) }   # stopped or failed: show how far it got
        else { $bar.Value = 0; $pctText.Text = '' }
    }
    elseif ($pct -ge 0 -and $state -in @('Running','Paused')) { $bar.IsIndeterminate = $false; $bar.Value = $pct; $pctText.Text = ('{0:0}%' -f [Math]::Floor($pct)); $r.LastPct = $pct }
    else { $bar.IsIndeterminate = ($state -ne 'Paused' -and $state -ne 'Queued'); $pctText.Text = '' }
    if (-not $r.Done) {
        $W.FindName('TxtNote').Text = $(switch ($state) {
            'Estimating' { 'Counting what needs to be copied with a quick dry run (same settings, nothing is changed), so progress can show a percentage and time left. Click Skip counting to start straight away.' }
            { $_ -in 'Running','Paused' } {
                if ($tb -ge 0) { "Total from a dry run before the copy started. Speed and time left are measured from what Robocopy is writing right now, including large files still in progress." + $(if ($avg -gt 0) { " Average so far: $(Format-RcsBytes $avg)/s." } else { '' }) }
                elseif ($r.Simulate) { 'Preview: checking what Start would copy, update and delete. Nothing is changed.' }
                else { "No total for this run (counting was skipped or isn't used for this job), so progress shows activity. Speed is measured from what Robocopy is writing right now." }
            }
            default { '' } })
    }
    $W.FindName('BtnPause').Content = $(if ($r.Paused) { 'Resume' } else { 'Pause' })
    $W.FindName('BtnPause').IsEnabled = (-not $r.Done -and $state -in @('Running','Paused'))
    $W.FindName('BtnStop').IsEnabled = (-not $r.Done)
    if ($r.Done) {
        $note = $(if ($r.Simulate -and $r.State -eq 'Completed') { "Robocopy exit code $($r.ExitCode) (preview)." } else { "Robocopy exit code $($r.ExitCode): $($r.Meaning)." })
        if ($r.Simulate) {
            $note = $(if ($r.State -eq 'Completed') { Get-RcsPreviewSummary $r } else { "The preview didn't finish ($($r.Meaning)), so it can't say what Start would do. Nothing was changed." }) + "`n`n" + $note
        }
        if ($r.VerifyText) { $note += " Checksums: $($r.VerifyText)." }
        if ($r.MailStatus -and $r.MailStatus -ne 'Not sent') { $note += " Email: $($r.MailStatus)." }
        $W.FindName('TxtNote').Text = $note
    }
}

# Plain-language result of a preview: what Start would do to this pair of folders.
function Get-RcsPreviewSummary($r) {
    $n = { param($v, $one, $many) '{0:N0} {1}' -f [long]$v, $(if ([long]$v -eq 1) { $one } else { $many }) }
    $lines = New-Object System.Collections.Generic.List[string]
    $copied = [long]$r.Copied
    $lines.Add('Preview finished. Nothing was copied, changed or deleted. If you start this job now' + $(if ($copied) { " ($(Format-RcsBytes $r.Bytes) to copy):" } else { ':' }))
    if (-not $copied -and -not [long]$r.Extras) { $lines.Add('  •  Nothing to do: the destination already matches the source.') }
    else {
        if ([long]$r.NewFiles)   { $lines.Add("  •  $(& $n $r.NewFiles 'new file' 'new files') would be copied.") }
        if ([long]$r.Updated)    { $lines.Add("  •  $(& $n $r.Updated 'file' 'files') would be updated (changed in the source).") }
        if ([long]$r.OlderFiles) { $lines.Add("  •  Conflict: $(& $n $r.OlderFiles 'file is' 'files are') newer in the destination than in the source. Unless the job skips newer destination files, the older source copy would replace it.") }
        if (-not ([long]$r.NewFiles + [long]$r.Updated + [long]$r.OlderFiles) -and $copied) { $lines.Add("  •  $(& $n $copied 'file' 'files') would be copied.") }
        if ([long]$r.Extras) {
            switch ($r.Mode) {
                'Mirror' { $lines.Add("  •  $(& $n $r.Extras 'item' 'items') in the destination $(if ([long]$r.Extras -eq 1) { "isn't" } else { "aren't" }) in the source and would be DELETED.") }
                default  { $lines.Add("  •  $(& $n $r.Extras 'item exists' 'items exist') only in the destination and would be left alone.") }
            }
        }
        if ($r.Mode -eq 'Move' -and $copied) { $lines.Add("  •  The copied files would be DELETED from the source afterwards (Move).") }
    }
    $ff = $r['FooterFiles']
    $same = $(if ($ff) { [long]$ff.Skipped } else { [long]$r.SameFiles })
    if ($same) { $lines.Add("  •  $(& $n $same 'file is' 'files are') already the same (or skipped by the job's settings) and would be left as they are.") }
    if ([long]$r.Failed) { $lines.Add("  •  $(& $n $r.Failed 'item' 'items') couldn't be read; see the log.") }
    return ($lines -join "`n")
}

function Add-RcsRunLinesToUi($Run) {
    if (-not $Run.UiLines) { $Run.UiLines = New-Object System.Collections.Generic.List[string] }
    $line = $null; $n = 0; $new = New-Object System.Collections.Generic.List[string]
    while ($n -lt 4000 -and $Run.Lines.TryDequeue([ref]$line)) { $new.Add($line); $n++ }
    if (-not $new.Count) { return }
    $Run.UiLines.AddRange($new)
    if ($Run.UiLines.Count -gt 30000) { $Run.UiLines.RemoveRange(0, $Run.UiLines.Count - 20000) }
    $w = $script:ProgressWindows[$Run.RunId]
    if ($w) {
        $col = $w.Resources['RcsLines']
        if ($col.Count + $new.Count -gt 30000) { $col.Clear(); foreach ($l in $Run.UiLines) { $col.Add($l) } }
        else { foreach ($l in $new) { $col.Add($l) } }
        $lst = $w.FindName('LstOut')
        if ($lst.Items.Count) { $lst.ScrollIntoView($lst.Items[$lst.Items.Count - 1]) }
    }
}
#endregion

#region ===== Review (before Mirror / Move) =====
function Show-RcsReview($Run, $Job) {
    $w = New-RcsWindow $script:RcsReviewXaml
    $w.Owner = $script:Main
    $isMove = $Job.Mode -eq 'Move'
    $eff = Get-RcsEffectiveDestination $Job
    if ($isMove) {
        $count = $Run.Copied
        $w.FindName('TxtHeadline').Text = "This job will move $('{0:N0}' -f $count) files and delete them from the source"
        $w.FindName('TxtExplain').Text = "Each file is deleted from $($Job.Source) after it copies to $eff. Robocopy is not a backup and can't undo this. This list is from a preview just now; files can change before the real run."
        $items = @($Run.CopiedFiles | Select-Object -First 50000 | ForEach-Object { [pscustomobject]@{ Kind = 'File'; Path = $_; SizeText = '' } })
        $expected = Split-Path -Leaf ($Job.Source.TrimEnd('\'))
        $w.FindName('TxtWillDelete').Text = '{0:N0}' -f $count
        $w.FindName('TxtDeleteSize').Text = Format-RcsBytes $Run.Bytes
    } else {
        $count = $Run.Extras
        $w.FindName('TxtHeadline').Text = $(if ($count) { "This job will delete $('{0:N0}' -f $count) items from the destination" } else { 'Nothing will be deleted from the destination' })
        $w.FindName('TxtExplain').Text = "Mirror removes anything in $eff that isn't in the source. Robocopy is not a backup and can't undo this. This list is from a preview just now; changing the job voids it."
        $items = @($Run.ExtraItems | ForEach-Object { [pscustomobject]@{ Kind = $_.Kind; Path = $_.Path; SizeText = $(if ($_.Kind -eq 'File') { Format-RcsBytes $_.Size } else { '' }) } })
        $expected = Split-Path -Leaf ($eff.TrimEnd('\'))
        $w.FindName('TxtWillDelete').Text = '{0:N0}' -f $count
        $sz = 0; foreach ($x in $Run.ExtraItems) { if ($x.Kind -eq 'File') { $sz += $x.Size } }
        $w.FindName('TxtDeleteSize').Text = Format-RcsBytes $sz
    }
    if (-not $expected) { $expected = 'DELETE' }
    $w.FindName('TxtWillCopy').Text = '{0:N0}' -f $Run.Copied
    $w.FindName('TxtExit').Text = [string]$Run.ExitCode
    $w.FindName('GridItems').ItemsSource = $items
    # Typing the folder name is kept only for very large deletes; otherwise ticking the box is enough.
    $needType = ($count -ge 1000)
    $w.FindName('TxtTypeLabel').Text = $(if ($needType) { "That's a lot of deletes: type  $expected  to enable the run" } elseif ($count -gt 0) { 'Tick the box above to enable the run.' } else { 'No deletions found. You can run the job.' })
    if (-not $needType) { $w.FindName('TxtConfirm').Visibility = 'Collapsed' }
    $unknown = -not $Run['FooterFiles']   # robocopy's summary couldn't be read (e.g. a non-English Windows): don't assume zero
    if ($unknown) { $w.FindName('TxtTypeLabel').Text = "Robocopy's summary couldn't be read, so the delete count may be incomplete. Check the list, then tick the box above." }
    elseif ($count -le 0) { $w.FindName('ChkAck').IsChecked = $true; $w.FindName('BtnGo').IsEnabled = $true }
    if ($needType) { $w.FindName('ChkRemember').IsChecked = $false }   # a very large delete isn't remembered unless asked
    $w.FindName('BtnGo').Content = $(if ($isMove) { 'Move files' } elseif ($count) { "Run mirror and delete $('{0:N0}' -f $count) items" } else { 'Run mirror' })
    $w.Tag = @{ Expected = $expected; NeedType = $needType }
    $check = {
        $win = [System.Windows.Window]::GetWindow($this)
        $t = $win.Tag
        $ok = [bool]$win.FindName('ChkAck').IsChecked
        if ($t.NeedType) { $ok = $ok -and ($win.FindName('TxtConfirm').Text.Trim() -ieq $t.Expected) }
        $win.FindName('BtnGo').IsEnabled = $ok
    }
    $w.FindName('ChkAck').Add_Checked($check); $w.FindName('ChkAck').Add_Unchecked($check)
    $w.FindName('TxtConfirm').Add_TextChanged($check)
    $w.FindName('BtnGo').Add_Click({ ([System.Windows.Window]::GetWindow($this)).DialogResult = $true })
    $w.FindName('BtnExportList').Add_Click({
        $win = [System.Windows.Window]::GetWindow($this)
        $p = Select-RcsSaveFile 'CSV (*.csv)|*.csv' 'review-list.csv'
        if ($p) { $win.FindName('GridItems').ItemsSource | Export-Csv -LiteralPath $p -NoTypeInformation -Encoding UTF8 }
    })
    $ok = [bool]$w.ShowDialog()
    $script:RcsReviewRemember = ($ok -and [bool]$w.FindName('ChkRemember').IsChecked)
    return $ok
}
#endregion

#region ===== Timer: drain output, finish runs =====
function Invoke-RcsTick {
    $script:RcsTickN = [int]$script:RcsTickN + 1
    if ($script:RcsTickN % 2 -eq 0) { try { if (Sync-RcsExternalRuns) { Update-RcsJobsGrid; Update-RcsNextRunTexts } } catch {} }
    if ($script:RcsTickN % 60 -eq 0) { try { Update-RcsNextRunTexts } catch {} }
    foreach ($jobId in @($script:Runs.Keys)) {
        $run = $script:Runs[$jobId]
        if ($run.Finalized) { continue }
        if (-not $run.External) { try { Update-RcsRunRate $run } catch {} }
        Add-RcsRunLinesToUi $run
        $w = $script:ProgressWindows[$run.RunId]
        if ($w) { Update-RcsProgressWindow $w }
        if ($run.Done -or ($run.AsyncResult -and $run.AsyncResult.IsCompleted)) {
            Add-RcsRunLinesToUi $run
            Complete-RcsBackgroundRun $run
            if (-not $run.Done) { $run.Done = $true; if (-not $run.Result) { $run.Result = 'Failed'; $run.State = 'Failed' } }
            Add-RcsRunLinesToUi $run
            $run.Finalized = $true
            if ($w) { Update-RcsProgressWindow $w }
            # pick up LastRun/LastResult written by the run
            $fresh = Import-RcsJobs
            foreach ($fj in $fresh) {
                $mine = $script:Jobs | Where-Object { [int]$_.Id -eq [int]$fj.Id } | Select-Object -First 1
                if ($mine) { $mine.LastRun = $fj.LastRun; $mine.LastResult = $fj.LastResult; $mine.LastExit = $fj.LastExit; $mine.LastLog = $fj.LastLog }
            }
            if ($script:M.PageHistory.Visibility -eq 'Visible') { Update-RcsHistoryUi }
            if ($run.ThenReview -and $run.State -eq 'Completed') {
                $job = $script:Jobs | Where-Object { [int]$_.Id -eq [int]$run.JobId } | Select-Object -First 1
                $nowJson = $(if ($job) { $job | ConvertTo-Json -Depth 8 -Compress } else { '' })
                $snap = ($run.JobSnapshot | ConvertFrom-Json); $now = $(if ($nowJson) { $nowJson | ConvertFrom-Json } else { $null })
                foreach ($o in @($snap, $now)) { if ($o) { foreach ($p in 'LastRun','LastResult','LastExit','LastLog') { $o.$p = $null } } }
                $same = $now -and (($snap | ConvertTo-Json -Depth 8 -Compress) -eq ($now | ConvertTo-Json -Depth 8 -Compress))
                $go = $false
                if (-not $same) { Show-RcsToast 'The job changed while its preview was running, so it was not started. Start it again.' 'Warn' }
                else {
                    # Start runs straight through when nothing would be deleted, or the job was approved earlier and
                    # this preview isn't far worse; otherwise the review asks once (and can remember the answer).
                    $del = $(if ($job.Mode -eq 'Move') { [long]$run.Copied } else { [long]$run.Extras })
                    $ff = $run['FooterFiles']
                    $countKnown = [bool]$ff                                              # summary read: the count is real
                    $emptySource = $ff -and [long]$ff.Total -eq 0 -and $job.Mode -eq 'Mirror' -and $del -gt 0   # e.g. a drive that isn't there
                    $go = $countKnown -and -not $emptySource -and (Test-RcsDeleteApproved $job $del)
                    if ($go -and $del -gt 0) { Show-RcsToast "'$($job.Name)' was approved earlier: running it and $(if ($job.Mode -eq 'Move') { "moving $('{0:N0}' -f $del) files" } else { "deleting $('{0:N0}' -f $del) items from the destination" })." 'Warn' }
                    if (-not $go) {
                        $go = Show-RcsReview $run $job
                        if ($go -and $script:RcsReviewRemember) {
                            $job | Add-Member -NotePropertyName DeleteApproval -NotePropertyValue ([pscustomobject]@{ Fingerprint = (Get-RcsJobFingerprint $job); Count = $del; At = (Get-Date).ToString('s') }) -Force
                            Save-RcsJobsUi
                        }
                    }
                }
                if ($same -and $go) {
                    $hadWindow = [bool]$w
                    if ($w) { $w.Close() }
                    $ff = $run['FooterFiles']; $fb = $run['FooterBytes']
                    $known = $(if ($ff -and $fb) { @{ Files = [long]$ff.Copied; Bytes = [long]$fb.Copied } } else { $null })
                    $real = Start-RcsBackgroundRun $job $false $known
                    $script:Runs[[int]$job.Id] = $real
                    if ($hadWindow) { Show-RcsProgress $real }   # like any Start: progress shows in the list unless a window was open
                }
            } elseif ($run.ThenReview) {
                Show-RcsToast "The preview for '$($run.JobName)' didn't finish ($($run.Meaning)), so the job was not started." 'Warn'
            }
        }
    }
    Update-RcsJobsGrid
}
#endregion

#region ===== History page =====
function Update-RcsHistoryUi {
    $all = Import-RcsHistory
    $range = $script:M.CmbHistRange.SelectedIndex
    $cut = switch ($range) { 0 { (Get-Date).AddDays(-1) } 1 { (Get-Date).AddDays(-7) } 2 { (Get-Date).AddDays(-30) } default { [datetime]::MinValue } }
    $res = $(if ($script:M.CmbHistResult.SelectedIndex -gt 0) { [string]$script:M.CmbHistResult.SelectedItem.Content } else { '' })
    $q = $script:M.TxtHistSearch.Text.Trim()
    $rows = New-Object System.Collections.ArrayList
    foreach ($h in $all) {
        $start = [datetime]::MinValue; try { $start = [datetime]$h.Start } catch {}
        if ($start -lt $cut) { continue }
        if ($res -and $h.Result -ne $res) { continue }
        if ($q -and -not (([string]$h.JobName).IndexOf($q, [StringComparison]::OrdinalIgnoreCase) -ge 0 -or ([string]$h.Command).IndexOf($q, [StringComparison]::OrdinalIgnoreCase) -ge 0)) { continue }
        $k = switch ($h.Result) { 'Successful' { 'Ok' } 'Warnings' { 'Warn' } 'Stopped' { 'Warn' } default { 'Danger' } }
        [void]$rows.Add([pscustomobject]@{
            H = $h; RunId = $h.RunId; JobName = $h.JobName; StartText = $start.ToString('M/d/yy h:mm tt'); Duration = $h.Duration; RunBy = $h.RunBy
            Result = $h.Result; ExitCode = $h.ExitCode; Meaning = $h.Meaning; Copied = ('{0:N0}' -f [long]$h.Copied); Failed = $h.Failed; Mail = $h.Mail; AppVersion = $(if ($h.PSObject.Properties.Name -contains 'AppVersion') { $h.AppVersion } else { '' })
            ResultBg = (Get-RcsBrush "$($k)SoftBrush"); ResultFg = (Get-RcsBrush "$($k)Brush")
        })
    }
    $script:M.GridHistory.ItemsSource = $rows
}

function Export-RcsHistoryHtml([string]$Path) {
    $rows = @($script:M.GridHistory.ItemsSource)
    $tr = ($rows | ForEach-Object {
        $c = switch ($_.Result) { 'Successful' { '#1A7F37' } 'Warnings' { '#8A4B00' } 'Stopped' { '#8A4B00' } default { '#A4262C' } }
        "<tr><td>$(ConvertTo-RcsHtml $_.RunId)</td><td>$(ConvertTo-RcsHtml $_.JobName)</td><td>$(ConvertTo-RcsHtml $_.StartText)</td><td>$(ConvertTo-RcsHtml $_.Duration)</td><td style='color:$c;font-weight:600'>$(ConvertTo-RcsHtml $_.Result)</td><td>$(ConvertTo-RcsHtml $_.ExitCode)</td><td>$(ConvertTo-RcsHtml $_.Meaning)</td><td style='text-align:right'>$(ConvertTo-RcsHtml $_.Copied)</td><td style='text-align:right'>$(ConvertTo-RcsHtml $_.Failed)</td><td>$(ConvertTo-RcsHtml $_.RunBy)</td></tr>"
    }) -join "`n"
    $html = "<!doctype html><html><head><meta charset='utf-8'><title>RoboCopy Studio Pro report</title><style>body{font-family:Segoe UI,Arial,sans-serif;margin:24px;color:#1B1F24}table{border-collapse:collapse;width:100%;font-size:13px}th,td{padding:6px 10px;border-bottom:1px solid #E3E6EA;text-align:left}th{color:#4A5562}</style></head><body><h2>RoboCopy Studio Pro — run history</h2><p>$env:COMPUTERNAME · generated $((Get-Date).ToString('f'))</p><table><tr><th>Run</th><th>Job</th><th>Started</th><th>Duration</th><th>Result</th><th>Exit</th><th>Meaning</th><th>Copied</th><th>Failed</th><th>Run by</th></tr>$tr</table></body></html>"
    [IO.File]::WriteAllText($Path, $html, (New-Object Text.UTF8Encoding($false)))
}
#endregion

#region ===== Settings page =====
function Update-RcsSettingsUi {
    $s = $script:Settings; $M = $script:M
    $M.TxtMaxConc.Text = [string]$s.MaxConcurrent; $M.TxtDefThreads.Text = [string]$s.DefaultThreads
    $M.TxtDefRetries.Text = [string]$s.DefaultRetries; $M.TxtDefWait.Text = [string]$s.DefaultWait; $M.TxtDefIpg.Text = [string]$s.DefaultIpg
    $M.TxtLogFolder.Text = $s.LogFolder; $M.TxtHistDays.Text = [string]$s.HistoryKeepDays
    $M.CmbSecretScope.SelectedIndex = $(if ($s.SecretScope -eq 'LocalMachine') { 1 } else { 0 })
    $M.ChkDestGuard.IsChecked = [bool]$s.SameDestinationGuard
    $M.ChkAlwaysAdmin.IsChecked = ($s.StartElevated -ne $false)
    $M.ChkCheckUpdates.IsChecked = ($s.CheckUpdates -ne $false)
    $M.PanelSkipped.Visibility = $(if ([string]$s.SkipVersion) { 'Visible' } else { 'Collapsed' })
    $M.TxtSkipped.Text = "Skipped version: $($s.SkipVersion)"
    $M.TxtBackupDays.Text = [string]$s.AutoBackupDays; $M.TxtBackupFolder.Text = $s.BackupFolder
    $me = Get-RcsMyAccount
    $M.RbTaskMe.Content = "My account ($me) — uses my access to shares"
    if ([string]::IsNullOrWhiteSpace($s.TaskAccount) -or $s.TaskAccount -eq 'SYSTEM') { $M.RbTaskSystem.IsChecked = $true; $M.TxtTaskAccount.Text = '' }
    elseif ($s.TaskAccount -ieq $me) { $M.RbTaskMe.IsChecked = $true; $M.TxtTaskAccount.Text = '' }
    else { $M.RbTaskUser.IsChecked = $true; $M.TxtTaskAccount.Text = $s.TaskAccount }
    $M.ChkTaskSignedIn.IsChecked = [bool]$s.TaskOnlySignedIn
    $M.ChkTaskSignedIn.IsEnabled = -not [bool]$M.RbTaskSystem.IsChecked
    $M.LstSmtp.ItemsSource = @($s.SmtpServers | ForEach-Object { [pscustomobject]@{ S = $_; Display = "$($_.Name)   ·   $($_.Host):$($_.Port)" + $(if ($_.IsDefault) { '   (default)' } else { '' }) } })
    $M.LstCreds.ItemsSource = @($s.Credentials | ForEach-Object { [pscustomobject]@{ C = $_; Display = "$($_.Name)   ·   $($_.User)" } })
    try {
        $tasks = @(Get-RcsTaskList)
        $off = @($tasks | Where-Object { $_.State -eq 'Disabled' }).Count
        $M.TxtTaskStatus.Text = "$($tasks.Count) scheduled jobs" + $(if ($off) { " · $off paused" } else { '' })
    } catch { $M.TxtTaskStatus.Text = '' }
    $caps = Get-RcsCapabilities
    $M.TxtAbout.Text = "$script:AppName $(Get-RcsVersionText) · PowerShell $($PSVersionTable.PSVersion) · robocopy $($caps.Version)`nData folder: $script:DataDir"
}

function Save-RcsSettingsUi {
    $s = $script:Settings; $M = $script:M
    $s.MaxConcurrent = [Math]::Max(1, [Math]::Min(32, (ConvertTo-RcsInt $M.TxtMaxConc.Text 3)))
    $s.DefaultThreads = [Math]::Max(1, [Math]::Min(128, (ConvertTo-RcsInt $M.TxtDefThreads.Text 8)))
    $s.DefaultRetries = ConvertTo-RcsInt $M.TxtDefRetries.Text 3; $s.DefaultWait = ConvertTo-RcsInt $M.TxtDefWait.Text 5; $s.DefaultIpg = ConvertTo-RcsInt $M.TxtDefIpg.Text 0
    $s.LogFolder = $M.TxtLogFolder.Text.Trim(); if (-not $s.LogFolder) { $s.LogFolder = Join-Path $script:DataDir 'Logs' }
    $s.HistoryKeepDays = [Math]::Max(1, (ConvertTo-RcsInt $M.TxtHistDays.Text 365))
    $newScope = $(if ($M.CmbSecretScope.SelectedIndex -eq 1) { 'LocalMachine' } else { 'CurrentUser' })
    if ($newScope -ne $s.SecretScope -and (@($s.SmtpServers) + @($s.Credentials)).Count) {
        Show-RcsToast 'Saved passwords keep their old protection. Re-enter them (Edit each email server / credential) to apply the new setting.' 'Warn'
    }
    $s.SecretScope = $newScope
    $s.SameDestinationGuard = [bool]$M.ChkDestGuard.IsChecked
    $s.StartElevated = [bool]$M.ChkAlwaysAdmin.IsChecked
    $s.CheckUpdates = [bool]$M.ChkCheckUpdates.IsChecked
    $s.AutoBackupDays = [Math]::Max(0, (ConvertTo-RcsInt $M.TxtBackupDays.Text 0)); $s.BackupFolder = $M.TxtBackupFolder.Text.Trim()
    $oldTask = "$($s.TaskAccount)|$($s.TaskOnlySignedIn)"
    $s.TaskAccount = $(if ($M.RbTaskMe.IsChecked) { Get-RcsMyAccount } elseif ($M.RbTaskUser.IsChecked -and $M.TxtTaskAccount.Text.Trim()) { $M.TxtTaskAccount.Text.Trim() } else { 'SYSTEM' })
    $s.TaskOnlySignedIn = [bool]$M.ChkTaskSignedIn.IsChecked
    Save-RcsSettings
    if ($oldTask -ne "$($s.TaskAccount)|$($s.TaskOnlySignedIn)") { Update-RcsAllSchedulesUi }
    Update-RcsJobsFooter
}

function Show-RcsSmtpForm($Server) {
    $M = $script:M
    $script:SmtpEditing = $Server
    if ($M.TabsSettings) { $M.TabsSettings.SelectedIndex = 2 }
    $M.SmtpForm.Visibility = 'Visible'
    $M.TxtSmtpTest.Text = ''
    $M.TxtSmtpFormTitle.Text = $(if ($Server) { "Edit email server" } else { 'New email server' })
    if (-not $Server) { $Server = [pscustomobject]@{ Name = 'Mail relay'; Host = ''; Port = 587; Security = 'STARTTLS'; Auth = 'Password'; User = ''; From = ''; DefaultTo = '' } }
    $M.TxtSmtpName.Text = $Server.Name; $M.TxtSmtpHost.Text = $Server.Host; $M.TxtSmtpPort.Text = [string]$Server.Port
    $M.CmbSmtpSec.SelectedIndex = $(if ($Server.Security -eq 'None') { 1 } else { 0 })
    $M.CmbSmtpAuth.SelectedIndex = $(switch ($Server.Auth) { 'Anonymous' { 1 } 'Windows' { 2 } default { 0 } })
    $M.TxtSmtpUser.Text = $Server.User; $M.PwdSmtp.Password = ''; $M.TxtSmtpFrom.Text = $Server.From; $M.TxtSmtpTo.Text = $Server.DefaultTo
}

function Read-RcsSmtpForm {
    $M = $script:M
    $old = $script:SmtpEditing
    $enc = $(if ($old) { $old.PasswordEnc } else { '' })
    if ($M.PwdSmtp.Password) { $enc = Protect-RcsSecret $M.PwdSmtp.Password }
    return [pscustomobject][ordered]@{
        Name = $M.TxtSmtpName.Text.Trim(); Host = $M.TxtSmtpHost.Text.Trim(); Port = (ConvertTo-RcsInt $M.TxtSmtpPort.Text 587)
        Security = $(if ($M.CmbSmtpSec.SelectedIndex -eq 1) { 'None' } else { 'STARTTLS' })
        Auth = $(switch ($M.CmbSmtpAuth.SelectedIndex) { 1 { 'Anonymous' } 2 { 'Windows' } default { 'Password' } })
        User = $M.TxtSmtpUser.Text.Trim(); PasswordEnc = $enc; From = $M.TxtSmtpFrom.Text.Trim(); DefaultTo = $M.TxtSmtpTo.Text.Trim()
        IsDefault = $(if ($old) { [bool]$old.IsDefault } else { -not @($script:Settings.SmtpServers).Count })
    }
}
#endregion

#region ===== Main window wiring =====
function Show-RcsMainWindow {
    $script:RcsIcon = Get-RcsAppIcon
    Update-RcsSplash 'Building the window…'
    $w = New-RcsWindow $script:RcsMainXaml
    $script:Main = $w
    $w.Title = "$script:AppName  $(Get-RcsVersionText)"
    $M = @{}
    $names = 'NavJobs','NavHistory','NavSettings','BtnTheme','IcoMoon','IcoSun','BtnLogo','ImgLogo','BtnAbout','TxtHeaderStatus','PageJobs','PageHistory','PageSettings','TabsSettings',
             'ToastBar','ToastGlyph','ToastText','BtnUpdate','TxtUpdateBtn','ChkCheckUpdates','PanelSkipped','TxtSkipped','LnkUnskip','BtnNewJob','BtnNewJob2','BtnStart','BtnStop','BtnPause','BtnSimulate','BtnProgress','BtnEdit','BtnToggle','TxtSearch','TxtSlots','TxtJobsFooter','GridJobs','EmptyJobs',
             'MnuNew','MnuStart','MnuStop','MnuPause','MnuProgress','MnuSimulate','MnuEdit','MnuDuplicate','MnuToggle','MnuScript','MnuCopyCmd','MnuExport','MnuImport','MnuExportJobs','MnuImportJobs','BtnImportJobs','BtnExportJobs','BtnImportJobs2','MnuReplace','MnuRefresh','MnuDelete',
             'TxtHistSearch','CmbHistRange','CmbHistResult','BtnHistPurge','BtnHistHtml','BtnHistCsv','GridHistory','MnuHistLog','MnuHistCmd','MnuHistRefresh',
             'RbTaskSystem','RbTaskUser','RbTaskMe','ChkTaskSignedIn','TxtTaskAccount','TxtTaskStatus','BtnTasksOff','BtnTasksOn','TxtMaxConc','TxtDefThreads','TxtDefRetries','TxtDefWait','TxtDefIpg',
             'BtnLogFolder','TxtLogFolder','TxtHistDays','CmbSecretScope','ChkDestGuard','ChkAlwaysAdmin','BtnSaveSettings','TxtBackupDays','BtnBackupFolder','TxtBackupFolder','BtnBackupNow','BtnRestore','TxtAbout',
             'BtnSmtpAdd','LstSmtp','BtnSmtpEdit','BtnSmtpDefault','BtnSmtpRemove','SmtpForm','TxtSmtpFormTitle','TxtSmtpName','TxtSmtpHost','TxtSmtpPort','CmbSmtpSec','CmbSmtpAuth',
             'TxtSmtpUser','PwdSmtp','TxtSmtpFrom','TxtSmtpTo','TxtSmtpTest','BtnSmtpTest','BtnSmtpCancel','BtnSmtpSave','BtnCredAdd','LstCreds','BtnCredRemove'
    foreach ($n in $names) {
        $c = $w.FindName($n)
        if (-not $c) { $c = $w.FindName('GridJobs').ContextMenu.Items | Where-Object { $_.Name -eq $n } | Select-Object -First 1 }
        if (-not $c) { $c = $w.FindName('GridHistory').ContextMenu.Items | Where-Object { $_.Name -eq $n } | Select-Object -First 1 }
        $M[$n] = $c
    }
    $script:M = $M
    $M.BtnUpdate.Add_Click({ Invoke-RcsUi { Show-RcsUpdateDialog } })
    $M.LnkUnskip.Add_MouseLeftButtonUp({ $script:Settings.SkipVersion = ''; Save-RcsSettings; $script:M.PanelSkipped.Visibility = 'Collapsed'; Show-RcsToast 'Checking GitHub for a new version…'; Start-RcsUpdateCheck $true })
    $M.ToastBar.Add_MouseLeftButtonUp({ if ($script:RcsToastTimer) { $script:RcsToastTimer.Stop() }; $script:M.ToastBar.Visibility = 'Collapsed' })

    # ---- navigation ----
    $nav = {
        $M = $script:M
        $M.PageJobs.Visibility = $(if ($M.NavJobs.IsChecked) { 'Visible' } else { 'Collapsed' })
        $M.PageHistory.Visibility = $(if ($M.NavHistory.IsChecked) { 'Visible' } else { 'Collapsed' })
        $M.PageSettings.Visibility = $(if ($M.NavSettings.IsChecked) { 'Visible' } else { 'Collapsed' })
        if ($M.NavHistory.IsChecked) { Invoke-RcsUi { Update-RcsHistoryUi } }
        if ($M.NavSettings.IsChecked) { Invoke-RcsUi { Update-RcsSettingsUi } }
    }
    foreach ($n in 'NavJobs','NavHistory','NavSettings') { $M[$n].Add_Checked($nav) }
    $M.ImgLogo.Source = $script:RcsIcon
    $M.BtnLogo.Add_Click({ Invoke-RcsUi { Show-RcsAbout } })
    $M.BtnAbout.Add_Click({ Invoke-RcsUi { Show-RcsAbout } })
    $M.BtnTheme.Add_Click({ Set-RcsThemeEverywhere $(if ($script:Settings.Theme -eq 'Dark') { 'Light' } else { 'Dark' }) })

    # ---- jobs toolbar + menu ----
    $M.BtnNewJob.Add_Click({ Invoke-RcsUi { Edit-RcsJobUi $null } })
    $M.BtnNewJob2.Add_Click({ Invoke-RcsUi { Edit-RcsJobUi $null } })
    $M.MnuNew.Add_Click({ Invoke-RcsUi { Edit-RcsJobUi $null } })
    $start = { Invoke-RcsUi { $j = @(Get-RcsSelectedJobs); if (-not $j.Count) { Show-RcsToast 'Select one or more jobs first.'; return }; Start-RcsJobsUi $j $false } }
    $M.BtnStart.Add_Click($start); $M.MnuStart.Add_Click($start)
    $sim = { Invoke-RcsUi { $j = @(Get-RcsSelectedJobs); if (-not $j.Count) { Show-RcsToast 'Select a job first.'; return }; Start-RcsJobsUi $j $true } }
    $M.BtnSimulate.Add_Click($sim); $M.MnuSimulate.Add_Click($sim)
    $stop = { Invoke-RcsUi { Stop-RcsJobsUi (Get-RcsSelectedJobs) } }
    $M.BtnStop.Add_Click($stop); $M.MnuStop.Add_Click($stop)
    $pause = { Invoke-RcsUi { Switch-RcsPauseUi (Get-RcsSelectedJobs) } }
    $M.BtnPause.Add_Click($pause); $M.MnuPause.Add_Click($pause)
    $prog = { Invoke-RcsUi { foreach ($j in (Get-RcsSelectedJobs)) { Show-RcsProgress $script:Runs[[int]$j.Id] } } }
    $M.BtnProgress.Add_Click($prog); $M.MnuProgress.Add_Click($prog)
    $edit = { Invoke-RcsUi { $j = @(Get-RcsSelectedJobs) | Select-Object -First 1; if ($j) { Edit-RcsJobUi $j } } }
    $M.BtnEdit.Add_Click($edit); $M.MnuEdit.Add_Click($edit)
    $M.MnuDuplicate.Add_Click({ Invoke-RcsUi { Copy-RcsJobUi (@(Get-RcsSelectedJobs) | Select-Object -First 1) } })
    $toggle = { Invoke-RcsUi { $sel = @(Get-RcsSelectedJobs); if (-not $sel.Count) { Show-RcsToast 'Select a job first.'; return }; Switch-RcsEnabledUi $sel } }
    $M.MnuToggle.Add_Click($toggle); $M.BtnToggle.Add_Click($toggle)
    $M.MnuDelete.Add_Click({ Invoke-RcsUi { Remove-RcsJobsUi (Get-RcsSelectedJobs) } })
    $M.MnuRefresh.Add_Click({ Invoke-RcsUi { Update-RcsJobsGrid -Full } })
    $M.MnuCopyCmd.Add_Click({ Invoke-RcsUi {
        $j = @(Get-RcsSelectedJobs) | Select-Object -First 1; if (-not $j) { return }
        Set-RcsClipboard ('robocopy ' + (Get-RcsCommandLine (Get-RcsCommand $j -Simulate:([bool]$j.AlwaysSimulate) -LogPath (Get-RcsLogPath $j)))) } })
    $M.MnuScript.Add_Click({ Invoke-RcsUi {
        $j = @(Get-RcsSelectedJobs) | Select-Object -First 1; if (-not $j) { return }
        $p = Select-RcsSaveFile 'PowerShell script (*.ps1)|*.ps1' (($j.Name -replace '[\\/:*?"<>|]', '_') + '.ps1')
        if ($p) { Export-RcsJobScript $j $p; Show-RcsToast "Saved $p" 'Ok' } } })
    $M.MnuExportJobs.Add_Click({ Invoke-RcsUi { Export-RcsJobsUi } })
    $M.BtnExportJobs.Add_Click({ Invoke-RcsUi { Export-RcsJobsUi } })
    $M.MnuImportJobs.Add_Click({ Invoke-RcsUi { Import-RcsJobFileUi } })
    $M.BtnImportJobs.Add_Click({ Invoke-RcsUi { Import-RcsJobFileUi } })
    $M.BtnImportJobs2.Add_Click({ Invoke-RcsUi { Import-RcsJobFileUi } })
    $M.MnuExport.Add_Click({ Invoke-RcsUi {
        $sel = @(Get-RcsSelectedJobs); if (-not $sel.Count) { $sel = @($script:Jobs) }
        $p = Select-RcsSaveFile 'CSV (*.csv)|*.csv' 'robocopy-jobs.csv'
        if ($p) { Export-RcsJobsCsv $sel $p; Show-RcsToast "Exported $($sel.Count) jobs." 'Ok' } } })
    $M.MnuImport.Add_Click({ Invoke-RcsUi {
        $p = Select-RcsOpenFile 'CSV (*.csv)|*.csv'
        if (-not $p) { return }
        $n = Import-RcsJobsCsv $p $script:Jobs
        Save-RcsJobsUi; Update-RcsJobsGrid -Full
        Show-RcsToast "Imported $n jobs. They start disabled so nothing runs before you review them." 'Ok' } })
    $M.MnuReplace.Add_Click({ Invoke-RcsUi {
        $sel = @(Get-RcsSelectedJobs); $scope = $(if ($sel.Count) { "the $($sel.Count) selected jobs" } else { 'all jobs' })
        $r = Show-RcsInput @{ Prompt = "Find and replace in source and destination paths of $scope"; Label1 = 'Find'; Label2 = 'Replace with' }
        if (-not $r -or -not $r.Value1) { return }
        $targets = $(if ($sel.Count) { $sel } else { @($script:Jobs) }); $n = 0
        foreach ($j in $targets) {
            $a = $j.Source.Replace($r.Value1, $r.Value2); $b = $j.Destination.Replace($r.Value1, $r.Value2)
            if ($a -ne $j.Source -or $b -ne $j.Destination) { $j.Source = $a; $j.Destination = $b; $n++ }
        }
        Save-RcsJobsUi; Update-RcsJobsGrid -Full
        Show-RcsToast "Updated $n jobs. Scheduled jobs pick up the change on their next run." 'Ok' } })
    $M.TxtSearch.Add_TextChanged({ [System.Windows.Data.CollectionViewSource]::GetDefaultView($script:JobRows).Refresh() })
    $M.GridJobs.Add_MouseDoubleClick({
        param($sender, $e)
        $dep = $e.OriginalSource
        while ($dep -and -not ($dep -is [System.Windows.Controls.DataGridRow])) {
            if ($dep -is [System.Windows.Media.Visual] -or $dep -is [System.Windows.Media.Media3D.Visual3D]) { $dep = [System.Windows.Media.VisualTreeHelper]::GetParent($dep) }
            else { $dep = [System.Windows.LogicalTreeHelper]::GetParent($dep) }
        }
        if ($dep) { $script:DblJob = $dep.Item.Job; Invoke-RcsUi { Edit-RcsJobUi $script:DblJob } }
    })
    $M.GridJobs.Add_PreviewKeyDown({
        param($sender, $e)
        $ctrl = ([System.Windows.Input.Keyboard]::Modifiers -band [System.Windows.Input.ModifierKeys]::Control)
        switch ($e.Key) {
            'Return' { $e.Handled = $true; Invoke-RcsUi { $j = @(Get-RcsSelectedJobs); if ($j.Count) { Start-RcsJobsUi $j $false } } }
            'F2'     { $e.Handled = $true; Invoke-RcsUi { $j = @(Get-RcsSelectedJobs) | Select-Object -First 1; if ($j) { Edit-RcsJobUi $j } } }
            'Delete' { $e.Handled = $true; Invoke-RcsUi { Remove-RcsJobsUi (Get-RcsSelectedJobs) } }
            'F5'     { $e.Handled = $true; Invoke-RcsUi { Update-RcsJobsGrid -Full } }
            'D'      { if ($ctrl) { $e.Handled = $true; Invoke-RcsUi { Copy-RcsJobUi (@(Get-RcsSelectedJobs) | Select-Object -First 1) } } }
        }
    })
    $M.GridJobs.AddHandler([System.Windows.Documents.Hyperlink]::ClickEvent, [System.Windows.RoutedEventHandler]{
        param($sender, $e)
        $id = $e.OriginalSource.Tag
        $j = $script:Jobs | Where-Object { [int]$_.Id -eq [int]$id } | Select-Object -First 1
        if ($j) { Open-RcsLog $j.LastLog }
    })

    # ---- history ----
    $hr = { Invoke-RcsUi { Update-RcsHistoryUi } }
    $M.TxtHistSearch.Add_TextChanged($hr); $M.CmbHistRange.Add_SelectionChanged($hr); $M.CmbHistResult.Add_SelectionChanged($hr); $M.MnuHistRefresh.Add_Click($hr)
    $M.MnuHistLog.Add_Click({ $s = $script:M.GridHistory.SelectedItem; if ($s) { Open-RcsLog $s.H.Log $s.H } })
    $M.MnuHistCmd.Add_Click({ $s = $script:M.GridHistory.SelectedItem; if ($s) { Set-RcsClipboard $s.H.Command } })
    $M.GridHistory.Add_MouseDoubleClick({ $s = $script:M.GridHistory.SelectedItem; if ($s) { Open-RcsLog $s.H.Log $s.H } })
    $M.BtnHistCsv.Add_Click({ Invoke-RcsUi {
        $p = Select-RcsSaveFile 'CSV (*.csv)|*.csv' 'robocopy-history.csv'
        if ($p) { @($script:M.GridHistory.ItemsSource | ForEach-Object { $_.H }) | Export-Csv -LiteralPath $p -NoTypeInformation -Encoding UTF8 } } })
    $M.BtnHistHtml.Add_Click({ Invoke-RcsUi {
        $p = Select-RcsSaveFile 'HTML (*.html)|*.html' 'robocopy-report.html'
        if ($p) { Export-RcsHistoryHtml $p; Start-Process $p } } })
    $M.BtnHistPurge.Add_Click({ Invoke-RcsUi {
        if ((Show-RcsMessage 'Delete all run history? Log files are kept. Export first if you need it.' 'Purge history' 'YesNo' 'Warning') -eq 'Yes') {
            Invoke-RcsWithDataLock { Write-RcsJsonFile $script:HistoryFile @() }; Update-RcsHistoryUi } } })

    # ---- settings ----
    foreach ($rb in 'RbTaskMe','RbTaskUser','RbTaskSystem') { $M[$rb].Add_Checked({ $script:M.ChkTaskSignedIn.IsEnabled = -not [bool]$script:M.RbTaskSystem.IsChecked }) }
    $M.BtnSaveSettings.Add_Click({ Invoke-RcsUi { Save-RcsSettingsUi; Show-RcsToast 'Settings saved.' 'Ok' } })
    $M.BtnLogFolder.Add_Click({ $p = Select-RcsFolder $script:M.TxtLogFolder.Text 'Default log folder'; if ($p) { $script:M.TxtLogFolder.Text = $p } })
    $M.BtnBackupFolder.Add_Click({ $p = Select-RcsFolder $script:M.TxtBackupFolder.Text 'Backup folder'; if ($p) { $script:M.TxtBackupFolder.Text = $p } })
    $M.BtnBackupNow.Add_Click({ Invoke-RcsUi { Save-RcsSettingsUi; $z = Backup-RcsData; Show-RcsToast "Backed up to $z" 'Ok' } })
    $M.BtnRestore.Add_Click({ Invoke-RcsUi {
        if (@($script:Runs.Values | Where-Object { -not $_.Finalized }).Count) { Show-RcsToast 'Stop running jobs before restoring.' 'Warn'; return }
        $p = Select-RcsOpenFile 'Backup (*.zip)|*.zip'; if (-not $p) { return }
        if ((Show-RcsMessage 'Replace current jobs, settings and history with this backup?' 'Restore' 'YesNo' 'Warning') -ne 'Yes') { return }
        Restore-RcsData $p; Import-RcsSettings | Out-Null; Update-RcsSettingsUi; Update-RcsJobsGrid -Full
        Show-RcsToast 'Restored. Open scheduled jobs and save them again to re-create their schedules on this computer.' 'Ok' } })
    $M.BtnTasksOn.Add_Click({ Invoke-RcsUi { $n = Set-RcsAllTasksEnabled $true; Update-RcsSettingsUi; Update-RcsJobsGrid -Full; Show-RcsToast "Resumed $n schedules." 'Ok' } })
    $M.BtnTasksOff.Add_Click({ Invoke-RcsUi { $n = Set-RcsAllTasksEnabled $false; Update-RcsSettingsUi; Update-RcsJobsGrid -Full; Show-RcsToast "Paused $n schedules. Running jobs keep going." 'Ok' } })

    $M.BtnSmtpAdd.Add_Click({ Show-RcsSmtpForm $null })
    $M.BtnSmtpEdit.Add_Click({ $s = $script:M.LstSmtp.SelectedItem; if ($s) { Show-RcsSmtpForm $s.S } })
    $M.LstSmtp.Add_MouseDoubleClick({ $s = $script:M.LstSmtp.SelectedItem; if ($s) { Show-RcsSmtpForm $s.S } })
    $M.BtnSmtpCancel.Add_Click({ $script:M.SmtpForm.Visibility = 'Collapsed' })
    $M.BtnSmtpTest.Add_Click({
        $M = $script:M
        try {
            $srv = Read-RcsSmtpForm
            if (-not $srv.Host -or -not $srv.From) { throw 'Enter the SMTP server and From address.' }
            $to = $srv.DefaultTo
            if (-not $to) { throw 'Enter a default recipient to send the test to.' }
            $M.TxtSmtpTest.Foreground = $script:Main.Resources['MutedBrush']; $M.TxtSmtpTest.Text = 'Sending…'
            $script:Main.Dispatcher.Invoke([action]{}, 'Render')
            Send-RcsMail $srv $to '' "Test email — $script:AppName" "<p style='font-family:Segoe UI,Arial'>This is a test from <b>$script:AppName</b> on $env:COMPUTERNAME. Email alerts are working.</p>"
            $M.TxtSmtpTest.Foreground = $script:Main.Resources['OkBrush']; $M.TxtSmtpTest.Text = "✓ Test email sent to $to"
            $script:SmtpTested = $true
        } catch {
            $M.TxtSmtpTest.Foreground = $script:Main.Resources['DangerBrush']; $M.TxtSmtpTest.Text = "✗ $($_.Exception.Message)"
        }
    })
    $M.BtnSmtpSave.Add_Click({ Invoke-RcsUi {
        $srv = Read-RcsSmtpForm
        if (-not $srv.Name -or -not $srv.Host -or -not $srv.From) { Show-RcsToast 'Name, SMTP server and From address are required.' 'Warn'; return }
        if ($srv.Auth -eq 'Password' -and -not $srv.PasswordEnc) { Show-RcsToast 'Enter the password for this server.' 'Warn'; return }
        $list = New-Object System.Collections.ArrayList
        foreach ($x in @($script:Settings.SmtpServers)) { if ($x -ne $script:SmtpEditing) { [void]$list.Add($x) } }
        if (@($list | Where-Object { $_.Name -eq $srv.Name }).Count) { Show-RcsToast "A server named '$($srv.Name)' already exists." 'Warn'; return }
        [void]$list.Add($srv)
        if (-not @($list | Where-Object { $_.IsDefault }).Count) { $srv.IsDefault = $true }
        $script:Settings.SmtpServers = @($list)
        Save-RcsSettings
        $script:M.SmtpForm.Visibility = 'Collapsed'
        Update-RcsSettingsUi } })
    $M.BtnSmtpDefault.Add_Click({ Invoke-RcsUi {
        $s = $script:M.LstSmtp.SelectedItem; if (-not $s) { return }
        foreach ($x in @($script:Settings.SmtpServers)) { $x.IsDefault = ($x -eq $s.S) }
        Save-RcsSettings; Update-RcsSettingsUi } })
    $M.BtnSmtpRemove.Add_Click({ Invoke-RcsUi {
        $s = $script:M.LstSmtp.SelectedItem; if (-not $s) { return }
        if ((Show-RcsMessage "Remove email server '$($s.S.Name)'?" 'Remove' 'YesNo' 'Question') -ne 'Yes') { return }
        $script:Settings.SmtpServers = @($script:Settings.SmtpServers | Where-Object { $_ -ne $s.S })
        if (@($script:Settings.SmtpServers).Count -and -not @($script:Settings.SmtpServers | Where-Object { $_.IsDefault }).Count) { $script:Settings.SmtpServers[0].IsDefault = $true }
        Save-RcsSettings; Update-RcsSettingsUi } })
    $M.BtnCredAdd.Add_Click({ Invoke-RcsUi {
        $r = Show-RcsInput @{ Prompt = 'Save a credential for connecting to \\server\share paths'; Label1 = 'Name (shown in the job editor)'; Value1 = 'Service account'; Label2 = 'Username (DOMAIN\user)'; Label3 = 'Password' }
        if (-not $r) { return }
        if (-not $r.Value1 -or -not $r.Value2 -or -not $r.Value3) { Show-RcsMessage 'Name, username and password are all required.' | Out-Null; return }
        if (@($script:Settings.Credentials | Where-Object { $_.Name -eq $r.Value1 }).Count) { Show-RcsMessage "A credential named '$($r.Value1)' already exists." | Out-Null; return }
        $script:Settings.Credentials = @($script:Settings.Credentials) + @([pscustomobject]@{ Name = $r.Value1.Trim(); User = $r.Value2.Trim(); PasswordEnc = (Protect-RcsSecret $r.Value3) })
        Save-RcsSettings; Update-RcsSettingsUi } })
    $M.BtnCredRemove.Add_Click({ Invoke-RcsUi {
        $s = $script:M.LstCreds.SelectedItem; if (-not $s) { return }
        $used = @($script:Jobs | Where-Object { $_.SourceCred -eq $s.C.Name -or $_.DestCred -eq $s.C.Name } | ForEach-Object Name)
        $msg = "Remove credential '$($s.C.Name)'?" + $(if ($used.Count) { "`n`nUsed by: $($used -join ', '). Those jobs will fail until you pick another." } else { '' })
        if ((Show-RcsMessage $msg 'Remove' 'YesNo' 'Question') -ne 'Yes') { return }
        $script:Settings.Credentials = @($script:Settings.Credentials | Where-Object { $_ -ne $s.C })
        Save-RcsSettings; Update-RcsSettingsUi } })

    # ---- timer + lifetime ----
    $script:Timer = New-Object System.Windows.Threading.DispatcherTimer
    $script:Timer.Interval = [TimeSpan]::FromMilliseconds(500)
    $script:Timer.Add_Tick({
        if ($script:InTick) { return }      # a modal dialog inside a tick must not re-enter
        $script:InTick = $true
        try { Invoke-RcsTick } catch { $script:LastTickError = $_.Exception.Message } finally { $script:InTick = $false }
    })
    $script:SlowTick = 0
    $w.Add_Closing({
        param($sender, $e)
        $active = @($script:Runs.Values | Where-Object { -not $_.Finalized })
        if ($active.Count) {
            $ans = Show-RcsMessage "$($active.Count) job(s) are still running or waiting. Closing stops them (files already copied stay copied).`n`nStop them and exit?" 'Jobs running' 'YesNo' 'Warning'
            if ($ans -ne 'Yes') { $e.Cancel = $true; return }
            foreach ($r in $active) { Stop-RcsRun $r }
            $deadline = (Get-Date).AddSeconds(10)
            while ((Get-Date) -lt $deadline -and @($active | Where-Object { -not $_.Done }).Count) { Start-Sleep -Milliseconds 200 }
        }
        $script:Timer.Stop()
        foreach ($pw in @($script:ProgressWindows.Values)) { try { $pw.Close() } catch {} }
    })

    Update-RcsSplash 'Loading jobs…'
    Import-RcsJobsUi
    Update-RcsSettingsUi
    Update-RcsThemeIcon
    $script:Timer.Start()
    $w.Add_ContentRendered({
        Close-RcsSplash; $this.Activate() | Out-Null
        # Just updated? Remove the old file the update kept, and say so. Then look for a newer version, quietly.
        try { $u = Complete-RcsUpdateAfterRestart; if ($u) { Show-RcsToast "Updated to $($script:AppVersion) (from $($u.From)). What's new is on the release page and in About." 'Ok' 8 } } catch {}
        if ($script:Settings.CheckUpdates -ne $false) { try { Start-RcsUpdateCheck $false } catch {} }
    })
    [void]$w.ShowDialog()
}
#endregion

#region ===== Entry point =====
$script:RcsScriptPath = $PSCommandPath
Initialize-RcsDataDir $DataDir
[void](Import-RcsSettings)

if ($LibraryOnly) { return }

if ($RunJob -gt 0) {
    $code = 99
    try { $code = Invoke-RcsHeadless $RunJob }
    catch {
        try { Add-Content -LiteralPath (Join-Path $script:DataDir 'scheduled-errors.log') -Value ("{0}  job {1}: {2}" -f (Get-Date).ToString('s'), $RunJob, $_.Exception.Message) } catch {}
    }
    exit $code
}

# WPF needs a single-threaded apartment. PowerShell 7 may start in MTA, so relaunch if needed.
if ([Threading.Thread]::CurrentThread.GetApartmentState() -ne 'STA') {
    $exe = (Get-Process -Id $PID).Path
    $conhost = Join-Path $env:SystemRoot 'System32\conhost.exe'
    $psArgs = '-NoProfile -STA -ExecutionPolicy Bypass -WindowStyle Hidden -File "' + $script:RcsScriptPath + '" -DataDir "' + $script:DataDir + '"' + $(if ($Elevated) { ' -Elevated' } else { '' })
    if ((Test-Path -LiteralPath $conhost) -and [Environment]::OSVersion.Version.Build -ge 17763) { Start-Process -FilePath $conhost -ArgumentList ('--headless "' + $exe + '" ' + $psArgs) }
    else { Start-Process -FilePath $exe -ArgumentList $psArgs -WindowStyle Hidden }
    return
}

# 'Always start as administrator': relaunch elevated. If the Windows prompt is cancelled, carry on without admin rights.
if (-not $Elevated -and -not $env:RCS_NO_ELEVATE -and (Test-RcsWantAdmin) -and -not ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    $l = Get-RcsHiddenLaunch -ForRestart
    $started = $false
    try { Start-Process -FilePath $l.File -ArgumentList $l.Args -Verb RunAs -WindowStyle Hidden | Out-Null; $started = $true } catch {}
    if ($started) { return }
}

Add-Type -AssemblyName PresentationFramework, PresentationCore, WindowsBase, System.Xaml, System.Windows.Forms
if (-not ('RcsShell' -as [type]) -or -not ([type]'RcsShell').GetMethod('HideOwnConsole')) {
    Import-RcsCompiledType 'RcsShell' @'
using System;
using System.Runtime.InteropServices;
public static class RcsShell {
    [DllImport("shell32.dll", CharSet = CharSet.Unicode)]
    public static extern int SetCurrentProcessExplicitAppUserModelID(string appId);
    [DllImport("kernel32.dll")] public static extern IntPtr GetConsoleWindow();
    [DllImport("kernel32.dll")] public static extern uint GetConsoleProcessList(uint[] list, uint count);
    [DllImport("user32.dll")] public static extern bool ShowWindow(IntPtr hWnd, int nCmdShow);
    // Hide the console only if this process is its sole owner (started by double-click / "Run with PowerShell" /
    // a launcher). When started from a terminal you already had open, the console is shared and stays visible.
    public static bool HideOwnConsole() {
        IntPtr h = GetConsoleWindow();
        if (h == IntPtr.Zero) return false;
        uint[] list = new uint[8];
        if (GetConsoleProcessList(list, 8) > 1) return false;
        return ShowWindow(h, 0);
    }
}
'@
}
# Own taskbar identity, so the taskbar shows this app's icon instead of PowerShell's.
try { [void][RcsShell]::SetCurrentProcessExplicitAppUserModelID('RoboCopyStudioPro.App') } catch {}
try { [void][RcsShell]::HideOwnConsole() } catch {}
[System.Windows.Forms.Application]::EnableVisualStyles()

Show-RcsSplash
try { Update-RcsSplash 'Checking Robocopy…'; [void](Get-RcsCapabilities) } catch {}
try { Invoke-RcsAutoBackup } catch {}
try { Show-RcsMainWindow } finally { Close-RcsSplash }
#endregion
