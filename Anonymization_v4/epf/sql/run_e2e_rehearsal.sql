-- ============================================================================
-- E2e rehearsal: REVIEW guard, INERT placeholders, RESET passwords, HASH rows
-- ============================================================================
-- Inside a DRYRUN run, stops if a REVIEW column holds a value and counts (EPF_STEP_LOG
-- phases REVIEW_CHECK, INERT_COUNT, RESET_COUNT, HASH_CHECK) what E2e would change. After
-- a successful apply every count is 0. Nothing is written; no value is logged.
-- Usage: @epf/sql/run_e2e_rehearsal.sql OPPAYMENTS
-- ============================================================================

DEFINE epf_owner = &1

SET SERVEROUTPUT ON SIZE UNLIMITED FORMAT WRAPPED
SET FEEDBACK OFF
SET VERIFY OFF
SET ECHO OFF
SET DEFINE ON
WHENEVER SQLERROR EXIT SQL.SQLCODE

DECLARE
   v_error VARCHAR2(4000);
   v_code  NUMBER;
BEGIN
   &epf_owner..epf_anon_engine.start_run('DRYRUN');
   &epf_owner..epf_anon_engine.preflight;
   &epf_owner..epf_e2e.rehearse(&epf_owner..epf_anon_engine.current_run_id);
   &epf_owner..epf_anon_engine.finish_run('COMPLETED');
EXCEPTION
   WHEN OTHERS THEN
      v_code := SQLCODE;
      v_error := SUBSTR(SQLERRM, 1, 4000);
      ROLLBACK;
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
