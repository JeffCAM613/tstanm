-- ============================================================================
-- run/recover - A run whose session was lost
-- ============================================================================
-- The engine enables the triggers of OPPAYMENTS again on every way out of a
-- run - a failure and a stop included - but not when its own session is lost
-- (the connection broken, the window closed). Sent by the wrapper
-- (run_epf_anonymization.sh) to its monitor session (as SYS) when that
-- happens; can be run by hand as SYS, from any host that reaches the database:
--
--   sqlplus sys@<database> as sysdba @epf/sql/run/recover.sql <run id>
--
-- It changes nothing while the run's session is still in the database: a lost
-- connection does not stop a call that is under way, and the run then ends by
-- itself, its triggers enabled again. Otherwise it records the run FAILED
-- when it is still RUNNING, and enables again exactly the triggers the run
-- disabled and did not enable (anon_meta.epf_trigger_state) - a trigger that
-- was disabled before the run stays disabled. The undo settings a run changed
-- for its work (run/tune.sql) are put back too, and the index it built on
-- PAYMENT is dropped, once no run works.
--
-- Prints ANON_RECOVER|<ACTIVE | ENDED>|<runs ended>|<triggers enabled>|<triggers that could not be>
--        and tune.sql's ANON_TUNE|UNDO|... and ANON_TUNE|INDEX|... lines
-- ============================================================================

SET ECHO OFF TAB OFF FEEDBACK OFF VERIFY OFF HEADING OFF PAGESIZE 0 LINESIZE 32767 TRIMOUT ON
SET SERVEROUTPUT ON SIZE UNLIMITED FORMAT WRAPPED
SET DEFINE ON
WHENEVER SQLERROR CONTINUE

DECLARE
   v_run     NUMBER := TO_NUMBER('&1');
   v_active  NUMBER;
   v_ended   NUMBER;
   v_enabled NUMBER;
   v_failed  NUMBER;
BEGIN
   -- The run's session names it in its module (epf_anon_engine.start_run). A
   -- session that was killed may stay listed a moment, KILLED: it works no more.
   SELECT COUNT(*) INTO v_active FROM v$session
    WHERE module = 'EPF E-' || LPAD(v_run, 6, '0') AND status <> 'KILLED';
   IF v_active > 0 THEN
      DBMS_OUTPUT.PUT_LINE('ANON_RECOVER|ACTIVE|0|0|0');
      RETURN;
   END IF;

   UPDATE anon_meta.epf_run
      SET status      = 'FAILED',
          finished_at = SYSTIMESTAMP,
          error_text  = 'The session of the run was lost; the run was ended by run/recover.sql.'
    WHERE run_id = v_run AND status = 'RUNNING';
   v_ended := SQL%ROWCOUNT;
   COMMIT;

   oppayments.epf_anon_engine.enable_triggers(v_run, v_enabled, v_failed);
   DBMS_OUTPUT.PUT_LINE('ANON_RECOVER|ENDED|' || v_ended || '|' || v_enabled || '|' || v_failed);
END;
/

-- The undo settings and the index, unless a run still works.
@@tune.sql OFF &1 1024
