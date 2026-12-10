# ============================================================================
# EPF Anonymization - report.html of a run
# ============================================================================
# Purpose : For run_epf_anonymization.sh: writes report.html in a run folder
#           from the files the run left there: manifest.txt, results.txt (the
#           figures, counts only), report.txt and verify.txt. The verdict in
#           a word, the result in one sentence, the main figures, then the
#           work part by part, the verification, what was left for review,
#           the columns with no rule, the checks, the settings, the duration
#           of each step, what to know and what comes next; folded below,
#           every item of the inventory, what is not in this database, and
#           the full text output. One file with its styles inside: it can be
#           opened, printed and sent as it is. A fork of OP's
#           op/lib/anon_html.awk: the same report.
#
#           It reads, never re-checks: every figure is one the run or its
#           verification recorded. It holds counts and names of tables and
#           columns only - never a value.
# Usage   : awk -f epf_results.awk -f epf_html.awk
#           with ANON_FOLDER (the run folder) in the environment. Writes
#           report.html in it; exits 1 when the folder has no manifest.txt.
# Requires: a POSIX awk (gawk, mawk, busybox awk), run with LC_ALL=C.
# ============================================================================

BEGIN {
    # How this platform writes its commands and files.
    LAUNCHER = "epf/run_epf_anonymization.sh"
    OPTION = "--"
    CONFIG_TEXT = "config/anonymization_epf.ini"
    INVENTORY_TEXT = "config/inventory_epf.csv"
    if (ENVIRON["ANON_HTML_LAUNCHER"] != "") LAUNCHER = ENVIRON["ANON_HTML_LAUNCHER"]
    if (ENVIRON["ANON_HTML_OPTION"] != "") OPTION = ENVIRON["ANON_HTML_OPTION"]
    if (ENVIRON["ANON_HTML_CONFIG"] != "") CONFIG_TEXT = ENVIRON["ANON_HTML_CONFIG"]
    exit write_html_report(ENVIRON["ANON_FOLDER"])
}

# ----------------------------------------------------------------------------
# Parts of the page
# ----------------------------------------------------------------------------

function html(s) {
    gsub(/&/, "\\&amp;", s)
    gsub(/</, "\\&lt;", s)
    gsub(/>/, "\\&gt;", s)
    gsub(/"/, "\\&quot;", s)
    return s
}

# A table. Its cells are given joined by SUBSEP; numeric lists the numbers of
# the columns, from 0, that hold figures (",1,2,"): they are aligned right.
function table_start(head, numeric, id,   h, cells, n, i) {
    h = "<div class=\"tw\"><table" (id != "" ? " id=\"" id "\"" : "") "><thead><tr>"
    n = split(head, cells, SUBSEP)
    for (i = 1; i <= n; i++) h = h "<th" num_class(numeric, i - 1) ">" cells[i] "</th>"
    return h "</tr></thead><tbody>"
}
function table_row(row, numeric,   h, cells, n, i) {
    h = "<tr>"
    n = split(row, cells, SUBSEP)
    for (i = 1; i <= n; i++) h = h "<td" num_class(numeric, i - 1) ">" cells[i] "</td>"
    return h "</tr>"
}
function table_end() { return "</tbody></table></div>" }
function num_class(numeric, i) { return (index(numeric, "," i ",") > 0) ? " class=\"n\"" : "" }
function cells2(a, b) { return a SUBSEP b }
function cells3(a, b, c) { return a SUBSEP b SUBSEP c }
function cells4(a, b, c, d) { return a SUBSEP b SUBSEP c SUBSEP d }

function card(title, inner) { return "<div class=\"card\"><h2>" title "</h2>" inner "</div>" }
function folded(summary, inner) { return "<div class=\"card\"><details class=\"more\"><summary>" summary "</summary>" inner "</details></div>" }
function pill(class, word) { return "<span class=\"pill " class "\">" word "</span>" }
function st(class, word) { return "<span class=\"st " class "\">" word "</span>" }

function bar(label, seconds, max,   width) {
    width = 0.6
    if (max > 0) {
        width = 100.0 * seconds / max
        if (width > 100.0) width = 100.0
        if (width < 0.6) width = 0.6
    }
    return "<div class=\"bar\"><span class=\"bl\">" html(label) "</span><span class=\"track\"><span class=\"fill\" style=\"width:" \
           fmt_fixed1(width) "%\"></span></span><span class=\"bv\">" fmt_clock(seconds) "</span></div>"
}

# A whole text file, as it is; "" when there is none.
function read_text(file,   line, text) {
    text = ""
    while ((getline line < file) > 0) text = text line "\n"
    close(file)
    return text
}

# The order in which the names of tables and columns are listed: a byte
# order in which _ comes before the digits, as Windows sorts them.
function name_key(s) { gsub(/_/, "/", s); return s }

# "bank identifiers (BIC)" for "Bank identifiers (BIC)".
function lcfirst(s) { return tolower(substr(s, 1, 1)) substr(s, 2) }

# ----------------------------------------------------------------------------
# One part, one item
# ----------------------------------------------------------------------------

# A row of the work: the part, its tables, its rows (a dry run: the values
# it would change), its time, and how it ended. A part that stopped or failed
# between two batches keeps what they committed (its rows): a new run
# finishes it.
function part_row(k, dry, num,   s, rows, word, text) {
    s = P_STATUS[k]
    rows = fmt_count(P_ROWS[k])
    if (s == "DONE") word = st("ok", "done")
    else if (s == "SKIPPED") { word = st("skip", "done by " html(P_BY[k])); rows = "-" }
    else if (s == "BLOCK") word = st("bad", dry ? "would refuse" : "refused")
    else if (P_KEPT[k] && !dry) word = st(s == "STOPPED" ? "warn" : "bad", (s == "STOPPED" ? "stopped" : "failed") ", its batches kept")
    else if (s == "ERROR" || s == "BEGUN") word = st("bad", dry ? "failed" : "failed, undone")
    else if (s == "STOPPED") word = st("warn", "stopped")
    else { word = st("skip", "not run"); rows = "-" }
    if (!dry && s != "DONE" && !(P_KEPT[k] && s != "BEGUN")) rows = "-"
    if ((s == "BLOCK" || s == "STOPPED" || s == "ERROR") && P_MSG[k] != "") word = word " <span class=\"muted\">" html(P_MSG[k]) "</span>"
    text = html(PART_NAME[k]) SUBSEP fmt_count(P_TABLES[k]) SUBSEP rows
    if (!dry) text = text SUBSEP ((s == "DONE" || s == "BLOCK" || s == "STOPPED" || s == "ERROR") ? fmt_clock(P_MS[k] / 1000) : "-")
    return table_row(text SUBSEP word, num)
}

# What the verification said of each column (VC[table.column]): the worst of
# its checks, a check on one column being named after it.
function column_checks(   i, chk, r, rank) {
    rank["FAIL"] = 5; rank["REVIEW"] = 4; rank["DISABLED"] = 3; rank["WARN"] = 2; rank["PASS"] = 1; rank["SKIP"] = 0; rank["INFO"] = 0
    split("", VC); split("", VC_RANK)
    for (i = 1; i <= V_N; i++) {
        chk = V_CHECK[i]
        sub(/ .*$/, "", chk)
        chk = tolower(chk)
        if (chk !~ /^[a-z0-9_$#]+[.][a-z0-9_$#]+$/) continue
        r = (toupper(V_STATUS[i]) in rank) ? rank[toupper(V_STATUS[i])] : 0
        if (!(chk in VC_RANK) || r > VC_RANK[chk]) { VC_RANK[chk] = r; VC[chk] = toupper(V_STATUS[i]) }
    }
}
function item_check(it,   c) {
    c = tolower(IT_TABLE[it] "." IT_COLUMN[it])
    if (!(c in VC)) return st("skip", "-")
    if (VC[c] == "PASS") return st("ok", "pass")
    if (VC[c] == "FAIL") return st("bad", "fail")
    if (VC[c] == "REVIEW") return st("warn", "review")
    if (VC[c] == "DISABLED") return st("skip", "kept")
    if (VC[c] == "WARN") return st("warn", "note")
    return st("skip", "-")
}

# ----------------------------------------------------------------------------
# The report
# ----------------------------------------------------------------------------

function write_html_report(folder,   path, line, eq, key, m, nsteps, skey, sstat, ssec, reportText, verifyText, dry, status,
                           verdict, exitCode, run, kind, when, finished, workSeconds, class, badge, lead, ntiles, tnum, tcap,
                           ncards, cards, i, j, k, n, inner, titles, what, rowsHead, head, num, title, note, li, p, text,
                           names, nbars, blabel, bsec, max, label, w, todo, ntodo, here, nabsent, aitems, awhy, order, t,
                           s, css, js, files, database, page, verifyCmd, bankWord, tbs, tune, worked) {
    path = folder "/manifest.txt"
    if ((getline line < path) <= 0) return 1
    close(path)
    nsteps = 0
    while ((getline line < path) > 0) {
        sub(/\r$/, "", line)
        eq = index(line, "=")
        if (eq <= 1) continue
        key = tolower(substr(line, 1, eq - 1))
        m[key] = substr(line, eq + 1)
        # step.<KEY>=<status>|<seconds>
        if (key ~ /^step[.][a-z]+$/ && m[key] ~ /^[^|]*[|][0-9]+$/) {
            nsteps++
            skey[nsteps] = toupper(substr(key, 6))
            sstat[nsteps] = substr(m[key], 1, index(m[key], "|") - 1)
            ssec[nsteps] = substr(m[key], index(m[key], "|") + 1) + 0
        }
    }
    close(path)
    read_results(folder "/results.txt")
    compute_figures()
    column_checks()
    reportText = read_text(folder "/report.txt")
    verifyText = read_text(folder "/verify.txt")

    dry = (m["mode"] == "DRYRUN")
    status = m["status"]; verdict = m["verdict"]; exitCode = m["exit_code"]; run = m["run"]
    verifyCmd = m["verify_command"]
    # The site inventory, in config/: where a rule of this site goes.
    SITE_TEXT = "config/" (m["epf_custom_inventory"] != "" ? m["epf_custom_inventory"] : "inventory_epf_custom.csv")
    kind = dry ? "dry run" : "run"
    when = ""
    if (RUN_SET) {
        finished = RUN_FINISHED
        sub(/^[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9] /, "", finished)
        when = html(RUN_STARTED) " to " html(finished) "<br>" fmt_clock(RUN_SECONDS)
    }
    workSeconds = 0
    for (i = 1; i <= nsteps; i++) if (skey[i] != "READY") workSeconds += ssec[i]
    worked = (FIG_ROWS > 0 && !dry)

    # The verdict in a word, the result in a sentence, the main figures.
    class = "ok"; badge = "Done"; lead = ""; ntiles = 0
    if (status == "REFUSED") {
        class = "bad"; badge = "Not started"
        titles = ""; n = 0
        for (i = 1; i <= CHK_N; i++) {
            if (CHK_STATUS[i] != "NOT_MET" || CHK_NEEDED[i] != "REQUIRED") continue
            titles = titles (n++ > 0 ? ", " : "") tolower(CHK_TITLE[i])
        }
        what = "The checks refused this run."
        if (n > 0) what = "The checks refused this run: " titles ", not met."
        lead = "<strong>" html(what) "</strong> Nothing was changed. Exit code 1."
        tnum[++ntiles] = "0"; tcap[ntiles] = "rows changed"
    } else if (status == "CANCELLED") {
        class = "warn"; badge = "Not started"
        lead = "<strong>The run was not confirmed.</strong> Nothing was changed. Exit code 1."
    } else if (status == "FAILED") {
        class = "bad"; badge = "Failed"
        if (worked && PARTS_KEPT > 0) {
            lead = "<strong>The run failed after " fmt_count(FIG_ROWS) " rows were changed.</strong> The parts before it are complete, and the part under way keeps what its batches committed. " html(triggers_words()) " A new run resumes from the first part not done, after the batches it kept. Exit code 1."
        } else if (worked) {
            lead = "<strong>The run failed after " fmt_count(FIG_ROWS) " rows were changed.</strong> Each part is its own transaction: the part under way was undone, the parts before it are complete. " html(triggers_words()) " A new run resumes from the first part not done. Exit code 1."
        } else if (!dry && PARTS_KEPT > 0) {
            lead = "<strong>The run failed.</strong> The part under way keeps what its batches committed. " html(triggers_words()) " A new run resumes from the first part not done, after the batches it kept. Exit code 1."
        } else if (dry) {
            lead = "<strong>The dry run failed.</strong> Nothing was changed. Exit code 1."
        } else {
            lead = "<strong>The run failed.</strong> Nothing in OPPAYMENTS was changed. Exit code 1."
        }
    } else if (status == "STOPPED") {
        class = "warn"; badge = "Stopped"
        if (worked) {
            lead = "<strong>Stopped on request, after " fmt_count(FIG_ROWS) " rows were changed.</strong> Every part done is complete" (PARTS_KEPT > 0 ? ", and the part under way keeps what its batches committed" : "") ". " html(triggers_words()) " A new run resumes from the first part not done" (PARTS_KEPT > 0 ? ", after its last batch" : "") ". Exit code 5."
        } else {
            lead = "<strong>Stopped on request.</strong> Nothing was changed. Exit code 5."
        }
    } else if (dry) {
        badge = "Dry run"
        if (PARTS_SKIPPED == PART_N) {
            lead = "<strong>Every part was done by an earlier run on this database (" html(SKIPPED_BY) "): a run would change nothing.</strong> "
        } else {
            lead = "<strong>A run would change " fmt_count(FIG_ROWS) " values in " fmt_count(FIG_TABLES) " tables.</strong> "
        }
        if (EXPECTED == "REVIEW REQUIRED") lead = lead "It would end REVIEW REQUIRED: " html(review_why(1)) ". "
        else if (EXPECTED == "INCOMPLETE") lead = lead "It would end INCOMPLETE: " html(switches_off()) " would be kept, as asked. "
        else lead = lead "Its verification would be expected to PASS. "
        lead = lead "Nothing was changed."
        tnum[++ntiles] = fmt_count(FIG_ROWS); tcap[ntiles] = "values a run would change"
    } else {
        class = "bad"
        if (verdict == "PASS") class = "ok"
        else if (verdict == "REVIEW REQUIRED" || verdict == "INCOMPLETE") class = "warn"
        badge = "Done, not verified"
        if (verdict == "PASS") badge = "Done, PASS"
        else if (verdict == "REVIEW REQUIRED") badge = "Done, review required"
        else if (verdict == "INCOMPLETE") badge = "Done, incomplete"
        else if (verdict == "FAIL") badge = "Done, FAIL"
        lead = "<strong>" fmt_count(FIG_ROWS) " rows changed in " fmt_clock(workSeconds) ".</strong> Verification: " html(verdict) ". "
        if (verdict == "REVIEW REQUIRED" && review_why(0) != "") lead = lead html(capitalize(review_why(0))) ". "
        else if (verdict == "INCOMPLETE") lead = lead "Kept, as asked: " html(switches_off()) ". "
        else if (verdict == "FAIL") lead = lead "Client data is still present where it should have been replaced, or a hash is stale. "
        else if (verdict == "NOT VERIFIED") lead = lead "The verification could not run. "
        lead = lead "Exit code " exitCode "."
        tnum[++ntiles] = fmt_count(FIG_ROWS); tcap[ntiles] = "rows changed"
    }
    if (!dry && status != "REFUSED" && status != "CANCELLED") {
        tnum[++ntiles] = (PARTS_DONE + PARTS_SKIPPED) " of " PART_N
        tcap[ntiles] = (PARTS_SKIPPED > 0) ? "parts done, " PARTS_SKIPPED " by an earlier run" : "parts done"
    }
    if (REVIEW_ROWS > 0) { tnum[++ntiles] = fmt_count(REVIEW_ROWS); tcap[ntiles] = "values left for review" }
    if (UNC_COUNT > 0) { tnum[++ntiles] = fmt_count(UNC_COUNT); tcap[ntiles] = "text columns with no rule" }
    if (!dry && status == "COMPLETED") {
        tnum[++ntiles] = V_FAILED ""; tcap[ntiles] = "checks failed"
        tnum[++ntiles] = fmt_clock(workSeconds); tcap[ntiles] = "duration of the work"
    }
    if (NOT_HERE > 0) { tnum[++ntiles] = fmt_count(NOT_HERE); tcap[ntiles] = "inventory items not in this database" }

    ncards = 0

    # What stopped a refused run.
    if (status == "REFUSED") {
        inner = ""
        for (i = 1; i <= CHK_N; i++) {
            if (CHK_STATUS[i] != "NOT_MET") continue
            inner = inner "<div class=\"stop\"><div><strong>" html(CHK_TITLE[i]) "</strong> &middot; " tolower(CHK_NEEDED[i]) \
                    " &middot; not met</div><div>" html(CHK_MEASURE[i]) "</div>"
            if (CHK_HAPPENS[i] != "") inner = inner "<div><strong>What happens:</strong> " html(CHK_HAPPENS[i]) "</div>"
            if (CHK_TODO[i] != "") inner = inner "<div><strong>What to do:</strong> " html(CHK_TODO[i]) "</div>"
            inner = inner "</div>"
        }
        if (inner != "") cards[++ncards] = card("What stopped it", inner)
    }

    # The work, part by part: done, or to do.
    if (status != "REFUSED" && status != "CANCELLED" && PARTS_NOT_RUN < PART_N) {
        rowsHead = dry ? "Values to change" : "Rows changed"
        if (dry) { head = cells3("What", "Tables", rowsHead) SUBSEP "How it ended"; num = ",1,2," }
        else { head = cells4("What", "Tables", rowsHead, "Time") SUBSEP "How it ended"; num = ",1,2,3," }
        inner = table_start(head, num, "")
        for (i = 1; i <= PART_N; i++) inner = inner part_row(PARTS[i], dry, num)
        if (REVIEW_ROWS > 0) {
            text = cells3("Left for review (" fmt_plural(REVIEW_COLUMNS, "column") ")", "-", fmt_count(REVIEW_ROWS))
            if (!dry) text = text SUBSEP "-"
            inner = inner table_row(text SUBSEP st("warn", "as they are"), num)
        }
        inner = inner table_end()
        title = "What was done"
        note = "Each part is one transaction, done whole or undone; a big table is changed in batches, each committed, and a part that stopped or failed between two keeps them: a new run finishes it. Tables: those of the inventory in this database that the part works on. A part an earlier run completed on this database is skipped."
        if (dry) {
            title = "What a run would change"
            note = "Values: what the count of each part found; a run changes the same unless the data changes in between. Tables: those of the inventory in this database that the part works on."
        } else if (status != "COMPLETED") {
            title = "What was done before the run ended"
        }
        cards[++ncards] = card(title, inner "<div class=\"muted\">" note "</div>")
    }

    # The verification.
    if (!dry && V_N > 0) {
        li = ""
        verify_parts()
        for (i = 1; i <= VP_N; i++) {
            p = pill("ok", "Pass")
            if (VP_PART[i] != "SETTINGS" && VP_CHECKED[i] == 0 && VP_OFF[i] > 0) p = pill("warn", "Kept")
            text = fmt_count(VP_CHECKED[i]) " checked"
            if (VP_PART[i] == "SETTINGS") {
                if (VP_OFF[i] > 0) { p = pill("warn", "Kept"); text = "kept for troubleshooting, as asked" }
                else text = "anonymized"
            } else if (VP_FAILED[i] > 0) {
                p = pill("bad", "Fail"); text = text "; " VP_FAILED[i] " failed"
            } else if (VP_REVIEW[i] > 0) {
                p = pill("warn", "Review"); text = text "; " VP_REVIEW[i] " hold values left for review"
            }
            if (VP_PART[i] != "SETTINGS" && VP_OFF[i] > 0) text = text "; " VP_OFF[i] " kept as they are"
            if (VP_SKIPPED[i] > 0) text = text "; " VP_SKIPPED[i] " not in this database"
            li = li "<li>" p " <strong>" VP_NAME[i] "</strong> <span class=\"muted\">" html(text) "</span></li>"
        }
        n = 0
        for (i = 1; i <= V_N && n < 40; i++) {
            if (V_STATUS[i] != "FAIL" && V_STATUS[i] != "WARN" && V_STATUS[i] != "REVIEW") continue
            n++
            p = pill("bad", "Fail")
            if (V_STATUS[i] == "WARN") p = pill("warn", "Note")
            else if (V_STATUS[i] == "REVIEW") p = pill("warn", "Review")
            li = li "<li>" p " <code>" html(V_CHECK[i]) "</code> <span class=\"muted\">" html(V_DETAIL[i]) "</span></li>"
        }
        text = "<div><strong>Result: " html(verdict) ", exit code " exitCode ".</strong> <span class=\"muted\">PASS needs no original left where the inventory covers, the bank details anonymized, nothing left for review and a rule for every text column.</span></div>"
        cards[++ncards] = card("Verification", "<ul class=\"cmp\">" li "</ul>" text)
    }

    # What was left for review.
    if (REVIEW_N > 0) {
        inner = table_start(cells3("Column", "Values", "Why"), ",1,", "")
        for (k = 1; k <= REVIEW_N; k++) {
            i = REVIEW_STEP[k]
            inner = inner table_row(cells3("<code>" html(ST_OBJECT[i]) "</code>", fmt_count(ST_ROWS[i]), html(ST_MESSAGE[i])), ",1,")
        }
        inner = inner table_end()
        text = "A run would leave " fmt_count(REVIEW_ROWS) " values in " REVIEW_COLUMNS " columns as they are: their rule is REVIEW, their role is not settled. Its verification would say REVIEW REQUIRED (exit code 3) while they remain."
        if (!dry) text = fmt_count(REVIEW_ROWS) " values in " REVIEW_COLUMNS " columns were left as they were, on purpose: their rule is REVIEW, their role is not settled. The verification says REVIEW REQUIRED (exit code 3) while they remain."
        cards[++ncards] = card("Left for review", "<div>" text "</div>" inner)
    }

    # The columns with no rule.
    if (UNC_COUNT > 0) {
        inner = table_start(cells2("Column", "Type"), "", "")
        for (i = 1; i <= UNC_N; i++) {
            inner = inner table_row(cells2("<code>" html(UNC_TABLE[i] "." UNC_COLUMN[i]) "</code>", html(tolower(UNC_TYPE[i]))), "")
        }
        inner = inner table_end()
        if (UNC_COUNT > UNC_N) inner = inner "<div class=\"muted\">The first " UNC_N " are listed; " fmt_count(UNC_COUNT - UNC_N) " more are not.</div>"
        text = fmt_plural(UNC_COUNT, "text column") " of OPPAYMENTS " (UNC_COUNT == 1 ? "is" : "are") " in no row of " INVENTORY_TEXT \
               ": nothing anonymizes " (UNC_COUNT == 1 ? "it" : "them") ". Give each its rule there - KEEP when it holds no client data. " \
               "The verification says REVIEW REQUIRED (exit code 3) while " (UNC_COUNT == 1 ? "it is" : "they are") " there."
        cards[++ncards] = card("Columns with no rule", "<div>" html(text) "</div>" inner)
    }

    # How to settle what the verification left for review (0.9.4): for each
    # check, a query that lists its values and the lines of the site inventory.
    if (!dry && VF_N > 0) {
        inner = "<div>" html("Settling them is your call, once you have looked at the values: a KEEP row when they hold no client data, " \
                "a CODE row when they are party or account codes, replaced as OP replaced them. For each check below:") "</div>" \
                "<ul class=\"plain\"><li>" html("Run its query as SYS on the database's machine. It shows client data: keep what it returns there.") "</li>" \
                "<li>Put its lines in <code>" html(SITE_TEXT) "</code>" html(" (create the file if there is none), and remove the # of the " \
                "line you choose. A site row replaces every shipped row of its column: the lines repeat those that stay.") "</li>" \
                "<li>Run EPF again on this copy, a dry run first: <code>" LAUNCHER " " OPTION "dryrun</code>, then <code>" LAUNCHER "</code>. " \
                html("It does again the parts the new rows change, and verifies again.") "</li></ul>"
        for (i = 1; i <= VF_N; i++) {
            inner = inner "<h3><code>" html(VF_CHECK[i]) "</code></h3>"
            if (VF_QUERY[i] != "") inner = inner "<div class=\"q\"><button type=\"button\">Copy</button><pre>" html(VF_QUERY[i]) "</pre></div>"
            if (VF_ROWS[i] != "") inner = inner "<div class=\"q\"><button type=\"button\">Copy</button><pre>" html(VF_ROWS[i]) "</pre></div>"
        }
        cards[++ncards] = card("To settle what was left for review", inner)
    }

    # The checks.
    if (CHK_N > 0) {
        li = ""
        for (i = 1; i <= CHK_N; i++) {
            p = pill("ok", "Met")
            if (CHK_STATUS[i] == "NOT_MET" && CHK_NEEDED[i] == "REQUIRED") p = pill("bad", "Not met")
            else if (CHK_STATUS[i] == "NOT_MET") p = pill("warn", "Not met")
            else if (CHK_STATUS[i] == "NOTE" && CHK_NEEDED[i] == "OPTIONAL") p = pill("warn", "Not here")
            else if (CHK_STATUS[i] == "NOTE") p = pill("skip", "Info")
            else if (CHK_NEEDED[i] == "INFO") p = pill("skip", "None")
            li = li "<li>" p " <strong>" html(CHK_TITLE[i]) "</strong> <span class=\"muted\">" tolower(CHK_NEEDED[i]) \
                 " &middot; " html(CHK_MEASURE[i]) "</span></li>"
        }
        cards[++ncards] = card("Checks", "<ul class=\"cmp\">" li "</ul><div class=\"muted\">Made before anything is changed. A required check that is not met stops the run there, before the question to start it.</div>")
    }

    # The settings.
    bankWord = "anonymized"
    if (toupper(m["mask_transaction_bank_details"]) == "N") bankWord = "<strong>kept for troubleshooting</strong>"
    tbs = m["tablespace_data"]
    if (m["tablespace_index"] != "" && m["tablespace_index"] != tbs) tbs = tbs ", indexes " m["tablespace_index"]
    inner = table_start(cells2("Setting", "Value"), "", "")
    inner = inner table_row(cells2("Bank details of the payments", bankWord), "")
    inner = inner table_row(cells2("Database", html(m["connect"])), "")
    if (tbs != "") inner = inner table_row(cells2("Tablespace of ANON_META", html(tbs)), "")
    if (!dry) {
        tune = "made ready: the redo four groups of 1 GB at least (they stay), the undo kept 60 s while the run works (put back at its end)"
        if (m["tune"] == "n") tune = "left as they are (" OPTION "no-tune)"
        inner = inner table_row(cells2("Redo and undo", html(tune)), "")
        if (m["batch_size"] != "") {
            inner = inner table_row(cells2("Batches", html((m["batch_size"] == "auto" ? "sized as they go" : fmt_count(m["batch_size"]) " rows each") \
                                                           ", for tables of " fmt_count(m["batch_min_rows"]) " rows or more (BATCH_SIZE, BATCH_MIN_ROWS)")), "")
        }
    }
    inner = inner table_row(cells2("Site inventory", html(m["epf_custom_inventory"]) " (" html(m["inventory_site"]) " items)"), "")
    inner = inner table_end()
    cards[++ncards] = card("Settings", inner "<div class=\"muted\">From " CONFIG_TEXT " and the command line.</div>")

    # The duration of each step, and of each part.
    names["READY"] = "Getting ready"; names["CHECK"] = "Checking and planning"; names["TUNE"] = "Making the database ready"
    names["COUNT"] = "Counting"; names["APPLY"] = "Anonymizing"; names["VERIFY"] = "Verifying"
    nbars = 0
    for (i = 1; i <= nsteps; i++) {
        if (skey[i] == "COUNT" || skey[i] == "APPLY") {
            for (j = 1; j <= PART_N; j++) {
                k = PARTS[j]
                s = P_STATUS[k]
                if (s != "DONE" && s != "BLOCK" && s != "STOPPED" && s != "ERROR") continue
                blabel[++nbars] = (skey[i] == "COUNT") ? "Counting: " lcfirst(PART_NAME[k]) : PART_NAME[k]
                bsec[nbars] = P_MS[k] / 1000
            }
            continue
        }
        label = (skey[i] in names) ? names[skey[i]] : ""
        if (sstat[i] != "DONE") label = label " (" tolower(sstat[i]) ")"
        blabel[++nbars] = label; bsec[nbars] = ssec[i]
    }
    if (nbars > 0) {
        max = 0
        for (i = 1; i <= nbars; i++) if (bsec[i] > max) max = bsec[i]
        inner = ""
        for (i = 1; i <= nbars; i++) inner = inner bar(blabel[i], bsec[i], max)
        note = "The time of each part is the time of its work: its transaction, or its batches. The wait for YES is not counted."
        if (dry) note = "The time of each part is the time of its count."
        cards[++ncards] = card("Duration by step", inner "<div class=\"muted\">" html(note) "</div>")
    }

    # What to know, and what comes next.
    good_to_know(dry)
    if (GK_N > 0) {
        inner = "<ul class=\"plain\">"
        for (i = 1; i <= GK_N; i++) inner = inner "<li>" html(GK[i]) "</li>"
        cards[++ncards] = card("Good to know", inner "</ul>")
    }
    ntodo = 0
    if (status == "REFUSED") {
        for (i = 1; i <= CHK_N; i++) if (CHK_STATUS[i] == "NOT_MET" && CHK_TODO[i] != "") todo[++ntodo] = html(CHK_TODO[i])
        todo[++ntodo] = "Then a dry run: <code>" LAUNCHER " " OPTION "dryrun</code>."
    } else if (status == "CANCELLED") {
        todo[++ntodo] = "<code>" LAUNCHER "</code> asks again, after the same checks."
    } else if (status == "FAILED") {
        todo[++ntodo] = "report.txt (below) has the full output. Once the cause is removed, the same command resumes from the first part not done" (PARTS_KEPT > 0 ? ", after the batches it kept." : ".")
    } else if (status == "STOPPED") {
        todo[++ntodo] = "The same command resumes from the first part not done" (PARTS_KEPT > 0 ? ", after its last batch" : "") ": <code>" LAUNCHER "</code>."
    } else if (dry) {
        todo[++ntodo] = "The run itself: <code>" LAUNCHER "</code>. It checks again, shows what it will change, then asks for YES."
    } else if (verdict == "PASS") {
        todo[++ntodo] = "Keep this folder with the copy: report.html, verify.txt and manifest.txt say what was done to it."
    } else if (verdict == "REVIEW REQUIRED") {
        if (VF_N > 0) todo[++ntodo] = "If your assessment says so, settle what was left for review: the card above gives, for each check, " \
                                      "a query that lists its values and the lines for <code>" html(SITE_TEXT) "</code>. Then run EPF again on this copy."
        else todo[++ntodo] = "Decide on what was left for review and on the columns with no rule (above), and give each its rule in <code>" \
                             html(SITE_TEXT) "</code>: KEEP when it holds no client data. Then run EPF again on this copy."
        if (verifyCmd != "") todo[++ntodo] = "To verify this copy again: <code>" html(verifyCmd) "</code>"
        todo[++ntodo] = "Keep this folder with the copy: report.html, verify.txt and manifest.txt say what was done to it."
    } else if (verdict == "INCOMPLETE") {
        todo[++ntodo] = "To complete it, run again and answer Y for the bank details of the payments (<code>" LAUNCHER " " OPTION \
                        "bank y</code>): the parts that depend on them are done again, the others are skipped."
    } else if (verdict == "NOT VERIFIED") {
        todo[++ntodo] = "Verify it before handing it over" (verifyCmd != "" ? ": <code>" html(verifyCmd) "</code>" : ".")
    } else {
        todo[++ntodo] = "Do not hand over this copy: the verification names the columns that still hold client data."
    }
    inner = "<ul class=\"plain\">"
    for (i = 1; i <= ntodo; i++) inner = inner "<li>" todo[i] "</li>"
    cards[++ncards] = card("Next", inner "</ul>")

    # Folded: every item, what is not here, the text outputs.
    here = 0
    for (i = 1; i <= IT_N; i++) if (IT_STATE[i] == "HERE") here++
    if (here > 0) {
        head = "#" SUBSEP "Column" SUBSEP "Rule" SUBSEP "Category" SUBSEP "Source" SUBSEP "Part"
        if (!dry && V_N > 0) head = head SUBSEP "Verification"
        num = ",0,"
        inner = ""
        for (i = 1; i <= IT_N; i++) {
            if (IT_STATE[i] != "HERE") continue
            text = IT_SEQ[i] SUBSEP "<code>" html(IT_TABLE[i] "." IT_COLUMN[i]) "</code>" SUBSEP html(tolower(IT_RULE[i])) SUBSEP \
                   html(tolower(IT_CATEGORY[i])) SUBSEP html(tolower(IT_SOURCE[i])) SUBSEP
            if (IT_PART[i] in PART_NAME) text = text html(PART_NAME[IT_PART[i]])
            else if (IT_RULE[i] == "KEEP") text = text "<span class=\"muted\">kept as it is</span>"
            else text = text "<span class=\"muted\">-</span>"
            if (!dry && V_N > 0) text = text SUBSEP item_check(i)
            inner = inner table_row(text, num)
        }
        inner = "<label class=\"muted\" for=\"filter\">Filter by table, column or word</label>" \
                "<input id=\"filter\" class=\"filter\" type=\"search\" placeholder=\"payment, null_out, references...\">" \
                "<div class=\"muted\"><span id=\"shown\">" here "</span> shown. A column with the rule KEEP holds no client data: it is kept as it is.</div>" \
                table_start(head, num, "cols") inner table_end()
        cards[++ncards] = folded("Every item of the inventory in this database (" here ")", inner)
    }
    nabsent = 0
    n = 0
    for (i = 1; i <= IT_N; i++) {
        if (IT_STATE[i] == "HERE") continue
        nabsent++
        k = IT_TABLE[i]
        w = "table not in this database"
        if (IT_STATE[i] == "NO_COLUMN") { k = IT_TABLE[i] "." IT_COLUMN[i]; w = "column not in this database" }
        if (!(tolower(k) in aitems)) { order[++n] = k; aitems[tolower(k)] = 0; awhy[tolower(k)] = w }
        aitems[tolower(k)]++
    }
    if (nabsent > 0) {
        # The names in the order Windows sorts them.
        for (i = 2; i <= n; i++) {
            for (j = i; j > 1 && name_key(order[j - 1]) > name_key(order[j]); j--) { t = order[j]; order[j] = order[j - 1]; order[j - 1] = t }
        }
        inner = "<div class=\"muted\">" TABLES_NOT_HERE " tables and " COLUMNS_NOT_HERE " columns of the inventory. Skipped: a module this database does not have is the usual reason.</div>" \
                table_start(cells3("Table or column", "Items", "Why"), ",1,", "")
        for (i = 1; i <= n; i++) {
            inner = inner table_row(cells3("<code>" html(order[i]) "</code>", aitems[tolower(order[i])] "", awhy[tolower(order[i])]), ",1,")
        }
        cards[++ncards] = folded("Not in this database (" nabsent " items)", inner table_end())
    }
    if (verifyText != "") cards[++ncards] = folded("Verification output (verify.txt)", "<pre>" html(verifyText) "</pre>")
    if (reportText != "") cards[++ncards] = folded("Full text report (report.txt)", "<pre>" html(reportText) "</pre>")

    css = ":root{--bg:#f4f6f9;--card:#fff;--fg:#182131;--muted:#5a6577;--line:#d9dfe8;--accent:#2c5aa0;--ok:#1d7444;--oks:#e2f2e8;--warn:#8f5b00;--warns:#faefd9;--bad:#b42318;--bads:#fbe7e5;--track:#e6eaf0;--code:#eef1f6;color-scheme:light}\n" \
          "@media (prefers-color-scheme:dark){:root:not([data-theme=\"light\"]){--bg:#0e131a;--card:#151c26;--fg:#e3e8ef;--muted:#98a3b5;--line:#273245;--accent:#8aaee8;--ok:#63cc90;--oks:#13301f;--warn:#e8b85e;--warns:#33270f;--bad:#f3897e;--bads:#3a1916;--track:#232c3b;--code:#1b2431;color-scheme:dark}}\n" \
          ":root[data-theme=\"dark\"]{--bg:#0e131a;--card:#151c26;--fg:#e3e8ef;--muted:#98a3b5;--line:#273245;--accent:#8aaee8;--ok:#63cc90;--oks:#13301f;--warn:#e8b85e;--warns:#33270f;--bad:#f3897e;--bads:#3a1916;--track:#232c3b;--code:#1b2431;color-scheme:dark}\n" \
          "*{box-sizing:border-box}body{margin:0;background:var(--bg);color:var(--fg);font:16px/1.55 \"Segoe UI\",system-ui,-apple-system,sans-serif}\n" \
          ".wrap{max-width:1000px;margin:0 auto;padding:28px 20px 60px;display:grid;gap:18px}\n" \
          ".head{display:flex;justify-content:space-between;gap:16px;flex-wrap:wrap;align-items:flex-end}\n" \
          ".kicker{font-size:.8rem;color:var(--muted);letter-spacing:.05em;text-transform:uppercase}h1{margin:0;font-size:1.7rem}\n" \
          ".when{color:var(--muted);text-align:right;font-size:.92rem}\n" \
          ".verdict{display:flex;gap:14px;align-items:center;border-radius:12px;padding:16px 18px}\n" \
          ".verdict.ok{background:var(--oks)}.verdict.warn{background:var(--warns)}.verdict.bad{background:var(--bads)}\n" \
          ".badge{flex:none;color:var(--card);font-weight:800;border-radius:999px;padding:4px 16px}\n" \
          ".ok .badge{background:var(--ok)}.warn .badge{background:var(--warn)}.bad .badge{background:var(--bad)}\n" \
          ".tiles{display:grid;grid-template-columns:repeat(auto-fit,minmax(150px,1fr));gap:12px}\n" \
          ".tile{background:var(--card);border:1px solid var(--line);border-radius:12px;padding:14px 16px;min-width:0}\n" \
          ".num{font-size:1.3rem;font-weight:800;font-variant-numeric:tabular-nums;white-space:nowrap}.cap{color:var(--muted);font-size:.88rem}\n" \
          ".card{background:var(--card);border:1px solid var(--line);border-radius:12px;padding:18px;display:grid;gap:10px;min-width:0;grid-template-columns:minmax(0,1fr)}\n" \
          "h2{margin:0;font-size:1.05rem}h3{margin:6px 0 0;font-size:.95rem}\n" \
          ".bar{display:grid;grid-template-columns:minmax(120px,18rem) 1fr 7rem;gap:10px;align-items:center;font-size:.93rem}\n" \
          ".track{background:var(--track);border-radius:4px;height:14px;overflow:hidden;display:block}.fill{display:block;height:100%;border-radius:4px;background:var(--accent)}\n" \
          ".bv{text-align:right;font-variant-numeric:tabular-nums}\n" \
          "ul.cmp{list-style:none;margin:0;padding:0;display:grid;gap:7px}\n" \
          ".pill{display:inline-block;min-width:4.6em;text-align:center;border-radius:999px;padding:1px 10px;font-size:.8rem;font-weight:700}\n" \
          ".pill.ok{background:var(--oks);color:var(--ok)}.pill.warn{background:var(--warns);color:var(--warn)}.pill.bad{background:var(--bads);color:var(--bad)}.pill.skip{background:var(--track);color:var(--muted)}\n" \
          ".muted{color:var(--muted)}table{border-collapse:collapse;width:100%;font-size:.93rem}th,td{text-align:left;padding:6px 10px;border-bottom:1px solid var(--line);vertical-align:top}\n" \
          "th{font-weight:600}td.n,th.n{text-align:right;font-variant-numeric:tabular-nums;white-space:nowrap}.tw{overflow-x:auto}\n" \
          "code{font-family:Consolas,\"Cascadia Mono\",monospace;font-size:.9em}\n" \
          "ul.plain{margin:0;padding-left:1.2em;display:grid;gap:6px}\n" \
          "pre{margin:0;overflow-x:auto;font:12.5px/1.4 Consolas,\"Cascadia Mono\",monospace;background:var(--code);border-radius:8px;padding:12px}\n" \
          "summary{cursor:pointer;font-weight:600}summary:focus-visible,button:focus-visible,input:focus-visible{outline:2px solid var(--accent);outline-offset:2px}\n" \
          ".foot{color:var(--muted);font-size:.88rem}\n" \
          ".q{position:relative}.q pre{white-space:pre-wrap;overflow-wrap:anywhere;text-indent:4ch each-line hanging;padding-top:40px}.q button{position:absolute;top:8px;right:8px;font:600 .78rem \"Segoe UI\",system-ui,sans-serif;border:1px solid var(--line);background:var(--card);color:var(--fg);border-radius:6px;padding:3px 10px;cursor:pointer}\n" \
          ".reason{display:grid;gap:6px;padding-top:10px;border-top:1px solid var(--line)}\n" \
          ".stop{background:var(--bads);border-radius:10px;padding:12px 14px;display:grid;gap:6px}\n" \
          ".filter{width:100%;max-width:360px;padding:6px 10px;border:1px solid var(--line);border-radius:8px;background:var(--card);color:var(--fg);font:inherit}\n" \
          ".st{font-size:.78rem;font-weight:700;border-radius:999px;padding:0 8px;white-space:nowrap}\n" \
          ".st.ok{background:var(--oks);color:var(--ok)}.st.warn{background:var(--warns);color:var(--warn)}.st.bad{background:var(--bads);color:var(--bad)}.st.skip{background:var(--track);color:var(--muted)}\n" \
          "details.more{display:grid;gap:10px;grid-template-columns:minmax(0,1fr)}details.more[open]>summary{margin-bottom:10px}\n" \
          "@media (max-width:560px){.bar{grid-template-columns:1fr 5.5rem}.bar .bl{grid-column:1/-1}.when{text-align:left}}\n" \
          "@media print{body{background:#fff}.card,.tile{break-inside:avoid}details{display:none}}"
    js = "document.querySelectorAll('.q button').forEach(function (b) {\n" \
         "  b.addEventListener('click', function () {\n" \
         "    var pre = b.parentNode.querySelector('pre');\n" \
         "    var done = function () { b.textContent = 'Copied'; setTimeout(function () { b.textContent = 'Copy'; }, 1500); };\n" \
         "    try { navigator.clipboard.writeText(pre.textContent).then(done, function () { select(pre); }); } catch (e) { select(pre); }\n" \
         "  });\n" \
         "});\n" \
         "function select(el) { var r = document.createRange(); r.selectNodeContents(el); var s = getSelection(); s.removeAllRanges(); s.addRange(r); }\n" \
         "var f = document.getElementById('filter');\n" \
         "if (f) f.addEventListener('input', function () {\n" \
         "  var v = f.value.trim().toLowerCase(), shown = 0;\n" \
         "  document.querySelectorAll('#cols tbody tr').forEach(function (tr) {\n" \
         "    var on = !v || tr.textContent.toLowerCase().indexOf(v) >= 0;\n" \
         "    tr.hidden = !on; if (on) shown++;\n" \
         "  });\n" \
         "  document.getElementById('shown').textContent = shown;\n" \
         "});"
    files = "report.html, report.txt (what the engine printed), "
    if (verifyText != "") files = files "verify.txt (what the verification printed), "
    files = files "console.log (every line of the run), results.txt (the figures of this report), manifest.txt, inventory.sql."
    database = m["database"]
    if (RUN_SET && RUN_DATABASE != "") database = RUN_DATABASE

    page = folder "/report.html"
    printf "%s", "<!doctype html><html lang=\"en\"><head><meta charset=\"utf-8\"><meta name=\"viewport\" content=\"width=device-width,initial-scale=1\">" > page
    printf "%s", "<title>EPF Anonymization " html(run) "</title><style>" css "</style></head><body><div class=\"wrap\">" > page
    printf "%s", "<div class=\"head\"><div><div class=\"kicker\">EPF Anonymization " html(m["tool_version"]) " &middot; " kind \
                 "</div><h1>" html(database) " &middot; run " html(run) "</h1></div><div class=\"when\">" when "</div></div>" > page
    printf "%s", "<div class=\"verdict " class "\"><span class=\"badge\">" html(badge) "</span><div>" lead "</div></div>" > page
    if (ntiles > 0) {
        printf "%s", "<div class=\"tiles\">" > page
        for (i = 1; i <= ntiles; i++) printf "%s", "<div class=\"tile\"><div class=\"num\">" html(tnum[i]) "</div><div class=\"cap\">" html(tcap[i]) "</div></div>" > page
        printf "%s", "</div>" > page
    }
    for (i = 1; i <= ncards; i++) printf "%s", cards[i] > page
    printf "%s", "<div class=\"foot\">Files of this run, in the same folder: " files "</div>" > page
    printf "%s", "</div><script>" js "</script></body></html>" > page
    close(page)
    return 0
}
