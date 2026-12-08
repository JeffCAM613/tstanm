-- ============================================================================
-- EPF test fixture: the application's bcrypt missing
-- ============================================================================
-- For the password reset on a copy that lacks the application's Java class
-- (ORA-29540: class BCryptPasswordEncoder does not exist): the stand-ins of
-- epf_utils.bcrypt_encrypt and bcrypt_matches that epf_fixture_build.sql
-- installs raise ORA-29540 (ON), or work again (OFF: as the fixture installs
-- them, and as the next fixture puts them back). The body is read back from
-- the database and compiled again. Regression container only, as SYSDBA in
-- the PDB:
--
--   ct_script tests/regression/epf/epf_nojava.sql ON|OFF
--
-- Prints FIXTURE|NOJAVA|ON|VALID or FIXTURE|NOJAVA|OFF|VALID.
-- ============================================================================
SET SERVEROUTPUT ON SIZE UNLIMITED
SET FEEDBACK OFF
SET VERIFY OFF
WHENEVER SQLERROR EXIT FAILURE
DECLARE
   c_on    CONSTANT BOOLEAN := UPPER('&1') = 'ON';
   c_raise CONSTANT VARCHAR2(200) :=
      ' /*nojava*/ DECLARE e_nojava EXCEPTION; PRAGMA EXCEPTION_INIT(e_nojava, -29540);'
      || ' BEGIN RAISE e_nojava; END; /*nojava end*/';
   v_body   CLOB;
   v_nojava BOOLEAN;
BEGIN
   FOR r IN (SELECT text FROM dba_source
              WHERE owner = 'OPPAYMENTS' AND name = 'EPF_UTILS' AND type = 'PACKAGE BODY'
              ORDER BY line) LOOP
      v_body := v_body || r.text;
   END LOOP;
   IF v_body IS NULL THEN
      RAISE_APPLICATION_ERROR(-20000, 'No epf_utils stand-in: run the EPF fixture first.');
   END IF;
   v_nojava := INSTR(v_body, '/*nojava*/') > 0;
   IF v_nojava != c_on THEN
      v_body := REGEXP_REPLACE(v_body, '^\s*PACKAGE\s+BODY\s+("?\w+"?\.)?"?epf_utils"?',
                               'CREATE OR REPLACE PACKAGE BODY oppayments.epf_utils', 1, 1, 'i');
      IF c_on THEN
         v_body := REGEXP_REPLACE(v_body, '(FUNCTION\s+bcrypt_(encrypt|matches)\s*\([^)]*\)\s*RETURN\s+\w+\s+IS\s+BEGIN)',
                                  '\1' || c_raise, 1, 0, 'i');
      ELSE
         v_body := REGEXP_REPLACE(v_body, ' /\*nojava\*/.*?/\*nojava end\*/', '', 1, 0, 'n');
      END IF;
      EXECUTE IMMEDIATE v_body;
   END IF;
   FOR r IN (SELECT status FROM dba_objects
              WHERE owner = 'OPPAYMENTS' AND object_name = 'EPF_UTILS' AND object_type = 'PACKAGE BODY') LOOP
      DBMS_OUTPUT.PUT_LINE('FIXTURE|NOJAVA|' || CASE WHEN c_on THEN 'ON' ELSE 'OFF' END || '|' || r.status);
   END LOOP;
END;
/
