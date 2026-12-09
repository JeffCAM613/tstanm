# EPF Anonymization - User Guide

**KTP Payment Factory - EPF schema (OPPAYMENTS) - version 0.9.4**

This guide is for the person who runs the tool: what to prepare, what to type, what you will see,
how to know it worked - and what to do when the verification leaves values for review. You do not
need the internals for any of it; they are in the *EPF Anonymization - Technical Guide*.

---

## 1. What this tool does

It takes a **restored copy** of a KTP Payment Factory database on which **OP was anonymized
first**, and removes the client data from OPPAYMENTS, the payment schema of EPF, so that the copy
can be used for testing and support without exposing real information.

| | |
|---|---|
| **Reuses OP's replacements** | Every party, bank-account and bank code takes the replacement OP gave it (`E_0000412`, `CB_0001093`, ...), so OP and EPF still match on the copy. A code OP never had gets one of EPF's own: `U_0000001` for a party, `CU_0000001` for an account |
| **Replaces account numbers** | Account numbers and IBANs get synthetic values of the same shape, with valid check digits |
| **Replaces references** | A reference the client assigned (an external id, a file name) gets one replacement of the same shape, the same in every column |
| **Empties free text** | Comments, names, addresses, file contents, the bank details of the payments: emptied |
| **Masks labels and users** | Screen labels become a prefix and the row's key, or random digits; user names their replacement |
| **Makes settings inert** | URLs, hosts, mail addresses and secrets get a placeholder; every password becomes the bcrypt of `EPF`; the hashes are computed again with the application's own functions |
| **Proves the result** | After a run, a verification checks every column it covers and says PASS, FAIL, REVIEW REQUIRED or INCOMPLETE |

What is covered is listed in `config\inventory_epf.csv`, and in the site inventory
`config\inventory_epf_custom.csv` when there is one; the settings are in
`config\anonymization_epf.ini`.

> ### Read this before anything else
>
> **This is irreversible and it changes millions of rows.** Run it against a restored copy only,
> never against production, and only **after the OP anonymization has completed on the same
> copy**. A run asks you to type `YES` after its checks, and that is the last point at which you
> can stop with nothing changed.

---

## 2. Before you begin

- [ ] A **restored copy** of the database - not production
- [ ] The **OP anonymization completed on that copy**, and its `ANON_META` kept: EPF reads the
      replacements OP recorded there (`anon_meta.code_map`). Do not drop `ANON_META` between OP and
      EPF
- [ ] Oracle **19c** or later
- [ ] The **Oracle client with SQL\*Plus** on the machine you run from - Windows or Linux - and the
      database reachable by an alias in `tnsnames.ora` or as `host:port/service`
- [ ] On **Windows**: `sqlplus.exe` in `PATH` (or in `ORACLE_HOME\bin`), and **Windows PowerShell
      5.1** - part of every supported Windows version
- [ ] On **Linux**: `sqlplus` in `PATH` (or in `$ORACLE_HOME/bin`), **bash 4.2** or later and
      **awk** (section 12)
- [ ] The **SYS** password - the only login the run needs
- [ ] About **an hour** of uninterrupted time for a run on a production-sized copy
- [ ] A machine **on the same network as the database**

The checks of the run refuse it when OP has not completed on this database, so a run on the wrong
copy changes nothing.

---

## 3. What is in the package

The release zip holds OP and EPF. What EPF uses:

```
Anonymization\
|- config\
|  |- anonymization_epf.template.ini  copy it to anonymization_epf.ini
|  |- inventory_epf.csv               what EPF anonymizes, shipped
|  |- inventory_epf_custom.csv        this site's rows: you create it when you need one (section 8)
|- epf\
|  |- run_epf_anonymization.bat       >>> what you run on Windows <<<
|  |- run_epf_anonymization.sh        >>> what you run on Linux <<<
|  |- lib\                            the run's screen and report (PowerShell; bash and awk)
|  |- sql\                            the engine, its nine parts and the scripts the run sends
|  |- verify\                         the verification
|  |- logs\                           one folder per run
|  |- README.md                       a short reference
|- docs\                              the guides of OP and of EPF
|- tests\manual\                      optional helper scripts, read-only
```

You only ever launch `epf\run_epf_anonymization.bat` on Windows, or `epf/run_epf_anonymization.sh`
on Linux. Both run the same engine, the same SQL and the same checks, show the same screens and
write the same `report.html`; the Linux options are written `--dryrun`, `--auto`... (section 12).

---

## 4. Step 1 - Configure

```batch
cd Anonymization
copy config\anonymization_epf.template.ini config\anonymization_epf.ini
```

On Linux:

```bash
cd Anonymization
cp config/anonymization_epf.template.ini config/anonymization_epf.ini
```

EPF has its own file: OP's `anonymization.ini` is not read. Open `config\anonymization_epf.ini` and
fill in the database. **Leave the SYS password blank**: it is then asked for when the run starts,
masked, and passed to SQL\*Plus on its input only - never on a command line, never written down.
The file is fully commented.

| Setting | Default | What it means |
|---|---|---|
| `ORACLE_SID` | - | The database of OP and OPPAYMENTS, as for OP: its alias in `tnsnames.ora`, or `host:port/service`. For a container database, its pluggable database. `/sid` on the command line wins over it |
| `SYS_PASSWORD` | blank | Leave it blank: it is asked for. Without questions (`/auto`) it comes from `ANON_SYS_PASSWORD` in the environment |
| `TABLESPACE_DATA` / `TABLESPACE_INDEX` | OPPAYMENTS' | Where EPF's tables of `ANON_META` go (a few MB). Blank: where most of the tables and of the indexes of OPPAYMENTS are |
| `MASK_TRANSACTION_BANK_DETAILS` | asked, Enter = `y` | The bank details of the payments: bank, branch and account numbers, clearing codes. `y` anonymizes them; `n` keeps them to troubleshoot payment files, and the run then ends INCOMPLETE |
| `EPF_CUSTOM_INVENTORY` | `inventory_epf_custom.csv` | The site inventory, a file in `config\` (section 8). Blank: `inventory_epf_custom.csv`, when there is one |
| `BATCH_SIZE` | `auto` | A big table is changed in batches, each committed (section 6). `auto`: each batch sized as the run goes. A number: about that many rows a batch |
| `BATCH_MIN_ROWS` | `100000` | Tables with fewer rows are changed in one statement each |

**The bank details** are asked at every run started without `/auto`, whatever the file says
(Enter answers `y`): the originals may be needed to troubleshoot payment files, so each run decides
again. `/bank y` or `/bank n` gives the answer on the command line.

**Without questions.** `/auto` asks nothing: the values come from the file and the command line,
the SYS password from `ANON_SYS_PASSWORD`. With `/sid` and `/bank`, `/auto` needs no file at all:

```batch
set ANON_SYS_PASSWORD=...
epf\run_epf_anonymization.bat /auto /dryrun /sid EPFDB /bank y
epf\run_epf_anonymization.bat /auto /force /sid EPFDB /bank y
```

On Linux (the password typed once, not shown):

```bash
read -rsp 'SYS password: ' ANON_SYS_PASSWORD; echo; export ANON_SYS_PASSWORD
epf/run_epf_anonymization.sh --auto --dryrun --sid EPFDB --bank y
epf/run_epf_anonymization.sh --auto --force --sid EPFDB --bank y
```

---

## 5. Step 2 - The dry run

**Always do this first.** A dry run makes every check a run makes and counts what a run would
change, part by part, on the same code path. It changes no data: it only installs the tool (its
tables in `ANON_META`, its packages in OPPAYMENTS).

```batch
epf\run_epf_anonymization.bat /dryrun
```

```bash
epf/run_epf_anonymization.sh --dryrun          # on Linux
```

### Getting ready

The run finds SQL\*Plus, reads the configuration, asks what it leaves blank, connects as SYS,
creates or updates EPF's tables of `ANON_META`, installs the engine and loads the inventory:

```
 EPF Anonymization 0.9.4                                                 dry run
 -------------------------------------------------------------------------------

 Getting ready
   sqlplus            C:\oracle\product\19.0.0\client_1\bin\sqlplus.exe
   Configuration      config\anonymization_epf.ini

 -- Password -------------------------------------------------------------------
 > SYS password: ********

 -- Bank details of the payments -----------------------------------------------
   WARNING: the original bank details of the payments may be needed to troubleshoot payment files.
   N keeps them as they are in this copy. Y anonymizes them. Press Enter for Y.
 > Anonymize the bank details of the payments? [Y/n]:
   Database           EPFDB: connected as SYS (Oracle 19.21)
   Metadata           EPF tables of ANON_META on tablespace DATA, like OPPAYMENTS: up to date (0:01)
   Engine             version 0.9.4 and its nine parts (installed, 0:02)
   Inventory          729 items (729 shipped, 0 of this site): 729 in this database

   What is anonymized (config\inventory_epf.csv)
   Part                      What it does
   Account numbers           synthetic numbers and IBANs; hashes refreshed
   Party, account codes      OP's replacements of party and account codes
   Bank identifiers (BIC)    the replacements OP recorded, one per bank
   References                one replacement per reference, shape kept
   Key/value fields          the values of client keys emptied
   Free text                 emptied: free text, file names, LOBs
   Labels                    a prefix and the row key, or random digits
   Codes in text, users      codes in conditions replaced; user names
   Settings and hashes       made inert; passwords reset; hashes refreshed
   Bank details of payments  anonymize
   Every part is on: a full anonymization.
```

A missing SQL\*Plus, a wrong alias or a wrong password is a line here, before anything else
happens.

### The checks

The first step plans the run and makes its 22 checks, then shows them as a table (an extract):

```
 1 of 2  Checking and planning (read-only)                         done    0:02
         9 parts to do, on 57 tables

   Check                                 Needed     Now
   OP anonymization completed here       required   ok
       OP run R-000001 completed on this database
   EPF parts installed                   required   ok
       9 packages valid
   Undecided (REVIEW) columns empty      optional   ok
       no REVIEW column holds a value
   Translations of OP recorded           required   ok
       25,412 codes OP replaced (anon_meta.code_map)
   Every text column in the inventory    optional   ok
       every text and LOB column of OPPAYMENTS has its rule
   Payment hash as stored                required   ok
       1,000 of 1,000 payments chosen at random hold the hash the run computes
   Every key with a value known          required   ok
       every key that holds a value in the key/value tables is in the inventory
   Party and account codes translatable  required   ok
       every party and account code has a translation: OP's, or one of EPF's own for a code OP never
       had

   Every required check is met: a run can go ahead as things are.
```

A **required** check that is not met stops the run there, with what happens and what to do. An
**optional** one that is not met lets it go on, and says how the run will end. An **info** check
says what the run will do with what it found.

### Counting what a run would change

One line for each part, rewritten in place while it counts:

```
 2 of 2  Counting what a run would change
         Account numbers        [####################] 100%   2 tables           17,468 values   0:03
         Party, account codes   [####################] 100%   11 tables           3,724 values   0:01
         ...
         Settings and hashes    [####################] 100%   26 tables             438 values   0:00
```

`Ctrl+C` stops it once the part it counts is done.

### The end of a dry run

```
 ===============================================================================
  A run would change 42,021 values in 57 tables.
  Its verification would be expected to PASS.
  Nothing was changed.
 ===============================================================================
```

Then the table of the parts, **Good to know**, and **Next**. The run folder and its `report.html`
follow (section 7).

**What to act on before the real run:** a required check not met (the dry run says what to do),
and what it says would be left for review: the run itself will tell you how to settle those
(section 8).

---

## 6. Step 3 - The run

```batch
epf\run_epf_anonymization.bat
```

```bash
epf/run_epf_anonymization.sh                   # on Linux
```

The same getting ready and the same checks, on the database as it is now. If they pass, the run
says what it will change and asks:

```
 ===============================================================================
  Ready. This replaces the client data of OPPAYMENTS on EPFDB:
  - 9 parts, on 57 tables: account numbers; party, account codes; bank identifiers (BIC);
    references; key/value fields; free text; labels; codes in text, users; settings and hashes
  - the 11 UPDATE triggers of OPPAYMENTS are disabled while it works, and enabled again at its end
  - the database is made ready first: four redo groups of 1 GB where they are smaller (they stay),
    and an undo retention of 60 s and an index on payment(bulk_payment_id) while it works
  It cannot be undone: run it on a restored copy only.
 ===============================================================================
 > Type YES to start: YES
```

Anything but `YES` ends the run with nothing changed. Then:

```
 2 of 4  Making the database ready (redo, undo, index)             done    0:00
 3 of 4  Anonymizing
         triggers of OPPAYMENTS: 11 disabled until the end of the run
         Account numbers        [####################] 100%   2 tables           17,468 rows   0:03
         Party, account codes   [####################] 100%   11 tables           3,724 rows   0:00
         ...
         Settings and hashes    [####################] 100%   26 tables             438 rows   0:00
         triggers of OPPAYMENTS: 11 enabled again
 4 of 4  Verifying (read-only)                                     done    0:02

 ===============================================================================
  DONE   42,021 rows changed in 0:12. Verification: PASS.
         Every part is done, no original value was found where the inventory covers, and nothing was
         left for review.
 ===============================================================================
```

The nine parts run in order, each one committed when it is done. The triggers of OPPAYMENTS are
disabled for the work and enabled again at its end - also when it fails or is stopped.

### The database made ready

Once `YES` is typed, the run makes the redo four groups of 1 GB where it is smaller (they stay; a
pluggable database's redo is the container's, and is kept), keeps the undo for 60 seconds while it
works (put back at its end), and - when PAYMENT has no index on `bulk_payment_id` - builds one for
its work and drops it at its end: the hash of a bulk payment reads PAYMENT by that column, and
without an index each bulk is a full read of PAYMENT, hours on a large one. A run that cannot build
it does not start. `/no-tune` leaves all three as they are.

### Big tables: batches

A table of `BATCH_MIN_ROWS` rows or more (default 100,000) is changed in batches of its blocks,
each committed, so that no statement needs more undo than the database has. With
`BATCH_SIZE=auto` the run sizes them as it goes: the first at most 1,024 blocks, each next one up
to four times the one before, none above a quarter of the undo tablespace, half the smallest online
redo log or about a minute of work. The live line shows the batch
(`payment, batch 12 of ~40`). A run that stops or fails during a part keeps what its batches
committed, and the next run goes on from the last one: no row is changed twice.

### The verdict

| Verdict | Exit code | Means |
|---|---|---|
| **PASS** | 0 | No original value found where the inventory covers, the bank details anonymized, nothing left for review, a rule for every text column |
| **FAIL** | 2 | An original value is still where it should have been replaced, or a hash is stale. Do not hand over the copy |
| **REVIEW REQUIRED** | 3 | Values nobody decided on are still in place: a column with no rule, values under a key no row names, or a REVIEW column that holds values. Section 8 |
| **INCOMPLETE** | 4 | The bank details of the payments were kept, as asked (`n`) |

Every run ends with its exit code in words, for example `Exit code 0: done, verified: PASS.`

---

## 7. The run folder and report.html

Every run - dry runs, refused and failed runs included - leaves a folder
`epf\logs\<date>_<time>_E-<run>\` (`epf/logs/...` on Linux):

| File | |
|---|---|
| `report.html` | The result: opened in your browser at the end (`/no-open` leaves it closed). On a Linux server its path is shown: copy it to a PC to read it |
| `report.txt` | What the engine printed, line by line |
| `verify.txt` | What the verification printed (a run) |
| `console.log` | Every line of the screen, and the engine's |
| `results.txt` | The figures `report.html` is built from |
| `manifest.txt` | The run in `key=value` lines: settings, steps and their times, checks, verdict, exit code |
| `inventory.sql` | The inventory as it was loaded |

`report.html` is one self-contained file. It shows:

- the verdict in a word and the result in one sentence, with the main figures;
- what was done (or, for a dry run, what a run would change), part by part;
- the verification, part by part (a run);
- what was left for review, and the columns with no rule;
- **To settle what was left for review** (a run that ends REVIEW REQUIRED): for each check, a
  query that lists its values and the lines for the site inventory, each with a Copy button
  (section 8);
- the checks, the settings used, the duration of each step;
- Good to know, and Next;
- folded: every item of the inventory with a filter, what is not in this database, and the full
  text output.

It holds counts, names of tables and columns, and the queries and lines above - which name, at
most, the keys of a key/value column (such as `op.epf_pay_currency`) - **never the values left for
review**. Those appear only when you run a query on the database.

---

## 8. When the run ends REVIEW REQUIRED

```
 ===============================================================================
  DONE   42,021 rows changed in 0:12. Verification: REVIEW REQUIRED.
         The verification found values left for review in 1 check.
 ===============================================================================
```

The copy is anonymized everywhere the inventory decides. But the verification found values that
**nobody decided on**, and they are still as they were. They come in three kinds:

| Kind | How it is named | Means |
|---|---|---|
| A column with no rule | `invoice.site_note` | A text or LOB column of OPPAYMENTS in no row of the inventory: a column of a newer EPF version, or of this site |
| Values under a key no row names | `secured_data.code [other nom_table]` | In a column whose rows each cover some values of a key (`[only-if: nom_table in (...)]`), values under a key none of them names |
| A REVIEW column that holds values | `some_table.some_column` | The inventory marks the column REVIEW: classified, its role not settled |

**Settling them is your call.** Look at the values first: they may hold no client data at all
(currency codes, statuses, technical codes), and your assessment may accept the copy as it is. To
record a decision - and have the verification say PASS - you put one line per decision in the site
inventory and run EPF again on the same copy. The tool gives you everything for it; the four steps
below take a few minutes.

### Step 1 - Look at the values

The tool gives, for each check left for review, **a query that lists its values** and **the lines
of the site inventory that would settle it**. They are in three places:

- `report.html`, card **To settle what was left for review**, with a Copy button on each;
- `verify.txt` in the run folder, at its end;
- the screen of the verification, when you run it by hand (section 13).

For `secured_data.code [other nom_table]`, the query is:

```sql
SELECT t.nom_table, t.code, COUNT(*) AS n
  FROM oppayments.secured_data t
 WHERE t.code IS NOT NULL
   AND CASE WHEN (UPPER(t.nom_table) IN ('OP.EPF_ENTITY'))
              OR (UPPER(t.nom_table) IN ('OP.EPF_ENTITY_ACC_SEC'))
              OR (UPPER(t.nom_table) IN ('OP.EPF_FINANCIALITEM', 'OP.EPF_PAYMENT_MODE'))
            THEN 1 ELSE 0 END = 0
 GROUP BY t.nom_table, t.code
 ORDER BY 1, n DESC
 FETCH FIRST 200 ROWS ONLY;
```

Run it in SQL\*Plus as SYS (`sqlplus sys@EPFDB as sysdba`), on a machine that may see the data.
**It shows client data: keep what it returns on the database's machine** - do not paste it in a
ticket or a mail.

**A summary you can share.** `tests\manual\epf_left_for_review.sql` says what the values of each
check are, without showing any (it names the keys, as the lines do):

```batch
sqlplus sys@EPFDB as sysdba @tests\manual\epf_left_for_review.sql
```

```
Run E-000011: 1 check(s) left for review. Their queries and lines: report.html or verify.txt of that run.

secured_data.code [other nom_table]
  nom_table                       what the values are             values        rows    length
  op.epf_pay_currency             letters only                         2           3         3
  op.epf_test_view                a code OP replaced                   1           2         4

A code OP replaced: a CODE line (PARTY or BANK_ACCOUNT, as the column's other CODE lines). No client
data: a KEEP line. Then run EPF again on this copy, a dry run first.
```

The kinds are: *no letter or digit*; *a code OP replaced* (a party or account code OP translated);
*a replacement of OP* or *of EPF's own* (already anonymized); else, by shape - *digits only*,
*letters only*, *letters and digits*, *with spaces or signs*. Give it a run number to read an
older run (`... epf_left_for_review.sql 11`); with none it reads the last run that left checks for
review.

### Step 2 - Decide

| What the values are | The line to keep |
|---|---|
| No client data: currency codes, statuses, types, product names | `KEEP,TECHNICAL` |
| Party codes - OP's codes of entities, portfolios, counterparties (the helper says *a code OP replaced*) | `CODE,PARTY` |
| Bank-account codes | `CODE,BANK_ACCOUNT` |
| Free text, names, addresses, anything else personal (a whole column only) | `NULL_OUT,NONE` |

A value OP replaced gets the replacement OP gave it; a party or account code OP never had gets one
of EPF's own (`U_0000001`, `CU_0000001`). A `CODE` line follows the column's other `CODE` lines:
under `secured_data.code`, `PARTY` for a view of parties, `BANK_ACCOUNT` for a view of accounts.

### Step 3 - Write the lines in the site inventory

The site inventory is `config\inventory_epf_custom.csv` (or the file `EPF_CUSTOM_INVENTORY` names).
**Create it if there is none**: a text file, one line per row, in the same format as
`inventory_epf.csv`:

```
table_name,column_name,rule,category,source,notes
```

Lines starting with `#` are ignored, and so is the header line. The notes are everything after the
fifth comma, so they may hold commas; the `[...]` options come first in them. Keep the rows of
this site here rather than in `inventory_epf.csv`: this file survives a new release of the tool.

**One rule to know: a site row replaces every shipped row of its table and column.** That is why
the lines the tool gives you repeat the column's other rows first, as `CUSTOM`, then offer the
choices, each commented out with `#`. Copy all the lines, then **remove the `#` of the one you
choose**. The lines the report gives for `secured_data.code [other nom_table]`:

```csv
# A site row replaces every shipped row of its column: the rows of secured_data.code first,
# as they are. Then, for the other nom_table values, keep one of the last lines (remove its #)
# - KEEP when they hold no client data. Then run EPF again on this copy.
# To decide the nom_table values apart, give each its own line.
secured_data,code,CODE,PARTY,CUSTOM,[only-if: nom_table in (op.epf_entity)] Perimeter of parties: ...
secured_data,code,CODE,BANK_ACCOUNT,CUSTOM,[only-if: nom_table in (op.epf_entity_acc_sec)] Perimeter of accounts
secured_data,code,KEEP,TECHNICAL,CUSTOM,[only-if: nom_table in (op.epf_financialitem, op.epf_payment_mode)] Flow items and payment modes: no OP identity
#secured_data,code,KEEP,TECHNICAL,CUSTOM,[only-if: nom_table in (op.epf_pay_currency, op.epf_test_view)] no client data: kept as it is
#secured_data,code,CODE,PARTY,CUSTOM,[only-if: nom_table in (op.epf_pay_currency, op.epf_test_view)] party codes: replaced as OP replaced them
#secured_data,code,CODE,BANK_ACCOUNT,CUSTOM,[only-if: nom_table in (op.epf_pay_currency, op.epf_test_view)] bank-account codes: replaced as OP replaced them
```

**Example 1 - one key, no client data.** The values under `op.epf_pay_currency` are currency codes
(`EUR`, `USD`): keep the first three lines as they are, and the `KEEP` line for that key:

```csv
secured_data,code,CODE,PARTY,CUSTOM,[only-if: nom_table in (op.epf_entity)] Perimeter of parties
secured_data,code,CODE,BANK_ACCOUNT,CUSTOM,[only-if: nom_table in (op.epf_entity_acc_sec)] Perimeter of accounts
secured_data,code,KEEP,TECHNICAL,CUSTOM,[only-if: nom_table in (op.epf_financialitem, op.epf_payment_mode)] Flow items and payment modes: no OP identity
secured_data,code,KEEP,TECHNICAL,CUSTOM,[only-if: nom_table in (op.epf_pay_currency)] currency codes: no client data
```

**Example 2 - two keys, decided apart.** Under `op.epf_test_view` the helper finds *a code OP
replaced*: those are party codes. Each key gets its own line:

```csv
secured_data,code,CODE,PARTY,CUSTOM,[only-if: nom_table in (op.epf_entity)] Perimeter of parties
secured_data,code,CODE,BANK_ACCOUNT,CUSTOM,[only-if: nom_table in (op.epf_entity_acc_sec)] Perimeter of accounts
secured_data,code,KEEP,TECHNICAL,CUSTOM,[only-if: nom_table in (op.epf_financialitem, op.epf_payment_mode)] Flow items and payment modes: no OP identity
secured_data,code,KEEP,TECHNICAL,CUSTOM,[only-if: nom_table in (op.epf_pay_currency)] currency codes: no client data
secured_data,code,CODE,PARTY,CUSTOM,[only-if: nom_table in (op.epf_test_view)] party codes of the test view
```

**Example 3 - a column with no rule.** `invoice.site_note` holds notes typed by users. It has no
other row, so one line is enough:

```csv
invoice,site_note,NULL_OUT,NONE,CUSTOM,notes typed by users: emptied
```

**Example 4 - a REVIEW column.** The column holds a status code, no client data:

```csv
some_table,some_column,KEEP,TECHNICAL,CUSTOM,a status: no client data
```

When a column had several rows, they are all in the lines the report gives: keep them, and only
change the commented choices.

### Step 4 - Run EPF again on this copy

A dry run first, then the run - the same commands as before, on the same copy:

```batch
epf\run_epf_anonymization.bat /dryrun
epf\run_epf_anonymization.bat
```

The run reads the inventory again, with your lines (`Inventory 730 items (726 shipped, 4 of this
site)`: the 4 lines of `secured_data.code` of example 1 in place of its 3 shipped rows). Then:

- **A `KEEP` line** changes no data: the parts done before are skipped, and the verification runs
  with the new rows.
- **A `CODE` line** has the party and account codes done again, then the settings and hashes.
  **A `NULL_OUT` line** has the free text done again, then the settings and hashes. Each changes
  only what is still to change - the values of your new line: what the first run changed is not
  changed again. Good to know says which part is done again, and why:

```
  Good to know (2)
   - The part of the party and account codes is done again: its inventory rows changed since run
     E-000011 did it. What that run changed is not changed again.
   - The settings and hashes are done again, after a part done in this run: the hashes are made
     last.
```

The verification then says PASS - exit code 0 - once every value has a rule:

```
 ===============================================================================
  DONE   2 rows changed in 0:05. Verification: PASS.
         Every part is done, no original value was found where the inventory covers, and nothing was
         left for review.
 ===============================================================================
```

**A copy an earlier version did.** On a copy whose run was made by EPF 0.9.3 or before, the first
run of 0.9.4 does the codes, the free text and the settings and hashes again once, whatever your
lines say: those versions did not record the rows each part was done with. They change nothing
already changed, but they read their tables again - a few minutes on a large copy.

**To verify again without a change**, the command is at the end of the run (`To verify this copy
again: ...`, section 13). It reads the inventory the last run loaded: a line you add to the CSV
counts only once a run has read it.

### What a site row can do, and what it cannot

| A site row can | A site row cannot |
|---|---|
| `KEEP` a column, or the values of some keys of it | take a column out of the work of a part: the parts work on the columns of the shipped inventory, and a site `KEEP` on a shipped `NULL_OUT` column does not keep its values |
| `CODE,PARTY` or `CODE,BANK_ACCOUNT` a column, or some keys of it (`[only-if: ...]`) | empty the values of one key (`NULL_OUT` with `[only-if]`): the key/value part has keys of its own |
| `NULL_OUT` a whole column | apply other rules (`TRANSLATE`, `LABEL`, `SYNTHETIC`, ...): their parts have their own columns |

A need beyond the left column is a change of the tool: send the maintainer the check's name and the
output of `epf_left_for_review.sql`, which holds no value of the data.

---

## 9. Stopping a run, and when something goes wrong

### Ctrl+C

`Ctrl+C` asks the run to stop **once the part it is working on is done** - in a big table, **after
the batch it is working on**. The run enables the triggers of OPPAYMENTS again and ends
**STOPPED** (exit code 5). A part stopped between two batches keeps them ("N rows kept, a new run
finishes the part"). From another session, as SYS:

```batch
sqlplus sys@<database> as sysdba @epf\sql\run\stop.sql <run id>
```

**Closing the window during a run is not safe on Windows:** the triggers could stay disabled. If
its session was lost - the window closed, the database restarted - this ends it: it enables the
triggers it disabled, puts the undo back and drops the index it built:

```batch
sqlplus sys@<database> as sysdba @epf\sql\run\recover.sql <run id>
```

On Linux, a closed terminal or a dropped SSH connection does not stop the run: it goes on to its
end without its screen, and its folder says how far it got (`console.log`).

### A new run resumes

**It is safe to run again.** Remove the cause and run the same command: it resumes from the first
part not done, after the last batch committed. Run it **with the same bank-details answer and the
same inventory**: a part whose values cannot be told from originals (account numbers, random
labels, scrambled clearing codes) refuses to go on under other settings (`ORA-20859`), so that no
value is changed twice.

### How a run ends when it does not complete

| Screen | Exit | Means | What to do |
|---|---|---|---|
| `NOT STARTED   ...: not met.` | 1 | A required check refused the run. Nothing was changed | What the check says. Then a dry run |
| `NOT STARTED   You did not type YES.` | 1 | Not confirmed. Nothing was changed | Run again when ready |
| `FAILED   ...` | 1 | An error, named on the screen and in `report.txt` | Remove the cause and run again: it resumes |
| `STOPPED   On request ...` | 5 | Ctrl+C | Run again: it resumes |

### Common problems

| What you see | What it means | What to do |
|---|---|---|
| `OP anonymization completed here - NOT MET` | OP has not run to its end on this database, or its run is another database's | Complete the OP anonymization on this copy first |
| `Party and account codes translatable - NOT MET` | A code OP knows but did not translate in that column, or a value over 80 bytes | `tests\manual\epf_untranslated_codes.sql` says what OP knows of each value - counts only |
| `Every key with a value known - NOT MET` | A key/value table holds values under a key the tool does not know | The keys are the tool's own: send the check's line to the maintainer |
| `Payment hash as stored - NOT MET` | No payment holds the hash the run computes: this EPF version may hash otherwise | Send `report.txt` to the maintainer |
| `Password function  info  fixed` | The application's Java bcrypt does not run on this copy (`ORA-29540`) | Nothing: every password becomes a fixed bcrypt of `EPF`, and EPF still logs in |
| The index on `payment(bulk_payment_id)` could not be built | No room in the tablespace of the indexes of PAYMENT | Make room, or build that index yourself, then run again. Nothing was changed |
| `ORA-20859 ... with other settings` | A part stopped in the middle is resumed with another bank-details answer or inventory | Run with the same answer and inventory as the run that stopped |
| `sqlplus not found` | No Oracle client in `PATH` or `ORACLE_HOME\bin` | Install the client, or add its `bin` folder to `PATH` |
| `... failed: ORA-12154` | The database alias is unknown | Check `ORACLE_SID` and `tnsnames.ora`, or use `host:port/service` |
| `... failed: ORA-01017` | Wrong password | It is asked again |
| `inventory_epf_custom.csv, line 5: ...` | A line of the site inventory cannot be read | Correct the line, or comment it out with `#` |

---

## 10. Your own columns

The site inventory is also where a column of this site goes before the first run - a column the
dry run lists under *Columns with no rule*, for example. The rules, the format and the limits are
those of section 8, step 3; the dry run checks the lines and counts what they would change.

```csv
invoice,site_note,NULL_OUT,NONE,CUSTOM,notes typed by users
my_table,party_code,CODE,PARTY,CUSTOM,the party of the row
my_table,status,KEEP,TECHNICAL,CUSTOM,
```

The engine's checks, the dry run, the verification and the report all read it.

---

## 11. After the copy is handed over

Take the tool out of OPPAYMENTS - its packages, and the privileges it gave:

```batch
epf\run_epf_anonymization.bat /cleanup
```

`ANON_META` keeps the runs; a next run installs the tool again. `ANON_META` also holds OP's
`code_map`, which maps every replacement back to the real code: once OP and EPF are done, the copy
verified and handed over, remove it as the OP guide says (`DROP USER anon_meta CASCADE;`). Keep the
run folders: they say what was done to the copy.

---

## 12. Running on Linux

`epf/run_epf_anonymization.sh` is the same run as `epf\run_epf_anonymization.bat`: the same engine,
SQL, checks, screens, run folder and `report.html`, from the same
`config/anonymization_epf.ini`. It needs bash 4.2 or later, awk and the usual system commands.

```bash
unzip Anonymization_<version>.zip
cd Anonymization
epf/run_epf_anonymization.sh --help
```

A long run: start it in `tmux` or `screen`, or in the background, asking nothing:

```bash
read -rsp 'SYS password: ' ANON_SYS_PASSWORD; echo; export ANON_SYS_PASSWORD
nohup epf/run_epf_anonymization.sh --auto --force --bank y > run.out 2>&1 &
tail -f run.out
```

To stop it as Ctrl+C would: `kill -INT <pid>`. A server has no browser: the end of the run gives
the path of `report.html`; copy it to a PC to read it.

| | Windows | Linux |
|---|---|---|
| Command | `epf\run_epf_anonymization.bat` | `epf/run_epf_anonymization.sh` |
| Options | `/dryrun`, `/auto`, `/force`, `/sid`, `/bank`, `/no-tune`, `/cleanup`, `/inventory`, `/verbose`, `/no-open`, `/no-color`, `/help` | the same with `--` (`-dryrun` and `/dryrun` are accepted too) |
| A password while it is typed | shown as `*` | not shown |
| The terminal closed during a run | not safe: `recover.sql` (section 9) | the run goes on to its end |
| `report.html` at the end | opened in the browser | its path; opened only on a desktop |

---

## 13. Quick reference

```batch
epf\run_epf_anonymization.bat /dryrun           what a run would change; changes no data
epf\run_epf_anonymization.bat                   the run: checks, then asks for YES
epf\run_epf_anonymization.bat /auto             asks nothing (still asks for YES)
epf\run_epf_anonymization.bat /auto /force      asks nothing at all
epf\run_epf_anonymization.bat /sid EPFDB        the database, instead of ORACLE_SID
epf\run_epf_anonymization.bat /bank y           the bank details of the payments, not asked
epf\run_epf_anonymization.bat /no-tune          redo, undo and indexes left as they are
epf\run_epf_anonymization.bat /cleanup          when done: the tool out of OPPAYMENTS
epf\run_epf_anonymization.bat /help             every option
```

| | |
|---|---|
| Run folder | `epf\logs\<date>_<time>_E-<run>\` (`epf/logs/...` on Linux) |
| The site inventory | `config\inventory_epf_custom.csv` - create it when you need it |
| Settle what was left for review | `report.html`, card *To settle what was left for review*; then run EPF again (section 8) |
| What the values left for review are, counts only | `sqlplus sys@<database> as sysdba @tests\manual\epf_left_for_review.sql [run]` |
| Codes the run cannot translate, counts only | `sqlplus sys@<database> as sysdba @tests\manual\epf_untranslated_codes.sql` |
| Verify again | `sqlplus sys@<database> as sysdba @epf\verify\verify_epf_coverage.sql [run]` |
| Stop a run from another session | `sqlplus sys@<database> as sysdba @epf\sql\run\stop.sql <run id>` |
| After a closed window | `sqlplus sys@<database> as sysdba @epf\sql\run\recover.sql <run id>` |
| Exit codes | `0` PASS (a dry run: completed) - `1` failed or not started - `2` FAIL - `3` REVIEW REQUIRED - `4` INCOMPLETE - `5` stopped |

On Linux the same commands, with `/` in the paths and `--` before the options.
