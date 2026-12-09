-- ============================================================================
-- EPF verifier negative test (regression container only; ct_corrupt of
-- epf_container.sh). Run it on the fixture after a completed EPF run, then
-- @epf/verify/verify_epf_coverage.sql: every fault must be reported in the
-- part named after "expect" (20 FAIL, 2 REVIEW, 1 WARN; exit code 2).
-- One of the 20, payment.hashcode (the payment fault 2 changes), is found only
-- when the verifier's sample of 1,000 payments of the fixture's 3,000 holds
-- it: about two runs in three give 19.
-- Never on a client database: it writes into OPPAYMENTS.
-- ============================================================================
-- Each line printed says what was damaged and what the verifier must report.
SET SERVEROUTPUT ON SIZE UNLIMITED
DECLARE
   v_code VARCHAR2(200);
   v_bank VARCHAR2(200);
   v_n    NUMBER;
   PROCEDURE do(p_what VARCHAR2, p_expect VARCHAR2, p_sql VARCHAR2) IS
   BEGIN
      EXECUTE IMMEDIATE p_sql;
      DBMS_OUTPUT.PUT_LINE(RPAD(p_what, 60) || ' rows ' || SQL%ROWCOUNT || '  expect ' || p_expect);
   EXCEPTION
      WHEN OTHERS THEN
         DBMS_OUTPUT.PUT_LINE(RPAD(p_what, 60) || ' ERROR ' || SQLERRM);
   END;
BEGIN
   SELECT MIN(old_code) INTO v_code FROM anon_meta.code_map WHERE category = 'ENTITY' AND id_applied = 'Y';
   SELECT MIN(original_value) INTO v_bank FROM anon_meta.component_map WHERE component_type = 'BANK';
   SELECT COUNT(*) INTO v_n FROM anon_meta.epf_synthetic_map
    WHERE rule_name = 'E2C_BULK_EXT' AND scope_key = 'ALL'
      AND source_hash = oppayments.epf_a3_synthetic.source_hash('E2C_BULK_EXT', 'ALL', 'BLK20005', NULL);
   DBMS_OUTPUT.PUT_LINE('BLK20005 known to the map: ' || v_n);

   do('1 file_dispatching.bank = an original party', 'CODES FAIL',
      'UPDATE oppayments.file_dispatching SET bank = ''' || v_code || ''' WHERE ROWNUM = 1');
   do('2 payment.benef_swift_bank_code = an original bank', 'BIC FAIL',
      'UPDATE oppayments.payment SET benef_swift_bank_code = ''' || v_bank || ''' WHERE ROWNUM = 1');
   do('3 bulk_payment.external_id = an original reference', 'REFS FAIL (original left)',
      'UPDATE oppayments.bulk_payment SET external_id = ''BLK20005'' WHERE ROWNUM = 1');
   do('4 import_audit.file_name = a value never seen', 'REFS FAIL (never seen)',
      'UPDATE oppayments.import_audit SET file_name = ''NEVER_SEEN_FILE.xml'' WHERE ROWNUM = 1');
   do('5 bulk_payment_additional_info.value under key 59', 'KEYVALUE FAIL',
      'UPDATE oppayments.bulk_payment_additional_info SET value = ''Private name'' WHERE key = ''59'' AND ROWNUM = 1');
   do('6 payment.ged_link filled', 'NULLOUT FAIL',
      'UPDATE oppayments.payment SET ged_link = ''http://client.example/doc/1'' WHERE ROWNUM = 1');
   do('7 payment.benef_description = a name', 'LABELS FAIL',
      'UPDATE oppayments.payment SET benef_description = ''Real Client SA'' WHERE ROWNUM = 1');
   do('8 payment.entity_siret with letters', 'LABELS FAIL (letters left)',
      'UPDATE oppayments.payment SET entity_siret = ''ABC123456'' WHERE ROWNUM = 1');
   do('9 notification_rules.condition quotes an original', 'TEXT FAIL',
      'UPDATE oppayments.notification_rules SET condition = ''ENTITY_CODE IN (''''' || v_code || ''''')'' WHERE ROWNUM = 1');
   do('10 admin_directory.directory_path = a real path', 'CONFIG FAIL',
      'UPDATE oppayments.admin_directory SET directory_path = ''/data/client/in'' WHERE ROWNUM = 1');
   do('11 admin_user.password not reset', 'CONFIG FAIL',
      'UPDATE oppayments.admin_user SET password = ''plain'' WHERE ROWNUM = 1');
   do('12 bulk_payment.hashcode stale on every row', 'CONFIG FAIL (stale hash)',
      'UPDATE oppayments.bulk_payment SET hashcode = ''stale''');
   do('13 payment.remittance_info = a text', 'ACCOUNTS FAIL',
      'UPDATE oppayments.payment SET remittance_info = ''Invoice 123 Client SA'' WHERE ROWNUM = 1');
   do('14 ref_bank_account.bban = an account', 'ACCOUNTS FAIL',
      'UPDATE oppayments.ref_bank_account SET bban = ''30004000031234567890'' WHERE ROWNUM = 1');
   do('15a trigger TRG_FX_REF_TIERS_UPD disabled', 'SETUP WARN',
      'ALTER TRIGGER oppayments.trg_fx_ref_tiers_upd DISABLE');
   do('15b its state: never enabled again', '(with 15a)',
      'UPDATE anon_meta.epf_trigger_state SET enabled_at = NULL WHERE trigger_name = ''TRG_FX_REF_TIERS_UPD''');
   do('16 bulk_payment_additional_info: a key no row names', 'COVERAGE REVIEW',
      'UPDATE oppayments.bulk_payment_additional_info SET key = ''ZZ_UNKNOWN_KEY'', value = ''some value'' WHERE key = ''70'' AND ROWNUM = 1');
   do('17a ref_tiers: a new column', 'COVERAGE REVIEW',
      'ALTER TABLE oppayments.ref_tiers ADD (zz_note VARCHAR2(40))');
   do('17b with a value', '(with 17a)',
      'UPDATE oppayments.ref_tiers SET zz_note = ''client note'' WHERE ROWNUM = 1');
   COMMIT;
END;
/
