-- ============================================================================
-- EPF instance tuning: redo logs
-- ============================================================================
-- Run as SYS on a CLONE only (the scripts of this tool are made for restored clones).
-- Usage: sqlplus -s / as sysdba @epf/sql/tune_redo.sql [target_mb] [target_groups]   (defaults 1024 and 4)
--
-- When the instance has fewer than <target_groups> redo groups of at least <target_mb> MB, it adds the
-- missing groups of <target_mb> MB (same directory as the existing members), rotates the logs, drops the
-- groups that are smaller than <target_mb> and deletes their files. Nothing happens when the instance
-- already has enough big groups. Several small groups make a big update wait on
-- "log file switch (checkpoint incomplete)". The change is permanent (it is not undone after the run).
-- Needs about <target_groups> x <target_mb> MB of free disk in the redo directory.
-- On any error while adding groups, the groups added so far are dropped again.
-- Output lines: EPF_TUNE|REDO|...
-- ============================================================================

SET SERVEROUTPUT ON SIZE UNLIMITED FORMAT WRAPPED
SET FEEDBACK OFF VERIFY OFF ECHO OFF
DEFINE target_mb = "&1"
DEFINE target_groups = "&2"

DECLARE
   c_mb      CONSTANT NUMBER := NVL(TO_NUMBER('&target_mb'), 1024);
   c_groups  CONSTANT NUMBER := NVL(TO_NUMBER('&target_groups'), 4);
   v_big     NUMBER;
   v_small   NUMBER;
   v_dir     VARCHAR2(500);
   v_max     NUMBER;
   v_grp     NUMBER;
   v_status  VARCHAR2(20);
   TYPE t_names IS TABLE OF VARCHAR2(513);
   v_created t_names := t_names();
   v_orphans t_names := t_names();
   v_dropped NUMBER := 0;

   PROCEDURE msg(p_text VARCHAR2) IS
   BEGIN
      DBMS_OUTPUT.PUT_LINE('EPF_TUNE|REDO|' || p_text);
   END msg;

   PROCEDURE state(p_label VARCHAR2) IS
      v_text VARCHAR2(1000);
   BEGIN
      SELECT LISTAGG(group# || ':' || ROUND(bytes / 1048576) || 'MB:' || status, ' ') WITHIN GROUP (ORDER BY group#) INTO v_text FROM v$log;
      msg(p_label || ' ' || v_text);
   END state;
BEGIN
   SELECT COUNT(CASE WHEN bytes >= c_mb * 1048576 THEN 1 END), COUNT(CASE WHEN bytes < c_mb * 1048576 THEN 1 END)
     INTO v_big, v_small FROM v$log;
   state('BEFORE');
   IF v_big >= c_groups THEN
      msg('SKIPPED: ' || v_big || ' group(s) of at least ' || c_mb || ' MB already');
      RETURN;
   END IF;

   SELECT SUBSTR(member, 1, INSTR(member, '/', -1)) INTO v_dir FROM v$logfile WHERE ROWNUM = 1;
   SELECT MAX(group#) INTO v_max FROM v$log;
   msg('adding ' || (c_groups - v_big) || ' group(s) of ' || c_mb || ' MB in ' || v_dir);
   FOR i IN 1 .. c_groups - v_big LOOP
      v_grp := v_max + i;
      BEGIN
         EXECUTE IMMEDIATE 'ALTER DATABASE ADD LOGFILE GROUP ' || v_grp || ' (''' || v_dir || 'G' || v_grp || '_1.log'') SIZE ' || c_mb || 'M';
         v_created.EXTEND;
         v_created(v_created.COUNT) := TO_CHAR(v_grp);
      EXCEPTION
         WHEN OTHERS THEN
            msg('ERROR adding group ' || v_grp || ': ' || SUBSTR(SQLERRM, 1, 150) || ' - reverting');
            FOR j IN 1 .. v_created.COUNT LOOP
               BEGIN
                  EXECUTE IMMEDIATE 'ALTER DATABASE DROP LOGFILE GROUP ' || v_created(j);
               EXCEPTION
                  WHEN OTHERS THEN
                     msg('could not drop group ' || v_created(j) || ': ' || SUBSTR(SQLERRM, 1, 100));
               END;
            END LOOP;
            msg('FAILED: nothing changed (check free disk space in ' || v_dir || ')');
            state('AFTER');
            RETURN;
      END;
   END LOOP;

   FOR i IN 1 .. 6 LOOP
      EXECUTE IMMEDIATE 'ALTER SYSTEM SWITCH LOGFILE';
   END LOOP;
   EXECUTE IMMEDIATE 'ALTER SYSTEM CHECKPOINT';

   FOR r IN (SELECT group# FROM v$log WHERE bytes < c_mb * 1048576 ORDER BY group#) LOOP
      FOR attempt IN 1 .. 20 LOOP
         SELECT status INTO v_status FROM v$log WHERE group# = r.group#;
         IF v_status = 'INACTIVE' THEN
            FOR m IN (SELECT member FROM v$logfile WHERE group# = r.group#) LOOP
               v_orphans.EXTEND;
               v_orphans(v_orphans.COUNT) := m.member;
            END LOOP;
            BEGIN
               EXECUTE IMMEDIATE 'ALTER DATABASE DROP LOGFILE GROUP ' || r.group#;
               v_dropped := v_dropped + 1;
            EXCEPTION
               WHEN OTHERS THEN
                  msg('could not drop group ' || r.group# || ': ' || SUBSTR(SQLERRM, 1, 100));
                  v_orphans.TRIM(v_orphans.COUNT);
            END;
            EXIT;
         END IF;
         EXECUTE IMMEDIATE 'ALTER SYSTEM SWITCH LOGFILE';
         EXECUTE IMMEDIATE 'ALTER SYSTEM CHECKPOINT';
         DBMS_LOCK.SLEEP(3);
      END LOOP;
   END LOOP;

   -- DROP LOGFILE GROUP leaves the file on disk: remove the files of the dropped groups.
   IF v_orphans.COUNT > 0 THEN
      BEGIN
         EXECUTE IMMEDIATE 'CREATE OR REPLACE DIRECTORY EPF_REDO_CLEANUP AS ''' || RTRIM(v_dir, '/') || '''';
         FOR i IN 1 .. v_orphans.COUNT LOOP
            BEGIN
               UTL_FILE.FREMOVE('EPF_REDO_CLEANUP', SUBSTR(v_orphans(i), INSTR(v_orphans(i), '/', -1) + 1));
            EXCEPTION
               WHEN OTHERS THEN
                  msg('file not removed (delete by hand): ' || v_orphans(i));
            END;
         END LOOP;
         EXECUTE IMMEDIATE 'DROP DIRECTORY EPF_REDO_CLEANUP';
      EXCEPTION
         WHEN OTHERS THEN
            msg('file cleanup skipped: ' || SUBSTR(SQLERRM, 1, 100));
      END;
   END IF;
   msg('DONE: added ' || v_created.COUNT || ', dropped ' || v_dropped || ' undersized group(s)');
   state('AFTER');
END;
/
EXIT
