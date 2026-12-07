-- ============================================================================
-- EPF-E2d-3: CODE_IN_TEXT and the user names
-- ============================================================================
-- Install after 10_create_metadata_schema.sql and 30_install_engine.sql.
-- Usage: @epf/sql/65_install_e2d_text.sql ANON_META OPPAYMENTS
--
-- CODE_IN_TEXT: in META_CONDITION.VALUE (party codes where META_COLUMN is ENTITY_CODE or
--   BENEFICIARY_CODE, account codes where it is ENTITY_ACCOUNT_CODE or BENEF_ACCOUNT_CODE)
--   and NOTIFICATION_RULES.CONDITION, every single-quoted code is replaced by the replacement
--   OP applied (anon_meta.code_map, id_applied = 'Y'); the rest of the text, the quotes and
--   a trailing dot stay. In a condition the column named before IN, = or <> chooses between
--   the party and the account replacement (a name with ACCOUNT in it is an account). A value
--   with no quote at all is one code. A code OP never translated is left and counted.
-- DESCRIPTION and SELF_CODE: ADMIN_USER.DESCRIPTION, FIRST_NAME and LAST_NAME become the
--   user's login (the login is kept, EPF-D2).
-- The data hash of each changed table that has one is refreshed last. The tables have no
-- UPDATE trigger; the apply refuses if one is enabled.
-- ============================================================================

DEFINE meta_owner = &1
DEFINE epf_owner = &2

SET SERVEROUTPUT ON SIZE UNLIMITED FORMAT WRAPPED
SET FEEDBACK OFF
SET VERIFY OFF
SET ECHO OFF
SET DEFINE ON
WHENEVER SQLERROR EXIT SQL.SQLCODE

CREATE OR REPLACE PACKAGE &epf_owner..epf_e2d_text AUTHID DEFINER AS
   PROCEDURE rehearse(p_run_id IN NUMBER);
   PROCEDURE apply_text(p_run_id IN NUMBER);
END epf_e2d_text;
/

SHOW ERRORS PACKAGE &epf_owner..epf_e2d_text

CREATE OR REPLACE PACKAGE BODY &epf_owner..epf_e2d_text AS
   c_meta_owner CONSTANT VARCHAR2(128) := UPPER('&meta_owner');
   c_epf_owner  CONSTANT VARCHAR2(128) := UPPER('&epf_owner');

   TYPE t_names IS TABLE OF VARCHAR2(30);
   g_literals NUMBER;
   g_mapped   NUMBER;
   g_done     NUMBER;
   g_unmapped NUMBER;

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
         || ' :2, :3, ''CODE_IN_TEXT'', :4, :5, :6)'
         USING p_run_id, p_phase, p_object, p_status, p_rows, SUBSTR(p_message, 1, 4000);
      COMMIT;
      DBMS_OUTPUT.PUT_LINE('EPF_E2D3|' || p_phase || '|' || p_object || '|' || p_status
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

   FUNCTION table_present(p_tab IN VARCHAR2, p_cols IN VARCHAR2) RETURN BOOLEAN IS
      v_count PLS_INTEGER;
      v_want  PLS_INTEGER := REGEXP_COUNT(p_cols, ',') + 1;
   BEGIN
      SELECT COUNT(*) INTO v_count FROM all_tab_columns
       WHERE owner = c_epf_owner AND table_name = p_tab
         AND INSTR(',' || p_cols || ',', ',' || column_name || ',') > 0;
      RETURN v_count = v_want;
   END table_present;

   -- 'NEW' replacement of a code in a domain, the code itself when it already is a
   -- replacement (counted as done), or NULL when OP never translated it.
   FUNCTION translate_code(p_domain IN VARCHAR2, p_code IN VARCHAR2) RETURN VARCHAR2 IS
      v_cats VARCHAR2(200) := CASE p_domain WHEN 'BANK_ACCOUNT' THEN '''BANK_ACCOUNT'''
                              ELSE '''ENTITY'',''PORTFOLIO'',''COUNTERPARTY'',''UNCLASSIFIED_PARTY''' END;
      v_new  VARCHAR2(200);
      v_dot  VARCHAR2(1);
      v_code VARCHAR2(4000) := p_code;
      v_n    NUMBER;
   BEGIN
      g_literals := g_literals + 1;
      IF SUBSTR(v_code, -1) = '.' THEN
         v_dot := '.';
         v_code := SUBSTR(v_code, 1, LENGTH(v_code) - 1);
      END IF;
      BEGIN
         EXECUTE IMMEDIATE 'SELECT MIN(new_code) FROM ' || c_meta_owner || '.code_map WHERE id_applied = ''Y'' AND category IN ('
            || v_cats || ') AND old_code = :1' INTO v_new USING v_code;
      EXCEPTION
         WHEN OTHERS THEN
            IF fatal(SQLCODE) THEN
               RAISE;
            END IF;
            v_new := NULL;
      END;
      IF v_new IS NOT NULL THEN
         g_mapped := g_mapped + 1;
         RETURN v_new || v_dot;
      END IF;
      EXECUTE IMMEDIATE 'SELECT COUNT(*) FROM ' || c_meta_owner || '.code_map WHERE id_applied = ''Y'' AND category IN ('
         || v_cats || ') AND new_code = :1 AND ROWNUM = 1' INTO v_n USING v_code;
      IF v_n > 0 THEN
         g_done := g_done + 1;
      ELSE
         g_unmapped := g_unmapped + 1;
      END IF;
      RETURN NULL;
   END translate_code;

   -- Domain of a quoted literal from the column named before IN, = or <> (AUTO) or the given hint.
   FUNCTION domain_of(p_hint IN VARCHAR2, p_prefix IN VARCHAR2) RETURN VARCHAR2 IS
      v_pattern CONSTANT VARCHAR2(100) := '([A-Za-z_][A-Za-z0-9_]*)[[:space:]]*(NOT[[:space:]]+)?(IN|<>|!=|=|LIKE)';
      v_n   PLS_INTEGER;
      v_col VARCHAR2(200);
   BEGIN
      IF p_hint <> 'AUTO' THEN
         RETURN p_hint;
      END IF;
      v_n := REGEXP_COUNT(p_prefix, v_pattern, 1, 'i');
      IF v_n = 0 THEN
         RETURN 'PARTY';
      END IF;
      v_col := REGEXP_SUBSTR(p_prefix, v_pattern, 1, v_n, 'i', 1);
      RETURN CASE WHEN UPPER(v_col) LIKE '%ACCOUNT%' THEN 'BANK_ACCOUNT' ELSE 'PARTY' END;
   END domain_of;

   FUNCTION translate_text(p_hint IN VARCHAR2, p_text IN VARCHAR2) RETURN VARCHAR2 IS
      v_out   VARCHAR2(32000);
      v_pos   PLS_INTEGER := 1;
      v_start PLS_INTEGER;
      v_end   PLS_INTEGER;
      v_lit   VARCHAR2(4000);
      v_new   VARCHAR2(4000);
   BEGIN
      IF p_text IS NULL THEN
         RETURN NULL;
      END IF;
      IF INSTR(p_text, '''') = 0 THEN
         v_new := translate_code(CASE WHEN p_hint = 'AUTO' THEN 'PARTY' ELSE p_hint END, TRIM(p_text));
         RETURN NVL(v_new, p_text);
      END IF;
      LOOP
         v_start := INSTR(p_text, '''', v_pos);
         EXIT WHEN v_start = 0;
         v_end := INSTR(p_text, '''', v_start + 1);
         EXIT WHEN v_end = 0;
         v_out := v_out || SUBSTR(p_text, v_pos, v_start - v_pos + 1);
         v_lit := SUBSTR(p_text, v_start + 1, v_end - v_start - 1);
         v_new := translate_code(domain_of(p_hint, SUBSTR(p_text, 1, v_start - 1)), v_lit);
         v_out := v_out || NVL(v_new, v_lit) || '''';
         v_pos := v_end + 1;
      END LOOP;
      RETURN v_out || SUBSTR(p_text, v_pos);
   END translate_text;

   -- Rows of one text column whose text changes; updates them when p_apply.
   PROCEDURE process_text(
      p_run_id IN NUMBER,
      p_tab    IN VARCHAR2,
      p_col    IN VARCHAR2,
      p_where  IN VARCHAR2,
      p_hint   IN VARCHAR2,
      p_apply  IN BOOLEAN) IS
      TYPE t_cur IS REF CURSOR;
      c       t_cur;
      v_rowid ROWID;
      v_text  VARCHAR2(32000);
      v_new   VARCHAR2(32000);
      v_rows  NUMBER := 0;
      v_total NUMBER := 0;
      v_start PLS_INTEGER := DBMS_UTILITY.GET_TIME;
   BEGIN
      g_literals := 0; g_mapped := 0; g_done := 0; g_unmapped := 0;
      OPEN c FOR 'SELECT t.ROWID, t.' || p_col || ' FROM ' || c_epf_owner || '.' || p_tab || ' t WHERE t.' || p_col
         || ' IS NOT NULL' || CASE WHEN p_where IS NOT NULL THEN ' AND (' || p_where || ')' END;
      LOOP
         FETCH c INTO v_rowid, v_text;
         EXIT WHEN c%NOTFOUND;
         v_total := v_total + 1;
         v_new := translate_text(p_hint, v_text);
         IF v_new <> v_text THEN
            v_rows := v_rows + 1;
            IF p_apply THEN
               EXECUTE IMMEDIATE 'UPDATE ' || c_epf_owner || '.' || p_tab || ' SET ' || p_col || ' = :1 WHERE ROWID = :2' USING v_new, v_rowid;
            END IF;
         END IF;
      END LOOP;
      CLOSE c;
      log_step(p_run_id, CASE WHEN p_apply THEN 'TEXT_APPLY' ELSE 'TEXT_COUNT' END, LOWER(p_tab || '.' || p_col || ' ' || p_hint), 'OK', v_rows,
               'populated=' || v_total || ' literals=' || g_literals || ' translated=' || g_mapped || ' already_replaced=' || g_done
               || ' untranslated=' || g_unmapped || ' ' || seconds_since(v_start));
   END process_text;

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

   PROCEDURE assert_run(p_run_id IN NUMBER, p_mode IN VARCHAR2) IS
      v_mode   VARCHAR2(20);
      v_status VARCHAR2(20);
   BEGIN
      EXECUTE IMMEDIATE 'SELECT run_mode, status FROM ' || c_meta_owner || '.epf_run WHERE run_id = :1'
         INTO v_mode, v_status USING p_run_id;
      -- A run of all the parts (EXECUTE) applies each one; a dry run rehearses it.
      IF (v_mode <> p_mode AND NOT (v_mode = 'EXECUTE' AND p_mode <> 'DRYRUN')) OR v_status <> 'RUNNING' THEN
         RAISE_APPLICATION_ERROR(-20962, 'E2d text requires a RUNNING ' || p_mode || ' run.');
      END IF;
   END assert_run;

   PROCEDURE assert_no_update_trigger IS
      v_count PLS_INTEGER;
   BEGIN
      SELECT COUNT(*) INTO v_count FROM all_triggers
       WHERE owner = c_epf_owner AND table_name IN ('META_CONDITION', 'NOTIFICATION_RULES', 'ADMIN_USER')
         AND status = 'ENABLED' AND triggering_event LIKE '%UPDATE%';
      IF v_count > 0 THEN
         RAISE_APPLICATION_ERROR(-20963, v_count || ' enabled UPDATE trigger(s) on the E2d text tables; no trigger guard here, so it refuses to run.');
      END IF;
   END assert_no_update_trigger;

   PROCEDURE run_all(p_run_id IN NUMBER, p_apply IN BOOLEAN) IS
      v_rows NUMBER;
   BEGIN
      IF table_present('META_CONDITION', 'META_COLUMN,VALUE') THEN
         process_text(p_run_id, 'META_CONDITION', 'VALUE', 'UPPER(t.meta_column) IN (''ENTITY_CODE'', ''BENEFICIARY_CODE'')', 'PARTY', p_apply);
         process_text(p_run_id, 'META_CONDITION', 'VALUE', 'UPPER(t.meta_column) IN (''ENTITY_ACCOUNT_CODE'', ''BENEF_ACCOUNT_CODE'')', 'BANK_ACCOUNT', p_apply);
      ELSE
         log_step(p_run_id, 'TEXT_COUNT', 'meta_condition.value', 'SKIPPED', 0, 'Table or column not present in ' || c_epf_owner || '.');
      END IF;
      IF table_present('NOTIFICATION_RULES', 'CONDITION') THEN
         process_text(p_run_id, 'NOTIFICATION_RULES', 'CONDITION', NULL, 'AUTO', p_apply);
      ELSE
         log_step(p_run_id, 'TEXT_COUNT', 'notification_rules.condition', 'SKIPPED', 0, 'Table or column not present in ' || c_epf_owner || '.');
      END IF;
      IF table_present('ADMIN_USER', 'CODE,DESCRIPTION,FIRST_NAME,LAST_NAME') THEN
         IF p_apply THEN
            EXECUTE IMMEDIATE 'UPDATE ' || c_epf_owner || '.admin_user t SET t.description = t.code, t.first_name = t.code, t.last_name = t.code'
               || ' WHERE t.description IS NULL OR t.description <> t.code OR t.first_name <> t.code OR t.last_name <> t.code';
            v_rows := SQL%ROWCOUNT;
            log_step(p_run_id, 'TEXT_APPLY', 'admin_user.description,first_name,last_name', 'OK', v_rows, 'set to the login');
         ELSE
            EXECUTE IMMEDIATE 'SELECT COUNT(*) FROM ' || c_epf_owner || '.admin_user t WHERE t.description IS NULL OR t.description <> t.code OR t.first_name <> t.code OR t.last_name <> t.code' INTO v_rows;
            log_step(p_run_id, 'TEXT_COUNT', 'admin_user.description,first_name,last_name', 'OK', v_rows, 'would be set to the login');
         END IF;
      ELSE
         log_step(p_run_id, 'TEXT_COUNT', 'admin_user.description', 'SKIPPED', 0, 'Table or column not present in ' || c_epf_owner || '.');
      END IF;
   END run_all;

   PROCEDURE refresh_hashes(p_run_id IN NUMBER) IS
      TYPE t_cursor IS REF CURSOR;
      TYPE t_ids IS TABLE OF NUMBER INDEX BY PLS_INTEGER;
      TYPE t_hashes IS TABLE OF VARCHAR2(128) INDEX BY PLS_INTEGER;
      v_cursor t_cursor;
      v_ids    t_ids;
      v_hashes t_hashes;
      v_rows   NUMBER;
      v_failed NUMBER;
      v_pk     VARCHAR2(128);
      v_tab    VARCHAR2(30);
      v_count  PLS_INTEGER;
   BEGIN
      FOR k IN 1 .. 2 LOOP
         v_tab := CASE k WHEN 1 THEN 'ADMIN_USER' ELSE 'NOTIFICATION_RULES' END;
         SELECT COUNT(*) INTO v_count FROM all_tab_columns WHERE owner = c_epf_owner AND table_name = v_tab AND column_name = 'HASHCODE';
         v_pk := pk_column(v_tab);
         IF v_count = 1 AND v_pk IS NOT NULL THEN
            v_rows := 0;
            v_failed := 0;
            OPEN v_cursor FOR 'SELECT ' || v_pk || ' FROM ' || c_epf_owner || '.' || v_tab;
            LOOP
               FETCH v_cursor BULK COLLECT INTO v_ids LIMIT 500;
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
            END LOOP;
            CLOSE v_cursor;
            log_step(p_run_id, 'TEXT_HASH', v_tab, 'OK', v_rows, 'hash_failed=' || v_failed);
            IF v_failed > 0 THEN
               log_step(p_run_id, 'HASH_FAILED', v_tab, 'WARN', v_failed, v_failed || ' row(s) of ' || LOWER(v_tab)
                        || ': the application function could not compute their hash, so they keep the hash they had');
            END IF;
         END IF;
      END LOOP;
   EXCEPTION
      WHEN OTHERS THEN
         IF v_cursor%ISOPEN THEN
            CLOSE v_cursor;
         END IF;
         RAISE;
   END refresh_hashes;

   PROCEDURE rehearse(p_run_id IN NUMBER) IS
      v_start PLS_INTEGER := DBMS_UTILITY.GET_TIME;
   BEGIN
      assert_run(p_run_id, 'DRYRUN');
      run_all(p_run_id, FALSE);
      log_step(p_run_id, 'REHEARSAL', 'E2D TEXT', 'OK', 0, seconds_since(v_start));
   END rehearse;

   PROCEDURE apply_text(p_run_id IN NUMBER) IS
      v_error VARCHAR2(4000);
      v_start PLS_INTEGER := DBMS_UTILITY.GET_TIME;
   BEGIN
      assert_run(p_run_id, 'E2D_EXEC');
      assert_no_update_trigger;
      FOR t IN (SELECT table_name FROM all_tables WHERE owner = c_epf_owner AND table_name IN ('META_CONDITION', 'NOTIFICATION_RULES', 'ADMIN_USER')) LOOP
         EXECUTE IMMEDIATE 'LOCK TABLE ' || c_epf_owner || '.' || t.table_name || ' IN EXCLUSIVE MODE';
      END LOOP;
      run_all(p_run_id, TRUE);
      refresh_hashes(p_run_id);
      COMMIT;
      log_step(p_run_id, 'APPLY', 'E2D TEXT', 'OK', 0, 'Codes in text replaced; user names set to the login; hashes refreshed. ' || seconds_since(v_start));
   EXCEPTION
      WHEN OTHERS THEN
         v_error := SUBSTR(SQLERRM, 1, 4000);
         ROLLBACK;
         log_step(p_run_id, 'APPLY', 'E2D TEXT', 'ERROR', 0, 'Rolled back: ' || v_error);
         RAISE;
   END apply_text;
END epf_e2d_text;
/

SHOW ERRORS PACKAGE BODY &epf_owner..epf_e2d_text

DECLARE
   c_epf_owner CONSTANT VARCHAR2(128) := UPPER('&epf_owner');
   v_invalid   PLS_INTEGER;
   v_errors    VARCHAR2(2000);
BEGIN
   SELECT COUNT(*) INTO v_invalid
     FROM dba_objects
    WHERE owner = c_epf_owner AND object_name = 'EPF_E2D_TEXT'
      AND object_type IN ('PACKAGE', 'PACKAGE BODY') AND status <> 'VALID';
   IF v_invalid > 0 THEN
      SELECT LISTAGG(type || ' line ' || line || ': ' || text, CHR(10)) WITHIN GROUP (ORDER BY type, sequence)
        INTO v_errors FROM dba_errors WHERE owner = c_epf_owner AND name = 'EPF_E2D_TEXT';
      RAISE_APPLICATION_ERROR(-20960, 'EPF_E2D_TEXT did not compile: ' || SUBSTR(v_errors, 1, 1800));
   END IF;
   DBMS_OUTPUT.PUT_LINE('EPF_E2D_TEXT is VALID in ' || c_epf_owner || '.');
END;
/
