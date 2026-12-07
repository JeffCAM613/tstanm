-- ============================================================================
-- E2e apply (E2E_EXEC): INERT placeholders, RESET passwords, remaining HASH rows
-- ============================================================================
-- Run as SYS only after run_e2e_rehearsal.sql has been reviewed.
-- Usage: @epf/sql/run_e2e_execute.sql OPPAYMENTS
-- The tables have no UPDATE trigger, so there is no trigger guard; the package refuses
-- to run if one is enabled. One transaction, rolled back on any error.
-- ============================================================================

DEFINE epf_owner = &1

SET SERVEROUTPUT ON SIZE UNLIMITED FORMAT WRAPPED
SET FEEDBACK OFF
SET VERIFY OFF
SET ECHO OFF
SET DEFINE ON
WHENEVER SQLERROR EXIT SQL.SQLCODE

-- The hash function of the application builds a literal statement per row: share cursors.
ALTER SESSION SET cursor_sharing = FORCE;

DECLARE
   v_error VARCHAR2(4000);
   v_code  NUMBER;
BEGIN
   &epf_owner..epf_anon_engine.start_run('E2E_EXEC');
   &epf_owner..epf_anon_engine.preflight;
   &epf_owner..epf_anon_engine.execute_e2e;
   &epf_owner..epf_anon_engine.finish_run('COMPLETED');
EXCEPTION
   WHEN OTHERS THEN
      v_code := SQLCODE;
      v_error := SUBSTR(SQLERRM, 1, 4000);
      IF &epf_owner..epf_anon_engine.current_run_id IS NOT NULL THEN
         BEGIN
            &epf_owner..epf_anon_engine.finish_run('FAILED', v_error);
         EXCEPTION
            WHEN OTHERS THEN
               DBMS_OUTPUT.PUT_LINE('EPF_RESULT|FAIL_RECORD|' || SQLCODE || '|'
                                    || REPLACE(SUBSTR(SQLERRM, 1, 500), CHR(10), ' '));
         END;
      END IF;
      DBMS_OUTPUT.PUT_LINE('EPF_RESULT|FAILED|' || v_code || '|' || REPLACE(v_error, CHR(10), ' '));
      RAISE;
END;
/
