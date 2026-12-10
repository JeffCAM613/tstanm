# ============================================================================
# EPF Anonymization - report.html of a run
# ============================================================================
# Purpose : Writes report.html in a run folder from the files the run left
#           there: manifest.txt, results.txt (the figures, counts only),
#           report.txt and verify.txt. The verdict in a word, the result in
#           one sentence, the main figures, then the work part by part, the
#           verification, what was left for review, the columns with no rule,
#           the checks, the settings, the duration of each step, what to know
#           and what comes next; folded below, every item of the inventory,
#           what is not in this database, and the full text output. One file
#           with its styles inside: it can be opened, printed and sent as it
#           is. A fork of OP's op/lib/anon_html.ps1: the same report as
#           epf_html.awk on Linux.
#
#           It reads, never re-checks: every figure is one the run or its
#           verification recorded. It holds counts and names of tables and
#           columns only - never a value.
# Usage   : Dot-sourced by epf.ps1, with epf_screen.ps1 (Get-Figures).
#           Write-HtmlReport <run folder> returns the path written, '' when
#           the folder has no manifest.
# Requires: Windows PowerShell 5.1.
# ============================================================================

function ConvertTo-HtmlText {
    param([string]$Text)
    if ($null -eq $Text) { return '' }
    return $Text.Replace('&', '&amp;').Replace('<', '&lt;').Replace('>', '&gt;').Replace('"', '&quot;')
}

function Get-HtmlTable {
    param([string[]]$Head, [object[]]$Rows, [int[]]$Numeric = @(), [string]$Id = '')
    $h = New-Object System.Text.StringBuilder
    $idAttr = ''
    if ($Id -ne '') { $idAttr = ' id="' + $Id + '"' }
    $null = $h.Append('<div class="tw"><table' + $idAttr + '><thead><tr>')
    for ($i = 0; $i -lt $Head.Count; $i++) {
        $cls = ''
        if ($Numeric -contains $i) { $cls = ' class="n"' }
        $null = $h.Append('<th' + $cls + '>' + $Head[$i] + '</th>')
    }
    $null = $h.Append('</tr></thead><tbody>')
    foreach ($row in $Rows) {
        $null = $h.Append('<tr>')
        for ($i = 0; $i -lt $row.Count; $i++) {
            $cls = ''
            if ($Numeric -contains $i) { $cls = ' class="n"' }
            $null = $h.Append('<td' + $cls + '>' + [string]$row[$i] + '</td>')
        }
        $null = $h.Append('</tr>')
    }
    $null = $h.Append('</tbody></table></div>')
    return $h.ToString()
}

function Get-HtmlCard {
    param([string]$Title, [string]$Inner)
    return '<div class="card"><h2>' + $Title + '</h2>' + $Inner + '</div>'
}

function Get-HtmlFolded {
    param([string]$Summary, [string]$Inner)
    return '<div class="card"><details class="more"><summary>' + $Summary + '</summary>' + $Inner + '</details></div>'
}

function Get-HtmlPill {
    param([string]$Class, [string]$Word)
    return '<span class="pill ' + $Class + '">' + $Word + '</span>'
}

function Get-HtmlSt {
    param([string]$Class, [string]$Word)
    return '<span class="st ' + $Class + '">' + $Word + '</span>'
}

function Get-HtmlBar {
    param([string]$Label, [double]$Seconds, [double]$Max)
    $width = 0.6
    if ($Max -gt 0) { $width = [Math]::Max(0.6, [Math]::Min(100.0, 100.0 * $Seconds / $Max)) }
    $w = [string]::Format([Globalization.CultureInfo]::InvariantCulture, '{0:0.0}', $width)
    return '<div class="bar"><span class="bl">' + (ConvertTo-HtmlText $Label) + '</span><span class="track"><span class="fill" style="width:' +
           $w + '%"></span></span><span class="bv">' + (Format-Clock $Seconds) + '</span></div>'
}

# A whole text file, as it is, each line ending with a new line; '' when
# there is none.
function Read-HtmlText {
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) { return '' }
    $text = [System.IO.File]::ReadAllText($Path)
    if ($text -ne '' -and -not $text.EndsWith("`n", [StringComparison]::Ordinal)) { $text = $text + "`n" }
    return $text
}

# A row of the work: the part, its tables, its rows (a dry run: the values it
# would change), its time, and how it ended. A part that stopped or failed
# between two batches keeps what they committed (its rows): a new run
# finishes it.
function Get-HtmlPartRow {
    param($Results, [string]$Key, [bool]$DryRun)
    $p = $Results.Parts[$Key]
    $s = $p.Status
    $rows = Format-Count $p.Rows
    if ($s -ceq 'DONE') {
        $word = Get-HtmlSt 'ok' 'done'
    } elseif ($s -ceq 'SKIPPED') {
        $word = Get-HtmlSt 'skip' ('done by ' + (ConvertTo-HtmlText $p.By))
        $rows = '-'
    } elseif ($s -ceq 'BLOCK') {
        if ($DryRun) { $word = Get-HtmlSt 'bad' 'would refuse' } else { $word = Get-HtmlSt 'bad' 'refused' }
    } elseif ($p.Kept -and -not $DryRun) {
        if ($s -ceq 'STOPPED') { $word = Get-HtmlSt 'warn' 'stopped, its batches kept' } else { $word = Get-HtmlSt 'bad' 'failed, its batches kept' }
    } elseif ($s -ceq 'ERROR' -or $s -ceq 'BEGUN') {
        if ($DryRun) { $word = Get-HtmlSt 'bad' 'failed' } else { $word = Get-HtmlSt 'bad' 'failed, undone' }
    } elseif ($s -ceq 'STOPPED') {
        $word = Get-HtmlSt 'warn' 'stopped'
    } else {
        $word = Get-HtmlSt 'skip' 'not run'
        $rows = '-'
    }
    if (-not $DryRun -and $s -cne 'DONE' -and -not ($p.Kept -and $s -cne 'BEGUN')) { $rows = '-' }
    if (($s -ceq 'BLOCK' -or $s -ceq 'STOPPED' -or $s -ceq 'ERROR') -and $p.Msg -ne '') { $word = $word + ' <span class="muted">' + (ConvertTo-HtmlText $p.Msg) + '</span>' }
    $row = @((ConvertTo-HtmlText $script:PartNames[$Key]), (Format-Count $p.Tables), $rows)
    if (-not $DryRun) {
        $time = '-'
        if ($s -ceq 'DONE' -or $s -ceq 'BLOCK' -or $s -ceq 'STOPPED' -or $s -ceq 'ERROR') { $time = Format-Clock ($p.Ms / 1000) }
        $row += $time
    }
    $row += $word
    return ,$row
}

# What the verification said of each column (table.column, in lower case):
# the worst of its checks, a check on one column being named after it.
function Get-HtmlColumnChecks {
    param($Results)
    $rank = @{ 'FAIL' = 5; 'REVIEW' = 4; 'DISABLED' = 3; 'WARN' = 2; 'PASS' = 1; 'SKIP' = 0; 'INFO' = 0 }
    $worst = @{}
    $ranks = @{}
    foreach ($v in $Results.Verify) {
        $check = ($v.Check -replace ' .*$', '').ToLowerInvariant()
        if ($check -cnotmatch '^[a-z0-9_$#]+[.][a-z0-9_$#]+$') { continue }
        $status = $v.Status.ToUpperInvariant()
        $r = 0
        if ($rank.ContainsKey($status)) { $r = $rank[$status] }
        if (-not $ranks.ContainsKey($check) -or $r -gt $ranks[$check]) {
            $ranks[$check] = $r
            $worst[$check] = $status
        }
    }
    return $worst
}

function Get-HtmlItemCheck {
    param($Item, [hashtable]$Checks)
    $c = ($Item.Table + '.' + $Item.Column).ToLowerInvariant()
    if (-not $Checks.ContainsKey($c)) { return (Get-HtmlSt 'skip' '-') }
    switch -CaseSensitive ($Checks[$c]) {
        'PASS'     { return (Get-HtmlSt 'ok' 'pass') }
        'FAIL'     { return (Get-HtmlSt 'bad' 'fail') }
        'REVIEW'   { return (Get-HtmlSt 'warn' 'review') }
        'DISABLED' { return (Get-HtmlSt 'skip' 'kept') }
        'WARN'     { return (Get-HtmlSt 'warn' 'note') }
    }
    return (Get-HtmlSt 'skip' '-')
}

function Write-HtmlReport {
    param([string]$Folder)
    $launcher = 'epf\run_epf_anonymization.bat'
    $option = '/'
    $configText = 'config\anonymization_epf.ini'
    $inventoryText = 'config\inventory_epf.csv'
    $manifestPath = Join-Path $Folder 'manifest.txt'
    if (-not (Test-Path -LiteralPath $manifestPath)) { return '' }
    $m = @{}
    $steps = New-Object 'System.Collections.Generic.List[object]'
    foreach ($line in [System.IO.File]::ReadAllLines($manifestPath)) {
        $eq = $line.IndexOf('=')
        if ($eq -le 0) { continue }
        $key = $line.Substring(0, $eq).ToLowerInvariant()
        $value = $line.Substring($eq + 1)
        $m[$key] = $value
        # step.<KEY>=<status>|<seconds>
        if ($key -cmatch '^step\.[a-z]+$' -and $value -cmatch '^([^|]*)\|([0-9]+)$') {
            $steps.Add([pscustomobject]@{ Key = $key.Substring(5).ToUpperInvariant(); Status = $Matches[1]; Seconds = [double]$Matches[2] })
        }
    }
    foreach ($k in @('mode', 'status', 'verdict', 'exit_code', 'run', 'verify_command', 'mask_transaction_bank_details', 'tablespace_data',
                     'tablespace_index', 'connect', 'tune', 'epf_custom_inventory', 'inventory_site', 'tool_version', 'database')) {
        if (-not $m.ContainsKey($k)) { $m[$k] = '' }
    }
    $resultsPath = Join-Path $Folder 'results.txt'
    $lines = @()
    if (Test-Path -LiteralPath $resultsPath) { $lines = @([System.IO.File]::ReadAllLines($resultsPath)) }
    $r = ConvertFrom-Results $lines
    $fig = Get-Figures $r
    $columnChecks = Get-HtmlColumnChecks $r
    $reportText = Read-HtmlText (Join-Path $Folder 'report.txt')
    $verifyText = Read-HtmlText (Join-Path $Folder 'verify.txt')

    $dry = ($m['mode'] -ceq 'DRYRUN')
    $status = [string]$m['status']
    $verdict = [string]$m['verdict']
    $exitCode = [string]$m['exit_code']
    $run = [string]$m['run']
    $verifyCmd = [string]$m['verify_command']
    # The site inventory, in config\: where a rule of this site goes.
    $siteText = 'config\inventory_epf_custom.csv'
    if ([string]$m['epf_custom_inventory'] -ne '') { $siteText = 'config\' + [string]$m['epf_custom_inventory'] }
    $kind = 'run'
    if ($dry) { $kind = 'dry run' }
    $when = ''
    if ($null -ne $r.Run) {
        $when = (ConvertTo-HtmlText $r.Run.Started) + ' to ' + (ConvertTo-HtmlText ($r.Run.Finished -replace '^[0-9]{4}-[0-9]{2}-[0-9]{2} ', '')) +
                '<br>' + (Format-Clock $r.Run.Seconds)
    }
    $workSeconds = 0.0
    foreach ($s in $steps) { if ($s.Key -cne 'READY') { $workSeconds += $s.Seconds } }
    $worked = ($fig.Rows -gt 0 -and -not $dry)
    $partCount = $script:PartKeys.Count

    # The verdict in a word, the result in a sentence, the main figures.
    $class = 'ok'
    $badge = 'Done'
    $lead = ''
    $tiles = New-Object 'System.Collections.Generic.List[object]'
    if ($status -ceq 'REFUSED') {
        $class = 'bad'; $badge = 'Not started'
        $titles = @($r.Checks | Where-Object { $_.Status -ceq 'NOT_MET' -and $_.Needed -ceq 'REQUIRED' } | ForEach-Object { $_.Title.ToLowerInvariant() })
        $what = 'The checks refused this run.'
        if ($titles.Count -gt 0) { $what = 'The checks refused this run: ' + ($titles -join ', ') + ', not met.' }
        $lead = '<strong>' + (ConvertTo-HtmlText $what) + '</strong> Nothing was changed. Exit code 1.'
        $tiles.Add(@('0', 'rows changed'))
    } elseif ($status -ceq 'CANCELLED') {
        $class = 'warn'; $badge = 'Not started'
        $lead = '<strong>The run was not confirmed.</strong> Nothing was changed. Exit code 1.'
    } elseif ($status -ceq 'FAILED') {
        $class = 'bad'; $badge = 'Failed'
        if ($worked -and $fig.PartsKept -gt 0) {
            $lead = '<strong>The run failed after ' + (Format-Count $fig.Rows) + ' rows were changed.</strong> The parts before it are complete, and the part under way keeps what its batches committed. ' +
                    (ConvertTo-HtmlText (Get-TriggersWords $r)) + ' A new run resumes from the first part not done, after the batches it kept. Exit code 1.'
        } elseif ($worked) {
            $lead = '<strong>The run failed after ' + (Format-Count $fig.Rows) + ' rows were changed.</strong> Each part is its own transaction: the part under way was undone, the parts before it are complete. ' +
                    (ConvertTo-HtmlText (Get-TriggersWords $r)) + ' A new run resumes from the first part not done. Exit code 1.'
        } elseif (-not $dry -and $fig.PartsKept -gt 0) {
            $lead = '<strong>The run failed.</strong> The part under way keeps what its batches committed. ' +
                    (ConvertTo-HtmlText (Get-TriggersWords $r)) + ' A new run resumes from the first part not done, after the batches it kept. Exit code 1.'
        } elseif ($dry) {
            $lead = '<strong>The dry run failed.</strong> Nothing was changed. Exit code 1.'
        } else {
            $lead = '<strong>The run failed.</strong> Nothing in OPPAYMENTS was changed. Exit code 1.'
        }
    } elseif ($status -ceq 'STOPPED') {
        $class = 'warn'; $badge = 'Stopped'
        if ($worked) {
            $kept = ''; $after = ''
            if ($fig.PartsKept -gt 0) { $kept = ', and the part under way keeps what its batches committed'; $after = ', after its last batch' }
            $lead = '<strong>Stopped on request, after ' + (Format-Count $fig.Rows) + ' rows were changed.</strong> Every part done is complete' + $kept + '. ' +
                    (ConvertTo-HtmlText (Get-TriggersWords $r)) + ' A new run resumes from the first part not done' + $after + '. Exit code 5.'
        } else {
            $lead = '<strong>Stopped on request.</strong> Nothing was changed. Exit code 5.'
        }
    } elseif ($dry) {
        $badge = 'Dry run'
        if ($fig.PartsSkipped -eq $partCount) {
            $lead = '<strong>Every part was done by an earlier run on this database (' + (ConvertTo-HtmlText $fig.SkippedBy) + '): a run would change nothing.</strong> '
        } else {
            $lead = '<strong>A run would change ' + (Format-Count $fig.Rows) + ' values in ' + (Format-Count $fig.Tables) + ' tables.</strong> '
        }
        if ($fig.Expected -ceq 'REVIEW REQUIRED') { $lead = $lead + 'It would end REVIEW REQUIRED: ' + (ConvertTo-HtmlText (Get-ReviewWhy $r $fig $true)) + '. ' }
        elseif ($fig.Expected -ceq 'INCOMPLETE') { $lead = $lead + 'It would end INCOMPLETE: ' + (ConvertTo-HtmlText ($fig.Off -join ', ')) + ' would be kept, as asked. ' }
        else { $lead = $lead + 'Its verification would be expected to PASS. ' }
        $lead = $lead + 'Nothing was changed.'
        $tiles.Add(@((Format-Count $fig.Rows), 'values a run would change'))
    } else {
        $class = 'bad'
        if ($verdict -ceq 'PASS') { $class = 'ok' }
        elseif ($verdict -ceq 'REVIEW REQUIRED' -or $verdict -ceq 'INCOMPLETE') { $class = 'warn' }
        $badge = 'Done, not verified'
        if ($verdict -ceq 'PASS') { $badge = 'Done, PASS' }
        elseif ($verdict -ceq 'REVIEW REQUIRED') { $badge = 'Done, review required' }
        elseif ($verdict -ceq 'INCOMPLETE') { $badge = 'Done, incomplete' }
        elseif ($verdict -ceq 'FAIL') { $badge = 'Done, FAIL' }
        $lead = '<strong>' + (Format-Count $fig.Rows) + ' rows changed in ' + (Format-Clock $workSeconds) + '.</strong> Verification: ' +
                (ConvertTo-HtmlText $verdict) + '. '
        $why = Get-ReviewWhy $r $fig $false
        if ($verdict -ceq 'REVIEW REQUIRED' -and $why -ne '') {
            $lead = $lead + (ConvertTo-HtmlText ($why.Substring(0, 1).ToUpperInvariant() + $why.Substring(1))) + '. '
        } elseif ($verdict -ceq 'INCOMPLETE') {
            $lead = $lead + 'Kept, as asked: ' + (ConvertTo-HtmlText ($fig.Off -join ', ')) + '. '
        } elseif ($verdict -ceq 'FAIL') {
            $lead = $lead + 'Client data is still present where it should have been replaced, or a hash is stale. '
        } elseif ($verdict -ceq 'NOT VERIFIED') {
            $lead = $lead + 'The verification could not run. '
        }
        $lead = $lead + 'Exit code ' + $exitCode + '.'
        $tiles.Add(@((Format-Count $fig.Rows), 'rows changed'))
    }
    if (-not $dry -and $status -cne 'REFUSED' -and $status -cne 'CANCELLED') {
        $cap = 'parts done'
        if ($fig.PartsSkipped -gt 0) { $cap = 'parts done, ' + $fig.PartsSkipped + ' by an earlier run' }
        $tiles.Add(@(([string]($fig.PartsDone + $fig.PartsSkipped) + ' of ' + $partCount), $cap))
    }
    if ($fig.ReviewRows -gt 0) { $tiles.Add(@((Format-Count $fig.ReviewRows), 'values left for review')) }
    if ($r.UncCount -gt 0) { $tiles.Add(@((Format-Count $r.UncCount), 'text columns with no rule')) }
    if (-not $dry -and $status -ceq 'COMPLETED') {
        $tiles.Add(@([string]$fig.VFailed, 'checks failed'))
        $tiles.Add(@((Format-Clock $workSeconds), 'duration of the work'))
    }
    if ($fig.NotHere -gt 0) { $tiles.Add(@((Format-Count $fig.NotHere), 'inventory items not in this database')) }

    $cards = New-Object 'System.Collections.Generic.List[string]'

    # What stopped a refused run.
    if ($status -ceq 'REFUSED') {
        $inner = ''
        foreach ($c in @($r.Checks | Where-Object { $_.Status -ceq 'NOT_MET' })) {
            $inner = $inner + '<div class="stop"><div><strong>' + (ConvertTo-HtmlText $c.Title) + '</strong> &middot; ' + $c.Needed.ToLowerInvariant() +
                     ' &middot; not met</div><div>' + (ConvertTo-HtmlText $c.Measure) + '</div>'
            if ($c.Happens -ne '') { $inner = $inner + '<div><strong>What happens:</strong> ' + (ConvertTo-HtmlText $c.Happens) + '</div>' }
            if ($c.ToDo -ne '') { $inner = $inner + '<div><strong>What to do:</strong> ' + (ConvertTo-HtmlText $c.ToDo) + '</div>' }
            $inner = $inner + '</div>'
        }
        if ($inner -ne '') { $cards.Add((Get-HtmlCard 'What stopped it' $inner)) }
    }

    # The work, part by part: done, or to do.
    if ($status -cne 'REFUSED' -and $status -cne 'CANCELLED' -and $fig.PartsNotRun -lt $partCount) {
        if ($dry) {
            $head = @('What', 'Tables', 'Values to change', 'How it ended')
            $numeric = @(1, 2)
        } else {
            $head = @('What', 'Tables', 'Rows changed', 'Time', 'How it ended')
            $numeric = @(1, 2, 3)
        }
        $rows = @()
        foreach ($k in $script:PartKeys) { $rows += ,(Get-HtmlPartRow $r $k $dry) }
        if ($fig.ReviewRows -gt 0) {
            $row = @(('Left for review (' + (Format-Plural $fig.ReviewColumns 'column') + ')'), '-', (Format-Count $fig.ReviewRows))
            if (-not $dry) { $row += '-' }
            $row += (Get-HtmlSt 'warn' 'as they are')
            $rows += ,$row
        }
        $title = 'What was done'
        $note = 'Each part is one transaction, done whole or undone; a big table is changed in batches, each committed, and a part that stopped or failed between two keeps them: a new run finishes it. Tables: those of the inventory in this database that the part works on. A part an earlier run completed on this database is skipped.'
        if ($dry) {
            $title = 'What a run would change'
            $note = 'Values: what the count of each part found; a run changes the same unless the data changes in between. Tables: those of the inventory in this database that the part works on.'
        } elseif ($status -cne 'COMPLETED') {
            $title = 'What was done before the run ended'
        }
        $cards.Add((Get-HtmlCard $title ((Get-HtmlTable $head $rows $numeric) + '<div class="muted">' + $note + '</div>')))
    }

    # The verification.
    if (-not $dry -and $r.Verify.Count -gt 0) {
        $li = New-Object System.Text.StringBuilder
        foreach ($p in (Get-VerifyParts $r)) {
            $pill = Get-HtmlPill 'ok' 'Pass'
            if ($p.Part -cne 'SETTINGS' -and $p.Checked -eq 0 -and $p.Off -gt 0) { $pill = Get-HtmlPill 'warn' 'Kept' }
            $text = (Format-Count $p.Checked) + ' checked'
            if ($p.Part -ceq 'SETTINGS') {
                if ($p.Off -gt 0) { $pill = Get-HtmlPill 'warn' 'Kept'; $text = 'kept for troubleshooting, as asked' }
                else { $text = 'anonymized' }
            } elseif ($p.Failed -gt 0) {
                $pill = Get-HtmlPill 'bad' 'Fail'; $text = $text + '; ' + $p.Failed + ' failed'
            } elseif ($p.Review -gt 0) {
                $pill = Get-HtmlPill 'warn' 'Review'; $text = $text + '; ' + $p.Review + ' hold values left for review'
            }
            if ($p.Part -cne 'SETTINGS' -and $p.Off -gt 0) { $text = $text + '; ' + $p.Off + ' kept as they are' }
            if ($p.Skipped -gt 0) { $text = $text + '; ' + $p.Skipped + ' not in this database' }
            $null = $li.Append('<li>' + $pill + ' <strong>' + $p.Name + '</strong> <span class="muted">' + (ConvertTo-HtmlText $text) + '</span></li>')
        }
        $n = 0
        foreach ($v in $r.Verify) {
            if ($n -ge 40) { break }
            if ($v.Status -cne 'FAIL' -and $v.Status -cne 'WARN' -and $v.Status -cne 'REVIEW') { continue }
            $n++
            $pill = Get-HtmlPill 'bad' 'Fail'
            if ($v.Status -ceq 'WARN') { $pill = Get-HtmlPill 'warn' 'Note' }
            elseif ($v.Status -ceq 'REVIEW') { $pill = Get-HtmlPill 'warn' 'Review' }
            $null = $li.Append('<li>' + $pill + ' <code>' + (ConvertTo-HtmlText $v.Check) + '</code> <span class="muted">' + (ConvertTo-HtmlText $v.Detail) + '</span></li>')
        }
        $result = '<div><strong>Result: ' + (ConvertTo-HtmlText $verdict) + ', exit code ' + $exitCode + '.</strong> <span class="muted">PASS needs no original left where the inventory covers, the bank details anonymized, nothing left for review and a rule for every text column.</span></div>'
        $cards.Add((Get-HtmlCard 'Verification' ('<ul class="cmp">' + $li.ToString() + '</ul>' + $result)))
    }

    # What was left for review.
    if ($fig.Review.Count -gt 0) {
        $rows = @()
        foreach ($s in $fig.Review) { $rows += ,@(('<code>' + (ConvertTo-HtmlText $s.Object) + '</code>'), (Format-Count $s.Rows), (ConvertTo-HtmlText $s.Message)) }
        $text = 'A run would leave ' + (Format-Count $fig.ReviewRows) + ' values in ' + $fig.ReviewColumns + ' columns as they are: their rule is REVIEW, their role is not settled. Its verification would say REVIEW REQUIRED (exit code 3) while they remain.'
        if (-not $dry) { $text = (Format-Count $fig.ReviewRows) + ' values in ' + $fig.ReviewColumns + ' columns were left as they were, on purpose: their rule is REVIEW, their role is not settled. The verification says REVIEW REQUIRED (exit code 3) while they remain.' }
        $cards.Add((Get-HtmlCard 'Left for review' ('<div>' + $text + '</div>' + (Get-HtmlTable @('Column', 'Values', 'Why') $rows @(1)))))
    }

    # The columns with no rule.
    if ($r.UncCount -gt 0) {
        $rows = @()
        foreach ($u in $r.Unclassified) { $rows += ,@(('<code>' + (ConvertTo-HtmlText ($u.Table + '.' + $u.Column)) + '</code>'), (ConvertTo-HtmlText $u.Type.ToLowerInvariant())) }
        $inner = Get-HtmlTable @('Column', 'Type') $rows
        if ($r.UncCount -gt $r.Unclassified.Count) {
            $inner = $inner + '<div class="muted">The first ' + $r.Unclassified.Count + ' are listed; ' + (Format-Count ($r.UncCount - $r.Unclassified.Count)) + ' more are not.</div>'
        }
        $is = 'are'; $it = 'them'; $there = 'they are'
        if ($r.UncCount -eq 1) { $is = 'is'; $it = 'it'; $there = 'it is' }
        $text = (Format-Plural $r.UncCount 'text column') + ' of OPPAYMENTS ' + $is + ' in no row of ' + $inventoryText +
                ': nothing anonymizes ' + $it + '. Give each its rule there - KEEP when it holds no client data. ' +
                'The verification says REVIEW REQUIRED (exit code 3) while ' + $there + ' there.'
        $cards.Add((Get-HtmlCard 'Columns with no rule' ('<div>' + (ConvertTo-HtmlText $text) + '</div>' + $inner)))
    }

    # How to settle what the verification left for review (0.9.4): for each
    # check, a query that lists its values and the lines of the site inventory.
    if (-not $dry -and $r.Fixes.Count -gt 0) {
        $inner = New-Object System.Text.StringBuilder
        $null = $inner.Append('<div>' + (ConvertTo-HtmlText ('Settling them is your call, once you have looked at the values: a KEEP row when they hold no client data, ' +
                              'a CODE row when they are party or account codes, replaced as OP replaced them. For each check below:')) + '</div>' +
                              '<ul class="plain"><li>' + (ConvertTo-HtmlText 'Run its query as SYS on the database''s machine. It shows client data: keep what it returns there.') + '</li>' +
                              '<li>Put its lines in <code>' + (ConvertTo-HtmlText $siteText) + '</code>' + (ConvertTo-HtmlText (' (create the file if there is none), and remove the # of the ' +
                              'line you choose. A site row replaces every shipped row of its column: the lines repeat those that stay.')) + '</li>' +
                              '<li>Run EPF again on this copy, a dry run first: <code>' + $launcher + ' ' + $option + 'dryrun</code>, then <code>' + $launcher + '</code>. ' +
                              (ConvertTo-HtmlText 'It does again the parts the new rows change, and verifies again.') + '</li></ul>')
        foreach ($fx in $r.Fixes) {
            $null = $inner.Append('<h3><code>' + (ConvertTo-HtmlText $fx.Check) + '</code></h3>')
            if ($fx.Query -ne '') { $null = $inner.Append('<div class="q"><button type="button">Copy</button><pre>' + (ConvertTo-HtmlText $fx.Query) + '</pre></div>') }
            if ($fx.Rows -ne '') { $null = $inner.Append('<div class="q"><button type="button">Copy</button><pre>' + (ConvertTo-HtmlText $fx.Rows) + '</pre></div>') }
        }
        $cards.Add((Get-HtmlCard 'To settle what was left for review' $inner.ToString()))
    }

    # The checks.
    if ($r.Checks.Count -gt 0) {
        $li = New-Object System.Text.StringBuilder
        foreach ($c in $r.Checks) {
            $pill = Get-HtmlPill 'ok' 'Met'
            if ($c.Status -ceq 'NOT_MET' -and $c.Needed -ceq 'REQUIRED') { $pill = Get-HtmlPill 'bad' 'Not met' }
            elseif ($c.Status -ceq 'NOT_MET') { $pill = Get-HtmlPill 'warn' 'Not met' }
            elseif ($c.Status -ceq 'NOTE' -and $c.Needed -ceq 'OPTIONAL') { $pill = Get-HtmlPill 'warn' 'Not here' }
            elseif ($c.Status -ceq 'NOTE') { $pill = Get-HtmlPill 'skip' 'Info' }
            elseif ($c.Needed -ceq 'INFO') { $pill = Get-HtmlPill 'skip' 'None' }
            $null = $li.Append('<li>' + $pill + ' <strong>' + (ConvertTo-HtmlText $c.Title) + '</strong> <span class="muted">' + $c.Needed.ToLowerInvariant() +
                               ' &middot; ' + (ConvertTo-HtmlText $c.Measure) + '</span></li>')
        }
        $cards.Add((Get-HtmlCard 'Checks' ('<ul class="cmp">' + $li.ToString() + '</ul><div class="muted">Made before anything is changed. A required check that is not met stops the run there, before the question to start it.</div>')))
    }

    # The settings.
    $bankWord = 'anonymized'
    if ($m['mask_transaction_bank_details'].ToUpperInvariant() -ceq 'N') { $bankWord = '<strong>kept for troubleshooting</strong>' }
    $tbs = $m['tablespace_data']
    if ($m['tablespace_index'] -ne '' -and $m['tablespace_index'] -cne $tbs) { $tbs = $tbs + ', indexes ' + $m['tablespace_index'] }
    $rows = @()
    $rows += ,@('Bank details of the payments', $bankWord)
    $rows += ,@('Database', (ConvertTo-HtmlText $m['connect']))
    if ($tbs -ne '') { $rows += ,@('Tablespace of ANON_META', (ConvertTo-HtmlText $tbs)) }
    if (-not $dry) {
        $tune = 'made ready: the redo four groups of 1 GB at least (they stay), the undo kept 60 s while the run works (put back at its end)'
        if ($m['tune'] -ceq 'n') { $tune = 'left as they are (' + $option + 'no-tune)' }
        $rows += ,@('Redo and undo', (ConvertTo-HtmlText $tune))
        if ([string]$m['batch_size'] -ne '') {
            $size = 'sized as they go'
            if ($m['batch_size'] -cne 'auto') { $size = (Format-Count (ConvertTo-Number $m['batch_size'])) + ' rows each' }
            $rows += ,@('Batches', (ConvertTo-HtmlText ($size + ', for tables of ' + (Format-Count (ConvertTo-Number $m['batch_min_rows'])) +
                                                        ' rows or more (BATCH_SIZE, BATCH_MIN_ROWS)')))
        }
    }
    $rows += ,@('Site inventory', ((ConvertTo-HtmlText $m['epf_custom_inventory']) + ' (' + (ConvertTo-HtmlText $m['inventory_site']) + ' items)'))
    $cards.Add((Get-HtmlCard 'Settings' ((Get-HtmlTable @('Setting', 'Value') $rows) + '<div class="muted">From ' + $configText + ' and the command line.</div>')))

    # The duration of each step, and of each part.
    $names = @{ 'READY' = 'Getting ready'; 'CHECK' = 'Checking and planning'; 'TUNE' = 'Making the database ready'; 'COUNT' = 'Counting';
                'APPLY' = 'Anonymizing'; 'VERIFY' = 'Verifying' }
    $bars = @()
    foreach ($s in $steps) {
        if ($s.Key -ceq 'COUNT' -or $s.Key -ceq 'APPLY') {
            foreach ($k in $script:PartKeys) {
                $p = $r.Parts[$k]
                if ($p.Status -cne 'DONE' -and $p.Status -cne 'BLOCK' -and $p.Status -cne 'STOPPED' -and $p.Status -cne 'ERROR') { continue }
                $label = $script:PartNames[$k]
                if ($s.Key -ceq 'COUNT') { $label = 'Counting: ' + (ConvertTo-LowerFirst $label) }
                $bars += ,@($label, ($p.Ms / 1000))
            }
            continue
        }
        $label = ''
        if ($names.ContainsKey($s.Key)) { $label = $names[$s.Key] }
        if ($s.Status -cne 'DONE') { $label = $label + ' (' + $s.Status.ToLowerInvariant() + ')' }
        $bars += ,@($label, $s.Seconds)
    }
    if ($bars.Count -gt 0) {
        $max = 0.0
        foreach ($b in $bars) { $max = [Math]::Max($max, [double]$b[1]) }
        $inner = ''
        foreach ($b in $bars) { $inner = $inner + (Get-HtmlBar $b[0] $b[1] $max) }
        $note = 'The time of each part is the time of its work: its transaction, or its batches. The wait for YES is not counted.'
        if ($dry) { $note = 'The time of each part is the time of its count.' }
        $cards.Add((Get-HtmlCard 'Duration by step' ($inner + '<div class="muted">' + (ConvertTo-HtmlText $note) + '</div>')))
    }

    # What to know, and what comes next.
    $good = Get-GoodToKnow $r $fig $dry
    if ($good.Count -gt 0) {
        $cards.Add((Get-HtmlCard 'Good to know' ('<ul class="plain">' + (($good | ForEach-Object { '<li>' + (ConvertTo-HtmlText $_) + '</li>' }) -join '') + '</ul>')))
    }
    $next = @()
    if ($status -ceq 'REFUSED') {
        foreach ($c in @($r.Checks | Where-Object { $_.Status -ceq 'NOT_MET' -and $_.ToDo -ne '' })) { $next += (ConvertTo-HtmlText $c.ToDo) }
        $next += ('Then a dry run: <code>' + $launcher + ' ' + $option + 'dryrun</code>.')
    } elseif ($status -ceq 'CANCELLED') {
        $next += ('<code>' + $launcher + '</code> asks again, after the same checks.')
    } elseif ($status -ceq 'FAILED') {
        $after = '.'
        if ($fig.PartsKept -gt 0) { $after = ', after the batches it kept.' }
        $next += ('report.txt (below) has the full output. Once the cause is removed, the same command resumes from the first part not done' + $after)
    } elseif ($status -ceq 'STOPPED') {
        $after = ''
        if ($fig.PartsKept -gt 0) { $after = ', after its last batch' }
        $next += ('The same command resumes from the first part not done' + $after + ': <code>' + $launcher + '</code>.')
    } elseif ($dry) {
        $next += ('The run itself: <code>' + $launcher + '</code>. It checks again, shows what it will change, then asks for YES.')
    } elseif ($verdict -ceq 'PASS') {
        $next += 'Keep this folder with the copy: report.html, verify.txt and manifest.txt say what was done to it.'
    } elseif ($verdict -ceq 'REVIEW REQUIRED') {
        if ($r.Fixes.Count -gt 0) {
            $next += ('If your assessment says so, settle what was left for review: the card above gives, for each check, ' +
                      'a query that lists its values and the lines for <code>' + (ConvertTo-HtmlText $siteText) + '</code>. Then run EPF again on this copy.')
        } else {
            $next += ('Decide on what was left for review and on the columns with no rule (above), and give each its rule in <code>' +
                      (ConvertTo-HtmlText $siteText) + '</code>: KEEP when it holds no client data. Then run EPF again on this copy.')
        }
        if ($verifyCmd -ne '') { $next += ('To verify this copy again: <code>' + (ConvertTo-HtmlText $verifyCmd) + '</code>') }
        $next += 'Keep this folder with the copy: report.html, verify.txt and manifest.txt say what was done to it.'
    } elseif ($verdict -ceq 'INCOMPLETE') {
        $next += ('To complete it, run again and answer Y for the bank details of the payments (<code>' + $launcher + ' ' + $option +
                  'bank y</code>): the parts that depend on them are done again, the others are skipped.')
    } elseif ($verdict -ceq 'NOT VERIFIED') {
        if ($verifyCmd -ne '') { $next += ('Verify it before handing it over: <code>' + (ConvertTo-HtmlText $verifyCmd) + '</code>') }
        else { $next += 'Verify it before handing it over.' }
    } else {
        $next += 'Do not hand over this copy: the verification names the columns that still hold client data.'
    }
    $cards.Add((Get-HtmlCard 'Next' ('<ul class="plain">' + (($next | ForEach-Object { '<li>' + $_ + '</li>' }) -join '') + '</ul>')))

    # Folded: every item, what is not here, the text outputs.
    $here = @($r.Items | Where-Object { $_.State -ceq 'HERE' })
    if ($here.Count -gt 0) {
        $head = @('#', 'Column', 'Rule', 'Category', 'Source', 'Part')
        $checked = (-not $dry -and $r.Verify.Count -gt 0)
        if ($checked) { $head += 'Verification' }
        $rows = @()
        foreach ($i in $here) {
            $part = '<span class="muted">-</span>'
            if ($script:PartKeys -ccontains $i.Part) { $part = ConvertTo-HtmlText $script:PartNames[$i.Part] }
            elseif ($i.Rule -ceq 'KEEP') { $part = '<span class="muted">kept as it is</span>' }
            $row = @([string]$i.Seq, ('<code>' + (ConvertTo-HtmlText ($i.Table + '.' + $i.Column)) + '</code>'), (ConvertTo-HtmlText $i.Rule.ToLowerInvariant()),
                     (ConvertTo-HtmlText $i.Category.ToLowerInvariant()), (ConvertTo-HtmlText $i.Source.ToLowerInvariant()), $part)
            if ($checked) { $row += (Get-HtmlItemCheck $i $columnChecks) }
            $rows += ,$row
        }
        $inner = '<label class="muted" for="filter">Filter by table, column or word</label>' +
                 '<input id="filter" class="filter" type="search" placeholder="payment, null_out, references...">' +
                 '<div class="muted"><span id="shown">' + $here.Count + '</span> shown. A column with the rule KEEP holds no client data: it is kept as it is.</div>' +
                 (Get-HtmlTable $head $rows @(0) 'cols')
        $cards.Add((Get-HtmlFolded ('Every item of the inventory in this database (' + $here.Count + ')') $inner))
    }
    $absent = @($r.Items | Where-Object { $_.State -cne 'HERE' })
    if ($absent.Count -gt 0) {
        $order = New-Object 'System.Collections.Generic.List[string]'
        $count = @{}
        $whyOf = @{}
        foreach ($i in $absent) {
            $key = $i.Table
            $why = 'table not in this database'
            if ($i.State -ceq 'NO_COLUMN') { $key = $i.Table + '.' + $i.Column; $why = 'column not in this database' }
            $lower = $key.ToLowerInvariant()
            if (-not $count.ContainsKey($lower)) { $order.Add($key); $count[$lower] = 0; $whyOf[$lower] = $why }
            $count[$lower]++
        }
        # The names in the order Windows sorts them: a byte order in which _
        # comes before the digits, as epf_html.awk sorts them.
        $sorted = $order.ToArray()
        $sortKeys = [string[]]@($sorted | ForEach-Object { $_.Replace('_', '/') })
        [Array]::Sort($sortKeys, $sorted, [StringComparer]::Ordinal)
        $rows = @()
        foreach ($k in $sorted) {
            $rows += ,@(('<code>' + (ConvertTo-HtmlText $k) + '</code>'), [string]$count[$k.ToLowerInvariant()], $whyOf[$k.ToLowerInvariant()])
        }
        $inner = '<div class="muted">' + $fig.TablesNotHere + ' tables and ' + $fig.ColumnsNotHere + ' columns of the inventory. Skipped: a module this database does not have is the usual reason.</div>' +
                 (Get-HtmlTable @('Table or column', 'Items', 'Why') $rows @(1))
        $cards.Add((Get-HtmlFolded ('Not in this database (' + $absent.Count + ' items)') $inner))
    }
    if ($verifyText -ne '') { $cards.Add((Get-HtmlFolded 'Verification output (verify.txt)' ('<pre>' + (ConvertTo-HtmlText $verifyText) + '</pre>'))) }
    if ($reportText -ne '') { $cards.Add((Get-HtmlFolded 'Full text report (report.txt)' ('<pre>' + (ConvertTo-HtmlText $reportText) + '</pre>'))) }

    $css = @'
:root{--bg:#f4f6f9;--card:#fff;--fg:#182131;--muted:#5a6577;--line:#d9dfe8;--accent:#2c5aa0;--ok:#1d7444;--oks:#e2f2e8;--warn:#8f5b00;--warns:#faefd9;--bad:#b42318;--bads:#fbe7e5;--track:#e6eaf0;--code:#eef1f6;color-scheme:light}
@media (prefers-color-scheme:dark){:root:not([data-theme="light"]){--bg:#0e131a;--card:#151c26;--fg:#e3e8ef;--muted:#98a3b5;--line:#273245;--accent:#8aaee8;--ok:#63cc90;--oks:#13301f;--warn:#e8b85e;--warns:#33270f;--bad:#f3897e;--bads:#3a1916;--track:#232c3b;--code:#1b2431;color-scheme:dark}}
:root[data-theme="dark"]{--bg:#0e131a;--card:#151c26;--fg:#e3e8ef;--muted:#98a3b5;--line:#273245;--accent:#8aaee8;--ok:#63cc90;--oks:#13301f;--warn:#e8b85e;--warns:#33270f;--bad:#f3897e;--bads:#3a1916;--track:#232c3b;--code:#1b2431;color-scheme:dark}
*{box-sizing:border-box}body{margin:0;background:var(--bg);color:var(--fg);font:16px/1.55 "Segoe UI",system-ui,-apple-system,sans-serif}
.wrap{max-width:1000px;margin:0 auto;padding:28px 20px 60px;display:grid;gap:18px}
.head{display:flex;justify-content:space-between;gap:16px;flex-wrap:wrap;align-items:flex-end}
.kicker{font-size:.8rem;color:var(--muted);letter-spacing:.05em;text-transform:uppercase}h1{margin:0;font-size:1.7rem}
.when{color:var(--muted);text-align:right;font-size:.92rem}
.verdict{display:flex;gap:14px;align-items:center;border-radius:12px;padding:16px 18px}
.verdict.ok{background:var(--oks)}.verdict.warn{background:var(--warns)}.verdict.bad{background:var(--bads)}
.badge{flex:none;color:var(--card);font-weight:800;border-radius:999px;padding:4px 16px}
.ok .badge{background:var(--ok)}.warn .badge{background:var(--warn)}.bad .badge{background:var(--bad)}
.tiles{display:grid;grid-template-columns:repeat(auto-fit,minmax(150px,1fr));gap:12px}
.tile{background:var(--card);border:1px solid var(--line);border-radius:12px;padding:14px 16px;min-width:0}
.num{font-size:1.3rem;font-weight:800;font-variant-numeric:tabular-nums;white-space:nowrap}.cap{color:var(--muted);font-size:.88rem}
.card{background:var(--card);border:1px solid var(--line);border-radius:12px;padding:18px;display:grid;gap:10px;min-width:0;grid-template-columns:minmax(0,1fr)}
h2{margin:0;font-size:1.05rem}h3{margin:6px 0 0;font-size:.95rem}
.bar{display:grid;grid-template-columns:minmax(120px,18rem) 1fr 7rem;gap:10px;align-items:center;font-size:.93rem}
.track{background:var(--track);border-radius:4px;height:14px;overflow:hidden;display:block}.fill{display:block;height:100%;border-radius:4px;background:var(--accent)}
.bv{text-align:right;font-variant-numeric:tabular-nums}
ul.cmp{list-style:none;margin:0;padding:0;display:grid;gap:7px}
.pill{display:inline-block;min-width:4.6em;text-align:center;border-radius:999px;padding:1px 10px;font-size:.8rem;font-weight:700}
.pill.ok{background:var(--oks);color:var(--ok)}.pill.warn{background:var(--warns);color:var(--warn)}.pill.bad{background:var(--bads);color:var(--bad)}.pill.skip{background:var(--track);color:var(--muted)}
.muted{color:var(--muted)}table{border-collapse:collapse;width:100%;font-size:.93rem}th,td{text-align:left;padding:6px 10px;border-bottom:1px solid var(--line);vertical-align:top}
th{font-weight:600}td.n,th.n{text-align:right;font-variant-numeric:tabular-nums;white-space:nowrap}.tw{overflow-x:auto}
code{font-family:Consolas,"Cascadia Mono",monospace;font-size:.9em}
ul.plain{margin:0;padding-left:1.2em;display:grid;gap:6px}
pre{margin:0;overflow-x:auto;font:12.5px/1.4 Consolas,"Cascadia Mono",monospace;background:var(--code);border-radius:8px;padding:12px}
summary{cursor:pointer;font-weight:600}summary:focus-visible,button:focus-visible,input:focus-visible{outline:2px solid var(--accent);outline-offset:2px}
.foot{color:var(--muted);font-size:.88rem}
.q{position:relative}.q pre{white-space:pre-wrap;overflow-wrap:anywhere;text-indent:4ch each-line hanging;padding-top:40px}.q button{position:absolute;top:8px;right:8px;font:600 .78rem "Segoe UI",system-ui,sans-serif;border:1px solid var(--line);background:var(--card);color:var(--fg);border-radius:6px;padding:3px 10px;cursor:pointer}
.reason{display:grid;gap:6px;padding-top:10px;border-top:1px solid var(--line)}
.stop{background:var(--bads);border-radius:10px;padding:12px 14px;display:grid;gap:6px}
.filter{width:100%;max-width:360px;padding:6px 10px;border:1px solid var(--line);border-radius:8px;background:var(--card);color:var(--fg);font:inherit}
.st{font-size:.78rem;font-weight:700;border-radius:999px;padding:0 8px;white-space:nowrap}
.st.ok{background:var(--oks);color:var(--ok)}.st.warn{background:var(--warns);color:var(--warn)}.st.bad{background:var(--bads);color:var(--bad)}.st.skip{background:var(--track);color:var(--muted)}
details.more{display:grid;gap:10px;grid-template-columns:minmax(0,1fr)}details.more[open]>summary{margin-bottom:10px}
@media (max-width:560px){.bar{grid-template-columns:1fr 5.5rem}.bar .bl{grid-column:1/-1}.when{text-align:left}}
@media print{body{background:#fff}.card,.tile{break-inside:avoid}details{display:none}}
'@
    $js = @'
document.querySelectorAll('.q button').forEach(function (b) {
  b.addEventListener('click', function () {
    var pre = b.parentNode.querySelector('pre');
    var done = function () { b.textContent = 'Copied'; setTimeout(function () { b.textContent = 'Copy'; }, 1500); };
    try { navigator.clipboard.writeText(pre.textContent).then(done, function () { select(pre); }); } catch (e) { select(pre); }
  });
});
function select(el) { var r = document.createRange(); r.selectNodeContents(el); var s = getSelection(); s.removeAllRanges(); s.addRange(r); }
var f = document.getElementById('filter');
if (f) f.addEventListener('input', function () {
  var v = f.value.trim().toLowerCase(), shown = 0;
  document.querySelectorAll('#cols tbody tr').forEach(function (tr) {
    var on = !v || tr.textContent.toLowerCase().indexOf(v) >= 0;
    tr.hidden = !on; if (on) shown++;
  });
  document.getElementById('shown').textContent = shown;
});
'@
    $files = 'report.html, report.txt (what the engine printed), '
    if ($verifyText -ne '') { $files = $files + 'verify.txt (what the verification printed), ' }
    $files = $files + 'console.log (every line of the run), results.txt (the figures of this report), manifest.txt, inventory.sql.'
    $database = $m['database']
    if ($null -ne $r.Run -and $r.Run.Database -ne '') { $database = $r.Run.Database }

    $h = New-Object System.Text.StringBuilder
    $null = $h.Append('<!doctype html><html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">')
    $null = $h.Append('<title>EPF Anonymization ' + (ConvertTo-HtmlText $run) + '</title><style>' + $css + '</style></head><body><div class="wrap">')
    $null = $h.Append('<div class="head"><div><div class="kicker">EPF Anonymization ' + (ConvertTo-HtmlText $m['tool_version']) + ' &middot; ' + $kind +
                      '</div><h1>' + (ConvertTo-HtmlText $database) + ' &middot; run ' + (ConvertTo-HtmlText $run) + '</h1></div><div class="when">' + $when + '</div></div>')
    $null = $h.Append('<div class="verdict ' + $class + '"><span class="badge">' + (ConvertTo-HtmlText $badge) + '</span><div>' + $lead + '</div></div>')
    if ($tiles.Count -gt 0) {
        $null = $h.Append('<div class="tiles">')
        foreach ($t in $tiles) { $null = $h.Append('<div class="tile"><div class="num">' + (ConvertTo-HtmlText ([string]$t[0])) + '</div><div class="cap">' + (ConvertTo-HtmlText ([string]$t[1])) + '</div></div>') }
        $null = $h.Append('</div>')
    }
    foreach ($c in $cards) { $null = $h.Append($c) }
    $null = $h.Append('<div class="foot">Files of this run, in the same folder: ' + $files + '</div>')
    $null = $h.Append('</div><script>' + $js + '</script></body></html>')
    $path = Join-Path $Folder 'report.html'
    [System.IO.File]::WriteAllText($path, $h.ToString(), (New-Object System.Text.UTF8Encoding($false)))
    return $path
}
