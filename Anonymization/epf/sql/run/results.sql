-- ============================================================================
-- run/results - The figures of a run, for its screen and its report
-- ============================================================================
-- Sent by the wrapper (run_epf_anonymization.sh) to its monitor session (as
-- SYS) once the run has ended - and, after a run, once it has been verified.
-- Everything the end of the run on the screen and report.html show comes from
-- these lines.
--
-- READS, NEVER RE-CHECKS. Every figure comes from what the run and the
-- verification recorded in anon_meta: one place decides whether a column is
-- clean, and this is not it.
--
-- Counts, and names of tables and columns, only - never a value.
--
--   @results.sql <run id>
--
-- Prints, one line each, fields separated by |:
--   ANON_R_RUN       run, mode, status, started, finished, seconds, database,
--                    version, error
--   ANON_R_CONFIG    the run's bank-details answer, as recorded (JSON)
--   ANON_R_CHECK     as plan.sql's ANON_CHECK
--   ANON_R_SLICE     part, DONE | SKIPPED | BLOCK | STOPPED | ERROR | BEGUN |
--                    NOT_RUN, tables, rows (a dry run: values to change; a
--                    run, for a part that did not end DONE: the rows its
--                    committed batches changed, 0 when it was undone - none
--                    known for BEGUN), ms, the run that did it (SKIPPED),
--                    message (BLOCK, STOPPED and ERROR), kept: Y when the part
--                    did not end DONE and what its batches committed - this
--                    run's or an earlier one's - stays (a new run finishes
--                    it), else N
--   ANON_R_TABLES    tables changed (a dry run: tables with something to change)
--   ANON_R_ITEM      seq, table, column, rule, category, source,
--                    HERE | NO_TABLE | NO_COLUMN, the part that works on it
--                    (none: a KEEP row)
--   ANON_R_STEP      step id, phase, status, rows, , ms, object, message: the
--                    work of each part (its phase is the part: A3 ... CONFIG),
--                    the SLICE rows of the parts, the triggers, the batches
--                    (their settings, an undo that could not hold one), the
--                    REVIEW columns, and every ERROR, BLOCK, REVIEW,
--                    INCOMPLETE, WARN or STOPPED row
--   ANON_R_TRIGGERS  UPDATE triggers of OPPAYMENTS enabled now, disabled by
--                    the run, enabled again by it
--   ANON_R_UNCLASSIFIED        table, column, type: a text or LOB column of
--                              OPPAYMENTS in no row of the inventory (200 at most)
--   ANON_R_UNCLASSIFIED_COUNT  how many there are
--   ANON_R_V         part, status, bad rows, rows, check, detail: the
--                    verification of this run
--   ANON_R_VFIX      n, check: a check left for review, and how to settle it
--                    (0.9.4): its query (ANON_R_VFIXQ|n|line) and the lines of
--                    the site inventory (ANON_R_VFIXR|n|line), a line each
--   ANON_R_END
-- ============================================================================

SET ECHO OFF TAB OFF FEEDBACK OFF VERIFY OFF HEADING OFF PAGESIZE 0 LINESIZE 32767 TRIMOUT ON
SET SERVEROUTPUT ON SIZE UNLIMITED FORMAT WRAPPED
SET DEFINE ON
WHENEVER SQLERROR CONTINUE
ALTER SESSION SET NLS_NUMERIC_CHARACTERS = '.,';

DECLARE
   c_parts   CONSTANT VARCHAR2(100) := 'A3 CODES BIC REFS KEYVALUE NULLOUT LABELS TEXT CONFIG';
   v_run     NUMBER := TO_NUMBER('&1');
   v_dry     BOOLEAN := FALSE;
   v_part    VARCHAR2(30);
   v_key     VARCHAR2(30);
   v_n       NUMBER;
   v_m       NUMBER;
   v_k       NUMBER;
   v_changed NUMBER := 0;
   TYPE t_num IS TABLE OF NUMBER INDEX BY VARCHAR2(30);
   TYPE t_txt IS TABLE OF VARCHAR2(4000) INDEX BY VARCHAR2(30);
   TYPE t_set IS TABLE OF PLS_INTEGER INDEX BY VARCHAR2(128);
   s_status  t_txt;
   s_by      t_txt;
   s_msg     t_txt;
   s_kept    t_txt;
   s_tables  t_num;
   s_rows    t_num;
   s_ms      t_num;
   TYPE t_key IS TABLE OF PLS_INTEGER INDEX BY VARCHAR2(200);
   v_is_tab  t_set;   -- a name: 1 when it is a table of OPPAYMENTS
   v_seen    t_set;   -- the tables changed, counted once
   v_tabs    t_key;   -- PART|TABLE: the tables each part changed (or would change)
   v_t       VARCHAR2(200);
   TYPE t_seqs IS TABLE OF NUMBER;
   TYPE t_part IS TABLE OF VARCHAR2(30) INDEX BY PLS_INTEGER;
   v_seqs      t_seqs;
   v_item_part t_part;   -- inventory seq: the part that works on it

   PROCEDURE put(p_line IN VARCHAR2) IS
   BEGIN
      DBMS_OUTPUT.PUT_LINE(p_line);
   END put;

   FUNCTION clean(p_text IN VARCHAR2) RETURN VARCHAR2 IS
   BEGIN
      RETURN REPLACE(REPLACE(REPLACE(p_text, CHR(13), ' '), CHR(10), ' '), '|', '/');
   END clean;

   -- The phases that do a part's work: the UPDATEs of a run, the counts of a dry run.
   FUNCTION work(p_part IN VARCHAR2, p_phase IN VARCHAR2) RETURN BOOLEAN IS
   BEGIN
      IF v_dry THEN
         RETURN (p_part = 'A3' AND p_phase = 'MAP') OR (p_part = 'CODES' AND p_phase = 'COUNT')
             OR (p_part = 'BIC' AND p_phase = 'BIC_COUNT') OR (p_part = 'REFS' AND p_phase = 'REF_COUNT')
             OR (p_part = 'KEYVALUE' AND p_phase = 'KV_COUNT') OR (p_part = 'NULLOUT' AND p_phase = 'NULL_COUNT')
             OR (p_part = 'LABELS' AND p_phase = 'LABEL_COUNT') OR (p_part = 'TEXT' AND p_phase = 'TEXT_COUNT')
             OR (p_part = 'CONFIG' AND p_phase IN ('INERT_COUNT', 'RESET_COUNT', 'HASH_CHECK'));
      END IF;
      RETURN (p_part = 'A3' AND p_phase = 'FIELDS') OR (p_part = 'CODES' AND p_phase = 'CODES')
          OR (p_part = 'BIC' AND p_phase = 'BIC_CODES') OR (p_part = 'REFS' AND p_phase = 'REF_APPLY')
          OR (p_part = 'KEYVALUE' AND p_phase = 'KV_APPLY') OR (p_part = 'NULLOUT' AND p_phase = 'NULL_APPLY')
          OR (p_part = 'LABELS' AND p_phase = 'LABEL_APPLY') OR (p_part = 'TEXT' AND p_phase = 'TEXT_APPLY')
          OR (p_part = 'CONFIG' AND p_phase IN ('INERT_APPLY', 'RESET_APPLY', 'HASH_APPLY'));
   END work;

   -- The time a part logged in its message (elapsed_s=12.34), in ms.
   FUNCTION ms_of(p_message IN VARCHAR2) RETURN NUMBER IS
   BEGIN
      RETURN ROUND(1000 * TO_NUMBER(REPLACE(REGEXP_SUBSTR(p_message, 'elapsed_s=([0-9.,]+)', 1, 1, NULL, 1), ',', '.')));
   EXCEPTION
      WHEN OTHERS THEN
         RETURN NULL;
   END ms_of;

   -- A table changed (or with something to change), counted once.
   PROCEDURE changed(p_table IN VARCHAR2) IS
      v_c NUMBER;
   BEGIN
      IF p_table IS NULL OR v_seen.EXISTS(p_table) THEN
         RETURN;
      END IF;
      IF NOT v_is_tab.EXISTS(p_table) THEN
         SELECT COUNT(*) INTO v_c FROM dba_tables WHERE owner = 'OPPAYMENTS' AND table_name = p_table;
         v_is_tab(p_table) := v_c;
      END IF;
      IF v_is_tab(p_table) > 0 THEN
         v_seen(p_table) := 1;
         v_changed := v_changed + 1;
      END IF;
   END changed;
BEGIN
   -- ------------------------------------------------------------- the run --
   FOR r IN (SELECT * FROM anon_meta.epf_run WHERE run_id = v_run) LOOP
      v_dry := r.run_mode = 'DRYRUN';
      put('ANON_R_RUN|' || r.run_id || '|' || r.run_mode || '|' || r.status
          || '|' || TO_CHAR(r.started_at, 'YYYY-MM-DD HH24:MI:SS') || '|' || TO_CHAR(r.finished_at, 'YYYY-MM-DD HH24:MI:SS')
          || '|' || ROUND((CAST(NVL(r.finished_at, SYSTIMESTAMP) AS DATE) - CAST(r.started_at AS DATE)) * 86400)
          || '|' || r.db_name || '|' || r.tool_version || '|' || clean(r.error_text));
      put('ANON_R_CONFIG|{"mask_transaction_bank_details":"' || r.mask_bank || '"}');
   END LOOP;

   FOR c IN (SELECT seq, code, needed, status, state, title, measure, what_happens, what_to_do, detail
               FROM anon_meta.epf_check
              WHERE run_id = v_run
              ORDER BY seq) LOOP
      put('ANON_R_CHECK|' || c.seq || '|' || c.code
          || '|' || NVL(c.needed, CASE c.status WHEN 'WARN' THEN 'OPTIONAL' ELSE 'REQUIRED' END)
          || '|' || CASE WHEN c.status = 'PASS' THEN 'MET' WHEN c.needed = 'INFO' THEN 'NOTE' ELSE 'NOT_MET' END
          || '|' || NVL(c.state, CASE c.status WHEN 'PASS' THEN 'ok' ELSE 'NOT MET' END)
          || '|' || clean(c.title) || '|' || clean(c.measure)
          || '|' || clean(NVL(c.what_happens, c.detail)) || '|' || clean(c.what_to_do));
   END LOOP;

   -- ------------------------------------------------------------ the work --
   FOR i IN 1 .. REGEXP_COUNT(c_parts, '[^ ]+') LOOP
      s_rows(REGEXP_SUBSTR(c_parts, '[^ ]+', 1, i)) := 0;
   END LOOP;
   FOR s IN (SELECT step_id, phase, status, rows_affected, elapsed_ms, object_name, message
               FROM anon_meta.epf_step_log
              WHERE run_id = v_run
              ORDER BY step_id) LOOP
      IF s.phase = 'SLICE' THEN
         v_key := s.object_name;
         IF s.status = 'BEGIN' THEN
            v_part := v_key;
            s_status(v_key) := 'BEGUN';
            s_tables(v_key) := s.rows_affected;
         ELSE
            v_part := NULL;
            s_status(v_key) := s.status;
            s_ms(v_key) := s.elapsed_ms;
            IF s.status = 'SKIPPED' THEN
               s_by(v_key) := REGEXP_SUBSTR(s.message, 'E-[0-9]+');
            ELSIF s.status IN ('BLOCK', 'STOPPED', 'ERROR') THEN
               s_msg(v_key) := s.message;
            END IF;
            -- A part that stopped or failed: the rows its committed batches changed.
            IF s.status IN ('STOPPED', 'ERROR') THEN
               s_rows(v_key) := NVL(s.rows_affected, 0);
            END IF;
         END IF;
         put('ANON_R_STEP|' || s.step_id || '|SLICE|' || s.status || '|' || s.rows_affected || '||' || s.elapsed_ms
             || '|' || s.object_name || '|' || clean(s.message));
      ELSIF v_part IS NOT NULL AND work(v_part, s.phase) THEN
         IF s.status IN ('OK', 'DRYRUN') THEN
            s_rows(v_part) := s_rows(v_part) + NVL(s.rows_affected, 0);
            IF NVL(s.rows_affected, 0) > 0 THEN
               IF v_part = 'A3' THEN
                  -- Its rows name no table: the tables of the account numbers.
                  FOR t IN (SELECT DISTINCT table_name FROM anon_meta.epf_item WHERE rule = 'SYNTHETIC') LOOP
                     v_tabs(v_part || '|' || t.table_name) := 1;
                  END LOOP;
               ELSE
                  v_tabs(v_part || '|' || UPPER(REGEXP_SUBSTR(s.object_name, '^[A-Za-z0-9_$#]+'))) := 1;
               END IF;
            END IF;
         END IF;
         put('ANON_R_STEP|' || s.step_id || '|' || v_part || '|' || s.status || '|' || s.rows_affected
             || '||' || NVL(s.elapsed_ms, ms_of(s.message)) || '|' || clean(s.object_name)
             || '|' || CASE WHEN s.status NOT IN ('OK', 'DRYRUN') THEN clean(s.message) END);
      ELSIF s.phase IN ('TRIGGERS', 'REVIEW_CHECK', 'BATCHES')
            OR s.status IN ('ERROR', 'BLOCK', 'REVIEW', 'INCOMPLETE', 'WARN', 'STOPPED') THEN
         put('ANON_R_STEP|' || s.step_id || '|' || s.phase || '|' || s.status || '|' || s.rows_affected
             || '||' || NVL(s.elapsed_ms, ms_of(s.message)) || '|' || clean(s.object_name)
             || '|' || CASE WHEN s.status NOT IN ('OK', 'DRYRUN') THEN clean(s.message) END);
      END IF;
   END LOOP;

   -- Each part: how it ended, its tables here, its rows.
   FOR i IN 1 .. REGEXP_COUNT(c_parts, '[^ ]+') LOOP
      v_key := REGEXP_SUBSTR(c_parts, '[^ ]+', 1, i);
      IF NOT s_tables.EXISTS(v_key) THEN
         -- Skipped or not reached: its tables here, from the inventory.
         BEGIN
            EXECUTE IMMEDIATE 'SELECT COUNT(DISTINCT t.table_name) FROM anon_meta.epf_item i'
               || ' JOIN dba_tables t ON t.owner = ''OPPAYMENTS'' AND t.table_name = i.table_name'
               || ' WHERE ' || oppayments.epf_anon_engine.slice_items(v_key)
               INTO v_n;
            s_tables(v_key) := v_n;
         EXCEPTION
            WHEN OTHERS THEN
               s_tables(v_key) := NULL;
         END;
      END IF;
      -- In a run, a part that did not end DONE keeps what its batches committed
      -- (anon_meta.epf_batch holds their places until the part completes), and
      -- the rest is undone: its rows are those its SLICE row gave (none known
      -- for BEGUN, its session lost). A dry run counts them all.
      s_kept(v_key) := 'N';
      IF NOT v_dry AND (NOT s_status.EXISTS(v_key) OR s_status(v_key) <> 'DONE') THEN
         IF s_status.EXISTS(v_key) AND s_status(v_key) IN ('STOPPED', 'ERROR', 'BEGUN') THEN
            BEGIN
               EXECUTE IMMEDIATE 'SELECT COUNT(*) FROM anon_meta.epf_batch WHERE batch_key LIKE :1 AND ROWNUM = 1'
                  INTO v_n USING v_key || '|%';
            EXCEPTION
               WHEN OTHERS THEN
                  v_n := 0;   -- a metadata schema of before the batches
            END;
            IF v_n > 0 OR s_status(v_key) = 'STOPPED' THEN
               s_kept(v_key) := 'Y';
            END IF;
         END IF;
         IF s_status.EXISTS(v_key) AND s_status(v_key) IN ('STOPPED', 'ERROR') AND s_kept(v_key) = 'Y' THEN
            NULL;   -- the rows of its SLICE row
         ELSE
            s_rows(v_key) := 0;
         END IF;
      END IF;
      IF v_dry OR (s_status.EXISTS(v_key) AND s_status(v_key) = 'DONE') OR s_rows(v_key) > 0 THEN
         v_t := v_tabs.FIRST;
         WHILE v_t IS NOT NULL LOOP
            IF SUBSTR(v_t, 1, LENGTH(v_key) + 1) = v_key || '|' THEN
               changed(SUBSTR(v_t, LENGTH(v_key) + 2));
            END IF;
            v_t := v_tabs.NEXT(v_t);
         END LOOP;
      END IF;
      put('ANON_R_SLICE|' || v_key
          || '|' || CASE WHEN s_status.EXISTS(v_key) THEN s_status(v_key) ELSE 'NOT_RUN' END
          || '|' || s_tables(v_key) || '|' || s_rows(v_key)
          || '|' || CASE WHEN s_ms.EXISTS(v_key) THEN s_ms(v_key) END
          || '|' || CASE WHEN s_by.EXISTS(v_key) THEN s_by(v_key) END
          || '|' || CASE WHEN s_msg.EXISTS(v_key) THEN clean(s_msg(v_key)) END
          || '|' || s_kept(v_key));
   END LOOP;
   put('ANON_R_TABLES|' || v_changed);

   -- ------------------------------------------------------- the inventory --
   -- The part of each item, as the engine itself selects them (slice_items).
   FOR i IN 1 .. REGEXP_COUNT(c_parts, '[^ ]+') LOOP
      v_key := REGEXP_SUBSTR(c_parts, '[^ ]+', 1, i);
      BEGIN
         EXECUTE IMMEDIATE 'SELECT seq FROM anon_meta.epf_item WHERE '
            || oppayments.epf_anon_engine.slice_items(v_key)
            BULK COLLECT INTO v_seqs;
         FOR j IN 1 .. v_seqs.COUNT LOOP
            v_item_part(v_seqs(j)) := v_key;
         END LOOP;
      EXCEPTION
         WHEN OTHERS THEN
            NULL;
      END;
   END LOOP;
   FOR i IN (SELECT i.seq, LOWER(i.table_name) AS tab, LOWER(i.column_name) AS col, i.rule, i.category, i.source,
                    CASE WHEN t.table_name IS NULL THEN 'NO_TABLE'
                         WHEN i.column_name = '*' OR c.column_name IS NOT NULL THEN 'HERE'
                         ELSE 'NO_COLUMN' END AS state
               FROM anon_meta.epf_item i
               LEFT JOIN dba_tables t
                      ON t.owner = 'OPPAYMENTS' AND t.table_name = i.table_name
               LEFT JOIN dba_tab_columns c
                      ON c.owner = 'OPPAYMENTS' AND c.table_name = i.table_name AND c.column_name = i.column_name
              ORDER BY i.seq) LOOP
      put('ANON_R_ITEM|' || i.seq || '|' || i.tab || '|' || i.col || '|' || i.rule || '|' || i.category
          || '|' || i.source || '|' || i.state
          || '|' || CASE WHEN v_item_part.EXISTS(i.seq) THEN v_item_part(i.seq) END);
   END LOOP;

   -- -------------------------------------------------------- the triggers --
   SELECT COUNT(*) INTO v_n
     FROM dba_triggers
    WHERE owner = 'OPPAYMENTS' AND table_owner = 'OPPAYMENTS' AND base_object_type = 'TABLE'
      AND status = 'ENABLED' AND triggering_event LIKE '%UPDATE%';
   SELECT COUNT(*), COUNT(enabled_at) INTO v_m, v_k FROM anon_meta.epf_trigger_state WHERE run_id = v_run;
   put('ANON_R_TRIGGERS|' || v_n || '|' || v_m || '|' || v_k);

   -- ------------------------------------------- columns with no rule here --
   v_n := 0;
   FOR c IN (SELECT LOWER(c.table_name) AS tab, LOWER(c.column_name) AS col, c.data_type
               FROM dba_tab_columns c
               JOIN dba_tables t ON t.owner = c.owner AND t.table_name = c.table_name
              WHERE c.owner = 'OPPAYMENTS'
                AND t.temporary = 'N' AND t.table_name NOT LIKE 'MLOG$%' AND t.table_name NOT LIKE 'BIN$%'
                AND t.table_name NOT LIKE 'SYS\_%' ESCAPE '\'
                AND c.data_type IN ('VARCHAR2', 'CHAR', 'NVARCHAR2', 'NCHAR', 'CLOB', 'NCLOB', 'BLOB', 'LONG')
                AND NOT EXISTS (SELECT 1 FROM anon_meta.epf_item i
                                 WHERE i.table_name = c.table_name AND i.column_name IN (c.column_name, '*'))
              ORDER BY c.table_name, c.column_name) LOOP
      v_n := v_n + 1;
      IF v_n <= 200 THEN
         put('ANON_R_UNCLASSIFIED|' || c.tab || '|' || c.col || '|' || c.data_type);
      END IF;
   END LOOP;
   put('ANON_R_UNCLASSIFIED_COUNT|' || v_n);

   -- ---------------------------------------------------- the verification --
   FOR v IN (SELECT part, status, bad_rows, total_rows, check_name, detail
               FROM anon_meta.epf_verify_result
              WHERE run_id = v_run
              ORDER BY DECODE(part, 'SETUP', 0, 'ACCOUNTS', 1, 'CODES', 2, 'BIC', 3, 'REFS', 4, 'KEYVALUE', 5,
                                    'NULLOUT', 6, 'LABELS', 7, 'TEXT', 8, 'CONFIG', 9, 'COVERAGE', 10, 'SETTINGS', 11, 12),
                       checked_at, check_name) LOOP
      put('ANON_R_V|' || v.part || '|' || v.status || '|' || v.bad_rows || '|' || v.total_rows || '|' || clean(v.check_name)
          || '|' || CASE WHEN v.status NOT IN ('PASS', 'SKIP') THEN clean(v.detail) END);
   END LOOP;

   -- How to settle what the verification left for review (0.9.4): for each check,
   -- its query and the lines of the site inventory, a line each.
   DECLARE
      c       SYS_REFCURSOR;
      v_seq   NUMBER;
      v_check VARCHAR2(300);
      v_query VARCHAR2(4000);
      v_rows  VARCHAR2(4000);
      PROCEDURE put_text(p_tag IN VARCHAR2, p_text IN VARCHAR2) IS
      BEGIN
         FOR k IN 1 .. NVL(REGEXP_COUNT(p_text, '[^' || CHR(10) || ']+'), 0) LOOP
            put(p_tag || '|' || v_seq || '|' || REPLACE(REGEXP_SUBSTR(p_text, '[^' || CHR(10) || ']+', 1, k), CHR(13)));
         END LOOP;
      END put_text;
   BEGIN
      OPEN c FOR 'SELECT seq, check_name, query_text, rows_text FROM anon_meta.epf_verify_fix'
              || ' WHERE run_id = :1 ORDER BY seq' USING v_run;
      LOOP
         FETCH c INTO v_seq, v_check, v_query, v_rows;
         EXIT WHEN c%NOTFOUND;
         put('ANON_R_VFIX|' || v_seq || '|' || clean(v_check));
         put_text('ANON_R_VFIXQ', v_query);
         put_text('ANON_R_VFIXR', v_rows);
      END LOOP;
      CLOSE c;
   EXCEPTION
      WHEN OTHERS THEN
         IF SQLCODE <> -942 THEN
            RAISE;   -- -942: an ANON_META of before 0.9.4
         END IF;
   END;
END;
/

PROMPT ANON_R_END
