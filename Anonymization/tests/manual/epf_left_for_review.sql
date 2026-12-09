-- ============================================================================
-- EPF: what the verification left for review - read-only, counts only
-- ============================================================================
--   sqlplus sys@<TNS> as sysdba @tests/manual/epf_left_for_review.sql [run]
--
-- When an EPF run ends REVIEW REQUIRED (exit code 3), on the same database.
-- From EPF 0.9.4 the verification keeps, for each check it left for review, a
-- query that lists its values and the lines of the site inventory that settle
-- it (anon_meta.epf_verify_fix: report.html and verify.txt show them). This
-- prints what the values of each check are, to help decide between those
-- lines:
--   - no letter or digit;
--   - a party or account code that OP replaced (anon_meta.code_map);
--   - a replacement: OP's (code_map), or one of EPF's own (epf_code_own);
--   - else, by shape: digits only, letters only, letters and digits, other.
-- For each kind: the different values, the rows that hold them and their
-- lengths. A check of a key/value column (secured_data.code [other
-- nom_table]) is counted by key; the keys are those the lines name. No value
-- is printed, so the output can be shared. It changes nothing.
--
-- run: the run's number (11 for E-000011); none: the last run that left
-- such checks. A value OP replaced asks for a CODE line; values with no client
-- data (currency codes, a status) for a KEEP line.
-- ============================================================================

SET TERMOUT OFF
COLUMN 1 NEW_VALUE 1
SELECT NULL "1" FROM dual WHERE ROWNUM = 0;
SET TERMOUT ON

SET SERVEROUTPUT ON SIZE UNLIMITED FORMAT WRAPPED
SET FEEDBACK OFF
SET VERIFY OFF
SET ECHO OFF
SET TAB OFF
SET LINESIZE 200
SET TRIMOUT ON

ALTER SESSION SET NLS_SORT = BINARY;
ALTER SESSION SET NLS_COMP = BINARY;

DECLARE
   v_run    NUMBER;
   v_n      NUMBER;
   v_col    VARCHAR2(128);
   v_key    VARCHAR2(128);
   v_val    VARCHAR2(200);
   v_base   VARCHAR2(4000);
   v_sql    VARCHAR2(32767);
   c        SYS_REFCURSOR;
   f        SYS_REFCURSOR;
   v_seq    NUMBER;
   v_check  VARCHAR2(300);
   v_query  VARCHAR2(4000);
   r_key    VARCHAR2(4000);
   r_kind   VARCHAR2(60);
   r_vals   NUMBER;
   r_rows   NUMBER;
   r_min    NUMBER;
   r_max    NUMBER;

   PROCEDURE say(p_text IN VARCHAR2 DEFAULT NULL) IS
   BEGIN
      DBMS_OUTPUT.PUT_LINE(p_text);
   END say;

   FUNCTION fmt(p_n IN NUMBER) RETURN VARCHAR2 IS
   BEGIN
      RETURN TRIM(TO_CHAR(p_n, '999G999G999G990', 'NLS_NUMERIC_CHARACTERS=''.,'''));
   END fmt;
BEGIN
   BEGIN
      EXECUTE IMMEDIATE 'SELECT COUNT(*) FROM anon_meta.epf_verify_fix' INTO v_n;
   EXCEPTION
      WHEN OTHERS THEN
         IF SQLCODE <> -942 THEN
            RAISE;
         END IF;
         say('ANON_META has no epf_verify_fix: its EPF is older than 0.9.4. Run EPF 0.9.4 (or its');
         say('verification) on this copy first.');
         RETURN;
   END;
   v_run := TO_NUMBER(NULLIF(TRIM('&1'), ''));
   IF v_run IS NULL THEN
      EXECUTE IMMEDIATE 'SELECT MAX(run_id) FROM anon_meta.epf_verify_fix' INTO v_run;
   END IF;
   EXECUTE IMMEDIATE 'SELECT COUNT(*) FROM anon_meta.epf_verify_fix WHERE run_id = :1' INTO v_n USING v_run;
   IF v_n = 0 THEN
      say(CASE WHEN v_run IS NULL THEN 'No EPF run of this database left a check for review.'
               ELSE 'Run E-' || LPAD(v_run, 6, '0') || ' left no check for review.' END);
      RETURN;
   END IF;
   say('Run E-' || LPAD(v_run, 6, '0') || ': ' || v_n || ' check(s) left for review. Their queries and lines:'
       || ' report.html or verify.txt of that run.');

   OPEN f FOR 'SELECT seq, check_name, query_text FROM anon_meta.epf_verify_fix WHERE run_id = :1 ORDER BY seq'
      USING v_run;
   LOOP
      FETCH f INTO v_seq, v_check, v_query;
      EXIT WHEN f%NOTFOUND;
      say;
      say(v_check);
      -- The column of the check, and the key of a key/value column ([other <key>]).
      v_col := UPPER(REGEXP_SUBSTR(v_check, '^[^.]+\.([^ ]+)', 1, 1, NULL, 1));
      v_key := UPPER(REGEXP_SUBSTR(v_check, '\[other ([^]]+)\]', 1, 1, NULL, 1));
      IF v_query IS NULL OR INSTR(v_query, 'COUNT(*) AS n') = 0 THEN
         say('  a LOB or LONG column (or a query too long to keep): its query shows the start of each value.');
         CONTINUE;
      END IF;
      -- Its query, without its order and its limit: every value, with its rows (n).
      v_base := REGEXP_REPLACE(v_query, '\s+ORDER BY .*$', '', 1, 1, 'n');
      v_val := 'TO_CHAR(q.' || v_col || ')';
      v_sql := 'SELECT k, kind, COUNT(DISTINCT v), SUM(n), MIN(LENGTH(v)), MAX(LENGTH(v)) FROM ('
            || 'SELECT ' || CASE WHEN v_key IS NOT NULL THEN 'NVL(TO_CHAR(q.' || v_key || '), ''(no key)'')' ELSE 'NULL' END || ' k, '
            || v_val || ' v, q.n, CASE'
            || ' WHEN NOT REGEXP_LIKE(' || v_val || ', ''[[:alnum:]]'') THEN ''1 no letter or digit'''
            || ' WHEN EXISTS (SELECT 1 FROM anon_meta.code_map m WHERE m.old_code = ' || v_val
            || ' AND m.id_applied = ''Y'') THEN ''2 a code OP replaced'''
            || ' WHEN EXISTS (SELECT 1 FROM anon_meta.code_map m WHERE m.new_code = ' || v_val
            || ') THEN ''3 a replacement of OP'''
            || ' WHEN EXISTS (SELECT 1 FROM anon_meta.epf_code_own o WHERE o.dst = ' || v_val
            || ') THEN ''4 a replacement of EPF''''s own'''
            || ' WHEN REGEXP_LIKE(' || v_val || ', ''^[0-9]+$'') THEN ''5 digits only'''
            || ' WHEN REGEXP_LIKE(' || v_val || ', ''^[A-Za-z]+$'') THEN ''6 letters only'''
            || ' WHEN REGEXP_LIKE(' || v_val || ', ''^[A-Za-z0-9]+$'') THEN ''7 letters and digits'''
            || ' ELSE ''8 with spaces or signs'' END kind'
            || ' FROM (' || v_base || ') q) GROUP BY k, kind ORDER BY k, kind';
      say('  ' || CASE WHEN v_key IS NOT NULL THEN RPAD(LOWER(v_key), 32) END
          || RPAD('what the values are', 28) || LPAD('values', 10) || LPAD('rows', 12) || LPAD('length', 10));
      BEGIN
         OPEN c FOR v_sql;
         LOOP
            FETCH c INTO r_key, r_kind, r_vals, r_rows, r_min, r_max;
            EXIT WHEN c%NOTFOUND;
            say('  ' || CASE WHEN v_key IS NOT NULL THEN RPAD(SUBSTR(r_key, 1, 31), 32) END
                || RPAD(SUBSTR(r_kind, 3), 28) || LPAD(fmt(r_vals), 10) || LPAD(fmt(r_rows), 12)
                || LPAD(r_min || CASE WHEN r_max > r_min THEN '-' || r_max END, 10));
         END LOOP;
         CLOSE c;
      EXCEPTION
         WHEN OTHERS THEN
            IF c%ISOPEN THEN
               CLOSE c;
            END IF;
            say('  could not be counted: ' || SQLERRM);
      END;
   END LOOP;
   CLOSE f;
   say;
   say('A code OP replaced: a CODE line (PARTY or BANK_ACCOUNT, as the column''s other CODE lines). No client');
   say('data: a KEEP line. Then run EPF again on this copy, a dry run first.');
END;
/

EXIT
