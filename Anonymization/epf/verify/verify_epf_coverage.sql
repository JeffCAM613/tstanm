-- ============================================================================
-- EPF Anonymization - Coverage Verification
-- ============================================================================
-- Proves, read-only, that the EPF anonymization removed from OPPAYMENTS what it
-- was supposed to. The wrapper runs it at the end of every run; it can be run
-- by hand on any copy, as SYSDBA (in the PDB when the database is a CDB):
--
--   sqlplus / as sysdba @epf/verify/verify_epf_coverage.sql [run id]
--
-- With no run id: the latest completed run (EXECUTE) of this database. The
-- result of each check is also written to anon_meta.epf_verify_result; an
-- earlier verification of the same run is replaced:
--   SELECT part, status, bad_rows, check_name, detail FROM anon_meta.epf_verify_result
--    WHERE run_id = <run id> AND status NOT IN ('PASS', 'INFO', 'SKIP') ORDER BY part;
-- It changes nothing in OPPAYMENTS and nothing in the maps.
--
-- ----------------------------------------------------------------------------
-- THE VERDICT, AND THE EXIT CODE THAT CARRIES IT (as op/verify/verify_op_coverage.sql)
-- ----------------------------------------------------------------------------
--   PASS        0  nothing original left, nothing pending, every protection on
--   FAIL        2  a value the run should have changed is an original, or no
--                  replacement the run made; or a row hash is stale
--   REVIEW      3  values nobody decided on: a REVIEW column that holds a value,
--                  a character column or a key the inventory does not name, or
--                  a check this script could not run
--   INCOMPLETE  4  no exposure where protection was on, but the bank details of
--                  the payments were kept (PAYMENT_BANK_DETAILS = N)
--   (1 means the verifier itself could not run.)
--
-- ----------------------------------------------------------------------------
-- WHAT IT CHECKS, AND WHY THIS WAY
-- ----------------------------------------------------------------------------
-- It reads the inventory the run worked from (anon_meta.epf_item, loaded from
-- config/inventory_epf.csv), not the lists inside the packages: a column the
-- inventory names and a package forgot is found here. Each rule is checked
-- against what it promises, with the maps the run kept:
--   SYNTHETIC       every value is an output of its A3 map (an IBAN as the pair
--                   BBAN and check digits)
--   CODE, party or account   every value is a replacement OP applied (code_map),
--                   or one EPF gave a code OP never had (epf_code_own)
--   CODE, BIC      every bank, location and branch is a replacement
--                   (component_map); a whole BIC is read by its [layout]
--   TRANSLATE       every value is an output of the map of its domain
--   NULL_OUT        the column is empty (or the marker of a NOT NULL column)
--   LABEL           the value is its prefix and the key of its row
--   RANDOM_DIGITS   the column was scrambled, and no letter is left
--   CODE_IN_TEXT    no quoted code of the text is an original OP replaced
--   DESCRIPTION, SELF_CODE (USER)   the value is the login of the user
--   INERT           the value is a placeholder
--   RESET           the password is EPF (where the application's bcrypt does
--                   not run: the fixed bcrypt of EPF the run writes there)
--   HASH            rows chosen at random have the hash the application computes
--   REVIEW          the column holds no value
--   KEEP            nothing to check
-- And: the character columns with no inventory row, the values of a key/value
-- column under keys no row names, the triggers a run disabled.
-- The originals are not stored. A value that is no replacement is looked up by
-- its keyed hash in its map: that tells an original left from a value the run
-- never saw. Only those few values are hashed.
-- ============================================================================

SET SERVEROUTPUT ON SIZE UNLIMITED FORMAT WRAPPED
SET LINESIZE 220
SET TAB OFF
SET PAGESIZE 0
SET FEEDBACK OFF
SET VERIFY OFF
SET HEADING OFF
SET TRIMSPOOL ON
SET TRIMOUT ON
SET DEFINE ON

-- The run id is optional: with none given, the first argument is empty.
SET TERMOUT OFF
COLUMN 1 NEW_VALUE 1
SELECT NULL "1" FROM dual WHERE 1 = 0;
SET TERMOUT ON

VARIABLE verdict_rc NUMBER
EXEC :verdict_rc := 1

WHENEVER SQLERROR EXIT FAILURE

DECLARE
   c_pass     CONSTANT VARCHAR2(10) := 'PASS';
   c_fail     CONSTANT VARCHAR2(10) := 'FAIL';
   c_review   CONSTANT VARCHAR2(10) := 'REVIEW';
   c_disabled CONSTANT VARCHAR2(10) := 'DISABLED';
   c_warn     CONSTANT VARCHAR2(10) := 'WARN';
   c_info     CONSTANT VARCHAR2(10) := 'INFO';
   c_skip     CONSTANT VARCHAR2(10) := 'SKIP';

   c_parts CONSTANT VARCHAR2(100) := 'A3 CODES BIC REFS KEYVALUE NULLOUT LABELS TEXT CONFIG';
   -- The bcrypt of EPF the run writes where the application's bcrypt (a Java
   -- class) does not run (66_install_e2e.sql).
   c_epf_bcrypt CONSTANT VARCHAR2(60) := '$2a$10$EPFAnonymization0Salte7qccK1TDjrr0JKe4//YXE7c19eXDg1q';
   -- What the run writes in place of a value: the marker of a NOT NULL text
   -- column (63_install_e2d_nullout.sql) and the placeholders of INERT
   -- (66_install_e2e.sql).
   c_marker CONSTANT VARCHAR2(10) := 'ANONYMIZED';
   c_places CONSTANT VARCHAR2(200) :=
      '''ANONYMIZED'', ''epf_user'', ''http://localhost.invalid'', ''localhost.invalid'','
      || ' ''epf@example.invalid'', ''/tmp/epf_inert''';
   -- OP's BIC shapes (55_install_e2b_bic.sql), and the branch a BIC keeps.
   c_bic_shape CONSTANT VARCHAR2(200) :=
      '^[ABCDEFGHIJKLMNOPQRSTUVWXYZ0-9]{4}[ABCDEFGHIJKLMNOPQRSTUVWXYZ]{2}[ABCDEFGHIJKLMNOPQRSTUVWXYZ0-9]{2}'
      || '([ABCDEFGHIJKLMNOPQRSTUVWXYZ0-9]{3})?$';
   c_22c_shape CONSTANT VARCHAR2(200) :=
      '^[ABCDEFGHIJKLMNOPQRSTUVWXYZ0-9]{6}[0-9]{4}[ABCDEFGHIJKLMNOPQRSTUVWXYZ0-9]{6}$';
   c_primary   CONSTANT VARCHAR2(3) := 'XXX';
   -- Rows of a table whose hash is computed again, chosen at random.
   c_hash_rows CONSTANT PLS_INTEGER := 1000;
   -- Values that are no replacement, looked up by their keyed hash (per column).
   c_probe     CONSTANT PLS_INTEGER := 500;

   v_arg     VARCHAR2(200) := TRIM('&1');
   v_db      VARCHAR2(30)  := SYS_CONTEXT('USERENV', 'DB_NAME');
   v_run     NUMBER;
   v_mode    VARCHAR2(10);
   v_status  VARCHAR2(20);
   v_mask    VARCHAR2(1);
   v_items   NUMBER;
   v_verdict VARCHAR2(12);

   v_passed   PLS_INTEGER := 0;
   v_failed   PLS_INTEGER := 0;
   v_review   PLS_INTEGER := 0;
   v_disabled PLS_INTEGER := 0;
   v_warned   PLS_INTEGER := 0;
   v_skipped  PLS_INTEGER := 0;

   -- How to settle what was left for review (anon_meta.epf_verify_fix, 0.9.4): an
   -- ANON_META of an earlier version has no such table, and goes without.
   v_fixes    PLS_INTEGER := 0;
   v_fix_ok   BOOLEAN := TRUE;

   -- One inventory row, with what the database says of its column.
   TYPE t_item IS RECORD (
      seq      NUMBER,
      tab      VARCHAR2(128),
      col      VARCHAR2(128),
      rule     VARCHAR2(20),
      cat      VARCHAR2(30),
      notes    VARCHAR2(4000),
      name     VARCHAR2(300),     -- the check: table.column [only-if]
      cond     VARCHAR2(32767),   -- the rows it covers; NULL when its [only-if] cannot be read
      scoped   BOOLEAN,           -- it has an [only-if]
      present  BOOLEAN,
      dtype    VARCHAR2(106),
      nullable VARCHAR2(1),
      width    NUMBER,
      uniq     BOOLEAN);
   TYPE t_items IS TABLE OF t_item INDEX BY PLS_INTEGER;
   g_items t_items;

   TYPE t_set IS TABLE OF PLS_INTEGER INDEX BY VARCHAR2(4000);
   g_rep  t_set;   -- component_map: type CHR(1) replacement
   g_org  t_set;   -- component_map: type CHR(1) original
   g_code t_set;   -- code_map lookups of CODE_IN_TEXT: 1 an original left, 0 not

   -- -------------------------------------------------------------------------
   PROCEDURE say(p_text IN VARCHAR2 DEFAULT NULL) IS
   BEGIN
      DBMS_OUTPUT.PUT_LINE(p_text);
   END say;


   PROCEDURE heading(p_text IN VARCHAR2) IS
   BEGIN
      say;
      say('====================================================================');
      say(' ' || p_text);
      say('====================================================================');
   END heading;


   FUNCTION n(p IN NUMBER) RETURN VARCHAR2 IS
   BEGIN
      RETURN TO_CHAR(NVL(p, 0), 'FM999,999,999,990');
   END n;


   -- An error that ends the verification: the session or the call is gone.
   FUNCTION fatal(p_code IN NUMBER) RETURN BOOLEAN IS
   BEGIN
      RETURN p_code IN (-28, -1012, -1013, -1089, -3113, -3114, -3135);
   END fatal;


   -- One result: written to anon_meta.epf_verify_result and, unless it passed,
   -- printed. Only what needs attention is printed: a clean run of 300 checks
   -- would otherwise bury its own result.
   PROCEDURE record(
      p_part   IN VARCHAR2,
      p_status IN VARCHAR2,
      p_check  IN VARCHAR2,
      p_bad    IN NUMBER DEFAULT NULL,
      p_total  IN NUMBER DEFAULT NULL,
      p_detail IN VARCHAR2 DEFAULT NULL)
   IS
      PRAGMA AUTONOMOUS_TRANSACTION;
   BEGIN
      INSERT INTO anon_meta.epf_verify_result (run_id, part, status, bad_rows, total_rows, check_name, detail)
      VALUES (v_run, p_part, p_status, p_bad, p_total, SUBSTR(p_check, 1, 300), SUBSTR(p_detail, 1, 2000));
      COMMIT;

      CASE p_status
         WHEN c_pass     THEN v_passed   := v_passed + 1;
         WHEN c_fail     THEN v_failed   := v_failed + 1;
         WHEN c_review   THEN v_review   := v_review + 1;
         WHEN c_disabled THEN v_disabled := v_disabled + 1;
         WHEN c_warn     THEN v_warned   := v_warned + 1;
         WHEN c_skip     THEN v_skipped  := v_skipped + 1;
         ELSE NULL;
      END CASE;

      IF p_status IN (c_fail, c_review, c_disabled, c_warn) THEN
         say('  ' || RPAD(p_status, 9) || RPAD(SUBSTR(p_check, 1, 58), 60)
                  || CASE WHEN p_bad IS NOT NULL
                          THEN n(p_bad) || CASE WHEN p_total IS NOT NULL THEN ' of ' || n(p_total) END END);
         IF p_detail IS NOT NULL THEN
            say('           ' || SUBSTR(p_detail, 1, 200));
         END IF;
      END IF;
   END record;


   -- "checked N, failed M" for a part. What is not in this database, and what
   -- the bank-details answer keeps, was not checked: it follows in brackets.
   PROCEDURE say_checked(p_part IN VARCHAR2) IS
      v_checked NUMBER;
      v_bad     NUMBER;
      v_absent  NUMBER;
      v_off     NUMBER;
      v_more    VARCHAR2(200);
   BEGIN
      SELECT COUNT(CASE WHEN status IN (c_pass, c_fail, c_review) THEN 1 END),
             COUNT(CASE WHEN status = c_fail THEN 1 END),
             COUNT(CASE WHEN status = c_skip THEN 1 END),
             COUNT(CASE WHEN status = c_disabled THEN 1 END)
        INTO v_checked, v_bad, v_absent, v_off
        FROM anon_meta.epf_verify_result
       WHERE run_id = v_run AND part = p_part;
      IF v_absent > 0 THEN
         v_more := v_absent || ' not in this database';
      END IF;
      IF v_off > 0 THEN
         v_more := v_more || CASE WHEN v_more IS NOT NULL THEN ', ' END || v_off || ' kept as they are';
      END IF;
      say;
      say('  checked ' || v_checked || ', failed ' || v_bad
          || CASE WHEN v_more IS NOT NULL THEN ' (' || v_more || ')' END);
   END say_checked;


   -- The value of an option of the notes: [name: value] or [name=value].
   FUNCTION opt(p_notes IN VARCHAR2, p_name IN VARCHAR2) RETURN VARCHAR2 IS
   BEGIN
      RETURN TRIM(REGEXP_SUBSTR(p_notes, '\[\s*' || p_name || '\s*[:=]\s*([^]]*)\]', 1, 1, 'i', 1));
   END opt;


   -- The rows an item covers, from its [only-if: <col> [not] in|like (<v>, ...)],
   -- compared in capitals as OP does: '1 = 1' when it has none, NULL when it
   -- cannot be read.
   FUNCTION only_if(p_notes IN VARCHAR2) RETURN VARCHAR2 IS
      c_if CONSTANT VARCHAR2(100) := '^([a-z][a-z0-9_$#]*)\s+(not\s+)?(in|like)\s*\((.*)\)$';
      v_opt  VARCHAR2(4000) := opt(p_notes, 'only-if');
      v_col  VARCHAR2(200);
      v_like BOOLEAN;
      v_list VARCHAR2(4000);
      v_val  VARCHAR2(4000);
      v_out  VARCHAR2(32767);
      i      PLS_INTEGER := 1;
   BEGIN
      IF v_opt IS NULL THEN
         RETURN '1 = 1';
      ELSIF NOT REGEXP_LIKE(v_opt, c_if, 'i') THEN
         RETURN NULL;
      END IF;
      v_col  := 'UPPER(t.' || LOWER(REGEXP_SUBSTR(v_opt, c_if, 1, 1, 'i', 1)) || ')';
      v_like := UPPER(REGEXP_SUBSTR(v_opt, c_if, 1, 1, 'i', 3)) = 'LIKE';
      v_list := REGEXP_SUBSTR(v_opt, c_if, 1, 1, 'i', 4);
      LOOP
         v_val := REGEXP_SUBSTR(v_list, '[^,]+', 1, i);
         EXIT WHEN v_val IS NULL;
         i := i + 1;
         v_val := '''' || REPLACE(UPPER(TRIM(v_val)), '''', '''''') || '''';
         v_out := v_out || CASE WHEN v_out IS NOT NULL THEN CASE WHEN v_like THEN ' OR ' ELSE ', ' END END
               || CASE WHEN v_like THEN v_col || ' LIKE ' END || v_val;
      END LOOP;
      IF v_out IS NULL THEN
         RETURN NULL;
      END IF;
      RETURN CASE WHEN REGEXP_SUBSTR(v_opt, c_if, 1, 1, 'i', 2) IS NOT NULL THEN 'NOT ' END
          || CASE WHEN v_like THEN '(' || v_out || ')' ELSE v_col || ' IN (' || v_out || ')' END;
   END only_if;


   -- The column an [only-if] reads (the key of a key/value table).
   FUNCTION only_if_column(p_notes IN VARCHAR2) RETURN VARCHAR2 IS
   BEGIN
      RETURN UPPER(REGEXP_SUBSTR(opt(p_notes, 'only-if'), '^([a-z][a-z0-9_$#]*)', 1, 1, 'i', 1));
   END only_if_column;


   FUNCTION pk_column(p_tab IN VARCHAR2) RETURN VARCHAR2 IS
      v_col VARCHAR2(128);
   BEGIN
      SELECT MIN(cc.column_name) INTO v_col
        FROM dba_constraints c
        JOIN dba_cons_columns cc ON cc.owner = c.owner AND cc.constraint_name = c.constraint_name
       WHERE c.owner = 'OPPAYMENTS' AND c.table_name = p_tab AND c.constraint_type = 'P'
         AND (SELECT COUNT(*) FROM dba_cons_columns x
               WHERE x.owner = c.owner AND x.constraint_name = c.constraint_name) = 1;
      RETURN v_col;
   END pk_column;


   FUNCTION has_column(p_tab IN VARCHAR2, p_col IN VARCHAR2) RETURN BOOLEAN IS
      v_n PLS_INTEGER;
   BEGIN
      SELECT COUNT(*) INTO v_n FROM dba_tab_columns
       WHERE owner = 'OPPAYMENTS' AND table_name = p_tab AND column_name = p_col;
      RETURN v_n > 0;
   END has_column;


   FUNCTION is_lob(p_type IN VARCHAR2) RETURN BOOLEAN IS
   BEGIN
      RETURN p_type IN ('CLOB', 'NCLOB', 'BLOB');
   END is_lob;


   -- SQL: the column of item i holds something.
   FUNCTION filled(i IN PLS_INTEGER) RETURN VARCHAR2 IS
      v_c VARCHAR2(200) := 't.' || g_items(i).col;
   BEGIN
      IF is_lob(g_items(i).dtype) THEN
         RETURN '(' || v_c || ' IS NOT NULL AND DBMS_LOB.GETLENGTH(' || v_c || ') > 0)';
      END IF;
      RETURN v_c || ' IS NOT NULL';
   END filled;


   -- SQL: the text of item i's column, as it compares (a CHAR without its padding).
   FUNCTION text_of(i IN PLS_INTEGER) RETURN VARCHAR2 IS
      v_c VARCHAR2(200) := 't.' || g_items(i).col;
   BEGIN
      RETURN CASE WHEN g_items(i).dtype IN ('CHAR', 'NCHAR') THEN 'RTRIM(' || v_c || ')'
                  WHEN g_items(i).dtype IN ('CLOB', 'NCLOB') THEN 'DBMS_LOB.SUBSTR(' || v_c || ', 4000, 1)'
                  ELSE v_c END;
   END text_of;


   -- Rows of item i in its scope (p_total) and, among them, rows that hold
   -- something (p_filled) and rows the condition finds (p_bad).
   PROCEDURE count_rows(i IN PLS_INTEGER, p_bad IN VARCHAR2, p_filled OUT NUMBER, p_found OUT NUMBER) IS
   BEGIN
      EXECUTE IMMEDIATE
         'SELECT COUNT(CASE WHEN ' || filled(i) || ' THEN 1 END),'
      || '       COUNT(CASE WHEN ' || filled(i) || ' AND (' || p_bad || ') THEN 1 END)'
      || '  FROM oppayments.' || g_items(i).tab || ' t WHERE ' || g_items(i).cond
         INTO p_filled, p_found;
   END count_rows;


   PROCEDURE load_items IS
      i PLS_INTEGER := 0;
   BEGIN
      FOR r IN (SELECT it.seq, UPPER(it.table_name) tab, UPPER(it.column_name) col, UPPER(it.rule) rule,
                       UPPER(it.category) cat, it.notes, c.data_type, c.nullable,
                       NVL(NULLIF(c.char_length, 0), c.data_length) width,
                       (SELECT COUNT(*)
                          FROM dba_ind_columns ic
                          JOIN dba_indexes ix ON ix.owner = ic.index_owner AND ix.index_name = ic.index_name
                         WHERE ic.table_owner = 'OPPAYMENTS' AND ic.table_name = c.table_name
                           AND ic.column_name = c.column_name AND ix.uniqueness = 'UNIQUE') uniq
                  FROM anon_meta.epf_item it
                  LEFT JOIN dba_tab_columns c
                    ON c.owner = 'OPPAYMENTS' AND c.table_name = UPPER(it.table_name)
                   AND c.column_name = UPPER(it.column_name)
                 WHERE it.column_name <> '*'
                 ORDER BY it.seq) LOOP
         i := i + 1;
         g_items(i).seq      := r.seq;
         g_items(i).tab      := r.tab;
         g_items(i).col      := r.col;
         g_items(i).rule     := r.rule;
         g_items(i).cat      := r.cat;
         g_items(i).notes    := r.notes;
         g_items(i).cond     := only_if(r.notes);
         g_items(i).scoped   := opt(r.notes, 'only-if') IS NOT NULL;
         g_items(i).present  := r.data_type IS NOT NULL;
         g_items(i).dtype    := r.data_type;
         g_items(i).nullable := r.nullable;
         g_items(i).width    := r.width;
         g_items(i).uniq     := r.uniq > 0;
         g_items(i).name     := LOWER(r.tab || '.' || r.col)
                             || CASE WHEN g_items(i).scoped
                                     THEN ' [' || CASE WHEN LENGTH(opt(r.notes, 'only-if')) > 80
                                                       THEN SUBSTR(opt(r.notes, 'only-if'), 1, 77) || '...'
                                                       ELSE opt(r.notes, 'only-if') END || ']' END;
      END LOOP;
   END load_items;


   -- False, with its result, when item i cannot be checked: its column is not
   -- in this database, or its [only-if] cannot be read.
   FUNCTION checkable(p_part IN VARCHAR2, i IN PLS_INTEGER) RETURN BOOLEAN IS
   BEGIN
      IF NOT g_items(i).present THEN
         record(p_part, c_skip, g_items(i).name, NULL, NULL, 'not in this database');
         RETURN FALSE;
      ELSIF g_items(i).cond IS NULL THEN
         record(p_part, c_review, g_items(i).name, NULL, NULL,
                'its [only-if: ...] cannot be read, so its rows were not checked: look at them by hand');
         RETURN FALSE;
      END IF;
      RETURN TRUE;
   END checkable;


   PROCEDURE not_checked(p_part IN VARCHAR2, p_check IN VARCHAR2, p_error IN VARCHAR2) IS
   BEGIN
      record(p_part, c_review, p_check, NULL, NULL,
             'could not be checked (' || SUBSTR(p_error, 1, 300) || '): look at it by hand');
   END not_checked;


   -- =========================================================================
   -- How to settle values nobody decided on (0.9.4): a query that lists them,
   -- and the lines of the site inventory that decide them. report.html shows
   -- both, with a Copy button; so does the end of this script.
   -- =========================================================================

   PROCEDURE add_fix(p_check IN VARCHAR2, p_query IN VARCHAR2, p_rows IN VARCHAR2) IS
      PRAGMA AUTONOMOUS_TRANSACTION;
   BEGIN
      IF NOT v_fix_ok THEN
         RETURN;
      END IF;
      -- A text cut short would be a broken query or a broken row: none is kept instead.
      EXECUTE IMMEDIATE 'INSERT INTO anon_meta.epf_verify_fix (run_id, seq, check_name, query_text, rows_text)'
                     || ' VALUES (:1, :2, :3, :4, :5)'
         USING v_run, v_fixes + 1, SUBSTRB(p_check, 1, 300),
               CASE WHEN LENGTHB(p_query) <= 4000 THEN p_query END,
               CASE WHEN LENGTHB(p_rows) <= 4000 THEN p_rows END;
      COMMIT;
      v_fixes := v_fixes + 1;
   EXCEPTION
      WHEN OTHERS THEN
         ROLLBACK;
         IF fatal(SQLCODE) THEN
            RAISE;
         END IF;
         v_fix_ok := FALSE;
   END add_fix;


   -- An inventory row as a line of the site file: table,column,rule,category,CUSTOM,notes.
   FUNCTION csv_line(p_tab IN VARCHAR2, p_col IN VARCHAR2, p_rule IN VARCHAR2, p_cat IN VARCHAR2,
                     p_notes IN VARCHAR2) RETURN VARCHAR2 IS
   BEGIN
      RETURN LOWER(p_tab) || ',' || LOWER(p_col) || ',' || UPPER(p_rule) || ',' || UPPER(p_cat) || ',CUSTOM,' || p_notes;
   END csv_line;


   -- The rows of a column in the inventory as loaded, as lines of the site file, but
   -- for item p_skip: a site row replaces every shipped row of its column, so the
   -- site file repeats those it keeps.
   FUNCTION column_rows(p_tab IN VARCHAR2, p_col IN VARCHAR2, p_skip IN PLS_INTEGER DEFAULT NULL) RETURN VARCHAR2 IS
      v_out VARCHAR2(32767);
   BEGIN
      FOR j IN 1 .. g_items.COUNT LOOP
         IF g_items(j).tab = p_tab AND g_items(j).col = p_col AND j <> NVL(p_skip, 0) THEN
            v_out := v_out || csv_line(g_items(j).tab, g_items(j).col, g_items(j).rule, g_items(j).cat,
                                       g_items(j).notes) || CHR(10);
         END IF;
      END LOOP;
      RETURN v_out;
   END column_rows;


   -- One commented-out line of the site file per rule a column could take (p_rules:
   -- RULE,CATEGORY pairs), each with p_opts and a word on what it does: the line
   -- whose # is removed decides the values. Pasted as they are, they decide nothing.
   FUNCTION choices(p_tab IN VARCHAR2, p_col IN VARCHAR2, p_opts IN VARCHAR2, p_rules IN VARCHAR2) RETURN VARCHAR2 IS
      v_out  VARCHAR2(32767);
      v_pair VARCHAR2(60);
      v_rule VARCHAR2(30);
      v_cat  VARCHAR2(30);
      i      PLS_INTEGER := 1;
   BEGIN
      LOOP
         v_pair := REGEXP_SUBSTR(p_rules, '[^ ]+', 1, i);
         EXIT WHEN v_pair IS NULL;
         i := i + 1;
         v_rule := REGEXP_SUBSTR(v_pair, '^[^,]+');
         v_cat  := REGEXP_SUBSTR(v_pair, '[^,]+$');
         v_out := v_out || '#' || csv_line(p_tab, p_col, v_rule, v_cat, LTRIM(p_opts || ' '
               || CASE WHEN v_rule = 'KEEP' THEN 'no client data: kept as it is'
                       WHEN v_rule = 'NULL_OUT' THEN 'free text or names: emptied'
                       WHEN v_rule = 'CODE' AND v_cat = 'PARTY' THEN 'party codes: replaced as OP replaced them'
                       WHEN v_rule = 'CODE' AND v_cat = 'BANK_ACCOUNT' THEN 'bank-account codes: replaced as OP replaced them'
                  END)) || CHR(10);
      END LOOP;
      RETURN v_out;
   END choices;


   -- A query, for SQL*Plus as SYS, that lists the values of a column: each with its
   -- rows, the most frequent first (after the key, for a key/value column), the
   -- first 200; of a LOB, the length and the start of the first 50. p_where: more
   -- conditions, each line beginning '   AND '.
   FUNCTION values_query(p_tab IN VARCHAR2, p_col IN VARCHAR2, p_dtype IN VARCHAR2,
                         p_where IN VARCHAR2 DEFAULT NULL, p_key IN VARCHAR2 DEFAULT NULL) RETURN VARCHAR2 IS
      v_c    VARCHAR2(200) := 't.' || LOWER(p_col);
      v_k    VARCHAR2(200) := CASE WHEN p_key IS NOT NULL THEN 't.' || LOWER(p_key) || ', ' END;
      v_from VARCHAR2(400) := '  FROM oppayments.' || LOWER(p_tab) || ' t' || CHR(10);
      v_more VARCHAR2(32767) := CASE WHEN p_where IS NOT NULL THEN CHR(10) || p_where END;
   BEGIN
      IF is_lob(p_dtype) THEN
         RETURN 'SELECT ' || v_k || 'DBMS_LOB.GETLENGTH(' || v_c || ') AS length,'
             || ' DBMS_LOB.SUBSTR(' || v_c || ', 200, 1) AS start_of_value' || CHR(10)
             || v_from
             || ' WHERE DBMS_LOB.GETLENGTH(' || v_c || ') > 0' || v_more || CHR(10)
             || ' FETCH FIRST 50 ROWS ONLY;';
      ELSIF p_dtype = 'LONG' THEN
         RETURN 'SELECT ' || v_k || v_c || CHR(10)
             || v_from
             || ' WHERE ' || v_c || ' IS NOT NULL' || v_more || CHR(10)
             || '   AND ROWNUM <= 50;';
      END IF;
      RETURN 'SELECT ' || v_k || v_c || ', COUNT(*) AS n' || CHR(10)
          || v_from
          || ' WHERE ' || v_c || ' IS NOT NULL' || v_more || CHR(10)
          || ' GROUP BY ' || v_k || v_c || CHR(10)
          || ' ORDER BY ' || CASE WHEN p_key IS NOT NULL THEN '1, ' END || 'n DESC' || CHR(10)
          || ' FETCH FIRST 200 ROWS ONLY;';
   END values_query;


   -- =========================================================================
   -- SYNTHETIC (part A3)
   -- =========================================================================

   -- Rows of item i, among those of p_where, whose value is no output of the
   -- given A3 maps.
   PROCEDURE a3_single(i IN PLS_INTEGER, p_rules IN VARCHAR2, p_where IN VARCHAR2,
                       p_total IN OUT NUMBER, p_bad IN OUT NUMBER) IS
      v_v     VARCHAR2(300) := text_of(i);
      v_total NUMBER;
      v_bad   NUMBER;
   BEGIN
      EXECUTE IMMEDIATE
         'SELECT NVL(SUM(d.n), 0), NVL(SUM(CASE WHEN m.x IS NULL THEN d.n END), 0)'
      || '  FROM (SELECT ' || v_v || ' v, COUNT(*) n FROM oppayments.' || g_items(i).tab || ' t'
      || '         WHERE t.' || g_items(i).col || ' IS NOT NULL AND (' || p_where || ')'
      || '           AND (' || g_items(i).cond || ')'
      || '         GROUP BY ' || v_v || ') d'
      || '  LEFT JOIN (SELECT DISTINCT synthetic_value x FROM anon_meta.epf_synthetic_map'
      || '              WHERE rule_name IN (' || p_rules || ')) m ON m.x = d.v'
         INTO v_total, v_bad;
      p_total := p_total + v_total;
      p_bad   := p_bad + v_bad;
   END a3_single;


   -- Rows of a table, among those of p_where, whose (country, BBAN, check digits)
   -- is no output of the A3 IBAN map: the BBAN and its check digits are replaced
   -- together, from one map row.
   PROCEDURE a3_tuple(p_tab IN VARCHAR2, p_scope IN VARCHAR2, p_val IN VARCHAR2, p_aux IN VARCHAR2,
                      p_where IN VARCHAR2, p_total IN OUT NUMBER, p_bad IN OUT NUMBER) IS
      v_total NUMBER;
      v_bad   NUMBER;
      v_key   VARCHAR2(1000) := 'NVL(t.' || p_scope || ', CHR(1)), NVL(t.' || p_val || ', CHR(0)), NVL(t.'
                             || p_aux || ', CHR(0))';
      v_cols  VARCHAR2(1000) := 'NVL(t.' || p_scope || ', CHR(1)) s1, NVL(t.' || p_val || ', CHR(0)) v1, NVL(t.'
                             || p_aux || ', CHR(0)) a1';
   BEGIN
      EXECUTE IMMEDIATE
         'SELECT NVL(SUM(d.n), 0), NVL(SUM(CASE WHEN m.s IS NULL THEN d.n END), 0)'
      || '  FROM (SELECT ' || v_cols || ', COUNT(*) n FROM oppayments.' || p_tab || ' t'
      || '         WHERE (t.' || p_val || ' IS NOT NULL OR t.' || p_aux || ' IS NOT NULL) AND (' || p_where || ')'
      || '         GROUP BY ' || v_key || ') d'
      || '  LEFT JOIN (SELECT DISTINCT scope_key s, NVL(synthetic_value, CHR(0)) v, NVL(synthetic_aux, CHR(0)) a'
      || '               FROM anon_meta.epf_synthetic_map WHERE rule_name = ''A3_IBAN_TUPLE'') m'
      || '    ON m.s = d.s1 AND m.v = d.v1 AND m.a = d.a1'
         INTO v_total, v_bad;
      p_total := p_total + v_total;
      p_bad   := p_bad + v_bad;
   END a3_tuple;


   PROCEDURE check_a3(i IN PLS_INTEGER) IS
      v_total NUMBER := 0;
      v_bad   NUMBER := 0;
      v_rule  VARCHAR2(40);
   BEGIN
      CASE g_items(i).tab || '.' || g_items(i).col
         WHEN 'PAYMENT.BENEF_ACCOUNT_BBAN' THEN
            a3_tuple('PAYMENT', 'BENEF_ACCOUNT_ISOCOUNTRY', 'BENEF_ACCOUNT_BBAN', 'BENEF_ACCOUNT_IBAN',
                     't.benef_account_type = ''1''', v_total, v_bad);
            a3_single(i, '''A3_LOCAL_ID''', 'NVL(t.benef_account_type, ''-'') <> ''1''', v_total, v_bad);
         WHEN 'PAYMENT.BENEF_ACCOUNT_IBAN' THEN
            a3_tuple('PAYMENT', 'BENEF_ACCOUNT_ISOCOUNTRY', 'BENEF_ACCOUNT_BBAN', 'BENEF_ACCOUNT_IBAN',
                     't.benef_account_type = ''1''', v_total, v_bad);
            a3_single(i, '''A3_NON_IBAN_CHECK''', 'NVL(t.benef_account_type, ''-'') <> ''1''', v_total, v_bad);
         WHEN 'REF_BANK_ACCOUNT.BBAN' THEN
            a3_tuple('REF_BANK_ACCOUNT', 'ISO_COUNTRY_CODE', 'BBAN', 'KEY_IBAN', '1 = 1', v_total, v_bad);
         WHEN 'REF_BANK_ACCOUNT.KEY_IBAN' THEN
            a3_tuple('REF_BANK_ACCOUNT', 'ISO_COUNTRY_CODE', 'BBAN', 'KEY_IBAN', '1 = 1', v_total, v_bad);
         ELSE
            v_rule := CASE g_items(i).tab || '.' || g_items(i).col
                         WHEN 'REF_BANK_ACCOUNT.LOCAL_ID'     THEN 'A3_LOCAL_ID'
                         WHEN 'PAYMENT.BENEFICIARY_CODEBIS'    THEN 'A3_CB_BENEFICIARY'
                         WHEN 'PAYMENT.BENEF_BANK_CODEBIS'     THEN 'A3_CB_BANK'
                         WHEN 'PAYMENT.BENEF_ACCOUNT_CODEBIS'  THEN 'A3_CB_ACCOUNT'
                         WHEN 'PAYMENT.FINAL_CORRESP_CODEBIS'  THEN 'A3_CB_FINAL'
                         WHEN 'PAYMENT.INTERM_CORRESP_CODEBIS' THEN 'A3_CB_INTERMEDIATE'
                         WHEN 'PAYMENT.REMITTANCE_INFO'        THEN 'A3_REMITTANCE'
                      END;
            IF v_rule IS NULL THEN
               record('ACCOUNTS', c_review, g_items(i).name, NULL, NULL,
                      'no A3 map is known for this column, so its values were not checked: look at them by hand');
               RETURN;
            END IF;
            a3_single(i, '''' || v_rule || '''', '1 = 1', v_total, v_bad);
      END CASE;

      IF v_bad > 0 THEN
         record('ACCOUNTS', c_fail, g_items(i).name, v_bad, v_total,
                n(v_bad) || ' value(s) are no output of the A3 map: original account data, or a value the run never saw');
      ELSE
         record('ACCOUNTS', c_pass, g_items(i).name, 0, v_total);
      END IF;
   END check_a3;


   -- =========================================================================
   -- CODE, party and account (part CODES)
   -- =========================================================================

   PROCEDURE check_code(i IN PLS_INTEGER) IS
      v_cats  VARCHAR2(200) := CASE g_items(i).cat
                                  WHEN 'BANK_ACCOUNT' THEN '''BANK_ACCOUNT'''
                                  ELSE '''ENTITY'', ''PORTFOLIO'', ''COUNTERPARTY'', ''UNCLASSIFIED_PARTY''' END;
      v_v     VARCHAR2(300) := text_of(i);
      v_total NUMBER;
      v_bad   NUMBER;
      v_orig  NUMBER;
      v_kept  NUMBER;
      v_other NUMBER;
      v_own   NUMBER;
      v_left  NUMBER;
   BEGIN
      -- A value is fine when it is a replacement OP applied in its domain, one EPF gave
      -- a code OP's map never had (0.9.3, anon_meta.epf_code_own), or one with no letter
      -- or digit (no code, kept). Else it is an original OP replaced (FAIL), an original
      -- OP kept because its switch was off (kept here too), a code EPF replaced (FAIL),
      -- or a value neither had (FAIL).
      EXECUTE IMMEDIATE
         'SELECT NVL(SUM(d.n), 0), NVL(SUM(CASE WHEN r.v IS NULL AND w.v IS NULL'
      || '                                    AND REGEXP_LIKE(d.v, ''[[:alnum:]]'') THEN d.n END), 0),'
      || '       NVL(SUM(CASE WHEN r.v IS NULL AND w.v IS NULL AND o.applied = ''Y'''
      || '                     AND REGEXP_LIKE(d.v, ''[[:alnum:]]'') THEN d.n END), 0),'
      || '       NVL(SUM(CASE WHEN r.v IS NULL AND w.v IS NULL AND o.applied = ''N'''
      || '                     AND REGEXP_LIKE(d.v, ''[[:alnum:]]'') THEN d.n END), 0),'
      || '       NVL(SUM(CASE WHEN r.v IS NULL AND w.v IS NOT NULL THEN d.n END), 0),'
      || '       NVL(SUM(CASE WHEN r.v IS NULL AND w.v IS NULL AND o.v IS NULL AND s.v IS NOT NULL'
      || '                     AND REGEXP_LIKE(d.v, ''[[:alnum:]]'') THEN d.n END), 0)'
      || '  FROM (SELECT ' || v_v || ' v, COUNT(*) n FROM oppayments.' || g_items(i).tab || ' t'
      || '         WHERE t.' || g_items(i).col || ' IS NOT NULL AND (' || g_items(i).cond || ')'
      || '         GROUP BY ' || v_v || ') d'
      || '  LEFT JOIN (SELECT DISTINCT new_code v FROM anon_meta.code_map'
      || '              WHERE id_applied = ''Y'' AND category IN (' || v_cats || ')) r ON r.v = d.v'
      || '  LEFT JOIN (SELECT dst v FROM anon_meta.epf_code_own'
      || '              WHERE domain = ''' || g_items(i).cat || ''') w ON w.v = d.v'
      || '  LEFT JOIN (SELECT src v FROM anon_meta.epf_code_own'
      || '              WHERE domain = ''' || g_items(i).cat || ''') s ON s.v = d.v'
      || '  LEFT JOIN (SELECT old_code v, MAX(NVL(id_applied, ''N'')) applied FROM anon_meta.code_map'
      || '              GROUP BY old_code) o ON o.v = d.v'
         INTO v_total, v_bad, v_orig, v_kept, v_own, v_left;
      v_other := v_bad - v_orig - v_kept - v_left;

      IF v_bad - v_kept > 0 THEN
         record('CODES', c_fail, g_items(i).name, v_bad - v_kept, v_total,
                CASE WHEN v_orig > 0 THEN n(v_orig) || ' original code(s) OP replaced are still here' END
             || CASE WHEN v_orig > 0 AND v_left + v_other > 0 THEN '; ' END
             || CASE WHEN v_left > 0 THEN n(v_left) || ' code(s) OP never had that EPF replaced are still here' END
             || CASE WHEN v_left > 0 AND v_other > 0 THEN '; ' END
             || CASE WHEN v_other > 0 THEN n(v_other) || ' value(s) are no ' || LOWER(g_items(i).cat)
                                           || ' replacement of OP or of EPF' END);
      ELSIF v_kept > 0 THEN
         record('CODES', c_disabled, g_items(i).name, v_kept, v_total,
                'codes OP kept as they are (its switch was off): kept here too');
      ELSE
         record('CODES', c_pass, g_items(i).name, 0, v_total,
                CASE WHEN v_own > 0 THEN n(v_own) || CASE WHEN v_own = 1 THEN ' row holds' ELSE ' rows hold' END
                                         || ' a replacement EPF gave a code OP never had (anon_meta.epf_code_own)' END);
      END IF;
   END check_code;


   -- =========================================================================
   -- CODE, BIC (part BIC)
   -- =========================================================================

   PROCEDURE load_components IS
   BEGIN
      FOR r IN (SELECT component_type t, original_value o, anonymized_value a FROM anon_meta.component_map) LOOP
         IF r.o IS NOT NULL THEN
            g_org(r.t || CHR(1) || r.o) := 1;
         END IF;
         IF r.a IS NOT NULL THEN
            g_rep(r.t || CHR(1) || r.a) := 1;
         END IF;
      END LOOP;
   END load_components;


   -- 0: a replacement, or nothing to replace; 1: an original left; 2: a value
   -- neither OP nor the run replaced.
   FUNCTION part_state(p_kind IN VARCHAR2, p_value IN VARCHAR2) RETURN PLS_INTEGER IS
   BEGIN
      IF p_value IS NULL OR NOT REGEXP_LIKE(p_value, '[A-Za-z0-9]') THEN
         RETURN 0;
      ELSIF g_rep.EXISTS(p_kind || CHR(1) || p_value) THEN
         RETURN 0;
      ELSIF g_org.EXISTS(p_kind || CHR(1) || p_value) THEN
         RETURN 1;
      END IF;
      RETURN 2;
   END part_state;


   FUNCTION worst(p_a IN PLS_INTEGER, p_b IN PLS_INTEGER) RETURN PLS_INTEGER IS
   BEGIN
      RETURN CASE WHEN p_a = 1 OR p_b = 1 THEN 1 WHEN p_a = 2 OR p_b = 2 THEN 2 ELSE 0 END;
   END worst;


   -- A whole BIC is replaced when its bank is (the run keeps a BIC whose bank is
   -- already a replacement, as OP does); a value of no BIC shape is OTHER.
   FUNCTION whole_state(p_value IN VARCHAR2) RETURN PLS_INTEGER IS
      v_state PLS_INTEGER;
   BEGIN
      IF NOT REGEXP_LIKE(p_value, c_bic_shape, 'c') THEN
         RETURN part_state('OTHER', p_value);
      END IF;
      v_state := part_state('BANK', SUBSTR(p_value, 1, 4));
      IF v_state = 0 OR g_rep.EXISTS('BIC' || CHR(1) || p_value) THEN
         RETURN 0;
      END IF;
      RETURN v_state;
   END whole_state;


   -- The state of one value of a BIC column, read as the run reads it.
   FUNCTION bic_state(p_cat IN VARCHAR2, p_layout IN VARCHAR2, p_value IN VARCHAR2) RETURN PLS_INTEGER IS
      v_cut  PLS_INTEGER;
      v_br   PLS_INTEGER;
      v_last VARCHAR2(4000);
      v_bic  VARCHAR2(100);
   BEGIN
      IF p_value IS NULL OR NOT REGEXP_LIKE(p_value, '[A-Za-z0-9]') THEN
         RETURN 0;
      ELSIF p_cat = 'BIC_BANK' THEN
         RETURN part_state(CASE WHEN REGEXP_LIKE(p_value, '^[ABCDEFGHIJKLMNOPQRSTUVWXYZ0-9]{1,4}$', 'c')
                                THEN 'BANK' ELSE 'OTHER' END, p_value);
      ELSIF p_cat = 'BIC_LOCATION' THEN
         RETURN part_state(CASE WHEN REGEXP_LIKE(p_value, '^[ABCDEFGHIJKLMNOPQRSTUVWXYZ0-9]{1,2}$', 'c')
                                THEN 'LOCATION' ELSE 'OTHER' END, p_value);
      ELSIF p_cat = 'BIC_BRANCH' THEN
         IF p_value = c_primary THEN
            RETURN 0;
         END IF;
         RETURN part_state(CASE WHEN REGEXP_LIKE(p_value, '^[ABCDEFGHIJKLMNOPQRSTUVWXYZ0-9]{1,3}$', 'c')
                                THEN 'BRANCH' ELSE 'OTHER' END, p_value);
      END IF;

      CASE NVL(p_layout, 'BIC')
         WHEN 'BIC12' THEN
            -- BIC8, a terminal letter, then the branch.
            IF LENGTH(p_value) = 12
               AND REGEXP_LIKE(SUBSTR(p_value, 1, 8) || SUBSTR(p_value, 10, 3), c_bic_shape, 'c') THEN
               RETURN whole_state(SUBSTR(p_value, 1, 8) || SUBSTR(p_value, 10, 3));
            END IF;
            RETURN whole_state(p_value);
         WHEN 'SWIFT-A' THEN
            -- An optional /account line, then the BIC; lines end with a newline or <br>.
            v_br  := INSTR(LOWER(p_value), '<br>', -1);
            v_cut := GREATEST(INSTR(p_value, CHR(10), -1), CASE WHEN v_br > 0 THEN v_br + 3 ELSE 0 END);
            v_last := SUBSTR(p_value, v_cut + 1);
            IF REGEXP_LIKE(v_last, c_bic_shape, 'c') THEN
               RETURN whole_state(v_last);
            END IF;
            RETURN part_state('OTHER', p_value);
         WHEN '22C' THEN
            -- bank1(4) location1(2) rate(4) bank2(4) location2(2)
            IF REGEXP_LIKE(p_value, c_22c_shape, 'c') THEN
               RETURN worst(worst(part_state('BANK', SUBSTR(p_value, 1, 4)), part_state('LOCATION', SUBSTR(p_value, 5, 2))),
                            worst(part_state('BANK', SUBSTR(p_value, 11, 4)), part_state('LOCATION', SUBSTR(p_value, 15, 2))));
            END IF;
            RETURN part_state('OTHER', p_value);
         WHEN 'DN' THEN
            -- cn=...,o=<bic8 or bic11>,o=swift; the BIC keeps its case.
            v_bic := REGEXP_SUBSTR(p_value, 'o=([a-z0-9]{8,11}),o=swift', 1, 1, 'i', 1);
            IF v_bic IS NOT NULL AND REGEXP_LIKE(UPPER(v_bic), c_bic_shape, 'c') THEN
               RETURN whole_state(UPPER(v_bic));
            END IF;
            RETURN part_state('OTHER', p_value);
         WHEN 'OTHER' THEN
            RETURN part_state('OTHER', p_value);
         ELSE
            RETURN whole_state(p_value);
      END CASE;
   END bic_state;


   -- [layout: PARTS]: the value is bank + country + location (+ branch) of its
   -- own row, those parts being replaced; any other value is the row's id or
   -- empty ([else: NULL_OUT]).
   PROCEDURE check_parts(i IN PLS_INTEGER) IS
      v_pk    VARCHAR2(128) := pk_column(g_items(i).tab);
      v_v     VARCHAR2(300) := text_of(i);
      v_total NUMBER;
      v_bad   NUMBER;
   BEGIN
      IF v_pk IS NULL OR NOT has_column(g_items(i).tab, 'BANK_CODE') OR NOT has_column(g_items(i).tab, 'ISO_COUNTRY_CODE')
         OR NOT has_column(g_items(i).tab, 'LOCATION_CODE') OR NOT has_column(g_items(i).tab, 'BRANCHE_CODE') THEN
         record('BIC', c_review, g_items(i).name, NULL, NULL,
                'the table has not the columns of [layout: PARTS] or no single-column key, so its values were not checked');
         RETURN;
      END IF;
      count_rows(i, 'NOT (t.bank_code IS NOT NULL AND t.iso_country_code IS NOT NULL AND t.location_code IS NOT NULL'
                 || ' AND (' || v_v || ' = t.bank_code || t.iso_country_code || t.location_code || t.branche_code'
                 || ' OR ' || v_v || ' = t.bank_code || t.iso_country_code || t.location_code))'
                 || ' AND ' || v_v || ' <> TO_CHAR(t.' || v_pk || ')',
                 v_total, v_bad);
      IF v_bad > 0 THEN
         record('BIC', c_fail, g_items(i).name, v_bad, v_total,
                n(v_bad) || ' value(s) are neither rebuilt from the replaced parts of their row nor the row id');
      ELSE
         record('BIC', c_pass, g_items(i).name, 0, v_total);
      END IF;
   END check_parts;


   PROCEDURE check_bic(i IN PLS_INTEGER) IS
      TYPE t_vals IS TABLE OF VARCHAR2(4000);
      TYPE t_nums IS TABLE OF NUMBER;
      v_vals   t_vals;
      v_nums   t_nums;
      v_layout VARCHAR2(30) := UPPER(opt(g_items(i).notes, 'layout'));
      v_v      VARCHAR2(300) := text_of(i);
      v_total  NUMBER := 0;
      v_orig   NUMBER := 0;
      v_new    NUMBER := 0;
      v_state  PLS_INTEGER;
   BEGIN
      IF v_layout = 'PARTS' THEN
         check_parts(i);
         RETURN;
      END IF;
      EXECUTE IMMEDIATE
         'SELECT ' || v_v || ', COUNT(*) FROM oppayments.' || g_items(i).tab || ' t'
      || ' WHERE t.' || g_items(i).col || ' IS NOT NULL AND (' || g_items(i).cond || ')'
      || ' GROUP BY ' || v_v
         BULK COLLECT INTO v_vals, v_nums;
      FOR k IN 1 .. v_vals.COUNT LOOP
         v_total := v_total + v_nums(k);
         v_state := bic_state(g_items(i).cat, v_layout, v_vals(k));
         IF v_state = 1 THEN
            v_orig := v_orig + v_nums(k);
         ELSIF v_state = 2 THEN
            v_new := v_new + v_nums(k);
         END IF;
      END LOOP;

      IF v_orig + v_new > 0 THEN
         record('BIC', c_fail, g_items(i).name, v_orig + v_new, v_total,
                CASE WHEN v_orig > 0 THEN n(v_orig) || ' value(s) hold an original bank, location or branch' END
             || CASE WHEN v_orig > 0 AND v_new > 0 THEN '; ' END
             || CASE WHEN v_new > 0 THEN n(v_new) || ' value(s) were replaced neither by OP nor by the run' END);
      ELSE
         record('BIC', c_pass, g_items(i).name, 0, v_total);
      END IF;
   END check_bic;


   -- =========================================================================
   -- TRANSLATE (part REFS)
   -- =========================================================================

   PROCEDURE check_ref(i IN PLS_INTEGER) IS
      TYPE t_vals IS TABLE OF VARCHAR2(4000);
      v_vals  t_vals;
      v_rule  VARCHAR2(40) := 'E2C_' || g_items(i).cat;
      v_v     VARCHAR2(300) := text_of(i);
      v_from  VARCHAR2(32767);
      v_total NUMBER;
      v_bad   NUMBER;
      v_kept  NUMBER;
      v_orig  NUMBER := 0;
      v_hit   NUMBER;
      v_note  VARCHAR2(1000);
   BEGIN
      -- The distinct values of the column, each with the map output it is, if any.
      v_from := ' FROM (SELECT ' || v_v || ' v, COUNT(*) n FROM oppayments.' || g_items(i).tab || ' t'
             || '        WHERE t.' || g_items(i).col || ' IS NOT NULL AND (' || g_items(i).cond || ')'
             || '        GROUP BY ' || v_v || ') d'
             || ' LEFT JOIN (SELECT synthetic_value x, MAX(synthetic_aux) k FROM anon_meta.epf_synthetic_map'
             || '             WHERE rule_name = :1 AND scope_key = ''ALL'' GROUP BY synthetic_value) m ON m.x = d.v';
      EXECUTE IMMEDIATE
         'SELECT NVL(SUM(d.n), 0), NVL(SUM(CASE WHEN m.x IS NULL THEN d.n END), 0),'
      || '       NVL(SUM(CASE WHEN m.k = ''KEEP'' THEN d.n END), 0)' || v_from
         INTO v_total, v_bad, v_kept USING v_rule;

      IF v_bad > 0 THEN
         -- An original left is a value the map knows by its hash, with another output.
         BEGIN
            EXECUTE IMMEDIATE 'SELECT d.v' || v_from || ' WHERE m.x IS NULL AND ROWNUM <= ' || c_probe
               BULK COLLECT INTO v_vals USING v_rule;
            FOR k IN 1 .. v_vals.COUNT LOOP
               EXECUTE IMMEDIATE
                  'SELECT COUNT(*) FROM anon_meta.epf_synthetic_map'
               || ' WHERE rule_name = :1 AND scope_key = ''ALL'''
               || '   AND source_hash = oppayments.epf_a3_synthetic.source_hash(:2, ''ALL'', :3, NULL)'
                  INTO v_hit USING v_rule, v_rule, v_vals(k);
               IF v_hit > 0 THEN
                  v_orig := v_orig + 1;
               END IF;
            END LOOP;
            v_note := '; of ' || n(v_vals.COUNT) || ' distinct value(s) looked up, ' || n(v_orig)
                   || ' are originals the map replaces, ' || n(v_vals.COUNT - v_orig) || ' values the run never saw';
         EXCEPTION
            WHEN OTHERS THEN
               IF fatal(SQLCODE) THEN
                  RAISE;
               END IF;
               v_note := '; they could not be looked up by their hash (' || SUBSTR(SQLERRM, 1, 100) || ')';
         END;
         record('REFS', c_fail, g_items(i).name, v_bad, v_total,
                n(v_bad) || ' value(s) are no output of the ' || g_items(i).cat || ' map' || v_note);
      ELSE
         record('REFS', c_pass, g_items(i).name, 0, v_total,
                CASE WHEN v_kept > 0 THEN n(v_kept) || ' kept on purpose (short numbers, OP operation numbers)' END);
      END IF;
   END check_ref;


   -- =========================================================================
   -- NULL_OUT (parts KEYVALUE and NULLOUT)
   -- =========================================================================

   PROCEDURE check_nullout(i IN PLS_INTEGER, p_part IN VARCHAR2) IS
      v_bad_sql VARCHAR2(4000);
      v_total   NUMBER;
      v_bad     NUMBER;
      v_switch  BOOLEAN := UPPER(opt(g_items(i).notes, 'switch')) = 'PAYMENT_BANK_DETAILS';
   BEGIN
      -- Emptied: NULL; a NOT NULL text column holds the marker, or its row's ROWID
      -- when it is in a unique key.
      IF g_items(i).dtype IN ('VARCHAR2', 'CHAR', 'NVARCHAR2', 'NCHAR') THEN
         v_bad_sql := text_of(i) || ' <> SUBSTR(''' || c_marker || ''', 1, ' || g_items(i).width || ')'
                   || CASE WHEN g_items(i).uniq AND g_items(i).nullable = 'N'
                           THEN ' AND ' || text_of(i) || ' <> ROWIDTOCHAR(t.ROWID)' END;
      ELSE
         v_bad_sql := '1 = 1';
      END IF;
      count_rows(i, v_bad_sql, v_total, v_bad);

      IF v_bad > 0 AND v_switch AND v_mask = 'N' THEN
         record(p_part, c_disabled, g_items(i).name, v_bad, v_total,
                'bank details kept for troubleshooting (PAYMENT_BANK_DETAILS = N)');
      ELSIF v_bad > 0 THEN
         record(p_part, c_fail, g_items(i).name, v_bad, v_total, n(v_bad) || ' value(s) are still there');
      ELSE
         record(p_part, c_pass, g_items(i).name, 0, v_total);
      END IF;
   END check_nullout;


   -- =========================================================================
   -- LABEL and RANDOM_DIGITS (part LABELS)
   -- =========================================================================

   PROCEDURE check_label(i IN PLS_INTEGER) IS
      v_prefix VARCHAR2(100) := opt(g_items(i).notes, 'label');
      v_pk     VARCHAR2(128) := pk_column(g_items(i).tab);
      v_total  NUMBER;
      v_bad    NUMBER;
   BEGIN
      IF v_prefix IS NULL OR v_pk IS NULL THEN
         record('LABELS', c_review, g_items(i).name, NULL, NULL,
                CASE WHEN v_prefix IS NULL THEN 'its notes give no [label=PREFIX]'
                     ELSE 'the table has no single-column primary key' END
                || ', so its values were not checked: look at them by hand');
         RETURN;
      END IF;
      count_rows(i, text_of(i) || ' <> ''' || REPLACE(v_prefix, '''', '''''') || ''' || t.' || v_pk,
                 v_total, v_bad);
      IF v_bad > 0 THEN
         record('LABELS', c_fail, g_items(i).name, v_bad, v_total,
                n(v_bad) || ' value(s) are not the label ' || v_prefix || '<' || LOWER(v_pk) || '>');
      ELSE
         record('LABELS', c_pass, g_items(i).name, 0, v_total);
      END IF;
   END check_label;


   -- The originals are not kept: the run records each column it scrambled
   -- (anon_meta.epf_synthetic_state), and a scrambled value has no letter left.
   PROCEDURE check_random(i IN PLS_INTEGER) IS
      v_switch BOOLEAN := UPPER(opt(g_items(i).notes, 'switch')) = 'PAYMENT_BANK_DETAILS';
      v_done   NUMBER;
      v_total  NUMBER;
      v_bad    NUMBER;
   BEGIN
      SELECT COUNT(*) INTO v_done FROM anon_meta.epf_synthetic_state
       WHERE state_key = SUBSTR('E2D_RD_' || g_items(i).tab || '_' || g_items(i).col, 1, 40);
      count_rows(i, 'REGEXP_LIKE(' || text_of(i) || ', ''[[:alpha:]]'')', v_total, v_bad);

      IF v_total > 0 AND v_done = 0 AND v_switch AND v_mask = 'N' THEN
         record('LABELS', c_disabled, g_items(i).name, v_total, v_total,
                'bank details kept for troubleshooting (PAYMENT_BANK_DETAILS = N)');
      ELSIF v_total > 0 AND v_done = 0 THEN
         record('LABELS', c_fail, g_items(i).name, v_total, v_total,
                'no run scrambled this column: its values are the originals');
      ELSIF v_bad > 0 THEN
         record('LABELS', c_fail, g_items(i).name, v_bad, v_total,
                n(v_bad) || ' value(s) still hold letters: not scrambled');
      ELSE
         record('LABELS', c_pass, g_items(i).name, 0, v_total);
      END IF;
   END check_random;


   -- =========================================================================
   -- CODE_IN_TEXT, DESCRIPTION, SELF_CODE (part TEXT)
   -- =========================================================================

   -- True for a quoted word of a text that is an original OP replaced, and no
   -- replacement (a trailing dot is not part of it).
   FUNCTION code_left(p_word IN VARCHAR2) RETURN BOOLEAN IS
      v_word VARCHAR2(4000) := p_word;
      v_orig NUMBER;
      v_rep  NUMBER;
   BEGIN
      IF SUBSTR(v_word, -1) = '.' THEN
         v_word := SUBSTR(v_word, 1, LENGTH(v_word) - 1);
      END IF;
      IF v_word IS NULL OR LENGTH(v_word) > 80 THEN
         RETURN FALSE;
      END IF;
      IF NOT g_code.EXISTS(v_word) THEN
         SELECT COUNT(CASE WHEN old_code = v_word AND id_applied = 'Y' THEN 1 END),
                COUNT(CASE WHEN new_code = v_word THEN 1 END)
           INTO v_orig, v_rep
           FROM anon_meta.code_map
          WHERE old_code = v_word OR new_code = v_word;
         g_code(v_word) := CASE WHEN v_orig > 0 AND v_rep = 0 THEN 1 ELSE 0 END;
      END IF;
      RETURN g_code(v_word) = 1;
   END code_left;


   PROCEDURE check_text(i IN PLS_INTEGER) IS
      TYPE t_cur IS REF CURSOR;
      c       t_cur;
      v_text  VARCHAR2(32767);
      v_total NUMBER := 0;
      v_bad   NUMBER := 0;
      v_pos   PLS_INTEGER;
      v_start PLS_INTEGER;
      v_end   PLS_INTEGER;
      v_left  BOOLEAN;
   BEGIN
      -- Each single-quoted word, or the whole text when it has no quote.
      OPEN c FOR 'SELECT ' || text_of(i) || ' FROM oppayments.' || g_items(i).tab || ' t'
              || ' WHERE ' || filled(i) || ' AND (' || g_items(i).cond || ')';
      LOOP
         FETCH c INTO v_text;
         EXIT WHEN c%NOTFOUND;
         v_total := v_total + 1;
         v_left := FALSE;
         IF INSTR(v_text, '''') = 0 THEN
            v_left := code_left(TRIM(v_text));
         ELSE
            v_pos := 1;
            LOOP
               v_start := INSTR(v_text, '''', v_pos);
               EXIT WHEN v_start = 0;
               v_end := INSTR(v_text, '''', v_start + 1);
               EXIT WHEN v_end = 0;
               IF code_left(SUBSTR(v_text, v_start + 1, v_end - v_start - 1)) THEN
                  v_left := TRUE;
               END IF;
               v_pos := v_end + 1;
            END LOOP;
         END IF;
         IF v_left THEN
            v_bad := v_bad + 1;
         END IF;
      END LOOP;
      CLOSE c;

      IF v_bad > 0 THEN
         record('TEXT', c_fail, g_items(i).name, v_bad, v_total,
                n(v_bad) || ' text(s) still quote an original code OP replaced');
      ELSE
         record('TEXT', c_pass, g_items(i).name, 0, v_total);
      END IF;
   EXCEPTION
      WHEN OTHERS THEN
         IF c%ISOPEN THEN
            CLOSE c;
         END IF;
         RAISE;
   END check_text;


   PROCEDURE check_user(i IN PLS_INTEGER) IS
      v_total NUMBER;
      v_bad   NUMBER;
   BEGIN
      IF g_items(i).cat <> 'USER' OR NOT has_column(g_items(i).tab, 'CODE') THEN
         record('TEXT', c_review, g_items(i).name, NULL, NULL,
                'no login to compare with (category ' || g_items(i).cat || '), so its values were not checked');
         RETURN;
      END IF;
      count_rows(i, text_of(i) || ' <> t.code', v_total, v_bad);
      IF v_bad > 0 THEN
         record('TEXT', c_fail, g_items(i).name, v_bad, v_total, n(v_bad) || ' value(s) are not the login of the user');
      ELSE
         record('TEXT', c_pass, g_items(i).name, 0, v_total);
      END IF;
   END check_user;


   -- =========================================================================
   -- INERT, RESET, HASH, REVIEW (part CONFIG)
   -- =========================================================================

   PROCEDURE check_inert(i IN PLS_INTEGER) IS
      v_total NUMBER;
      v_bad   NUMBER;
   BEGIN
      -- Any placeholder will do: a property that matches two kinds takes the first.
      count_rows(i, text_of(i) || ' NOT IN (' || c_places || ')', v_total, v_bad);
      IF v_bad > 0 THEN
         record('CONFIG', c_fail, g_items(i).name, v_bad, v_total, n(v_bad) || ' value(s) are not a placeholder');
      ELSE
         record('CONFIG', c_pass, g_items(i).name, 0, v_total);
      END IF;
   END check_inert;


   PROCEDURE check_reset(i IN PLS_INTEGER) IS
      TYPE t_cur IS REF CURSOR;
      c       t_cur;
      v_pass  VARCHAR2(4000);
      v_match NUMBER;
      v_total NUMBER := 0;
      v_bad   NUMBER := 0;
      v_fixed VARCHAR2(300);
   BEGIN
      -- The application's bcrypt can be missing from a copy (ORA-29540): the run then wrote
      -- the fixed bcrypt of EPF, compared as it is.
      BEGIN
         EXECUTE IMMEDIATE 'BEGIN :1 := CASE WHEN oppayments.epf_utils.bcrypt_matches(:2, :3) THEN 1 ELSE 0 END; END;'
            USING OUT v_match, IN 'EPF', IN c_epf_bcrypt;
      EXCEPTION
         WHEN OTHERS THEN
            IF fatal(SQLCODE) THEN
               RAISE;
            END IF;
            v_fixed := SUBSTR(REPLACE(SQLERRM, CHR(10), ' '), 1, 300);
      END;
      OPEN c FOR 'SELECT t.' || g_items(i).col || ' FROM oppayments.' || g_items(i).tab || ' t'
              || ' WHERE t.' || g_items(i).col || ' IS NOT NULL AND (' || g_items(i).cond || ')';
      LOOP
         FETCH c INTO v_pass;
         EXIT WHEN c%NOTFOUND;
         v_total := v_total + 1;
         IF v_fixed IS NOT NULL THEN
            v_match := CASE WHEN v_pass = c_epf_bcrypt THEN 1 ELSE 0 END;
         ELSE
            EXECUTE IMMEDIATE 'BEGIN :1 := CASE WHEN oppayments.epf_utils.bcrypt_matches(:2, :3) THEN 1 ELSE 0 END; END;'
               USING OUT v_match, IN 'EPF', IN v_pass;
         END IF;
         IF v_match <> 1 THEN
            v_bad := v_bad + 1;
         END IF;
      END LOOP;
      CLOSE c;
      IF v_bad > 0 THEN
         record('CONFIG', c_fail, g_items(i).name, v_bad, v_total, n(v_bad) || ' password(s) are not EPF'
                || CASE WHEN v_fixed IS NOT NULL THEN ' (the fixed bcrypt of EPF: the application''s bcrypt does not run here)' END);
      ELSE
         record('CONFIG', c_pass, g_items(i).name, 0, v_total,
                CASE WHEN v_fixed IS NOT NULL THEN 'the fixed bcrypt of EPF: the application''s bcrypt does not run here ('
                                                   || v_fixed || ')' END);
      END IF;
   EXCEPTION
      WHEN OTHERS THEN
         IF c%ISOPEN THEN
            CLOSE c;
         END IF;
         RAISE;
   END check_reset;


   -- The MD5 package the engine's call resolves to in OPPAYMENTS: its own copy or
   -- synonym when it has one, else SYS's. Called by name at run time, so that the
   -- verifier compiles on a database that has none.
   FUNCTION md5_package RETURN VARCHAR2 IS
      v_n NUMBER;
   BEGIN
      SELECT COUNT(*) INTO v_n FROM dba_objects
       WHERE owner = 'OPPAYMENTS' AND object_name = 'DBMS_OBFUSCATION_TOOLKIT'
         AND object_type IN ('PACKAGE', 'SYNONYM');
      RETURN CASE WHEN v_n > 0 THEN 'oppayments' ELSE 'sys' END || '.dbms_obfuscation_toolkit';
   END md5_package;


   -- Rows chosen at random, their hash computed again with the application's
   -- own function. A stale hash makes the application refuse the row.
   PROCEDURE check_hash(i IN PLS_INTEGER) IS
      TYPE t_cur IS REF CURSOR;
      c        t_cur;
      v_tab    VARCHAR2(128) := g_items(i).tab;
      v_pk     VARCHAR2(128);
      v_id     NUMBER;
      v_old    VARCHAR2(4000);
      v_new    VARCHAR2(4000);
      v_char   VARCHAR2(32767);
      v_total  NUMBER := 0;
      v_stale  NUMBER := 0;
      v_failed NUMBER := 0;
      v_kind   VARCHAR2(10);
      v_md5    VARCHAR2(100) := md5_package;
   BEGIN
      v_kind := CASE WHEN g_items(i).cat = 'PAYMENT' AND v_tab = 'PAYMENT' THEN 'PAYMENT'
                     WHEN g_items(i).cat = 'PAYMENT' AND v_tab = 'BULK_PAYMENT' THEN 'BULK'
                     WHEN g_items(i).cat = 'DATA' THEN 'DATA' END;
      v_pk := CASE v_kind WHEN 'PAYMENT' THEN 'PAYMENT_ID' WHEN 'BULK' THEN 'BULK_PAYMENT_ID' ELSE pk_column(v_tab) END;
      IF v_kind IS NULL OR v_pk IS NULL THEN
         record('CONFIG', c_info, g_items(i).name, NULL, NULL,
                'not checked: no hash function of the application is known for it');
         RETURN;
      END IF;

      OPEN c FOR 'SELECT ' || v_pk || ', ' || g_items(i).col || ' FROM oppayments.' || v_tab
              || ' ORDER BY DBMS_RANDOM.VALUE FETCH FIRST ' || c_hash_rows || ' ROWS ONLY';
      LOOP
         FETCH c INTO v_id, v_old;
         EXIT WHEN c%NOTFOUND;
         v_total := v_total + 1;
         BEGIN
            IF v_kind = 'PAYMENT' THEN
               EXECUTE IMMEDIATE 'BEGIN :1 := oppayments.payment_utils.getpaymentcharacteristic(:2); END;'
                  USING OUT v_char, IN TO_CHAR(v_id);
               v_new := NULL;
               IF v_char IS NOT NULL THEN
                  EXECUTE IMMEDIATE 'BEGIN :1 := LOWER(SUBSTR(RAWTOHEX(UTL_RAW.CAST_TO_RAW(' || v_md5
                                 || '.md5(input_string => :2))), 1, 128)); END;'
                     USING OUT v_new, IN v_char;
               END IF;
            ELSIF v_kind = 'BULK' THEN
               EXECUTE IMMEDIATE 'BEGIN :1 := oppayments.payment_utils.getbulkpaymenthash(:2); END;'
                  USING OUT v_new, IN TO_CHAR(v_id);
            ELSE
               EXECUTE IMMEDIATE 'BEGIN :1 := oppayments.epf_utils.getdatahashcode(:2, :3, :4); END;'
                  USING OUT v_new, IN v_id, IN v_pk, IN v_tab;
            END IF;
         EXCEPTION
            WHEN OTHERS THEN
               IF fatal(SQLCODE) THEN
                  RAISE;
               END IF;
               v_new := NULL;
         END;
         IF v_new IS NULL THEN
            v_failed := v_failed + 1;
         ELSIF NVL(v_old, CHR(0)) <> v_new THEN
            v_stale := v_stale + 1;
         END IF;
      END LOOP;
      CLOSE c;

      IF v_stale > 0 THEN
         record('CONFIG', c_fail, g_items(i).name, v_stale, v_total,
                n(v_stale) || ' of ' || n(v_total) || ' rows chosen at random have a stale hash: the application refuses them');
      ELSIF v_total > 0 AND v_failed = v_total THEN
         record('CONFIG', c_review, g_items(i).name, NULL, v_total,
                'the hash function of the application gave no hash for the rows chosen: look at it by hand');
      ELSE
         record('CONFIG', c_pass, g_items(i).name, 0, v_total,
                CASE WHEN v_failed > 0 THEN n(v_failed) || ' row(s) have no hash to compare' END);
      END IF;
   EXCEPTION
      WHEN OTHERS THEN
         IF c%ISOPEN THEN
            CLOSE c;
         END IF;
         RAISE;
   END check_hash;


   PROCEDURE check_review_rule(i IN PLS_INTEGER) IS
      v_total NUMBER;
      v_bad   NUMBER;
      v_rows  VARCHAR2(32767);
   BEGIN
      count_rows(i, '1 = 1', v_total, v_bad);
      IF v_bad > 0 THEN
         record('CONFIG', c_review, g_items(i).name, v_bad, NULL,
                'holds values nobody decided on: give it a rule in the inventory');
         v_rows := column_rows(g_items(i).tab, g_items(i).col, i);
         add_fix(g_items(i).name,
                 values_query(g_items(i).tab, g_items(i).col, g_items(i).dtype,
                              CASE WHEN g_items(i).cond <> '1 = 1' THEN '   AND (' || g_items(i).cond || ')' END),
                 CASE WHEN v_rows IS NOT NULL
                      THEN '# A site row replaces every shipped row of its column: the other rows of' || CHR(10)
                        || '# ' || LOWER(g_items(i).tab || '.' || g_items(i).col) || ' first, as they are. Then, in place of'
                        || ' its REVIEW row,' || CHR(10)
                        || '# keep one of the last lines (remove its #). Then run EPF again on this copy.' || CHR(10)
                        || v_rows
                      ELSE '# In place of the REVIEW row of ' || LOWER(g_items(i).tab || '.' || g_items(i).col)
                        || ', keep one of these lines (remove its #).' || CHR(10)
                        || '# Then run EPF again on this copy.' || CHR(10) END
                 || choices(g_items(i).tab, g_items(i).col,
                            CASE WHEN g_items(i).scoped THEN '[only-if: ' || opt(g_items(i).notes, 'only-if') || ']' END,
                            -- Free text under a key is the key/value part's, whose keys are its own.
                            CASE WHEN (is_lob(g_items(i).dtype) OR g_items(i).dtype = 'LONG') AND g_items(i).scoped
                                 THEN 'KEEP,TECHNICAL'
                                 WHEN is_lob(g_items(i).dtype) OR g_items(i).dtype = 'LONG'
                                 THEN 'KEEP,TECHNICAL NULL_OUT,NONE'
                                 WHEN g_items(i).scoped THEN 'KEEP,TECHNICAL CODE,PARTY CODE,BANK_ACCOUNT'
                                 ELSE 'KEEP,TECHNICAL NULL_OUT,NONE CODE,PARTY CODE,BANK_ACCOUNT' END));
      ELSE
         record('CONFIG', c_pass, g_items(i).name, 0, 0, 'holds no value');
      END IF;
   END check_review_rule;


   -- =========================================================================
   -- One part: every item of the rules it covers
   -- =========================================================================

   PROCEDURE run_part(p_part IN VARCHAR2) IS
      v_mine BOOLEAN;
   BEGIN
      DBMS_APPLICATION_INFO.SET_ACTION('verify ' || p_part);
      FOR i IN 1 .. g_items.COUNT LOOP
         v_mine := CASE p_part
                      WHEN 'ACCOUNTS' THEN g_items(i).rule = 'SYNTHETIC'
                      WHEN 'CODES'    THEN g_items(i).rule = 'CODE' AND g_items(i).cat IN ('PARTY', 'BANK_ACCOUNT')
                      WHEN 'BIC'      THEN g_items(i).rule = 'CODE' AND g_items(i).cat LIKE 'BIC%'
                      WHEN 'REFS'     THEN g_items(i).rule = 'TRANSLATE'
                      WHEN 'KEYVALUE' THEN g_items(i).rule = 'NULL_OUT' AND g_items(i).scoped
                      WHEN 'NULLOUT'  THEN g_items(i).rule = 'NULL_OUT' AND NOT g_items(i).scoped
                      WHEN 'LABELS'   THEN g_items(i).rule IN ('LABEL', 'RANDOM_DIGITS')
                      WHEN 'TEXT'     THEN g_items(i).rule IN ('CODE_IN_TEXT', 'DESCRIPTION', 'SELF_CODE')
                      WHEN 'CONFIG'   THEN g_items(i).rule IN ('INERT', 'RESET', 'HASH', 'REVIEW')
                      ELSE FALSE
                   END;
         CONTINUE WHEN NOT v_mine OR NOT checkable(p_part, i);
         BEGIN
            CASE
               WHEN p_part = 'ACCOUNTS'               THEN check_a3(i);
               WHEN p_part = 'CODES'                  THEN check_code(i);
               WHEN p_part = 'BIC'                    THEN check_bic(i);
               WHEN p_part = 'REFS'                   THEN check_ref(i);
               WHEN p_part IN ('KEYVALUE', 'NULLOUT') THEN check_nullout(i, p_part);
               WHEN g_items(i).rule = 'LABEL'         THEN check_label(i);
               WHEN g_items(i).rule = 'RANDOM_DIGITS' THEN check_random(i);
               WHEN g_items(i).rule = 'CODE_IN_TEXT'  THEN check_text(i);
               WHEN p_part = 'TEXT'                   THEN check_user(i);
               WHEN g_items(i).rule = 'INERT'         THEN check_inert(i);
               WHEN g_items(i).rule = 'RESET'         THEN check_reset(i);
               WHEN g_items(i).rule = 'HASH'          THEN check_hash(i);
               ELSE check_review_rule(i);
            END CASE;
         EXCEPTION
            WHEN OTHERS THEN
               IF fatal(SQLCODE) THEN
                  RAISE;
               END IF;
               not_checked(p_part, g_items(i).name, SQLERRM);
         END;
      END LOOP;
      say_checked(p_part);
   END run_part;

BEGIN

   DBMS_APPLICATION_INFO.SET_MODULE('EPF verify', 'setup');

   -- =========================================================================
   heading('EPF ANONYMIZATION - COVERAGE VERIFICATION');
   -- =========================================================================

   IF v_arg IS NOT NULL THEN
      IF NOT REGEXP_LIKE(v_arg, '^[0-9]{1,12}$') THEN
         RAISE_APPLICATION_ERROR(-20030, 'The run id is a number, not ' || v_arg || '.');
      END IF;
      v_run := TO_NUMBER(v_arg);
   ELSE
      SELECT MAX(run_id) INTO v_run FROM anon_meta.epf_run
       WHERE run_mode = 'EXECUTE' AND status = 'COMPLETED' AND db_name = v_db;
   END IF;
   BEGIN
      SELECT run_mode, status, NVL(mask_bank, 'Y') INTO v_mode, v_status, v_mask
        FROM anon_meta.epf_run WHERE run_id = v_run;
   EXCEPTION
      WHEN NO_DATA_FOUND THEN
         v_mode := NULL;
   END;
   SELECT COUNT(*) INTO v_items FROM anon_meta.epf_item;

   say(' Database ......... ' || v_db);
   say(' Checked at ....... ' || TO_CHAR(SYSTIMESTAMP, 'YYYY-MM-DD HH24:MI:SS'));
   say(' Verified run ..... ' || CASE WHEN v_mode IS NULL THEN 'none'
                                      ELSE 'E-' || LPAD(v_run, 6, '0') || ' (' || v_mode || ', '
                                           || LOWER(v_status) || ')' END);
   say(' Bank details ..... ' || CASE WHEN v_mode IS NULL THEN '-'
                                      WHEN v_mask = 'N' THEN 'kept (PAYMENT_BANK_DETAILS = N)'
                                      ELSE 'emptied (PAYMENT_BANK_DETAILS = Y)' END);
   say(' Inventory items .. ' || v_items);

   IF v_mode IS NULL OR v_mode = 'DRYRUN' THEN
      say;
      say(CASE WHEN v_mode = 'DRYRUN' THEN ' E-' || LPAD(v_run, 6, '0') || ' is a dry run: it changed nothing to verify.'
               WHEN v_arg IS NOT NULL THEN ' There is no EPF run ' || v_arg || ' on this database.'
               ELSE ' There is no anonymization run to verify. Run the anonymization first.' END);
      RAISE_APPLICATION_ERROR(-20030,
         CASE WHEN v_mode = 'DRYRUN' THEN 'E-' || LPAD(v_run, 6, '0') || ' is a dry run: it changed nothing to verify.'
              WHEN v_arg IS NOT NULL THEN 'There is no EPF run ' || v_arg || '.'
              ELSE 'No completed EPF run on this database: nothing to verify.' END);
   END IF;
   IF v_items = 0 THEN
      RAISE_APPLICATION_ERROR(-20030,
         'The inventory of the run is not loaded (anon_meta.epf_item is empty): nothing to verify against.');
   END IF;
   DBMS_APPLICATION_INFO.SET_MODULE('EPF verify', 'E-' || LPAD(v_run, 6, '0'));

   -- Only this verification's results for the run.
   DELETE FROM anon_meta.epf_verify_result WHERE run_id = v_run;
   BEGIN
      EXECUTE IMMEDIATE 'DELETE FROM anon_meta.epf_verify_fix WHERE run_id = :1' USING v_run;
   EXCEPTION
      WHEN OTHERS THEN
         IF fatal(SQLCODE) THEN
            RAISE;
         END IF;
         v_fix_ok := FALSE;   -- an ANON_META of before 0.9.4
   END;
   COMMIT;

   load_items;
   load_components;


   -- =========================================================================
   heading('PART 0 - THE RUN');
   -- =========================================================================
   say(' Every part done, and the triggers a run disabled enabled again.');
   say;

   DECLARE
      v_done NUMBER;
      v_n    NUMBER;
      v_runs VARCHAR2(400);
   BEGIN
      FOR p IN (SELECT REGEXP_SUBSTR(c_parts, '[^ ]+', 1, LEVEL) AS key FROM dual CONNECT BY LEVEL <= 9) LOOP
         BEGIN
            EXECUTE IMMEDIATE 'BEGIN :1 := oppayments.epf_anon_engine.slice_done_in(:2, :3); END;'
               USING OUT v_done, IN p.key, IN v_mask;
            IF v_done IS NULL THEN
               record('SETUP', c_warn, 'part ' || p.key || ' done', NULL, NULL,
                      'no run applied it on this database; its columns are checked all the same');
            ELSE
               record('SETUP', c_info, 'part ' || p.key || ' done', NULL, NULL, 'by E-' || LPAD(v_done, 6, '0'));
            END IF;
         EXCEPTION
            WHEN OTHERS THEN
               IF fatal(SQLCODE) THEN
                  RAISE;
               END IF;
               record('SETUP', c_warn, 'part ' || p.key || ' done', NULL, NULL,
                      'not known (' || SUBSTR(SQLERRM, 1, 200) || ')');
         END;
      END LOOP;

      SELECT COUNT(DISTINCT s.trigger_owner || '.' || s.trigger_name) INTO v_n
        FROM anon_meta.epf_trigger_state s
       WHERE s.enabled_at IS NULL
         AND EXISTS (SELECT 1 FROM dba_triggers t
                      WHERE t.owner = s.trigger_owner AND t.trigger_name = s.trigger_name
                        AND t.status = 'DISABLED');
      IF v_n > 0 THEN
         -- recover.sql takes one run: one call per run that left a trigger disabled.
         SELECT LISTAGG(run_id, ', ') WITHIN GROUP (ORDER BY run_id) INTO v_runs
           FROM (SELECT DISTINCT s.run_id
                   FROM anon_meta.epf_trigger_state s
                  WHERE s.enabled_at IS NULL
                    AND EXISTS (SELECT 1 FROM dba_triggers t
                                 WHERE t.owner = s.trigger_owner AND t.trigger_name = s.trigger_name
                                   AND t.status = 'DISABLED'));
         record('SETUP', c_warn, 'triggers of OPPAYMENTS enabled again', v_n, NULL,
                n(v_n) || ' trigger(s) a run disabled are still disabled: as SYS, run @epf/sql/run/recover.sql '
                || REPLACE(v_runs, ', ', ', then @epf/sql/run/recover.sql '));
      ELSE
         record('SETUP', c_pass, 'triggers of OPPAYMENTS enabled again', 0);
      END IF;
   END;
   say_checked('SETUP');


   -- =========================================================================
   heading('PART 1 - ACCOUNTS   (SYNTHETIC)');
   -- =========================================================================
   say(' Every account number, second code and remittance text is an output of');
   say(' its A3 map; an IBAN is checked as the pair BBAN and check digits.');
   say;
   run_part('ACCOUNTS');


   -- =========================================================================
   heading('PART 2 - PARTY AND ACCOUNT CODES   (CODE)');
   -- =========================================================================
   say(' Every value is a replacement OP applied in its domain (code_map), or');
   say(' one EPF gave a code OP never had (epf_code_own).');
   say;
   run_part('CODES');


   -- =========================================================================
   heading('PART 3 - BANK IDENTIFIERS   (CODE, BIC)');
   -- =========================================================================
   say(' Every bank, location and branch is a replacement (component_map); a');
   say(' whole BIC is read by its layout.');
   say;
   run_part('BIC');


   -- =========================================================================
   heading('PART 4 - REFERENCES   (TRANSLATE)');
   -- =========================================================================
   say(' Every value is an output of the map of its domain. A value that is not');
   say(' is looked up by its keyed hash: an original left, or a value never seen.');
   say;
   run_part('REFS');


   -- =========================================================================
   heading('PART 5 - KEY/VALUE FIELDS   (NULL_OUT with [only-if])');
   -- =========================================================================
   say(' The values under each key to empty are empty.');
   say;
   run_part('KEYVALUE');


   -- =========================================================================
   heading('PART 6 - FREE TEXT   (NULL_OUT)');
   -- =========================================================================
   say(' Every column to empty is empty, or holds the marker of a NOT NULL column.');
   say;
   run_part('NULLOUT');


   -- =========================================================================
   heading('PART 7 - LABELS   (LABEL, RANDOM_DIGITS)');
   -- =========================================================================
   say(' A label is its prefix and the key of its row; a scrambled code has no');
   say(' letter left and its column is recorded as scrambled.');
   say;
   run_part('LABELS');


   -- =========================================================================
   heading('PART 8 - CODES IN TEXT, USERS   (CODE_IN_TEXT, DESCRIPTION, SELF_CODE)');
   -- =========================================================================
   say(' No quoted code of a text is an original OP replaced; a user''s names are');
   say(' the login.');
   say;
   run_part('TEXT');


   -- =========================================================================
   heading('PART 9 - SETTINGS AND HASHES   (INERT, RESET, HASH, REVIEW)');
   -- =========================================================================
   say(' Placeholders in place, passwords reset, hashes the application accepts,');
   say(' and no value in a column nobody decided on.');
   say;
   run_part('CONFIG');


   -- =========================================================================
   heading('PART 10 - COVERAGE');
   -- =========================================================================
   say(' Character columns with no inventory row, and values of a key/value');
   say(' column under keys no row names: nobody decided on them.');
   say;

   DBMS_APPLICATION_INFO.SET_ACTION('verify COVERAGE');
   DECLARE
      v_n     NUMBER;
      v_cols  NUMBER := 0;
      v_found NUMBER := 0;
      v_any   VARCHAR2(32767);
      v_key   VARCHAR2(128);
      v_first PLS_INTEGER;
      v_bad   BOOLEAN;
      v_keys  VARCHAR2(1000);
      v_list  VARCHAR2(4000);
      v_nokey NUMBER;
      v_rules VARCHAR2(200);
   BEGIN
      -- Columns with no rule, as run/results.sql lists them.
      FOR c IN (SELECT c.table_name tab, c.column_name col, c.data_type
                  FROM dba_tab_columns c
                  JOIN dba_tables t ON t.owner = c.owner AND t.table_name = c.table_name
                 WHERE c.owner = 'OPPAYMENTS'
                   AND t.temporary = 'N' AND t.table_name NOT LIKE 'MLOG$%' AND t.table_name NOT LIKE 'BIN$%'
                   AND t.table_name NOT LIKE 'SYS\_%' ESCAPE '\'
                   AND c.data_type IN ('VARCHAR2', 'CHAR', 'NVARCHAR2', 'NCHAR', 'CLOB', 'NCLOB', 'BLOB', 'LONG')
                   AND NOT EXISTS (SELECT 1 FROM anon_meta.epf_item i
                                    WHERE UPPER(i.table_name) = c.table_name
                                      AND UPPER(i.column_name) IN (c.column_name, '*'))
                 ORDER BY c.table_name, c.column_name) LOOP
         v_cols := v_cols + 1;
         BEGIN
            EXECUTE IMMEDIATE 'SELECT COUNT(*) FROM oppayments.' || c.tab || ' t WHERE t.' || c.col || ' IS NOT NULL'
               || CASE WHEN is_lob(c.data_type) THEN ' AND DBMS_LOB.GETLENGTH(t.' || c.col || ') > 0' END
               INTO v_n;
            IF v_n > 0 THEN
               v_found := v_found + 1;
               record('COVERAGE', c_review, LOWER(c.tab || '.' || c.col), v_n, NULL,
                      'no inventory row: its values were not checked; classify it in the inventory');
               add_fix(LOWER(c.tab || '.' || c.col), values_query(c.tab, c.col, c.data_type),
                       '# ' || LOWER(c.tab || '.' || c.col) || ' is in no row of the inventory. Keep one of these lines'
                       || ' (remove its #)' || CHR(10)
                       || '# - KEEP when it holds no client data. Then run EPF again on this copy.' || CHR(10)
                       || choices(c.tab, c.col, NULL,
                                  CASE WHEN is_lob(c.data_type) OR c.data_type = 'LONG'
                                       THEN 'KEEP,TECHNICAL NULL_OUT,NONE'
                                       ELSE 'KEEP,TECHNICAL NULL_OUT,NONE CODE,PARTY CODE,BANK_ACCOUNT' END));
            END IF;
         EXCEPTION
            WHEN OTHERS THEN
               IF fatal(SQLCODE) THEN
                  RAISE;
               END IF;
               not_checked('COVERAGE', LOWER(c.tab || '.' || c.col), SQLERRM);
         END;
      END LOOP;
      IF v_found = 0 THEN
         record('COVERAGE', c_pass, 'columns with no inventory row', 0, v_cols,
                CASE WHEN v_cols > 0 THEN n(v_cols) || ' such column(s), none holds a value' END);
      END IF;

      -- A column whose every row has an [only-if]: its values under no listed key.
      v_found := 0;
      FOR g IN (SELECT UPPER(table_name) tab, UPPER(column_name) col
                  FROM anon_meta.epf_item
                 WHERE column_name <> '*'
                 GROUP BY UPPER(table_name), UPPER(column_name)
                HAVING COUNT(*) = COUNT(CASE WHEN LOWER(notes) LIKE '%[only-if%' THEN 1 END)
                 ORDER BY 1, 2) LOOP
         v_any := NULL;
         v_first := NULL;
         v_bad := FALSE;
         FOR i IN 1 .. g_items.COUNT LOOP
            IF g_items(i).tab = g.tab AND g_items(i).col = g.col THEN
               IF g_items(i).cond IS NULL THEN
                  v_bad := TRUE;
               ELSE
                  v_any := v_any || CASE WHEN v_any IS NOT NULL THEN ' OR ' END || '(' || g_items(i).cond || ')';
               END IF;
               v_first := NVL(v_first, i);
            END IF;
         END LOOP;
         CONTINUE WHEN v_first IS NULL OR NOT g_items(v_first).present;
         v_key := only_if_column(g_items(v_first).notes);
         IF v_bad OR v_key IS NULL THEN
            record('COVERAGE', c_review, LOWER(g.tab || '.' || g.col) || ' [other keys]', NULL, NULL,
                   'an [only-if: ...] of the column cannot be read, so its other keys were not checked');
            v_found := v_found + 1;
            CONTINUE;
         END IF;
         BEGIN
            EXECUTE IMMEDIATE 'SELECT COUNT(*) FROM oppayments.' || g.tab || ' t WHERE ' || filled(v_first)
               || ' AND CASE WHEN ' || v_any || ' THEN 1 ELSE 0 END = 0'
               INTO v_n;
            IF v_n > 0 THEN
               EXECUTE IMMEDIATE
                  'SELECT LISTAGG(k, '', '') WITHIN GROUP (ORDER BY k) FROM ('
               || 'SELECT DISTINCT SUBSTR(NVL(TO_CHAR(t.' || v_key || '), ''(none)''), 1, 40) k'
               || '  FROM oppayments.' || g.tab || ' t WHERE ' || filled(v_first)
               || '   AND CASE WHEN ' || v_any || ' THEN 1 ELSE 0 END = 0 FETCH FIRST 12 ROWS ONLY)'
                  INTO v_keys;
               v_found := v_found + 1;
               record('COVERAGE', c_review, LOWER(g.tab || '.' || g.col) || ' [other ' || LOWER(v_key) || ']', v_n, NULL,
                      n(v_n) || ' value(s) under a ' || LOWER(v_key) || ' no inventory row names: ' || v_keys);
               -- The keys in full, for the [only-if] of a new row; a row with no key has none.
               EXECUTE IMMEDIATE
                  'SELECT LISTAGG(k, '', '') WITHIN GROUP (ORDER BY k), MAX(nokey) FROM ('
               || 'SELECT DISTINCT LOWER(TO_CHAR(t.' || v_key || ')) k, 0 nokey'
               || '  FROM oppayments.' || g.tab || ' t WHERE ' || filled(v_first)
               || '   AND CASE WHEN ' || v_any || ' THEN 1 ELSE 0 END = 0 AND t.' || v_key || ' IS NOT NULL'
               || ' UNION ALL SELECT NULL, 1 FROM oppayments.' || g.tab || ' t WHERE ' || filled(v_first)
               || '   AND t.' || v_key || ' IS NULL AND ROWNUM = 1'
               || ' FETCH FIRST 60 ROWS ONLY)'
                  INTO v_list, v_nokey;
               -- The rules the column's rows give, KEEP first: free text under a key is the
               -- key/value part's, whose keys are its own.
               v_rules := 'KEEP,TECHNICAL';
               FOR j IN 1 .. g_items.COUNT LOOP
                  IF g_items(j).tab = g.tab AND g_items(j).col = g.col AND g_items(j).rule = 'CODE'
                     AND g_items(j).cat IN ('PARTY', 'BANK_ACCOUNT')
                     AND INSTR(' ' || v_rules || ' ', ' CODE,' || g_items(j).cat || ' ') = 0 THEN
                     v_rules := v_rules || ' CODE,' || g_items(j).cat;
                  END IF;
               END LOOP;
               add_fix(LOWER(g.tab || '.' || g.col) || ' [other ' || LOWER(v_key) || ']',
                       values_query(g.tab, g.col, g_items(v_first).dtype,
                                    '   AND CASE WHEN ' || REPLACE(v_any, ') OR (', ')' || CHR(10) || '              OR (')
                                    || CHR(10) || '            THEN 1 ELSE 0 END = 0', v_key),
                       '# A site row replaces every shipped row of its column: the rows of '
                       || LOWER(g.tab || '.' || g.col) || ' first,' || CHR(10)
                       || '# as they are. Then, for the other ' || LOWER(v_key) || ' values, keep one of the last lines'
                       || ' (remove its #)' || CHR(10)
                       || '# - KEEP when they hold no client data. Then run EPF again on this copy.' || CHR(10)
                       || CASE WHEN INSTR(v_list, ',') > 0
                               THEN '# To decide the ' || LOWER(v_key) || ' values apart, give each its own line.' || CHR(10) END
                       || CASE WHEN v_nokey = 1
                               THEN '# Rows with no ' || LOWER(v_key) || ' are left out: an [only-if] cannot name them'
                                 || ' (the query shows them).' || CHR(10) END
                       || column_rows(g.tab, g.col)
                       || CASE WHEN v_list IS NOT NULL
                               THEN choices(g.tab, g.col, '[only-if: ' || LOWER(v_key) || ' in (' || v_list || ')]', v_rules)
                          END);
            END IF;
         EXCEPTION
            WHEN OTHERS THEN
               IF fatal(SQLCODE) THEN
                  RAISE;
               END IF;
               not_checked('COVERAGE', LOWER(g.tab || '.' || g.col) || ' [other keys]', SQLERRM);
               v_found := v_found + 1;
         END;
      END LOOP;
      IF v_found = 0 THEN
         record('COVERAGE', c_pass, 'key/value columns: every key with a value is named', 0);
      END IF;

      -- A rule this script does not know.
      FOR i IN 1 .. g_items.COUNT LOOP
         IF g_items(i).rule NOT IN ('KEEP', 'SYNTHETIC', 'CODE', 'TRANSLATE', 'NULL_OUT', 'LABEL', 'RANDOM_DIGITS',
                                    'CODE_IN_TEXT', 'DESCRIPTION', 'SELF_CODE', 'INERT', 'RESET', 'HASH', 'REVIEW')
            OR (g_items(i).rule = 'CODE' AND g_items(i).cat NOT IN ('PARTY', 'BANK_ACCOUNT')
                AND g_items(i).cat NOT LIKE 'BIC%') THEN
            record('COVERAGE', c_review, g_items(i).name, NULL, NULL,
                   'rule ' || g_items(i).rule || ', ' || g_items(i).cat || ' is unknown to this verifier: not checked');
         END IF;
      END LOOP;
   END;
   say_checked('COVERAGE');


   -- =========================================================================
   heading('PART 11 - SETTINGS   (what the run was told to keep)');
   -- =========================================================================

   DECLARE
      v_n NUMBER;
   BEGIN
      IF v_mask = 'N' THEN
         SELECT COUNT(*) INTO v_n FROM anon_meta.epf_verify_result
          WHERE run_id = v_run AND status = c_disabled AND part IN ('KEYVALUE', 'NULLOUT', 'LABELS');
         IF v_n > 0 THEN
            record('SETTINGS', c_disabled, 'Bank details of payments', v_n, NULL,
                   'kept for troubleshooting (PAYMENT_BANK_DETAILS = N): ' || v_n || ' column(s) keep them');
         ELSE
            record('SETTINGS', c_info, 'Bank details of payments', 0, NULL,
                   'to keep (PAYMENT_BANK_DETAILS = N), but no column holds any');
            say('  bank details were to be kept, but no column holds any');
         END IF;
      ELSE
         record('SETTINGS', c_pass, 'Bank details of payments', 0, NULL, 'emptied (PAYMENT_BANK_DETAILS = Y)');
         say('  every protection was switched on');
      END IF;
   END;


   -- =========================================================================
   heading('SUMMARY');
   -- =========================================================================

   v_verdict := CASE WHEN v_failed   > 0 THEN 'FAIL'
                     WHEN v_review   > 0 THEN 'REVIEW'
                     WHEN v_disabled > 0 THEN 'INCOMPLETE'
                     ELSE 'PASS' END;

   say(' passed ..... ' || v_passed);
   say(' failed ..... ' || v_failed);
   say(' review ..... ' || v_review   || '   (values nobody decided on, or checks that could not run)');
   say(' disabled ... ' || v_disabled || '   (kept by the run''s answer)');
   say(' warnings ... ' || v_warned);
   say(' skipped .... ' || v_skipped  || '   (not in this database)');
   say;
   say(' RESULT: ' || CASE v_verdict WHEN 'REVIEW' THEN 'REVIEW REQUIRED' ELSE v_verdict END);
   say;

   IF v_verdict = 'PASS' THEN
      say('  Every protection was on, no original value survived anywhere the');
      say('  inventory covers, and nothing was left for review.');
   ELSIF v_verdict = 'FAIL' THEN
      say('  ' || v_failed || ' check(s) failed: values the run should have changed are');
      say('  still original, or hashes are stale.');
   ELSIF v_verdict = 'REVIEW' THEN
      say('  ' || v_review || ' check(s) found values nobody decided on, or could not run.');
      say('  They are still in place: this is not complete anonymization until a');
      say('  reviewed decision covers them.');
   ELSE
      say('  No exposure where protection was on - but the bank details of the');
      say('  payments were kept, as the run was told. This is partial anonymization.');
   END IF;
   IF v_verdict <> 'PASS' THEN
      say;
      say('  Full detail:');
      say('    SELECT part, check_name, status, bad_rows, detail FROM anon_meta.epf_verify_result');
      say('     WHERE run_id = ' || v_run || ' AND status NOT IN (''PASS'', ''INFO'', ''SKIP'') ORDER BY part;');
   END IF;
   IF NOT v_fix_ok AND v_review > 0 THEN
      say;
      say('  The queries and lines that settle what was left for review could not be');
      say('  kept: ANON_META has no epf_verify_fix (an EPF before 0.9.4). A run of EPF');
      say('  0.9.4 or later on this copy creates it, and verifies again.');
   END IF;
   IF v_fixes > 0 THEN
      say;
      say('  To settle what was left for review, for each check: a query that lists');
      say('  its values - run it as SYS; it shows client data, so keep what it');
      say('  returns on the database''s machine - and the lines for the site');
      say('  inventory: inventory_epf_custom.csv in the config folder, unless');
      say('  EPF_CUSTOM_INVENTORY names another file. report.html shows them too.');
      DECLARE
         c       SYS_REFCURSOR;
         v_check VARCHAR2(300);
         v_query VARCHAR2(4000);
         v_rows  VARCHAR2(4000);
         PROCEDURE say_text(p_text IN VARCHAR2) IS
         BEGIN
            IF p_text IS NULL THEN
               RETURN;
            END IF;
            FOR k IN 1 .. REGEXP_COUNT(p_text, CHR(10)) + 1 LOOP
               IF REGEXP_SUBSTR(p_text, '[^' || CHR(10) || ']+', 1, k) IS NOT NULL THEN
                  say('    ' || REGEXP_SUBSTR(p_text, '[^' || CHR(10) || ']+', 1, k));
               END IF;
            END LOOP;
         END say_text;
      BEGIN
         OPEN c FOR 'SELECT check_name, query_text, rows_text FROM anon_meta.epf_verify_fix'
                 || ' WHERE run_id = :1 ORDER BY seq' USING v_run;
         LOOP
            FETCH c INTO v_check, v_query, v_rows;
            EXIT WHEN c%NOTFOUND;
            say;
            say('  ' || v_check);
            IF v_query IS NOT NULL THEN
               say_text(v_query);
               say;
            END IF;
            say_text(v_rows);
         END LOOP;
         CLOSE c;
      END;
   END IF;
   IF v_warned > 0 THEN
      say;
      say('  ' || v_warned || ' warning(s) - not part of the verdict:');
      say('    SELECT check_name, bad_rows, detail FROM anon_meta.epf_verify_result');
      say('     WHERE run_id = ' || v_run || ' AND status = ''WARN'';');
   END IF;
   say('====================================================================');
   say;

   DBMS_APPLICATION_INFO.SET_MODULE(NULL, NULL);
   :verdict_rc := CASE v_verdict WHEN 'PASS' THEN 0 WHEN 'FAIL' THEN 2
                                 WHEN 'REVIEW' THEN 3 ELSE 4 END;
END;
/

EXIT :verdict_rc
