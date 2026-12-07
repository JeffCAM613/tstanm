-- ============================================================================
-- run/start - Open a run
-- ============================================================================
-- Sent by the wrapper (run_epf_anonymization.sh) to its worker session (as
-- SYS), once the engine is installed and the inventory loaded and checked.
-- The run then exists in anon_meta.epf_run, and the session's module names it
-- (EPF E-000123).
--
--   @start.sql <EXECUTE | DRYRUN> <y | n>
--
-- y empties the bank details (bank, branch and account numbers, clearing
-- codes) of the payments; n keeps them, and the run is INCOMPLETE.
--
-- A run still RUNNING on this database whose session is gone (the window
-- closed, the connection lost) is ended first, FAILED, and the triggers it
-- disabled are enabled again.
--
-- Prints
--   ANON_RECOVER|ENDED|1|<triggers enabled>|<triggers that could not be>   for each such run
--   ANON_RUN|<run id>|<tool version>
--   ANON_RESULT|OK                        or ANON_RESULT|FAILED|<code>|<message>
-- ============================================================================

SET ECHO OFF TAB OFF FEEDBACK OFF VERIFY OFF HEADING OFF PAGESIZE 0 LINESIZE 32767 TRIMOUT ON
SET SERVEROUTPUT ON SIZE UNLIMITED FORMAT WRAPPED
SET DEFINE ON
WHENEVER SQLERROR CONTINUE

DECLARE
   v_code    NUMBER;
   v_error   VARCHAR2(4000);
   v_alive   NUMBER;
   v_enabled NUMBER;
   v_failed  NUMBER;
BEGIN
   FOR r IN (SELECT run_id FROM anon_meta.epf_run
              WHERE status = 'RUNNING' AND db_name = SYS_CONTEXT('USERENV', 'DB_NAME')) LOOP
      SELECT COUNT(*) INTO v_alive FROM v$session WHERE module = 'EPF E-' || LPAD(r.run_id, 6, '0');
      IF v_alive = 0 THEN
         UPDATE anon_meta.epf_run
            SET status = 'FAILED', finished_at = SYSTIMESTAMP,
                error_text = 'The session of the run was lost; the run was ended when the next one started.'
          WHERE run_id = r.run_id AND status = 'RUNNING';
         COMMIT;
         oppayments.epf_anon_engine.enable_triggers(r.run_id, v_enabled, v_failed);
         DBMS_OUTPUT.PUT_LINE('ANON_RECOVER|ENDED|1|' || v_enabled || '|' || v_failed);
      END IF;
   END LOOP;

   oppayments.epf_anon_engine.start_run(UPPER('&1'));
   oppayments.epf_anon_engine.set_mask(UPPER('&2'));
   DBMS_OUTPUT.PUT_LINE('ANON_RUN|' || oppayments.epf_anon_engine.current_run_id
                     || '|' || oppayments.epf_anon_engine.tool_version);
   DBMS_OUTPUT.PUT_LINE('ANON_RESULT|OK');
EXCEPTION
   WHEN OTHERS THEN
      v_code  := SQLCODE;
      v_error := SQLERRM;
      IF oppayments.epf_anon_engine.current_run_id IS NOT NULL THEN
         oppayments.epf_anon_engine.finish_run('FAILED', v_error);
      END IF;
      DBMS_OUTPUT.PUT_LINE('ANON_RESULT|FAILED|' || v_code || '|' || REPLACE(v_error, CHR(10), ' '));
END;
/
