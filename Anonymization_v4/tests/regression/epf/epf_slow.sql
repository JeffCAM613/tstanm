-- ============================================================================
-- EPF test fixture: the payment hash stand-in slowed down
-- ============================================================================
-- For the stop and kill tests (epf_windows.sh): the stand-in of
-- payment_utils.getpaymentcharacteristic that epf_fixture_build.sql installs
-- waits 0.01 s a call, so that the first part of a run (A3, which hashes
-- every payment) lasts about 30 s on the fixture's 3,000 payments. The body
-- is read back from the database and compiled again with the wait (ON) or
-- without it (OFF: as the fixture installs it, and as the next fixture puts
-- it back). Regression container only, as SYSDBA in the PDB:
--
--   ct_script tests/regression/epf/epf_slow.sql ON|OFF
--
-- Prints FIXTURE|SLOW|ON|VALID or FIXTURE|SLOW|OFF|VALID.
-- ============================================================================
SET SERVEROUTPUT ON SIZE UNLIMITED
SET FEEDBACK OFF
SET VERIFY OFF
WHENEVER SQLERROR EXIT FAILURE
DECLARE
   c_on   CONSTANT BOOLEAN := UPPER('&1') = 'ON';
   v_body CLOB;
   v_slow BOOLEAN;
BEGIN
   FOR r IN (SELECT text FROM dba_source
              WHERE owner = 'OPPAYMENTS' AND name = 'PAYMENT_UTILS' AND type = 'PACKAGE BODY'
              ORDER BY line) LOOP
      v_body := v_body || r.text;
   END LOOP;
   IF v_body IS NULL THEN
      RAISE_APPLICATION_ERROR(-20000, 'No payment_utils stand-in: run the EPF fixture first.');
   END IF;
   v_slow := INSTR(LOWER(v_body), 'dbms_session.sleep') > 0;
   IF v_slow != c_on THEN
      v_body := REGEXP_REPLACE(v_body, '^\s*PACKAGE\s+BODY\s+("?\w+"?\.)?"?payment_utils"?',
                               'CREATE OR REPLACE PACKAGE BODY oppayments.payment_utils', 1, 1, 'i');
      IF c_on THEN
         v_body := REGEXP_REPLACE(v_body, '(FUNCTION\s+getpaymentcharacteristic[^;]*;\s*BEGIN)',
                                  '\1 DBMS_SESSION.SLEEP(0.01);', 1, 1, 'i');
      ELSE
         v_body := REGEXP_REPLACE(v_body, ' DBMS_SESSION\.SLEEP\(0\.01\);', '', 1, 0, 'i');
      END IF;
      EXECUTE IMMEDIATE v_body;
   END IF;
   FOR r IN (SELECT status FROM dba_objects
              WHERE owner = 'OPPAYMENTS' AND object_name = 'PAYMENT_UTILS' AND object_type = 'PACKAGE BODY') LOOP
      DBMS_OUTPUT.PUT_LINE('FIXTURE|SLOW|' || CASE WHEN c_on THEN 'ON' ELSE 'OFF' END || '|' || r.status);
   END LOOP;
END;
/
