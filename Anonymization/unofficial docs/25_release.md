# 25 - The release zip, and OP's --sid and --bank

No client or instance names here: keep it that way.

## Why

Asked on 2026-12-09, after 0.5.2 (SYS only) was pushed: "finish the release zip script now. So i
can test that together in the final test", and "finish and test" `--sid` and `--bank` for OP, so
that its one-shot needs no ini, like EPF's. The user tests the fully interactive wrappers of OP and
EPF from a zip they build with `tools/make_release.ps1`.

## OP: --sid and --bank (still 0.5.2: not released before)

- `--sid <SID>` (`/sid` on Windows): the database. It wins over `ORACLE_SID` of the ini and is not
  asked.
- `--bank y|n`: both bank-detail choices at once (`MASK_BANK_ACCOUNT_DETAILS` and
  `MASK_TRANSACTION_BANK_DETAILS`). They win over the ini, and neither is asked, at a terminal or
  with `--auto`. To make the two differ, set them in the ini and run `--auto` without `--bank`.
- `--auto` no longer needs `config/anonymization.ini`. The checks that follow stop what is
  missing, each with one line and exit code 1:
  - `ORACLE_SID is not set: ... or --sid`;
  - `--auto requires an explicit MASK_BANK_ACCOUNT_DETAILS=y or n ..., or --bank y|n`;
  - `SYS_PASSWORD is not set`.
  The Configuration line then says "none (config/anonymization.ini): the values come from the
  command line and the environment" - the same as EPF.
- Both wrappers (`op/lib/anon.sh`, `op/lib/anon.ps1`) have it; help, template, user guide (the
  `/auto` paragraph, the options row, the quick reference) and the suite (S23: five checks) too.
- When the connection fails for a reason other than the password, the hint of both tools now
  reads "Check the database alias (--sid, or ORACLE_SID in config/...)": with no ini, it named
  only the file.

## The release zip (tools/make_release.ps1)

`Anonymization_<OP version>.zip`; it prints both versions ("OP 0.5.2, EPF 0.9.1: 92 files").
Still an allow-list. Changes:

- **OP:** `op/sql/run/tablespaces.sql`, `tune.sql` and `status.sql` added. Both wrappers call
  them, so a zip without them failed on every run.
- **EPF added:**
  - the launchers and `epf/lib/` (8 files);
  - the scripts every run installs, `epf/sql/10_` to `66_` (12 files);
  - `epf/sql/run/` (16 files) and the verifier;
  - `epf/README.md`, `config/anonymization_epf.template.ini` and `config/inventory_epf.csv`;
  - an empty `epf/logs/` (with `.keep`).
  The earlier version's scripts (`epf/sql/run_*`, `verify_e2*` and the others) and
  `epf/reference op wrapper script/` stay out: they remain in the repository until the user's
  clean-up.
- **Docs:** the `.md` guides only. The `.html`/`.docx` are no longer kept up to date and still
  showed the OP login.
- **Checks:** the package refuses an `anonymization_epf.ini` as well as an `anonymization.ini`
  (and any `.txt`/`.log`).
- **Pointers to EPF:** the root README has an EPF paragraph and a row in its documentation
  table. The user guide's package tree shows `epf\` and EPF's config files, and its Linux
  unpacking names both launchers.
- **Shipped READMEs:** `tools/README.md` no longer says the `.html`/`.docx` are shipped, and
  `epf/README.md` says its tests are in the repository, not in the zip.
- **Git:** a `.gitignore` at the repository root ignores `/Anonymization_*.zip`, which the script
  writes there by default.

To build it (Windows PowerShell, from the `Anonymization` folder):

```powershell
powershell -ExecutionPolicy Bypass -File tools\make_release.ps1
```

It writes `..\Anonymization_0.5.2.zip`; `-OutDir <folder>` writes it elsewhere.

## Tested

In the container, with the zip as a client gets it: unzipped in the container (Linux), and
Expand-Archive with the `.bat` launchers through the relay (Windows). OP before EPF, each on a
fresh fixture, with no ini. "All" means every answer was typed, the password included; "one-shot"
means `--auto --force --sid <db> --bank y` with `ANON_SYS_PASSWORD`.

| Run | Linux | Windows | Asked |
|---|---|---|---|
| OP, all typed | PASS, 0 | PASS, 0 | database, password, the 15 switches, the 2 bank choices, YES |
| EPF, all typed | PASS, 0 | PASS, 0 | database, password, the bank choice, YES |
| OP one-shot | PASS, 0 | PASS, 0 | nothing |
| EPF one-shot | PASS, 0 | PASS, 0 | nothing |

- **The zip:** 92 files on both sides. The two `.sh` launchers come out `rwxr-xr-x` from
  `unzip`.
- **`/sid` and `/bank` on Windows** (from the expanded zip), 9/9:
  - `/auto` without `/sid`, `/auto /sid` without a bank choice, and `/bank maybe` each give one
    line and exit code 1;
  - `/dryrun /sid <db> /bank n` at a terminal asks for the password and the 15 switches only. Its
    manifest has both bank choices `n` and the database of `/sid`, and the screen says why
    sensitive values remain;
  - `/help` and `--help` list both options.
- **S23** (Linux, in the suite): five new checks, 29/29.
- **The SYS password** is in no file: 0 in the container's copy, 0 in the Windows copy and the
  outputs.
- **The full suite:** 726 passed, 0 failed (721 before, plus S23's five).
- **The zip against the tree:** rebuilt after the last doc changes, its 90 files are byte for byte
  those of the tree (plus the two `.keep`). The `.bat` launchers are CRLF, and the `.sh` and `.awk`
  files LF.

## After the release test

- **The user's final test** from a zip they built: OP and EPF both PASS on a client copy.
- **An earlier OP run (0.5.1) on another copy** was reported as failed. It ended REVIEW REQUIRED
  (exit code 3): the run completed, and its verification found 611 passed, 0 failed. Two values
  were left as they are on purpose; each is a text that is a party AND a bank account:
  - one `structure.pere` whose parent has no node in its child's tree;
  - one `ventiler_critere.valeur_1` in a breakdown whose other `valeur_1` values do not settle
    the kind.
  This is the case S21 tests, and the result it expects.
- **New helper `tests/manual/left_for_review.sql`** (shipped; the zip now has 93 files). After a
  REVIEW REQUIRED run, it shows for each value what the data around it says:
  - what the text is on each side (category, master row and/or node);
  - for a MIXED column, its group's other values, in the column and in the group's other
    columns;
  - for a parent, the trees where its text is a node, and what the child's siblings on the same
    screen hang under.
  It reads only the columns the run logged as REVIEW, prints kinds and counts only (no
  identifier, and a group key only when it is no identifier), and changes nothing. Tested on
  S21's state: both cases shown, none of the fixture's codes printed. The user guide's REVIEW
  REQUIRED row and `tests/README.md` point to it.

## The copy that ended REVIEW REQUIRED: OP 0.5.3, EPF 0.9.2

The helper's output from that copy, and two read-only queries the user ran there, settled both
values. EPF had not started on that copy: it was refused before anything changed.

- **The parent (`structure.pere`).** The child is an account node, alone in a tree of its own.
  Its parent's text is a party (a counterparty, with a master row and a node) and a bank account
  (a master row only). Its only node is a party node, in another tree. So the parent is the party:
  most likely a node moved alone to another tree, which kept the parent it had in the tree it came
  from. **OP 0.5.3** (the user's OK) gives such a parent the kind of its text's nodes in the other
  trees (`resolve_orphan_parents` in the engine):
  - all party nodes, the party's translation; all account nodes, the account's - the one those
    nodes got;
  - nodes of both kinds, or none: left for review as before;
  - nodes on other screens do not count;
  - the nodes are read from `op.structure`, not `node_lookup`: that keeps one row per tree and
    code, so a text that is a party node and an account node of one tree would show as one kind
    there. A node an earlier run renamed is found by its replacement, so a new run on a copy an
    earlier version left for review settles the parent.
- **The breakdown value (`ventiler_critere.valeur_1`).** Its breakdown holds classification codes:
  each value follows its criterion's prefix. The one value that is also a party and an account is
  a coincidence. That is a site decision, not a tool change: a row in the server's
  `inventory_op_custom.csv` repeats the shipped MIXED row with `[only-if: code not in (<that
  breakdown>)]`, so its rows stay as they are (a site row replaces every shipped row of its
  column). Given to the user in the chat; not in the repo. **Replaced by OP 0.5.4's general rule
  (next section): the site row is no longer needed.**
- **EPF: required check 20 (KNOWN_KEYS) not met.** `payment_additional_info` had values under the
  key `PAYMENT_NATURE`, which no inventory row named: `DOM` and `INT`, the nature of the payment
  (domestic or international). **EPF 0.9.2** keeps it, with the ISO 20022 codes: the key is in the
  KEEP TECHNICAL row of `config/inventory_epf.csv` and in the known keys of
  `epf/sql/62_install_e2c_keyvalue.sql`. A key needs both: the check reads 62's list.
- **EPF: optional check 16 (ALL_CLASSIFIED) not met.** 32 text columns of five PowerBuilder
  catalog tables (`pbcatcol`, `pbcatedt`, `pbcatfmt`, `pbcattbl`, `pbcatvld`) had no rule: made by a
  PowerBuilder tool in that copy only, they describe the tables (labels, headers, edit styles,
  formats, validation rules, fonts, comments). Now `*,KEEP,TECHNICAL` rows in the shipped
  inventory; a copy without them counts them as tables not here, as for any other table.
- The same copy's payment-hash check (optional) found 168 of 1,000 hashes alike: a note, not a
  refusal (the others were stale already).

Tests:
- **S21** (OP): three new parents with no node in their tree, each a party and an account. One
  is a party node only elsewhere, one an account node only, one no node at all. The first two
  take that kind's translation, the one their node got. Both-kinds and no-node are left for
  review, in the dry run and in EXECUTE. Then a new run on a copy where one was set back to its
  original settles it again (0.5.1 and 0.5.2 differ in comments and the version only, so this is
  what an earlier version left): 16 checks, 8 of them new.
- **The full suite:** 734 passed, 0 failed (726 before, plus S21's eight).
- **The zip:** `Anonymization_0.5.3.zip` (OP 0.5.3, EPF 0.9.2), 93 files, byte for byte those of
  the tree (plus the two `.keep`).
- **The helper** prints, for each such parent, what a run of 0.5.3 does with it. All four cases
  were checked on S21's state; no code was printed.
- **EPF** on its fixture: the fixture builds three rows for every key the inventory names, and
  every inventory table, so `PAYMENT_NATURE` and the five catalog tables are in it. Results:
  - the dry run says 0.9.2, checks 16 and 20 ok, a run expected to PASS;
  - a key no row names still refuses the run (check 20, naming it);
  - a run: PASS, exit code 0, the `PAYMENT_NATURE` values unchanged.
- The Technical Guide still documented `[folders: ...]`, which the validator refuses since
  5e6f010: corrected (the example row, the options table, the structure paragraph).

## A breakdown of codes of another kind: OP 0.5.4

The user preferred a general rule to a site row for each such breakdown. OP 0.5.4 has one
(`resolve_mixed_groups` in the engine):

- **The rule.** In a `MIXED` column with `[group: <col>]`, a value that is a party AND an account,
  in a group whose other values in the column are no client code and no replacement, and two
  different codes or more, is a code of another kind that happens to be named like a client. It
  stays as it is, and is no review item. The run log says `KEPT` with its rows. Nothing changes,
  so no step is logged: the live line and the figures stay as they were.
- **Still left for review:**
  - a group of both kinds;
  - a group with one other code only: one value could be a default entry next to a client code;
  - a group with no other value, or only values with no letter or digit;
  - a row with no group key.
- **The verification** judges it the same way, from the data. Those values are no longer counted
  as REVIEW: each such column gets a note (WARN, outside the verdict). The end screen lists the
  note under "Good to know", and report.html shows it on that column.
  - It is shown because the data decided it, not a reviewed inventory row. A group listing
    clients the run does not know (deleted ones) would look the same.
  - Then confirm those codes in `anon_meta.confirmed_identity`, and a new run gives the group
    their kind.
- **The helper** now prints, for each group, what a run of 0.5.4 does with it.
- **On the copy:** the breakdown's other values are classification codes, none a client code, so
  0.5.4 should keep the value. The new helper line says so before any run ("a run of 0.5.4 ...
  keeps them as they are"). The site row is not needed; remove it from the server's
  `inventory_op_custom.csv` if it was added (with it, those rows are simply out of scope).

Tests:
- **S21:** five new breakdown rows in `ventiler_compte.valeur_1`:
  - the both-value among two codes of another kind: kept, in the dry run and in EXECUTE, with
    the `KEPT` line;
  - the both-value with one other code only, with two values that have no letter or digit, and
    in a row with no breakdown code: left for review.
  The verification says REVIEW REQUIRED with the kept value as a note. With the review items
  deleted, it says PASS and still notes the kept value (WARN, 1 row). 20 checks, 4 of them new.
- **The full suite:** 738 passed, 0 failed (734 before, plus S21's four).
- **The zip:** `Anonymization_0.5.4.zip` (OP 0.5.4, EPF 0.9.2), 93 files, byte for byte those of
  the tree (plus the two `.keep`): the same files as 0.5.3's tested zip.
- **The helper:** every verdict line was checked on S21's state, with no client code printed.

## Codes OP never had: EPF 0.9.3

On that copy OP 0.5.4 passed, then EPF 0.9.2 stopped at its codes part (ORA-20965), after the
account numbers had changed. `tests/manual/epf_untranslated_codes.sql` (new, read-only, counts
only) showed what OP knew of the values left:

- account codes in payments, bulk payments and file dispatching that OP never had (accounts
  deleted from OP whose payments remain);
- one party code that is an OP code in lower case.

The user again preferred a general rule to a site row. EPF 0.9.3 has one (`resolve_unknown` in
`epf/sql/50_install_e2b_codes.sql`):

- **The rule.** A value of a party or account column that OP did not translate is, the first
  that holds:
  - a value with no letter or digit (`-`, blanks). It is no code, and stays as it is (the
    verification accepts it too).
  - a code that OP's map or OP's identities hold as it is (one OP kept, one of the other domain,
    a bank identifier), or a value over 80 bytes (the lookup's width). Its column still refuses
    the run.
  - one code OP translated in its domain, but for case or spaces (`UPPER(TRIM())`, with a single
    translation). It takes that translation.
  - otherwise, a code OP's map never had. It gets a replacement of EPF's own: `U_0000001` for a
    party, `CU_0000001` for an account. These are as long as OP's (`E_0000001`, `CB_0000001`),
    and OP gives neither prefix, so neither can be the other. There is one per code, the same in
    every column, numbered by the binary order of the codes after those given before.

  A column marked `[else: NULL_OUT]` takes a translation only for a value another column holds;
  its other values are emptied, as before.
- **Kept.** `anon_meta.epf_code_own` keeps each replacement, so a run that resumes gives the code
  the same one. It is new: the metadata script creates it and grants it to OPPAYMENTS, with
  SELECT on `identity_inventory`. It is written in the part's transaction, so a dry run or a part
  that fails leaves nothing in it.
- **Before any change.** A new required check, *Party and account codes translatable*, makes 22
  checks. It counts the codes in the plan of a dry run and of a run, unless the part is done
  already. A code that would refuse the part now refuses the run before the account numbers
  change. The check names the columns with their rows, and points to the helper.
- **What it says.** "Good to know" lists the run's notes (WARN steps):
  - "N party codes are an OP code but for case or spaces...";
  - "N account codes OP never had ... get a replacement of EPF's own, CU_0000001 to ...".

  The verification accepts EPF's replacements, fails on a code EPF replaced that is still there,
  and notes on each column how many rows hold one.
- **The helper** now names what 0.9.3 does with each kind, in the order the part decides.

Tests (container, EPF fixture with codes added):
- An OP account code in a party column: the dry run is refused at check 22, and nothing changes.
- Without it, the dry run and the run end PASS:
  - the account code, in five columns (one of them `[else]`), got one replacement everywhere;
  - the code held only by the `[else]` column was emptied;
  - the lower-case and trailing-space codes took OP's translation;
  - the party code got `U_0000001` in both of its columns.
- That copy's path: 0.9.2 changed the account numbers and stopped at ORA-20965. Then 0.9.3, on
  the same copy, created `epf_code_own`, skipped the account numbers, passed check 22, and ended
  PASS.
- A code given `CU_0000007` by a run before kept it, and the new one got `CU_0000008`.
- The verifier's negative test, on a clean fixture: 20 FAIL, 2 REVIEW, 1 WARN.
  - Its `payment.hashcode` finding comes from a sample of 1,000 of the 3,000 payments, so two runs
    in three miss it. That was so before 0.9.3; the test's header now says it.

## What was left for review, and the run again: EPF 0.9.4

On that copy EPF 0.9.3 ended REVIEW REQUIRED, exit 3: one check, `secured_data.code [other
nom_table]`, 540 values under one key that no inventory row names. The report said so, but not
what the values were, nor how to settle them. EPF 0.9.4:

- **The fix of each item.** For each item it leaves for review, the verification writes a row of
  `anon_meta.epf_verify_fix` (new): a query that lists its values, and the lines of the site
  inventory that settle it. The lines repeat the column's other rows as CUSTOM (a site row
  replaces every shipped row of its column), then give the choices commented out, KEEP first.
  `verify.txt` prints them, `results.txt` carries them (`ANON_R_VFIX`, `VFIXQ`, `VFIXR`), and
  report.html has a card *To settle what was left for review*, with a Copy button on each. The
  tool runs none of the queries: they show client data.
- **Site rows applied.** The parts have their own lists of columns: a site row changed only what
  the verification checks. Now the codes part adds the site `CODE` rows of `PARTY` and
  `BANK_ACCOUNT` (with `[only-if]` and `[else: NULL_OUT]`), and the free-text part the site
  `NULL_OUT` rows without `[only-if]`. A `KEEP` row needs no part. The other rules still change
  only what the verification checks.
- **A part done again.** `anon_meta.epf_part_rows` (new) records the inventory rows each part was
  done with: a count and a sum of hashes, the source and the words of the notes left out. A new
  run does the codes, the free text, and the settings and hashes again when their rows changed,
  or when the run before was of an earlier version, which recorded none. It also does the
  settings after any other part. Done again, they change only what is still to change. The other
  parts are done once: a change of their rows is a warning, which applies to the next copy.
- **The helper.** `tests/manual/epf_left_for_review.sql` (new, read-only, counts only) says what
  the values of each check are: a code OP replaced, a replacement of OP or of EPF, or their shape.
- **The guides.** `docs/EPF_User_Guide.md` (section 8: settling what was left for review, with
  examples) and `docs/EPF_Technical_Guide.md`, both in the release zip.
- **The report's layout** (found by the user on the first 0.9.4 report). A long line of a query
  or of the site-inventory lines widened the grid column of its card. The card's text and boxes
  then ran past the right edge of the page, and so did verify.txt and report.txt once opened (in
  Chrome a `details` holds its content in `::details-content`, which a `>*` rule cannot reach).
  - A card and a folded section now have one column that cannot grow:
    `grid-template-columns:minmax(0,1fr)`. A long line of verify.txt or report.txt scrolls
    inside its box.
  - In the card, the queries and lines wrap, with the wrapped part indented
    (`text-indent:4ch each-line hanging`). The Copy button sits above the text.
  - Checked at 1024, 700 and 375 pixels: nothing passes a card's edge, except the old 8-pixel
    overflow of the checks list at 375. The two writers give the same page.

Tests (container, EPF fixture):
- A value under a key no row names: REVIEW REQUIRED, exit 3. The fix is in `verify.txt`,
  `results.txt` and report.html, and the end screen's Next points to it. The awk and PowerShell
  writers give the same screen and page.
- The KEEP lines from the report in the site file: the dry run has nothing to do, and the run
  ends PASS, exit 0, with the data unchanged.
- A CODE PARTY line for one key: the codes part is done again and changes its 2 rows, then the
  settings and hashes; PASS.
- A new column with no row: its fix; its NULL_OUT line empties its 3 rows; PASS.
- A copy done by 0.9.3 (REVIEW REQUIRED), then 0.9.4 with the KEEP lines: the codes, the free
  text and the settings are done again once and change nothing; PASS, data unchanged.
- The verification on an ANON_META without `epf_verify_fix`: REVIEW REQUIRED, with a note.
- Not run: `epf_windows.sh`. The Windows wrapper changed in its texts and in how it reads the
  fixes, which the parity test covers.

## The guides as pages

The user gave a page they had made of the OP technical guide, and asked for every guide as such a
page, "Anonymization" in the guides' names, and each guide in the zip as .md, .html and .docx: the
.docx deleted here, added by the release when `docs\` has one.

- **Names.** `docs/OP_Anonymization_User_Guide`, `OP_Anonymization_Technical_Guide`,
  `EPF_Anonymization_User_Guide` and `EPF_Anonymization_Technical_Guide`, each `.md` and `.html`.
  The READMEs and `config/inventory_epf.csv` name them; the READMEs now list the EPF guides too.
- **The pages.** `tools/build_docs.ps1` writes each `docs/<guide>.html` from its `.md`, into
  `tools/doc_template/page.html` (the user's page) with `wordmark.png`. It replaces
  `tools/build_docs.js`, whose pages in the old look would have overwritten the new ones.
  - Each `##` is a section, each `###` a card that folds; a block quote is a callout, with its
    heading as its title; a checklist item shows a box.
  - Made from the OP technical guide, the page is the user's page, but for six things:
    - anchors are made as GitHub makes them, so the links of the `.md` work (two in its
      Contents did not: `report.html`, `Ctrl+C`);
    - the lines of a list item are joined, where the user's page put `<br>`;
    - bold across a line break is rendered;
    - `\*` is rendered as `*`;
    - a table whose head is empty has no head row;
    - the footer names the real `.md`.
  - Checked in the browser:
    - the cards fold, and Expand All and Collapse All work;
    - a link of the contents opens its card;
    - no link is broken, and nothing passes the page's edge.
- **The zip.** Each guide goes in as `.md` and `.html`, and as `.docx` when `docs\` has one. The
  last line says how many ("as .docx: 0 of 4"); none is not an error.
  - `build_docs.ps1 -Check` runs first: the build stops while a page is behind its `.md`, or is
    missing.
  - Without a `.docx`, 101 files. Tested with one `.docx` (102) and with a page behind (stops,
    no zip).
- **Deleted:**
  - the old `OP_*_Guide.html` and `.docx`;
  - the three terminal transcripts of a client run in `tests/manual/`. They stay in the git
    history.

## Left before the release

- On that copy: EPF 0.9.4. Its first run does the codes, the free text and the settings again
  once (0.9.3 recorded no rows), then verifies, and its report gives the fix of
  `secured_data.code`. The user decides on those values; a KEEP line for them, then a run again,
  ends PASS.
- The user's clean-up after the tests: the old `epf/sql` scripts, `epf/reference op wrapper
  script/` and the unofficial docs. None of them are in the zip.

Testing gotcha: Git Bash rewrites a variable that looks like a path when it starts a Windows
program, so `ANON_RELAY_TARGET=/tmp/rel/...` reached the relay as `C:/.../Temp/rel/...` ("Cwd
must be an absolute path"). `MSYS2_ENV_CONV_EXCL=ANON_RELAY_TARGET` keeps it as it is.
