# ============================================================================
# EPF Anonymization - The end of a run, on the screen
# ============================================================================
# Purpose : For run_epf_anonymization.sh: the end of a run in plain words -
#           the result in one sentence, the work by part, the verification
#           by part, what was left for review, the columns with no rule,
#           what to know, and what comes next - from the run's results.txt
#           and its state. A fork of OP's op/lib/anon_end.awk: the same
#           screens.
# Usage   : awk -f epf_results.awk -f epf_end.awk
#           with, in the environment, ANON_RESULTS (results.txt) and
#           ANON_STATE (the state of the run, written by epf_screen.sh: one
#           NAME|value line each - STATUS, DRY, TNS, LAUNCHER, WIDTH, VERDICT,
#           COLOR, VERIFY_CMD; DURATION|<step>|<status>|<seconds>,
#           ERROR|<message> and ANON_CHECK lines, in order;
#           REFUSAL|<message>). Prints each line of the screen as its colour,
#           a tab, and its text.
# Requires: a POSIX awk (gawk, mawk, busybox awk), run with LC_ALL=C.
# ============================================================================

BEGIN {
    # How this platform writes its commands and files.
    OPTION = "--"
    CONFIG_TEXT = "config/anonymization_epf.ini"
    INVENTORY_TEXT = "config/inventory_epf.csv"
    read_results(ENVIRON["ANON_RESULTS"])
    read_state(ENVIRON["ANON_STATE"])
    compute_figures()
    show_run_end()
    exit
}

# The state of the run: its status, its mode, the database, the command that
# runs it, the width of the screen, how it ends, the command that verifies
# it; its steps, its errors and the checks of its plan.
function read_state(file,   line, f) {
    STATUS = ""; DRY = 0; TNS = ""; LAUNCHER = ""; WIDTH = 100; VERDICT = ""; COLOR = ""; REFUSAL = ""; VERIFY_CMD = ""
    DUR_N = 0; ERR_N = 0
    CHK_N = 0
    if (file == "") return
    while ((getline line < file) > 0) {
        sub(/\r$/, "", line)
        if (line ~ /^ANON_CHECK[|]/) { add_check(line); continue }
        split_fields(line, f, 2)
        if (f[0] == "STATUS") STATUS = f[1]
        else if (f[0] == "DRY") DRY = (f[1] == "1")
        else if (f[0] == "TNS") TNS = f[1]
        else if (f[0] == "LAUNCHER") LAUNCHER = f[1]
        else if (f[0] == "WIDTH") WIDTH = f[1] + 0
        else if (f[0] == "VERDICT") VERDICT = f[1]
        else if (f[0] == "COLOR") COLOR = f[1]
        else if (f[0] == "REFUSAL") REFUSAL = f[1]
        else if (f[0] == "OPTION") OPTION = f[1]
        else if (f[0] == "CONFIG") CONFIG_TEXT = f[1]
        else if (f[0] == "VERIFY_CMD") VERIFY_CMD = f[1]
        else if (f[0] == "ERROR") ERRORS[++ERR_N] = f[1]
        else if (f[0] == "DURATION") {
            split_fields(line, f, 4)
            DUR_N++
            DUR_KEY[DUR_N] = f[1]; DUR_STATUS[DUR_N] = f[2]; DUR_SECONDS[DUR_N] = f[3] + 0
        }
    }
    close(file)
}

# ----------------------------------------------------------------------------
# Output
# ----------------------------------------------------------------------------

function out(text, color) { print color "\t" text }

# A text wrapped at the width of the screen: its first line after first, the
# others under it (or indented by indent, when it is given).
function wrapped(first, text, color, indent,   pad, line, words, n, i) {
    pad = rep(" ", (indent == "") ? length(first) : indent)
    line = first
    n = split(text, words, / /)
    for (i = 1; i <= n; i++) {
        if (words[i] == "") continue
        if (length(line) + length(words[i]) > WIDTH && line ~ /[^ \t\r\n]/ && length(line) > length(pad)) {
            out(rtrim(line), color)
            line = pad
        }
        line = line words[i] " "
    }
    if (line ~ /[^ \t\r\n]/) out(rtrim(line), color)
}

function rule(color) { out(" " rep("=", 79), (color == "") ? "White" : color) }

# ----------------------------------------------------------------------------
# The end of a run
# ----------------------------------------------------------------------------

function show_run_end() {
    out("", "")
    if (STATUS == "REFUSED") show_refused_end()
    else if (STATUS == "CANCELLED") {
        rule("Yellow")
        out("  NOT STARTED   You did not type YES. Nothing was changed.", "Yellow")
        rule("Yellow")
        out("  Next     " LAUNCHER "     asks again, after the same checks", "")
    }
    else if (STATUS == "FAILED") show_failed_end()
    else if (STATUS == "STOPPED") show_stopped_end()
    else if (DRY) show_dry_run_end()
    else show_done_end()
}

# "What / Tables / Rows changed / Time" of the work, part by part: done, or
# to do.
function show_work_table(dry,   head, i) {
    head = "   " pad_right("What", 30) pad_left("Tables", 7) pad_left(dry ? "Values to change" : "Rows changed", 18)
    if (!dry) head = head pad_left("Time", 9)
    out(head, "White")
    for (i = 1; i <= PART_N; i++) work_row(PARTS[i], dry)
    if (REVIEW_ROWS > 0) {
        head = "   " pad_right("Left for review (" fmt_plural(REVIEW_COLUMNS, "column") ")", 30) pad_left("-", 7) pad_left(fmt_count(REVIEW_ROWS), 18)
        if (!dry) head = head pad_left("-", 9)
        out(head, "Yellow")
    }
}

# One part: its tables, its rows (or values) and its time; how it ended when
# it was not done here. A part that stopped or failed between two batches
# keeps what they committed (its rows, "kept"): a new run finishes it.
function work_row(k, dry,   s, rows, time, color, line) {
    s = P_STATUS[k]
    rows = fmt_count(P_ROWS[k]); time = fmt_clock(P_MS[k] / 1000); color = ""
    if (s == "SKIPPED") { rows = "done by " P_BY[k]; time = "-"; color = "DarkGray" }
    else if (s == "BLOCK") { rows = dry ? "would refuse" : "refused"; color = "Red" }
    else if (P_KEPT[k] && !dry) { rows = (s == "BEGUN") ? "batches kept" : rows " kept"; color = (s == "STOPPED") ? "Yellow" : "Red" }
    else if (s == "ERROR" || s == "BEGUN") { rows = dry ? "FAILED" : "FAILED, undone"; color = "Red" }
    else if (s == "STOPPED") { rows = "stopped"; color = "Yellow" }
    else if (s != "DONE") { rows = "not run"; time = "-"; color = "DarkGray" }
    line = "   " pad_right(PART_NAME[k], 30) pad_left(fmt_count(P_TABLES[k]), 7) pad_left(rows, 18)
    if (!dry) line = line pad_left(time, 9)
    out(line, color)
}

# The REVIEW columns that hold values: left as they are.
function show_review(dry,   k, i) {
    if (REVIEW_ROWS == 0) return
    out("", "")
    if (dry) {
        wrapped("   ", "Left for review: " fmt_plural(REVIEW_ROWS, "value") " in " fmt_plural(REVIEW_COLUMNS, "column") \
                       " whose rule is REVIEW. A run leaves them as they are, and its verification says REVIEW REQUIRED while they remain.", "Yellow")
    } else {
        wrapped("   ", "Left for review: " fmt_plural(REVIEW_ROWS, "value") " in " fmt_plural(REVIEW_COLUMNS, "column") \
                       " whose rule is REVIEW, as they were. The verification says REVIEW REQUIRED while they remain.", "Yellow")
    }
    for (k = 1; k <= REVIEW_N; k++) {
        i = REVIEW_STEP[k]
        out("     " pad_right(ST_OBJECT[i], 58) pad_left(fmt_count(ST_ROWS[i]), 8), "")
    }
}

# The text columns of OPPAYMENTS in no row of the inventory: nothing
# anonymizes them.
function show_unclassified(   i, n) {
    if (UNC_COUNT == 0) return
    out("", "")
    wrapped("   ", "Columns with no rule: " fmt_plural(UNC_COUNT, "text column") " of OPPAYMENTS " (UNC_COUNT == 1 ? "is" : "are") \
                   " in no row of " INVENTORY_TEXT ". Nothing anonymizes " (UNC_COUNT == 1 ? "it" : "them") \
                   ", and the verification says REVIEW REQUIRED while " (UNC_COUNT == 1 ? "it is" : "they are") " there.", "Yellow")
    n = (UNC_N < 8) ? UNC_N : 8
    for (i = 1; i <= n; i++) out("     " pad_right(UNC_TABLE[i] "." UNC_COLUMN[i], 58) pad_left(tolower(UNC_TYPE[i]), 8), "")
    if (UNC_COUNT > n) out("     and " fmt_count(UNC_COUNT - n) " more: report.html lists them", "DarkGray")
}

function show_good_to_know(dry,   i) {
    good_to_know(dry)
    if (GK_N == 0) return
    out("", "")
    out("  Good to know (" GK_N ")", "White")
    for (i = 1; i <= GK_N; i++) wrapped("   - ", GK[i], "")
}

# The end of a dry run: what a run would change and how it would end; the
# work by part, what would be left for review, the columns with no rule,
# what to know, and the next command.
function show_dry_run_end() {
    rule("")
    if (PARTS_SKIPPED == PART_N) {
        wrapped("  ", "Every part was done by an earlier run on this database (" SKIPPED_BY "): a run would change nothing.", "White")
    } else {
        out("  A run would change " fmt_plural(FIG_ROWS, "value") " in " fmt_plural(FIG_TABLES, "table") ".", "White")
    }
    if (EXPECTED == "REVIEW REQUIRED") {
        wrapped("  ", "It would end REVIEW REQUIRED: " review_why(1) ".", "Yellow")
    } else if (EXPECTED == "INCOMPLETE") {
        wrapped("  ", "It would end INCOMPLETE: " switches_off() " would be kept, as asked.", "Yellow")
    } else {
        out("  Its verification would be expected to PASS.", "White")
    }
    out("  Nothing was changed.", "White")
    rule("")
    show_work_table(1)
    show_review(1)
    show_unclassified()
    show_good_to_know(1)
    out("", "")
    out("  No data was changed.", "Green")
    out("  Next     " LAUNCHER "     the run itself (it checks again, then asks)", "")
}

# The end of a run that completed: what was done, in how long, and what its
# verification says.
function show_done_end(   seconds, i, note, color) {
    seconds = 0
    for (i = 1; i <= DUR_N; i++) if (DUR_KEY[i] != "READY") seconds += DUR_SECONDS[i]
    rule(COLOR)
    out("  DONE   " fmt_plural(FIG_ROWS, "row") " changed in " fmt_clock(seconds) ". Verification: " VERDICT ".", COLOR)
    if (VERDICT == "PASS") {
        wrapped("         ", "Every part is done, no original value was found where the inventory covers, and nothing was left for review.", COLOR)
    } else if (VERDICT == "REVIEW REQUIRED") {
        wrapped("         ", capitalize(review_why(0)) ".", COLOR)
    } else if (VERDICT == "INCOMPLETE") {
        wrapped("         ", "Nothing was found where protection was on, but " switches_off() " were kept, as asked: their client data stays.", COLOR)
    } else if (VERDICT == "FAIL") {
        wrapped("         ", "Client data is still present where it should have been replaced, or a hash is stale: report.html names the columns.", COLOR)
    } else if (VERDICT == "NOT VERIFIED") {
        wrapped("         ", "The verification could not run. To run it: " VERIFY_CMD, COLOR)
    }
    rule(COLOR)
    show_work_table(0)
    verify_parts()
    if (VP_N > 0) {
        out("", "")
        out("   " pad_right("Verification", 30) pad_left("Checked", 8) pad_left("Failed", 9) pad_left("For review", 13), "White")
        for (i = 1; i <= VP_N; i++) {
            if (VP_PART[i] == "SETTINGS") {
                note = "anonymized"
                if (VP_OFF[i] > 0) note = "kept, for troubleshooting"
                out("   " pad_right(VP_NAME[i], 30) pad_left("-", 8) pad_left("-", 9) pad_left("-", 13) "   " note, (VP_OFF[i] > 0) ? "Yellow" : "")
                continue
            }
            color = ""
            if (VP_FAILED[i] > 0) color = "Red"; else if (VP_REVIEW[i] > 0) color = "Yellow"
            note = ""
            if (VP_OFF[i] > 0) note = "   " fmt_count(VP_OFF[i]) " kept as they are"
            out("   " pad_right(VP_NAME[i], 30) pad_left(fmt_count(VP_CHECKED[i]), 8) pad_left(fmt_count(VP_FAILED[i]), 9) \
                pad_left(fmt_count(VP_REVIEW[i]), 13) note, color)
        }
    }
    show_review(0)
    show_unclassified()
    show_good_to_know(0)
    out("", "")
    if (VERDICT == "PASS") {
        wrapped("  Next     ", "keep this run folder with the copy: report.html, verify.txt and manifest.txt say what was done to it.", "")
    } else if (VERDICT == "REVIEW REQUIRED") {
        wrapped("  Next     ", "decide on what was left for review and on the columns with no rule: report.html gives, for each, a query that " \
                               "lists its values and the lines for the site inventory - KEEP when it holds no client data. Then run EPF again " \
                               "on this copy, a dry run first. To verify this copy again: " VERIFY_CMD, "")
    } else if (VERDICT == "INCOMPLETE") {
        wrapped("  Next     ", "to complete it, run again and answer Y for the bank details of the payments (" OPTION \
                               "bank y): the parts that depend on them are done again, the others are skipped.", "")
    } else if (VERDICT == "NOT VERIFIED") {
        wrapped("  Next     ", "verify it before handing it over: " VERIFY_CMD, "")
    } else {
        wrapped("  Next     ", "do not hand over this copy: report.html names the columns that still hold client data.", "")
    }
}

# A run its checks refused: the check that refused it, and what to do.
function show_refused_end(   i, n, unmet, why, first, label) {
    n = 0
    for (i = 1; i <= CHK_N; i++) if (CHK_STATUS[i] == "NOT_MET" && CHK_NEEDED[i] == "REQUIRED") unmet[++n] = i
    why = ""
    if (n > 0) why = " " CHK_TITLE[unmet[1]] ": not met."
    else if (REFUSAL != "") why = " " REFUSAL
    rule("Red")
    wrapped("  NOT STARTED   ", "Nothing was changed." why, "Red")
    rule("Red")
    first = 1
    for (i = 1; i <= n; i++) {
        if (CHK_TODO[unmet[i]] == "") continue
        label = first ? "  Next     " : "           "
        wrapped(label, CHK_TODO[unmet[i]], "")
        first = 0
    }
    if (first) wrapped("  Next     ", "report.txt says what the checks found.", "")
    out("           Then " LAUNCHER " " OPTION "dryrun", "")
}

# A run that failed: how far it got, that the part under way was undone - or
# keeps what its batches committed - and the triggers of OPPAYMENTS enabled
# again, and that a new run resumes.
function show_failed_end(   worked, i, n, seen) {
    worked = (FIG_ROWS > 0 && !DRY)
    rule("Red")
    if (FIG_ROWS == 0 && PARTS_DONE == 0 && PARTS_FAILED == 0 && PARTS_REFUSED == 0) {
        if (DUR_N <= 2) wrapped("  FAILED   ", "The checks could not run to their end. Nothing was changed.", "Red")
        else wrapped("  FAILED   ", "Nothing in OPPAYMENTS was changed.", "Red")
    } else if (DRY) {
        wrapped("  FAILED   ", "The count could not run to its end. Nothing was changed.", "Red")
    } else if (worked && PARTS_KEPT > 0) {
        wrapped("  FAILED   ", fmt_plural(FIG_ROWS, "row") " were changed before it failed. The parts before it are complete, and the part under way keeps what its batches committed: a new run finishes it. " triggers_words(), "Red")
    } else if (worked) {
        wrapped("  FAILED   ", fmt_plural(FIG_ROWS, "row") " were changed before it failed. Each part is its own transaction: the part under way was undone, the parts before it are complete. " triggers_words(), "Red")
    } else if (PARTS_KEPT > 0) {
        wrapped("  FAILED   ", "The part under way keeps what its batches committed: a new run finishes it. " triggers_words(), "Red")
    } else {
        wrapped("  FAILED   ", "Nothing in OPPAYMENTS was changed: the part under way was undone. " triggers_words(), "Red")
    }
    rule("Red")
    n = 0
    for (i = 1; i <= ERR_N && n < 5; i++) {
        if (ERRORS[i] in seen) continue
        seen[ERRORS[i]] = 1
        n++
        wrapped("   - ", ERRORS[i], "Red")
    }
    if (PARTS_DONE > 0 || PARTS_SKIPPED > 0 || PARTS_KEPT > 0) {
        out("", "")
        show_work_table(DRY)
    }
    out("", "")
    wrapped("  Next     ", "report.txt has the full output. Once the cause is removed, the same command resumes from the first part not done" (PARTS_KEPT > 0 ? ", after the batches it kept." : "."), "")
}

function show_stopped_end() {
    rule("Yellow")
    if (DRY || FIG_ROWS == 0) {
        wrapped("  STOPPED   ", "On request. Nothing was changed.", "Yellow")
    } else {
        wrapped("  STOPPED   ", "On request, after " fmt_plural(FIG_ROWS, "row") " were changed. Every part done is complete" (PARTS_KEPT > 0 ? ", and the part under way keeps what its batches committed: the same command finishes it" : "") ". " triggers_words(), "Yellow")
    }
    rule("Yellow")
    if (!DRY && (PARTS_DONE > 0 || PARTS_KEPT > 0)) show_work_table(0)
    if (!DRY && (PARTS_DONE > 0 || PARTS_KEPT > 0)) out("", "")
    wrapped("  Next     ", "the same command resumes from the first part not done" (PARTS_KEPT > 0 ? ", after its last batch" : "") ": " LAUNCHER, "")
}
