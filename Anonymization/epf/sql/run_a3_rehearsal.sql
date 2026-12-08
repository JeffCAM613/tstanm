-- ============================================================================
-- A3 map rehearsal: time map generation and validation on real data
-- ============================================================================
-- Builds and validates every A3 synthetic map inside a DRYRUN run, records
-- per-step timings in EPF_STEP_LOG (phases MAP, UNIQUE, COLLISION, REHEARSAL),
-- then rolls the maps back. It reads PAYMENT and REF_BANK_ACCOUNT but never
-- locks or updates them, and never disables triggers.
-- Usage: @epf/sql/run_a3_rehearsal.sql OPPAYMENTS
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
   &epf_owner..epf_a3_synthetic.rehearse_maps(&epf_owner..epf_anon_engine.current_run_id);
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
