# 23 - Batches for big tables: OP 0.5.1, EPF 0.9.1

No client or instance names here: keep it that way.

## Why

On a client clone, an OP run got stuck: one UPDATE of `histo_reglement.compte` (about 110
million rows, about 26 GB of undo) filled the undo tablespace, failed with ORA-30036, and took
hours to roll back. One statement over a big table holds all its undo until it ends.

## What changed

**OP (engine 0.5.1).** `run_change` changes a table of `BATCH_MIN_ROWS` rows or more (default
100,000) in batches of its blocks - `t.ROWID BETWEEN` ranges read from `dba_extents` - each
committed. The batch size follows the database, as the purge tool does it: at most a quarter of
the undo tablespace, half the smallest online redo log and 60 seconds a batch, measured on every
batch; the first at most 1,024 blocks, each next one up to four times the one before, none below
8. `BATCH_SIZE=<n>` gives about *n* rows a batch instead (still within the undo). ORA-30036 on a
batch: the same range again, a quarter as big. The stop request is read between two batches. A
column stopped between two batches keeps them; the next run applies it again and changes only
what is still original. `run/tune.sql` (as SYS) sets `undo_retention` to 60 s for the work and
puts the value back at the end, however the run ends. The live line shows the batch:
`histo_reglement.compte 45%, batch 12 of ~40`.

**EPF (engine 0.9.1).** The same batches, through `epf_anon_engine.run_batched`, in every part.
The hashes of a big table are refreshed by pages of 500 primary keys, each committed. Each batch
and page records where it ended in `anon_meta.epf_batch`, in its own transaction: a run that
stopped or failed during a part keeps what its batches committed, and the next run goes on after
the last one, so that no row is changed twice. A part that completes deletes its places. A
statement whose values cannot be told from originals (A3 account numbers, RANDOM labels,
scrambled clearing codes) refuses to go on under other settings (ORA-20859). A part on small
tables stays one transaction, undone whole when it fails, as before. Its own checks (A3's IBAN
checksums) now run before its hashes, so that on small tables nothing is committed when they
fail.

**Screens and reports, both wrappers, Linux and Windows.** The live line shows the batch. A part
stopped or failed between two batches shows "N rows kept, a new run finishes the part"; the end
screen and `report.html` say what was kept. The settings card of the EPF report has a
"Batches" row. The ini templates have `BATCH_SIZE=auto` and `BATCH_MIN_ROWS=100000`.

**One fix on the way (EPF, LABELS).** A row that the labels UPDATE changes for one of its
columns used to get a label in every LABEL column of that table, NULL ones included. A NULL
label now stays NULL.

## Tested (regression container, Oracle XE 21c)

- OP suite: 718 checks pass.
- OP on the fixture made big (600,000 rows of `histo_operation`, partitioned, partly on a
  bigfile tablespace): one statement, batches, and a run stopped between two batches then
  resumed give the same values in all 80 columns of the fixture.
- OP with a 12 MB undo tablespace: "the undo tablespace could not hold a batch of 896 blocks;
  again in batches of 224", and the run completed.
- OP's live line on a terminal: `histo_operation.clearing_member 3%, batch 5 of ~18 . 29,672
  rows`.
- OP's Windows launcher through the relay, with `BATCH_SIZE=50` and `BATCH_MIN_ROWS=1`: PASS,
  the same screen as the Linux launcher on the same data, the undo lines included
  ("retention 60 s while the run works", "retention back to 900 s").
- EPF, default settings (no table is big enough for batches): PASS, 42,021 rows changed.
- EPF with `BATCH_SIZE=50` and `BATCH_MIN_ROWS=1` (every statement in batches of 8 blocks):
  PASS, the same 42,021 rows, and every one of the 760 columns of OPPAYMENTS the same as after
  the run without batches (count and hash of the values).
- Stops between batches, each followed by a run that resumes: in an A3 statement, in the A3
  payment hashes, in BIC, in REFS, in LABELS. Each stopped with exit code 5 and "rows kept";
  the last run: PASS; the 760 columns the same as without batches.
- A failure after two committed batches (BIC), then a run: FAILED with "105 rows kept", then
  PASS; the 760 columns the same.
- The live line on a terminal: `payment hashes 50%, batch 3 of ~6 . 17,468 rows . 0:21 left`.
- Windows against Linux: the end screen and `report.html` of the stopped and of the failed run
  are byte for byte the same (epf_parity.sh); epf_windows.sh, the EPF launchers end to end on
  both systems with the default settings (dry, cleanup, run, noindex, kill, stop, resume): the
  same screens, 7 of 7.

Not tested here: ORA-30036 in EPF (the same code as OP's), OP's live line with several batches
on Windows (the Windows fixture's tables fit in one batch each), a table of 100 million rows,
and the undo retention on a database that is not a pluggable one.

## On the clone

Restore the raw dump, then run OP and EPF as before; the batch keys can stay at their
defaults. On the history tables the live line shows the batches, and Ctrl+C stops within about
a minute. If a run stops or fails, the same command finishes it.
