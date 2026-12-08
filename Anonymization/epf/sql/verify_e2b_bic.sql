-- ============================================================================
-- Read-only verification of an E2b BIC apply, independent of EPF_E2B_BIC.
-- Usage (as SYS): @verify_e2b_bic.sql <run_id>
-- After a successful apply, every "expect 0" line is 0. Run before the apply,
-- sections 2 and 3 show the originals still present (baseline).
-- ============================================================================
SET PAGESIZE 200 LINESIZE 200 FEEDBACK OFF TRIMSPOOL ON VERIFY OFF
DEFINE run_id = &1
COL check_name FORMAT A62

PROMPT == 1. Run, triggers, open transactions ==
SELECT run_id, run_mode, status, TO_CHAR(started_at,'DD-MON HH24:MI:SS') started,
       TO_CHAR(finished_at,'HH24:MI:SS') finished
  FROM anon_meta.epf_run WHERE run_id = &run_id;
SELECT COUNT(*) disabled_or_invalid_oppayments_triggers
  FROM dba_triggers t JOIN dba_objects o
    ON o.owner = t.owner AND o.object_name = t.trigger_name AND o.object_type = 'TRIGGER'
 WHERE t.table_owner = 'OPPAYMENTS' AND (t.status <> 'ENABLED' OR o.status <> 'VALID');
SELECT COUNT(*) open_tx FROM v$transaction;

PROMPT == 2. BIC parts still holding an original (expect 0) ==
WITH m AS (SELECT component_type t, original_value o, anonymized_value a FROM anon_meta.component_map),
     ob AS (SELECT o FROM m WHERE t = 'BANK' AND o NOT IN (SELECT a FROM m WHERE t = 'BANK')),
     ol AS (SELECT o FROM m WHERE t = 'LOCATION' AND o NOT IN (SELECT a FROM m WHERE t = 'LOCATION')),
     ox AS (SELECT o FROM m WHERE t = 'BRANCH' AND o NOT IN (SELECT a FROM m WHERE t = 'BRANCH'))
SELECT 'payment bank parts (benef/fc/ic)' check_name, COUNT(*) n FROM oppayments.payment p
 WHERE p.benef_swift_bank_code IN (SELECT o FROM ob) OR p.fc_swift_bank_code IN (SELECT o FROM ob)
    OR p.ic_swift_bank_code IN (SELECT o FROM ob)
UNION ALL
SELECT 'payment location parts', COUNT(*) FROM oppayments.payment p
 WHERE p.benef_swift_location_code IN (SELECT o FROM ol) OR p.fc_swift_location_code IN (SELECT o FROM ol)
    OR p.ic_swift_location_code IN (SELECT o FROM ol)
UNION ALL
SELECT 'payment branch parts', COUNT(*) FROM oppayments.payment p
 WHERE p.benef_swift_branch_code IN (SELECT o FROM ox) OR p.fc_swift_branch_code IN (SELECT o FROM ox)
    OR p.ic_swift_branch_code IN (SELECT o FROM ox)
UNION ALL
SELECT 'admin_template parts', COUNT(*) FROM oppayments.admin_template a
 WHERE a.benef_swift_bank_code IN (SELECT o FROM ob) OR a.fc_swift_bank_code IN (SELECT o FROM ob)
    OR a.ic_swift_bank_code IN (SELECT o FROM ob)
    OR a.benef_swift_location_code IN (SELECT o FROM ol) OR a.benef_swift_branch_code IN (SELECT o FROM ox)
UNION ALL
SELECT 'ref_tiers parts', COUNT(*) FROM oppayments.ref_tiers r
 WHERE r.bank_code IN (SELECT o FROM ob) OR r.location_code IN (SELECT o FROM ol) OR r.branch_code IN (SELECT o FROM ox)
UNION ALL
SELECT 'ref_bank_branche parts', COUNT(*) FROM oppayments.ref_bank_branche r
 WHERE r.bank_code IN (SELECT o FROM ob) OR r.location_code IN (SELECT o FROM ol) OR r.branche_code IN (SELECT o FROM ox);

PROMPT == 3. Whole BICs whose bank part is still an original (expect 0) ==
WITH m AS (SELECT component_type t, original_value o, anonymized_value a FROM anon_meta.component_map),
     ob AS (SELECT o FROM m WHERE t = 'BANK' AND o NOT IN (SELECT a FROM m WHERE t = 'BANK')),
     v AS (
   SELECT 'bulk_payment.counterparty_bic' src, counterparty_bic x FROM oppayments.bulk_payment
   UNION ALL SELECT 'confirmation_exchange_audit.bankbic', bankbic FROM oppayments.confirmation_exchange_audit
   UNION ALL SELECT 'confirmation_exchange_info BIC/82A/87A', value FROM oppayments.confirmation_exchange_info
              WHERE key IN ('BIC', '82A', '87A'))
SELECT src check_name, COUNT(*) n FROM v
 WHERE REGEXP_LIKE(x, '^[A-Za-z0-9]{8}([A-Za-z0-9]{3})?$') AND UPPER(SUBSTR(x, 1, 4)) IN (SELECT o FROM ob)
 GROUP BY src;

PROMPT == 4. component_map invariants (expect 0) ==
SELECT 'replacement equals an original of its type' check_name, COUNT(*) n
  FROM anon_meta.component_map a
 WHERE EXISTS (SELECT 1 FROM anon_meta.component_map b
                WHERE b.component_type = a.component_type AND b.original_value = a.anonymized_value)
UNION ALL
SELECT 'replacement length differs', COUNT(*) FROM anon_meta.component_map
 WHERE component_type <> 'OTHER' AND LENGTH(original_value) <> LENGTH(anonymized_value)
UNION ALL
SELECT 'original mapped twice within a type', COUNT(*) FROM (
   SELECT component_type, original_value FROM anon_meta.component_map
    GROUP BY component_type, original_value HAVING COUNT(*) > 1);
SELECT component_type, COUNT(*) added_by_epf
  FROM anon_meta.component_map
 WHERE run_id IS NULL
   AND created_at >= (SELECT CAST(started_at AS DATE) FROM anon_meta.epf_run WHERE run_id = &run_id)
 GROUP BY component_type ORDER BY 1;

PROMPT == 5. REF_BANK_BRANCHE.CODE is rebuilt from its parts or the row id (expect 0) ==
SELECT COUNT(*) n FROM oppayments.ref_bank_branche t
 WHERE t.code <> TO_CHAR(t.ref_bank_branche_id)
   AND NOT (t.bank_code IS NOT NULL AND t.iso_country_code IS NOT NULL AND t.location_code IS NOT NULL
            AND (t.code = t.bank_code || t.iso_country_code || t.location_code || t.branche_code
                 OR t.code = t.bank_code || t.iso_country_code || t.location_code));

PROMPT == 6. Hashes (expect 0 NULL; sample match = rows) ==
SELECT COUNT(*) payments_null_hash FROM oppayments.payment WHERE hashcode IS NULL;
SELECT COUNT(*) bulks_null_hash FROM oppayments.bulk_payment WHERE hashcode IS NULL;
SET SERVEROUTPUT ON
DECLARE
   n NUMBER := 0; same NUMBER := 0; h VARCHAR2(128);
BEGIN
   FOR r IN (SELECT payment_id, hashcode FROM oppayments.payment SAMPLE (0.05)
              WHERE benef_swift_bank_code IS NOT NULL AND ROWNUM <= 2000) LOOP
      h := LOWER(SUBSTR(RAWTOHEX(UTL_RAW.CAST_TO_RAW(DBMS_OBFUSCATION_TOOLKIT.MD5(
              input_string => oppayments.payment_utils.getpaymentcharacteristic(TO_CHAR(r.payment_id))))), 1, 128));
      n := n + 1;
      IF r.hashcode = h THEN same := same + 1; END IF;
   END LOOP;
   DBMS_OUTPUT.PUT_LINE('payment_hash_sample rows=' || n || ' match=' || same);
END;
/
EXIT SUCCESS
