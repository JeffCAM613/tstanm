# ============================================================================
# EPF Anonymization - The run
# ============================================================================
# Purpose : Implementation of run_epf_anonymization.bat. Reads the command
#           line and config\anonymization_epf.ini, asks for what they leave
#           blank, gets ready by itself (sqlplus, the database as SYS, the EPF
#           tables of ANON_META, the engine and its nine parts, the
#           inventory), then runs the anonymization of OPPAYMENTS - or its
#           dry run - in one sqlplus session while a second one watches it,
#           verifies a run, and leaves a folder with the run's report
#           (report.html), its output and its figures. A fork of OP's
#           op\lib\anon.ps1, and the Windows twin of epf/lib/epf.sh: the
#           same screen and the same way of working.
# Usage   : run_epf_anonymization.bat [/dryrun] [/auto] [/force] [/verbose]
#           [/no-open] [/no-color] [/sid <SID>] [/bank y|n] [/no-tune],
#           or /cleanup [/auto] [/sid <SID>], or /inventory <file>, or /help
# Requires: Windows PowerShell 5.1; sqlplus.exe in PATH or in
#           ORACLE_HOME\bin. OP anonymized first, on the same database.
# Exit    : 0 PASS (a dry run: completed), 1 failed or not started, 2 FAIL,
#           3 REVIEW REQUIRED, 4 INCOMPLETE, 5 stopped with Ctrl+C.
#
# It logs in as SYS with its password, on the database host or from another
# one. The password reaches sqlplus on its standard input only: never on a
# command line, in a file this tool writes, or in the environment of a
# process it starts.
# ============================================================================

Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'

$script:CliArgs    = @($args)
$script:EpfDir     = Split-Path -Parent $PSScriptRoot
$script:RootDir    = Split-Path -Parent $script:EpfDir
$script:SqlDir     = Join-Path $script:EpfDir 'sql'
$script:RunSqlDir  = Join-Path $script:SqlDir 'run'
$script:VerifySql  = Join-Path $script:EpfDir 'verify\verify_epf_coverage.sql'
$script:ConfigDir  = Join-Path $script:RootDir 'config'
$script:ConfigFile = Join-Path $script:ConfigDir 'anonymization_epf.ini'
$script:LogRoot    = Join-Path $script:EpfDir 'logs'
$script:Width      = 80

# Exit codes, as the user guide lists them.
$script:ExitPass       = 0
$script:ExitError      = 1
$script:ExitVerifyFail = 2
$script:ExitReview     = 3
$script:ExitIncomplete = 4
$script:ExitStopped    = 5

# The launcher as it can be typed from the current directory: its path from
# there when it lies below it, its full path otherwise. Every command the
# screen tells the operator to type begins with it.
$script:Launcher = Join-Path $script:EpfDir 'run_epf_anonymization.bat'
try {
    $here = (Get-Location).ProviderPath.TrimEnd('\') + '\'
    if ($script:Launcher.StartsWith($here, [StringComparison]::OrdinalIgnoreCase)) {
        $script:Launcher = $script:Launcher.Substring($here.Length)
    }
} catch {
    $script:Launcher = 'run_epf_anonymization.bat'
}
if ($script:Launcher.Contains(' ')) { $script:Launcher = '"' + $script:Launcher + '"' }

# Output: colour, /verbose, console.log of the run (lines written before its
# folder exists are kept and written when it is created), and the status line
# rewritten in place on a console (Show-Status).
$script:UseColor    = $true
$script:Verbose     = $false
$script:LogFile     = $null
$script:Buffered    = New-Object 'System.Collections.Generic.List[string]'
$script:StatusLine  = $false
$script:StatusShown = $false
$script:LastConsole = Get-Date
$script:Utf8        = New-Object System.Text.UTF8Encoding($false)

# sqlplus and the processes started from it, ended on every way out.
$script:SqlPlus     = $null
$script:Children    = New-Object 'System.Collections.Generic.List[System.Diagnostics.Process]'
$script:ReadyMarker = 'ANON_SESSION_READY'
$script:ConnectTimeoutS = 120
# A monitor that does not answer a progress query within this many seconds is
# waited for; after LiveGiveUpS seconds of silence the live view is given up.
$script:PollTimeoutS = 60
$script:LiveGiveUpS = 600
# Errors printed by a CONNECT that succeeded: a password about to expire.
$script:ConnectWarnings = 'ORA-28002|ORA-28011'
$script:OracleCode = 'ORA-[0-9]{5}|SP2-[0-9]{4}'
# A session whose database session is gone: killed, timed out, or its
# connection lost.
$script:SessionLost = 'ORA-(00028|01012|02396|03113|03114|03135)|SP2-0640'

# The database as the operator gave it (ORACLE_SID), once connected; whether
# the tablespaces of the EPF tables of ANON_META are those of OPPAYMENTS
# (Find-Tablespaces); the state of the run, once it has one.
$script:Tns     = ''
$script:TsFound = $false
$script:Run     = $null

# Ctrl+C read as a key (Enable-StopKey), and whether it was pressed.
$script:StopKeys  = $false
$script:StopAsked = $false

# sqlplus reads its input in the console code page. With a UTF-8 console .NET
# would begin each session's input with a byte order mark, which sqlplus
# rejects on the CONNECT line: the encoding is kept, without the mark.
try {
    if ([Console]::InputEncoding.CodePage -eq 65001 -and [Console]::InputEncoding.GetPreamble().Length -gt 0) {
        [Console]::InputEncoding = New-Object System.Text.UTF8Encoding($false)
    }
} catch {
    # No console attached: sessions use the ANSI code page, which has no mark.
}

. (Join-Path $PSScriptRoot 'epf_screen.ps1')
. (Join-Path $PSScriptRoot 'epf_html.ps1')

# ----------------------------------------------------------------------------
# Output
# ----------------------------------------------------------------------------

# Appends a line to console.log of the run; lines written before the run
# folder exists are kept until it is created.
function Write-Log {
    param([string]$Text)
    if ($null -ne $script:LogFile) {
        [System.IO.File]::AppendAllText($script:LogFile, $Text + "`r`n", $script:Utf8)
    } else {
        $script:Buffered.Add($Text)
    }
}

# A line on the console (in colour) and in console.log. -Detail: on the
# console only with /verbose; -NoLog: on the console only.
function Write-Out {
    param([string]$Text = '', [string]$Color = '', [switch]$NoLog, [switch]$Detail)
    if ($script:Verbose -or -not $Detail) {
        Clear-Status
        if ($script:UseColor -and $Color -ne '') {
            Write-Host $Text -ForegroundColor $Color
        } else {
            Write-Host $Text
        }
        $script:LastConsole = Get-Date
    }
    if (-not $NoLog) { Write-Log $Text }
}

# The status line: one line rewritten in place on a console, cleared before
# the next line is written (Write-Out); never logged.
function Show-Status {
    param([string]$Text)
    if (-not $script:StatusLine) { return }
    $width = 0
    try { $width = [Console]::WindowWidth - 1 } catch { $width = 0 }
    if ($width -lt 20) { return }
    if ($Text.Length -gt $width) { $Text = $Text.Substring(0, $width - 3) + '...' }
    $previous = [Console]::ForegroundColor
    if ($script:UseColor) { [Console]::ForegroundColor = [ConsoleColor]::DarkGray }
    try {
        [Console]::Write("`r" + $Text.PadRight($width) + "`r")
    } finally {
        [Console]::ForegroundColor = $previous
    }
    $script:StatusShown = $true
}

function Clear-Status {
    if (-not $script:StatusShown) { return }
    $script:StatusShown = $false
    $width = 79
    try { $width = [Console]::WindowWidth - 1 } catch { $width = 79 }
    [Console]::Write("`r" + (' ' * $width) + "`r")
}

# Output of sqlplus, line by line without its trailing blank lines: on the
# console only with /verbose (-Detail) and always in console.log. The lines
# the wrapper reads (ANON_...) are left out of the console.
function Show-Lines {
    param([string[]]$Lines, [switch]$Detail)
    $last = $Lines.Count - 1
    while ($last -ge 0 -and $Lines[$last].Trim() -eq '') { $last-- }
    for ($i = 0; $i -le $last; $i++) {
        $line = $Lines[$i].TrimEnd()
        if ($line -cmatch '^ANON_[A-Z_]+\|') { Write-Log $line; continue }
        $color = ''
        if ($line -match 'ORA-\d{5}|SP2-\d{4}|BLOCKED|INVALID') { $color = 'Red' }
        elseif ($line -match '\bREVIEW\b') { $color = 'Yellow' }
        Write-Out $line $color -Detail:$Detail
    }
}

# Lines of the engine for report.txt: all but the ones this tool reads.
function Add-Report {
    param([string[]]$Lines)
    foreach ($line in $Lines) {
        if ($line -cnotmatch '^ANON_[A-Z_]+\|') { $script:Run.Report.Add($line) }
    }
}

# Ends the tool: the message (red unless the code is 0), then the exit code.
function Exit-Tool {
    param([int]$Code, [string]$Message = '')
    if ($Message -ne '') {
        if ($Code -eq 0) { Write-Out (' ' + $Message) } else { Write-Out (' ' + $Message) 'Red' }
    }
    Stop-Children
    Disable-StopKey
    exit $Code
}

function Show-Help {
    $text = @'
EPF Anonymization

  Replaces the client data of OPPAYMENTS, the payment schema of EPF, on a
  restored copy of the database where OP was anonymized first: the party,
  account and bank codes get the replacement OP gave them, account numbers
  get synthetic ones, references a replacement of the same shape, free text
  and bank details are emptied, labels and user names anonymized, settings
  made inert. What is covered is listed in config\inventory_epf.csv. The
  work is done in nine parts, each one a transaction of its own; a big table
  is changed in batches, each committed (BATCH_SIZE, BATCH_MIN_ROWS of
  config\anonymization_epf.ini).

Usage
  run_epf_anonymization.bat
      The run: it checks, shows what it will change, then asks for YES.
  run_epf_anonymization.bat /dryrun
      What a run would change. Changes no data: it installs the tool only
      (its tables in ANON_META, its packages and grants in OPPAYMENTS).
  run_epf_anonymization.bat /auto
      Asks nothing: everything comes from the configuration file, the
      command line and the environment. A run still asks for YES; add
      /force to skip it.
  run_epf_anonymization.bat /cleanup
      Once the work on the copy is done: takes the tool out of OPPAYMENTS
      (drops its packages, revokes the privileges it gave). ANON_META keeps
      the runs; a next run installs the tool again.
  run_epf_anonymization.bat /inventory <file>
      Writes the inventory as SQL to <file> and stops. Touches no database.

Options
  /sid <SID>   the database: its alias in tnsnames.ora, or host:port/service
               (ORACLE_SID of config\anonymization_epf.ini)
  /bank y|n    y anonymizes the bank details of the payments, n keeps them
               for troubleshooting (MASK_TRANSACTION_BANK_DETAILS)
  /no-tune     the redo, the undo and the indexes of the database are left
               as they are
  /verbose     every line of the engine on the screen, as it comes
  /no-open     report.html is not opened in the browser at the end
  /no-color    no colours on the screen
  /help        this text

Login
  As SYS, with its password, on the database host or from another one:
  asked for, masked, when config\anonymization_epf.ini leaves it blank;
  without questions (/auto), ANON_SYS_PASSWORD in the environment. It
  reaches sqlplus on its input only. The database is the one of OP and
  OPPAYMENTS: for a container database, the alias of its pluggable
  database.

The database, made ready for the work
  Once YES is typed, a run makes the redo four groups of 1 GB where it is
  smaller (they stay), and keeps the undo for 60 s while it works (put back
  at its end). The redo of a pluggable database is the container's: kept.
  When PAYMENT has no index on bulk_payment_id, it builds one for its work
  (dropped at its end): the hash of a bulk payment reads PAYMENT by that
  column, and with no index each bulk is a full read of PAYMENT, hours on a
  large one. A run that cannot build it does not start. /no-tune leaves
  all three as they are.

Every run, dry runs included, leaves a folder in epf\logs:
  report.html    the result, the figures, the checks; opened at the end
  report.txt     what the engine printed
  verify.txt     what the verification printed (a run)
  console.log    every line of the screen, and the engine's
  results.txt    the figures report.html is built from (counts only)
  manifest.txt   the run in key=value lines
  inventory.sql  the inventory as it was loaded

Ctrl+C asks the run to stop once the part it works on is done, or between
two batches of a big table (they stay committed); it enables the triggers of
OPPAYMENTS again and ends. A new run resumes from the first part not done,
after its last batch. Closing the window instead is not safe.

Exit codes
  0  PASS - the run was verified complete; a dry run that completed
  1  failed, or not started (refused by its checks, or not confirmed)
  2  FAIL - client data is still present, or a hash is stale
  3  REVIEW REQUIRED - text columns with no rule, or values left for review
  4  INCOMPLETE - the bank details of the payments were kept
  5  stopped with Ctrl+C
'@
    Write-Host $text.Replace('run_epf_anonymization.bat', $script:Launcher)
}

# ----------------------------------------------------------------------------
# Command line and configuration
# ----------------------------------------------------------------------------

# The options: /dryrun or -dryrun or --dryrun alike. The options of the
# former launcher are said to be gone, with what replaces them.
function Read-Arguments {
    param([object[]]$List)
    $result = @{ DryRun = $false; Auto = $false; Force = $false; Verbose = $false; NoOpen = $false; Help = $false;
                 NoColor = $false; Inventory = $null; Sid = ''; Bank = ''; NoTune = $false; Cleanup = $false }
    $i = 0
    while ($i -lt $List.Count) {
        $arg = ([string]$List[$i]).Trim()
        $name = $arg.ToLowerInvariant() -replace '^(/|--?)', ''
        if ($name -eq 'dryrun' -or $name -eq 'dry-run') { $result.DryRun = $true }
        elseif ($name -eq 'auto') { $result.Auto = $true }
        elseif ($name -eq 'force') { $result.Force = $true }
        elseif ($name -eq 'verbose') { $result.Verbose = $true }
        elseif ($name -eq 'no-open' -or $name -eq 'noopen') { $result.NoOpen = $true }
        elseif ($name -eq 'no-color' -or $name -eq 'nocolor') { $result.NoColor = $true }
        elseif ($name -eq 'no-tune' -or $name -eq 'notune') { $result.NoTune = $true }
        elseif ($name -eq 'cleanup' -or $name -eq 'clean-up') { $result.Cleanup = $true }
        elseif ($name -eq 'help' -or $name -eq 'h' -or $name -eq '?') { $result.Help = $true }
        elseif ($name -eq 'sid') {
            $i++
            if ($i -ge $List.Count -or ([string]$List[$i]).Trim() -eq '') {
                Exit-Tool $script:ExitError ('/sid needs the database, for example: ' + $script:Launcher + ' /sid EPFDB')
            }
            $result.Sid = ([string]$List[$i]).Trim()
        } elseif ($name -eq 'bank') {
            $i++
            $value = $null
            if ($i -lt $List.Count) { $value = ConvertTo-YesNo ([string]$List[$i]) }
            if ($null -eq $value) {
                Exit-Tool $script:ExitError ('/bank needs y (anonymize the bank details of the payments) or n (keep them), for example: ' +
                                              $script:Launcher + ' /bank y')
            }
            $result.Bank = $value
        } elseif ($name -eq 'inventory') {
            $i++
            if ($i -ge $List.Count -or ([string]$List[$i]).Trim() -eq '') {
                Exit-Tool $script:ExitError ('/inventory needs the file to write, for example: ' + $script:Launcher +
                                              ' /inventory "%TEMP%\inventory.sql"')
            }
            $result.Inventory = [string]$List[$i]
        } elseif ($name -eq 'from') {
            Exit-Tool $script:ExitError '/from is gone: a run resumes by itself from the first part not done.'
        } elseif ($name -eq 'rehearse') {
            Exit-Tool $script:ExitError ('/rehearse is gone: ' + $script:Launcher + ' /dryrun counts what a run would change, and changes nothing.')
        } elseif ($name -eq 'check') {
            Exit-Tool $script:ExitError ('/check is gone: ' + $script:Launcher + ' /dryrun checks the database, and changes nothing.')
        } elseif ($name -eq 'install') {
            Exit-Tool $script:ExitError '/install is gone: every run installs the engine and its parts itself.'
        } elseif ($name -eq 'tune' -or $name -eq 'untune') {
            Exit-Tool $script:ExitError ('/' + $name + ' is gone: a run makes the database ready itself, and puts the undo back at its end (/no-tune: neither).')
        } else {
            Exit-Tool $script:ExitError ('Unknown option ' + $arg + '. ' + $script:Launcher + ' /help lists the options.')
        }
        $i++
    }
    if ($result.Cleanup -and $result.DryRun) {
        Exit-Tool $script:ExitError '/cleanup and /dryrun do not go together: /cleanup changes no data, it takes the tool out of OPPAYMENTS.'
    }
    return $result
}

# config\anonymization_epf.ini: NAME=VALUE lines; lines starting with @REM,
# REM, # or ; are comments. $null when there is no such file.
function Read-ConfigFile {
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) { return $null }
    $values = @{}
    foreach ($line in [System.IO.File]::ReadAllLines($Path)) {
        $text = $line.Trim()
        if ($text -eq '' -or $text.StartsWith('@') -or $text.StartsWith('#') -or $text.StartsWith(';') -or
            $text -match '^(?i)rem(\s|$)') { continue }
        $eq = $text.IndexOf('=')
        if ($eq -lt 1) { continue }
        $values[$text.Substring(0, $eq).Trim().ToUpperInvariant()] = $text.Substring($eq + 1).Trim()
    }
    return $values
}

# A setting counts as not given when it is missing, blank, or still a
# <PLACEHOLDER> of the template.
function Test-Given {
    param([hashtable]$Settings, [string]$Key)
    if (-not $Settings.ContainsKey($Key)) { return $false }
    $value = [string]$Settings[$Key]
    return ($value.Trim() -ne '' -and $value.IndexOf('<') -lt 0)
}

# y or n for a yes/no value (also yes, true, 1, o, oui / no, false, 0, non);
# $null for anything else.
function ConvertTo-YesNo {
    param([string]$Value)
    $v = $Value.Trim().ToUpperInvariant()
    if (@('Y', 'YES', 'TRUE', '1', 'O', 'OUI') -contains $v) { return 'y' }
    if (@('N', 'NO', 'FALSE', '0', 'NON') -contains $v) { return 'n' }
    return $null
}

# The version of the engine this wrapper installs.
function Get-ToolVersion {
    foreach ($line in [System.IO.File]::ReadAllLines((Join-Path $script:SqlDir '30_install_engine.sql'))) {
        if ($line -match "c_version\s+CONSTANT\s+VARCHAR2\(\d+\)\s*:=\s*'([^']+)'") { return $Matches[1] }
    }
    return ''
}

# ----------------------------------------------------------------------------
# Input
# ----------------------------------------------------------------------------

# One line typed by the operator. On a console the keys are read one by one,
# so that Ctrl+C - read as a key while sessions run - cancels the question
# ($null) rather than the tool; -Mask shows * for each character. When the
# input is a file or a pipe, its next line ($null at its end).
function Read-ConsoleLine {
    param([switch]$Mask)
    if ([Console]::IsInputRedirected) {
        # Nothing is echoed: the prompt's line is ended here.
        $line = [Console]::In.ReadLine()
        Write-Host ''
        return $line
    }
    $buffer = New-Object System.Text.StringBuilder
    while ($true) {
        $key = [Console]::ReadKey($true)
        if ($key.Key -eq [ConsoleKey]::Enter) {
            [Console]::WriteLine()
            return $buffer.ToString()
        }
        if ($key.Key -eq [ConsoleKey]::C -and ($key.Modifiers -band [ConsoleModifiers]::Control)) {
            [Console]::WriteLine()
            $script:StopAsked = $true
            return $null
        }
        if ($key.Key -eq [ConsoleKey]::Backspace) {
            if ($buffer.Length -gt 0) {
                $buffer.Length = $buffer.Length - 1
                [Console]::Write("`b `b")
            }
            continue
        }
        if ($key.KeyChar -ne [char]0 -and -not [char]::IsControl($key.KeyChar)) {
            $null = $buffer.Append($key.KeyChar)
            if ($Mask) { [Console]::Write('*') } else { [Console]::Write($key.KeyChar) }
        }
    }
}

# A divider before a question, so that each one stands apart.
function Write-Ask {
    param([string]$Title)
    $text = ' -- ' + $Title + ' '
    Write-Out ''
    Write-Out ($text + ('-' * [Math]::Max(3, $script:Width - $text.Length))) 'DarkCyan'
}

# Writes a prompt, marked ">" and in colour, and reads the answer.
function Read-Prompt {
    param([string]$Label, [switch]$Mask)
    Clear-Status
    $text = ' > ' + $Label + ': '
    if ($script:UseColor) { Write-Host $text -NoNewline -ForegroundColor Cyan } else { Write-Host $text -NoNewline }
    return (Read-ConsoleLine -Mask:$Mask)
}

# The operator stopped at a question (Ctrl+C, or an input with no more
# lines): nothing has changed yet.
function Stop-AtQuestion {
    param([string]$What)
    Exit-Tool $script:ExitStopped ('Stopped at the question "' + $What + '". Nothing was changed.')
}

# A value: asked until one is given; Enter takes the default.
function Read-Answer {
    param([string]$Prompt, [string]$Default = '', [string]$Pattern = '', [string]$Hint = 'a value is required')
    $label = $Prompt
    if ($Default -ne '') { $label = $label + ' [' + $Default + ']' }
    while ($true) {
        $answer = Read-Prompt $label
        if ($null -eq $answer) { Stop-AtQuestion $Prompt }
        if ($answer.Trim() -eq '') { $answer = $Default }
        $answer = $answer.Trim()
        if ($answer -ne '' -and ($Pattern -eq '' -or $answer -match $Pattern)) {
            Write-Log (' > ' + $label + ': ' + $answer)
            return $answer
        }
        Write-Out ('   ' + $Hint) 'Yellow' -NoLog
    }
}

function Read-YesNoAnswer {
    param([string]$Prompt, [string]$Default = 'y', [string]$Choices = $Default)
    while ($true) {
        $answer = Read-Prompt ($Prompt + ' [' + $Choices + ']')
        if ($null -eq $answer) { Stop-AtQuestion $Prompt }
        if ($answer.Trim() -eq '') { $answer = $Default }
        $value = ConvertTo-YesNo $answer
        if ($null -ne $value) {
            Write-Log (' > ' + $Prompt + ' [' + $Default + ']: ' + $value)
            return $value
        }
        Write-Out '   y or n' 'Yellow' -NoLog
    }
}

function ConvertFrom-Secure {
    param([System.Security.SecureString]$Secure)
    $bstr = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($Secure)
    try {
        return [Runtime.InteropServices.Marshal]::PtrToStringBSTR($bstr)
    } finally {
        [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($bstr)
    }
}

function ConvertTo-Secure {
    param([string]$Text)
    $secure = New-Object System.Security.SecureString
    foreach ($c in $Text.ToCharArray()) { $secure.AppendChar($c) }
    $secure.MakeReadOnly()
    return $secure
}

# A password, masked. Kept as a SecureString until it is written on the input
# of a sqlplus session.
function Read-Password {
    param([string]$Prompt)
    while ($true) {
        $answer = Read-Prompt $Prompt -Mask
        if ($null -eq $answer) { Stop-AtQuestion $Prompt }
        if ($answer -ne '') {
            Write-Log (' > ' + $Prompt + ': ********')
            return (ConvertTo-Secure $answer)
        }
        Write-Out '   a value is required' 'Yellow' -NoLog
    }
}

# ----------------------------------------------------------------------------
# The inventory
# ----------------------------------------------------------------------------

# The rows of an inventory CSV: table,column,rule,category,source,notes. Lines
# starting with # and blank lines are skipped, and the header line. The
# column * stands for every column of its table. The notes are the rest of
# the line, commas included. Where keeps the file and line of each row, for
# the errors the database finds in it. A line that is not a valid row stops
# the run, with its file and line number.
function Read-InventoryCsv {
    param([string]$Path, [string]$Source)
    $rows = New-Object 'System.Collections.Generic.List[object]'
    $file = Split-Path -Leaf $Path
    $n = 0
    foreach ($line in [System.IO.File]::ReadAllLines($Path)) {
        $n++
        $text = $line.Trim()
        if ($text -eq '' -or $text.StartsWith('#', [StringComparison]::Ordinal)) { continue }
        $field = $text.Split([char[]]@(','), 6)
        $table = $field[0].Trim()
        if ($table.ToLowerInvariant() -eq 'table_name') { continue }
        $column = ''
        $rule = ''
        $category = ''
        if ($field.Count -ge 2) { $column = $field[1].Trim() }
        if ($field.Count -ge 3) { $rule = $field[2].Trim() }
        if ($field.Count -ge 4) { $category = $field[3].Trim() }
        $bad = ''
        if ($field.Count -lt 4) {
            $bad = 'expected table,column,rule,category,source,notes'
        } elseif ($table -cnotmatch '^[A-Za-z][A-Za-z0-9_$#]*$' -or ($column -cnotmatch '^[A-Za-z][A-Za-z0-9_$#]*$' -and $column -cne '*')) {
            $bad = 'a table or column name has characters a name cannot have'
        } elseif ($rule -cnotmatch '^[A-Za-z_]+$' -or $category -cnotmatch '^[A-Za-z_]+$') {
            $bad = 'the rule or the category is not a single word'
        }
        if ($bad -ne '') {
            Exit-Tool $script:ExitError ($file + ', line ' + $n + ': ' + $bad + '. Correct the line, or comment it out with #.')
        }
        $notes = ''
        if ($field.Count -ge 6) { $notes = $field[5].Trim() }
        $rows.Add([pscustomobject]@{ Table = $table; Column = $column; Rule = $rule; Category = $category; Notes = $notes;
                                     Source = $Source; Where = ($file + ', line ' + $n) })
    }
    return ,$rows.ToArray()
}

# The inventory as SQL: the rows loaded before are deleted, then one INSERT
# per row, numbered in file order. A site row (CUSTOM) replaces the shipped
# rows of the same column: the custom file comes second, and its DELETE of
# the shipped rows goes first - two site rows of one column, each scoped by
# [only-if: ...], are both kept. Quotes in the notes are doubled.
function New-InventorySql {
    param([object[]]$BaseRows, [object[]]$CustomRows)
    $sql = New-Object 'System.Collections.Generic.List[string]'
    $sql.Add('SET DEFINE OFF')
    $sql.Add('SET FEEDBACK OFF')
    $sql.Add('DELETE FROM anon_meta.epf_item;')
    $seq = 0
    foreach ($r in @($BaseRows) + @($CustomRows)) {
        $seq++
        $table = $r.Table.Replace("'", '')
        $column = $r.Column.Replace("'", '')
        if ($r.Source -ceq 'CUSTOM') {
            $sql.Add("DELETE FROM anon_meta.epf_item WHERE table_name=UPPER('" + $table + "') AND column_name=UPPER('" + $column +
                     "') AND source='BASE';")
        }
        $sql.Add('INSERT INTO anon_meta.epf_item (seq,table_name,column_name,rule,category,source,notes) VALUES (' + $seq +
                 ",UPPER('" + $table + "'),UPPER('" + $column + "'),UPPER('" + $r.Rule + "'),UPPER('" + $r.Category + "'),'" +
                 $r.Source + "','" + $r.Notes.Replace("'", "''") + "');")
    }
    $sql.Add('COMMIT;')
    $sql.Add('SET DEFINE ON')
    return ,$sql.ToArray()
}

# The site inventory file named by EPF_CUSTOM_INVENTORY, in config\.
function Get-CustomInventoryPath {
    param([hashtable]$Settings)
    $name = 'inventory_epf_custom.csv'
    if (Test-Given $Settings 'EPF_CUSTOM_INVENTORY') { $name = [string]$Settings['EPF_CUSTOM_INVENTORY'] }
    return (Join-Path $script:ConfigDir $name)
}

# /inventory <file>: the inventory as SQL, written to a file; no database.
function Invoke-InventoryOnly {
    param([string]$Target)
    $settings = Read-ConfigFile $script:ConfigFile
    if ($null -eq $settings) { $settings = @{} }
    $base = Join-Path $script:ConfigDir 'inventory_epf.csv'
    if (-not (Test-Path -LiteralPath $base)) { Exit-Tool $script:ExitError ('The inventory was not found: ' + $base) }
    $custom = Get-CustomInventoryPath $settings
    $customRows = @()
    if (Test-Path -LiteralPath $custom) { $customRows = Read-InventoryCsv $custom 'CUSTOM' }
    $sql = New-InventorySql (Read-InventoryCsv $base 'BASE') $customRows
    $full = $Target
    try {
        $full = [System.IO.Path]::GetFullPath($Target)
        [System.IO.File]::WriteAllLines($full, $sql, $script:Utf8)
    } catch {
        Exit-Tool $script:ExitError ('The inventory could not be written to ' + $full + '.')
    }
    Write-Out (' Inventory written to ' + $full)
    exit $script:ExitPass
}

# ----------------------------------------------------------------------------
# sqlplus sessions
# ----------------------------------------------------------------------------

function Find-SqlPlus {
    $command = Get-Command 'sqlplus.exe' -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($null -ne $command) { return $command.Path }
    $oracleHome = [Environment]::GetEnvironmentVariable('ORACLE_HOME')
    if (-not [string]::IsNullOrEmpty($oracleHome)) {
        $candidate = Join-Path $oracleHome 'bin\sqlplus.exe'
        if (Test-Path -LiteralPath $candidate) { return $candidate }
    }
    return $null
}

# A sqlplus process: no window, its input, output and errors redirected, in
# the folder of EPF.
function New-SqlProcessInfo {
    param([string]$Arguments)
    $info = New-Object System.Diagnostics.ProcessStartInfo
    $info.FileName = $script:SqlPlus
    $info.Arguments = $Arguments
    $info.UseShellExecute = $false
    $info.RedirectStandardInput = $true
    $info.RedirectStandardOutput = $true
    $info.RedirectStandardError = $true
    $info.CreateNoWindow = $true
    $info.WorkingDirectory = $script:EpfDir
    # A password given in the environment for /auto is not passed on.
    foreach ($name in @('ANON_SYS_PASSWORD', 'ANON_OP_PASSWORD')) { $info.EnvironmentVariables.Remove($name) }
    return $info
}

# sqlplus starts: a client missing its libraries is said here, not as a
# failed connection later.
function Test-SqlPlus {
    $output = ''
    try {
        $process = [System.Diagnostics.Process]::Start((New-SqlProcessInfo '-V'))
        $script:Children.Add($process)
        $process.StandardInput.Close()
        $out = $process.StandardOutput.ReadToEndAsync()
        $err = $process.StandardError.ReadToEndAsync()
        if ($process.WaitForExit(30000)) {
            $output = $out.Result + "`n" + $err.Result
        } else {
            try { $process.Kill() } catch { Write-Log (' sqlplus -V could not be ended: ' + $_.Exception.Message) }
            $output = 'no answer within 30 s'
        }
    } catch {
        $output = $_.Exception.Message
    }
    if ($output.Contains('SQL*Plus')) { return }
    $first = 'no output'
    foreach ($line in ($output -split "`r?`n")) {
        if ($line.Trim() -ne '') { $first = $line.Trim(); break }
    }
    Write-Out ('   ' + 'sqlplus'.PadRight(19) + $script:SqlPlus) 'Red'
    Exit-Tool $script:ExitError ('sqlplus does not start (' + $first + '). Check ORACLE_HOME, and that the bin folder of the Oracle client is in PATH.')
}

function New-Login {
    param([string]$User, [System.Security.SecureString]$Secret, [string]$Tns, [switch]$Sysdba)
    return [pscustomobject]@{ User = $User; Secret = $Secret; Tns = $Tns; Sysdba = [bool]$Sysdba }
}

# The CONNECT line written on the input of a session. The password is quoted,
# so that one with @ or / is not read as part of the connect string.
function Get-ConnectLine {
    param($Login)
    $line = 'CONNECT ' + $Login.User + '/"' + (ConvertFrom-Secure $Login.Secret) + '"@' + $Login.Tns
    if ($Login.Sysdba) { $line = $line + ' AS SYSDBA' }
    return $line
}

function Start-SqlProcess {
    $process = [System.Diagnostics.Process]::Start((New-SqlProcessInfo '-S -L /nolog'))
    $script:Children.Add($process)
    return $process
}

# Ends every sqlplus session still running, so that none outlives the tool.
function Stop-Children {
    foreach ($child in $script:Children) {
        try {
            if (-not $child.HasExited) { $child.Kill() }
        } catch {
            Write-Log (' A sqlplus session could not be ended (PID ' + $child.Id + '): ' + $_.Exception.Message)
        }
    }
}

# A script of this tool, as sqlplus runs it: @"<path>" and its arguments.
function Get-ScriptLine {
    param([string]$Path, [string[]]$Arguments = @())
    $line = '@"' + $Path + '"'
    foreach ($a in $Arguments) { $line = $line + ' ' + $a }
    return $line
}

# A sqlplus session connected as $Login. Only the CONNECT line goes first,
# with a marker after it: sqlplus prints the marker once the CONNECT has
# finished, whether it succeeded or not. Returns Ok, Error (the ORA- or SP2-
# line of a CONNECT that failed), and the session: Process, Pending (the line
# being read), Errors (its standard error), Output (every line it printed),
# Await (the marker of a command that timed out, whose answer is still to
# come), AwaitLines (what was read of it) and AwaitSince (when the first one
# timed out).
function Open-Session {
    param($Login, [string]$Name)
    $process = Start-SqlProcess
    $session = [pscustomobject]@{ Name = $Name; Login = $Login; Process = $process; Pending = $null;
                                  Errors = $process.StandardError.ReadToEndAsync(); Ended = $false; Ok = $false; Error = '';
                                  Await = $null; AwaitLines = $null; AwaitSince = $null;
                                  Output = (New-Object 'System.Collections.Generic.List[string]') }
    $process.StandardInput.WriteLine((Get-ConnectLine $Login))
    $process.StandardInput.WriteLine('PROMPT ' + $script:ReadyMarker)
    $process.StandardInput.Flush()
    $deadline = (Get-Date).AddSeconds($script:ConnectTimeoutS)
    while ($true) {
        if ($null -eq $session.Pending) { $session.Pending = $process.StandardOutput.ReadLineAsync() }
        if ($session.Pending.Wait(250)) {
            $line = $session.Pending.Result
            $session.Pending = $null
            if ($null -eq $line) {
                $session.Ended = $true
                if ($session.Error -eq '') {
                    $session.Error = 'sqlplus ended before it connected.'
                    foreach ($l in $session.Output) {
                        if ($l.Trim() -ne '') { $session.Error = 'sqlplus ended before it connected: ' + $l.Trim(); break }
                    }
                }
                return $session
            }
            if ($line -eq $script:ReadyMarker) {
                if ($session.Error -eq '') { $session.Ok = $true } else { Close-Session $session -Kill }
                return $session
            }
            $session.Output.Add($line)
            if ($session.Error -eq '' -and $line -match '(ORA-\d{5}|SP2-\d{4}).*' -and $line -notmatch $script:ConnectWarnings) {
                $session.Error = $Matches[0].Trim()
            }
            continue
        }
        if ($script:StopKeys) { Test-StopKey }
        if ((Get-Date) -ge $deadline) {
            $session.Error = 'no answer from ' + $Login.Tns + ' within ' + $script:ConnectTimeoutS + ' s'
            Close-Session $session -Kill
            return $session
        }
    }
}

function Close-Session {
    param($Session, [switch]$Kill)
    if ($null -eq $Session) { return }
    try {
        if (-not $Session.Process.HasExited) {
            if ($Kill) {
                $Session.Process.Kill()
            } else {
                $Session.Process.StandardInput.WriteLine('EXIT')
                $Session.Process.StandardInput.Close()
                if (-not $Session.Process.WaitForExit(15000)) { $Session.Process.Kill() }
            }
        }
    } catch {
        Write-Log (' The ' + $Session.Name + ' session could not be closed cleanly: ' + $_.Exception.Message)
    }
}

# Sends commands to an open session and returns the lines it printed up to
# an end marker. $OnWait runs about every two seconds meanwhile (the live
# view), and Ctrl+C is read meanwhile; without $OnWait (the monitor's own
# commands) the keys are left for the wait that called it. A session that
# ends before the marker (its connection lost, sqlplus ended) sets Ended.
# $TimeoutS: 0 waits as long as the command takes. A command that times out
# is not lost: the session keeps its marker in Await and the lines read so
# far in AwaitLines, and the rest of its answer is taken up later
# (Receive-LateAnswer). A command sent meanwhile drops that answer, up to its
# marker, and reads its own.
function Invoke-SessionCommand {
    param($Session, [string[]]$Commands, [scriptblock]$OnWait = $null, [int]$TimeoutS = 0)
    if ($Session.Ended -or $Session.Process.HasExited) {
        $Session.Ended = $true
        return ,@()
    }
    $marker = 'ANON_END_' + [Guid]::NewGuid().ToString('N')
    $in = $Session.Process.StandardInput
    foreach ($c in $Commands) { $in.WriteLine($c) }
    $in.WriteLine('PROMPT ' + $marker)
    $in.Flush()
    $lines = New-Object 'System.Collections.Generic.List[string]'
    $next = (Get-Date).AddSeconds(2)
    $deadline = [datetime]::MaxValue
    if ($TimeoutS -gt 0) { $deadline = (Get-Date).AddSeconds($TimeoutS) }
    while ($true) {
        if ($null -eq $Session.Pending) { $Session.Pending = $Session.Process.StandardOutput.ReadLineAsync() }
        if ($Session.Pending.Wait(250)) {
            $line = $Session.Pending.Result
            $Session.Pending = $null
            if ($null -eq $line) {
                $Session.Ended = $true
                break
            }
            if ($line -eq $marker) { break }
            if ($null -eq $Session.Await) { $lines.Add($line) }
            elseif ($line -eq $Session.Await) { $Session.Await = $null }
            $Session.Output.Add($line)
        }
        if ($script:StopKeys -and $null -ne $OnWait) { Test-StopKey }
        if ($null -ne $OnWait -and (Get-Date) -ge $next) {
            & $OnWait
            $next = (Get-Date).AddSeconds(2)
        }
        if ((Get-Date) -ge $deadline) {
            if ($null -eq $Session.AwaitSince) { $Session.AwaitSince = Get-Date }
            $Session.Await = $marker
            $Session.AwaitLines = $lines
            throw (New-Object System.TimeoutException(('The ' + $Session.Name + ' session did not answer within ' + $TimeoutS + ' s.')))
        }
    }
    $Session.Await = $null
    $Session.AwaitSince = $null
    $Session.AwaitLines = $null
    return ,$lines.ToArray()
}

# The rest of the answer to a command that timed out: reads what the session
# prints, for a second at most, and keeps it with the lines read before.
# Done is true when the answer is through - Lines are then all of it - or the
# session ended; false while the database is still busy with it.
function Receive-LateAnswer {
    param($Session)
    $until = (Get-Date).AddSeconds(1)
    while ((Get-Date) -lt $until) {
        if ($null -eq $Session.Pending) { $Session.Pending = $Session.Process.StandardOutput.ReadLineAsync() }
        if (-not $Session.Pending.Wait(250)) { break }
        $line = $Session.Pending.Result
        $Session.Pending = $null
        if ($null -eq $line) {
            $Session.Ended = $true
            return [pscustomobject]@{ Done = $true; Lines = [string[]]@() }
        }
        $Session.Output.Add($line)
        if ($line -eq $Session.Await) {
            $all = $Session.AwaitLines.ToArray()
            $Session.Await = $null
            $Session.AwaitSince = $null
            $Session.AwaitLines = $null
            return [pscustomobject]@{ Done = $true; Lines = $all }
        }
        $Session.AwaitLines.Add($line)
    }
    return [pscustomobject]@{ Done = $false; Lines = [string[]]@() }
}

# One script in a session of its own: connect, run, EXIT. Returns ExitCode
# (1 when the session could not connect) and Lines. $OnWait as for
# Invoke-SessionCommand.
function Invoke-SqlScript {
    param($Login, [string]$Name, [string[]]$Commands, [scriptblock]$OnWait = $null)
    $session = Open-Session $Login $Name
    if (-not $session.Ok) {
        return [pscustomobject]@{ ExitCode = $script:ExitError; Lines = @($session.Output); Error = $session.Error }
    }
    $process = $session.Process
    foreach ($c in $Commands) { $process.StandardInput.WriteLine($c) }
    $process.StandardInput.WriteLine('EXIT')
    $process.StandardInput.Close()
    $next = (Get-Date).AddSeconds(2)
    while ($true) {
        if ($null -eq $session.Pending) { $session.Pending = $process.StandardOutput.ReadLineAsync() }
        if ($session.Pending.Wait(250)) {
            $line = $session.Pending.Result
            $session.Pending = $null
            if ($null -eq $line) { break }
            $session.Output.Add($line)
        }
        if ($script:StopKeys) { Test-StopKey }
        if ($null -ne $OnWait -and (Get-Date) -ge $next) {
            & $OnWait
            $next = (Get-Date).AddSeconds(2)
        }
    }
    $process.WaitForExit()
    $errors = $session.Errors.Result
    $lines = @($session.Output)
    if (-not [string]::IsNullOrEmpty($errors)) { $lines += @($errors -split "`r?`n") }
    return [pscustomobject]@{ ExitCode = $process.ExitCode; Lines = $lines; Error = '' }
}

# Connects as $Login and says what to: ANON_SESSION of run/session.sql.
function Test-Login {
    param($Login)
    $result = Invoke-SqlScript $Login ('test ' + $Login.User) @((Get-ScriptLine (Join-Path $script:RunSqlDir 'session.sql')))
    foreach ($line in $result.Lines) {
        if ($line -match '^ANON_SESSION\|([^|]*)\|([^|]*)\|([^|]*)\|([^|]*)\|(.*)$') {
            return [pscustomobject]@{ Ok = $true; Database = $Matches[2]; Container = $Matches[3]; Version = $Matches[4];
                                      Clock = $Matches[5]; Error = '' }
        }
    }
    $err = $result.Error
    if ($err -eq '') {
        foreach ($line in $result.Lines) { if ($line -match '(ORA-\d{5}|SP2-\d{4}).*') { $err = $Matches[0].Trim(); break } }
    }
    if ($err -eq '') { $err = 'the connection test printed nothing it could read' }
    return [pscustomobject]@{ Ok = $false; Database = ''; Container = ''; Version = ''; Clock = ''; Error = $err }
}

# ----------------------------------------------------------------------------
# Ctrl+C
# ----------------------------------------------------------------------------

# Ctrl+C becomes a key the tool reads, so that it cannot end the tool while a
# session works - and so that it never leaves the triggers of OPPAYMENTS
# disabled. Only when the console input is a keyboard.
function Enable-StopKey {
    if ([Console]::IsInputRedirected) { return }
    try {
        [Console]::TreatControlCAsInput = $true
        $script:StopKeys = $true
    } catch {
        $script:StopKeys = $false
    }
}

function Disable-StopKey {
    if (-not $script:StopKeys) { return }
    try { [Console]::TreatControlCAsInput = $false } catch { Write-Log (' ' + $_.Exception.Message) }
    $script:StopKeys = $false
}

# Reads the keys pressed while a session works: Ctrl+C asks for a stop, once.
function Test-StopKey {
    try {
        while ([Console]::KeyAvailable) {
            $key = [Console]::ReadKey($true)
            if ($key.Key -eq [ConsoleKey]::C -and ($key.Modifiers -band [ConsoleModifiers]::Control)) {
                if ($script:StopAsked) {
                    Write-Out ' Stop already asked for: the run stops once the part or batch it works on is done.' 'Yellow'
                } else {
                    $script:StopAsked = $true
                    Request-Stop
                }
            }
        }
    } catch {
        Write-Log (' Ctrl+C can no longer be read: ' + $_.Exception.Message)
        $script:StopKeys = $false
    }
}

# ----------------------------------------------------------------------------
# The run
# ----------------------------------------------------------------------------

function Get-RunLabel {
    param([long]$RunId)
    return 'E-' + $RunId.ToString('000000')
}

# epf\logs\<date>_<time>_E-<run>: the run's folder. console.log begins with
# every line written so far.
function New-RunFolder {
    param([long]$RunId)
    $folder = Join-Path $script:LogRoot ((Get-Date -Format 'yyyy-MM-dd_HHmmss') + '_' + (Get-RunLabel $RunId))
    New-Item -ItemType Directory -Path $folder -Force | Out-Null
    $script:LogFile = Join-Path $folder 'console.log'
    [System.IO.File]::WriteAllLines($script:LogFile, $script:Buffered.ToArray(), $script:Utf8)
    $script:Buffered.Clear()
    return $folder
}

# The folder as the screen shows it: from the current directory when it lies
# below it.
function Format-Folder {
    param([string]$Folder)
    try {
        $here = (Get-Location).ProviderPath.TrimEnd('\') + '\'
        if ($Folder.StartsWith($here, [StringComparison]::OrdinalIgnoreCase)) { return $Folder.Substring($here.Length) }
    } catch {
        return $Folder
    }
    return $Folder
}

function Write-RunFile {
    param([string]$Folder, [string]$Name, [string[]]$Lines)
    if ($null -eq $Folder -or $Folder -eq '') { return }
    [System.IO.File]::WriteAllLines((Join-Path $Folder $Name), [string[]]@($Lines), $script:Utf8)
}

# The ANON_RESULT line of a script's output: Status, Code, Message.
function Get-ScriptResult {
    param([string[]]$Lines)
    foreach ($line in $Lines) {
        if ($line -cmatch '^ANON_RESULT\|([A-Z]+)\|?([^|]*)\|?(.*)$') {
            return [pscustomobject]@{ Status = $Matches[1]; Code = $Matches[2]; Message = $Matches[3] }
        }
    }
    # No result line: the script did not run to its end (an error before it,
    # or the session ended).
    $message = ''
    foreach ($line in $Lines) { if ($line -match '(ORA-\d{5}|SP2-\d{4}).*') { $message = $Matches[0].Trim(); break } }
    if ($message -eq '') { $message = 'the session printed no result' }
    return [pscustomobject]@{ Status = 'FAILED'; Code = ''; Message = $message }
}

# A script of the tool as the operator runs it from another window, logged in
# as this run is.
function Get-ScriptHint {
    param([string]$ScriptAndArguments)
    return ('sqlplus sys@' + $script:Tns + ' as sysdba @' + $ScriptAndArguments)
}

# Asks the run to stop (stop.sql in the monitor session). The engine reads the
# request between two parts. Before the work begins, the run is stopped by
# the wrapper itself once the step under way ends.
function Request-Stop {
    $state = $script:Run
    if ($null -ne $state -and $state.Verifying) {
        Write-Out ' Ctrl+C: the run is complete; its verification is read-only and ends by itself in a moment.' 'Yellow'
        return
    }
    if ($null -eq $state -or $state.RunId -eq 0 -or -not $state.Working) {
        if ($null -ne $state -and $state.Worked) {
            Write-Out ' Ctrl+C: the work has ended; the run ends in a moment.' 'Yellow'
        } else {
            Write-Out ' Ctrl+C: stopping once the step under way ends. Nothing in OPPAYMENTS has been changed yet.' 'Yellow'
        }
        return
    }
    if ($state.DryRun) {
        Write-Out ' Ctrl+C: the dry run stops once the part it counts is done.' 'Yellow'
    } else {
        Write-Out ' Ctrl+C: the run stops once the part or batch it works on is done, then enables the triggers of OPPAYMENTS again.' 'Yellow'
    }
    if ($null -eq $state.Monitor) {
        Write-Out (' The monitor session is not available: run epf\sql\run\stop.sql ' + $state.RunId + ' as SYS to stop it.') 'Yellow'
        return
    }
    try {
        $lines = Invoke-SessionCommand $state.Monitor @((Get-ScriptLine (Join-Path $script:RunSqlDir 'stop.sql') @([string]$state.RunId))) -TimeoutS 60
        $line = @($lines | Where-Object { $_.StartsWith('ANON_STOP|', [StringComparison]::Ordinal) } | Select-Object -First 1)
        if ($line.Count -eq 0 -or -not ([string]$line[0]).StartsWith('ANON_STOP|REQUESTED', [StringComparison]::Ordinal)) {
            Write-Out (' The stop could not be asked for: ' + ($lines -join ' ')) 'Yellow'
        }
    } catch {
        Write-Out (' The stop could not be asked for: ' + $_.Exception.Message) 'Yellow'
    }
}

# One look at the run (poll.sql in the monitor session): the steps logged
# since the last look, where the run is now. A monitor that does not answer
# within PollTimeoutS is not given up at once - a database busy with the run
# can be slow to answer: the live view pauses and goes on when the answer
# comes (Receive-LateAnswer), and is given up after LiveGiveUpS seconds of
# silence. The run goes on either way.
function Update-LiveView {
    param([string]$Mode = 'RUN')
    $state = $script:Run
    if ($null -eq $state -or $null -eq $state.Monitor -or -not $state.Live) {
        Show-FlowStatus $null
        return
    }
    $monitor = $state.Monitor
    $poll = [pscustomobject]@{ Progress = $null; LongOp = $null; Batch = $null; Verify = @{} }
    # poll.sql returns 500 rows of the log at most: read on until it is
    # caught up.
    $batch = 500
    if ($null -ne $monitor.Await) {
        # A poll the database has not answered yet: not asked again until it
        # has. Its answer is read when it comes, like any other.
        $late = Receive-LateAnswer $monitor
        if (-not $late.Done) {
            $silent = ((Get-Date) - $monitor.AwaitSince).TotalSeconds
            if ($silent -ge $script:LiveGiveUpS) {
                $state.Live = $false
                Write-Out (' The live view stops: the database has not answered for ' + (Format-Clock $silent) + '. The run goes on.') 'Yellow'
                Write-Out (' To look at the run from another window: ' + $state.StatusHint) 'Yellow'
            }
            Show-FlowStatus $null
            return
        }
        if ($monitor.Ended) {
            $state.Live = $false
            Write-Out ' The live view stops: its session ended. The run goes on.' 'Yellow'
            return
        }
        $batch = Read-PollLines $late.Lines $poll
    }
    while ($batch -ge 500) {
        $command = Get-ScriptLine (Join-Path $script:RunSqlDir 'poll.sql') @([string]$state.RunId, [string]$state.LastStep, $Mode)
        try {
            $lines = Invoke-SessionCommand $monitor @($command) -TimeoutS $script:PollTimeoutS
        } catch {
            if (-not $state.PauseNoted) {
                $state.PauseNoted = $true
                Write-Out (' The live view pauses: the database did not answer within ' + $script:PollTimeoutS + ' s (it is busy). The run goes on, and the live view with it once the database answers.') 'Yellow'
                Write-Out (' To look at the run from another window: ' + $state.StatusHint) 'Yellow'
            }
            Show-FlowStatus $null
            return
        }
        if ($monitor.Ended) {
            $state.Live = $false
            Write-Out ' The live view stops: its session ended. The run goes on.' 'Yellow'
            return
        }
        $batch = Read-PollLines $lines $poll
    }
    Show-FlowStatus $poll
}

# The lines of one poll: the steps go to the screen's accounts as they come;
# where the run is, into $Poll. Returns how many steps it read.
function Read-PollLines {
    param([string[]]$Lines, $Poll)
    $state = $script:Run
    $steps = 0
    foreach ($line in $Lines) {
        if ($line.StartsWith('ANON_STEP|', [StringComparison]::Ordinal)) {
            $f = $line.Split([char[]]@('|'), 10)
            if ($f.Count -lt 10) { continue }
            $steps++
            $state.LastStep = [long](ConvertTo-Number $f[1])
            $step = [pscustomobject]@{ Id = $state.LastStep; Phase = $f[2]; Status = $f[3]; Rows = (ConvertTo-Number $f[4]);
                                       X = (ConvertTo-Number $f[5]); Ms = (ConvertTo-Number $f[6]); Rule = $f[7];
                                       Object = $f[8]; Message = $f[9] }
            Add-FlowStep $step
        } elseif ($line.StartsWith('ANON_PROGRESS|', [StringComparison]::Ordinal)) {
            $f = $line.Split([char[]]@('|'), 11)
            if ($f.Count -lt 11) { continue }
            $Poll.Progress = [pscustomobject]@{ Phase = $f[1]; Stage = $f[2]; Done = (ConvertTo-Number $f[3]);
                                                Total = (ConvertTo-Number $f[4]); WeightDone = (ConvertTo-Number $f[5]);
                                                Weight = (ConvertTo-Number $f[6]); WeightTotal = (ConvertTo-Number $f[7]);
                                                OnObject = (ConvertTo-Number $f[8]); InPhase = (ConvertTo-Number $f[9]);
                                                Object = $f[10] }
        } elseif ($line.StartsWith('ANON_LONGOP|', [StringComparison]::Ordinal)) {
            $f = $line.Split([char[]]@('|'), 4)
            if ($f.Count -eq 4) { $Poll.LongOp = [pscustomobject]@{ Pct = (ConvertTo-Number $f[1]); Left = (ConvertTo-Number $f[2]); Operation = $f[3] } }
        } elseif ($line.StartsWith('ANON_BATCH|', [StringComparison]::Ordinal)) {
            # A big table changed in batches (or its hashes by pages): the
            # batch under way, about how many, and the rows they have changed
            # so far (not logged yet).
            $f = $line.Split([char[]]@('|'), 4)
            if ($f.Count -eq 4) { $Poll.Batch = [pscustomobject]@{ No = (ConvertTo-Number $f[1]); About = (ConvertTo-Number $f[2]); Rows = (ConvertTo-Number $f[3]) } }
        } elseif ($line.StartsWith('ANON_VERIFY|', [StringComparison]::Ordinal)) {
            $f = $line.Split('|')
            if ($f.Count -ge 3) { $Poll.Verify[$f[1]] = ConvertTo-Number $f[2] }
        } elseif ($line -cmatch $script:OracleCode) {
            Write-Log (' monitor: ' + $line)
        }
    }
    return $steps
}

# Runs one script in the worker session, with the live view meanwhile. The
# output goes to report.txt (the engine's lines) and, with /verbose, to the
# screen. A worker whose database session is gone - killed, or its
# connection lost - leaves its sqlplus running, not connected: it is ended
# here, and the run is then repaired as when sqlplus itself ends.
function Invoke-Worker {
    param([string[]]$Commands)
    $state = $script:Run
    $onWait = { Update-LiveView }
    $lines = Invoke-SessionCommand $state.Worker $Commands $onWait
    Add-Report $lines
    Show-Lines $lines -Detail
    if (-not $state.Worker.Ended) {
        foreach ($line in $lines) {
            if ($line -cmatch $script:SessionLost) {
                try {
                    if (-not $state.Worker.Process.HasExited) { $state.Worker.Process.Kill() }
                } catch {
                    Write-Log (' The worker session could not be ended: ' + $_.Exception.Message)
                }
                $state.Worker.Ended = $true
                $state.LostWhy = $line.Trim()
                break
            }
        }
    }
    return ,$lines
}

# manifest.txt: the run in key=value lines, for whoever reviews it.
function Write-Manifest {
    param($State, [string]$Status, [string]$Verdict, [int]$ExitCode)
    $m = New-Object 'System.Collections.Generic.List[string]'
    $m.Add('run=' + (Get-RunLabel $State.RunId))
    $m.Add('mode=' + $State.Mode)
    $m.Add('written_at=' + (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'))
    $m.Add('tool_version=' + $State.Version)
    $m.Add('database=' + $State.Database)
    $m.Add('connect=' + $State.Tns)
    $m.Add('tablespace_data=' + $State.Settings['TABLESPACE_DATA'])
    $m.Add('tablespace_index=' + $State.Settings['TABLESPACE_INDEX'])
    foreach ($key in @('MASK_TRANSACTION_BANK_DETAILS', 'BATCH_SIZE', 'BATCH_MIN_ROWS', 'EPF_CUSTOM_INVENTORY')) {
        $m.Add($key.ToLowerInvariant() + '=' + $State.Settings[$key])
    }
    $m.Add('tune=' + $(if ($State.TuneOn) { 'y' } else { 'n' }))
    $m.Add('inventory_items=' + $State.Inventory.Items)
    $m.Add('inventory_shipped=' + $State.Inventory.Shipped)
    $m.Add('inventory_site=' + $State.Inventory.Site)
    $m.Add('inventory_here=' + $State.Inventory.Here)
    foreach ($s in $State.Durations) { $m.Add('step.' + $s.Key + '=' + $s.Status + '|' + [int][Math]::Round($s.Seconds)) }
    foreach ($c in $State.Checks) { $m.Add('check.' + $c.Code.ToLowerInvariant() + '=' + $c.Status + '|' + $c.State) }
    $m.Add('verify_command=' + $State.VerifyHint)
    $m.Add('stop_requested=' + $(if ($script:StopAsked) { 'Y' } else { 'N' }))
    $m.Add('status=' + $Status)
    $m.Add('verdict=' + $Verdict)
    $m.Add('exit_code=' + $ExitCode)
    Write-RunFile $State.Folder 'manifest.txt' $m.ToArray()
}

# Settles every setting: the configuration file, the command line, the
# environment (the SYS password), then the questions for what is still
# missing. Without questions (/auto) a missing value that has no default ends
# the tool. The tablespaces are never asked: those left blank are the ones of
# OPPAYMENTS, found once connected (Find-Tablespaces).
function Get-Settings {
    param($Cli, [hashtable]$File)
    $s = @{}
    if ($null -ne $File) { foreach ($k in $File.Keys) { $s[$k] = $File[$k] } }
    $interactive = -not $Cli.Auto
    $value = [Environment]::GetEnvironmentVariable('ANON_SYS_PASSWORD')
    if (-not [string]::IsNullOrEmpty($value)) { $s['SYS_PASSWORD'] = $value }
    # Read once: no process this tool starts is given it.
    foreach ($name in @('ANON_SYS_PASSWORD', 'ANON_OP_PASSWORD')) { [Environment]::SetEnvironmentVariable($name, $null) }
    if ($Cli.Sid -ne '') { $s['ORACLE_SID'] = $Cli.Sid }
    if ($Cli.Bank -ne '') { $s['MASK_TRANSACTION_BANK_DETAILS'] = $Cli.Bank }

    # Missing without questions: what cannot be defaulted stops the run.
    if (-not $interactive) {
        foreach ($r in @(@('ORACLE_SID', 'the database (its alias in tnsnames.ora, or host:port/service; or /sid)'),
                         @('SYS_PASSWORD', 'the SYS password (or ANON_SYS_PASSWORD in the environment)'))) {
            if (-not (Test-Given $s $r[0])) {
                Exit-Tool $script:ExitError ($r[0] + ' is not set: ' + $r[1] + '. /auto asks nothing: set it in config\anonymization_epf.ini.')
            }
        }
    }

    if (-not (Test-Given $s 'ORACLE_SID')) {
        Write-Ask 'Database'
        $s['ORACLE_SID'] = Read-Answer 'Database (its alias in tnsnames.ora, or host:port/service)'
    }
    if (-not (Test-Given $s 'SYS_PASSWORD')) {
        Write-Ask 'Password'
        Write-Out '   Sent to sqlplus on its input: never on a command line, never written down.'
        $s['_SYS_SECRET'] = Read-Password 'SYS password'
    }
    # A cleanup needs the database only.
    if ($Cli.Cleanup) { return $s }

    foreach ($key in @('TABLESPACE_DATA', 'TABLESPACE_INDEX')) {
        if ((Test-Given $s $key) -and [string]$s[$key] -cnotmatch '^[A-Za-z][A-Za-z0-9_$#]*$') {
            Exit-Tool $script:ExitError ($key + ' must be a tablespace name, not "' + $s[$key] + '".')
        }
    }

    # The bank details of the payments: asked every time at a console, unless
    # the command line says (/bank); without questions, the configuration
    # file must say.
    $bank = 'MASK_TRANSACTION_BANK_DETAILS'
    if ($Cli.Bank -ne '') {
        # Given on the command line: taken as it is.
        $s[$bank] = $Cli.Bank
    } elseif ($interactive) {
        Write-Ask 'Bank details of the payments'
        Write-Out '   WARNING: the original bank details of the payments may be needed to troubleshoot payment files.' 'Yellow'
        Write-Out '   N keeps them as they are in this copy. Y anonymizes them. Press Enter for Y.' 'Yellow'
        Write-Out '   They are the bank, branch and account numbers and the clearing codes kept with the payments.' 'Yellow'
        $s[$bank] = Read-YesNoAnswer 'Anonymize the bank details of the payments?' 'y' 'Y/n'
    } else {
        if (-not (Test-Given $s $bank)) {
            Exit-Tool $script:ExitError '/auto requires an explicit MASK_TRANSACTION_BANK_DETAILS=y or n in config\anonymization_epf.ini, or /bank y|n.'
        }
        $value = ConvertTo-YesNo ([string]$s[$bank])
        if ($null -eq $value) { Exit-Tool $script:ExitError 'MASK_TRANSACTION_BANK_DETAILS must be y or n.' }
        $s[$bank] = $value
    }
    if ([string]$s[$bank] -ceq 'n') {
        Write-Out '   MASK_TRANSACTION_BANK_DETAILS=n: retained for troubleshooting; sensitive values remain.' 'Yellow'
    }

    # Settings with a default, never asked.
    if (-not (Test-Given $s 'EPF_CUSTOM_INVENTORY')) { $s['EPF_CUSTOM_INVENTORY'] = 'inventory_epf_custom.csv' }
    if ([string]$s['EPF_CUSTOM_INVENTORY'] -match '[\\/:]') {
        Exit-Tool $script:ExitError ('EPF_CUSTOM_INVENTORY names a file in config\, not a path: "' + $s['EPF_CUSTOM_INVENTORY'] + '".')
    }
    # Big tables are changed in batches (30_install_engine.sql, set_batches):
    # BATCH_SIZE the rows a batch reads (auto: sized as they go), for a table
    # of BATCH_MIN_ROWS rows or more.
    if (-not (Test-Given $s 'BATCH_SIZE')) { $s['BATCH_SIZE'] = 'auto' }
    if (-not (Test-Given $s 'BATCH_MIN_ROWS')) { $s['BATCH_MIN_ROWS'] = '100000' }
    $value = ([string]$s['BATCH_SIZE']).Trim()
    if ($value -eq 'auto' -or $value -match '^0{1,12}$') {
        $s['BATCH_SIZE'] = 'auto'
    } elseif ($value -match '^[0-9]{1,12}$') {
        $s['BATCH_SIZE'] = [string][long]$value
    } else {
        Exit-Tool $script:ExitError ('BATCH_SIZE must be auto (or blank) or a whole number of rows, not "' + $s['BATCH_SIZE'] + '".')
    }
    $value = ([string]$s['BATCH_MIN_ROWS']).Trim()
    if ($value -notmatch '^[0-9]{1,12}$') {
        Exit-Tool $script:ExitError ('BATCH_MIN_ROWS must be a whole number of rows, not "' + $s['BATCH_MIN_ROWS'] + '".')
    }
    $s['BATCH_MIN_ROWS'] = [string][long]$value
    return $s
}

# Connects as SYS before anything else: a wrong alias or password is a line
# here, not an error later. A password refused at a question is asked again
# (three times at most). The root of a container holds no OPPAYMENTS: the
# alias must name the pluggable database, as for OP. Returns Login and Test.
function Connect-Database {
    param([hashtable]$Settings, [bool]$Interactive)
    $tns = [string]$Settings['ORACLE_SID']
    $secret = $null
    if ($Settings.ContainsKey('_SYS_SECRET')) { $secret = $Settings['_SYS_SECRET'] }
    else { $secret = ConvertTo-Secure ([string]$Settings['SYS_PASSWORD']) }
    $attempt = 0
    while ($true) {
        $attempt++
        $login = New-Login 'sys' $secret $tns -Sysdba
        Show-Status ('   Database           connecting as SYS to ' + $tns)
        $test = Test-Login $login
        if ($test.Ok) { break }
        $refused = $test.Error -match 'ORA-01017|ORA-01005'
        Write-Out ('   ' + 'Database'.PadRight(19) + 'the connection as SYS to ' + $tns + ' failed: ' + $test.Error) 'Red'
        if ($refused -and $Interactive -and $attempt -lt 3) {
            $secret = Read-Password 'SYS password (again)'
            continue
        }
        $hint = 'Check the database alias (/sid, or ORACLE_SID in config\anonymization_epf.ini) and that the database is open.'
        if ($refused) { $hint = 'Check the SYS password.' }
        Exit-Tool $script:ExitError ($hint + ' Nothing was changed.')
    }
    if ($test.Container -ceq 'CDB$ROOT') {
        Exit-Tool $script:ExitError ($tns + ' is the root of a container database: give the alias (or host:port/service) of its pluggable database that holds OPPAYMENTS. Nothing was changed.')
    }
    return [pscustomobject]@{ Login = $login; Test = $test }
}

# Connects as SYS and says to what.
function Connect-Sys {
    param($Cli, [hashtable]$Settings)
    $sys = Connect-Database $Settings (-not $Cli.Auto)
    $oracle = $sys.Test.Version -replace '^(\d+\.\d+).*$', '$1'
    $script:Tns = [string]$Settings['ORACLE_SID']
    Write-Kv 'Database' ($script:Tns + ': connected as SYS (Oracle ' + $oracle + ')')
    return $sys
}

# The tablespaces of the EPF tables of ANON_META that
# config\anonymization_epf.ini leaves blank: those of OPPAYMENTS
# (run\tablespaces.sql, as SYS), where most of its tables are and where most
# of its indexes are. TsFound says so.
function Find-Tablespaces {
    param([hashtable]$Settings, $Login)
    $script:TsFound = $false
    if ((Test-Given $Settings 'TABLESPACE_DATA') -and (Test-Given $Settings 'TABLESPACE_INDEX')) { return }
    Show-Status '   Metadata           finding the tablespaces of OPPAYMENTS'
    $result = Invoke-SqlScript $Login 'tablespaces' @((Get-ScriptLine (Join-Path $script:RunSqlDir 'tablespaces.sql')))
    $found = $null
    $err = ''
    foreach ($line in $result.Lines) {
        if ($line -cmatch '^ANON_TABLESPACES\|([^|]*)\|([^|]*)$') { $found = @($Matches[1], $Matches[2]); break }
        if ($err -eq '' -and $line -match '(ORA-\d{5}|SP2-\d{4}).*') { $err = $Matches[0].Trim() }
    }
    if ($null -eq $found) {
        if ($err -eq '') { $err = $result.Error }
        if ($err -eq '') { $err = 'no answer' }
        Exit-Tool $script:ExitError ('The tablespaces of OPPAYMENTS could not be read (' + $err + '): set TABLESPACE_DATA and TABLESPACE_INDEX in config\anonymization_epf.ini. Nothing was changed.')
    }
    if (-not (Test-Given $Settings 'TABLESPACE_DATA')) { $Settings['TABLESPACE_DATA'] = $found[0]; $script:TsFound = $true }
    if (-not (Test-Given $Settings 'TABLESPACE_INDEX')) { $Settings['TABLESPACE_INDEX'] = $found[1]; $script:TsFound = $true }
    foreach ($key in @('TABLESPACE_DATA', 'TABLESPACE_INDEX')) {
        if ([string]$Settings[$key] -cnotmatch '^[A-Za-z][A-Za-z0-9_$#]*$') {
            Exit-Tool $script:ExitError ('OPPAYMENTS has no table in a permanent tablespace that is online, and no default tablespace: set ' + $key + ' in config\anonymization_epf.ini. Nothing was changed.')
        }
    }
}

# How the screen names the tablespaces of ANON_META: "tablespace USERS", or
# "tablespaces A and B (indexes)"; ", like OPPAYMENTS" when they were found.
function Get-TablespaceText {
    param([hashtable]$Settings)
    $text = 'tablespace ' + $Settings['TABLESPACE_DATA']
    if ([string]$Settings['TABLESPACE_INDEX'] -cne [string]$Settings['TABLESPACE_DATA']) {
        $text = 'tablespaces ' + $Settings['TABLESPACE_DATA'] + ' and ' + $Settings['TABLESPACE_INDEX'] + ' (indexes)'
    }
    if ($script:TsFound) { $text = $text + ', like OPPAYMENTS' }
    return $text
}

# ----------------------------------------------------------------------------
# Main
# ----------------------------------------------------------------------------

function Invoke-Main {
    $cli = Read-Arguments $script:CliArgs
    if ($cli.NoColor) { $script:UseColor = $false }
    if ($cli.Help) { Show-Help; exit $script:ExitPass }
    if ($null -ne $cli.Inventory) { Invoke-InventoryOnly $cli.Inventory }
    $script:Verbose = $cli.Verbose
    $script:StatusLine = -not [Console]::IsOutputRedirected
    $version = Get-ToolVersion
    $mode = 'run'
    if ($cli.DryRun) { $mode = 'dry run' }
    if ($cli.Cleanup) { $mode = 'cleanup' }

    $left = ' EPF Anonymization ' + $version
    Write-Out ''
    Write-Out ($left + $mode.PadLeft([Math]::Max(1, $script:Width - $left.Length))) 'White'
    Write-Out (' ' + ('-' * ($script:Width - 1)))
    Write-Out ''
    Write-Out ' Getting ready' 'White'
    $readyStarted = Get-Date

    $script:SqlPlus = Find-SqlPlus
    if ($null -eq $script:SqlPlus) {
        Write-Out ('   ' + 'sqlplus'.PadRight(19) + 'not found') 'Red'
        Exit-Tool $script:ExitError ('sqlplus.exe is neither in PATH nor in ORACLE_HOME\bin. Install the Oracle client, or add its bin folder to PATH.')
    }
    Test-SqlPlus
    Write-Kv 'sqlplus' $script:SqlPlus

    $file = Read-ConfigFile $script:ConfigFile
    $configText = 'config\anonymization_epf.ini'
    if ($null -eq $file) {
        # Without the file, /auto takes what it needs from the command line
        # (/sid, /bank) and the environment (ANON_SYS_PASSWORD): Get-Settings
        # stops on what is missing.
        $configText = 'none (config\anonymization_epf.ini): every value is asked for'
        if ($cli.Auto) { $configText = 'none (config\anonymization_epf.ini): the values come from the command line and the environment' }
    }
    if (-not [string]::IsNullOrEmpty([Environment]::GetEnvironmentVariable('ANON_SYS_PASSWORD'))) {
        $configText = $configText + '; the SYS password from the environment'
    }
    Write-Kv 'Configuration' $configText
    $settings = Get-Settings $cli $file

    Enable-StopKey
    try {
        if ($cli.Cleanup) { Invoke-Cleanup $cli $settings } else { Invoke-Run $cli $settings $version $readyStarted }
    } finally {
        Clear-Status
        Stop-Children
        Disable-StopKey
    }
}

# /cleanup: the tool taken out of OPPAYMENTS once the work on the copy is
# done (run\cleanup.sql): its packages dropped, the privileges it gave
# revoked. ANON_META keeps the runs. Refused while a run works or left work to
# run\recover.sql, which needs the engine.
function Invoke-Cleanup {
    param($Cli, [hashtable]$Settings)
    $sys = Connect-Sys $Cli $Settings
    Write-Out ''
    Write-Out ' Cleanup' 'White'
    $started = Get-Date
    $result = Invoke-SqlScript $sys.Login 'cleanup' @((Get-ScriptLine (Join-Path $script:RunSqlDir 'cleanup.sql'))) {
        Show-Status ('   OPPAYMENTS         dropping the packages of the tool ' + (Format-Clock ((Get-Date) - $started).TotalSeconds)) }
    $blocked = ''
    $run = ''
    $finished = $false
    $dropped = [double]0
    $revoked = [double]0
    $failed = [double]0
    foreach ($line in $result.Lines) {
        $f = Split-Fields $line 0 5
        if ($f[0] -cne 'ANON_CLEANUP') { continue }
        switch -CaseSensitive ($f[1]) {
            'BLOCKED' { $blocked = $f[2]; $run = $f[3] }
            'DROPPED' { Write-Out ('   dropped ' + $f[2]) '' -Detail }
            'REVOKED' { Write-Out ('   revoked ' + $f[2] + ' on ' + $f[3]) '' -Detail }
            'FAILED'  { Write-Kv 'Not done' ($f[2] + ': ' + $f[3]) 'Red' }
            'DONE'    { $finished = $true; $dropped = ConvertTo-Number $f[2]; $revoked = ConvertTo-Number $f[3]; $failed = ConvertTo-Number $f[4] }
        }
    }
    if ($blocked -ne '') {
        $text = Get-ScriptHint ('epf\sql\run\recover.sql ' + $run)
        $label = Get-RunLabel ([long](ConvertTo-Number $run))
        switch -CaseSensitive ($blocked) {
            'WORKING'  { $text = 'A run is working on this database: clean up after its end.' }
            'RUNNING'  { $text = 'Run ' + $label + ' lost its session and was not ended: as SYS, ' + $text + ', then clean up.' }
            'TRIGGERS' { $text = 'Triggers of OPPAYMENTS that run ' + $label + ' disabled are still disabled: as SYS, ' + $text + ', then clean up.' }
            default    { $text = 'The undo settings or the index run ' + $label + ' changed are not put back: as SYS, ' + $text + ', then clean up.' }
        }
        Exit-Tool $script:ExitError ($text + ' Nothing was changed.')
    }
    if (-not $finished) {
        $text = 'The cleanup could not run (exit code ' + $result.ExitCode + ').'
        foreach ($line in $result.Lines) {
            if ($line -cmatch $script:OracleCode) { $text = 'The cleanup could not run: ' + $line.Trim(); break }
        }
        Exit-Tool $script:ExitError $text
    }
    Write-Kv 'Packages' ((Format-Count $dropped) + ' dropped from OPPAYMENTS')
    Write-Kv 'Privileges' ((Format-Count $revoked) + ' revoked from OPPAYMENTS (those it held before the tool stay)')
    Write-Kv 'ANON_META' 'kept: the runs, their checks and their maps say what was done to this copy'
    Write-Out ''
    Write-Rule
    if ($failed -gt 0) {
        Write-Out ('  FAILED ' + (Format-Plural $failed 'object') + ' could not be dropped or revoked: see above.') 'Red'
        Write-Rule
        Write-Out ('  Exit code ' + $script:ExitError + ': failed.')
        Exit-Tool $script:ExitError
    }
    Write-Out '  DONE   The tool was taken out of OPPAYMENTS. A next run installs it again.' 'Green'
    Write-Rule
    Write-Out ('  Exit code ' + $script:ExitPass + ': done.')
    Exit-Tool $script:ExitPass
}

# Runs the anonymization, or its dry run, from getting ready to its report.
function Invoke-Run {
    param($Cli, [hashtable]$Settings, [string]$Version, [datetime]$ReadyStarted)
    $dry = [bool]$Cli.DryRun
    $sys = Connect-Sys $Cli $Settings
    $where = $script:Tns
    $script:Run = New-RunState $Settings $Version $dry $where $sys.Test.Database
    $state = $script:Run
    $state.TuneOn = -not $Cli.NoTune

    # The EPF tables of ANON_META, created or brought up to date (as SYS), on
    # the tablespaces of OPPAYMENTS unless the ini names others. ANON_META
    # itself is OP's: OP was anonymized first.
    $started = Get-Date
    Find-Tablespaces $Settings $sys.Login
    $prepare = Invoke-SqlScript $sys.Login 'metadata' @('WHENEVER SQLERROR EXIT FAILURE',
        (Get-ScriptLine (Join-Path $script:SqlDir '10_create_metadata_schema.sql') @('ANON_META', 'OPPAYMENTS',
            [string]$Settings['TABLESPACE_DATA'], [string]$Settings['TABLESPACE_INDEX'])),
        'EXIT SUCCESS') { Show-Status ('   Metadata           EPF tables of ANON_META ' + (Format-Clock ((Get-Date) - $started).TotalSeconds)) }
    $state.Prepare = $prepare.Lines
    $state.Report.AddRange([string[]]@($prepare.Lines))
    Show-Lines $prepare.Lines -Detail
    # Done only when it says so: an exit code of sqlplus can be 0 for an
    # error (its code modulo 256).
    $ready = @($prepare.Lines | Where-Object { ([string]$_).StartsWith('EPF metadata ready.', [StringComparison]::Ordinal) }).Count -gt 0
    if ($prepare.ExitCode -ne 0 -or -not $ready) {
        Write-Out ('   ' + 'Metadata'.PadRight(19) + 'the EPF tables of ANON_META could not be prepared:') 'Red'
        foreach ($line in @($prepare.Lines | Where-Object { $_ -cmatch $script:OracleCode } | Select-Object -First 5)) { Write-Out ('     ' + $line) 'Red' }
        if (@($prepare.Lines | Where-Object { ([string]$_).Contains('ORA-20802') }).Count -gt 0) {
            Exit-Tool $script:ExitError 'ANON_META is not in this database: run the OP anonymization on it first. Nothing in OPPAYMENTS was changed.'
        }
        Exit-Tool $script:ExitError 'Nothing in OPPAYMENTS was changed.'
    }
    $what = 'up to date'
    if (@($prepare.Lines | Where-Object { $_ -match '^\s+created anon_meta\.epf_run(\s|$)' }).Count -gt 0) { $what = 'created now' }
    elseif (@($prepare.Lines | Where-Object { $_ -match '^\s+(migrated|created)\s' }).Count -gt 0) { $what = 'upgraded' }
    Write-Kv 'Metadata' ('EPF tables of ANON_META on ' + (Get-TablespaceText $Settings) + ': ' + $what + ' (' +
                         (Format-Clock ((Get-Date) - $started).TotalSeconds) + ')')
    if ($script:StopAsked) { Exit-Tool $script:ExitStopped 'Stopped before the run began. Nothing in OPPAYMENTS was changed.' }

    # The engine and its nine parts, installed in a session of their own (as
    # SYS): each install script ends its session on an error, so none runs in
    # the worker's. Then whether all of them are valid (run\engine.sql).
    $started = Get-Date
    $install = New-Object 'System.Collections.Generic.List[string]'
    $install.Add('WHENEVER SQLERROR EXIT FAILURE')
    $install.Add((Get-ScriptLine (Join-Path $script:SqlDir '20_load_a3_inventory.sql') @('ANON_META')))
    foreach ($t in @('30_install_engine', '40_install_a3_synthetic', '50_install_e2b_codes', '55_install_e2b_bic')) {
        $install.Add((Get-ScriptLine (Join-Path $script:SqlDir ($t + '.sql')) @('ANON_META', 'OPPAYMENTS')))
    }
    $install.Add((Get-ScriptLine (Join-Path $script:SqlDir '60_install_e2c_refs.sql') @('ANON_META', 'OPPAYMENTS', 'OP')))
    foreach ($t in @('62_install_e2c_keyvalue', '63_install_e2d_nullout', '64_install_e2d_labels', '65_install_e2d_text', '66_install_e2e')) {
        $install.Add((Get-ScriptLine (Join-Path $script:SqlDir ($t + '.sql')) @('ANON_META', 'OPPAYMENTS')))
    }
    $install.Add((Get-ScriptLine (Join-Path $script:RunSqlDir 'engine.sql')))
    $install.Add('EXIT SUCCESS')
    $installed = Invoke-SqlScript $sys.Login 'install' $install.ToArray() {
        Show-Status ('   Engine             installing it and its nine parts ' + (Format-Clock ((Get-Date) - $started).TotalSeconds)) }
    $lines = [string[]]@($installed.Lines)
    Add-Report $lines
    Show-Lines $lines -Detail
    $engine = ''
    foreach ($line in $lines) {
        $t = $line.TrimEnd()
        if ($t -cmatch '^ANON_ENGINE\|VALID\|VALID\|[^|]+\|([0-9]+)\|([0-9]+)$' -and $Matches[1] -ceq $Matches[2]) {
            $engine = $t
            break
        }
    }
    if ($engine -eq '') {
        Write-Out ('   ' + 'Engine'.PadRight(19) + 'it did not install:') 'Red'
        foreach ($line in @($lines | Where-Object { $_ -cmatch 'PLS-|ORA-|SP2-|LINE/COL|^[0-9]+/[0-9]+|^ANON_ENGINE' } | Select-Object -First 8)) {
            Write-Out ('     ' + $line) 'Red'
        }
        Exit-Tool $script:ExitError 'Nothing in OPPAYMENTS was changed.'
    }
    Write-Kv 'Engine' ('version ' + $engine.Split('|')[3] + ' and its nine parts (installed, ' +
                       (Format-Clock ((Get-Date) - $started).TotalSeconds) + ')')
    if ($script:StopAsked) { Exit-Tool $script:ExitStopped 'Stopped before the run began. Nothing in OPPAYMENTS was changed.' }

    # The worker session (as SYS): the inventory, then the run.
    $worker = Open-Session $sys.Login 'worker'
    if (-not $worker.Ok) { Exit-Tool $script:ExitError ('The worker session did not connect: ' + $worker.Error) }
    $state.Worker = $worker

    # The inventory: the CSVs as INSERT statements on the worker's input, in
    # parts, then checked (run\inventory.sql). One round trip per statement:
    # on a slow link the load takes minutes, so the screen says what is going
    # on, and how far.
    $started = Get-Date
    $baseRows = Read-InventoryCsv (Join-Path $script:ConfigDir 'inventory_epf.csv') 'BASE'
    $customPath = Get-CustomInventoryPath $Settings
    $customRows = @()
    if (Test-Path -LiteralPath $customPath) { $customRows = Read-InventoryCsv $customPath 'CUSTOM' }
    $allRows = @($baseRows) + @($customRows)
    $state.InventorySql = New-InventorySql $baseRows $customRows
    $loadErrors = New-Object 'System.Collections.Generic.List[string]'
    $sql = @($state.InventorySql)
    $total = @($sql | Where-Object { $_.StartsWith('INSERT ', [StringComparison]::Ordinal) }).Count
    $loaded = 0
    $onLoad = { Show-StatusText ('   Inventory          loading ' + (Format-Count $loaded) + ' of ' + (Format-Count $total) + ' items ' +
                                 (Format-Clock ((Get-Date) - $started).TotalSeconds)) }
    & $onLoad
    for ($i = 0; $i -lt $sql.Count; $i += 25) {
        $part = $sql[$i..([Math]::Min($i + 24, $sql.Count - 1))]
        $out = Invoke-SessionCommand $worker (@('WHENEVER SQLERROR CONTINUE') + $part) $onLoad
        foreach ($line in $out) { if ($line -cmatch $script:OracleCode) { $loadErrors.Add($line) } }
        $loaded += @($part | Where-Object { $_.StartsWith('INSERT ', [StringComparison]::Ordinal) }).Count
        if ($script:StopAsked) { Exit-Tool $script:ExitStopped 'Stopped before the run began. Nothing in OPPAYMENTS was changed.' }
    }
    $lines = Invoke-SessionCommand $worker @((Get-ScriptLine (Join-Path $script:RunSqlDir 'inventory.sql'))) {
        Show-StatusText ('   Inventory          checking that each item can be used ' + (Format-Clock ((Get-Date) - $started).TotalSeconds)) }
    Add-Report $lines
    Show-Lines $lines -Detail
    $inv = ''
    $bad = 0
    foreach ($line in $lines) {
        if ($line.StartsWith('ANON_INVENTORY|', [StringComparison]::Ordinal)) { $inv = $line }
        if ($line.StartsWith('ANON_INVENTORY_BADCOUNT|', [StringComparison]::Ordinal)) { $bad = [int](ConvertTo-Number (Split-Fields $line 0 2)[1]) }
    }
    $oracleErrors = @($lines | Where-Object { $_ -cmatch 'ORA-[0-9]{5}' }).Count
    if ($loadErrors.Count -gt 0 -or $oracleErrors -gt 0 -or $bad -gt 0 -or $inv -eq '') {
        # Each wrong row by its file and line.
        Write-Out ('   ' + 'Inventory'.PadRight(19) + 'it cannot be used as written:') 'Red'
        $shown = New-Object 'System.Collections.Generic.List[string]'
        $shown.AddRange($loadErrors)
        foreach ($line in $lines) {
            if ($line.StartsWith('ANON_INVENTORY_BAD|', [StringComparison]::Ordinal)) {
                $f = Split-Fields $line 5
                $n = [int](ConvertTo-Number $f[1])
                $place = 'item ' + $n
                if ($n -ge 1 -and $n -le $allRows.Count) { $place = $allRows[$n - 1].Where }
                $shown.Add($place + ': ' + $f[2] + '.' + $f[3] + ': ' + $f[4])
            } elseif ($line -cmatch 'ORA-[0-9]{5}') {
                $shown.Add($line.Trim())
            }
        }
        foreach ($line in @($shown | Select-Object -First 16)) { Write-Out ('     ' + $line) 'Red' }
        if ($bad -gt 16) { Write-Out ('     (' + $bad + ' rows in all)') 'Red' }
        Exit-Tool $script:ExitError ('Correct the inventory (config\' + (Split-Path -Leaf $customPath) + ' for a site row). Nothing in OPPAYMENTS was changed.')
    }
    $f = Split-Fields $inv 0 6
    $state.Inventory = [pscustomobject]@{ Items = [int](ConvertTo-Number $f[1]); Shipped = [int](ConvertTo-Number $f[2]);
                                          Site = [int](ConvertTo-Number $f[3]); Here = [int](ConvertTo-Number $f[4]);
                                          NotHere = [int](ConvertTo-Number $f[5]) }
    $text = (Format-Count $state.Inventory.Items) + ' items (' + (Format-Count $state.Inventory.Shipped) + ' shipped, ' +
            $state.Inventory.Site + ' of this site): ' + (Format-Count $state.Inventory.Here) + ' in this database'
    if ($state.Inventory.NotHere -gt 0) {
        Write-Kv 'Inventory' ($text + ',')
        Write-Out ((' ' * 22) + (Format-Count $state.Inventory.NotHere) + ' not here (they are skipped)')
    } else {
        Write-Kv 'Inventory' $text
    }
    if ($script:StopAsked) { Exit-Tool $script:ExitStopped 'Stopped before the run began. Nothing in OPPAYMENTS was changed.' }

    Show-Settings $Settings
    $state.Durations.Add([pscustomobject]@{ Key = 'READY'; Text = 'Getting ready'; Status = 'DONE';
                                             Seconds = ((Get-Date) - $ReadyStarted).TotalSeconds })

    # The run begins: its id, its folder, the monitor session. A run left
    # RUNNING by a session that is gone is ended first (start.sql).
    Write-Out ''
    if ($dry) { Write-Out ' Dry run: what a run would change. No data is changed.' }
    else { Write-Out (' Run: anonymization of OPPAYMENTS on ' + $where + '.') }
    $lines = Invoke-Worker @((Get-ScriptLine (Join-Path $script:RunSqlDir 'start.sql') @($state.Mode, [string]$Settings['MASK_TRANSACTION_BANK_DETAILS'])))
    $result = Get-ScriptResult $lines
    $runLine = ''
    foreach ($t in $lines) {
        if ($t.StartsWith('ANON_RUN|', [StringComparison]::Ordinal)) { $runLine = $t }
        if ($t -cmatch '^ANON_RECOVER\|ENDED\|[0-9]+\|([0-9]+)\|') {
            $text = ' An earlier run whose session was lost was ended first: recorded as failed'
            if ([int]$Matches[1] -gt 0) { $text = $text + ', and the ' + $Matches[1] + ' triggers of OPPAYMENTS it had disabled enabled again' }
            Write-Out ($text + '.') 'Yellow'
        }
    }
    if ($result.Status -ne 'OK' -or $runLine -eq '') {
        Exit-Tool $script:ExitError ('The run could not be opened: ' + $result.Message + ' Nothing in OPPAYMENTS was changed.')
    }
    $state.RunId = [long](ConvertTo-Number $runLine.Split('|')[1])
    $state.Folder = New-RunFolder $state.RunId
    Write-RunFile $state.Folder 'inventory.sql' $state.InventorySql
    Write-Out (' Run ' + (Get-RunLabel $state.RunId) + '   ' + (Format-Folder $state.Folder))
    $state.StatusHint = Get-ScriptHint ('epf\sql\run\status.sql ' + $state.RunId)
    $state.VerifyHint = Get-ScriptHint ('epf\verify\verify_epf_coverage.sql ' + $state.RunId)

    $monitor = Open-Session $sys.Login 'monitor'
    if ($monitor.Ok) {
        $state.Monitor = $monitor
    } else {
        $state.Live = $false
        Write-Out (' The live view is not available (' + $monitor.Error + '): the steps are shown as they end.') 'Yellow'
    }

    $status = 'FAILED'
    $verifyCode = $null
    $verifyLines = @()
    try {
        $status = Invoke-RunSteps $state $Cli
        if ($status -eq 'COMPLETED' -and -not $dry) {
            $verify = Invoke-Verification $state $sys.Login
            $verifyCode = $verify.ExitCode
            $verifyLines = @($verify.Lines)
        }
    } catch {
        Write-Out (' ' + $_.Exception.Message) 'Red'
        Write-Log ($_.ScriptStackTrace)
        $state.Errors.Add($_.Exception.Message)
        $status = 'FAILED'
        if ($null -ne $state.Worker -and $state.Worker.Ended) { $status = Repair-Run $state 'FAILED' }
        elseif (-not $state.Working) { Undo-Tuning $state }
    }

    # The figures of the run, read from what it recorded: in the monitor
    # session, or in a session of their own when the monitor is not there.
    $results = @()
    $resultsScript = Get-ScriptLine (Join-Path $script:RunSqlDir 'results.sql') @([string]$state.RunId)
    try {
        if ($null -ne $state.Monitor -and -not $state.Monitor.Ended) {
            $results = Invoke-SessionCommand $state.Monitor @($resultsScript) -TimeoutS 900
        } else {
            $results = (Invoke-SqlScript $sys.Login 'results' @($resultsScript)).Lines
        }
    } catch {
        Write-Out (' The figures of the run could not be read: ' + $_.Exception.Message) 'Yellow'
    }
    $state.Results = ConvertFrom-Results $results
    Close-Session $state.Monitor
    Close-Session $state.Worker

    Write-RunFile $state.Folder 'results.txt' @($results | Where-Object { ([string]$_).StartsWith('ANON_R_', [StringComparison]::Ordinal) })
    Write-RunFile $state.Folder 'report.txt' $state.Report.ToArray()
    if ($verifyLines.Count -gt 0) { Write-RunFile $state.Folder 'verify.txt' $verifyLines }

    $end = Get-RunEnd $state $status $verifyCode
    Write-Manifest $state $status $end.Verdict $end.ExitCode
    Show-RunEnd $state $status $end
    Show-HtmlReport $state $Cli
    Write-Out ('  Files    ' + (Format-Folder $state.Folder) + '   (' + ((@('report.txt') + @(if ($verifyLines.Count -gt 0) { 'verify.txt' }) + @('console.log')) -join ', ') + ')') 'DarkGray'
    Write-Out ('  Exit code ' + $end.ExitCode + ': ' + $end.Words + '.') $end.Color
    Stop-Children
    Disable-StopKey
    exit $end.ExitCode
}

# The steps of the run after it was opened: checks and plan, then the count
# of a dry run, or the confirmation, the database made ready, the work and
# the undo put back of a run. Returns the status the run ended with.
function Invoke-RunSteps {
    param($State, $Cli)
    $dry = $State.DryRun
    $State.Worked = $false
    $check = [pscustomobject]@{ Key = 'CHECK'; Text = 'Checking and planning (read-only)'; Header = $false }
    $apply = [pscustomobject]@{ Key = 'APPLY'; Text = 'Anonymizing'; Header = $true }
    $verify = [pscustomobject]@{ Key = 'VERIFY'; Text = 'Verifying (read-only)'; Header = $false }
    if ($dry) {
        Start-Flow @($check, [pscustomobject]@{ Key = 'COUNT'; Text = 'Counting what a run would change'; Header = $true })
    } elseif ($State.TuneOn) {
        Start-Flow @($check, [pscustomobject]@{ Key = 'TUNE'; Text = 'Making the database ready (redo, undo, index)'; Header = $false },
                     $apply, $verify)
    } else {
        Start-Flow @($check, $apply, $verify)
    }

    # 1. Checks and plan.
    Start-FlowStep 'CHECK'
    $lines = Invoke-Worker @((Get-ScriptLine (Join-Path $script:RunSqlDir 'plan.sql')))
    Update-LiveView
    $result = Get-ScriptResult $lines
    $State.Checks = ConvertFrom-CheckLines $lines
    $State.Plan = ConvertFrom-PlanLines $lines
    if ($result.Status -eq 'FAILED') {
        Complete-FlowStep 'FAILED'
        Write-FlowError $result.Message
        if ($State.Worker.Ended) { return (Repair-Run $State 'FAILED') }
        return 'FAILED'
    }
    Complete-FlowStep 'done'
    Show-PlanSummary $State.Plan
    Show-Checks $State.Checks $dry
    if ($result.Status -eq 'REFUSED') {
        $State.Refusal = $result
        return 'REFUSED'
    }
    if ($script:StopAsked) { return (Stop-Run) }

    if ($dry) {
        # 2. What a run would change.
        Start-FlowStep 'COUNT'
        if ($script:StopKeys) { Write-FlowNote 'Ctrl+C stops the count once the part it counts is done.' 'DarkGray' }
        $State.Working = $true
        $lines = Invoke-Worker @((Get-ScriptLine (Join-Path $script:RunSqlDir 'count.sql')))
        $State.Working = $false
        Update-LiveView
        $result = Get-ScriptResult $lines
        Complete-Kinds $result.Status
        Complete-FlowStep (Get-StepWord $result.Status)
        if ($result.Status -eq 'FAILED') { Write-FlowError $result.Message }
        if ($State.Worker.Ended -and $result.Status -eq 'FAILED') { return (Repair-Run $State 'FAILED') }
        return $result.Status
    }

    # The confirmation: after the checks, with what the run will do.
    Show-ReadyBanner $State
    if (-not $Cli.Force) {
        $answer = Read-Prompt 'Type YES to start'
        if ($null -eq $answer -or $answer.Trim().ToUpperInvariant() -ne 'YES') {
            Write-Log (' > Type YES to start: ' + [string]$answer)
            $null = Invoke-Worker @((Get-ScriptLine (Join-Path $script:RunSqlDir 'finish.sql') @('CANCELLED')))
            return 'CANCELLED'
        }
        Write-Log ' > Type YES to start: YES'
        Write-Out ''
    }

    # 2. The database made ready for the work: the redo, which stays, the
    # undo, put back at its end, and the index the bulk hashes read PAYMENT
    # through, dropped at its end. What cannot be done is said, and the run
    # goes on with the database as it is - but not without that index: with
    # none, each bulk is a full read of PAYMENT, hours on a large one.
    if ($State.TuneOn) {
        Start-FlowStep 'TUNE'
        if ($State.Plan.Todo -eq 0) {
            Write-FlowNote 'nothing to do: every part was done by an earlier run' 'DarkGray'
            Complete-FlowStep 'skipped'
        } else {
            $lines = Invoke-Worker @((Get-ScriptLine (Join-Path $script:RunSqlDir 'tune.sql') @('ON', [string]$State.RunId, '1024')))
            Update-LiveView
            $tuneState = Read-TuneLines $State $lines
            if ($State.Worker.Ended) {
                Complete-FlowStep 'FAILED'
                Write-FlowError 'The worker session was lost while the database was made ready.'
                return (Repair-Run $State 'FAILED')
            }
            Complete-FlowStep $tuneState
        }
        if ($State.IndexError -ne '') {
            Write-FlowError ('The index on payment(bulk_payment_id) could not be built: ' + $State.IndexError + '. Without it the hash of ' +
                             'each bulk payment reads all of PAYMENT, which takes hours on a large one, so the run does not start: nothing ' +
                             'was changed. Make room in that tablespace, or build an index on oppayments.payment(bulk_payment_id) yourself, ' +
                             'then run again.')
            $null = Invoke-Worker @((Get-ScriptLine (Join-Path $script:RunSqlDir 'finish.sql') @('NOINDEX')))
            Undo-Tuning $State
            return 'FAILED'
        }
        if ($script:StopAsked) {
            $status = Stop-Run
            Undo-Tuning $State
            return $status
        }
    }

    # 3. The work.
    Start-FlowStep 'APPLY'
    if ($script:StopKeys) { Write-FlowNote 'Ctrl+C stops safely once the part or batch it works on is done. Do not close this window.' 'DarkGray' }
    $State.Working = $true
    $State.Worked = $true
    $lines = Invoke-Worker @((Get-ScriptLine (Join-Path $script:RunSqlDir 'apply.sql') @($State.Settings['BATCH_SIZE'], $State.Settings['BATCH_MIN_ROWS'])))
    $State.Working = $false
    Update-LiveView
    $result = Get-ScriptResult $lines
    Complete-Kinds $result.Status
    if ($State.Worker.Ended -and $result.Status -eq 'FAILED') {
        Complete-FlowStep 'FAILED'
        return (Repair-Run $State 'FAILED')
    }
    Complete-FlowStep (Get-StepWord $result.Status)
    if ($result.Status -eq 'FAILED') { Write-FlowError $result.Message }
    Undo-Tuning $State
    return $result.Status
}

# The lines of tune.sql ON, as notes under its step: Tuned once the undo is
# set or the index built for the work. Returns the word the step ends with -
# done, partly when a part of it could not be made, FAILED when the index
# could not be built (IndexError: why).
function Read-TuneLines {
    param($State, [string[]]$Lines)
    $word = 'done'
    $State.IndexError = ''
    $result = Get-ScriptResult $Lines
    $sawIndex = $false
    foreach ($line in $Lines) {
        if (-not $line.StartsWith('ANON_TUNE|', [StringComparison]::Ordinal)) { continue }
        if ($line.StartsWith('ANON_TUNE|INDEX|', [StringComparison]::Ordinal)) { $sawIndex = $true }
        $f = Split-Fields $line 0 7
        switch -CaseSensitive ($f[1] + '/' + $f[2]) {
            'INDEX/BUILT' {
                $State.Tuned = $true
                $mb = 'under 1 MB'
                if ($f[6] -cmatch '^[1-9][0-9]*$') { $mb = (Format-Count (ConvertTo-Number $f[6])) + ' MB' }
                $tablespace = $f[4]
                if ($tablespace -eq '') { $tablespace = 'the default tablespace' }
                $seconds = $f[5]
                if ($seconds -eq '') { $seconds = '0' }
                Write-FlowNote ('index: ' + $f[3] + ' built on payment(bulk_payment_id) in ' + $tablespace + ' (' + $mb + ', ' + $seconds +
                                ' s); dropped at the end')
            }
            'INDEX/REUSED' {
                $State.Tuned = $true
                Write-FlowNote ('index: ' + $f[3] + ', built by an earlier run, on payment(bulk_payment_id); dropped at the end')
            }
            'INDEX/THERE' { Write-FlowNote ('index: payment(bulk_payment_id) has one already (' + $f[3] + ')') }
            'INDEX/FAILED' {
                $State.IndexError = $f[3]
                if ($State.IndexError -eq '') { $State.IndexError = 'the reason is not known' }
                Write-FlowNote ('index: not built (' + $State.IndexError + ')') 'Red'
            }
            'REDO/DONE' {
                Write-FlowNote ('redo: ' + $f[3] + ' groups of ' + (Format-Count (ConvertTo-Number $f[6])) + ' MB added, ' + $f[4] +
                                ' smaller ones dropped; ' + $f[5] + ' groups now (they stay)')
            }
            'REDO/KEPT' { Write-FlowNote ('redo: kept as it is (' + $f[3] + ')') }
            'REDO/FAILED' {
                $word = 'partly'
                Write-FlowNote ('redo: not changed (' + $f[3] + '); the run goes on with the redo as it is') 'Yellow'
            }
            'UNDO/SET' {
                $State.Tuned = $true
                Write-FlowNote ('undo: retention ' + $f[3] + ' s while the run works (it was ' + $f[4] + ' s, put back at the end)')
            }
            'UNDO/KEPT' { Write-FlowNote ('undo: kept as it is (' + $f[3] + ')') }
            'UNDO/FAILED' {
                $word = 'partly'
                Write-FlowNote ('undo: not changed (' + $f[3] + '); the run goes on') 'Yellow'
            }
        }
    }
    if ($State.IndexError -eq '' -and -not $sawIndex) {
        # No word on the index: tune.sql did not get that far.
        $message = $result.Message
        if ($message -eq '') { $message = 'no message' }
        $State.IndexError = 'run\tune.sql ended before it: ' + $message
        Write-FlowNote ('index: not built (' + $State.IndexError + ')') 'Red'
    } elseif ($result.Status -ne 'OK') {
        $word = 'partly'
        Write-FlowNote ('The database could not be made ready (' + $result.Message + '): the run goes on with it as it is.') 'Yellow'
    }
    if ($State.IndexError -ne '') { $word = 'FAILED' }
    return $word
}

# The undo put back as it was before the run and the index of the run dropped
# (tune.sql OFF) once the work has ended, whatever its result: in the worker
# session, or the monitor's when the worker is gone. Said under the work.
function Undo-Tuning {
    param($State)
    if (-not $State.Tuned) { return }
    $State.Tuned = $false
    $byHand = 'epf\sql\run\tune.sql OFF ' + $State.RunId + ' 1024'
    $session = $State.Worker
    if ($null -eq $session -or $session.Ended) { $session = $State.Monitor }
    if ($null -eq $session -or $session.Ended) {
        Write-Out ('         undo and index: not put back, no session is left; run ' + $byHand + ' as SYS') 'Yellow'
        return
    }
    try {
        $lines = Invoke-SessionCommand $session @((Get-ScriptLine (Join-Path $script:RunSqlDir 'tune.sql') @('OFF', [string]$State.RunId, '1024'))) -TimeoutS 300
    } catch {
        Write-Out ('         undo and index: not put back (' + $_.Exception.Message + '); run ' + $byHand + ' as SYS') 'Yellow'
        return
    }
    Add-Report $lines
    foreach ($line in $lines) {
        if ($line -cmatch '^ANON_TUNE\|UNDO\|RESTORED\|([^|]*)') {
            Write-Out ('         undo: retention back to ' + $Matches[1] + ' s')
        } elseif ($line -cmatch '^ANON_TUNE\|UNDO\|(KEPT|FAILED)\|(.*)$') {
            Write-Out ('         undo: not put back (' + $Matches[2] + '); run ' + $byHand + ' as SYS once no run works') 'Yellow'
        } elseif ($line -cmatch '^ANON_TUNE\|INDEX\|DROPPED\|([^|]*)') {
            Write-Out ('         index: ' + $Matches[1] + ' dropped')
        } elseif ($line -cmatch '^ANON_TUNE\|INDEX\|KEPT\|(.*)$') {
            Write-Out ('         index: not dropped (' + $Matches[1] + '); run ' + $byHand + ' as SYS once no run works') 'Yellow'
        }
    }
}

# A stop asked for between two steps, before the work began: the run ends
# STOPPED, nothing in OPPAYMENTS changed.
function Stop-Run {
    $null = Invoke-Worker @((Get-ScriptLine (Join-Path $script:RunSqlDir 'finish.sql') @('STOPPED')))
    return 'STOPPED'
}

# The worker session was lost while the run was RUNNING (run\recover.sql in
# the monitor session): while the run's own database session is still there,
# its call goes on and ends the run by itself; otherwise the run is recorded
# FAILED and, when it had disabled the triggers of OPPAYMENTS, they are
# enabled again, and the undo is put back.
function Repair-Run {
    param($State, [string]$Status)
    $byHand = 'epf\sql\run\recover.sql ' + $State.RunId
    $tuned = $State.Tuned
    if ($State.LostWhy -ne '') { $State.Errors.Add('The worker session was lost: ' + $State.LostWhy) }
    else { $State.Errors.Add('The worker session was lost: its sqlplus ended.') }
    # recover.sql puts the undo back and drops the index itself.
    $State.Tuned = $false
    if ($null -eq $State.Monitor -or $State.Monitor.Ended -or $State.RunId -eq 0) {
        Write-Out (' The run could not be checked. Once it has ended, run ' + $byHand + ' as SYS: it enables the triggers of OPPAYMENTS again if needed, puts the undo back and drops the index of the run.') 'Red'
        return $Status
    }
    try {
        $lines = Invoke-SessionCommand $State.Monitor @((Get-ScriptLine (Join-Path $script:RunSqlDir 'recover.sql') @([string]$State.RunId))) -TimeoutS 300
    } catch {
        Write-Out (' The run could not be checked: ' + $_.Exception.Message + ' Once it has ended, run ' + $byHand + ' as SYS.') 'Red'
        return $Status
    }
    Add-Report $lines
    foreach ($line in $lines) {
        if ($line.StartsWith('ANON_RECOVER|ACTIVE|', [StringComparison]::Ordinal)) {
            $what = 'The worker session was lost, but the run still works in the database: it ends by itself and enables the triggers of OPPAYMENTS again. anon_meta.epf_run says when'
            if ($tuned) { $what = $what + '; then run ' + $byHand + ' as SYS to put the undo back and drop the index' }
            Write-Wrapped '         ' ($what + '. A new run resumes from the first part not done.') 'Yellow'
        } elseif ($line -cmatch '^ANON_RECOVER\|ENDED\|([0-9]+)\|([0-9]+)\|') {
            $what = 'the run is recorded as failed'
            if ([int]$Matches[2] -gt 0) { $what = $what + ', and ' + $Matches[2] + ' triggers of OPPAYMENTS were enabled again' }
            Write-Wrapped '         ' ('The worker session was lost: ' + $what + '.') 'Yellow'
        } elseif ($line -cmatch '^ANON_TUNE\|UNDO\|RESTORED\|([^|]*)') {
            Write-Out ('         undo: retention back to ' + $Matches[1] + ' s')
        } elseif ($line -cmatch '^ANON_TUNE\|INDEX\|DROPPED\|([^|]*)') {
            Write-Out ('         index: ' + $Matches[1] + ' dropped')
        }
    }
    return $Status
}

# 4. The verification of a completed run, in a session of its own, with its
# progress meanwhile. It is independent of the engine
# (epf\verify\verify_epf_coverage.sql) and changes nothing.
function Invoke-Verification {
    param($State, $Login)
    Start-FlowStep 'VERIFY'
    if (-not (Test-Path -LiteralPath $script:VerifySql)) {
        Complete-FlowStep 'FAILED'
        Write-FlowError 'The verification could not run: there is no epf\verify\verify_epf_coverage.sql.'
        return [pscustomobject]@{ ExitCode = $script:ExitError; Lines = @(); Error = '' }
    }
    $State.Verifying = $true
    $onWait = { Update-LiveView 'VERIFY' }
    $result = Invoke-SqlScript $Login 'verifier' @((Get-ScriptLine $script:VerifySql @([string]$State.RunId))) $onWait
    $State.Verifying = $false
    Update-LiveView 'VERIFY'
    if (@(0, 2, 3, 4) -contains $result.ExitCode) {
        Complete-FlowStep 'done'
    } else {
        Complete-FlowStep 'FAILED'
        $line = @($result.Lines | Where-Object { $_ -cmatch $script:OracleCode } | Select-Object -First 1)
        if ($line.Count -gt 0) { Write-FlowError ('The verification could not run: ' + ([string]$line[0]).Trim()) }
    }
    return $result
}

try {
    Invoke-Main
} catch {
    Clear-Status
    Write-Out (' ' + $_.Exception.Message) 'Red'
    Write-Log ($_.ScriptStackTrace)
    Stop-Children
    Disable-StopKey
    exit $script:ExitError
}
