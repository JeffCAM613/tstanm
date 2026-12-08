# Step 2: Legacy EPF Anonymization (`tstanm\Anonymization_EPF` & `tstanm\Anonymization_OP`) — Rules, Architecture & Coverage Reference

**Version Reviewed**: Legacy v3 EPF Anonymization (`tstanm/Anonymization_EPF/sql/` + full ITR2 reference in `KTP-ktp-paymentfactory/Data Anonymization/delivery_v3.0_KTP680/Anonymization_EPF/sql/anonymize_epf_itr2.sql`) and Legacy v3 OP Anonymization (`tstanm/Anonymization_OP/sql/`). 
**Purpose**: Exhaustive documentation of how the legacy EPF (`OPPAYMENTS`) anonymization pipeline works, how it cascades from `Anonymization_OP`, every phase and rule it executes, its complete table/column coverage, and its architectural/implementation defects.

---

## 1. Relationship Between `Anonymization_OP` and `Anonymization_EPF`

### 1.1 How `Anonymization_OP` (v3) Produces the Mapping Table
In `tstanm/Anonymization_OP/sql/start_anonymous_v3.sql` and `06_op_setbased_anonym.sql`:
1. `start_anonymous_v3.sql` drops and recreates user `ATRACE` and table `atrace.ref_tables_modif(table_name VARCHAR2(80), field_name VARCHAR2(40), old_value VARCHAR2(80), new_value VARCHAR2(80))`.
2. `06_op_setbased_anonym.sql` creates `atrace.op_code_mapping(entity_type, old_code, new_code)` and generates random 7-digit replacements (`DBMS_RANDOM.RANDOM`) for four narrower source queries:
 - `ENTITE` (`E_`): `s.structure = 'Entite' AND s.ecran = 'w_tiers' AND t.flag_portefeuille = 'N'`
 - `PORTEFEUILLE` (`P_`): `s.structure = 'Entite' AND s.ecran = 'w_tiers' AND t.flag_portefeuille = 'O'`
 - `TIERS` (`T_`): `s.structure = 'Compte' AND s.ecran = 'w_tiers'` *(Note: missed `Tiers`, `TiersSyral`, and structureless parties!)*
 - `COMPTE` (`CB_`): `SELECT code FROM op.compte_banque`
3. In Phase 4 of `06_op_setbased_anonym.sql`, `op_code_mapping` is copied into `atrace.ref_tables_modif`:
 - `ENTITE`, `PORTEFEUILLE`, and `TIERS` are all collapsed into `table_name = 'tiers'`, `field_name = 'code'`.
 - `COMPTE` is written as `table_name = 'compte_banque'`, `field_name = 'code'`.
 - Note: The `WHERE NOT EXISTS (SELECT 1 FROM atrace.ref_tables_modif r WHERE r.old_value = m.old_code AND r.field_name = 'code')` predicate in v3 OP meant that if the same `old_code` existed as both a party (`tiers`) and a bank account (`compte_banque`), the bank account mapping was silently dropped from `ref_tables_modif`! (Fixed in OP v4's `atrace.ref_tables_modif` view which partitions by `i.domain`).

### 1.2 How `Anonymization_EPF` Consumes `atrace.ref_tables_modif`
`Anonymization_EPF` requires `atrace.ref_tables_modif` to be populated before EPF starts. It uses correlated scalar subqueries:
- For Party/Portfolio codes: `WHERE a.table_name = 'tiers' AND a.field_name = 'code' AND a.old_value = <col>`
- For Bank Account codes: `WHERE a.table_name = 'compte_banque' AND a.field_name = 'code' AND a.old_value = <col>`

---

## 2. Legacy EPF Pipeline Architecture (`start_anonymous_epf.sql`)

The orchestrator `tstanm/Anonymization_EPF/sql/start_anonymous_epf.sql` runs **8 sequential phases (Phases A–H)** with `WHENEVER SQLERROR CONTINUE` globally enabled:

| Phase | Script | Connected As | Purpose |
|---|---|---|---|
| **Phase A** | Inline in `start_anonymous_epf.sql` | `SYS AS SYSDBA` | Creates `atrace.ref_tables_modif_epf`, `atrace.epf_anonymization_map`, `oppayments.epf_anon_log`, `atrace.log_anon_entry`, random BIC functions, 5 temp performance indexes on `oppayments`, grants, and **A9 Orphan Code Synthesis** into `atrace.ref_tables_modif`. |
| **Phase B** | `sql/anonymize_epf_itr1.sql` | `OPPAYMENTS` | **ITR1**: Code cascade from `atrace.ref_tables_modif` into `payment`, `bulk_payment`, `admin_template`, `meta_condition`, plus `NULL` cleanup of `file_integration` and `import_audit_*`. |
| **Phase C** | `sql/bic/1..5` | `OPPAYMENTS` | **BIC & Amounts**: Component-level BIC anonymization (`BANK_CODE`, `COUNTRY_CODE`, `LOCATION_CODE`, `BRANCH_CODE`) via `atrace.epf_anonymization_map` and payment amount perturbation (`5_Anonymize_payment_amounts.sql`). |
| **Phase D** | `sql/anonymize_epf_itr2.sql` | `OPPAYMENTS` | **ITR2**: Independent EPF anonymization (`admin_user` mapping to `USR_`, user cascades across 19 tables, free-text fields, addresses, SWIFT components on `payment`, SIRET, clearing codes, `invoice`, `transmission_contract`). *(Truncated after Step 2 in `tstanm/Anonymization_EPF/sql/anonymize_epf_itr2.sql`; full 20 steps present in `delivery_v3.0_KTP680`)*. |
| **Phase E** | `sql/anonymize_epf_phase7_refdata.sql` | `OPPAYMENTS` | **Phase 7**: Independent anonymization of `oppayments.ref_tiers` and `oppayments.ref_bank_branche`. |
| **Phase F** | `sql/anonymize_epf_phase8_swift_audit.sql` | `OPPAYMENTS` | **Phase 8**: SWIFT tag `83J` company names in `confirmation_exchange_details`/`info` and IP addresses in `oppayments.audit_trail`. |
| **Phase G** | `sql/anonymize_epf_phase9_op_bic_bban.sql` | `SYS AS SYSDBA` | **Phase 9**: Cross-schema writes to `op.tiers` (BIC components) and `op.compte_banque` (BBAN and account number fields). |
| **Phase H** | Inline in `start_anonymous_epf.sql` | `OPPAYMENTS` | **Password Reset & Hashcodes**: Resets `admin_user.password` to `'EPF'` via `epf_utils.BCRYPT_ENCRYPT('EPF')`, unlocks accounts, recalculates `admin_user.hashcode` via `epf_utils.GetDataHashCode`, and drops temp indexes. |

---

## 3. Detailed Rules by Phase

### 3.1 Phase A: Infrastructure & Orphan Code Synthesis (`start_anonymous_epf.sql`)
- **Mapping & Log Tables Created**:
 - `atrace.ref_tables_modif_epf(table_name, field_name, old_value, new_value)` — stores `admin_user` `CODE` mappings (`old_code -> USR_0000001`) and audit records of cascaded tables.
 - `atrace.epf_anonymization_map(id, component_type, original_value, anonymized_value, created_at)` with `UNIQUE(component_type, original_value)` — stores 4 BIC component types: `BANK_CODE` (4 alpha), `COUNTRY_CODE` (2 alpha), `LOCATION_CODE` (2 alphanum), `BRANCH_CODE` (3 alphanum).
 - `oppayments.epf_anon_log` — autonomous-transaction step logging table.
- **Step A9 — Orphan Code Synthesis**:
 - Scans `oppayments.payment` for `entity_code`, `entity_account_code`, and `beneficiary_code` values that do not start with `E_`/`P_`/`T_`/`CB_` and do not exist in `atrace.ref_tables_modif`.
 - Synthesizes new sequential mappings (`v_prefix || LPAD(v_next_seq, 4, '0')` — note 4-digit padding instead of 7-digit!) and **inserts them directly into `atrace.ref_tables_modif`**.
 - *Note*: In OP v4, `atrace.ref_tables_modif` is a read-only `VIEW` over `anon_meta.identity_inventory` + `anon_meta.code_map`, so Phase A9's `INSERT INTO atrace.ref_tables_modif` will fail with `ORA-01779` / `ORA-01732` against OP v4!

### 3.2 Phase B: Code Cascade from OP (`anonymize_epf_itr1.sql`)
Disables all enabled triggers on `OPPAYMENTS`, executes Steps 1–5, and re-enables triggers in Step 6:
1. **Step 1 — `oppayments.payment` (9 code columns in 1 batched `UPDATE`)**:
 - Mapped from `atrace.ref_tables_modif` where `table_name = 'tiers' AND field_name = 'code'`:
 - `entity_code`, `beneficiary_code`, `portfolio_code`, `final_corresp_code`, `interm_corresp_code`, `subsidiary_code`
 - Mapped from `atrace.ref_tables_modif` where `table_name = 'compte_banque' AND field_name = 'code'`:
 - `benef_account_code`, `entity_account_code`, `subsidiary_account_code`
2. **Step 2 — `oppayments.bulk_payment` (4 code columns in 1 batched `UPDATE`)**:
 - Mapped from `tiers.code`: `entity_code`, `entity_bank_code`, `portfolio_code`
 - Mapped from `compte_banque.code`: `entity_account_code`
3. **Step 2B — `oppayments.bulk_payment.portfolio_code` Orphan Fix**:
 - Any non-null `portfolio_code` still not starting with `P_%` and not in `ref_tables_modif` is updated to `'P_' || portfolio_code || '_ORPHAN'` *(Warning: leaks the original portfolio code inside the replacement string!)*.
4. **Step 3 — `oppayments.admin_template` (9 code columns in 1 batched `UPDATE`)**:
- Same 6 party columns (`entity_code`, `beneficiary_code`, `portfolio_code`, `final_corresp_code`, `interm_corresp_code`, `subsidiary_code`) from `tiers.code` and 3 account columns (`benef_account_code`, `entity_account_code`, `subsidiary_account_code`) from `compte_banque.code` as `payment`.
5. **Step 4 — `oppayments.meta_condition` (comma-separated quoted code lists in workflow rules)**:
 - Uses `CROSS JOIN LATERAL` with `REGEXP_SUBSTR` to split comma-separated quoted lists (e.g., `'CODE1','CODE2'`), strips quotes/spaces/trailing dots, maps each token via `atrace.ref_tables_modif`, and reassembles with `LISTAGG('''' || new_code || '''', ',') WITHIN GROUP (ORDER BY idx)`:
 - `WHERE meta_column = 'ENTITY_CODE'` -> mapped via `tiers.code`
 - `WHERE meta_column = 'BENEFICIARY_CODE'` -> mapped via `tiers.code`
 - `WHERE meta_column = 'ENTITY_ACCOUNT_CODE'` -> mapped via `compte_banque.code`
 - `WHERE meta_column = 'BENEF_ACCOUNT_CODE'` -> mapped via `compte_banque.code`
6. **Step 5 — Sensitive File & Import Audit Cleanup (`NULL_OUT`)**:
 - `oppayments.file_integration.file_content = NULL` (CLOB)
 - `oppayments.file_integration.content_to_sign = NULL` (CLOB)
 - `oppayments.import_audit_error.message = NULL`
 - `oppayments.import_audit_messages.message = NULL`

### 3.3 Phase C: BIC/SWIFT Component Anonymization & Payment Amounts (`sql/bic/1..5`)
Decomposes 8- or 11-character BIC codes (`BANK[4] + COUNTRY[2] + LOCATION[2] + BRANCH[3]`) and SWIFT tag `22C` common references (`BANK1[1..4] + LOC1[5..6] + RATE[7..10] + BANK2[11..14] + LOC2[15..16]`) into components stored in `atrace.epf_anonymization_map`:

1. **`1_Anonymize_Bank_Codes.sql` (`component_type = 'BANK_CODE'`, 4 uppercase letters `[A-Z]{4}`)**:
 - Extracts distinct 4-char bank codes and updates in place across:
 - `bulk_payment_additional_info.value` where `key IN ('87A', 'BIC', '82A')` (pos 1–4) and `key = '22C'` (pos 1–4 and 11–14)
 - `transmission_contract_attv.value` where `transmission_contract_att_id = 1 AND value LIKE '%o=%,o=swift%'` (4 chars after `'o='`)
 - `confirmation_exchange_details.value_sender` & `value_reciver` where `key_sender`/`key_reciver` in `('87A', 'BIC', '82A')` (pos 1–4) or `'22C'` (pos 1–4 and 11–14)
 - `confirmation_exchange_info.value` where `key IN ('87A', 'BIC', '82A')` (pos 1–4) or `key = '22C'` (pos 1–4 and 11–14)
 - `payment.benef_swift_bank_code` (whole 4-char column)
2. **`2_Anonymize_Country_Codes.sql` (`component_type = 'COUNTRY_CODE'`, 2 uppercase letters `[A-Z]{2}`)**:
 - Extracts distinct 2-char country codes and updates in place across:
 - `bulk_payment_additional_info.value` where `key IN ('87A', 'BIC', '82A')` (pos 5–6)
 - `transmission_contract_attv.value` where `transmission_contract_att_id = 1 AND value LIKE '%o=%,o=swift%'` (pos `INSTR(value, 'o=') + 6`, len 2)
 - `payment_additional_info.value` where `key = 'CtryOfRes'` and `LENGTH(value) = 2`
 - `payment.benef_account_isocountry` (len 2)
 - `payment.benef_swift_country_code` (len 2)
 - `confirmation_exchange_details.value_sender` & `value_reciver` where `key_sender`/`key_reciver` in `('87A', 'BIC', '82A')` (pos 5–6)
 - `confirmation_exchange_info.value` where `key IN ('87A', 'BIC', '82A')` (pos 5–6)
3. **`3_Anonymize_Location_Codes.sql` (`component_type = 'LOCATION_CODE'`, 2 alphanumeric `[A-Z0-9]{2}`)**:
 - Extracts distinct 2-char location codes and updates in place across:
 - `bulk_payment_additional_info.value` where `key IN ('87A', 'BIC', '82A')` (pos 7–8) and `key = '22C'` (pos 5–6 and 15–16)
 - `transmission_contract_attv.value` where `transmission_contract_att_id = 1 AND value LIKE '%o=%,o=swift%'` (pos `INSTR(value, 'o=') + 8`, len 2)
 - `payment.benef_swift_location_code` (len 2)
 - `confirmation_exchange_details.value_sender` & `value_reciver` where `key_sender`/`key_reciver` in `('87A', 'BIC', '82A')` (pos 7–8) or `'22C'` (pos 5–6 and 15–16)
 - `confirmation_exchange_info.value` where `key IN ('87A', 'BIC', '82A')` (pos 7–8) or `key = '22C'` (pos 5–6 and 15–16)
4. **`4_Anonymize_Branch_Codes.sql` (`component_type = 'BRANCH_CODE'`, 3 alphanumeric `[A-Z0-9]{3}`, **preserving `'XXX'`**)**:
 - Extracts distinct 3-char branch codes (`!= 'XXX'`) and updates in place across:
 - `bulk_payment_additional_info.value` where `key IN ('87A', 'BIC')` and `LENGTH(value) = 11` (pos 9–11)
 - `payment.benef_swift_branch_code` (len 3, `!= 'XXX'`)
 - `confirmation_exchange_details.value_sender` & `value_reciver` where `key_sender`/`key_reciver` in `('87A', 'BIC')` and `LENGTH = 11` (pos 9–11)
 - `confirmation_exchange_info.value` where `key IN ('87A', 'BIC')` and `LENGTH(value) = 11` (pos 9–11)
5. **`5_Anonymize_payment_amounts.sql` (Payment Amount Perturbation)**:
 - Creates `temp_nominal_constraints` reading `NOMINAL_1` thresholds from `workflow -> meta_rule -> meta_condition -> meta_operator` *(Note: `5_Anonymize_payment_amounts.sql` creates this temp table but does not actually filter by it in Step 1, simply applying uniform `ROUND(p.nominal_1 * (0.5 + DBMS_RANDOM.VALUE(0, 1)), 2)`!)*.
 - Sets `payment.nominal_2 = payment.nominal_1`.
 - Recalculates `bulk_payment.total_amount = COALESCE(SUM(p.nominal_1), 0)` for all bulk payments.

### 3.4 Phase D: Independent EPF Anonymization (`anonymize_epf_itr2.sql`)
> **Critical Defect in `tstanm/Anonymization_EPF/sql/anonymize_epf_itr2.sql`**: The file in `tstanm/Anonymization_EPF/sql/` is **truncated at line 160** (right after Step 2 `admin_user`), omitting Steps 3–20! The full 20-step implementation exists in `KTP-ktp-paymentfactory/Data Anonymization/delivery_v3.0_KTP680/Anonymization_EPF/sql/anonymize_epf_itr2.sql`:

| Step | Target Table(s) | Columns & Anonymization Rule | Status in `tstanm/Anonymization_EPF` |
|---:|---|---|---|
| **0** | `user_triggers` | Disables all enabled `OPPAYMENTS` triggers | Present |
| **1** | `atrace.ref_tables_modif_epf` | Maps `admin_user.code` (`NOT LIKE 'USR_%'`) -> `'USR_' \|\| LPAD(ROW_NUMBER() OVER (ORDER BY DBMS_RANDOM.VALUE), 7, '0')` | Present |
| **2** | `oppayments.admin_user` | Updates `code = new_value`, `description = new_value`, `first_name = 'FirstName_' \|\| seq`, `last_name = 'LastName_' \|\| seq`, `addr_line1 = 'Addr1_' \|\| seq`, `addr_line2 = 'Addr2_' \|\| seq`, `post_code = 'PC_' \|\| seq`, `country = 'CT'`, `email = LOWER(new_value) \|\| '@example.com'`, `phone = 'PHONE_' \|\| seq`, `fax = 'FAX_' \|\| seq` (preserving NULLs on optional fields) | Present |
| **3** | `oppayments.approbation_group_users` | Cascades `user_id` via `ref_tables_modif_epf` (`admin_user.CODE`) | **MISSING (Truncated)** |
| **4** | `oppayments.user_setting` | Cascades `user_id` via `ref_tables_modif_epf` (`admin_user.CODE`) | **MISSING (Truncated)** |
| **5** | 15 tables (`ADMIN_PROFILE`, `ADMIN_PERIMETER`, `ADMIN_PARAMETER`, `ADMIN_USER`, `APPROBATION_GROUP`, `NOTIFICATION_LIST`, `NOTIFICATION_RULE`, `REF_BANK_ACCOUNT`, `REF_BANK_BRANCHE`, `REF_LABEL`, `REF_REGROUP_BY_LABEL`, `REF_SIGNATURE_TYPE`, `REF_TIERS`, `REF_TIME_ZONE`, `TRANSMISSION_CONTRACT`) | Cascades `user_creation` and `user_last_modif` via `ref_tables_modif_epf` (`admin_user.CODE`) | **MISSING (Truncated)** |
| **6** | `oppayments.notification_user` | Cascades `user_id` via `ref_tables_modif_epf` (`admin_user.CODE`) | **MISSING (Truncated)** |
| **7** | `oppayments.payment_audit` | Cascades `user_id` via `ref_tables_modif_epf` (`admin_user.CODE`) in batches of 500,000 rows | **MISSING (Truncated)** |
| **8** | `oppayments.payment` | Cascades `user_id` via `ref_tables_modif_epf` (`admin_user.CODE`) | **MISSING (Truncated)** |
| **9** | `oppayments.user_setting` | Cascades `entity_code`, `bank_code`, `portfolio_code` (`tiers.code`) and `account_code` (`compte_banque.code`) via `atrace.ref_tables_modif` | **MISSING (Truncated)** |
| **10** | `oppayments.payment` | Overwrites non-null free text with random numbers (`ABS(MOD(DBMS_RANDOM.RANDOM, 9999999))`): `benef_description` (`BENEF_`), `benef_address1..5` (`ADDR1_..5_`), `benef_account_description` (`ACCT_`), `payment_short_comment` (`COMMENT_`), `payment_long_comment` (`COMMENT_`) | **MISSING (Truncated)** |
| **11** | `oppayments.admin_template` | Same 9 free-text/address columns as Step 10 (`benef_description`, `benef_address1..5`, `benef_account_description`, `payment_short_comment`, `payment_long_comment`) | **MISSING (Truncated)** |
| **12** | `oppayments.payment` | Overwrites `final_corresp_description` (`FC_DESC_`), `final_corresp_address1..5` (`FC_ADDR1_..5_`), `interm_corresp_description` (`IC_DESC_`), `interm_corresp_address1..5` (`IC_ADDR1_..5_`) using `ROWNUM` | **MISSING (Truncated)** |
| **13** | `oppayments.payment` | Overwrites `benef_bank_description` (`BBANK_DESC_`), `benef_bank_address1..5` (`BBANK_ADDR1_..5_`) using `ROWNUM` | **MISSING (Truncated)** |
| **14** | `oppayments.payment` | Overwrites `bill_number` (`BILL_`), `remittance_id` (`REM_`), `referred_doc` (`DOC_`) using `ROWNUM` | **MISSING (Truncated)** |
| **15** | `oppayments.payment` | Populates `epf_anonymization_map` and updates 12 SWIFT component columns: `fc_swift_bank_code`, `fc_swift_country_code`, `fc_swift_location_code`, `fc_swift_branch_code`, `ic_swift_bank_code`, `ic_swift_country_code`, `ic_swift_location_code`, `ic_swift_branch_code`, `benef_swift_bank_code`, `benef_swift_country_code`, `benef_swift_location_code`, `benef_swift_branch_code` *(Note: uses `DBMS_RANDOM.STRING` without uniqueness check and overwrites `'XXX'` on FC/IC!)* | **MISSING (Truncated)** |
| **16** | `oppayments.payment` | Randomizes `entity_siret = LPAD(ABS(MOD(DBMS_RANDOM.RANDOM, 99999999999999)), 14, '0')` | **MISSING (Truncated)** |
| **17** | `oppayments.payment` | Randomizes `entity_clear_code`, `entity_clear_prefix` (`'ECP'`), `benef_clear_code`, `benef_clear_prefix` (`'BCP'`) | **MISSING (Truncated)** |
| **18** | `oppayments.invoice` | Overwrites `invoice_ref` (`INV_`), `invoice_description` (`INVOICE_DESC_`), and randomizes `amount` (0.5x–1.5x) | **MISSING (Truncated)** |
| **19** | `oppayments.transmission_contract` | Cascades `entity_code`, `entity_bank_code` (`tiers.code`) and `entity_account_code` (`compte_banque.code`) *(Bug: `WHERE entity_code IS NOT NULL` skips rows where only `entity_bank_code` or `entity_account_code` is populated)* | **MISSING (Truncated)** |
| **20** | `user_triggers` | Re-enables all `OPPAYMENTS` triggers *(Because this step was truncated in `tstanm/Anonymization_EPF`, triggers disabled in ITR2 Step 0 stayed disabled until Phase H!)* | **MISSING (Truncated)** |

### 3.5 Phase E: Reference Data (`anonymize_epf_phase7_refdata.sql`)
1. **`oppayments.ref_tiers`**:
 - Sets `description = 'TIER_' || ref_tiers_id`, `adresse1..3 = 'ADDR1..3_' || ref_tiers_id`, `postal_code = 'PC' || MOD(ref_tiers_id, 99999)`, `town = 'TOWN_' || ref_tiers_id`, `ctrysubdvsn = 'REG_' || ref_tiers_id`, `user_creation = 'SYSTEM'`, `user_last_modif = 'SYSTEM'`.
 - Randomizes `bank_code` (`DBMS_RANDOM.STRING('U', 4)`), `iso_country_code` (`'U', 2`), `location_code` (`'X', 2`), `branch_code` (`'X', 3`, preserving `'XXX'`). *(Bug: Does NOT use `atrace.epf_anonymization_map` and does NOT anonymize `ref_tiers.code`!)*
2. **`oppayments.ref_bank_branche`**:
 - Sets `description = 'BANK_' || ref_bank_branche_id`, `adresse1..3`, `postal_code`, `town`, `ctrysubdvsn`, `clear_code_prefix = 'CLR_' || id`, `clear_code_bank_id = 'BID_' || id`, `user_creation = 'SYSTEM'`, `user_last_modif = 'SYSTEM'`.
 - Randomizes `bank_code`, `iso_country_code`, `location_code`, `branche_code` (preserving `'XXX'`) using `DBMS_RANDOM.STRING` (not `epf_anonymization_map`!) and reconstructs `code = NVL(bank_code,'XXXX') || NVL(iso_country_code,'XX') || NVL(location_code,'XX') || NVL(branche_code,'XXX')`.

### 3.6 Phase F: SWIFT Message Fields & Audit Trail (`anonymize_epf_phase8_swift_audit.sql`)
1. **`oppayments.confirmation_exchange_details`**:
 - Sets `value_sender = '/NAME/ENTITY_' || ABS(MOD(ORA_HASH(ROWID), 9999999))` where `key_sender = '83J' AND value_sender IS NOT NULL`.
 - Sets `value_reciver = '/NAME/ENTITY_' || ABS(MOD(ORA_HASH(ROWID), 9999999))` where `key_reciver = '83J' AND value_reciver IS NOT NULL`.
2. **`oppayments.confirmation_exchange_info`**:
 - Sets `value = '/NAME/ENTITY_' || ABS(MOD(ORA_HASH(ROWID), 9999999))` where `key = '83J' AND value IS NOT NULL`.
3. **`oppayments.audit_trail`**:
 - Sets `remote_address = '192.0.2.' || (MOD(ABS(ORA_HASH(remote_address)), 254) + 1)` where `remote_address IS NOT NULL`.

### 3.7 Phase G: OP Schema BIC + BBAN Gap Fix (`anonymize_epf_phase9_op_bic_bban.sql`)
Connects as `SYS AS SYSDBA` and modifies the **OP schema**:
1. **`op.tiers`**:
 - Extends `atrace.epf_anonymization_map` with any new `bank_code`, `iso_country_code`, `location_code`, `branch_code` (`!= 'XXX'`) from `op.tiers`.
 - Updates `op.tiers.bank_code`, `iso_country_code`, `location_code`, `branch_code` (`'XXX'` preserved) `WHERE bank_code IS NOT NULL` *(Bug: skips rows where `bank_code IS NULL` but `iso_country_code`/`location_code` is populated)*.
2. **`op.compte_banque`**:
 - Updates `numero_banque`, `numero_guichet`, `numero_compte`, `numero_cle`, `code_bban`, `cle_iban`, and sets `swift_tag25 = NULL` `WHERE code_bban IS NOT NULL`.
 - **Critical `ORA_HASH` Bug**: Uses `ORA_HASH(code, 1)`, `ORA_HASH(code, 2)`, `ORA_HASH(code, 3)`, `ORA_HASH(code, 4)`, `ORA_HASH(code, 5)`. In Oracle SQL, the 2nd parameter of `ORA_HASH(expr, max_bucket, seed)` is `max_bucket`, **not** `seed`!
 - `ORA_HASH(code, 1)` returns only `0` or `1` -> `numero_banque` is always `'10000'` or `'10001'`!
 - `ORA_HASH(code, 2)` returns `0`, `1`, or `2` -> `numero_guichet` is always `'10000'`, `'10001'`, or `'10002'`!
 - `ORA_HASH(code, 3)` returns `0..3` -> `numero_compte` is always `'00000000000'`..`'00000000003'`!
 - **Predicate Bug**: `WHERE code_bban IS NOT NULL` leaves `numero_banque`, `numero_guichet`, `numero_compte`, `numero_cle`, `cle_iban`, and `swift_tag25` untouched on any row where `code_bban IS NULL`!

### 3.8 Phase H: Password Reset & Hashcode Recalculation (`start_anonymous_epf.sql`)
1. Updates `oppayments.admin_user`:
 - `password = oppayments.epf_utils.BCRYPT_ENCRYPT('EPF')`
 - `allow_to_validate = 0`, `allow_to_sign = 0`, `connexion_hit = 0`, `locked = 0`, `expired_date = SYSDATE + 365`
2. Loops over all `user_id` in `oppayments.admin_user` and updates `hashcode = oppayments.epf_utils.GetDataHashCode(user_id, 'USER_ID', 'ADMIN_USER')`.
 - *Why this is mandatory*: `epf_utils.GetDataHashCode` computes a cryptographic/checksum hash over the row's columns (`CODE`, `FIRST_NAME`, `LAST_NAME`, `PASSWORD`, etc.). When EPF anonymizes `admin_user`, login fails with a data-tampering error unless `hashcode` is recalculated after all column modifications on `ADMIN_USER` are complete.

---

## 4. Complete Table & Column Inventory of Legacy `Anonymization_EPF`

Below is the consolidated inventory of all **28 tables** (26 in `OPPAYMENTS` + 2 in `OP`) touched across all scripts of the legacy EPF anonymization (including the 18 steps truncated from `tstanm/Anonymization_EPF/sql/anonymize_epf_itr2.sql`):

| Schema | Table | Column(s) | Phase / Step | Legacy Treatment |
|---|---|---|---|---|
| `OPPAYMENTS` | `ADMIN_USER` | `code` | Phase D (ITR2 Step 1–2) | Mapped to `USR_0000001` in `ref_tables_modif_epf` |
| `OPPAYMENTS` | `ADMIN_USER` | `description`, `first_name`, `last_name`, `addr_line1`, `addr_line2`, `post_code`, `country`, `email`, `phone`, `fax` | Phase D (ITR2 Step 2) | Synthetic values derived from `USR_` sequence (`FirstName_`, `LastName_`, etc.) |
| `OPPAYMENTS` | `ADMIN_USER` | `user_creation`, `user_last_modif` | Phase D (ITR2 Step 5*) | Cascaded from `admin_user.code` (`USR_`) |
| `OPPAYMENTS` | `ADMIN_USER` | `password`, `allow_to_validate`, `allow_to_sign`, `connexion_hit`, `locked`, `expired_date`, `hashcode` | Phase H | Password `'EPF'`, unlocked, `epf_utils.GetDataHashCode` |
| `OPPAYMENTS` | `PAYMENT` | `entity_code`, `beneficiary_code`, `portfolio_code`, `final_corresp_code`, `interm_corresp_code`, `subsidiary_code` | Phase B (ITR1 Step 1) | Cascaded from `atrace.ref_tables_modif` (`tiers.code`) |
| `OPPAYMENTS` | `PAYMENT` | `benef_account_code`, `entity_account_code`, `subsidiary_account_code` | Phase B (ITR1 Step 1) | Cascaded from `atrace.ref_tables_modif` (`compte_banque.code`) |
| `OPPAYMENTS` | `PAYMENT` | `benef_account_isocountry` | Phase C (`bic/2`) | Mapped via `epf_anonymization_map` (`COUNTRY_CODE`) |
| `OPPAYMENTS` | `PAYMENT` | `benef_swift_bank_code`, `benef_swift_country_code`, `benef_swift_location_code`, `benef_swift_branch_code` | Phase C (`bic/1..4`) & Phase D (ITR2 Step 15*) | Mapped via `epf_anonymization_map` (`BANK_CODE`, `COUNTRY_CODE`, `LOCATION_CODE`, `BRANCH_CODE`) |
| `OPPAYMENTS` | `PAYMENT` | `fc_swift_bank_code`, `fc_swift_country_code`, `fc_swift_location_code`, `fc_swift_branch_code`, `ic_swift_bank_code`, `ic_swift_country_code`, `ic_swift_location_code`, `ic_swift_branch_code` | Phase D (ITR2 Step 15*) | Mapped via `epf_anonymization_map` |
| `OPPAYMENTS` | `PAYMENT` | `nominal_1`, `nominal_2` | Phase C (`bic/5`) | `nominal_1` randomized 0.5x–1.5x; `nominal_2 = nominal_1` |
| `OPPAYMENTS` | `PAYMENT` | `user_id` | Phase D (ITR2 Step 8*) | Cascaded from `admin_user.code` (`USR_`) |
| `OPPAYMENTS` | `PAYMENT` | `benef_description`, `benef_address1..5`, `benef_account_description`, `payment_short_comment`, `payment_long_comment` | Phase D (ITR2 Step 10*) | Overwritten with `'BENEF_'`/`'ADDR1..5_'`/`'ACCT_'`/`'COMMENT_'` + random number |
| `OPPAYMENTS` | `PAYMENT` | `final_corresp_description`, `final_corresp_address1..5`, `interm_corresp_description`, `interm_corresp_address1..5` | Phase D (ITR2 Step 12*) | Overwritten with `'FC_DESC_'`/`'FC_ADDR1..5_'`/`'IC_DESC_'`/`'IC_ADDR1..5_'` + `ROWNUM` |
| `OPPAYMENTS` | `PAYMENT` | `benef_bank_description`, `benef_bank_address1..5` | Phase D (ITR2 Step 13*) | Overwritten with `'BBANK_DESC_'`/`'BBANK_ADDR1..5_'` + `ROWNUM` |
| `OPPAYMENTS` | `PAYMENT` | `bill_number`, `remittance_id`, `referred_doc` | Phase D (ITR2 Step 14*) | Overwritten with `'BILL_'`/`'REM_'`/`'DOC_'` + `ROWNUM` |
| `OPPAYMENTS` | `PAYMENT` | `entity_siret` | Phase D (ITR2 Step 16*) | Random 14-digit number |
| `OPPAYMENTS` | `PAYMENT` | `entity_clear_code`, `entity_clear_prefix`, `benef_clear_code`, `benef_clear_prefix` | Phase D (ITR2 Step 17*) | Random digits / `'ECP'`, `'BCP'` |
| `OPPAYMENTS` | `PAYMENT_ADDITIONAL_INFO` | `value` (`WHERE key = 'CtryOfRes'`) | Phase C (`bic/2`) | Mapped via `epf_anonymization_map` (`COUNTRY_CODE`) |
| `OPPAYMENTS` | `BULK_PAYMENT` | `entity_code`, `entity_bank_code`, `portfolio_code` | Phase B (ITR1 Step 2 & 2B) | Cascaded from `tiers.code`; orphans set to `'P_' \|\| code \|\| '_ORPHAN'` |
| `OPPAYMENTS` | `BULK_PAYMENT` | `entity_account_code` | Phase B (ITR1 Step 2) | Cascaded from `compte_banque.code` |
| `OPPAYMENTS` | `BULK_PAYMENT` | `total_amount` | Phase C (`bic/5`) | Recalculated as `SUM(payment.nominal_1)` |
| `OPPAYMENTS` | `BULK_PAYMENT_ADDITIONAL_INFO` | `value` (`WHERE key IN ('87A', 'BIC', '82A', '22C')`) | Phase C (`bic/1..4`) | Substring BIC component replacement via `epf_anonymization_map` |
| `OPPAYMENTS` | `ADMIN_TEMPLATE` | `entity_code`, `beneficiary_code`, `portfolio_code`, `final_corresp_code`, `interm_corresp_code`, `subsidiary_code`, `benef_account_code`, `entity_account_code`, `subsidiary_account_code` | Phase B (ITR1 Step 3) | Cascaded from `tiers.code` and `compte_banque.code` |
| `OPPAYMENTS` | `ADMIN_TEMPLATE` | `benef_description`, `benef_address1..5`, `benef_account_description`, `payment_short_comment`, `payment_long_comment` | Phase D (ITR2 Step 11*) | Overwritten with `'BENEF_'`/`'ADDR1..5_'`/`'ACCT_'`/`'COMMENT_'` + random number |
| `OPPAYMENTS` | `META_CONDITION` | `value` (`WHERE meta_column IN ('ENTITY_CODE', 'BENEFICIARY_CODE', 'ENTITY_ACCOUNT_CODE', 'BENEF_ACCOUNT_CODE')`) | Phase B (ITR1 Step 4) | CSV token split, mapped via `ref_tables_modif`, reassembled |
| `OPPAYMENTS` | `FILE_INTEGRATION` | `file_content`, `content_to_sign` | Phase B (ITR1 Step 5) | Set to `NULL` |
| `OPPAYMENTS` | `IMPORT_AUDIT_ERROR` | `message` | Phase B (ITR1 Step 5) | Set to `NULL` |
| `OPPAYMENTS` | `IMPORT_AUDIT_MESSAGES` | `message` | Phase B (ITR1 Step 5) | Set to `NULL` |
| `OPPAYMENTS` | `APPROBATION_GROUP_USERS` | `user_id` | Phase D (ITR2 Step 3*) | Cascaded from `admin_user.code` (`USR_`) |
| `OPPAYMENTS` | `USER_SETTING` | `user_id`, `entity_code`, `bank_code`, `account_code`, `portfolio_code` | Phase D (ITR2 Step 4* & 9*) | `user_id` from `admin_user`; codes from `ref_tables_modif` |
| `OPPAYMENTS` | `NOTIFICATION_USER` | `user_id` | Phase D (ITR2 Step 6*) | Cascaded from `admin_user.code` (`USR_`) |
| `OPPAYMENTS` | `PAYMENT_AUDIT` | `user_id` | Phase D (ITR2 Step 7*) | Cascaded from `admin_user.code` (`USR_`) |
| `OPPAYMENTS` | `INVOICE` | `invoice_ref`, `invoice_description`, `amount` | Phase D (ITR2 Step 18*) | `'INV_' \|\| ROWNUM`, `'INVOICE_DESC_' \|\| ROWNUM`, 0.5x–1.5x |
| `OPPAYMENTS` | `TRANSMISSION_CONTRACT` | `entity_code`, `entity_bank_code`, `entity_account_code`, `user_creation`, `user_last_modif` | Phase D (ITR2 Step 5* & 19*) | Cascaded from `ref_tables_modif` and `admin_user` |
| `OPPAYMENTS` | `TRANSMISSION_CONTRACT_ATTV` | `value` (`WHERE transmission_contract_att_id = 1 AND value LIKE '%o=%,o=swift%'`) | Phase C (`bic/1..3`) | Substring BIC component replacement after `'o='` |
| `OPPAYMENTS` | `CONFIRMATION_EXCHANGE_DETAILS` | `value_sender`, `value_reciver` (`key_sender`/`key_reciver` in `87A`, `BIC`, `82A`, `22C`, `83J`) | Phase C (`bic/1..4`) & Phase F (Phase 8) | BIC components mapped (`87A`/`BIC`/`82A`/`22C`); `/NAME/ENTITY_<hash>` for `83J` |
| `OPPAYMENTS` | `CONFIRMATION_EXCHANGE_INFO` | `value` (`key` in `87A`, `BIC`, `82A`, `22C`, `83J`) | Phase C (`bic/1..4`) & Phase F (Phase 8) | BIC components mapped (`87A`/`BIC`/`82A`/`22C`); `/NAME/ENTITY_<hash>` for `83J` |
| `OPPAYMENTS` | `REF_TIERS` | `description`, `adresse1..3`, `postal_code`, `town`, `ctrysubdvsn`, `bank_code`, `iso_country_code`, `location_code`, `branch_code`, `user_creation`, `user_last_modif` | Phase E (Phase 7) & Phase D (Step 5*) | `'TIER_' \|\| id`, random BIC strings, `'SYSTEM'` |
| `OPPAYMENTS` | `REF_BANK_BRANCHE` | `code`, `description`, `adresse1..3`, `postal_code`, `town`, `ctrysubdvsn`, `bank_code`, `iso_country_code`, `location_code`, `branche_code`, `clear_code_prefix`, `clear_code_bank_id`, `user_creation`, `user_last_modif` | Phase E (Phase 7) & Phase D (Step 5*) | `'BANK_' \|\| id`, random BIC strings reconstructed into `code`, `'SYSTEM'` |
| `OPPAYMENTS` | `AUDIT_TRAIL` | `remote_address` | Phase F (Phase 8) | `'192.0.2.' \|\| (MOD(ABS(ORA_HASH(remote_address)), 254) + 1)` |
| `OPPAYMENTS` | 11 other Admin/Ref tables (`ADMIN_PROFILE`, `ADMIN_PERIMETER`, `ADMIN_PARAMETER`, `APPROBATION_GROUP`, `NOTIFICATION_LIST`, `NOTIFICATION_RULE`, `REF_BANK_ACCOUNT`, `REF_LABEL`, `REF_REGROUP_BY_LABEL`, `REF_SIGNATURE_TYPE`, `REF_TIME_ZONE`) | `user_creation`, `user_last_modif` | Phase D (ITR2 Step 5*) | Cascaded from `admin_user.code` (`USR_`) |
| `OP` | `TIERS` | `bank_code`, `iso_country_code`, `location_code`, `branch_code` | Phase G (Phase 9) | Mapped via `epf_anonymization_map` |
| `OP` | `COMPTE_BANQUE` | `numero_banque`, `numero_guichet`, `numero_compte`, `numero_cle`, `code_bban`, `cle_iban`, `swift_tag25` | Phase G (Phase 9) | `ORA_HASH` synthetic numbers (buggy 2nd arg) + `NULL` for `swift_tag25` |

*\*Steps marked with an asterisk (`*`) are in `delivery_v3.0_KTP680` ITR2 but were truncated from `tstanm/Anonymization_EPF/sql/anonymize_epf_itr2.sql`.*