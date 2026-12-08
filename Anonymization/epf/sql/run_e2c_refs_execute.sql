-- ============================================================================
-- E2c reference translation apply (E2C_EXEC) with application-trigger guard
-- ============================================================================
-- Run as SYS only after run_e2c_refs_rehearsal.sql has been reviewed.
-- Usage: @epf/sql/run_e2c_refs_execute.sql ANON_META OPPAYMENTS
--
-- PAYMENT and BULK_PAYMENT carry application UPDATE triggers that write to
-- OP (histo_reglement, import_operation) and workflow tables, and the bulk
-- trigger reads EXTERNAL_ID. E2c must not fire them, so the enabled UPDATE
-- triggers on the E2c tables are disabled for the apply and re-enabled
-- afterwards, also on failure. ALTER TRIGGER commits, so this guard lives
-- outside the single E2c transaction. Their names are written to EPF_STEP_LOG
-- (phase TRIGGER) so they can be re-enabled by hand if the session is lost.
-- ============================================================================

DEFINE meta_owner = &1
DEFINE epf_owner = &2

SET SERVEROUTPUT ON SIZE UNLIMITED FORMAT WRAPPED
SET FEEDBACK OFF
SET VERIFY OFF
SET ECHO OFF
SET DEFINE ON
WHENEVER SQLERROR EXIT SQL.SQLCODE

DECLARE
   c_owner    CONSTANT VARCHAR2(128) := UPPER('&epf_owner');
   TYPE t_names IS TABLE OF VARCHAR2(128);
   v_owners   t_names := t_names();
   v_triggers t_names := t_names();
   v_error    VARCHAR2(4000);
   v_code     NUMBER;
   v_run_id   NUMBER;
   v_left     PLS_INTEGER;

   PROCEDURE log_trigger(p_status IN VARCHAR2, p_message IN VARCHAR2) IS
      PRAGMA AUTONOMOUS_TRANSACTION;
      v_count PLS_INTEGER := v_triggers.COUNT;
   BEGIN
      INSERT INTO &meta_owner..epf_step_log
         (run_id, step_id, phase, object_name, rule, status, rows_affected, message)
      VALUES (v_run_id, &meta_owner..seq_epf_step_log.NEXTVAL, 'TRIGGER',
              c_owner || ' E2c reference tables', 'TRANSLATE', p_status, v_count,
              SUBSTR(p_message, 1, 4000));
      COMMIT;
   END log_trigger;

   FUNCTION trigger_list RETURN VARCHAR2 IS
      v_list VARCHAR2(4000);
   BEGIN
      FOR i IN 1 .. v_triggers.COUNT LOOP
         v_list := v_list || CASE WHEN i > 1 THEN ',' END
                || v_owners(i) || '.' || v_triggers(i);
      END LOOP;
      RETURN v_list;
   END trigger_list;

   PROCEDURE enable_triggers IS
   BEGIN
      FOR i IN 1 .. v_triggers.COUNT LOOP
         BEGIN
            EXECUTE IMMEDIATE 'ALTER TRIGGER "' || v_owners(i) || '"."'
                           || v_triggers(i) || '" ENABLE';
         EXCEPTION
            WHEN OTHERS THEN
               DBMS_OUTPUT.PUT_LINE('EPF_TRIGGER|ENABLE_FAILED|' || v_owners(i) || '.'
                                    || v_triggers(i) || '|' || SQLERRM);
         END;
      END LOOP;
   END enable_triggers;
BEGIN
   &epf_owner..epf_anon_engine.start_run('E2C_EXEC');
   v_run_id := &epf_owner..epf_anon_engine.current_run_id;
   &epf_owner..epf_anon_engine.preflight;

   SELECT owner, trigger_name
     BULK COLLECT INTO v_owners, v_triggers
     FROM dba_triggers
    WHERE table_owner = c_owner
      AND table_name IN ('PAYMENT', 'BULK_PAYMENT', 'ADMIN_TEMPLATE', 'PAYMENT_ADDITIONAL_INFO',
                         'BULK_PAYMENT_ADDITIONAL_INFO', 'IMPORT_AUDIT', 'IMPORT_AUDIT_MESSAGES',
                         'IMPORT_AUDIT_ERROR', 'NOTIFICATION_EXECUTION', 'REST_API_CLIENT_MESSAGE',
                         'TRANSMISSION_EXECUTION_AUDIT', 'FILE_DISPATCHING',
                         'CONFIRMATION_EXCHANGE_AUDIT', 'FILE_INTEGRATION')
      AND status = 'ENABLED'
      AND triggering_event LIKE '%UPDATE%'
    ORDER BY owner, trigger_name;

   log_trigger('DISABLING', 'Re-enable these if the run is interrupted: ' || trigger_list);
   FOR i IN 1 .. v_triggers.COUNT LOOP
      EXECUTE IMMEDIATE 'ALTER TRIGGER "' || v_owners(i) || '"."'
                     || v_triggers(i) || '" DISABLE';
   END LOOP;
   DBMS_OUTPUT.PUT_LINE('EPF_TRIGGER|DISABLED|' || v_triggers.COUNT || '|' || trigger_list);

   BEGIN
      &epf_owner..epf_anon_engine.execute_e2c_refs;
   EXCEPTION
      WHEN OTHERS THEN
         v_error := SUBSTR(SQLERRM, 1, 4000);
         enable_triggers;
         log_trigger('ENABLED', 'Re-enabled after failed apply: ' || trigger_list);
         RAISE_APPLICATION_ERROR(-20940, v_error);
   END;

   enable_triggers;
   v_left := 0;
   FOR i IN 1 .. v_triggers.COUNT LOOP
      SELECT v_left + COUNT(*) INTO v_left
        FROM dba_triggers
       WHERE owner = v_owners(i) AND trigger_name = v_triggers(i) AND status <> 'ENABLED';
   END LOOP;
   IF v_left > 0 THEN
      log_trigger('ERROR', v_left || ' trigger(s) still disabled: ' || trigger_list);
      RAISE_APPLICATION_ERROR(-20941,
         v_left || ' application trigger(s) could not be re-enabled; see EPF_STEP_LOG.');
   END IF;
   log_trigger('ENABLED', 'Re-enabled: ' || trigger_list);
   DBMS_OUTPUT.PUT_LINE('EPF_TRIGGER|ENABLED|' || v_triggers.COUNT);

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
