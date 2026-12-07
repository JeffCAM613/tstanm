-- ============================================================================
-- E2c key/value rehearsal: unknown-key check and counts per key group
-- ============================================================================
-- Inside a DRYRUN run, blocks on a populated value under a key the inventory
-- does not know, then counts per key group (EPF_STEP_LOG phases KV_KEYS and
-- KV_COUNT) the values E2c would empty. Nothing is written.
-- Usage: @epf/sql/run_e2c_kv_rehearsal.sql OPPAYMENTS Y|N
--   Y  empty the PAYMENT_BANK_DETAILS keys    N  keep them (run reports INCOMPLETE)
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
   &epf_owner..epf_e2c_keyvalue.rehearse(&epf_owner..epf_anon_engine.current_run_id, '&mask_bank');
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
