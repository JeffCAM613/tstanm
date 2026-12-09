# ============================================================================
# EPF Anonymization - The figures of a run
# ============================================================================
# Purpose : For run_epf_anonymization.sh: the lines of run/results.sql (the
#           results.txt of a run folder) read into arrays, and the figures
#           that the end of a run (epf_end.awk) and report.html
#           (epf_html.awk) show - by part of the work, what was left for
#           review, the columns with no rule, what is not in this database,
#           the verification by part, what to know - with the formats both
#           use. A fork of OP's op/lib/anon_results.awk: the same formats.
# Usage   : The first of two programs, never run alone:
#             awk -f epf_results.awk -f epf_end.awk
#             awk -f epf_results.awk -f epf_html.awk
# Requires: a POSIX awk (gawk, mawk, busybox awk), run with LC_ALL=C.
# ============================================================================

BEGIN {
    # The nine parts of the work, in their order, and their names on the
    # screen and in the report (as epf_screen.sh names them).
    PART_N = split("A3 CODES BIC REFS KEYVALUE NULLOUT LABELS TEXT CONFIG", PARTS, " ")
    PART_NAME["A3"] = "Account numbers"
    PART_NAME["CODES"] = "Party, account codes"
    PART_NAME["BIC"] = "Bank identifiers (BIC)"
    PART_NAME["REFS"] = "References"
    PART_NAME["KEYVALUE"] = "Key/value fields"
    PART_NAME["NULLOUT"] = "Free text"
    PART_NAME["LABELS"] = "Labels"
    PART_NAME["TEXT"] = "Codes in text, users"
    PART_NAME["CONFIG"] = "Settings and hashes"
}

# ----------------------------------------------------------------------------
# Formats
# ----------------------------------------------------------------------------

function trim(s) { sub(/^[ \t\r\n]+/, "", s); sub(/[ \t\r\n]+$/, "", s); return s }
function rtrim(s) { sub(/[ \t\r\n]+$/, "", s); return s }

function rep(c, n,   s) { s = ""; while (n-- > 0) s = s c; return s }
function pad_right(s, n) { return (length(s) >= n) ? s : s rep(" ", n - length(s)) }
function pad_left(s, n) { return (length(s) >= n) ? s : rep(" ", n - length(s)) s }
function capitalize(s) { return toupper(substr(s, 1, 1)) substr(s, 2) }

# A number printed by sqlplus; 0 when there is none.
function to_number(s) {
    gsub(/,/, "", s)
    s = trim(s)
    if (s ~ /^[-+]?([0-9]+[.]?[0-9]*|[.][0-9]+)([eE][-+]?[0-9]+)?$/) return s + 0
    return 0
}

# A number rounded to a whole one, half to even as .NET rounds.
function round_even(v,   s) { s = sprintf("%.0f", v); return (s == "-0") ? 0 : s + 0 }

# 19,279,194 for a count.
function fmt_count(v,   s, neg, groups) {
    s = sprintf("%.0f", v)
    if (s == "-0") s = "0"
    neg = (substr(s, 1, 1) == "-")
    if (neg) s = substr(s, 2)
    groups = ""
    while (length(s) > 3) {
        groups = "," substr(s, length(s) - 2) groups
        s = substr(s, 1, length(s) - 3)
    }
    return (neg ? "-" : "") s groups
}

# 0:05, 12:34, 1:02:03.
function fmt_clock(sec,   s) {
    s = round_even(sec)
    if (s < 0) s = 0
    if (s >= 3600) return sprintf("%d:%02d:%02d", int(s / 3600), int((s % 3600) / 60), s % 60)
    return sprintf("%d:%02d", int(s / 60), s % 60)
}

# "less than a minute", "about 8 minutes", "about 1 h 20 min".
function fmt_about(sec,   m) {
    if (sec < 45) return "less than a minute"
    m = round_even(sec / 60)
    if (m < 1) m = 1
    if (m >= 90) return "about " int(m / 60) " h " (m % 60) " min"
    if (m == 1) return "about 1 minute"
    return "about " m " minutes"
}

# "1 column", "3 columns".
function fmt_plural(n, one, many) {
    if (many == "") many = one "s"
    if (n == 1) return "1 " one
    return fmt_count(n) " " many
}

function get_bar(pct, width,   full) {
    if (width == "") width = 20
    if (pct < 0) pct = 0
    if (pct > 100) pct = 100
    full = int(width * pct / 100)
    return "[" rep("#", full) rep(".", width - full) "]"
}

# A number with one decimal, as .NET writes it with "0.0": its first 15
# significant digits, rounded half away from zero. For 0 <= v < 10^15.
function fmt_fixed1(v,   s, digits, e, keep, n) {
    if (v <= 0) return "0.0"
    s = sprintf("%.14e", v)
    digits = substr(s, 1, 1) substr(s, 3, 14)
    e = substr(s, index(s, "e") + 1) + 0
    # The digits up to the first decimal, as a whole number of tenths.
    keep = e + 2
    if (keep <= 0) {
        n = (keep == 0 && substr(digits, 1, 1) >= "5") ? 1 : 0
    } else if (keep >= 15) {
        n = digits * (10 ^ (keep - 15))
    } else {
        n = substr(digits, 1, keep) + 0
        if (substr(digits, keep + 1, 1) >= "5") n++
    }
    return int(n / 10) "." (n % 10)
}

# ----------------------------------------------------------------------------
# Lines
# ----------------------------------------------------------------------------

# The fields of a line separated by |, from f[0]: at most max of them (0: all),
# the last one keeping the rest of the line. Returns how many there are.
function split_fields(line, f, max,   n, p) {
    split("", f)
    n = 0
    while ((max == 0 || n < max - 1) && (p = index(line, "|")) > 0) {
        f[n++] = substr(line, 1, p - 1)
        line = substr(line, p + 1)
    }
    f[n++] = line
    return n
}

# A check of plan.sql (ANON_CHECK) or results.sql (ANON_R_CHECK), added to
# the CHK_ arrays.
function add_check(line,   f) {
    if (line !~ /^ANON_(R_)?CHECK[|]/) return
    if (split_fields(line, f, 10) < 10) return
    CHK_N++
    CHK_SEQ[CHK_N] = round_even(to_number(f[1])); CHK_CODE[CHK_N] = f[2]; CHK_NEEDED[CHK_N] = f[3]
    CHK_STATUS[CHK_N] = f[4]; CHK_STATE[CHK_N] = f[5]; CHK_TITLE[CHK_N] = f[6]; CHK_MEASURE[CHK_N] = f[7]
    CHK_HAPPENS[CHK_N] = f[8]; CHK_TODO[CHK_N] = f[9]
}


# ----------------------------------------------------------------------------
# Results
# ----------------------------------------------------------------------------

# The lines of results.sql, read from a file into the arrays below. A file
# that is missing reads as no results.
#   RUN_*      the run, when there is an ANON_R_RUN line (RUN_SET)
#   TX_KEPT    1 when the run kept the bank details of the payments
#   CHK_*      the checks                    P_*     the parts, by part key
#   IT_*       the inventory items           ST_*    the logged steps
#   UNC_*      the columns with no rule      TRIG_*  the triggers
#   V_*        the verification            VF_*    how to settle what it left
#                                            for review: query, site rows
function read_results(file,   line, tag, p, f, n, i, k) {
    CHK_N = 0; IT_N = 0; ST_N = 0; V_N = 0; UNC_N = 0; VF_N = 0
    RUN_SET = 0; TX_KEPT = 0; TABLES_CHANGED = 0; UNC_COUNT = 0
    TRIGGERS = 0; TRIG_DISABLED = 0; TRIG_ENABLED = 0
    for (i = 1; i <= PART_N; i++) {
        k = PARTS[i]
        P_STATUS[k] = ""; P_TABLES[k] = 0; P_ROWS[k] = 0; P_MS[k] = 0; P_BY[k] = ""; P_MSG[k] = ""; P_KEPT[k] = 0
    }
    if (file == "") return
    while ((getline line < file) > 0) {
        sub(/\r$/, "", line)
        if (substr(line, 1, 7) != "ANON_R_") continue
        p = index(line, "|")
        tag = (p > 0) ? substr(line, 1, p - 1) : line
        add_check(line)
        if (tag == "ANON_R_RUN") {
            n = split_fields(line, f, 10)
            RUN_SET = 1
            RUN_ID = round_even(to_number(f[1])); RUN_MODE = f[2]; RUN_STATUS = f[3]; RUN_STARTED = f[4]
            RUN_FINISHED = f[5]; RUN_SECONDS = to_number(f[6]); RUN_DATABASE = f[7]; RUN_VERSION = f[8]
            RUN_ERROR = (n >= 10) ? f[9] : ""
        } else if (tag == "ANON_R_CONFIG") {
            TX_KEPT = (line ~ /"mask_transaction_bank_details"[[:space:]]*:[[:space:]]*"N"/)
        } else if (tag == "ANON_R_SLICE") {
            n = split_fields(line, f, 9)
            k = f[1]
            if (!(k in P_STATUS)) continue
            P_STATUS[k] = f[2]; P_TABLES[k] = to_number(f[3]); P_ROWS[k] = to_number(f[4]); P_MS[k] = to_number(f[5])
            P_BY[k] = f[6]; P_MSG[k] = (n >= 8) ? f[7] : ""
            # A part that stopped or failed between two batches: what they committed stays.
            P_KEPT[k] = (n >= 9 && f[8] == "Y")
        } else if (tag == "ANON_R_TABLES") {
            split_fields(line, f, 0)
            TABLES_CHANGED = to_number(f[1])
        } else if (tag == "ANON_R_ITEM") {
            n = split_fields(line, f, 0)
            IT_N++
            IT_SEQ[IT_N] = round_even(to_number(f[1])); IT_TABLE[IT_N] = f[2]; IT_COLUMN[IT_N] = f[3]
            IT_RULE[IT_N] = f[4]; IT_CATEGORY[IT_N] = f[5]; IT_SOURCE[IT_N] = f[6]; IT_STATE[IT_N] = f[7]
            IT_PART[IT_N] = (n >= 9) ? f[8] : ""
        } else if (tag == "ANON_R_STEP") {
            n = split_fields(line, f, 9)
            ST_N++
            ST_ID[ST_N] = round_even(to_number(f[1])); ST_PHASE[ST_N] = f[2]; ST_STATUS[ST_N] = f[3]
            ST_ROWS[ST_N] = to_number(f[4]); ST_X[ST_N] = to_number(f[5]); ST_MS[ST_N] = to_number(f[6])
            ST_OBJECT[ST_N] = f[7]; ST_MESSAGE[ST_N] = (n >= 9) ? f[8] : ""
        } else if (tag == "ANON_R_TRIGGERS") {
            split_fields(line, f, 0)
            TRIGGERS = to_number(f[1]); TRIG_DISABLED = to_number(f[2]); TRIG_ENABLED = to_number(f[3])
        } else if (tag == "ANON_R_UNCLASSIFIED") {
            split_fields(line, f, 0)
            UNC_N++
            UNC_TABLE[UNC_N] = f[1]; UNC_COLUMN[UNC_N] = f[2]; UNC_TYPE[UNC_N] = f[3]
        } else if (tag == "ANON_R_UNCLASSIFIED_COUNT") {
            split_fields(line, f, 0)
            UNC_COUNT = to_number(f[1])
        } else if (tag == "ANON_R_V") {
            n = split_fields(line, f, 7)
            V_N++
            V_PART[V_N] = f[1]; V_STATUS[V_N] = f[2]; V_BAD[V_N] = to_number(f[3]); V_TOTAL[V_N] = to_number(f[4])
            V_CHECK[V_N] = f[5]; V_DETAIL[V_N] = (n >= 7) ? f[6] : ""
        } else if (tag == "ANON_R_VFIX") {
            split_fields(line, f, 3)
            VF_N++
            VF_SEQ[VF_N] = f[1]; VF_CHECK[VF_N] = f[2]; VF_QUERY[VF_N] = ""; VF_ROWS[VF_N] = ""
        } else if (tag == "ANON_R_VFIXQ" || tag == "ANON_R_VFIXR") {
            split_fields(line, f, 3)
            for (i = VF_N; i >= 1 && VF_SEQ[i] != f[1]; i--) continue
            if (i < 1) continue
            if (tag == "ANON_R_VFIXQ") VF_QUERY[i] = VF_QUERY[i] (VF_QUERY[i] == "" ? "" : "\n") f[2]
            else VF_ROWS[i] = VF_ROWS[i] (VF_ROWS[i] == "" ? "" : "\n") f[2]
        }
    }
    close(file)
    if (UNC_COUNT < UNC_N) UNC_COUNT = UNC_N
}

# ----------------------------------------------------------------------------
# Figures
# ----------------------------------------------------------------------------

# The figures of a run, from its results: the rows changed - or the values a
# dry run would change - and the tables (FIG_ROWS, FIG_TABLES); the parts by
# how they ended (PARTS_DONE, PARTS_SKIPPED and the runs that had done them,
# SKIPPED_BY, PARTS_REFUSED, PARTS_STOPPED, PARTS_FAILED, PARTS_NOT_RUN) and
# those that keep what their batches committed (PARTS_KEPT); what was left for
# review (REVIEW_N steps REVIEW_STEP[], REVIEW_ROWS, REVIEW_COLUMNS); what the
# verification found (V_FAILED checks, V_REVIEW checks holding V_REVIEW_ROWS
# values); what is not in this database (NOT_HERE, TABLES_NOT_HERE,
# COLUMNS_NOT_HERE); what was kept (OFF_N, OFF[]) and the verdict a run is
# expected to end with (EXPECTED).
function compute_figures(   i, k, s, col, reviewCols, notHereTables, bySeen) {
    FIG_ROWS = 0; FIG_TABLES = TABLES_CHANGED
    PARTS_DONE = 0; PARTS_SKIPPED = 0; PARTS_REFUSED = 0; PARTS_STOPPED = 0; PARTS_FAILED = 0; PARTS_NOT_RUN = 0; SKIPPED_BY = ""
    PARTS_KEPT = 0
    for (i = 1; i <= PART_N; i++) {
        k = PARTS[i]
        FIG_ROWS += P_ROWS[k]
        s = P_STATUS[k]
        if (s == "DONE") PARTS_DONE++
        else if (s == "SKIPPED") {
            PARTS_SKIPPED++
            if (P_BY[k] != "" && !(P_BY[k] in bySeen)) {
                bySeen[P_BY[k]] = 1
                SKIPPED_BY = SKIPPED_BY (SKIPPED_BY != "" ? ", " : "") P_BY[k]
            }
        }
        else if (s == "BLOCK") PARTS_REFUSED++
        else if (s == "STOPPED") PARTS_STOPPED++
        else if (s == "ERROR" || s == "BEGUN") PARTS_FAILED++
        else PARTS_NOT_RUN++
        if (P_KEPT[k]) PARTS_KEPT++
    }
    # A REVIEW column that holds values: its REVIEW_CHECK step, with the
    # values in its rows.
    REVIEW_N = 0; REVIEW_ROWS = 0; REVIEW_COLUMNS = 0
    for (i = 1; i <= ST_N; i++) {
        if (ST_PHASE[i] != "REVIEW_CHECK" || ST_ROWS[i] <= 0) continue
        if (ST_STATUS[i] == "OK" || ST_STATUS[i] == "SKIPPED") continue
        REVIEW_STEP[++REVIEW_N] = i
        REVIEW_ROWS += ST_ROWS[i]
        col = tolower(ST_OBJECT[i])
        if (!(col in reviewCols)) { reviewCols[col] = 1; REVIEW_COLUMNS++ }
    }
    V_FAILED = 0; V_REVIEW = 0; V_REVIEW_ROWS = 0
    for (i = 1; i <= V_N; i++) {
        if (V_STATUS[i] == "FAIL") V_FAILED++
        else if (V_STATUS[i] == "REVIEW") { V_REVIEW++; V_REVIEW_ROWS += V_BAD[i] }
    }
    NOT_HERE = 0; TABLES_NOT_HERE = 0; COLUMNS_NOT_HERE = 0
    for (i = 1; i <= IT_N; i++) {
        if (IT_STATE[i] == "HERE") continue
        NOT_HERE++
        if (IT_STATE[i] == "NO_COLUMN") COLUMNS_NOT_HERE++
        if (IT_STATE[i] == "NO_TABLE" && !(tolower(IT_TABLE[i]) in notHereTables)) {
            notHereTables[tolower(IT_TABLE[i])] = 1
            TABLES_NOT_HERE++
        }
    }
    OFF_N = 0
    if (TX_KEPT) OFF[++OFF_N] = "the bank details of the payments"
    EXPECTED = "PASS"
    if (REVIEW_ROWS > 0 || UNC_COUNT > 0) EXPECTED = "REVIEW REQUIRED"
    else if (OFF_N > 0) EXPECTED = "INCOMPLETE"
}

# How the triggers the run disabled stand once it has ended, in a sentence;
# "" when it disabled none.
function triggers_words(   left) {
    if (TRIG_DISABLED == 0) return ""
    left = TRIG_DISABLED - TRIG_ENABLED
    if (left <= 0) return "The triggers of OPPAYMENTS are enabled again."
    return fmt_plural(left, "trigger") " of OPPAYMENTS " (left == 1 ? "is" : "are") " still disabled: once the run has ended, " \
           "run epf/sql/run/recover.sql " RUN_ID " as SYS."
}

# What was kept, as one list: "the bank details of the payments".
function switches_off(   i, s) {
    s = ""
    for (i = 1; i <= OFF_N; i++) s = s (i > 1 ? ", " : "") OFF[i]
    return s
}

# Why a run would end - or ended - REVIEW REQUIRED, in one sentence.
function review_why(dry,   why) {
    why = ""
    if (REVIEW_ROWS > 0) {
        why = fmt_plural(REVIEW_ROWS, "value") " in " fmt_plural(REVIEW_COLUMNS, "column") \
              (dry ? " would be left for review" : " were left for review, on purpose: their role is not settled")
    } else if (!dry && V_REVIEW > 0) {
        why = "the verification found values left for review in " fmt_plural(V_REVIEW, "check")
    }
    if (UNC_COUNT > 0) {
        why = why (why != "" ? "; and " : "") fmt_plural(UNC_COUNT, "text column") " of OPPAYMENTS " \
              (UNC_COUNT == 1 ? "has" : "have") " no rule in the inventory"
    }
    return why
}

# The verification by part (VP_N parts): VP_PART, VP_NAME, and how many
# checks were made (VP_CHECKED), failed, hold values for review, were kept
# as they are (DISABLED) and were skipped.
function verify_parts(   names, keys, n, k, i, part, rows) {
    n = split("SETUP ACCOUNTS CODES BIC REFS KEYVALUE NULLOUT LABELS TEXT CONFIG COVERAGE SETTINGS", keys, " ")
    names["SETUP"] = "Run to verify"; names["ACCOUNTS"] = "Account numbers"; names["CODES"] = "Party and account codes"
    names["BIC"] = "Bank identifiers"; names["REFS"] = "References"; names["KEYVALUE"] = "Key/value fields"
    names["NULLOUT"] = "Free text"; names["LABELS"] = "Labels"; names["TEXT"] = "Codes in text, users"
    names["CONFIG"] = "Settings and hashes"; names["COVERAGE"] = "Columns with no rule"
    names["SETTINGS"] = "Bank details of payments"
    VP_N = 0
    for (k = 1; k <= n; k++) {
        part = keys[k]
        rows = 0
        for (i = 1; i <= V_N; i++) if (V_PART[i] == part && V_STATUS[i] != "INFO" && V_STATUS[i] != "WARN") rows++
        if (rows == 0) continue
        VP_N++
        VP_PART[VP_N] = part; VP_NAME[VP_N] = names[part]
        VP_CHECKED[VP_N] = 0; VP_FAILED[VP_N] = 0; VP_REVIEW[VP_N] = 0; VP_OFF[VP_N] = 0; VP_SKIPPED[VP_N] = 0
        for (i = 1; i <= V_N; i++) {
            if (V_PART[i] != part || V_STATUS[i] == "INFO" || V_STATUS[i] == "WARN") continue
            if (V_STATUS[i] != "SKIP" && V_STATUS[i] != "DISABLED") VP_CHECKED[VP_N]++
            if (V_STATUS[i] == "FAIL") VP_FAILED[VP_N]++
            if (V_STATUS[i] == "REVIEW") VP_REVIEW[VP_N]++
            if (V_STATUS[i] == "DISABLED") VP_OFF[VP_N]++
            if (V_STATUS[i] == "SKIP") VP_SKIPPED[VP_N]++
        }
    }
}

# What to know (GK_N items GK[]): the verification's warnings, the run's own
# warnings, the inventory items not in this database, the parts an earlier run
# had done, and - for a dry run - the triggers.
function good_to_know(dry,   i) {
    GK_N = 0
    for (i = 1; i <= V_N; i++) {
        if (V_STATUS[i] != "WARN") continue
        GK[++GK_N] = V_CHECK[i] ": " V_DETAIL[i]
    }
    # The run's own warnings (rows whose hash the application could not compute),
    # once each: parts that refresh the hashes of one table say it alike.
    delete GK_SEEN
    for (i = 1; i <= ST_N; i++) {
        if (ST_STATUS[i] != "WARN" || ST_MESSAGE[i] == "" || (ST_MESSAGE[i] in GK_SEEN)) continue
        GK_SEEN[ST_MESSAGE[i]] = 1
        GK[++GK_N] = ST_MESSAGE[i]
    }
    if (NOT_HERE > 0) {
        GK[++GK_N] = fmt_plural(NOT_HERE, "item") " of the inventory are not in this database: " fmt_plural(TABLES_NOT_HERE, "table") \
                     " and " fmt_plural(COLUMNS_NOT_HERE, "column") ". They are skipped; report.html lists them."
    }
    if (PARTS_SKIPPED > 0 && dry) {
        GK[++GK_N] = fmt_plural(PARTS_SKIPPED, "part") " had been done by an earlier run on this database (" SKIPPED_BY \
                     "): a run skips " (PARTS_SKIPPED == 1 ? "it" : "them") ", for a part is done once (the codes, free text and " \
                     "settings again when their inventory rows change)."
    } else if (PARTS_SKIPPED > 0) {
        GK[++GK_N] = fmt_plural(PARTS_SKIPPED, "part") " had been done by an earlier run on this database (" SKIPPED_BY \
                     ") and " (PARTS_SKIPPED == 1 ? "was" : "were") " skipped: a part is done once (the codes, free text and " \
                     "settings again when their inventory rows change). The verification checks " \
                     (PARTS_SKIPPED == 1 ? "it" : "them") " all the same."
    }
    if (dry && TRIGGERS > 0) {
        GK[++GK_N] = "A run disables the " fmt_count(TRIGGERS) " UPDATE triggers of OPPAYMENTS while it works, and enables them again at its end."
    }
}
