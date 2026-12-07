-- ============================================================================
-- EPF test fixture, part 2 (called by epf_fixture.sh after it loads
-- epf_fixture.inv from config/inventory_epf.csv). Runs as SYSDBA in the PDB.
-- All data is fictional. Test containers only: it drops and recreates OPPAYMENTS.
-- ============================================================================
SET DEFINE OFF
SET FEEDBACK OFF
SET SERVEROUTPUT ON SIZE UNLIMITED
WHENEVER SQLERROR EXIT SQL.SQLCODE

-- ----------------------------------------------------------------------------
-- 1. The OP objects EPF reads that the OP fixture lacks: operation numbers.
--    Payment and bulk references equal to one of them must stay unchanged.
-- ----------------------------------------------------------------------------
DECLARE
   v NUMBER;
BEGIN
   SELECT COUNT(*) INTO v FROM dba_tab_columns
    WHERE owner = 'OP' AND table_name = 'HISTO_OPERATION' AND column_name = 'NUM_OPERATION';
   IF v = 0 THEN
      EXECUTE IMMEDIATE 'ALTER TABLE op.histo_operation ADD (num_operation NUMBER)';
   END IF;
   SELECT COUNT(*) INTO v FROM dba_tables WHERE owner = 'OP' AND table_name = 'HISTO_REGLEMENT';
   IF v = 0 THEN
      EXECUTE IMMEDIATE 'CREATE TABLE op.histo_reglement (id NUMBER PRIMARY KEY, op_finance NUMBER)';
   END IF;
   EXECUTE IMMEDIATE 'DELETE FROM op.histo_reglement';
   EXECUTE IMMEDIATE 'INSERT INTO op.histo_reglement SELECT LEVEL, 8000000 + LEVEL FROM dual CONNECT BY LEVEL <= 20';
   COMMIT;
END;
/

-- ----------------------------------------------------------------------------
-- 2. Value pools: the codes OP translated (so EPF can translate them), and
--    fictional BICs whose parts are reused, row by row, by the part columns.
-- ----------------------------------------------------------------------------
CREATE TABLE epf_fixture.pool (dom VARCHAR2(30), i NUMBER, v VARCHAR2(400));
CREATE TABLE epf_fixture.trigger_log (tab VARCHAR2(128), trg VARCHAR2(128), fired_at DATE DEFAULT SYSDATE);
GRANT INSERT ON epf_fixture.trigger_log TO oppayments;

INSERT INTO epf_fixture.pool (dom, i, v)
SELECT 'PARTY', ROWNUM, old_code FROM (
   SELECT DISTINCT old_code FROM anon_meta.code_map
    WHERE id_applied = 'Y' AND category IN ('ENTITY', 'PORTFOLIO', 'COUNTERPARTY', 'UNCLASSIFIED_PARTY')
    ORDER BY old_code);
INSERT INTO epf_fixture.pool (dom, i, v)
SELECT 'BANK_ACCOUNT', ROWNUM, old_code FROM (
   SELECT DISTINCT old_code FROM anon_meta.code_map
    WHERE id_applied = 'Y' AND category = 'BANK_ACCOUNT' ORDER BY old_code);
INSERT INTO epf_fixture.pool (dom, i, v)
SELECT 'BIC', LEVEL,
       'FX' || CHR(64 + LEVEL) || CHR(65 + MOD(LEVEL * 7, 26))
       || DECODE(MOD(LEVEL, 4), 0, 'FR', 1, 'DE', 2, 'GB', 'IT')
       || DECODE(MOD(LEVEL, 3), 0, 'PP', 1, 'FF', '2L')
       || DECODE(MOD(LEVEL, 3), 0, 'XXX', 1, '001', 'B' || CHR(65 + LEVEL) || 'C')
  FROM dual CONNECT BY LEVEL <= 8;
COMMIT;

DECLARE
   v_party NUMBER;
   v_acct  NUMBER;
BEGIN
   SELECT COUNT(CASE WHEN dom = 'PARTY' THEN 1 END), COUNT(CASE WHEN dom = 'BANK_ACCOUNT' THEN 1 END)
     INTO v_party, v_acct FROM epf_fixture.pool;
   IF v_party = 0 OR v_acct = 0 THEN
      RAISE_APPLICATION_ERROR(-20001, 'anon_meta.code_map has no applied party or account code: run the OP fixture and OP first.');
   END IF;
END;
/

-- ----------------------------------------------------------------------------
-- 3. Oracle 21c and later have no DBMS_OBFUSCATION_TOOLKIT, which the A3 package
--    calls. A same-named package in OPPAYMENTS returns the same MD5 bytes.
-- ----------------------------------------------------------------------------
DECLARE
   v NUMBER;
BEGIN
   SELECT COUNT(*) INTO v FROM dba_objects WHERE object_name = 'DBMS_OBFUSCATION_TOOLKIT' AND owner IN ('SYS', 'PUBLIC');
   IF v = 0 THEN
      EXECUTE IMMEDIATE q'[
CREATE OR REPLACE PACKAGE oppayments.dbms_obfuscation_toolkit AS
   FUNCTION md5(input_string IN VARCHAR2) RETURN VARCHAR2;
END;]';
      EXECUTE IMMEDIATE q'[
CREATE OR REPLACE PACKAGE BODY oppayments.dbms_obfuscation_toolkit AS
   FUNCTION md5(input_string IN VARCHAR2) RETURN VARCHAR2 IS
   BEGIN
      RETURN UTL_RAW.CAST_TO_VARCHAR2(DBMS_CRYPTO.HASH(UTL_RAW.CAST_TO_RAW(input_string), DBMS_CRYPTO.HASH_MD5));
   END;
END;]';
   END IF;
END;
/

-- ----------------------------------------------------------------------------
-- 4. Tables: every inventory table with its columns and a numeric primary key.
-- ----------------------------------------------------------------------------
CREATE TABLE epf_fixture.cols (tab VARCHAR2(128), col VARCHAR2(128), dtype VARCHAR2(40), is_pk VARCHAR2(1),
                               is_key VARCHAR2(1), not_null VARCHAR2(1), seq NUMBER);

DECLARE
   v_seq NUMBER := 0;

   FUNCTION listed(p_tab VARCHAR2, p_col VARCHAR2) RETURN BOOLEAN IS
      v NUMBER;
   BEGIN
      SELECT COUNT(*) INTO v FROM epf_fixture.inv WHERE tab = p_tab AND col = p_col;
      RETURN v > 0;
   END;

   FUNCTION col_type(p_tab VARCHAR2, p_col VARCHAR2) RETURN VARCHAR2 IS
      v_rule VARCHAR2(30);
      v_cat  VARCHAR2(30);
   BEGIN
      SELECT MIN(rule) KEEP (DENSE_RANK FIRST ORDER BY seq), MIN(cat) KEEP (DENSE_RANK FIRST ORDER BY seq)
        INTO v_rule, v_cat FROM epf_fixture.inv WHERE tab = p_tab AND col = p_col;
      IF p_col IN ('file_content', 'content_to_sign', 'breakdown_content', 'archive_xml_snapshot', 'tr_log', 'signature_content') THEN
         RETURN 'CLOB';
      ELSIF p_col = 'attachment_content' THEN
         RETURN 'BLOB';
      ELSIF v_rule = 'KEEP' AND v_cat = 'DATE' THEN
         RETURN 'DATE';
      ELSIF v_rule = 'KEEP' AND v_cat = 'AMOUNT' THEN
         RETURN 'NUMBER';
      ELSIF v_rule = 'KEEP' AND v_cat = 'TECHNICAL' AND (p_col LIKE '%\_id' ESCAPE '\' OR p_col = 'id') THEN
         RETURN 'NUMBER';
      ELSIF v_cat = 'BIC_BANK' THEN
         RETURN 'VARCHAR2(4)';
      ELSIF v_cat = 'BIC_LOCATION' THEN
         RETURN 'VARCHAR2(2)';
      ELSIF v_cat = 'BIC_BRANCH' THEN
         RETURN 'VARCHAR2(3)';
      ELSIF v_rule = 'HASH' THEN
         RETURN 'VARCHAR2(128)';
      END IF;
      RETURN 'VARCHAR2(400)';
   END;

   PROCEDURE add(p_tab VARCHAR2, p_col VARCHAR2, p_type VARCHAR2, p_pk VARCHAR2 DEFAULT 'N', p_key VARCHAR2 DEFAULT 'N') IS
      v NUMBER;
   BEGIN
      SELECT COUNT(*) INTO v FROM epf_fixture.cols WHERE tab = p_tab AND col = p_col;
      IF v = 0 THEN
         v_seq := v_seq + 1;
         INSERT INTO epf_fixture.cols VALUES (p_tab, p_col, p_type, p_pk, p_key,
            CASE WHEN (p_tab, p_col) IN (('import_audit', 'message'), ('admin_user', 'email'))
                 THEN 'Y' ELSE 'N' END, v_seq);
      ELSIF p_key = 'Y' THEN
         UPDATE epf_fixture.cols SET is_key = 'Y' WHERE tab = p_tab AND col = p_col;
      END IF;
   END;
BEGIN
   FOR t IN (SELECT DISTINCT tab FROM epf_fixture.inv ORDER BY tab) LOOP
      -- The primary key: <table>_id, else id, else a new <table>_id.
      IF listed(t.tab, t.tab || '_id') THEN
         add(t.tab, t.tab || '_id', 'NUMBER', 'Y');
      ELSIF listed(t.tab, 'id') THEN
         add(t.tab, 'id', 'NUMBER', 'Y');
      ELSE
         add(t.tab, t.tab || '_id', 'NUMBER', 'Y');
      END IF;
      FOR c IN (SELECT col, MIN(seq) s FROM epf_fixture.inv WHERE tab = t.tab AND col <> '*' GROUP BY col ORDER BY 2) LOOP
         add(t.tab, c.col, col_type(t.tab, c.col));
      END LOOP;
      -- The column an [only-if] tests: a number when every list it is tested against is numbers.
      FOR k IN (SELECT LOWER(REGEXP_SUBSTR(opts, '\[only-if:\s*([a-z0-9_]+)', 1, 1, 'i', 1)) col,
                       MIN(CASE WHEN REGEXP_LIKE(REGEXP_SUBSTR(opts, '\[only-if:[^(]*\(([^)]*)\)', 1, 1, 'i', 1), '^[0-9, ]+$')
                                THEN 1 ELSE 0 END) numeric_keys
                  FROM epf_fixture.inv WHERE tab = t.tab AND opts LIKE '%only-if:%'
                 GROUP BY LOWER(REGEXP_SUBSTR(opts, '\[only-if:\s*([a-z0-9_]+)', 1, 1, 'i', 1))) LOOP
         add(t.tab, k.col, CASE WHEN k.numeric_keys = 1 THEN 'NUMBER' ELSE NVL(col_type(t.tab, k.col), 'VARCHAR2(400)') END, 'N', 'Y');
      END LOOP;
      -- A table with a * row gets one text column of its own (the * covers it).
      IF listed(t.tab, '*') THEN
         add(t.tab, 'fx_text', 'VARCHAR2(400)');
      END IF;
   END LOOP;
   -- Columns the EPF checks require even if the inventory does not list them.
   add('payment', 'bulk_payment_id', 'NUMBER');
   add('payment', 'benef_account_type', 'VARCHAR2(10)');
   add('payment', 'benef_account_isocountry', 'VARCHAR2(3)');
   add('payment', 'hashcode', 'VARCHAR2(128)');
   add('bulk_payment', 'hashcode', 'VARCHAR2(128)');
   add('ref_bank_account', 'hashcode', 'VARCHAR2(128)');
   add('ref_bank_account', 'iso_country_code', 'VARCHAR2(3)');
   COMMIT;

   FOR t IN (SELECT DISTINCT tab FROM epf_fixture.cols ORDER BY tab) LOOP
      DECLARE
         v_ddl VARCHAR2(32767);
      BEGIN
         FOR c IN (SELECT * FROM epf_fixture.cols WHERE tab = t.tab ORDER BY is_pk DESC, seq) LOOP
            v_ddl := v_ddl || CASE WHEN v_ddl IS NOT NULL THEN ', ' END || '"' || UPPER(c.col) || '" ' || c.dtype
                  || CASE WHEN c.is_pk = 'Y' THEN ' PRIMARY KEY' WHEN c.not_null = 'Y' THEN ' NOT NULL' END;
         END LOOP;
         EXECUTE IMMEDIATE 'CREATE TABLE oppayments."' || UPPER(t.tab) || '" (' || v_ddl || ')';
      END;
   END LOOP;
END;
/

-- ----------------------------------------------------------------------------
-- 5. Stand-ins for the application packages EPF calls. Same signatures as the
--    real ones; the payment hash is the formula A3 copies (MD5 of the payment
--    characteristic), the data hash an MD5 of the row's other columns.
-- ----------------------------------------------------------------------------
CREATE OR REPLACE PACKAGE oppayments.payment_utils AS
   FUNCTION getpaymentcharacteristic(p_payment_id IN VARCHAR2) RETURN VARCHAR2;
   FUNCTION GetPaymentHash(p_payment_id IN VARCHAR2) RETURN VARCHAR2;
   FUNCTION GetBulkPaymentHash(p_bulk_payment_id IN VARCHAR2) RETURN VARCHAR2;
END payment_utils;
/
CREATE OR REPLACE PACKAGE BODY oppayments.payment_utils AS
   FUNCTION getpaymentcharacteristic(p_payment_id IN VARCHAR2) RETURN VARCHAR2 IS
      v VARCHAR2(4000);
   BEGIN
      SELECT payment_id || '|' || benef_account_bban || '|' || benef_account_iban || '|' || beneficiary_codebis
             || '|' || benef_bank_codebis || '|' || benef_account_codebis || '|' || final_corresp_codebis
             || '|' || interm_corresp_codebis || '|' || remittance_info || '|' || entity_code || '|' || beneficiary_code
        INTO v FROM payment WHERE payment_id = TO_NUMBER(p_payment_id);
      RETURN v;
   END;

   FUNCTION GetPaymentHash(p_payment_id IN VARCHAR2) RETURN VARCHAR2 IS
   BEGIN
      RETURN LOWER(SUBSTR(RAWTOHEX(UTL_RAW.CAST_TO_RAW(
                DBMS_OBFUSCATION_TOOLKIT.MD5(input_string => getpaymentcharacteristic(p_payment_id)))), 1, 128));
   END;

   FUNCTION GetBulkPaymentHash(p_bulk_payment_id IN VARCHAR2) RETURN VARCHAR2 IS
      v VARCHAR2(32767);
   BEGIN
      FOR r IN (SELECT hashcode FROM payment WHERE bulk_payment_id = TO_NUMBER(p_bulk_payment_id) ORDER BY payment_id) LOOP
         v := SUBSTR(v || r.hashcode, 1, 32000);
      END LOOP;
      RETURN LOWER(RAWTOHEX(DBMS_CRYPTO.HASH(UTL_RAW.CAST_TO_RAW(NVL(v, 'empty bulk ' || p_bulk_payment_id)), DBMS_CRYPTO.HASH_MD5)));
   END;
END payment_utils;
/

CREATE OR REPLACE PACKAGE oppayments.epf_utils AS
   FUNCTION GetDataHashCode(p_id IN NUMBER, p_pk_column IN VARCHAR2, p_table IN VARCHAR2) RETURN VARCHAR2;
   FUNCTION bcrypt_encrypt(p_password IN VARCHAR2) RETURN VARCHAR2;
   FUNCTION bcrypt_matches(p_password IN VARCHAR2, p_hash IN VARCHAR2) RETURN BOOLEAN;
END epf_utils;
/
CREATE OR REPLACE PACKAGE BODY oppayments.epf_utils AS
   FUNCTION GetDataHashCode(p_id IN NUMBER, p_pk_column IN VARCHAR2, p_table IN VARCHAR2) RETURN VARCHAR2 IS
      v_expr VARCHAR2(32767);
      v_text VARCHAR2(32767);
   BEGIN
      FOR c IN (SELECT column_name FROM user_tab_columns
                 WHERE table_name = UPPER(p_table) AND column_name <> 'HASHCODE'
                   AND data_type NOT IN ('CLOB', 'BLOB', 'NCLOB') ORDER BY column_id) LOOP
         v_expr := v_expr || CASE WHEN v_expr IS NOT NULL THEN ' || ''|'' || ' END || '"' || c.column_name || '"';
      END LOOP;
      EXECUTE IMMEDIATE 'SELECT SUBSTR(' || v_expr || ', 1, 32000) FROM "' || UPPER(p_table) || '" WHERE "'
                     || UPPER(p_pk_column) || '" = :1' INTO v_text USING p_id;
      RETURN LOWER(RAWTOHEX(DBMS_CRYPTO.HASH(UTL_RAW.CAST_TO_RAW(NVL(v_text, '-')), DBMS_CRYPTO.HASH_MD5)));
   END;

   FUNCTION bcrypt_encrypt(p_password IN VARCHAR2) RETURN VARCHAR2 IS
   BEGIN
      RETURN '$2a$10$fx' || LOWER(RAWTOHEX(DBMS_CRYPTO.HASH(UTL_RAW.CAST_TO_RAW('fx:' || p_password), DBMS_CRYPTO.HASH_SH256)));
   END;

   FUNCTION bcrypt_matches(p_password IN VARCHAR2, p_hash IN VARCHAR2) RETURN BOOLEAN IS
   BEGIN
      RETURN p_hash = bcrypt_encrypt(p_password);
   END;
END epf_utils;
/

-- ----------------------------------------------------------------------------
-- 6. Rows. One expression per (rule, category, layout); n is the row number.
--    Key/value tables get rows for every [only-if] key plus rows of other keys.
-- ----------------------------------------------------------------------------
DECLARE
   v_party NUMBER;
   v_acct  NUMBER;
   v_next  NUMBER;

   FUNCTION pool(p_dom VARCHAR2, p_idx VARCHAR2) RETURN VARCHAR2 IS
      v_count NUMBER := CASE p_dom WHEN 'PARTY' THEN v_party WHEN 'BANK_ACCOUNT' THEN v_acct ELSE 8 END;
   BEGIN
      RETURN '(SELECT v FROM epf_fixture.pool WHERE dom = ''' || p_dom || ''' AND i = MOD(' || p_idx || ' - 1, '
          || v_count || ') + 1)';
   END;

   FUNCTION opt(p_opts VARCHAR2, p_name VARCHAR2) RETURN VARCHAR2 IS
   BEGIN
      RETURN TRIM(REGEXP_SUBSTR(p_opts, '\[' || p_name || ':\s*([^]]*)\]', 1, 1, 'i', 1));
   END;

   FUNCTION with_nulls(p_expr VARCHAR2, p_not_null VARCHAR2, p_every NUMBER DEFAULT 10) RETURN VARCHAR2 IS
   BEGIN
      IF p_not_null = 'Y' THEN
         RETURN p_expr;
      END IF;
      RETURN 'CASE WHEN MOD(n, ' || p_every || ') = 0 THEN NULL ELSE ' || p_expr || ' END';
   END;

   -- The value of one column for row n.
   FUNCTION expr(p_tab VARCHAR2, p_col VARCHAR2, p_rule VARCHAR2, p_cat VARCHAR2, p_opts VARCHAR2,
                 p_type VARCHAR2, p_not_null VARCHAR2) RETURN VARCHAR2 IS
      v_layout VARCHAR2(30) := UPPER(opt(p_opts, 'layout'));
      v_bic    VARCHAR2(200) := pool('BIC', 'n');
      v        VARCHAR2(4000);
   BEGIN
      IF p_type = 'CLOB' THEN
         RETURN CASE WHEN p_not_null = 'Y' THEN 'TO_CLOB(''Private file content '' || n)'
                     ELSE with_nulls('TO_CLOB(''Private file content '' || n)', 'N', 5) END;
      ELSIF p_type = 'BLOB' THEN
         RETURN 'TO_BLOB(UTL_RAW.CAST_TO_RAW(''Private attachment '' || n))';
      END IF;

      -- Columns with a fixed meaning for the A3 checks.
      IF p_tab = 'payment' AND p_col = 'benef_account_type' THEN
         RETURN 'CASE WHEN MOD(n, 3) = 0 THEN ''2'' ELSE ''1'' END';
      ELSIF p_col IN ('benef_account_isocountry', 'iso_country_code') AND p_tab IN ('payment', 'ref_bank_account') THEN
         RETURN '''FR''';
      ELSIF p_col = 'bulk_payment_id' AND p_tab <> 'bulk_payment' THEN
         RETURN 'MOD(n - 1, 300) + 1';
      ELSIF p_col = 'payment_id' AND p_tab <> 'payment' THEN
         RETURN 'MOD(n - 1, 3000) + 1';
      END IF;

      CASE p_rule
      WHEN 'KEEP' THEN
         IF p_type = 'NUMBER' THEN
            v := 'n';
         ELSIF p_type = 'DATE' THEN
            v := 'TRUNC(SYSDATE) - n';
         ELSIF p_cat = 'COUNTRY' THEN
            v := 'SUBSTR(' || v_bic || ', 5, 2)';
         ELSIF p_cat = 'LOGIN' THEN
            v := '''user'' || MOD(n, 25)';
         ELSE
            v := '''keep '' || n';
         END IF;
      WHEN 'NULL_OUT' THEN
         v := with_nulls('''Private text '' || n', p_not_null, 7);
      WHEN 'LABEL' THEN
         v := with_nulls('''Client Name '' || n', p_not_null, 9);
      WHEN 'CODE' THEN
         v := CASE p_cat
                 WHEN 'PARTY' THEN with_nulls(pool('PARTY', 'n'), p_not_null)
                 WHEN 'BANK_ACCOUNT' THEN with_nulls(pool('BANK_ACCOUNT', 'n'), p_not_null)
                 WHEN 'BIC_BANK' THEN 'SUBSTR(' || v_bic || ', 1, 4)'
                 WHEN 'BIC_LOCATION' THEN 'SUBSTR(' || v_bic || ', 7, 2)'
                 WHEN 'BIC_BRANCH' THEN 'SUBSTR(' || v_bic || ', 9, 3)'
                 ELSE CASE v_layout
                         WHEN 'BIC12' THEN 'SUBSTR(' || v_bic || ', 1, 8) || ''A'' || SUBSTR(' || v_bic || ', 9, 3)'
                         WHEN 'SWIFT-A' THEN 'CASE WHEN MOD(n, 2) = 0 THEN ''/FR76300'' || n || CHR(10) || ' || v_bic
                                          || ' ELSE ' || v_bic || ' END'
                         WHEN '22C' THEN 'SUBSTR(' || v_bic || ', 1, 4) || SUBSTR(' || v_bic || ', 7, 2) || LPAD(MOD(n * 37, 10000), 4, ''0'') || SUBSTR('
                                      || pool('BIC', 'n + 3') || ', 1, 4) || SUBSTR(' || pool('BIC', 'n + 3') || ', 7, 2)'
                         WHEN 'DN' THEN '''cn=gateway,ou=app,o='' || LOWER(SUBSTR(' || v_bic || ', 1, 8)) || '',o=swift'''
                         WHEN 'PARTS' THEN v_bic
                         ELSE CASE WHEN MOD(LENGTH(p_col), 2) = 0 THEN 'SUBSTR(' || v_bic || ', 1, 8)' ELSE v_bic END
                      END
              END;
      WHEN 'CODE_IN_TEXT' THEN
         IF p_cat = 'PARTY_ACCOUNT' THEN
            v := '''ENTITY_CODE IN ('''''' || ' || pool('PARTY', 'n') || ' || '''''','''''' || ' || pool('PARTY', 'n + 1')
              || ' || '''''') AND ENTITY_ACCOUNT_CODE = '''''' || ' || pool('BANK_ACCOUNT', 'n') || ' || ''''''''';
         ELSE
            v := ''''''''' || ' || pool(p_cat, 'n') || ' || '''''','''''' || ' || pool(p_cat, 'n + 2') || ' || ''''''''';
         END IF;
      WHEN 'TRANSLATE' THEN
         v := CASE p_cat
                 WHEN 'PAYMENT_REF' THEN 'CASE WHEN MOD(n, 25) = 0 THEN TO_CHAR(8000000 + MOD(n, 20) + 1)'
                                      || ' WHEN MOD(n, 25) = 1 THEN TO_CHAR(MOD(n, 999) + 1)'
                                      || ' WHEN MOD(n, 25) = 2 THEN ''*'' ELSE ''E2E'' || TO_CHAR(500000 + MOD(n, 400)) END'
                 WHEN 'BULK_EXT' THEN 'CASE WHEN MOD(n, 25) = 0 THEN TO_CHAR(8000000 + MOD(n, 20) + 1)'
                                   || ' ELSE ''BLK'' || TO_CHAR(20000 + MOD(n, 150)) END'
                 WHEN 'IMPORT_FILE' THEN '''PAIN001_'' || TO_CHAR(100 + MOD(n, 80)) || ''.xml'''
                 WHEN 'MSG_ID' THEN '''MSG'' || TO_CHAR(900000 + MOD(n, 300))'
                 WHEN 'TX_FILE' THEN '''TRF'' || TO_CHAR(1000 + MOD(n, 60)) || ''.dat'''
                 ELSE '''REF'' || n'
              END;
         v := with_nulls(v, p_not_null, 11);
      WHEN 'SYNTHETIC' THEN
         v := CASE p_col
                 WHEN 'benef_account_bban' THEN 'CASE WHEN MOD(n, 11) = 0 THEN NULL WHEN MOD(n, 3) = 0 THEN ''LOC'' || n'
                                             || ' ELSE ''30004'' || LPAD(n, 18, ''0'') END'
                 WHEN 'benef_account_iban' THEN 'CASE WHEN MOD(n, 11) = 0 THEN NULL WHEN MOD(n, 3) = 0 THEN ''XX'' || n'
                                             || ' ELSE ''FR76'' || ''30004'' || LPAD(n, 18, ''0'') END'
                 WHEN 'bban' THEN '''30004'' || LPAD(n, 18, ''0'')'
                 WHEN 'key_iban' THEN '''FR76'' || ''30004'' || LPAD(n, 18, ''0'')'
                 WHEN 'local_id' THEN '''LOC'' || n'
                 WHEN 'remittance_info' THEN with_nulls('''Invoice '' || n || '' Client SA''', 'N', 6)
                 ELSE with_nulls('''CB'' || n', 'N', 4)
              END;
      WHEN 'RANDOM_DIGITS' THEN
         v := CASE WHEN p_col LIKE '%siret%' THEN 'LPAD(n * 7919, 14, ''0'')' ELSE 'LPAD(MOD(n * 7919, 100000), 5, ''0'')' END;
      WHEN 'INERT' THEN
         v := CASE p_cat
                 WHEN 'SECRET' THEN '''S3cret-'' || n'
                 WHEN 'USER' THEN '''svc_client'' || n'
                 WHEN 'URL' THEN '''https://portal.client.example/app'' || n'
                 WHEN 'HOST' THEN '''srv'' || n || ''.client.example'''
                 WHEN 'MAIL' THEN '''treasury'' || n || ''@client.example'''
                 WHEN 'PATH' THEN '''/data/client/dir'' || n'
                 ELSE '''inert '' || n'
              END;
      WHEN 'RESET' THEN
         v := 'CASE WHEN n = 1 THEN oppayments.epf_utils.bcrypt_encrypt(''EPF'') ELSE oppayments.epf_utils.bcrypt_encrypt(''pw'' || n) END';
      WHEN 'SELF_CODE' THEN
         v := CASE WHEN p_col LIKE 'first%' THEN '''Jean'' || n' ELSE '''Dupont'' || n' END;
      WHEN 'DESCRIPTION' THEN
         v := '''Head of treasury '' || n';
      WHEN 'REVIEW' THEN
         v := 'NULL';
      WHEN 'HASH' THEN
         v := 'NULL';
      ELSE
         v := '''x'' || n';
      END CASE;
      IF p_type = 'NUMBER' AND p_rule <> 'KEEP' THEN
         RETURN 'n';
      ELSIF p_type = 'DATE' AND p_rule <> 'KEEP' THEN
         RETURN 'TRUNC(SYSDATE) - n';
      END IF;
      RETURN v;
   END expr;

   -- The value of a column on a row that no [only-if] targets.
   FUNCTION generic(p_tab VARCHAR2, p_col VARCHAR2, p_type VARCHAR2, p_is_key VARCHAR2, p_not_null VARCHAR2) RETURN VARCHAR2 IS
      v_rule VARCHAR2(30);
      v_cat  VARCHAR2(30);
      v_opts VARCHAR2(2000);
   BEGIN
      IF p_is_key = 'Y' THEN
         RETURN CASE WHEN p_type = 'NUMBER' THEN '99' ELSE '''FX_OTHER_KEY''' END;
      END IF;
      BEGIN
         SELECT rule, cat, opts INTO v_rule, v_cat, v_opts FROM (
            SELECT rule, cat, opts FROM epf_fixture.inv
             WHERE tab = p_tab AND col = p_col AND NVL(opts, ' ') NOT LIKE '%only-if:%' ORDER BY seq)
          WHERE ROWNUM = 1;
      EXCEPTION
         WHEN NO_DATA_FOUND THEN
            -- Only [only-if] rows: a row of no listed key has no value (a value
            -- under an unknown key is a finding the run stops on).
            RETURN CASE WHEN p_not_null = 'N' THEN 'NULL' WHEN p_type = 'NUMBER' THEN 'n' ELSE '''other value '' || n' END;
      END;
      RETURN expr(p_tab, p_col, v_rule, v_cat, v_opts, p_type, p_not_null);
   END generic;

   PROCEDURE insert_rows(p_tab VARCHAR2, p_rows NUMBER, p_set_col VARCHAR2 DEFAULT NULL, p_set_expr VARCHAR2 DEFAULT NULL,
                         p_key_col VARCHAR2 DEFAULT NULL, p_key VARCHAR2 DEFAULT NULL) IS
      v_cols VARCHAR2(32767);
      v_vals VARCHAR2(32767);
      v_e    VARCHAR2(32767);
   BEGIN
      FOR c IN (SELECT * FROM epf_fixture.cols WHERE tab = p_tab ORDER BY is_pk DESC, seq) LOOP
         IF c.is_pk = 'Y' THEN
            v_e := 'n';
         ELSIF c.col = p_set_col THEN
            v_e := p_set_expr;
         ELSIF c.col = p_key_col THEN
            v_e := p_key;
         ELSE
            v_e := generic(p_tab, c.col, c.dtype, c.is_key, c.not_null);
         END IF;
         v_cols := v_cols || CASE WHEN v_cols IS NOT NULL THEN ', ' END || '"' || UPPER(c.col) || '"';
         v_vals := v_vals || CASE WHEN v_vals IS NOT NULL THEN ', ' END || v_e;
      END LOOP;
      EXECUTE IMMEDIATE 'INSERT INTO oppayments."' || UPPER(p_tab) || '" (' || v_cols || ') SELECT ' || v_vals
                     || ' FROM (SELECT ' || v_next || ' + LEVEL n FROM dual CONNECT BY LEVEL <= ' || p_rows || ')';
      v_next := v_next + p_rows;
   EXCEPTION
      WHEN OTHERS THEN
         DBMS_OUTPUT.PUT_LINE('FIXTURE insert failed on ' || p_tab || ': ' || SQLERRM);
         DBMS_OUTPUT.PUT_LINE(SUBSTR(v_vals, 1, 3000));
         RAISE;
   END insert_rows;
BEGIN
   SELECT COUNT(CASE WHEN dom = 'PARTY' THEN 1 END), COUNT(CASE WHEN dom = 'BANK_ACCOUNT' THEN 1 END)
     INTO v_party, v_acct FROM epf_fixture.pool;

   FOR t IN (SELECT DISTINCT tab FROM epf_fixture.cols ORDER BY tab) LOOP
      v_next := 0;
      DECLARE
         v_kv NUMBER;
      BEGIN
         SELECT COUNT(*) INTO v_kv FROM epf_fixture.inv WHERE tab = t.tab AND opts LIKE '%only-if:%';
         IF v_kv = 0 THEN
            insert_rows(t.tab, CASE t.tab WHEN 'payment' THEN 3000 WHEN 'bulk_payment' THEN 300
                                          WHEN 'payment_archive' THEN 600 WHEN 'admin_template' THEN 60
                                          WHEN 'admin_user' THEN 25 ELSE 40 END);
         ELSE
            FOR r IN (SELECT i.*, LOWER(REGEXP_SUBSTR(opts, '\[only-if:\s*([a-z0-9_]+)', 1, 1, 'i', 1)) key_col,
                             LOWER(REGEXP_SUBSTR(opts, '\[only-if:\s*[a-z0-9_]+\s+(not in|in|like)', 1, 1, 'i', 1)) op,
                             REGEXP_SUBSTR(opts, '\[only-if:[^(]*\(([^)]*)\)', 1, 1, 'i', 1) keys
                        FROM epf_fixture.inv i WHERE tab = t.tab AND opts LIKE '%only-if:%' ORDER BY seq) LOOP
               DECLARE
                  v_type VARCHAR2(40);
                  v_nn   VARCHAR2(1);
                  v_key  VARCHAR2(400);
               BEGIN
                  SELECT dtype, not_null INTO v_type, v_nn FROM epf_fixture.cols WHERE tab = t.tab AND col = r.col;
                  IF r.op = 'not in' THEN
                     insert_rows(t.tab, 3, r.col, expr(t.tab, r.col, r.rule, r.cat, r.opts, v_type, v_nn), r.key_col, '''FX_OTHER_KEY''');
                  ELSE
                     FOR k IN 1 .. REGEXP_COUNT(r.keys, '[^,]+') LOOP
                        v_key := TRIM(REGEXP_SUBSTR(r.keys, '[^,]+', 1, k));
                        IF r.op = 'like' THEN
                           v_key := REPLACE(v_key, '%', 'fx');
                        END IF;
                        insert_rows(t.tab, 3, r.col, expr(t.tab, r.col, r.rule, r.cat, r.opts, v_type, v_nn),
                                    r.key_col, '''' || REPLACE(v_key, '''', '''''') || '''');
                     END LOOP;
                  END IF;
               END;
            END LOOP;
            insert_rows(t.tab, 4);
         END IF;
      END;
   END LOOP;
   COMMIT;
END;
/

-- ----------------------------------------------------------------------------
-- 7. Current hashes, as the application leaves them.
-- ----------------------------------------------------------------------------
-- Computed first, then written: a function that reads the table it updates would be mutating.
DECLARE
   TYPE t_ids IS TABLE OF NUMBER;
   TYPE t_hashes IS TABLE OF VARCHAR2(128);
   v_ids    t_ids;
   v_hashes t_hashes;
BEGIN
   SELECT payment_id, oppayments.payment_utils.GetPaymentHash(TO_CHAR(payment_id))
     BULK COLLECT INTO v_ids, v_hashes FROM oppayments.payment;
   FORALL i IN 1 .. v_ids.COUNT
      UPDATE oppayments.payment SET hashcode = v_hashes(i) WHERE payment_id = v_ids(i);
   SELECT bulk_payment_id, oppayments.payment_utils.GetBulkPaymentHash(TO_CHAR(bulk_payment_id))
     BULK COLLECT INTO v_ids, v_hashes FROM oppayments.bulk_payment;
   FORALL i IN 1 .. v_ids.COUNT
      UPDATE oppayments.bulk_payment SET hashcode = v_hashes(i) WHERE bulk_payment_id = v_ids(i);
   FOR t IN (SELECT c.tab, p.col pk FROM epf_fixture.cols c JOIN epf_fixture.cols p ON p.tab = c.tab AND p.is_pk = 'Y'
              WHERE c.col = 'hashcode' AND c.tab NOT IN ('payment', 'bulk_payment')) LOOP
      EXECUTE IMMEDIATE 'SELECT "' || UPPER(t.pk) || '", oppayments.epf_utils.GetDataHashCode("' || UPPER(t.pk) || '", '''
                     || UPPER(t.pk) || ''', ''' || UPPER(t.tab) || ''') FROM oppayments."' || UPPER(t.tab) || '"'
         BULK COLLECT INTO v_ids, v_hashes;
      FORALL i IN 1 .. v_ids.COUNT
         EXECUTE IMMEDIATE 'UPDATE oppayments."' || UPPER(t.tab) || '" SET hashcode = :1 WHERE "' || UPPER(t.pk) || '" = :2'
            USING v_hashes(i), v_ids(i);
   END LOOP;
   COMMIT;
END;
/

-- ----------------------------------------------------------------------------
-- 8. Application-style UPDATE triggers: they log to epf_fixture.trigger_log, so
--    a trigger EPF failed to disable shows up there. One stays disabled: EPF
--    must leave it disabled.
-- ----------------------------------------------------------------------------
DECLARE
   v NUMBER;
BEGIN
   FOR t IN (SELECT column_value tab FROM TABLE(sys.odcivarchar2list(
               'PAYMENT', 'BULK_PAYMENT', 'ADMIN_TEMPLATE', 'PAYMENT_ARCHIVE', 'REF_BANK_ACCOUNT', 'FILE_DISPATCHING',
               'IMPORT_AUDIT', 'TRANSMISSION_CONTRACT', 'USER_SETTING', 'REF_TIERS', 'CONFIRMATION_EXCHANGE_AUDIT'))) LOOP
      SELECT COUNT(*) INTO v FROM dba_tables WHERE owner = 'OPPAYMENTS' AND table_name = t.tab;
      IF v = 1 THEN
         EXECUTE IMMEDIATE 'CREATE OR REPLACE TRIGGER oppayments."TRG_FX_' || SUBSTR(t.tab, 1, 100) || '_UPD"'
            || ' BEFORE UPDATE ON oppayments."' || t.tab || '" FOR EACH ROW'
            || ' BEGIN INSERT INTO epf_fixture.trigger_log (tab, trg) VALUES (''' || t.tab || ''', ''TRG_FX_' || SUBSTR(t.tab, 1, 100) || '_UPD''); END;';
      END IF;
   END LOOP;
   EXECUTE IMMEDIATE 'CREATE OR REPLACE TRIGGER oppayments.trg_fx_payment_off BEFORE UPDATE ON oppayments.payment FOR EACH ROW'
      || ' BEGIN INSERT INTO epf_fixture.trigger_log (tab, trg) VALUES (''PAYMENT'', ''TRG_FX_PAYMENT_OFF''); END;';
   EXECUTE IMMEDIATE 'ALTER TRIGGER oppayments.trg_fx_payment_off DISABLE';
END;
/

BEGIN
   DBMS_STATS.GATHER_SCHEMA_STATS('OPPAYMENTS');
END;
/

SET HEADING OFF PAGESIZE 0
SELECT 'FIXTURE|TABLES|' || COUNT(*) FROM dba_tables WHERE owner = 'OPPAYMENTS';
SELECT 'FIXTURE|ROWS|' || SUM(num_rows) FROM dba_tables WHERE owner = 'OPPAYMENTS';
SELECT 'FIXTURE|INVALID|' || COUNT(*) FROM dba_objects WHERE owner = 'OPPAYMENTS' AND status <> 'VALID';
