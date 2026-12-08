-- ============================================================================
-- EPF run summary (read-only): runs in an id range, their steps, and what is left to change
-- ============================================================================
-- Usage: sqlplus -s / as sysdba @epf/sql/summary_epf_runs.sql ANON_META <first_run_id> <last_run_id> </dev/null
-- Prints one line per run, then EPF_SUMMARY|BLOCKED_OR_ERROR|<n> (steps with status BLOCK or
-- ERROR) and EPF_SUMMARY|REMAINING|<n>: the values the rehearsal runs in the range would still
-- change (phases NULL_COUNT, LABEL_COUNT not DONE, TEXT_COUNT, INERT_COUNT, RESET_COUNT, HASH_CHECK).
-- REMAINING is meaningful for the E2d and E2e rehearsals; after an apply it must be 0.
-- ============================================================================

DEFINE meta_owner = &1
DEFINE first_run = &2
DEFINE last_run = &3

SET FEEDBACK OFF
SET VERIFY OFF
SET PAGESIZE 0
SET LINESIZE 200
SET TRIMSPOOL ON
SET SERVEROUTPUT ON SIZE UNLIMITED FORMAT WRAPPED
WHENEVER SQLERROR EXIT SQL.SQLCODE

DECLARE
   c_meta CONSTANT VARCHAR2(128) := UPPER('&meta_owner');
   v_n    NUMBER;
BEGIN
   DECLARE
      TYPE t_cur IS REF CURSOR;
      c       t_cur;
      v_id    NUMBER;
      v_mode  VARCHAR2(20);
      v_stat  VARCHAR2(20);
      v_start VARCHAR2(20);
      v_min   NUMBER;
      v_steps NUMBER;
   BEGIN
      OPEN c FOR 'SELECT r.run_id, r.run_mode, r.status, TO_CHAR(r.started_at, ''HH24:MI:SS''),'
         || ' ROUND((CAST(NVL(r.finished_at, SYSTIMESTAMP) AS DATE) - CAST(r.started_at AS DATE)) * 1440, 1),'
         || ' (SELECT COUNT(*) FROM ' || c_meta || '.epf_step_log s WHERE s.run_id = r.run_id)'
         || ' FROM ' || c_meta || '.epf_run r WHERE r.run_id BETWEEN &first_run AND &last_run ORDER BY r.run_id';
      LOOP
         FETCH c INTO v_id, v_mode, v_stat, v_start, v_min, v_steps;
         EXIT WHEN c%NOTFOUND;
         DBMS_OUTPUT.PUT_LINE('EPF_SUMMARY|RUN|' || v_id || '|' || v_mode || '|' || v_stat || '|start ' || v_start || '|minutes ' || v_min || '|steps ' || v_steps);
      END LOOP;
      CLOSE c;
   END;
   EXECUTE IMMEDIATE 'SELECT COUNT(*) FROM ' || c_meta || '.epf_step_log WHERE run_id BETWEEN &first_run AND &last_run AND status IN (''BLOCK'', ''ERROR'')' INTO v_n;
   DBMS_OUTPUT.PUT_LINE('EPF_SUMMARY|BLOCKED_OR_ERROR|' || v_n);
   EXECUTE IMMEDIATE 'SELECT NVL(SUM(rows_affected), 0) FROM ' || c_meta || '.epf_step_log WHERE run_id BETWEEN &first_run AND &last_run'
      || ' AND status NOT IN (''DONE'', ''SKIPPED'', ''DISABLED'') AND (phase IN (''NULL_COUNT'', ''TEXT_COUNT'', ''INERT_COUNT'', ''RESET_COUNT'', ''HASH_CHECK'')'
      || ' OR (phase = ''LABEL_COUNT''))' INTO v_n;
   DBMS_OUTPUT.PUT_LINE('EPF_SUMMARY|REMAINING|' || v_n);
END;
/
EXIT
