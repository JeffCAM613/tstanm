-- ============================================================================
-- run/inventory - The loaded inventory, checked and against this database
-- ============================================================================
-- Sent to the worker session (as SYS) once config/inventory_epf.csv (and the
-- site file, if any) is loaded into anon_meta.epf_item: every row is checked
-- - a rule EPF knows, a category of that rule, the prefix of a LABEL, a column
-- listed once unless its rows are scoped by [only-if] - and counted against
-- the tables and columns of OPPAYMENTS here. Nothing changes.
--
-- Prints
--   ANON_INVENTORY_BAD|<seq>|<table>|<column>|<what is wrong>     (50 at most)
--   ANON_INVENTORY_BADCOUNT|<rows that are wrong>
--   ANON_INVENTORY|<items>|<shipped>|<site>|<here>|<not here>|<tables not here>|<columns not here>
-- A column of * is "here" when its table is.
-- ============================================================================

SET ECHO OFF TAB OFF FEEDBACK OFF VERIFY OFF HEADING OFF PAGESIZE 0 LINESIZE 32767 TRIMOUT ON
SET SERVEROUTPUT ON SIZE UNLIMITED FORMAT WRAPPED
WHENEVER SQLERROR CONTINUE

DECLARE
   v_bad NUMBER := 0;

   PROCEDURE bad(p_seq IN NUMBER, p_table IN VARCHAR2, p_column IN VARCHAR2, p_what IN VARCHAR2) IS
   BEGIN
      v_bad := v_bad + 1;
      IF v_bad <= 50 THEN
         DBMS_OUTPUT.PUT_LINE('ANON_INVENTORY_BAD|' || p_seq || '|' || LOWER(p_table) || '|' || LOWER(p_column)
                           || '|' || p_what);
      END IF;
   END bad;
BEGIN
   FOR i IN (SELECT seq, table_name, column_name, rule, category, notes,
                    CASE rule
                       WHEN 'CODE'          THEN CASE WHEN category IN ('PARTY', 'BANK_ACCOUNT', 'BIC', 'BIC_BANK',
                                                                        'BIC_BRANCH', 'BIC_LOCATION') THEN 1 END
                       WHEN 'CODE_IN_TEXT'  THEN CASE WHEN category IN ('PARTY', 'BANK_ACCOUNT', 'PARTY_ACCOUNT') THEN 1 END
                       WHEN 'TRANSLATE'     THEN CASE WHEN category IN ('BULK_EXT', 'IMPORT_FILE', 'MSG_ID',
                                                                        'PAYMENT_REF', 'TX_FILE') THEN 1 END
                       WHEN 'KEEP'          THEN CASE WHEN category IN ('LOGIN', 'CONFIG', 'STATIC', 'TECHNICAL', 'COUNTRY',
                                                                        'REFERENCE', 'AMOUNT', 'DATE', 'PUBLIC', 'RANDOM') THEN 1 END
                       WHEN 'HASH'          THEN CASE WHEN category IN ('PAYMENT', 'DATA') THEN 1 END
                       WHEN 'RESET'         THEN CASE WHEN category = 'PASSWORD' THEN 1 END
                       WHEN 'INERT'         THEN CASE WHEN category IN ('SECRET', 'USER', 'URL', 'HOST', 'MAIL', 'PATH') THEN 1 END
                       WHEN 'DESCRIPTION'   THEN CASE WHEN category = 'USER' THEN 1 END
                       WHEN 'SELF_CODE'     THEN CASE WHEN category = 'USER' THEN 1 END
                       WHEN 'NULL_OUT'      THEN CASE WHEN category = 'NONE' THEN 1 END
                       WHEN 'LABEL'         THEN CASE WHEN category = 'NONE' THEN 1 END
                       WHEN 'RANDOM_DIGITS' THEN CASE WHEN category = 'NONE' THEN 1 END
                       WHEN 'SYNTHETIC'     THEN CASE WHEN category = 'NONE' THEN 1 END
                       WHEN 'REVIEW'        THEN CASE WHEN category = 'NONE' THEN 1 END
                       ELSE 0
                    END AS fits
               FROM anon_meta.epf_item
              ORDER BY seq) LOOP
      IF i.fits = 0 THEN
         bad(i.seq, i.table_name, i.column_name, 'rule ' || i.rule || ' is not an EPF rule');
      ELSIF i.fits IS NULL THEN
         bad(i.seq, i.table_name, i.column_name, 'category ' || i.category || ' is not one of rule ' || i.rule);
      ELSIF i.rule = 'LABEL' AND NOT REGEXP_LIKE(NVL(i.notes, ' '), '\[label=[A-Za-z0-9_]+\]', 'i') THEN
         bad(i.seq, i.table_name, i.column_name, 'a LABEL needs its prefix in the notes: [label=PREFIX_]');
      END IF;
   END LOOP;

   -- Not aliased seq: an alias with a column's name shadows it in ORDER BY (ORA-00935).
   FOR d IN (SELECT MIN(seq) AS first_seq, table_name, column_name, COUNT(*) AS n
               FROM anon_meta.epf_item
              WHERE LOWER(NVL(notes, ' ')) NOT LIKE '%[only-if%'
              GROUP BY table_name, column_name
             HAVING COUNT(*) > 1
              ORDER BY MIN(seq)) LOOP
      bad(d.first_seq, d.table_name, d.column_name, 'listed ' || d.n || ' times without [only-if: ...]');
   END LOOP;
   DBMS_OUTPUT.PUT_LINE('ANON_INVENTORY_BADCOUNT|' || v_bad);
END;
/

SELECT 'ANON_INVENTORY|' || COUNT(*)
       || '|' || COUNT(CASE WHEN i.source = 'BASE' THEN 1 END)
       || '|' || COUNT(CASE WHEN i.source = 'CUSTOM' THEN 1 END)
       || '|' || COUNT(CASE WHEN c.column_name IS NOT NULL OR (i.column_name = '*' AND t.table_name IS NOT NULL) THEN 1 END)
       || '|' || COUNT(CASE WHEN c.column_name IS NULL AND NOT (i.column_name = '*' AND t.table_name IS NOT NULL) THEN 1 END)
       || '|' || COUNT(DISTINCT CASE WHEN t.table_name IS NULL THEN i.table_name END)
       || '|' || COUNT(CASE WHEN c.column_name IS NULL AND i.column_name <> '*' AND t.table_name IS NOT NULL THEN 1 END)
  FROM anon_meta.epf_item i
  LEFT JOIN dba_tab_columns c
         ON c.owner = 'OPPAYMENTS' AND c.table_name = i.table_name AND c.column_name = i.column_name
  LEFT JOIN (SELECT DISTINCT table_name FROM dba_tab_columns WHERE owner = 'OPPAYMENTS') t
         ON t.table_name = i.table_name;
