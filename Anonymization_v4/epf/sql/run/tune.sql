-- ============================================================================
-- run/tune - The database made ready for the work of a run, and put back
-- ============================================================================
-- Sent to the worker session (as SYS) by the wrapper, for a run (never a dry
-- run): ON after the confirmation, before the work; OFF once the work has
-- ended, however it ended. For restored copies only.
--
--   @tune.sql ON <run id> [MB]     MB: the size of a redo group, 1024 by default
--   @tune.sql OFF <run id>
--
-- Redo (ON, for good): when the database has fewer than 4 redo groups of MB
-- at least, it gets the groups it lacks - as many members each as its groups
-- have, in the same directories, or files the database names itself (OMF,
-- ASM) - and its smaller groups are dropped, their files deleted. Many small
-- groups make a long update wait on "log file switch". Left as it is in a
-- pluggable database (its redo is the container's), or when the recovery
-- area of an ARCHIVELOG database is more than 70% full (the log switches
-- could stop the database). Groups added before an error are dropped again.
--
-- Undo (ON, for the run only): undo_retention 60 s in memory and no retention
-- guarantee, so that the run's own changes can reuse the undo of finished
-- transactions (a large update otherwise fills a capped undo tablespace:
-- ORA-30036). The values of before are kept in anon_meta.epf_tune first - an
-- earlier run's, when it did not put them back - and OFF puts them back,
-- unless a run still works. run/recover.sql calls OFF too.
--
-- Prints
--   ANON_TUNE|REDO|KEPT|<why>
--   ANON_TUNE|REDO|DONE|<groups added>|<groups dropped>|<groups now>|<MB>
--   ANON_TUNE|REDO|FAILED|<why>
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

-- The size is optional: defined as empty when it was not given.
SET TERMOUT OFF
COLUMN arg3 NEW_VALUE 3 NOPRINT
SELECT NULL AS arg3 FROM dual WHERE ROWNUM = 0;
SET TERMOUT ON

DECLARE
   c_groups  CONSTANT PLS_INTEGER := 4;
   c_undo    CONSTANT PLS_INTEGER := 60;
   v_what    VARCHAR2(10) := UPPER(TRIM('&1'));
   v_run     NUMBER := TO_NUMBER(TRIM('&2'));
   v_mb      NUMBER := CASE WHEN REGEXP_LIKE(TRIM('&3'), '^[0-9]{2,6}$') THEN TO_NUMBER(TRIM('&3')) ELSE 1024 END;

   PROCEDURE put(p_line IN VARCHAR2) IS
   BEGIN
      DBMS_OUTPUT.PUT_LINE(p_line);
   END put;

   FUNCTION clean(p_text IN VARCHAR2) RETURN VARCHAR2 IS
   BEGIN
      RETURN REPLACE(REPLACE(REPLACE(p_text, CHR(13), ' '), CHR(10), ' '), '|', '/');
   END clean;

   -- ---------------------------------------------------------------- redo --
   PROCEDURE redo IS
      TYPE t_list IS TABLE OF VARCHAR2(513);
      v_big      NUMBER;
      v_small    NUMBER;
      v_mode     VARCHAR2(20);
      v_used     NUMBER;
      v_omf      NUMBER;
      v_dirs     t_list;
      v_created  t_list := t_list();
      v_orphans  t_list := t_list();
      v_max      NUMBER;
      v_grp      NUMBER;
      v_members  VARCHAR2(4000);
      v_status   VARCHAR2(20);
      v_dropped  NUMBER := 0;
      v_now      NUMBER;
      v_dir      VARCHAR2(513);
      v_kept     PLS_INTEGER;
   BEGIN
      IF NVL(TO_NUMBER(SYS_CONTEXT('USERENV', 'CON_ID')), 0) > 1 THEN
         put('ANON_TUNE|REDO|KEPT|a pluggable database: its redo is the container''s');
         RETURN;
      END IF;
      SELECT COUNT(CASE WHEN bytes >= v_mb * 1048576 THEN 1 END), COUNT(CASE WHEN bytes < v_mb * 1048576 THEN 1 END)
        INTO v_big, v_small
        FROM v$log;
      IF v_big >= c_groups THEN
         put('ANON_TUNE|REDO|KEPT|' || v_big || ' groups of ' || v_mb || ' MB or more already');
         RETURN;
      END IF;
      SELECT log_mode INTO v_mode FROM v$database;
      IF v_mode = 'ARCHIVELOG' THEN
         SELECT NVL(MAX(ROUND(100 * space_used / NULLIF(space_limit, 0))), 0) INTO v_used FROM v$recovery_file_dest;
         IF v_used > 70 THEN
            put('ANON_TUNE|REDO|KEPT|the recovery area is ' || v_used || '% full: the log switches could stop the database');
            RETURN;
         END IF;
      END IF;

      -- Where the members of a new group go: the database names its own files
      -- (OMF, ASM), or one member in each directory the members of today are in.
      SELECT COUNT(*) INTO v_omf
        FROM v$parameter
       WHERE name IN ('db_create_online_log_dest_1', 'db_create_file_dest') AND value IS NOT NULL;
      SELECT DISTINCT SUBSTR(member, 1, INSTR(member, '/', -1))
        BULK COLLECT INTO v_dirs
        FROM v$logfile
       WHERE NVL(type, 'ONLINE') = 'ONLINE';
      IF v_omf = 0 AND (v_dirs.COUNT = 0 OR v_dirs(1) LIKE '+%') THEN
         put('ANON_TUNE|REDO|KEPT|the redo files are in ASM and the database names no destination for new ones');
         RETURN;
      END IF;

      SELECT MAX(group#) INTO v_max FROM v$log;
      FOR i IN 1 .. c_groups - v_big LOOP
         v_grp := v_max + i;
         BEGIN
            IF v_omf > 0 THEN
               EXECUTE IMMEDIATE 'ALTER DATABASE ADD LOGFILE GROUP ' || v_grp || ' SIZE ' || v_mb || 'M';
            ELSE
               v_members := NULL;
               FOR d IN 1 .. v_dirs.COUNT LOOP
                  v_members := v_members || CASE WHEN d > 1 THEN ', ' END
                            || '''' || v_dirs(d) || 'epf_redo_g' || v_grp || '_' || d || '.log''';
               END LOOP;
               EXECUTE IMMEDIATE 'ALTER DATABASE ADD LOGFILE GROUP ' || v_grp || ' (' || v_members || ') SIZE ' || v_mb || 'M';
            END IF;
            v_created.EXTEND;
            v_created(v_created.COUNT) := TO_CHAR(v_grp);
         EXCEPTION
            WHEN OTHERS THEN
               put('ANON_TUNE|REDO|FAILED|adding group ' || v_grp || ': ' || clean(SUBSTR(SQLERRM, 1, 200))
                   || '. The groups added before it are dropped again (free space where the redo is?)');
               FOR j IN 1 .. v_created.COUNT LOOP
                  BEGIN
                     EXECUTE IMMEDIATE 'ALTER DATABASE DROP LOGFILE GROUP ' || v_created(j);
                  EXCEPTION
                     WHEN OTHERS THEN
                        NULL;
                  END;
               END LOOP;
               RETURN;
         END;
      END LOOP;

      -- The small groups, once the database has switched away from them.
      FOR i IN 1 .. 6 LOOP
         EXECUTE IMMEDIATE 'ALTER SYSTEM SWITCH LOGFILE';
      END LOOP;
      EXECUTE IMMEDIATE 'ALTER SYSTEM CHECKPOINT';
      FOR r IN (SELECT group# FROM v$log WHERE bytes < v_mb * 1048576 ORDER BY group#) LOOP
         FOR attempt IN 1 .. 20 LOOP
            SELECT status INTO v_status FROM v$log WHERE group# = r.group#;
            IF v_status IN ('INACTIVE', 'UNUSED') THEN
               v_kept := v_orphans.COUNT;
               IF v_omf = 0 THEN
                  FOR m IN (SELECT member FROM v$logfile WHERE group# = r.group#) LOOP
                     v_orphans.EXTEND;
                     v_orphans(v_orphans.COUNT) := m.member;
                  END LOOP;
               END IF;
               BEGIN
                  EXECUTE IMMEDIATE 'ALTER DATABASE DROP LOGFILE GROUP ' || r.group#;
                  v_dropped := v_dropped + 1;
               EXCEPTION
                  WHEN OTHERS THEN
                     v_orphans.TRIM(v_orphans.COUNT - v_kept);
               END;
               EXIT;
            END IF;
            EXECUTE IMMEDIATE 'ALTER SYSTEM SWITCH LOGFILE';
            EXECUTE IMMEDIATE 'ALTER SYSTEM CHECKPOINT';
            DBMS_LOCK.SLEEP(3);
         END LOOP;
      END LOOP;

      -- DROP LOGFILE GROUP leaves a file the database did not name on disk.
      FOR i IN 1 .. v_orphans.COUNT LOOP
         BEGIN
            v_dir := SUBSTR(v_orphans(i), 1, INSTR(v_orphans(i), '/', -1) - 1);
            EXECUTE IMMEDIATE 'CREATE OR REPLACE DIRECTORY epf_redo_cleanup AS ''' || v_dir || '''';
            UTL_FILE.FREMOVE('EPF_REDO_CLEANUP', SUBSTR(v_orphans(i), INSTR(v_orphans(i), '/', -1) + 1));
         EXCEPTION
            WHEN OTHERS THEN
               NULL;   -- left on disk: harmless, deleted by hand
         END;
      END LOOP;
      IF v_orphans.COUNT > 0 THEN
         BEGIN
            EXECUTE IMMEDIATE 'DROP DIRECTORY epf_redo_cleanup';
         EXCEPTION
            WHEN OTHERS THEN
               NULL;
         END;
      END IF;
      SELECT COUNT(*) INTO v_now FROM v$log;
      put('ANON_TUNE|REDO|DONE|' || v_created.COUNT || '|' || v_dropped || '|' || v_now || '|' || v_mb);
   END redo;

   -- ---------------------------------------------------------------- undo --
   PROCEDURE undo_on IS
      v_ret   NUMBER;
      v_tbs   VARCHAR2(128);
      v_guar  VARCHAR2(20);
      v_n     NUMBER;
      v_was   VARCHAR2(200);
      v_wasg  VARCHAR2(200);
   BEGIN
      SELECT MAX(TO_NUMBER(value)) INTO v_ret FROM v$parameter WHERE name = 'undo_retention';
      SELECT MAX(value) INTO v_tbs FROM v$parameter WHERE name = 'undo_tablespace';
      IF v_ret IS NULL OR v_tbs IS NULL THEN
         put('ANON_TUNE|UNDO|KEPT|no undo tablespace of its own here');
         RETURN;
      END IF;
      SELECT MAX(retention) INTO v_guar FROM dba_tablespaces WHERE tablespace_name = v_tbs;
      SELECT COUNT(*) INTO v_n FROM anon_meta.epf_tune WHERE name = 'UNDO_RETENTION';
      IF v_n = 0 THEN
         INSERT INTO anon_meta.epf_tune (name, value, run_id) VALUES ('UNDO_RETENTION', TO_CHAR(v_ret), v_run);
         INSERT INTO anon_meta.epf_tune (name, value, run_id) VALUES ('UNDO_TABLESPACE', v_tbs, v_run);
         INSERT INTO anon_meta.epf_tune (name, value, run_id) VALUES ('UNDO_GUARANTEE', v_guar, v_run);
         COMMIT;
      END IF;
      SELECT MAX(CASE WHEN name = 'UNDO_RETENTION' THEN value END), MAX(CASE WHEN name = 'UNDO_GUARANTEE' THEN value END)
        INTO v_was, v_wasg
        FROM anon_meta.epf_tune;
      IF v_ret > c_undo THEN
         EXECUTE IMMEDIATE 'ALTER SYSTEM SET undo_retention = ' || c_undo || ' SCOPE = MEMORY';
      END IF;
      IF v_guar = 'GUARANTEE' THEN
         EXECUTE IMMEDIATE 'ALTER TABLESPACE "' || v_tbs || '" RETENTION NOGUARANTEE';
      END IF;
      put('ANON_TUNE|UNDO|SET|' || LEAST(v_ret, c_undo) || '|' || v_was || '|' || v_wasg);
   END undo_on;

   PROCEDURE undo_off IS
      v_ret   VARCHAR2(200);
      v_tbs   VARCHAR2(200);
      v_guar  VARCHAR2(200);
      v_alive NUMBER;
   BEGIN
      SELECT MAX(CASE WHEN name = 'UNDO_RETENTION' THEN value END), MAX(CASE WHEN name = 'UNDO_TABLESPACE' THEN value END),
             MAX(CASE WHEN name = 'UNDO_GUARANTEE' THEN value END)
        INTO v_ret, v_tbs, v_guar
        FROM anon_meta.epf_tune;
      IF v_ret IS NULL THEN
         put('ANON_TUNE|UNDO|NONE');
         RETURN;
      END IF;
      -- Not while a run works: its own session names it in its module.
      SELECT COUNT(*) INTO v_alive
        FROM anon_meta.epf_run r
       WHERE r.status = 'RUNNING'
         AND EXISTS (SELECT 1 FROM v$session s WHERE s.module = 'EPF E-' || LPAD(r.run_id, 6, '0'));
      IF v_alive > 0 THEN
         put('ANON_TUNE|UNDO|KEPT|a run still works: it puts them back at its end');
         RETURN;
      END IF;
      EXECUTE IMMEDIATE 'ALTER SYSTEM SET undo_retention = ' || TO_NUMBER(v_ret) || ' SCOPE = MEMORY';
      IF v_guar = 'GUARANTEE' THEN
         EXECUTE IMMEDIATE 'ALTER TABLESPACE "' || v_tbs || '" RETENTION GUARANTEE';
      END IF;
      DELETE FROM anon_meta.epf_tune WHERE name IN ('UNDO_RETENTION', 'UNDO_TABLESPACE', 'UNDO_GUARANTEE');
      COMMIT;
      put('ANON_TUNE|UNDO|RESTORED|' || v_ret || '|' || v_guar);
   END undo_off;
BEGIN
   IF v_what = 'ON' THEN
      BEGIN
         redo;
      EXCEPTION
         WHEN OTHERS THEN
            put('ANON_TUNE|REDO|FAILED|' || clean(SQLERRM));
      END;
      BEGIN
         undo_on;
      EXCEPTION
         WHEN OTHERS THEN
            ROLLBACK;
            put('ANON_TUNE|UNDO|FAILED|' || clean(SQLERRM));
      END;
   ELSE
      BEGIN
         undo_off;
      EXCEPTION
         WHEN OTHERS THEN
            ROLLBACK;
            put('ANON_TUNE|UNDO|FAILED|' || clean(SQLERRM));
      END;
   END IF;
   put('ANON_RESULT|OK');
END;
/
