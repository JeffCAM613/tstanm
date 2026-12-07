-- ============================================================================
-- Load the approved A3 synthetic inventory slice
-- ============================================================================
-- Run as SYS after 10_create_metadata_schema.sql. This loads only the eight
-- A3 PAYMENT fields and three linked REF_BANK_ACCOUNT fields.
-- ============================================================================

DEFINE meta_owner = &1

SET SERVEROUTPUT ON SIZE UNLIMITED FORMAT WRAPPED
SET FEEDBACK OFF
SET VERIFY OFF
SET ECHO OFF
SET DEFINE ON
WHENEVER SQLERROR EXIT SQL.SQLCODE

DECLARE
   c_meta_owner CONSTANT VARCHAR2(128) := UPPER('&meta_owner');
   v_sql        VARCHAR2(12000);
   v_count      PLS_INTEGER;
   v_expected   PLS_INTEGER;
BEGIN
   IF NOT REGEXP_LIKE(c_meta_owner, '^[A-Z][A-Z0-9_$#]{0,29}$') THEN
      RAISE_APPLICATION_ERROR(-20801, 'Invalid metadata owner name.');
   END IF;

   v_sql := 'MERGE INTO ' || c_meta_owner || '.epf_inventory t'
         || ' USING ('
         || ' SELECT ''PAYMENT'' table_name, ''BENEF_ACCOUNT_BBAN'' column_name,'
         || '        ''Country-compatible BBAN; linked to REF_BANK_ACCOUNT'' notes, 1 seq FROM dual'
         || ' UNION ALL SELECT ''PAYMENT'', ''BENEF_ACCOUNT_IBAN'','
         || '        ''Recompute check digits for complete tuples; preserve NULL'', 2 FROM dual'
         || ' UNION ALL SELECT ''PAYMENT'', ''BENEFICIARY_CODEBIS'', ''Synthetic marker; preserve NULL'', 3 FROM dual'
         || ' UNION ALL SELECT ''PAYMENT'', ''BENEF_BANK_CODEBIS'', ''Synthetic marker; preserve NULL'', 4 FROM dual'
         || ' UNION ALL SELECT ''PAYMENT'', ''BENEF_ACCOUNT_CODEBIS'', ''Synthetic marker; preserve NULL'', 5 FROM dual'
         || ' UNION ALL SELECT ''PAYMENT'', ''FINAL_CORRESP_CODEBIS'', ''Synthetic marker; preserve NULL'', 6 FROM dual'
         || ' UNION ALL SELECT ''PAYMENT'', ''INTERM_CORRESP_CODEBIS'', ''Synthetic marker; preserve NULL'', 7 FROM dual'
         || ' UNION ALL SELECT ''PAYMENT'', ''REMITTANCE_INFO'','
         || '        ''Synthetic text; preserve NULL and character length'', 8 FROM dual'
         || ' UNION ALL SELECT ''REF_BANK_ACCOUNT'', ''BBAN'', ''Same synthetic IBAN tuple as PAYMENT'', 9 FROM dual'
         || ' UNION ALL SELECT ''REF_BANK_ACCOUNT'', ''LOCAL_ID'', ''Same synthetic local ID as PAYMENT'', 10 FROM dual'
         || ' UNION ALL SELECT ''REF_BANK_ACCOUNT'', ''KEY_IBAN'', ''Recompute check digits for complete tuples'', 11 FROM dual'
         || ' ) s ON (t.table_name = s.table_name AND t.column_name = s.column_name'
         || '        AND t.rule = ''SYNTHETIC'' AND t.category = ''NONE'')'
         || ' WHEN NOT MATCHED THEN INSERT'
         || ' (table_name, column_name, rule, category, source, notes, seq)'
         || ' VALUES (s.table_name, s.column_name, ''SYNTHETIC'', ''NONE'', ''BASE'', s.notes, s.seq)';
   EXECUTE IMMEDIATE v_sql;

   v_sql := 'SELECT COUNT(*) FROM ' || c_meta_owner || '.epf_inventory'
         || ' WHERE rule = ''SYNTHETIC''';
   EXECUTE IMMEDIATE v_sql INTO v_count;
   v_sql := 'SELECT COUNT(*) FROM ' || c_meta_owner || '.epf_inventory'
         || ' WHERE rule = ''SYNTHETIC'' AND ('
         || ' (table_name = ''PAYMENT'' AND column_name IN ('
         || '  ''BENEF_ACCOUNT_BBAN'', ''BENEF_ACCOUNT_IBAN'','
         || '  ''BENEFICIARY_CODEBIS'', ''BENEF_BANK_CODEBIS'','
         || '  ''BENEF_ACCOUNT_CODEBIS'', ''FINAL_CORRESP_CODEBIS'','
         || '  ''INTERM_CORRESP_CODEBIS'', ''REMITTANCE_INFO''))'
         || ' OR (table_name = ''REF_BANK_ACCOUNT'' AND column_name IN'
         || '  (''BBAN'', ''LOCAL_ID'', ''KEY_IBAN'')))';
   EXECUTE IMMEDIATE v_sql INTO v_expected;
   IF v_count <> 11 OR v_expected <> 11 THEN
      RAISE_APPLICATION_ERROR(-20830,
         'A3 dry run requires exactly the approved 11 SYNTHETIC inventory rows; found '
         || v_count || ' total, ' || v_expected || ' expected.');
   END IF;

   DBMS_OUTPUT.PUT_LINE('Loaded the A3-only inventory slice in ' || c_meta_owner || '.');
   COMMIT;
END;
/
