-- ============================================================================
-- run/count - The work of a dry run (read-only)
-- ============================================================================
-- Sent to the worker session (as SYS) after plan.sql, for a dry run. Each of
-- the nine parts counts what a run would change (its rehearsal, rolled back
-- whatever it tried) and the run ends COMPLETED. A part that would refuse is
-- said, and the others are still counted: the dry run then ends FAILED, with
-- every refusal in the step log. A stop request (stop.sql) ends it STOPPED
-- between two parts. Nothing in OPPAYMENTS changes.
--
-- Prints the engine's lines, then
--   ANON_RESULT|COMPLETED | STOPPED|<code>|<message> | FAILED|<code>|<message>
-- ============================================================================

SET ECHO OFF TAB OFF FEEDBACK OFF VERIFY OFF HEADING OFF PAGESIZE 0 LINESIZE 32767 TRIMOUT ON
SET SERVEROUTPUT ON SIZE UNLIMITED FORMAT WRAPPED
SET DEFINE ON
WHENEVER SQLERROR CONTINUE

DECLARE
   v_code   NUMBER;
   v_error  VARCHAR2(4000);
   v_status VARCHAR2(20);
BEGIN
   oppayments.epf_anon_engine.count_slices;
   oppayments.epf_anon_engine.finish_run('COMPLETED');
   DBMS_OUTPUT.PUT_LINE('ANON_RESULT|COMPLETED');
EXCEPTION
   WHEN OTHERS THEN
      v_code   := SQLCODE;
      v_error  := SQLERRM;
      v_status := CASE WHEN v_code = -20850 THEN 'STOPPED' ELSE 'FAILED' END;
      oppayments.epf_anon_engine.finish_run(v_status, v_error);
      DBMS_OUTPUT.PUT_LINE('ANON_RESULT|' || v_status || '|' || v_code || '|' || REPLACE(v_error, CHR(10), ' '));
END;
/
