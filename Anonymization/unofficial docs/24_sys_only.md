# 24 - OP 0.5.2: SYS is the only login; one-shot and filled-config runs

No client or instance names here: keep it that way.

## Why

Asked on 2026-12-09: "let's fix op to require only sys not op then test it", and to test the
runs started without questions - one-shot, with only the required parameters - and with a filled
configuration file, for OP and EPF. EPF already logged in as SYS only.

## What changed

**OP 0.5.2 - one login.**

- Both wrappers (`op/lib/anon.sh`, `op/lib/anon.ps1`) connect as SYS only: the test, the
  metadata, the worker, the monitor, the results and the verifier. No OP password is asked for,
  read from the environment (`ANON_OP_PASSWORD`) or used from the ini (an `OP_PASSWORD` left in
  an older file is ignored). The screen says `Database  <alias>: connected as SYS (Oracle 19.3)`.
- Why it is safe: the engine is `op.anon_engine`, owned by OP with definer rights. SYS installs
  it (`CREATE OR REPLACE PACKAGE op.anon_engine`) and calls it, and it changes OP's tables with
  OP's own privileges (the grants of `10_create_metadata_schema.sql`, unchanged), as before.
  Every other script already named `op.` and `anon_meta.` objects; the one exception,
  `run/engine.sql`, read `user_objects` and now reads `all_objects` of OP.
- The right database: connected as OP, a wrong database failed at the login. As SYS it does not,
  so `run/session.sql` also prints `ANON_OWNER|<0|1>`, and the run ends before anything when the
  alias is the root of a container database (as EPF does) or a database with no OP schema.
- The SQL-only runner `op/sql/00_run_op_anonymization.sql` stays in its SYS session. It takes no
  OP password, so its parameters after the SYS password move down by one (&3 is now
  `TABLESPACE_DATA`, &25/&26 the two bank choices).
- What the operator is told to run by hand is SYS too, `sqlplus sys@<database> as sysdba @...`
  (sqlplus asks for the password):
  - `status.sql` (the "look at the run from another window" hint, Linux and Windows);
  - the verifier (the NOT VERIFIED end text, Linux and Windows; the runner's last PROMPT);
  - `stop.sql`, `recover.sql`;
  - the helper scripts of `tests/manual` and the three `tools/*.sql`. They already named every
    object by its owner, so only their usage lines changed.
- Ini files: `OP_PASSWORD` removed from `config/anonymization.ini` and the template. Guides,
  README, `tools/README.md` and the regression suite follow; version 0.5.2.

**EPF - `--auto` without the ini.** `--auto --force --sid <db> --bank y|n` with
`ANON_SYS_PASSWORD` was refused when `config/anonymization_epf.ini` did not exist, although the
help says `--auto` takes its values "from the configuration file, the command line and the
environment". The early refusal is gone (Linux and Windows). The checks that follow still stop a
run that lacks the database, the password or the bank choice, each with one line and exit
code 1. The Configuration line then says "none (config/anonymization_epf.ini): the values come
from the command line and the environment". Template and `epf/README.md` say so, with a
one-shot example.

## Tested (regression container, Oracle XE 21c; Windows through the relay)

- **OP suite:** 721 checks, 0 failed, after one check was brought up to date (S22 expected
  `ANON_SESSION|OP|`, now `ANON_SESSION|SYS|` and `ANON_OWNER|1`). The new checks:
  - S23: logged in as SYS only, no OP password asked for or used;
  - S23: a wrong SYS password, exit code 1;
  - S23: the root of a container database (`.../XE`), exit code 1 and nothing done, and
    `run/session.sql` finds no OP schema there.
  - S22-S24 run again after the hint changes.
- **One-shot and filled-config runs** (`scratchpad` script `oneshot.sh`, not in the repo):

| Tool | Platform | Started as | Result |
|---|---|---|---|
| OP | Linux, Windows | one-shot: `--auto --force`, ini with `ORACLE_SID` and the two bank choices only, `ANON_SYS_PASSWORD` | exit 0, PASS, nothing asked |
| OP | Linux, Windows | filled ini (every key, `SYS_PASSWORD` in it, an old `OP_PASSWORD` too), no options | the two bank questions and YES only; exit 0, PASS |
| OP | Linux, Windows | filled ini, `--auto --force` | exit 0, PASS, nothing asked |
| OP | Linux, Windows | `--auto` with no ini (Linux) / no bank choice / no password | exit 1, one line naming what is missing |
| EPF | Linux, Windows | one-shot: no ini, `--auto --force --sid <db> --bank y`, `ANON_SYS_PASSWORD` | exit 0, PASS, nothing asked (refused before the fix) |
| EPF | Linux, Windows | minimal ini (`ORACLE_SID`, `MASK_TRANSACTION_BANK_DETAILS`), `--auto --force` | exit 0, PASS |
| EPF | Linux, Windows | filled ini, no options | the bank question and YES only; exit 0, PASS |
| EPF | Linux, Windows | filled ini, `--auto --force` | exit 0, PASS |
| EPF | Linux, Windows | no ini and: no options / no `--sid` / no `--bank` / no password | exit 1, one line naming what is missing |

- Every run that connected said "connected as SYS"; no run asked for a password. The SYS
  password is in no file the runs left (0 in the run folders, the config folders and the
  screens). The ini files that held it were deleted, and the undo is back to 900 s.
- **By hand, as SYS** (`helpers_sys.sh`), after an OP run, each with 0 ORA-/SP2-/PLS- lines:
  - `status.sql` (COMPLETED) and the verifier (RESULT: PASS);
  - the six `tests/manual` scripts;
  - the three tools: `coverage.md` written, `FLAG_IMPACT`, `SOURCE_POPULATION` and `LEAK_SCAN`
    in ANON_META, nothing created in SYS's schema.

## Not changed

EPF's login (SYS only already). OP has no `--sid`/`--bank`: its one-shot needs an ini holding
`ORACLE_SID` and both bank choices. EPF's options exist, so EPF's one-shot needs no ini.

## Left for the release (2026-12-09)

1. `tools/make_release.ps1`:
   - its allow-list lacks `op/sql/run/tablespaces.sql`, `tune.sql` and `status.sql`, which both
     wrappers call: a zip built today fails on every run;
   - it ships no EPF file at all, and its header still says "epf/ notes only";
   - it ships the `.html`/`.docx` guides, which are no longer kept up to date (the `.md` are) and
     still show the OP login.
2. The clean-up the user set for after the tests: the old `epf/sql` scripts and
   `epf/reference op wrapper script/`, and what to do with `unofficial docs`.
3. The user's clone runs with OP 0.5.2 and EPF 0.9.1 on the copies not retested yet.
4. Optional: `--sid`/`--bank` for OP, for a one-shot without an ini (the user's call: OP is the
   reference).
