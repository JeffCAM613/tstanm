# EPF: a run on a client clone

For your own runs on the throwaway clones. No client or instance names here: keep it that way.

## Before

- OP has been anonymized on this clone. (The run refuses otherwise: check "OP anonymization
  completed here".)
- You are on the database host, as the owner of the Oracle software (`sqlplus / as sysdba`
  works), with bash 4.2 or later.
- The folders `epf/` and `config/` of the tree are copied to one folder on the host. The EPF
  launcher does not need `op/`.
- `config/anonymization_epf.ini`, EPF's own file (OP's `anonymization.ini` is not read):
  copy `config/anonymization_epf.template.ini` and fill in:

  ```
  ORACLE_SID=<the instance on this host>
  SYS_PASSWORD=
  ORACLE_PDB=<the pluggable database of OPPAYMENTS; blank if there is none>
  TABLESPACE_DATA=<tablespace>
  TABLESPACE_INDEX=<tablespace>
  MASK_TRANSACTION_BANK_DETAILS=y
  EPF_CUSTOM_INVENTORY=
  ```

  With `SYS_PASSWORD` blank, the tool logs in with `/ as sysdba`. `EPF_CUSTOM_INVENTORY` is
  optional (a site inventory file in `config/`).

## The run

From the folder of the tree:

1. `bash epf/run_epf_anonymization.sh --dryrun`: installs the tool, runs the checks, counts
   what a run would change. It changes no data. Expected exit code: 0. A REQUIRED check that
   is not met would refuse the run: fix it first.
2. `bash epf/run_epf_anonymization.sh`: checks again, shows what it will change, asks for YES.
   At the end, `echo $?` gives the exit code.
3. Ctrl+C asks for a stop. The part under way finishes first, which can take a while on a
   large table. The run then ends STOPPED (exit 5). The same command resumes from the first
   part not done.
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
| 5 | stopped with Ctrl+C |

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
sqlplus / as sysdba
ALTER SESSION SET CONTAINER = <PDB>;        -- only for a pluggable database
@epf/verify/verify_epf_coverage.sql 42      -- run E-000042; with no number: the last completed run
```

Exit codes: 0 PASS, 2 FAIL, 3 REVIEW, 4 DISABLED, 1 could not run.
