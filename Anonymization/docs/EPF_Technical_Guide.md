# EPF Anonymization - Technical Guide

**KTP Payment Factory - EPF schema (OPPAYMENTS) - version 0.9.4**

Everything needed to understand, operate, maintain and extend the tool. For the run-it-and-go
instructions - and the steps to settle what a run left for review - read the *EPF Anonymization -
User Guide*.

---

## Contents

1. [Purpose and scope](#1-purpose-and-scope)
2. [The design: OP first, one inventory, nine parts](#2-the-design-op-first-one-inventory-nine-parts)
3. [The inventory](#3-the-inventory)
4. [The nine parts](#4-the-nine-parts)
5. [A part done again](#5-a-part-done-again)
6. [The run](#6-the-run)
7. [The checks](#7-the-checks)
8. [Batches, stopping, failing and resuming](#8-batches-stopping-failing-and-resuming)
9. [The dry run](#9-the-dry-run)
10. [Verification](#10-verification)
11. [What was left for review, and how it is settled](#11-what-was-left-for-review-and-how-it-is-settled)
12. [The run folder, results.txt and report.html](#12-the-run-folder-resultstxt-and-reporthtml)
13. [Metadata schema reference](#13-metadata-schema-reference)
14. [Extending coverage](#14-extending-coverage)
15. [Versions](#15-versions)
16. [File reference](#16-file-reference)
17. [Error codes](#17-error-codes)
18. [Known limitations](#18-known-limitations)

---

## 1. Purpose and scope

The tool removes the client data from OPPAYMENTS, the payment schema of KTP Payment Factory, on a
restored copy of a database **on which OP was anonymized first**. It is the second half of one job:
OP's anonymization replaces the party, bank-account and bank codes of OP and records each
replacement in `anon_meta.code_map` and `anon_meta.component_map`; EPF gives every copy of those
codes in OPPAYMENTS the same replacement, so that OP and EPF still match, and anonymizes what only
EPF holds - account numbers, references, free text, labels, settings.

### What "anonymized" means here

| Data | Becomes |
|---|---|
| Party and bank-account codes (entities, portfolios, accounts) | The replacement OP gave them (`E_0000412`, `CB_0001093`); a code OP never had, one of EPF's own (`U_0000001`, `CU_0000001`) |
| Bank identifiers (BIC) and their bank, location and branch parts | The replacements OP recorded for each part (`component_map`); a part OP never saw, one allocated by the same rules and recorded there |
| Account numbers, IBANs | Synthetic values of the same shape, with valid check digits; one original, one synthetic value, in every column |
| References the client assigned (external ids, message ids, file names) | One replacement per original and domain, its shape kept, the same in every column |
| Free text, names, addresses, file contents, LOBs | Emptied (a marker where the column is NOT NULL; the row's own id where it is in a unique key) |
| Values of the client keys of key/value tables | Emptied |
| Screen labels | A prefix and the row's key (`[label: PREFIX_]`), or random digits of the same layout |
| Codes inside conditions and quoted lists | Each original code replaced, the other words kept |
| User names, descriptions of users | The user's login |
| URLs, hosts, mail addresses, paths, secrets | A placeholder of their kind |
| Passwords of the application's users | The bcrypt of `EPF` |
| Row hashes | Computed again, last, with the application's own functions |

### What is deliberately not anonymized

- **Amounts and dates** - as in OP (`KEEP,AMOUNT`, `KEEP,DATE`).
- **The logins of EPF's users** - kept on purpose, as OP keeps its logins (`KEEP,LOGIN`).
- **Countries, public market data, product configuration, codes with few values** - `KEEP` with
  the category that says why.
- **The bank details of the payments, when the run is told to keep them** (`n`): the run then
  ends INCOMPLETE.

---

## 2. The design: OP first, one inventory, nine parts

**OP first.** EPF does not decide what a party or an account is: OP did, on the same copy, and
recorded every replacement it applied. EPF reads those maps (`code_map`, `component_map`,
`identity_inventory`), and its checks refuse a run when OP has not completed on this database. A
party code therefore becomes, in OPPAYMENTS, exactly what it became in OP.

**One inventory.** `config\inventory_epf.csv` lists every character and LOB column of OPPAYMENTS
with its rule (section 3). The run loads it into `anon_meta.epf_item`, and from there it drives:

- the checks and the plan: what is in this database, what each part covers, what has no rule;
- the dry run's counts, and the run's figures, part by part;
- the **verification**, which reads the inventory - not the lists inside the packages - so that a
  column the inventory names and a part forgot is found;
- the report, and the lines it proposes to settle what was left for review.

**Nine parts.** The work is done by nine PL/SQL packages, one per kind of change (section 4).
Their lists of columns are **in the packages**: each part was written and tested against the
tables it changes, with the joins, keys and hashes each table needs. From 0.9.4 two of them also
take the site rows of their rules from the inventory (section 4, *Site rows*). The inventory and
the packages are kept in step by the verification: a column the inventory decides and its part
does not change is a FAIL.

**The originals are not stored.** A value that must be told from a replacement is looked up by
its keyed hash (`epf_synthetic_map`, `epf_ref_source`). The tables that do hold originals are
OP's maps and EPF's code lookups (section 13): they go with `ANON_META` at hand-over.

---

## 3. The inventory

### Format

```
table_name,column_name,rule,category,source,notes
```

- Lines starting with `#` are comments; blank lines are ignored; the header line is skipped.
- Case does not matter: names, rules and categories are loaded in upper case.
- The **notes are the rest of the line**, commas included. They start with the column's options
  (`[only-if: ...]`, `[else: ...]`, ...), then free words for the reader.
- A column name of `*` stands for every character column of the table that has no row of its own.
- The loader refuses a line with fewer than four fields, a name that is not an Oracle name, or a
  rule or category that is not a single word - with the file and line number.
- Every **character and LOB column** has a row. Columns of type NUMBER and DATE are kept by type
  (ids, amounts, flags, dates) and have none.

### Rules

| Rule | Category | What it does | Part |
|---|---|---|---|
| `SYNTHETIC` | `NONE` | Synthetic account numbers and IBANs; presence, format and links kept | Account numbers |
| `CODE` | `PARTY`, `BANK_ACCOUNT` | The replacement OP applied (`code_map`); a code OP never had, one of EPF's own | Party, account codes |
| `CODE` | `BIC`, `BIC_BANK`, `BIC_LOCATION`, `BIC_BRANCH` | The replacements of the parts of a BIC (`component_map`); `[layout]` says how the BIC sits in the value | Bank identifiers |
| `TRANSLATE` | the domain: `BULK_EXT`, `IMPORT_FILE`, `MSG_ID`, `PAYMENT_REF`, `TX_FILE` | One replacement per original in the domain, shape kept, the same in every column of the domain | References |
| `NULL_OUT` with `[only-if]` | `NONE` | The values of some keys of a key/value table emptied | Key/value fields |
| `NULL_OUT` | `NONE` | Emptied; a marker if NOT NULL; the row's id if in a unique key | Free text |
| `LABEL` | `NONE` | Prefix (`[label: PREFIX_]`) and the row's single-column primary key; NULL stays NULL | Labels |
| `RANDOM_DIGITS` | `NONE` | Each letter or digit becomes a random digit; length and separators kept | Labels |
| `CODE_IN_TEXT` | `PARTY`, `BANK_ACCOUNT`, `PARTY_ACCOUNT` | Each word of the text that is an original code, replaced; the other words kept | Codes in text, users |
| `DESCRIPTION`, `SELF_CODE` | `USER` | The user's login | Codes in text, users |
| `INERT` | `SECRET`, `USER`, `URL`, `HOST`, `MAIL`, `PATH` | A placeholder of its kind: the copy reaches nothing real | Settings and hashes |
| `RESET` | `PASSWORD` | The bcrypt of `EPF` | Settings and hashes |
| `HASH` | `PAYMENT`, `DATA` | Computed again, last: `payment_utils.GetPaymentHash` / `GetBulkPaymentHash`; `epf_utils.GetDataHashCode` | Settings and hashes |
| `REVIEW` | `NONE` | Classified, undecided: the values stay, and the run ends REVIEW REQUIRED when the column holds any | Settings and hashes (the guard) |
| `KEEP` | `LOGIN`, `CONFIG`, `STATIC`, `TECHNICAL`, `COUNTRY`, `REFERENCE`, `AMOUNT`, `DATE`, `PUBLIC`, `RANDOM` | Nothing changes; the category says why | - |

### Column options

| Option | With | Means |
|---|---|---|
| `[only-if: col in (v, ...)]`, `[only-if: col not in (...)]` | any rule | The row covers the rows whose `col` is (not) one of the values. Several rows of one column, each with its `[only-if]`, decide it key by key |
| `[only-if: col like (pattern, ...)]`, `not like` | any rule | The same with `LIKE` patterns: `%` matches any text |
| `[else: NULL_OUT]` | `CODE` | A value that is no code of the domain is emptied instead of kept |
| `[layout: 22C \| SWIFT-A \| DN \| BIC12 \| PARTS]` | `CODE`, BIC | Where the BIC sits in the value (the header of `inventory_epf.csv` describes each) |
| `[list: quoted]` | `CODE_IN_TEXT` | The value is a comma-separated list of quoted codes |
| `[switch: PAYMENT_BANK_DETAILS]` | `NULL_OUT` | Follows the run's bank-details answer: `y` empties, `n` keeps |
| `[label: PREFIX_]` | `LABEL` | The prefix of the label; required |
| `[synthetic: <group>]` | `SYNTHETIC` | The columns of one group share one synthetic value (`BENEF_ACCOUNT`: the BBAN and IBAN of one account) |

The verification and the site rows compare the values of `[only-if]` in upper case:
`op.epf_entity` matches `OP.EPF_ENTITY`.

### The site inventory

`config\inventory_epf_custom.csv` - or the file in `config\` that `EPF_CUSTOM_INVENTORY` names - holds
this site's rows. It is not shipped: a new release does not overwrite it. Its format is the
inventory's; the tool records its rows with the source `CUSTOM`, whatever the fifth field says.

**A site row replaces every shipped row of its table and column.** The wrapper loads the shipped
file, then the site file; before inserting a site row it deletes the shipped (`BASE`) rows of the
same table and column. Two site rows of one column, each with its `[only-if]`, are both kept. This
is why the lines the verification proposes for a column that had shipped rows repeat them first,
as `CUSTOM` (section 11).

What a site row changes:

| Rule of the site row | The work | The checks, the dry run, the verification, the report |
|---|---|---|
| `CODE,PARTY` / `CODE,BANK_ACCOUNT`, with or without `[only-if]`, `[else: NULL_OUT]` | Added to the codes part (section 4) | Yes |
| `NULL_OUT` without `[only-if]` (with `[switch: PAYMENT_BANK_DETAILS]` or not) | Added to the free-text part | Yes |
| `KEEP` | Nothing to do | Yes: the column is decided |
| Anything else, or a row that replaces a shipped row of another rule | **The parts keep their own lists**: a site `KEEP` on a shipped `NULL_OUT` column does not keep its values | Yes - the verification then checks what the site row says |

### How the CSVs reach the database

The wrapper reads both files, turns each row into an `INSERT` into `anon_meta.epf_item` (numbered
in file order, quotes doubled), and sends them to the worker session in groups of 25, after a
`DELETE` of the rows loaded before: `epf_item` always holds the inventory of the last run.
`run/inventory.sql` then checks the rows and counts them against this database (`Inventory 729
items (729 shipped, 0 of this site): 729 in this database`).
`--inventory <file>` writes the same SQL to a file, without a database, and `inventory.sql` in the
run folder keeps what each run loaded.

The account-number columns are also listed in `anon_meta.epf_inventory`, loaded by
`20_load_a3_inventory.sql`: the 11 columns the synthetic part was approved for (check 2).

---

## 4. The nine parts

They run in this order, each in its own transactions, each recorded when done
(`anon_meta.epf_step_log`, phase `SLICE`).

| # | Part (key) | Package (script) | Inventory rows | Done again? |
|---|---|---|---|---|
| 1 | Account numbers (`A3`) | `epf_a3_synthetic` (`40_install_a3_synthetic.sql`) | `SYNTHETIC` | Once |
| 2 | Party, account codes (`CODES`) | `epf_e2b_codes` (`50_install_e2b_codes.sql`) | `CODE` `PARTY`, `BANK_ACCOUNT` | When its rows change |
| 3 | Bank identifiers (`BIC`) | `epf_e2b_bic` (`55_install_e2b_bic.sql`) | `CODE` `BIC%` | Once |
| 4 | References (`REFS`) | `epf_e2c_refs` (`60_install_e2c_refs.sql`) | `TRANSLATE` | Once |
| 5 | Key/value fields (`KEYVALUE`) | `epf_e2c_keyvalue` (`62_install_e2c_keyvalue.sql`) | `NULL_OUT` with `[only-if]` | Once |
| 6 | Free text (`NULLOUT`) | `epf_e2d_nullout` (`63_install_e2d_nullout.sql`) | `NULL_OUT` without `[only-if]` | When its rows change |
| 7 | Labels (`LABELS`) | `epf_e2d_labels` (`64_install_e2d_labels.sql`) | `LABEL`, `RANDOM_DIGITS` | Once |
| 8 | Codes in text, users (`TEXT`) | `epf_e2d_text` (`65_install_e2d_text.sql`) | `CODE_IN_TEXT`, `DESCRIPTION`, `SELF_CODE` | Once |
| 9 | Settings and hashes (`CONFIG`) | `epf_e2e` (`66_install_e2e.sql`) | `REVIEW`, `INERT`, `RESET`, `HASH` | When its rows change, and after any other part of the same run |

The engine, `epf_anon_engine` (`30_install_engine.sql`), runs them; each part has an `apply_...`
procedure for a run and a `rehearse` one for the dry run, on the same lists. The parts that take
the bank-details answer are the key/value fields, the free text and the labels.

### Account numbers

Each account number and IBAN gets a synthetic value of the same format, with valid check digits;
the same original gives the same value in every column (`epf_synthetic_map`, keyed by a hash of the
original with `epf_synthetic_secret`). The payments' hash columns and the lookups of the 11 columns
are written again, and the hash of each bulk payment is computed again with
`payment_utils.GetBulkPaymentHash` - which reads PAYMENT by `bulk_payment_id` (section 6, *The
database made ready*).

### Party and account codes

The run builds `epf_code_lookup` from OP's `code_map` - the translations OP applied, typed by domain
(party or account) - plus each replacement mapped to itself, so that a part done again finds nothing
to change in what it already changed. A value of a covered column is, the first that holds:

1. a value with no letter or digit (`-`, blanks): no code, kept;
2. a code OP's map or OP's identities hold as it is (one OP kept, one of the other domain, a bank
   identifier), or a value over 80 bytes: the run is refused (check 22);
3. one code OP translated, but for case or spaces (`abc ` for `ABC`): that code's translation;
4. otherwise, a code OP never had - an account deleted from OP whose payments were kept: a
   replacement of EPF's own, `U_0000001` for a party, `CU_0000001` for an account, recorded in
   `epf_code_own` and the same in every column and every run.

A column with `[else: NULL_OUT]` empties a value that no other column holds instead of giving it a
replacement. The part refreshes the hashes of the payments, the bulks, `ref_bank_account` and
`transmission_contract`.

**Site rows.** After its own entries, the part adds the site rows (`CUSTOM`) of rule `CODE` and
category `PARTY` or `BANK_ACCOUNT`, with their `[only-if: col [not] in|like (...)]` built into a
condition and their `[else: NULL_OUT]`. A site row that repeats an entry - same table, column,
domain and condition - is not added twice. A row whose `[only-if]` cannot be read, or whose names
are over 30 characters, is skipped (the verification then reports its values).

### Bank identifiers

The bank, location and branch of every BIC take the replacements OP recorded in `component_map`. A
part OP never saw is allocated by the same rules and written to the same table, so that a bank is
one replacement in OP and in EPF. A whole BIC inside a value is found by its `[layout]`.

### References

A reference the client assigned is joined by value across tables: the same original gets the same
replacement in every column of the same domain. Its shape is kept; nothing of the original is
readable in it. The originals of a domain are gathered in `epf_ref_source`, a temporary table only
the session sees, emptied by the part itself. OP's operation numbers are loaded once
(`epf_op_numbers`) so that "is this an OP number" is a key lookup.

### Key/value fields

The key/value tables (`payment_additional_info`, `bulk_payment_additional_info`,
`confirmation_exchange_info`, ...) hold a value under a key. The part empties the values of the keys
that carry client data; its keys are its own. A value under a key the inventory does not name
refuses the run before anything changes (check 20).

### Free text

Every `NULL_OUT` column without `[only-if]` is emptied: a NOT NULL column takes a marker, a column
of a unique key the row's own id. `[switch: PAYMENT_BANK_DETAILS]` columns follow the bank-details
answer. The part refreshes the data hash (`HASHCODE`) of every table it changed that has one.

**Site rows.** The part adds the site `NULL_OUT` rows without `[only-if]`, with their
`[switch: PAYMENT_BANK_DETAILS]`, unless the column is in its list already.

### Labels

A `LABEL` column becomes its prefix and the row's single-column primary key - deterministic, and
the same on every run of the part. A `RANDOM_DIGITS` column keeps its layout; each letter or digit
becomes a random digit. Random values cannot be told from originals: the part is done once, and a
run that would resume it under other settings is refused (`ORA-20859`).

### Codes in text, users

`CODE_IN_TEXT` replaces each word of a condition or quoted list that is an original party or account
code by its replacement. `DESCRIPTION` and `SELF_CODE` of category `USER` take the user's login.

### Settings and hashes

`INERT` columns take a placeholder of their kind. `RESET` writes the bcrypt of `EPF` into the
passwords of `ADMIN_USER`, made by the application's `epf_utils.bcrypt_encrypt` - a Java class a
copy can lack (`ORA-29540`); the part then writes a fixed bcrypt of `EPF` (cost 10, made by a bcrypt
that gives the published test vectors), and EPF still logs in (check 21). `HASH` rows are computed
again with the application's functions, **last**: a row hash must cover the values every other part
wrote. The `REVIEW` guard counts the REVIEW columns that hold values (check 10): the run goes on and
ends REVIEW REQUIRED.

---

## 5. A part done again

From 0.9.4 a run records, for each part it completes, the inventory rows it did it with
(`anon_meta.epf_part_rows`):

```
<count>:<SUM(ORA_HASH(table|column|rule|category|options))>
```

over the rows of the part (section 4), where *options* is the notes reduced to their `[...]` options,
spaces collapsed, in lower case. The source and the free words of the notes are left out: repeating
a shipped row as `CUSTOM`, or rewording its comment, is no change.

When a new run reaches a part an earlier run did (`slice_state`):

| The part | Its rows | The run |
|---|---|---|
| Codes, free text, settings and hashes | Changed since, or not recorded (a run of a version before 0.9.4) | Does it again: **AGAIN**, a `PART_AGAIN` note in Good to know |
| Settings and hashes | Unchanged, but another part is done in this run | Does it again: the hashes are made last |
| Codes, free text, settings and hashes | Unchanged | Skipped: **DONE** |
| Any other part | Changed since | Skipped, with a `PART_CHANGED` warning: *the change applies to the next copy* |
| Any other part | Unchanged, or not recorded | Skipped |

**Why those three.** Done again, they change only what is still to change: the codes part maps
each replacement to itself and EPF's own replacements are kept (`epf_code_own`); emptying an
empty column changes nothing; placeholders, passwords and hashes come out the same. The other parts
write values that cannot be told from originals - synthetic account numbers, references, random
digits - so doing them again would replace replacements, and their maps would no longer say which
value is an original.

The plan (`run/plan.sql`) shows a part to do again as to do; the dry run counts what it would change.
The messages in Good to know:

- *The part of the party and account codes is done again: its inventory rows changed since run
  E-000011 did it. What that run changed is not changed again.*
- *The part of the free text is done again: run E-000009, of a version before 0.9.4, did not record
  its inventory rows. What that run changed is not changed again.*
- *The settings and hashes are done again, after a part done in this run: the hashes are made last.*

Check 22 (codes translatable) runs whenever the codes part is not DONE - also when it is to be done
again.

---

## 6. The run

### The pieces

```
epf\run_epf_anonymization.bat          Windows launcher: starts lib\epf.ps1, returns its exit code
epf\lib\epf.ps1                        configuration, questions, sessions, steps, run folder
epf\lib\epf_screen.ps1                 the screen, the figures of a run (results.txt), the end
epf\lib\epf_html.ps1                   report.html
epf/run_epf_anonymization.sh           Linux launcher: starts lib/epf.sh in bash
epf/lib/epf.sh                         the same as epf.ps1, in bash
epf/lib/epf_screen.sh                  the screen while the run works
epf/lib/epf_results.awk                the figures of a run, read from results.txt
epf/lib/epf_end.awk                    the end of the run on the screen
epf/lib/epf_html.awk                   report.html
epf\sql\10_create_metadata_schema.sql  EPF's tables of ANON_META, created or migrated in place
epf\sql\20_load_a3_inventory.sql       the account-number columns (epf_inventory)
epf\sql\30_install_engine.sql          epf_anon_engine: checks, plan, the run of the nine parts
epf\sql\40_ ... 66_*.sql               the nine parts
epf\sql\run\*.sql                      the entry scripts the run sends
epf\verify\verify_epf_coverage.sql     the verification
```

### Sessions

The wrapper starts `sqlplus -S -L /nolog` processes and writes on their standard input; **the
password travels only there**, in the `CONNECT` line. It is not on a command line, in a file, or in
the environment of a process it starts. Every session is **SYS** (`AS SYSDBA`). The packages are
owned by OPPAYMENTS with definer rights; the grants of `10_create_metadata_schema.sql` let them read
OP's maps and write EPF's tables of `ANON_META` (`epf_grant` records those given outside it).

| Session | Runs |
|---|---|
| test | `run/session.sql`: what the connection reaches (database, container, version) |
| tablespaces | `run/tablespaces.sql`, when `TABLESPACE_DATA` or `TABLESPACE_INDEX` is blank |
| metadata | `10_create_metadata_schema.sql` |
| install | `20_load_a3_inventory.sql`, `30_install_engine.sql`, the nine parts (`40_` to `66_`), `run/engine.sql` |
| worker, kept open | the inventory, `run/inventory.sql`, `run/start.sql`, `run/plan.sql`, then `run/count.sql` (a dry run) or `run/tune.sql ON`, `run/apply.sql`, `run/tune.sql OFF`, `run/finish.sql` |
| monitor, kept open | `run/poll.sql` about every two seconds; `run/stop.sql` on Ctrl+C; `run/recover.sql` when the worker is lost; `run/results.sql` at the end |
| verifier | `verify_epf_coverage.sql` (a run) |

On Linux each session is a `sqlplus` in a process group of its own, its input a named pipe and its
output a file in a temporary folder only its owner can read, removed at the end; the process group
keeps Ctrl+C at the terminal away from `sqlplus`.

### The steps

| Dry run | Run |
|---|---|
| Getting ready | Getting ready |
| 1 of 2 Checking and planning (read-only) | 1 of 4 Checking and planning (read-only) |
| 2 of 2 Counting what a run would change | The confirmation: `Type YES to start` |
| | 2 of 4 Making the database ready (redo, undo, index) |
| | 3 of 4 Anonymizing |
| | 4 of 4 Verifying (read-only) |

The confirmation comes **after** the checks. `/force` skips it.

### The database made ready

`run/tune.sql ON` - unless `/no-tune`:

- the online redo becomes four groups of 1 GB where it is smaller, and stays so (not in a
  pluggable database: its redo is the container's);
- `undo_retention` is set to 60 s for the work; its value is recorded in `epf_tune` and put back by
  `tune.sql OFF`, or by `recover.sql`;
- when PAYMENT has no index on `bulk_payment_id`, `oppayments.epf_anon_payment_bulk` is built where
  the indexes of PAYMENT are, and dropped at the end. Without it each bulk hash is a full read of
  PAYMENT (about 0.4 s a bulk on 2 million payments). A run that cannot build it ends FAILED
  (`finish.sql NOINDEX`), nothing changed.

### The entry scripts

Every line the wrapper reads begins with `ANON_` and has fields separated by `|`.

| Script | Does | Prints |
|---|---|---|
| `session.sql` | What the connection reaches | `ANON_SESSION` |
| `tablespaces.sql` | The tablespaces of most of OPPAYMENTS' tables and indexes | `ANON_TABLESPACES` |
| `engine.sql` | Whether the engine and the nine parts are installed and valid, and the version | `ANON_ENGINE` |
| `inventory.sql` | The loaded inventory, checked and counted against this database | `ANON_INVENTORY` |
| `start.sql` | Opens a run (`DRYRUN` or `EXECUTE`) with the bank-details answer | `ANON_RUN`, `ANON_RESULT` |
| `plan.sql` | The 22 checks and the plan; a refusal ends the run REFUSED | `ANON_CHECK`, `ANON_PLAN`, `ANON_SLICE`, `ANON_RESULT` |
| `count.sql` | The dry run's work: each part rehearsed | `ANON_RESULT` |
| `tune.sql` | ON / OFF (section above) | `ANON_TUNE` |
| `apply.sql` | Batches set (`BATCH_SIZE`, `BATCH_MIN_ROWS`), triggers off, the parts, triggers on - on every way out | `ANON_RESULT` |
| `finish.sql` | Ends a run that does not go on: CANCELLED, STOPPED, or FAILED when the index could not be built (`NOINDEX`) | `ANON_RESULT` |
| `poll.sql` | One look at a run | `ANON_STEP`, `ANON_PROGRESS`, ... |
| `status.sql` | Is the run going, and where is it - by hand, read-only | text |
| `stop.sql` | Asks a run to stop | `ANON_STOP` |
| `recover.sql` | Ends a run whose session was lost (section 8) | `ANON_RECOVER` |
| `results.sql` | The figures of a run (section 12) | `ANON_R_...` |
| `cleanup.sql` | The tool out of OPPAYMENTS: its packages, and the privileges it gave | `ANON_CLEANUP` |

### Triggers

Before the parts, `apply.sql` disables the UPDATE triggers of OPPAYMENTS that are enabled, writing
each one first to `epf_trigger_state`; at the end - also after a failure or a stop - it enables
exactly those again. A trigger that was disabled before the run stays disabled. A trigger of
another user on OPPAYMENTS' tables refuses the run (check 14): the tool could not disable it, and it
would fire on every change.

---

## 7. The checks

`run/plan.sql` makes them before any change. A **required** check not met refuses the run
(`ORA-20818`), nothing changed; an **optional** one lets it go on and says how it will end; an
**info** one says what the run will do.

| # | Check | Needed | Met when |
|---|---|---|---|
| 1 | OP anonymization completed here | required | OP's latest EXECUTE run is COMPLETED, on this database, with a tool version |
| 2 | Account-number columns listed | required | The 11 approved columns are in `epf_inventory` |
| 3 | Account-number columns here | required | They exist in OPPAYMENTS and are text |
| 4 | EPF parts installed | required | The nine packages (18 parts, spec and body) are valid |
| 5 | Payment hash function | required | `payment_utils.GetPaymentHash(VARCHAR2) RETURN VARCHAR2` |
| 6 | Bulk payment hash function | required | `payment_utils.GetBulkPaymentHash(VARCHAR2) RETURN VARCHAR2` |
| 7 | Data hash function | required | `epf_utils.GetDataHashCode(NUMBER, VARCHAR2, VARCHAR2) RETURN VARCHAR2` |
| 8 | Hash and lookup columns | required | The 10 hash and lookup columns of payment, bulk_payment and ref_bank_account |
| 9 | Type of every account number | required | Every payment with an account number has its account type |
| 10 | Undecided (REVIEW) columns empty | optional | No REVIEW column holds a value; else the run ends REVIEW REQUIRED |
| 11 | Application packages valid | required | `payment_utils` and `epf_utils`, spec and body, valid |
| 12 | Translations of OP recorded | required | `code_map` holds the party and account codes OP replaced |
| 13 | No other session in OPPAYMENTS | required (a run) | No other session holds a lock on its tables |
| 14 | No trigger of another user | required (a run) | No UPDATE trigger of another user on OPPAYMENTS' tables |
| 15 | Triggers of OPPAYMENTS | info | The UPDATE triggers a run disables, and enables again |
| 16 | Every text column in the inventory | optional | Every character and LOB column has a row; else REVIEW REQUIRED |
| 17 | Index on payment.bulk_payment_id | info | Present, or built for the run |
| 18 | Archived redo | info | ARCHIVELOG: the run fills the archive destination |
| 19 | Payment hash as stored | required | Of 1,000 payments chosen at random, at least one holds the hash the run computes: the formula is proven, the others held a stale hash |
| 20 | Every key with a value known | required | Every key with a value in the key/value tables is in the inventory (not checked once that part is done) |
| 21 | Password function | info | `bcrypt`: the application's bcrypt runs here; `fixed`: it does not, and the fixed bcrypt of `EPF` is written |
| 22 | Party and account codes translatable | required | Every code has a translation - OP's, or one of EPF's own (section 4) (checked while the codes part is to do) |

`tests\manual\epf_untranslated_codes.sql` says, in counts, what OP knows of each value check 22
refuses.

---

## 8. Batches, stopping, failing and resuming

### Batches

A statement over a table of `BATCH_MIN_ROWS` rows or more (default 100,000) runs batch by batch over
the table's blocks, each committed, so that no statement needs more undo than the database has.
`BATCH_SIZE=auto` sizes them as OP does: the first at most 1,024 blocks, each next one up to four
times the one before, none above a quarter of the undo tablespace, half the smallest online redo
log or about a minute of work; a number gives about that many rows a batch. The hashes of such a
table are refreshed by pages of 500 rows, each committed. Each batch records where it ended in
`epf_batch`, in its own transaction. A part that completes deletes its places.

### Statuses of a run

`epf_run.status`: `RUNNING`, `COMPLETED`, `FAILED`, `REFUSED`, `CANCELLED` (not confirmed),
`STOPPED`. A run's parts are in `epf_step_log`: phase `SLICE`, status `BEGIN`, `DONE` or `SKIPPED`
(done by an earlier run); phases `PART_AGAIN` and `PART_CHANGED`, status `WARN` (section 5).

### Ctrl+C

The wrapper sends `run/stop.sql` in the monitor session: `epf_run.stop_requested = 'Y'`. The engine
reads it between two parts - in a big table, between two batches - enables the triggers again and
ends STOPPED (exit code 5). A part stopped between batches keeps them: *N rows kept, a new run
finishes the part*.

### Failures and lost sessions

Every way out of `apply.sql` - a failure, a stop - enables the triggers again. A **lost session**
(the window closed, the connection broken, the database restarted) cannot: `run/recover.sql`,
sent by the wrapper when it sees the loss, or run by hand, changes nothing while the run's session
is still in the database; otherwise it records the run FAILED, enables exactly the triggers in
`epf_trigger_state` with no `enabled_at`, puts the undo back and drops the index of the run.

### Resuming is running again

A new run plans again, skips every part done (section 5) and resumes a part stopped in the middle
after its last committed batch: no row is changed twice. A part whose values cannot be told from
originals refuses to resume under another bank-details answer (`ORA-20859`).

---

## 9. The dry run

A run of mode `DRYRUN`: the same getting ready, the same checks, the same plan, then each part's
`rehearse`, on the same lists, counting the values a run would change - read-only on OPPAYMENTS. It
installs the tool (its tables of `ANON_META`, its packages) and records the run and its checks. A
part a run would skip is shown done, a part it would do again is counted (section 5). It runs no
verification: its end says what the verification of a run *would be expected* to say, from what is
left for review and the columns with no rule.

---

## 10. Verification

`epf\verify\verify_epf_coverage.sql [run id]` - with none, the latest completed run of this
database - checks the result against the inventory the run loaded (`epf_item`), read-only. Results
go to `anon_meta.epf_verify_result` (an earlier verification of the same run is replaced).

| Part | Rules | Checks |
|---|---|---|
| 0 The run | | The run is completed, of this database; its triggers enabled again |
| 1 Accounts | `SYNTHETIC` | Every value is an output of its map (an IBAN as the pair BBAN and check digits) |
| 2 Party and account codes | `CODE` party, account | Every value is a replacement OP applied, or one of EPF's own |
| 3 Bank identifiers | `CODE` BIC | Every bank, location and branch is a replacement; a whole BIC read by its `[layout]` |
| 4 References | `TRANSLATE` | Every value is an output of the map of its domain |
| 5 Key/value fields | `NULL_OUT` with `[only-if]` | The values of those keys are empty |
| 6 Free text | `NULL_OUT` | The column is empty, or holds the marker |
| 7 Labels | `LABEL`, `RANDOM_DIGITS` | The prefix and the row's key; no letter left |
| 8 Codes in text, users | `CODE_IN_TEXT`, `DESCRIPTION`, `SELF_CODE` | No quoted code is an original OP replaced; the user's login |
| 9 Settings and hashes | `INERT`, `RESET`, `HASH`, `REVIEW` | Placeholders; the password is `EPF`; rows chosen at random hold the hash the application computes; REVIEW columns hold no value |
| 10 Coverage | | Character and LOB columns with no row; values of an `[only-if]` column under keys no row names |
| 11 Settings | | What the run was told to keep (the bank details) |

It asks *"is any value here still an original?"*. A value that is no replacement is looked up by its
keyed hash in its map: that tells an original left from a value the run never saw. The verification
shares definitions with the engine - what a replacement looks like - never its scope: it searches
every column the inventory lists, including those the engine skipped.

### The verdict

| Verdict | Exit code | When |
|---|---|---|
| PASS | 0 | Nothing original left, nothing left for review, every protection on |
| FAIL | 2 | A value the run should have changed is an original, or no replacement the run made; or a row hash is stale |
| REVIEW REQUIRED | 3 | Values nobody decided on: a REVIEW column that holds a value, a column or a key no row names; or a check that could not run |
| INCOMPLETE | 4 | No exposure where protection was on, but the bank details of the payments were kept |

The verification exits 1 when it cannot run; the run then ends NOT VERIFIED, exit code 2 - changed
but not verified is not a pass.

---

## 11. What was left for review, and how it is settled

### The three kinds

| Kind | Found by | Named |
|---|---|---|
| A character or LOB column with no inventory row | Part 10 (and check 16 before the run) | `invoice.site_note` |
| Values of an `[only-if]` column under keys no row names | Part 10 | `secured_data.code [other nom_table]` |
| A REVIEW row whose column holds values | Part 9 (and check 10 before the run) | `table.column`, with its `[only-if]` when scoped |

### The fix of each

From 0.9.4, for each item it leaves for review the verification writes a row of
`anon_meta.epf_verify_fix`: the check's name, **a query that lists its values**, and **the lines of the
site inventory that would settle it**. `verify.txt` prints them at its end, `results.txt` carries them
(`ANON_R_VFIX...`), and `report.html` shows them in the card *To settle what was left for review*, each
with a Copy button. Neither the tool nor the report runs the query: it shows client data, and is for
the operator to run on the database's machine.

**The query** lists the values of the column - those the item is about, for a scoped item - with
their row count, the 200 most frequent; for a LOB, the length and the first 200 characters of 50
values; for a LONG, 50 values. For values under keys no row names, it groups by key and value, and
its condition is the negation of every `[only-if]` of the column, one per line:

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

**The lines** are, in order:

1. comments that say what to do;
2. the other rows of the column, as `CUSTOM`, as they are - because a site row replaces every
   shipped row of its column (section 3);
3. the choices, each commented out with `#`, `KEEP,TECHNICAL` first:

| Kind | Choices |
|---|---|
| A column with no row | `KEEP,TECHNICAL`, `NULL_OUT,NONE`, `CODE,PARTY`, `CODE,BANK_ACCOUNT` (a LOB or LONG: `KEEP` and `NULL_OUT`) |
| Values under keys no row names | `KEEP,TECHNICAL` and the `CODE` rules the column has, each with `[only-if: key in (the keys)]`; with several keys, *give each its own line* |
| A REVIEW row | Unscoped: the four of a column with no row. Scoped: `KEEP` and the two `CODE` rules, with its `[only-if]` (a LOB: `KEEP`) |

Each choice ends with a hint: *no client data: kept as it is*, *free text or names: emptied*, *party
codes: replaced as OP replaced them*, *bank-account codes: replaced as OP replaced them*.

A query or a set of lines over 4,000 bytes is not kept (the check is still reported). An `ANON_META`
created by a version before 0.9.4 has no `epf_verify_fix` until a run of 0.9.4 creates it: the
verification says so, and the report has no card.

### Settled by a run again

The operator puts the lines in the site inventory, removes the `#` of the chosen one and runs EPF
again on the same copy. The new run loads the inventory with the site rows, and:

- a `KEEP` row changes no part's rows (section 5): every part is skipped, and the verification
  checks the column as decided;
- a `CODE,PARTY` or `CODE,BANK_ACCOUNT` row is added to the codes part, whose rows changed: it is
  done again, then the settings and hashes;
- a `NULL_OUT` row is added to the free-text part: the same.

Then it verifies. The user guide (section 8) gives the operator's side, with examples.

### A summary without values

`tests\manual\epf_left_for_review.sql [run]` - read-only - runs, for each fix of a run (by default
the last that has some), its query without its `ORDER BY`, and counts the values by what they are:
*no letter or digit*; *a code OP replaced* (`code_map`, applied); *a replacement of OP*; *a replacement
of EPF's own* (`epf_code_own`); else by shape - *digits only*, *letters only*, *letters and digits*,
*with spaces or signs* - with the number of values, of rows, and their lengths, by key for a scoped
item. It shows no value, so its output can be sent to the maintainer.

---

## 12. The run folder, results.txt and report.html

Every run - dry runs, refused and failed runs included - leaves `epf\logs\<date>_<time>_E-<run>\`:

| File | |
|---|---|
| `report.html` | The result, self-contained |
| `report.txt` | What the engine printed |
| `verify.txt` | What the verification printed (a run) |
| `console.log` | Every line of the screen, and the engine's |
| `results.txt` | The figures of the run: what `run/results.sql` printed |
| `manifest.txt` | `key=value`: settings, steps and their times, checks, verdict, exit code |
| `inventory.sql` | The inventory as the run loaded it |

`run/results.sql` **reads, never re-checks**: every figure comes from what the run and the
verification recorded. Its lines:

| Line | Holds |
|---|---|
| `ANON_R_RUN` | Run, mode, status, started, finished, seconds, database, version, error |
| `ANON_R_CONFIG` | The bank-details answer, as recorded |
| `ANON_R_CHECK` | One check |
| `ANON_R_SLICE` | One part: status, tables, rows, ms, the run that did it, message, kept |
| `ANON_R_...` | The figures of each part, the steps, the warnings, the inventory |
| `ANON_R_V` | One check of the verification |
| `ANON_R_VFIX` | `seq`, check: a fix (section 11) |
| `ANON_R_VFIXQ`, `ANON_R_VFIXR` | `seq`, one line of its query, of its lines |

`report.html` is written by `epf_html.ps1` - `epf_html.awk` on Linux, which writes the same page: the
tests compare the two - from the files of the folder. It holds counts, names of tables and columns,
and the queries and lines of the fixes; never a value left for review.

---

## 13. Metadata schema reference

EPF's tables live in `ANON_META`, next to OP's, created by the first run and migrated in place by
later versions (`ensure_table`: a missing table is created; nothing is dropped).

| Table | Holds |
|---|---|
| `epf_run` | One row per run: mode, status, times, database, OS user, `tool_version`, `error_text`, `stop_requested`, OP's run |
| `epf_step_log` | What each run did, step by step: phase, object, rule, status, rows, ms, message |
| `epf_check` | The checks of each run |
| `epf_item` | The inventory the last run loaded, row by row, with its source (`BASE`, `CUSTOM`) |
| `epf_inventory` | The account-number columns (`20_load_a3_inventory.sql`) |
| `epf_synthetic_secret` | The secret key of the keyed hashes of the originals |
| `epf_synthetic_map`, `epf_synthetic_state` | The keyed hash of an original account number, and its synthetic value |
| `epf_code_lookup` | OP's translations of party and account codes, typed; rebuilt by the codes part. **Holds original codes** |
| `epf_code_own` | The codes OP never had, with EPF's own replacements. **Holds original codes** |
| `epf_ref_source` | Temporary, per session: the originals of one reference domain while the part runs |
| `epf_op_numbers` | Temporary, per session: OP's operation numbers |
| `epf_progress` | Where a run is now, for the live view |
| `epf_batch` | How far each statement run in batches has got |
| `epf_trigger_state` | Every trigger a run disabled, and when it was enabled again |
| `epf_verify_result` | The latest verification of each run |
| `epf_verify_fix` | How to settle each check left for review: query and lines (0.9.4) |
| `epf_part_rows` | The inventory rows each part was done with (0.9.4) |
| `epf_tune` | The undo settings before a run changed them |
| `epf_grant` | The privileges the tool gave OPPAYMENTS outside `ANON_META`, revoked by `--cleanup` |

EPF reads OP's `anon_run`, `code_map`, `component_map` and `identity_inventory` (`ORA-20804` to
`ORA-20807` when one is missing).

### After hand-over

`--cleanup` (`run/cleanup.sql`) drops EPF's packages from OPPAYMENTS and revokes the privileges in
`epf_grant` and every privilege OPPAYMENTS holds on `ANON_META`. `ANON_META` itself holds OP's
`code_map` and EPF's code lookups - original codes: once OP and EPF are done and the copy handed
over, drop it as the OP guide says (`DROP USER anon_meta CASCADE;`).

---

## 14. Extending coverage

### A column of this site

A line in the site inventory, then a dry run, which checks it and counts what it would change; then
the run. `KEEP`, `CODE,PARTY`, `CODE,BANK_ACCOUNT` (with `[only-if]` and `[else: NULL_OUT]`) and
`NULL_OUT` (whole column) are applied by the run as they are (section 3). On a copy already done, the
run does the codes, the free text, and the settings and hashes again when their rows changed
(section 5).

### Choosing the rule

| The values are | Rule |
|---|---|
| Codes of parties or accounts OP knows (`epf_left_for_review.sql`: *a code OP replaced*) | `CODE,PARTY` / `CODE,BANK_ACCOUNT` |
| No client data: statuses, types, currencies, products | `KEEP` with its category |
| Free text, names, addresses | `NULL_OUT,NONE` |
| A reference joined by value with other columns | `TRANSLATE` - a change of the tool |
| A key of a key/value table with client values | `NULL_OUT` with `[only-if]` - a change of the tool |

### A change of the tool

A rule a site row cannot apply - `NULL_OUT` with `[only-if]`, `TRANSLATE`, `LABEL`, `SYNTHETIC`,
`INERT`, ... - is a change of the part that owns it: its list (the `load_...` procedure of its
package), its `rehearse` and its `apply`; the shipped inventory row; a test in the container
fixture; and the verification already checks it from the inventory. Then `c_version` in
`30_install_engine.sql`, and the release notes.

### Is the inventory complete?

Check 16 lists, before the run, the character and LOB columns of OPPAYMENTS with no row; part 10 of
the verification lists them again after the run, with the values under keys no row names. A newer
EPF version with new columns shows them there first.

---

## 15. Versions

| Version | |
|---|---|
| 0.9.1 | Big tables changed in committed batches sized to the undo; a stopped part resumes after its last batch |
| 0.9.2 | `PAYMENT_NATURE` and the PowerBuilder catalog kept |
| 0.9.3 | A party or account code OP never had gets EPF's own replacement (`U_`, `CU_`); a code that differs from OP's by case or spaces takes its translation; check 22 |
| 0.9.4 | The verification gives, for each item left for review, a query and the lines of the site inventory (`epf_verify_fix`, report card, `verify.txt`); site `CODE` and `NULL_OUT` rows applied by their parts; the codes, free text and settings parts done again when their rows change (`epf_part_rows`); `tests/manual/epf_left_for_review.sql` |

**An `ANON_META` of an earlier version** is migrated by the next run: the new tables are created.
On a copy an earlier version did, the first run of 0.9.4 does the codes, the free text and the
settings and hashes again once (section 5): they change nothing already changed.

---

## 16. File reference

### What runs

| File | |
|---|---|
| `epf\run_epf_anonymization.bat`, `epf/run_epf_anonymization.sh` | The launchers |
| `epf\lib\` | The wrapper, its screen and its report (PowerShell; bash and awk) |
| `epf\sql\10_create_metadata_schema.sql` | EPF's tables of `ANON_META`, and the grants |
| `epf\sql\20_load_a3_inventory.sql` | The account-number columns |
| `epf\sql\30_install_engine.sql` | The engine: checks, plan, the run of the parts, `c_version` |
| `epf\sql\40_install_a3_synthetic.sql` ... `66_install_e2e.sql` | The nine parts (section 4) |
| `epf\sql\run\*.sql` | The entry scripts (section 6) |
| `epf\verify\verify_epf_coverage.sql` | The verification |

### Configuration

| File | |
|---|---|
| `config\anonymization_epf.template.ini` | Copied to `anonymization_epf.ini`; every key commented |
| `config\inventory_epf.csv` | The shipped inventory; its header describes every rule and option |
| `config\inventory_epf_custom.csv` | This site's rows; not shipped |

### Optional, read-only

| File | |
|---|---|
| `tests\manual\epf_left_for_review.sql [run]` | What the values left for review are, in counts |
| `tests\manual\epf_untranslated_codes.sql` | What OP knows of each code check 22 refuses, in counts |
| `epf\sql\run\status.sql <run>` | Where a run is |

---

## 17. Error codes

| Code | Raised by | Means |
|---|---|---|
| -20801 to -20803 | metadata, engine | An owner or tablespace name is invalid, or `ANON_META` / OPPAYMENTS does not exist |
| -20804 to -20807 | metadata | OP's `ANON_RUN`, `CODE_MAP`, `COMPONENT_MAP` or `IDENTITY_INVENTORY` is missing: run OP first |
| -20810 to -20814 | engine | No OP schema, no OP run, an OP run not completed, of another database, or with no version |
| -20815, -20816 | engine | An unknown run mode; another EPF run marked RUNNING on this database |
| -20817, -20819 to -20822 | engine | The order of a run's calls (start, checks, finish) |
| -20818 | engine | Required checks not met: nothing was changed |
| -20823, -20824 | engine | The engine did not compile; the nine parts are not all valid |
| -20825 to -20833 | engine | A part called without a running run and passing checks |
| -20851 to -20857 | engine | Stop, count, triggers (`-20855`: triggers that could not be enabled again, listed in `epf_trigger_state`), bank-details answer, unknown part |
| -20858 | engine | `BATCH_SIZE` / `BATCH_MIN_ROWS` is not a whole number |
| -20859 | engine, labels | A part stopped in the middle, resumed under another bank-details answer |
| -20930 to -20943 | account numbers (40) | The synthetic part's own checks |
| -20960 to -20968 | codes (50), text (65), settings (66) | A part did not compile, or was called out of a run; `-20962`: `code_map` has no applied party or account translation; `-20968`: a replacement EPF would give a code OP never had is a code of that domain already |
| -20970 to -20973 | free text (63), labels (64) | A part did not compile, or was called out of a run |
| -20980 to -20985 | BIC (55), free text (63) | No replacement planned or left for a BIC part; a part did not compile |
| -20990 to -20999 | references (60), key/value (62) | An invalid OP owner; a part's own checks; a part did not compile |
| -20030 | verification | It could not run: a run id that is not a number, no such run, or a dry run (nothing to verify) |

### Oracle errors worth recognising

| Error | Means |
|---|---|
| `ORA-01017` | Wrong password |
| `ORA-12154` | The database alias is unknown |
| `ORA-29540` | The application's Java bcrypt is not on this copy: the fixed bcrypt is written (check 21) |

---

## 18. Known limitations

- **The parts' lists are in the packages.** A site row adds columns to the codes and free-text
  parts only; it cannot take a column out of a part, and other rules need a change of the tool
  (section 14).
- **Parts done once.** A change of the rows of the account numbers, BIC, references, key/value,
  labels or codes-in-text parts after they ran applies to the next copy (`PART_CHANGED`).
- **The keys of the key/value tables** are the part's own: a key with client values that the part
  does not know refuses the run (check 20) until the tool knows it.
- **The verification reads the last loaded inventory.** Verifying again by hand after editing the
  CSV checks the old rows: a run reads the CSV.
- **A fix over 4,000 bytes** - a column with many shipped rows - is not kept; the report then gives
  the check without its query and lines.
- **The hashes the codes part refreshes** are those of payments, bulks, `ref_bank_account` and
  `transmission_contract`; a site `CODE` row on another table with a row hash needs that table's
  `HASH` row, which the settings part refreshes when it is done again.
- **Closing the window on Windows** during a run can leave the triggers disabled: `recover.sql`.
