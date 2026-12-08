-- ============================================================================
-- E2c rehearsal: build and validate the reference maps on real data
-- ============================================================================
-- Inside a DRYRUN run, builds every domain's map in a savepoint, re-derives any
-- collision, counts per column (EPF_STEP_LOG phases REF_MAP, REF_RESOLVE and
-- REF_COUNT) the rows that would change or stay, then rolls everything back.
-- Target tables are only read.
-- Usage: @epf/sql/run_e2c_refs_rehearsal.sql OPPAYMENTS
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
   &epf_owner..epf_e2c_refs.rehearse(&epf_owner..epf_anon_engine.current_run_id);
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
