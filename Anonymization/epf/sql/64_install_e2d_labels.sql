-- ============================================================================
-- EPF-E2d-2: LABEL and RANDOM_DIGITS
-- ============================================================================
-- Install after 10_create_metadata_schema.sql, 30_install_engine.sql and
-- 40_install_a3_synthetic.sql (it reuses that package's keyed hash).
-- Usage: @epf/sql/64_install_e2d_labels.sql ANON_META OPPAYMENTS
--
-- LABEL: a populated screen-facing text becomes its inventory prefix plus the row's
--   single-column primary key (e.g. BENEF_5373708); NULL stays NULL. The run stops
--   before any change if a label would not fit its column (never truncated) or the
--   table has no single numeric primary key.
-- RANDOM_DIGITS: every letter and digit of a populated value becomes a digit derived
--   from a keyed hash of the value; length and separators stay and the same value gives
--   the same result everywhere. The clearing codes follow the PAYMENT_BANK_DETAILS Y or N
--   answer (no default; N keeps them and the run reports INCOMPLETE). A column done once
--   is recorded in EPF_SYNTHETIC_STATE and not scrambled again by a rerun.
-- The payment and bulk hashes the changes feed are refreshed last.
-- ============================================================================

DEFINE meta_owner = &1
DEFINE epf_owner = &2

SET SERVEROUTPUT ON SIZE UNLIMITED FORMAT WRAPPED
SET FEEDBACK OFF
SET VERIFY OFF
SET ECHO OFF
SET DEFINE ON
WHENEVER SQLERROR EXIT SQL.SQLCODE

CREATE OR REPLACE PACKAGE &epf_owner..epf_e2d_labels AUTHID DEFINER AS
   -- The digits that replace a value; public so SQL can call it.
   FUNCTION random_digits(p_key IN VARCHAR2, p_value IN VARCHAR2) RETURN VARCHAR2;

   -- The tables this step may change, comma separated (for the runner's trigger guard).
   FUNCTION table_list RETURN VARCHAR2;

   PROCEDURE rehearse(p_run_id IN NUMBER, p_mask_bank_details IN VARCHAR2);
   PROCEDURE apply_labels(p_run_id IN NUMBER, p_mask_bank_details IN VARCHAR2);
END epf_e2d_labels;
/

SHOW ERRORS PACKAGE &epf_owner..epf_e2d_labels

CREATE OR REPLACE PACKAGE BODY &epf_owner..epf_e2d_labels AS
   c_meta_owner CONSTANT VARCHAR2(128) := UPPER('&meta_owner');
   c_epf_owner  CONSTANT VARCHAR2(128) := UPPER('&epf_owner');

   TYPE t_col IS RECORD (
      tab      VARCHAR2(30),
      col      VARCHAR2(30),
      kind     VARCHAR2(10),    -- LABEL or RANDOM
      prefix   VARCHAR2(40),
      bank     BOOLEAN,
      present  BOOLEAN,
      width    NUMBER,
      pk       VARCHAR2(30),
      uniq     BOOLEAN);
   TYPE t_cols IS TABLE OF t_col;
   TYPE t_names IS TABLE OF VARCHAR2(30);
   TYPE t_long IS TABLE OF VARCHAR2(100);
   g_cols   t_cols;
   g_tables t_names;

   FUNCTION random_digits(p_key IN VARCHAR2, p_value IN VARCHAR2) RETURN VARCHAR2 IS
      v_out   VARCHAR2(4000) := '';
      v_seed  RAW(32);
      v_block PLS_INTEGER := -1;
      v_byte  PLS_INTEGER;
      v_char  VARCHAR2(1);
      v_done  BOOLEAN := FALSE;
   BEGIN
      IF p_value IS NULL THEN
         RETURN NULL;
      END IF;
      FOR i IN 1 .. LENGTH(p_value) LOOP
         IF TRUNC((i - 1) / 32) <> v_block THEN
            v_block := TRUNC((i - 1) / 32);
            v_seed := &epf_owner..epf_a3_synthetic.source_hash('E2D_RANDOM_DIGITS', p_key || '#' || v_block, p_value, NULL);
         END IF;
         v_char := SUBSTR(p_value, i, 1);
         IF REGEXP_LIKE(v_char, '[[:alnum:]]') THEN
            v_byte := TO_NUMBER(RAWTOHEX(UTL_RAW.SUBSTR(v_seed, MOD(i - 1, 32) + 1, 1)), 'XX');
            v_out := v_out || TO_CHAR(MOD(v_byte, 10));
         ELSE
            v_out := v_out || v_char;
         END IF;
      END LOOP;
      -- Never return the original: shift its first digit.
      IF v_out = p_value THEN
         FOR i IN 1 .. LENGTH(v_out) LOOP
            IF REGEXP_LIKE(SUBSTR(v_out, i, 1), '[0-9]') THEN
               v_out := SUBSTR(v_out, 1, i - 1) || TO_CHAR(MOD(TO_NUMBER(SUBSTR(v_out, i, 1)) + 1, 10)) || SUBSTR(v_out, i + 1);
               EXIT;
            END IF;
         END LOOP;
      END IF;
      RETURN v_out;
   END random_digits;

   FUNCTION pk_column(p_tab IN VARCHAR2) RETURN VARCHAR2 IS
      v_col VARCHAR2(128);
   BEGIN
      SELECT cc.column_name INTO v_col
        FROM all_constraints c
        JOIN all_cons_columns cc ON cc.owner = c.owner AND cc.constraint_name = c.constraint_name
       WHERE c.owner = c_epf_owner AND c.table_name = p_tab AND c.constraint_type = 'P'
         AND (SELECT COUNT(*) FROM all_cons_columns x WHERE x.owner = c.owner AND x.constraint_name = c.constraint_name) = 1;
      RETURN v_col;
   EXCEPTION
      WHEN OTHERS THEN
         RETURN NULL;
   END pk_column;

   PROCEDURE add_col(p_tab IN VARCHAR2, p_col IN VARCHAR2, p_kind IN VARCHAR2, p_prefix IN VARCHAR2, p_bank IN BOOLEAN) IS
      v_count PLS_INTEGER;
   BEGIN
      g_cols.EXTEND;
      g_cols(g_cols.COUNT).tab := p_tab;
      g_cols(g_cols.COUNT).col := p_col;
      g_cols(g_cols.COUNT).kind := p_kind;
      g_cols(g_cols.COUNT).prefix := p_prefix;
      g_cols(g_cols.COUNT).bank := p_bank;
      SELECT COUNT(*) INTO v_count FROM all_tab_columns
       WHERE owner = c_epf_owner AND table_name = p_tab AND column_name = p_col;
      g_cols(g_cols.COUNT).present := v_count = 1;
      IF v_count = 1 THEN
         SELECT NVL(char_length, data_length) INTO g_cols(g_cols.COUNT).width FROM all_tab_columns
          WHERE owner = c_epf_owner AND table_name = p_tab AND column_name = p_col;
         g_cols(g_cols.COUNT).pk := pk_column(p_tab);
         SELECT COUNT(*) INTO v_count FROM all_ind_columns ic
           JOIN all_indexes ix ON ix.owner = ic.index_owner AND ix.index_name = ic.index_name
          WHERE ic.table_owner = c_epf_owner AND ic.table_name = p_tab AND ic.column_name = p_col AND ix.uniqueness = 'UNIQUE';
         g_cols(g_cols.COUNT).uniq := v_count > 0;
         IF g_tables IS NULL OR p_tab NOT MEMBER OF g_tables THEN
            g_tables.EXTEND;
            g_tables(g_tables.COUNT) := p_tab;
         END IF;
      END IF;
   END add_col;

   PROCEDURE load_cols IS
   BEGIN
      g_cols := t_cols();
      g_tables := t_names();
      add_col('PAYMENT', 'BENEF_DESCRIPTION', 'LABEL', 'BENEF_', FALSE);
      add_col('PAYMENT', 'FINAL_CORRESP_DESCRIPTION', 'LABEL', 'FC_', FALSE);
      add_col('PAYMENT', 'INTERM_CORRESP_DESCRIPTION', 'LABEL', 'IC_', FALSE);
      add_col('PAYMENT', 'BENEF_ADDRESS1', 'LABEL', 'ADDR1_', FALSE);
      add_col('PAYMENT', 'BENEF_ADDRESS2', 'LABEL', 'ADDR2_', FALSE);
      add_col('PAYMENT', 'BENEF_ADDRESS3', 'LABEL', 'ADDR3_', FALSE);
      add_col('PAYMENT', 'BENEF_ADDRESS4', 'LABEL', 'ADDR4_', FALSE);
      add_col('PAYMENT', 'BENEF_ADDRESS5', 'LABEL', 'ADDR5_', FALSE);
      add_col('PAYMENT', 'BENEF_BANK_ADDRESS1', 'LABEL', 'BBANK_ADDR1_', FALSE);
      add_col('PAYMENT', 'BENEF_BANK_ADDRESS2', 'LABEL', 'BBANK_ADDR2_', FALSE);
      add_col('PAYMENT', 'BENEF_BANK_ADDRESS3', 'LABEL', 'BBANK_ADDR3_', FALSE);
      add_col('PAYMENT', 'BENEF_BANK_ADDRESS4', 'LABEL', 'BBANK_ADDR4_', FALSE);
      add_col('PAYMENT', 'BENEF_BANK_ADDRESS5', 'LABEL', 'BBANK_ADDR5_', FALSE);
      add_col('PAYMENT', 'FINAL_CORRESP_ADDRESS1', 'LABEL', 'FC_ADDR1_', FALSE);
      add_col('PAYMENT', 'FINAL_CORRESP_ADDRESS2', 'LABEL', 'FC_ADDR2_', FALSE);
      add_col('PAYMENT', 'FINAL_CORRESP_ADDRESS3', 'LABEL', 'FC_ADDR3_', FALSE);
      add_col('PAYMENT', 'FINAL_CORRESP_ADDRESS4', 'LABEL', 'FC_ADDR4_', FALSE);
      add_col('PAYMENT', 'FINAL_CORRESP_ADDRESS5', 'LABEL', 'FC_ADDR5_', FALSE);
      add_col('PAYMENT', 'INTERM_CORRESP_ADDRESS1', 'LABEL', 'IC_ADDR1_', FALSE);
      add_col('PAYMENT', 'INTERM_CORRESP_ADDRESS2', 'LABEL', 'IC_ADDR2_', FALSE);
      add_col('PAYMENT', 'INTERM_CORRESP_ADDRESS3', 'LABEL', 'IC_ADDR3_', FALSE);
      add_col('PAYMENT', 'INTERM_CORRESP_ADDRESS4', 'LABEL', 'IC_ADDR4_', FALSE);
      add_col('PAYMENT', 'INTERM_CORRESP_ADDRESS5', 'LABEL', 'IC_ADDR5_', FALSE);
      add_col('PAYMENT', 'BENEF_BANK_DESCRIPTION', 'LABEL', 'BBANK_', FALSE);
      add_col('PAYMENT', 'ENTITY_CLEAR_CODE', 'RANDOM', '', TRUE);
      add_col('PAYMENT', 'BENEF_CLEAR_CODE', 'RANDOM', '', TRUE);
      add_col('PAYMENT', 'PAYMENT_SHORT_COMMENT', 'LABEL', 'COMMENT_', FALSE);
      add_col('PAYMENT', 'PAYMENT_LONG_COMMENT', 'LABEL', 'COMMENT_', FALSE);
      add_col('PAYMENT', 'REMITTANCE_ID', 'LABEL', 'REM_', FALSE);
      add_col('PAYMENT', 'BILL_NUMBER', 'LABEL', 'BILL_', FALSE);
      add_col('PAYMENT', 'REFERRED_DOC', 'LABEL', 'DOC_', FALSE);
      add_col('PAYMENT', 'ENTITY_SIRET', 'RANDOM', '', FALSE);
      add_col('ADMIN_TEMPLATE', 'BENEF_DESCRIPTION', 'LABEL', 'BENEF_', FALSE);
      add_col('ADMIN_TEMPLATE', 'FINAL_CORRESP_DESCRIPTION', 'LABEL', 'FC_', FALSE);
      add_col('ADMIN_TEMPLATE', 'BENEF_ADDRESS1', 'LABEL', 'ADDR1_', FALSE);
      add_col('ADMIN_TEMPLATE', 'BENEF_ADDRESS2', 'LABEL', 'ADDR2_', FALSE);
      add_col('ADMIN_TEMPLATE', 'BENEF_ADDRESS3', 'LABEL', 'ADDR3_', FALSE);
      add_col('ADMIN_TEMPLATE', 'BENEF_ADDRESS4', 'LABEL', 'ADDR4_', FALSE);
      add_col('ADMIN_TEMPLATE', 'BENEF_ADDRESS5', 'LABEL', 'ADDR5_', FALSE);
      add_col('ADMIN_TEMPLATE', 'BENEF_BANK_ADDRESS1', 'LABEL', 'BBANK_ADDR1_', FALSE);
      add_col('ADMIN_TEMPLATE', 'BENEF_BANK_ADDRESS2', 'LABEL', 'BBANK_ADDR2_', FALSE);
      add_col('ADMIN_TEMPLATE', 'BENEF_BANK_ADDRESS3', 'LABEL', 'BBANK_ADDR3_', FALSE);
      add_col('ADMIN_TEMPLATE', 'BENEF_BANK_ADDRESS4', 'LABEL', 'BBANK_ADDR4_', FALSE);
      add_col('ADMIN_TEMPLATE', 'BENEF_BANK_ADDRESS5', 'LABEL', 'BBANK_ADDR5_', FALSE);
      add_col('ADMIN_TEMPLATE', 'FINAL_CORRESP_ADDRESS4', 'LABEL', 'FC_ADDR4_', FALSE);
      add_col('ADMIN_TEMPLATE', 'BENEF_BANK_DESCRIPTION', 'LABEL', 'BBANK_', FALSE);
      add_col('ADMIN_TEMPLATE', 'ENTITY_CLEAR_CODE', 'RANDOM', '', TRUE);
      add_col('ADMIN_TEMPLATE', 'BENEF_CLEAR_CODE', 'RANDOM', '', TRUE);
      add_col('ADMIN_TEMPLATE', 'PAYMENT_SHORT_COMMENT', 'LABEL', 'COMMENT_', FALSE);
      add_col('ADMIN_TEMPLATE', 'PAYMENT_LONG_COMMENT', 'LABEL', 'COMMENT_', FALSE);
      add_col('ADMIN_TEMPLATE', 'ENTITY_SIRET', 'RANDOM', '', FALSE);
      add_col('ADMIN_TEMPLATE', 'CODE', 'LABEL', 'TEMPLATE_', FALSE);
      add_col('ADMIN_TEMPLATE', 'DESCRIPTION', 'LABEL', 'TEMPLATE_', FALSE);
      add_col('INVOICE', 'INVOICE_REF', 'LABEL', 'INV_', FALSE);
      add_col('INVOICE', 'INVOICE_DESCRIPTION', 'LABEL', 'INV_', FALSE);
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
         || ' :2, :3, ''LABEL'', :4, :5, :6)'
         USING p_run_id, p_phase, p_object, p_status, p_rows, SUBSTR(p_message, 1, 4000);
      COMMIT;
      DBMS_OUTPUT.PUT_LINE('EPF_E2D2|' || p_phase || '|' || p_object || '|' || p_status
                           || '|rows=' || TO_CHAR(p_rows)
                           || CASE WHEN p_message IS NOT NULL THEN '|' || p_message END);
   END log_step;

   FUNCTION seconds_since(p_start IN PLS_INTEGER) RETURN VARCHAR2 IS
   BEGIN
      RETURN 'elapsed_s=' || TO_CHAR((DBMS_UTILITY.GET_TIME - p_start) / 100);
   END seconds_since;

   FUNCTION valid_choice(p_choice IN VARCHAR2) RETURN VARCHAR2 IS
   BEGIN
      IF p_choice IS NULL OR UPPER(TRIM(p_choice)) NOT IN ('Y', 'N') THEN
         RAISE_APPLICATION_ERROR(-20971,
            'PAYMENT_BANK_DETAILS must be given as Y (scramble the clearing codes) or N (keep them); there is no default.');
      END IF;
      RETURN UPPER(TRIM(p_choice));
   END valid_choice;

   FUNCTION state_key(p_col IN t_col) RETURN VARCHAR2 IS
   BEGIN
      RETURN SUBSTR('E2D_RD_' || p_col.tab || '_' || p_col.col, 1, 40);
   END state_key;

   FUNCTION rd_done(p_col IN t_col) RETURN BOOLEAN IS
      v_count PLS_INTEGER;
   BEGIN
      EXECUTE IMMEDIATE 'SELECT COUNT(*) FROM ' || c_meta_owner || '.epf_synthetic_state WHERE state_key = :1'
         INTO v_count USING state_key(p_col);
      RETURN v_count > 0;
   END rd_done;

   FUNCTION active(p_col IN t_col, p_mask IN VARCHAR2) RETURN BOOLEAN IS
   BEGIN
      RETURN p_col.present AND NOT (p_col.bank AND p_mask = 'N');
   END active;

   -- SQL expression and populated test of one column.
   -- A row the UPDATE takes for another of its columns keeps its NULL labels NULL.
   FUNCTION value_sql(p_col IN t_col) RETURN VARCHAR2 IS
   BEGIN
      RETURN CASE p_col.kind
                WHEN 'LABEL' THEN 'CASE WHEN t.' || p_col.col || ' IS NOT NULL THEN ''' || p_col.prefix || ''' || t.' || p_col.pk || ' END'
                ELSE c_epf_owner || '.epf_e2d_labels.random_digits(''' || p_col.tab || '.' || p_col.col || ''', t.' || p_col.col || ')' END;
   END value_sql;

   FUNCTION populated_sql(p_col IN t_col) RETURN VARCHAR2 IS
   BEGIN
      RETURN CASE p_col.kind
                WHEN 'LABEL' THEN '(t.' || p_col.col || ' IS NOT NULL AND t.' || p_col.col || ' <> ''' || p_col.prefix || ''' || t.' || p_col.pk || ')'
                ELSE 't.' || p_col.col || ' IS NOT NULL' END;
   END populated_sql;

   -- A column the run cannot handle safely blocks it before any change.
   FUNCTION check_columns(p_run_id IN NUMBER) RETURN PLS_INTEGER IS
      v_blocked PLS_INTEGER := 0;
      v_maxlen  NUMBER;
      v_unique  PLS_INTEGER;
      c         t_col;

      PROCEDURE block(p_msg IN VARCHAR2) IS
      BEGIN
         v_blocked := v_blocked + 1;
         log_step(p_run_id, 'LABEL_CHECK', LOWER(c.tab || '.' || c.col), 'BLOCK', 0, p_msg);
      END block;
   BEGIN
      FOR i IN 1 .. g_cols.COUNT LOOP
         c := g_cols(i);
         IF NOT c.present THEN
            CONTINUE;
         END IF;
         IF c.kind = 'LABEL' THEN
            IF c.pk IS NULL THEN
               block('no single-column primary key to build the label from');
            ELSE
               EXECUTE IMMEDIATE 'SELECT NVL(MAX(LENGTH(TO_CHAR(' || c.pk || '))), 0) FROM ' || c_epf_owner || '.' || c.tab INTO v_maxlen;
               IF LENGTH(c.prefix) + v_maxlen > c.width THEN
                  block('label ' || c.prefix || ' + up to ' || v_maxlen || ' digits does not fit the width ' || c.width);
               END IF;
            END IF;
         ELSIF c.uniq THEN
            block('RANDOM_DIGITS column is in a unique key: a scramble could collide');
         END IF;
      END LOOP;
      RETURN v_blocked;
   END check_columns;

   PROCEDURE count_columns(p_run_id IN NUMBER, p_mask IN VARCHAR2) IS
      v_count NUMBER;
      v_start PLS_INTEGER;
      c       t_col;
      v_state VARCHAR2(10);
   BEGIN
      FOR i IN 1 .. g_cols.COUNT LOOP
         c := g_cols(i);
         IF NOT c.present THEN
            log_step(p_run_id, 'LABEL_COUNT', LOWER(c.tab || '.' || c.col), 'SKIPPED', 0, 'Column not present in ' || c_epf_owner || '.');
            CONTINUE;
         END IF;
         v_start := DBMS_UTILITY.GET_TIME;
         v_state := CASE WHEN c.bank AND p_mask = 'N' THEN 'DISABLED'
                         WHEN c.kind = 'RANDOM' AND rd_done(c) THEN 'DONE'
                         ELSE 'OK' END;
         EXECUTE IMMEDIATE 'SELECT COUNT(*) FROM ' || c_epf_owner || '.' || c.tab || ' t WHERE ' || populated_sql(c) INTO v_count;
         log_step(p_run_id, 'LABEL_COUNT', LOWER(c.tab || '.' || c.col), v_state, v_count,
                  c.kind || CASE WHEN c.kind = 'LABEL' THEN ' ' || c.prefix END
                  || CASE WHEN c.bank THEN ' PAYMENT_BANK_DETAILS=' || p_mask END || ' ' || seconds_since(v_start));
      END LOOP;
   END count_columns;

   -- The payment and bulk hashes the changes feed, by pages of 500 primary keys, each
   -- committed on a big table (epf_anon_engine.page_done): a run stopped here goes on after the last page.
   PROCEDURE refresh_hashes(p_run_id IN NUMBER) IS
      TYPE t_ids IS TABLE OF NUMBER INDEX BY PLS_INTEGER;
      TYPE t_hashes IS TABLE OF VARCHAR2(128) INDEX BY PLS_INTEGER;
      c_first  CONSTANT NUMBER := -1E125;
      v_ids    t_ids;
      v_hashes t_hashes;
      v_char   VARCHAR2(32767);
      v_rows   NUMBER;
      v_read   NUMBER;
      v_last   NUMBER;
      v_start  PLS_INTEGER;
   BEGIN
      IF 'PAYMENT' MEMBER OF g_tables THEN
         v_start := DBMS_UTILITY.GET_TIME;
         v_rows := 0;
         v_read := 0;
         v_last := epf_anon_engine.page_from('LABELS|HASH|PAYMENT', 'PAYMENT');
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
            epf_anon_engine.page_done('LABELS|HASH|PAYMENT', 'payment hashes', v_last, v_read, v_rows);
         END LOOP;
         epf_anon_engine.page_end('LABELS|HASH|PAYMENT');
         log_step(p_run_id, 'LABEL_HASH', 'PAYMENT', 'OK', v_rows, seconds_since(v_start));

         v_start := DBMS_UTILITY.GET_TIME;
         v_rows := 0;
         v_read := 0;
         v_last := epf_anon_engine.page_from('LABELS|HASH|BULK_PAYMENT', 'BULK_PAYMENT');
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
            epf_anon_engine.page_done('LABELS|HASH|BULK_PAYMENT', 'bulk_payment hashes', v_last, v_read, v_rows);
         END LOOP;
         epf_anon_engine.page_end('LABELS|HASH|BULK_PAYMENT');
         log_step(p_run_id, 'LABEL_HASH', 'BULK_PAYMENT', 'OK', v_rows, seconds_since(v_start));
      END IF;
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
         RAISE_APPLICATION_ERROR(-20971, v_count || ' enabled UPDATE trigger(s) on PAYMENT or BULK_PAYMENT: use the runner, which disables them.');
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
         RAISE_APPLICATION_ERROR(-20972, 'E2d labels requires a RUNNING ' || p_mode || ' run.');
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
         log_step(p_run_id, 'REHEARSAL', 'E2D LABELS', 'BLOCK', v_blocked, seconds_since(v_start));
         RAISE_APPLICATION_ERROR(-20973, v_blocked || ' column(s) cannot be labelled safely; see EPF_STEP_LOG phase LABEL_CHECK.');
      END IF;
      count_columns(p_run_id, v_mask);
      log_step(p_run_id, 'REHEARSAL', 'E2D LABELS', 'OK', 0, 'PAYMENT_BANK_DETAILS=' || v_mask || ' ' || seconds_since(v_start));
   END rehearse;

   -- Each table in two UPDATEs, in batches on a big table (epf_anon_engine.run_batched):
   -- its labels and scrambled codes, then its clearing codes (they follow the
   -- PAYMENT_BANK_DETAILS answer). A scrambled value cannot be told from an original:
   -- a run that stopped during a statement goes on after its last batch with that same
   -- statement, or refuses (p_exact).
   PROCEDURE apply_labels(p_run_id IN NUMBER, p_mask_bank_details IN VARCHAR2) IS
      v_mask    VARCHAR2(1) := valid_choice(p_mask_bank_details);
      v_blocked PLS_INTEGER;
      v_code    PLS_INTEGER;
      v_error   VARCHAR2(4000);
      v_start   PLS_INTEGER := DBMS_UTILITY.GET_TIME;
      v_step    PLS_INTEGER;
      v_set     VARCHAR2(32000);
      v_where   VARCHAR2(32000);
      v_bset    VARCHAR2(32000);
      v_bwhere  VARCHAR2(32000);
      v_list    VARCHAR2(4000);
      v_rows    NUMBER;
      v_left    NUMBER;
      v_kept    NUMBER := 0;
      v_tab     VARCHAR2(30);
      v_marked  t_long := t_long();
      v_ncols   PLS_INTEGER;
      v_nbank   PLS_INTEGER;
      v_random  BOOLEAN;
   BEGIN
      assert_run(p_run_id, 'E2D_EXEC');
      assert_no_app_trigger;
      load_cols;
      FOR i IN 1 .. g_tables.COUNT LOOP
         v_list := v_list || CASE WHEN i > 1 THEN ',' END || g_tables(i);
      END LOOP;
      epf_anon_engine.hold('LABELS', v_list);
      v_blocked := check_columns(p_run_id);
      IF v_blocked > 0 THEN
         RAISE_APPLICATION_ERROR(-20973, v_blocked || ' column(s) cannot be labelled safely; no data was changed.');
      END IF;

      FOR t IN 1 .. g_tables.COUNT LOOP
         v_tab := g_tables(t);
         v_set := NULL;
         v_where := NULL;
         v_bset := NULL;
         v_bwhere := NULL;
         v_ncols := 0;
         v_nbank := 0;
         v_random := FALSE;
         FOR i IN 1 .. g_cols.COUNT LOOP
            IF g_cols(i).tab = v_tab AND g_cols(i).present THEN
               IF g_cols(i).bank AND v_mask = 'N' THEN
                  EXECUTE IMMEDIATE 'SELECT COUNT(*) FROM ' || c_epf_owner || '.' || v_tab || ' t WHERE ' || populated_sql(g_cols(i)) INTO v_left;
                  v_kept := v_kept + v_left;
                  log_step(p_run_id, 'LABEL_APPLY', LOWER(v_tab || '.' || g_cols(i).col), 'DISABLED', v_left, 'kept as it is: PAYMENT_BANK_DETAILS=N');
               ELSIF g_cols(i).kind = 'RANDOM' AND rd_done(g_cols(i)) THEN
                  log_step(p_run_id, 'LABEL_APPLY', LOWER(v_tab || '.' || g_cols(i).col), 'DONE', 0, 'already scrambled by an earlier run');
               ELSIF g_cols(i).bank THEN
                  v_bset := v_bset || CASE WHEN v_bset IS NOT NULL THEN ', ' END || 't.' || g_cols(i).col || ' = ' || value_sql(g_cols(i));
                  v_bwhere := v_bwhere || CASE WHEN v_bwhere IS NOT NULL THEN ' OR ' END || populated_sql(g_cols(i));
                  v_nbank := v_nbank + 1;
                  v_marked.EXTEND;
                  v_marked(v_marked.COUNT) := g_cols(i).tab || '.' || g_cols(i).col;
               ELSE
                  v_set := v_set || CASE WHEN v_set IS NOT NULL THEN ', ' END || 't.' || g_cols(i).col || ' = ' || value_sql(g_cols(i));
                  v_where := v_where || CASE WHEN v_where IS NOT NULL THEN ' OR ' END || populated_sql(g_cols(i));
                  v_ncols := v_ncols + 1;
                  IF g_cols(i).kind = 'RANDOM' THEN
                     v_random := TRUE;
                     v_marked.EXTEND;
                     v_marked(v_marked.COUNT) := g_cols(i).tab || '.' || g_cols(i).col;
                  END IF;
               END IF;
            END IF;
         END LOOP;
         -- An earlier run with Y scrambled clearing codes of this table and did not
         -- complete the part: a run with N would report them kept, and a later one with
         -- Y would scramble them again. One with Y finishes them.
         IF v_mask = 'N' AND epf_anon_engine.batch_state('LABELS|' || v_tab || '|BANK') IS NOT NULL THEN
            RAISE_APPLICATION_ERROR(-20859, 'An earlier run with MASK_TRANSACTION_BANK_DETAILS=y scrambled clearing codes of '
               || LOWER(v_tab) || ' and stopped: run again with y, so that each one is scrambled once.');
         END IF;
         IF v_set IS NOT NULL THEN
            v_step := DBMS_UTILITY.GET_TIME;
            v_rows := epf_anon_engine.run_batched('LABELS|' || v_tab, v_tab, LOWER(v_tab),
                         'UPDATE /*+ {ROWID:t} */ ' || c_epf_owner || '.' || v_tab || ' t SET ' || v_set
                      || ' WHERE (' || v_where || '){RANGE:t}', v_random);
            log_step(p_run_id, 'LABEL_APPLY', LOWER(v_tab), 'OK', v_rows, v_ncols || ' column(s) PAYMENT_BANK_DETAILS=' || v_mask || ' ' || seconds_since(v_step));
         END IF;
         IF v_bset IS NOT NULL THEN
            v_step := DBMS_UTILITY.GET_TIME;
            v_rows := epf_anon_engine.run_batched('LABELS|' || v_tab || '|BANK', v_tab, LOWER(v_tab) || ' clearing codes',
                         'UPDATE /*+ {ROWID:t} */ ' || c_epf_owner || '.' || v_tab || ' t SET ' || v_bset
                      || ' WHERE (' || v_bwhere || '){RANGE:t}', TRUE);
            log_step(p_run_id, 'LABEL_APPLY', LOWER(v_tab) || ' clearing codes', 'OK', v_rows,
                     v_nbank || ' column(s) PAYMENT_BANK_DETAILS=' || v_mask || ' ' || seconds_since(v_step));
         END IF;
      END LOOP;

      refresh_hashes(p_run_id);

      -- Record the scrambled RANDOM_DIGITS columns, with the part's last commit: a run
      -- stopped before it goes on with the same statements. The LABEL columns are not
      -- counted again: the same condition in the same transaction can only read 0 (the
      -- verification counts afterwards, from another session).
      FOR i IN 1 .. g_cols.COUNT LOOP
         IF g_cols(i).present AND g_cols(i).kind = 'RANDOM' AND (g_cols(i).tab || '.' || g_cols(i).col) MEMBER OF v_marked THEN
            EXECUTE IMMEDIATE 'INSERT INTO ' || c_meta_owner || '.epf_synthetic_state (state_key, state_value) VALUES (:1, :2)'
               USING state_key(g_cols(i)), TO_CHAR(p_run_id);
         END IF;
      END LOOP;
      epf_anon_engine.part_done('LABELS');
      COMMIT;
      IF v_kept > 0 THEN
         log_step(p_run_id, 'LABEL_VERDICT', 'E2D LABELS', 'INCOMPLETE', v_kept, 'clearing codes were kept (PAYMENT_BANK_DETAILS=N)');
      END IF;
      log_step(p_run_id, 'APPLY', 'E2D LABELS', 'OK', g_tables.COUNT,
               'Labels set and digits scrambled; hashes refreshed. PAYMENT_BANK_DETAILS=' || v_mask || ' ' || seconds_since(v_start));
   EXCEPTION
      WHEN OTHERS THEN
         v_code := SQLCODE;
         v_error := SUBSTR(SQLERRM, 1, 4000);
         ROLLBACK;
         log_step(p_run_id, 'APPLY', 'E2D LABELS', CASE WHEN v_code = -20850 THEN 'STOPPED' ELSE 'ERROR' END, 0,
                  epf_anon_engine.part_note(v_error));
         RAISE;
   END apply_labels;
END epf_e2d_labels;
/

SHOW ERRORS PACKAGE BODY &epf_owner..epf_e2d_labels

DECLARE
   c_epf_owner CONSTANT VARCHAR2(128) := UPPER('&epf_owner');
   v_invalid   PLS_INTEGER;
   v_errors    VARCHAR2(2000);
BEGIN
   SELECT COUNT(*) INTO v_invalid
     FROM dba_objects
    WHERE owner = c_epf_owner AND object_name = 'EPF_E2D_LABELS'
      AND object_type IN ('PACKAGE', 'PACKAGE BODY') AND status <> 'VALID';
   IF v_invalid > 0 THEN
      SELECT LISTAGG(type || ' line ' || line || ': ' || text, CHR(10)) WITHIN GROUP (ORDER BY type, sequence)
        INTO v_errors FROM dba_errors WHERE owner = c_epf_owner AND name = 'EPF_E2D_LABELS';
      RAISE_APPLICATION_ERROR(-20970, 'EPF_E2D_LABELS did not compile: ' || SUBSTR(v_errors, 1, 1800));
   END IF;
   DBMS_OUTPUT.PUT_LINE('EPF_E2D_LABELS is VALID in ' || c_epf_owner || '.');
END;
/
