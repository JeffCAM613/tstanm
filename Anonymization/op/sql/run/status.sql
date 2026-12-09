-- ============================================================================
-- run/status - Is the run going, and where is it? (read-only)
-- ============================================================================
-- For a second window while a run works, or when the live view of the wrapper
-- has stopped: the run in a few lines of words. It changes nothing and shows
-- counts and names of tables and columns only - never an identifier. The
-- times of the day are the database's.
--
--   sqlplus sys@<database> as sysdba @op/sql/run/status.sql [run id]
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
   v_arg      VARCHAR2(40) := TRIM('&1');
   v_run      NUMBER;
   v_label    VARCHAR2(20);
   v_module   VARCHAR2(30);
   r          anon_meta.anon_run%ROWTYPE;
   p          anon_meta.anon_progress%ROWTYPE;
   s          anon_meta.anon_step_log%ROWTYPE;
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
      SELECT MAX(run_id) INTO v_run FROM anon_meta.anon_run;
   ELSE
      v_run := TO_NUMBER(REGEXP_REPLACE(v_arg, '^[Rr]-?', ''));
   END IF;
   IF v_run IS NULL THEN
      DBMS_OUTPUT.PUT_LINE(' No run in ANON_META.');
      RETURN;
   END IF;
   v_label  := 'R-' || LPAD(v_run, 6, '0');
   v_module := 'ANON ' || v_label;

   BEGIN
      SELECT * INTO r FROM anon_meta.anon_run WHERE run_id = v_run;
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
   DBMS_OUTPUT.PUT_LINE(' OP anonymization - run ' || v_label || ' (' || r.run_mode || ') on ' || r.db_name);
   DBMS_OUTPUT.PUT_LINE(' ' || RPAD('-', 77, '-'));

   -- The run's own session names it in its module (anon_engine.start_run).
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
         say('', 'Run op/sql/run/recover.sql ' || v_run || ' as SYS: it ends the run and enables the triggers of OP again.');
      ELSIF v_state = 'ACTIVE' THEN
         say('Verdict', 'RUNNING and alive: its session is working.');
      ELSE
         say('Verdict', 'RUNNING, its session is connected but idle now: between two steps, or the wrapper waits for YES.');
         say('', 'If the wrapper window was closed, run op/sql/run/recover.sql ' || v_run || ' as SYS.');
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

   -- Where the run is: the engine's own progress row.
   BEGIN
      SELECT * INTO p FROM anon_meta.anon_progress WHERE run_id = v_run;
      v_text := p.phase;
      IF p.stage IS NOT NULL THEN v_text := v_text || ' - ' || p.stage; END IF;
      IF NVL(p.items_total, 0) > 0 THEN
         v_text := v_text || ': ' || p.items_done || ' of ' || p.items_total;
         IF NVL(p.weight_total, 0) > 0 THEN
            v_text := v_text || ' (' || ROUND(100 * p.weight_done / p.weight_total) || '% of the work)';
         END IF;
      END IF;
      say('Stage', v_text);
      IF r.status = 'RUNNING' AND p.object_name IS NOT NULL THEN
         say('Working on', SUBSTR(p.object_name, 1, 90) || ', for ' || clock(since(p.object_started)));
         BEGIN
            EXECUTE IMMEDIATE q'[
               SELECT pct, time_remaining, opname
                 FROM (SELECT ROUND(100 * l.sofar / l.totalwork) AS pct, l.time_remaining, l.opname
                         FROM v$session s
                         JOIN v$session_longops l
                           ON (l.sid = s.sid AND l.serial# = s.serial#) OR l.qcsid = s.sid
                        WHERE s.module = :module
                          AND l.totalwork > 0 AND l.sofar < l.totalwork
                          AND l.start_time >= :since
                        ORDER BY l.totalwork DESC)
                WHERE ROWNUM = 1]'
               INTO v_pct, v_left, v_op USING v_module, CAST(p.object_started AS DATE) - 1 / 86400;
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

   -- The last thing the run wrote down.
   BEGIN
      SELECT * INTO s
        FROM (SELECT * FROM anon_meta.anon_step_log WHERE run_id = v_run ORDER BY step_id DESC)
       WHERE ROWNUM = 1;
      say('Last step', s.phase || ': ' || SUBSTR(s.object_name, 1, 70) || ' (' || s.status || '), written ' || clock(since(s.logged_at)) || ' ago');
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
