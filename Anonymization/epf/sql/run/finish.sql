-- ============================================================================
-- run/finish - End a run that does not go on
-- ============================================================================
-- Sent to the worker session (as SYS) when the run stops between two of its
-- steps: CANCELLED when the run was not confirmed, STOPPED when Ctrl+C came
-- before its work began, NOINDEX (the run ends FAILED) when the index the
-- bulk hashes need could not be built (run/tune.sql). Nothing in OPPAYMENTS
-- has changed at that point.
--
--   @finish.sql <CANCELLED | STOPPED | NOINDEX>
--
-- Prints ANON_RESULT|OK, or ANON_RESULT|FAILED|<code>|<message>.
-- ============================================================================

SET ECHO OFF TAB OFF FEEDBACK OFF VERIFY OFF HEADING OFF PAGESIZE 0 LINESIZE 32767 TRIMOUT ON
SET SERVEROUTPUT ON SIZE UNLIMITED FORMAT WRAPPED
SET DEFINE ON
WHENEVER SQLERROR CONTINUE

DECLARE
   v_code  NUMBER;
   v_error VARCHAR2(4000);
BEGIN
   oppayments.epf_anon_engine.finish_run(CASE UPPER('&1') WHEN 'NOINDEX' THEN 'FAILED' ELSE UPPER('&1') END,
                                         CASE UPPER('&1') WHEN 'CANCELLED' THEN 'Not confirmed: nothing was changed.'
                                                          WHEN 'NOINDEX' THEN 'The index on payment(bulk_payment_id) could not be built: nothing was changed.'
                                                          ELSE 'Stopped on request before the work began: nothing was changed.' END);
   DBMS_OUTPUT.PUT_LINE('ANON_RESULT|OK');
EXCEPTION
   WHEN OTHERS THEN
      v_code  := SQLCODE;
      v_error := SQLERRM;
      DBMS_OUTPUT.PUT_LINE('ANON_RESULT|FAILED|' || v_code || '|' || REPLACE(v_error, CHR(10), ' '));
END;
/
