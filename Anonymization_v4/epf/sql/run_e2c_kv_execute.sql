-- ============================================================================
-- E2c key/value apply (E2C_EXEC)
-- ============================================================================
-- Run as SYS only after run_e2c_kv_rehearsal.sql has been reviewed.
-- Usage: @epf/sql/run_e2c_kv_execute.sql ANON_META OPPAYMENTS Y|N
--   Y  empty the PAYMENT_BANK_DETAILS keys    N  keep them (run reports INCOMPLETE)
-- There is no default for the third argument.
--
-- The four key/value tables have no UPDATE trigger, so there is no trigger
-- guard; the package refuses to run if one is enabled. The whole change is one
-- transaction and rolls back on any error.
-- ============================================================================

DEFINE meta_owner = &1
DEFINE epf_owner = &2
DEFINE mask_bank = &3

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
   &epf_owner..epf_anon_engine.start_run('E2C_EXEC');
   &epf_owner..epf_anon_engine.preflight;
   &epf_owner..epf_anon_engine.execute_e2c_keyvalue('&mask_bank');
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
      DBMS_OUTPUT.PUT_LINE('EPF_RESULT|FAILED|' || v_code || '|'
                           || REPLACE(v_error, CHR(10), ' '));
      RAISE;
END;
/
