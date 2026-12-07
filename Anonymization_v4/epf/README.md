# epf/: the EPF (OPPAYMENTS) anonymization

This tool anonymizes the OPPAYMENTS schema of a restored copy of an EPF database. OP must have
been anonymized on that copy first, because EPF takes the replacements that OP recorded in
`anon_meta.code_map`. It runs on Linux with bash 4.2 or later and sqlplus, on the database host
or on another one that reaches the database. What it covers is listed in
`config/inventory_epf.csv`.

## Files

| Path | What it holds |
|------|---------------|
| `run_epf_anonymization.sh` | The launcher |
| `lib/` | The wrapper (`epf.sh`) and the programs that draw its screen and its report |
| `sql/10_*.sql` to `sql/66_*.sql` | The EPF tables of ANON_META, the engine and its nine parts. Every run installs them |
| `sql/run/` | The wrapper's entry scripts (plan, start, status, recover, tune, cleanup, ...) |
| `verify/verify_epf_coverage.sql` | The verifier: read-only and independent of the engine |
| `sql/run_*`, `sql/verify_e2*`, other `sql/*.sql` | Scripts of the earlier version, kept for reference until the tests are done |

## Configuration

EPF has its own file, `config/anonymization_epf.ini`. Copy it from
`config/anonymization_epf.template.ini`. OP's `anonymization.ini` is not read. Without the file,
the run asks for the database and the SYS password. The keys are:

- `ORACLE_SID`: the database of OP and OPPAYMENTS, as for OP (its alias in `tnsnames.ora`, or
  `host:port/service`; for a container database, the pluggable database's);
- `SYS_PASSWORD`: leave it blank, and it is asked for (`ANON_SYS_PASSWORD` with `--auto`);
- `TABLESPACE_DATA`, `TABLESPACE_INDEX`: leave them blank, and the tool uses those of OPPAYMENTS
  (where most of its tables are, and where most of its indexes are);
- `MASK_TRANSACTION_BANK_DETAILS`, `EPF_CUSTOM_INVENTORY`.

The template explains each key. The tool logs in as SYS with its password, on the database host
or from another one.

## Use

```
bash epf/run_epf_anonymization.sh --dryrun     # what a run would change; changes no data
bash epf/run_epf_anonymization.sh              # the run: checks, shows, asks for YES
bash epf/run_epf_anonymization.sh --cleanup    # when done with the copy: takes the tool out of OPPAYMENTS
bash epf/run_epf_anonymization.sh --help       # every option
```

## How a run works

- **Nine parts, in order:** account numbers, party and account codes, bank identifiers (BIC),
  references, key/value fields, free text, labels, codes in text and users, settings and hashes.
  Each part is one transaction. A new run resumes from the first part not done.
- **Checks:** 20 checks run before any change. When a required check is not met, the run is
  refused and nothing is changed.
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
- **Ctrl+C:** asks for a stop. The part under way finishes, the triggers are enabled again, and
  the run ends with exit code 5. A part is one transaction: it cannot be stopped half way, and
  on a large copy one part can take long.
- **A long run:** on the database host, start it in `tmux` or `screen`. A closed terminal or a
  dropped SSH connection does not stop a run: it goes on to its end without its screen, and its
  folder says how far it got (`console.log`). If its session was lost (killed, or the database
  restarted), `sqlplus sys@<database> as sysdba @epf/sql/run/recover.sql <run id>` ends it: it
  enables the triggers it disabled, puts the undo back and drops the index. Then a new run
  resumes.
- **At the end:** the verifier runs.

| Exit code | Meaning |
|-----------|---------|
| 0 | PASS (or a dry run that completed) |
| 1 | Failed, or not started (refused by its checks, or not confirmed) |
| 2 | FAIL: client data is still present, or a hash is stale |
| 3 | REVIEW REQUIRED: text columns with no rule, or values left for review |
| 4 | INCOMPLETE: the bank details of the payments were kept |
| 5 | Stopped with Ctrl+C |

Every run, dry runs included, leaves a folder `epf/logs/<date>_<time>_E-<run>/`. It holds
`report.html`, `report.txt`, `verify.txt`, `console.log`, `results.txt`, `manifest.txt` and
`inventory.sql`.

## The verifier by hand

Start sqlplus from the folder of the tree:

```
sqlplus sys@<database> as sysdba @epf/verify/verify_epf_coverage.sql [run id]
```

`<database>` is the alias the run used. With no run id, it verifies the last completed run.

Exit codes: 0 PASS, 2 FAIL, 3 REVIEW, 4 DISABLED, 1 could not run.

The verifier shares definitions with the engine (what a replacement looks like), never its
scope. It searches every listed column for original values, including the ones the engine
skipped. On OP, a verifier that reused the engine's assumptions could only confirm them, and a
run reported PASS with client data still present.

## Tests

`tests/regression/epf/` holds the tests in the Docker container: the fixture, the helpers
(`epf_container.sh`, whose header lists them) and the verifier's negative test
(`epf_corrupt.sql`).
