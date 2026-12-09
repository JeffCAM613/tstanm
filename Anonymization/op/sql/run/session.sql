-- ============================================================================
-- run/session - What a session is connected to
-- ============================================================================
-- Sent by the wrapper (run_op_anonymization.bat or .sh) right after the
-- CONNECT as SYS, before anything else: the connection is tested before it is
-- used, and the database is the one of OP.
--
-- Prints
--   ANON_SESSION|<user>|<database>|<container>|<Oracle version>|<database clock>
--   ANON_OWNER|<1 when the OP schema is here, 0 when not>
-- ============================================================================

SET ECHO OFF TAB OFF FEEDBACK OFF VERIFY OFF HEADING OFF PAGESIZE 0 LINESIZE 32767 TRIMOUT ON
SET SERVEROUTPUT ON SIZE UNLIMITED FORMAT WRAPPED
WHENEVER SQLERROR CONTINUE

DECLARE
   v_version VARCHAR2(40);
   v_owner   NUMBER;
BEGIN
   -- VERSION_FULL (18c and later) says 19.21; VERSION says only 19.0.
   BEGIN
      EXECUTE IMMEDIATE q'[SELECT MAX(version_full) FROM product_component_version
                            WHERE product LIKE 'Oracle Database%']' INTO v_version;
   EXCEPTION
      WHEN OTHERS THEN
         SELECT MAX(version) INTO v_version FROM product_component_version WHERE product LIKE 'Oracle%';
   END;
   DBMS_OUTPUT.PUT_LINE('ANON_SESSION|' || USER || '|' || SYS_CONTEXT('USERENV', 'DB_NAME')
                     || '|' || SYS_CONTEXT('USERENV', 'CON_NAME') || '|' || v_version
                     || '|' || TO_CHAR(SYSDATE, 'YYYY-MM-DD HH24:MI:SS'));
   -- The run works on OP, connected as SYS: no OP here is the wrong database
   -- (or the root of a container).
   BEGIN
      EXECUTE IMMEDIATE q'[SELECT COUNT(*) FROM dba_users WHERE username = 'OP']' INTO v_owner;
      DBMS_OUTPUT.PUT_LINE('ANON_OWNER|' || v_owner);
   EXCEPTION
      WHEN OTHERS THEN NULL;
   END;
END;
/
