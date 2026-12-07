-- ============================================================================
-- run/tablespaces - The tablespaces of OP, for ANON_META
-- ============================================================================
-- Sent by the wrapper (run_op_anonymization.bat or .sh) as SYS, once
-- connected, when config/anonymization.ini leaves TABLESPACE_DATA or
-- TABLESPACE_INDEX blank: ANON_META goes where OP keeps its own tables and
-- indexes.
--
-- Prints
--   ANON_TABLESPACES|<tables>|<indexes>
-- <tables>  the tablespace that holds the most tables of OP; with none, the
--           default tablespace of OP.
-- <indexes> the tablespace that holds the most indexes of OP; with none,
--           <tables>.
-- Only a permanent tablespace that is online (not offline, not read-only)
-- counts. Both are empty when OP has neither.
-- ============================================================================

SET ECHO OFF TAB OFF FEEDBACK OFF VERIFY OFF HEADING OFF PAGESIZE 0 LINESIZE 32767 TRIMOUT ON
SET SERVEROUTPUT ON SIZE UNLIMITED FORMAT WRAPPED
WHENEVER SQLERROR CONTINUE

DECLARE
   v_tables  VARCHAR2(128);
   v_indexes VARCHAR2(128);
BEGIN
   SELECT MAX(tablespace_name) KEEP (DENSE_RANK FIRST ORDER BY n DESC, tablespace_name)
     INTO v_tables
     FROM (SELECT t.tablespace_name, COUNT(*) AS n
             FROM dba_tables t
             JOIN dba_tablespaces s ON s.tablespace_name = t.tablespace_name
            WHERE t.owner = 'OP' AND t.temporary = 'N' AND t.dropped = 'NO'
              AND s.contents = 'PERMANENT' AND s.status = 'ONLINE'
            GROUP BY t.tablespace_name);
   IF v_tables IS NULL THEN
      SELECT MAX(u.default_tablespace)
        INTO v_tables
        FROM dba_users u
        JOIN dba_tablespaces s ON s.tablespace_name = u.default_tablespace
       WHERE u.username = 'OP' AND s.contents = 'PERMANENT' AND s.status = 'ONLINE';
   END IF;

   -- A LOB's index lives with the LOB: not one of the indexes of the schema.
   SELECT MAX(tablespace_name) KEEP (DENSE_RANK FIRST ORDER BY n DESC, tablespace_name)
     INTO v_indexes
     FROM (SELECT i.tablespace_name, COUNT(*) AS n
             FROM dba_indexes i
             JOIN dba_tablespaces s ON s.tablespace_name = i.tablespace_name
            WHERE i.owner = 'OP' AND i.temporary = 'N' AND i.dropped = 'NO' AND i.index_type <> 'LOB'
              AND s.contents = 'PERMANENT' AND s.status = 'ONLINE'
            GROUP BY i.tablespace_name);

   DBMS_OUTPUT.PUT_LINE('ANON_TABLESPACES|' || v_tables || '|' || NVL(v_indexes, v_tables));
END;
/
