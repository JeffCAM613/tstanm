# 20 · EPF launcher and SQL: review (7 Dec 2026)

What was read: `epf/run_epf_anonymization.sh`, the 31 files of `epf/sql/`, `epf/EPF-session-Handover.md`,
and, for comparison, the OP wrapper as it is in this repo (`op/run_op_anonymization.sh` → `op/lib/anon.sh`,
`anon_screen.sh`, `op/sql/run/*.sql`, version 0.5.0 of 22 Oct). The two files in
`epf/reference op wrapper script/` are byte-identical to `op/run_op_anonymization.bat` and `.sh` here; the
wrapper itself is `op/lib/` (anon.sh 1,837 lines, anon_screen.sh 780, three awk programs 1,460).

## 1. Blocking: this copy cannot run

| Missing | Why it matters |
|---|---|
| `epf/sql/run_e2b_rehearsal.sql`, `run_e2b_execute.sql`, `run_e2c_refs_rehearsal.sql`, `run_e2c_refs_execute.sql`, `run_e2c_kv_rehearsal.sql`, `run_e2c_kv_execute.sql` | The launcher calls them (lines 201-213). The handover counts 37 files; this copy has 31. Steps e2b_codes, e2c_refs, e2c_kv fail. |
| The current OP (`op/`, `config/`) | EPF needs `ANON_META.COMPONENT_MAP` and OP's `plan_bic` (`10_create_metadata_schema.sql` raises ORA-20806 without it). The OP here (0.5.0) has neither. |
| `config/inventory_epf.csv` | Five packages say they "mirror" it; it is the source of their hardcoded lists. |
| `docs/EPF_*.md`, current `epf/README.md`, `tests/regression/epf_*.sql` (fixture `EPF_ANON_FIXTURE`) | Docs to keep in step; the fixture is what a local test needs. |

## 2. The gap with OP's wrapper

| | OP (`op/lib/anon.sh`) | EPF now |
|---|---|---|
| Screen | Banner; *Getting ready* key/value lines; switches and checks as tables; numbered steps with times; a live line per kind of work (bar, items, rows, time left); end screen with the verdict; files; exit code | Raw `EPF_WRAPPER\|…`, `EPF_PRECHECK\|…`, `EPF_TUNE\|…` lines. **Nothing on screen while a slice runs**, and a slice can run for hours (the AUDIT_TRAIL hashes alone took about 87 min on a large copy) |
| Sessions | A worker session and a monitor session polling every 2 s; sqlplus in its own process group | One foreground sqlplus per step |
| Ctrl+C | A stop request the engine reads between columns; triggers enabled again; run `STOPPED`; a new run resumes | SIGINT reaches sqlplus: the statement is cancelled and the whole slice rolls back (about as long as it ran); run recorded `FAILED`; exit 5 |
| Run identity | One run id (`R-000123`), its folder named after it | 13 `EPF_RUN` rows per launch (9 slices + 4 verify rehearsals); folder by date, SID, mode |
| Files | report.html, report.txt, console.log, results.txt, manifest.txt, verify.txt, inventory.sql | summary.txt and one log per step |
| Verification | Independent verifier (`verify_op_coverage.sql`, residual search) | The E2d/E2e rehearsals run again: the engine re-counting itself. `verify_e2b_bic.sql`, `verify_e2c_refs.sql`, `verify_e2c_keyvalue.sql` are never called; A3, E2b, E2c are not re-checked |
| Exit codes | 0 PASS, 1 failed/not started, 2 FAIL, 3 REVIEW REQUIRED, 4 INCOMPLETE, 5 stopped | 0, 1, 4, 5 (a REVIEW column ends as 1) |
| Lost session | `recover.sql` | By hand |
| Resume | Automatic | `--from <step>`; A3 refuses to run again (ORA-20931) |
| Login | TNS alias, SYS and OP passwords (asked, masked, stdin only) | `/ as sysdba` on the host only |

## 3. Mistakes found

Launcher (`epf/run_epf_anonymization.sh`):

1. **`gate after` says "nothing was changed"** (line 164, called at line 300 after every slice committed). False at that point, and it exits 1 ("failed or not started").
2. **Ctrl+C rolls back the slice under way** (line 157): sqlplus shares the terminal's process group. The text says so, but a slice that ran for an hour takes about as long to roll back, and the run ends `FAILED`, not `STOPPED`.
3. **`--from` is checked last** (line 220): an unknown step is reported after the install, the gate, the redo change and the undo change.
4. **`~/.bash_profile` is sourced after `cd "$ROOT"`** (lines 71-72): every path after it is relative (`epf/sql/...`), so a profile that changes directory breaks every step.
5. **The final check is the engine checking itself** (lines 302-306): see section 2. `epf/README.md` itself warns against this ("a verifier that re-applies the engine's assumptions can only ever confirm them").
6. **`--dryrun` "changes nothing (only the EPF objects in ANON_META are installed)"** (lines 15-16): it also compiles 10 packages into OPPAYMENTS and grants OPPAYMENTS `SELECT` on `OP.HISTO_OPERATION`/`HISTO_REGLEMENT` and `EXECUTE` on `DBMS_CRYPTO`.
7. **A REVIEW column with values ends as "failed"** (exit 1), where OP says REVIEW REQUIRED (exit 3).

Gate (`precheck_epf.sql`):

8. **Any disabled trigger fails the gate** (lines 48-49), including one the application ships disabled: on such a copy the tool can never run. Compare with the state before the run instead (only triggers EPF disabled count).

Engine and slices:

9. **No stop**: `EPF_RUN.STOP_REQUESTED` exists (`10_create_metadata_schema.sql:92`) and nothing reads it.
10. **Ctrl+C is swallowed in E2e**: `scan_hash` (`66_install_e2e.sql:337-343`) and `run_reset` (line 297) catch `WHEN OTHERS` per row, ORA-01013 included, so a cancel is counted as a "hash failure" and the loop goes on (AUDIT_TRAIL took about 87 min on a large copy).
11. **E2e hash failures are silent**: the same handler keeps the row's old hash and only writes `hash_failed=N` in a message. Neither the slice nor `REMAINING` counts them, so a run can end PASS with stale hashes. (A wholly invalid `EPF_UTILS` stops A3 first, as on the lost-grants copy; errors on single rows pass.)
12. **`preflight` scans the whole PAYMENT table on every slice and rehearsal** (`30_install_engine.sql:419-422`): 13 full scans per normal launch, 22 with `--rehearse`.
13. **Recounts inside the same transaction**: e.g. `62_install_e2c_keyvalue.sql:387-388` counts what it has just set to NULL (always 0): one more full scan per key group.
14. **One transaction per slice, no undo check**: all the undo of a slice must fit (OP already hit ORA-30036 at a 32 GB undo on a large copy). The gate does not compare the undo maximum with what the slices will change.
15. **A3 copies the application's payment hash formula** (`40_install_a3_synthetic.sql:482-486`, MD5 of `getpaymentcharacteristic`) instead of calling `GetPaymentHash`. Another application version would get wrong hashes without a word. Cheap guard: compare the copy with the application function on a few untouched rows first.
16. **E2e checks big tables on their first 3,000 rows** (`66_install_e2e.sql:400-411`): later stale hashes stay stale (functional, not privacy).
17. **The inventory is hardcoded in nine packages**; `EPF_INVENTORY` holds only the 11 A3 rows. Two sources of truth; OP loads and validates its CSV on every run.
18. **`tune_redo.sql`**: new groups have one member (multiplexing lost); it assumes a file system path (ASM/OMF not handled); it forces log switches (an ARCHIVELOG copy with a full recovery area hangs); it deletes the old files through `UTL_FILE` as SYS. Acceptable on these clones; the gate should at least check the log mode and the recovery-area space.
19. **Tool objects stay in OPPAYMENTS** (10 packages, the grants above). No `--cleanup`.

Repository (public, see memory): `epf/05`, `06`, `07`, `EPF-session-Handover.md` and three SQL files name clients, instances or the host. Not for commit as they are.

## 4. What I propose

Not a rewrite of the anonymization rules: they ran on real copies and one copy is done and verified. A remake of
everything around them, then targeted fixes:

1. **An OP-identical wrapper.** `epf/run_epf_anonymization.sh` (and a `.bat` later if wanted) starting
   `epf/lib/epf.sh`, a fork of `op/lib/anon.sh` with the same functions, sessions (worker + monitor, own process
   group), screen, Ctrl+C handling, end screen, report.html and run folder. Login: `/ as sysdba` on the host (as
   now) or a TNS alias with the SYS password like OP, chosen by the configuration.
2. **One EPF run per launch** with the nine slices as its phases, a progress table like `ANON_PROGRESS`, and
   `epf/sql/run/*.sql` speaking OP's `ANON_…|` lines (session, engine, start, plan, count, apply, poll, stop,
   finish, results, recover). Stop between slices, or inside a slice while it has changed nothing yet. Automatic
   resume: completed slices are skipped.
3. **An independent verifier**, `epf/verify/verify_epf_coverage.sql`, read-only and runnable by hand on any copy:
   OP originals (code_map, component_map) searched in every OPPAYMENTS code column whatever its category, the map
   hashes of the translated columns, NULL_OUT columns and keys, unknown keys, labels, placeholders, passwords,
   triggers. Exit 0/2/3/4 like OP's.
4. **The fixes** of section 3 (1-16, 18 checks, 19 as `--cleanup`).
5. Later, if wanted: the slices read `EPF_INVENTORY` loaded from `config/inventory_epf.csv` (17), and commit per
   table so a stop or a failure loses minutes, not hours (14).

## 5. Testing

- Here: the Oracle XE container (`anonv4-xe`) with the current OP installed and the EPF fixture. Every screen and
  exit path: dry run, run, refused gate, REVIEW, INCOMPLETE, Ctrl+C, killed session and recover, report.html.
- On your copies: you run it; the verifier above and a short read-only result script give me counts only.
</content>
</invoke>
