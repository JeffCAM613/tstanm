-- ============================================================================
-- EPF wrapper precheck (read-only): the gate before a rehearsal or an apply
-- ============================================================================
-- Usage: sqlplus -s / as sysdba @epf/sql/precheck_epf.sql ANON_META OPPAYMENTS </dev/null
-- Prints EPF_PRECHECK|<name>|<value>|<OK|FAIL> and ends with EPF_PRECHECK_RESULT|PASS or
-- EPF_PRECHECK_RESULT|FAIL. FAIL means: do not start a run.
--   - no EPF run is marked RUNNING (a crashed run must be inspected first)
--   - no open transaction on the instance
--   - every OPPAYMENTS trigger is ENABLED and VALID (a failed run can leave one disabled)
--   - the engine and the eight slice packages are installed and VALID
--   - PAYMENT has an index led by BULK_PAYMENT_ID: the application's bulk hash function reads the payments of one
--     bulk per call, and without the index it scans PAYMENT once per bulk (a copy imported without its secondary
--     indexes must get them first)
--   - the OP anonymization completed (a completed OP EXECUTE run and a non-empty code_map)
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
   c_meta CONSTANT VARCHAR2(128) := UPPER('&meta_owner');
   c_epf  CONSTANT VARCHAR2(128) := UPPER('&epf_owner');
   v_n    NUMBER;
   v_fail PLS_INTEGER := 0;

   PROCEDURE report(p_name VARCHAR2, p_value VARCHAR2, p_ok BOOLEAN) IS
   BEGIN
      IF NOT p_ok THEN
         v_fail := v_fail + 1;
      END IF;
      DBMS_OUTPUT.PUT_LINE('EPF_PRECHECK|' || p_name || '|' || p_value || '|' || CASE WHEN p_ok THEN 'OK' ELSE 'FAIL' END);
   END report;
BEGIN
   EXECUTE IMMEDIATE 'SELECT COUNT(*) FROM ' || c_meta || '.epf_run WHERE status = ''RUNNING''' INTO v_n;
   report('running_epf_runs', v_n, v_n = 0);

   SELECT COUNT(*) INTO v_n FROM v$transaction;
   report('open_transactions', v_n, v_n = 0);

   SELECT COUNT(*) INTO v_n FROM dba_triggers t WHERE t.table_owner = c_epf AND t.status <> 'ENABLED';
   report('disabled_triggers', v_n, v_n = 0);

   -- An INVALID trigger is not ours (a restore without OP's grants, for example): the slices disable
   -- the triggers they must not fire, so it does not stop the run, but the application is broken until fixed.
   SELECT COUNT(*) INTO v_n
     FROM dba_triggers t JOIN dba_objects o
       ON o.owner = t.owner AND o.object_name = t.trigger_name AND o.object_type = 'TRIGGER'
    WHERE t.table_owner = c_epf AND t.status = 'ENABLED' AND o.status <> 'VALID';
   DBMS_OUTPUT.PUT_LINE('EPF_PRECHECK|invalid_triggers|' || v_n || '|' || CASE WHEN v_n = 0 THEN 'OK' ELSE 'WARN: invalid triggers (compile errors, e.g. missing grants on OP objects); the anonymization does not need them' END);

   SELECT COUNT(DISTINCT object_name) INTO v_n
     FROM dba_objects
    WHERE owner = c_epf AND object_type = 'PACKAGE BODY' AND status = 'VALID'
      AND object_name IN ('EPF_ANON_ENGINE', 'EPF_A3_SYNTHETIC', 'EPF_E2B_CODES', 'EPF_E2B_BIC', 'EPF_E2C_REFS',
                          'EPF_E2C_KEYVALUE', 'EPF_E2D_NULLOUT', 'EPF_E2D_LABELS', 'EPF_E2D_TEXT', 'EPF_E2E');
   report('valid_packages_of_10', v_n, v_n = 10);

   SELECT COUNT(*) INTO v_n
     FROM dba_ind_columns
    WHERE index_owner = c_epf AND table_name = 'PAYMENT' AND column_name = 'BULK_PAYMENT_ID' AND column_position = 1;
   report('payment_index_on_bulk_payment_id', v_n, v_n > 0);

   BEGIN
      EXECUTE IMMEDIATE 'SELECT COUNT(*) FROM (SELECT status, db_name FROM (SELECT status, db_name FROM ' || c_meta
         || '.anon_run WHERE run_mode = ''EXECUTE'' ORDER BY run_id DESC) WHERE ROWNUM = 1) WHERE status = ''COMPLETED'' AND db_name = :1'
         INTO v_n USING SYS_CONTEXT('USERENV', 'DB_NAME');
      report('op_latest_execute_completed', v_n, v_n = 1);
      EXECUTE IMMEDIATE 'SELECT COUNT(*) FROM ' || c_meta || '.code_map WHERE id_applied = ''Y''' INTO v_n;
      report('op_code_map_rows', v_n, v_n > 0);
   EXCEPTION
      WHEN OTHERS THEN
         report('op_state', SUBSTR(SQLERRM, 1, 80), FALSE);
   END;

   DBMS_OUTPUT.PUT_LINE('EPF_PRECHECK_RESULT|' || CASE WHEN v_fail = 0 THEN 'PASS' ELSE 'FAIL' END);
END;
/
EXIT
