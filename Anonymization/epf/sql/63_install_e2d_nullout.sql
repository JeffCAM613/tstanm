-- ============================================================================
-- EPF-E2d-1: NULL_OUT of free text, file names and LOBs
-- ============================================================================
-- Install after 10_create_metadata_schema.sql and 30_install_engine.sql.
-- Usage: @epf/sql/63_install_e2d_nullout.sql ANON_META OPPAYMENTS
--
-- Empties every inventory NULL_OUT column that is not key-scoped, the way OP does:
--   nullable column                       -> NULL (a LOB included; emptied only, no space reclaim)
--   NOT NULL text column                  -> SUBSTR('ANONYMIZED', 1, width)
--   NOT NULL text column in a unique key  -> the row's ROWID text (width of 18 or more)
--   NOT NULL LOB column                   -> an empty LOB (EMPTY_CLOB() or EMPTY_BLOB())
--   NOT NULL column of another type, or a unique NOT NULL column narrower than 18 -> blocks the run
-- Columns marked with the PAYMENT_BANK_DETAILS switch follow the run's Y or N answer
-- (N keeps them and the run reports INCOMPLETE). Tables and columns absent on a
-- database are skipped. The hashes the changes feed are refreshed last: payments
-- and bulks as in E2b, and the data hash of every changed table that has one.
-- ============================================================================

DEFINE meta_owner = &1
DEFINE epf_owner = &2

SET SERVEROUTPUT ON SIZE UNLIMITED FORMAT WRAPPED
SET FEEDBACK OFF
SET VERIFY OFF
SET ECHO OFF
SET DEFINE ON
WHENEVER SQLERROR EXIT SQL.SQLCODE

CREATE OR REPLACE PACKAGE &epf_owner..epf_e2d_nullout AUTHID DEFINER AS
   -- The tables this step may change, comma separated (for the runner's trigger guard).
   FUNCTION table_list RETURN VARCHAR2;

   -- Inside a DRYRUN: blocks on a column it cannot empty, counts the populated values
   -- per column, times an emptying sample on the LOB tables (rolled back), changes nothing.
   PROCEDURE rehearse(p_run_id IN NUMBER, p_mask_bank_details IN VARCHAR2);

   -- Empties the columns, verifies, refreshes hashes and commits.
   PROCEDURE apply_nullout(p_run_id IN NUMBER, p_mask_bank_details IN VARCHAR2);
END epf_e2d_nullout;
/

SHOW ERRORS PACKAGE &epf_owner..epf_e2d_nullout

CREATE OR REPLACE PACKAGE BODY &epf_owner..epf_e2d_nullout AS
   c_meta_owner CONSTANT VARCHAR2(128) := UPPER('&meta_owner');
   c_epf_owner  CONSTANT VARCHAR2(128) := UPPER('&epf_owner');
   c_marker     CONSTANT VARCHAR2(10) := 'ANONYMIZED';
   c_sample     CONSTANT PLS_INTEGER := 2000;

   TYPE t_col IS RECORD (
      tab      VARCHAR2(30),
      col      VARCHAR2(30),
      bank     BOOLEAN,
      present  BOOLEAN,
      dtype    VARCHAR2(30),
      nullable VARCHAR2(1),
      width    NUMBER,
      uniq     BOOLEAN,
      is_text  BOOLEAN,
      is_lob   BOOLEAN,
      act      VARCHAR2(10));   -- NULL, MARKER, ROWID, EMPTY or BLOCK
   TYPE t_cols IS TABLE OF t_col;
   TYPE t_names IS TABLE OF VARCHAR2(30);
   g_cols   t_cols;
   g_tables t_names;

   PROCEDURE add_cols(p_tab IN VARCHAR2, p_cols IN VARCHAR2, p_bank IN BOOLEAN) IS
      v_name  VARCHAR2(30);
      i       PLS_INTEGER := 1;
      v_count PLS_INTEGER;
   BEGIN
      LOOP
         v_name := REGEXP_SUBSTR(p_cols, '[^,]+', 1, i);
         EXIT WHEN v_name IS NULL;
         i := i + 1;
         g_cols.EXTEND;
         g_cols(g_cols.COUNT).tab := p_tab;
         g_cols(g_cols.COUNT).col := v_name;
         g_cols(g_cols.COUNT).bank := p_bank;
         SELECT COUNT(*) INTO v_count FROM all_tab_columns
          WHERE owner = c_epf_owner AND table_name = p_tab AND column_name = v_name;
         g_cols(g_cols.COUNT).present := v_count = 1;
         IF v_count = 1 THEN
            SELECT data_type, nullable, NVL(char_length, data_length)
              INTO g_cols(g_cols.COUNT).dtype, g_cols(g_cols.COUNT).nullable, g_cols(g_cols.COUNT).width
              FROM all_tab_columns
             WHERE owner = c_epf_owner AND table_name = p_tab AND column_name = v_name;
            g_cols(g_cols.COUNT).is_text := g_cols(g_cols.COUNT).dtype IN ('VARCHAR2', 'CHAR', 'NVARCHAR2', 'NCHAR');
            g_cols(g_cols.COUNT).is_lob := g_cols(g_cols.COUNT).dtype IN ('CLOB', 'NCLOB', 'BLOB');
            SELECT COUNT(*) INTO v_count FROM all_ind_columns ic
              JOIN all_indexes ix ON ix.owner = ic.index_owner AND ix.index_name = ic.index_name
             WHERE ic.table_owner = c_epf_owner AND ic.table_name = p_tab AND ic.column_name = v_name
               AND ix.uniqueness = 'UNIQUE';
            g_cols(g_cols.COUNT).uniq := v_count > 0;
            g_cols(g_cols.COUNT).act :=
               CASE WHEN g_cols(g_cols.COUNT).nullable = 'Y' THEN 'NULL'
                    WHEN g_cols(g_cols.COUNT).is_lob THEN 'EMPTY'
                    WHEN NOT g_cols(g_cols.COUNT).is_text THEN 'BLOCK'
                    WHEN g_cols(g_cols.COUNT).uniq THEN CASE WHEN g_cols(g_cols.COUNT).width >= 18 THEN 'ROWID' ELSE 'BLOCK' END
                    ELSE 'MARKER' END;
            IF g_tables IS NULL OR p_tab NOT MEMBER OF g_tables THEN
               g_tables.EXTEND;
               g_tables(g_tables.COUNT) := p_tab;
            END IF;
         END IF;
      END LOOP;
   END add_cols;

   -- 0.9.4: the NULL_OUT rows of the site inventory (source CUSTOM) with no
   -- [only-if] (a field of a key/value table is the key/value part's) that
   -- load_cols does not hold: a column of this site. [switch: PAYMENT_BANK_DETAILS]
   -- follows the run's answer for the bank details, as those columns do. A site row
   -- cannot take a column out of this part.
   PROCEDURE add_site_cols IS
      c      SYS_REFCURSOR;
      v_tab  VARCHAR2(128);
      v_col  VARCHAR2(128);
      v_note VARCHAR2(4000);
      v_dup  BOOLEAN;
   BEGIN
      OPEN c FOR 'SELECT UPPER(table_name), UPPER(column_name), notes FROM ' || c_meta_owner || '.epf_item'
              || ' WHERE source = ''CUSTOM'' AND UPPER(rule) = ''NULL_OUT'' AND column_name <> ''*'' ORDER BY seq';
      LOOP
         FETCH c INTO v_tab, v_col, v_note;
         EXIT WHEN c%NOTFOUND;
         IF NOT REGEXP_LIKE(NVL(v_note, ' '), '\[\s*only-if\s*[:=]', 'i') AND LENGTH(v_tab) <= 30 AND LENGTH(v_col) <= 30 THEN
            v_dup := FALSE;
            FOR i IN 1 .. g_cols.COUNT LOOP
               IF g_cols(i).tab = v_tab AND g_cols(i).col = v_col THEN
                  v_dup := TRUE;
               END IF;
            END LOOP;
            IF NOT v_dup THEN
               add_cols(v_tab, v_col, REGEXP_LIKE(NVL(v_note, ' '), '\[\s*switch\s*[:=]\s*payment_bank_details\s*\]', 'i'));
            END IF;
         END IF;
      END LOOP;
      CLOSE c;
   END add_site_cols;

   -- Mirrors the non-key NULL_OUT rows of config/inventory_epf.csv, grouped by
   -- table and by whether they follow the PAYMENT_BANK_DETAILS switch; then
   -- (0.9.4) adds those of the site inventory it does not hold.
   PROCEDURE load_cols IS
   BEGIN
      g_cols := t_cols();
      g_tables := t_names();
      add_cols('PAYMENT', 'ENTITY_CODEBIS,ENTITY_BANK_CODEBIS,ENTITY_ACCOUNT_CODEBIS,PORTFOLIO_CODEBIS,SUBSIDIARY_CODEBIS,'
         || 'SUBSIDIARY_ACCOUNT_CODEBIS,SUBSIDIARY_DESCRIPTION,SUBSIDIARY_ADDRESS1,SUBSIDIARY_ADDRESS2,SUBSIDIARY_ADDRESS3,'
         || 'SUBSIDIARY_ADDRESS4,SUBSIDIARY_ADDRESS5,GED_LINK', FALSE);
      add_cols('PAYMENT', 'BENEF_ACCOUNT_DESCRIPTION,SUBSIDIARY_ACCOUNT_DESCRIPTION,SUBSIDIARY_ACCOUNT_BBAN,SUBSIDIARY_ACCOUNT_IBAN', TRUE);
      add_cols('BULK_PAYMENT', 'ENTITY_CODEBIS,ENTITY_BANK_CODEBIS,ENTITY_ACCOUNT_CODEBIS,PORTFOLIO_CODEBIS,TRANSMISSION_MESSAGE_DIGEST,'
         || 'TRANSMISSION_COMPAGNION_DIGEST,LAST_COMMENT', FALSE);
      add_cols('ADMIN_TEMPLATE', 'BENEFICIARY_CODEBIS,BENEF_BANK_CODEBIS,BENEF_ACCOUNT_CODEBIS,FINAL_CORRESP_CODEBIS,INTERM_CORRESP_CODEBIS,'
         || 'SUBSIDIARY_CODEBIS,SUBSIDIARY_ACCOUNT_CODEBIS,INTERM_CORRESP_DESCRIPTION,SUBSIDIARY_DESCRIPTION,'
         || 'FINAL_CORRESP_ADDRESS1,FINAL_CORRESP_ADDRESS2,FINAL_CORRESP_ADDRESS3,FINAL_CORRESP_ADDRESS5,'
         || 'INTERM_CORRESP_ADDRESS1,INTERM_CORRESP_ADDRESS2,INTERM_CORRESP_ADDRESS3,INTERM_CORRESP_ADDRESS4,'
         || 'INTERM_CORRESP_ADDRESS5,SUBSIDIARY_ADDRESS1,SUBSIDIARY_ADDRESS2,SUBSIDIARY_ADDRESS3,SUBSIDIARY_ADDRESS4,'
         || 'SUBSIDIARY_ADDRESS5,REMITTANCE_INFO,REMITTANCE_ID,BILL_NUMBER,REFERRED_DOC', FALSE);
      add_cols('ADMIN_TEMPLATE', 'BENEF_ACCOUNT_DESCRIPTION,SUBSIDIARY_ACCOUNT_DESCRIPTION,BENEF_ACCOUNT_BBAN,SUBSIDIARY_ACCOUNT_BBAN,'
         || 'BENEF_ACCOUNT_IBAN,SUBSIDIARY_ACCOUNT_IBAN', TRUE);
      add_cols('BULK_SIGNATURE', 'SIGNATURE_CERTIFICATE,SIGNATURE_CONTENT,CERTIFICATE_SUBJECT_DN,CERTIFICATE_SERIAL_NUMBER,CERTIFICATE_ISSUER,'
         || 'SIGNATURE_KEY', FALSE);
      add_cols('INVOICE', 'GED_LINK', FALSE);
      add_cols('PAYMENT_ARCHIVE', 'BENEF_DESCRIPTION,BENEF_ADDRESS1,BENEF_ADDRESS2,BENEF_ADDRESS3,BENEF_ADDRESS4,BENEF_ADDRESS5,'
         || 'BENEF_BANK_ADDRESS1,BENEF_BANK_ADDRESS2,BENEF_BANK_ADDRESS3,BENEF_BANK_ADDRESS4,BENEF_BANK_ADDRESS5,'
         || 'BENEF_BANK_DESCRIPTION,PAYMENT_SHORT_COMMENT,PAYMENT_LONG_COMMENT', FALSE);
      add_cols('PAYMENT_ARCHIVE', 'BENEF_ACCOUNT_DESCRIPTION,BENEF_ACCOUNT_BBAN,BENEF_ACCOUNT_IBAN', TRUE);
      add_cols('DIRECTORY_DISPATCHING', 'DISPATCHING_DIRECTORY,BREAKDOWN_CONTENT', FALSE);
      add_cols('TRANSMISSION_EXECUTION_AUDIT', 'MESSAGE', FALSE);
      add_cols('FILE_DISPATCHING', 'FILE_CONTENT', FALSE);
      add_cols('IMPORT_AUDIT', 'MESSAGE', FALSE);
      add_cols('IMPORT_AUDIT_MESSAGES', 'IMPORT_REF,MESSAGE,IMPORT_VALUE', FALSE);
      add_cols('IMPORT_AUDIT_MESSAGES', 'IBAN', TRUE);
      add_cols('CONFIRMATION_EXCHANGE_AUDIT', 'MESSAGE,LONG_COMMENT', FALSE);
      add_cols('FILE_INTEGRATION', 'FILE_CONTENT,CONTENT_TO_SIGN', FALSE);
      add_cols('IMPORT_AUDIT_ERROR', 'IMPORT_REF,MESSAGE', FALSE);
      add_cols('TRANSMISSION_EXCEPTION', 'ERROR_TEXT', FALSE);
      add_cols('ATTACHMENT', 'ATTACHMENT_NAME,ATTACHMENT_CONTENT', FALSE);
      add_cols('REST_API_CLIENT_MESSAGE', 'MESSAGE_DESCRIPTION,PROCESSING_ERROR_MESSAGE', FALSE);
      add_cols('TRANSMISSION_LOG', 'TR_LOG', FALSE);
      add_cols('PAYMENT_AUDIT', 'AUDIT_COMMENT', FALSE);
      add_cols('WEB_LOG', 'MACHINE', FALSE);
      add_cols('AUDIT_TRAIL', 'AUDIT_COMMENT,REMOTE_ADDRESS', FALSE);
      add_cols('AUDIT_ARCHIVE', 'ARCHIVE_XML_SNAPSHOT', FALSE);
      add_cols('WEB_HISTO_PASSWORD', 'PASSWORD,USERCODE', FALSE);
      add_cols('OIDC_REQUEST_TOKEN', 'TOKEN,EXTERNAL_LOGIN', FALSE);
      add_cols('PAYMENT_AUDIT_ARCHIVE', 'AUDIT_COMMENT', FALSE);
      add_cols('SPEC_LOG', 'ERRMESS,MACHINE', FALSE);
      add_cols('TEMP', 'LOG,TEMP,SMALLLOG,MACHINE', FALSE);
      add_cols('ADMIN_USER', 'EMAIL,EXTERNAL_LOGIN,PHONE,FAX,ADDR_LINE1,ADDR_LINE2,ADDR_LINE3,POST_CODE', FALSE);
      add_cols('ADMIN_PERIMETER', 'DESCRIPTION', FALSE);
      add_cols('APPROBATION_GROUP', 'DESCRIPTION', FALSE);
      add_cols('NOTIFICATION_RULES', 'DESCRIPTION', FALSE);
      add_cols('NOTIFICATION_LIST', 'DESCRIPTION', FALSE);
      add_cols('MANDATORY_SIGNERS', 'TITLE', FALSE);
      add_cols('NOTIFICATION_USER', 'NOTIFICATION_MAIL,DESCRIPTION', FALSE);
      add_cols('REF_BANK_ACCOUNT', 'DESCRIPTION', FALSE);
      add_cols('REF_TIERS', 'CODE,DESCRIPTION,ADRESSE1,ADRESSE2,ADRESSE3,POSTAL_CODE,TOWN,CTRYSUBDVSN', FALSE);
      add_cols('REF_BANK_BRANCHE', 'DESCRIPTION,ADRESSE1,ADRESSE2,ADRESSE3,POSTAL_CODE,TOWN,CTRYSUBDVSN', FALSE);
      add_cols('REF_BANK_BRANCHE', 'CLEAR_CODE_BANK_ID', TRUE);
      add_cols('TRANSMISSION_CONTRACT', 'DESCRIPTION', FALSE);
      add_site_cols;
   END load_cols;

   FUNCTION table_list RETURN VARCHAR2 IS
      v_list VARCHAR2(4000);
   BEGIN
      load_cols;
      FOR i IN 1 .. g_tables.COUNT LOOP
         v_list := v_list || CASE WHEN i > 1 THEN ',' END || g_tables(i);
      END LOOP;
      RETURN v_list;
   END table_list;

   PROCEDURE log_step(
      p_run_id  IN NUMBER,
      p_phase   IN VARCHAR2,
      p_object  IN VARCHAR2,
      p_status  IN VARCHAR2,
      p_rows    IN NUMBER,
      p_message IN VARCHAR2 DEFAULT NULL) IS
      PRAGMA AUTONOMOUS_TRANSACTION;
   BEGIN
      EXECUTE IMMEDIATE 'INSERT INTO ' || c_meta_owner || '.epf_step_log'
         || ' (run_id, step_id, phase, object_name, rule, status, rows_affected, message)'
         || ' VALUES (:1, ' || c_meta_owner || '.seq_epf_step_log.NEXTVAL,'
         || ' :2, :3, ''NULL_OUT'', :4, :5, :6)'
         USING p_run_id, p_phase, p_object, p_status, p_rows, SUBSTR(p_message, 1, 4000);
      COMMIT;
      DBMS_OUTPUT.PUT_LINE('EPF_E2D|' || p_phase || '|' || p_object || '|' || p_status
                           || '|rows=' || TO_CHAR(p_rows)
                           || CASE WHEN p_message IS NOT NULL THEN '|' || p_message END);
   END log_step;

   FUNCTION seconds_since(p_start IN PLS_INTEGER) RETURN VARCHAR2 IS
   BEGIN
      RETURN 'elapsed_s=' || TO_CHAR((DBMS_UTILITY.GET_TIME - p_start) / 100);
   END seconds_since;

   -- An error that ends the session or cancels the call: never one row's failure.
   FUNCTION fatal(p_code IN PLS_INTEGER) RETURN BOOLEAN IS
   BEGIN
      RETURN p_code IN (-28, -1012, -1013, -1089, -3113, -3114, -3135);
   END fatal;

   FUNCTION valid_choice(p_choice IN VARCHAR2) RETURN VARCHAR2 IS
   BEGIN
      IF p_choice IS NULL OR UPPER(TRIM(p_choice)) NOT IN ('Y', 'N') THEN
         RAISE_APPLICATION_ERROR(-20981,
            'PAYMENT_BANK_DETAILS must be given as Y (empty the bank details) or N (keep them); there is no default.');
      END IF;
      RETURN UPPER(TRIM(p_choice));
   END valid_choice;

   FUNCTION active(p_col IN t_col, p_mask IN VARCHAR2) RETURN BOOLEAN IS
   BEGIN
      RETURN p_col.present AND NOT (p_col.bank AND p_mask = 'N');
   END active;

   -- SQL expression that empties one column.
   FUNCTION value_sql(p_col IN t_col) RETURN VARCHAR2 IS
   BEGIN
      RETURN CASE p_col.act
                WHEN 'NULL' THEN 'NULL'
                WHEN 'MARKER' THEN 'SUBSTR(''' || c_marker || ''', 1, ' || p_col.width || ')'
                WHEN 'EMPTY' THEN CASE WHEN p_col.dtype = 'BLOB' THEN 'EMPTY_BLOB()' ELSE 'EMPTY_CLOB()' END
                ELSE 'ROWIDTOCHAR(t.ROWID)' END;
   END value_sql;

   -- SQL condition: the column still holds something to empty.
   FUNCTION populated_sql(p_col IN t_col) RETURN VARCHAR2 IS
   BEGIN
      RETURN CASE p_col.act
                WHEN 'NULL' THEN 't.' || p_col.col || ' IS NOT NULL'
                WHEN 'MARKER' THEN '(t.' || p_col.col || ' IS NOT NULL AND t.' || p_col.col
                                   || ' <> SUBSTR(''' || c_marker || ''', 1, ' || p_col.width || '))'
                WHEN 'EMPTY' THEN 'DBMS_LOB.GETLENGTH(t.' || p_col.col || ') > 0'
                ELSE '(t.' || p_col.col || ' IS NOT NULL AND t.' || p_col.col || ' <> ROWIDTOCHAR(t.ROWID))' END;
   END populated_sql;

   FUNCTION table_where(p_tab IN VARCHAR2, p_mask IN VARCHAR2) RETURN VARCHAR2 IS
      v_where VARCHAR2(32000);
   BEGIN
      FOR i IN 1 .. g_cols.COUNT LOOP
         IF g_cols(i).tab = p_tab AND active(g_cols(i), p_mask) THEN
            v_where := v_where || CASE WHEN v_where IS NOT NULL THEN ' OR ' END || populated_sql(g_cols(i));
         END IF;
      END LOOP;
      RETURN v_where;
   END table_where;

   -- A column the run cannot empty safely blocks it before any change.
   FUNCTION check_columns(p_run_id IN NUMBER) RETURN PLS_INTEGER IS
      v_blocked PLS_INTEGER := 0;
   BEGIN
      FOR i IN 1 .. g_cols.COUNT LOOP
         IF g_cols(i).present AND g_cols(i).act = 'BLOCK' THEN
            v_blocked := v_blocked + 1;
            log_step(p_run_id, 'NULL_CHECK', LOWER(g_cols(i).tab || '.' || g_cols(i).col), 'BLOCK', 0,
                     'NOT NULL ' || g_cols(i).dtype || CASE WHEN g_cols(i).uniq THEN ' in a unique key, width ' || g_cols(i).width END
                     || ': cannot be emptied safely');
         END IF;
      END LOOP;
      RETURN v_blocked;
   END check_columns;

   PROCEDURE count_columns(p_run_id IN NUMBER, p_mask IN VARCHAR2) IS
      v_count NUMBER;
      v_start PLS_INTEGER;
      c       t_col;
   BEGIN
      FOR i IN 1 .. g_cols.COUNT LOOP
         c := g_cols(i);
         IF NOT c.present THEN
            log_step(p_run_id, 'NULL_COUNT', LOWER(c.tab || '.' || c.col), 'SKIPPED', 0, 'Column not present in ' || c_epf_owner || '.');
            CONTINUE;
         END IF;
         v_start := DBMS_UTILITY.GET_TIME;
         EXECUTE IMMEDIATE 'SELECT COUNT(*) FROM ' || c_epf_owner || '.' || c.tab || ' t WHERE ' || populated_sql(c) INTO v_count;
         log_step(p_run_id, 'NULL_COUNT', LOWER(c.tab || '.' || c.col),
                  CASE WHEN c.bank AND p_mask = 'N' THEN 'DISABLED' ELSE 'OK' END, v_count,
                  c.act || ' ' || c.dtype || CASE WHEN c.bank THEN ' PAYMENT_BANK_DETAILS=' || p_mask END || ' ' || seconds_since(v_start));
      END LOOP;
   END count_columns;

   -- Times the emptying of a few rows of each LOB table that has no enabled UPDATE trigger, then rolls back.
   PROCEDURE time_lob_samples(p_run_id IN NUMBER, p_mask IN VARCHAR2) IS
      v_done   t_names := t_names();
      v_set    VARCHAR2(8000);
      v_rows   NUMBER;
      v_total  NUMBER;
      v_start  PLS_INTEGER;
      v_trg    PLS_INTEGER;
   BEGIN
      FOR i IN 1 .. g_cols.COUNT LOOP
         IF g_cols(i).present AND g_cols(i).is_lob AND active(g_cols(i), p_mask) AND g_cols(i).tab NOT MEMBER OF v_done THEN
            v_done.EXTEND;
            v_done(v_done.COUNT) := g_cols(i).tab;
            SELECT COUNT(*) INTO v_trg FROM all_triggers
             WHERE owner = c_epf_owner AND table_name = g_cols(i).tab AND status = 'ENABLED' AND triggering_event LIKE '%UPDATE%';
            IF v_trg > 0 THEN
               log_step(p_run_id, 'NULL_SAMPLE', LOWER(g_cols(i).tab), 'SKIPPED', 0, 'enabled UPDATE trigger: not sampled');
               CONTINUE;
            END IF;
            v_set := NULL;
            FOR j IN 1 .. g_cols.COUNT LOOP
               -- Every column the run empties, as apply_nullout sets it: a NOT NULL LOB gets
               -- an empty LOB (act EMPTY), so a table whose only LOB is NOT NULL is sampled too.
               IF g_cols(j).tab = g_cols(i).tab AND active(g_cols(j), p_mask) THEN
                  v_set := v_set || CASE WHEN v_set IS NOT NULL THEN ', ' END || 't.' || g_cols(j).col || ' = ' || value_sql(g_cols(j));
               END IF;
            END LOOP;
            SAVEPOINT e2d_sample;
            v_start := DBMS_UTILITY.GET_TIME;
            EXECUTE IMMEDIATE 'UPDATE ' || c_epf_owner || '.' || g_cols(i).tab || ' t SET ' || v_set
               || ' WHERE ROWNUM <= ' || c_sample || ' AND (' || table_where(g_cols(i).tab, p_mask) || ')';
            v_rows := SQL%ROWCOUNT;
            ROLLBACK TO SAVEPOINT e2d_sample;
            EXECUTE IMMEDIATE 'SELECT COUNT(*) FROM ' || c_epf_owner || '.' || g_cols(i).tab || ' t WHERE ' || table_where(g_cols(i).tab, p_mask) INTO v_total;
            log_step(p_run_id, 'NULL_SAMPLE', LOWER(g_cols(i).tab), 'OK', v_rows,
                     'sample of ' || v_rows || ' rows emptied and rolled back in '
                     || TO_CHAR((DBMS_UTILITY.GET_TIME - v_start) / 100) || ' s; rows to empty ' || v_total
                     || '; estimate ' || TO_CHAR(ROUND((DBMS_UTILITY.GET_TIME - v_start) / 100 * v_total / GREATEST(v_rows, 1))) || ' s');
         END IF;
      END LOOP;
   END time_lob_samples;

   FUNCTION table_has_hash(p_tab IN VARCHAR2) RETURN BOOLEAN IS
      v_count PLS_INTEGER;
   BEGIN
      SELECT COUNT(*) INTO v_count FROM all_tab_columns
       WHERE owner = c_epf_owner AND table_name = p_tab AND column_name = 'HASHCODE';
      RETURN v_count = 1;
   END table_has_hash;

   FUNCTION pk_column(p_tab IN VARCHAR2) RETURN VARCHAR2 IS
      v_col VARCHAR2(128);
   BEGIN
      SELECT cc.column_name INTO v_col
        FROM all_constraints c
        JOIN all_cons_columns cc ON cc.owner = c.owner AND cc.constraint_name = c.constraint_name
       WHERE c.owner = c_epf_owner AND c.table_name = p_tab AND c.constraint_type = 'P';
      RETURN v_col;
   EXCEPTION
      WHEN OTHERS THEN
         RETURN NULL;
   END pk_column;

   -- Recomputes the application hashes the emptied columns feed: payments (GetPaymentHash's
   -- formula without its committed OP log rows) and bulks as in E2b and E2c, and the data
   -- hash of each changed table that has one and a single-column primary key. By pages of
   -- 500 primary keys, each committed on a big table (epf_anon_engine.page_done): a run stopped here goes
   -- on after the last page.
   PROCEDURE refresh_hashes(p_run_id IN NUMBER, p_changed IN t_names) IS
      TYPE t_ids IS TABLE OF NUMBER INDEX BY PLS_INTEGER;
      TYPE t_hashes IS TABLE OF VARCHAR2(128) INDEX BY PLS_INTEGER;
      c_first  CONSTANT NUMBER := -1E125;
      v_ids    t_ids;
      v_hashes t_hashes;
      v_char   VARCHAR2(32767);
      v_rows   NUMBER;
      v_read   NUMBER;
      v_last   NUMBER;
      v_failed NUMBER;
      v_start  PLS_INTEGER;
      v_pk     VARCHAR2(128);
      v_tab    VARCHAR2(30);
   BEGIN
      IF 'PAYMENT' MEMBER OF p_changed THEN
         v_start := DBMS_UTILITY.GET_TIME;
         v_rows := 0;
         v_read := 0;
         v_last := epf_anon_engine.page_from('NULLOUT|HASH|PAYMENT', 'PAYMENT');
         LOOP
            EXECUTE IMMEDIATE 'SELECT payment_id FROM ' || c_epf_owner || '.payment WHERE payment_id > :1'
                           || ' ORDER BY payment_id FETCH FIRST 500 ROWS ONLY'
               BULK COLLECT INTO v_ids USING NVL(v_last, c_first);
            EXIT WHEN v_ids.COUNT = 0;
            v_hashes.DELETE;
            FOR i IN 1 .. v_ids.COUNT LOOP
               v_char := payment_utils.getpaymentcharacteristic(TO_CHAR(v_ids(i)));
               IF v_char IS NULL THEN
                  v_hashes(i) := NULL;
               ELSE
                  v_hashes(i) := LOWER(SUBSTR(RAWTOHEX(UTL_RAW.CAST_TO_RAW(
                     DBMS_OBFUSCATION_TOOLKIT.MD5(input_string => v_char))), 1, 128));
               END IF;
            END LOOP;
            FORALL i IN 1 .. v_ids.COUNT
               UPDATE payment SET hashcode = v_hashes(i)
                WHERE payment_id = v_ids(i) AND v_hashes(i) IS NOT NULL AND NVL(hashcode, CHR(0)) <> v_hashes(i);
            v_rows := v_rows + SQL%ROWCOUNT;
            v_read := v_read + v_ids.COUNT;
            v_last := v_ids(v_ids.COUNT);
            epf_anon_engine.page_done('NULLOUT|HASH|PAYMENT', 'payment hashes', v_last, v_read, v_rows);
         END LOOP;
         epf_anon_engine.page_end('NULLOUT|HASH|PAYMENT');
         log_step(p_run_id, 'NULL_HASH', 'PAYMENT', 'OK', v_rows, seconds_since(v_start));
      END IF;

      IF 'PAYMENT' MEMBER OF p_changed OR 'BULK_PAYMENT' MEMBER OF p_changed THEN
         v_start := DBMS_UTILITY.GET_TIME;
         v_rows := 0;
         v_read := 0;
         v_last := epf_anon_engine.page_from('NULLOUT|HASH|BULK_PAYMENT', 'BULK_PAYMENT');
         LOOP
            EXECUTE IMMEDIATE 'SELECT bulk_payment_id FROM ' || c_epf_owner || '.bulk_payment WHERE bulk_payment_id > :1'
                           || ' ORDER BY bulk_payment_id FETCH FIRST 500 ROWS ONLY'
               BULK COLLECT INTO v_ids USING NVL(v_last, c_first);
            EXIT WHEN v_ids.COUNT = 0;
            v_hashes.DELETE;
            FOR i IN 1 .. v_ids.COUNT LOOP
               v_hashes(i) := payment_utils.getbulkpaymenthash(TO_CHAR(v_ids(i)));
            END LOOP;
            FORALL i IN 1 .. v_ids.COUNT
               UPDATE bulk_payment SET hashcode = v_hashes(i)
                WHERE bulk_payment_id = v_ids(i) AND v_hashes(i) IS NOT NULL AND NVL(hashcode, CHR(0)) <> v_hashes(i);
            v_rows := v_rows + SQL%ROWCOUNT;
            v_read := v_read + v_ids.COUNT;
            v_last := v_ids(v_ids.COUNT);
            epf_anon_engine.page_done('NULLOUT|HASH|BULK_PAYMENT', 'bulk_payment hashes', v_last, v_read, v_rows);
         END LOOP;
         epf_anon_engine.page_end('NULLOUT|HASH|BULK_PAYMENT');
         log_step(p_run_id, 'NULL_HASH', 'BULK_PAYMENT', 'OK', v_rows, seconds_since(v_start));
      END IF;

      FOR t IN 1 .. p_changed.COUNT LOOP
         v_tab := p_changed(t);
         IF v_tab NOT IN ('PAYMENT', 'BULK_PAYMENT') AND table_has_hash(v_tab) THEN
            v_pk := pk_column(v_tab);
            IF v_pk IS NULL THEN
               log_step(p_run_id, 'NULL_HASH', v_tab, 'SKIPPED', 0, 'no single-column primary key');
               CONTINUE;
            END IF;
            v_start := DBMS_UTILITY.GET_TIME;
            v_rows := 0;
            v_read := 0;
            v_failed := 0;
            v_last := epf_anon_engine.page_from('NULLOUT|HASH|' || v_tab, v_tab);
            LOOP
               EXECUTE IMMEDIATE 'SELECT ' || v_pk || ' FROM ' || c_epf_owner || '.' || v_tab || ' WHERE ' || v_pk
                              || ' > :1 ORDER BY ' || v_pk || ' FETCH FIRST 500 ROWS ONLY'
                  BULK COLLECT INTO v_ids USING NVL(v_last, c_first);
               EXIT WHEN v_ids.COUNT = 0;
               v_hashes.DELETE;
               FOR i IN 1 .. v_ids.COUNT LOOP
                  BEGIN
                     v_hashes(i) := epf_utils.getdatahashcode(v_ids(i), v_pk, v_tab);
                  EXCEPTION
                     WHEN OTHERS THEN
                        IF fatal(SQLCODE) THEN
                           RAISE;
                        END IF;
                        v_hashes(i) := NULL;
                        v_failed := v_failed + 1;
                  END;
               END LOOP;
               FORALL i IN 1 .. v_ids.COUNT
                  EXECUTE IMMEDIATE 'UPDATE ' || c_epf_owner || '.' || v_tab || ' SET hashcode = :1 WHERE ' || v_pk
                     || ' = :2 AND :3 IS NOT NULL AND NVL(hashcode, CHR(0)) <> :4'
                     USING v_hashes(i), v_ids(i), v_hashes(i), v_hashes(i);
               v_rows := v_rows + SQL%ROWCOUNT;
               v_read := v_read + v_ids.COUNT;
               v_last := v_ids(v_ids.COUNT);
               epf_anon_engine.page_done('NULLOUT|HASH|' || v_tab, LOWER(v_tab) || ' hashes', v_last, v_read, v_rows);
            END LOOP;
            epf_anon_engine.page_end('NULLOUT|HASH|' || v_tab);
            log_step(p_run_id, 'NULL_HASH', v_tab, 'OK', v_rows, 'hash_failed=' || v_failed || ' ' || seconds_since(v_start));
            IF v_failed > 0 THEN
               log_step(p_run_id, 'HASH_FAILED', v_tab, 'WARN', v_failed, v_failed || ' row(s) of ' || LOWER(v_tab)
                        || ': the application function could not compute their hash, so they keep the hash they had');
            END IF;
         END IF;
      END LOOP;
   END refresh_hashes;

   -- The hash refresh updates PAYMENT and BULK_PAYMENT: their application triggers (ON_UPDATE_BULK_PAYMENT writes into
   -- OP.HISTO_REGLEMENT and HISTO_OPERATION) must be disabled, which the runner does.
   PROCEDURE assert_no_app_trigger IS
      v_count PLS_INTEGER;
   BEGIN
      SELECT COUNT(*) INTO v_count FROM all_triggers
       WHERE owner = c_epf_owner AND table_name IN ('PAYMENT', 'BULK_PAYMENT')
         AND status = 'ENABLED' AND triggering_event LIKE '%UPDATE%';
      IF v_count > 0 THEN
         RAISE_APPLICATION_ERROR(-20970, v_count || ' enabled UPDATE trigger(s) on PAYMENT or BULK_PAYMENT: use the runner, which disables them.');
      END IF;
   END assert_no_app_trigger;

   PROCEDURE assert_run(p_run_id IN NUMBER, p_mode IN VARCHAR2) IS
      v_mode   VARCHAR2(20);
      v_status VARCHAR2(20);
   BEGIN
      EXECUTE IMMEDIATE 'SELECT run_mode, status FROM ' || c_meta_owner || '.epf_run WHERE run_id = :1'
         INTO v_mode, v_status USING p_run_id;
      -- A run of all the parts (EXECUTE) applies each one; a dry run rehearses it.
      IF (v_mode <> p_mode AND NOT (v_mode = 'EXECUTE' AND p_mode <> 'DRYRUN')) OR v_status <> 'RUNNING' THEN
         RAISE_APPLICATION_ERROR(-20982, 'E2d NULL_OUT requires a RUNNING ' || p_mode || ' run.');
      END IF;
   END assert_run;

   PROCEDURE rehearse(p_run_id IN NUMBER, p_mask_bank_details IN VARCHAR2) IS
      v_mask    VARCHAR2(1) := valid_choice(p_mask_bank_details);
      v_blocked PLS_INTEGER;
      v_start   PLS_INTEGER := DBMS_UTILITY.GET_TIME;
   BEGIN
      assert_run(p_run_id, 'DRYRUN');
      load_cols;
      v_blocked := check_columns(p_run_id);
      IF v_blocked > 0 THEN
         log_step(p_run_id, 'REHEARSAL', 'E2D NULL_OUT', 'BLOCK', v_blocked, seconds_since(v_start));
         RAISE_APPLICATION_ERROR(-20983, v_blocked || ' column(s) cannot be emptied safely; see EPF_STEP_LOG phase NULL_CHECK.');
      END IF;
      count_columns(p_run_id, v_mask);
      time_lob_samples(p_run_id, v_mask);
      log_step(p_run_id, 'REHEARSAL', 'E2D NULL_OUT', 'OK', 0, 'PAYMENT_BANK_DETAILS=' || v_mask || ' ' || seconds_since(v_start));
   END rehearse;

   -- Each table's columns in one UPDATE, in batches on a big table
   -- (epf_anon_engine.run_batched): it changes only what still holds a value,
   -- so a run that stopped during it goes on where its batches ended.
   PROCEDURE apply_nullout(p_run_id IN NUMBER, p_mask_bank_details IN VARCHAR2) IS
      v_mask    VARCHAR2(1) := valid_choice(p_mask_bank_details);
      v_blocked PLS_INTEGER;
      v_code    PLS_INTEGER;
      v_error   VARCHAR2(4000);
      v_start   PLS_INTEGER := DBMS_UTILITY.GET_TIME;
      v_step    PLS_INTEGER;
      v_set     VARCHAR2(32000);
      v_where   VARCHAR2(32000);
      v_list    VARCHAR2(4000);
      v_rows    NUMBER;
      v_left    NUMBER;
      v_kept    NUMBER := 0;
      v_changed t_names := t_names();
      v_tab     VARCHAR2(30);
   BEGIN
      assert_run(p_run_id, 'E2D_EXEC');
      assert_no_app_trigger;
      load_cols;
      FOR i IN 1 .. g_tables.COUNT LOOP
         v_list := v_list || CASE WHEN i > 1 THEN ',' END || g_tables(i);
      END LOOP;
      epf_anon_engine.hold('NULLOUT', v_list);
      v_blocked := check_columns(p_run_id);
      IF v_blocked > 0 THEN
         RAISE_APPLICATION_ERROR(-20983, v_blocked || ' column(s) cannot be emptied safely; no data was changed.');
      END IF;

      FOR t IN 1 .. g_tables.COUNT LOOP
         v_tab := g_tables(t);
         v_set := NULL;
         FOR i IN 1 .. g_cols.COUNT LOOP
            IF g_cols(i).tab = v_tab AND active(g_cols(i), v_mask) THEN
               v_set := v_set || CASE WHEN v_set IS NOT NULL THEN ', ' END || 't.' || g_cols(i).col || ' = ' || value_sql(g_cols(i));
            ELSIF g_cols(i).tab = v_tab AND g_cols(i).present AND g_cols(i).bank THEN
               EXECUTE IMMEDIATE 'SELECT COUNT(*) FROM ' || c_epf_owner || '.' || v_tab || ' t WHERE ' || populated_sql(g_cols(i)) INTO v_left;
               v_kept := v_kept + v_left;
               log_step(p_run_id, 'NULL_APPLY', LOWER(v_tab || '.' || g_cols(i).col), 'DISABLED', v_left,
                        'kept as it is: PAYMENT_BANK_DETAILS=N');
            END IF;
         END LOOP;
         IF v_set IS NULL THEN
            CONTINUE;
         END IF;
         v_where := table_where(v_tab, v_mask);
         v_step := DBMS_UTILITY.GET_TIME;
         v_rows := epf_anon_engine.run_batched('NULLOUT|' || v_tab, v_tab, LOWER(v_tab),
                      'UPDATE /*+ {ROWID:t} */ ' || c_epf_owner || '.' || v_tab || ' t SET ' || v_set
                   || ' WHERE (' || v_where || '){RANGE:t}');
         -- No recount: the same condition in the same transaction can only read 0 (the
         -- verification counts afterwards, from another session).
         log_step(p_run_id, 'NULL_APPLY', LOWER(v_tab), 'OK', v_rows, 'PAYMENT_BANK_DETAILS=' || v_mask || ' ' || seconds_since(v_step));
         -- An earlier run's batches changed rows its hashes may not have caught up with.
         IF v_rows > 0 OR epf_anon_engine.resumed THEN
            v_changed.EXTEND;
            v_changed(v_changed.COUNT) := v_tab;
         END IF;
      END LOOP;

      refresh_hashes(p_run_id, v_changed);
      epf_anon_engine.part_done('NULLOUT');
      COMMIT;
      IF v_kept > 0 THEN
         log_step(p_run_id, 'NULL_VERDICT', 'E2D NULL_OUT', 'INCOMPLETE', v_kept,
                  'bank-details values were kept (PAYMENT_BANK_DETAILS=N)');
      END IF;
      log_step(p_run_id, 'APPLY', 'E2D NULL_OUT', 'OK', v_changed.COUNT,
               'NULL_OUT columns emptied; hashes refreshed. PAYMENT_BANK_DETAILS=' || v_mask || ' ' || seconds_since(v_start));
   EXCEPTION
      WHEN OTHERS THEN
         v_code := SQLCODE;
         v_error := SUBSTR(SQLERRM, 1, 4000);
         ROLLBACK;
         log_step(p_run_id, 'APPLY', 'E2D NULL_OUT', CASE WHEN v_code = -20850 THEN 'STOPPED' ELSE 'ERROR' END, 0,
                  epf_anon_engine.part_note(v_error));
         RAISE;
   END apply_nullout;
END epf_e2d_nullout;
/

SHOW ERRORS PACKAGE BODY &epf_owner..epf_e2d_nullout

DECLARE
   c_epf_owner CONSTANT VARCHAR2(128) := UPPER('&epf_owner');
   v_invalid   PLS_INTEGER;
   v_errors    VARCHAR2(2000);
BEGIN
   SELECT COUNT(*) INTO v_invalid
     FROM dba_objects
    WHERE owner = c_epf_owner AND object_name = 'EPF_E2D_NULLOUT'
      AND object_type IN ('PACKAGE', 'PACKAGE BODY') AND status <> 'VALID';
   IF v_invalid > 0 THEN
      SELECT LISTAGG(type || ' line ' || line || ': ' || text, CHR(10)) WITHIN GROUP (ORDER BY type, sequence)
        INTO v_errors FROM dba_errors WHERE owner = c_epf_owner AND name = 'EPF_E2D_NULLOUT';
      RAISE_APPLICATION_ERROR(-20980, 'EPF_E2D_NULLOUT did not compile: ' || SUBSTR(v_errors, 1, 1800));
   END IF;
   DBMS_OUTPUT.PUT_LINE('EPF_E2D_NULLOUT is VALID in ' || c_epf_owner || '.');
END;
/
