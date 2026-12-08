-- ============================================================================
-- E2d NULL_OUT rehearsal: column check, counts, and timed LOB samples
-- ============================================================================
-- Inside a DRYRUN run, blocks on a column that cannot be emptied safely, counts
-- per column (EPF_STEP_LOG phase NULL_COUNT) the values E2d would empty, and
-- empties and rolls back a small sample of each LOB table to estimate its time
-- (phase NULL_SAMPLE). No data is kept.
-- Usage: @epf/sql/run_e2d_nullout_rehearsal.sql OPPAYMENTS Y|N
-- ============================================================================

DEFINE epf_owner = &1
DEFINE mask_bank = &2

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
   &epf_owner..epf_e2d_nullout.rehearse(&epf_owner..epf_anon_engine.current_run_id, '&mask_bank');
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
      DBMS_OUTPUT.PUT_LINE('EPF_RESULT|FAILED|' || v_code || '|'
                           || REPLACE(v_error, CHR(10), ' '));
      RAISE;
END;
/
