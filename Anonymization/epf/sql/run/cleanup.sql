-- ============================================================================
-- run/cleanup - The tool taken out of OPPAYMENTS
-- ============================================================================
-- Sent by the wrapper (run_epf_anonymization.sh --cleanup) as SYS once the work
-- on the copy is done; can be run by hand as SYSDBA, in the pluggable database
-- of OPPAYMENTS when there is one:
--
--   sqlplus sys@<database> as sysdba @epf/sql/run/cleanup.sql
--
-- Drops the ten packages of the tool from OPPAYMENTS and revokes the
-- privileges the tool gave OPPAYMENTS: every one it holds on objects of
-- ANON_META, and those anon_meta.epf_grant lists (SYS.DBMS_CRYPTO, the OP
-- tables part 60 reads, the views the batches are sized from). A privilege
-- OPPAYMENTS held before the tool stays.
-- ANON_META keeps the runs, their checks and their maps: the record of what
-- was done to this copy. A next run installs the tool again.
--
-- It changes nothing while a run works, or while a run left work to
-- run/recover.sql, which needs the engine: a run still RUNNING, a trigger it
-- disabled still disabled, the undo settings it changed not put back or the
-- index it built on PAYMENT not dropped (anon_meta.epf_tune).
--
-- Prints ANON_CLEANUP|BLOCKED|<WORKING | RUNNING | TRIGGERS | UNDO>|<run id>
--     or ANON_CLEANUP|DROPPED|<package>              one line per package
--        ANON_CLEANUP|REVOKED|<privilege>|<object>   one line per privilege
--        ANON_CLEANUP|FAILED|<object>|<error>        one line per failure
--        ANON_CLEANUP|DONE|<dropped>|<revoked>|<failed>
-- ============================================================================

SET ECHO OFF TAB OFF FEEDBACK OFF VERIFY OFF HEADING OFF PAGESIZE 0 LINESIZE 32767 TRIMOUT ON
SET SERVEROUTPUT ON SIZE UNLIMITED FORMAT WRAPPED
SET DEFINE OFF
WHENEVER SQLERROR EXIT FAILURE

DECLARE
   c_owner CONSTANT VARCHAR2(30) := 'OPPAYMENTS';
   c_meta  CONSTANT VARCHAR2(30) := 'ANON_META';
   TYPE t_names IS TABLE OF VARCHAR2(30);
   -- The engine last: the parts do not depend on one another.
   c_packages CONSTANT t_names := t_names(
      'EPF_E2E', 'EPF_E2D_TEXT', 'EPF_E2D_LABELS', 'EPF_E2D_NULLOUT', 'EPF_E2C_KEYVALUE',
      'EPF_E2C_REFS', 'EPF_E2B_BIC', 'EPF_E2B_CODES', 'EPF_A3_SYNTHETIC', 'EPF_ANON_ENGINE');
   v_cursor  SYS_REFCURSOR;
   v_sql     VARCHAR2(1000);
   v_obj     VARCHAR2(128);
   v_name    VARCHAR2(128);
   v_priv    VARCHAR2(40);
   v_ledger  PLS_INTEGER;
   v_n       PLS_INTEGER;
   v_dropped PLS_INTEGER := 0;
   v_revoked PLS_INTEGER := 0;
   v_failed  PLS_INTEGER := 0;

   -- The run the query finds, 0 for one it does not name; NULL when it finds
   -- none, or when ANON_META has no such table (no run here yet).
   FUNCTION run_of(p_sql IN VARCHAR2) RETURN NUMBER IS
      v_run NUMBER;
   BEGIN
      EXECUTE IMMEDIATE p_sql INTO v_run;
      RETURN v_run;
   EXCEPTION
      WHEN NO_DATA_FOUND THEN RETURN NULL;
      WHEN OTHERS THEN
         IF SQLCODE = -942 THEN RETURN NULL; END IF;
         RAISE;
   END run_of;

   FUNCTION blocked(p_what IN VARCHAR2, p_run IN NUMBER) RETURN BOOLEAN IS
   BEGIN
      IF p_run IS NULL THEN RETURN FALSE; END IF;
      DBMS_OUTPUT.PUT_LINE('ANON_CLEANUP|BLOCKED|' || p_what || '|' || p_run);
      RETURN TRUE;
   END blocked;
BEGIN
   -- A run at work: its session names it in its module (epf_anon_engine.start_run).
   SELECT COUNT(*) INTO v_n FROM v$session WHERE module LIKE 'EPF E-%' AND status <> 'KILLED';
   IF blocked('WORKING', CASE WHEN v_n > 0 THEN 0 END)
      -- A run whose session was lost, still RUNNING.
      OR blocked('RUNNING', run_of('SELECT MIN(run_id) FROM ' || c_meta || '.epf_run'
                                || ' WHERE status = ''RUNNING'' HAVING COUNT(*) > 0'))
      -- A trigger a run disabled and did not enable again, still there, disabled.
      OR blocked('TRIGGERS', run_of('SELECT MIN(s.run_id) FROM ' || c_meta || '.epf_trigger_state s'
                                 || ' JOIN dba_triggers t ON t.owner = s.trigger_owner'
                                 || ' AND t.trigger_name = s.trigger_name'
                                 || ' WHERE s.enabled_at IS NULL AND t.status = ''DISABLED'''
                                 || ' HAVING COUNT(*) > 0'))
      -- The undo settings of before a run not put back, or the index of a run not dropped.
      OR blocked('UNDO', run_of('SELECT NVL(MIN(run_id), 0) FROM ' || c_meta || '.epf_tune'
                             || ' HAVING COUNT(*) > 0')) THEN
      RETURN;
   END IF;

   FOR i IN 1 .. c_packages.COUNT LOOP
      SELECT COUNT(*) INTO v_n FROM dba_objects
       WHERE owner = c_owner AND object_name = c_packages(i) AND object_type = 'PACKAGE';
      IF v_n > 0 THEN
         BEGIN
            EXECUTE IMMEDIATE 'DROP PACKAGE ' || c_owner || '.' || c_packages(i);
            v_dropped := v_dropped + 1;
            DBMS_OUTPUT.PUT_LINE('ANON_CLEANUP|DROPPED|' || LOWER(c_owner || '.' || c_packages(i)));
         EXCEPTION
            WHEN OTHERS THEN
               v_failed := v_failed + 1;
               DBMS_OUTPUT.PUT_LINE('ANON_CLEANUP|FAILED|' || LOWER(c_owner || '.' || c_packages(i))
                                    || '|' || SQLERRM);
         END;
      END IF;
   END LOOP;

   -- Every privilege on ANON_META is the tool's; elsewhere, only those it wrote down.
   SELECT COUNT(*) INTO v_ledger FROM dba_tables WHERE owner = c_meta AND table_name = 'EPF_GRANT';
   v_sql := 'SELECT owner, table_name, privilege FROM dba_tab_privs WHERE grantee = :1 AND owner = :2';
   IF v_ledger > 0 THEN
      v_sql := v_sql || ' UNION SELECT p.owner, p.table_name, p.privilege FROM dba_tab_privs p'
                     || ' JOIN ' || c_meta || '.epf_grant g ON g.object_owner = p.owner'
                     || ' AND g.object_name = p.table_name AND g.privilege = p.privilege'
                     || ' WHERE p.grantee = :3';
      OPEN v_cursor FOR v_sql || ' ORDER BY 1, 2, 3' USING c_owner, c_meta, c_owner;
   ELSE
      OPEN v_cursor FOR v_sql || ' ORDER BY 1, 2, 3' USING c_owner, c_meta;
   END IF;
   LOOP
      FETCH v_cursor INTO v_obj, v_name, v_priv;
      EXIT WHEN v_cursor%NOTFOUND;
      BEGIN
         EXECUTE IMMEDIATE 'REVOKE ' || v_priv || ' ON "' || v_obj || '"."' || v_name || '" FROM ' || c_owner;
         v_revoked := v_revoked + 1;
         DBMS_OUTPUT.PUT_LINE('ANON_CLEANUP|REVOKED|' || v_priv || '|' || LOWER(v_obj || '.' || v_name));
      EXCEPTION
         WHEN OTHERS THEN
            v_failed := v_failed + 1;
            DBMS_OUTPUT.PUT_LINE('ANON_CLEANUP|FAILED|' || v_priv || ' on ' || LOWER(v_obj || '.' || v_name)
                                 || '|' || SQLERRM);
      END;
   END LOOP;
   CLOSE v_cursor;

   -- What was revoked is no longer the tool's to take back.
   IF v_ledger > 0 THEN
      EXECUTE IMMEDIATE 'DELETE FROM ' || c_meta || '.epf_grant g WHERE NOT EXISTS (SELECT 1 FROM dba_tab_privs p'
                     || ' WHERE p.grantee = :1 AND p.owner = g.object_owner'
                     || ' AND p.table_name = g.object_name AND p.privilege = g.privilege)' USING c_owner;
      COMMIT;
   END IF;
   DBMS_OUTPUT.PUT_LINE('ANON_CLEANUP|DONE|' || v_dropped || '|' || v_revoked || '|' || v_failed);
END;
/
