-- ============================================================================
-- EPF v4 engine: the run of the nine parts
-- ============================================================================
-- Installs EPF_ANON_ENGINE in the OPPAYMENTS schema: a run (EXECUTE) or a dry
-- run (DRYRUN) of the nine parts in order - A3 CODES BIC REFS KEYVALUE NULLOUT
-- LABELS TEXT CONFIG - after the checks of the run. Each part is one
-- transaction; a part an earlier run completed on this database is skipped, so
-- a run that failed or was stopped resumes where it ended. epf/sql/run/*.sql
-- and run_epf_anonymization.sh drive it. The single-part modes of 0.8.0
-- (A3_EXECUTE, E2B_EXEC ... with the run_*.sql scripts) still work.
--
-- Usage:
--   @epf/sql/30_install_engine.sql ANON_META OPPAYMENTS
--
-- For isolated regression fixtures, both owners may be the fixture schema.
-- ============================================================================

DEFINE meta_owner = &1
DEFINE epf_owner = &2

SET SERVEROUTPUT ON SIZE UNLIMITED FORMAT WRAPPED
SET FEEDBACK OFF
SET VERIFY OFF
SET ECHO OFF
SET DEFINE ON
WHENEVER SQLERROR EXIT SQL.SQLCODE

DECLARE
   c_meta_owner CONSTANT VARCHAR2(128) := UPPER('&meta_owner');
   c_epf_owner  CONSTANT VARCHAR2(128) := UPPER('&epf_owner');
   v_count      PLS_INTEGER;
BEGIN
   IF NOT REGEXP_LIKE(c_meta_owner, '^[A-Z][A-Z0-9_$#]{0,29}$')
      OR NOT REGEXP_LIKE(c_epf_owner, '^[A-Z][A-Z0-9_$#]{0,29}$') THEN
      RAISE_APPLICATION_ERROR(-20801, 'Invalid metadata or EPF owner name.');
   END IF;

   SELECT COUNT(*) INTO v_count FROM dba_users WHERE username = c_meta_owner;
   IF v_count = 0 THEN
      RAISE_APPLICATION_ERROR(-20802, c_meta_owner || ' does not exist.');
   END IF;

   SELECT COUNT(*) INTO v_count FROM dba_users WHERE username = c_epf_owner;
   IF v_count = 0 THEN
      RAISE_APPLICATION_ERROR(-20803, c_epf_owner || ' does not exist.');
   END IF;
END;
/

CREATE OR REPLACE PACKAGE &epf_owner..epf_anon_engine AUTHID DEFINER AS
   c_version CONSTANT VARCHAR2(20) := '0.9.0';

   FUNCTION tool_version RETURN VARCHAR2;
   FUNCTION current_run_id RETURN NUMBER;

   -- Starts a run: EXECUTE or DRYRUN, or one part of 0.8.0 (A3_EXECUTE, E2B_EXEC, E2C_EXEC,
   -- E2D_EXEC, E2E_EXEC), once OP has completed on this database.
   PROCEDURE start_run(p_mode IN VARCHAR2);
   PROCEDURE preflight;
   PROCEDURE dry_run;
   PROCEDURE execute_a3_synthetic;
   PROCEDURE execute_e2b_codes;
   PROCEDURE execute_e2b_bic;
   PROCEDURE execute_e2c_refs;
   -- p_mask_bank_details: 'Y' empties the PAYMENT_BANK_DETAILS keys, 'N' keeps them; no default.
   PROCEDURE execute_e2c_keyvalue(p_mask_bank_details IN VARCHAR2);
   PROCEDURE execute_e2d_nullout(p_mask_bank_details IN VARCHAR2);
   PROCEDURE execute_e2d_labels(p_mask_bank_details IN VARCHAR2);
   PROCEDURE execute_e2d_text;
   PROCEDURE execute_e2e;
   PROCEDURE finish_run(p_status IN VARCHAR2, p_error IN VARCHAR2 DEFAULT NULL);

   -- 0.9.0, the one-run shape (epf/sql/run/*.sql, run_epf_anonymization.sh): one
   -- DRYRUN or EXECUTE run of the nine parts, in order. A part is one transaction;
   -- a part an earlier run completed on this database is skipped, so a run that
   -- failed or was stopped resumes where it ended.
   PROCEDURE set_mask(p_mask IN VARCHAR2);
   -- A check of the run as the screen shows it: needed REQUIRED or OPTIONAL, met MET or NOT_MET.
   PROCEDURE add_check(p_seq IN NUMBER, p_code IN VARCHAR2, p_title IN VARCHAR2, p_needed IN VARCHAR2,
                       p_met IN VARCHAR2, p_state IN VARCHAR2, p_measure IN VARCHAR2,
                       p_happens IN VARCHAR2 DEFAULT NULL, p_todo IN VARCHAR2 DEFAULT NULL);
   -- The parts, in order: A3 CODES BIC REFS KEYVALUE NULLOUT LABELS TEXT CONFIG.
   FUNCTION slice_keys RETURN VARCHAR2;
   -- The inventory rows of a part, as a condition on anon_meta.epf_item (rule, category,
   -- notes): what its live line counts, and what the verification checks it against.
   FUNCTION slice_items(p_key IN VARCHAR2) RETURN VARCHAR2;
   -- The run on this database that completed the part (NULL: none). A part done with the
   -- bank details kept counts as done only while they are kept (p_mask N).
   FUNCTION slice_done_in(p_key IN VARCHAR2, p_mask IN VARCHAR2) RETURN NUMBER;
   -- A dry run: each part's rehearsal (read-only); a part that would refuse is listed, and
   -- the others are still counted.
   PROCEDURE count_slices;
   -- A run: the UPDATE triggers of the owner's tables disabled (recorded first), each part
   -- not done yet applied and committed, the triggers enabled again on every way out.
   PROCEDURE apply_slices;
   -- Asked from another session: the run stops after the part it works on (-20850).
   PROCEDURE request_stop(p_run_id IN NUMBER);
   -- Enables again the triggers the run disabled and did not enable yet: from the run
   -- itself, or from run/recover.sql once its session is lost.
   PROCEDURE enable_triggers(p_run_id IN NUMBER, p_enabled OUT NUMBER, p_failed OUT NUMBER);
END epf_anon_engine;
/

SHOW ERRORS PACKAGE &epf_owner..epf_anon_engine

CREATE OR REPLACE PACKAGE BODY &epf_owner..epf_anon_engine AS
   c_meta_owner CONSTANT VARCHAR2(128) := UPPER('&meta_owner');
   c_epf_owner  CONSTANT VARCHAR2(128) := UPPER('&epf_owner');

   g_run_id         NUMBER;
   g_op_run_id      NUMBER;
   g_mode           VARCHAR2(10);
   g_preflight_done BOOLEAN := FALSE;
   g_mask           VARCHAR2(1);

   -- A stop request (request_stop), read between two parts.
   c_stopped        CONSTANT PLS_INTEGER := -20850;
   c_parts          CONSTANT VARCHAR2(100) := 'A3 CODES BIC REFS KEYVALUE NULLOUT LABELS TEXT CONFIG';

   FUNCTION tool_version RETURN VARCHAR2 IS
   BEGIN
      RETURN c_version;
   END tool_version;

   FUNCTION current_run_id RETURN NUMBER IS
   BEGIN
      RETURN g_run_id;
   END current_run_id;

   PROCEDURE assert_op_completed(p_op_run_id OUT NUMBER) IS
      v_status      VARCHAR2(20);
      v_db_name     VARCHAR2(30);
      v_tool_version VARCHAR2(20);
      v_sql         VARCHAR2(1000);
      v_count       PLS_INTEGER;
   BEGIN
      SELECT COUNT(*) INTO v_count FROM all_users WHERE username = 'OP';
      IF v_count = 0 THEN
         RAISE_APPLICATION_ERROR(-20810, 'OP schema is not present on this database.');
      END IF;

      v_sql := 'SELECT run_id, status, db_name, tool_version'
            || ' FROM (SELECT run_id, status, db_name, tool_version'
            || '         FROM ' || c_meta_owner || '.anon_run'
            || '        WHERE run_mode = ''EXECUTE'''
            || '        ORDER BY run_id DESC)'
            || ' WHERE ROWNUM = 1';
      BEGIN
         EXECUTE IMMEDIATE v_sql INTO p_op_run_id, v_status, v_db_name, v_tool_version;
      EXCEPTION
         WHEN NO_DATA_FOUND THEN
            RAISE_APPLICATION_ERROR(-20811,
               'No OP EXECUTE run is recorded; complete OP anonymization before EPF.');
      END;

      IF v_status <> 'COMPLETED' THEN
         RAISE_APPLICATION_ERROR(-20812,
            'The latest OP EXECUTE run is ' || NVL(v_status, 'UNKNOWN')
            || '; EPF requires a completed OP run.');
      END IF;

      IF v_db_name <> SYS_CONTEXT('USERENV', 'DB_NAME') THEN
         RAISE_APPLICATION_ERROR(-20813,
            'The completed OP run belongs to a different database; refusing EPF.');
      END IF;

      IF v_tool_version IS NULL THEN
         RAISE_APPLICATION_ERROR(-20814,
            'The OP run has no recorded tool version; verify the OP run before EPF.');
      END IF;
   END assert_op_completed;

   PROCEDURE log_step(
      p_phase    IN VARCHAR2,
      p_object   IN VARCHAR2,
      p_rule     IN VARCHAR2,
      p_status   IN VARCHAR2,
      p_rows     IN NUMBER DEFAULT NULL,
      p_message  IN VARCHAR2 DEFAULT NULL,
      p_ms       IN NUMBER DEFAULT NULL)
   IS
      PRAGMA AUTONOMOUS_TRANSACTION;
      v_sql VARCHAR2(1000);
   BEGIN
      IF g_run_id IS NULL THEN
         RETURN;
      END IF;

      v_sql := 'INSERT INTO ' || c_meta_owner || '.epf_step_log'
            || ' (run_id, step_id, phase, object_name, rule, status, rows_affected, message, elapsed_ms)'
            || ' VALUES (:1, ' || c_meta_owner || '.seq_epf_step_log.NEXTVAL,'
            || ' :2, :3, :4, :5, :6, :7, :8)';
      EXECUTE IMMEDIATE v_sql USING g_run_id, p_phase, p_object, p_rule, p_status, p_rows,
                                  SUBSTR(p_message, 1, 4000), p_ms;
      COMMIT;
   END log_step;

   -- A check of the run, as the screen shows it. Its status follows: PASS when met,
   -- BLOCK when a required one is not, WARN otherwise (an optional one, a note).
   PROCEDURE add_check(p_seq IN NUMBER, p_code IN VARCHAR2, p_title IN VARCHAR2, p_needed IN VARCHAR2,
                       p_met IN VARCHAR2, p_state IN VARCHAR2, p_measure IN VARCHAR2,
                       p_happens IN VARCHAR2 DEFAULT NULL, p_todo IN VARCHAR2 DEFAULT NULL)
   IS
      PRAGMA AUTONOMOUS_TRANSACTION;
      v_status VARCHAR2(12) := CASE WHEN p_met = 'MET' THEN 'PASS'
                                    WHEN p_met = 'NOT_MET' AND p_needed = 'REQUIRED' THEN 'BLOCK'
                                    ELSE 'WARN' END;
   BEGIN
      IF g_run_id IS NULL THEN
         RAISE_APPLICATION_ERROR(-20817, 'Start an EPF run before its checks.');
      END IF;
      EXECUTE IMMEDIATE 'MERGE INTO ' || c_meta_owner || '.epf_check c'
         || ' USING (SELECT :1 run_id, :2 code FROM dual) s'
         || ' ON (c.run_id = s.run_id AND c.code = s.code)'
         || ' WHEN MATCHED THEN UPDATE SET c.seq = :3, c.title = :4, c.status = :5, c.measure = :6,'
         || ' c.needed = :7, c.state = :8, c.what_happens = :9, c.what_to_do = :10, c.checked_at = SYSTIMESTAMP'
         || ' WHEN NOT MATCHED THEN INSERT (run_id, seq, code, title, status, measure, needed, state,'
         || ' what_happens, what_to_do) VALUES (:11, :12, :13, :14, :15, :16, :17, :18, :19, :20)'
         USING g_run_id, p_code,
               p_seq, SUBSTR(p_title, 1, 200), v_status, SUBSTR(p_measure, 1, 1000), p_needed,
               SUBSTR(p_state, 1, 60), SUBSTR(p_happens, 1, 1000), SUBSTR(p_todo, 1, 1000),
               g_run_id, p_seq, p_code, SUBSTR(p_title, 1, 200), v_status, SUBSTR(p_measure, 1, 1000),
               p_needed, SUBSTR(p_state, 1, 60), SUBSTR(p_happens, 1, 1000), SUBSTR(p_todo, 1, 1000);
      COMMIT;
   END add_check;

   -- Where the run is now (anon_meta.epf_progress), for run/poll.sql to read while the
   -- run works, and the same in the session's action. p_phase is a part (A3 ... CONFIG),
   -- PLAN or DONE; first_step is the last row the run logged before it.
   PROCEDURE set_progress(p_phase IN VARCHAR2, p_stage IN VARCHAR2,
                          p_total IN NUMBER DEFAULT NULL, p_weight_total IN NUMBER DEFAULT NULL)
   IS
      PRAGMA AUTONOMOUS_TRANSACTION;
      v_step NUMBER;
   BEGIN
      IF g_run_id IS NULL THEN
         RETURN;
      END IF;
      EXECUTE IMMEDIATE 'SELECT NVL(MAX(step_id), 0) FROM ' || c_meta_owner || '.epf_step_log WHERE run_id = :1'
         INTO v_step USING g_run_id;
      EXECUTE IMMEDIATE 'MERGE INTO ' || c_meta_owner || '.epf_progress p'
         || ' USING (SELECT :1 run_id FROM dual) s ON (p.run_id = s.run_id)'
         || ' WHEN MATCHED THEN UPDATE SET p.phase = :2, p.stage = :3, p.items_done = 0, p.items_total = :4,'
         || ' p.weight_done = 0, p.object_weight = NULL, p.weight_total = :5, p.object_name = NULL,'
         || ' p.first_step = :6, p.object_started = SYSTIMESTAMP,'
         || ' p.phase_started = CASE WHEN p.phase = :7 THEN p.phase_started ELSE SYSTIMESTAMP END'
         || ' WHEN NOT MATCHED THEN INSERT (run_id, phase, stage, items_done, items_total, weight_done,'
         || ' weight_total, first_step, object_started, phase_started)'
         || ' VALUES (:8, :9, :10, 0, :11, 0, :12, :13, SYSTIMESTAMP, SYSTIMESTAMP)'
         USING g_run_id, p_phase, SUBSTR(p_stage, 1, 200), p_total, p_weight_total, v_step, p_phase,
               g_run_id, p_phase, SUBSTR(p_stage, 1, 200), p_total, p_weight_total, v_step;
      COMMIT;
      DBMS_APPLICATION_INFO.SET_ACTION(SUBSTR(p_phase || ' ' || p_stage, 1, 64));
   END set_progress;

   PROCEDURE start_run(p_mode IN VARCHAR2) IS
      v_status VARCHAR2(20);
      v_sql    VARCHAR2(1000);
      v_active PLS_INTEGER;
   BEGIN
      IF p_mode IS NULL OR UPPER(TRIM(p_mode)) NOT IN ('DRYRUN', 'EXECUTE', 'A3_EXECUTE', 'E2B_EXEC', 'E2C_EXEC', 'E2D_EXEC', 'E2E_EXEC') THEN
         RAISE_APPLICATION_ERROR(-20815,
            'Unknown EPF run mode ' || p_mode || ': DRYRUN or EXECUTE (or one legacy part: A3_EXECUTE, E2B_EXEC, E2C_EXEC, E2D_EXEC, E2E_EXEC).');
      END IF;

      IF UPPER(TRIM(p_mode)) = 'EXECUTE' THEN
         SELECT COUNT(*) INTO v_active
           FROM all_objects
          WHERE owner = c_epf_owner
            AND object_name IN ('EPF_A3_SYNTHETIC', 'EPF_E2B_CODES', 'EPF_E2B_BIC', 'EPF_E2C_REFS', 'EPF_E2C_KEYVALUE',
                                'EPF_E2D_NULLOUT', 'EPF_E2D_LABELS', 'EPF_E2D_TEXT', 'EPF_E2E')
            AND object_type IN ('PACKAGE', 'PACKAGE BODY')
            AND status = 'VALID';
         IF v_active <> 18 THEN
            RAISE_APPLICATION_ERROR(-20824,
               'The nine EPF packages are not all installed and valid (' || v_active || ' of 18 parts); refusing to start.');
         END IF;
      END IF;

      assert_op_completed(g_op_run_id);

      IF UPPER(TRIM(p_mode)) IN ('A3_EXECUTE', 'E2B_EXEC', 'E2C_EXEC', 'E2D_EXEC', 'E2E_EXEC') THEN
         SELECT COUNT(*) INTO v_active
           FROM all_objects
          WHERE owner = c_epf_owner
            AND object_name = CASE UPPER(TRIM(p_mode))
                                 WHEN 'A3_EXECUTE' THEN 'EPF_A3_SYNTHETIC'
                                 WHEN 'E2C_EXEC' THEN 'EPF_E2C_REFS'
                                 WHEN 'E2D_EXEC' THEN 'EPF_E2D_NULLOUT'
                                 WHEN 'E2E_EXEC' THEN 'EPF_E2E'
                                 ELSE 'EPF_E2B_CODES' END
            AND object_type IN ('PACKAGE', 'PACKAGE BODY')
            AND status = 'VALID';
         IF v_active <> 2 THEN
            RAISE_APPLICATION_ERROR(-20824,
               'The apply package for ' || UPPER(TRIM(p_mode))
               || ' is not installed and valid; refusing to start.');
         END IF;
      END IF;

      v_sql := 'SELECT COUNT(*) FROM ' || c_meta_owner || '.epf_run'
            || ' WHERE status = ''RUNNING'' AND db_name = :1';
      EXECUTE IMMEDIATE v_sql INTO v_active USING SYS_CONTEXT('USERENV', 'DB_NAME');
      IF v_active > 0 THEN
         RAISE_APPLICATION_ERROR(-20816,
            'An EPF run is already marked RUNNING on this database; inspect it before starting another.');
      END IF;

      v_sql := 'SELECT ' || c_meta_owner || '.seq_epf_run.NEXTVAL FROM dual';
      EXECUTE IMMEDIATE v_sql INTO g_run_id;
      g_mode := UPPER(TRIM(p_mode));
      g_preflight_done := FALSE;

      v_sql := 'INSERT INTO ' || c_meta_owner || '.epf_run'
            || ' (run_id, op_run_id, run_mode, status, db_name, os_user, tool_version)'
            || ' VALUES (:1, :2, :3, :4, :5, :6, :7)';
      EXECUTE IMMEDIATE v_sql USING g_run_id, g_op_run_id, g_mode, 'RUNNING',
                                  SYS_CONTEXT('USERENV', 'DB_NAME'),
                                  SYS_CONTEXT('USERENV', 'OS_USER'), c_version;
      COMMIT;

      log_step('PLAN', 'OP run ' || g_op_run_id, NULL, 'OK', 0,
               'OP completion confirmed on this database');
      -- The session names the run: run/poll.sql finds its long statements by it,
      -- run/recover.sql whether it still works.
      DBMS_APPLICATION_INFO.SET_MODULE('EPF E-' || LPAD(g_run_id, 6, '0'), g_mode);
      g_mask := NULL;
      DBMS_OUTPUT.PUT_LINE('EPF_RUN|' || g_run_id || '|' || c_version);
   END start_run;

   PROCEDURE preflight IS
      v_sql       VARCHAR2(1000);
      v_count     PLS_INTEGER;
      v_columns   PLS_INTEGER := 0;
      v_bad       PLS_INTEGER := 0;
      v_list      VARCHAR2(2000);
      v_blocked   PLS_INTEGER;
      v_data_type VARCHAR2(30);
      v_one_run   BOOLEAN;
      v_all       PLS_INTEGER;
   BEGIN
      IF g_run_id IS NULL THEN
         RAISE_APPLICATION_ERROR(-20817, 'Start an EPF run before its preflight.');
      END IF;
      v_one_run := g_mode IN ('EXECUTE', 'DRYRUN');
      v_all := CASE WHEN v_one_run THEN 1 ELSE 0 END;
      set_progress('PLAN', 'checking the database');

      assert_op_completed(g_op_run_id);
      add_check(1, 'OP_COMPLETED', 'OP anonymization completed here', 'REQUIRED', 'MET', 'ok',
                'OP run R-' || LPAD(g_op_run_id, 6, '0') || ' completed on this database');

      -- The account numbers (A3): the eleven approved columns, loaded by
      -- 20_load_a3_inventory.sql, each a text column of the owner.
      EXECUTE IMMEDIATE 'SELECT COUNT(*) FROM ' || c_meta_owner || '.epf_inventory WHERE rule = ''SYNTHETIC'''
         INTO v_count;
      IF v_count = 11 THEN
         add_check(2, 'SYNTHETIC_INVENTORY', 'Account-number columns listed', 'REQUIRED', 'MET', 'ok',
                   '11 columns in anon_meta.epf_inventory');
      ELSE
         add_check(2, 'SYNTHETIC_INVENTORY', 'Account-number columns listed', 'REQUIRED', 'NOT_MET', 'NOT MET',
                   v_count || ' of the 11 approved columns in anon_meta.epf_inventory',
                   'The account numbers cannot be replaced.',
                   'Install again: epf/sql/20_load_a3_inventory.sql lists them.');
      END IF;

      -- Inventory read dynamically: the same package source compiles for OPPAYMENTS
      -- and for an isolated fixture owner.
      v_sql := 'SELECT table_name, column_name FROM ' || c_meta_owner
            || '.epf_inventory WHERE rule = ''SYNTHETIC'' ORDER BY seq';
      DECLARE
         v_cursor INTEGER := NULL;
         v_exec   INTEGER;
         v_table  VARCHAR2(128);
         v_column VARCHAR2(128);
      BEGIN
         v_cursor := DBMS_SQL.OPEN_CURSOR;
         DBMS_SQL.PARSE(v_cursor, v_sql, DBMS_SQL.NATIVE);
         DBMS_SQL.DEFINE_COLUMN(v_cursor, 1, v_table, 128);
         DBMS_SQL.DEFINE_COLUMN(v_cursor, 2, v_column, 128);
         v_exec := DBMS_SQL.EXECUTE(v_cursor);
         LOOP
            EXIT WHEN DBMS_SQL.FETCH_ROWS(v_cursor) = 0;
            DBMS_SQL.COLUMN_VALUE(v_cursor, 1, v_table);
            DBMS_SQL.COLUMN_VALUE(v_cursor, 2, v_column);
            SELECT COUNT(*), MAX(data_type)
              INTO v_count, v_data_type
              FROM all_tab_columns
             WHERE owner = c_epf_owner
               AND table_name = UPPER(v_table)
               AND column_name = UPPER(v_column);
            v_columns := v_columns + 1;
            IF v_count = 0 OR v_data_type NOT IN ('VARCHAR2', 'CHAR', 'NVARCHAR2', 'NCHAR') THEN
               v_bad := v_bad + 1;
               v_list := SUBSTR(v_list || ', ' || LOWER(v_table || '.' || v_column)
                                || ' (' || NVL(LOWER(v_data_type), 'missing') || ')', 1, 1500);
            END IF;
         END LOOP;
         DBMS_SQL.CLOSE_CURSOR(v_cursor);
      EXCEPTION
         WHEN OTHERS THEN
            IF v_cursor IS NOT NULL AND DBMS_SQL.IS_OPEN(v_cursor) THEN
               DBMS_SQL.CLOSE_CURSOR(v_cursor);
            END IF;
            RAISE;
      END;
      IF v_columns > 0 AND v_bad = 0 THEN
         add_check(3, 'A3_COLUMNS', 'Account-number columns here', 'REQUIRED', 'MET', 'ok',
                   v_columns || ' text columns in ' || c_epf_owner);
      ELSE
         add_check(3, 'A3_COLUMNS', 'Account-number columns here', 'REQUIRED', 'NOT_MET', 'NOT MET',
                   v_bad || ' of ' || v_columns || ' missing or not text: ' || SUBSTR(v_list, 3),
                   'Synthetic account numbers need these text columns.',
                   'Compare the EPF version of this database with config/inventory_epf.csv.');
      END IF;

      -- The parts of the run: all nine for a run or a dry run, A3 for the single-part modes.
      SELECT COUNT(*)
        INTO v_count
        FROM all_objects
       WHERE owner = c_epf_owner
         AND object_name IN ('EPF_A3_SYNTHETIC', 'EPF_E2B_CODES', 'EPF_E2B_BIC', 'EPF_E2C_REFS', 'EPF_E2C_KEYVALUE',
                             'EPF_E2D_NULLOUT', 'EPF_E2D_LABELS', 'EPF_E2D_TEXT', 'EPF_E2E')
         AND (v_all = 1 OR object_name = 'EPF_A3_SYNTHETIC')
         AND object_type IN ('PACKAGE', 'PACKAGE BODY')
         AND status = 'VALID';
      IF v_count = CASE WHEN v_one_run THEN 18 ELSE 2 END THEN
         add_check(4, 'EPF_PARTS', 'EPF parts installed', 'REQUIRED', 'MET', 'ok',
                   CASE WHEN v_one_run THEN '9 packages valid' ELSE 'EPF_A3_SYNTHETIC valid' END);
      ELSE
         add_check(4, 'EPF_PARTS', 'EPF parts installed', 'REQUIRED', 'NOT_MET', 'NOT MET',
                   v_count || ' of ' || CASE WHEN v_one_run THEN 18 ELSE 2 END || ' package parts valid',
                   'A part that is not installed cannot run.',
                   'Run the launcher again: it installs every part before the checks.');
      END IF;

      -- The application functions the parts refresh the hashes with.
      SELECT COUNT(*)
        INTO v_count
        FROM all_arguments
       WHERE owner = c_epf_owner
         AND package_name = 'PAYMENT_UTILS'
         AND object_name = 'GETPAYMENTHASH'
         AND overload IS NULL
         AND ((position = 0 AND data_type = 'VARCHAR2')
           OR (position = 1 AND data_type = 'VARCHAR2' AND in_out = 'IN'));
      add_check(5, 'PAYMENT_HASH_API', 'Payment hash function', 'REQUIRED',
                CASE WHEN v_count = 2 THEN 'MET' ELSE 'NOT_MET' END,
                CASE WHEN v_count = 2 THEN 'ok' ELSE 'NOT MET' END,
                'payment_utils.GetPaymentHash(VARCHAR2) RETURN VARCHAR2'
                || CASE WHEN v_count <> 2 THEN ': not found with this signature' END,
                CASE WHEN v_count <> 2 THEN 'The payment hashes cannot be refreshed.' END,
                CASE WHEN v_count <> 2 THEN 'Check the EPF version of this database.' END);

      SELECT COUNT(*)
        INTO v_count
        FROM all_arguments
       WHERE owner = c_epf_owner
         AND package_name = 'PAYMENT_UTILS'
         AND object_name = 'GETBULKPAYMENTHASH'
         AND overload IS NULL
         AND ((position = 0 AND data_type = 'VARCHAR2')
           OR (position = 1 AND data_type = 'VARCHAR2' AND in_out = 'IN'));
      add_check(6, 'BULK_HASH_API', 'Bulk payment hash function', 'REQUIRED',
                CASE WHEN v_count = 2 THEN 'MET' ELSE 'NOT_MET' END,
                CASE WHEN v_count = 2 THEN 'ok' ELSE 'NOT MET' END,
                'payment_utils.GetBulkPaymentHash(VARCHAR2) RETURN VARCHAR2'
                || CASE WHEN v_count <> 2 THEN ': not found with this signature' END,
                CASE WHEN v_count <> 2 THEN 'The bulk payment hashes cannot be refreshed.' END,
                CASE WHEN v_count <> 2 THEN 'Check the EPF version of this database.' END);

      SELECT COUNT(*)
        INTO v_count
        FROM all_arguments
       WHERE owner = c_epf_owner
         AND package_name = 'EPF_UTILS'
         AND object_name = 'GETDATAHASHCODE'
         AND overload IS NULL
         AND ((position = 0 AND data_type = 'VARCHAR2')
           OR (position = 1 AND data_type = 'NUMBER' AND in_out = 'IN')
           OR (position IN (2, 3) AND data_type = 'VARCHAR2' AND in_out = 'IN'));
      add_check(7, 'REFERENCE_HASH_API', 'Data hash function', 'REQUIRED',
                CASE WHEN v_count = 4 THEN 'MET' ELSE 'NOT_MET' END,
                CASE WHEN v_count = 4 THEN 'ok' ELSE 'NOT MET' END,
                'epf_utils.GetDataHashCode(NUMBER, VARCHAR2, VARCHAR2) RETURN VARCHAR2'
                || CASE WHEN v_count <> 4 THEN ': not found with this signature' END,
                CASE WHEN v_count <> 4 THEN 'The data hashes cannot be refreshed.' END,
                CASE WHEN v_count <> 4 THEN 'Check the EPF version of this database.' END);

      SELECT COUNT(*)
        INTO v_count
        FROM all_tab_columns
       WHERE owner = c_epf_owner
         AND ((table_name = 'PAYMENT' AND column_name IN
                 ('PAYMENT_ID', 'BULK_PAYMENT_ID', 'HASHCODE',
                  'BENEF_ACCOUNT_TYPE', 'BENEF_ACCOUNT_ISOCOUNTRY'))
           OR (table_name = 'BULK_PAYMENT' AND column_name IN
                 ('BULK_PAYMENT_ID', 'HASHCODE'))
           OR (table_name = 'REF_BANK_ACCOUNT' AND column_name IN
                 ('REF_BANK_ACCOUNT_ID', 'HASHCODE', 'ISO_COUNTRY_CODE')));
      add_check(8, 'A3_HASH_COLUMNS', 'Hash and lookup columns', 'REQUIRED',
                CASE WHEN v_count = 10 THEN 'MET' ELSE 'NOT_MET' END,
                CASE WHEN v_count = 10 THEN 'ok' ELSE 'NOT MET' END,
                v_count || ' of 10 in payment, bulk_payment and ref_bank_account',
                CASE WHEN v_count <> 10 THEN 'The account numbers cannot be replaced with their hashes.' END,
                CASE WHEN v_count <> 10 THEN 'Check the EPF version of this database.' END);

      IF v_count = 10 THEN
         v_sql := 'SELECT COUNT(*) FROM ' || c_epf_owner || '.payment'
               || ' WHERE benef_account_type IS NULL'
               || '   AND (benef_account_bban IS NOT NULL OR benef_account_iban IS NOT NULL)';
         EXECUTE IMMEDIATE v_sql INTO v_count;
         add_check(9, 'ACCOUNT_TYPE_PRESENT', 'Type of every account number', 'REQUIRED',
                   CASE WHEN v_count = 0 THEN 'MET' ELSE 'NOT_MET' END,
                   CASE WHEN v_count = 0 THEN 'ok' ELSE 'NOT MET' END,
                   CASE WHEN v_count = 0 THEN 'every payment account number has its type'
                        ELSE v_count || ' payments with an account number and no account type' END,
                   CASE WHEN v_count > 0 THEN 'Without its type an account number cannot be replaced safely.' END,
                   CASE WHEN v_count > 0 THEN 'Look at payment.benef_account_type of those payments.' END);
      END IF;

      -- REVIEW: a column classified but undecided keeps its values, for review, as in OP;
      -- the run goes on and ends REVIEW REQUIRED (each column logged, phase REVIEW_CHECK).
      IF v_one_run THEN
         set_progress('PLAN', 'looking for values in undecided (REVIEW) columns');
         EXECUTE IMMEDIATE 'BEGIN :n := ' || c_epf_owner || '.epf_e2e.check_review(:r); END;'
            USING OUT v_count, IN g_run_id;
         add_check(10, 'REVIEW_EMPTY', 'Undecided (REVIEW) columns empty', 'OPTIONAL',
                   CASE WHEN v_count = 0 THEN 'MET' ELSE 'NOT_MET' END,
                   CASE WHEN v_count = 0 THEN 'ok' ELSE 'for review' END,
                   CASE WHEN v_count = 0 THEN 'no REVIEW column holds a value'
                        ELSE v_count || ' REVIEW column(s) hold values' END,
                   CASE WHEN v_count > 0 THEN 'Their values are left as they are: the run ends REVIEW REQUIRED.' END,
                   CASE WHEN v_count > 0 THEN 'Decide the rule of each one in config/inventory_epf.csv and in the EPF parts.' END);
      END IF;

      -- Key/value tables: a value under a key the inventory does not know refuses the run
      -- before anything changes (EPF-D8) - unless the key/value part is done already.
      IF v_one_run AND slice_done_in('KEYVALUE', g_mask) IS NULL THEN
         set_progress('PLAN', 'looking for values under keys the inventory does not know');
         EXECUTE IMMEDIATE 'BEGIN :n := ' || c_epf_owner || '.epf_e2c_keyvalue.check_unknown_keys(:r); END;'
            USING OUT v_count, IN g_run_id;
         IF v_count > 0 THEN
            EXECUTE IMMEDIATE
               'SELECT SUBSTR(LISTAGG(object_name || '': '' || TRIM(REGEXP_SUBSTR(message, ''[^:]+$'')), ''; '''
            || '       ON OVERFLOW TRUNCATE) WITHIN GROUP (ORDER BY step_id), 1, 1500)'
            || '  FROM ' || c_meta_owner || '.epf_step_log'
            || ' WHERE run_id = :1 AND phase = ''KV_KEYS'' AND status = ''BLOCK'''
               INTO v_list USING g_run_id;
         END IF;
         add_check(20, 'KNOWN_KEYS', 'Every key with a value known', 'REQUIRED',
                   CASE WHEN v_count = 0 THEN 'MET' ELSE 'NOT_MET' END,
                   CASE WHEN v_count = 0 THEN 'ok' ELSE 'NOT MET' END,
                   CASE WHEN v_count = 0 THEN 'every key that holds a value in the key/value tables is in the inventory'
                        ELSE 'keys no inventory row names, with values: ' || SUBSTR(v_list, 1, 900) END,
                   CASE WHEN v_count > 0 THEN 'Nothing decides what their values become: the run cannot start.' END,
                   CASE WHEN v_count > 0 THEN 'Give each key its rule in config/inventory_epf.csv and in the key/value part (62).' END);
      END IF;

      -- The payment hash the parts write is GetPaymentHash's formula, copied without the two
      -- committed log rows the function writes per payment. Another EPF version may hash
      -- otherwise: the copy is compared with the hash stored on payments chosen at random.
      -- None alike refuses the run; some alike is a note (the others were stale already).
      -- One alike proves the formula. A copy can hold few fresh hashes (1 in 20 on clones), so
      -- the sample is 1,000 payments, about a second: 20 found none on two copies of one database.
      IF v_one_run THEN
         set_progress('PLAN', 'comparing the payment hash with the stored one');
         DECLARE
            TYPE t_ids IS TABLE OF NUMBER;
            TYPE t_hashes IS TABLE OF VARCHAR2(4000);
            v_ids    t_ids;
            v_stored t_hashes;
            v_char   VARCHAR2(32767);
            v_new    VARCHAR2(4000);
            v_seen   PLS_INTEGER := 0;
            v_match  PLS_INTEGER := 0;
         BEGIN
            EXECUTE IMMEDIATE 'SELECT payment_id, hashcode FROM ' || c_epf_owner || '.payment'
               || ' WHERE hashcode IS NOT NULL ORDER BY DBMS_RANDOM.VALUE FETCH FIRST 1000 ROWS ONLY'
               BULK COLLECT INTO v_ids, v_stored;
            FOR i IN 1 .. v_ids.COUNT LOOP
               -- By name at run time: the engine compiles where the application package does not.
               EXECUTE IMMEDIATE 'BEGIN :1 := ' || c_epf_owner || '.payment_utils.getpaymentcharacteristic(:2); END;'
                  USING OUT v_char, IN TO_CHAR(v_ids(i));
               IF v_char IS NOT NULL THEN
                  EXECUTE IMMEDIATE 'BEGIN :1 := LOWER(SUBSTR(RAWTOHEX(UTL_RAW.CAST_TO_RAW('
                     || 'DBMS_OBFUSCATION_TOOLKIT.MD5(input_string => :2))), 1, 128)); END;'
                     USING OUT v_new, IN v_char;
                  v_seen := v_seen + 1;
                  IF v_new = v_stored(i) THEN
                     v_match := v_match + 1;
                  END IF;
               END IF;
            END LOOP;
            add_check(19, 'PAYMENT_HASH_FORMULA', 'Payment hash as stored',
                      CASE WHEN v_match > 0 AND v_match < v_seen THEN 'OPTIONAL' ELSE 'REQUIRED' END,
                      CASE WHEN v_match = v_seen THEN 'MET' ELSE 'NOT_MET' END,
                      CASE WHEN v_match = v_seen THEN 'ok' WHEN v_match = 0 THEN 'NOT MET' ELSE 'note' END,
                      CASE WHEN v_seen = 0 THEN 'no payment holds a hash to compare with'
                           ELSE TO_CHAR(v_match, 'FM999,990') || ' of ' || TO_CHAR(v_seen, 'FM999,990')
                                || ' payments chosen at random hold the hash the run computes' END,
                      CASE WHEN v_match = 0 AND v_seen > 0
                           THEN 'The run would write payment hashes this EPF version does not compute: the application would refuse the payments.'
                           WHEN v_match < v_seen
                           THEN 'The others hold a hash that was stale before the run; the run writes the hash of every payment it changes.' END,
                      CASE WHEN v_match = 0 AND v_seen > 0
                           THEN 'Compare payment_utils.GetPaymentHash of this EPF version with the formula of the EPF parts (MD5 of GetPaymentCharacteristic).' END);
         EXCEPTION
            WHEN OTHERS THEN
               IF SQLCODE IN (-28, -1012, -1013, -1089, -3113, -3114, -3135) THEN
                  RAISE;
               END IF;
               add_check(19, 'PAYMENT_HASH_FORMULA', 'Payment hash as stored', 'REQUIRED', 'NOT_MET', 'NOT MET',
                         'the payment hash could not be computed: ' || SUBSTR(SQLERRM, 1, 300),
                         'The run could not write the payment hashes.',
                         'Check that payment_utils.GetPaymentCharacteristic works on this database.');
         END;
      END IF;

      EXECUTE IMMEDIATE 'SELECT COUNT(*) FROM ' || c_meta_owner || '.epf_check'
                     || ' WHERE run_id = :1 AND status = ''BLOCK'''
         INTO v_blocked USING g_run_id;
      IF v_blocked > 0 THEN
         log_step('PREFLIGHT', 'EPF checks', NULL, 'ERROR', v_blocked,
                  'Preflight blocked; no OPPAYMENTS data was changed.');
         RAISE_APPLICATION_ERROR(-20818,
            v_blocked || ' required check(s) not met. Nothing was changed.');
      END IF;

      g_preflight_done := TRUE;
      log_step('PREFLIGHT', 'EPF checks', NULL, 'OK', v_columns, 'Every required check is met.');
      DBMS_OUTPUT.PUT_LINE('EPF_PREFLIGHT|PASS|' || v_columns);
   END preflight;

   PROCEDURE dry_run IS
      v_sql       VARCHAR2(2000);
      v_cursor    INTEGER := NULL;
      v_exec      INTEGER;
      v_table     VARCHAR2(128);
      v_column    VARCHAR2(128);
      v_count     NUMBER;
      v_rows      NUMBER := 0;
      v_item      NUMBER := 0;
   BEGIN
      IF g_run_id IS NULL OR g_mode <> 'DRYRUN' OR NOT g_preflight_done THEN
         RAISE_APPLICATION_ERROR(-20819,
            'Run start and passing preflight are required before the EPF DRYRUN.');
      END IF;

      v_sql := 'SELECT table_name, column_name FROM ' || c_meta_owner
            || '.epf_inventory WHERE rule = ''SYNTHETIC'' ORDER BY seq';
      v_cursor := DBMS_SQL.OPEN_CURSOR;
      DBMS_SQL.PARSE(v_cursor, v_sql, DBMS_SQL.NATIVE);
      DBMS_SQL.DEFINE_COLUMN(v_cursor, 1, v_table, 128);
      DBMS_SQL.DEFINE_COLUMN(v_cursor, 2, v_column, 128);
      v_exec := DBMS_SQL.EXECUTE(v_cursor);
      LOOP
         EXIT WHEN DBMS_SQL.FETCH_ROWS(v_cursor) = 0;
         DBMS_SQL.COLUMN_VALUE(v_cursor, 1, v_table);
         DBMS_SQL.COLUMN_VALUE(v_cursor, 2, v_column);
         v_item := v_item + 1;
         v_sql := 'SELECT COUNT(*) FROM ' || c_epf_owner || '.'
               || DBMS_ASSERT.SIMPLE_SQL_NAME(UPPER(v_table))
               || ' WHERE ' || DBMS_ASSERT.SIMPLE_SQL_NAME(UPPER(v_column)) || ' IS NOT NULL';
         EXECUTE IMMEDIATE v_sql INTO v_count;
         v_rows := v_rows + v_count;
         log_step('DRYRUN', LOWER(v_table) || '.' || LOWER(v_column), 'SYNTHETIC',
                  'DRYRUN', v_count, 'Populated rows; no data was changed.');
         DBMS_OUTPUT.PUT_LINE('EPF_DRYRUN|' || LOWER(v_table) || '.' || LOWER(v_column)
                              || '|populated_rows=' || TO_CHAR(v_count));
      END LOOP;
      DBMS_SQL.CLOSE_CURSOR(v_cursor);

      log_step('DRYRUN', 'EPF SYNTHETIC inventory', 'SYNTHETIC',
               'DRYRUN', v_rows, 'Inventory baseline only; only the A3 apply path is installed.');
      DBMS_OUTPUT.PUT_LINE('EPF_DRYRUN|TOTAL|populated_rows=' || TO_CHAR(v_rows)
                           || '|items=' || TO_CHAR(v_item)
                           || '|apply=A3_ONLY');
   EXCEPTION
      WHEN OTHERS THEN
         IF v_cursor IS NOT NULL AND DBMS_SQL.IS_OPEN(v_cursor) THEN
            DBMS_SQL.CLOSE_CURSOR(v_cursor);
         END IF;
         RAISE;
   END dry_run;

   PROCEDURE execute_a3_synthetic IS
      v_sql VARCHAR2(1000);
   BEGIN
      IF g_run_id IS NULL OR g_mode <> 'A3_EXECUTE' OR NOT g_preflight_done THEN
         RAISE_APPLICATION_ERROR(-20825,
            'A3_EXECUTE start and a passing preflight are required before applying A3.');
      END IF;

      v_sql := 'BEGIN ' || c_epf_owner || '.epf_a3_synthetic.apply_a3(:1); END;';
      EXECUTE IMMEDIATE v_sql USING g_run_id;
   END execute_a3_synthetic;

   PROCEDURE execute_e2b_codes IS
      v_sql VARCHAR2(1000);
   BEGIN
      IF g_run_id IS NULL OR g_mode <> 'E2B_EXEC' OR NOT g_preflight_done THEN
         RAISE_APPLICATION_ERROR(-20826,
            'E2B_EXEC start and a passing preflight are required before applying E2b.');
      END IF;

      v_sql := 'BEGIN ' || c_epf_owner || '.epf_e2b_codes.apply_codes(:1); END;';
      EXECUTE IMMEDIATE v_sql USING g_run_id;
   END execute_e2b_codes;

   PROCEDURE execute_e2b_bic IS
      v_sql VARCHAR2(1000);
   BEGIN
      IF g_run_id IS NULL OR g_mode <> 'E2B_EXEC' OR NOT g_preflight_done THEN
         RAISE_APPLICATION_ERROR(-20827,
            'E2B_EXEC start and a passing preflight are required before applying E2b BIC.');
      END IF;

      v_sql := 'BEGIN ' || c_epf_owner || '.epf_e2b_bic.apply_bic(:1); END;';
      EXECUTE IMMEDIATE v_sql USING g_run_id;
   END execute_e2b_bic;

   PROCEDURE execute_e2c_refs IS
      v_sql VARCHAR2(1000);
   BEGIN
      IF g_run_id IS NULL OR g_mode <> 'E2C_EXEC' OR NOT g_preflight_done THEN
         RAISE_APPLICATION_ERROR(-20828,
            'E2C_EXEC start and a passing preflight are required before applying E2c.');
      END IF;

      v_sql := 'BEGIN ' || c_epf_owner || '.epf_e2c_refs.apply_refs(:1); END;';
      EXECUTE IMMEDIATE v_sql USING g_run_id;
   END execute_e2c_refs;

   PROCEDURE execute_e2c_keyvalue(p_mask_bank_details IN VARCHAR2) IS
      v_sql VARCHAR2(1000);
   BEGIN
      IF g_run_id IS NULL OR g_mode <> 'E2C_EXEC' OR NOT g_preflight_done THEN
         RAISE_APPLICATION_ERROR(-20829,
            'E2C_EXEC start and a passing preflight are required before applying E2c key/value.');
      END IF;

      v_sql := 'BEGIN ' || c_epf_owner || '.epf_e2c_keyvalue.apply_keyvalue(:1, :2); END;';
      EXECUTE IMMEDIATE v_sql USING g_run_id, p_mask_bank_details;
   END execute_e2c_keyvalue;

   PROCEDURE execute_e2d_nullout(p_mask_bank_details IN VARCHAR2) IS
      v_sql VARCHAR2(1000);
   BEGIN
      IF g_run_id IS NULL OR g_mode <> 'E2D_EXEC' OR NOT g_preflight_done THEN
         RAISE_APPLICATION_ERROR(-20830,
            'E2D_EXEC start and a passing preflight are required before applying E2d NULL_OUT.');
      END IF;

      v_sql := 'BEGIN ' || c_epf_owner || '.epf_e2d_nullout.apply_nullout(:1, :2); END;';
      EXECUTE IMMEDIATE v_sql USING g_run_id, p_mask_bank_details;
   END execute_e2d_nullout;

   PROCEDURE execute_e2d_labels(p_mask_bank_details IN VARCHAR2) IS
      v_sql VARCHAR2(1000);
   BEGIN
      IF g_run_id IS NULL OR g_mode <> 'E2D_EXEC' OR NOT g_preflight_done THEN
         RAISE_APPLICATION_ERROR(-20831,
            'E2D_EXEC start and a passing preflight are required before applying E2d labels.');
      END IF;

      v_sql := 'BEGIN ' || c_epf_owner || '.epf_e2d_labels.apply_labels(:1, :2); END;';
      EXECUTE IMMEDIATE v_sql USING g_run_id, p_mask_bank_details;
   END execute_e2d_labels;

   PROCEDURE execute_e2d_text IS
      v_sql VARCHAR2(1000);
   BEGIN
      IF g_run_id IS NULL OR g_mode <> 'E2D_EXEC' OR NOT g_preflight_done THEN
         RAISE_APPLICATION_ERROR(-20832,
            'E2D_EXEC start and a passing preflight are required before applying E2d text.');
      END IF;

      v_sql := 'BEGIN ' || c_epf_owner || '.epf_e2d_text.apply_text(:1); END;';
      EXECUTE IMMEDIATE v_sql USING g_run_id;
   END execute_e2d_text;

   PROCEDURE execute_e2e IS
      v_sql VARCHAR2(1000);
   BEGIN
      IF g_run_id IS NULL OR g_mode <> 'E2E_EXEC' OR NOT g_preflight_done THEN
         RAISE_APPLICATION_ERROR(-20833,
            'E2E_EXEC start and a passing preflight are required before applying E2e.');
      END IF;

      v_sql := 'BEGIN ' || c_epf_owner || '.epf_e2e.apply_e2e(:1); END;';
      EXECUTE IMMEDIATE v_sql USING g_run_id;
   END execute_e2e;

   PROCEDURE finish_run(p_status IN VARCHAR2, p_error IN VARCHAR2 DEFAULT NULL) IS
      v_sql VARCHAR2(1000);
   BEGIN
      IF g_run_id IS NULL THEN
         RAISE_APPLICATION_ERROR(-20820, 'There is no current EPF run to finish.');
      END IF;
      IF p_status NOT IN ('COMPLETED', 'FAILED', 'REFUSED', 'CANCELLED', 'STOPPED') THEN
         RAISE_APPLICATION_ERROR(-20821, 'Invalid EPF run status: ' || p_status);
      END IF;

      -- Every part commits its own work; whatever is still pending here belongs to a
      -- part that did not complete (or to a rehearsal) and is never committed with the end.
      ROLLBACK;
      set_progress('DONE', LOWER(p_status));
      v_sql := 'UPDATE ' || c_meta_owner || '.epf_run'
            || ' SET status = :1, finished_at = SYSTIMESTAMP, error_text = :2'
            || ' WHERE run_id = :3 AND status = ''RUNNING''';
      EXECUTE IMMEDIATE v_sql USING p_status, SUBSTR(p_error, 1, 4000), g_run_id;
      IF SQL%ROWCOUNT <> 1 THEN
         RAISE_APPLICATION_ERROR(-20822, 'The current EPF run is not RUNNING.');
      END IF;
      COMMIT;
      DBMS_OUTPUT.PUT_LINE('EPF_RESULT|' || p_status
                           || CASE WHEN p_error IS NOT NULL THEN '|' || SUBSTR(p_error, 1, 500) END);
      g_run_id := NULL;
      g_op_run_id := NULL;
      g_mode := NULL;
      g_mask := NULL;
      g_preflight_done := FALSE;
   END finish_run;

   -- =========================================================================
   -- 0.9.0: one DRYRUN or EXECUTE run of the nine parts (epf/sql/run/*.sql)
   -- =========================================================================

   FUNCTION slice_keys RETURN VARCHAR2 IS
   BEGIN
      RETURN c_parts;
   END slice_keys;

   -- The object of the APPLY row a part logs once it has committed.
   FUNCTION slice_tag(p_key IN VARCHAR2) RETURN VARCHAR2 IS
   BEGIN
      RETURN CASE p_key
                WHEN 'A3'       THEN 'A3 SYNTHETIC'
                WHEN 'CODES'    THEN 'E2B CODES'
                WHEN 'BIC'      THEN 'E2B BIC'
                WHEN 'REFS'     THEN 'E2C REFS'
                WHEN 'KEYVALUE' THEN 'E2C KEY/VALUE'
                WHEN 'NULLOUT'  THEN 'E2D NULL_OUT'
                WHEN 'LABELS'   THEN 'E2D LABELS'
                WHEN 'TEXT'     THEN 'E2D TEXT'
                WHEN 'CONFIG'   THEN 'E2E'
             END;
   END slice_tag;

   FUNCTION slice_items(p_key IN VARCHAR2) RETURN VARCHAR2 IS
   BEGIN
      RETURN CASE p_key
                WHEN 'A3'       THEN 'rule = ''SYNTHETIC'''
                WHEN 'CODES'    THEN 'rule = ''CODE'' AND category IN (''PARTY'', ''BANK_ACCOUNT'')'
                WHEN 'BIC'      THEN 'rule = ''CODE'' AND category LIKE ''BIC%'''
                WHEN 'REFS'     THEN 'rule = ''TRANSLATE'''
                WHEN 'KEYVALUE' THEN 'rule = ''NULL_OUT'' AND LOWER(notes) LIKE ''%only-if%'''
                WHEN 'NULLOUT'  THEN 'rule = ''NULL_OUT'' AND LOWER(NVL(notes, '' '')) NOT LIKE ''%only-if%'''
                WHEN 'LABELS'   THEN 'rule IN (''LABEL'', ''RANDOM_DIGITS'')'
                WHEN 'TEXT'     THEN 'rule IN (''CODE_IN_TEXT'', ''DESCRIPTION'', ''SELF_CODE'')'
                WHEN 'CONFIG'   THEN 'rule IN (''REVIEW'', ''INERT'', ''RESET'', ''HASH'')'
             END;
   END slice_items;

   -- The parts that take the bank-details answer.
   FUNCTION slice_masked(p_key IN VARCHAR2) RETURN BOOLEAN IS
   BEGIN
      RETURN p_key IN ('KEYVALUE', 'NULLOUT', 'LABELS');
   END slice_masked;

   -- The call of a part: its apply, or its rehearsal (read-only).
   FUNCTION slice_call(p_key IN VARCHAR2, p_apply IN BOOLEAN) RETURN VARCHAR2 IS
      v_call VARCHAR2(100);
   BEGIN
      v_call := CASE p_key
                   WHEN 'A3'       THEN 'epf_a3_synthetic.' || CASE WHEN p_apply THEN 'apply_a3' ELSE 'rehearse_maps' END
                   WHEN 'CODES'    THEN 'epf_e2b_codes.' || CASE WHEN p_apply THEN 'apply_codes' ELSE 'rehearse' END
                   WHEN 'BIC'      THEN 'epf_e2b_bic.' || CASE WHEN p_apply THEN 'apply_bic' ELSE 'rehearse' END
                   WHEN 'REFS'     THEN 'epf_e2c_refs.' || CASE WHEN p_apply THEN 'apply_refs' ELSE 'rehearse' END
                   WHEN 'KEYVALUE' THEN 'epf_e2c_keyvalue.' || CASE WHEN p_apply THEN 'apply_keyvalue' ELSE 'rehearse' END
                   WHEN 'NULLOUT'  THEN 'epf_e2d_nullout.' || CASE WHEN p_apply THEN 'apply_nullout' ELSE 'rehearse' END
                   WHEN 'LABELS'   THEN 'epf_e2d_labels.' || CASE WHEN p_apply THEN 'apply_labels' ELSE 'rehearse' END
                   WHEN 'TEXT'     THEN 'epf_e2d_text.' || CASE WHEN p_apply THEN 'apply_text' ELSE 'rehearse' END
                   WHEN 'CONFIG'   THEN 'epf_e2e.' || CASE WHEN p_apply THEN 'apply_e2e' ELSE 'rehearse' END
                END;
      IF v_call IS NULL THEN
         RAISE_APPLICATION_ERROR(-20857, 'Unknown EPF part: ' || p_key);
      END IF;
      RETURN 'BEGIN ' || c_epf_owner || '.' || v_call
          || CASE WHEN slice_masked(p_key) THEN '(:1, :2)' ELSE '(:1)' END || '; END;';
   END slice_call;

   FUNCTION slice_done_in(p_key IN VARCHAR2, p_mask IN VARCHAR2) RETURN NUMBER IS
      v_run   NUMBER;
      v_state VARCHAR2(100);
   BEGIN
      EXECUTE IMMEDIATE 'SELECT MAX(l.run_id) FROM ' || c_meta_owner || '.epf_step_log l'
         || ' JOIN ' || c_meta_owner || '.epf_run r ON r.run_id = l.run_id'
         || ' WHERE l.phase = ''APPLY'' AND l.status = ''OK'' AND l.object_name = :1'
         || '   AND r.run_mode <> ''DRYRUN'' AND r.db_name = :2'
         || '   AND (:3 = ''N'' OR NVL(l.message, ''-'') NOT LIKE ''%PAYMENT_BANK_DETAILS=N%'')'
         INTO v_run USING slice_tag(p_key), SYS_CONTEXT('USERENV', 'DB_NAME'), NVL(UPPER(p_mask), 'Y');
      -- A3 records its own completion in its transaction: a run lost between its commit
      -- and its APPLY row still counts it as done (A3 cannot be applied twice).
      IF v_run IS NULL AND p_key = 'A3' THEN
         BEGIN
            EXECUTE IMMEDIATE 'SELECT state_value FROM ' || c_meta_owner || '.epf_synthetic_state'
                           || ' WHERE state_key = ''A3_APPLIED'''
               INTO v_state;
            v_run := TO_NUMBER(v_state);
         EXCEPTION
            WHEN NO_DATA_FOUND OR VALUE_ERROR THEN
               v_run := NULL;
         END;
      END IF;
      RETURN v_run;
   END slice_done_in;

   PROCEDURE set_mask(p_mask IN VARCHAR2) IS
   BEGIN
      IF g_run_id IS NULL THEN
         RAISE_APPLICATION_ERROR(-20817, 'Start an EPF run before its bank-details answer.');
      END IF;
      IF UPPER(TRIM(p_mask)) IS NULL OR UPPER(TRIM(p_mask)) NOT IN ('Y', 'N') THEN
         RAISE_APPLICATION_ERROR(-20856,
            'The bank-details answer is Y (empty them) or N (keep them), not ' || NVL(p_mask, 'nothing') || '.');
      END IF;
      g_mask := UPPER(TRIM(p_mask));
      EXECUTE IMMEDIATE 'UPDATE ' || c_meta_owner || '.epf_run SET mask_bank = :1 WHERE run_id = :2'
         USING g_mask, g_run_id;
      COMMIT;
   END set_mask;

   -- Raises ORA-20850 once a stop was requested for this run (request_stop). Read
   -- between two parts only, so every part is either done or not begun.
   PROCEDURE check_stop IS
      v_requested VARCHAR2(1);
   BEGIN
      EXECUTE IMMEDIATE 'SELECT MAX(stop_requested) FROM ' || c_meta_owner || '.epf_run WHERE run_id = :1'
         INTO v_requested USING g_run_id;
      IF v_requested = 'Y' THEN
         RAISE_APPLICATION_ERROR(c_stopped,
            'Stopped on request, between two parts. Every part done so far is complete.');
      END IF;
   END check_stop;

   PROCEDURE request_stop(p_run_id IN NUMBER) IS
      PRAGMA AUTONOMOUS_TRANSACTION;
      v_rows PLS_INTEGER;
   BEGIN
      EXECUTE IMMEDIATE 'UPDATE ' || c_meta_owner || '.epf_run SET stop_requested = ''Y'''
                     || ' WHERE run_id = :1 AND status = ''RUNNING'''
         USING p_run_id;
      v_rows := SQL%ROWCOUNT;
      COMMIT;
      IF v_rows = 0 THEN
         RAISE_APPLICATION_ERROR(-20851, 'Run E-' || LPAD(p_run_id, 6, '0') || ' is not running: nothing to stop.');
      END IF;
   END request_stop;

   -- A trigger about to be disabled, recorded first (autonomous): the run, or
   -- run/recover.sql, enables exactly the triggers recorded here, and no other.
   PROCEDURE record_trigger(p_trigger IN VARCHAR2, p_table IN VARCHAR2) IS
      PRAGMA AUTONOMOUS_TRANSACTION;
   BEGIN
      EXECUTE IMMEDIATE 'MERGE INTO ' || c_meta_owner || '.epf_trigger_state s'
         || ' USING (SELECT :1 run_id, :2 trigger_owner, :3 trigger_name FROM dual) n'
         || ' ON (s.run_id = n.run_id AND s.trigger_owner = n.trigger_owner AND s.trigger_name = n.trigger_name)'
         || ' WHEN NOT MATCHED THEN INSERT (run_id, trigger_owner, trigger_name, table_name)'
         || ' VALUES (:4, :5, :6, :7)'
         USING g_run_id, c_epf_owner, p_trigger, g_run_id, c_epf_owner, p_trigger, p_table;
      COMMIT;
   END record_trigger;

   -- Disables the enabled UPDATE triggers on the owner's tables (the application's
   -- audit and history triggers must not fire on anonymized rows), each one recorded
   -- before it is disabled. A trigger the run found disabled stays as it was.
   PROCEDURE triggers_off IS
      v_done  PLS_INTEGER := 0;
      v_start PLS_INTEGER := DBMS_UTILITY.GET_TIME;
   BEGIN
      FOR t IN (SELECT trigger_name, table_name
                  FROM all_triggers
                 WHERE owner = c_epf_owner
                   AND table_owner = c_epf_owner
                   AND base_object_type = 'TABLE'
                   AND status = 'ENABLED'
                   AND triggering_event LIKE '%UPDATE%'
                 ORDER BY table_name, trigger_name) LOOP
         record_trigger(t.trigger_name, t.table_name);
         EXECUTE IMMEDIATE 'ALTER TRIGGER "' || c_epf_owner || '"."' || t.trigger_name || '" DISABLE';
         v_done := v_done + 1;
      END LOOP;
      log_step('TRIGGERS', 'DISABLE', NULL, 'OK', v_done, NULL, (DBMS_UTILITY.GET_TIME - v_start) * 10);
   END triggers_off;

   PROCEDURE enable_triggers(p_run_id IN NUMBER, p_enabled OUT NUMBER, p_failed OUT NUMBER) IS
      TYPE t_names IS TABLE OF VARCHAR2(128);
      v_names t_names;
   BEGIN
      p_enabled := 0;
      p_failed := 0;
      EXECUTE IMMEDIATE 'SELECT trigger_name FROM ' || c_meta_owner || '.epf_trigger_state'
                     || ' WHERE run_id = :1 AND trigger_owner = :2 AND enabled_at IS NULL'
                     || ' ORDER BY table_name, trigger_name'
         BULK COLLECT INTO v_names USING p_run_id, c_epf_owner;
      FOR i IN 1 .. v_names.COUNT LOOP
         BEGIN
            EXECUTE IMMEDIATE 'ALTER TRIGGER "' || c_epf_owner || '"."' || v_names(i) || '" ENABLE';
            EXECUTE IMMEDIATE 'UPDATE ' || c_meta_owner || '.epf_trigger_state SET enabled_at = SYSTIMESTAMP'
                           || ' WHERE run_id = :1 AND trigger_owner = :2 AND trigger_name = :3'
               USING p_run_id, c_epf_owner, v_names(i);
            COMMIT;
            p_enabled := p_enabled + 1;
         EXCEPTION
            WHEN OTHERS THEN
               p_failed := p_failed + 1;   -- dropped since, or locked: it stays recorded
         END;
      END LOOP;
   END enable_triggers;

   -- The tables of a part in the loaded inventory that are on this database, and their rows.
   PROCEDURE slice_scope(p_key IN VARCHAR2, p_tables OUT NUMBER, p_rows OUT NUMBER) IS
   BEGIN
      EXECUTE IMMEDIATE 'SELECT COUNT(*), NVL(SUM(t.num_rows), 0) FROM all_tables t'
         || ' WHERE t.owner = :1 AND t.table_name IN (SELECT UPPER(i.table_name) FROM '
         || c_meta_owner || '.epf_item i WHERE ' || slice_items(p_key) || ')'
         INTO p_tables, p_rows USING c_epf_owner;
   END slice_scope;

   -- One part: its rehearsal (p_apply FALSE) or its apply. A part an earlier run
   -- completed on this database is skipped (SLICE ... SKIPPED), by a dry run too:
   -- its values are replacements already, which a rehearsal would take for
   -- originals. The SLICE rows mark where the part begins and how it ends, for
   -- the live view and the report.
   PROCEDURE run_slice(p_key IN VARCHAR2, p_apply IN BOOLEAN) IS
      v_done   NUMBER;
      v_tables NUMBER;
      v_rows   NUMBER;
      v_start  PLS_INTEGER;
      v_code   NUMBER;
      v_error  VARCHAR2(4000);
   BEGIN
      v_done := slice_done_in(p_key, g_mask);
      IF v_done IS NOT NULL THEN
         log_step('SLICE', p_key, NULL, 'SKIPPED', 0, 'Done by run E-' || LPAD(v_done, 6, '0'));
         RETURN;
      END IF;
      slice_scope(p_key, v_tables, v_rows);
      log_step('SLICE', p_key, NULL, 'BEGIN', v_tables, slice_tag(p_key));
      set_progress(p_key, CASE WHEN p_apply THEN 'anonymizing' ELSE 'counting' END, v_tables, v_rows);
      v_start := DBMS_UTILITY.GET_TIME;
      BEGIN
         IF slice_masked(p_key) THEN
            EXECUTE IMMEDIATE slice_call(p_key, p_apply) USING g_run_id, g_mask;
         ELSE
            EXECUTE IMMEDIATE slice_call(p_key, p_apply) USING g_run_id;
         END IF;
      EXCEPTION
         WHEN OTHERS THEN
            v_code := SQLCODE;
            v_error := SQLERRM;
            -- An application error of a part is its refusal (nothing of it was changed);
            -- any other error is a failure, said with where it came from.
            log_step('SLICE', p_key, NULL,
                     CASE WHEN v_code BETWEEN -20999 AND -20000 THEN 'BLOCK' ELSE 'ERROR' END, NULL,
                     REGEXP_REPLACE(v_error, '^ORA-[0-9]+: ', '')
                     || CASE WHEN v_code NOT BETWEEN -20999 AND -20000
                             THEN ' (' || REPLACE(RTRIM(REGEXP_REPLACE(DBMS_UTILITY.FORMAT_ERROR_BACKTRACE,
                                                                       'ORA-06512: at ', ''), CHR(10)),
                                                  CHR(10), '; ') || ')' END,
                     (DBMS_UTILITY.GET_TIME - v_start) * 10);
            RAISE;
      END;
      log_step('SLICE', p_key, NULL, 'DONE', v_tables, NULL, (DBMS_UTILITY.GET_TIME - v_start) * 10);
   END run_slice;

   PROCEDURE count_slices IS
      v_key     VARCHAR2(30);
      v_refused VARCHAR2(400);
      v_failed  VARCHAR2(400);
      v_first   VARCHAR2(4000);
   BEGIN
      IF g_run_id IS NULL OR g_mode <> 'DRYRUN' OR NOT g_preflight_done THEN
         RAISE_APPLICATION_ERROR(-20853, 'A DRYRUN run with a passing preflight is required before the count.');
      END IF;
      IF g_mask IS NULL THEN
         RAISE_APPLICATION_ERROR(-20854, 'Give the bank-details answer (set_mask) before the count.');
      END IF;
      FOR i IN 1 .. REGEXP_COUNT(c_parts, '[^ ]+') LOOP
         v_key := REGEXP_SUBSTR(c_parts, '[^ ]+', 1, i);
         check_stop;
         BEGIN
            run_slice(v_key, FALSE);
         EXCEPTION
            WHEN OTHERS THEN
               IF SQLCODE BETWEEN -20999 AND -20000 THEN
                  v_refused := v_refused || ', ' || v_key;
               ELSE
                  v_failed := v_failed || ', ' || v_key;
               END IF;
               v_first := NVL(v_first, v_key || ': ' || REGEXP_REPLACE(SQLERRM, '^ORA-[0-9]+: ', ''));
         END;
         -- Whatever a rehearsal did in this session (a sample emptied, a map built) is undone:
         -- the run's own rows are written in autonomous transactions.
         ROLLBACK;
      END LOOP;
      IF v_failed IS NOT NULL THEN
         RAISE_APPLICATION_ERROR(-20852,
            'The count of ' || SUBSTR(v_failed, 3) || ' failed'
            || CASE WHEN v_refused IS NOT NULL THEN ', and ' || SUBSTR(v_refused, 3) || ' would refuse' END
            || '. ' || SUBSTR(v_first, 1, 1500));
      ELSIF v_refused IS NOT NULL THEN
         RAISE_APPLICATION_ERROR(-20852,
            'A run would refuse at ' || SUBSTR(v_refused, 3) || '. ' || SUBSTR(v_first, 1, 1500));
      END IF;
   END count_slices;

   PROCEDURE apply_slices IS
      v_key     VARCHAR2(30);
      v_todo    PLS_INTEGER;
      v_enabled NUMBER;
      v_failed  NUMBER;
      v_start   PLS_INTEGER;
   BEGIN
      IF g_run_id IS NULL OR g_mode <> 'EXECUTE' OR NOT g_preflight_done THEN
         RAISE_APPLICATION_ERROR(-20853, 'An EXECUTE run with a passing preflight is required before the apply.');
      END IF;
      IF g_mask IS NULL THEN
         RAISE_APPLICATION_ERROR(-20854, 'Give the bank-details answer (set_mask) before the apply.');
      END IF;
      -- Every part done by earlier runs: each one is said skipped, and the triggers stay as they are.
      v_todo := 0;
      FOR i IN 1 .. REGEXP_COUNT(c_parts, '[^ ]+') LOOP
         IF slice_done_in(REGEXP_SUBSTR(c_parts, '[^ ]+', 1, i), g_mask) IS NULL THEN
            v_todo := v_todo + 1;
         END IF;
      END LOOP;
      IF v_todo = 0 THEN
         FOR i IN 1 .. REGEXP_COUNT(c_parts, '[^ ]+') LOOP
            run_slice(REGEXP_SUBSTR(c_parts, '[^ ]+', 1, i), TRUE);
         END LOOP;
         RETURN;
      END IF;
      BEGIN
         triggers_off;
         FOR i IN 1 .. REGEXP_COUNT(c_parts, '[^ ]+') LOOP
            v_key := REGEXP_SUBSTR(c_parts, '[^ ]+', 1, i);
            check_stop;
            run_slice(v_key, TRUE);
         END LOOP;
      EXCEPTION
         WHEN OTHERS THEN
            -- Every way out enables the triggers again, a stop and a failure included.
            v_start := DBMS_UTILITY.GET_TIME;
            enable_triggers(g_run_id, v_enabled, v_failed);
            log_step('TRIGGERS', 'ENABLE', NULL, CASE WHEN v_failed = 0 THEN 'OK' ELSE 'ERROR' END, v_enabled,
                     CASE WHEN v_failed > 0 THEN v_failed || ' could not be enabled again: see anon_meta.epf_trigger_state' END,
                     (DBMS_UTILITY.GET_TIME - v_start) * 10);
            RAISE;
      END;
      v_start := DBMS_UTILITY.GET_TIME;
      enable_triggers(g_run_id, v_enabled, v_failed);
      log_step('TRIGGERS', 'ENABLE', NULL, CASE WHEN v_failed = 0 THEN 'OK' ELSE 'ERROR' END, v_enabled,
               CASE WHEN v_failed > 0 THEN v_failed || ' could not be enabled again: see anon_meta.epf_trigger_state' END,
               (DBMS_UTILITY.GET_TIME - v_start) * 10);
      IF v_failed > 0 THEN
         RAISE_APPLICATION_ERROR(-20855,
            v_failed || ' trigger(s) of ' || c_epf_owner || ' could not be enabled again; '
            || 'anon_meta.epf_trigger_state lists them (enabled_at empty).');
      END IF;
   END apply_slices;
END epf_anon_engine;
/

SHOW ERRORS PACKAGE BODY &epf_owner..epf_anon_engine

DECLARE
   c_epf_owner CONSTANT VARCHAR2(128) := UPPER('&epf_owner');
   v_invalid   PLS_INTEGER;
   v_errors    VARCHAR2(2000);
BEGIN
   SELECT COUNT(*)
     INTO v_invalid
     FROM dba_objects
    WHERE owner = c_epf_owner
      AND object_name = 'EPF_ANON_ENGINE'
      AND object_type IN ('PACKAGE', 'PACKAGE BODY')
      AND status <> 'VALID';
   IF v_invalid > 0 THEN
      SELECT LISTAGG(type || ' line ' || line || ': ' || text, CHR(10))
             WITHIN GROUP (ORDER BY type, sequence)
        INTO v_errors
        FROM dba_errors
       WHERE owner = c_epf_owner
         AND name = 'EPF_ANON_ENGINE';
      RAISE_APPLICATION_ERROR(-20823,
         'EPF_ANON_ENGINE did not compile: ' || SUBSTR(v_errors, 1, 1800));
   END IF;
   DBMS_OUTPUT.PUT_LINE('EPF_ANON_ENGINE is VALID in ' || c_epf_owner || '.');
END;
/
