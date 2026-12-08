# EPF v4: handover for the next session (2026-12-07)

For the session that takes over the EPF (OPPAYMENTS) anonymization in this workspace. Read
this file, then `unofficial docs/20_epf_review.md` (the review and its list of fixes).
`epf/EPF-session-Handover.md` is the handover of the user's other workspace, where most of
EPF was first built. It names clients: read it if needed, never commit it.

**Overall: about 95% of the EPF script.** The approved scope was items 1-4 of section 4 of
`20_epf_review.md`, and all four are done. The container tests found and fixed three bugs
(section 3). A second session on 2026-12-07 finished the container tests and wrote the how-to
for the user's runs (`22_epf_clone_runs.md`). It gave EPF its own ini file, rewrote
`epf/README.md`, and committed the work on main. A third session read the user's first clone
runs (both PASS, but on a clone anonymized before: no EPF part ran), made EPF log in like OP (SYS
and its password, never `/ as sysdba`), and made OP and EPF find their tablespaces themselves.
It also brought OP's regression suite up to date with commit 5e6f010, and OP's Windows screen
and report level with the Linux code. A fourth session (2026-12-08) read the user's runs on
three fresh clones: two looked hung but were working, and EPF now builds the index the bulk
hashes need (section 3). It then added EPF's Windows launcher (`epf/run_epf_anonymization.bat`
and `epf/lib/epf.ps1`), tested against the Linux one in the container, and fixed OP's Windows
wrapper, which ended every run at its inventory step (section 3). What is left is in section 5.

## 1. Ground rules from the user (still in force)

- OP (`op/`) is the reference: do not modify it. EPF copies OP's architecture, wrapper and
  live output "as close as possible". One exception, asked by the user on 2026-12-07: OP and
  EPF find their tablespaces themselves ("the schemas are always the same. op and oppayments
  (epf). including indexes"). For that, OP's two wrappers (`anon.sh`, `anon.ps1`), its
  `10_create_metadata_schema.sql`, its template, its tracked `anonymization.ini` and its user
  guide were changed, and `op/sql/run/tablespaces.sql` was added (section 3). A second
  exception, the same day ("Port, then push"): OP's Windows screen and report
  (`op/lib/anon_screen.ps1`) were brought level with what 5e6f010 gave the Linux code
  (section 4). A third ("Yes, document them"): OP's template ini and user guide now document
  the two bank-detail choices (section 4).
- Never expose or log a password. In the container the SYS password is
  `printenv ORACLE_PASSWORD`, read inside the container only: never print it.
- The user runs the launchers on the clones themselves (they have host root and sysdba). You
  support them: you never run the real anonymization unless they ask. The clones are
  throwaway copies the user can refresh at any time.
- Do not drop ANON_META or change any instance without the user's say-so.
- Leave no `.opauth_*` or `.pwbak_*` files (in the Oracle owner's home) or temporary passwords
  on a host.
- The repo is public (github.com/JeffCAM613/tstanm). Keep client and instance names, real BICs
  and account numbers out of tracked files. Never commit `epf/05_*.md`, `epf/06_*.md`,
  `epf/07_*.md`, `epf/EPF-session-Handover.md`, or any SQL file that names a client. Commit
  only when the user asks. On 2026-12-07 the user asked to commit everything on main for now,
  and to keep only what the release needs once testing is complete. The commit is 3e573c4.
  Then the user asked to push OP as well: "everything so i can clone this, run it without
  anything missing". The 16 `op/` and `config/` files changed before that session, and
  `op/sql/run/status.sql`, were committed after 3e573c4, and all of it was pushed. A clone
  of main runs OP and EPF. The third session's commits (the tablespaces and the login, the
  regression suite, the Windows port) were pushed too, on the user's "Port, then push". The
  only files left out are the ones that name clients:
  - the four notes above;
  - `epf/sql/verify_e2c_keyvalue.sql` and `verify_e2c_refs.sql`, which name instances;
  - `unofficial docs/EPF-Anonymization/03_*.md` and `04_*.md`, which name an instance and the
    user's work id.

  None of these is needed for a run.
- The user wants an EPF-only launcher in the style of OP's `op/run_op_anonymization.sh`, not
  a combined OP+EPF script. No CSV-driven parts ("no need"). The package lists have no
  generator: gaps are found by checking a clone after a run, then added to the inventory.
- Reply style: short replies, one next action at a time, questions with the ask tool, and the
  overall % of the EPF script in every reply.
- Docs: "for the user guides and docs, an md file should suffice" (2026-12-07). Update only
  the `.md`; `docs/OP_User_Guide.html` and `.docx` are not kept in step (the `.docx` already
  predates the tablespace change) and can go in the release cleanup.
- `test_output_transfer/` holds the user's run outputs (it names an instance): never commit it.
- Never press Docker Desktop's "Reset to factory defaults".
- No Python on this machine: edit with the Edit tool, sed or awk. `epf/` files and
  `config/inventory_epf.csv` use LF line endings; OP's SQL and `config/inventory_op.csv`
  use CRLF.

## 2. How EPF works now

- `epf/run_epf_anonymization.sh` → `epf/lib/epf.sh` (a fork of `op/lib/anon.sh`), plus
  `epf_screen.sh`, `epf_results.awk`, `epf_end.awk` and `epf_html.awk`. The entry scripts in
  `epf/sql/run/*.sql` print `ANON_...|` lines, as OP's do.
- One run per launch. A worker session runs the run while a second session watches it.
  Engine `oppayments.epf_anon_engine` 0.9.0. Nine parts, one transaction each, in order: A3,
  CODES, BIC, REFS, KEYVALUE, NULLOUT, LABELS, TEXT, CONFIG. A new run resumes from the first
  part not done.
- Checks: `run/plan.sql` runs checks 11-18, then `epf_anon_engine.preflight` runs 1-10, 19
  and 20. A REQUIRED check that is not met refuses the run (`-20818`, REFUSED, exit 1).
- Configuration: `config/anonymization_epf.ini`, EPF's own file (the user wants OP and EPF
  configured apart). Template: `config/anonymization_epf.template.ini`. OP's
  `anonymization.ini` is not read. Without the file the run asks for the database and the SYS
  password (the user runs it that way: "without bothering with the config").
- Login: as OP does, SYS with its password: from the ini, `ANON_SYS_PASSWORD` (with `--auto`),
  or asked. Never `/ as sysdba`: the user may run it from another host than the database's.
  `ORACLE_SID` (or `--sid`) is the alias in tnsnames.ora or host:port/service, the same as for
  OP; for a container database, the pluggable database's (the root is refused).
- Tablespaces: never asked. Blank ones are those of OPPAYMENTS (`run/tablespaces.sql`: where
  most of its tables are, and where most of its indexes are). `10_create_metadata_schema.sql`
  gives ANON_META a quota on both. OP does the same with OP's.
- Options:
  - `--dryrun`, `--auto`, `--force`, `--verbose`, `--no-open`, `--no-color`;
  - `--sid <SID>`, `--bank y|n`, `--no-tune`;
  - `--cleanup` (new), `--inventory <file>`, `--help`.
  - Removed options say what replaces them: `--from`, `--rehearse`, `--check`, `--install`,
    `--tune`, `--untune`.
- Exit codes: 0 PASS (or a completed dry run), 1 failed or not started, 2 FAIL, 3 REVIEW
  REQUIRED, 4 INCOMPLETE, 5 stopped with Ctrl+C.
- Every run leaves a folder in `epf/logs/` with `report.html`, `report.txt`, `verify.txt`,
  `console.log`, `results.txt`, `manifest.txt` and `inventory.sql`.
- Tuning: redo becomes 4 groups of 1 GB (they stay); undo_retention is 60 while the run works
  and is put back after it; an index on payment(bulk_payment_id) is built when there is none
  and dropped after it (`run/tune.sql`, `--no-tune`). The redo of a pluggable database is
  left as it is.
- Verifier: `epf/verify/verify_epf_coverage.sql [run id]` is read-only and independent of the
  engine.
  - Results are PASS, FAIL, REVIEW, DISABLED, WARN, INFO or SKIP.
  - Exit codes: 0, 2 (FAIL), 3 (REVIEW), 4 (DISABLED); 1 means it could not run.
  - The wrapper runs it at the end of every run.

## 3. What this workspace changed (committed on main on 2026-12-07, except the files of section 1)

Review section 3, by item number:

| # | Fix | Where |
|---|-----|-------|
| 1-6, 9 | The wrapper replaced. A stop is a request: the part under way finishes, its triggers are enabled again, and the run ends STOPPED. The dry run's text says it installs the tool | `epf/lib/*`, `epf/sql/run/*` |
| 7 | REVIEW values: check 10 is now OPTIONAL, the values are left as they are, the run ends REVIEW REQUIRED (exit 3) | `30_install_engine.sql`, `66_install_e2e.sql` |
| 8 | Only the triggers a run disabled are enabled again (`epf_trigger_state`) | engine, `run/recover.sql` |
| 10 | Fatal errors (`fatal()`: -28, -1012, -1013, -1089, -3113, -3114, -3135) are re-raised by every per-row handler | 60, 63, 65, 66 |
| 11 | A hash the application function cannot compute is logged as a warning (phase HASH_FAILED). It shows under "Good to know" | 60, 63, 65, 66, `epf_results.awk` |
| 12 | One run per launch: the preflight (and its scan of PAYMENT) runs once, not before each of 13 slices | engine, wrapper |
| 13 | The recounts inside the same transaction were removed | 62, 63, 64 |
| 14 | Undo: the run's tuning, see section 2 | `run/tune.sql` |
| 15 | New check 19, "Payment hash as stored": up to 20 random payments, the stored hash against the one the run computes. All differ: REQUIRED and refused. Some differ: a warning | `30_install_engine.sql` |
| 16 | E2e checks 3,000 rows chosen at random, not the first 3,000 | 66 |
| 18 | Redo: as many members as the existing groups, OMF and ASM handled, nothing done in a PDB or when the recovery area is over 70% full | `run/tune.sql` |
| 19 | **`--cleanup`** (this session), see below | `epf.sh`, `run/cleanup.sql`, 10, 60 |

Other changes:

- **EPF-D8, unknown keys:** now check 20 "Every key with a value known" (REQUIRED). It runs
  before any data is changed, so a refusal changes nothing. Part 62 checks again.
- **NOT NULL LOB columns** are given an empty LOB (act EMPTY in 63), not NULL.
- **transmission_bank_param.value:** the inventory (row 834) and part 55 now agree. Under key
  DNValue, a DN (`cn=...,o=<bic>,o=swift`) has its BIC replaced; any other shape is replaced
  whole. The verifier found the mismatch.
- **REFS performance bug:** a cartesian join in part 60 was fixed in an earlier session.
- **FAIL wording:** now "client data is still present, or a hash is stale" (`epf.sh`,
  `epf_end.awk`, `epf_html.awk`).
- **Check 19 needed level (this session):** REQUIRED unless it is partly met. All matching
  passes, none matching refuses the run, some matching warns.
- **PDB hints (first session; replaced in the third):** the STATUS, VERIFY and recover hints
  now read `sqlplus sys@<alias> as sysdba @epf/sql/run/status.sql 42`, as OP's do.
- **Dry run after a run (this session, a bug the tests found):** `run_slice` skipped done parts
  only when applying. A dry run after a completed run rehearsed done parts and failed
  (ORA-20931 in A3: the replacements were taken for originals). Done parts are now skipped
  by the dry run too, which then ends "a run would change nothing".
- **Hash failures in parts 50 and 55 (this session, a bug the tests found):** their three
  hash loops (payment, bulk payment, data hash) had no per-row handler, so one row the
  application function could not hash rolled the whole part back. Both now have the
  `fatal()` re-raise and a HASH_FAILED warning per table, like 60, 63, 65 and 66.
- **Good to know:** a warning several parts gave alike is shown once (`epf_results.awk`).
- **NOT NULL LOB in a dry run (second session, a bug the tests found):** the dry run's LOB
  sample (`time_lob_samples` in 63) set only the columns emptied to NULL. A table whose only
  LOB is NOT NULL got `UPDATE ... SET  WHERE` and failed with ORA-01747, so the dry run ended
  FAILED (exit 1) and changed nothing. The sample now sets every active column with
  `value_sql`, as `apply_nullout` does. The run itself was not affected.
- **EPF's own ini (second session):** `epf.sh`, `epf_end.awk`, `epf_html.awk` and
  `epf_container.sh` name `config/anonymization_epf.ini`. Without it, `--auto` stops (exit 1)
  and says to copy the template.
- **`epf/README.md` (second session):** rewritten in one page: the files, the ini, use, how a
  run works, exit codes, the verifier, the tests.
- **The user's first clone runs (third session):** OP R-000003 and EPF E-000401, both exit 0,
  PASS. The clone had been anonymized before: OP resumed ("6,484 identities already hold their
  own replacement"), and EPF skipped all nine parts, done by E-000220 and E-000301 to E-000309,
  so its tuning was skipped too and APPLY took 0 s. The EPF verifier passed (365 checks) on what
  those earlier runs left. No EPF part of this version has run on client data yet. EPF logged
  in `/ as sysdba` (`login=local`), which the user does not want.
- **Login like OP's (third session):** `/ as sysdba`, `local_instance`, `L_LOCAL`, `L_PDB` and
  `ORACLE_PDB` removed from `epf.sh`. `connect_line`, `session_open`, `child_environment`,
  `connect_database` and `script_hint` are now as OP's. The database question has no default
  (it was `$ORACLE_SID`). `--auto` needs `SYS_PASSWORD` or `ANON_SYS_PASSWORD`. The root of a
  container is refused: "give the alias ... of its pluggable database". The manifest has
  `tablespace_data`/`tablespace_index` instead of `login`/`pdb`. report.html shows "Tablespace
  of ANON_META" instead of "Login".
- **Tablespaces found, never asked (third session, OP and EPF):** `run/tablespaces.sql` in
  `op/sql` and `epf/sql` prints `ANON_TABLESPACES|<tables>|<indexes>`. It takes the permanent,
  online tablespace that holds the most tables of OP (or OPPAYMENTS), or failing that the
  schema's default tablespace, and the one that holds the most of its indexes, LOB indexes
  aside, or failing that the tables' one. `find_tablespaces` (`anon.sh`, `epf.sh`) and
  `Find-Tablespaces` (`anon.ps1`) run it after the connection, only for the keys the ini leaves
  blank. The Metadata line says "on tablespaces USERS and ANON_IDX (indexes), like OP". The
  values in the ini still win.
- **Quota on the index tablespace (third session, an OP bug found on the way):** OP's 10 script
  gave ANON_META a quota on TABLESPACE_DATA only. With another TABLESPACE_INDEX, the first insert
  failed (ORA-01536 with quota 0, ORA-01950 with none), since an index of ANON_META needs
  ANON_META's quota. It now gives the quota on both. EPF's 10 script gives ANON_META a quota on
  its two tablespaces (`ensure_quota`), as OP gave it one on OP's only.
- **`config/anonymization.ini` (tracked):** it had `TABLESPACE_DATA=DATA` and
  `TABLESPACE_INDEX=DATA`, which is why the user's OP run never asked. Both are blank now.

**`--cleanup` (review item 19)**, implemented in `epf/sql/run/cleanup.sql` and
`invoke_cleanup` in `epf.sh`:

- **What it does:**
  - drops the ten EPF packages from OPPAYMENTS (an explicit list, so the application's
    `EPF_UTILS` stays);
  - revokes every privilege OPPAYMENTS holds on ANON_META objects;
  - revokes the privileges recorded in the new `anon_meta.epf_grant` table.
- **The grant record:** `10_create_metadata_schema.sql` (`give()`, for SYS.DBMS_CRYPTO) and
  part 60 (SELECT on op.histo_operation and op.histo_reglement) record a grant only when they
  give it, that is when OPPAYMENTS held no such privilege before, directly or through PUBLIC.
  So a privilege the application already had is never revoked.
- **Not revoked:** grants given before this change, on copies where the tool ran earlier.
- **When it refuses:** while a run works, while a run is still RUNNING, while a trigger a run
  disabled is still disabled, or while `epf_tune` holds undo settings not put back. The
  message gives the `recover.sql` command to run first. `recover.sql` needs the engine,
  which is why these cases block the cleanup.
- **What stays:** ANON_META keeps its data. A next run reinstalls the tool.
- **Tested in the container:** help text; `--cleanup --dryrun` refused; cleanup after a run
  (10 packages dropped, 47 privileges revoked); a reinstall run recording the three grants;
  a blocked cleanup (fake `epf_tune` row); a full cleanup (10 packages, 50 privileges,
  record emptied).

**The fresh-clone runs (fourth session, 2026-12-08).** The user ran OP and EPF on three fresh
clones, on the database host over SSH through a VPN. The files are in `test_output_transfer/`
(untracked: they name the instances). With them are two diagnoses that M365 Copilot wrote on the
host, from `v$session`, `v$sql` and the step log. Here the clones are 1, 2 and 3:

- **Clone 1:** OP completed, PASS. EPF looked hung in its first part, account numbers, with
  2,023,332 payments. It was working:
  - 93% of its reads came from one statement of the application's
    `payment_utils.GetBulkPaymentHash`,
    `SELECT * FROM PAYMENT P WHERE P.BULK_PAYMENT_ID = :B1 ORDER BY P.PAYMENT_ID DESC`;
  - with no index on that column, each execution was a full scan (65,800 blocks, 0.44 s);
  - 32,921 bulks took 4 hours. At about 13 payments a bulk, there are some 155,000 bulks, so
    about 19 hours for that loop alone. Part 50 (codes) has the same loop;
  - check 17 had said so, but as OPTIONAL;
  - the user pressed Ctrl+C, which waits for the end of the part, and then the VPN dropped.
- **Clone 2:** OP completed. EPF was not started.
- **Clone 3:** OP looked hung in the CODE phase. It was working on histo_reglement (19,001,554
  rows):
  - one column took 43 minutes;
  - the work ran at degree 4, with index upkeep (`db file sequential read` on one of its
    indexes);
  - it reached 85% of the CODE phase after 3 h 10;
  - Ctrl+C, then the VPN dropped.
- **Neither run was ended by the dropped connection.** Both wrappers ignore SIGHUP by design
  (OP user guide, section 8). The run goes on without its screen, the Ctrl+C was already asked
  for, and a part, or OP's column, finishes before the stop. The user was told what to do:
  - clone 3: wait for the stop (STOPPED, triggers enabled), then run OP again in `tmux`: it
    resumes;
  - clone 1: the part cannot be sped up, since it is one transaction that locks PAYMENT
    EXCLUSIVE. The Copilot advice to build the index ONLINE during the run would only wait
    behind that lock. So: kill the session, let the part roll back, run `recover.sql 1` as SYS,
    then the fixed EPF;
  - clone 2: wait for the fix.
- **The fix, `run/tune.sql`:**
  - **Building it.** When PAYMENT has no usable index that begins with `bulk_payment_id`, ON
    builds `oppayments.epf_anon_payment_bulk` where the indexes of PAYMENT are. The build is
    serial and not ONLINE, because ONLINE needs Enterprise Edition, with `ddl_lock_timeout` 60.
    The index is recorded in `anon_meta.epf_tune` before it is built.
  - **Dropping it.** OFF drops it at the end of the run, and so does `recover.sql`, through
    OFF.
  - **Other indexes.** An index the copy already has is used and left alone (THERE). A leftover
    of a lost run is reused, then dropped (REUSED).
  - **When it cannot be built.** The run ends FAILED before any change (`finish.sql NOINDEX`),
    exit 1, with the reason and what to do.
  - **Check 17** is INFO now.
  - **Elsewhere.** The ready banner, the step title "(redo, undo, index)", `--help`,
    `epf/README.md`, and the `--cleanup` message. The `recover.sql` and `cleanup.sql` comments
    give `sqlplus sys@<database> as sysdba`, no more `/ as sysdba`.
- **A bug found on the way:** when a run stopped before its work, the wrapper put the undo back
  before it ended the run, so `undo_off` saw "a run still works" and left `undo_retention` at
  60. This happened on Ctrl+C during step 2, and now on a failed index. Now the run is ended
  first, then the undo is put back.
- **Tested in the container:**
  - fresh fixture: dry run (check 17 "none", exit 0), then a run: the index built, then
    dropped, PASS, nothing left in `epf_tune`, undo 900;
  - the name taken by another index: ORA-00955, FAILED, exit 1, 0 parts done, 11 triggers
    still enabled, undo put back;
  - an index of the client's: THERE, used, still there after;
  - a leftover of a lost run: REUSED, then dropped;
  - `recover.sql` with a leftover: DROPPED, and a second time NONE;
  - `--cleanup` with a leftover: blocked, "The undo settings or the index run ... changed are
    not put back".
- **Not changed:** OP. Its slow columns on histo_reglement are the size of the table plus its
  indexes, not a hang. Setting OP's indexes aside during the update was discussed with the
  user on 2026-12-07 and left for a measured need. This is the first measure.

**EPF on Windows (fourth session, 2026-12-08; the user's "for epf, add the bat wrapper
script").**

- **The files:** `epf/run_epf_anonymization.bat` (CRLF, as OP's: PowerShell 5.1 with
  `-ExecutionPolicy Bypass -File lib\epf.ps1 %*`) and `epf/lib/epf.ps1`, the twin of `epf.sh`
  forked from OP's `anon.ps1`, with `epf_screen.ps1` and `epf_html.ps1`. The same options as
  Linux, written `/x`, `-x` or `--x`: `/sid`, `/bank y|n`, `/no-tune`, `/cleanup`, and the same
  messages for the gone options. Login as SYS with its password, the CDB root refused, the
  tablespaces found, the engine installed in a session of its own, the same steps (CHECK,
  COUNT or TUNE, APPLY, VERIFY), the session-lost handling with `recover.sql`, Ctrl+C read as a
  key while sessions work.
- **Tested in the container** with `tests/regression/epf/epf_windows.sh` (section 4): a dry run
  and `/cleanup`, a run (PASS), the index name taken (FAILED, exit 1, nothing changed), the
  worker session killed in the first part (FAILED, exit 1, the part undone, triggers enabled,
  undo back, index dropped), Ctrl+C in the first part (STOPPED, exit 5) then the run again
  (PASS, the first part skipped). Each one gives the same exit code and the same screen as the
  Linux wrapper on the same data, once paths, run numbers and times are set aside; the run
  files (`manifest.txt`, `results.txt`, `verify.txt`, `report.txt`, `report.html`) are the
  same too. No screen and no file holds the password.
- **OP's Windows wrapper could not run (a bug from 5e6f010, found on the way):** `anon.ps1`
  calls `Show-StatusText` while it loads the inventory, and no file of `op/lib` defined it:
  under StrictMode every run, dry runs included, ended at the inventory step. OP's suite runs
  the batch only for `/inventory`, so it never got there. `Show-StatusText` is now in
  `op/lib/anon_screen.ps1`, as in EPF's screen.

## 4. Testing in the container

Use the helpers in `tests/regression/epf/epf_container.sh`; its header lists every function:

```bash
source tests/regression/epf/epf_container.sh /c/Users/Asus/AppData/Local/Temp/epf_out
ct_sync          # the tree and config/anonymization_epf.ini (localhost:1521/XEPDB1, tablespaces blank)
ct_fixture       # rebuild OPPAYMENTS (needs the OP fixture + one OP run, both in the container)
ct_run run1 --auto --force; tail -30 "$CT_OUT/run1.txt"   # SYS password = the container's
ct_ask dry1 --dryrun   # no ini: the questions answered on the input, as the user runs it
ct_folder run1   # report.html, verify.txt, ...
```

`ct_run` and `ct_ask` give the wrapper the container's SYS password (`$ORACLE_PASSWORD`, read
inside the container): it is never printed and never on a command line of the host. The other
helpers log in `/ as sysdba` inside the container.

OP's fixture and one OP run, inside the container (no password on the host):
`ct_script tests/regression/fixture_schema.sql`, `ct_script tests/regression/fixture_data.sql`,
then OP's Linux wrapper with `ANON_SYS_PASSWORD=$ORACLE_PASSWORD ANON_OP_PASSWORD=op` and
`--auto --force`, on a `/tmp/v4/config/anonymization.ini` with
`ORACLE_SID=localhost:1521/XEPDB1`, `PARALLEL_DEGREE=1` and both `MASK_*=y` (the tracked ini
leaves the MASK keys out, and `--auto` needs them).

The Windows wrapper against the Linux one (Git Bash on Windows; about 8 minutes):

```bash
bash tests/regression/epf/epf_windows.sh /c/Users/Asus/AppData/Local/Temp/epf_windows [dry run noindex kill stop]
```

It compiles `tests/regression/windows/Relay.cs` (a `sqlplus.exe` that runs sqlplus in the
container, rewriting `@"<tree>\..."` to `/tmp/v4/...`) and `Keys.cs` (types into a console of
the run's own: the answers at each prompt, then Ctrl+C) with the .NET Framework's `csc.exe`,
copies `epf` and `config` to a tree of its own with no ini, then runs each scenario from a
fresh fixture on both systems and compares the screens. The relay works for OP's `.bat` as
well. Gotchas: `cmd.exe //c` breaks under `MSYS_NO_PATHCONV=1` (which `epf_container.sh`
sets): unset it in a subshell; the Linux launcher `exec`s `bash .../epf/lib/epf.sh`, so a
signal goes to that process, not to `run_epf_anonymization.sh`; a piped run cannot get Ctrl+C
on Windows (keys are read only from a console), hence `Keys.cs`.

- **The container's state now (end of the third session):** OP's regression suite ran last, so
  the OP fixture and ANON_META are what it left. OPPAYMENTS is the fixture after `--cleanup`
  (no EPF packages), with its indexes in EPF_IDX. The test tablespaces ANON_IDX and EPF_IDX
  exist in XEPDB1. Before the next EPF test: OP's fixture and one OP run (above), then
  `ct_fixture`.
- **OP's regression suite, brought up to date with commit 5e6f010** (the OP changes made
  before the EPF work; third session). Before, 457 of its checks failed: it gave the engine 25
  parameters where 5e6f010 takes 27, expected the old inventory, and S23's ini had no MASK_*
  keys. Changes:
  - `run ... APPROVE [MASTER TX]`: the two bank-detail choices, y unless given; `start.sql`
    gets `y y` too; S23's ini and the manifest of `html_report` carry both MASK keys;
  - the inventory counts, checked by hand against the CSVs: 831 rows (815 shipped, 16 site),
    425 PARTY/MIXED/NODE_ROLE rows;
  - expectations that 5e6f010 changed by design, each traced to the engine:
    - the counterparty IBAN of a transaction is emptied (MASK_TRANSACTION_BANK_DETAILS=y);
    - a bank account with a master row has a translation whenever MASK_BANK_ACCOUNT_DETAILS=y,
      because its synthetic details are derived from it (S5, n/n/n);
    - a folder row (no screen) is configuration: it keeps its code and its label, and its
      children their pere (S20). `[folders: ...]` is refused;
  - new S24: each bank choice masks or keeps only its own columns (BBAN derived from the
    account's CB_ translation, same shape; IBAN emptied); one kept gives INCOMPLETE; a run
    with no choice is refused (ORA-20014).

  The full suite then: 707 checks pass, 5 fail: the Windows/Linux parity checks of S19, S22
  and S23 (report.html and the end of the run on the screen). The next bullet fixed them.
- **OP's Windows screen and report, brought level with 5e6f010** (the user's OK: "Port, then
  push"). 5e6f010 changed the Linux code (`anon_results.awk`, `anon_end.awk`,
  `anon_screen.sh`) but not `op/lib/anon_screen.ps1`. So from the same run folder, the Linux
  `report.html` had a verification line "Synthetic bank details" and 22 columns under
  "Attributes anonymized", and the Windows page had neither (21). Ported to
  `anon_screen.ps1`, line for line with the Linux code:
  - the figures: DERIVE counted with SELF_CODE (attributes); a column whose every step is
    DISABLED is not counted; a kept bank choice ("Master bank details", "Transaction
    IBAN/RIB") is listed with the switches off;
  - the verification parts: BANK_DETAILS = "Synthetic bank details", in the Linux order; a
    DISABLED check is not counted as checked, and the end screen adds "N kept as they are";
  - the wording: "Labels anonymized", "Attributes anonymized", "anonymized with it";
  - the switches table: "Other free text", then the two bank choices;
  - under a heading with no live view: "still running ... live view paused, the database is
    busy; the run goes on", as on Linux;
  - a bug: when a poll timed out, `anon.ps1` set `$state.PauseNoted`, which the run state did
    not have. Under `Set-StrictMode -Version 2.0` that throws, so the first poll that took over
    60 s would have ended a Windows run FAILED, its worker session closed in the middle of a
    statement. The run state has it now.

  Tests: S19, S22 and S23 pass (83 checks). S24 now also writes report.html and the end
  screen of both "one choice kept" runs and compares Windows with Linux. Full suite: 718
  checks pass, 0 fail. The suite does not reach the Windows switches table, the live note or
  the ready banner: those were checked on their own (`anon_screen.ps1` dot-sourced under
  `Set-StrictMode -Version 2.0`, its output stubbed), 16 checks pass.
- **The two bank-detail choices, documented** (the user's "Yes, document them"). Since
  5e6f010 they were described only in `22_epf_clone_runs.md`, and OP's template ini did not
  have them, although `/auto` refuses to run without them. Now:
  - `config/anonymization.template.ini`: `MASK_BANK_ACCOUNT_DETAILS=y` and
    `MASK_TRANSACTION_BANK_DETAILS=y`, in a section of their own. It says which columns each
    one covers (from `bank_group` in the engine), what `y` and `n` do, and that a run without
    `/auto` always asks them, whatever the file says (by design, as EPF's "asked every time
    at a terminal"), while `/auto` needs them in the file. Its NOTE no longer says that IBAN
    fragments are always erased;
  - `docs/OP_User_Guide.md`: both settings in the table, a paragraph on them (the CB_
    translation they need included), the `/auto` requirement, the two questions in the
    getting-ready sample, and INCOMPLETE when a choice is `n`.

  Tested: `anon.ps1`'s `Read-ConfigFile` and `Get-Settings` on the template, taken from the
  file by its AST, 8 checks pass. They cover the placeholder database refused, the database
  filled in accepted with both choices y, and the old template refused for the missing choice.
  The Linux wrapper with `--auto --dryrun`, on an ini made from the template with only the
  database filled in, in the container: exit 0, both choices shown as "anonymize". EPF's
  template already had its one choice. The tracked `config/anonymization.ini` is unchanged
  (no MASK keys: the wrappers ask).
- **Test inputs from this session:**
  - broken `epf_utils`: replace `GetDataHashCode` with one that returns `TO_CHAR(1 / 0)` for
    one table;
  - a REVIEW value: an UPDATE of a CHAR column whose `anon_meta.epf_item` rule is REVIEW;
  - an unknown key: `UPDATE oppayments.bulk_payment_additional_info SET key =
    'ZZ_UNKNOWN_KEY', value = 'x' WHERE key = '70' AND ROWNUM = 1`;
  - Ctrl+C: the container has no `pgrep`/`ps`. Find the `bash .../epf/lib/epf.sh` process
    through `/proc/*/cmdline` (keep the one whose parent is not epf.sh; pipe the search script
    to `docker exec -i anonv4-xe bash -s` so it does not match itself), then `kill -INT` it;
  - a part slow enough for a Ctrl+C mid-part: the `payment_utils` body of
    `epf_fixture_build.sql` (lines 213-239) with `DBMS_SESSION.SLEEP(0.01);` after the first
    BEGIN, piped to `ct_sys`. A3 then takes about 33 s on 3,000 payments. Pipe the original
    lines to put it back;
  - NOT NULL LOBs: fill the NULL values of `attachment.attachment_content` and
    `transmission_log.tr_log`, COMMIT, then `ALTER TABLE ... MODIFY <col> NOT NULL`;
  - "nothing changed" for a dry run: a fingerprint of OPPAYMENTS before and after, the sum of
    `ORA_HASH` per column, and of the LOB lengths and counts (`COUNT(lob)` is ORA-00932: count
    `DBMS_LOB.GETLENGTH(lob)`).
- **Gotchas:**
  - `ct_sys` takes one statement per line; two statements on one line fail with ORA-00933.
  - XE has no SYS.DBMS_OBFUSCATION_TOOLKIT: the fixture creates a stand-in in OPPAYMENTS
    (DBMS_CRYPTO MD5). Client 19c databases have the SYS package and its public synonym.
  - The pmon process is `xe_pmon_XE`.
  - The browser pane cannot screenshot local files: check report.html with grep.
- **Verifier negative test:** `ct_corrupt`, then
  `ct_script epf/verify/verify_epf_coverage.sql`. Expected: 20 FAIL, 2 REVIEW, 1 WARN, exit 2.
- **Results so far:**
  - run E-000042: PASS, 38,961 rows in 0:10, checks 10, 19 and 20 ok;
  - the verifier's negative test caught every fault in the right part;
  - a bad run id gives exit 1;
  - `--cleanup` as above;
  - dry run: exit 0;
  - refusal by check 20: exit 1, "Nothing was changed";
  - Ctrl+C: exit 5, STOPPED, the 11 triggers enabled again, and the trigger that was
    disabled before the run stays disabled. The INT came before the first part, so nothing
    had been changed;
  - REVIEW value plus broken `epf_utils`: DONE, exit 3 REVIEW REQUIRED, the HASH_FAILED
    warning under Good to know and in report.html, the verifier says REVIEW for
    `transmission_contract.hashcode`;
  - dry run after that run: every part "done by E-000302: skipped", exit 0;
  - INCOMPLETE (`ct_sync n`): exit 4;
  - password login (`--sid localhost:1521/XEPDB1`, `ANON_SYS_PASSWORD`): connected as SYS,
    and no file holds the password;
  - `--cleanup` on a fresh fixture: the fixture's own DBMS_CRYPTO grant stays and the
    stand-in stays VALID;
  - all 12 install scripts compile (`ct_install`);
  - second session: Ctrl+C in the middle of A3 (E-000304). A3 went on to 100% (17,468 rows),
    the eight other parts "not run", exit 5, STOPPED, 11 triggers enabled again and the one
    disabled before stayed disabled, undo put back, no EPF session left;
  - dry run with A3 done (E-000306, after the LOB fix): A3 "done by E-000304: skipped", the
    others counted, exit 0, the fingerprint the same before and after. Both NOT NULL LOB tables
    were sampled and rolled back;
  - the resume run (E-000307): the eight parts, PASS, exit 0. The 40 rows of both NOT NULL LOB
    columns hold an empty LOB, none NULL; nullable LOB columns are NULL;
  - EPF's own ini: the screen and report.html name `config/anonymization_epf.ini`; without the
    file, `--auto` gives exit 1 and the template hint.
  - third session, tablespaces: test tablespaces ANON_IDX and EPF_IDX in XEPDB1; two OP indexes
    put in ANON_IDX and every OPPAYMENTS index in EPF_IDX. OP's run on a fresh fixture: exit 0,
    PASS, "ANON_META on tablespaces USERS and ANON_IDX (indexes), like OP: created now",
    ANON_META's tables in USERS and its 21 index segments in ANON_IDX, a quota on both. EPF's
    dry run and run (`ct_run`, password login): exit 0, PASS, 38,961 rows, "EPF tables of
    ANON_META on tablespaces USERS and EPF_IDX (indexes), like OPPAYMENTS", the 14 EPF index
    segments in EPF_IDX, ANON_META given a quota on EPF_IDX. The manifest and report.html show
    the tablespaces; no file of a run holds the password;
  - third session, login: no ini (`ct_ask`): the database, the SYS password and the bank
    details asked, connected as SYS, exit 0. `--auto` with no password: exit 1, "SYS_PASSWORD
    is not set". The CDB root (`--sid localhost:1521/XE`): exit 1, "give the alias ... of its
    pluggable database". A wrong password with `--auto`: exit 1, "Check the SYS password"; at
    the question: asked three times, then exit 1. `--cleanup` with the password: exit 0. OP's
    dry run with no database in the ini: asked the database, both passwords and the two bank
    questions, no tablespace question, exit 0;
  - third session, OP's Windows wrapper: no relay any more (the scratchpads were cleared), so
    `Find-Tablespaces` and `Get-TablespaceText` were tested on their own: taken from
    `anon.ps1` by its AST, sqlplus stubbed, 16 checks pass (both blank, both given,
    placeholders, data only, none found, script failed, no session).

## 5. What is left, in order

Done in the second session: the container tests (Ctrl+C mid-part, NOT NULL LOB, dry run with
some parts done), the how-to `22_epf_clone_runs.md`, and the user's answers:

- obsolete scripts in `epf/sql`: **keep them** until the testing succeeds (maybe needed as
  reference);
- `epf/README.md`: rewritten short;
- ini: **EPF gets its own config files**: "if user only cares about op, no need to touch epf
  files". Done: `config/anonymization_epf.ini` and its template; OP's ini is untouched;
- commit: "commit all in main for now. once test is complete, we'll keep only what's necessary
  for release version." Done, with the exceptions in section 1.

Done in the third session: the user's first clone runs read (section 3), EPF's login made
OP's, the tablespaces found by OP and EPF, OP's regression suite brought up to date with
5e6f010, OP's Windows screen and report brought level with the Linux code (section 4), and
all of it pushed. Then the two bank-detail choices were documented in OP's template ini and
user guide (section 4), committed on main.

Done in the fourth session: the user's three fresh-clone runs read, EPF's bulk index (section 3),
EPF's Windows launcher and its tests against Linux, and OP's Windows wrapper made to run again
(section 3).

Done in the fifth session (2026-12-08): the user renamed the tree `Anonymization_v4/` to
`Anonymization/` and moved the v3 folders to `Old Scripts/`; the live docs, the tools, the test
notes and the release zip (`Anonymization_<version>.zip`, top folder `Anonymization`) follow
it, and the history notes keep the old name. The user's runs on six clones of two source
databases, read:

- **OP**: PASS on all five copies it completed, each with the one WARN of the earlier runs (about
  950 values in 8 code columns that are no recorded identifier). The copies of one source
  database give the same verification.
- **EPF**: PASS on two copies (3.7 h and 6 h of parts: the hash refresh of `audit_trail` and
  `audit_archive` is most of it, about 750 rows a second). Refused, nothing changed, on two
  copies of the database that passed on the third: check 19 found 0 of 20 payments holding
  the hash the run computes, where the passing copy found 1 of 20. One alike proves the
  formula, so 20 was too few: the check now takes 1,000 payments (about a second). Failed on
  one copy in its last part (settings and hashes, undone), after 3 h 14 min: ORA-29540, class
  BCryptPasswordEncoder does not exist. The copy lacks the application's Java class behind
  `epf_utils.bcrypt_encrypt`. The reset now writes a fixed bcrypt of `EPF` there (check 21,
  "Password function", says which it will do), and the verifier compares with the same hash.
  Tested in the container: a run with the bcrypt working and one with `epf_nojava.sql ON`
  (both PASS), the payment check with 3 % and 0 % of the hashes current (a note; refused).

Left:

1. **The user's runs on the clones go on**, from a new pull of main (the tree is now
   `Anonymization/`), in `tmux` on the database host: EPF again on the two refused copies
   (nothing was changed there), and the same command on the failed copy (it resumes at its last
   part: check 21 should say "fixed"). The copy whose OP run stalled still needs OP. Where the
   application's bcrypt runs, check 21 tries the fixed hash with it: "(it takes the fixed bcrypt
   of EPF too)" there is the proof that the application takes it (the fixture's stand-in does
   not, so the container shows "does not take"). They send back the exit code,
   `report.html`, `verify.txt`, `manifest.txt` (`report.txt` and `console.log` for exit code 1
   or 2) and how the screen looked on a real terminal (colours, the status line, dry run and
   `--cleanup`), which the container cannot show. Read the files, fix what they show, test the
   fix in the container, and add the gaps a clone shows to the inventory. Check the
   `tablespace_data`/`tablespace_index` lines of both manifests. A run with OP's Windows
   wrapper uses the code ported in the third session and the `Show-StatusText` fix of the
   fourth: the suite checks its report and end screen against Linux, a static check finds
   every command it calls defined, and a dry run through the relay (its tree: `op` and
   `config` with no ini; answers: database, SYS password, OP password `op`, 15 switches, 2
   bank questions) asked them all in order, loaded the inventory and ended with exit 0. OP has
   no test like `epf_windows.sh` yet.
2. **A question to relay to the other workspace's AI, if useful:** which
   `transmission_bank_param` keys hold values on the clones. The fixture has DNValue (3 rows)
   and FX_OTHER_KEY (4 rows, all NULL); the inventory decides only DNValue.
3. **Once testing is complete (the user's word):** a release version that keeps only what is
   needed. That means deleting the old `epf/sql` scripts and `epf/reference op wrapper script/`,
   and deciding about the notes in `unofficial docs`.

## 6. Memory

The memory index (`MEMORY.md`) points to `epf-review-20.md` (this work) and
`oracle-sandbox-testing.md` (the container). Update both when a step above is done.
