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
-- earlier run's, when it did not put them back, or those a run of the OP tool
-- kept when it set the undo the same way (anon_meta.anon_tune) - and OFF puts
-- them back, unless a run still works, of EPF or of OP. run/recover.sql
-- calls OFF too.
--
-- Index (ON, for the run only): the hash of a bulk payment, refreshed by the
-- parts that change payments (account numbers, codes), comes from the
-- application's payment_utils.GetBulkPaymentHash, which reads the payments
-- of the bulk by PAYMENT.BULK_PAYMENT_ID. With no index on that column, each
-- bulk is a full read of PAYMENT: hours on a large one (a clone with 2
-- million payments, about 0.4 s a bulk). When PAYMENT has no usable index
-- that begins with BULK_PAYMENT_ID, ON builds oppayments.epf_anon_payment_bulk
-- where the indexes of PAYMENT are, recorded in anon_meta.epf_tune first;
-- OFF drops it, unless a run still works. An index that was there before is
-- left alone. The wrapper does not start the work when the index could not
-- be built.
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
--   ANON_TUNE|INDEX|BUILT|<index>|<tablespace>|<seconds>|<MB>
--   ANON_TUNE|INDEX|REUSED|<index>            built by an earlier run, not dropped yet
--   ANON_TUNE|INDEX|THERE|<index>             PAYMENT has one: nothing built
--   ANON_TUNE|INDEX|FAILED|<why>
--   ANON_TUNE|INDEX|DROPPED|<index>
--   ANON_TUNE|INDEX|KEPT|<why>                (OFF) not dropped
--   ANON_TUNE|INDEX|NONE                      (OFF) nothing to drop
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
   c_owner   CONSTANT VARCHAR2(30) := 'OPPAYMENTS';
   c_index   CONSTANT VARCHAR2(30) := 'EPF_ANON_PAYMENT_BULK';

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
   -- A value of the OP tool's record of the undo (op/sql/run/tune.sql): read
   -- by name, as its table is there only where that tool has run.
   FUNCTION op_value(p_name IN VARCHAR2) RETURN VARCHAR2 IS
      v VARCHAR2(200);
   BEGIN
      EXECUTE IMMEDIATE 'SELECT MAX(value) FROM anon_meta.anon_tune WHERE name = :n' INTO v USING p_name;
      RETURN v;
   EXCEPTION
      WHEN OTHERS THEN
         RETURN NULL;
   END op_value;

   PROCEDURE undo_on IS
      v_ret   NUMBER;
      v_tbs   VARCHAR2(128);
      v_guar  VARCHAR2(20);
      v_n     NUMBER;
      v_was   VARCHAR2(200);
      v_wasg  VARCHAR2(200);
      v_otbs  VARCHAR2(200);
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
         v_was := op_value('UNDO_RETENTION');
         IF v_was IS NOT NULL THEN
            -- A run of the OP tool set the undo the same way and has not put
            -- it back yet: its record holds the values of before, not 60 s.
            v_otbs := op_value('UNDO_TABLESPACE');
            v_wasg := op_value('UNDO_GUARANTEE');
            INSERT INTO anon_meta.epf_tune (name, value, run_id) VALUES ('UNDO_RETENTION', v_was, v_run);
            INSERT INTO anon_meta.epf_tune (name, value, run_id) VALUES ('UNDO_TABLESPACE', v_otbs, v_run);
            INSERT INTO anon_meta.epf_tune (name, value, run_id) VALUES ('UNDO_GUARANTEE', v_wasg, v_run);
         ELSE
            INSERT INTO anon_meta.epf_tune (name, value, run_id) VALUES ('UNDO_RETENTION', TO_CHAR(v_ret), v_run);
            INSERT INTO anon_meta.epf_tune (name, value, run_id) VALUES ('UNDO_TABLESPACE', v_tbs, v_run);
            INSERT INTO anon_meta.epf_tune (name, value, run_id) VALUES ('UNDO_GUARANTEE', v_guar, v_run);
         END IF;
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
      -- Nor while a run of the OP tool works on this database: it set the
      -- undo the same way (op/sql/run/tune.sql) and puts it back at its end.
      BEGIN
         EXECUTE IMMEDIATE q'[
            SELECT COUNT(*)
              FROM anon_meta.anon_run r
             WHERE r.status = 'RUNNING'
               AND EXISTS (SELECT 1 FROM v$session s WHERE s.module = 'ANON R-' || LPAD(r.run_id, 6, '0'))]'
            INTO v_alive;
      EXCEPTION
         WHEN OTHERS THEN
            v_alive := 0;   -- the OP tool has not run here
      END;
      IF v_alive > 0 THEN
         put('ANON_TUNE|UNDO|KEPT|a run of OP still works: it puts them back at its end');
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

   -- --------------------------------------------------------------- index --
   -- A run of this database that still works: its own session names it in
   -- its module.
   FUNCTION run_alive RETURN BOOLEAN IS
      v_alive NUMBER;
   BEGIN
      SELECT COUNT(*) INTO v_alive
        FROM anon_meta.epf_run r
       WHERE r.status = 'RUNNING'
         AND EXISTS (SELECT 1 FROM v$session s WHERE s.module = 'EPF E-' || LPAD(r.run_id, 6, '0'));
      RETURN v_alive > 0;
   END run_alive;

   PROCEDURE index_on IS
      v_there VARCHAR2(261);
      v_ours  NUMBER;
      v_tbs   VARCHAR2(128);
      v_start PLS_INTEGER;
      v_size  NUMBER;
   BEGIN
      SELECT COUNT(*) INTO v_ours FROM anon_meta.epf_tune WHERE name = 'BULK_INDEX';
      SELECT MAX(LOWER(i.owner || '.' || i.index_name))
        INTO v_there
        FROM dba_ind_columns c
        JOIN dba_indexes i ON i.owner = c.index_owner AND i.index_name = c.index_name
       WHERE c.table_owner = 'OPPAYMENTS' AND c.table_name = 'PAYMENT'
         AND c.column_name = 'BULK_PAYMENT_ID' AND c.column_position = 1
         AND i.status IN ('VALID', 'N/A') AND i.visibility = 'VISIBLE';
      IF v_there IS NOT NULL THEN
         -- Built by an earlier run that did not drop it: still this tool's, dropped by OFF.
         IF v_ours > 0 AND v_there = LOWER(c_owner || '.' || c_index) THEN
            put('ANON_TUNE|INDEX|REUSED|' || v_there);
         ELSE
            put('ANON_TUNE|INDEX|THERE|' || v_there);
         END IF;
         RETURN;
      END IF;

      -- Where the indexes of PAYMENT are; else where OPPAYMENTS keeps most of
      -- its indexes; else its default tablespace (no clause).
      SELECT MAX(tablespace_name) KEEP (DENSE_RANK FIRST ORDER BY n DESC, tablespace_name)
        INTO v_tbs
        FROM (SELECT i.tablespace_name, COUNT(*) AS n
                FROM dba_indexes i
                JOIN dba_tablespaces s ON s.tablespace_name = i.tablespace_name
               WHERE i.table_owner = 'OPPAYMENTS' AND i.table_name = 'PAYMENT' AND i.index_type <> 'LOB'
                 AND s.contents = 'PERMANENT' AND s.status = 'ONLINE'
               GROUP BY i.tablespace_name);
      IF v_tbs IS NULL THEN
         SELECT MAX(tablespace_name) KEEP (DENSE_RANK FIRST ORDER BY n DESC, tablespace_name)
           INTO v_tbs
           FROM (SELECT i.tablespace_name, COUNT(*) AS n
                   FROM dba_indexes i
                   JOIN dba_tablespaces s ON s.tablespace_name = i.tablespace_name
                  WHERE i.owner = 'OPPAYMENTS' AND i.index_type <> 'LOB'
                    AND s.contents = 'PERMANENT' AND s.status = 'ONLINE'
                  GROUP BY i.tablespace_name);
      END IF;

      -- Recorded before it is built: a session lost during the build leaves
      -- no index the tool does not know of.
      DELETE FROM anon_meta.epf_tune WHERE name = 'BULK_INDEX';
      INSERT INTO anon_meta.epf_tune (name, value, run_id) VALUES ('BULK_INDEX', c_owner || '.' || c_index, v_run);
      COMMIT;
      v_start := DBMS_UTILITY.GET_TIME;
      BEGIN
         -- Serial and not ONLINE (Enterprise Edition only): the checks found no
         -- other session in OPPAYMENTS; a lock held a moment is waited for.
         EXECUTE IMMEDIATE 'ALTER SESSION SET ddl_lock_timeout = 60';
         EXECUTE IMMEDIATE 'CREATE INDEX ' || c_owner || '.' || c_index || ' ON ' || c_owner || '.payment (bulk_payment_id)'
                        || CASE WHEN v_tbs IS NOT NULL THEN ' TABLESPACE "' || v_tbs || '"' END;
         EXECUTE IMMEDIATE 'ALTER SESSION SET ddl_lock_timeout = 0';
      EXCEPTION
         WHEN OTHERS THEN
            put('ANON_TUNE|INDEX|FAILED|' || clean(SUBSTR(SQLERRM, 1, 300))
                || CASE WHEN v_tbs IS NOT NULL THEN ' (tablespace ' || v_tbs || ')' END);
            EXECUTE IMMEDIATE 'ALTER SESSION SET ddl_lock_timeout = 0';
            DELETE FROM anon_meta.epf_tune WHERE name = 'BULK_INDEX';
            COMMIT;
            RETURN;
      END;
      SELECT ROUND(NVL(SUM(bytes), 0) / 1048576) INTO v_size
        FROM dba_segments
       WHERE owner = c_owner AND segment_name = c_index;
      put('ANON_TUNE|INDEX|BUILT|' || LOWER(c_owner || '.' || c_index) || '|' || v_tbs
          || '|' || ROUND((DBMS_UTILITY.GET_TIME - v_start) / 100) || '|' || v_size);
   END index_on;

   PROCEDURE index_off IS
      v_name VARCHAR2(261);
   BEGIN
      SELECT MAX(value) INTO v_name FROM anon_meta.epf_tune WHERE name = 'BULK_INDEX';
      IF v_name IS NULL THEN
         put('ANON_TUNE|INDEX|NONE');
         RETURN;
      END IF;
      IF run_alive THEN
         put('ANON_TUNE|INDEX|KEPT|a run still works: it drops it at its end');
         RETURN;
      END IF;
      BEGIN
         EXECUTE IMMEDIATE 'ALTER SESSION SET ddl_lock_timeout = 60';
         EXECUTE IMMEDIATE 'DROP INDEX ' || DBMS_ASSERT.QUALIFIED_SQL_NAME(v_name);
         EXECUTE IMMEDIATE 'ALTER SESSION SET ddl_lock_timeout = 0';
      EXCEPTION
         WHEN OTHERS THEN
            EXECUTE IMMEDIATE 'ALTER SESSION SET ddl_lock_timeout = 0';
            IF SQLCODE <> -1418 THEN   -- ORA-01418: gone already (a build that never ended)
               put('ANON_TUNE|INDEX|KEPT|' || clean(SUBSTR(SQLERRM, 1, 300)));
               RETURN;
            END IF;
      END;
      DELETE FROM anon_meta.epf_tune WHERE name = 'BULK_INDEX';
      COMMIT;
      put('ANON_TUNE|INDEX|DROPPED|' || LOWER(v_name));
   END index_off;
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
      BEGIN
         index_on;
      EXCEPTION
         WHEN OTHERS THEN
            ROLLBACK;
            put('ANON_TUNE|INDEX|FAILED|' || clean(SQLERRM));
      END;
   ELSE
      BEGIN
         undo_off;
      EXCEPTION
         WHEN OTHERS THEN
            ROLLBACK;
            put('ANON_TUNE|UNDO|FAILED|' || clean(SQLERRM));
      END;
      BEGIN
         index_off;
      EXCEPTION
         WHEN OTHERS THEN
            ROLLBACK;
            put('ANON_TUNE|INDEX|KEPT|' || clean(SQLERRM));
      END;
   END IF;
   put('ANON_RESULT|OK');
END;
/
