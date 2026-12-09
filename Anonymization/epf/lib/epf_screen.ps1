# ============================================================================
# EPF Anonymization - The screen of a run
# ============================================================================
# Purpose : What a run shows: its steps by what they do, each with its time;
#           while the work runs, one live line for each of the nine parts of
#           the work with its bar, the table it works on, the rows so far and
#           the time left; what is anonymized and the checks as tables, and
#           what a run will change before it is confirmed; and the end of the
#           run in plain words - the result in one sentence, the work by
#           part, the verification, what to know, and what comes next. A fork
#           of OP's op/lib/anon_screen.ps1: the same screen as epf_screen.sh
#           and epf_end.awk on Linux. /verbose adds every line of the engine;
#           console.log and report.txt always keep them.
# Usage   : Dot-sourced by epf.ps1, whose output functions it uses.
# Requires: Windows PowerShell 5.1.
# ============================================================================

# The nine parts of the work, in the order the engine does them, their names
# on the screen and in the report, and what each one does.
$script:PartKeys = @('A3', 'CODES', 'BIC', 'REFS', 'KEYVALUE', 'NULLOUT', 'LABELS', 'TEXT', 'CONFIG')
$script:PartNames = @{
    'A3' = 'Account numbers'; 'CODES' = 'Party, account codes'; 'BIC' = 'Bank identifiers (BIC)'; 'REFS' = 'References';
    'KEYVALUE' = 'Key/value fields'; 'NULLOUT' = 'Free text'; 'LABELS' = 'Labels'; 'TEXT' = 'Codes in text, users';
    'CONFIG' = 'Settings and hashes'
}
$script:PartWhat = @{
    'A3' = 'synthetic numbers and IBANs; hashes refreshed'; 'CODES' = "OP's replacements of party and account codes";
    'BIC' = 'the replacements OP recorded, one per bank'; 'REFS' = 'one replacement per reference, shape kept';
    'KEYVALUE' = 'the values of client keys emptied'; 'NULLOUT' = 'emptied: free text, file names, LOBs';
    'LABELS' = 'a prefix and the row key, or random digits'; 'TEXT' = 'codes in conditions replaced; user names';
    'CONFIG' = 'made inert; passwords reset; hashes refreshed'
}

# ----------------------------------------------------------------------------
# Formats
# ----------------------------------------------------------------------------

# A number printed by sqlplus; 0 when there is none.
function ConvertTo-Number {
    param([string]$Text)
    $value = [double]0
    if ([double]::TryParse(($Text -replace ',', '').Trim(), [Globalization.NumberStyles]::Float,
                           [Globalization.CultureInfo]::InvariantCulture, [ref]$value)) {
        return $value
    }
    return [double]0
}

# 19,279,194 for a count.
function Format-Count {
    param([double]$Value)
    return [string]::Format([Globalization.CultureInfo]::InvariantCulture, '{0:N0}', [Math]::Round($Value))
}

# 0:05, 12:34, 1:02:03.
function Format-Clock {
    param([double]$Seconds)
    $s = [int][Math]::Max(0.0, [Math]::Round($Seconds))
    if ($s -ge 3600) { return ('{0}:{1:00}:{2:00}' -f [Math]::Floor($s / 3600), [Math]::Floor(($s % 3600) / 60), ($s % 60)) }
    return ('{0}:{1:00}' -f [Math]::Floor($s / 60), ($s % 60))
}

# "1 column", "3 columns".
function Format-Plural {
    param([double]$Count, [string]$One, [string]$Many = '')
    if ($Many -eq '') { $Many = $One + 's' }
    if ($Count -eq 1) { return ('1 ' + $One) }
    return ((Format-Count $Count) + ' ' + $Many)
}

function Get-Bar {
    param([double]$Pct, [int]$Width = 20)
    $full = [int][Math]::Floor($Width * [Math]::Max(0.0, [Math]::Min(100.0, $Pct)) / 100)
    return '[' + ('#' * $full) + ('.' * ($Width - $full)) + ']'
}

# "bank identifiers (BIC)" for "Bank identifiers (BIC)".
function ConvertTo-LowerFirst {
    param([string]$Text)
    if ($Text.Length -eq 0) { return $Text }
    return $Text.Substring(0, 1).ToLowerInvariant() + $Text.Substring(1)
}

# Columns a wrapped text may take: the console's, from 80 to 120.
function Get-WrapWidth {
    $width = 100
    try {
        if (-not [Console]::IsOutputRedirected) { $width = [Console]::WindowWidth - 1 }
    } catch {
        $width = 100
    }
    return [Math]::Max(80, [Math]::Min(120, $width))
}

# A text wrapped at the width of the screen: its first line after $First, the
# others under it (or indented by $Indent). Logged as it is shown.
function Write-Wrapped {
    param([string]$First, [string]$Text, [string]$Color = '', [int]$Indent = -1)
    $width = Get-WrapWidth
    $pad = ' ' * $First.Length
    if ($Indent -ge 0) { $pad = ' ' * $Indent }
    $line = $First
    foreach ($word in ($Text -split ' ')) {
        if ($word -eq '') { continue }
        if ($line.Length + $word.Length -gt $width -and $line.Trim() -ne '' -and $line.Length -gt $pad.Length) {
            Write-Out $line.TrimEnd() $Color
            $line = $pad
        }
        $line = $line + $word + ' '
    }
    if ($line.Trim() -ne '') { Write-Out $line.TrimEnd() $Color }
}

function Write-Rule {
    param([string]$Color = 'White')
    Write-Out (' ' + ('=' * ($script:Width - 1))) $Color
}

# "   Database           EPFDB: connected as SYS (Oracle 19.21)"
function Write-Kv {
    param([string]$Key, [string]$Value, [string]$Color = '')
    Write-Out ('   ' + $Key.PadRight(19) + $Value) $Color
}

# A line of the status: in place on a console; without one, written once a
# minute.
function Show-StatusText {
    param([string]$Text)
    if ($script:StatusLine) {
        Show-Status $Text
    } elseif (((Get-Date) - $script:LastConsole).TotalSeconds -ge 60) {
        Write-Out $Text 'DarkGray' -NoLog
    }
}

# ----------------------------------------------------------------------------
# The run's state
# ----------------------------------------------------------------------------

# Tuned: tune.sql set the undo or built the index for the work, to be put
# back or dropped at its end. IndexError: why that index could not be built.
# StatusHint, VerifyHint: the commands that show the run from another window
# and that verify it again. Worked: the work began. LostWhy: the line that
# said the worker's database session was gone.
function New-RunState {
    param([hashtable]$Settings, [string]$Version, [bool]$DryRun, [string]$Tns, [string]$Database)
    $mode = 'EXECUTE'
    if ($DryRun) { $mode = 'DRYRUN' }
    return [pscustomobject]@{
        Settings = $Settings; Version = $Version; DryRun = $DryRun; Mode = $mode; Tns = $Tns; Database = $Database;
        RunId = [long]0; Folder = $null; Worker = $null; Monitor = $null; Live = $true; PauseNoted = $false; LastStep = [long]0;
        Working = $false; Verifying = $false; Prepare = @(); InventorySql = @(); Inventory = $null;
        Report = (New-Object 'System.Collections.Generic.List[string]');
        Durations = (New-Object 'System.Collections.Generic.List[object]');
        Steps = (New-Object 'System.Collections.Generic.List[object]');
        Errors = (New-Object 'System.Collections.Generic.List[string]');
        Checks = @(); Plan = $null; Results = $null; Refusal = $null; Flow = $null;
        TuneOn = $false; Tuned = $false; IndexError = ''; StatusHint = ''; VerifyHint = ''; Worked = $false; LostWhy = ''
    }
}

# The checks of plan.sql (ANON_CHECK) or results.sql (ANON_R_CHECK).
function ConvertFrom-CheckLines {
    param([string[]]$Lines)
    $list = New-Object 'System.Collections.Generic.List[object]'
    foreach ($line in $Lines) {
        if ($line -cmatch '^ANON_(R_)?CHECK\|') {
            $f = $line.Split([char[]]@('|'), 10)
            if ($f.Count -lt 10) { continue }
            $list.Add([pscustomobject]@{ Seq = [int](ConvertTo-Number $f[1]); Code = $f[2]; Needed = $f[3]; Status = $f[4];
                                         State = $f[5]; Title = $f[6]; Measure = $f[7]; Happens = $f[8]; ToDo = $f[9] })
        }
    }
    return ,$list.ToArray()
}

# What plan.sql says besides the checks: each part, to do or done by an
# earlier run (its State, By: that run's id, its Tables and Items); how many
# are to do and done; and the tables and the inventory rows of the parts to
# do together.
function ConvertFrom-PlanLines {
    param([string[]]$Lines)
    $plan = [pscustomobject]@{ Parts = (New-Object 'System.Collections.Generic.List[object]'); Todo = 0; Done = 0;
                               Tables = [double]0; Items = [double]0 }
    foreach ($line in $Lines) {
        $f = $line.Split('|')
        if ($f[0] -ceq 'ANON_SLICE' -and $f.Count -ge 6) {
            $plan.Parts.Add([pscustomobject]@{ Part = $f[1]; State = $f[2]; By = (ConvertTo-Number $f[3]);
                                               Tables = (ConvertTo-Number $f[4]); Items = (ConvertTo-Number $f[5]) })
            if ($f[2] -ceq 'DONE') { $plan.Done++ } else { $plan.Todo++ }
        } elseif ($f[0] -ceq 'ANON_PLAN' -and $f.Count -ge 3) {
            $plan.Tables = ConvertTo-Number $f[1]
            $plan.Items = ConvertTo-Number $f[2]
        }
    }
    return $plan
}

# ----------------------------------------------------------------------------
# Steps
# ----------------------------------------------------------------------------

# Starts the steps of the run. $Steps: Key, Text and Header ($true for a step
# that is a heading over the live lines of its work), in order. The nine
# parts of the work each get a live line under the heading.
function Start-Flow {
    param([object[]]$Steps)
    $kinds = [ordered]@{}
    foreach ($k in $script:PartKeys) {
        $kinds[$k] = [pscustomobject]@{ Name = $script:PartNames[$k]; Seen = $false; Shown = $false; Done = [double]0;
                                        Total = [double]0; Rows = [double]0; Ms = [double]0; Pct = [double]0;
                                        InPhase = [double]0; Objects = @{}; By = ''; Keeps = $false; Kept = [double]0 }
    }
    $script:Run.Flow = [pscustomobject]@{
        Steps = @($Steps); N = 0; Started = (Get-Date); Open = $false; Kinds = $kinds;
        Pending = (New-Object 'System.Collections.Generic.List[object]'); LastLine = (Get-Date); Stage = '';
        TriggersOn = $null
    }
}

function Get-FlowIndex {
    param([string]$Key)
    $f = $script:Run.Flow
    for ($i = 0; $i -lt $f.Steps.Count; $i++) {
        if ($f.Steps[$i].Key -eq $Key) { return ($i + 1) }
    }
    return 0
}

# " 1 of 4  Checking and planning (read-only)                       done    0:41"
function Get-FlowLine {
    param([string]$State = '', [string]$Time = '', [int]$N = 0)
    $f = $script:Run.Flow
    if ($N -eq 0) { $N = $f.N }
    $text = ' ' + $N + ' of ' + $f.Steps.Count + '  ' + $f.Steps[$N - 1].Text
    return ($text.PadRight(66) + ' ' + $State.PadRight(7) + $Time.PadLeft(5)).TrimEnd()
}

# Starts the step $Key, ending the one that runs.
function Start-FlowStep {
    param([string]$Key)
    $f = $script:Run.Flow
    $n = Get-FlowIndex $Key
    if ($n -eq 0) { return }
    if ($f.Open) { Complete-FlowStep }
    $f.N = $n
    $f.Started = Get-Date
    $f.Open = $true
    $f.Stage = ''
    Write-Log ''
    if ($f.Steps[$n - 1].Header) {
        Write-Out ''
        Write-Out (Get-FlowLine) 'White'
    } else {
        Show-Status (Get-FlowLine 'running' (Format-Clock 0))
    }
}

# Ends the running step with its time: done, FAILED, stopped, skipped... A
# heading gets a line only when it did not end well. The step's duration goes
# to the report.
function Complete-FlowStep {
    param([string]$State = 'done')
    $f = $script:Run.Flow
    if ($null -eq $f -or -not $f.Open) { return }
    $f.Open = $false
    $seconds = ((Get-Date) - $f.Started).TotalSeconds
    $step = $f.Steps[$f.N - 1]
    $script:Run.Durations.Add([pscustomobject]@{ Key = $step.Key; Text = $step.Text; Status = $State.ToUpperInvariant();
                                                 Seconds = $seconds })
    $color = 'Green'
    if ($State -ceq 'FAILED') { $color = 'Red' } elseif ($State -ceq 'skipped') { $color = 'DarkGray' } elseif ($State -cne 'done') { $color = 'Yellow' }
    if ($step.Header) {
        Clear-Status
        if ($State -cne 'done') { Write-Out ('         ' + $State + ' after ' + (Format-Clock $seconds)) $color }
    } else {
        Write-Out (Get-FlowLine $State (Format-Clock $seconds)) $color
    }
    foreach ($note in $f.Pending) { Write-Wrapped '         ' $note.Text $note.Color }
    $f.Pending.Clear()
}

# A line under the running step: written when a step ends, at once under a
# heading.
function Write-FlowNote {
    param([string]$Text, [string]$Color = '')
    $f = $script:Run.Flow
    if ($f.Open -and -not $f.Steps[$f.N - 1].Header) {
        $f.Pending.Add([pscustomobject]@{ Text = $Text; Color = $Color })
        return
    }
    Write-Wrapped '         ' $Text $Color
}

function Write-FlowError {
    param([string]$Message)
    if ($Message -eq '') { return }
    $script:Run.Errors.Add($Message)
    Write-Wrapped '         ' $Message 'Red'
}

# The word a step ends with, for the status a script returned.
function Get-StepWord {
    param([string]$Status)
    switch ($Status) {
        'OK'        { return 'done' }
        'COMPLETED' { return 'done' }
        'STOPPED'   { return 'stopped' }
        default     { return 'FAILED' }
    }
}

# The part of the work a phase of the log belongs to: poll.sql and
# results.sql name the rows that do a part's work by the part itself (A3 ...
# CONFIG).
function Get-KindKey {
    param([string]$Phase)
    if ($script:PartKeys -ccontains $Phase) { return $Phase }
    return ''
}

# One row the engine logged (epf_step_log), as the monitor read it: added up
# under its part of the work; with /verbose shown as it comes; the triggers
# of OPPAYMENTS said when they are disabled and enabled again; a part begun,
# done, skipped, refused or failed (its SLICE rows) shown as it happens.
function Add-FlowStep {
    param($Step)
    $state = $script:Run
    $state.Steps.Add($Step)
    if ($script:Verbose) {
        $rows = ''
        if ($Step.Rows -ne 0 -or $Step.Status -eq 'OK' -or $Step.Status -eq 'DRYRUN') { $rows = Format-Count $Step.Rows }
        Write-Out ('   ' + $Step.Phase.PadRight(11) + $Step.Status.PadRight(9) + $rows.PadLeft(12) + '  ' + $Step.Object) 'DarkGray' -NoLog
    }
    # The error of a part, without the lines of its call stack.
    if ($Step.Status -ceq 'ERROR' -or ($Step.Phase -ceq 'SLICE' -and $Step.Status -ceq 'BLOCK')) {
        $message = [string]$Step.Message
        $cut = $message.IndexOf(' ORA-06512', [StringComparison]::Ordinal)
        if ($cut -ge 0) { $message = $message.Substring(0, $cut) }
        $state.Errors.Add($Step.Object + ': ' + $message)
    }
    if ($null -eq $state.Flow) { return }
    if ($Step.Phase -ceq 'TRIGGERS') {
        # Enabled again at the end of the work, whether it completed or not:
        # said after the lines of the work, which Complete-Kinds closes with
        # how it ended.
        if ($Step.Object -ceq 'ENABLE') {
            $state.Flow.TriggersOn = $Step.Rows
            return
        }
        Clear-Status
        if ($Step.Rows -eq 0) {
            Write-Out '         triggers of OPPAYMENTS: none'
        } else {
            Write-Out ('         triggers of OPPAYMENTS: ' + (Format-Count $Step.Rows) + ' disabled until the end of the run')
        }
        return
    }
    if ($Step.Phase -ceq 'SLICE') {
        Add-SliceStep $Step
        return
    }
    $key = Get-KindKey $Step.Phase
    if ($key -eq '') { return }
    $kind = $state.Flow.Kinds[$key]
    # A part that logs a row has begun: the parts before it have ended.
    Show-EndedKinds $key
    $kind.Seen = $true
    if ($Step.Status -eq 'OK' -or $Step.Status -eq 'DRYRUN') { $kind.Rows += $Step.Rows }
    $kind.Ms += $Step.Ms
    # The account numbers name no table in their rows.
    if ($Step.Status -cne 'SKIPPED' -and $key -cne 'A3') {
        foreach ($o in (Get-StepObjects $Step)) { $kind.Objects[$o] = $true }
    }
}

# A part of the work as the engine marks it (its SLICE rows: the part is the
# object, its tables the rows): begun, with the number of its tables; done,
# with its time - its line is shown at once; skipped, done by an earlier run;
# refused by its own checks; stopped between two batches or failed, with the
# rows its committed batches changed (rule KEPT: they stay, a new run
# finishes the part).
function Add-SliceStep {
    param($Step)
    $key = Get-KindKey $Step.Object
    if ($key -eq '') { return }
    $kind = $script:Run.Flow.Kinds[$key]
    Show-EndedKinds $key
    $kind.Seen = $true
    switch -CaseSensitive ($Step.Status) {
        'BEGIN' { $kind.Total = $Step.Rows }
        'DONE' {
            $kind.Ms = $Step.Ms
            if (-not $kind.Shown) { Show-KindLine $kind 'done' }
        }
        'SKIPPED' {
            if ([string]$Step.Message -cmatch 'E-[0-9]+') { $kind.By = $Matches[0] }
            if (-not $kind.Shown) { Show-KindLine $kind 'skipped' }
        }
        'BLOCK' { if (-not $kind.Shown) { Show-KindLine $kind 'refused' } }
        'STOPPED' {
            $kind.Keeps = $true
            $kind.Kept = $Step.Rows
            if (-not $kind.Shown) { Show-KindLine $kind 'stopped' }
        }
        'ERROR' {
            if ([string]$Step.Rule -ceq 'KEPT') { $kind.Keeps = $true }
            $kind.Kept = $Step.Rows
            if (-not $kind.Shown) { Show-KindLine $kind 'FAILED' }
        }
    }
}

# The table one logged row worked on, in lower case: the first name of its
# object - "PAYMENT", "bulk_payment.external_id BULK_EXT",
# "admin_user.description,first_name,last_name".
function Get-StepObjects {
    param($Step)
    if ([string]$Step.Object -cmatch '^([A-Za-z][A-Za-z0-9_$#]*)') { return ,@($Matches[1].ToLowerInvariant()) }
    return ,@()
}

# The done line of every part before $Key that has begun and is not shown.
function Show-EndedKinds {
    param([string]$Key)
    $kinds = $script:Run.Flow.Kinds
    foreach ($k in $kinds.Keys) {
        if ($k -eq $Key) { return }
        $kind = $kinds[$k]
        if ($kind.Seen -and -not $kind.Shown) { Show-KindLine $kind 'done' }
    }
}

# The final line of a part: done, with its tables, rows and time; skipped,
# done by an earlier run; refused; or how far it got when the run stopped or
# failed during it - in a run, a part that did not end is undone, for it is
# one transaction, but for the batches it committed (Keeps): they stay.
function Show-KindLine {
    param($Kind, [string]$State)
    $Kind.Shown = $true
    Clear-Status
    $word = 'rows'
    if ($script:Run.DryRun) { $word = 'values' }
    $count = $Kind.Total
    if ($count -eq 0) { $count = $Kind.Objects.Count }
    $head = '         ' + $Kind.Name.PadRight(23)
    if ($State -ceq 'done') {
        Write-Out ($head + (Get-Bar 100) + ' 100%   ' + (Format-Plural $count 'table').PadRight(13) +
                   ((Format-Count $Kind.Rows) + ' ' + $word).PadLeft(17) + (Format-Clock ($Kind.Ms / 1000)).PadLeft(7))
        return
    }
    if ($State -ceq 'skipped') {
        $by = $Kind.By
        if ($by -eq '') { $by = 'an earlier run' }
        Write-Out ($head + 'done by ' + $by + ': skipped') 'DarkGray'
        return
    }
    if ($State -ceq 'refused') {
        Write-Out ($head + 'refused') 'Red'
        return
    }
    $color = 'Yellow'
    if ($State -ceq 'FAILED') { $color = 'Red' }
    # Done: what the last look saw, or the tables logged since, whichever is
    # more.
    $done = [Math]::Max([double]$Kind.Done, [double]$Kind.Objects.Count)
    $line = $head + (Get-Bar $Kind.Pct) + ' ' + ([string][int][Math]::Floor($Kind.Pct)).PadLeft(3) + '%   ' + $State + ' after ' +
            (Format-Count $done) + ' of ' + (Format-Count $count) + ' tables'
    if ($script:Run.DryRun) {
        $line = $line + ' . ' + (Format-Count $Kind.Rows) + ' values'
    } elseif ($Kind.Keeps) {
        $line = $line + ': ' + (Format-Count $Kind.Kept) + ' rows kept, a new run finishes the part'
    } else {
        $line = $line + ': the part is undone'
    }
    Write-Out $line $color
}

# At the end of the work: the line of every part not shown yet - done; the
# one the run was in when it stopped or failed, with how far it got; the ones
# it never reached, "not run". Then the triggers of OPPAYMENTS, enabled
# again.
function Complete-Kinds {
    param([string]$Status)
    $f = $script:Run.Flow
    if ($null -eq $f) { return }
    $ended = ($Status -eq 'COMPLETED' -or $Status -eq 'OK')
    $last = ''
    foreach ($k in $f.Kinds.Keys) { if ($f.Kinds[$k].Seen) { $last = $k } }
    foreach ($k in $f.Kinds.Keys) {
        $kind = $f.Kinds[$k]
        if ($kind.Shown) { continue }
        if (-not $kind.Seen) {
            if (-not $ended) {
                $kind.Shown = $true
                Write-Out ('         ' + $kind.Name.PadRight(23) + 'not run') 'DarkGray'
            }
            continue
        }
        if ($k -eq $last -and -not $ended) {
            Show-KindLine $kind (Get-StepWord $Status)
        } else {
            Show-KindLine $kind 'done'
        }
    }
    if ($null -ne $f.TriggersOn) {
        if ($f.TriggersOn -gt 0) { Write-Out ('         triggers of OPPAYMENTS: ' + (Format-Count $f.TriggersOn) + ' enabled again') }
        $f.TriggersOn = $null
    }
}

# What the engine does now, in words, for the line of a running step.
function Get-StageWords {
    param($Poll)
    $f = $script:Run.Flow
    $step = $f.Steps[$f.N - 1].Key
    if ($null -eq $Poll) { return $f.Stage }
    if ($step -eq 'VERIFY') {
        $names = [ordered]@{ 'SETUP' = 'the run'; 'ACCOUNTS' = 'account numbers'; 'CODES' = 'party and account codes';
                             'BIC' = 'bank identifiers'; 'REFS' = 'references'; 'KEYVALUE' = 'key/value fields';
                             'NULLOUT' = 'free text'; 'LABELS' = 'labels'; 'TEXT' = 'codes in text, users';
                             'CONFIG' = 'settings and hashes'; 'COVERAGE' = 'columns with no rule'; 'SETTINGS' = 'bank details' }
        $text = ''
        foreach ($k in $names.Keys) {
            if ($Poll.Verify.ContainsKey($k)) { $text = $names[$k] + ' (' + (Format-Count $Poll.Verify[$k]) + ' checked)' }
        }
        if ($text -ne '') { $f.Stage = $text }
        return $f.Stage
    }
    if ($null -ne $Poll.Progress -and $Poll.Progress.Stage -ne '') { $f.Stage = $Poll.Progress.Stage }
    return $f.Stage
}

# The status line of the run, after each look at it: the running step with
# its clock and what the engine does, or under a heading the live line of
# the part in progress. Without a console it is written as a line once a
# minute.
function Show-FlowStatus {
    param($Poll)
    $state = $script:Run
    $f = $state.Flow
    if ($null -eq $f -or -not $f.Open) { return }
    $text = ''
    if ($f.Steps[$f.N - 1].Header -and ($null -eq $Poll -or $null -eq $Poll.Progress)) {
        # Under a heading the screen shows what the last look at the run
        # found. With no look at it - the live view paused or off - it
        # would stand still, as if the run did: say that it goes on.
        $words = Get-LiveNote
        if ($words -eq '') { return }
        $text = '         still running ' + (Format-Clock ((Get-Date) - $f.Started).TotalSeconds) + ' . ' + $words
    } elseif ($f.Steps[$f.N - 1].Header) {
        $p = $Poll.Progress
        $key = Get-KindKey $p.Phase
        if ($key -eq '') { return }
        $kind = $f.Kinds[$key]
        # A part whose line is shown has ended: the look came before the next
        # one began.
        if ($kind.Shown) { return }
        Show-EndedKinds $key
        $kind.Seen = $true
        $kind.Total = $p.Total
        $kind.Done = $p.Done
        $kind.InPhase = $p.InPhase
        $longPct = -1
        if ($null -ne $Poll.LongOp) { $longPct = [Math]::Min(100.0, [Math]::Max(0.0, $Poll.LongOp.Pct)) }
        $frac = 0.0
        if ($p.WeightTotal -gt 0) {
            $part = 0.0
            if ($longPct -ge 0) { $part = $p.Weight * $longPct / 100 }
            $frac = ($p.WeightDone + $part) / $p.WeightTotal
        } elseif ($p.Total -gt 0) {
            $frac = $p.Done / $p.Total
        }
        $frac = [Math]::Max(0.0, [Math]::Min(1.0, $frac))
        $kind.Pct = 100 * $frac
        $text = '         ' + $kind.Name.PadRight(23) + (Get-Bar $kind.Pct) + ' ' + ([string][int][Math]::Floor($kind.Pct)).PadLeft(3) +
                '%   ' + (Format-Count $p.Done) + ' of ' + (Format-Count $p.Total) + ' tables'
        if ($p.Object -ne '') {
            $text = $text + ' . ' + $p.Object
            if ($longPct -ge 0) { $text = $text + ' ' + [int]$longPct + '%' }
        }
        # A big table changed in batches (or its hashes by pages): the batch
        # under way, and the rows its batches have committed with the rows
        # logged.
        $rows = $kind.Rows
        if ($null -ne $Poll.PSObject.Properties['Batch'] -and $null -ne $Poll.Batch) {
            $text = $text + ', batch ' + (Format-Count $Poll.Batch.No) + ' of ~' + (Format-Count $Poll.Batch.About)
            $rows = $rows + $Poll.Batch.Rows
        }
        if ($rows -gt 0) {
            if ($state.DryRun) { $text = $text + ' . ' + (Format-Count $rows) + ' values' }
            else { $text = $text + ' . ' + (Format-Count $rows) + ' rows' }
        }
        if ($frac -ge 0.03 -and $p.InPhase -ge 15) {
            $text = $text + ' . ' + (Format-Clock ($p.InPhase * (1 - $frac) / $frac)) + ' left'
        }
    } else {
        $words = Get-StageWords $Poll
        $text = Get-FlowLine 'running' (Format-Clock ((Get-Date) - $f.Started).TotalSeconds)
        if ($words -ne '') { $text = $text + ' . ' + $words }
    }
    Show-StatusText $text
}

# Why the screen has no live figures, in words: empty while the live view
# works.
function Get-LiveNote {
    $state = $script:Run
    if ($null -eq $state.Monitor -or -not $state.Live) { return 'no live view; the run goes on' }
    if ($null -ne $state.Monitor.Await) { return 'live view paused, the database is busy; the run goes on' }
    return ''
}

# ----------------------------------------------------------------------------
# Getting ready: what is anonymized
# ----------------------------------------------------------------------------

# What is anonymized, as one table: the nine parts - always all of them - and
# the bank details of the payments, which can be kept; and whether it is
# everything.
function Show-Settings {
    param([hashtable]$Settings)
    Write-Out ''
    Write-Out '   What is anonymized (config\inventory_epf.csv)'
    Write-Out ('   ' + 'Part'.PadRight(26) + 'What it does')
    foreach ($k in $script:PartKeys) {
        Write-Out ('   ' + $script:PartNames[$k].PadRight(26) + $script:PartWhat[$k])
    }
    if ($Settings['MASK_TRANSACTION_BANK_DETAILS'] -ceq 'y') {
        Write-Out ('   ' + 'Bank details of payments'.PadRight(26) + 'anonymize')
        Write-Out '   Every part is on: a full anonymization.'
    } else {
        Write-Out ('   ' + 'Bank details of payments'.PadRight(26) + 'keep for troubleshooting') 'Yellow'
        Write-Wrapped '   ' 'Kept: the bank details of the payments. Their client data stays, and the verification can be no better than INCOMPLETE.' 'Yellow'
    }
}

# ----------------------------------------------------------------------------
# Checks
# ----------------------------------------------------------------------------

# The checks as a table: each with whether it is needed, its state now and
# what was measured; for each one not met, what happens and what to do.
function Show-Checks {
    param([object[]]$Checks, [bool]$DryRun)
    if ($Checks.Count -eq 0) { return }
    Write-Out ''
    Write-Out ('   ' + 'Check'.PadRight(38) + 'Needed'.PadRight(11) + 'Now') 'White'
    $unmet = @()
    foreach ($c in $Checks) {
        $needed = $c.Needed.ToLowerInvariant()
        $now = $c.State
        $color = ''
        if ($c.Status -eq 'NOT_MET') {
            $now = 'NOT MET'
            if ($c.Needed -eq 'REQUIRED') { $color = 'Red'; $unmet += $c.Title } else { $color = 'Yellow' }
        } elseif ($now -eq '') {
            $now = 'ok'
        }
        Write-Out ('   ' + $c.Title.PadRight(38) + $needed.PadRight(11) + $now) $color
        if ($c.Measure -ne '') { Write-Wrapped '       ' $c.Measure 'DarkGray' }
        if ($c.Status -eq 'NOT_MET') {
            if ($c.Happens -ne '') { Write-Wrapped '       What happens: ' $c.Happens $color }
            if ($c.ToDo -ne '') { Write-Wrapped '       What to do:   ' $c.ToDo }
        }
    }
    Write-Out ''
    if ($unmet.Count -gt 0) {
        Write-Wrapped '   ' ('Required and not met: ' + ($unmet -join ', ') + '. The run cannot start.') 'Red'
    } elseif ($DryRun) {
        Write-Out '   Every required check is met: a run can go ahead as things are.'
    } else {
        Write-Out '   Every required check is met: the run can go ahead as things are.'
    }
}

# After the checks and the plan, under the step: the parts to do, and those
# an earlier run did.
function Show-PlanSummary {
    param($Plan)
    if ($null -eq $Plan -or $Plan.Parts.Count -eq 0) { return }
    if ($Plan.Todo -eq 0) {
        Write-Out '         every part was done by an earlier run: nothing to do'
        return
    }
    $text = (Format-Plural $Plan.Todo 'part') + ' to do'
    if ($Plan.Tables -gt 0) { $text = $text + ', on ' + (Format-Plural $Plan.Tables 'table') }
    if ($Plan.Done -gt 0) {
        $by = @()
        foreach ($p in $Plan.Parts) {
            if ($p.State -cne 'DONE') { continue }
            $id = 'E-' + ([long]$p.By).ToString('000000', [Globalization.CultureInfo]::InvariantCulture)
            if ($by -cnotcontains $id) { $by += $id }
        }
        $text = $text + '; ' + $Plan.Done + ' done by ' + ($by -join ', ') + ', skipped'
    }
    Write-Out ('         ' + $text)
}

# Before the question to start: what the run will change, and that it cannot
# be undone.
function Show-ReadyBanner {
    param($State)
    $plan = $State.Plan
    Write-Out ''
    Write-Rule
    Write-Out ('  Ready. This replaces the client data of OPPAYMENTS on ' + $State.Tns + ':') 'White'
    $todo = @()
    $before = @()
    if ($null -ne $plan) {
        foreach ($p in $plan.Parts) {
            $k = Get-KindKey $p.Part
            $text = $p.Part
            if ($k -ne '') { $text = $script:PartNames[$k] }
            $text = ConvertTo-LowerFirst $text
            if ($p.State -ceq 'DONE') { $before += $text } else { $todo += $text }
        }
    }
    if ($todo.Count -gt 0) {
        $text = Format-Plural $todo.Count 'part'
        if ($plan.Tables -gt 0) { $text = $text + ', on ' + (Format-Plural $plan.Tables 'table') }
        Write-Wrapped '  - ' ($text + ': ' + ($todo -join '; ')) 'White'
    } else {
        Write-Wrapped '  - ' 'nothing: every part was done by an earlier run. The run ends at once.' 'White'
    }
    if ($before.Count -gt 0) {
        Write-Wrapped '  - ' ('skipped, done by an earlier run: ' + ($before -join '; ')) 'White'
    }
    $triggers = ''
    $index = ''
    foreach ($c in $State.Checks) {
        if ($c.Code -ceq 'OWN_TRIGGERS') { $triggers = $c.State }
        if ($c.Code -ceq 'PAYMENT_BULK_INDEX') { $index = $c.State }
    }
    if ($triggers -cmatch '^[0-9]+$' -and (ConvertTo-Number $triggers) -gt 0 -and $todo.Count -gt 0) {
        Write-Wrapped '  - ' ('the ' + (Format-Count (ConvertTo-Number $triggers)) +
                              ' UPDATE triggers of OPPAYMENTS are disabled while it works, and enabled again at its end') 'White'
    }
    if ($State.Settings['MASK_TRANSACTION_BANK_DETAILS'] -ceq 'n') {
        Write-Wrapped '  - ' 'the bank details of the payments are kept: their client data stays, and the result is INCOMPLETE' 'Yellow'
    }
    if ($State.TuneOn -and $todo.Count -gt 0) {
        if ($index -ceq 'none') {
            Write-Wrapped '  - ' 'the database is made ready first: four redo groups of 1 GB where they are smaller (they stay), and an undo retention of 60 s and an index on payment(bulk_payment_id) while it works' 'White'
        } else {
            Write-Wrapped '  - ' 'the database is made ready first: four redo groups of 1 GB where they are smaller (they stay), and an undo retention of 60 s while it works' 'White'
        }
    }
    Write-Wrapped '  ' 'It cannot be undone: run it on a restored copy only.' 'White'
    Write-Rule
}

# ----------------------------------------------------------------------------
# Results
# ----------------------------------------------------------------------------

# The fields of a line separated by |: at most $Max of them (0: all), the last
# one keeping the rest of the line; '' for those the line does not have, up
# to $Max (or $Min).
function Split-Fields {
    param([string]$Line, [int]$Max = 0, [int]$Min = 0)
    if ($Max -gt 0) { $f = $Line.Split([char[]]@('|'), $Max) } else { $f = $Line.Split('|') }
    $want = [Math]::Max($Max, $Min)
    if ($f.Count -lt $want) { $f = [string[]]($f + (@('') * ($want - $f.Count))) }
    return ,$f
}

# A line of the query (Query) or of the site rows (Rows) of a check left for
# review, added to the check of its number.
function Add-FixLine {
    param($Fixes, [string]$Line, [string]$Field)
    $f = Split-Fields $Line 3
    for ($i = $Fixes.Count - 1; $i -ge 0; $i--) {
        if ($Fixes[$i].Seq -ceq $f[1]) {
            if ($Fixes[$i].$Field -eq '') { $Fixes[$i].$Field = $f[2] } else { $Fixes[$i].$Field = $Fixes[$i].$Field + "`n" + $f[2] }
            return
        }
    }
}

# The lines of results.sql (the results.txt of a run folder), as one object:
#   Run           the run, when there is an ANON_R_RUN line
#   TxKept        $true when the run kept the bank details of the payments
#   Parts         by part key: Status, Tables, Rows, Ms, By, Msg, Kept ($true:
#                 it stopped or failed between two batches, and keeps them)
#   Checks, Items, Steps, Unclassified (and UncCount), the triggers, Verify
#   Fixes         how to settle what the verification left for review: Seq,
#                 Check, Query and Rows (their lines joined by a line feed)
function ConvertFrom-Results {
    param([string[]]$Lines)
    $r = [pscustomobject]@{
        Run = $null; TxKept = $false; TablesChanged = [double]0; Parts = @{};
        Checks = @(); Items = (New-Object 'System.Collections.Generic.List[object]');
        Steps = (New-Object 'System.Collections.Generic.List[object]');
        Unclassified = (New-Object 'System.Collections.Generic.List[object]'); UncCount = [double]0;
        Triggers = [double]0; TrigDisabled = [double]0; TrigEnabled = [double]0;
        Verify = (New-Object 'System.Collections.Generic.List[object]');
        Fixes = (New-Object 'System.Collections.Generic.List[object]')
    }
    foreach ($k in $script:PartKeys) {
        $r.Parts[$k] = [pscustomobject]@{ Status = ''; Tables = [double]0; Rows = [double]0; Ms = [double]0; By = ''; Msg = ''; Kept = $false }
    }
    if ($null -eq $Lines) { return $r }
    $checkLines = New-Object 'System.Collections.Generic.List[string]'
    foreach ($raw in $Lines) {
        $line = $raw.TrimEnd([char]13)
        if (-not $line.StartsWith('ANON_R_', [StringComparison]::Ordinal)) { continue }
        $p = $line.IndexOf('|')
        $tag = $line
        if ($p -ge 0) { $tag = $line.Substring(0, $p) }
        if ($tag -ceq 'ANON_R_CHECK') { $checkLines.Add($line) }
        switch -CaseSensitive ($tag) {
            'ANON_R_RUN' {
                $f = Split-Fields $line 10
                $r.Run = [pscustomobject]@{ RunId = [long](ConvertTo-Number $f[1]); Mode = $f[2]; Status = $f[3]; Started = $f[4];
                                            Finished = $f[5]; Seconds = (ConvertTo-Number $f[6]); Database = $f[7]; Version = $f[8];
                                            Error = $f[9] }
            }
            'ANON_R_CONFIG' { $r.TxKept = ($line -cmatch '"mask_transaction_bank_details"\s*:\s*"N"') }
            'ANON_R_SLICE' {
                $f = Split-Fields $line 9
                if ($script:PartKeys -cnotcontains $f[1]) { continue }
                $r.Parts[$f[1]] = [pscustomobject]@{ Status = $f[2]; Tables = (ConvertTo-Number $f[3]); Rows = (ConvertTo-Number $f[4]);
                                                     Ms = (ConvertTo-Number $f[5]); By = $f[6]; Msg = $f[7]; Kept = ($f[8] -ceq 'Y') }
            }
            'ANON_R_TABLES' { $r.TablesChanged = ConvertTo-Number (Split-Fields $line 0 2)[1] }
            'ANON_R_ITEM' {
                $f = Split-Fields $line 0 9
                $r.Items.Add([pscustomobject]@{ Seq = [long](ConvertTo-Number $f[1]); Table = $f[2]; Column = $f[3]; Rule = $f[4];
                                                Category = $f[5]; Source = $f[6]; State = $f[7]; Part = $f[8] })
            }
            'ANON_R_STEP' {
                $f = Split-Fields $line 9
                $r.Steps.Add([pscustomobject]@{ Id = [long](ConvertTo-Number $f[1]); Phase = $f[2]; Status = $f[3];
                                                Rows = (ConvertTo-Number $f[4]); X = (ConvertTo-Number $f[5]); Ms = (ConvertTo-Number $f[6]);
                                                Object = $f[7]; Message = $f[8] })
            }
            'ANON_R_TRIGGERS' {
                $f = Split-Fields $line 0 4
                $r.Triggers = ConvertTo-Number $f[1]
                $r.TrigDisabled = ConvertTo-Number $f[2]
                $r.TrigEnabled = ConvertTo-Number $f[3]
            }
            'ANON_R_UNCLASSIFIED' {
                $f = Split-Fields $line 0 4
                $r.Unclassified.Add([pscustomobject]@{ Table = $f[1]; Column = $f[2]; Type = $f[3] })
            }
            'ANON_R_UNCLASSIFIED_COUNT' { $r.UncCount = ConvertTo-Number (Split-Fields $line 0 2)[1] }
            'ANON_R_V' {
                $f = Split-Fields $line 7
                $r.Verify.Add([pscustomobject]@{ Part = $f[1]; Status = $f[2]; Bad = (ConvertTo-Number $f[3]); Total = (ConvertTo-Number $f[4]);
                                                 Check = $f[5]; Detail = $f[6] })
            }
            'ANON_R_VFIX' {
                $f = Split-Fields $line 3
                $r.Fixes.Add([pscustomobject]@{ Seq = $f[1]; Check = $f[2]; Query = ''; Rows = '' })
            }
            'ANON_R_VFIXQ' { Add-FixLine $r.Fixes $line 'Query' }
            'ANON_R_VFIXR' { Add-FixLine $r.Fixes $line 'Rows' }
        }
    }
    $r.Checks = ConvertFrom-CheckLines $checkLines.ToArray()
    if ($r.UncCount -lt $r.Unclassified.Count) { $r.UncCount = [double]$r.Unclassified.Count }
    return $r
}

# The figures of a run, from its results: the rows changed - or the values a
# dry run would change - and the tables; the parts by how they ended (and the
# runs that had done those skipped); what was left for review; what the
# verification found; what is not in this database; what was kept (Off) and
# the verdict a run is expected to end with.
function Get-Figures {
    param($Results)
    $fig = [pscustomobject]@{
        Rows = [double]0; Tables = $Results.TablesChanged;
        PartsDone = 0; PartsSkipped = 0; PartsRefused = 0; PartsStopped = 0; PartsFailed = 0; PartsNotRun = 0; PartsKept = 0; SkippedBy = '';
        Review = (New-Object 'System.Collections.Generic.List[object]'); ReviewRows = [double]0; ReviewColumns = 0;
        VFailed = 0; VReview = 0; VReviewRows = [double]0;
        NotHere = 0; TablesNotHere = 0; ColumnsNotHere = 0;
        Off = @(); Expected = 'PASS'
    }
    $by = @()
    foreach ($k in $script:PartKeys) {
        $p = $Results.Parts[$k]
        $fig.Rows += $p.Rows
        if ($p.Status -ceq 'DONE') { $fig.PartsDone++ }
        elseif ($p.Status -ceq 'SKIPPED') {
            $fig.PartsSkipped++
            if ($p.By -ne '' -and $by -cnotcontains $p.By) { $by += $p.By }
        }
        elseif ($p.Status -ceq 'BLOCK') { $fig.PartsRefused++ }
        elseif ($p.Status -ceq 'STOPPED') { $fig.PartsStopped++ }
        elseif ($p.Status -ceq 'ERROR' -or $p.Status -ceq 'BEGUN') { $fig.PartsFailed++ }
        else { $fig.PartsNotRun++ }
        if ($p.Kept) { $fig.PartsKept++ }
    }
    $fig.SkippedBy = $by -join ', '
    # A REVIEW column that holds values: its REVIEW_CHECK step, with the
    # values in its rows.
    $columns = @{}
    foreach ($s in $Results.Steps) {
        if ($s.Phase -cne 'REVIEW_CHECK' -or $s.Rows -le 0) { continue }
        if ($s.Status -ceq 'OK' -or $s.Status -ceq 'SKIPPED') { continue }
        $fig.Review.Add($s)
        $fig.ReviewRows += $s.Rows
        $columns[$s.Object.ToLowerInvariant()] = $true
    }
    $fig.ReviewColumns = $columns.Count
    foreach ($v in $Results.Verify) {
        if ($v.Status -ceq 'FAIL') { $fig.VFailed++ }
        elseif ($v.Status -ceq 'REVIEW') { $fig.VReview++; $fig.VReviewRows += $v.Bad }
    }
    $tables = @{}
    foreach ($i in $Results.Items) {
        if ($i.State -ceq 'HERE') { continue }
        $fig.NotHere++
        if ($i.State -ceq 'NO_COLUMN') { $fig.ColumnsNotHere++ }
        if ($i.State -ceq 'NO_TABLE') { $tables[$i.Table.ToLowerInvariant()] = $true }
    }
    $fig.TablesNotHere = $tables.Count
    if ($Results.TxKept) { $fig.Off = @('the bank details of the payments') }
    if ($fig.ReviewRows -gt 0 -or $Results.UncCount -gt 0) { $fig.Expected = 'REVIEW REQUIRED' }
    elseif ($fig.Off.Count -gt 0) { $fig.Expected = 'INCOMPLETE' }
    return $fig
}

# How the triggers the run disabled stand once it has ended, in a sentence;
# '' when it disabled none.
function Get-TriggersWords {
    param($Results)
    if ($Results.TrigDisabled -eq 0) { return '' }
    $left = $Results.TrigDisabled - $Results.TrigEnabled
    if ($left -le 0) { return 'The triggers of OPPAYMENTS are enabled again.' }
    $verb = 'are'
    if ($left -eq 1) { $verb = 'is' }
    $id = ''
    if ($null -ne $Results.Run) { $id = [string]$Results.Run.RunId }
    return ((Format-Plural $left 'trigger') + ' of OPPAYMENTS ' + $verb + ' still disabled: once the run has ended, ' +
            'run epf\sql\run\recover.sql ' + $id + ' as SYS.')
}

# Why a run would end - or ended - REVIEW REQUIRED, in one sentence.
function Get-ReviewWhy {
    param($Results, $Fig, [bool]$DryRun)
    $why = ''
    if ($Fig.ReviewRows -gt 0) {
        $why = (Format-Plural $Fig.ReviewRows 'value') + ' in ' + (Format-Plural $Fig.ReviewColumns 'column')
        if ($DryRun) { $why = $why + ' would be left for review' }
        else { $why = $why + ' were left for review, on purpose: their role is not settled' }
    } elseif (-not $DryRun -and $Fig.VReview -gt 0) {
        $why = 'the verification found values left for review in ' + (Format-Plural $Fig.VReview 'check')
    }
    if ($Results.UncCount -gt 0) {
        if ($why -ne '') { $why = $why + '; and ' }
        $verb = 'have'
        if ($Results.UncCount -eq 1) { $verb = 'has' }
        $why = $why + (Format-Plural $Results.UncCount 'text column') + ' of OPPAYMENTS ' + $verb + ' no rule in the inventory'
    }
    return $why
}

# The verification by part: checked, failed, for review, kept as they are.
function Get-VerifyParts {
    param($Results)
    $names = [ordered]@{ 'SETUP' = 'Run to verify'; 'ACCOUNTS' = 'Account numbers'; 'CODES' = 'Party and account codes';
                         'BIC' = 'Bank identifiers'; 'REFS' = 'References'; 'KEYVALUE' = 'Key/value fields'; 'NULLOUT' = 'Free text';
                         'LABELS' = 'Labels'; 'TEXT' = 'Codes in text, users'; 'CONFIG' = 'Settings and hashes';
                         'COVERAGE' = 'Columns with no rule'; 'SETTINGS' = 'Bank details of payments' }
    $parts = New-Object 'System.Collections.Generic.List[object]'
    foreach ($k in $names.Keys) {
        $rows = @($Results.Verify | Where-Object { $_.Part -ceq $k -and $_.Status -cne 'INFO' -and $_.Status -cne 'WARN' })
        if ($rows.Count -eq 0) { continue }
        $parts.Add([pscustomobject]@{ Part = $k; Name = $names[$k];
                                      Checked = @($rows | Where-Object { $_.Status -cne 'SKIP' -and $_.Status -cne 'DISABLED' }).Count;
                                      Failed = @($rows | Where-Object { $_.Status -ceq 'FAIL' }).Count;
                                      Review = @($rows | Where-Object { $_.Status -ceq 'REVIEW' }).Count;
                                      Off = @($rows | Where-Object { $_.Status -ceq 'DISABLED' }).Count;
                                      Skipped = @($rows | Where-Object { $_.Status -ceq 'SKIP' }).Count })
    }
    return ,$parts.ToArray()
}

# How the run ends: its exit code, the verdict in a word and the code in
# words.
function Get-RunEnd {
    param($State, [string]$Status, $VerifyCode)
    $end = [pscustomobject]@{ ExitCode = $script:ExitError; Verdict = $Status; Words = 'failed'; Color = 'Red' }
    switch ($Status) {
        'REFUSED'   { $end.Verdict = 'NOT STARTED'; $end.Words = 'not started, its checks refused it' }
        'CANCELLED' { $end.Verdict = 'NOT STARTED'; $end.Words = 'not started, it was not confirmed' }
        'STOPPED'   { $end.ExitCode = $script:ExitStopped; $end.Verdict = 'STOPPED'; $end.Words = 'stopped with Ctrl+C'; $end.Color = 'Yellow' }
        'COMPLETED' {
            if ($State.DryRun) {
                $end.ExitCode = $script:ExitPass
                $end.Verdict = 'DRY RUN'
                $end.Words = 'the dry run completed'
                $end.Color = 'Green'
            } else {
                switch ($VerifyCode) {
                    0 { $end.ExitCode = $script:ExitPass; $end.Verdict = 'PASS'; $end.Words = 'done, verified: PASS'; $end.Color = 'Green' }
                    2 { $end.ExitCode = $script:ExitVerifyFail; $end.Verdict = 'FAIL'; $end.Words = 'done, verification FAILED: client data is still present, or a hash is stale' }
                    3 { $end.ExitCode = $script:ExitReview; $end.Verdict = 'REVIEW REQUIRED'; $end.Words = 'done, review required'; $end.Color = 'Yellow' }
                    4 { $end.ExitCode = $script:ExitIncomplete; $end.Verdict = 'INCOMPLETE'; $end.Words = 'done, incomplete: the bank details of the payments were kept'; $end.Color = 'Yellow' }
                    default {
                        # Changed but not verified: not a pass until it is.
                        $end.ExitCode = $script:ExitVerifyFail
                        $end.Verdict = 'NOT VERIFIED'
                        $end.Words = 'done, but the verification could not run'
                    }
                }
            }
        }
    }
    return $end
}

# ----------------------------------------------------------------------------
# The end of a run
# ----------------------------------------------------------------------------

function Show-RunEnd {
    param($State, [string]$Status, $End)
    $results = $State.Results
    if ($null -eq $results) { $results = ConvertFrom-Results @(); $State.Results = $results }
    $fig = Get-Figures $results
    Write-Out ''
    switch ($Status) {
        'REFUSED'   { Show-RefusedEnd $State }
        'CANCELLED' {
            Write-Rule 'Yellow'
            Write-Out '  NOT STARTED   You did not type YES. Nothing was changed.' 'Yellow'
            Write-Rule 'Yellow'
            Write-Out ('  Next     ' + $script:Launcher + '     asks again, after the same checks')
        }
        'FAILED'    { Show-FailedEnd $State $fig }
        'STOPPED'   { Show-StoppedEnd $State $fig }
        default {
            if ($State.DryRun) { Show-DryRunEnd $State $fig } else { Show-DoneEnd $State $fig $End }
        }
    }
}

# "What / Tables / Rows changed / Time" of the work, part by part: done, or
# to do.
function Show-WorkTable {
    param($Results, $Fig, [bool]$DryRun)
    $rowsHead = 'Rows changed'
    if ($DryRun) { $rowsHead = 'Values to change' }
    $head = '   ' + 'What'.PadRight(30) + 'Tables'.PadLeft(7) + $rowsHead.PadLeft(18)
    if (-not $DryRun) { $head = $head + 'Time'.PadLeft(9) }
    Write-Out $head 'White'
    foreach ($k in $script:PartKeys) { Show-WorkRow $Results $k $DryRun }
    if ($Fig.ReviewRows -gt 0) {
        $line = '   ' + ('Left for review (' + (Format-Plural $Fig.ReviewColumns 'column') + ')').PadRight(30) + '-'.PadLeft(7) +
                (Format-Count $Fig.ReviewRows).PadLeft(18)
        if (-not $DryRun) { $line = $line + '-'.PadLeft(9) }
        Write-Out $line 'Yellow'
    }
}

# One part: its tables, its rows (or values) and its time; how it ended when
# it was not done here. A part that stopped or failed between two batches
# keeps what they committed (its rows, "kept"): a new run finishes it.
function Show-WorkRow {
    param($Results, [string]$Key, [bool]$DryRun)
    $p = $Results.Parts[$Key]
    $rows = Format-Count $p.Rows
    $time = Format-Clock ($p.Ms / 1000)
    $color = ''
    if ($p.Status -ceq 'SKIPPED') { $rows = 'done by ' + $p.By; $time = '-'; $color = 'DarkGray' }
    elseif ($p.Status -ceq 'BLOCK') {
        $rows = 'refused'
        if ($DryRun) { $rows = 'would refuse' }
        $color = 'Red'
    } elseif ($p.Kept -and -not $DryRun) {
        if ($p.Status -ceq 'BEGUN') { $rows = 'batches kept' } else { $rows = $rows + ' kept' }
        $color = 'Red'
        if ($p.Status -ceq 'STOPPED') { $color = 'Yellow' }
    } elseif ($p.Status -ceq 'ERROR' -or $p.Status -ceq 'BEGUN') {
        $rows = 'FAILED, undone'
        if ($DryRun) { $rows = 'FAILED' }
        $color = 'Red'
    } elseif ($p.Status -ceq 'STOPPED') {
        $rows = 'stopped'
        $color = 'Yellow'
    } elseif ($p.Status -cne 'DONE') { $rows = 'not run'; $time = '-'; $color = 'DarkGray' }
    $line = '   ' + $script:PartNames[$Key].PadRight(30) + (Format-Count $p.Tables).PadLeft(7) + $rows.PadLeft(18)
    if (-not $DryRun) { $line = $line + $time.PadLeft(9) }
    Write-Out $line $color
}

# The REVIEW columns that hold values: left as they are.
function Show-Review {
    param($Fig, [bool]$DryRun)
    if ($Fig.ReviewRows -eq 0) { return }
    Write-Out ''
    if ($DryRun) {
        Write-Wrapped '   ' ('Left for review: ' + (Format-Plural $Fig.ReviewRows 'value') + ' in ' + (Format-Plural $Fig.ReviewColumns 'column') +
                              ' whose rule is REVIEW. A run leaves them as they are, and its verification says REVIEW REQUIRED while they remain.') 'Yellow'
    } else {
        Write-Wrapped '   ' ('Left for review: ' + (Format-Plural $Fig.ReviewRows 'value') + ' in ' + (Format-Plural $Fig.ReviewColumns 'column') +
                              ' whose rule is REVIEW, as they were. The verification says REVIEW REQUIRED while they remain.') 'Yellow'
    }
    foreach ($s in $Fig.Review) {
        Write-Out ('     ' + $s.Object.PadRight(58) + (Format-Count $s.Rows).PadLeft(8))
    }
}

# The text columns of OPPAYMENTS in no row of the inventory: nothing
# anonymizes them.
function Show-Unclassified {
    param($Results)
    $count = $Results.UncCount
    if ($count -eq 0) { return }
    Write-Out ''
    $is = 'are'; $it = 'them'; $there = 'they are'
    if ($count -eq 1) { $is = 'is'; $it = 'it'; $there = 'it is' }
    Write-Wrapped '   ' ('Columns with no rule: ' + (Format-Plural $count 'text column') + ' of OPPAYMENTS ' + $is +
                          ' in no row of config\inventory_epf.csv. Nothing anonymizes ' + $it +
                          ', and the verification says REVIEW REQUIRED while ' + $there + ' there.') 'Yellow'
    $n = [Math]::Min($Results.Unclassified.Count, 8)
    for ($i = 0; $i -lt $n; $i++) {
        $u = $Results.Unclassified[$i]
        Write-Out ('     ' + ($u.Table + '.' + $u.Column).PadRight(58) + $u.Type.ToLowerInvariant().PadLeft(8))
    }
    if ($count -gt $n) { Write-Out ('     and ' + (Format-Count ($count - $n)) + ' more: report.html lists them') 'DarkGray' }
}

# What to know: the verification's warnings, the run's own warnings, the
# inventory items not in this database, the parts an earlier run had done,
# and - for a dry run - the triggers.
function Get-GoodToKnow {
    param($Results, $Fig, [bool]$DryRun)
    $items = @()
    foreach ($v in $Results.Verify) {
        if ($v.Status -ceq 'WARN') { $items += ($v.Check + ': ' + $v.Detail) }
    }
    # The run's own warnings (rows whose hash the application could not
    # compute), once each: parts that refresh the hashes of one table say it
    # alike.
    $seen = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::Ordinal)
    foreach ($s in $Results.Steps) {
        if ($s.Status -cne 'WARN' -or $s.Message -eq '' -or $seen.Contains($s.Message)) { continue }
        $null = $seen.Add($s.Message)
        $items += $s.Message
    }
    if ($Fig.NotHere -gt 0) {
        $items += ((Format-Plural $Fig.NotHere 'item') + ' of the inventory are not in this database: ' + (Format-Plural $Fig.TablesNotHere 'table') +
                   ' and ' + (Format-Plural $Fig.ColumnsNotHere 'column') + '. They are skipped; report.html lists them.')
    }
    $one = ($Fig.PartsSkipped -eq 1)
    if ($Fig.PartsSkipped -gt 0 -and $DryRun) {
        $it = 'them'
        if ($one) { $it = 'it' }
        $items += ((Format-Plural $Fig.PartsSkipped 'part') + ' had been done by an earlier run on this database (' + $Fig.SkippedBy +
                   '): a run skips ' + $it + ', for a part is done once (the codes, free text and ' +
                   'settings again when their inventory rows change).')
    } elseif ($Fig.PartsSkipped -gt 0) {
        $was = 'were'; $it = 'them'
        if ($one) { $was = 'was'; $it = 'it' }
        $items += ((Format-Plural $Fig.PartsSkipped 'part') + ' had been done by an earlier run on this database (' + $Fig.SkippedBy +
                   ') and ' + $was + ' skipped: a part is done once (the codes, free text and ' +
                   'settings again when their inventory rows change). The verification checks ' + $it + ' all the same.')
    }
    if ($DryRun -and $Results.Triggers -gt 0) {
        $items += ('A run disables the ' + (Format-Count $Results.Triggers) + ' UPDATE triggers of OPPAYMENTS while it works, and enables them again at its end.')
    }
    return ,$items
}

function Show-GoodToKnow {
    param([string[]]$Items)
    if ($Items.Count -eq 0) { return }
    Write-Out ''
    Write-Out ('  Good to know (' + $Items.Count + ')') 'White'
    foreach ($i in $Items) { Write-Wrapped '   - ' $i }
}

# The end of a dry run: what a run would change and how it would end; the
# work by part, what would be left for review, the columns with no rule,
# what to know, and the next command.
function Show-DryRunEnd {
    param($State, $Fig)
    $results = $State.Results
    Write-Rule
    if ($Fig.PartsSkipped -eq $script:PartKeys.Count) {
        Write-Wrapped '  ' ('Every part was done by an earlier run on this database (' + $Fig.SkippedBy + '): a run would change nothing.') 'White'
    } else {
        Write-Out ('  A run would change ' + (Format-Plural $Fig.Rows 'value') + ' in ' + (Format-Plural $Fig.Tables 'table') + '.') 'White'
    }
    if ($Fig.Expected -ceq 'REVIEW REQUIRED') {
        Write-Wrapped '  ' ('It would end REVIEW REQUIRED: ' + (Get-ReviewWhy $results $Fig $true) + '.') 'Yellow'
    } elseif ($Fig.Expected -ceq 'INCOMPLETE') {
        Write-Wrapped '  ' ('It would end INCOMPLETE: ' + ($Fig.Off -join ', ') + ' would be kept, as asked.') 'Yellow'
    } else {
        Write-Out '  Its verification would be expected to PASS.' 'White'
    }
    Write-Out '  Nothing was changed.' 'White'
    Write-Rule
    Show-WorkTable $results $Fig $true
    Show-Review $Fig $true
    Show-Unclassified $results
    Show-GoodToKnow (Get-GoodToKnow $results $Fig $true)
    Write-Out ''
    Write-Out '  No data was changed.' 'Green'
    Write-Out ('  Next     ' + $script:Launcher + '     the run itself (it checks again, then asks)')
}

# The end of a run that completed: what was done, in how long, and what its
# verification says.
function Show-DoneEnd {
    param($State, $Fig, $End)
    $results = $State.Results
    $seconds = 0.0
    foreach ($d in $State.Durations) { if ($d.Key -ne 'READY') { $seconds += $d.Seconds } }
    Write-Rule $End.Color
    Write-Out ('  DONE   ' + (Format-Plural $Fig.Rows 'row') + ' changed in ' + (Format-Clock $seconds) + '. Verification: ' + $End.Verdict + '.') $End.Color
    switch ($End.Verdict) {
        'PASS' { Write-Wrapped '         ' 'Every part is done, no original value was found where the inventory covers, and nothing was left for review.' $End.Color }
        'REVIEW REQUIRED' {
            $why = Get-ReviewWhy $results $Fig $false
            if ($why.Length -gt 0) { $why = $why.Substring(0, 1).ToUpperInvariant() + $why.Substring(1) }
            Write-Wrapped '         ' ($why + '.') $End.Color
        }
        'INCOMPLETE' { Write-Wrapped '         ' ('Nothing was found where protection was on, but ' + ($Fig.Off -join ', ') + ' were kept, as asked: their client data stays.') $End.Color }
        'FAIL' { Write-Wrapped '         ' 'Client data is still present where it should have been replaced, or a hash is stale: report.html names the columns.' $End.Color }
        'NOT VERIFIED' { Write-Wrapped '         ' ('The verification could not run. To run it: ' + $State.VerifyHint) $End.Color }
    }
    Write-Rule $End.Color
    Show-WorkTable $results $Fig $false
    $parts = Get-VerifyParts $results
    if ($parts.Count -gt 0) {
        Write-Out ''
        Write-Out ('   ' + 'Verification'.PadRight(30) + 'Checked'.PadLeft(8) + 'Failed'.PadLeft(9) + 'For review'.PadLeft(13)) 'White'
        foreach ($p in $parts) {
            if ($p.Part -eq 'SETTINGS') {
                $note = 'anonymized'
                $color = ''
                if ($p.Off -gt 0) { $note = 'kept, for troubleshooting'; $color = 'Yellow' }
                Write-Out ('   ' + $p.Name.PadRight(30) + '-'.PadLeft(8) + '-'.PadLeft(9) + '-'.PadLeft(13) + '   ' + $note) $color
                continue
            }
            $color = ''
            if ($p.Failed -gt 0) { $color = 'Red' } elseif ($p.Review -gt 0) { $color = 'Yellow' }
            $note = ''
            if ($p.Off -gt 0) { $note = '   ' + (Format-Count $p.Off) + ' kept as they are' }
            Write-Out ('   ' + $p.Name.PadRight(30) + (Format-Count $p.Checked).PadLeft(8) + (Format-Count $p.Failed).PadLeft(9) +
                       (Format-Count $p.Review).PadLeft(13) + $note) $color
        }
    }
    Show-Review $Fig $false
    Show-Unclassified $results
    Show-GoodToKnow (Get-GoodToKnow $results $Fig $false)
    Write-Out ''
    switch ($End.Verdict) {
        'PASS' { Write-Wrapped '  Next     ' 'keep this run folder with the copy: report.html, verify.txt and manifest.txt say what was done to it.' }
        'REVIEW REQUIRED' {
            Write-Wrapped '  Next     ' ('decide on what was left for review and on the columns with no rule: report.html gives, for each, a query that ' +
                                       'lists its values and the lines for the site inventory - KEEP when it holds no client data. Then run EPF again ' +
                                       'on this copy, a dry run first. To verify this copy again: ' + $State.VerifyHint)
        }
        'INCOMPLETE' {
            Write-Wrapped '  Next     ' 'to complete it, run again and answer Y for the bank details of the payments (/bank y): the parts that depend on them are done again, the others are skipped.'
        }
        'NOT VERIFIED' { Write-Wrapped '  Next     ' ('verify it before handing it over: ' + $State.VerifyHint) }
        default { Write-Wrapped '  Next     ' 'do not hand over this copy: report.html names the columns that still hold client data.' }
    }
}

# A run its checks refused: the check that refused it, and what to do.
function Show-RefusedEnd {
    param($State)
    $unmet = @($State.Checks | Where-Object { $_.Status -ceq 'NOT_MET' -and $_.Needed -ceq 'REQUIRED' })
    $why = ''
    if ($unmet.Count -gt 0) { $why = ' ' + $unmet[0].Title + ': not met.' }
    elseif ($null -ne $State.Refusal -and [string]$State.Refusal.Message -ne '') { $why = ' ' + $State.Refusal.Message }
    Write-Rule 'Red'
    Write-Wrapped '  NOT STARTED   ' ('Nothing was changed.' + $why) 'Red'
    Write-Rule 'Red'
    $first = $true
    foreach ($c in $unmet) {
        if ($c.ToDo -eq '') { continue }
        $label = '           '
        if ($first) { $label = '  Next     ' }
        Write-Wrapped $label $c.ToDo
        $first = $false
    }
    if ($first) { Write-Wrapped '  Next     ' 'report.txt says what the checks found.' }
    Write-Out ('           Then ' + $script:Launcher + ' /dryrun')
}

# A run that failed: how far it got, that the part under way was undone - or
# keeps what its batches committed - and the triggers of OPPAYMENTS enabled
# again, and that a new run resumes.
function Show-FailedEnd {
    param($State, $Fig)
    $results = $State.Results
    $worked = ($Fig.Rows -gt 0 -and -not $State.DryRun)
    Write-Rule 'Red'
    if ($Fig.Rows -eq 0 -and $Fig.PartsDone -eq 0 -and $Fig.PartsFailed -eq 0 -and $Fig.PartsRefused -eq 0) {
        if ($State.Durations.Count -le 2) { Write-Wrapped '  FAILED   ' 'The checks could not run to their end. Nothing was changed.' 'Red' }
        else { Write-Wrapped '  FAILED   ' 'Nothing in OPPAYMENTS was changed.' 'Red' }
    } elseif ($State.DryRun) {
        Write-Wrapped '  FAILED   ' 'The count could not run to its end. Nothing was changed.' 'Red'
    } elseif ($worked -and $Fig.PartsKept -gt 0) {
        Write-Wrapped '  FAILED   ' ((Format-Plural $Fig.Rows 'row') + ' were changed before it failed. The parts before it are complete, and the part under way keeps what its batches committed: a new run finishes it. ' +
                                    (Get-TriggersWords $results)) 'Red'
    } elseif ($worked) {
        Write-Wrapped '  FAILED   ' ((Format-Plural $Fig.Rows 'row') + ' were changed before it failed. Each part is its own transaction: the part under way was undone, the parts before it are complete. ' +
                                    (Get-TriggersWords $results)) 'Red'
    } elseif ($Fig.PartsKept -gt 0) {
        Write-Wrapped '  FAILED   ' ('The part under way keeps what its batches committed: a new run finishes it. ' + (Get-TriggersWords $results)) 'Red'
    } else {
        Write-Wrapped '  FAILED   ' ('Nothing in OPPAYMENTS was changed: the part under way was undone. ' + (Get-TriggersWords $results)) 'Red'
    }
    Write-Rule 'Red'
    $seen = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::Ordinal)
    foreach ($e in $State.Errors) {
        if ($seen.Count -ge 5) { break }
        $text = $e.Replace("`n", ' ')
        if (-not $seen.Add($text)) { continue }
        Write-Wrapped '   - ' $text 'Red'
    }
    if ($Fig.PartsDone -gt 0 -or $Fig.PartsSkipped -gt 0 -or $Fig.PartsKept -gt 0) {
        Write-Out ''
        Show-WorkTable $results $Fig $State.DryRun
    }
    Write-Out ''
    $after = '.'
    if ($Fig.PartsKept -gt 0) { $after = ', after the batches it kept.' }
    Write-Wrapped '  Next     ' ('report.txt has the full output. Once the cause is removed, the same command resumes from the first part not done' + $after)
}

function Show-StoppedEnd {
    param($State, $Fig)
    Write-Rule 'Yellow'
    if ($State.DryRun -or $Fig.Rows -eq 0) {
        Write-Wrapped '  STOPPED   ' 'On request. Nothing was changed.' 'Yellow'
    } else {
        $kept = ''
        if ($Fig.PartsKept -gt 0) { $kept = ', and the part under way keeps what its batches committed: the same command finishes it' }
        Write-Wrapped '  STOPPED   ' ('On request, after ' + (Format-Plural $Fig.Rows 'row') + ' were changed. Every part done is complete' + $kept + '. ' +
                                     (Get-TriggersWords $State.Results)) 'Yellow'
    }
    Write-Rule 'Yellow'
    if (-not $State.DryRun -and ($Fig.PartsDone -gt 0 -or $Fig.PartsKept -gt 0)) {
        Show-WorkTable $State.Results $Fig $false
        Write-Out ''
    }
    $after = ''
    if ($Fig.PartsKept -gt 0) { $after = ', after its last batch' }
    Write-Wrapped '  Next     ' ('the same command resumes from the first part not done' + $after + ': ' + $script:Launcher)
}

# The report in the browser: written in the run folder, said where it is, and
# opened when somebody is at the console (unless /no-open). A report that
# cannot be written or opened never fails the run.
function Show-HtmlReport {
    param($State, $Cli)
    $path = ''
    try {
        $path = Write-HtmlReport $State.Folder
    } catch {
        Write-Log (' report.html was not written: ' + $_.Exception.Message)
        return
    }
    if ($path -eq '') { return }
    $opened = ''
    if (-not $Cli.NoOpen -and -not [Console]::IsInputRedirected -and -not [Console]::IsOutputRedirected) {
        try {
            Start-Process -FilePath $path
            $opened = '  (opened in your browser)'
        } catch {
            $opened = ''
        }
    }
    Write-Out ('  Report   ' + (Format-Folder $path) + $opened)
}
