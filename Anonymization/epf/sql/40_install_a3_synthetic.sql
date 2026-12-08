-- ============================================================================
-- EPF-E2d A3 synthetic transformations
-- ============================================================================
-- Install after 10_create_metadata_schema.sql and 30_install_engine.sql.
-- This package updates only the approved A3 PAYMENT and REF_BANK_ACCOUNT
-- columns, then refreshes their hashes and affected BULK_PAYMENT hashes.
-- A big table is changed in committed batches (epf_anon_engine.run_batched),
-- the hashes by committed pages. A3 cannot be applied twice: a run that stopped
-- goes on after its last batch, with the same statements and the maps it
-- committed with its first batch.
-- ============================================================================

DEFINE meta_owner = &1
DEFINE epf_owner = &2

SET SERVEROUTPUT ON SIZE UNLIMITED FORMAT WRAPPED
SET FEEDBACK OFF
SET VERIFY OFF
SET ECHO OFF
SET DEFINE ON
WHENEVER SQLERROR EXIT SQL.SQLCODE

CREATE OR REPLACE PACKAGE &epf_owner..epf_a3_synthetic AUTHID DEFINER AS
   FUNCTION source_hash(
      p_rule  IN VARCHAR2,
      p_scope IN VARCHAR2,
      p_value IN VARCHAR2,
      p_aux   IN VARCHAR2 DEFAULT NULL) RETURN RAW;

   -- p_attempt > 0 salts the seed so a colliding output can be re-derived;
   -- attempt 0 is the original derivation.
   FUNCTION synthetic_text(
      p_rule    IN VARCHAR2,
      p_scope   IN VARCHAR2,
      p_value   IN VARCHAR2,
      p_aux     IN VARCHAR2 DEFAULT NULL,
      p_attempt IN PLS_INTEGER DEFAULT 0) RETURN VARCHAR2;

   FUNCTION synthetic_aux(
      p_rule    IN VARCHAR2,
      p_scope   IN VARCHAR2,
      p_value   IN VARCHAR2,
      p_aux     IN VARCHAR2 DEFAULT NULL,
      p_attempt IN PLS_INTEGER DEFAULT 0) RETURN VARCHAR2;

   FUNCTION iban_check_digits(
      p_country IN VARCHAR2,
      p_bban    IN VARCHAR2) RETURN VARCHAR2;

   PROCEDURE apply_a3(p_run_id IN NUMBER);

   -- Builds and validates every A3 map with per-step timings, then rolls the maps
   -- back. Reads target tables only; never locks or updates them or changes triggers.
   PROCEDURE rehearse_maps(p_run_id IN NUMBER);
END epf_a3_synthetic;
/

SHOW ERRORS PACKAGE &epf_owner..epf_a3_synthetic

CREATE OR REPLACE PACKAGE BODY &epf_owner..epf_a3_synthetic AS
   c_meta_owner CONSTANT VARCHAR2(128) := UPPER('&meta_owner');
   c_epf_owner  CONSTANT VARCHAR2(128) := UPPER('&epf_owner');
   g_secret     RAW(32);
   g_map_rows   NUMBER := 0;
   g_field_rows NUMBER := 0;
   g_hash_rows  NUMBER := 0;

   FUNCTION encode_part(p_value IN VARCHAR2) RETURN VARCHAR2 IS
   BEGIN
      IF p_value IS NULL THEN
         RETURN '-1:';
      END IF;
      RETURN TO_CHAR(LENGTHB(p_value)) || ':' || p_value;
   END encode_part;

   PROCEDURE load_secret IS
      v_sql VARCHAR2(1000);
   BEGIN
      IF g_secret IS NULL THEN
         v_sql := 'SELECT secret_value FROM ' || c_meta_owner
               || '.epf_synthetic_secret WHERE secret_id = ''A3''';
         EXECUTE IMMEDIATE v_sql INTO g_secret;
      END IF;
   END load_secret;

   FUNCTION source_hash(
      p_rule  IN VARCHAR2,
      p_scope IN VARCHAR2,
      p_value IN VARCHAR2,
      p_aux   IN VARCHAR2 DEFAULT NULL) RETURN RAW IS
      v_payload VARCHAR2(32767);
   BEGIN
      load_secret;
      v_payload := encode_part(p_rule) || encode_part(p_scope)
                || encode_part(p_value) || encode_part(p_aux);
      RETURN DBMS_CRYPTO.MAC(
         UTL_I18N.STRING_TO_RAW(v_payload, 'AL32UTF8'),
         DBMS_CRYPTO.HMAC_SH256,
         g_secret);
   END source_hash;

   FUNCTION synthetic_text(
      p_rule    IN VARCHAR2,
      p_scope   IN VARCHAR2,
      p_value   IN VARCHAR2,
      p_aux     IN VARCHAR2 DEFAULT NULL,
      p_attempt IN PLS_INTEGER DEFAULT 0) RETURN VARCHAR2 IS
      v_seed      RAW(32);
      v_stream    RAW(32);
      v_hex       VARCHAR2(64);
      v_piece     VARCHAR2(1);
      v_output    VARCHAR2(4000) := '';
      v_code      PLS_INTEGER;
      v_byte      PLS_INTEGER;
      v_high      PLS_INTEGER;
      v_low       PLS_INTEGER;
      v_block     PLS_INTEGER := -1;
      v_index     PLS_INTEGER;
      v_position  PLS_INTEGER;
      v_stream_in VARCHAR2(100);
   BEGIN
      IF p_value IS NULL THEN
         RETURN NULL;
      END IF;

      load_secret;
      IF NVL(p_attempt, 0) > 0 THEN
         v_seed := source_hash(p_rule || '#' || TO_CHAR(p_attempt), p_scope, p_value, p_aux);
      ELSE
         v_seed := source_hash(p_rule, p_scope, p_value, p_aux);
      END IF;
      FOR v_index IN 1 .. LENGTH(p_value) LOOP
         IF TRUNC((v_index - 1) / 32) <> v_block THEN
            v_block := TRUNC((v_index - 1) / 32);
            v_stream_in := RAWTOHEX(v_seed) || ':' || TO_CHAR(v_block);
            v_stream := DBMS_CRYPTO.MAC(
               UTL_RAW.CAST_TO_RAW(v_stream_in),
               DBMS_CRYPTO.HMAC_SH256,
               g_secret);
            v_hex := RAWTOHEX(v_stream);
         END IF;

         v_position := MOD(v_index - 1, 32) * 2 + 1;
         v_high := INSTR('0123456789ABCDEF', SUBSTR(v_hex, v_position, 1)) - 1;
         v_low := INSTR('0123456789ABCDEF', SUBSTR(v_hex, v_position + 1, 1)) - 1;
         v_byte := v_high * 16 + v_low;
         v_piece := SUBSTR(p_value, v_index, 1);
         v_code := ASCII(v_piece);

         IF v_code BETWEEN 48 AND 57 THEN
            v_output := v_output || CHR(48 + MOD(v_byte, 10));
         ELSIF v_code BETWEEN 65 AND 90 THEN
            v_output := v_output || CHR(65 + MOD(v_byte, 26));
         ELSIF v_code BETWEEN 97 AND 122 THEN
            v_output := v_output || CHR(97 + MOD(v_byte, 26));
         ELSIF v_code BETWEEN 0 AND 127 THEN
            v_output := v_output || v_piece;
         ELSE
            v_output := v_output || 'X';
         END IF;
      END LOOP;

      IF v_output = p_value THEN
         FOR v_index IN 1 .. LENGTH(v_output) LOOP
            v_piece := SUBSTR(v_output, v_index, 1);
            v_code := ASCII(v_piece);
            IF v_code BETWEEN 48 AND 57 THEN
               v_output := SUBSTR(v_output, 1, v_index - 1)
                        || CHR(48 + MOD(v_code - 48 + 1, 10))
                        || SUBSTR(v_output, v_index + 1);
               EXIT;
            ELSIF v_code BETWEEN 65 AND 90 THEN
               v_output := SUBSTR(v_output, 1, v_index - 1)
                        || CHR(65 + MOD(v_code - 65 + 1, 26))
                        || SUBSTR(v_output, v_index + 1);
               EXIT;
            ELSIF v_code BETWEEN 97 AND 122 THEN
               v_output := SUBSTR(v_output, 1, v_index - 1)
                        || CHR(97 + MOD(v_code - 97 + 1, 26))
                        || SUBSTR(v_output, v_index + 1);
               EXIT;
            ELSIF v_code > 32 THEN
               v_output := SUBSTR(v_output, 1, v_index - 1)
                        || 'X'
                        || SUBSTR(v_output, v_index + 1);
               EXIT;
            END IF;
         END LOOP;
      END IF;

      RETURN v_output;
   END synthetic_text;

   FUNCTION iban_check_digits(
      p_country IN VARCHAR2,
      p_bban    IN VARCHAR2) RETURN VARCHAR2 IS
      v_input    VARCHAR2(4000);
      v_char     VARCHAR2(1);
      v_code     PLS_INTEGER;
      v_value    PLS_INTEGER;
      v_remainder PLS_INTEGER := 0;
   BEGIN
      IF p_country IS NULL OR p_bban IS NULL THEN
         RETURN NULL;
      END IF;

      v_input := UPPER(p_bban || p_country || '00');
      FOR v_index IN 1 .. LENGTH(v_input) LOOP
         v_char := SUBSTR(v_input, v_index, 1);
         v_code := ASCII(v_char);
         IF v_code BETWEEN 48 AND 57 THEN
            v_remainder := MOD(v_remainder * 10 + v_code - 48, 97);
         ELSIF v_code BETWEEN 65 AND 90 THEN
            v_value := v_code - 55;
            v_remainder := MOD(v_remainder * 10 + TRUNC(v_value / 10), 97);
            v_remainder := MOD(v_remainder * 10 + MOD(v_value, 10), 97);
         END IF;
      END LOOP;

      RETURN LPAD(TO_CHAR(98 - v_remainder), 2, '0');
   END iban_check_digits;

   FUNCTION synthetic_aux(
      p_rule    IN VARCHAR2,
      p_scope   IN VARCHAR2,
      p_value   IN VARCHAR2,
      p_aux     IN VARCHAR2 DEFAULT NULL,
      p_attempt IN PLS_INTEGER DEFAULT 0) RETURN VARCHAR2 IS
      v_synthetic_bban VARCHAR2(4000);
   BEGIN
      IF p_rule <> 'A3_IBAN_TUPLE' OR p_aux IS NULL THEN
         RETURN NULL;
      END IF;

      IF p_value IS NOT NULL AND p_scope IS NOT NULL AND p_scope <> CHR(1) THEN
         v_synthetic_bban := synthetic_text(p_rule, p_scope, p_value, p_aux, p_attempt);
         RETURN iban_check_digits(p_scope, v_synthetic_bban);
      END IF;

      RETURN synthetic_text('A3_IBAN_KEY', p_scope, p_aux, p_value, p_attempt);
   END synthetic_aux;

   PROCEDURE log_step(
      p_run_id  IN NUMBER,
      p_phase   IN VARCHAR2,
      p_object  IN VARCHAR2,
      p_status  IN VARCHAR2,
      p_rows    IN NUMBER,
      p_message IN VARCHAR2 DEFAULT NULL) IS
      PRAGMA AUTONOMOUS_TRANSACTION;
      v_sql VARCHAR2(1200);
   BEGIN
      v_sql := 'INSERT INTO ' || c_meta_owner || '.epf_step_log'
            || ' (run_id, step_id, phase, object_name, rule, status, rows_affected, message)'
            || ' VALUES (:1, ' || c_meta_owner || '.seq_epf_step_log.NEXTVAL,'
            || ' :2, :3, ''SYNTHETIC'', :4, :5, :6)';
      EXECUTE IMMEDIATE v_sql USING p_run_id, p_phase, p_object, p_status,
                                  p_rows, SUBSTR(p_message, 1, 4000);
      COMMIT;
   END log_step;

   PROCEDURE ensure_map(
      p_run_id     IN NUMBER,
      p_rule       IN VARCHAR2,
      p_source_sql IN VARCHAR2) IS
      v_rule_literal VARCHAR2(100) := DBMS_ASSERT.ENQUOTE_LITERAL(p_rule);
      v_sql          VARCHAR2(12000);
      v_rows         NUMBER;
      v_existing     NUMBER;
   BEGIN
      v_sql := 'SELECT COUNT(*) FROM ' || c_meta_owner || '.epf_synthetic_map'
            || ' WHERE rule_name = :1 AND ROWNUM = 1';
      EXECUTE IMMEDIATE v_sql INTO v_existing USING p_rule;

      v_sql := 'INSERT INTO ' || c_meta_owner
            || '.epf_synthetic_map'
            || ' (rule_name, scope_key, source_hash, synthetic_value, synthetic_aux, created_run_id)'
            || ' SELECT ' || v_rule_literal || ', s.scope_key,'
            || ' ' || c_epf_owner || '.epf_a3_synthetic.source_hash('
            || v_rule_literal || ', s.scope_key, s.source_value, s.source_aux),'
            || ' ' || c_epf_owner || '.epf_a3_synthetic.synthetic_text('
            || v_rule_literal || ', s.scope_key, s.source_value, s.source_aux),'
            || ' ' || c_epf_owner || '.epf_a3_synthetic.synthetic_aux('
            || v_rule_literal || ', s.scope_key, s.source_value, s.source_aux), :1'
            || ' FROM (SELECT DISTINCT scope_key, source_value, source_aux'
            || '         FROM (' || p_source_sql || ')) s';

      -- The query sees the map as of statement start, so with no rows for this
      -- rule the existence probes cannot match; skipping them avoids a probe per source value.
      IF v_existing = 0 THEN
         EXECUTE IMMEDIATE v_sql USING p_run_id;
         g_map_rows := g_map_rows + SQL%ROWCOUNT;
         RETURN;
      END IF;

      v_sql := v_sql
            || ' WHERE NOT EXISTS (SELECT /*+ INDEX_RS_ASC(m PK_EPF_SYNTHETIC_MAP) */ 1 FROM '
            || c_meta_owner || '.epf_synthetic_map m'
            || '  WHERE m.rule_name = ' || v_rule_literal
            || '    AND m.scope_key = s.scope_key'
            || '    AND m.source_hash = ' || c_epf_owner || '.epf_a3_synthetic.source_hash('
            || v_rule_literal || ', s.scope_key, s.source_value, s.source_aux))';
      -- Tuple sources can contain NULLs; scalar source queries exclude them.
      IF p_rule = 'A3_IBAN_TUPLE' THEN
         v_sql := v_sql
            || ' AND NOT EXISTS (SELECT /*+ INDEX_RS_ASC(m IX_EPF_SYNTH_MAP_OUTPUT) */ 1 FROM '
            || c_meta_owner || '.epf_synthetic_map m'
            || '  WHERE m.rule_name = ' || v_rule_literal
            || '    AND m.scope_key = s.scope_key'
            || '    AND (m.synthetic_value = s.source_value'
            || '         OR (m.synthetic_value IS NULL AND s.source_value IS NULL))'
            || '    AND (m.synthetic_aux = s.source_aux'
            || '         OR (m.synthetic_aux IS NULL AND s.source_aux IS NULL)))';
      ELSE
         v_sql := v_sql
            || ' AND NOT EXISTS (SELECT /*+ INDEX_RS_ASC(m IX_EPF_SYNTH_MAP_OUTPUT) */ 1 FROM '
            || c_meta_owner || '.epf_synthetic_map m'
            || '  WHERE m.rule_name = ' || v_rule_literal
            || '    AND m.scope_key = s.scope_key'
            || '    AND m.synthetic_value = s.source_value'
            || '    AND m.synthetic_aux IS NULL)';
      END IF;
      EXECUTE IMMEDIATE v_sql USING p_run_id;
      v_rows := SQL%ROWCOUNT;
      g_map_rows := g_map_rows + v_rows;
   END ensure_map;

   PROCEDURE assert_unique_outputs(
      p_run_id IN NUMBER,
      p_rule   IN VARCHAR2) IS
      v_sql   VARCHAR2(3000);
      v_count NUMBER;
   BEGIN
      v_sql := 'SELECT COUNT(*) FROM (SELECT scope_key, synthetic_value, synthetic_aux'
            || ' FROM ' || c_meta_owner || '.epf_synthetic_map'
            || ' WHERE rule_name = ' || DBMS_ASSERT.ENQUOTE_LITERAL(p_rule)
            || ' GROUP BY scope_key, synthetic_value, synthetic_aux'
            || ' HAVING COUNT(*) > 1)';
      EXECUTE IMMEDIATE v_sql INTO v_count;
      IF v_count > 0 THEN
         RAISE_APPLICATION_ERROR(-20930,
            'Synthetic mapping collision in rule ' || p_rule || '; no target data was changed.');
      END IF;
   END assert_unique_outputs;

   PROCEDURE assert_no_source_collision(
      p_run_id     IN NUMBER,
      p_rule       IN VARCHAR2,
      p_source_sql IN VARCHAR2) IS
      v_rule_literal VARCHAR2(100) := DBMS_ASSERT.ENQUOTE_LITERAL(p_rule);
      v_sql          VARCHAR2(12000);
      v_count        NUMBER;
   BEGIN
      -- The NVL equalities give the hash join exact value keys; without them only
      -- scope_key is a key and every source row is compared with its whole scope.
      -- The null-safe tests keep a real CHR(0) value distinct from NULL.
      v_sql := 'SELECT /*+ LEADING(m) USE_HASH(s) */ COUNT(*) FROM ('
            || p_source_sql || ') s'
            || ' JOIN ' || c_meta_owner || '.epf_synthetic_map m'
            || '   ON m.rule_name = ' || v_rule_literal
            || '  AND m.scope_key = s.scope_key'
            || '  AND NVL(m.synthetic_value, CHR(0)) = NVL(s.source_value, CHR(0))'
            || '  AND NVL(m.synthetic_aux, CHR(0)) = NVL(s.source_aux, CHR(0))'
            || '  AND (m.synthetic_value = s.source_value'
            || '       OR (m.synthetic_value IS NULL AND s.source_value IS NULL))'
            || '  AND (m.synthetic_aux = s.source_aux'
            || '       OR (m.synthetic_aux IS NULL AND s.source_aux IS NULL))'
            || ' WHERE m.source_hash <> ' || c_epf_owner
            || '.epf_a3_synthetic.source_hash('
            || v_rule_literal || ', s.scope_key, s.source_value, s.source_aux)';
      EXECUTE IMMEDIATE v_sql INTO v_count;
      IF v_count > 0 THEN
         RAISE_APPLICATION_ERROR(-20931,
            'A synthetic output matches a different original in rule ' || p_rule
            || '; no target data was changed.');
      END IF;
   END assert_no_source_collision;

   PROCEDURE apply_tuple(
      p_run_id     IN NUMBER,
      p_table      IN VARCHAR2,
      p_scope_expr IN VARCHAR2,
      p_value_col  IN VARCHAR2,
      p_aux_col    IN VARCHAR2,
      p_condition  IN VARCHAR2,
      p_rule       IN VARCHAR2) IS
      v_table     VARCHAR2(128) := DBMS_ASSERT.SIMPLE_SQL_NAME(UPPER(p_table));
      v_value_col VARCHAR2(128) := DBMS_ASSERT.SIMPLE_SQL_NAME(UPPER(p_value_col));
      v_aux_col   VARCHAR2(128) := DBMS_ASSERT.SIMPLE_SQL_NAME(UPPER(p_aux_col));
      v_rule      VARCHAR2(100) := DBMS_ASSERT.ENQUOTE_LITERAL(p_rule);
      v_sql       VARCHAR2(6000);
      v_rows      NUMBER;
   BEGIN
      -- Map rows are uncommitted here, so stale zero-row stats can otherwise favor a Cartesian plan.
      -- In batches (epf_anon_engine.run_batched), the range bounds the source and the target
      -- both. A value replaced cannot be told from an original: exact.
      v_sql := 'MERGE INTO ' || c_epf_owner || '.' || v_table || ' t'
            || ' USING (SELECT /*+ LEADING(t) USE_NL(m) INDEX(m PK_EPF_SYNTHETIC_MAP) {ROWID:t} */'
            || '                t.ROWID target_rowid, m.synthetic_value, m.synthetic_aux'
            || '          FROM ' || c_epf_owner || '.' || v_table || ' t'
            || '          JOIN ' || c_meta_owner || '.epf_synthetic_map m'
            || '            ON m.rule_name = ' || v_rule
            || '           AND m.scope_key = ' || p_scope_expr
            || '           AND m.source_hash = ' || c_epf_owner
            || '.epf_a3_synthetic.source_hash(' || v_rule || ', ' || p_scope_expr
            || ', t.' || v_value_col || ', t.' || v_aux_col || ')'
            || '         WHERE (' || p_condition || ')'
            || '           AND (t.' || v_value_col || ' IS NOT NULL OR t.'
            || v_aux_col || ' IS NOT NULL)'
            -- Skip outputs equal to the current value (e.g. whitespace-only text);
            -- DECODE compares NULLs as equal.
            || '           AND (DECODE(t.' || v_value_col || ', m.synthetic_value, 0, 1) = 1'
            || '             OR DECODE(t.' || v_aux_col || ', m.synthetic_aux, 0, 1) = 1){RANGE:t}) s'
            || ' ON (t.ROWID = s.target_rowid{RANGE:t})'
            || ' WHEN MATCHED THEN UPDATE SET t.' || v_value_col
            || ' = s.synthetic_value, t.' || v_aux_col || ' = s.synthetic_aux';
      v_rows := epf_anon_engine.run_batched('A3|' || v_table || '|' || v_value_col || '|' || p_rule, v_table,
                                            LOWER(v_table || '.' || v_value_col), v_sql, TRUE);
      g_field_rows := g_field_rows + v_rows;
   END apply_tuple;

   PROCEDURE apply_single(
      p_run_id     IN NUMBER,
      p_table      IN VARCHAR2,
      p_column     IN VARCHAR2,
      p_rule       IN VARCHAR2,
      p_condition  IN VARCHAR2 DEFAULT '1 = 1') IS
      v_table  VARCHAR2(128) := DBMS_ASSERT.SIMPLE_SQL_NAME(UPPER(p_table));
      v_column VARCHAR2(128) := DBMS_ASSERT.SIMPLE_SQL_NAME(UPPER(p_column));
      v_rule   VARCHAR2(100) := DBMS_ASSERT.ENQUOTE_LITERAL(p_rule);
      v_sql    VARCHAR2(6000);
      v_rows   NUMBER;
   BEGIN
      v_sql := 'MERGE INTO ' || c_epf_owner || '.' || v_table || ' t'
            || ' USING (SELECT /*+ LEADING(t) USE_NL(m) INDEX(m PK_EPF_SYNTHETIC_MAP) {ROWID:t} */'
            || '                t.ROWID target_rowid, m.synthetic_value'
            || '          FROM ' || c_epf_owner || '.' || v_table || ' t'
            || '          JOIN ' || c_meta_owner || '.epf_synthetic_map m'
            || '            ON m.rule_name = ' || v_rule
            || '           AND m.scope_key = ''ALL'''
            || '           AND m.source_hash = ' || c_epf_owner
            || '.epf_a3_synthetic.source_hash(' || v_rule
            || ', ''ALL'', t.' || v_column || ', NULL)'
            || '         WHERE (' || p_condition || ')'
            || '           AND t.' || v_column || ' IS NOT NULL'
            || '           AND DECODE(t.' || v_column || ', m.synthetic_value, 0, 1) = 1{RANGE:t}) s'
            || ' ON (t.ROWID = s.target_rowid{RANGE:t})'
            || ' WHEN MATCHED THEN UPDATE SET t.' || v_column || ' = s.synthetic_value';
      -- Exact, as apply_tuple: a remittance output may even equal another original.
      v_rows := epf_anon_engine.run_batched('A3|' || v_table || '|' || v_column || '|' || p_rule, v_table,
                                            LOWER(v_table || '.' || v_column), v_sql, TRUE);
      g_field_rows := g_field_rows + v_rows;
   END apply_single;

   PROCEDURE apply_codebis(
      p_run_id  IN NUMBER,
      p_column  IN VARCHAR2,
      p_rule    IN VARCHAR2) IS
   BEGIN
      apply_single(p_run_id, 'PAYMENT', p_column, p_rule);
   END apply_codebis;

   -- The hashes the changed columns feed: payments, their bulks and the reference
   -- accounts, by pages of 500 primary keys, each committed on a big table (epf_anon_engine.page_done):
   -- a run stopped here goes on after the last page.
   PROCEDURE refresh_hashes(p_run_id IN NUMBER) IS
      TYPE t_ids IS TABLE OF NUMBER INDEX BY PLS_INTEGER;
      TYPE t_hashes IS TABLE OF VARCHAR2(128) INDEX BY PLS_INTEGER;
      c_first  CONSTANT NUMBER := -1E125;
      c_filled CONSTANT VARCHAR2(1000) :=
            '(p.benef_account_bban IS NOT NULL'
         || ' OR p.benef_account_iban IS NOT NULL'
         || ' OR p.beneficiary_codebis IS NOT NULL'
         || ' OR p.benef_bank_codebis IS NOT NULL'
         || ' OR p.benef_account_codebis IS NOT NULL'
         || ' OR p.final_corresp_codebis IS NOT NULL'
         || ' OR p.interm_corresp_codebis IS NOT NULL'
         || ' OR p.remittance_info IS NOT NULL)';
      v_ids    t_ids;
      v_hashes t_hashes;
      v_sql    VARCHAR2(8000);
      v_read   NUMBER;
      v_rows   NUMBER;
      v_last   NUMBER;
      v_count  NUMBER;
   BEGIN
      v_sql := 'SELECT p.payment_id FROM ' || c_epf_owner || '.payment p'
            || ' WHERE ' || c_filled || ' AND p.payment_id > :1'
            || ' ORDER BY p.payment_id FETCH FIRST 500 ROWS ONLY';
      v_read := 0;
      v_rows := 0;
      v_last := epf_anon_engine.page_from('A3|HASH|PAYMENT', 'PAYMENT');
      LOOP
         EXECUTE IMMEDIATE v_sql BULK COLLECT INTO v_ids USING NVL(v_last, c_first);
         EXIT WHEN v_ids.COUNT = 0;
         v_hashes.DELETE;
         FOR i IN 1 .. v_ids.COUNT LOOP
            -- Same formula as payment_utils.GetPaymentHash, without its two
            -- autonomous, committed OP.SPEC_TRT_LOG inserts per payment.
            v_hashes(i) := LOWER(SUBSTR(RAWTOHEX(UTL_RAW.CAST_TO_RAW(
               DBMS_OBFUSCATION_TOOLKIT.MD5(input_string =>
                  payment_utils.getpaymentcharacteristic(TO_CHAR(v_ids(i)))))), 1, 128));
         END LOOP;
         FORALL i IN 1 .. v_ids.COUNT
            UPDATE payment
               SET hashcode = v_hashes(i)
             WHERE payment_id = v_ids(i)
               AND NVL(hashcode, CHR(0)) <> NVL(v_hashes(i), CHR(0));
         v_rows := v_rows + SQL%ROWCOUNT;
         v_read := v_read + v_ids.COUNT;
         v_last := v_ids(v_ids.COUNT);
         epf_anon_engine.page_done('A3|HASH|PAYMENT', 'payment hashes', v_last, v_read, v_rows);
      END LOOP;
      epf_anon_engine.page_end('A3|HASH|PAYMENT');
      g_hash_rows := g_hash_rows + v_rows;

      v_sql := 'SELECT b.bulk_payment_id FROM ' || c_epf_owner || '.bulk_payment b'
            || ' WHERE EXISTS (SELECT 1 FROM ' || c_epf_owner || '.payment p'
            || '  WHERE p.bulk_payment_id = b.bulk_payment_id AND ' || c_filled || ')'
            || ' AND b.bulk_payment_id > :1'
            || ' ORDER BY b.bulk_payment_id FETCH FIRST 500 ROWS ONLY';
      v_read := 0;
      v_rows := 0;
      v_last := epf_anon_engine.page_from('A3|HASH|BULK_PAYMENT', 'BULK_PAYMENT');
      LOOP
         EXECUTE IMMEDIATE v_sql BULK COLLECT INTO v_ids USING NVL(v_last, c_first);
         EXIT WHEN v_ids.COUNT = 0;
         v_hashes.DELETE;
         FOR i IN 1 .. v_ids.COUNT LOOP
            v_hashes(i) := payment_utils.getbulkpaymenthash(TO_CHAR(v_ids(i)));
         END LOOP;
         FORALL i IN 1 .. v_ids.COUNT
            UPDATE bulk_payment
               SET hashcode = v_hashes(i)
             WHERE bulk_payment_id = v_ids(i)
               AND NVL(hashcode, CHR(0)) <> NVL(v_hashes(i), CHR(0));
         v_rows := v_rows + SQL%ROWCOUNT;
         v_read := v_read + v_ids.COUNT;
         v_last := v_ids(v_ids.COUNT);
         epf_anon_engine.page_done('A3|HASH|BULK_PAYMENT', 'bulk_payment hashes', v_last, v_read, v_rows);
      END LOOP;
      epf_anon_engine.page_end('A3|HASH|BULK_PAYMENT');
      g_hash_rows := g_hash_rows + v_rows;

      v_sql := 'SELECT r.ref_bank_account_id FROM ' || c_epf_owner || '.ref_bank_account r'
            || ' WHERE (r.bban IS NOT NULL OR r.local_id IS NOT NULL OR r.key_iban IS NOT NULL)'
            || ' AND r.ref_bank_account_id > :1'
            || ' ORDER BY r.ref_bank_account_id FETCH FIRST 500 ROWS ONLY';
      v_read := 0;
      v_rows := 0;
      v_last := epf_anon_engine.page_from('A3|HASH|REF_BANK_ACCOUNT', 'REF_BANK_ACCOUNT');
      LOOP
         EXECUTE IMMEDIATE v_sql BULK COLLECT INTO v_ids USING NVL(v_last, c_first);
         EXIT WHEN v_ids.COUNT = 0;
         v_hashes.DELETE;
         FOR i IN 1 .. v_ids.COUNT LOOP
            v_hashes(i) := epf_utils.getdatahashcode(
               v_ids(i), 'REF_BANK_ACCOUNT_ID', 'REF_BANK_ACCOUNT');
         END LOOP;
         FORALL i IN 1 .. v_ids.COUNT
            UPDATE ref_bank_account
               SET hashcode = v_hashes(i)
             WHERE ref_bank_account_id = v_ids(i)
               AND NVL(hashcode, CHR(0)) <> NVL(v_hashes(i), CHR(0));
         v_rows := v_rows + SQL%ROWCOUNT;
         v_read := v_read + v_ids.COUNT;
         v_last := v_ids(v_ids.COUNT);
         epf_anon_engine.page_done('A3|HASH|REF_BANK_ACCOUNT', 'ref_bank_account hashes', v_last, v_read, v_rows);
      END LOOP;
      epf_anon_engine.page_end('A3|HASH|REF_BANK_ACCOUNT');
      g_hash_rows := g_hash_rows + v_rows;

      v_sql := 'SELECT COUNT(*) FROM ' || c_epf_owner || '.payment p'
            || ' WHERE ' || c_filled || ' AND p.hashcode IS NULL';
      EXECUTE IMMEDIATE v_sql INTO v_count;
      IF v_count > 0 THEN
         RAISE_APPLICATION_ERROR(-20932,
            'Payment hash routine returned NULL for ' || v_count || ' populated A3 row(s).');
      END IF;

      v_sql := 'SELECT COUNT(*) FROM ' || c_epf_owner || '.ref_bank_account r'
            || ' WHERE (r.bban IS NOT NULL OR r.local_id IS NOT NULL OR r.key_iban IS NOT NULL)'
            || '   AND r.hashcode IS NULL';
      EXECUTE IMMEDIATE v_sql INTO v_count;
      IF v_count > 0 THEN
         RAISE_APPLICATION_ERROR(-20933,
            'Reference hash routine returned NULL for ' || v_count || ' populated A3 row(s).');
      END IF;
   END refresh_hashes;

   PROCEDURE log_timing(
      p_run_id IN NUMBER,
      p_phase  IN VARCHAR2,
      p_object IN VARCHAR2,
      p_rows   IN NUMBER,
      p_start  IN PLS_INTEGER) IS
      v_seconds NUMBER := (DBMS_UTILITY.GET_TIME - p_start) / 100;
   BEGIN
      log_step(p_run_id, p_phase, p_object, 'OK', p_rows,
               'elapsed_s=' || TO_CHAR(v_seconds));
      DBMS_OUTPUT.PUT_LINE('EPF_A3|' || p_phase || '|' || p_object
                           || '|rows=' || TO_CHAR(p_rows)
                           || '|elapsed_s=' || TO_CHAR(v_seconds));
   END log_timing;

   -- A new output that equals a different original of the rule, or another output
   -- of the rule, is re-derived with a salted seed until none collide. Outputs that
   -- do not collide keep their attempt-0 value. Remittance is exempt by design.
   PROCEDURE resolve_collisions(
      p_run_id IN NUMBER,
      p_rule   IN VARCHAR2,
      p_source IN VARCHAR2) IS
      TYPE t_texts IS TABLE OF VARCHAR2(4000) INDEX BY PLS_INTEGER;
      c_max_attempts CONSTANT PLS_INTEGER := 10;
      v_rule_literal VARCHAR2(100) := DBMS_ASSERT.ENQUOTE_LITERAL(p_rule);
      v_start   PLS_INTEGER := DBMS_UTILITY.GET_TIME;
      v_rids    t_texts;
      v_scopes  t_texts;
      v_values  t_texts;
      v_auxs    t_texts;
      v_new     t_texts;
      v_new_aux t_texts;
      v_sql     VARCHAR2(16000);
      v_total   NUMBER := 0;

      FUNCTION same(p_left IN VARCHAR2, p_right IN VARCHAR2) RETURN VARCHAR2 IS
      BEGIN
         -- NVL equality gives the hash join a key; the null-safe test keeps it exact.
         RETURN ' AND NVL(' || p_left || ', CHR(0)) = NVL(' || p_right || ', CHR(0))'
             || ' AND (' || p_left || ' = ' || p_right
             || ' OR (' || p_left || ' IS NULL AND ' || p_right || ' IS NULL))';
      END same;
   BEGIN
      v_sql := 'WITH src AS (SELECT DISTINCT scope_key, source_value, source_aux'
            || '              FROM (' || p_source || ')),'
            || ' cand AS (SELECT ROWIDTOCHAR(m.ROWID) rid, m.scope_key, m.source_hash,'
            || '                 m.synthetic_value, m.synthetic_aux, s.source_value, s.source_aux'
            || '            FROM src s JOIN ' || c_meta_owner || '.epf_synthetic_map m'
            || '              ON m.rule_name = ' || v_rule_literal
            || '             AND m.scope_key = s.scope_key'
            || '             AND m.source_hash = ' || c_epf_owner || '.epf_a3_synthetic.source_hash('
            || v_rule_literal || ', s.scope_key, s.source_value, s.source_aux)'
            || '           WHERE m.created_run_id = :1)'
            || ' SELECT c2.rid, c2.scope_key, c2.source_value, c2.source_aux'
            || '   FROM cand c2 JOIN src o ON o.scope_key = c2.scope_key'
            || same('o.source_value', 'c2.synthetic_value')
            || same('o.source_aux', 'c2.synthetic_aux')
            -- An output may equal its own source (e.g. whitespace-only text); only a
            -- different original is a collision, matching assert_no_source_collision.
            || '    AND ' || c_epf_owner || '.epf_a3_synthetic.source_hash('
            || v_rule_literal || ', o.scope_key, o.source_value, o.source_aux) <> c2.source_hash'
            || ' UNION'
            || ' SELECT c3.rid, c3.scope_key, c3.source_value, c3.source_aux'
            || '   FROM cand c3 JOIN ' || c_meta_owner || '.epf_synthetic_map d'
            || '     ON d.rule_name = ' || v_rule_literal
            || '    AND d.scope_key = c3.scope_key AND d.source_hash <> c3.source_hash'
            || same('d.synthetic_value', 'c3.synthetic_value')
            || same('d.synthetic_aux', 'c3.synthetic_aux');

      FOR v_attempt IN 1 .. c_max_attempts + 1 LOOP
         EXECUTE IMMEDIATE v_sql
            BULK COLLECT INTO v_rids, v_scopes, v_values, v_auxs USING p_run_id;
         EXIT WHEN v_rids.COUNT = 0;
         IF v_attempt > c_max_attempts THEN
            RAISE_APPLICATION_ERROR(-20943,
               v_rids.COUNT || ' output(s) of rule ' || p_rule || ' still collide after '
               || c_max_attempts || ' re-derivations; no target data was changed.');
         END IF;

         FOR i IN 1 .. v_rids.COUNT LOOP
            v_new(i) := synthetic_text(p_rule, v_scopes(i), v_values(i), v_auxs(i), v_attempt);
            v_new_aux(i) := synthetic_aux(p_rule, v_scopes(i), v_values(i), v_auxs(i), v_attempt);
         END LOOP;
         FORALL i IN 1 .. v_rids.COUNT
            EXECUTE IMMEDIATE 'UPDATE ' || c_meta_owner || '.epf_synthetic_map'
                           || ' SET synthetic_value = :1, synthetic_aux = :2'
                           || ' WHERE ROWID = CHARTOROWID(:3)'
               USING v_new(i), v_new_aux(i), v_rids(i);
         v_total := v_total + v_rids.COUNT;
         v_new.DELETE;
         v_new_aux.DELETE;
      END LOOP;

      log_timing(p_run_id, 'RESOLVE', p_rule, v_total, v_start);
   END resolve_collisions;

   PROCEDURE map_rule(
      p_run_id  IN NUMBER,
      p_rule    IN VARCHAR2,
      p_source  IN VARCHAR2,
      p_resolve IN BOOLEAN) IS
      v_start  PLS_INTEGER := DBMS_UTILITY.GET_TIME;
      v_before NUMBER := g_map_rows;
   BEGIN
      ensure_map(p_run_id, p_rule, p_source);
      log_timing(p_run_id, 'MAP', p_rule, g_map_rows - v_before, v_start);
      IF p_resolve AND p_rule <> 'A3_REMITTANCE' THEN
         resolve_collisions(p_run_id, p_rule, p_source);
      END IF;
   END map_rule;

   PROCEDURE check_collision(
      p_run_id IN NUMBER,
      p_rule   IN VARCHAR2,
      p_source IN VARCHAR2) IS
      v_start PLS_INTEGER := DBMS_UTILITY.GET_TIME;
   BEGIN
      assert_no_source_collision(p_run_id, p_rule, p_source);
      log_timing(p_run_id, 'COLLISION', p_rule, 0, v_start);
   END check_collision;

   PROCEDURE build_maps(
      p_run_id  IN NUMBER,
      p_resolve IN BOOLEAN) IS
      v_source VARCHAR2(12000);
   BEGIN
      v_source := 'SELECT scope_key, source_value, source_aux FROM ('
         || ' SELECT NVL(benef_account_isocountry, CHR(1)) scope_key,'
         || '        benef_account_bban source_value, benef_account_iban source_aux'
         || '   FROM ' || c_epf_owner || '.payment'
         || '  WHERE benef_account_type = ''1'''
         || '    AND (benef_account_bban IS NOT NULL OR benef_account_iban IS NOT NULL)'
         || ' UNION'
         || ' SELECT NVL(iso_country_code, CHR(1)), bban, key_iban'
         || '   FROM ' || c_epf_owner || '.ref_bank_account'
         || '  WHERE bban IS NOT NULL OR key_iban IS NOT NULL)';
      map_rule(p_run_id, 'A3_IBAN_TUPLE', v_source, p_resolve);

      v_source := 'SELECT scope_key, source_value, source_aux FROM ('
         || ' SELECT ''ALL'' scope_key, benef_account_bban source_value,'
         || '        CAST(NULL AS VARCHAR2(4000)) source_aux'
         || '   FROM ' || c_epf_owner || '.payment'
         || '  WHERE benef_account_type <> ''1'' AND benef_account_bban IS NOT NULL'
         || ' UNION'
         || ' SELECT ''ALL'', local_id, CAST(NULL AS VARCHAR2(4000))'
         || '   FROM ' || c_epf_owner || '.ref_bank_account'
         || '  WHERE local_id IS NOT NULL)';
      map_rule(p_run_id, 'A3_LOCAL_ID', v_source, p_resolve);

      v_source := 'SELECT ''ALL'' scope_key, benef_account_iban source_value,'
         || '       CAST(NULL AS VARCHAR2(4000)) source_aux'
         || '  FROM ' || c_epf_owner || '.payment'
         || ' WHERE benef_account_type <> ''1'' AND benef_account_iban IS NOT NULL';
      map_rule(p_run_id, 'A3_NON_IBAN_CHECK', v_source, p_resolve);

      FOR v_rule IN (
         SELECT 'BENEFICIARY_CODEBIS' column_name, 'A3_CB_BENEFICIARY' rule_name FROM dual
         UNION ALL SELECT 'BENEF_BANK_CODEBIS', 'A3_CB_BANK' FROM dual
         UNION ALL SELECT 'BENEF_ACCOUNT_CODEBIS', 'A3_CB_ACCOUNT' FROM dual
         UNION ALL SELECT 'FINAL_CORRESP_CODEBIS', 'A3_CB_FINAL' FROM dual
         UNION ALL SELECT 'INTERM_CORRESP_CODEBIS', 'A3_CB_INTERMEDIATE' FROM dual
         UNION ALL SELECT 'REMITTANCE_INFO', 'A3_REMITTANCE' FROM dual
      ) LOOP
         v_source := 'SELECT ''ALL'' scope_key, ' || v_rule.column_name
            || ' source_value, CAST(NULL AS VARCHAR2(4000)) source_aux'
            || ' FROM ' || c_epf_owner || '.payment WHERE '
            || v_rule.column_name || ' IS NOT NULL';
         map_rule(p_run_id, v_rule.rule_name, v_source, p_resolve);
      END LOOP;
   END build_maps;

   PROCEDURE validate_maps(
      p_run_id        IN NUMBER,
      p_check_sources IN BOOLEAN) IS
      v_source VARCHAR2(12000);
      v_start  PLS_INTEGER := DBMS_UTILITY.GET_TIME;
   BEGIN
      FOR v_rule IN (
         SELECT 'A3_IBAN_TUPLE' rule_name FROM dual
         UNION ALL SELECT 'A3_LOCAL_ID' FROM dual
         UNION ALL SELECT 'A3_NON_IBAN_CHECK' FROM dual
         UNION ALL SELECT 'A3_CB_BENEFICIARY' FROM dual
         UNION ALL SELECT 'A3_CB_BANK' FROM dual
         UNION ALL SELECT 'A3_CB_ACCOUNT' FROM dual
         UNION ALL SELECT 'A3_CB_FINAL' FROM dual
         UNION ALL SELECT 'A3_CB_INTERMEDIATE' FROM dual
      ) LOOP
         assert_unique_outputs(p_run_id, v_rule.rule_name);
      END LOOP;
      log_timing(p_run_id, 'UNIQUE', 'A3 maps', 0, v_start);

      IF NOT p_check_sources THEN
         RETURN;
      END IF;

      -- Collision checks only test existence, so preserve duplicates and avoid a UNION sort.
      v_source := 'SELECT scope_key, source_value, source_aux FROM ('
         || ' SELECT NVL(benef_account_isocountry, CHR(1)) scope_key,'
         || '        benef_account_bban source_value, benef_account_iban source_aux'
         || '   FROM ' || c_epf_owner || '.payment'
         || '  WHERE benef_account_type = ''1'''
         || '    AND (benef_account_bban IS NOT NULL OR benef_account_iban IS NOT NULL)'
         || ' UNION ALL'
         || ' SELECT NVL(iso_country_code, CHR(1)), bban, key_iban'
         || '   FROM ' || c_epf_owner || '.ref_bank_account'
         || '  WHERE bban IS NOT NULL OR key_iban IS NOT NULL)';
      check_collision(p_run_id, 'A3_IBAN_TUPLE', v_source);

      v_source := 'SELECT scope_key, source_value, source_aux FROM ('
         || ' SELECT ''ALL'' scope_key, benef_account_bban source_value,'
         || '        CAST(NULL AS VARCHAR2(4000)) source_aux'
         || '   FROM ' || c_epf_owner || '.payment'
         || '  WHERE benef_account_type <> ''1'' AND benef_account_bban IS NOT NULL'
         || ' UNION ALL'
         || ' SELECT ''ALL'', local_id, CAST(NULL AS VARCHAR2(4000))'
         || '   FROM ' || c_epf_owner || '.ref_bank_account'
         || '  WHERE local_id IS NOT NULL)';
      check_collision(p_run_id, 'A3_LOCAL_ID', v_source);

      v_source := 'SELECT ''ALL'' scope_key, benef_account_iban source_value,'
         || '       CAST(NULL AS VARCHAR2(4000)) source_aux'
         || '  FROM ' || c_epf_owner || '.payment'
         || ' WHERE benef_account_type <> ''1'' AND benef_account_iban IS NOT NULL';
      check_collision(p_run_id, 'A3_NON_IBAN_CHECK', v_source);

      -- Remittance is exempt: short values may legitimately map many-to-one.
      FOR v_rule IN (
         SELECT 'BENEFICIARY_CODEBIS' column_name, 'A3_CB_BENEFICIARY' rule_name FROM dual
         UNION ALL SELECT 'BENEF_BANK_CODEBIS', 'A3_CB_BANK' FROM dual
         UNION ALL SELECT 'BENEF_ACCOUNT_CODEBIS', 'A3_CB_ACCOUNT' FROM dual
         UNION ALL SELECT 'FINAL_CORRESP_CODEBIS', 'A3_CB_FINAL' FROM dual
         UNION ALL SELECT 'INTERM_CORRESP_CODEBIS', 'A3_CB_INTERMEDIATE' FROM dual
      ) LOOP
         v_source := 'SELECT ''ALL'' scope_key, ' || v_rule.column_name
            || ' source_value, CAST(NULL AS VARCHAR2(4000)) source_aux'
            || ' FROM ' || c_epf_owner || '.payment WHERE '
            || v_rule.column_name || ' IS NOT NULL';
         check_collision(p_run_id, v_rule.rule_name, v_source);
      END LOOP;
   END validate_maps;

   PROCEDURE rehearse_maps(p_run_id IN NUMBER) IS
      v_mode   VARCHAR2(20);
      v_status VARCHAR2(20);
      v_start  PLS_INTEGER;
      v_error  VARCHAR2(4000);
   BEGIN
      EXECUTE IMMEDIATE 'SELECT run_mode, status FROM ' || c_meta_owner
                     || '.epf_run WHERE run_id = :1'
         INTO v_mode, v_status USING p_run_id;
      IF v_mode <> 'DRYRUN' OR v_status <> 'RUNNING' THEN
         RAISE_APPLICATION_ERROR(-20942, 'A3 rehearsal requires a RUNNING DRYRUN run.');
      END IF;

      load_secret;
      g_map_rows := 0;
      v_start := DBMS_UTILITY.GET_TIME;
      SAVEPOINT a3_rehearsal;
      BEGIN
         build_maps(p_run_id, TRUE);
         validate_maps(p_run_id, TRUE);
      EXCEPTION
         WHEN OTHERS THEN
            v_error := SUBSTR(SQLERRM, 1, 4000);
            ROLLBACK TO SAVEPOINT a3_rehearsal;
            log_step(p_run_id, 'REHEARSAL', 'A3 maps', 'ERROR', 0,
                     'Maps rolled back: ' || v_error);
            RAISE;
      END;
      ROLLBACK TO SAVEPOINT a3_rehearsal;
      log_timing(p_run_id, 'REHEARSAL', 'A3 maps', g_map_rows, v_start);
   END rehearse_maps;

   PROCEDURE apply_a3(p_run_id IN NUMBER) IS
      v_mode          VARCHAR2(20);
      v_status        VARCHAR2(20);
      v_count         NUMBER;
      v_total_changes NUMBER := 0;
      v_state         VARCHAR2(100);
      v_sql           VARCHAR2(12000);
      v_start         PLS_INTEGER;
      v_code          PLS_INTEGER;
      v_error         VARCHAR2(4000);
   BEGIN
      v_sql := 'SELECT run_mode, status FROM ' || c_meta_owner
            || '.epf_run WHERE run_id = :1';
      EXECUTE IMMEDIATE v_sql INTO v_mode, v_status USING p_run_id;
      IF v_mode NOT IN ('A3_EXECUTE', 'EXECUTE') OR v_status <> 'RUNNING' THEN
         RAISE_APPLICATION_ERROR(-20934,
            'A3 apply requires a RUNNING A3_EXECUTE run.');
      END IF;

      v_sql := 'SELECT COUNT(*) FROM ' || c_meta_owner
            || '.epf_inventory WHERE rule = ''SYNTHETIC''';
      EXECUTE IMMEDIATE v_sql INTO v_count;
      IF v_count <> 11 THEN
         RAISE_APPLICATION_ERROR(-20935,
            'A3 apply requires exactly eight PAYMENT and three REF_BANK_ACCOUNT synthetic inventory rows.');
      END IF;

      v_sql := 'SELECT COUNT(*) FROM ' || c_meta_owner || '.epf_inventory'
            || ' WHERE rule = ''SYNTHETIC'' AND ('
            || ' (table_name = ''PAYMENT'' AND column_name IN ('
            || '  ''BENEF_ACCOUNT_BBAN'', ''BENEF_ACCOUNT_IBAN'','
            || '  ''BENEFICIARY_CODEBIS'', ''BENEF_BANK_CODEBIS'','
            || '  ''BENEF_ACCOUNT_CODEBIS'', ''FINAL_CORRESP_CODEBIS'','
            || '  ''INTERM_CORRESP_CODEBIS'', ''REMITTANCE_INFO''))'
            || ' OR (table_name = ''REF_BANK_ACCOUNT'' AND column_name IN'
            || '  (''BBAN'', ''LOCAL_ID'', ''KEY_IBAN'')))';
      EXECUTE IMMEDIATE v_sql INTO v_count;
      IF v_count <> 11 THEN
         RAISE_APPLICATION_ERROR(-20936,
            'The loaded SYNTHETIC inventory does not match the approved A3 field set.');
      END IF;

      v_sql := 'SELECT state_value FROM ' || c_meta_owner
            || '.epf_synthetic_state WHERE state_key = ''A3_MAPS_VALIDATED''';
      BEGIN
         EXECUTE IMMEDIATE v_sql INTO v_state;
      EXCEPTION
         WHEN NO_DATA_FOUND THEN
            v_state := NULL;
      END;

      -- The maps are committed with the first batch: a run that stopped goes on with them.
      epf_anon_engine.hold('A3', 'PAYMENT,REF_BANK_ACCOUNT,BULK_PAYMENT');
      load_secret;
      g_map_rows := 0;
      g_field_rows := 0;
      g_hash_rows := 0;

      build_maps(p_run_id, v_state IS NULL);
      validate_maps(p_run_id, v_state IS NULL);
      IF v_state IS NULL THEN
         v_sql := 'INSERT INTO ' || c_meta_owner
               || '.epf_synthetic_state (state_key, state_value)'
               || ' VALUES (''A3_MAPS_VALIDATED'', ''Y'')';
         EXECUTE IMMEDIATE v_sql;
      ELSIF v_state <> 'Y' THEN
         RAISE_APPLICATION_ERROR(-20937,
            'A3 mapping validation state is not recognized; inspect EPF_SYNTHETIC_STATE.');
      END IF;

      v_start := DBMS_UTILITY.GET_TIME;
      apply_tuple(p_run_id, 'PAYMENT', 'NVL(t.benef_account_isocountry, CHR(1))',
                  'BENEF_ACCOUNT_BBAN', 'BENEF_ACCOUNT_IBAN',
                  't.benef_account_type = ''1''', 'A3_IBAN_TUPLE');
      apply_tuple(p_run_id, 'REF_BANK_ACCOUNT', 'NVL(t.iso_country_code, CHR(1))',
                  'BBAN', 'KEY_IBAN', '1 = 1', 'A3_IBAN_TUPLE');
      apply_single(p_run_id, 'PAYMENT', 'BENEF_ACCOUNT_BBAN', 'A3_LOCAL_ID',
                   't.benef_account_type <> ''1''');
      apply_single(p_run_id, 'REF_BANK_ACCOUNT', 'LOCAL_ID', 'A3_LOCAL_ID');
      apply_single(p_run_id, 'PAYMENT', 'BENEF_ACCOUNT_IBAN', 'A3_NON_IBAN_CHECK',
                   't.benef_account_type <> ''1''');
      apply_codebis(p_run_id, 'BENEFICIARY_CODEBIS', 'A3_CB_BENEFICIARY');
      apply_codebis(p_run_id, 'BENEF_BANK_CODEBIS', 'A3_CB_BANK');
      apply_codebis(p_run_id, 'BENEF_ACCOUNT_CODEBIS', 'A3_CB_ACCOUNT');
      apply_codebis(p_run_id, 'FINAL_CORRESP_CODEBIS', 'A3_CB_FINAL');
      apply_codebis(p_run_id, 'INTERM_CORRESP_CODEBIS', 'A3_CB_INTERMEDIATE');
      apply_single(p_run_id, 'PAYMENT', 'REMITTANCE_INFO', 'A3_REMITTANCE');
      log_timing(p_run_id, 'FIELDS', 'A3 fields', g_field_rows, v_start);

      -- Checked before the hashes: on tables too small for batches nothing is
      -- committed yet, and the part is undone whole.
      v_sql := 'SELECT COUNT(*) FROM ' || c_epf_owner || '.payment p'
            || ' WHERE p.benef_account_type = ''1'''
            || '   AND p.benef_account_isocountry IS NOT NULL'
            || '   AND p.benef_account_bban IS NOT NULL'
            || '   AND p.benef_account_iban IS NOT NULL'
            || '   AND p.benef_account_iban <> ' || c_epf_owner
            || '.epf_a3_synthetic.iban_check_digits(p.benef_account_isocountry, p.benef_account_bban)';
      EXECUTE IMMEDIATE v_sql INTO v_count;
      IF v_count > 0 THEN
         RAISE_APPLICATION_ERROR(-20938,
            'A3 produced ' || v_count || ' PAYMENT IBAN checksum mismatch(es).');
      END IF;

      v_sql := 'SELECT COUNT(*) FROM ' || c_epf_owner || '.ref_bank_account r'
            || ' WHERE r.iso_country_code IS NOT NULL AND r.bban IS NOT NULL'
            || '   AND r.key_iban IS NOT NULL'
            || '   AND r.key_iban <> ' || c_epf_owner
            || '.epf_a3_synthetic.iban_check_digits(r.iso_country_code, r.bban)';
      EXECUTE IMMEDIATE v_sql INTO v_count;
      IF v_count > 0 THEN
         RAISE_APPLICATION_ERROR(-20939,
            'A3 produced ' || v_count || ' REF_BANK_ACCOUNT IBAN checksum mismatch(es).');
      END IF;

      v_start := DBMS_UTILITY.GET_TIME;
      refresh_hashes(p_run_id);
      log_timing(p_run_id, 'HASH', 'A3 hashes', g_hash_rows, v_start);

      v_total_changes := g_field_rows + g_hash_rows;
      -- Committed with the change itself: a run lost before its APPLY row is logged
      -- still finds A3 done (the engine's slice_done_in), and never applies it twice.
      EXECUTE IMMEDIATE 'MERGE INTO ' || c_meta_owner || '.epf_synthetic_state s'
         || ' USING (SELECT ''A3_APPLIED'' state_key FROM dual) n ON (s.state_key = n.state_key)'
         || ' WHEN MATCHED THEN UPDATE SET s.state_value = :1, s.updated_at = SYSTIMESTAMP'
         || ' WHEN NOT MATCHED THEN INSERT (state_key, state_value) VALUES (''A3_APPLIED'', :2)'
         USING TO_CHAR(p_run_id), TO_CHAR(p_run_id);
      epf_anon_engine.part_done('A3');
      COMMIT;

      log_step(p_run_id, 'APPLY', 'A3 SYNTHETIC', 'OK', v_total_changes,
               'A3 fields transformed; payment, bulk-payment, and reference hashes refreshed.');
      DBMS_OUTPUT.PUT_LINE('EPF_A3|COMPLETE|changed_rows=' || TO_CHAR(v_total_changes)
                           || '|map_rows=' || TO_CHAR(g_map_rows)
                           || '|field_rows=' || TO_CHAR(g_field_rows)
                           || '|hash_rows=' || TO_CHAR(g_hash_rows));
   EXCEPTION
      WHEN OTHERS THEN
         v_code := SQLCODE;
         v_error := SUBSTR(SQLERRM, 1, 4000);
         ROLLBACK;
         log_step(p_run_id, 'APPLY', 'A3 SYNTHETIC', CASE WHEN v_code = -20850 THEN 'STOPPED' ELSE 'ERROR' END, 0,
                  epf_anon_engine.part_note(v_error));
         RAISE;
   END apply_a3;
END epf_a3_synthetic;
/

SHOW ERRORS PACKAGE BODY &epf_owner..epf_a3_synthetic

DECLARE
   c_epf_owner CONSTANT VARCHAR2(128) := UPPER('&epf_owner');
   v_invalid   PLS_INTEGER;
   v_errors    VARCHAR2(2000);
BEGIN
   SELECT COUNT(*)
     INTO v_invalid
     FROM dba_objects
    WHERE owner = c_epf_owner
      AND object_name = 'EPF_A3_SYNTHETIC'
      AND object_type IN ('PACKAGE', 'PACKAGE BODY')
      AND status <> 'VALID';
   IF v_invalid > 0 THEN
      SELECT LISTAGG(type || ' line ' || line || ': ' || text, CHR(10))
             WITHIN GROUP (ORDER BY type, sequence)
        INTO v_errors
        FROM dba_errors
       WHERE owner = c_epf_owner
         AND name = 'EPF_A3_SYNTHETIC';
      RAISE_APPLICATION_ERROR(-20826,
         'EPF_A3_SYNTHETIC did not compile: ' || SUBSTR(v_errors, 1, 1800));
   END IF;
   DBMS_OUTPUT.PUT_LINE('EPF_A3_SYNTHETIC is VALID in ' || c_epf_owner || '.');
END;
/
