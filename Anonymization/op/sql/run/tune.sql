-- ============================================================================
-- run/tune - The undo made ready for the work of a run, and put back
-- ============================================================================
-- Run as SYS by the wrapper (run_op_anonymization.bat or .sh), in a session
-- of its own, for a run (never a dry run): ON before the work, OFF once the
-- work has ended, however it ended. For restored copies only.
--
--   @tune.sql ON <run id>
--   @tune.sql OFF <run id>
--
-- ON: undo_retention 60 s in memory and no retention guarantee while the run
-- works. A big table is changed in batches, each committed
-- (30_install_engine.sql, run_change): the undo of a batch is then free for
-- the next ones after 60 s, rather than kept for the retention of the
-- database (900 s by default, or more as Oracle tunes it), which grows the
-- undo tablespace, or fills one that cannot grow (ORA-30036). Not changed
-- when the retention is 60 s or less already.
--
-- The values of before are kept in anon_meta.anon_tune first - an earlier
-- run's, when it did not put them back - and OFF puts them back, unless a
-- run still works: of OP, or of the EPF tool on the same database, which
-- sets the undo the same way (anon_meta.epf_tune). When an EPF run has set it
-- and not put it back yet, its record holds the values of before: they are
-- the ones kept here. In memory only: the database starts again with the
-- values of its parameter file.
--
-- Prints
--   ANON_TUNE|UNDO|SET|<undo_retention now>|<before>|<guarantee before>
--   ANON_TUNE|UNDO|KEPT|<why>
--   ANON_TUNE|UNDO|RESTORED|<undo_retention>|<guarantee>
--   ANON_TUNE|UNDO|NONE                       nothing to put back
--   ANON_TUNE|UNDO|FAILED|<why>
--   ANON_RESULT|OK
-- ============================================================================

SET ECHO OFF TAB OFF FEEDBACK OFF VERIFY OFF HEADING OFF PAGESIZE 0 LINESIZE 32767 TRIMOUT ON
SET SERVEROUTPUT ON SIZE UNLIMITED FORMAT WRAPPED
SET DEFINE ON
WHENEVER SQLERROR CONTINUE

DECLARE
   c_undo  CONSTANT PLS_INTEGER := 60;
   v_what  VARCHAR2(10) := UPPER(TRIM('&1'));
   v_run   NUMBER := TO_NUMBER(TRIM('&2'));

   PROCEDURE put(p_line IN VARCHAR2) IS
   BEGIN
      DBMS_OUTPUT.PUT_LINE(p_line);
   END put;

   FUNCTION clean(p_text IN VARCHAR2) RETURN VARCHAR2 IS
   BEGIN
      RETURN REPLACE(REPLACE(REPLACE(p_text, CHR(13), ' '), CHR(10), ' '), '|', '/');
   END clean;

   -- A value of the EPF tool's record of the undo: read by name, as its table
   -- is there only where that tool has run.
   FUNCTION epf_value(p_name IN VARCHAR2) RETURN VARCHAR2 IS
      v VARCHAR2(200);
   BEGIN
      EXECUTE IMMEDIATE 'SELECT MAX(value) FROM anon_meta.epf_tune WHERE name = :n' INTO v USING p_name;
      RETURN v;
   EXCEPTION
      WHEN OTHERS THEN
         RETURN NULL;
   END epf_value;

   -- A run that still works on this database, in words: of OP (its own
   -- session names it in its module), or of the EPF tool.
   FUNCTION run_alive RETURN VARCHAR2 IS
      v_n NUMBER;
   BEGIN
      SELECT COUNT(*) INTO v_n
        FROM anon_meta.anon_run r
       WHERE r.status = 'RUNNING'
         AND EXISTS (SELECT 1 FROM v$session s WHERE s.module = 'ANON R-' || LPAD(r.run_id, 6, '0'));
      IF v_n > 0 THEN
         RETURN 'a run of OP still works';
      END IF;
      BEGIN
         EXECUTE IMMEDIATE q'[
            SELECT COUNT(*)
              FROM anon_meta.epf_run r
             WHERE r.status = 'RUNNING'
               AND EXISTS (SELECT 1 FROM v$session s WHERE s.module = 'EPF E-' || LPAD(r.run_id, 6, '0'))]'
            INTO v_n;
      EXCEPTION
         WHEN OTHERS THEN
            v_n := 0;   -- the EPF tool has not run here
      END;
      RETURN CASE WHEN v_n > 0 THEN 'a run of EPF still works' END;
   END run_alive;

   PROCEDURE undo_on IS
      v_ret   NUMBER;
      v_tbs   VARCHAR2(128);
      v_guar  VARCHAR2(20);
      v_n     NUMBER;
      v_new   BOOLEAN := FALSE;
      v_was   VARCHAR2(200);
      v_wasg  VARCHAR2(200);
      v_etbs  VARCHAR2(200);
   BEGIN
      SELECT MAX(TO_NUMBER(value)) INTO v_ret FROM v$parameter WHERE name = 'undo_retention';
      SELECT MAX(value) INTO v_tbs FROM v$parameter WHERE name = 'undo_tablespace';
      IF v_ret IS NULL OR v_tbs IS NULL THEN
         put('ANON_TUNE|UNDO|KEPT|no undo tablespace of its own here');
         RETURN;
      END IF;
      SELECT MAX(retention) INTO v_guar FROM dba_tablespaces WHERE tablespace_name = v_tbs;

      -- The values of before, kept once: an earlier run's record of them when
      -- it did not put them back; an EPF run's when it set the undo and has
      -- not put it back yet; else the values of now - when there is
      -- something to change.
      SELECT COUNT(*) INTO v_n FROM anon_meta.anon_tune WHERE name = 'UNDO_RETENTION';
      IF v_n = 0 THEN
         v_was := epf_value('UNDO_RETENTION');
         IF v_was IS NOT NULL THEN
            v_etbs := epf_value('UNDO_TABLESPACE');
            v_wasg := epf_value('UNDO_GUARANTEE');
            INSERT INTO anon_meta.anon_tune (name, value, run_id) VALUES ('UNDO_RETENTION', v_was, v_run);
            INSERT INTO anon_meta.anon_tune (name, value, run_id) VALUES ('UNDO_TABLESPACE', v_etbs, v_run);
            INSERT INTO anon_meta.anon_tune (name, value, run_id) VALUES ('UNDO_GUARANTEE', v_wasg, v_run);
         ELSIF v_ret <= c_undo AND NVL(v_guar, '-') <> 'GUARANTEE' THEN
            put('ANON_TUNE|UNDO|KEPT|the retention is ' || v_ret || ' s already');
            RETURN;
         ELSE
            INSERT INTO anon_meta.anon_tune (name, value, run_id) VALUES ('UNDO_RETENTION', TO_CHAR(v_ret), v_run);
            INSERT INTO anon_meta.anon_tune (name, value, run_id) VALUES ('UNDO_TABLESPACE', v_tbs, v_run);
            INSERT INTO anon_meta.anon_tune (name, value, run_id) VALUES ('UNDO_GUARANTEE', v_guar, v_run);
         END IF;
         COMMIT;
         v_new := TRUE;
      END IF;
      SELECT MAX(CASE WHEN name = 'UNDO_RETENTION' THEN value END), MAX(CASE WHEN name = 'UNDO_GUARANTEE' THEN value END)
        INTO v_was, v_wasg
        FROM anon_meta.anon_tune;

      BEGIN
         IF v_ret > c_undo THEN
            EXECUTE IMMEDIATE 'ALTER SYSTEM SET undo_retention = ' || c_undo || ' SCOPE = MEMORY';
         END IF;
      EXCEPTION
         WHEN OTHERS THEN
            -- Nothing was changed: nothing to put back.
            IF v_new THEN
               DELETE FROM anon_meta.anon_tune WHERE name IN ('UNDO_RETENTION', 'UNDO_TABLESPACE', 'UNDO_GUARANTEE');
               COMMIT;
            END IF;
            RAISE;
      END;
      IF v_guar = 'GUARANTEE' THEN
         EXECUTE IMMEDIATE 'ALTER TABLESPACE "' || v_tbs || '" RETENTION NOGUARANTEE';
      END IF;
      put('ANON_TUNE|UNDO|SET|' || LEAST(v_ret, c_undo) || '|' || v_was || '|' || v_wasg);
   END undo_on;

   PROCEDURE undo_off IS
      v_ret   VARCHAR2(200);
      v_tbs   VARCHAR2(200);
      v_guar  VARCHAR2(200);
      v_alive VARCHAR2(100);
   BEGIN
      SELECT MAX(CASE WHEN name = 'UNDO_RETENTION' THEN value END), MAX(CASE WHEN name = 'UNDO_TABLESPACE' THEN value END),
             MAX(CASE WHEN name = 'UNDO_GUARANTEE' THEN value END)
        INTO v_ret, v_tbs, v_guar
        FROM anon_meta.anon_tune;
      IF v_ret IS NULL THEN
         put('ANON_TUNE|UNDO|NONE');
         RETURN;
      END IF;
      v_alive := run_alive;
      IF v_alive IS NOT NULL THEN
         put('ANON_TUNE|UNDO|KEPT|' || v_alive);
         RETURN;
      END IF;
      EXECUTE IMMEDIATE 'ALTER SYSTEM SET undo_retention = ' || TO_NUMBER(v_ret) || ' SCOPE = MEMORY';
      IF v_guar = 'GUARANTEE' THEN
         EXECUTE IMMEDIATE 'ALTER TABLESPACE "' || v_tbs || '" RETENTION GUARANTEE';
      END IF;
      DELETE FROM anon_meta.anon_tune WHERE name IN ('UNDO_RETENTION', 'UNDO_TABLESPACE', 'UNDO_GUARANTEE');
      COMMIT;
      put('ANON_TUNE|UNDO|RESTORED|' || v_ret || '|' || v_guar);
   END undo_off;
BEGIN
   BEGIN
      IF v_what = 'ON' THEN
         undo_on;
      ELSIF v_what = 'OFF' THEN
         undo_off;
      ELSE
         put('ANON_TUNE|UNDO|FAILED|ON or OFF, not "' || clean(v_what) || '"');
      END IF;
   EXCEPTION
      WHEN OTHERS THEN
         ROLLBACK;
         put('ANON_TUNE|UNDO|FAILED|' || clean(SQLERRM));
   END;
   put('ANON_RESULT|OK');
END;
/
