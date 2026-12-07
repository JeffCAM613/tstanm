-- ============================================================================
-- run/apply - Anonymize
-- ============================================================================
-- Sent to the worker session (as SYS) after plan.sql and the confirmation,
-- for a run. Disables the UPDATE triggers of OPPAYMENTS (each one recorded in
-- anon_meta.epf_trigger_state first), applies the nine parts in order - each
-- one a transaction of its own, a part done by an earlier run skipped -
-- enables those triggers again and ends the run COMPLETED.
--
-- The triggers are enabled again on every way out: a failure (FAILED) and a
-- stop request (STOPPED, between two parts) included. The parts done stay
-- done, and a new run resumes from the first part not done.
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
   oppayments.epf_anon_engine.apply_slices;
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
