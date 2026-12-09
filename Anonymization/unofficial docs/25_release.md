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

## Left before the release

- The helper's output from the copy that ended REVIEW REQUIRED, to decide on its two values. A
  breakdown can be settled today by a site row in `inventory_op_custom.csv` (`[only-if: code
  in (...)]`, typed PARTY or BANK_ACCOUNT, with the shipped MIXED row repeated for the other
  breakdowns), then a new run on the same copy. A parent with no node in its tree has no such
  setting yet.
- The user's clean-up after the tests: the old `epf/sql` scripts, `epf/reference op wrapper
  script/` and the unofficial docs. None of them are in the zip.

Testing gotcha: Git Bash rewrites a variable that looks like a path when it starts a Windows
program, so `ANON_RELAY_TARGET=/tmp/rel/...` reached the relay as `C:/.../Temp/rel/...` ("Cwd
must be an absolute path"). `MSYS2_ENV_CONV_EXCL=ANON_RELAY_TARGET` keeps it as it is.
