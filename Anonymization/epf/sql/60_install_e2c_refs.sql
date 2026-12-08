-- ============================================================================
-- EPF-E2c: client references joined by value (external ids, message ids, file names)
-- ============================================================================
-- Install after 10_create_metadata_schema.sql, 30_install_engine.sql and
-- 40_install_a3_synthetic.sql (it reuses that package's keyed hash and its
-- shape-preserving text function).
-- Usage: @epf/sql/60_install_e2c_refs.sql ANON_META OPPAYMENTS OP
--
-- Every inventory TRANSLATE column is replaced through one map per domain, so
-- the same original gets the same replacement in every column of its domain:
--   BULK_EXT, PAYMENT_REF, MSG_ID, TX_FILE, IMPORT_FILE.
-- A replacement keeps the shape of the original (digits stay digits, letters
-- stay letters, separators stay) and its length; file names keep a short
-- extension. Kept unchanged: NULL, the placeholder '*', any value whose space of
-- same-shape values (10 per digit, 26 per letter) holds 10,000 or fewer, such as
-- a number of 1 to 4 digits (too crowded for a one-to-one replacement of the same
-- length), a replacement that still collides after several attempts, and, in
-- BULK_EXT and PAYMENT_REF, a value that is an OP operation number
-- (op.histo_operation.num_operation or op.histo_reglement.op_finance), because
-- OP keeps those numbers and the EPF-to-OP link must keep working.
-- The map lives in EPF_SYNTHETIC_MAP (rule E2C_<domain>, scope ALL); the
-- originals are only held in the session-private EPF_REF_SOURCE during a run.
-- No output equals any original or another output of its domain; a collision
-- is re-derived with a new attempt or the run stops before changing data.
-- ============================================================================

DEFINE meta_owner = &1
DEFINE epf_owner = &2
DEFINE op_owner = &3

SET SERVEROUTPUT ON SIZE UNLIMITED FORMAT WRAPPED
SET FEEDBACK OFF
SET VERIFY OFF
SET ECHO OFF
SET DEFINE ON
WHENEVER SQLERROR EXIT SQL.SQLCODE

DECLARE
   c_epf_owner CONSTANT VARCHAR2(128) := UPPER('&epf_owner');
   c_op_owner  CONSTANT VARCHAR2(128) := UPPER('&op_owner');
   v_count     PLS_INTEGER;
BEGIN
   IF NOT REGEXP_LIKE(c_op_owner, '^[A-Z][A-Z0-9_$#]{0,29}$') THEN
      RAISE_APPLICATION_ERROR(-20990, 'Invalid OP owner name.');
   END IF;
   -- A definer-rights package needs a direct (or PUBLIC) grant on the OP tables it reads.
   -- One it gives is written to epf_grant: --cleanup revokes it, and only it.
   IF c_op_owner <> c_epf_owner THEN
      FOR r IN (SELECT 'HISTO_OPERATION' tab FROM dual UNION ALL SELECT 'HISTO_REGLEMENT' FROM dual) LOOP
         SELECT COUNT(*) INTO v_count FROM dba_tables WHERE owner = c_op_owner AND table_name = r.tab;
         IF v_count = 1 THEN
            SELECT COUNT(*) INTO v_count FROM dba_tab_privs
             WHERE owner = c_op_owner AND table_name = r.tab AND privilege = 'SELECT'
               AND grantee IN (c_epf_owner, 'PUBLIC');
            IF v_count = 0 THEN
               EXECUTE IMMEDIATE 'GRANT SELECT ON ' || c_op_owner || '.' || r.tab || ' TO ' || c_epf_owner;
               EXECUTE IMMEDIATE 'MERGE INTO &meta_owner..epf_grant g'
                              || ' USING (SELECT :1 o, :2 n FROM dual) s'
                              || ' ON (g.object_owner = s.o AND g.object_name = s.n AND g.privilege = ''SELECT'')'
                              || ' WHEN NOT MATCHED THEN INSERT (object_owner, object_name, privilege)'
                              || ' VALUES (s.o, s.n, ''SELECT'')'
                  USING c_op_owner, r.tab;
               COMMIT;
               DBMS_OUTPUT.PUT_LINE('  granted SELECT on ' || LOWER(c_op_owner || '.' || r.tab)
                                    || ' to ' || LOWER(c_epf_owner));
            END IF;
         END IF;
      END LOOP;
   END IF;
END;
/

CREATE OR REPLACE PACKAGE &epf_owner..epf_e2c_refs AUTHID DEFINER AS
   -- The replacement of one original (attempt 0 is the first choice; a higher
   -- attempt re-derives it after a collision). Public so SQL can call it.
   FUNCTION replacement(
      p_domain  IN VARCHAR2,
      p_value   IN VARCHAR2,
      p_attempt IN PLS_INTEGER DEFAULT 0) RETURN VARCHAR2;

   -- Inside a DRYRUN: builds and validates every map, counts what E2c would
   -- change per column, then rolls everything back. Changes no target data.
   PROCEDURE rehearse(p_run_id IN NUMBER);

   -- Translates every E2c column, refreshes the hashes it feeds, verifies and commits.
   PROCEDURE apply_refs(p_run_id IN NUMBER);
END epf_e2c_refs;
/

SHOW ERRORS PACKAGE &epf_owner..epf_e2c_refs

CREATE OR REPLACE PACKAGE BODY &epf_owner..epf_e2c_refs AS
   c_meta_owner CONSTANT VARCHAR2(128) := UPPER('&meta_owner');
   c_epf_owner  CONSTANT VARCHAR2(128) := UPPER('&epf_owner');
   c_op_owner   CONSTANT VARCHAR2(128) := UPPER('&op_owner');
   c_max_passes CONSTANT PLS_INTEGER := 14;
   -- After this many re-derivations a replacement that still collides stays as it
   -- is: its space of same-shape values is too crowded for a free replacement.
   c_derive_passes CONSTANT PLS_INTEGER := 6;
   -- Size test of a FILE_INTEGRATION row for the application's data hash (see refresh_hashes).
   c_hash_max_chars CONSTANT PLS_INTEGER := 20000;
   c_hash_size_sql  CONSTANT VARCHAR2(200) :=
      'NVL(DBMS_LOB.GETLENGTH(file_content), 0) + NVL(DBMS_LOB.GETLENGTH(content_to_sign), 0)';

   TYPE t_entry IS RECORD (
      tab     VARCHAR2(30),
      col     VARCHAR2(30),
      dom     VARCHAR2(20),
      cond    VARCHAR2(200),
      present BOOLEAN);
   TYPE t_entries IS TABLE OF t_entry;
   TYPE t_names IS TABLE OF VARCHAR2(30);
   g_entries t_entries;
   g_tables  t_names;
   g_domains CONSTANT t_names := t_names('BULK_EXT', 'PAYMENT_REF', 'MSG_ID', 'TX_FILE', 'IMPORT_FILE');

   FUNCTION replacement(
      p_domain  IN VARCHAR2,
      p_value   IN VARCHAR2,
      p_attempt IN PLS_INTEGER DEFAULT 0) RETURN VARCHAR2 IS
      v_ext  VARCHAR2(10);
      v_stem VARCHAR2(4000);
   BEGIN
      IF p_value IS NULL THEN
         RETURN NULL;
      END IF;
      IF p_domain IN ('TX_FILE', 'IMPORT_FILE') THEN
         v_ext := REGEXP_SUBSTR(p_value, '\.[A-Za-z][A-Za-z0-9]{1,3}$');
      END IF;
      v_stem := SUBSTR(p_value, 1, LENGTH(p_value) - NVL(LENGTH(v_ext), 0));
      IF v_stem IS NULL THEN
         RETURN p_value;
      END IF;
      RETURN &epf_owner..epf_a3_synthetic.synthetic_text(
                'E2C_' || p_domain, 'ALL', v_stem, NULL, p_attempt) || v_ext;
   END replacement;

   PROCEDURE add_entry(
      p_tab  IN VARCHAR2,
      p_col  IN VARCHAR2,
      p_dom  IN VARCHAR2,
      p_cond IN VARCHAR2 DEFAULT '1 = 1') IS
      v_count PLS_INTEGER;
   BEGIN
      g_entries.EXTEND;
      g_entries(g_entries.COUNT).tab := p_tab;
      g_entries(g_entries.COUNT).col := p_col;
      g_entries(g_entries.COUNT).dom := p_dom;
      g_entries(g_entries.COUNT).cond := p_cond;
      SELECT COUNT(*) INTO v_count
        FROM all_tab_columns
       WHERE owner = c_epf_owner AND table_name = p_tab AND column_name = p_col;
      g_entries(g_entries.COUNT).present := v_count = 1;
      IF v_count = 1 AND p_tab NOT MEMBER OF g_tables THEN
         g_tables.EXTEND;
         g_tables(g_tables.COUNT) := p_tab;
      END IF;
   END add_entry;

   -- Mirrors the TRANSLATE rows of config/inventory_epf.csv. Tables or columns
   -- absent on a database are skipped.
   PROCEDURE load_entries IS
   BEGIN
      g_entries := t_entries();
      g_tables := t_names();
      add_entry('BULK_PAYMENT', 'EXTERNAL_ID', 'BULK_EXT');
      add_entry('PAYMENT_ADDITIONAL_INFO', 'VALUE', 'BULK_EXT', 't.key IN (''AFB320_BULK_EXTERNAL_ID'')');
      add_entry('IMPORT_AUDIT', 'BULK_EXTERNAL_PAYMENT_ID', 'BULK_EXT');
      add_entry('IMPORT_AUDIT_MESSAGES', 'EXTERNAL_BULK_ID', 'BULK_EXT');
      add_entry('NOTIFICATION_EXECUTION', 'BULK_PAYMENT_EXTERNAL_ID', 'BULK_EXT');
      add_entry('IMPORT_AUDIT_ERROR', 'EXTERNAL_BULK_ID', 'BULK_EXT');
      add_entry('REST_API_CLIENT_MESSAGE', 'EXTERNAL_BULK_ID', 'BULK_EXT');

      add_entry('PAYMENT', 'EXTERNAL_ID', 'PAYMENT_REF');
      add_entry('PAYMENT', 'END_TO_END_ID', 'PAYMENT_REF');
      add_entry('ADMIN_TEMPLATE', 'END_TO_END_ID', 'PAYMENT_REF');
      add_entry('IMPORT_AUDIT_MESSAGES', 'EXTERNAL_PAYMENT_ID', 'PAYMENT_REF');
      add_entry('IMPORT_AUDIT_MESSAGES', 'END_TO_END_ID', 'PAYMENT_REF');
      add_entry('NOTIFICATION_EXECUTION', 'PAYMENT_EXTERNAL_ID', 'PAYMENT_REF');
      add_entry('IMPORT_AUDIT_ERROR', 'EXTERNAL_PAYMENT_ID', 'PAYMENT_REF');

      add_entry('PAYMENT_ADDITIONAL_INFO', 'VALUE', 'MSG_ID', 't.key IN (''MsgId'')');
      add_entry('BULK_PAYMENT_ADDITIONAL_INFO', 'VALUE', 'MSG_ID', 't.key IN (''MsgId'')');
      add_entry('IMPORT_AUDIT_MESSAGES', 'EXTERNAL_MSG_ID', 'MSG_ID');

      add_entry('TRANSMISSION_EXECUTION_AUDIT', 'FILE_NAME', 'TX_FILE');
      add_entry('FILE_DISPATCHING', 'FILE_NAME', 'TX_FILE');
      add_entry('CONFIRMATION_EXCHANGE_AUDIT', 'FILE_NAME', 'TX_FILE');

      add_entry('IMPORT_AUDIT', 'FILE_NAME', 'IMPORT_FILE');
      add_entry('IMPORT_AUDIT_MESSAGES', 'FILE_NAME', 'IMPORT_FILE');
      add_entry('FILE_INTEGRATION', 'FILE_NAME', 'IMPORT_FILE');
      add_entry('IMPORT_AUDIT_ERROR', 'FILE_NAME', 'IMPORT_FILE');
      add_entry('REST_API_CLIENT_MESSAGE', 'FILE_NAME', 'IMPORT_FILE');
   END load_entries;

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
         || ' :2, :3, ''TRANSLATE'', :4, :5, :6)'
         USING p_run_id, p_phase, p_object, p_status, p_rows, SUBSTR(p_message, 1, 4000);
      COMMIT;
      DBMS_OUTPUT.PUT_LINE('EPF_E2C|' || p_phase || '|' || p_object || '|' || p_status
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

   FUNCTION domain_has_entries(p_dom IN VARCHAR2) RETURN BOOLEAN IS
   BEGIN
      FOR i IN 1 .. g_entries.COUNT LOOP
         IF g_entries(i).present AND g_entries(i).dom = p_dom THEN
            RETURN TRUE;
         END IF;
      END LOOP;
      RETURN FALSE;
   END domain_has_entries;

   FUNCTION rule_lit(p_dom IN VARCHAR2) RETURN VARCHAR2 IS
   BEGIN
      RETURN DBMS_ASSERT.ENQUOTE_LITERAL('E2C_' || p_dom);
   END rule_lit;

   -- All populated values of a domain, one SELECT per present entry.
   FUNCTION union_sql(p_dom IN VARCHAR2) RETURN VARCHAR2 IS
      v_sql VARCHAR2(32767);
   BEGIN
      FOR i IN 1 .. g_entries.COUNT LOOP
         IF g_entries(i).present AND g_entries(i).dom = p_dom THEN
            v_sql := v_sql || CASE WHEN v_sql IS NOT NULL THEN ' UNION ALL ' END
                  || 'SELECT t.' || g_entries(i).col || ' v FROM '
                  || c_epf_owner || '.' || g_entries(i).tab || ' t'
                  || ' WHERE t.' || g_entries(i).col || ' IS NOT NULL AND (' || g_entries(i).cond || ')';
         END IF;
      END LOOP;
      RETURN v_sql;
   END union_sql;

   -- 1 when the original stays as it is: the placeholder, or a value whose space
   -- of same-shape values (10 per digit, 26 per letter) holds 10,000 or fewer
   -- (e.g. any number of 1 to 4 digits), too crowded for a one-to-one replacement.
   -- The nested CASE and NO_UNNEST keep TO_NUMBER away from values that are not numbers.
   FUNCTION keep_sql(p_dom IN VARCHAR2) RETURN VARCHAR2 IS
      v_sql VARCHAR2(4000);
   BEGIN
      v_sql := 'CASE WHEN d.v = ''*'' OR REGEXP_COUNT(d.v, ''[0-9]'')'
            || ' + REGEXP_COUNT(d.v, ''[A-Za-z]'') * 1.415 <= 4 THEN 1';
      IF p_dom IN ('BULK_EXT', 'PAYMENT_REF') THEN
         v_sql := v_sql
            || ' WHEN REGEXP_LIKE(d.v, ''^[0-9]{1,15}$'') THEN'
            || '  CASE WHEN EXISTS (SELECT /*+ NO_UNNEST */ 1 FROM ' || c_meta_owner
            || '.epf_op_numbers w WHERE w.num = TO_NUMBER(d.v)) THEN 1 ELSE 0 END';
      END IF;
      RETURN v_sql || ' ELSE 0 END';
   END keep_sql;

   -- Original -> replacement for every original whose map row changes it. The
   -- map is uncommitted here, so its statistics are empty: the hints fix the plan.
   FUNCTION changed_sql(p_dom IN VARCHAR2) RETURN VARCHAR2 IS
   BEGIN
      RETURN 'SELECT /*+ LEADING(s) USE_NL(m) INDEX(m PK_EPF_SYNTHETIC_MAP) */'
          || ' s.src_value, m.synthetic_value dst'
          || ' FROM ' || c_meta_owner || '.epf_ref_source s'
          || ' JOIN ' || c_meta_owner || '.epf_synthetic_map m'
          || '   ON m.rule_name = ' || rule_lit(p_dom) || ' AND m.scope_key = ''ALL'''
          || '  AND m.source_hash = s.source_hash'
          || ' WHERE m.synthetic_value <> s.src_value';
   END changed_sql;

   -- Rows of this run whose output equals another output, another original, or
   -- (in the OP-linked domains) an OP operation number.
   FUNCTION collision_sql(p_dom IN VARCHAR2, p_run_id IN NUMBER) RETURN VARCHAR2 IS
      v_map VARCHAR2(200) := c_meta_owner || '.epf_synthetic_map';
      v_op  VARCHAR2(4000);
   BEGIN
      IF p_dom IN ('BULK_EXT', 'PAYMENT_REF') THEN
         v_op := ' UNION'
          || ' SELECT m3.ROWID, m3.source_hash FROM ' || v_map || ' m3'
          || '  WHERE m3.rule_name = ' || rule_lit(p_dom) || ' AND m3.scope_key = ''ALL'''
          || '    AND m3.created_run_id = ' || TO_CHAR(p_run_id) || ' AND m3.synthetic_aux IS NULL'
          || '    AND CASE WHEN REGEXP_LIKE(m3.synthetic_value, ''^[0-9]{1,15}$'') THEN'
          || '         CASE WHEN EXISTS (SELECT /*+ NO_UNNEST */ 1 FROM ' || c_meta_owner
          || '.epf_op_numbers w WHERE w.num = TO_NUMBER(m3.synthetic_value)) THEN 1 ELSE 0 END'
          || '         ELSE 0 END = 1';
      END IF;
      -- The collisions found once, then their originals by a hash join: never the
      -- sources first with the collision search repeated for each of them.
      RETURN 'SELECT /*+ LEADING(c s) USE_HASH(s) NO_PUSH_PRED(c) */ c.rid, s.src_value FROM ('
          || ' SELECT /*+ LEADING(m1) USE_NL(o) INDEX(o IX_EPF_SYNTH_MAP_OUTPUT) */'
          || '        m1.ROWID rid, m1.source_hash'
          || '   FROM ' || v_map || ' m1 JOIN ' || v_map || ' o'
          || '     ON o.rule_name = m1.rule_name AND o.scope_key = m1.scope_key'
          || '    AND o.synthetic_value = m1.synthetic_value AND o.source_hash <> m1.source_hash'
          || '    AND (o.synthetic_aux = ''KEEP'' OR o.source_hash < m1.source_hash)'
          || '  WHERE m1.rule_name = ' || rule_lit(p_dom) || ' AND m1.scope_key = ''ALL'''
          || '    AND m1.created_run_id = ' || TO_CHAR(p_run_id) || ' AND m1.synthetic_aux IS NULL'
          || ' UNION'
          || ' SELECT /*+ LEADING(s2) USE_NL(m2) INDEX(m2 IX_EPF_SYNTH_MAP_OUTPUT) */'
          || '        m2.ROWID, m2.source_hash'
          || '   FROM ' || c_meta_owner || '.epf_ref_source s2 JOIN ' || v_map || ' m2'
          || '     ON m2.rule_name = ' || rule_lit(p_dom) || ' AND m2.scope_key = ''ALL'''
          || '    AND m2.synthetic_value = s2.src_value AND m2.source_hash <> s2.source_hash'
          || '    AND m2.created_run_id = ' || TO_CHAR(p_run_id) || ' AND m2.synthetic_aux IS NULL'
          || v_op
          || ' ) c JOIN ' || c_meta_owner || '.epf_ref_source s ON s.source_hash = c.source_hash';
   END collision_sql;

   -- Fills EPF_REF_SOURCE with the domain's distinct originals, adds the map rows
   -- the domain still needs, and re-derives every colliding replacement.
   PROCEDURE build_domain(p_run_id IN NUMBER, p_dom IN VARCHAR2) IS
      v_start    PLS_INTEGER := DBMS_UTILITY.GET_TIME;
      v_lit      VARCHAR2(100) := rule_lit(p_dom);
      v_map      VARCHAR2(200) := c_meta_owner || '.epf_synthetic_map';
      v_src      VARCHAR2(200) := c_meta_owner || '.epf_ref_source';
      v_existing NUMBER;
      v_sources  NUMBER;
      v_kept     NUMBER;
      v_mapped   NUMBER;
      v_replaced NUMBER;
      v_new      NUMBER;
      v_changed  NUMBER;
      v_left     NUMBER;
      TYPE t_rids IS TABLE OF ROWID;
      TYPE t_vals IS TABLE OF VARCHAR2(4000);
      TYPE t_dsts IS TABLE OF VARCHAR2(4000) INDEX BY PLS_INTEGER;
      v_rids     t_rids;
      v_srcs     t_vals;
      v_dsts     t_dsts;
   BEGIN
      EXECUTE IMMEDIATE 'DELETE FROM ' || v_src;
      EXECUTE IMMEDIATE
         'INSERT INTO ' || v_src || ' (src_value, source_hash, keep_flag, state)'
         || ' SELECT d.v, ' || c_epf_owner || '.epf_a3_synthetic.source_hash(' || v_lit
         || ', ''ALL'', d.v, NULL), ' || keep_sql(p_dom) || ', 0'
         || '   FROM (SELECT DISTINCT v FROM (' || union_sql(p_dom) || ')) d';
      v_sources := SQL%ROWCOUNT;

      -- A rerun finds its earlier map: an original already mapped, or a value
      -- that is itself a replacement, needs nothing.
      EXECUTE IMMEDIATE 'SELECT COUNT(*) FROM ' || v_map || ' WHERE rule_name = ' || v_lit
                     || ' AND ROWNUM = 1' INTO v_existing;
      IF v_existing > 0 THEN
         EXECUTE IMMEDIATE
            'UPDATE ' || v_src || ' s SET state = 1 WHERE EXISTS ('
            || 'SELECT /*+ INDEX(m PK_EPF_SYNTHETIC_MAP) */ 1 FROM ' || v_map || ' m'
            || ' WHERE m.rule_name = ' || v_lit || ' AND m.scope_key = ''ALL'''
            || '   AND m.source_hash = s.source_hash)';
         EXECUTE IMMEDIATE
            'UPDATE ' || v_src || ' s SET state = 2 WHERE state = 0 AND EXISTS ('
            || 'SELECT /*+ INDEX_RS_ASC(m IX_EPF_SYNTH_MAP_OUTPUT) */ 1 FROM ' || v_map || ' m'
            || ' WHERE m.rule_name = ' || v_lit || ' AND m.scope_key = ''ALL'''
            || '   AND m.synthetic_value = s.src_value AND m.source_hash <> s.source_hash'
            || '   AND m.synthetic_aux IS NULL)';
      END IF;
      EXECUTE IMMEDIATE
         'SELECT COUNT(CASE WHEN keep_flag = 1 THEN 1 END), COUNT(CASE WHEN state = 1 THEN 1 END),'
         || ' COUNT(CASE WHEN state = 2 THEN 1 END), COUNT(CASE WHEN state = 0 THEN 1 END)'
         || ' FROM ' || v_src
         INTO v_kept, v_mapped, v_replaced, v_new;

      EXECUTE IMMEDIATE
         'INSERT INTO ' || v_map
         || ' (rule_name, scope_key, source_hash, synthetic_value, synthetic_aux, created_run_id)'
         || ' SELECT ' || v_lit || ', ''ALL'', s.source_hash,'
         || ' CASE WHEN s.keep_flag = 1 THEN s.src_value ELSE '
         || c_epf_owner || '.epf_e2c_refs.replacement(''' || p_dom || ''', s.src_value, 0) END,'
         || ' CASE WHEN s.keep_flag = 1 THEN ''KEEP'' END, :1'
         || ' FROM ' || v_src || ' s WHERE s.state = 0'
         USING p_run_id;

      FOR v_pass IN 1 .. c_max_passes LOOP
         -- The colliding rows of this pass, then each one changed by its ROWID. (A
         -- MERGE over the same query let the optimizer join the whole map with the
         -- sources first, the map's statistics being stale: hours on a large copy.)
         EXECUTE IMMEDIATE collision_sql(p_dom, p_run_id) BULK COLLECT INTO v_rids, v_srcs;
         v_changed := v_rids.COUNT;
         EXIT WHEN v_changed = 0;
         v_dsts.DELETE;
         FOR i IN 1 .. v_rids.COUNT LOOP
            -- One pass keeps the original: no free replacement of the same shape.
            IF v_pass = c_derive_passes + 1 THEN
               v_dsts(i) := v_srcs(i);
            ELSE
               v_dsts(i) := replacement(p_dom, v_srcs(i), v_pass);
            END IF;
         END LOOP;
         IF v_pass = c_derive_passes + 1 THEN
            FORALL i IN 1 .. v_rids.COUNT
               EXECUTE IMMEDIATE 'UPDATE ' || v_map || ' SET synthetic_value = :1, synthetic_aux = ''KEEP'''
                              || ' WHERE ROWID = :2'
                  USING v_dsts(i), v_rids(i);
         ELSE
            FORALL i IN 1 .. v_rids.COUNT
               EXECUTE IMMEDIATE 'UPDATE ' || v_map || ' SET synthetic_value = :1 WHERE ROWID = :2'
                  USING v_dsts(i), v_rids(i);
         END IF;
         log_step(p_run_id, 'REF_RESOLVE', p_dom, 'OK', v_changed,
                  'pass=' || v_pass || CASE WHEN v_pass = c_derive_passes + 1
                                            THEN ' kept as original: no free replacement of the same shape' END);
      END LOOP;
      EXECUTE IMMEDIATE 'SELECT COUNT(*) FROM (' || collision_sql(p_dom, p_run_id) || ')' INTO v_left;
      IF v_left > 0 THEN
         log_step(p_run_id, 'REF_RESOLVE', p_dom, 'BLOCK', v_left,
                  'collisions remain after ' || c_max_passes || ' attempts');
         RAISE_APPLICATION_ERROR(-20993,
            'E2c domain ' || p_dom || ' still has ' || v_left
            || ' replacement collision(s) after ' || c_max_passes || ' attempts; no data was changed.');
      END IF;

      log_step(p_run_id, 'REF_MAP', p_dom, 'OK', v_new,
               'originals=' || v_sources || ' kept=' || v_kept || ' already_mapped=' || v_mapped
               || ' already_replaced=' || v_replaced || ' new_map_rows=' || v_new
               || ' ' || seconds_since(v_start));
   END build_domain;

   -- Per column: rows to translate, rows kept as they are, populated rows.
   PROCEDURE count_entries(p_run_id IN NUMBER, p_dom IN VARCHAR2) IS
      v_total     NUMBER;
      v_translate NUMBER;
      v_kept      NUMBER;
      v_start     PLS_INTEGER;
      e           t_entry;
   BEGIN
      FOR i IN 1 .. g_entries.COUNT LOOP
         e := g_entries(i);
         IF e.dom <> p_dom THEN
            CONTINUE;
         END IF;
         IF NOT e.present THEN
            log_step(p_run_id, 'REF_COUNT', LOWER(e.tab || '.' || e.col), 'SKIPPED', 0,
                     'Column not present in ' || c_epf_owner || '.');
            CONTINUE;
         END IF;
         v_start := DBMS_UTILITY.GET_TIME;
         EXECUTE IMMEDIATE
            'SELECT /*+ LEADING(t x k) USE_HASH(x) USE_HASH(k) NO_MERGE(x) */'
            || ' COUNT(*), COUNT(x.src_value), COUNT(k.src_value)'
            || ' FROM ' || c_epf_owner || '.' || e.tab || ' t'
            || ' LEFT JOIN (' || changed_sql(p_dom) || ') x ON x.src_value = t.' || e.col
            || ' LEFT JOIN ' || c_meta_owner || '.epf_ref_source k'
            || '   ON k.src_value = t.' || e.col || ' AND k.keep_flag = 1'
            || ' WHERE t.' || e.col || ' IS NOT NULL AND (' || e.cond || ')'
            INTO v_total, v_translate, v_kept;
         log_step(p_run_id, 'REF_COUNT', LOWER(e.tab || '.' || e.col) || ' ' || e.dom, 'OK', v_translate,
                  'translate=' || v_translate || ' kept=' || v_kept || ' populated=' || v_total
                  || ' ' || seconds_since(v_start));
      END LOOP;
   END count_entries;

   PROCEDURE apply_entries(p_run_id IN NUMBER, p_dom IN VARCHAR2) IS
      v_rows  NUMBER;
      v_start PLS_INTEGER;
      e       t_entry;
   BEGIN
      FOR i IN 1 .. g_entries.COUNT LOOP
         e := g_entries(i);
         IF e.dom <> p_dom OR NOT e.present THEN
            CONTINUE;
         END IF;
         v_start := DBMS_UTILITY.GET_TIME;
         -- In batches on a big table (epf_anon_engine.run_batched): a replacement is no
         -- original, so a run that stopped goes on where its batches ended. The range
         -- bounds the source and the target both.
         v_rows := epf_anon_engine.run_batched('REFS|' || e.tab || '|' || e.col || '|' || p_dom, e.tab,
                      LOWER(e.tab || '.' || e.col),
               'MERGE INTO ' || c_epf_owner || '.' || e.tab || ' tt'
            || ' USING (SELECT /*+ LEADING(x) USE_HASH(t) NO_MERGE(x) {ROWID:t} */ t.ROWID rid, x.dst'
            || '         FROM (' || changed_sql(p_dom) || ') x'
            || '         JOIN ' || c_epf_owner || '.' || e.tab || ' t ON t.' || e.col || ' = x.src_value'
            || '        WHERE (' || e.cond || '){RANGE:t}) u'
            || ' ON (tt.ROWID = u.rid{RANGE:tt})'
            || ' WHEN MATCHED THEN UPDATE SET tt.' || e.col || ' = u.dst');
         log_step(p_run_id, 'REF_APPLY', LOWER(e.tab || '.' || e.col) || ' ' || e.dom, 'OK', v_rows,
                  seconds_since(v_start));
      END LOOP;
   END apply_entries;

   -- After the update no populated value may still be an original that has a replacement.
   PROCEDURE verify_entries(p_run_id IN NUMBER, p_dom IN VARCHAR2) IS
      v_count NUMBER;
      v_start PLS_INTEGER := DBMS_UTILITY.GET_TIME;
      v_total NUMBER := 0;
      e       t_entry;
   BEGIN
      FOR i IN 1 .. g_entries.COUNT LOOP
         e := g_entries(i);
         IF e.dom <> p_dom OR NOT e.present THEN
            CONTINUE;
         END IF;
         EXECUTE IMMEDIATE
            'SELECT /*+ LEADING(x) USE_HASH(t) NO_MERGE(x) */ COUNT(*)'
            || ' FROM (' || changed_sql(p_dom) || ') x'
            || ' JOIN ' || c_epf_owner || '.' || e.tab || ' t ON t.' || e.col || ' = x.src_value'
            || ' WHERE (' || e.cond || ')'
            INTO v_count;
         IF v_count > 0 THEN
            RAISE_APPLICATION_ERROR(-20994,
               v_count || ' value(s) in ' || LOWER(e.tab || '.' || e.col)
               || ' are still an original after E2c; rolling back.');
         END IF;
         v_total := v_total + v_count;
      END LOOP;
      log_step(p_run_id, 'REF_VERIFY', p_dom, 'OK', v_total, seconds_since(v_start));
   END verify_entries;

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
         RAISE_APPLICATION_ERROR(-20995, c_epf_owner || '.' || p_tab || ' has no single-column primary key for its hash.');
   END pk_column;

   -- The payment hash covers EXTERNAL_ID and END_TO_END_ID, the bulk hash covers
   -- the bulk EXTERNAL_ID and chains its payments' hashes. Payments use
   -- GetPaymentHash's formula without its two committed OP.SPEC_TRT_LOG rows per
   -- call (as E2b does); other tables use the application's data hash. By pages
   -- of 500 primary keys, each committed on a big table (epf_anon_engine.page_done): a run
   -- stopped here goes on after the last page.
   PROCEDURE refresh_hashes(p_run_id IN NUMBER) IS
      TYPE t_ids IS TABLE OF NUMBER INDEX BY PLS_INTEGER;
      TYPE t_hashes IS TABLE OF VARCHAR2(128) INDEX BY PLS_INTEGER;
      c_first   CONSTANT NUMBER := -1E125;
      v_ids     t_ids;
      v_hashes  t_hashes;
      v_char    VARCHAR2(32767);
      v_rows    NUMBER;
      v_read    NUMBER;
      v_last    NUMBER;
      v_skipped NUMBER;
      v_failed  NUMBER := 0;
      v_start   PLS_INTEGER;
      v_pk      VARCHAR2(128);
   BEGIN
      IF 'PAYMENT' MEMBER OF g_tables THEN
         v_start := DBMS_UTILITY.GET_TIME;
         v_rows := 0;
         v_read := 0;
         v_skipped := 0;
         v_last := epf_anon_engine.page_from('REFS|HASH|PAYMENT', 'PAYMENT');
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
                  v_skipped := v_skipped + 1;
               ELSE
                  v_hashes(i) := LOWER(SUBSTR(RAWTOHEX(UTL_RAW.CAST_TO_RAW(
                     DBMS_OBFUSCATION_TOOLKIT.MD5(input_string => v_char))), 1, 128));
               END IF;
            END LOOP;
            FORALL i IN 1 .. v_ids.COUNT
               UPDATE payment
                  SET hashcode = v_hashes(i)
                WHERE payment_id = v_ids(i)
                  AND v_hashes(i) IS NOT NULL
                  AND NVL(hashcode, CHR(0)) <> v_hashes(i);
            v_rows := v_rows + SQL%ROWCOUNT;
            v_read := v_read + v_ids.COUNT;
            v_last := v_ids(v_ids.COUNT);
            epf_anon_engine.page_done('REFS|HASH|PAYMENT', 'payment hashes', v_last, v_read, v_rows);
         END LOOP;
         epf_anon_engine.page_end('REFS|HASH|PAYMENT');
         log_step(p_run_id, 'REF_HASH', 'PAYMENT', 'OK', v_rows,
                  'no_characteristic=' || v_skipped || ' ' || seconds_since(v_start));
      END IF;

      IF 'BULK_PAYMENT' MEMBER OF g_tables THEN
         v_start := DBMS_UTILITY.GET_TIME;
         v_rows := 0;
         v_read := 0;
         v_last := epf_anon_engine.page_from('REFS|HASH|BULK_PAYMENT', 'BULK_PAYMENT');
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
               UPDATE bulk_payment
                  SET hashcode = v_hashes(i)
                WHERE bulk_payment_id = v_ids(i)
                  AND v_hashes(i) IS NOT NULL
                  AND NVL(hashcode, CHR(0)) <> v_hashes(i);
            v_rows := v_rows + SQL%ROWCOUNT;
            v_read := v_read + v_ids.COUNT;
            v_last := v_ids(v_ids.COUNT);
            epf_anon_engine.page_done('REFS|HASH|BULK_PAYMENT', 'bulk_payment hashes', v_last, v_read, v_rows);
         END LOOP;
         epf_anon_engine.page_end('REFS|HASH|BULK_PAYMENT');
         log_step(p_run_id, 'REF_HASH', 'BULK_PAYMENT', 'OK', v_rows, seconds_since(v_start));
      END IF;

      IF 'FILE_INTEGRATION' MEMBER OF g_tables AND table_has_hash('FILE_INTEGRATION') THEN
         v_start := DBMS_UTILITY.GET_TIME;
         v_rows := 0;
         v_read := 0;
         v_skipped := 0;
         v_pk := pk_column('FILE_INTEGRATION');
         -- The application's data hash concatenates every column into a VARCHAR2(32000) and
         -- fails on a larger row, so a row with a big file content keeps its hash until the
         -- content is emptied (a later E2d step) and the hash is recomputed.
         EXECUTE IMMEDIATE 'SELECT COUNT(*) FROM ' || c_epf_owner || '.file_integration WHERE '
            || c_hash_size_sql || ' > ' || c_hash_max_chars
            INTO v_skipped;
         v_last := epf_anon_engine.page_from('REFS|HASH|FILE_INTEGRATION', 'FILE_INTEGRATION');
         LOOP
            EXECUTE IMMEDIATE 'SELECT ' || v_pk || ' FROM ' || c_epf_owner || '.file_integration WHERE '
                           || c_hash_size_sql || ' <= ' || c_hash_max_chars || ' AND ' || v_pk || ' > :1'
                           || ' ORDER BY ' || v_pk || ' FETCH FIRST 500 ROWS ONLY'
               BULK COLLECT INTO v_ids USING NVL(v_last, c_first);
            EXIT WHEN v_ids.COUNT = 0;
            v_hashes.DELETE;
            FOR i IN 1 .. v_ids.COUNT LOOP
               BEGIN
                  v_hashes(i) := epf_utils.getdatahashcode(v_ids(i), v_pk, 'FILE_INTEGRATION');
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
               EXECUTE IMMEDIATE 'UPDATE ' || c_epf_owner || '.file_integration'
                  || ' SET hashcode = :1 WHERE ' || v_pk || ' = :2'
                  || ' AND :3 IS NOT NULL AND NVL(hashcode, CHR(0)) <> :4'
                  USING v_hashes(i), v_ids(i), v_hashes(i), v_hashes(i);
            v_rows := v_rows + SQL%ROWCOUNT;
            v_read := v_read + v_ids.COUNT;
            v_last := v_ids(v_ids.COUNT);
            epf_anon_engine.page_done('REFS|HASH|FILE_INTEGRATION', 'file_integration hashes', v_last, v_read, v_rows);
         END LOOP;
         epf_anon_engine.page_end('REFS|HASH|FILE_INTEGRATION');
         log_step(p_run_id, 'REF_HASH', 'FILE_INTEGRATION', 'OK', v_rows,
                  'hash_deferred_large_content=' || v_skipped || ' hash_failed=' || v_failed
                  || ' ' || seconds_since(v_start));
         IF v_failed > 0 THEN
            log_step(p_run_id, 'HASH_FAILED', 'FILE_INTEGRATION', 'WARN', v_failed, v_failed || ' row(s) of file_integration:'
                     || ' the application function could not compute their hash, so they keep the hash they had');
         END IF;
      END IF;
   END refresh_hashes;

   PROCEDURE assert_run(p_run_id IN NUMBER, p_mode IN VARCHAR2) IS
      v_mode   VARCHAR2(20);
      v_status VARCHAR2(20);
   BEGIN
      EXECUTE IMMEDIATE 'SELECT run_mode, status FROM ' || c_meta_owner
                     || '.epf_run WHERE run_id = :1'
         INTO v_mode, v_status USING p_run_id;
      -- A run of all the parts (EXECUTE) applies each one; a dry run rehearses it.
      IF (v_mode <> p_mode AND NOT (v_mode = 'EXECUTE' AND p_mode <> 'DRYRUN')) OR v_status <> 'RUNNING' THEN
         RAISE_APPLICATION_ERROR(-20996, 'E2c requires a RUNNING ' || p_mode || ' run.');
      END IF;
   END assert_run;

   -- The OP operation numbers, once per run, in a table with a primary key (see keep_sql).
   PROCEDURE load_op_numbers(p_run_id IN NUMBER) IS
      v_start PLS_INTEGER := DBMS_UTILITY.GET_TIME;
      v_rows  NUMBER;
   BEGIN
      EXECUTE IMMEDIATE 'DELETE FROM ' || c_meta_owner || '.epf_op_numbers';
      EXECUTE IMMEDIATE 'INSERT INTO ' || c_meta_owner || '.epf_op_numbers (num)'
         || ' SELECT num_operation FROM ' || c_op_owner || '.histo_operation WHERE num_operation IS NOT NULL'
         || ' UNION SELECT op_finance FROM ' || c_op_owner || '.histo_reglement WHERE op_finance IS NOT NULL';
      v_rows := SQL%ROWCOUNT;
      log_step(p_run_id, 'OP_NUMBERS', 'op operation numbers', 'OK', v_rows, seconds_since(v_start));
   END load_op_numbers;

   PROCEDURE rehearse(p_run_id IN NUMBER) IS
      v_start PLS_INTEGER := DBMS_UTILITY.GET_TIME;
   BEGIN
      assert_run(p_run_id, 'DRYRUN');
      load_entries;
      SAVEPOINT e2c_rehearsal;
      BEGIN
         load_op_numbers(p_run_id);
         FOR d IN 1 .. g_domains.COUNT LOOP
            IF domain_has_entries(g_domains(d)) THEN
               build_domain(p_run_id, g_domains(d));
               count_entries(p_run_id, g_domains(d));
            ELSE
               log_step(p_run_id, 'REF_MAP', g_domains(d), 'SKIPPED', 0, 'No present column in this domain.');
            END IF;
         END LOOP;
      EXCEPTION
         WHEN OTHERS THEN
            ROLLBACK TO SAVEPOINT e2c_rehearsal;
            RAISE;
      END;
      ROLLBACK TO SAVEPOINT e2c_rehearsal;
      log_step(p_run_id, 'REHEARSAL', 'E2C REFS', 'OK', 0, seconds_since(v_start));
   END rehearse;

   PROCEDURE apply_refs(p_run_id IN NUMBER) IS
      v_code  PLS_INTEGER;
      v_error VARCHAR2(4000);
      v_list  VARCHAR2(4000);
      v_start PLS_INTEGER := DBMS_UTILITY.GET_TIME;
   BEGIN
      assert_run(p_run_id, 'E2C_EXEC');
      load_entries;
      FOR i IN 1 .. g_tables.COUNT LOOP
         v_list := v_list || CASE WHEN i > 1 THEN ',' END || g_tables(i);
      END LOOP;
      -- The maps a domain adds are committed with its first batch: a run that stopped
      -- goes on with them.
      epf_anon_engine.hold('REFS', v_list);

      load_op_numbers(p_run_id);
      FOR d IN 1 .. g_domains.COUNT LOOP
         IF domain_has_entries(g_domains(d)) THEN
            build_domain(p_run_id, g_domains(d));
            count_entries(p_run_id, g_domains(d));
            apply_entries(p_run_id, g_domains(d));
            verify_entries(p_run_id, g_domains(d));
         ELSE
            log_step(p_run_id, 'REF_MAP', g_domains(d), 'SKIPPED', 0, 'No present column in this domain.');
         END IF;
      END LOOP;
      refresh_hashes(p_run_id);
      epf_anon_engine.part_done('REFS');
      COMMIT;
      log_step(p_run_id, 'APPLY', 'E2C REFS', 'OK', g_tables.COUNT,
               'References translated; hashes refreshed. ' || seconds_since(v_start));
   EXCEPTION
      WHEN OTHERS THEN
         v_code := SQLCODE;
         v_error := SUBSTR(SQLERRM, 1, 4000);
         ROLLBACK;
         log_step(p_run_id, 'APPLY', 'E2C REFS', CASE WHEN v_code = -20850 THEN 'STOPPED' ELSE 'ERROR' END, 0,
                  epf_anon_engine.part_note(v_error));
         RAISE;
   END apply_refs;
END epf_e2c_refs;
/

SHOW ERRORS PACKAGE BODY &epf_owner..epf_e2c_refs

DECLARE
   c_epf_owner CONSTANT VARCHAR2(128) := UPPER('&epf_owner');
   v_invalid   PLS_INTEGER;
   v_errors    VARCHAR2(2000);
BEGIN
   SELECT COUNT(*) INTO v_invalid
     FROM dba_objects
    WHERE owner = c_epf_owner
      AND object_name = 'EPF_E2C_REFS'
      AND object_type IN ('PACKAGE', 'PACKAGE BODY')
      AND status <> 'VALID';
   IF v_invalid > 0 THEN
      SELECT LISTAGG(type || ' line ' || line || ': ' || text, CHR(10))
             WITHIN GROUP (ORDER BY type, sequence)
        INTO v_errors
        FROM dba_errors
       WHERE owner = c_epf_owner AND name = 'EPF_E2C_REFS';
      RAISE_APPLICATION_ERROR(-20997, 'EPF_E2C_REFS did not compile: ' || SUBSTR(v_errors, 1, 1800));
   END IF;
   DBMS_OUTPUT.PUT_LINE('EPF_E2C_REFS is VALID in ' || c_epf_owner || '.');
END;
/
