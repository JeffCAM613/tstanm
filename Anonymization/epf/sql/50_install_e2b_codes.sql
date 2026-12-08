-- ============================================================================
-- EPF-E2b: OP party and bank-account codes in OPPAYMENTS
-- ============================================================================
-- Install after 10_create_metadata_schema.sql and 30_install_engine.sql.
-- Every inventory CODE column of category PARTY or BANK_ACCOUNT is translated
-- through the replacements OP applied (anon_meta.code_map, id_applied = 'Y'),
-- typed by domain because a code can be both a party and an account. A column
-- marked [else: NULL_OUT] empties a value that is no code of its domain; in any
-- other column such a value blocks the run. Hashes are refreshed last.
-- ============================================================================

DEFINE meta_owner = &1
DEFINE epf_owner = &2

SET SERVEROUTPUT ON SIZE UNLIMITED FORMAT WRAPPED
SET FEEDBACK OFF
SET VERIFY OFF
SET ECHO OFF
SET DEFINE ON
WHENEVER SQLERROR EXIT SQL.SQLCODE

CREATE OR REPLACE PACKAGE &epf_owner..epf_e2b_codes AUTHID DEFINER AS
   -- Counts what E2b would change per column inside a DRYRUN; changes nothing.
   -- Raises if a value has no translation in a column without [else: NULL_OUT].
   PROCEDURE rehearse(p_run_id IN NUMBER);

   -- Translates every E2b column, refreshes hashes, verifies, and commits.
   PROCEDURE apply_codes(p_run_id IN NUMBER);
END epf_e2b_codes;
/

SHOW ERRORS PACKAGE &epf_owner..epf_e2b_codes

CREATE OR REPLACE PACKAGE BODY &epf_owner..epf_e2b_codes AS
   c_meta_owner CONSTANT VARCHAR2(128) := UPPER('&meta_owner');
   c_epf_owner  CONSTANT VARCHAR2(128) := UPPER('&epf_owner');

   TYPE t_entry IS RECORD (
      tab       VARCHAR2(30),
      col       VARCHAR2(30),
      dom       VARCHAR2(20),
      cond      VARCHAR2(200),
      else_null BOOLEAN,
      present   BOOLEAN);
   TYPE t_entries IS TABLE OF t_entry;
   TYPE t_names IS TABLE OF VARCHAR2(30);
   g_entries t_entries;
   g_tables  t_names;

   PROCEDURE add_entry(
      p_tab  IN VARCHAR2,
      p_col  IN VARCHAR2,
      p_dom  IN VARCHAR2,
      p_cond IN VARCHAR2 DEFAULT '1 = 1',
      p_else IN BOOLEAN DEFAULT FALSE) IS
      v_count PLS_INTEGER;
   BEGIN
      g_entries.EXTEND;
      g_entries(g_entries.COUNT).tab := p_tab;
      g_entries(g_entries.COUNT).col := p_col;
      g_entries(g_entries.COUNT).dom := p_dom;
      g_entries(g_entries.COUNT).cond := p_cond;
      g_entries(g_entries.COUNT).else_null := p_else;
      SELECT COUNT(*) INTO v_count
        FROM all_tab_columns
       WHERE owner = c_epf_owner AND table_name = p_tab AND column_name = p_col;
      g_entries(g_entries.COUNT).present := v_count = 1;
      IF v_count = 1 AND p_tab NOT MEMBER OF g_tables THEN
         g_tables.EXTEND;
         g_tables(g_tables.COUNT) := p_tab;
      END IF;
   END add_entry;

   -- Mirrors the PARTY and BANK_ACCOUNT CODE rows of config/inventory_epf.csv.
   -- Tables or columns absent on a database (e.g. SECURED_DATA) are skipped.
   PROCEDURE load_entries IS
   BEGIN
      g_entries := t_entries();
      g_tables := t_names();
      FOR k IN 1 .. 2 LOOP
         DECLARE
            t VARCHAR2(30) := CASE k WHEN 1 THEN 'PAYMENT' ELSE 'ADMIN_TEMPLATE' END;
         BEGIN
            add_entry(t, 'ENTITY_CODE', 'PARTY');
            add_entry(t, 'BENEFICIARY_CODE', 'PARTY');
            add_entry(t, 'BENEF_BANK_CODE', 'PARTY');
            add_entry(t, 'PORTFOLIO_CODE', 'PARTY');
            add_entry(t, 'FINAL_CORRESP_CODE', 'PARTY');
            add_entry(t, 'INTERM_CORRESP_CODE', 'PARTY');
            add_entry(t, 'SUBSIDIARY_CODE', 'PARTY');
            add_entry(t, 'ENTITY_ACCOUNT_CODE', 'BANK_ACCOUNT');
            add_entry(t, 'BENEF_ACCOUNT_CODE', 'BANK_ACCOUNT');
            add_entry(t, 'SUBSIDIARY_ACCOUNT_CODE', 'BANK_ACCOUNT');
         END;
      END LOOP;
      add_entry('BULK_PAYMENT', 'ENTITY_CODE', 'PARTY');
      add_entry('BULK_PAYMENT', 'PORTFOLIO_CODE', 'PARTY');
      add_entry('BULK_PAYMENT', 'ENTITY_BANK_CODE', 'PARTY');
      add_entry('BULK_PAYMENT', 'ENTITY_ACCOUNT_CODE', 'BANK_ACCOUNT');
      add_entry('PAYMENT_ARCHIVE', 'ENTITY_CODE', 'PARTY');
      add_entry('PAYMENT_ARCHIVE', 'BENEFICIARY_CODE', 'PARTY');
      add_entry('PAYMENT_ARCHIVE', 'PORTFOLIO_CODE', 'PARTY');
      add_entry('PAYMENT_ARCHIVE', 'ENTITY_ACCOUNT_CODE', 'BANK_ACCOUNT');
      add_entry('PAYMENT_ARCHIVE', 'BENEF_ACCOUNT_CODE', 'BANK_ACCOUNT');
      add_entry('BULK_PAYMENT_ADDITIONAL_INFO', 'VALUE', 'PARTY',
                't.key IN (''PmtInfUltmtDbtrNm'')', TRUE);
      add_entry('FILE_DISPATCHING', 'BANK', 'PARTY');
      add_entry('FILE_DISPATCHING', 'BANK_ACCOUNT', 'BANK_ACCOUNT');
      add_entry('SECURED_DATA', 'CODE', 'PARTY', 'LOWER(t.nom_table) IN (''op.epf_entity'')');
      add_entry('SECURED_DATA', 'CODE', 'BANK_ACCOUNT', 'LOWER(t.nom_table) IN (''op.epf_entity_acc_sec'')');
      add_entry('USER_SETTING', 'ENTITY_CODE', 'PARTY');
      add_entry('USER_SETTING', 'BANK_CODE', 'PARTY');
      add_entry('USER_SETTING', 'PORTFOLIO_CODE', 'PARTY');
      add_entry('USER_SETTING', 'ACCOUNT_CODE', 'BANK_ACCOUNT');
      add_entry('REF_BANK_ACCOUNT', 'CODE', 'BANK_ACCOUNT', '1 = 1', TRUE);
      add_entry('TRANSMISSION_CONTRACT', 'ENTITY_CODE', 'PARTY');
      add_entry('TRANSMISSION_CONTRACT', 'ENTITY_BANK_CODE', 'PARTY');
      add_entry('TRANSMISSION_CONTRACT', 'ENTITY_ACCOUNT_CODE', 'BANK_ACCOUNT');
      add_entry('TRANSMISSION_BANK_PARAM', 'BANK_CODE', 'PARTY');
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
         || ' :2, :3, ''CODE'', :4, :5, :6)'
         USING p_run_id, p_phase, p_object, p_status, p_rows, SUBSTR(p_message, 1, 4000);
      COMMIT;
      DBMS_OUTPUT.PUT_LINE('EPF_E2B|' || p_phase || '|' || p_object || '|' || p_status
                           || '|rows=' || TO_CHAR(p_rows)
                           || CASE WHEN p_message IS NOT NULL THEN '|' || p_message END);
   END log_step;

   FUNCTION seconds_since(p_start IN PLS_INTEGER) RETURN VARCHAR2 IS
   BEGIN
      RETURN 'elapsed_s=' || TO_CHAR((DBMS_UTILITY.GET_TIME - p_start) / 100);
   END seconds_since;

   -- An error that ends the session or the call is no row's failure: it is raised.
   FUNCTION fatal(p_code IN PLS_INTEGER) RETURN BOOLEAN IS
   BEGIN
      RETURN p_code IN (-28, -1012, -1013, -1089, -3113, -3114, -3135);
   END fatal;

   -- Rows whose hash the application function could not compute keep the hash they
   -- had (the UPDATE skips a NULL): a warning of the run, not its failure.
   PROCEDURE warn_failed(p_run_id IN NUMBER, p_tab IN VARCHAR2, p_failed IN NUMBER) IS
   BEGIN
      IF p_failed > 0 THEN
         log_step(p_run_id, 'HASH_FAILED', p_tab, 'WARN', p_failed, p_failed || ' row(s) of ' || LOWER(p_tab)
                  || ': the application function could not compute their hash, so they keep the hash they had');
      END IF;
   END warn_failed;

   FUNCTION lookup_sql(p_dom IN VARCHAR2, p_value IN VARCHAR2) RETURN VARCHAR2 IS
   BEGIN
      RETURN '(SELECT l.dst FROM ' || c_meta_owner || '.epf_code_lookup l'
          || ' WHERE l.domain = ' || DBMS_ASSERT.ENQUOTE_LITERAL(p_dom)
          || ' AND l.src = ' || p_value || ')';
   END lookup_sql;

   -- True for a value E2b still has to change: populated, in scope, and not
   -- already a replacement of its domain.
   FUNCTION pending_sql(p_entry IN t_entry) RETURN VARCHAR2 IS
   BEGIN
      RETURN '((' || p_entry.cond || ') AND t.' || p_entry.col || ' IS NOT NULL'
          || ' AND NOT EXISTS (SELECT 1 FROM ' || c_meta_owner || '.epf_code_lookup l'
          || ' WHERE l.domain = ' || DBMS_ASSERT.ENQUOTE_LITERAL(p_entry.dom)
          || ' AND l.src = t.' || p_entry.col || ' AND l.dst = l.src))';
   END pending_sql;

   -- Fills EPF_CODE_LOOKUP in the caller's transaction: original -> replacement,
   -- then each replacement -> itself. The primary key rejects an original with
   -- two replacements, or a replacement that is another original of its domain.
   PROCEDURE load_lookup(p_run_id IN NUMBER) IS
      v_start PLS_INTEGER := DBMS_UTILITY.GET_TIME;
      v_rows  NUMBER;
   BEGIN
      EXECUTE IMMEDIATE 'DELETE FROM ' || c_meta_owner || '.epf_code_lookup';
      BEGIN
         EXECUTE IMMEDIATE 'INSERT INTO ' || c_meta_owner || '.epf_code_lookup (domain, src, dst)'
            || ' SELECT DISTINCT CASE WHEN category = ''BANK_ACCOUNT'' THEN ''BANK_ACCOUNT'''
            || '                      ELSE ''PARTY'' END, old_code, new_code'
            || '   FROM ' || c_meta_owner || '.code_map'
            || '  WHERE id_applied = ''Y'' AND category IN (''BANK_ACCOUNT'', ''ENTITY'','
            || '        ''PORTFOLIO'', ''COUNTERPARTY'', ''UNCLASSIFIED_PARTY'')';
         v_rows := SQL%ROWCOUNT;
         EXECUTE IMMEDIATE 'INSERT INTO ' || c_meta_owner || '.epf_code_lookup (domain, src, dst)'
            || ' SELECT DISTINCT l.domain, l.dst, l.dst'
            || '   FROM ' || c_meta_owner || '.epf_code_lookup l'
            || '  WHERE NOT EXISTS (SELECT 1 FROM ' || c_meta_owner || '.epf_code_lookup x'
            || '                     WHERE x.domain = l.domain AND x.src = l.dst AND x.dst = l.dst)';
      EXCEPTION
         WHEN DUP_VAL_ON_INDEX THEN
            RAISE_APPLICATION_ERROR(-20961,
               'OP code_map is ambiguous within a domain (an original with two replacements,'
               || ' or a replacement that is another original); E2b cannot translate safely.');
      END;
      IF v_rows = 0 THEN
         RAISE_APPLICATION_ERROR(-20962, 'OP code_map has no applied party or account translation.');
      END IF;
      log_step(p_run_id, 'LOOKUP', 'EPF_CODE_LOOKUP', 'OK', v_rows, seconds_since(v_start));
   END load_lookup;

   -- Per entry: values to translate, already translated, emptied ([else]) or
   -- untranslatable (blocking). Returns the number of blocking entries.
   FUNCTION count_entries(p_run_id IN NUMBER) RETURN PLS_INTEGER IS
      v_translate NUMBER;
      v_done      NUMBER;
      v_unmapped  NUMBER;
      v_blocked   PLS_INTEGER := 0;
      v_start     PLS_INTEGER;
      e           t_entry;
   BEGIN
      FOR i IN 1 .. g_entries.COUNT LOOP
         e := g_entries(i);
         IF NOT e.present THEN
            log_step(p_run_id, 'COUNT', LOWER(e.tab || '.' || e.col), 'SKIPPED', 0,
                     'Column not present in ' || c_epf_owner || '.');
            CONTINUE;
         END IF;
         v_start := DBMS_UTILITY.GET_TIME;
         EXECUTE IMMEDIATE
            'SELECT COUNT(CASE WHEN l.src IS NOT NULL AND l.src <> l.dst THEN 1 END),'
            || '    COUNT(CASE WHEN l.src = l.dst THEN 1 END),'
            || '    COUNT(CASE WHEN l.src IS NULL THEN 1 END)'
            || ' FROM ' || c_epf_owner || '.' || e.tab || ' t'
            || ' LEFT JOIN ' || c_meta_owner || '.epf_code_lookup l'
            || '   ON l.domain = ' || DBMS_ASSERT.ENQUOTE_LITERAL(e.dom)
            || '  AND l.src = t.' || e.col
            || ' WHERE t.' || e.col || ' IS NOT NULL AND (' || e.cond || ')'
            INTO v_translate, v_done, v_unmapped;
         IF v_unmapped > 0 AND NOT e.else_null THEN
            v_blocked := v_blocked + 1;
         END IF;
         log_step(p_run_id, 'COUNT', LOWER(e.tab || '.' || e.col) || ' ' || e.dom,
                  CASE WHEN v_unmapped > 0 AND NOT e.else_null THEN 'BLOCK' ELSE 'OK' END,
                  v_translate,
                  'translate=' || v_translate || ' done=' || v_done
                  || CASE WHEN e.else_null THEN ' null_out=' ELSE ' untranslatable=' END
                  || v_unmapped || ' ' || seconds_since(v_start));
      END LOOP;
      RETURN v_blocked;
   END count_entries;

   PROCEDURE translate_table(p_run_id IN NUMBER, p_tab IN VARCHAR2) IS
      v_set   VARCHAR2(32767);
      v_where VARCHAR2(32767);
      v_case  VARCHAR2(4000);
      v_expr  VARCHAR2(1000);
      v_seen  t_names := t_names();
      v_rows  NUMBER;
      v_start PLS_INTEGER := DBMS_UTILITY.GET_TIME;
   BEGIN
      FOR i IN 1 .. g_entries.COUNT LOOP
         IF g_entries(i).present AND g_entries(i).tab = p_tab THEN
            v_where := v_where || CASE WHEN v_where IS NOT NULL THEN ' OR ' END
                    || pending_sql(g_entries(i));
            IF g_entries(i).col NOT MEMBER OF v_seen THEN
               v_seen.EXTEND;
               v_seen(v_seen.COUNT) := g_entries(i).col;
               -- One CASE per column: SECURED_DATA.CODE has a branch per domain.
               v_case := NULL;
               FOR j IN i .. g_entries.COUNT LOOP
                  IF g_entries(j).present AND g_entries(j).tab = p_tab
                     AND g_entries(j).col = g_entries(i).col THEN
                     v_expr := lookup_sql(g_entries(j).dom, 't.' || g_entries(j).col);
                     IF NOT g_entries(j).else_null THEN
                        v_expr := 'NVL(' || v_expr || ', t.' || g_entries(j).col || ')';
                     END IF;
                     v_case := v_case || ' WHEN (' || g_entries(j).cond || ') THEN ' || v_expr;
                  END IF;
               END LOOP;
               v_set := v_set || CASE WHEN v_set IS NOT NULL THEN ', ' END
                     || 't.' || g_entries(i).col || ' = CASE' || v_case
                     || ' ELSE t.' || g_entries(i).col || ' END';
            END IF;
         END IF;
      END LOOP;

      -- In batches on a big table (epf_anon_engine.run_batched): a translated value is a
      -- replacement, no longer pending, so a run that stopped goes on where its batches ended.
      v_rows := epf_anon_engine.run_batched('CODES|' || p_tab, p_tab, LOWER(p_tab),
                   'UPDATE /*+ {ROWID:t} */ ' || c_epf_owner || '.' || p_tab || ' t SET ' || v_set
                || ' WHERE (' || v_where || '){RANGE:t}');
      log_step(p_run_id, 'CODES', p_tab, 'OK', v_rows, seconds_since(v_start));
   END translate_table;

   -- After translation no in-scope value may be anything but a replacement of
   -- its domain; [else: NULL_OUT] columns may also be NULL.
   PROCEDURE verify_tables(p_run_id IN NUMBER) IS
      v_count NUMBER;
      v_start PLS_INTEGER := DBMS_UTILITY.GET_TIME;
      v_total NUMBER := 0;
   BEGIN
      FOR i IN 1 .. g_entries.COUNT LOOP
         IF g_entries(i).present THEN
            EXECUTE IMMEDIATE 'SELECT COUNT(*) FROM ' || c_epf_owner || '.' || g_entries(i).tab
                           || ' t WHERE ' || pending_sql(g_entries(i))
               INTO v_count;
            IF v_count > 0 THEN
               RAISE_APPLICATION_ERROR(-20963,
                  v_count || ' value(s) in ' || LOWER(g_entries(i).tab || '.' || g_entries(i).col)
                  || ' are not a ' || g_entries(i).dom || ' replacement after E2b; rolling back.');
            END IF;
            v_total := v_total + v_count;
         END IF;
      END LOOP;
      log_step(p_run_id, 'VERIFY', 'E2B columns', 'OK', v_total, seconds_since(v_start));
   END verify_tables;

   FUNCTION table_has_hash(p_tab IN VARCHAR2) RETURN BOOLEAN IS
      v_count PLS_INTEGER;
   BEGIN
      SELECT COUNT(*) INTO v_count FROM all_tab_columns
       WHERE owner = c_epf_owner AND table_name = p_tab AND column_name = 'HASHCODE';
      RETURN v_count = 1;
   END table_has_hash;

   -- Recomputes the application hashes the translated codes feed. Payments use
   -- GetPaymentHash's formula without its two committed OP.SPEC_TRT_LOG rows per
   -- call; bulk and data hashes use the application functions, whose
   -- characteristic functions are private. By pages of 500 primary keys, each
   -- committed on a big table (epf_anon_engine.page_done): a run stopped here goes on after the
   -- last page.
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
      v_start   PLS_INTEGER;
      v_pk      VARCHAR2(30);
      v_failed NUMBER := 0;
   BEGIN
      v_start := DBMS_UTILITY.GET_TIME;
      v_rows := 0;
      v_read := 0;
      v_skipped := 0;
      v_last := epf_anon_engine.page_from('CODES|HASH|PAYMENT', 'PAYMENT');
      LOOP
         EXECUTE IMMEDIATE 'SELECT payment_id FROM ' || c_epf_owner || '.payment WHERE payment_id > :1'
                        || ' ORDER BY payment_id FETCH FIRST 500 ROWS ONLY'
            BULK COLLECT INTO v_ids USING NVL(v_last, c_first);
         EXIT WHEN v_ids.COUNT = 0;
         v_hashes.DELETE;
         FOR i IN 1 .. v_ids.COUNT LOOP
            BEGIN
               v_char := payment_utils.getpaymentcharacteristic(TO_CHAR(v_ids(i)));
               IF v_char IS NULL THEN
                  v_hashes(i) := NULL;
                  v_skipped := v_skipped + 1;
               ELSE
                  v_hashes(i) := LOWER(SUBSTR(RAWTOHEX(UTL_RAW.CAST_TO_RAW(
                     DBMS_OBFUSCATION_TOOLKIT.MD5(input_string => v_char))), 1, 128));
               END IF;
            EXCEPTION
               WHEN OTHERS THEN
                  IF fatal(SQLCODE) THEN RAISE; END IF;
                  v_hashes(i) := NULL;
                  v_failed := v_failed + 1;
            END;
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
         epf_anon_engine.page_done('CODES|HASH|PAYMENT', 'payment hashes', v_last, v_read, v_rows);
      END LOOP;
      epf_anon_engine.page_end('CODES|HASH|PAYMENT');
      warn_failed(p_run_id, 'PAYMENT', v_failed);
      v_failed := 0;
      log_step(p_run_id, 'HASH', 'PAYMENT', 'OK', v_rows,
               'no_characteristic=' || v_skipped || ' ' || seconds_since(v_start));

      v_start := DBMS_UTILITY.GET_TIME;
      v_rows := 0;
      v_read := 0;
      v_last := epf_anon_engine.page_from('CODES|HASH|BULK_PAYMENT', 'BULK_PAYMENT');
      LOOP
         EXECUTE IMMEDIATE 'SELECT bulk_payment_id FROM ' || c_epf_owner || '.bulk_payment WHERE bulk_payment_id > :1'
                        || ' ORDER BY bulk_payment_id FETCH FIRST 500 ROWS ONLY'
            BULK COLLECT INTO v_ids USING NVL(v_last, c_first);
         EXIT WHEN v_ids.COUNT = 0;
         v_hashes.DELETE;
         FOR i IN 1 .. v_ids.COUNT LOOP
            BEGIN
               v_hashes(i) := payment_utils.getbulkpaymenthash(TO_CHAR(v_ids(i)));
            EXCEPTION
               WHEN OTHERS THEN
                  IF fatal(SQLCODE) THEN RAISE; END IF;
                  v_hashes(i) := NULL;
                  v_failed := v_failed + 1;
            END;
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
         epf_anon_engine.page_done('CODES|HASH|BULK_PAYMENT', 'bulk_payment hashes', v_last, v_read, v_rows);
      END LOOP;
      epf_anon_engine.page_end('CODES|HASH|BULK_PAYMENT');
      warn_failed(p_run_id, 'BULK_PAYMENT', v_failed);
      v_failed := 0;
      log_step(p_run_id, 'HASH', 'BULK_PAYMENT', 'OK', v_rows, seconds_since(v_start));

      FOR k IN 1 .. 2 LOOP
         DECLARE
            v_tab VARCHAR2(30) := CASE k WHEN 1 THEN 'REF_BANK_ACCOUNT' ELSE 'TRANSMISSION_CONTRACT' END;
         BEGIN
         IF v_tab MEMBER OF g_tables AND table_has_hash(v_tab) THEN
            v_start := DBMS_UTILITY.GET_TIME;
            v_rows := 0;
            v_read := 0;
            v_pk := v_tab || '_ID';
            v_last := epf_anon_engine.page_from('CODES|HASH|' || v_tab, v_tab);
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
                        IF fatal(SQLCODE) THEN RAISE; END IF;
                        v_hashes(i) := NULL;
                        v_failed := v_failed + 1;
                  END;
               END LOOP;
               FORALL i IN 1 .. v_ids.COUNT
                  EXECUTE IMMEDIATE 'UPDATE ' || c_epf_owner || '.' || v_tab
                     || ' SET hashcode = :1 WHERE ' || v_pk || ' = :2'
                     || ' AND :3 IS NOT NULL AND NVL(hashcode, CHR(0)) <> :4'
                     USING v_hashes(i), v_ids(i), v_hashes(i), v_hashes(i);
               v_rows := v_rows + SQL%ROWCOUNT;
               v_read := v_read + v_ids.COUNT;
               v_last := v_ids(v_ids.COUNT);
               epf_anon_engine.page_done('CODES|HASH|' || v_tab, LOWER(v_tab) || ' hashes', v_last, v_read, v_rows);
            END LOOP;
            epf_anon_engine.page_end('CODES|HASH|' || v_tab);
            warn_failed(p_run_id, v_tab, v_failed);
            v_failed := 0;
            log_step(p_run_id, 'HASH', v_tab, 'OK', v_rows, seconds_since(v_start));
         END IF;
         END;
      END LOOP;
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
         RAISE_APPLICATION_ERROR(-20964, 'E2b requires a RUNNING ' || p_mode || ' run.');
      END IF;
   END assert_run;

   PROCEDURE rehearse(p_run_id IN NUMBER) IS
      v_blocked PLS_INTEGER;
      v_start   PLS_INTEGER := DBMS_UTILITY.GET_TIME;
   BEGIN
      assert_run(p_run_id, 'DRYRUN');
      load_entries;
      SAVEPOINT e2b_rehearsal;
      BEGIN
         load_lookup(p_run_id);
         v_blocked := count_entries(p_run_id);
      EXCEPTION
         WHEN OTHERS THEN
            ROLLBACK TO SAVEPOINT e2b_rehearsal;
            RAISE;
      END;
      ROLLBACK TO SAVEPOINT e2b_rehearsal;
      IF v_blocked > 0 THEN
         log_step(p_run_id, 'REHEARSAL', 'E2B CODES', 'BLOCK', v_blocked, seconds_since(v_start));
         RAISE_APPLICATION_ERROR(-20965,
            v_blocked || ' E2b column(s) hold values with no OP translation; see EPF_STEP_LOG phase COUNT.');
      END IF;
      log_step(p_run_id, 'REHEARSAL', 'E2B CODES', 'OK', 0, seconds_since(v_start));
   END rehearse;

   PROCEDURE apply_codes(p_run_id IN NUMBER) IS
      v_blocked PLS_INTEGER;
      v_code    PLS_INTEGER;
      v_error   VARCHAR2(4000);
      v_list    VARCHAR2(4000);
      v_start   PLS_INTEGER := DBMS_UTILITY.GET_TIME;
   BEGIN
      assert_run(p_run_id, 'E2B_EXEC');
      load_entries;
      FOR i IN 1 .. g_tables.COUNT LOOP
         v_list := v_list || CASE WHEN i > 1 THEN ',' END || g_tables(i);
      END LOOP;
      epf_anon_engine.hold('CODES', v_list);

      load_lookup(p_run_id);
      v_blocked := count_entries(p_run_id);
      IF v_blocked > 0 THEN
         RAISE_APPLICATION_ERROR(-20965,
            v_blocked || ' E2b column(s) hold values with no OP translation; no data was changed.');
      END IF;

      FOR i IN 1 .. g_tables.COUNT LOOP
         translate_table(p_run_id, g_tables(i));
      END LOOP;
      verify_tables(p_run_id);
      refresh_hashes(p_run_id);
      epf_anon_engine.part_done('CODES');
      COMMIT;
      log_step(p_run_id, 'APPLY', 'E2B CODES', 'OK', g_tables.COUNT,
               'Party and account codes translated; hashes refreshed. ' || seconds_since(v_start));
   EXCEPTION
      WHEN OTHERS THEN
         v_code := SQLCODE;
         v_error := SUBSTR(SQLERRM, 1, 4000);
         ROLLBACK;
         log_step(p_run_id, 'APPLY', 'E2B CODES', CASE WHEN v_code = -20850 THEN 'STOPPED' ELSE 'ERROR' END, 0,
                  epf_anon_engine.part_note(v_error));
         RAISE;
   END apply_codes;
END epf_e2b_codes;
/

SHOW ERRORS PACKAGE BODY &epf_owner..epf_e2b_codes

DECLARE
   c_epf_owner CONSTANT VARCHAR2(128) := UPPER('&epf_owner');
   v_invalid   PLS_INTEGER;
   v_errors    VARCHAR2(2000);
BEGIN
   SELECT COUNT(*) INTO v_invalid
     FROM dba_objects
    WHERE owner = c_epf_owner
      AND object_name = 'EPF_E2B_CODES'
      AND object_type IN ('PACKAGE', 'PACKAGE BODY')
      AND status <> 'VALID';
   IF v_invalid > 0 THEN
      SELECT LISTAGG(type || ' line ' || line || ': ' || text, CHR(10))
             WITHIN GROUP (ORDER BY type, sequence)
        INTO v_errors
        FROM dba_errors
       WHERE owner = c_epf_owner AND name = 'EPF_E2B_CODES';
      RAISE_APPLICATION_ERROR(-20966, 'EPF_E2B_CODES did not compile: ' || SUBSTR(v_errors, 1, 1800));
   END IF;
   DBMS_OUTPUT.PUT_LINE('EPF_E2B_CODES is VALID in ' || c_epf_owner || '.');
END;
/
