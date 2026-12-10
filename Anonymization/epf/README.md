# epf/: the EPF (OPPAYMENTS) anonymization

This tool anonymizes the OPPAYMENTS schema of a restored copy of an EPF database. OP must have
been anonymized on that copy first, because EPF takes the replacements that OP recorded in
`anon_meta.code_map`. It runs on Linux with bash 4.2 or later, and on Windows with Windows
PowerShell 5.1, which Windows has. Either way it needs sqlplus, on the database host or on
another one that reaches the database. Both launchers do the same run with the same screen, and
leave the same files. What it covers is listed in `config/inventory_epf.csv`.

The guides say more: `docs/EPF_Anonymization_User_Guide.md` for the person who runs it, including how to
settle what a run left for review, and `docs/EPF_Anonymization_Technical_Guide.md` for how it works.

## Files

| Path | What it holds |
|------|---------------|
| `run_epf_anonymization.sh` | The launcher on Linux |
| `run_epf_anonymization.bat` | The launcher on Windows |
| `lib/` | The wrapper (`epf.sh` on Linux, `epf.ps1` on Windows) and what draws its screen and its report |
| `sql/10_*.sql` to `sql/66_*.sql` | The EPF tables of ANON_META, the engine and its nine parts. Every run installs them |
| `sql/run/` | The wrapper's entry scripts (plan, start, status, recover, tune, cleanup, ...) |
| `verify/verify_epf_coverage.sql` | The verifier: read-only and independent of the engine |
| `sql/run_*`, `sql/verify_e2*`, other `sql/*.sql` | Scripts of the earlier version, kept in the repository for reference until the tests are done; not in the release zip |

## Configuration

EPF has its own file, `config/anonymization_epf.ini`. Copy it from
`config/anonymization_epf.template.ini`. OP's `anonymization.ini` is not read. Without the file,
the run asks for the database and the SYS password; with `--auto` they come from `--sid` and
`ANON_SYS_PASSWORD`, and the bank choice from `--bank`. The keys are:

- `ORACLE_SID`: the database of OP and OPPAYMENTS, as for OP (its alias in `tnsnames.ora`, or
  `host:port/service`; for a container database, the pluggable database's);
- `SYS_PASSWORD`: leave it blank, and it is asked for (`ANON_SYS_PASSWORD` with `--auto`);
- `TABLESPACE_DATA`, `TABLESPACE_INDEX`: leave them blank, and the tool uses those of OPPAYMENTS
  (where most of its tables are, and where most of its indexes are);
- `MASK_TRANSACTION_BANK_DETAILS`, `EPF_CUSTOM_INVENTORY`;
- `BATCH_SIZE` (`auto`), `BATCH_MIN_ROWS` (`100000`): the batches of a big table, as for OP
  (below).

The template explains each key. The tool logs in as SYS with its password, on the database host
or from another one.

## Use

On Linux:

```
bash epf/run_epf_anonymization.sh --dryrun     # what a run would change; changes no data
bash epf/run_epf_anonymization.sh              # the run: checks, shows, asks for YES
bash epf/run_epf_anonymization.sh --cleanup    # when done with the copy: takes the tool out of OPPAYMENTS
bash epf/run_epf_anonymization.sh --help       # every option
```

Without questions, with or without the file (the password is typed once, not shown):

```
read -rsp 'SYS password: ' ANON_SYS_PASSWORD; echo; export ANON_SYS_PASSWORD
bash epf/run_epf_anonymization.sh --auto --force --sid <database> --bank y
```

On Windows, from a Command Prompt or PowerShell window (`/dryrun`, `-dryrun` and `--dryrun`
are the same option):

```
epf\run_epf_anonymization.bat /dryrun
epf\run_epf_anonymization.bat
epf\run_epf_anonymization.bat /cleanup
epf\run_epf_anonymization.bat /help
```

## How a run works

- **Nine parts, in order:** account numbers, party and account codes, bank identifiers (BIC),
  references, key/value fields, free text, labels, codes in text and users, settings and hashes.
  A part on small tables is one transaction. A new run resumes from the first part not done.
  Each part has its own list of columns. The codes part also takes the site rows (source CUSTOM)
  `CODE` `PARTY` and `BANK_ACCOUNT`, and the free-text part the site `NULL_OUT` rows without
  `[only-if]`.
- **A part done again:** each completed part records the inventory rows it was done with
  (`anon_meta.epf_part_rows`). A new run does the codes, the free text, and the settings and
  hashes again when their rows changed, or when the run before did not record them (a version
  before 0.9.4). It also does the settings after any other part. They change only what is still
  to change. The other parts are done once: a change of their rows applies to the next copy (a
  warning).
- **Big tables, in batches:** a statement over a table of `BATCH_MIN_ROWS` rows or more (default
  100,000) runs batch by batch over the table's blocks, each committed, sized as OP sizes its own:
  the first at most 1,024 blocks, each next one up to four times the one before, none above a
  quarter of the undo tablespace, half the smallest online redo log or about a minute
  (`BATCH_SIZE=auto`; a number: about that many rows a batch). The hashes of such a table are
  refreshed by pages of 500 rows, each committed too. Each batch records where it ended
  (`anon_meta.epf_batch`, in the same transaction): a run that stopped or failed during a part
  keeps what its batches committed, and the next run goes on from the last one - no row is
  changed twice. A part that completes deletes its places. The live line shows the batch
  (`payment, batch 12 of ~40`).
- **Checks:** 22 checks run before any change. When a required check is not met, the run is
  refused and nothing is changed. Among them:
  - *Party and account codes translatable:* every party and bank-account code of OPPAYMENTS
    takes the replacement OP gave it (`anon_meta.code_map`). A value OP did not translate is,
    the first that holds:
    - a value with no letter or digit (`-`, blanks). It is no code, and stays as it is.
    - a code that OP's map or OP's identities hold as it is (one OP kept, one of the other
      domain, a bank identifier), or a value over 80 bytes. The run is refused.
    - one code OP translated, but for case or spaces (`abc ` for `ABC`). It takes that code's
      translation.
    - otherwise, a code OP never had, such as an account deleted from OP whose payments were
      kept. It gets a replacement of EPF's own: `U_0000001` for a party, `CU_0000001` for an
      account. That replacement is the same in every column, and `anon_meta.epf_code_own`
      keeps it, so a run that resumes gives it again.

    "Good to know" counts both kinds. A column marked `[else: NULL_OUT]` empties a value that
    no other column holds. `tests/manual/epf_untranslated_codes.sql` (read-only, counts only)
    says what OP knows of each value.
  - *Payment hash as stored:* the run writes the payment hash with a copy of the formula of
    `payment_utils.GetPaymentHash`. It compares that copy with the hash stored on 1,000
    payments chosen at random. One payment alike proves the formula: the others held a hash
    that was stale before the run (a note). None alike refuses the run: this EPF version may
    hash otherwise.
  - *Password function:* the passwords of ADMIN_USER become the bcrypt of `EPF`, made by the
    application's `epf_utils.bcrypt_encrypt`. That function is a Java class, which a copy can
    lack (ORA-29540: class BCryptPasswordEncoder does not exist). The run then writes a fixed
    bcrypt of `EPF` instead (cost 10, made with a bcrypt that gives the published test
    vectors), and EPF still logs in. The verification checks it the same way.
- **While it works:** it disables the UPDATE triggers of OPPAYMENTS that are enabled, and enables
  the same triggers again at the end. It keeps the undo for 60 s and puts the setting back at
  the end. Where the redo is smaller, it makes it four groups of 1 GB (not in a pluggable
  database).
- **The index on `payment.bulk_payment_id`:** the parts that change payments (account numbers,
  codes) refresh the hash of each bulk payment with the application's
  `payment_utils.GetBulkPaymentHash`, which reads PAYMENT by `bulk_payment_id`. With no index on
  that column, each bulk is a full read of PAYMENT: on a clone with 2 million payments, about
  0.4 s a bulk, many hours in all. When PAYMENT has none, the run builds
  `oppayments.epf_anon_payment_bulk` where the indexes of PAYMENT are, and drops it at the end.
  An index the copy already has is used and left alone. A run that cannot build it does not
  start, and changes nothing. `--no-tune` leaves the redo, the undo and the indexes as they are.
- **Ctrl+C:** asks for a stop. The part under way finishes - in a big table, the batch under way
  does - the triggers are enabled again, and the run ends with exit code 5. A part stopped
  between two batches keeps them ("N rows kept, a new run finishes the part"); the next run
  finishes it. Run it with the same `MASK_TRANSACTION_BANK_DETAILS` and inventory: a part whose
  values cannot be told from originals (account numbers, random labels, scrambled clearing
  codes) refuses to go on under other settings (ORA-20859), so that no value is changed twice.
- **A long run:** on the database host, start it in `tmux` or `screen`. A closed terminal or a
  dropped SSH connection does not stop a run: it goes on to its end without its screen, and its
  folder says how far it got (`console.log`). On Windows, keep its window open to the end:
  closing it is not a safe way to stop, Ctrl+C is. If its session was lost (killed, or the
  database restarted), `sqlplus sys@<database> as sysdba @epf/sql/run/recover.sql <run id>`
  ends it: it enables the triggers it disabled, puts the undo back and drops the index. Then a
  new run resumes.
- **At the end:** the verifier runs. For each item it leaves for review it gives a query that
  lists its values, and the lines of the site inventory (`config/inventory_epf_custom.csv`) that
  settle it (`anon_meta.epf_verify_fix`; `verify.txt`; report.html). After the lines are put in,
  a run again on the same copy applies them and verifies again.
  `tests/manual/epf_left_for_review.sql` (read-only, counts only) says what the values are.

| Exit code | Meaning |
|-----------|---------|
| 0 | PASS (or a dry run that completed) |
| 1 | Failed, or not started (refused by its checks, or not confirmed) |
| 2 | FAIL: client data is still present, or a hash is stale |
| 3 | REVIEW REQUIRED: text columns with no rule, or values left for review |
| 4 | INCOMPLETE: the bank details of the payments were kept |
| 5 | Stopped with Ctrl+C (between two parts, or two batches of a big table) |

Every run, dry runs included, leaves a folder `epf/logs/<date>_<time>_E-<run>/`
(`epf\logs\...` on Windows). It holds `report.html`, `report.txt`, `verify.txt`, `console.log`,
`results.txt`, `manifest.txt` and `inventory.sql`.

## The verifier by hand

Start sqlplus from the folder of the tree:

```
sqlplus sys@<database> as sysdba @epf/verify/verify_epf_coverage.sql [run id]
```

`<database>` is the alias the run used. With no run id, it verifies the last completed run. On
Windows the path is `@epf\verify\verify_epf_coverage.sql`.

Exit codes: 0 PASS, 2 FAIL, 3 REVIEW, 4 DISABLED, 1 could not run.

The verifier shares definitions with the engine (what a replacement looks like), never its
scope. It searches every listed column for original values, including the ones the engine
skipped. On OP, a verifier that reused the engine's assumptions could only confirm them, and a
run reported PASS with client data still present.

## Tests

In the source repository (not in the release zip), `tests/regression/epf/` holds the tests in the
Docker container: the fixture, the helpers
(`epf_container.sh`, whose header lists them), the verifier's negative test
(`epf_corrupt.sql`), and `epf_nojava.sql ON|OFF`, which makes the fixture's bcrypt raise
ORA-29540 as on a copy without the application's Java class (a run then writes the fixed bcrypt
of `EPF`, and its verification passes). Two compare the Windows wrapper with the Linux one, from
Git Bash on Windows:

- `epf_windows.sh` runs both launchers on the same data and compares their screens and exit
  codes: a dry run and `--cleanup`, a run (PASS), a run whose index cannot be built (FAILED), a
  run whose session is killed (FAILED), and Ctrl+C (STOPPED) then the run again (PASS). On
  Windows, sqlplus is a stand-in that runs sqlplus in the container
  (`tests/regression/windows/Relay.cs`), and Ctrl+C is typed into a console of the run's own
  (`tests/regression/windows/Keys.cs`). `epf_slow.sql` slows the fixture's payment hash down,
  so that a part lasts long enough to be stopped or killed.
- `epf_parity.sh` draws the end of a run and `report.html` from one run folder both ways (the awk
  programs and `epf_end_screen.ps1` with `lib/epf_html.ps1`), and compares them.
