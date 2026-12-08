# 19 - EPF anonymization on v4: plan

2026-10-25. Draft, before anything is built. Base: OP Anonymization 0.5.0 (the Linux wrapper is
in; the label is still 0.5.0). Built from the four documents in `EPF-Anonymization/`, the legacy
scripts in `Anonymization_EPF/sql/`, and the v4 code. Where this plan and `12_epf_plan.md`
differ, this one replaces it; what 12 decided and still stands is said so. The demo (link in the
reply that came with this file) shows the plan, the coverage map, and the amount and BIC logic
working on examples.

"The sample database" below is the EPF database of doc 04. Its row counts are quoted from there.

## In short

- **Asked.** Plan the EPF (`OPPAYMENTS`) anonymization on the 0.5.0 pattern, following OP's rules
  (free text, cascade, and the rest). Check whether the legacy amount and BIC logic makes sense.
- **Amounts: it does not.** On the sample database it protects no amount: `countervalue_nominal`
  is filled on all 1,060,294 payments and is left as it was, so the original amount stays in the
  row. It also ignores the approval limits it reads, sets a second-currency amount to the first
  currency's figure, gives JPY amounts decimals, and perturbs again when run again. Keep amounts
  unchanged, as plan 12 decided (now for stronger reasons). Section 7 says what a correct
  version takes, if a client requires one.
- **BIC: the idea is right, the details are not.** Cutting a BIC into parts and mapping each part
  the same way everywhere is the right model. But the map is case-sensitive (a SwiftNet DN's bank
  gets another replacement than the same bank's BIC), replacements can equal real codes of other
  banks, values are cut at fixed positions without checking that they are BICs, country codes
  become random letter pairs, and half the places that hold a BIC are outside the map. Keep the
  model; rebuild it the way v4 builds codes (section 6).
- **Shape.** One run anonymizes both schemas: the EPF inventory joins OP's, the same engine
  works through OP then `OPPAYMENTS`, one report, one verdict. A database without `OPPAYMENTS`
  runs as today.
- **OP changes too.** The EPF review found OP columns that only the legacy EPF scripts ever
  touched (BIC parts of `tiers`, account numbers of `compte_banque`) and OP tables EPF depends on
  that no inventory covers (`secu_table`, `spec_*`, `histo_courrier`, ...). They go into OP's
  inventory.
- **What I need from you.** Run `tests/manual/epf_diagnostics.sql` (read-only, counts only) on
  the sample database and one more database with `OPPAYMENTS`; answer the decisions in section
  11; four facts from the EPF code (section 12).

## 1. The two checks you asked for

### 1.1 Amounts - `bic/5_Anonymize_payment_amounts.sql`

What it does: `nominal_1 := ROUND(nominal_1 * (0.5 + DBMS_RANDOM.VALUE(0, 1)), 2)`, one random
draw per row; then `nominal_2 := nominal_1`; then each bulk's `total_amount := SUM(nominal_1)` of
its payments. Before that it copies the `NOMINAL_1` thresholds of the workflow conditions into a
temporary table, and drops it at the end. It disables and enables five triggers by name.

| # | Finding | Effect | Diagnostics |
|---|---|---|---|
| A1 | **`countervalue_nominal` is not changed.** On the sample database it is filled on every payment. | For a payment in the countervalue's currency it IS the original amount; for any other, the original at the payment's rate, one division away. The perturbation hides nothing. | A2 |
| A2 | **The approval limits are read and never used.** The temporary table is not queried. | A payment just under a limit ends above it (its history shows no approval it would now need), or the reverse; payments not yet approved are routed differently. Every payment between T/1.5 and 2T can cross a limit T. Plan 12 said the script keeps the limits: it does not. | A5 |
| A3 | **`nominal_2 := nominal_1`.** | Right only if the two are always equal. Where `nominal_2` is the amount in a second currency, the pair's rate becomes 1. | A2, A3 |
| A4 | **Two decimals for every currency.** | A JPY or KRW amount gets decimals it cannot have; a KWD, BHD or TND amount loses its third. | A3 |
| A5 | **Not repeatable.** A new random factor at every run; nothing records what was done; each step commits on its own. | A second run, or a re-run after a failure between two steps, perturbs again. | - |
| A6 | **Hashcodes are not recomputed.** `payment_utils` hashes include the amounts. | Every payment and bulk hash stops matching. (OP's renaming changes inputs of the payment hash too: decision D9.) | A9 |
| A7 | **Other copies of the amount stay.** Invoices get their own independent factor (ITR2 step 18); the SWIFT amount tags (32A, 33B, ...) of the key-value tables are not touched; OP never changes amounts. | Invoices no longer add up to their payment. For a payment that comes from OP, the real amount is still in OP. | A6, A7, A8 |
| A8 | **Bulk totals:** the sum of `nominal_1` of all the bulk's payments, whatever their status or currency. Bulks without payments keep their real total. | If the application defines a total otherwise, the recomputed one means something else. | A4 |
| A9 | **Triggers:** five `ALTER TRIGGER` in one block with one handler. | If the first trigger is missing, the other four stay enabled during a million-row update. | C3 |

**Verdict.** It does not make sense as it stands, and on the sample database it protects no
amount. Keep amounts unchanged by default (plan 12). If a client requires amounts to be masked,
section 7 describes a correct version, and the first question is then whether OP's amounts are
masked too (D2).

### 1.2 BIC - `bic/1..4`, phase 7, phase 9 and ITR2 step 15

What they do: a BIC is cut into bank (characters 1-4), country (5-6), location (7-8) and branch
(9-11). Every distinct part found gets a random replacement - letters for bank and country,
letters or digits for location and branch, `XXX` kept - stored in
`atrace.epf_anonymization_map`, then written back by position: in `payment.benef_swift_*`, in the
87A, BIC and 82A values (and the two banks and locations of 22C) of three key-value tables, in
attribute 1 of `transmission_contract_attv` (the SwiftNet DN), and for countries in
`CtryOfRes` and `benef_account_isocountry`. Phase 9 applies the same map to `op.tiers`. Phase 7
(`ref_tiers`, `ref_bank_branche`) and ITR2 step 15 (`fc_swift_*`, `ic_swift_*`) draw new random
values without the map.

**Right, and kept:**
- Parts mapped separately, the same way everywhere, through one map: the only way a BIC stays
  the same between a column of parts, a tag holding a whole BIC, and a 22C reference.
- `XXX` (head office) kept.
- 22C cut where SWIFT defines it: bank, location, four digits, bank, location.
- Replacements unique within a part; `op.tiers` through the same map.

**Wrong:**

| # | Finding | Effect | Diagnostics |
|---|---|---|---|
| B1 | **Case.** SwiftNet DNs are usually written in lower case (`o=bankfrpp,o=swift`), BICs in upper case. The map is case-sensitive. | The DN's `bank` and the BIC's `BANK` get two different replacements, the DN's written in upper case into a lower-case DN. The transmission contract no longer names the bank of its payments. | B4, B5 |
| B2 | **A replacement can equal an original.** Nothing stops `BANK` becoming `TEST` while `TEST` is itself a bank in the data. | After the run, an original cannot be told from a replacement: no check can prove a BIC is gone. A second run anonymizes the replacements again: the map persists and reads them as new originals. | - |
| B3 | **Position, not format.** Every 87A, BIC or 82A value of 8 characters or more is cut at fixed positions, with no check that it is a BIC. | A SWIFT option-A field may start with a party line (`/account`): the account is then cut as if it were a bank code, and the BIC on the next line stays. | B3 |
| B4 | **Branch.** The branch script skips 82A, and takes only values of exactly 11 characters (the other scripts take 8 or more). | Real branch codes stay on 82A. | B3 |
| B5 | **Countries become random letter pairs**, most of them no country. | Breaks the IBAN country (`benef_account_isocountry`), the country of residence, the clearing rules per country, SEPA checks. And a country identifies no one. | B6 |
| B6 | **Random parts ignore BIC syntax:** a location starting with 0 or 1, an O as its second character, a branch starting with X. | Invalid BICs, which EPF's own checks may refuse. | B1, and section 12 |
| B7 | **Half the BIC places are outside the map:** `fc_swift_*` and `ic_swift_*` (random, `XXX` overwritten, per doc 02), `ref_tiers` and `ref_bank_branche` (random), the whole-BIC columns (`bulk_payment.file_bic`, `rest_api_bic`, `counterparty_bic`, `confirmation_exchange_audit.bankbic`, `rest_api_client_message.sender_bic`), the tags 52A 53A 56A 57A 58A, DN attribute 11, the DNs of `transmission_bank_param`, OP's `spec_*` BIC columns. Per doc 02, ITR2 step 15 also maps `benef_swift_*` after phase C. | The same bank has its real BIC in some places and two different replacements in others. If step 15 does map `benef_swift_*` again, those columns are anonymized twice. | B1, B2, and section 12 |
| B8 | **Phase 9 updates `op.tiers` where `bank_code IS NOT NULL`.** | A row with a country or a location but no bank code keeps them (1 row on the sample database). | B1 |
| B9 | **Not reproducible:** random values with a retry loop. | A rebuilt map gives other values; two copies anonymized separately do not match. | - |

**Verdict.** The model is right and the implementation is not. Keep the model, rebuild it the
way v4 builds codes (section 6).

## 2. What EPF takes from OP 0.5.0

| OP 0.5.0 | In EPF |
|---|---|
| One inventory drives the engine, the dry run, the verifier and the coverage document. | `config/inventory_epf.csv`, with `inventory_epf_custom.csv` for site rows, which override. |
| Every listed column is processed by its rule. A column not to touch is commented out, with the reason. | For example `admin_user.country` (2 characters, identifies no one), the numeric keys (`admin_user.user_id`). |
| Identities are typed: a column receives only its domain's translation. | The EPF columns that name OP parties or accounts are `CODE,PARTY`, `CODE,BANK_ACCOUNT` or `CODE,MIXED`. `portfolio_code` is `CODE,PARTY`: it gets its P_ by itself (plan 12's "latent bug" is gone). |
| The cascade is the same translation. | Each EPF reference takes exactly what OP's identity became. EPF joins OP on it (`compte_banque.code` with `entite`, in the application's mappings). |
| A code found only in references is captured: X_ for a party, CB_ for an account. | EPF's code columns are read for them too: the 10 orphan rows of `payment.benef_account_code` get a CB_. `[no-harvest]` where a column holds other values. |
| Switches per category, three each, independent. | The rename switch decides for both schemas at once: a code kept in OP is kept in EPF, or EPF would point at nothing. The description and attribute switches apply to EPF labels by their owner's category. The new USER category gets its three. |
| Free text: always emptied; the marker `ANONYMIZED` where the column refuses NULL. | The same, for CLOB and BLOB too (an empty value where they refuse NULL). |
| Labels take the owner's replacement, even when empty. Attributes take it only where filled; the baseline proves that no empty field was filled. | The same, with the owner found in another column of the row (`[owner: ...]`, section 5). |
| Every check recorded; an unsafe run is refused before anything changes; the dry run counts. | The same, with the checks of the new rules. |
| Resumable; stops between two columns; `recover.sql`; live lines; `report.html`; verdict and exit code 0/2/3/4; Windows and Linux. | The same tool. |
| The verifier does not share the engine's scope. | It searches every EPF code column for the originals of every domain, every BIC place for every original part. |
| Triggers disabled during the run. | EPF's too - and only the triggers that were enabled are enabled again (which fixes OP's open point at the same time). |

## 3. Shape: one run for both schemas

**Recommended.** `inventory_epf.csv` joins `inventory_op.csv`. The same engine works through OP,
then `OPPAYMENTS`: one preflight, one plan of identities, one report, one verdict.

Why:
- The identity plan is complete before anything changes: a code found only in an EPF column is
  captured and numbered with OP's identities.
- The cascade cannot break: both schemas read the same translations in the same run. No more
  "was OP run first, and with which switches?".
- OP changes anyway (section 9), and its new columns need the same new rules as EPF's.
- One command and one report for the client's IT.

What it means:
- The engine stops writing `OP` into its statements: the schema becomes a parameter (mechanical
  across `30_install_engine.sql`; the regression suite proves OP unchanged).
- No new broad privilege: OP already holds `UPDATE ANY TABLE` and `ALTER ANY TRIGGER`
  (`10_create_metadata_schema.sql`). Added: `EXECUTE` on `oppayments.epf_utils` (and on
  `oppayments.payment_utils` with D9) for the procedures.
- A database without `OPPAYMENTS` runs exactly as today: the EPF rows are not here, one line
  in the report says so.
- A copy whose OP part was anonymized by 0.5.0: the run finds OP done (translations reused,
  nothing left to change) and does EPF.

The other way: two tools, OP then EPF. A smaller change to the engine, but EPF then has to check
OP's run and switches, number its own late identities, and has its own report.

## 4. What the EPF inventory covers

The full list, column by column, is the coverage map in the demo (86 places from the four
documents). The CSV itself is written in stage 2, from the discovery run on each database. By
kind:

1. **References to OP identities - `CODE`.** `payment` (six party columns, `benef_bank_code`,
   which the legacy missed, and three account columns), `bulk_payment` (three and one),
   `admin_template` (as `payment`), `user_setting`, `transmission_contract` (every row; the legacy
   step skipped 136 of 139), `transmission_bank_param.bank_code`, `file_dispatching.bank` and
   `bank_account`, the archive tables. `meta_condition` takes the new `LIST` rule. The
   `*_codebis` columns hold mostly names, IBANs and BICs (1,638 of the 1,659 filled
   `payment.beneficiary_codebis` hold no code): emptied (D6).
2. **Users - a new USER domain, `USR_0000001`.** `admin_user.code`, and every column that names a
   user: `payment.user_id` and `signer_user_id`, `payment_audit.user_id` (6 million rows, half of
   them technical names), `admin_template`, `approbation_group_users`, `user_setting`,
   `notification_user`, `mandatory_signers.user_code`, `logged_user`, the archives, and
   `user_creation` and `user_last_modif` in every table (the legacy list misspelt
   `notification_rules` and `ref_timezone`, and skipped them). Technical names (OP, FILE, Swift
   Agt, ...) are kept by a declared list; any other value that is no user is a deleted user and
   is captured. `admin_user` names and addresses take the user's code (description and
   attributes, `addr_line3` and the external login included); e-mail addresses become
   `<code>@example.invalid`. Password history and login tokens are emptied. The logins are reset
   by a procedure.
3. **Free text - `NULL_OUT`.** Comments, remittance information, references (D8), file names and
   file contents, the XML snapshots of `audit_archive` (copies of whole rows taken before any
   anonymization), error texts, logs (`web_log`, D10), certificates (`bulk_signature`),
   attachments, the `admin_parameter` values that hold addresses and secrets (mail, FTP hosts,
   users and passwords).
4. **Names and addresses of a party named in the row - `DESCRIPTION` / `SELF_CODE` with
   `[owner: ...]`.** `benef_*` (owner `beneficiary_code`), `benef_account_description`
   (`benef_account_code`), `benef_bank_*` (`benef_bank_code`), `final_corresp_*`,
   `interm_corresp_*`, `subsidiary_*`. A known beneficiary then shows as `T_0000123` - as in OP's
   `tiers.description`. A row that names no party (97% of `payment.benef_description` on the
   sample database: beneficiaries typed in or imported, with no code) is free text: emptied
   (D7).
5. **Key-value tables - by key, `[where: key = ...]`.** `payment_additional_info`,
   `bulk_payment_additional_info`, `confirmation_exchange_info` and `_details` (sender and
   receiver), `transmission_contract_attv` (by attribute), `transmission_bank_param`,
   `admin_parameter`, `invoice_additional_info`. Each key gets its rule: a BIC tag the BIC rule;
   names, addresses and narrative (50, 59, 70, 72, 77, 86, the D and J options,
   `GrpHdrInitPartyNm`, `BELETO_NM`) emptied; identifiers (`MsgId`, `GEDLINK`, `AFB320_*`)
   emptied (D8); `CREDITOR_CNPJ` derived; `CtryOfRes` kept. **A key the inventory does not name
   is reported for review** by the dry run and by the verifier: a new key cannot slip through.
6. **BIC** - section 6. **Account numbers and national identifiers** - section 8.
7. **Countries** - kept (D3). **Amounts** - unchanged (D2).
8. **Procedures.** Logins reset (ported verbatim from legacy phase H); hashcodes recomputed for
   the rows the run changed (D9); trigger states.
9. **Not touched, commented out with the reason.** Numeric keys; code lists of the application
   (`ref_economic_code`, `ref_clearing_code`, ...); `admin_perimeter.code`, which must stay equal
   to OP's `secu_table.groupe` (renamed in both only if it names clients - diagnostics C4).

## 5. New engine rules and options

| Addition | Kind | For |
|---|---|---|
| `[where: <column> = <value>]`, `[where: <column> in <v1> <v2> ...]` | option | Key-value tables; `op.secu_table` by `nom_table`. One column may have several rows when their `[where:]` differ; the preflight checks they do not overlap. |
| `[owner: <column>]` | option on `DESCRIPTION` and `SELF_CODE` | The identity named in that column of the same row owns the label. A row that names none is free text. |
| USER domain, `USR_` | identities | `admin_user` and the user values found only in references. Switches `ANONYMIZE_USER`, `_DESCRIPTION`, `_ATTRIBUTES`. |
| `LIST` | rule | `meta_condition.value` and `join_val_value`: each code of the condition's list mapped by the domain of the column the condition compares, the value's form kept (a quoted list for PARENTHESE, a bare value for STRING). The legacy step quoted every value, which breaks a STRING condition. |
| `BIC` | rule | Section 6. |
| `DERIVE` | rule | Section 8. |
| `PROCEDURE` | rule | Logins, hashcodes. Declared in the inventory, so they show in the dry run, the step log and the report. |
| Trigger states | engine | Recorded at the start; exactly those are enabled again. |
| `schema` | inventory | Which schema a row belongs to (the file says it). |
| Empty large objects | `NULL_OUT` | A CLOB or BLOB that refuses NULL gets an empty value. |

As today, `21_validate_inventory.sql` stops the run before anything changes on a misspelt
option or one on the wrong kind of column.

## 6. BIC, the v4 way

- **One map of parts** in ANON_META (part, original, replacement, first run), shared by OP and
  EPF: `op.tiers` in the OP part of the run, EPF after it. Never a map per table.
- **Captured before anything changes**, from every BIC place of both schemas: parts in their own
  columns, whole BICs, BICs in tags (the last line of an option-A field), DNs (the `o=` part,
  read in upper case), 22C (its two banks and locations).
- **Allocated once, in a fixed order, reused by every later run, never regenerated.** A resumed
  or repeated run gives the same values and never maps a replacement again.
- **No replacement equals any original in the database.** The verifier can then prove that no
  original part is left anywhere - exactly, as for codes.
- **Valid BIC syntax.** Bank: four letters. Location: not 0 or 1 first, not O second. Branch:
  not X first. `XXX` kept.
- **Countries kept** (D3).
- **Read by format, not by position.** A value is changed only where it parses: a whole BIC, a
  part, an option-A tag, a DN, a 22C reference. The case is kept as found: a lower-case DN stays
  lower case. A value in a BIC place that does not parse gets the marker and is counted (D12).
  The party line of an option-A tag is an account number: section 8.
- `ref_bank_branche.code` is rebuilt from its new parts, as the legacy did.
- 22C keeps its form. Whether its two parties stay in alphabetical order (a SWIFT rule for new
  messages) depends on what the data does today (diagnostics B3).

## 7. Amounts, if a client requires them

Off by default (switch `ANONYMIZE_AMOUNTS`, plan 12). What a correct version takes:

- **First, OP's amounts.** OP never changes amounts. For a payment that comes from OP, masking
  EPF alone leaves the real figure in OP, and the two no longer reconcile. Masking EPF only is
  cosmetic for those payments (diagnostics A8 counts them).
- **One factor per payment, the same for every amount of that payment:** `nominal_1`,
  `nominal_2`, `countervalue_nominal` (their rate is kept), its invoices (they still add up), its
  amount tags.
- **Kept in its approval band:** the factor is narrowed so each amount stays on the same side of
  every workflow limit on it (`NOMINAL_1`, `COUNTERVALUE_NOMINAL`).
- **Rounded to the currency's decimals.**
- **Applied once:** recorded per payment in ANON_META, derived from the payment and a seed kept
  with the run. A resumed or repeated run never applies it again.
- **Bulk totals** recomputed the way the application computes them (diagnostics A4 says which
  sum), and hashcodes recomputed (D9).

## 8. Account numbers and national identifiers - DERIVE

- An account number can be neither emptied (the application finds accounts by country, key and
  BBAN, by bank, branch and account number, and by `swift_tag25`) nor replaced by a code. `DERIVE`
  writes a synthetic one of the same form.
- **One original, one synthetic, everywhere:** `payment`, `admin_template`, `ref_bank_account`,
  OP's `compte_banque` and `spec_*`. Recorded in ANON_META like the codes.
- **Same length and character classes; check digits recomputed:** the French RIB key and the
  IBAN check digits, so a derived account passes the checks its original passed (diagnostics B7
  says whether the data passes them today). Other national checks per the countries found (B7).
- **`op.compte_banque`:** every account distinct - phase 9's `ORA_HASH(code, N)` gave the whole
  table two bank numbers and three branch numbers; every row covered - phase 9 skipped the 1,275
  accounts whose `code_bban` is empty; `code_bban` rebuilt from its parts where the data says it
  is built so (B7).
- **SIRET** (14 digits, Luhn) per entity; **CNPJ** with its check digits; **clearing codes**: the
  clearing system prefix kept (the legacy replaced it by ECP/BCP), the code derived;
  `swift_tag25` derived from the derived account.
- **E-mail addresses:** `<code>@example.invalid` - a reserved domain, so no mail can leave.

## 9. OP additions (OP inventory, the same run)

- `op.tiers` BIC parts: `BIC` (section 6).
- `op.compte_banque` account numbers, `cle_iban`, `swift_tag25`: `DERIVE`. Its `code_bban` row
  is a `CODE` that matches nothing today.
- `op.secu_table.code` by `nom_table`: the account views (`op.epf_entity_acc_sec`,
  `op.vue_compte_banque`, 801 rows) `BANK_ACCOUNT`, the party views (1,797 rows) `PARTY`, the
  `op.utilisateur` rows USER or kept (D5). `val_table_security`, which the inventory lists, is
  not on the sample database.
- `op.affilie_code`: `entite` `CODE,PARTY`; `description` by `code_ref` (SIRET, VAT number, BIC,
  mail addresses, client ids): emptied, or the rule of what it holds.
- `op.ventiler_critere`: `critere` and `valeur_1..4` `CODE,MIXED [group: code]`; its logo row,
  a file named after the client, emptied.
- `op.histo_courrier`: `tiers` `CODE,PARTY`; fax, e-mail addresses and subjects emptied.
- `op.histo_xml.xml_content` (BLOB) and the texts of `op.histo_exception`: emptied.
- The `op.spec_*` staging tables (`spec_reglement`, 896,937 rows, with its AFB160 and AFB320
  variants, `spec_fichier_*`, `spec_log_erreur_import`): `entite_ktp` and `portefeuille`
  `CODE,PARTY`; `compte_ktp` and `compte` `CODE,BANK_ACCOUNT`; BIC columns `BIC`; BBANs
  `DERIVE`; names, addresses and raw file lines emptied.
- `op.spec_trt_log` (7.3 million rows): emptied (D10). EPF's `GetDataHashCode` writes each row it
  hashes into this log; the hashcode procedure runs after the anonymization, so what it writes
  there is the anonymized row.
- `op.histo_operation.tiers_iban_compte`: a `CODE` that matches nothing today (IBANs):
  `DERIVE`.

## 10. Order of work

| Stage | Work | Done when |
|---|---|---|
| 0 | This plan and the demo. Your answers. The diagnostics on the sample database and one more. The facts of section 12. | You say go. |
| 1 | The engine takes the schema as a parameter. Inventory: `schema`, `[where:]`, `[owner:]`, several rows per column. Trigger states. An `OPPAYMENTS` fixture in the sandbox. | Suite S0-S23 green; the sandbox OP dry run gives the same figures before and after. |
| 2 | EPF inventory, first part: references, users, free text (large objects included), labels with an owner, key-value tables by key. `tools/discover_epf_coverage.sql`: doc 04's queries made repeatable, counts only. | A dry run on the sample database whose counts you check. |
| 3 | BIC: the map, the capture, the formats; `op.tiers` in the OP part. | The verifier finds no original part, in the sandbox. |
| 4 | DERIVE: account numbers (OP and EPF), IBAN keys, SIRET, clearing codes, e-mail addresses. | Check digits valid, synthetics distinct. |
| 5 | `LIST` (`meta_condition`). Procedures: logins (verbatim), hashcodes. The OP additions of section 9. | A login on an anonymized copy - only you can test it. |
| 6 | Verifier: the EPF parts. `report.html` and the end screen: the EPF sections. Windows and Linux in step. End to end in the sandbox. Version 0.6.0. | The parity checks; then your run on the client copy and the row-by-row comparison. |
| 7 | Only if D2 says so: amounts. Then the guides in the Finastra template, with their EPF chapters. | - |

## 11. Decisions for you

My recommendation comes first in each. "ok" takes all of them.

1. **D1 Shape:** one run for both schemas. The other way: two tools, OP then EPF.
2. **D2 Amounts:** unchanged. Other ways: EPF only, as in section 7; OP and EPF.
3. **D3 Country codes** (in BICs, IBANs, addresses, country of residence): kept. The other way:
   replaced by other valid countries.
4. **D4 User prefix:** `USR_0000001` (the legacy prefix, v4 numbering). The other way:
   `U_0000001`.
5. **D5 OP logins** (`op.utilisateur.code`, which 0.5.0 keeps): later, in the same USER domain,
   once diagnostics C2 says where OP keeps them. The other way: they stay.
6. **D6 `*_codebis`:** emptied. The other way: translated where they hold a code, emptied
   otherwise.
7. **D7 Names where the row names no party:** emptied, OP's rule. The other way: the marker
   `ANONYMIZED`, so the field stays filled.
8. **D8 References** (`end_to_end_id`, external ids, `MsgId`, `GEDLINK`, ...): emptied, OP's
   rule. The other way: a pseudonym, the same in every table, which keeps them matching between
   tables (a new rule).
9. **D9 Hashcodes:** recomputed for every row the run changed - for payments that is every
   payment, since OP's renaming changes inputs of their hash; the dry run gives the time. Other
   ways: only payments not yet sent; not recomputed (the legacy recomputes `admin_user` only).
10. **D10 Log tables** (`web_log`, `op.spec_trt_log`): their texts emptied, the rows kept (OP's
    rule). The other way: their rows deleted (faster).
11. **D11 Passwords:** every user `EPF`, ported verbatim (plan 12) - please confirm.
12. **D12 A value in a BIC place that is not a BIC:** the marker, counted. The other way: left
    as it is and reported for review.
13. **D13 The command:** `run_op_anonymization` stays the command, for both schemas. The other
    way: a new `run_anonymization`, the old name kept.

Your answers:

## 12. What I need from you

1. **The diagnostics.** `tests/manual/epf_diagnostics.sql` on the sample database and on one more
   database with `OPPAYMENTS`:
   `sqlplus -s "sys/<password>@<TNS> as sysdba" @tests\manual\epf_diagnostics.sql > epf_diagnostics.txt`.
   Read-only, counts only, a few minutes; the output can be shared. It answers the "Diagnostics"
   column of section 1.
2. **Four facts from the EPF code:**
   - what `NOMINAL_1`, `NOMINAL_2` and `COUNTERVALUE_NOMINAL` are (`Payment.java`), and which
     columns hold their currencies;
   - where the application checks the `HASHCODE` of a payment, a bulk or a user, and what it
     refuses on a mismatch (display, approval, signature, sending); whether
     `HashCodeAwareDatabaseConfiguration` is on;
   - how EPF checks a BIC (its validator or pattern), a country code (against which list), an
     IBAN and a RIB key;
   - how `bulk_payment.total_amount` is computed: every payment of the bulk, or some statuses
     only.
3. **The full `anonymize_epf_itr2.sql`** of `delivery_v3.0_KTP680`, copied next to the truncated
   one in `Anonymization_EPF/sql/`, to confirm step 15 (B7) and the other missing steps.
4. **Experience with the legacy copies:** did testers see hash or "data tampered" errors on
   payments, bulks or users? Did they re-send old payments (which needs names and BICs filled)?

## 13. Where v4 EPF will differ from the legacy (for the row-by-row comparison)

- Name and address of a known party: legacy `BENEF_<random>`, `ADDR1_<n>`; v4 the party's code
  (`T_0000123`), as in OP. A party with no code: legacy prefix and number; v4 emptied.
- Users: `USR_` in both; v4 covers every column that names a user.
- Country codes: legacy random letters; v4 kept.
- BICs: other values (fixed, not random), the same structure; the DN keeps its case; 82A
  branches, tags 52A-58A and the whole-BIC columns covered.
- 83J and the other `/NAME/` tags: legacy `/NAME/ENTITY_<hash>`; v4 emptied.
- `ref_tiers.code`: legacy kept; v4 by its domain.
- `*_codebis`: legacy kept; v4 emptied (D6).
- `transmission_contract`: v4 every row (legacy 3 of 139).
- Amounts: legacy perturbed; v4 unchanged (D2).
- Clearing prefixes: legacy ECP/BCP; v4 kept. SIRET: legacy 14 random digits; v4 a valid SIRET.
  E-mail: legacy `example.com`; v4 `example.invalid`. `admin_user.country`: legacy `CT`; v4
  kept.
- Account numbers: legacy two bank numbers for the whole table and 1,275 accounts skipped; v4
  every account, distinct, with valid keys.

## 14. Not in this plan

- OP's open questions Q4 and D1-D10 (`14_open_questions.txt`).
- Whether a generated BIC exists in the real world (no BIC directory is available offline).
- Data held only in files outside the database.
- After handover, as the guides already say: `DROP USER anon_meta CASCADE` and
  `DROP USER atrace CASCADE` - once EPF has run, since ANON_META holds every original.
