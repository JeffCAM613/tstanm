-- ============================================================================
-- run/status - Is the run going, and where is it? (read-only)
-- ============================================================================
-- For a second window while a run works, or when the live view of the wrapper
-- has stopped: the run in a few lines of words. It changes nothing and shows
-- counts and names of tables and columns only - never a value. The times of
-- the day are the database's.
--
--   sqlplus / as sysdba @epf/sql/run/status.sql [run id]
--   (in a PDB: ALTER SESSION SET CONTAINER = <pdb>; first)
--
-- Without a run id: the latest run. Run it again to see it move.
-- ============================================================================

SET ECHO OFF TAB OFF FEEDBACK OFF VERIFY OFF HEADING OFF PAGESIZE 0 LINESIZE 200 TRIMOUT ON
SET SERVEROUTPUT ON SIZE UNLIMITED FORMAT WRAPPED
SET DEFINE ON
WHENEVER SQLERROR CONTINUE

-- The run id is optional: defined as empty when it was not given, so that
-- sqlplus does not ask for it.
SET TERMOUT OFF
COLUMN arg1 NEW_VALUE 1 NOPRINT
SELECT NULL AS arg1 FROM dual WHERE ROWNUM = 0;
SET TERMOUT ON

DECLARE
   c_parts    CONSTANT VARCHAR2(100) := 'A3 CODES BIC REFS KEYVALUE NULLOUT LABELS TEXT CONFIG';
   v_arg      VARCHAR2(40) := TRIM('&1');
   v_run      NUMBER;
   v_label    VARCHAR2(20);
   v_module   VARCHAR2(30);
   r          anon_meta.epf_run%ROWTYPE;
   p          anon_meta.epf_progress%ROWTYPE;
   s          anon_meta.epf_step_log%ROWTYPE;
   v_found    BOOLEAN;
   v_seen     BOOLEAN := FALSE;
   v_blind    BOOLEAN := FALSE;
   v_sid      NUMBER;
   v_state    VARCHAR2(30);
   v_event    VARCHAR2(80);
   v_wait     NUMBER;
   v_call     NUMBER;
   v_pct      NUMBER;
   v_left     NUMBER;
   v_op       VARCHAR2(200);
   v_text     VARCHAR2(400);
   v_key      VARCHAR2(30);
   v_end      VARCHAR2(20);
   v_n        NUMBER;
   v_m        NUMBER;

   FUNCTION clock(p_seconds IN NUMBER) RETURN VARCHAR2 IS
      v_s NUMBER := GREATEST(TRUNC(NVL(p_seconds, 0)), 0);
   BEGIN
      RETURN CASE WHEN v_s >= 3600
                  THEN TRUNC(v_s / 3600) || ':' || LPAD(TRUNC(MOD(v_s, 3600) / 60), 2, '0') || ':' || LPAD(MOD(v_s, 60), 2, '0')
                  ELSE TRUNC(v_s / 60) || ':' || LPAD(MOD(v_s, 60), 2, '0') END;
   END;

   FUNCTION since(p_at IN TIMESTAMP) RETURN NUMBER IS
   BEGIN
      RETURN (SYSDATE - CAST(p_at AS DATE)) * 86400;
   END;

   PROCEDURE say(p_label IN VARCHAR2, p_text IN VARCHAR2) IS
   BEGIN
      DBMS_OUTPUT.PUT_LINE(' ' || RPAD(p_label, 13) || p_text);
   END;
BEGIN
   IF v_arg IS NULL THEN
      SELECT MAX(run_id) INTO v_run FROM anon_meta.epf_run;
   ELSE
      v_run := TO_NUMBER(REGEXP_REPLACE(v_arg, '^[Ee]-?', ''));
   END IF;
   IF v_run IS NULL THEN
      DBMS_OUTPUT.PUT_LINE(' No EPF run in ANON_META.');
      RETURN;
   END IF;
   v_label  := 'E-' || LPAD(v_run, 6, '0');
   v_module := 'EPF ' || v_label;

   BEGIN
      SELECT * INTO r FROM anon_meta.epf_run WHERE run_id = v_run;
      v_found := TRUE;
   EXCEPTION
      WHEN NO_DATA_FOUND THEN
         v_found := FALSE;
   END;
   IF NOT v_found THEN
      DBMS_OUTPUT.PUT_LINE(' No run ' || v_label || ' in ANON_META.');
      RETURN;
   END IF;

   DBMS_OUTPUT.PUT_LINE('');
   DBMS_OUTPUT.PUT_LINE(' EPF anonymization - run ' || v_label || ' (' || r.run_mode || ') on ' || r.db_name);
   DBMS_OUTPUT.PUT_LINE(' ' || RPAD('-', 77, '-'));

   -- The run's own session names it in its module (epf_anon_engine.start_run).
   BEGIN
      EXECUTE IMMEDIATE
         'SELECT sid, status, event, seconds_in_wait, last_call_et'
      || '  FROM (SELECT sid, status, event, seconds_in_wait, last_call_et FROM v$session WHERE module = :m ORDER BY sid)'
      || ' WHERE ROWNUM = 1'
         INTO v_sid, v_state, v_event, v_wait, v_call USING v_module;
      v_seen := TRUE;
   EXCEPTION
      WHEN NO_DATA_FOUND THEN
         v_seen := FALSE;
      WHEN OTHERS THEN
         v_blind := TRUE;   -- no access to v$session
   END;

   IF r.status = 'RUNNING' THEN
      IF v_blind THEN
         say('Verdict', 'RUNNING in the records; this login cannot see the sessions, so it cannot say if it is alive.');
      ELSIF NOT v_seen THEN
         say('Verdict', 'RUNNING in the records, but its session is gone: the run is NOT working.');
         say('', 'Run epf/sql/run/recover.sql ' || v_run || ' as SYS: it ends the run and enables the triggers of OPPAYMENTS again.');
      ELSIF v_state = 'ACTIVE' THEN
         say('Verdict', 'RUNNING and alive: its session is working.');
      ELSE
         say('Verdict', 'RUNNING, its session is connected but idle now: between two steps, or the wrapper waits for YES.');
         say('', 'If the wrapper window was closed, run epf/sql/run/recover.sql ' || v_run || ' as SYS.');
      END IF;
   ELSIF r.status = 'COMPLETED' THEN
      say('Verdict', 'COMPLETED: the run ended normally.');
   ELSE
      say('Verdict', r.status || ': the run is over.');
      IF r.error_text IS NOT NULL THEN
         say('Reason', SUBSTR(REPLACE(r.error_text, CHR(10), ' '), 1, 160));
      END IF;
   END IF;

   v_text := TO_CHAR(r.started_at, 'HH24:MI:SS') || ' (database time)';
   IF r.finished_at IS NOT NULL THEN
      say('Time', 'started ' || v_text || ', ended ' || TO_CHAR(r.finished_at, 'HH24:MI:SS')
                  || ', took ' || clock(since(r.started_at) - since(r.finished_at)));
   ELSE
      say('Time', 'started ' || v_text || ', ' || clock(since(r.started_at)) || ' ago');
   END IF;
   IF r.mask_bank = 'N' THEN
      say('Bank details', 'kept (N): this run leaves the bank details of the payments as they are');
   END IF;

   -- The parts, in their order: how each one ended, or that it works now.
   v_text := NULL;
   FOR i IN 1 .. REGEXP_COUNT(c_parts, '[^ ]+') LOOP
      v_key := REGEXP_SUBSTR(c_parts, '[^ ]+', 1, i);
      SELECT MAX(status) KEEP (DENSE_RANK LAST ORDER BY step_id) INTO v_end
        FROM anon_meta.epf_step_log
       WHERE run_id = v_run AND phase = 'SLICE' AND object_name = v_key;
      IF v_end IS NOT NULL THEN
         v_text := v_text || CASE WHEN v_text IS NOT NULL THEN ', ' END || v_key || ' '
                || CASE v_end WHEN 'BEGIN' THEN CASE WHEN r.status = 'RUNNING' THEN 'working' ELSE 'not finished, undone' END
                              WHEN 'DONE' THEN 'done' WHEN 'SKIPPED' THEN 'done before'
                              WHEN 'BLOCK' THEN 'refused' ELSE LOWER(v_end) END;
      END IF;
   END LOOP;
   IF v_text IS NOT NULL THEN
      say('Parts', SUBSTR(v_text, 1, 180));
   END IF;

   -- Where the run is: the engine's own progress row.
   BEGIN
      SELECT * INTO p FROM anon_meta.epf_progress WHERE run_id = v_run;
      v_text := p.phase;
      IF p.stage IS NOT NULL THEN v_text := v_text || ' - ' || p.stage; END IF;
      IF NVL(p.items_total, 0) > 0 THEN
         v_text := v_text || ': ' || p.items_total || ' tables';
      END IF;
      say('Stage', v_text);
      IF r.status = 'RUNNING' THEN
         BEGIN
            EXECUTE IMMEDIATE q'[
               SELECT pct, time_remaining, opname
                 FROM (SELECT ROUND(100 * l.sofar / l.totalwork) AS pct, l.time_remaining,
                              l.opname || ' ' || LOWER(l.target) AS opname
                         FROM v$session s
                         JOIN v$session_longops l
                           ON (l.sid = s.sid AND l.serial# = s.serial#) OR l.qcsid = s.sid
                        WHERE s.module = :module
                          AND l.totalwork > 0 AND l.sofar < l.totalwork
                          AND l.start_time >= :since
                        ORDER BY l.start_time DESC)
                WHERE ROWNUM = 1]'
               INTO v_pct, v_left, v_op USING v_module, CAST(p.phase_started AS DATE) - 1 / 86400;
            say('Working on', SUBSTR(v_op, 1, 90));
            say('', 'its long statement: ' || v_pct || '% done, about ' || clock(v_left) || ' left (the database''s own estimate)');
         EXCEPTION
            WHEN OTHERS THEN
               NULL;   -- no long statement now, or no access to the views
         END;
      END IF;
   EXCEPTION
      WHEN NO_DATA_FOUND THEN
         NULL;   -- the run has not reached its first step
   END;

   -- The triggers of OPPAYMENTS this run disabled, and whether they are enabled again.
   SELECT COUNT(*), COUNT(enabled_at) INTO v_n, v_m FROM anon_meta.epf_trigger_state WHERE run_id = v_run;
   IF v_n > 0 THEN
      IF v_m = v_n THEN
         say('Triggers', v_n || ' of OPPAYMENTS disabled for the run, all enabled again');
      ELSE
         say('Triggers', (v_n - v_m) || ' of OPPAYMENTS disabled now by this run (of ' || v_n || '); enabled again at its end');
      END IF;
   END IF;

   -- The last thing the run wrote down.
   BEGIN
      SELECT * INTO s
        FROM (SELECT * FROM anon_meta.epf_step_log WHERE run_id = v_run ORDER BY step_id DESC)
       WHERE ROWNUM = 1;
      say('Last step', s.phase || ': ' || SUBSTR(s.object_name, 1, 70) || ' (' || s.status || '), written '
                       || clock(since(s.logged_at)) || ' ago');
   EXCEPTION
      WHEN NO_DATA_FOUND THEN
         NULL;
   END;

   IF r.status = 'RUNNING' AND v_seen THEN
      IF v_state = 'ACTIVE' THEN
         v_text := 'ACTIVE, ' || clock(v_call) || ' in its call';
         IF v_event IS NOT NULL THEN
            v_text := v_text || '; waits on: ' || SUBSTR(v_event, 1, 50) || ' (' || clock(v_wait) || ')';
         END IF;
      ELSE
         v_text := v_state || ', idle for ' || clock(v_call);
      END IF;
      say('Session', 'sid ' || v_sid || ', ' || v_text);
   END IF;
   DBMS_OUTPUT.PUT_LINE('');
END;
/
