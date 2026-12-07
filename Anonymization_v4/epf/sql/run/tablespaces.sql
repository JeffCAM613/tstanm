-- ============================================================================
-- run/tablespaces - The tablespaces of OPPAYMENTS, for the EPF tables of ANON_META
-- ============================================================================
-- Sent by the wrapper (run_epf_anonymization.sh) as SYS, once connected, when
-- config/anonymization_epf.ini leaves TABLESPACE_DATA or TABLESPACE_INDEX
-- blank: the EPF tables of ANON_META go where OPPAYMENTS keeps its own.
--
-- Prints
--   ANON_TABLESPACES|<tables>|<indexes>
-- <tables>  the tablespace that holds the most tables of OPPAYMENTS; with
--           none, the default tablespace of OPPAYMENTS.
-- <indexes> the tablespace that holds the most indexes of OPPAYMENTS; with
--           none, <tables>.
-- Only a permanent tablespace that is online (not offline, not read-only)
-- counts. Both are empty when OPPAYMENTS has neither.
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
            WHERE t.owner = 'OPPAYMENTS' AND t.temporary = 'N' AND t.dropped = 'NO'
              AND s.contents = 'PERMANENT' AND s.status = 'ONLINE'
            GROUP BY t.tablespace_name);
   IF v_tables IS NULL THEN
      SELECT MAX(u.default_tablespace)
        INTO v_tables
        FROM dba_users u
        JOIN dba_tablespaces s ON s.tablespace_name = u.default_tablespace
       WHERE u.username = 'OPPAYMENTS' AND s.contents = 'PERMANENT' AND s.status = 'ONLINE';
   END IF;

   -- A LOB's index lives with the LOB: not one of the indexes of the schema.
   SELECT MAX(tablespace_name) KEEP (DENSE_RANK FIRST ORDER BY n DESC, tablespace_name)
     INTO v_indexes
     FROM (SELECT i.tablespace_name, COUNT(*) AS n
             FROM dba_indexes i
             JOIN dba_tablespaces s ON s.tablespace_name = i.tablespace_name
            WHERE i.owner = 'OPPAYMENTS' AND i.temporary = 'N' AND i.dropped = 'NO' AND i.index_type <> 'LOB'
              AND s.contents = 'PERMANENT' AND s.status = 'ONLINE'
            GROUP BY i.tablespace_name);

   DBMS_OUTPUT.PUT_LINE('ANON_TABLESPACES|' || v_tables || '|' || NVL(v_indexes, v_tables));
END;
/
