#!/usr/bin/env bash
# ============================================================================
# OP Anonymization - regression suite
# ============================================================================
# Runs the engine, the verifier and the assertions against a DISPOSABLE Oracle
# database in a local container, on fictional data. See README.md.
#
#   export ANON_TEST_SYS_PASSWORD=<the container's SYS password>
#   tests/regression/run_regression.sh            every scenario
#   tests/regression/run_regression.sh S1 S5      some of them
#
# Settings (environment):
#   ANON_TEST_CONTAINER     container name                     anonv4-xe
#   ANON_TEST_SERVICE       service inside the container       localhost:1521/XEPDB1
#   ANON_TEST_SYS_PASSWORD  SYS password                       (required)
#
# Exit code: 0 when every check passed, 1 otherwise.
# ============================================================================

set -u

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
V4="$(cd "$HERE/../.." && pwd)"
CT="${ANON_TEST_CONTAINER:-anonv4-xe}"
SVC="${ANON_TEST_SERVICE:-localhost:1521/XEPDB1}"
SYSPWD="${ANON_TEST_SYS_PASSWORD:?set ANON_TEST_SYS_PASSWORD to the container SYS password}"
SYSCONN="sys/${SYSPWD}@${SVC} as sysdba"
WORK="$(mktemp -d)"
INV="$WORK/inventory.sql"
ONLY=("$@")

export MSYS_NO_PATHCONV=1          # keep Git Bash from rewriting container paths

PASSED=0
FAILED=0

say()     { printf '%s\n' "$*"; }
section() { say ""; say "=== $* ==="; }
ok()      { PASSED=$((PASSED + 1)); say "PASS  $*"; }
ko()      { FAILED=$((FAILED + 1)); say "FAIL  $*"; }
check()   { if [ "$2" = "$3" ]; then ok "$1"; else ko "$1   got [$2] expected [$3]"; fi; }
wanted()  { [ ${#ONLY[@]} -eq 0 ] && return 0; local s; for s in "${ONLY[@]}"; do [ "$s" = "$1" ] && return 0; done; return 1; }

# --- SQL*Plus in the container ------------------------------------------------
sync_tree() {
  docker exec "$CT" bash -c 'rm -rf /tmp/v4 && mkdir -p /tmp/v4' >/dev/null
  (cd "$V4" && tar cf - op config tests) | docker exec -i "$CT" bash -c 'cd /tmp/v4 && tar xf -'
}
sysfile() { docker exec -w /tmp/v4 "$CT" sqlplus -L -S "$SYSCONN" "$@"; }
# Setup SQL. Each statement on its own line: SQL*Plus ends a statement only at
# a ';' that ENDS a line. A failure is shown and counted, never swallowed.
sysrun()  { local out
            out=$(printf 'SET FEEDBACK OFF\nWHENEVER SQLERROR EXIT FAILURE\n%s\nEXIT\n' "$1" \
                    | docker exec -i -w /tmp/v4 "$CT" sqlplus -L -S "$SYSCONN" 2>&1) \
              || ko "setup SQL failed: $(printf '%s' "$out" | grep -m1 -E 'ORA-|SP2-')"; }
val()     { printf 'SET HEADING OFF FEEDBACK OFF PAGESIZE 0 VERIFY OFF LINESIZE 400\n%s;\nEXIT\n' "$1" \
              | docker exec -i -w /tmp/v4 "$CT" sqlplus -L -S "$SYSCONN" | tr -d '[:space:]'; }
# docker is a Windows program: hand it a Windows path, not a Git Bash one.
put_inventory() { docker cp "$(cygpath -w "$1")" "$CT:/tmp/v4/inv.sql" >/dev/null; }

# run MODE "ID x5" "DESC x5" "ATTR x5" APPROVE [MASTER TX] - switch order ENT PTF
# CPTY UNCL ACCT. MASTER and TX are the bank details of the account master data
# (MASK_BANK_ACCOUNT_DETAILS) and of the transactions
# (MASK_TRANSACTION_BANK_DETAILS): y unless given.
# Output goes to $WORK/last.log; the exit code is the orchestrator's.
RC=0
run() {
  local mode=$1 i d a
  read -r -a i <<< "$2"; read -r -a d <<< "$3"; read -r -a a <<< "$4"
  docker exec -w /tmp/v4/op "$CT" bash -c "mkdir -p logs && sqlplus -L /nolog @sql/00_run_op_anonymization.sql \
     '$SVC' '$SYSPWD' USERS USERS $mode ${i[*]} ${d[*]} ${a[*]} 1 n $5 /tmp/v4/inv.sql ${6:-y} ${7:-y}" > "$WORK/last.log" 2>&1
  RC=$?
}
run_all_on() { run EXECUTE "y y y y y" "y y y y y" "y y y y y" y; }
verify()     { docker exec -w /tmp/v4/op "$CT" sqlplus -L -S "$SYSCONN" @verify/verify_op_coverage.sql \
                 > "$WORK/verify.log" 2>&1
               RC=$?; }
# Counts the PASS/FAIL lines an assertion script prints. Read through a process
# substitution, not a pipe, so the counters are updated in THIS shell.
asserts()    { local line
               while IFS= read -r line; do
                  case "$line" in PASS*) PASSED=$((PASSED + 1)) ;; FAIL*) FAILED=$((FAILED + 1)) ;; esac
                  say "$line"
               done < <(sysfile "$@" | grep -E '^(PASS|FAIL)'); }
fresh()      { sysfile @tests/regression/fixture_schema.sql >/dev/null && sysfile @tests/regression/fixture_data.sql >/dev/null; }
# One session as SYS, fed its commands on its input as the wrapper feeds its
# worker: paths are relative to op/. Output in $WORK/session.log.
session()    { printf '%s\n' "CONNECT sys/\"$SYSPWD\"@$SVC AS SYSDBA" "$@" "EXIT" \
                 | docker exec -i -w /tmp/v4/op "$CT" sqlplus -L -S /nolog > "$WORK/session.log" 2>&1; }
last_run()   { val "SELECT MAX(run_id) FROM anon_meta.anon_run"; }
# results.sql for the last run, as the wrapper reads it: $WORK/results.txt.
results_of_last_run() {
  session "@sql/run/results.sql $(last_run)"
  grep '^ANON_R_' "$WORK/session.log" > "$WORK/results.txt"
}
# report.html, written from results.txt and a manifest by the wrapper's own
# code (anon_html.ps1): $WORK/run/report.html. Args: mode status verdict code
# [MASTER TX].
html_report() {
  rm -rf "$WORK/run" && mkdir -p "$WORK/run"
  cp "$WORK/results.txt" "$WORK/run/results.txt"
  # The two bank-detail choices: the wrappers always write them, and the
  # suite's runs make them y unless a scenario gives them (MASTER TX, as run).
  printf 'run=R-%06d\nmode=%s\ntool_version=test\ndatabase=XEPDB1\nstatus=%s\nverdict=%s\nexit_code=%s\nmask_bank_account_details=%s\nmask_transaction_bank_details=%s\n' \
         "$(last_run)" "$1" "$2" "$3" "$4" "${5:-y}" "${6:-y}" > "$WORK/run/manifest.txt"
  powershell.exe -NoProfile -ExecutionPolicy Bypass -Command "\$ErrorActionPreference = 'Stop'; . '$(cygpath -w "$V4/op/lib/anon_screen.ps1")';
     . '$(cygpath -w "$V4/op/lib/anon_html.ps1")'; \$null = Write-HtmlReport '$(cygpath -w "$WORK/run")'" \
     || ko "report.html could not be written"
}
# The same report.html written from the same files by the Linux wrapper's code
# (anon_html.awk), given the Windows launcher's texts: "same" when it is the
# page anon_html.ps1 wrote, line endings apart.
html_parity() {
  rm -rf "$WORK/run_awk" && mkdir -p "$WORK/run_awk"
  cp "$WORK/run/manifest.txt" "$WORK/run/results.txt" "$WORK/run_awk/"
  LC_ALL=C ANON_FOLDER="$WORK/run_awk" ANON_HTML_LAUNCHER='op\run_op_anonymization.bat' ANON_HTML_OPTION='/' \
    ANON_HTML_CONFIG='config\anonymization.ini' awk -f "$V4/op/lib/anon_results.awk" -f "$V4/op/lib/anon_html.awk"
  if cmp -s <(tr -d '\r' < "$WORK/run/report.html") <(tr -d '\r' < "$WORK/run_awk/report.html"); then echo same; else echo different; fi
}
# The end of the run on the screen from the files of html_report, by
# anon_screen.ps1 (end_screen.ps1) and by anon_end.awk: "same" when every line
# and its colour are. Args: status verdict colour.
end_parity() {
  local dry=0
  grep -q '^mode=DRYRUN' "$WORK/run/manifest.txt" && dry=1
  { printf '%s\n' "STATUS|$1" "DRY|$dry" "TNS|$SVC" 'LAUNCHER|op/run_op_anonymization.sh' 'WIDTH|100' "VERDICT|$2" "COLOR|$3" \
                  'OPTION|/' 'CONFIG|config\anonymization.ini' 'VERIFY|op\verify\verify_op_coverage.sql'
    sed -n 's/^ANON_R_CHECK|/ANON_CHECK|/p' "$WORK/run/results.txt"; } > "$WORK/end_state.txt"
  powershell.exe -NoProfile -ExecutionPolicy Bypass -File "$(cygpath -w "$HERE/end_screen.ps1")" \
    "$(cygpath -w "$WORK/run/results.txt")" "$(cygpath -w "$WORK/end_state.txt")" | tr -d '\r' > "$WORK/end_ps.txt"
  LC_ALL=C ANON_RESULTS="$WORK/run/results.txt" ANON_STATE="$WORK/end_state.txt" \
    awk -f "$V4/op/lib/anon_results.awk" -f "$V4/op/lib/anon_end.awk" > "$WORK/end_awk.txt"
  if [ -s "$WORK/end_awk.txt" ] && cmp -s "$WORK/end_ps.txt" "$WORK/end_awk.txt"; then echo same; else echo different; fi
}
# The Linux wrapper, op/run_op_anonymization.sh, in the container on the
# synced tree: lx <name> [options...]. Its output in $WORK/lx_<name>.out, its
# exit code in RC. LX_INPUT: a file in the container for its input.
lx() {
  local name=$1; shift
  docker exec -e ANON_SYS_PASSWORD="${LX_SYS_PASSWORD:-$SYSPWD}" -e LX_INPUT="${LX_INPUT:-/dev/null}" \
    -w /tmp/v4 "$CT" bash -c 'op/run_op_anonymization.sh "$@" < "$LX_INPUT"' lx "$@" > "$WORK/lx_$name.out" 2>&1
  RC=$?
}
# What the last run folder of the Linux wrapper says: lx_folder <file> <pattern>
# counts the matching lines of one of its files.
lx_folder() { docker exec "$CT" bash -c 'f=$(ls -d /tmp/v4/op/logs/*/ | tail -1) && grep -c -E "$2" "$f/$1"' lx "$@"; }
# The Linux wrapper in the background, as its own process group - as a
# terminal runs it: lx_start <name> [options...]; lx_signal <signal> sends a
# signal to that group, as Ctrl+C at the terminal does; lx_wait sets RC when it
# has ended. lx_until <pattern> waits until its output shows the pattern.
lx_start() {
  local name=$1; shift
  docker exec "$CT" bash -c 'rm -f /tmp/lx_bg.pid /tmp/lx_bg.rc /tmp/lx_bg.out' > /dev/null
  docker exec -d -e ANON_SYS_PASSWORD="$SYSPWD" -w /tmp/v4 "$CT" bash -c \
    'set -m; op/run_op_anonymization.sh "$@" > /tmp/lx_bg.out 2>&1 < /dev/null & echo $! > /tmp/lx_bg.pid; wait $!; echo $? > /tmp/lx_bg.rc' lx "$@"
  LX_BG=$name
}
lx_until()  { local i; for i in $(seq 240); do docker exec "$CT" grep -q -E "$1" /tmp/lx_bg.out 2> /dev/null && return 0; sleep 1; done; return 1; }
lx_signal() { docker exec "$CT" bash -c 'kill -s "$1" -- "-$(cat /tmp/lx_bg.pid)"' lx "$1"; }
lx_wait()   { local i; for i in $(seq 900); do docker exec "$CT" test -s /tmp/lx_bg.rc && break; sleep 1; done
              RC=$(docker exec "$CT" cat /tmp/lx_bg.rc 2> /dev/null)
              docker exec "$CT" cat /tmp/lx_bg.out > "$WORK/lx_$LX_BG.out" 2> /dev/null; }
# Raw data again, the metadata kept: what a re-import of the same client does.
reload_raw() {
  sysrun "BEGIN
            FOR t IN (SELECT table_name FROM dba_tables WHERE owner = 'OP' AND table_name <> 'ANON_FIXTURE_MARKER') LOOP
               EXECUTE IMMEDIATE 'DELETE FROM op.' || t.table_name;
            END LOOP;
            COMMIT;
          END;
          /"
  sysfile @tests/regression/fixture_data.sql >/dev/null
}

# --- Setup --------------------------------------------------------------------
section "setup"
docker exec "$CT" true 2>/dev/null || { say "container $CT is not running - see README.md"; exit 1; }
powershell.exe -NoProfile -Command "& '$(cygpath -w "$V4/op/run_op_anonymization.bat")' /inventory '$(cygpath -w "$INV")'" >/dev/null \
  || { say "could not build the inventory with run_op_anonymization.bat /inventory"; exit 1; }
check "the batch file builds the inventory from the shipped CSVs" "$(grep -c '^INSERT INTO anon_meta.anon_inventory' "$INV")" "831"
sync_tree
put_inventory "$INV"

# --- S0 ---------------------------------------------------------------------------
if wanted S0; then
  section "S0 design checks - sections 7 and 7A (SELECT only)"
  asserts @tests/regression/design_checks.sql
fi

# --- S1 ---------------------------------------------------------------------------
if wanted S1; then
  section "S1 core fixture: dry run, then every switch on"
  fresh
  run DRYRUN "y y y y y" "y y y y y" "y y y y y" y; check "dry run completes" "$RC" "0"
  check "dry run changed nothing" "$(val "SELECT COUNT(*) FROM op.tiers WHERE code = 'ENTN'")" "1"
  check "dry run persisted no mapping and froze no classification" \
        "$(val "SELECT (SELECT COUNT(*) FROM anon_meta.code_map) + (SELECT COUNT(*) FROM anon_meta.identity_inventory) FROM dual")" "0"
  check "dry run estimated against its plan (tiers.code: 15 rows)" \
        "$(grep -c 'tiers.code[[:space:]]*DRYRUN[[:space:]]*15 rows would change' "$WORK/last.log")" "1"
  run_all_on; check "EXECUTE completes" "$RC" "0"
  verify;     check "verification: PASS" "$RC" "0"
  asserts @tests/regression/assert_core.sql
fi

# --- S2 ---------------------------------------------------------------------------
if wanted S2; then
  section "S2 second run on the same data changes nothing"
  wanted S1 || { fresh; run_all_on; }
  sysrun "CREATE TABLE anon_meta.s2_before AS SELECT category, old_code, new_code FROM anon_meta.code_map;"
  run_all_on; check "second EXECUTE completes" "$RC" "0"
  check "no translation changed or was added" \
        "$(val "SELECT COUNT(*) FROM (SELECT category, old_code, new_code FROM anon_meta.code_map
                MINUS SELECT * FROM anon_meta.s2_before) ")" "0"
  check "no data row rewritten" \
        "$(val "SELECT NVL(SUM(rows_affected), 0) FROM anon_meta.anon_step_log WHERE run_id = (SELECT MAX(run_id)
                FROM anon_meta.anon_run) AND phase IN ('CODE', 'NULL_OUT', 'DESCRIPTION', 'SELF_CODE')")" "0"
  check "every identity found already recorded" "$(grep -c 'found this run [.]* 0[[:space:]]*already recorded 25' "$WORK/last.log")" "1"
  verify; check "verification: PASS" "$RC" "0"
  sysrun "DROP TABLE anon_meta.s2_before PURGE;"
fi

# --- S3 ---------------------------------------------------------------------------
if wanted S3; then
  section "S3 structure-only account nodes need approval"
  fresh
  run DRYRUN "y y y y y" "y y y y y" "y y y y y" n; check "dry run refuses: scope review" "$RC" "1"
  run EXECUTE "y y y y y" "y y y y y" "y y y y y" n; check "EXECUTE refuses before any update" "$RC" "1"
  check "the refusal names the scope decision" "$(grep -c 'APPROVE_STRUCTURE_ONLY_ACCOUNTS=y' "$WORK/last.log")" "1"
  check "nothing renamed, nothing persisted" \
        "$(val "SELECT (SELECT COUNT(*) FROM op.tiers WHERE code = 'ENTN') || '/' || (SELECT COUNT(*) FROM anon_meta.code_map)
                || '/' || (SELECT COUNT(*) FROM anon_meta.identity_inventory) FROM dual")" "1/0/0"
  # Left unset, they are allowed: the default is y. (The two bank-detail
  # choices have no default: they are given.)
  sysrun "BEGIN op.anon_engine.configure(p_mode => 'DRYRUN', p_mask_master_details => 'y', p_mask_tx_details => 'y'); op.anon_engine.start_run; op.anon_engine.finish_run('COMPLETED'); END;
          /"
  check "left unset, structure-only accounts are allowed (default y)" \
        "$(val "SELECT CASE WHEN INSTR(config_json, 'approve_structure_only_accounts\":\"Y') > 0 THEN 'Y' ELSE 'N' END
                FROM anon_meta.anon_run WHERE run_id = (SELECT MAX(run_id) FROM anon_meta.anon_run)")" "Y"
fi

# --- S4 ---------------------------------------------------------------------------
if wanted S4; then
  section "S4 values whose domain cannot be established are left for review"
  fresh; sysfile @tests/regression/fixture_review.sql >/dev/null
  run_all_on; check "EXECUTE completes" "$RC" "0"
  check "two review items logged: the two MIXED columns" \
        "$(val "SELECT LISTAGG(object_name, ',') WITHIN GROUP (ORDER BY object_name) FROM anon_meta.anon_step_log
                WHERE status = 'REVIEW' AND run_id = (SELECT MAX(run_id) FROM anon_meta.anon_run)")" \
        "histo_operation.clearing_member[partyANDaccount],ventiler_compte.valeur_1[partyANDaccount]"
  verify; check "verification: REVIEW REQUIRED" "$RC" "3"
  check "party-and-account text unchanged in MIXED columns" \
        "$(val "SELECT (SELECT COUNT(*) FROM op.ventiler_compte WHERE valeur_1 = 'SHRD') + (SELECT COUNT(*) FROM op.histo_operation WHERE clearing_member = 'SHRD') FROM dual")" "2"
  # Part 2, items 4 and 5: no longer for review.
  check "nodes on another screen keep their code, and are not left for review" \
        "$(val "SELECT COUNT(*) FROM op.structure WHERE ecran = 'w_autre' AND code IN ('OSCN', 'EOSC')")" "2"
  check "a parent that is a party node AND an account node: the one in the child's own tree" \
        "$(val "SELECT COUNT(*) FROM op.structure s JOIN anon_meta.code_map c ON c.new_code = s.pere
                WHERE s.structure = 'Compte' AND c.category = 'BANK_ACCOUNT' AND c.old_code = 'SHRD'
                AND s.code = (SELECT new_code FROM anon_meta.code_map WHERE old_code = 'AMBC')")" "1"
  check "a party seen only on another screen is X_ NO_PARTY_SCREEN" \
        "$(val "SELECT category || '/' || x_reason FROM anon_meta.identity_inventory WHERE domain = 'PARTY' AND old_code = 'OSCN'")" \
        "UNCLASSIFIED_PARTY/NO_PARTY_SCREEN"
fi

# --- S5 ---------------------------------------------------------------------------
if wanted S5; then
  section "S5 the eight switch combinations, every category"
  for combo in "n n n" "n n y" "n y n" "n y y" "y n n" "y n y" "y y n" "y y y"; do
    read -r i d a <<< "$combo"
    fresh
    run EXECUTE "$i $i $i $i $i" "$d $d $d $d $d" "$a $a $a $a $a" y; check "[$i/$d/$a] EXECUTE completes" "$RC" "0"
    verify; check "[$i/$d/$a] verification: $([ "$combo" = 'y y y' ] && echo PASS || echo INCOMPLETE)" "$RC" \
                  "$([ "$combo" = 'y y y' ] && echo 0 || echo 4)"
    asserts @tests/regression/assert_switches.sql "$i" "$d" "$a"
  done
fi

# --- S6 ---------------------------------------------------------------------------
if wanted S6; then
  section "S6 new inputs extend an existing map; nothing is renumbered"
  fresh; run_all_on
  sysrun "CREATE TABLE anon_meta.s6_before AS SELECT category, old_code, new_code FROM anon_meta.code_map;
          INSERT INTO op.compte_banque (code, description) VALUES ('NEWACC', 'New account');
          INSERT INTO op.tiers (code, flag_portefeuille, description) VALUES ('NEWPTY', 'N', 'New party');
          INSERT INTO op.structure (code, structure, ecran) VALUES ('NEWPTY', 'Compte', 'w_tiers');
          INSERT INTO op.compte_regle (id, entite, compte) VALUES (9, 'NEWPTY', 'NEWACC');
          COMMIT;"
  run_all_on; check "EXECUTE completes" "$RC" "0"
  check "existing translations unchanged" \
        "$(val "SELECT COUNT(*) FROM anon_meta.s6_before b WHERE NOT EXISTS (SELECT 1 FROM anon_meta.code_map c
                WHERE c.category = b.category AND c.old_code = b.old_code AND c.new_code = b.new_code)")" "0"
  check "new account appended after the existing ones" \
        "$(val "SELECT new_code FROM anon_meta.code_map WHERE category = 'BANK_ACCOUNT' AND old_code = 'NEWACC'")" "CB_0000008"
  # The counterparties already mapped: CPTC, CPTN and NSTN (archived, item 7).
  check "new party classified and appended" \
        "$(val "SELECT new_code FROM anon_meta.code_map WHERE old_code = 'NEWPTY'")" "T_0000004"
  check "its reference renamed" "$(val "SELECT entite || '/' || compte FROM op.compte_regle WHERE id = 9")" "T_0000004/CB_0000008"
  verify; check "verification: PASS" "$RC" "0"
  sysrun "DROP TABLE anon_meta.s6_before PURGE;"
fi

# --- S7 ---------------------------------------------------------------------------
if wanted S7; then
  section "S7 raw data re-imported, maps kept, one category switched off"
  fresh; run_all_on
  sysrun "CREATE TABLE anon_meta.s7_before AS SELECT category, old_code, new_code FROM anon_meta.code_map;"
  reload_raw
  run EXECUTE "n y y y y" "n y y y y" "n y y y y" y; check "EXECUTE completes" "$RC" "0"
  check "entity identifiers kept" "$(val "SELECT COUNT(*) FROM op.tiers WHERE code IN ('ENTN', 'EOVL', 'EDUP', 'SHRD', 'Z')")" "5"
  check "entity labels kept" "$(val "SELECT description FROM op.tiers WHERE code = 'ENTN'")" "EntityNLtd"
  check "the other categories reuse their earlier translations" \
        "$(val "SELECT COUNT(*) FROM op.tiers t JOIN anon_meta.s7_before b ON b.new_code = t.code AND b.category <> 'ENTITY'")" "10"
  check "entity translations preserved, not used" "$(val "SELECT COUNT(*) FROM anon_meta.code_map WHERE category = 'ENTITY'")" "5"
  check "EPF no longer lists the kept entities" \
        "$(val "SELECT COUNT(*) FROM atrace.ref_tables_modif r JOIN anon_meta.code_map c ON c.new_code = r.new_value AND c.category = 'ENTITY'")" "0"
  verify; check "verification: INCOMPLETE" "$RC" "4"
  sysrun "DROP TABLE anon_meta.s7_before PURGE;"
fi

# --- S8 ---------------------------------------------------------------------------
if wanted S8; then
  section "S8 X_ party whose master data is repaired later keeps its X_"
  # NSTO: flag O and no structure node - X_ (a portfolio needs its w_tiers
  # node). Its node is added later: today it would be a portfolio.
  fresh; run_all_on
  x_before="$(val "SELECT new_code FROM anon_meta.code_map WHERE category = 'UNCLASSIFIED_PARTY' AND old_code = 'NSTO'")"
  reload_raw
  sysrun "INSERT INTO op.structure (code, structure, ecran) VALUES ('NSTO', 'Entite', 'w_tiers');
          COMMIT;"
  run_all_on; check "EXECUTE completes" "$RC" "0"
  check "recorded category kept" "$(val "SELECT category FROM anon_meta.identity_inventory WHERE domain = 'PARTY' AND old_code = 'NSTO'")" "UNCLASSIFIED_PARTY"
  check "master and new node carry the same X_" \
        "$(val "SELECT (SELECT COUNT(*) FROM op.tiers WHERE code = '$x_before') + (SELECT COUNT(*) FROM op.structure WHERE code = '$x_before') FROM dual")" "2"
  check "no second translation for it" "$(val "SELECT COUNT(*) FROM anon_meta.code_map WHERE old_code = 'NSTO'")" "1"
  check "the drift is reported" "$(grep -c 'would be classified differently today' "$WORK/last.log")" "1"
  verify; check "verification: REVIEW REQUIRED (drift)" "$RC" "3"
fi

# --- S9 ---------------------------------------------------------------------------
if wanted S9; then
  section "S9 data already anonymized, mapping lost"
  fresh
  sysrun "UPDATE op.tiers SET code = 'E_0000001' WHERE code = 'ENTN';
          COMMIT;"
  run_all_on; check "EXECUTE refuses before any update" "$RC" "1"
  check "the refusal says why" "$(grep -c 'already anonymized without' "$WORK/last.log")" "1"
  check "nothing renamed" "$(val "SELECT COUNT(*) FROM op.tiers WHERE code LIKE '%\_0%' ESCAPE '\'")" "1"
fi

# --- S10 --------------------------------------------------------------------------
if wanted S10; then
  section "S10 data anonymized by the previous version - provenance not trusted"
  fresh
  run DRYRUN "y y y y y" "y y y y y" "y y y y y" y      # creates anon_meta
  sysrun "INSERT INTO anon_meta.code_map (category, old_code, new_code) VALUES ('ENTITY', 'ENTN', 'E_0000099');
          INSERT INTO anon_meta.code_map (category, old_code, new_code) VALUES ('BANK_ACCOUNT', 'SHRD', 'CB_0000099');
          UPDATE op.tiers SET code = 'CB_0000099' WHERE code = 'SHRD';
          COMMIT;"
  run_all_on; check "EXECUTE refuses: a party master holds an account replacement" "$RC" "1"
  check "the refusal says why" "$(grep -c 'not their own domain' "$WORK/last.log")" "1"
fi

# --- S11 --------------------------------------------------------------------------
if wanted S11; then
  section "S11 maps left by the previous version, on raw data"
  fresh
  run DRYRUN "y y y y y" "y y y y y" "y y y y y" y
  sysrun "INSERT INTO anon_meta.code_map (category, old_code, new_code) VALUES ('ENTITY', 'CPTC', 'E_0000050');
          INSERT INTO anon_meta.code_map (category, old_code, new_code) VALUES ('COUNTERPARTY', 'CPTC', 'T_0000050');
          INSERT INTO anon_meta.code_map (category, old_code, new_code) VALUES ('COUNTERPARTY', 'NMCP', 'T_0000070');
          COMMIT;"
  run_all_on; check "EXECUTE completes" "$RC" "0"
  check "two earlier translations: the one matching the category is reused" \
        "$(val "SELECT new_value FROM atrace.ref_tables_modif WHERE table_name = 'tiers' AND old_value = 'CPTC'")" "T_0000050"
  check "the other one is superseded, never used" "$(val "SELECT COUNT(*) FROM op.tiers WHERE code = 'E_0000050'")" "0"
  check "a single earlier translation is kept even if the category changed" \
        "$(val "SELECT COUNT(*) FROM op.structure WHERE code = 'T_0000070'")" "1"
  check "new translations continue after the existing numbers" \
        "$(val "SELECT new_code FROM anon_meta.code_map WHERE category = 'COUNTERPARTY' AND old_code = 'CPTN'")" "T_0000071"
  verify; check "verification: REVIEW REQUIRED (recorded category differs)" "$RC" "3"
fi

# --- S12 --------------------------------------------------------------------------
if wanted S12; then
  section "S12 incompatible earlier party maps stop the run"
  fresh
  run DRYRUN "y y y y y" "y y y y y" "y y y y y" y
  sysrun "INSERT INTO anon_meta.code_map (category, old_code, new_code) VALUES ('ENTITY', 'NMCP', 'E_0000060');
          INSERT INTO anon_meta.code_map (category, old_code, new_code) VALUES ('COUNTERPARTY', 'NMCP', 'T_0000060');
          COMMIT;"
  run_all_on; check "EXECUTE refuses before any update" "$RC" "1"
  check "the refusal says why" "$(grep -c 'none matches their category' "$WORK/last.log")" "1"
fi

# --- S13 --------------------------------------------------------------------------
if wanted S13; then
  section "S13 the previous version's metadata schema is migrated in place"
  fresh; sysfile @tests/regression/legacy_metadata.sql >/dev/null
  run_all_on; check "EXECUTE completes on migrated metadata" "$RC" "0"
  check "code_map gained run_id and id_applied" \
        "$(val "SELECT COUNT(*) FROM dba_tab_columns WHERE owner = 'ANON_META' AND table_name = 'CODE_MAP' AND column_name IN ('RUN_ID', 'ID_APPLIED')")" "2"
  check "the untyped code_map_any is gone" "$(val "SELECT COUNT(*) FROM dba_tables WHERE owner = 'ANON_META' AND table_name = 'CODE_MAP_ANY'")" "0"
  check "anon_step_log gained x_rows" \
        "$(val "SELECT COUNT(*) FROM dba_tab_columns WHERE owner = 'ANON_META' AND table_name = 'ANON_STEP_LOG' AND column_name = 'X_ROWS'")" "1"
  check "the inventory accepts the new categories" \
        "$(val "SELECT COUNT(*) FROM anon_meta.anon_inventory WHERE category IN ('PARTY', 'MIXED', 'NODE_ROLE')")" "425"
  check "anon_inventory gained the column options" \
        "$(val "SELECT COUNT(*) FROM dba_tab_columns WHERE owner = 'ANON_META' AND table_name = 'ANON_INVENTORY'
                AND column_name IN ('HARVEST', 'ROW_SCOPE', 'GROUP_BY', 'FOLDER_TREES')")" "4"
  check "the live view's objects were added: anon_progress, anon_check, step_id, the run's version" \
        "$(val "SELECT (SELECT COUNT(*) FROM dba_tables WHERE owner = 'ANON_META' AND table_name IN ('ANON_PROGRESS', 'ANON_CHECK'))
                || '/' || (SELECT COUNT(*) FROM dba_tab_columns WHERE owner = 'ANON_META'
                            AND (table_name, column_name) IN (('ANON_STEP_LOG', 'STEP_ID'), ('ANON_RUN', 'TOOL_VERSION'),
                                                              ('ANON_RUN', 'STOP_REQUESTED'), ('UNCLASSIFIED_REASON', 'BRIEF'))) FROM dual")" "2/4"
  check "anon_run accepts the statuses REFUSED, CANCELLED and STOPPED" \
        "$(val "SELECT COUNT(*) FROM dba_constraints WHERE owner = 'ANON_META' AND constraint_name = 'CK_ANON_RUN_STATUS'
                AND search_condition_vc LIKE '%REFUSED%' AND search_condition_vc LIKE '%CANCELLED%' AND search_condition_vc LIKE '%STOPPED%'")" "1"
  check "the earlier run record is kept" "$(val "SELECT COUNT(*) FROM anon_meta.anon_run WHERE config_json LIKE '%min_code_length%'")" "1"
  verify; check "verification: PASS" "$RC" "0"
fi

# --- S14 --------------------------------------------------------------------------
if wanted S14; then
  section "S14 the inventory is validated, every listed column processed"
  inv_with() { cp "$INV" "$WORK/inv_extra.sql"; sed -i '/^COMMIT;/d;/^SET DEFINE ON/d' "$WORK/inv_extra.sql"
               printf '%s\nCOMMIT;\nSET DEFINE ON\n' "$1" >> "$WORK/inv_extra.sql"; put_inventory "$WORK/inv_extra.sql"; }
  row() { printf "INSERT INTO anon_meta.anon_inventory (table_name,column_name,rule,category,source,notes,seq) VALUES ('%s','%s','%s','%s','CUSTOM',NULL,%s);" "$@"; }

  fresh; inv_with "$(row ANON_FIXTURE_EXTRA ONE_CHAR CODE ANY 9001)"
  run_all_on; check "ANY is refused" "$RC" "1"
  check "  ... with the rows named" "$(grep -c 'ANY is not accepted' "$WORK/last.log")" "1"

  fresh; inv_with "$(row ANON_FIXTURE_EXTRA ONE_CHAR CODE ENTITY 9001)"
  run_all_on; check "a single party category on CODE is refused" "$RC" "1"

  # One statement per line: SQL*Plus ends a statement only at a ';' that ends
  # a line - two on one line fail to load, which would look like a refusal.
  fresh; inv_with "DELETE FROM anon_meta.anon_inventory WHERE table_name = 'TIERS' AND column_name = 'CODE';
$(row TIERS CODE CODE BANK_ACCOUNT 9001)"
  run_all_on; check "tiers.code as BANK_ACCOUNT is refused" "$RC" "1"
  check "  ... with the reason" "$(grep -c 'tiers.code is the party master' "$WORK/last.log")" "1"

  fresh; inv_with "$(row ANON_FIXTURE_EXTRA ONE_CHAR CODE PARTY 9001)"
  run_all_on; check "a replacement that cannot fit stops preflight" "$RC" "1"
  check "  ... reported, not skipped" "$(grep -c 'TOO NARROW  anon_fixture_extra.one_char' "$WORK/last.log")" "1"

  fresh; inv_with "$(row ANON_FIXTURE_EXTRA LOCKED_NUM NULL_OUT NONE 9001)"
  run_all_on; check "a NOT NULL number with no masking value stops preflight" "$RC" "1"

  fresh; inv_with "$(row ANON_FIXTURE_EXTRA ONE_CHAR NULL_OUT NONE 9001)"
  run_all_on; check "a one-character free-text column is processed" "$RC" "0"
  check "  ... and emptied, not skipped as a checkbox" "$(val "SELECT NVL(one_char, '<empty>') FROM op.anon_fixture_extra")" "<empty>"
  verify; check "  ... and verified" "$RC" "0"

  # Column options in the notes ([no-harvest], [only-where], [group], [folders]).
  rown() { printf "INSERT INTO anon_meta.anon_inventory (table_name,column_name,rule,category,source,notes,seq) VALUES ('%s','%s','%s','%s','CUSTOM','%s',%s);" "$@"; }
  replace() { printf "DELETE FROM anon_meta.anon_inventory WHERE table_name = '%s' AND column_name = '%s';\n" "$1" "$2"; rown "$@"; }

  fresh; inv_with "$(replace COMPTE_REGLE ENTITE CODE PARTY '[no-harvst] a typo' 9001)"
  run_all_on; check "a misspelt column option is refused" "$RC" "1"
  check "  ... and named" "$(grep -c 'unknown option \[no-harvst\]' "$WORK/last.log")" "1"

  fresh; inv_with "$(replace COMPTE_REGLE ENTITE CODE PARTY '[group: id]' 9001)"
  run_all_on; check "[group: ...] on a column that is not MIXED is refused" "$RC" "1"
  check "  ... with the reason" "$(grep -c '\[group: ...\] is for CODE,MIXED columns' "$WORK/last.log")" "1"

  fresh; inv_with "$(replace COMPTE_REGLE COMPTE CODE BANK_ACCOUNT '[only-where: id in no_such_table.code where type = X]' 9001)"
  run_all_on; check "an [only-where: ...] that cannot be applied stops preflight" "$RC" "1"
  check "  ... reported, nothing changed" \
        "$(grep -c 'NO SCOPE    compte_regle.compte' "$WORK/last.log")/$(val "SELECT COUNT(*) FROM op.tiers WHERE code = 'ENTN'")" "1/1"

  put_inventory "$INV"
fi

# --- S15 --------------------------------------------------------------------------
if wanted S15; then
  section "S15 a switch that is neither y nor n stops the run"
  fresh
  run EXECUTE "y maybe y y y" "y y y y y" "y y y y y" y; check "refused" "$RC" "1"
  check "  ... naming the switch" "$(grep -c 'ANONYMIZE_PORTFOLIO must be y or n' "$WORK/last.log")" "1"
  check "nothing renamed" "$(val "SELECT COUNT(*) FROM op.tiers WHERE code = 'ENTN'")" "1"
fi

# --- S16 --------------------------------------------------------------------------
if wanted S16; then
  section "S16 a dangling reference: captured by itself in a party column, confirmed in a MIXED one"
  fresh
  sysrun "INSERT INTO op.histo_operation (id, entite, contrepartie, clearing_member) VALUES (16, 'ENTN', 'GONE', 'GONEM');
          COMMIT;"
  run_all_on; check "EXECUTE completes" "$RC" "0"
  check "a party column's code with no master is captured: X_, missing master, reference only" \
        "$(val "SELECT category || '/' || x_reason || '/' || membership FROM anon_meta.identity_inventory WHERE domain = 'PARTY' AND old_code = 'GONE'")" \
        "UNCLASSIFIED_PARTY/MISSING_MASTER/REFERENCE_ONLY"
  check "  ... and its reference renamed" \
        "$(val "SELECT COUNT(*) FROM op.histo_operation h JOIN anon_meta.code_map c ON c.new_code = h.contrepartie AND c.old_code = 'GONE' WHERE h.id = 16")" "1"
  # A MIXED column says nothing of an unknown value's kind: not captured.
  check "in a MIXED column it stays as it is" "$(val "SELECT clearing_member FROM op.histo_operation WHERE id = 16")" "GONEM"
  verify; check "verification: PASS" "$RC" "0"
  check "  ... with a warning: the MIXED value, and the core fixture's EUR" \
        "$(val "SELECT bad_rows FROM anon_meta.verify_result WHERE status = 'WARN' AND check_name LIKE 'values that are no%'")" "2"
  sysrun "INSERT INTO anon_meta.confirmed_identity (domain, old_code, note) VALUES ('PARTY', 'GONEM', 'regression');
          COMMIT;"
  run_all_on; check "confirmed: EXECUTE completes" "$RC" "0"
  check "confirmed: X_, missing master, reference only" \
        "$(val "SELECT category || '/' || x_reason || '/' || membership FROM anon_meta.identity_inventory WHERE domain = 'PARTY' AND old_code = 'GONEM'")" \
        "UNCLASSIFIED_PARTY/MISSING_MASTER/REFERENCE_ONLY"
  check "  ... and renamed in the MIXED column" \
        "$(val "SELECT COUNT(*) FROM op.histo_operation h JOIN anon_meta.code_map c ON c.new_code = h.clearing_member AND c.old_code = 'GONEM' WHERE h.id = 16")" "1"
  verify; check "verification: PASS" "$RC" "0"
fi

# --- S17 --------------------------------------------------------------------------
if wanted S17; then
  section "S17 resume after a run that stopped partway"
  fresh; run_all_on
  # Put some originals back, as if the run had stopped before reaching them:
  # a reference, an account node and a party master.
  sysrun "UPDATE op.histo_operation SET entite = 'ENTN' WHERE id = 1;
          UPDATE op.structure SET code = 'SHRD' WHERE ecran = 'w_compte_banque'
             AND code = (SELECT new_code FROM anon_meta.code_map WHERE category = 'BANK_ACCOUNT' AND old_code = 'SHRD');
          UPDATE op.tiers SET code = 'CPTC' WHERE code = (SELECT new_code FROM anon_meta.code_map WHERE category = 'COUNTERPARTY' AND old_code = 'CPTC');
          COMMIT;"
  run_all_on; check "the resumed run completes" "$RC" "0"
  check "no identity was classified again" "$(grep -c 'found this run [.]* 0[[:space:]]' "$WORK/last.log")" "1"
  check "the restored originals got the same translations" \
        "$(val "SELECT (SELECT COUNT(*) FROM op.histo_operation h JOIN anon_meta.code_map c ON c.new_code = h.entite
                         WHERE h.id = 1 AND c.old_code = 'ENTN' AND c.category = 'ENTITY')
                    + (SELECT COUNT(*) FROM op.structure s JOIN anon_meta.code_map c ON c.new_code = s.code
                         WHERE s.ecran = 'w_compte_banque' AND c.old_code = 'SHRD' AND c.category = 'BANK_ACCOUNT')
                    + (SELECT COUNT(*) FROM op.tiers t JOIN anon_meta.code_map c ON c.new_code = t.code
                         WHERE c.old_code = 'CPTC' AND c.category = 'COUNTERPARTY') FROM dual")" "3"
  verify; check "verification: PASS" "$RC" "0"
fi

# --- S18 --------------------------------------------------------------------------
if wanted S18; then
  section "S18 an account node is any node on w_compte_banque, whatever its classification"
  fresh
  sysrun "INSERT INTO op.compte_banque (code, flag_gere, description) VALUES ('BKNC', 'O', 'Account, node not Compte');
          INSERT INTO op.structure (code, structure, ecran, pere, description) VALUES ('BKNC', 'Banque', 'w_compte_banque', 'ENTN', 'Bank node');
          INSERT INTO op.structure (code, structure, ecran, pere, description) VALUES ('BKNS', NULL, 'w_compte_banque', 'BKNC', 'No class, no master');
          COMMIT;"
  run_all_on; check "EXECUTE completes" "$RC" "0"
  check "both nodes are bank-account identities, not other-screen nodes" \
        "$(val "SELECT LISTAGG(old_code || '/' || membership, ',') WITHIN GROUP (ORDER BY old_code)
                FROM anon_meta.identity_inventory WHERE domain = 'ACCOUNT' AND old_code IN ('BKNC', 'BKNS')")" \
        "BKNC/BOTH,BKNS/STRUCTURE_ONLY"
  check "the node and its master hold the same CB_" \
        "$(val "SELECT (SELECT COUNT(*) FROM op.structure s JOIN anon_meta.code_map c ON c.new_code = s.code
                         WHERE s.ecran = 'w_compte_banque' AND c.category = 'BANK_ACCOUNT' AND c.old_code = 'BKNC')
                    + (SELECT COUNT(*) FROM op.compte_banque b JOIN anon_meta.code_map c ON c.new_code = b.code
                         WHERE c.category = 'BANK_ACCOUNT' AND c.old_code = 'BKNC') FROM dual")" "2"
  check "the node with no classification and no master got its own CB_" \
        "$(val "SELECT COUNT(*) FROM op.structure s JOIN anon_meta.code_map c ON c.new_code = s.code
                WHERE c.category = 'BANK_ACCOUNT' AND c.old_code = 'BKNS'")" "1"
  check "its parent, an account node, got the account translation" \
        "$(val "SELECT COUNT(*) FROM op.structure s JOIN anon_meta.code_map c ON c.new_code = s.pere
                WHERE c.category = 'BANK_ACCOUNT' AND c.old_code = 'BKNC'")" "1"
  check "their labels masked" "$(val "SELECT COUNT(*) FROM op.structure WHERE description IN ('Bank node', 'No class, no master')")" "0"
  check "nothing left for review" "$(val "SELECT COUNT(*) FROM anon_meta.anon_step_log WHERE status = 'REVIEW'
        AND run_id = (SELECT MAX(run_id) FROM anon_meta.anon_run)")" "0"
  verify; check "verification: PASS" "$RC" "0"
fi

# --- S19 --------------------------------------------------------------------------
if wanted S19; then
  section "S19 unclassified parties are reported by reason and by table"
  fresh; sysfile @tests/regression/fixture_review.sql >/dev/null     # adds a NO_PARTY_SCREEN party
  x_codes='NMEN|NMCP|NSTN|NSTO|NFLG|IFLG|NCLN|OSCN'
  # Missing master: NMEN and NMCP (w_tiers nodes), and X (only in a party column).
  # No structure: NSTO only - NSTN, flag N, is an archived counterparty (item 7).
  by_reason() { grep -cE '^ +(missing master +3 +0 +2 +0 +1|no structure +1 +1 +0 +0 +0|no party screen +1 +1 +0 +1 +0|unknown flag +2 +2 +2 +0 +0|unknown classification +1 +1 +1 +0 +0) *$' "$WORK/last.log"; }
  # The SQL the dry run printed under "-- <reason>", up to its ';'.
  printed_query() { awk -v lbl="$1" '$0 ~ "^ +-- " lbl " *$" {on = 1; next} on {print; if ($0 ~ /; *$/) exit}' "$WORK/last.log" | sed 's/; *$//'; }

  run DRYRUN "y y y y y" "y y y y y" "y y y y y" y; check "dry run completes" "$RC" "0"
  check "dry run: X_ parties counted by reason and where found" "$(by_reason)" "5"
  check "  ... each reason in words" "$(grep -c 'Why they are X_:' "$WORK/last.log")" "1"
  check "  ... what would classify them" "$(grep -c 'Before the real run, fix the data or leave them X_:' "$WORK/last.log")" "1"
  check "  ... and one query per reason" "$(grep -c "p.x_reason = '" "$WORK/last.log")" "5"
  for pair in "missing master:3" "no structure:1" "no party screen:1" "unknown flag:2" "unknown classification:1"; do
    check "  ... the printed '${pair%%:*}' query runs and lists them" \
          "$(val "SELECT COUNT(*) FROM ($(printed_query "${pair%%:*}"))")" "${pair##*:}"
  done
  check "  ... X_ identifiers that would be renamed, by table" \
        "$(grep -cE 'tiers [.]+ 5 rows|structure [.]+ 5 rows|histo_operation [.]+ 2 rows|compte_regle [.]+ 1 row |total [.]+ 13 rows in 4 tables' "$WORK/last.log")" "5"
  check "  ... and no identifier in the run output" "$(grep -cwE "$x_codes" "$WORK/last.log")" "0"

  run_all_on; check "EXECUTE completes" "$RC" "0"
  check "EXECUTE: X_ parties counted by reason, with the reason" \
        "$(( $(by_reason) + $(grep -c 'Why they are X_:' "$WORK/last.log") ))" "6"
  check "  ... no fixes and no queries" \
        "$(( $(grep -c 'Before the real run' "$WORK/last.log") + $(grep -c "p.x_reason = '" "$WORK/last.log") ))" "0"
  check "  ... X_ identifiers renamed by this run, by table" \
        "$(grep -cE 'renamed to X_ by this run, by table|total [.]+ 13 rows in 4 tables' "$WORK/last.log")" "2"
  check "  ... the same counts in the step log" \
        "$(val "SELECT SUM(x_rows) FROM anon_meta.anon_step_log WHERE phase = 'CODE'
                AND run_id = (SELECT MAX(run_id) FROM anon_meta.anon_run)")" "13"
  check "  ... and no identifier in the run output" "$(grep -cwE "$x_codes" "$WORK/last.log")" "0"
  verify; check "verification: REVIEW REQUIRED (the review fixture)" "$RC" "3"
  # The figures report.html is built from (results.sql), and report.html itself.
  results_of_last_run
  check "results: the reasons in words" \
        "$(grep -cE '^ANON_R_XWHY\|(MISSING_MASTER|UNKNOWN_FLAG)\|.*(tell a portfolio from an entity|not known whether the party is a portfolio)' "$WORK/results.txt")" "2"
  check "  ... the rows renamed, by table" "$(grep -cE '^ANON_R_XTABLE\|(tiers\|5|structure\|5|histo_operation\|2|compte_regle\|1)\|1$' "$WORK/results.txt")" "4"
  check "  ... and no identifier" "$(grep -cwE "$x_codes" "$WORK/results.txt")" "0"
  html_report EXECUTE COMPLETED 'REVIEW REQUIRED' 3
  check "report.html: an Unclassified parties section" "$(grep -c 'Unclassified parties (X_)</h2>' "$WORK/run/report.html")" "1"
  check "  ... the reasons in words" "$(grep -cE 'tell a portfolio from an entity|not known whether the party is a portfolio' "$WORK/run/report.html")" "1"
  check "  ... the rows renamed, by table" "$(grep -c 'Where their X_ values went: 13 rows in 4 tables' "$WORK/run/report.html")" "1"
  check "  ... the verdict" "$(grep -c 'class="badge">Done, review required<' "$WORK/run/report.html")" "1"
  check "  ... and no identifier" "$(grep -cwE "$x_codes" "$WORK/run/report.html")" "0"
  check "  ... and the Linux wrapper writes the same page" "$(html_parity)" "same"
  check "the end of the run on the screen: the same on Windows and on Linux" "$(end_parity COMPLETED 'REVIEW REQUIRED' Yellow)" "same"

  fresh
  run EXECUTE "y y y n y" "y y y y y" "y y y y y" y; check "renaming of X_ off: EXECUTE completes" "$RC" "0"
  check "  ... the output says their codes are kept" \
        "$(grep -cE 'ANONYMIZE_UNCLASSIFIED_PARTY=n: their codes are kept|none - ANONYMIZE_UNCLASSIFIED_PARTY=n keeps their codes' "$WORK/last.log")" "2"
fi

# --- S20 --------------------------------------------------------------------------
if wanted S20; then
  section "S20 part 2: codes found only in references, the structure tree by tree, MIXED breakdowns"
  fresh; sysfile @tests/regression/fixture_part2.sql >/dev/null
  laststep() { val "SELECT LISTAGG(status || ':' || rows_affected, ',') WITHIN GROUP (ORDER BY status)
                    FROM anon_meta.anon_step_log WHERE object_name = '$1'
                     AND run_id = (SELECT MAX(run_id) FROM anon_meta.anon_run)"; }

  run DRYRUN "y y y y y" "y y y y y" "y y y y y" y; check "dry run completes" "$RC" "0"
  check "dry run: codes found only in references, by domain" \
        "$(grep -cE 'parties \(X_, missing master\) [.]+ 3 +in 2 columns, 3 rows|bank accounts \(CB_\) [.]+ 2 +in 1 column, 2 rows' "$WORK/last.log")" "2"
  check "  ... and by column" \
        "$(grep -cE 'compte_regle.entite [.]+ party +2 codes +2 rows|compte_regle.compte [.]+ account +2 codes +2 rows|histo_operation.contrepartie [.]+ party +1 code +1 row' "$WORK/last.log")" "3"
  # Z on another screen (w_titre); SHRD and BKONLY (Compta) and CPTN
  # (PosteFlux), folder rows named after a client: configuration, kept.
  check "dry run: the nodes that keep a client's code by design, counted" \
        "$(grep -cE 'on another screen [.]+ 1$|no-screen configuration folders [.]+ 3$' "$WORK/last.log")" "2"
  # No folder is renamed, so the BKONLY and ACTIF folders keep their parent
  # SHRD in Compta. The children that follow their parent: KIDP under SHRD in
  # Entite, KIDA under SHRD in Compte.
  check "dry run: no folder renamed; the children that follow their parent" \
        "$(laststep 'structure.code [folders]'),$(laststep 'structure.pere [parent in its tree]')" ",DRYRUN:2"
  check "dry run: the values of a MIXED breakdown settled by their group" \
        "$(laststep 'ventiler_compte.valeur_1 [party AND account, by group]')" "DRYRUN:2"
  check "  ... and nothing left for review" \
        "$(val "SELECT COUNT(*) FROM anon_meta.anon_step_log WHERE status = 'REVIEW' AND run_id = (SELECT MAX(run_id) FROM anon_meta.anon_run)")" "0"
  check "  ... and no identifier in the run output" "$(grep -cwE 'GONEP|GONEA|KIDP|KIDA' "$WORK/last.log")" "0"

  run_all_on; check "EXECUTE completes" "$RC" "0"
  verify; check "verification: PASS" "$RC" "0"
  asserts @tests/regression/assert_part2.sql

  run_all_on; check "a second run completes" "$RC" "0"
  check "  ... and rewrites nothing" \
        "$(val "SELECT NVL(SUM(rows_affected), 0) FROM anon_meta.anon_step_log WHERE run_id = (SELECT MAX(run_id)
                FROM anon_meta.anon_run) AND phase IN ('CODE', 'NULL_OUT', 'DESCRIPTION', 'SELF_CODE')")" "0"
  check "  ... and finds no new identity" "$(grep -c 'found this run [.]* 0[[:space:]]' "$WORK/last.log")" "1"
  verify; check "verification: PASS" "$RC" "0"
fi

# --- S21 --------------------------------------------------------------------------
if wanted S21; then
  section "S21 part 2: what is still left for review"
  fresh; sysfile @tests/regression/fixture_part2.sql >/dev/null
  # A breakdown of both kinds, a breakdown of nothing else, breakdowns of
  # codes of another kind (CONV_OT: SHRD among two such codes, kept; CONV_O1:
  # one other code only; CONV_OS: two values with no letter or digit), a row
  # with no breakdown code (never settled), and
  # parents that have no node in their child's tree and are a party AND an
  # account: SHRD is a party node and an account node in other trees, DUOP a
  # party node only, DUOA an account node only, DUON no node at all.
  sysrun "INSERT INTO op.ventiler_compte (id, code, valeur_1) VALUES (14, 'CONV_MX', 'CPTC');
          INSERT INTO op.ventiler_compte (id, code, valeur_1) VALUES (15, 'CONV_MX', 'BKONLY');
          INSERT INTO op.ventiler_compte (id, code, valeur_1) VALUES (16, 'CONV_MX', 'SHRD');
          INSERT INTO op.ventiler_compte (id, code, valeur_1) VALUES (17, 'CONV_SH', 'SHRD');
          INSERT INTO op.ventiler_compte (id, code, valeur_1) VALUES (18, 'CONV_OT', 'SHRD');
          INSERT INTO op.ventiler_compte (id, code, valeur_1) VALUES (19, 'CONV_OT', 'ABC1');
          INSERT INTO op.ventiler_compte (id, code, valeur_1) VALUES (20, 'CONV_OT', 'ABC2');
          INSERT INTO op.ventiler_compte (id, code, valeur_1) VALUES (21, 'CONV_O1', 'SHRD');
          INSERT INTO op.ventiler_compte (id, code, valeur_1) VALUES (22, 'CONV_O1', 'ABC3');
          INSERT INTO op.ventiler_compte (id, code, valeur_1) VALUES (23, 'CONV_OS', 'SHRD');
          INSERT INTO op.ventiler_compte (id, code, valeur_1) VALUES (24, 'CONV_OS', '*');
          INSERT INTO op.ventiler_compte (id, code, valeur_1) VALUES (25, 'CONV_OS', '-');
          INSERT INTO op.ventiler_compte (id, code, valeur_1) VALUES (26, NULL, 'SHRD');
          INSERT INTO op.structure (code, structure, ecran, pere) VALUES ('ORPH', 'Divers', 'w_autre', 'SHRD');
          INSERT INTO op.tiers (code, flag_portefeuille, flag_pp) VALUES ('DUOP', 'N', 'N');
          INSERT INTO op.tiers (code, flag_portefeuille, flag_pp) VALUES ('DUOA', 'N', 'N');
          INSERT INTO op.tiers (code, flag_portefeuille, flag_pp) VALUES ('DUON', 'N', 'N');
          INSERT INTO op.compte_banque (code, flag_gere) VALUES ('DUOP', 'O');
          INSERT INTO op.compte_banque (code, flag_gere) VALUES ('DUOA', 'O');
          INSERT INTO op.compte_banque (code, flag_gere) VALUES ('DUON', 'O');
          INSERT INTO op.structure (code, structure, ecran, pere) VALUES ('DUOP', 'Entite', 'w_tiers', NULL);
          INSERT INTO op.structure (code, structure, ecran, pere) VALUES ('DUOA', 'Compte', 'w_compte_banque', 'ENTN');
          INSERT INTO op.structure (code, structure, ecran, pere) VALUES ('ORPHP', 'Divers', 'w_autre', 'DUOP');
          INSERT INTO op.structure (code, structure, ecran, pere) VALUES ('ORPHA', 'Divers', 'w_autre', 'DUOA');
          INSERT INTO op.structure (code, structure, ecran, pere) VALUES ('ORPHN', 'Divers', 'w_autre', 'DUON');
          COMMIT;"
  reviewed() { val "SELECT LISTAGG(object_name || ':' || rows_affected, ',') WITHIN GROUP (ORDER BY object_name)
                    FROM anon_meta.anon_step_log WHERE status = 'REVIEW'
                     AND run_id = (SELECT MAX(run_id) FROM anon_meta.anon_run)"; }
  by_nodes() { val "SELECT NVL(MAX(status || ':' || rows_affected), 'none') FROM anon_meta.anon_step_log
                    WHERE object_name = 'structure.pere [parent not in its tree, by its nodes]'
                      AND run_id = (SELECT MAX(run_id) FROM anon_meta.anon_run)"; }
  # What the parents of ORPHP and ORPHA are, and what the party DUOP and the
  # account DUOA become.
  orphans() { val "SELECT (SELECT pere FROM op.structure WHERE code = 'ORPHP') || '/'
                       || (SELECT pere FROM op.structure WHERE code = 'ORPHA') FROM dual"; }
  their_nodes() { val "SELECT (SELECT new_code FROM anon_meta.identity_plan WHERE domain = 'PARTY' AND old_code = 'DUOP'
                                  AND run_id = (SELECT MAX(run_id) FROM anon_meta.anon_run)) || '/'
                           || (SELECT new_code FROM anon_meta.identity_plan WHERE domain = 'ACCOUNT' AND old_code = 'DUOA'
                                  AND run_id = (SELECT MAX(run_id) FROM anon_meta.anon_run)) FROM dual"; }
  expected_review='structure.pere[parentnotinitstree,partyANDaccount]:2,ventiler_compte.valeur_1[partyANDaccount]:5'
  kept_line() { grep -cE 'ventiler_compte[.]valeur_1 \[party AND account, kept\] +KEPT +1 rows: their group holds codes of another kind' "$WORK/last.log"; }

  run DRYRUN "y y y y y" "y y y y y" "y y y y y" y; check "dry run completes" "$RC" "0"
  check "dry run: two settled by their breakdown, the rest for review" \
        "$(val "SELECT rows_affected FROM anon_meta.anon_step_log WHERE object_name = 'ventiler_compte.valeur_1 [party AND account, by group]'
                AND run_id = (SELECT MAX(run_id) FROM anon_meta.anon_run)")/$(reviewed)" "2/$expected_review"
  check "  ... and two parents settled by their nodes in the other trees" "$(by_nodes)" "DRYRUN:2"
  check "  ... and one value kept: its breakdown holds codes of another kind" "$(kept_line)" "1"
  run_all_on; check "EXECUTE completes" "$RC" "0"
  check "  ... the same items left for review" "$(reviewed)" "$expected_review"
  check "  ... the same two parents settled, the same value kept" "$(by_nodes)/$(kept_line)" "OK:2/1"
  check "a breakdown of both kinds, one of nothing else, one with one other code only, one of no codes, none: left as they are" \
        "$(val "SELECT LISTAGG(id || '=' || valeur_1, ',') WITHIN GROUP (ORDER BY id) FROM op.ventiler_compte WHERE id IN (16, 17, 21, 23, 26)")" \
        "16=SHRD,17=SHRD,21=SHRD,23=SHRD,26=SHRD"
  check "a value among two codes of another kind in its breakdown: kept as it is, with them" \
        "$(val "SELECT LISTAGG(id || '=' || valeur_1, ',') WITHIN GROUP (ORDER BY id) FROM op.ventiler_compte WHERE id BETWEEN 18 AND 20")" \
        "18=SHRD,19=ABC1,20=ABC2"
  check "a parent with no node in its child's tree, a party AND an account, nodes of both kinds or none: left as it is" \
        "$(val "SELECT LISTAGG(code || '=' || pere, ',') WITHIN GROUP (ORDER BY code) FROM op.structure WHERE code IN ('ORPH', 'ORPHN')")" \
        "ORPH=SHRD,ORPHN=DUON"
  settled="$(orphans)"
  check "one that is a party node only, or an account node only, elsewhere: that kind's translation" \
        "$settled" "$(their_nodes)"
  check "  ... the one its node has" \
        "$(val "SELECT COUNT(*) FROM op.structure c JOIN op.structure p ON p.code = c.pere
                 WHERE c.code IN ('ORPHP', 'ORPHA') AND p.ecran IN ('w_tiers', 'w_compte_banque')
                   AND p.code NOT IN ('DUOP', 'DUOA')")" "2"
  check "the breakdowns of one kind are still settled" \
        "$(val "SELECT COUNT(*) FROM op.ventiler_compte WHERE id IN (11, 13) AND valeur_1 <> 'SHRD'")" "2"
  kept_info() { grep -c 'WARN     1 value(s) of ventiler_compte.valeur_1 are named like a party and an account, in groups of codes of another kind: kept as they are' "$WORK/verify.log"; }
  verify; check "verification: REVIEW REQUIRED, and the kept value is a note" "$RC/$(kept_info)" "3/1"

  # A copy an earlier version left for review: a new run on it settles the
  # parent, with the translation its node got in the earlier run.
  sysrun "UPDATE op.structure SET pere = 'DUOP' WHERE code = 'ORPHP';
          COMMIT;"
  run_all_on; check "a new run on a copy an earlier version left for review completes" "$RC" "0"
  check "  ... and settles that parent, as its node was" "$(by_nodes)/$(orphans)" "OK:1/$settled"
  check "  ... the rest is still left for review" "$(reviewed)" "$expected_review"
  verify; check "  ... verification: REVIEW REQUIRED" "$RC" "3"

  # The review items taken out: what is left is the value kept among codes of
  # another kind, and the verification passes - it reads the data, not the run.
  sysrun "DELETE FROM op.ventiler_compte WHERE id IN (16, 17, 21, 23, 26);
          DELETE FROM op.structure WHERE code IN ('ORPH', 'ORPHN');
          COMMIT;"
  verify; check "with only the kept value left: verification PASS, and the value is named as kept" "$RC/$(kept_info)" "0/1"
  check "  ... as a note for the end screen and report.html, outside the verdict" \
        "$(val "SELECT status || ':' || bad_rows FROM anon_meta.verify_result
                 WHERE check_name = 'ventiler_compte.valeur_1 [codes of another kind]'")" "WARN:1"
fi

# --- S22 --------------------------------------------------------------------------
if wanted S22; then
  section "S22 the run as run_op_anonymization.bat drives it: progress, checks, results, stop, recovery"
  fresh
  codes='ENTN|PCUS|CPTN|CPTC|EOVL|POVL|NFLG|IFLG|NSTN|NSTO|NCLN|NCLO|EDUP|SHRD|NMEN|NMCP|NODEONLY|BKDUP|CHLD|BKONLY|BKNULL'
  on='y y y y y y y y y y y y y y y'
  sysfile @op/sql/10_create_metadata_schema.sql USERS USERS > /dev/null
  # A dry run, script by script, in one session - as the wrapper's worker.
  session '@sql/run/session.sql' '@sql/30_install_engine.sql' '@sql/run/engine.sql' '@/tmp/v4/inv.sql' \
          '@sql/21_validate_inventory.sql' '@sql/run/inventory.sql' "@sql/run/start.sql DRYRUN $on 1 n y y y" \
          '@sql/run/plan.sql' '@sql/run/count.sql'
  run_id="$(last_run)"
  check "the session says where it is connected, as SYS, and that OP is there" \
        "$(grep -c '^ANON_SESSION|SYS|' "$WORK/session.log")/$(grep -c '^ANON_OWNER|1$' "$WORK/session.log")" "1/1"
  check "the engine is installed and says its version" "$(grep -cE '^ANON_ENGINE\|VALID\|VALID\|[0-9.]+$' "$WORK/session.log")" "1"
  check "the inventory, against this database" "$(grep -cE '^ANON_INVENTORY\|831\|815\|16\|' "$WORK/session.log")" "1"
  check "start.sql opens the run" "$(grep -c "^ANON_RUN|$run_id|" "$WORK/session.log")" "1"
  check "plan.sql prints the eight checks, the identities and the scope" \
        "$(grep -c '^ANON_CHECK|' "$WORK/session.log")/$(grep -c '^ANON_IDENTITIES|18|7|25|0$' "$WORK/session.log")/$(grep -c '^ANON_SCOPE|' "$WORK/session.log")" "8/1/1"
  check "count.sql completes the dry run" "$(grep -c '^ANON_RESULT|COMPLETED$' "$WORK/session.log")" "1"
  check "the run records its version and status" \
        "$(val "SELECT status || '/' || NVL2(tool_version, 'versioned', 'no version') FROM anon_meta.anon_run WHERE run_id = $run_id")" "COMPLETED/versioned"
  check "every check is recorded, the required ones met" \
        "$(val "SELECT COUNT(*) || '/' || COUNT(CASE WHEN needed = 'REQUIRED' AND status = 'MET' THEN 1 END)
                FROM anon_meta.anon_check WHERE run_id = $run_id")" "8/5"
  check "every logged row is numbered, once" \
        "$(val "SELECT COUNT(*) - COUNT(DISTINCT step_id) FROM anon_meta.anon_step_log WHERE run_id = $run_id")" "0"
  check "the progress row ends DONE" "$(val "SELECT phase || '/' || stage FROM anon_meta.anon_progress WHERE run_id = $run_id")" "DONE/completed"
  session "@sql/run/poll.sql $run_id 0 RUN"
  check "poll.sql: the logged rows, where the run is, its state" \
        "$(( $(grep -c '^ANON_STEP|' "$WORK/session.log") > 400 ))/$(grep -c '^ANON_PROGRESS|DONE|' "$WORK/session.log")/$(grep -c '^ANON_RUNSTATE|COMPLETED|' "$WORK/session.log")" "1/1/1"
  last_step="$(val "SELECT MAX(step_id) FROM anon_meta.anon_step_log WHERE run_id = $run_id")"
  session "@sql/run/poll.sql $run_id $last_step RUN"
  check "  ... and nothing again once it has caught up" "$(grep -c '^ANON_STEP|' "$WORK/session.log")" "0"
  results_of_last_run
  check "results.sql: the run, an estimate, every inventory item, the end" \
        "$(grep -c "^ANON_R_RUN|$run_id|DRYRUN|COMPLETED|" "$WORK/results.txt")/$(grep -c '^ANON_R_ESTIMATE|' "$WORK/results.txt")/$(grep -c '^ANON_R_ITEM|' "$WORK/results.txt")/$(grep -c '^ANON_R_END' "$WORK/results.txt")" \
        "1/1/831/1"
  check "  ... and no identifier" "$(grep -cwE "$codes" "$WORK/results.txt")" "0"
  html_report DRYRUN COMPLETED 'DRY RUN' 0
  check "report.html of the dry run: what a run would change" "$(grep -c '<h2>What a run would change</h2>' "$WORK/run/report.html")" "1"
  check "  ... one query per reason, ready to copy" "$(grep -c '<button type="button">Copy</button>' "$WORK/run/report.html")" "4"
  check "  ... and no identifier" "$(grep -cwE "$codes" "$WORK/run/report.html")" "0"
  check "  ... and the Linux wrapper writes the same page" "$(html_parity)" "same"
  check "the end of the dry run on the screen: the same on Windows and on Linux" "$(end_parity COMPLETED 'DRY RUN' Green)" "same"

  # A run asked to stop: it stops between two columns, before the first.
  session "@sql/run/start.sql EXECUTE $on 1 n y y y" '@sql/run/plan.sql' '@sql/run/record.sql' \
          'COLUMN r NEW_VALUE r' 'SELECT op.anon_engine.current_run_id AS r FROM dual;' '@sql/run/stop.sql &r' '@sql/run/apply.sql auto 100000'
  run_id="$(last_run)"
  check "stop.sql asks the run to stop" "$(grep -c '^ANON_STOP|REQUESTED$' "$WORK/session.log")" "1"
  check "apply.sql stops between two columns" "$(grep -c '^ANON_RESULT|STOPPED|-20018|' "$WORK/session.log")" "1"
  check "  ... the run ends STOPPED" \
        "$(val "SELECT status || '/' || stop_requested FROM anon_meta.anon_run WHERE run_id = $run_id")" "STOPPED/Y"
  check "  ... nothing in OP was changed, the translations are recorded" \
        "$(val "SELECT (SELECT COUNT(*) FROM op.tiers WHERE code = 'ENTN') || '/' || (SELECT COUNT(*) FROM anon_meta.code_map) FROM dual")" "1/25"
  run_all_on; check "a new run resumes and completes" "$RC" "0"
  check "  ... with the same translations" "$(val "SELECT COUNT(*) FROM anon_meta.code_map")" "25"
  verify; check "  ... verification: PASS" "$RC" "0"

  # A run that was not confirmed, a run whose session was lost, a refused run.
  session "@sql/run/start.sql EXECUTE $on 1 n y y y" '@sql/run/plan.sql' '@sql/run/finish.sql CANCELLED'
  check "finish.sql: a run not confirmed ends CANCELLED" "$(val "SELECT status FROM anon_meta.anon_run WHERE run_id = $(last_run)")" "CANCELLED"
  session "@sql/run/start.sql EXECUTE $on 1 n y y y"
  run_id="$(last_run)"
  check "a run whose session is lost stays RUNNING" "$(val "SELECT status FROM anon_meta.anon_run WHERE run_id = $run_id")" "RUNNING"
  session "@sql/run/recover.sql $run_id"
  check "  ... recover.sql ends it FAILED" \
        "$(grep -c '^ANON_RECOVER|ENDED|1|' "$WORK/session.log")/$(val "SELECT status FROM anon_meta.anon_run WHERE run_id = $run_id")" "1/FAILED"
  # A master row that holds a replacement no translation owns.
  sysrun "UPDATE op.tiers SET code = 'E_0000999' WHERE ROWNUM = 1;
          COMMIT;"
  session "@sql/run/start.sql EXECUTE $on 1 n y y y" '@sql/run/plan.sql'
  run_id="$(last_run)"
  check "plan.sql: a copy anonymized before is REFUSED" "$(grep -c '^ANON_RESULT|REFUSED|-20011|' "$WORK/session.log")" "1"
  check "  ... the run ends REFUSED, with the check that refused it" \
        "$(val "SELECT r.status || '/' || c.status FROM anon_meta.anon_run r JOIN anon_meta.anon_check c ON c.run_id = r.run_id
                WHERE r.run_id = $run_id AND c.code = 'NOT_ANONYMIZED'")" "REFUSED/NOT_MET"
fi

# --- S23 --------------------------------------------------------------------------
if wanted S23; then
  section "S23 the Linux wrapper, op/run_op_anonymization.sh, end to end in the container"
  # A sandbox configuration in the container's copy only: with --auto, the
  # switches it leaves out are y; the two bank-detail choices must be given.
  printf 'ORACLE_SID=%s\nTABLESPACE_DATA=USERS\nTABLESPACE_INDEX=USERS\nPARALLEL_DEGREE=1\nMASK_BANK_ACCOUNT_DETAILS=y\nMASK_TRANSACTION_BANK_DETAILS=y\n' "$SVC" \
    | docker exec -i "$CT" bash -c 'cat > /tmp/v4/config/anonymization.ini'
  docker exec -w /tmp/v4 "$CT" op/run_op_anonymization.sh --inventory /tmp/v4/inv_sh.sql > /dev/null
  check "the shell launcher writes the inventory the batch file writes" \
        "$(docker exec "$CT" cat /tmp/v4/inv_sh.sql | cmp -s - <(tr -d '\r' < "$INV") && echo same)" "same"

  fresh
  lx dry --dryrun --auto; check "dry run: completed, exit code 0" "$RC" "0"
  check "  ... logged in as SYS only: no OP password asked for or used" \
        "$(grep -c 'connected as SYS (Oracle ' "$WORK/lx_dry.out")/$(grep -c -i 'OP password' "$WORK/lx_dry.out")" "1/0"
  check "  ... the checks, the count, what a run would change" \
        "$(grep -cE 'Every required check is met: a run can go ahead|2 of 2  Counting what a run would change|A run would change 153 rows in 11 tables' "$WORK/lx_dry.out")" "3"
  check "  ... its folder" "$(docker exec "$CT" bash -c 'ls "$(ls -d /tmp/v4/op/logs/*/ | tail -1)"' | tr '\n' ' ')" \
        "console.log inventory.sql manifest.txt report.html report.txt results.txt "
  lx run --auto --force; check "run: PASS, exit code 0" "$RC" "0"
  check "  ... the steps, the three kinds of work, the verification" \
        "$(grep -cE '^ 2 of 4  Recording the translations +done|^ +(Free text|Identifiers|Labels and attributes) +\[#+\] 100%|^ 4 of 4  Verifying \(read-only\) +done' "$WORK/lx_run.out")" "5"
  check "  ... its manifest" "$(lx_folder manifest.txt '^(mode=EXECUTE|status=COMPLETED|verdict=PASS|exit_code=0)$')" "4"
  check "  ... and the seven files of a run" "$(docker exec "$CT" bash -c 'ls "$(ls -d /tmp/v4/op/logs/*/ | tail -1)" | wc -l')" "7"
  lx again --auto --force
  check "the same run again: nothing changed, PASS" "$RC/$(grep -c 'DONE   0 rows changed' "$WORK/lx_again.out")" "0/1"

  sysrun "DROP USER anon_meta CASCADE;"
  lx refused --auto --force
  check "a copy anonymized before, its translations lost: NOT STARTED, exit code 1" \
        "$RC/$(grep -c 'NOT STARTED   Nothing was changed. Data not anonymized before: not met.' "$WORK/lx_refused.out")" "1/1"

  fresh; sysfile @tests/regression/fixture_review.sql > /dev/null
  lx review --auto --force; check "values left for review: REVIEW REQUIRED, exit code 3" "$RC" "3"

  fresh
  docker exec "$CT" bash -c 'echo ANONYMIZE_ENTITY=n >> /tmp/v4/config/anonymization.ini'
  lx incomplete --auto --force; check "a switch off: INCOMPLETE, exit code 4" "$RC" "4"
  check "  ... said before the run" "$(grep -c 'Switched off: entity codes. Their client data stays' "$WORK/lx_incomplete.out")" "1"
  docker exec "$CT" bash -c "sed -i '/^ANONYMIZE_ENTITY=n\$/d' /tmp/v4/config/anonymization.ini"

  docker exec "$CT" bash -c 'printf "no\n" > /tmp/lx_no.txt'
  LX_INPUT=/tmp/lx_no.txt lx cancel --auto
  check "no at the question: NOT STARTED, exit code 1" "$RC/$(grep -c 'NOT STARTED   You did not type YES' "$WORK/lx_cancel.out")" "1/1"
  LX_SYS_PASSWORD=wrong lx badpwd --auto --force
  check "a wrong SYS password: one line, exit code 1" \
        "$RC/$(grep -c 'the connection as SYS to .* failed: ORA-01017' "$WORK/lx_badpwd.out")" "1/1"
  # The root of the container: SYS connects there, but OP is not there.
  docker exec "$CT" bash -c "echo 'ORACLE_SID=${SVC%/*}/XE' >> /tmp/v4/config/anonymization.ini"
  lx root --auto --force
  check "the root of a container database: one line, exit code 1, nothing done" \
        "$RC/$(grep -c 'is the root of a container database: give the alias .* that holds OP. Nothing was changed.' "$WORK/lx_root.out")/$(grep -c '^ *Metadata ' "$WORK/lx_root.out")" "1/1/0"
  docker exec "$CT" bash -c "sed -i '\#^ORACLE_SID=${SVC%/*}/XE\$#d' /tmp/v4/config/anonymization.ini"
  check "  ... where run/session.sql finds no OP schema" \
        "$(printf '%s\n' "CONNECT sys/\"$SYSPWD\"@${SVC%/*}/XE AS SYSDBA" '@op/sql/run/session.sql' 'EXIT' \
             | docker exec -i -w /tmp/v4 "$CT" sqlplus -L -S /nolog | grep -c '^ANON_OWNER|0$')" "1"

  # The command line instead of the file: --sid the database, --bank both
  # bank-detail choices. With both, --auto needs no configuration file; at a
  # terminal, neither is asked; both win over the file.
  fresh
  docker exec "$CT" bash -c 'mv /tmp/v4/config/anonymization.ini /tmp/v4/config/anonymization.ini.s23'
  lx nofile --dryrun --auto
  check "--auto with no configuration file and no --sid: one line, exit code 1" \
        "$RC/$(grep -c 'ORACLE_SID is not set: .*; or --sid)' "$WORK/lx_nofile.out")" "1/1"
  lx nobank --dryrun --auto --sid "$SVC"
  check "  ... with --sid and no bank choice: one line, exit code 1" \
        "$RC/$(grep -c 'requires an explicit MASK_BANK_ACCOUNT_DETAILS=y or n in config/anonymization.ini, or --bank y|n' "$WORK/lx_nobank.out")" "1/1"
  lx cli --dryrun --auto --sid "$SVC" --bank n
  check "  ... with --sid and --bank n: the dry run, exit code 0, both choices n" \
        "$RC/$(grep -c 'none (config/anonymization.ini): the values come from the command line and the environment' "$WORK/lx_cli.out")/$(lx_folder manifest.txt '^mask_(bank_account|transaction_bank)_details=n$')" "0/1/2"
  docker exec "$CT" bash -c 'mv /tmp/v4/config/anonymization.ini.s23 /tmp/v4/config/anonymization.ini && echo ORACLE_SID=nosuchdb >> /tmp/v4/config/anonymization.ini'
  docker exec "$CT" bash -c 'printf "\n%.0s" $(seq 20) > /tmp/lx_enter.txt'
  LX_INPUT=/tmp/lx_enter.txt lx asked --dryrun --sid "$SVC" --bank y
  check "--sid and --bank at a terminal: they win over the file, neither is asked" \
        "$RC/$(grep -c -E 'Database \(its alias|Bank statement identifiers|Replace account-master|Clear counterparty IBAN' "$WORK/lx_asked.out")/$(lx_folder manifest.txt "^(connect=$SVC|mask_bank_account_details=y|mask_transaction_bank_details=y)\$")" "0/0/3"
  docker exec "$CT" bash -c "sed -i '/^ORACLE_SID=nosuchdb\$/d' /tmp/v4/config/anonymization.ini"
  lx badbank --dryrun --auto --bank maybe
  check "--bank with neither y nor n: one line, exit code 1" \
        "$RC/$(grep -c -- '--bank needs y (anonymize the bank details of the account master and of the transactions) or n' "$WORK/lx_badbank.out")" "1/1"

  # Ctrl+C - SIGINT to the process group, as a terminal sends it - while a
  # free-text statement on 600,000 rows works: the run stops after it.
  fresh
  sysrun "BEGIN
            FOR r IN (SELECT CEIL(600000 / GREATEST(COUNT(*), 1)) AS n FROM op.histo_operation) LOOP
               EXECUTE IMMEDIATE 'INSERT /*+ APPEND */ INTO op.histo_operation SELECT h.* FROM op.histo_operation h,
                                  (SELECT LEVEL AS n FROM dual CONNECT BY LEVEL <= :n)' USING r.n;
            END LOOP;
            COMMIT;
            DBMS_STATS.GATHER_TABLE_STATS('OP', 'HISTO_OPERATION');
          END;
          /"
  lx_start stop --auto --force
  if lx_until '3 of 4  Anonymizing'; then sleep 3; lx_signal INT; fi
  lx_wait
  check "SIGINT during the work: STOPPED, exit code 5" "$RC/$(grep -c 'STOPPED   On request, after' "$WORK/lx_stop.out")" "5/1"
  check "  ... sqlplus did not receive it: the run ended STOPPED in the database" \
        "$(val "SELECT status || '/' || stop_requested FROM anon_meta.anon_run WHERE run_id = $(last_run)")" "STOPPED/Y"

  # SIGHUP - the terminal closed - stops nothing: the run goes on to its end.
  fresh
  lx_start hangup --auto --force
  if lx_until 'Getting ready'; then lx_signal HUP; fi
  lx_wait
  check "SIGHUP: the run goes on to its end, PASS" "$RC/$(lx_folder manifest.txt '^verdict=PASS$')" "0/1"
  check "  ... and its console.log is complete" "$(lx_folder console.log 'Exit code 0: done, verified: PASS[.]')" "1"

  # report.html of that Linux run, and the page anon_html.ps1 writes from the
  # same folder: the same, the platform's command and path apart.
  rm -rf "$WORK/run" && mkdir -p "$WORK/run"
  folder=$(docker exec "$CT" bash -c 'ls -d /tmp/v4/op/logs/*/ | tail -1')
  for f in manifest.txt results.txt report.txt verify.txt report.html; do docker exec "$CT" cat "$folder$f" > "$WORK/run/$f"; done
  mv "$WORK/run/report.html" "$WORK/run/report_linux.html"
  powershell.exe -NoProfile -ExecutionPolicy Bypass -Command "\$ErrorActionPreference = 'Stop'; . '$(cygpath -w "$V4/op/lib/anon_screen.ps1")';
     . '$(cygpath -w "$V4/op/lib/anon_html.ps1")'; \$null = Write-HtmlReport '$(cygpath -w "$WORK/run")'" \
     || ko "report.html could not be written"
  check "report.html of a Linux run: the page Windows writes from the same folder" \
        "$(tr -d '\r' < "$WORK/run/report.html" | sed -e 's#op\\run_op_anonymization[.]bat#op/run_op_anonymization.sh#g' \
             -e 's# /dryrun# --dryrun#g' -e 's#config\\anonymization[.]ini#config/anonymization.ini#g' \
           | cmp -s - "$WORK/run/report_linux.html" && echo same)" "same"
fi

# --- S24 --------------------------------------------------------------------------
if wanted S24; then
  section "S24 the two bank-detail choices: each masks or keeps its own columns"
  # An account master BBAN (on BKONLY, an account with a master row) and the
  # counterparty IBAN of a transaction (histo_operation 1). Masked, the BBAN
  # takes synthetic details of the same shape, derived from the account's
  # translation, and the IBAN is emptied. Kept, each stays as it is, and the
  # verification says INCOMPLETE.
  bban=XX00TESTBBAN000000000001
  acct="(SELECT c.new_code FROM anon_meta.identity_inventory i JOIN anon_meta.code_map c
           ON c.category = i.map_category AND c.old_code = i.old_code
         WHERE i.domain = 'ACCOUNT' AND i.old_code = 'BKONLY')"
  bank_details() { val "SELECT (SELECT CASE WHEN code_bban = '$bban' THEN 'kept'
                                            WHEN LENGTH(code_bban) = LENGTH('$bban') THEN 'replaced'
                                            ELSE NVL(code_bban, 'emptied') END
                                  FROM op.compte_banque WHERE code IN ('BKONLY', $acct))
                         || '/' || (SELECT NVL2(tiers_iban_compte, 'kept', 'emptied')
                                      FROM op.histo_operation WHERE id = 1) FROM dual"; }

  fresh
  sysrun "UPDATE op.compte_banque SET code_bban = '$bban' WHERE code = 'BKONLY';
          COMMIT;"
  run EXECUTE "y y y y y" "y y y y y" "y y y y y" y y n
  check "master details masked, transaction details kept: EXECUTE completes" "$RC" "0"
  check "  ... the BBAN replaced, the IBAN kept" "$(bank_details)" "replaced/kept"
  check "  ... the BBAN is the one derived from the account's translation" \
        "$(val "SELECT COUNT(*) FROM op.compte_banque WHERE code = $acct
                   AND code_bban = op.anon_engine.bank_value($acct, 'CODE_BBAN', NULL, '$bban')")" "1"
  verify; check "  ... verification: INCOMPLETE (transaction details kept)" "$RC" "4"
  # The end of the run and report.html name what was kept, and the Linux
  # wrapper's code shows the same from the same files.
  results_of_last_run
  html_report EXECUTE COMPLETED INCOMPLETE 4 y n
  check "  ... the end of the run: the same on Windows and on Linux" "$(end_parity COMPLETED INCOMPLETE Yellow)" "same"
  check "  ... it names the transaction details as switched off, and a part with checks kept" \
        "$(grep -c 'but Transaction IBAN/RIB were switched off' "$WORK/end_ps.txt")/$(grep -q 'kept as they are$' "$WORK/end_ps.txt" && echo kept)" "1/kept"
  check "  ... report.html says what was kept, the same from the Linux wrapper's code" \
        "$(grep -q 'kept as they are' "$WORK/run/report.html" && echo kept)/$(html_parity)" "kept/same"

  fresh
  sysrun "UPDATE op.compte_banque SET code_bban = '$bban' WHERE code = 'BKONLY';
          COMMIT;"
  run EXECUTE "y y y y y" "y y y y y" "y y y y y" y n y
  check "master details kept, transaction details masked: EXECUTE completes" "$RC" "0"
  check "  ... the BBAN kept, the IBAN emptied" "$(bank_details)" "kept/emptied"
  verify; check "  ... verification: INCOMPLETE (master details kept)" "$RC" "4"
  results_of_last_run
  html_report EXECUTE COMPLETED INCOMPLETE 4 n y
  check "  ... the end of the run: the same on Windows and on Linux" "$(end_parity COMPLETED INCOMPLETE Yellow)" "same"
  check "  ... it names the master details as switched off, and their checks as kept" \
        "$(grep -c 'but Master bank details were switched off' "$WORK/end_ps.txt")/$(grep -c 'Synthetic bank details .* kept as they are$' "$WORK/end_ps.txt")" "1/1"
  check "  ... report.html says what was kept, the same from the Linux wrapper's code" \
        "$(grep -q 'kept as they are' "$WORK/run/report.html" && echo kept)/$(html_parity)" "kept/same"

  # No choice given: refused. A missing choice must not turn the masking off.
  check "no bank-detail choice given: refused" \
        "$(printf '%s\n' 'SET SERVEROUTPUT ON FEEDBACK OFF' \
             "BEGIN op.anon_engine.configure(p_mode => 'DRYRUN'); DBMS_OUTPUT.PUT_LINE('ACCEPTED'); EXCEPTION WHEN OTHERS THEN DBMS_OUTPUT.PUT_LINE('REFUSED ' || SQLERRM); END;" \
             '/' 'EXIT' | docker exec -i -w /tmp/v4 "$CT" sqlplus -L -S "$SYSCONN" \
           | tr -d '\r' | grep -c '^REFUSED ORA-20014: Both bank identifier choices are required')" "1"
fi

# --- Result ---------------------------------------------------------------------
section "result"
say "passed $PASSED, failed $FAILED"
rm -rf "$WORK"
[ "$FAILED" -eq 0 ]
