-- ============================================================================
-- EPF v4 engine: the run of the nine parts
-- ============================================================================
-- Installs EPF_ANON_ENGINE in the OPPAYMENTS schema: a run (EXECUTE) or a dry
-- run (DRYRUN) of the nine parts in order - A3 CODES BIC REFS KEYVALUE NULLOUT
-- LABELS TEXT CONFIG - after the checks of the run. A part commits once done,
-- a big table batch by batch (0.9.1, run_batched); a part an earlier run
-- completed on this database is skipped, and one it stopped or failed in goes
-- on after its last batch, so a run resumes where it ended. epf/sql/run/*.sql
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
   c_version CONSTANT VARCHAR2(20) := '0.9.4';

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
   -- DRYRUN or EXECUTE run of the nine parts, in order. A part commits once done (a
   -- big table batch by batch, 0.9.1); a part an earlier run completed on this
   -- database is skipped, so a run that failed or was stopped resumes where it ended.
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
   -- What a run does with the part (0.9.4): TODO, not done yet; AGAIN, done, and done
   -- again (one that can run again, whose inventory rows changed since); DONE, skipped.
   FUNCTION slice_state(p_key IN VARCHAR2, p_mask IN VARCHAR2) RETURN VARCHAR2;
   -- A dry run: each part's rehearsal (read-only); a part that would refuse is listed, and
   -- the others are still counted.
   PROCEDURE count_slices;
   -- A run: the UPDATE triggers of the owner's tables disabled (recorded first), each part
   -- not done yet applied and committed, the triggers enabled again on every way out.
   PROCEDURE apply_slices;
   -- Asked from another session: the run stops after the batch, or the part, it
   -- works on (-20850).
   PROCEDURE request_stop(p_run_id IN NUMBER);
   -- Enables again the triggers the run disabled and did not enable yet: from the run
   -- itself, or from run/recover.sql once its session is lost.
   PROCEDURE enable_triggers(p_run_id IN NUMBER, p_enabled OUT NUMBER, p_failed OUT NUMBER);

   -- 0.9.1, batches (see the body): a statement over a big table is committed
   -- batch by batch, and a run that stopped or failed during a part goes on
   -- after the last batch it committed.
   -- BATCH_SIZE (AUTO or blank: sized as they go; else the rows a batch reads)
   -- and BATCH_MIN_ROWS (smaller tables take one statement), before the apply.
   PROCEDURE set_batches(p_size IN VARCHAR2 DEFAULT NULL, p_min_rows IN VARCHAR2 DEFAULT NULL);
   -- A part begins: its tables (a list, OWNER.TABLE or a table of OPPAYMENTS)
   -- locked IN EXCLUSIVE MODE, now and again after every batch commits.
   -- p_part is the first word of its keys (NULLOUT for NULLOUT|...).
   PROCEDURE hold(p_part IN VARCHAR2, p_tables IN VARCHAR2);
   -- An earlier run committed batches of the part held and did not complete
   -- it: its hashes are refreshed even where this run changes no row.
   FUNCTION resumed RETURN BOOLEAN;
   -- Where statement p_key is: PART (an earlier run stopped during it), DONE,
   -- or NULL (not begun).
   FUNCTION batch_state(p_key IN VARCHAR2) RETURN VARCHAR2;
   -- Runs p_sql over the table p_table of OPPAYMENTS, in one statement or in
   -- batches, and returns the rows it changed. In p_sql, {RANGE:t} becomes
   -- " AND t.ROWID BETWEEN :lo AND :hi" for a batch and nothing otherwise (once
   -- or twice: a MERGE has it in its source and in its ON), {ROWID:t} the hint
   -- ROWID(t) for a batch. p_key names the statement (PART|...); p_object is
   -- what the screen shows. p_exact: the statement cannot tell a changed row
   -- from an original, so an earlier run's batches of another statement refuse.
   FUNCTION run_batched(p_key IN VARCHAR2, p_table IN VARCHAR2, p_object IN VARCHAR2,
                        p_sql IN VARCHAR2, p_exact IN BOOLEAN DEFAULT FALSE) RETURN NUMBER;
   -- The hashes of a part, by pages of primary keys: where its loop p_key goes
   -- on from (NULL: the first key; a key; 1E125: none left), then each page
   -- done (committed when its table has BATCH_MIN_ROWS rows or more, or the
   -- part has committed batches), then the end of the loop. page_start
   -- instead of page_from: a loop that always begins at the first key.
   FUNCTION page_from(p_key IN VARCHAR2, p_table IN VARCHAR2) RETURN NUMBER;
   PROCEDURE page_start(p_table IN VARCHAR2);
   PROCEDURE page_done(p_key IN VARCHAR2, p_object IN VARCHAR2, p_last IN NUMBER,
                       p_read IN NUMBER, p_changed IN NUMBER);
   PROCEDURE page_end(p_key IN VARCHAR2);
   -- Rows a part changed outside run_batched (CONFIG): kept once a page or a
   -- batch commits, like the rows of its statements.
   PROCEDURE part_rows(p_rows IN NUMBER);
   -- A part completes: its places deleted, in the transaction it commits last.
   PROCEDURE part_done(p_part IN VARCHAR2);
   -- The message of a part that failed or stopped: undone, or its batches kept.
   FUNCTION part_note(p_error IN VARCHAR2) RETURN VARCHAR2;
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

   -- A stop request (request_stop), read between two parts and between two batches.
   c_stopped        CONSTANT PLS_INTEGER := -20850;
   c_parts          CONSTANT VARCHAR2(100) := 'A3 CODES BIC REFS KEYVALUE NULLOUT LABELS TEXT CONFIG';

   -- Batches (set_batches, run_batched), sized as OP sizes its own:
   --   g_batch_size      BATCH_SIZE: rows a batch reads; 0 = sized as they go
   --   g_batch_min_rows  BATCH_MIN_ROWS: smaller tables take one statement
   --   g_budget_*        what one batch may cost (read_budgets)
   g_batch_size     NUMBER := 0;
   g_batch_min_rows NUMBER := 100000;
   g_budget_undo    NUMBER;
   g_budget_redo    NUMBER;
   g_block_size     NUMBER;
   g_budget_text    VARCHAR2(400);
   -- Seconds a batch may take, so that the screen moves and a stop is soon.
   c_budget_seconds CONSTANT NUMBER := 60;
   -- The first batch of a table is at most this many blocks; none is fewer
   -- than the least.
   c_first_blocks   CONSTANT PLS_INTEGER := 1024;
   c_least_blocks   CONSTANT PLS_INTEGER := 8;
   -- Before a batch has measured them: the undo of one changed row, and the
   -- rows of a block of a table without statistics.
   c_undo_per_row   CONSTANT NUMBER := 1000;
   c_rows_per_block CONSTANT NUMBER := 200;
   -- The rows of a page of a hash (page_done).
   c_page           CONSTANT PLS_INTEGER := 500;
   -- The most undo one changed row has taken so far in this run.
   g_undo_per_row   NUMBER;
   -- The extents of the table batched last (read_extents), in rowid order.
   TYPE t_extent  IS RECORD (obj NUMBER, fno NUMBER, block NUMBER, blocks NUMBER);
   TYPE t_extents IS TABLE OF t_extent INDEX BY PLS_INTEGER;
   g_ext_table      VARCHAR2(128);
   g_ext            t_extents;
   g_ext_blocks     NUMBER;
   g_ext_refused    VARCHAR2(400);
   -- The part at work: the tables it holds (hold), the batches and pages it
   -- has committed, the rows its statements changed in this run; the pages of
   -- the hash at work and the rows of its table.
   g_hold           VARCHAR2(4000);
   g_part_resumed   BOOLEAN := FALSE;
   g_part_commits   PLS_INTEGER := 0;
   g_part_changed   NUMBER := 0;
   -- Rows of the part's statements not committed yet, and those its commits
   -- kept: what a part that stopped or failed changed (its SLICE row).
   g_part_pending   NUMBER := 0;
   g_part_kept      NUMBER := 0;
   -- The pages of the hash at work that were committed (shown as batches),
   -- and the rows of its table.
   g_page_no        PLS_INTEGER := 0;
   g_page_total     NUMBER;
   -- The parts of this pass that were not skipped: the settings and hashes, made
   -- last, are done again after any of them.
   g_parts_run      PLS_INTEGER := 0;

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
                   CASE WHEN v_count > 0 THEN 'After the run, report.html gives for each one a query that lists its values and'
                                              || ' the lines of the site inventory that decide them.' END);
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

      -- Party and account codes (0.9.3): a code OP knows but did not translate in its column
      -- (one OP kept, one of the other domain, a bank identifier), or a value over 80 bytes,
      -- would stop the codes part after the account numbers changed - found here, before any
      -- change, unless the part is done already. The count gives the codes OP's map never had
      -- a replacement of EPF's own, rolled back here: the step log notes them (WARN).
      IF v_one_run AND slice_state('CODES', g_mask) <> 'DONE' THEN
         set_progress('PLAN', 'looking for party and account codes with no translation');
         BEGIN
            EXECUTE IMMEDIATE 'BEGIN :n := ' || c_epf_owner || '.epf_e2b_codes.check_codes(:r); END;'
               USING OUT v_count, IN g_run_id;
            IF v_count > 0 THEN
               EXECUTE IMMEDIATE
                  'SELECT SUBSTR(LISTAGG(c || '' ('' || n || CASE WHEN n = ''1'' THEN '' row)'' ELSE '' rows)'' END, ''; '''
               || '       ON OVERFLOW TRUNCATE) WITHIN GROUP (ORDER BY step_id), 1, 900)'
               || '  FROM (SELECT step_id, REGEXP_SUBSTR(object_name, ''^[^ ]+'') c,'
               || '               REGEXP_SUBSTR(message, ''untranslatable=([0-9]+)'', 1, 1, NULL, 1) n'
               || '          FROM ' || c_meta_owner || '.epf_step_log'
               || '         WHERE run_id = :1 AND phase = ''COUNT'' AND status = ''BLOCK'')'
                  INTO v_list USING g_run_id;
            END IF;
            add_check(22, 'CODES_TRANSLATABLE', 'Party and account codes translatable', 'REQUIRED',
                      CASE WHEN v_count = 0 THEN 'MET' ELSE 'NOT_MET' END,
                      CASE WHEN v_count = 0 THEN 'ok' ELSE 'NOT MET' END,
                      CASE WHEN v_count = 0 THEN 'every party and account code has a translation: OP''s, or one of EPF''s own for a code OP never had'
                           ELSE v_count || ' column(s) hold codes the run cannot translate: ' || v_list END,
                      CASE WHEN v_count > 0 THEN 'The codes part would stop on them: the run cannot start.' END,
                      CASE WHEN v_count > 0 THEN 'Run tests/manual/epf_untranslated_codes.sql (read-only): it says what OP knows of each value.' END);
         EXCEPTION
            WHEN OTHERS THEN
               IF SQLCODE IN (-20850, -28, -1012, -1013, -1089, -3113, -3114, -3135) THEN
                  RAISE;
               END IF;
               add_check(22, 'CODES_TRANSLATABLE', 'Party and account codes translatable', 'REQUIRED',
                         'NOT_MET', 'NOT MET', 'the codes could not be counted: ' || SUBSTR(SQLERRM, 1, 300),
                         'The codes part would stop: the run cannot start.',
                         'Read the error; the codes part (50_install_e2b_codes.sql) says what it refuses.');
         END;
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

   -- The parts that can be done again over their own result (0.9.4): each changes
   -- only a value still to change - a code with no replacement yet, free text not
   -- emptied yet, a hash that is not right - so a second pass changes only what
   -- the first one left: the values of an inventory row added since, say. The
   -- others are done once on a copy.
   FUNCTION slice_twice(p_key IN VARCHAR2) RETURN BOOLEAN IS
   BEGIN
      RETURN p_key IN ('CODES', 'NULLOUT', 'CONFIG');
   END slice_twice;

   -- A part, in words, for the notes of a run.
   FUNCTION slice_words(p_key IN VARCHAR2) RETURN VARCHAR2 IS
   BEGIN
      RETURN CASE p_key
                WHEN 'A3'       THEN 'account numbers'
                WHEN 'CODES'    THEN 'party and account codes'
                WHEN 'BIC'      THEN 'bank identifiers'
                WHEN 'REFS'     THEN 'references'
                WHEN 'KEYVALUE' THEN 'key/value fields'
                WHEN 'NULLOUT'  THEN 'free text'
                WHEN 'LABELS'   THEN 'labels'
                WHEN 'TEXT'     THEN 'codes in text and users'
                WHEN 'CONFIG'   THEN 'settings and hashes'
             END;
   END slice_words;

   -- The inventory rows of a part as one value: how many, and the sum of a hash of
   -- each one's table, column, rule, category and column options (the [...] of its
   -- notes, not their words).
   FUNCTION slice_rows(p_key IN VARCHAR2) RETURN VARCHAR2 IS
      v_n NUMBER;
      v_h NUMBER;
   BEGIN
      EXECUTE IMMEDIATE 'SELECT COUNT(*), NVL(SUM(ORA_HASH(UPPER(table_name) || ''|'' || UPPER(column_name)'
         || ' || ''|'' || UPPER(rule) || ''|'' || UPPER(category) || ''|'' || LOWER(REGEXP_REPLACE('
         || ' REGEXP_REPLACE(NVL(notes, '' ''), ''(\[[^]]*\])|[^[]+|\['', ''\1''), ''[[:space:]]+'', '' '')))), 0)'
         || '  FROM ' || c_meta_owner || '.epf_item WHERE ' || slice_items(p_key)
         INTO v_n, v_h;
      RETURN v_n || ':' || v_h;
   END slice_rows;

   -- The inventory rows a run recorded for a part it did (NULL: none - a run of a
   -- version before 0.9.4, or a session lost before it recorded them).
   FUNCTION slice_rows_in(p_key IN VARCHAR2, p_run IN NUMBER) RETURN VARCHAR2 IS
      v_key VARCHAR2(100);
   BEGIN
      EXECUTE IMMEDIATE 'SELECT MAX(rows_key) FROM ' || c_meta_owner || '.epf_part_rows'
                     || ' WHERE run_id = :1 AND part = :2'
         INTO v_key USING p_run, p_key;
      RETURN v_key;
   EXCEPTION
      WHEN OTHERS THEN
         IF SQLCODE = -942 THEN
            RETURN NULL;   -- an ANON_META of before 0.9.4
         END IF;
         RAISE;
   END slice_rows_in;

   -- The inventory rows of a part, once a run has done it.
   PROCEDURE note_rows(p_key IN VARCHAR2) IS
      PRAGMA AUTONOMOUS_TRANSACTION;
   BEGIN
      EXECUTE IMMEDIATE 'INSERT INTO ' || c_meta_owner || '.epf_part_rows (run_id, part, rows_key)'
                     || ' VALUES (:1, :2, :3)'
         USING g_run_id, p_key, slice_rows(p_key);
      COMMIT;
   EXCEPTION
      WHEN DUP_VAL_ON_INDEX THEN
         ROLLBACK;
   END note_rows;

   -- Why a part an earlier run did (p_done) is done again, in a note for the run;
   -- NULL when it is skipped. p_others: a part before it is done in this pass, after
   -- which the settings and hashes, made last, are done again.
   FUNCTION slice_again(p_key IN VARCHAR2, p_done IN NUMBER, p_others IN BOOLEAN) RETURN VARCHAR2 IS
      v_was VARCHAR2(100);
      v_run VARCHAR2(10) := 'E-' || LPAD(p_done, 6, '0');
   BEGIN
      IF NOT slice_twice(p_key) THEN
         RETURN NULL;
      END IF;
      v_was := slice_rows_in(p_key, p_done);
      IF v_was IS NULL THEN
         RETURN 'The part of the ' || slice_words(p_key) || ' is done again: run ' || v_run
             || ', of a version before 0.9.4, did not record its inventory rows. What that run changed'
             || ' is not changed again.';
      ELSIF v_was <> slice_rows(p_key) THEN
         RETURN 'The part of the ' || slice_words(p_key) || ' is done again: its inventory rows changed since run '
             || v_run || ' did it. What that run changed is not changed again.';
      ELSIF p_key = 'CONFIG' AND p_others THEN
         RETURN 'The settings and hashes are done again, after a part done in this run: the hashes are made last.';
      END IF;
      RETURN NULL;
   END slice_again;

   FUNCTION slice_state(p_key IN VARCHAR2, p_mask IN VARCHAR2) RETURN VARCHAR2 IS
      v_done   NUMBER := slice_done_in(p_key, p_mask);
      v_others BOOLEAN := FALSE;
   BEGIN
      IF v_done IS NULL THEN
         RETURN 'TODO';
      END IF;
      -- The settings and hashes are the last part: after any other one done in the run.
      IF p_key = 'CONFIG' THEN
         FOR i IN 1 .. REGEXP_COUNT(c_parts, '[^ ]+') - 1 LOOP
            IF slice_state(REGEXP_SUBSTR(c_parts, '[^ ]+', 1, i), p_mask) <> 'DONE' THEN
               v_others := TRUE;
            END IF;
         END LOOP;
      END IF;
      RETURN CASE WHEN slice_again(p_key, v_done, v_others) IS NOT NULL THEN 'AGAIN' ELSE 'DONE' END;
   END slice_state;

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
   -- between two parts here, and between two batches of a part (stop_between):
   -- what a part's batches committed stays, and the next run goes on after them.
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

   -- =========================================================================
   -- 0.9.1: batches
   -- =========================================================================
   -- A statement over a big table of OPPAYMENTS runs in batches of rowid ranges,
   -- each one committed: the undo holds one batch at a time, never the whole
   -- table. (One UPDATE of a table of 110 million rows filled the undo
   -- tablespace of a large copy, failed, and took hours to roll back.) The
   -- batches are sized as OP sizes its own (op/sql/30_install_engine.sql),
   -- from what the batch before cost - its undo, its redo and its time -
   -- against three budgets read once per run (read_budgets): a quarter of the
   -- undo tablespace, with every row of the range counted as changing; half
   -- the smallest online log; 60 seconds. The first batch of a table is at most
   -- 1,024 blocks, each next one at most four times the one before. BATCH_SIZE
   -- fixes the rows a batch reads instead (the undo budget still caps it). A
   -- batch the undo tablespace cannot hold after all (ORA-30036) is undone by
   -- Oracle and done again a quarter as big. A table of fewer rows than
   -- BATCH_MIN_ROWS, and one whose extents cannot be read, takes one
   -- statement, in the part's own transaction.
   --
   -- With each batch, in its transaction, the statement's place is written to
   -- anon_meta.epf_batch: a run that stops or fails during a part keeps what
   -- its batches committed (with what the part did before them), and the next
   -- run goes on after the last one - never over those rows a second time,
   -- which a scrambled number or a remittance text could not tell from an
   -- original. The hashes of a part are recomputed by pages of primary keys
   -- the same way (page_from, page_done, page_end). The part's tables are
   -- locked again after each commit (hold), a stop asked for is read between
   -- two batches, and the part deletes its places in the transaction that
   -- completes it (part_done).

   FUNCTION fmt(p_n IN NUMBER) RETURN VARCHAR2 IS
   BEGIN
      RETURN TO_CHAR(p_n, 'FM999,999,999,999,990');
   END fmt;

   -- 1.5 GB, 512 MB: a size in words.
   FUNCTION size_text(p_bytes IN NUMBER) RETURN VARCHAR2 IS
   BEGIN
      IF p_bytes IS NULL THEN
         RETURN 'unknown';
      ELSIF p_bytes >= 1073741824 THEN
         RETURN TO_CHAR(ROUND(p_bytes / 1073741824, 1), 'FM999,990.0') || ' GB';
      END IF;
      RETURN TO_CHAR(ROUND(p_bytes / 1048576), 'FM999,990') || ' MB';
   END size_text;

   -- What one batch may cost (see above), read once per run. A figure the
   -- session cannot read - no grant, or an undo tablespace the container
   -- shares - takes a default: 512 MB of undo, 128 MB of redo, 8 KB blocks.
   PROCEDURE read_budgets IS
      v_block   VARCHAR2(100);
      v_undo_ts VARCHAR2(128);
      v_undo    NUMBER;
      v_log     NUMBER;
   BEGIN
      IF g_block_size IS NOT NULL THEN
         RETURN;
      END IF;
      BEGIN
         EXECUTE IMMEDIATE
            'SELECT MAX(CASE WHEN name = ''db_block_size'' THEN value END),'
         || '       MAX(CASE WHEN name = ''undo_tablespace'' THEN value END)'
         || '  FROM v$parameter WHERE name IN (''db_block_size'', ''undo_tablespace'')'
            INTO v_block, v_undo_ts;
         EXECUTE IMMEDIATE
            'SELECT SUM(CASE WHEN autoextensible = ''YES'' THEN GREATEST(maxbytes, bytes) ELSE bytes END)'
         || '  FROM dba_data_files WHERE tablespace_name = :t'
            INTO v_undo USING v_undo_ts;
      EXCEPTION
         WHEN OTHERS THEN
            NULL;
      END;
      BEGIN
         EXECUTE IMMEDIATE 'SELECT MIN(bytes) FROM v$log' INTO v_log;
      EXCEPTION
         WHEN OTHERS THEN
            NULL;
      END;
      g_block_size  := NVL(TO_NUMBER(v_block), 8192);
      g_budget_undo := NVL(NULLIF(v_undo, 0) / 4, 512 * 1048576);
      g_budget_redo := NVL(NULLIF(v_log, 0) / 2, 128 * 1048576);
      g_budget_text := 'undo ' || size_text(g_budget_undo)
                    || CASE WHEN v_undo > 0 THEN ' (a quarter of ' || v_undo_ts || ', ' || size_text(v_undo) || ')'
                            ELSE ' (the undo tablespace could not be read)' END
                    || ', redo ' || size_text(g_budget_redo)
                    || CASE WHEN v_log > 0 THEN ' (half a ' || size_text(v_log) || ' online log)'
                            ELSE ' (the online logs could not be read)' END
                    || ', ' || c_budget_seconds || ' s';
   END read_budgets;

   -- The rowid of row p_row of block p_block of file p_fno (relative) of the
   -- object p_obj (data object id). A bigfile tablespace has one file, number
   -- 1024 in dba_extents, and 32-bit block numbers: the file bits of its
   -- rowids are the top bits of the block number.
   FUNCTION rowid_at(p_obj IN NUMBER, p_fno IN NUMBER, p_block IN NUMBER, p_row IN NUMBER) RETURN ROWID IS
   BEGIN
      IF p_fno = 1024 THEN
         RETURN DBMS_ROWID.ROWID_CREATE(1, p_obj, TRUNC(p_block / 4194304), MOD(p_block, 4194304), p_row);
      END IF;
      RETURN DBMS_ROWID.ROWID_CREATE(1, p_obj, p_fno, p_block, p_row);
   END rowid_at;

   -- The undo the run's open transaction holds, in bytes; NULL when the
   -- session cannot read it.
   FUNCTION undo_held RETURN NUMBER IS
      v NUMBER;
   BEGIN
      EXECUTE IMMEDIATE
         'SELECT NVL(MAX(t.used_ublk), 0) FROM v$transaction t JOIN v$session s ON s.taddr = t.addr'
      || ' WHERE s.sid = TO_NUMBER(SYS_CONTEXT(''USERENV'', ''SID''))'
         INTO v;
      RETURN v * g_block_size;
   EXCEPTION
      WHEN OTHERS THEN
         RETURN NULL;
   END undo_held;

   -- The redo the run's session has written so far, in bytes; NULL when the
   -- session cannot read it.
   FUNCTION redo_written RETURN NUMBER IS
      v NUMBER;
   BEGIN
      EXECUTE IMMEDIATE
         'SELECT MAX(m.value) FROM v$mystat m JOIN v$statname n ON n.statistic# = m.statistic#'
      || ' WHERE n.name = ''redo size'''
         INTO v;
      RETURN v;
   EXCEPTION
      WHEN OTHERS THEN
         RETURN NULL;
   END redo_written;

   -- The extents of a table of OPPAYMENTS in rowid order - by object (a
   -- partition is one), file and block - into g_ext; none for an
   -- index-organized table or a cluster. Kept for the next statement over the
   -- same table: an extent added since holds no row that begins there.
   PROCEDURE read_extents(p_table IN VARCHAR2) IS
      TYPE t_nums IS TABLE OF NUMBER;
      v_obj    t_nums;
      v_fno    t_nums;
      v_block  t_nums;
      v_blocks t_nums;
   BEGIN
      IF g_ext_table = UPPER(p_table) THEN
         RETURN;
      END IF;
      g_ext.DELETE;
      g_ext_blocks := 0;
      g_ext_table  := UPPER(p_table);
      BEGIN
         EXECUTE IMMEDIATE
            'SELECT o.data_object_id, e.relative_fno, e.block_id, e.blocks'
         || '  FROM dba_extents e'
         || '  JOIN dba_objects o ON o.owner = e.owner AND o.object_name = e.segment_name'
         || '   AND o.object_type = e.segment_type'
         || '   AND NVL(o.subobject_name, ''-'') = NVL(e.partition_name, ''-'')'
         || ' WHERE e.owner = :o AND e.segment_name = :t'
         || '   AND e.segment_type IN (''TABLE'', ''TABLE PARTITION'', ''TABLE SUBPARTITION'')'
         || ' ORDER BY o.data_object_id, e.relative_fno, e.block_id'
            BULK COLLECT INTO v_obj, v_fno, v_block, v_blocks
            USING c_epf_owner, UPPER(p_table);
      EXCEPTION
         WHEN OTHERS THEN
            -- dba_extents not readable (epf/sql/10_create_metadata_schema.sql
            -- gives it): one statement per table, as before - said once.
            IF g_ext_refused IS NULL THEN
               g_ext_refused := SUBSTR(SQLERRM, 1, 400);
               log_step('BATCHES', 'extents', NULL, 'WARN', NULL,
                        'big tables are changed in one statement each: dba_extents cannot be read: ' || g_ext_refused);
            END IF;
            RETURN;
      END;
      FOR i IN 1 .. v_obj.COUNT LOOP
         g_ext(i).obj    := v_obj(i);
         g_ext(i).fno    := v_fno(i);
         g_ext(i).block  := v_block(i);
         g_ext(i).blocks := v_blocks(i);
         g_ext_blocks    := g_ext_blocks + v_blocks(i);
      END LOOP;
   END read_extents;

   -- Where the batches of a statement are, for the live view (epf_progress):
   -- the batch, about how many the statement takes, the rows changed so far,
   -- the blocks (or rows of a hash) read so far of all, what it changes. The
   -- first batch (none read yet) sets when the batches began. Autonomous, as
   -- set_progress.
   PROCEDURE batch_progress(p_no IN NUMBER, p_about IN NUMBER, p_rows IN NUMBER,
                            p_done IN NUMBER, p_blocks IN NUMBER, p_object IN VARCHAR2) IS
      PRAGMA AUTONOMOUS_TRANSACTION;
   BEGIN
      IF g_run_id IS NULL THEN
         RETURN;
      END IF;
      EXECUTE IMMEDIATE 'UPDATE ' || c_meta_owner || '.epf_progress'
         || ' SET batch_no = :1, batch_about = :2, batch_rows = :3, batch_blocks = :4, batch_done = :5,'
         || ' batch_started = CASE WHEN :6 = 0 OR batch_started IS NULL THEN SYSTIMESTAMP ELSE batch_started END,'
         || ' batch_at = SYSTIMESTAMP, batch_object = :7'
         || ' WHERE run_id = :8'
         USING p_no, p_about, p_rows, p_blocks, p_done, p_done, SUBSTR(p_object, 1, 300), g_run_id;
      COMMIT;
   END batch_progress;

   -- The batches of a statement ended, before its row is logged: a second
   -- session never counts their rows twice, in the row and here.
   PROCEDURE batch_clear IS
      PRAGMA AUTONOMOUS_TRANSACTION;
   BEGIN
      IF g_run_id IS NULL THEN
         RETURN;
      END IF;
      EXECUTE IMMEDIATE 'UPDATE ' || c_meta_owner || '.epf_progress'
         || ' SET batch_no = NULL, batch_about = NULL, batch_rows = NULL, batch_blocks = NULL, batch_done = NULL,'
         || ' batch_started = NULL, batch_at = NULL, batch_object = NULL'
         || ' WHERE run_id = :1'
         USING g_run_id;
      COMMIT;
   END batch_clear;

   -- The tables of the part at work, locked again: a commit released them.
   PROCEDURE lock_held IS
      v_name VARCHAR2(300);
   BEGIN
      FOR i IN 1 .. NVL(REGEXP_COUNT(g_hold, '[^, ]+'), 0) LOOP
         v_name := UPPER(REGEXP_SUBSTR(g_hold, '[^, ]+', 1, i));
         EXECUTE IMMEDIATE 'LOCK TABLE ' || CASE WHEN INSTR(v_name, '.') = 0 THEN c_epf_owner || '.' END
                        || v_name || ' IN EXCLUSIVE MODE';
      END LOOP;
   END lock_held;

   PROCEDURE hold(p_part IN VARCHAR2, p_tables IN VARCHAR2) IS
      v_marks NUMBER;
   BEGIN
      g_hold         := p_tables;
      g_part_commits := 0;
      g_part_changed := 0;
      g_part_pending := 0;
      g_part_kept    := 0;
      lock_held;
      EXECUTE IMMEDIATE 'SELECT COUNT(*) FROM ' || c_meta_owner || '.epf_batch WHERE batch_key LIKE :1'
         INTO v_marks USING p_part || '|%';
      g_part_resumed := v_marks > 0;
   END hold;

   FUNCTION resumed RETURN BOOLEAN IS
   BEGIN
      RETURN g_part_resumed;
   END resumed;

   FUNCTION batch_state(p_key IN VARCHAR2) RETURN VARCHAR2 IS
      v_state VARCHAR2(10);
   BEGIN
      EXECUTE IMMEDIATE 'SELECT MAX(state) FROM ' || c_meta_owner || '.epf_batch WHERE batch_key = :1'
         INTO v_state USING p_key;
      RETURN v_state;
   END batch_state;

   -- Raises ORA-20850 between two batches once a stop was requested for this run.
   PROCEDURE stop_between(p_where IN VARCHAR2) IS
      v_requested VARCHAR2(1);
   BEGIN
      IF g_run_id IS NULL THEN
         RETURN;
      END IF;
      EXECUTE IMMEDIATE 'SELECT MAX(stop_requested) FROM ' || c_meta_owner || '.epf_run WHERE run_id = :1'
         INTO v_requested USING g_run_id;
      IF v_requested = 'Y' THEN
         RAISE_APPLICATION_ERROR(c_stopped,
            'Stopped on request in ' || p_where || '. What its batches changed is committed; a new run finishes the part.');
      END IF;
   END stop_between;

   -- The place of statement p_key, in the transaction of the work it records:
   -- PART with the last block (or key) done, or DONE.
   PROCEDURE mark(p_key IN VARCHAR2, p_hash IN VARCHAR2, p_state IN VARCHAR2, p_obj IN NUMBER,
                  p_fno IN NUMBER, p_block IN NUMBER, p_last IN NUMBER, p_rows IN NUMBER) IS
   BEGIN
      EXECUTE IMMEDIATE 'MERGE INTO ' || c_meta_owner || '.epf_batch b'
         || ' USING (SELECT :1 k FROM dual) s ON (b.batch_key = s.k)'
         || ' WHEN MATCHED THEN UPDATE SET b.sql_hash = :2, b.state = :3, b.object_id = :4, b.file_no = :5,'
         || ' b.block_no = :6, b.last_id = :7, b.rows_done = NVL(b.rows_done, 0) + :8,'
         || ' b.batches = NVL(b.batches, 0) + 1, b.run_id = :9, b.updated_at = SYSTIMESTAMP'
         || ' WHEN NOT MATCHED THEN INSERT (batch_key, sql_hash, state, object_id, file_no, block_no, last_id,'
         || ' rows_done, batches, run_id) VALUES (:10, :11, :12, :13, :14, :15, :16, :17, 1, :18)'
         USING p_key, p_hash, p_state, p_obj, p_fno, p_block, p_last, NVL(p_rows, 0), g_run_id,
               p_key, p_hash, p_state, p_obj, p_fno, p_block, p_last, NVL(p_rows, 0), g_run_id;
   END mark;

   PROCEDURE set_batches(p_size IN VARCHAR2 DEFAULT NULL, p_min_rows IN VARCHAR2 DEFAULT NULL) IS
      -- A whole number, or nothing (or AUTO) for the default; anything else
      -- is an error rather than a quiet default.
      FUNCTION whole(p_value IN VARCHAR2, p_name IN VARCHAR2, p_default IN NUMBER) RETURN NUMBER IS
         v VARCHAR2(100) := UPPER(TRIM(p_value));
      BEGIN
         IF v IS NULL OR v = 'AUTO' THEN
            RETURN p_default;
         ELSIF REGEXP_LIKE(v, '^[0-9]{1,12}$') THEN
            RETURN TO_NUMBER(v);
         END IF;
         RAISE_APPLICATION_ERROR(-20858,
            p_name || ' must be a whole number, not "' || SUBSTR(p_value, 1, 30) || '". Nothing has been changed.');
      END whole;
   BEGIN
      g_batch_size     := whole(p_size, 'BATCH_SIZE', 0);
      g_batch_min_rows := whole(p_min_rows, 'BATCH_MIN_ROWS', 100000);
      read_budgets;
      log_step('BATCHES', 'batches', NULL, 'OK', NULL,
               CASE WHEN g_batch_size > 0 THEN fmt(g_batch_size) || ' rows each' ELSE 'sized as they go' END
            || ', for tables of ' || fmt(g_batch_min_rows) || ' rows or more; each at most ' || g_budget_text);
   END set_batches;

   FUNCTION run_batched(p_key IN VARCHAR2, p_table IN VARCHAR2, p_object IN VARCHAR2,
                        p_sql IN VARCHAR2, p_exact IN BOOLEAN DEFAULT FALSE) RETURN NUMBER
   IS
      e_undo_full EXCEPTION;
      PRAGMA EXCEPTION_INIT(e_undo_full, -30036);

      v_hash     VARCHAR2(64);
      v_ranges   PLS_INTEGER := REGEXP_COUNT(p_sql, '\{RANGE:');
      v_sql      VARCHAR2(32767);
      v_batched  BOOLEAN;
      v_n        NUMBER;
      v_rows     NUMBER      := 0;
      v_nrows    NUMBER;
      v_nblocks  NUMBER;
      v_tables   PLS_INTEGER;
      -- The place an earlier run left (epf_batch).
      v_state    VARCHAR2(10);
      v_was      VARCHAR2(64);
      v_mobj     NUMBER;
      v_mfno     NUMBER;
      v_mblock   NUMBER;
      v_found    PLS_INTEGER := 0;
      -- What the batches of this statement cost: undo of a changed row (the
      -- most), rows of a block, redo and seconds of a block (the last batch).
      v_upr      NUMBER;
      v_rpb      NUMBER;
      v_redo_pb  NUMBER;
      v_secs_pb  NUMBER;
      -- Where the batches are: extent, blocks into it, blocks done (skipped
      -- ones included), blocks an earlier run did.
      v_i        PLS_INTEGER := 1;
      v_k        NUMBER      := 0;
      v_done     NUMBER      := 0;
      v_skipped  NUMBER      := 0;
      v_batch    PLS_INTEGER := 0;
      v_want     NUMBER;
      v_about    NUMBER;
      -- One batch: its range, its size, where the next begins, its last block.
      v_lo       ROWID;
      v_hi       ROWID;
      v_take     NUMBER;
      v_end_i    PLS_INTEGER;
      v_end_k    NUMBER;
      v_lobj     NUMBER;
      v_lfno     NUMBER;
      v_lblock   NUMBER;
      v_t0       NUMBER;
      v_r0       NUMBER;
      v_r1       NUMBER;
      v_u0       NUMBER;
      v_undo     NUMBER;
      v_full     BOOLEAN;

      -- The statement as it runs: in batches, or whole.
      FUNCTION expand(p_batch IN BOOLEAN) RETURN VARCHAR2 IS
      BEGIN
         IF p_batch THEN
            RETURN REGEXP_REPLACE(REGEXP_REPLACE(p_sql, '\{RANGE:([A-Za-z0-9_$#]+)\}',
                                                 ' AND \1.ROWID BETWEEN :lo AND :hi'),
                                  '\{ROWID:([A-Za-z0-9_$#]+)\}', 'ROWID(\1)');
         END IF;
         RETURN REGEXP_REPLACE(REGEXP_REPLACE(p_sql, '\{RANGE:[A-Za-z0-9_$#]+\}'), '\{ROWID:[A-Za-z0-9_$#]+\}');
      END expand;

      -- One batch, over the range [v_lo, v_hi] (named once or twice).
      PROCEDURE execute_it IS
      BEGIN
         IF v_ranges >= 2 THEN
            EXECUTE IMMEDIATE v_sql USING v_lo, v_hi, v_lo, v_hi;
         ELSE
            EXECUTE IMMEDIATE v_sql USING v_lo, v_hi;
         END IF;
         v_n := SQL%ROWCOUNT;
      END execute_it;

      -- The blocks a batch may have: the undo budget with every row of the
      -- range changing; then BATCH_SIZE, or the redo and time budgets by what
      -- the last batch cost.
      FUNCTION size_by_budget RETURN NUMBER IS
         v NUMBER := g_budget_undo / (NVL(v_upr, NVL(g_undo_per_row, c_undo_per_row)) * v_rpb);
      BEGIN
         IF g_batch_size > 0 THEN
            v := LEAST(v, g_batch_size / v_rpb);
         ELSE
            IF v_redo_pb > 0 THEN
               v := LEAST(v, g_budget_redo / v_redo_pb);
            END IF;
            IF v_secs_pb > 0 THEN
               v := LEAST(v, c_budget_seconds / v_secs_pb);
            END IF;
         END IF;
         RETURN GREATEST(c_least_blocks, FLOOR(v));
      END size_by_budget;

      -- About how many batches p_left blocks take: the next one p_next blocks,
      -- each after it up to four times the one before, none over the budget.
      FUNCTION batches_for(p_left IN NUMBER, p_next IN NUMBER) RETURN NUMBER IS
         v_cap  NUMBER := size_by_budget;
         v_size NUMBER := LEAST(GREATEST(p_next, 1), v_cap);
         v_left NUMBER := p_left;
         v_more NUMBER := 0;
      BEGIN
         WHILE v_left > 0 AND v_size < v_cap LOOP
            v_more := v_more + 1;
            v_left := v_left - v_size;
            v_size := LEAST(v_cap, v_size * 4);
         END LOOP;
         RETURN v_more + CASE WHEN v_left > 0 THEN CEIL(v_left / v_size) ELSE 0 END;
      END batches_for;

      -- The range of v_want blocks from where the batches are (v_i, v_k),
      -- within one object: into v_lo, v_hi and v_take, its last block into
      -- v_lobj, v_lfno, v_lblock, and where the next batch begins into
      -- v_end_i, v_end_k.
      PROCEDURE take_range IS
         v_obj  NUMBER      := g_ext(v_i).obj;
         v_j    PLS_INTEGER := v_i;
         v_off  NUMBER      := v_k;
         v_room NUMBER;
      BEGIN
         v_lo   := rowid_at(v_obj, g_ext(v_j).fno, g_ext(v_j).block + v_off, 0);
         v_take := 0;
         LOOP
            v_room := g_ext(v_j).blocks - v_off;
            v_lfno := g_ext(v_j).fno;
            IF v_want - v_take < v_room THEN
               v_off    := v_off + (v_want - v_take);
               v_lblock := g_ext(v_j).block + v_off - 1;
               v_take   := v_want;
               EXIT;
            END IF;
            v_take   := v_take + v_room;
            v_lblock := g_ext(v_j).block + g_ext(v_j).blocks - 1;
            v_j      := v_j + 1;
            v_off    := 0;
            EXIT WHEN v_take >= v_want OR v_j > g_ext.COUNT;
            EXIT WHEN g_ext(v_j).obj <> v_obj;
         END LOOP;
         v_lobj  := v_obj;
         v_hi    := rowid_at(v_obj, v_lfno, v_lblock, 32767);
         v_end_i := v_j;
         v_end_k := v_off;
      END take_range;
   BEGIN
      v_hash := RAWTOHEX(DBMS_CRYPTO.HASH(TO_CLOB(p_sql), DBMS_CRYPTO.HASH_SH256));
      BEGIN
         EXECUTE IMMEDIATE 'SELECT state, sql_hash, object_id, file_no, block_no FROM '
                        || c_meta_owner || '.epf_batch WHERE batch_key = :1'
            INTO v_state, v_was, v_mobj, v_mfno, v_mblock USING p_key;
      EXCEPTION
         WHEN NO_DATA_FOUND THEN
            v_state := NULL;
      END;
      -- A place of another table of that name - the table was made again since,
      -- an import of the copy - says nothing of this one.
      IF v_state IS NOT NULL THEN
         SELECT COUNT(*) INTO v_found FROM user_objects
          WHERE object_name = UPPER(p_table) AND data_object_id = v_mobj
            AND object_type IN ('TABLE', 'TABLE PARTITION', 'TABLE SUBPARTITION');
         IF v_found = 0 THEN
            EXECUTE IMMEDIATE 'DELETE FROM ' || c_meta_owner || '.epf_batch WHERE batch_key = :1' USING p_key;
            v_state := NULL;
         END IF;
      END IF;
      IF v_state IS NOT NULL AND v_was = v_hash THEN
         IF v_state = 'DONE' THEN
            -- Done by an earlier run whose part did not complete.
            RETURN 0;
         END IF;
      ELSIF v_state = 'PART' AND p_exact THEN
         RAISE_APPLICATION_ERROR(-20859,
            'An earlier run stopped during ' || p_object || ' with other settings (MASK_TRANSACTION_BANK_DETAILS,'
            || ' or the inventory): run again with those it had, so that its rows are not changed twice.');
      ELSIF v_state IS NOT NULL THEN
         -- Another statement: this one goes over every block (it changes only
         -- what still has to change).
         EXECUTE IMMEDIATE 'DELETE FROM ' || c_meta_owner || '.epf_batch WHERE batch_key = :1' USING p_key;
         v_state := NULL;
      END IF;

      SELECT MAX(num_rows), MAX(blocks), COUNT(*) INTO v_nrows, v_nblocks, v_tables
        FROM all_tables
       WHERE owner = c_epf_owner AND table_name = UPPER(p_table);
      -- A table without statistics: its rows as its blocks could hold them
      -- (c_rows_per_block a block), on the high side.
      IF v_tables > 0 AND v_nrows IS NULL THEN
         SELECT SUM(blocks) * c_rows_per_block INTO v_nrows
           FROM user_segments
          WHERE segment_name = UPPER(p_table) AND segment_type IN ('TABLE', 'TABLE PARTITION', 'TABLE SUBPARTITION');
         v_nrows := NVL(v_nrows, 0);
      END IF;
      -- An earlier run's batches of this statement: in batches again, whatever its size.
      -- (No mark is no PART: a NULL here would skip the statement both ways.)
      v_batched := v_tables > 0 AND (v_nrows >= g_batch_min_rows OR NVL(v_state, '-') = 'PART');
      IF v_batched THEN
         read_budgets;
         read_extents(p_table);
         v_batched := g_ext.COUNT > 0;
      END IF;

      IF NOT v_batched THEN
         IF v_state = 'PART' AND p_exact THEN
            RAISE_APPLICATION_ERROR(-20859,
               'An earlier run stopped during ' || p_object || ' and its extents cannot be read now:'
               || ' its rows would be changed twice. Give OPPAYMENTS SELECT on SYS.DBA_EXTENTS and run again.');
         END IF;
         EXECUTE IMMEDIATE expand(FALSE);
         v_n := SQL%ROWCOUNT;
         -- Committed with the part, or with its next batch; with the table's
         -- object, as the place of a batch.
         SELECT MIN(data_object_id) INTO v_mobj FROM user_objects
          WHERE object_name = UPPER(p_table) AND object_type IN ('TABLE', 'TABLE PARTITION', 'TABLE SUBPARTITION');
         mark(p_key, v_hash, 'DONE', v_mobj, NULL, NULL, NULL, v_n);
         g_part_changed := g_part_changed + v_n;
         g_part_pending := g_part_pending + v_n;
         RETURN v_n;
      END IF;

      -- Where an earlier run's batches ended: every block up to its last one
      -- is done.
      IF v_state = 'PART' THEN
         WHILE v_i <= g_ext.COUNT LOOP
            EXIT WHEN g_ext(v_i).obj > v_mobj
                   OR (g_ext(v_i).obj = v_mobj
                       AND (g_ext(v_i).fno > v_mfno
                            OR (g_ext(v_i).fno = v_mfno AND g_ext(v_i).block + g_ext(v_i).blocks - 1 > v_mblock)));
            v_done := v_done + g_ext(v_i).blocks;
            v_i    := v_i + 1;
         END LOOP;
         IF v_i <= g_ext.COUNT AND g_ext(v_i).obj = v_mobj AND g_ext(v_i).fno = v_mfno
            AND g_ext(v_i).block <= v_mblock THEN
            v_k    := v_mblock - g_ext(v_i).block + 1;
            v_done := v_done + v_k;
         END IF;
         v_skipped := v_done;
      END IF;

      v_rpb  := CASE WHEN v_nrows > 0 AND v_nblocks > 0 THEN v_nrows / v_nblocks ELSE c_rows_per_block END;
      v_sql  := expand(TRUE);
      v_want := size_by_budget;
      IF g_batch_size = 0 THEN
         v_want := LEAST(v_want, c_first_blocks);
      END IF;

      WHILE v_i <= g_ext.COUNT LOOP
         take_range;
         v_batch := v_batch + 1;
         v_about := v_batch + batches_for(g_ext_blocks - v_done - v_take, v_take * 4);
         batch_progress(v_batch, v_about, v_rows, v_done - v_skipped, g_ext_blocks - v_skipped, p_object);
         v_t0   := DBMS_UTILITY.GET_TIME;
         v_r0   := redo_written;
         v_u0   := undo_held;
         v_full := FALSE;
         BEGIN
            execute_it;
         EXCEPTION
            WHEN e_undo_full THEN
               IF v_take <= c_least_blocks THEN
                  RAISE;
               END IF;
               v_full := TRUE;
         END;

         IF v_full THEN
            -- The undo tablespace could not hold this batch after all, and
            -- Oracle has undone the statement (what the part did before it
            -- stays). The same range again, a quarter as big; every later
            -- batch sized for a quarter of the undo.
            g_budget_undo := g_budget_undo / 4;
            v_want  := GREATEST(c_least_blocks, FLOOR(v_take / 4));
            v_batch := v_batch - 1;
            log_step('BATCHES', p_object, NULL, 'WARN', NULL,
                     'the undo tablespace could not hold a batch of ' || fmt(v_take)
                     || ' blocks; again in batches of ' || fmt(v_want));
         ELSE
            mark(p_key, v_hash, CASE WHEN v_end_i > g_ext.COUNT THEN 'DONE' ELSE 'PART' END,
                 v_lobj, v_lfno, v_lblock, NULL, v_n);
            v_undo := undo_held;
            COMMIT;
            v_r1 := redo_written;
            g_part_commits := g_part_commits + 1;
            g_part_changed := g_part_changed + v_n;
            g_part_kept    := g_part_kept + g_part_pending + v_n;
            g_part_pending := 0;
            v_rows := v_rows + v_n;
            v_done := v_done + v_take;
            v_i    := v_end_i;
            v_k    := v_end_k;
            lock_held;

            -- What the batch cost. Undo is counted in blocks, and without what
            -- the part held before it: a batch that changed few rows says
            -- nothing of the undo of one.
            v_undo := v_undo - NVL(v_u0, 0);
            IF v_n > 0 AND v_undo >= 16 * g_block_size THEN
               v_upr          := GREATEST(NVL(v_upr, 0), v_undo / v_n);
               g_undo_per_row := GREATEST(NVL(g_undo_per_row, 0), v_undo / v_n);
            END IF;
            v_rpb     := GREATEST(v_rpb, v_n / v_take);
            v_redo_pb := CASE WHEN v_r1 > v_r0 THEN (v_r1 - v_r0) / v_take END;
            v_secs_pb := GREATEST(DBMS_UTILITY.GET_TIME - v_t0, 0) / 100 / v_take;
            EXIT WHEN v_i > g_ext.COUNT;

            stop_between(p_object || ', after batch ' || v_batch || ' of about ' || v_about);

            v_want := size_by_budget;
            IF g_batch_size = 0 THEN
               v_want := LEAST(v_want, v_take * 4);
            END IF;
         END IF;
      END LOOP;
      IF v_batch = 0 THEN
         -- Every block was done by an earlier run: the statement is.
         mark(p_key, v_hash, 'DONE', v_mobj, v_mfno, v_mblock, NULL, 0);
      END IF;
      batch_clear;
      RETURN v_rows;
   EXCEPTION
      WHEN OTHERS THEN
         -- Stopped or failed between two batches: what they changed is
         -- committed, and their places with it.
         IF v_batched THEN
            batch_clear;
         END IF;
         RAISE;
   END run_batched;

   PROCEDURE page_start(p_table IN VARCHAR2) IS
   BEGIN
      g_page_no := 0;
      SELECT MAX(num_rows) INTO g_page_total FROM all_tables
       WHERE owner = c_epf_owner AND table_name = UPPER(p_table);
      -- Without statistics: as run_batched counts them, on the high side.
      IF g_page_total IS NULL THEN
         SELECT SUM(blocks) * c_rows_per_block INTO g_page_total
           FROM user_segments
          WHERE segment_name = UPPER(p_table) AND segment_type IN ('TABLE', 'TABLE PARTITION', 'TABLE SUBPARTITION');
      END IF;
   END page_start;

   FUNCTION page_from(p_key IN VARCHAR2, p_table IN VARCHAR2) RETURN NUMBER IS
      v_state VARCHAR2(10);
      v_last  NUMBER;
   BEGIN
      page_start(p_table);
      -- Rows the statements of this run changed: every hash again.
      IF g_part_changed > 0 THEN
         EXECUTE IMMEDIATE 'DELETE FROM ' || c_meta_owner || '.epf_batch WHERE batch_key = :1' USING p_key;
         RETURN NULL;
      END IF;
      EXECUTE IMMEDIATE 'SELECT state, last_id FROM ' || c_meta_owner || '.epf_batch WHERE batch_key = :1'
         INTO v_state, v_last USING p_key;
      RETURN CASE WHEN v_state = 'DONE' THEN 1E125 ELSE v_last END;
   EXCEPTION
      WHEN NO_DATA_FOUND THEN
         RETURN NULL;
   END page_from;

   -- A page of a hash is a batch of the part (committed, shown, a place to
   -- stop) when its table is of BATCH_MIN_ROWS rows or more, or when the
   -- part has committed batches already. Otherwise it stays in the part's
   -- one transaction, which a failure undoes whole, as before batches.
   PROCEDURE page_done(p_key IN VARCHAR2, p_object IN VARCHAR2, p_last IN NUMBER,
                       p_read IN NUMBER, p_changed IN NUMBER) IS
   BEGIN
      mark(p_key, NULL, 'PART', NULL, NULL, NULL, p_last, NULL);
      IF g_part_commits = 0 AND NVL(g_page_total, 0) < g_batch_min_rows THEN
         RETURN;
      END IF;
      COMMIT;
      g_part_commits := g_part_commits + 1;
      g_part_kept    := g_part_kept + g_part_pending;
      g_part_pending := 0;
      g_page_no      := g_page_no + 1;
      lock_held;
      batch_progress(g_page_no, GREATEST(g_page_no, CEIL(NVL(g_page_total, 0) / c_page)), p_changed,
                     p_read, GREATEST(NVL(g_page_total, 0), p_read), p_object);
      stop_between(p_object || ', after ' || fmt(p_read) || ' rows');
   END page_done;

   PROCEDURE page_end(p_key IN VARCHAR2) IS
   BEGIN
      mark(p_key, NULL, 'DONE', NULL, NULL, NULL, NULL, NULL);
      IF g_page_no > 0 THEN
         batch_clear;
      END IF;
      g_page_no := 0;
   END page_end;

   PROCEDURE part_rows(p_rows IN NUMBER) IS
   BEGIN
      g_part_pending := g_part_pending + NVL(p_rows, 0);
   END part_rows;

   PROCEDURE part_done(p_part IN VARCHAR2) IS
   BEGIN
      EXECUTE IMMEDIATE 'DELETE FROM ' || c_meta_owner || '.epf_batch WHERE batch_key LIKE :1'
         USING p_part || '|%';
   END part_done;

   FUNCTION part_note(p_error IN VARCHAR2) RETURN VARCHAR2 IS
      v_error VARCHAR2(4000) := REGEXP_REPLACE(p_error, '^ORA-[0-9]+: ', '');
   BEGIN
      IF p_error LIKE 'ORA-20850%' THEN
         RETURN v_error;
      ELSIF g_part_commits = 0 THEN
         RETURN 'Rolled back: ' || p_error;
      END IF;
      RETURN 'What its ' || fmt(g_part_commits) || ' batches committed stays; a new run finishes the part: ' || p_error;
   END part_note;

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
      v_again  VARCHAR2(400);
      v_was    VARCHAR2(100);
      v_tables NUMBER;
      v_rows   NUMBER;
      v_start  PLS_INTEGER;
      v_code   NUMBER;
      v_error  VARCHAR2(4000);
   BEGIN
      v_done := slice_done_in(p_key, g_mask);
      IF v_done IS NOT NULL THEN
         -- 0.9.4: a part that can be done again is, when its inventory rows changed since.
         v_again := slice_again(p_key, v_done, g_parts_run > 0);
         IF v_again IS NULL THEN
            v_was := slice_rows_in(p_key, v_done);
            IF NOT slice_twice(p_key) AND v_was IS NOT NULL AND v_was <> slice_rows(p_key) THEN
               log_step('PART_CHANGED', p_key, NULL, 'WARN', 0,
                        'The inventory rows of the ' || slice_words(p_key) || ' changed since run E-'
                        || LPAD(v_done, 6, '0') || ' did them. That part is done once on a copy:'
                        || ' the change applies to the next copy.');
            END IF;
            log_step('SLICE', p_key, NULL, 'SKIPPED', 0, 'Done by run E-' || LPAD(v_done, 6, '0'));
            RETURN;
         END IF;
         log_step('PART_AGAIN', p_key, NULL, 'WARN', 0, v_again);
      END IF;
      g_parts_run := g_parts_run + 1;
      slice_scope(p_key, v_tables, v_rows);
      log_step('SLICE', p_key, NULL, 'BEGIN', v_tables, slice_tag(p_key));
      set_progress(p_key, CASE WHEN p_apply THEN 'anonymizing' ELSE 'counting' END, v_tables, v_rows);
      g_hold         := NULL;
      g_part_resumed := FALSE;
      g_part_commits := 0;
      g_part_changed := 0;
      g_part_pending := 0;
      g_part_kept    := 0;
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
            -- A stop asked for, between two batches: STOPPED. An application
            -- error of a part before it committed anything is its refusal;
            -- any other error is a failure, said with where it came from. The
            -- rows: those its committed batches changed, which stay; its rule
            -- KEPT when batches of the part stay, this run's or an earlier
            -- one's (a new run finishes it), else the part is undone.
            log_step('SLICE', p_key, CASE WHEN g_part_commits > 0 OR g_part_resumed THEN 'KEPT' END,
                     CASE WHEN v_code = c_stopped THEN 'STOPPED'
                          WHEN v_code BETWEEN -20999 AND -20000 AND g_part_commits = 0 THEN 'BLOCK'
                          ELSE 'ERROR' END, g_part_kept,
                     REGEXP_REPLACE(v_error, '^ORA-[0-9]+: ', '')
                     || CASE WHEN v_code NOT BETWEEN -20999 AND -20000
                             THEN ' (' || REPLACE(RTRIM(REGEXP_REPLACE(DBMS_UTILITY.FORMAT_ERROR_BACKTRACE,
                                                                       'ORA-06512: at ', ''), CHR(10)),
                                                  CHR(10), '; ') || ')' END,
                     (DBMS_UTILITY.GET_TIME - v_start) * 10);
            RAISE;
      END;
      log_step('SLICE', p_key, NULL, 'DONE', v_tables, NULL, (DBMS_UTILITY.GET_TIME - v_start) * 10);
      IF p_apply THEN
         note_rows(p_key);
      END IF;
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
      g_parts_run := 0;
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
      g_parts_run := 0;
      -- Every part done by earlier runs, and none to do again: each one is said skipped,
      -- and the triggers stay as they are.
      v_todo := 0;
      FOR i IN 1 .. REGEXP_COUNT(c_parts, '[^ ]+') LOOP
         IF slice_state(REGEXP_SUBSTR(c_parts, '[^ ]+', 1, i), g_mask) <> 'DONE' THEN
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
