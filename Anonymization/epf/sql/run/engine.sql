-- ============================================================================
-- run/engine - Whether the engine and the nine parts are installed and valid
-- ============================================================================
-- Sent to the worker session (as SYS) right after the install scripts
-- (epf/sql/10 to 66).
--
-- Prints ANON_ENGINE|<package status>|<body status>|<version>|<parts valid>|<parts>
-- (the version only when both are VALID; a part is a package or its body).
-- ============================================================================

SET ECHO OFF TAB OFF FEEDBACK OFF VERIFY OFF HEADING OFF PAGESIZE 0 LINESIZE 32767 TRIMOUT ON
SET SERVEROUTPUT ON SIZE UNLIMITED FORMAT WRAPPED
WHENEVER SQLERROR CONTINUE

DECLARE
   v_spec    VARCHAR2(10);
   v_body    VARCHAR2(10);
   v_version VARCHAR2(20);
   v_parts   NUMBER;
BEGIN
   SELECT NVL(MAX(CASE WHEN object_type = 'PACKAGE' THEN status END), 'MISSING'),
          NVL(MAX(CASE WHEN object_type = 'PACKAGE BODY' THEN status END), 'MISSING')
     INTO v_spec, v_body
     FROM dba_objects
    WHERE owner = 'OPPAYMENTS' AND object_name = 'EPF_ANON_ENGINE';
   SELECT COUNT(*) INTO v_parts
     FROM dba_objects
    WHERE owner = 'OPPAYMENTS'
      AND object_name IN ('EPF_A3_SYNTHETIC', 'EPF_E2B_CODES', 'EPF_E2B_BIC', 'EPF_E2C_REFS', 'EPF_E2C_KEYVALUE',
                          'EPF_E2D_NULLOUT', 'EPF_E2D_LABELS', 'EPF_E2D_TEXT', 'EPF_E2E')
      AND object_type IN ('PACKAGE', 'PACKAGE BODY')
      AND status = 'VALID';
   IF v_spec = 'VALID' AND v_body = 'VALID' THEN
      EXECUTE IMMEDIATE 'BEGIN :v := oppayments.epf_anon_engine.tool_version; END;' USING OUT v_version;
   END IF;
   DBMS_OUTPUT.PUT_LINE('ANON_ENGINE|' || v_spec || '|' || v_body || '|' || v_version || '|' || v_parts || '|18');
END;
/
