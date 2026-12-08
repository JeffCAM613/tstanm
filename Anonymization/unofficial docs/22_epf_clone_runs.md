# EPF: a run on a client clone

For your own runs on the throwaway clones. No client or instance names here: keep it that way.

## Before

- OP has been anonymized on this clone. (The run refuses otherwise: check "OP anonymization
  completed here".)
- A clone that EPF has not anonymized yet. On one where every part was done before, a run only
  verifies: "nothing to do: every part was done by an earlier run".
- Linux, bash 4.2 or later, and sqlplus that reaches the database: on the database host, or on
  another machine. You need the SYS password; the tool never uses `/ as sysdba`.
- The folders `epf/` and `config/` of the tree, in one folder. The EPF launcher does not need
  `op/`.
- `config/anonymization_epf.ini` is optional. Without it, the run asks for the database (the
  same alias as for OP) and the SYS password. With it (a copy of
  `config/anonymization_epf.template.ini`):

  ```
  ORACLE_SID=<the alias in tnsnames.ora, or host:port/service: the same as for OP>
  SYS_PASSWORD=
  TABLESPACE_DATA=
  TABLESPACE_INDEX=
  MASK_TRANSACTION_BANK_DETAILS=y
  EPF_CUSTOM_INVENTORY=
  BATCH_SIZE=auto
  BATCH_MIN_ROWS=100000
  ```

  Leave `SYS_PASSWORD` blank: it is asked for, masked. Leave the tablespaces blank: the tool
  uses those of OPPAYMENTS (where most of its tables are, and where most of its indexes are).
  `EPF_CUSTOM_INVENTORY` is optional (a site inventory file in `config/`). Leave the two batch
  keys as they are: a table of 100,000 rows or more is changed in batches, each committed,
  sized to the undo and the redo of the clone.

## The run

From the folder of the tree:

1. `bash epf/run_epf_anonymization.sh --dryrun`: installs the tool, runs the checks, counts
   what a run would change. It changes no data. Expected exit code: 0. A REQUIRED check that
   is not met would refuse the run: fix it first.
2. `bash epf/run_epf_anonymization.sh`: checks again, shows what it will change, asks for YES.
   At the end, `echo $?` gives the exit code.
3. Ctrl+C asks for a stop. The part under way finishes first - on a big table, the batch under
   way does, about a minute at most. The run then ends STOPPED (exit 5): "N rows kept, a new
   run finishes the part" when it stopped between two batches. The same command resumes from
   the first part not done, after its last batch. Keep `MASK_TRANSACTION_BANK_DETAILS` as it
   was for that run.
4. If the terminal closes, the run goes on to its end and leaves its folder.
5. When you have finished with the clone (optional): `bash epf/run_epf_anonymization.sh
   --cleanup`. It takes the tool out of OPPAYMENTS. ANON_META keeps the runs.

Exit codes:

| Code | Meaning |
|------|---------|
| 0 | PASS (or a dry run that completed) |
| 1 | failed, or refused by its checks |
| 2 | FAIL: client data is still there, or a hash is stale |
| 3 | REVIEW REQUIRED |
| 4 | INCOMPLETE (bank details kept) |
| 5 | stopped with Ctrl+C (between two parts, or two batches of a big table) |

## What to send back

- The exit code.
- From the run folder `epf/logs/<date>_<time>_E-<run>/`: `report.html`, `verify.txt` and
  `manifest.txt`. For exit code 1 or 2, also `report.txt` and `console.log`.
- Also, what the screen looked like (colours, the status line) for the dry run and for
  `--cleanup`. The container cannot show this.

These files contain counts and the names of tables, columns and keys, but no values from the
tables. `manifest.txt` names the database. Send them in the chat only and never commit them.

## The verifier by hand

It is read-only. Start sqlplus from the folder of the tree:

```
sqlplus sys@<database> as sysdba @epf/verify/verify_epf_coverage.sql 42
```

`<database>` is the alias the run used. `42` verifies run E-000042; with no number, it verifies
the last completed run.

Exit codes: 0 PASS, 2 FAIL, 3 REVIEW, 4 DISABLED, 1 could not run.
