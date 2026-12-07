# Step 1: OP Anonymization v4 (`tstanm\Anonymization_v4`) — Rules, Architecture & Coverage Reference

**Version Reviewed**: OP Anonymization `0.5.0` (`tstanm/Anonymization_v4`) 
**Purpose**: Reference documentation of the OP Anonymization v4 engine, rules, domain/identity model, metadata schema, configuration switches, verification architecture, and table/column coverage to serve as the foundation for designing the EPF (`OPPAYMENTS`) anonymization rework.

---

## 1. Core Design Principle: Single Inventory Driven

In `Anonymization_v4`, every column to be anonymized is declared **once** in CSV files:
- `config/inventory_op.csv` (`BASE` — 560 active rules across 167 tables/views; 4 width-1 discriminator columns explicitly commented out)
- `config/inventory_op_custom.csv` (`CUSTOM` — 16 active `SELF_CODE` attribute rules + 10 commented-out future `COMPOSITE`/`DERIVE`/`NULL_OUT` rules discovered from EPF Phase 9)

Both CSVs are converted into SQL `INSERT` statements at runtime and loaded into `anon_meta.anon_inventory`. If `inventory_op_custom.csv` defines the same `(table_name, column_name)` as `inventory_op.csv`, the `CUSTOM` row overrides the `BASE` row.

That single loaded table (`anon_meta.anon_inventory`) drives four subsystems so they can never drift apart:
1. **Preflight & Dry Run** (`op.anon_engine.preflight` + `DRYRUN` mode)
2. **Execution Engine** (`op.anon_engine.apply_inventory` in `EXECUTE` mode)
3. **Coverage Verifier** (`op/verify/verify_op_coverage.sql`)
4. **Coverage Documentation Generator** (`tools/generate_coverage_doc.sql`)

---

## 2. Typed Identity & Domain Model

Unlike legacy v3 (which used an untyped `code_map_any` or sequential triggers where party and account namespaces could collide and cross-contaminate), v4 enforces **strictly typed domains**:

### 2.1 The Two Domains

| Domain | Identity Sources | Allowed Categories | Generated Prefix & Format |
|---|---|---|---|
| **`PARTY`** | 1. `op.tiers.code`<br>2. `op.structure.code` where `ecran = 'w_tiers'`<br>3. `anon_meta.confirmed_identity` (`domain = 'PARTY'`)<br>4. `anon_meta.identity_inventory` (`domain = 'PARTY'`)<br>5. Reference-harvested codes from `CODE,PARTY` columns (`anon_meta.reference_harvest`) | `ENTITY`<br>`PORTFOLIO`<br>`COUNTERPARTY`<br>`UNCLASSIFIED_PARTY` | `E_0000001` (7 digits, max width 9)<br>`P_0000001` (7 digits, max width 9)<br>`T_0000001` (7 digits, max width 9)<br>`X_0000001` (7 digits, max width 9) |
| **`ACCOUNT`** | 1. `op.compte_banque.code`<br>2. `op.structure.code` where `ecran = 'w_compte_banque'`<br>3. `anon_meta.confirmed_identity` (`domain = 'ACCOUNT'`)<br>4. `anon_meta.identity_inventory` (`domain = 'ACCOUNT'`)<br>5. Reference-harvested codes from `CODE,BANK_ACCOUNT` columns (`anon_meta.reference_harvest`) | `BANK_ACCOUNT` | `CB_0000001` (7 digits, max width 10) |

- **Shared Text Separation**: The same raw string (e.g., `'CALYON'`) can exist simultaneously as a `PARTY` and an `ACCOUNT`. Each domain gets its own independent replacement (`E_...`/`T_...` vs `CB_...`). A `PARTY` column never receives a `CB_` replacement, and a `BANK_ACCOUNT` column never receives a party replacement.
- **No Flag Filter on Bank Accounts**: All `op.compte_banque.code` rows and all `w_compte_banque` structure nodes are captured regardless of `flag_gere`.
- **Structure-Only Bank Accounts**: `w_compte_banque` nodes that have no `op.compte_banque` master row are classified as `BANK_ACCOUNT` (`membership = 'STRUCTURE_ONLY'`), gated by `APPROVE_STRUCTURE_ONLY_ACCOUNTS=y` (default `y`).

### 2.2 Disjoint Party Classification Order

Every `PARTY` identity is classified once into **exclusively one** category tested in this exact precedence order (`op/sql/30_install_engine.sql` in `capture_identities`):

1. **`UNCLASSIFIED_PARTY` (`X_`, reason `MISSING_MASTER`)**: No row exists in `op.tiers` (`n_master = 0`) — e.g., a `w_tiers` structure node without a `tiers` master row, or a deleted party found only in reference columns.
2. **`PORTFOLIO` (`P_`)**: `tiers.flag_portefeuille = 'O'` AND has at least one `op.structure` node on screen `ecran = 'w_tiers'` (regardless of `structure.structure` classification).
3. **`ENTITY` (`E_`)**: `tiers.flag_portefeuille = 'N'` AND has at least one `op.structure` node with `ecran = 'w_tiers'` AND `structure = 'Entite'`. (**Entity Precedence**: if a party with `flag_portefeuille = 'N'` has both an `Entite/w_tiers` node and another `w_tiers` node, `ENTITY` wins across all party references and nodes; flagged with `entity_overlap = 'Y'`).
4. **`COUNTERPARTY` (`T_`)**: `tiers.flag_portefeuille = 'N'` AND either:
 - Has a `w_tiers` node with a non-NULL classification other than `'Entite'` (e.g., `'Compte'`, `'Tiers'`, `'TiersSyral'`), OR
 - Has **no** `op.structure` node on any screen at all (`party_node = 0 AND other_screen_node = 0` — an archived counterparty removed from the structure tree).
5. **`UNCLASSIFIED_PARTY` (`X_`)**: Any other party, assigned one of the remaining 4 `x_reason` codes:
 - `NO_STRUCTURE`: Has no structure node at all, and `flag_portefeuille <> 'N'` (e.g., `flag_portefeuille = 'O'` with no `w_tiers` node).
 - `NO_PARTY_SCREEN`: Has `op.structure` nodes, but none on `ecran = 'w_tiers'` (only on other screens or folder rows).
 - `UNKNOWN_FLAG`: `tiers.flag_portefeuille` is neither `'O'` nor `'N'` (NULL, invalid value, or conflicting across duplicate `tiers` rows).
 - `UNKNOWN_CLASSIFICATION`: `flag_portefeuille = 'N'` and has `w_tiers` node(s), but `structure.structure` is NULL on all of them.

### 2.3 Reference Harvesting (`harvest_references`)

Before classifying identities, the engine scans every `CODE,PARTY` and `CODE,BANK_ACCOUNT` column where `harvest = 'Y'` (default unless `[no-harvest]` is specified):
- Any non-blank value (up to the length of `tiers.code` or `compte_banque.code`) in a `VARCHAR2`/`NVARCHAR2` column that is not in the master table, not on the domain's structure screen (`w_tiers` or `w_compte_banque`), and not already in `identity_inventory`, `confirmed_identity`, or `code_map.new_code` is captured into `anon_meta.reference_harvest`.
- It is then added to `identity_plan` with `membership = 'REFERENCE_ONLY'` (classified as `UNCLASSIFIED_PARTY` / `MISSING_MASTER` for `PARTY`, or `BANK_ACCOUNT` for `ACCOUNT`) and receives a regular replacement (`X_...` or `CB_...`).

### 2.4 Translation Allocation & Stability

- **Deterministic Sequential Numbering**: New codes are allocated per category after the highest existing number in `anon_meta.code_map`, ordered by `NLSSORT(old_code, 'NLS_SORT=BINARY')`:
 - `prefix || LPAD(TO_CHAR(v_base + rn), 7, '0')`
- **Immutable Capture (`identity_inventory` & `code_map`)**:
 - Once an identity is captured by an `EXECUTE` run in `anon_meta.identity_inventory` and `anon_meta.code_map`, its category and `new_code` are **reused** on subsequent runs and never regenerated.
 - Resumed runs reverse-resolve already-renamed master/node values through their domain's mapping (`pmap` / `amap`) so interrupted runs are idempotent.

---

## 3. Anonymization Rules & Column Options

### 3.1 The Four Column Rules (`anon_inventory.rule`)

| Rule | Allowed `category` Values | Engine Behavior (`30_install_engine.sql`) |
|---|---|---|
| **`CODE`** | `PARTY`<br>`BANK_ACCOUNT`<br>`MIXED`<br>`NODE_ROLE` | Replaces original identifiers with their typed replacement from `anon_meta.code_lookup` or `anon_meta.node_lookup`:<br>• `PARTY`: Looks up `domain = 'PARTY'` (`E_`, `P_`, `T_`, `X_`).<br>• `BANK_ACCOUNT`: Looks up `domain = 'ACCOUNT'` (`CB_`).<br>• `MIXED`: Looks up `domain = 'MIXED'` (identities existing in only ONE domain). If a text exists as both a party AND an account (`domain = 'AMBIGUOUS'`), resolves via `[group: <col>]` if declared, or leaves unchanged and logs `REVIEW`.<br>• `NODE_ROLE`: Restricted to `structure.code` and `structure.pere`. |

| **`NULL_OUT`** | `NONE` | Always applied (cannot be disabled by `.ini` switches). Groups all `NULL_OUT` columns per table into a single `UPDATE`:<br>• Nullable columns are set to `NULL` (`WHERE col IS NOT NULL`).<br>• `NOT NULL` character columns (or columns raising `ORA-01407` at runtime) are overwritten with `SUBSTR('ANONYMIZED', 1, char_length)`.<br>• `NOT NULL` non-character columns fail preflight (`ORA-20011` / `ORA-20017`). |
| **`DESCRIPTION`** | `PARTY`<br>`BANK_ACCOUNT`<br>`NODE_ROLE`<br>`ENTITY`, `PORTFOLIO`, `COUNTERPARTY`, `UNCLASSIFIED_PARTY` | Overwrites the display label (`tiers.description`, `compte_banque.description`, `structure.description`) with the owning identity's `new_code` via `anon_meta.owner_key` (`key_code = t.code`), **even if the description was previously NULL** and **even if identifier renaming (`id_on`) is switched off**. |
| **`SELF_CODE`** | `PARTY`<br>`BANK_ACCOUNT`<br>`NODE_ROLE`<br>`ENTITY`, `PORTFOLIO`, `COUNTERPARTY`, `UNCLASSIFIED_PARTY` | Overwrites personal attributes and addresses (`tiers.adresse1..5`, `telephone`, `fax`, `email_adress`, `nom_pp`, `prenom_pp`, `groupe_1..3`, etc.) with the owning identity's `new_code` via `anon_meta.owner_key` **only where the column is currently `NOT NULL`**. Empty (`NULL`) fields are strictly preserved (`CASE WHEN t.col IS NOT NULL THEN s.new_code END`), verified against `anon_meta.field_baseline`. |

### 3.2 Special `STRUCTURE` Tree Handling (`NODE_ROLE`)

`op.structure` holds party nodes, bank-account nodes, other screens, and folder rows (where `ecran IS NULL`) across multiple trees (`structure.structure`):
1. **`structure.code`**:
 - Rows with `ecran = 'w_compte_banque'` take their `ACCOUNT` translation (`CB_`).
 - Rows with `ecran = 'w_tiers'` take their `PARTY` translation (`E_`, `P_`, `T_`, `X_`).
 - Folder rows (`ecran IS NULL`) in trees listed by `[folders: Entite Compte Tiers Compta Compta_Ato]` whose `code` matches a known client identity take that identity's translation (`PARTY` first, else `ACCOUNT`).
 - Nodes on any other screen (`ecran NOT IN ('w_tiers', 'w_compte_banque')`) or folder rows in unlisted trees keep their original `code` by design.
2. **`structure.pere`**:
 - Looked up via `anon_meta.node_lookup` keyed by `(NVL(structure, CHR(1)), old_code)` so every child's `pere` takes **exactly what its parent node in the same tree became**.
 - If a `pere` points to a code that has no node in the child's tree, it falls back to `MIXED` lookup (translated if unambiguous, left as `REVIEW` if ambiguous between party and account).
3. **`structure.description`**:
 - Account nodes (`w_compte_banque`), party nodes (`w_tiers`), and client-named folder rows in `[folders: ...]` receive their owner's replacement (`DESCRIPTION` rule).
 - All other folder rows (`ecran IS NULL` not matching a client code in a folder tree) have their `description` masked with `'ANONYMIZED'` (since `structure.description` is `NOT NULL`) during the `NULL_OUT` phase (`apply_folder_text`).

### 3.3 Bracketed Column Options (`notes` field in CSV)

Parsed and validated by `op/sql/21_validate_inventory.sql`:
- **`[no-harvest]`**: Valid on `CODE,PARTY` and `CODE,BANK_ACCOUNT`. Prevents `harvest_references` from treating unmatched values in this column as deleted master codes (used on columns like `compte_banque.code_bban`, `histo_operation.tiers_iban_compte`, `echelle_condition.code`).
- **`[only-where: <col> in <table>.<col> where <col> = <value>]`**: Valid on `CODE` columns (except `STRUCTURE`). Restricts harvesting, updating, and verification to rows matching the correlated `EXISTS` subquery (e.g., `param_fiche_val_detail.code` restricted to `[only-where: code_tableau in param_fiche_en_valeur.code where type = FicValComp]`).
- **`[group: <col>]`**: Valid on `CODE,MIXED` columns (e.g., `ventiler_compte.valeur_1..4` with `[group: code]`). Resolves ambiguous values (codes that exist as both a party and a bank account) by inspecting the domain (`VALUE_P` vs `VALUE_A`) of other values sharing the same `<col>` group.
- **`[folders: <tree> <tree> ...]`**: Valid only on `structure.code`. Lists the structure trees whose `ecran IS NULL` folder rows may be named after clients (`[folders: Entite Compte Tiers Compta Compta_Ato]`).

---

## 4. Configuration Switches (`config/anonymization.ini`)

There are **5 categories × 3 independent operation switches = 15 switches**, all defaulting to `y`:

| Category | Identifier Rename (`CODE`) | Label Masking (`DESCRIPTION`) | Attribute/Address Masking (`SELF_CODE`) |
|---|---|---|---|
| `ENTITY` (`E_`) | `ANONYMIZE_ENTITY=y` | `ANONYMIZE_ENTITY_DESCRIPTION=y` | `ANONYMIZE_ENTITY_ATTRIBUTES=y` |
| `PORTFOLIO` (`P_`) | `ANONYMIZE_PORTFOLIO=y` | `ANONYMIZE_PORTFOLIO_DESCRIPTION=y` | `ANONYMIZE_PORTFOLIO_ATTRIBUTES=y` |
| `COUNTERPARTY` (`T_`) | `ANONYMIZE_COUNTERPARTY=y` | `ANONYMIZE_COUNTERPARTY_DESCRIPTION=y` | `ANONYMIZE_COUNTERPARTY_ATTRIBUTES=y` |
| `UNCLASSIFIED_PARTY` (`X_`) | `ANONYMIZE_UNCLASSIFIED_PARTY=y` | `ANONYMIZE_UNCLASSIFIED_PARTY_DESCRIPTION=y` | `ANONYMIZE_UNCLASSIFIED_PARTY_ATTRIBUTES=y` |
| `BANK_ACCOUNT` (`CB_`) | `ANONYMIZE_BANK_ACCOUNT=y` | `ANONYMIZE_BANK_ACCOUNT_DESCRIPTION=y` | `ANONYMIZE_BANK_ACCOUNT_ATTRIBUTES=y` |

Additional settings:
- `APPROVE_STRUCTURE_ONLY_ACCOUNTS=y`: Allows `w_compte_banque` nodes without a `compte_banque` row to be anonymized as `CB_`. If `n` and such nodes exist, preflight refuses the run.
- `PARALLEL_DEGREE=4`: Adds `/*+ PARALLEL(n) */` hint to `UPDATE` statements on tables with $\ge 100,000$ rows (or missing optimizer stats).
- `FAIL_ON_MISSING_OBJECT=n`: When `n`, tables/columns absent from the database are logged `SKIPPED`; when `y`, preflight refuses the run (`ORA-20012`).
- `CUSTOM_INVENTORY=inventory_op_custom.csv`: Site-specific CSV merged after `inventory_op.csv`.

**Key Switch Semantics**:
- The 3 switches per category are **completely independent**: if `ANONYMIZE_ENTITY=n` and `ANONYMIZE_ENTITY_DESCRIPTION=y`, entity codes are kept unchanged across all tables, but `tiers.description` and `structure.description` for entities are still masked with their planned `E_...` replacement (never with their raw code).
- `code_map.id_applied` is set to `'Y'` **only** when a completed `EXECUTE` run actually applied identifier renaming (`id_on = 'Y' OR seen_renamed = 'Y'`), preventing downstream EPF from renaming codes that OP kept in clear.

---

## 5. Execution Lifecycle, Metadata Schema & EPF Cascade Bridge

### 5.1 Execution Order
1. **Metadata Setup (`10_create_metadata_schema.sql` as `SYS`)**: Idempotently creates/migrates user `ANON_META`, tables (`code_map`, `anon_inventory`, `anon_run`, `anon_step_log`, `verify_result`, `anon_progress`, `anon_check`, `identity_inventory`, `confirmed_identity`, `identity_plan`, `code_lookup`, `owner_key`, `anon_run_setting`, `field_baseline`, `verify_key`, `unclassified_reason`, `reference_harvest`, `node_lookup`), and creates the `ATRACE` compatibility view. Truncates `anon_meta.anon_inventory`.
2. **Engine Installation & Inventory Load (`30_install_engine.sql`, `inventory.sql`, `21_validate_inventory.sql` as `OP`)**: Compiles `op.anon_engine`, loads `BASE` and `CUSTOM` CSV rows, validates rules/categories and bracketed options.
3. **Preflight (`op.anon_engine.preflight`)**:
 - Checks every inventory column against `all_tab_columns` for existence, data type (`VARCHAR2`/`CHAR`/`NVARCHAR2`/`NCHAR`), column width ($\ge 9$ for `PARTY`, $\ge 10$ for `BANK_ACCOUNT`/`MIXED`/`NODE_ROLE`), and `[only-where: ...]` validity.
 - Runs `harvest_references`, `capture_identities`, `adopt_existing_maps`, `apply_switches`, `allocate_maps`, `validate_plan`, and `report_plan`.
 - Records 8 preflight checks in `anon_meta.anon_check`. Refuses to start (`STATUS = 'REFUSED'`) if any required check fails.
4. **Mapping & Lookup Generation (`op.anon_engine.generate_code_map`)**:
- In `EXECUTE` mode, persists new identities to `anon_meta.identity_inventory` and new translations to `anon_meta.code_map`.
 - Builds `anon_meta.code_lookup`, `anon_meta.node_lookup`, and `anon_meta.owner_key`.
5. **Inventory Application (`op.anon_engine.apply_inventory`)**:
 - Disables all OP triggers (`set_triggers(FALSE)`).
 - **Phase 1 — `NULL_OUT`**: One `UPDATE` per table across all `NULL_OUT` columns, plus `apply_folder_text` on `structure.description`.
 - **Phase 2 — `CODE`**: Column by column via `apply_code`, updating `code_map.id_applied = 'Y'` afterwards.
 - **Phase 3 — `DESCRIPTION` & `SELF_CODE`**: Captures NULL baseline into `field_baseline`, then runs `MERGE` per `(table, category, rule)` via `owner_key`.
 - Re-enables all OP triggers (`set_triggers(TRUE)`), even on error or `Ctrl+C` stop (`ORA-20018`).

### 5.2 The EPF Compatibility Bridge (`atrace.ref_tables_modif`)

`10_create_metadata_schema.sql` creates user `ATRACE` and compiles the view:
```sql
CREATE OR REPLACE VIEW atrace.ref_tables_modif AS
SELECT CASE i.domain WHEN 'ACCOUNT' THEN 'compte_banque' ELSE 'tiers' END AS table_name,
 'code' AS field_name,
 c.old_code AS old_value,
 c.new_code AS new_value
 FROM anon_meta.identity_inventory i
 JOIN anon_meta.code_map c
 ON c.category = i.map_category
 AND c.old_code = i.old_code
 WHERE c.id_applied = 'Y';
```
- **Native v4 Cascade vs Compatibility View**: The compatibility view maps all `PARTY` categories (`ENTITY`, `PORTFOLIO`, `COUNTERPARTY`, `UNCLASSIFIED_PARTY`) to `table_name = 'tiers'` and `ACCOUNT` to `table_name = 'compte_banque'`, guaranteeing 1 row per `(table_name, old_value)` where `id_applied = 'Y'`. However, for the v4 EPF rework, reading `anon_meta.code_map` and `anon_meta.identity_inventory` (or `anon_meta.code_lookup`) directly preserves exact categories and domain typing.

---

## 6. Verification Architecture (`op/verify/verify_op_coverage.sql`)

The verifier is **independent of the engine's category assumptions** (it checks every `CODE` column against `anon_meta.verify_key`, which contains original and replacement codes of **both** domains):
- **Part 1 — Identities**: Verifies every active identity has a translation of its own domain, and all `tiers.code`, `compte_banque.code`, `w_tiers`, and `w_compte_banque` nodes carry their translation. Checks for classification drift (`REVIEW`).
- **Part 2 — Residual Identifiers (Primary Test)**: For every `CODE` column, joins against `verify_key` in a single pass and checks:
 - `v_on`: Original values of the column's own domain still present (`FAIL`).
 - `v_other`: Original values of the **other** domain still present (`FAIL` — catches misclassified columns).
 - `v_wrong`: Replacement values of the **wrong** domain present (`FAIL` — e.g. `CB_` in a `PARTY` column or `E_`/`T_` in a `BANK_ACCOUNT` column).
 - `v_stray`: Replacements not belonging to any identity in the plan (`FAIL`).
 - `v_ambig`: Values in `MIXED` columns that are both a party and an account and were left unchanged (`REVIEW`).
 - `v_off`: Originals kept because their category switch was `n` (`DISABLED`).
 - `v_unknown`: Non-null values not in `verify_key` (`WARN` — informational summary).
- **Part 3 — Free Text & PII (`NULL_OUT`)**: Verifies all `NULL_OUT` columns are `NULL` or equal to `'ANONYMIZED'` (truncated to column width), plus `structure.description` on non-client folder rows.
- **Part 4 — Labels & Attributes (`DESCRIPTION` & `SELF_CODE`)**: Verifies labels/attributes equal `owner_key.new_code` and checks `field_baseline` to prove **zero empty `SELF_CODE` fields were filled in**.
- **Part 5 — Mapping Integrity**: Verifies `new_code` uniqueness, zero overlap between `new_code` and `old_code`, regex format `^(E|P|T|X|CB)_[0-9]{7}$`, and zero duplicates in `atrace.ref_tables_modif`.
- **Part 6 — Protections Switched Off**: Lists any switch set to `n` (`INCOMPLETE` verdict, exit code 4).
- **Part 7 — Prefix Conformance**: Informational percentage of `E_`/`P_`/`T_`/`X_`/`CB_` prefixes on core tables using `ESCAPE '\'`.

---

## 7. OP v4 Coverage Inventory Summary & Known OP Gaps Relevant to EPF

### 7.1 Active Inventory Breakdown (`inventory_op.csv` + `inventory_op_custom.csv`)

| Section | Scope | Active Columns | Rules Used |
|---|---|---:|---|
| **Section 1** | Core Reference Tables (`structure`, `tiers`, `compte_banque`) | 16 | `CODE` (`NODE_ROLE`, `PARTY`, `BANK_ACCOUNT`) |
| **Section 2** | Parameter & Configuration Tables (`compte_regle*`, `param_*`, `ventiler_*`, `val_*`, etc.) | 124 | `CODE` (`PARTY`, `BANK_ACCOUNT`, `MIXED`) |
| **Section 3** | History Tables (`histo_operation`, `histo_reglement`, `histo_flux`, `histo_compta`, etc.) | 87 | `CODE` (`PARTY`, `BANK_ACCOUNT`, `MIXED`) |
| **Section 4** | Import / Staging Tables (`import_evenement`, `import_operation`) | 32 | `CODE` (`PARTY`, `BANK_ACCOUNT`, `MIXED`) |
| **Section 5** | ZBA (Zero Balance Account) Tables (`zba_*`) | 14 | `CODE` (`PARTY`, `BANK_ACCOUNT`) |
| **Section 6** | KTP Extension Tables (`charge_*`, `mpm_file_bkd`, `val_*`) | 29 | `CODE` (`PARTY`, `BANK_ACCOUNT`) |
| **Section 7** | CTI Tables (`cm_*`, `dm_*`, `tp_*`) | 155 | `CODE` (`PARTY`, `BANK_ACCOUNT`, `MIXED`) |
| **Section 8** | Free Text & PII (`histo_*`, `import_*`, `utilisateur`, `cm_*`, `tp_*`, `uaa_users`) | 95 | `NULL_OUT` (`NONE`) |
| **Section 9** | Description Labels (`structure`, `tiers`, `compte_banque`) | 3 | `DESCRIPTION` (`NODE_ROLE`, `PARTY`, `BANK_ACCOUNT`) |
| **Section 10** | Address Lines (`tiers.adresse1..5`) | 5 | `SELF_CODE` (`PARTY`) |
| **Section 11 (`CUSTOM`)** | Personal & Grouping Attributes (`tiers.telephone`, `fax`, `email_adress`, `nom_pp`, `prenom_pp`, `groupe_1..3`, `dpt_naissance`, `sector`, `seniority`, `telex`, `type_interne`; `compte_banque.groupe_1..3`) | 16 | `SELF_CODE` (`PARTY`, `BANK_ACCOUNT`) |
| **Total Active** | **167 distinct tables/views** | **576 active** (+ 3 commented width-1 in base, 1 in custom) | **457 `CODE`, 95 `NULL_OUT`, 3 `DESCRIPTION`, 21 `SELF_CODE`** |

### 7.2 Known Uncovered / Commented Items in OP v4 (Historically Handled by EPF Phase 9)

The following OP columns are explicitly documented in `config/inventory_op_custom.csv` (lines 146–175) and `unofficial docs/12_epf_plan.md` as **not yet active in OP v4** because they require new rules (`COMPOSITE` and `DERIVE`):
1. **BIC Components on `op.tiers`** (require `COMPOSITE` rule mapped consistently with EPF BICs):
 - `tiers.bank_code` (`BIC_BANK`, 4 chars)
 - `tiers.iso_country_code` (`BIC_COUNTRY`, 2 chars)
 - `tiers.location_code` (`BIC_LOCATION`, 2 chars)
 - `tiers.branch_code` (`BIC_BRANCH`, 3 chars — `'XXX'` head-office preserved)
2. **Account Numbers & Keys on `op.compte_banque`** (require `DERIVE` format-valid rule):
 - `compte_banque.code_bban` (currently `CODE,BANK_ACCOUNT [no-harvest]`, which is a `NOOP` because 23-char BBAN strings never match `compte_banque.code`)
 - `compte_banque.numero_banque`
 - `compte_banque.numero_guichet`
 - `compte_banque.numero_compte`
 - `compte_banque.numero_cle`
 - `compte_banque.cle_iban`
 - `compte_banque.swift_tag25` (`NULL_OUT,NONE`)
 