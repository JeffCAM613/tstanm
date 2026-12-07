-- ============================================================================
-- EPF diagnostics - read-only, counts only
-- ============================================================================
--   sqlplus -s "sys/<password>@<TNS> as sysdba" @tests/manual/epf_diagnostics.sql > epf_diagnostics.txt
--
-- Any user that can read the OP and OPPAYMENTS tables can run it instead of
-- SYS. Run it on a raw copy: on an anonymized one the BIC and user figures
-- describe the replacements.
--
-- Answers, on THIS database, what the EPF plan (unofficial docs/19_epf_plan.md)
-- needs to know before its rules are fixed: how a payment's amounts relate to
-- one another, what the places that hold a BIC really hold, and a few facts
-- behind the plan's decisions.
--
-- What it prints: counts; table, column, index and trigger names; SWIFT tag
-- keys; currency and country codes with their counts; application codes
-- (payment origin and status, workflow operators). Never an identifier, a
-- name, a BIC, an account number, an amount or a threshold: the output can be
-- shared.
--
-- It changes nothing and creates nothing: SELECTs from anonymous blocks only.
-- Where something is not on this instance the line says n/a with the Oracle
-- error - ORA-00942 a table, ORA-00904 a column. Takes a few minutes on a
-- large copy: PAYMENT and PAYMENT_AUDIT are read in full several times.
--
--   A  Amounts  A1 columns  A2 nominal_2 and countervalue  A3 currencies
--               A4 bulk totals  A5 workflow conditions  A6 invoices
--               A7 amount tags  A8 origin and status  A9 hashcodes
--   B  BIC      B1 BIC parts  B2 whole BICs  B3 BIC tags  B4 SwiftNet DNs
--               B5 one bank in many places  B6 countries  B7 account numbers
--   C  Plan     C1 user references  C2 OP logins  C3 triggers  C4 perimeters
--               C5 unique indexes  C6 LOB columns
-- ============================================================================

SET SERVEROUTPUT ON SIZE UNLIMITED FORMAT WRAPPED
SET FEEDBACK OFF
SET VERIFY OFF
SET ECHO OFF
SET TAB OFF
SET LINESIZE 200
SET PAGESIZE 0
SET TRIMOUT ON
SET TRIMSPOOL ON

-- Character classes and comparisons must not depend on the session's language.
ALTER SESSION SET NLS_SORT = BINARY;
ALTER SESSION SET NLS_COMP = BINARY;

PROMPT
PROMPT ==== A. AMOUNTS ===============================================================
PROMPT The legacy script (bic/5_Anonymize_payment_amounts.sql) multiplies nominal_1 by
PROMPT a random 0.5-1.5, sets nominal_2 = nominal_1, rounds to 2 decimals and sets each
PROMPT bulk total to the sum of its payments' nominal_1. These figures say whether
PROMPT that can hold on this database.

DECLARE
   -- The PAYMENT columns named after a currency, comma separated.
   v_cur VARCHAR2(4000);

   -- Helpers: the same in the three blocks ----------------------------------
   PROCEDURE say(p IN VARCHAR2) IS
   BEGIN
      DBMS_OUTPUT.PUT_LINE(p);
   END;

   FUNCTION fig(p IN NUMBER) RETURN VARCHAR2 IS
   BEGIN
      RETURN LPAD(NVL(TO_CHAR(p, 'FM999,999,999,990'), '-'), 13);
   END;

   FUNCTION na(p_error IN VARCHAR2) RETURN VARCHAR2 IS
   BEGIN
      RETURN ' n/a (' || NVL(REGEXP_SUBSTR(p_error, 'ORA-[0-9]+'), SUBSTR(p_error, 1, 60)) || ')';
   END;

   FUNCTION here(p_owner IN VARCHAR2, p_table IN VARCHAR2, p_column IN VARCHAR2 DEFAULT NULL)
      RETURN BOOLEAN IS
      n PLS_INTEGER;
   BEGIN
      SELECT COUNT(*) INTO n
        FROM all_tab_columns
       WHERE owner = p_owner
         AND table_name = p_table
         AND column_name = NVL(p_column, column_name);
      RETURN n > 0;
   END;

   -- One line: a label and the number p_sql returns.
   PROCEDURE num(p_label IN VARCHAR2, p_sql IN VARCHAR2) IS
      n NUMBER;
   BEGIN
      EXECUTE IMMEDIATE p_sql INTO n;
      say('  ' || RPAD(p_label, 70, '.') || fig(n));
   EXCEPTION
      WHEN OTHERS THEN
         say('  ' || RPAD(p_label, 70, '.') || na(SQLERRM));
   END;

   -- A title, then one line per row of p_sql: (text, number).
   PROCEDURE tab(p_title IN VARCHAR2, p_sql IN VARCHAR2, p_max IN PLS_INTEGER DEFAULT 60) IS
      c SYS_REFCURSOR;
      k VARCHAR2(4000);
      n NUMBER;
      i PLS_INTEGER := 0;
   BEGIN
      say('  ' || p_title);
      OPEN c FOR p_sql;
      LOOP
         FETCH c INTO k, n;
         EXIT WHEN c%NOTFOUND;
         i := i + 1;
         IF i <= p_max THEN
            say('    ' || RPAD(NVL(k, '(empty)'), 64, '.') || fig(n));
         END IF;
      END LOOP;
      CLOSE c;
      IF i = 0 THEN
         say('    (none)');
      ELSIF i > p_max THEN
         say('    ... and ' || (i - p_max) || ' more');
      END IF;
   EXCEPTION
      WHEN OTHERS THEN
         IF c%ISOPEN THEN
            CLOSE c;
         END IF;
         say('   ' || na(SQLERRM));
   END;

   -- A title, then one line per row of p_sql: (text).
   PROCEDURE lst(p_title IN VARCHAR2, p_sql IN VARCHAR2, p_max IN PLS_INTEGER DEFAULT 200) IS
      c SYS_REFCURSOR;
      k VARCHAR2(4000);
      i PLS_INTEGER := 0;
   BEGIN
      say('  ' || p_title);
      OPEN c FOR p_sql;
      LOOP
         FETCH c INTO k;
         EXIT WHEN c%NOTFOUND;
         i := i + 1;
         IF i <= p_max THEN
            say('    ' || k);
         END IF;
      END LOOP;
      CLOSE c;
      IF i = 0 THEN
         say('    (none)');
      ELSIF i > p_max THEN
         say('    ... and ' || (i - p_max) || ' more');
      END IF;
   EXCEPTION
      WHEN OTHERS THEN
         IF c%ISOPEN THEN
            CLOSE c;
         END IF;
         say('   ' || na(SQLERRM));
   END;
   -- End of helpers ----------------------------------------------------------

   FUNCTION cur(i IN PLS_INTEGER) RETURN VARCHAR2 IS
   BEGIN
      RETURN REGEXP_SUBSTR(v_cur, '[^,]+', 1, i);
   END;

   FUNCTION curs RETURN PLS_INTEGER IS
   BEGIN
      RETURN NVL(REGEXP_COUNT(v_cur, '[^,]+'), 0);
   END;
BEGIN
   say('');
   say('A1 - Amount, currency and rate columns, with the rows that fill them');
   FOR r IN (SELECT c.table_name, c.column_name, c.data_type, c.data_precision, c.data_scale,
                    c.char_length, c.nullable
               FROM all_tab_columns c
              WHERE c.owner = 'OPPAYMENTS'
                AND c.table_name IN ('PAYMENT', 'BULK_PAYMENT', 'INVOICE', 'ADMIN_TEMPLATE',
                                     'PAYMENT_ARCHIVE')
                AND REGEXP_LIKE(c.column_name,
                       '(^|_)(NOMINAL|AMOUNT|MONTANT|CURRENCY|DEVISE|CCY|CUR|RATE|TAUX|COURS)(_|$|[0-9])')
              ORDER BY c.table_name, c.column_id) LOOP
      num(LOWER(r.table_name || '.' || r.column_name) || ' ' || LOWER(r.data_type)
          || CASE WHEN r.data_type = 'NUMBER'
                  THEN '(' || NVL(TO_CHAR(r.data_precision), '*') || ','
                           || NVL(TO_CHAR(r.data_scale), '*') || ')'
                  WHEN r.char_length > 0 THEN '(' || r.char_length || ')' END
          || CASE WHEN r.nullable = 'N' THEN ' not null' END,
          'SELECT COUNT(' || r.column_name || ') FROM oppayments.' || r.table_name);
   END LOOP;
   lst('Currency tables in OP and OPPAYMENTS, with their columns (names)',
       'SELECT LOWER(c.owner || ''.'' || c.table_name) || '': '''
    || ' || LISTAGG(LOWER(c.column_name), '' '') WITHIN GROUP (ORDER BY c.column_id)'
    || ' FROM all_tab_columns c'
    || ' WHERE c.owner IN (''OP'', ''OPPAYMENTS'')'
    || ' AND REGEXP_LIKE(c.table_name, ''(^|_)(DEVISE|DEVISES|CURRENCY|CURRENCIES)(_|$)'')'
    || ' AND EXISTS (SELECT 1 FROM all_tables t WHERE t.owner = c.owner AND t.table_name = c.table_name)'
    || ' GROUP BY c.owner, c.table_name ORDER BY 1', 20);

   say('');
   say('A2 - nominal_2 and countervalue_nominal against nominal_1, payment by payment');
   num('payments', 'SELECT COUNT(*) FROM oppayments.payment');
   num('nominal_1 filled', 'SELECT COUNT(nominal_1) FROM oppayments.payment');
   num('nominal_2 = nominal_1',
       'SELECT COUNT(*) FROM oppayments.payment WHERE nominal_2 = nominal_1');
   num('nominal_2 <> nominal_1',
       'SELECT COUNT(*) FROM oppayments.payment WHERE nominal_2 <> nominal_1');
   num('nominal_2 empty, nominal_1 filled',
       'SELECT COUNT(*) FROM oppayments.payment WHERE nominal_2 IS NULL AND nominal_1 IS NOT NULL');
   num('countervalue_nominal = nominal_1',
       'SELECT COUNT(*) FROM oppayments.payment WHERE countervalue_nominal = nominal_1');
   num('countervalue_nominal <> nominal_1',
       'SELECT COUNT(*) FROM oppayments.payment WHERE countervalue_nominal <> nominal_1');
   num('  of these, countervalue_nominal = nominal_2',
       'SELECT COUNT(*) FROM oppayments.payment'
    || ' WHERE countervalue_nominal <> nominal_1 AND countervalue_nominal = nominal_2');
   num('countervalue_nominal empty, nominal_1 filled',
       'SELECT COUNT(*) FROM oppayments.payment'
    || ' WHERE countervalue_nominal IS NULL AND nominal_1 IS NOT NULL');
   num('nominal_1 negative', 'SELECT COUNT(*) FROM oppayments.payment WHERE nominal_1 < 0');
   num('nominal_1 zero', 'SELECT COUNT(*) FROM oppayments.payment WHERE nominal_1 = 0');

   say('');
   say('A3 - Currencies. Each PAYMENT column named after a currency: its codes with their');
   say('     payments, and in brackets the payments whose nominal_1 has decimals / has');
   say('     more than 2 decimals');
   FOR r IN (SELECT column_name
               FROM all_tab_columns
              WHERE owner = 'OPPAYMENTS'
                AND table_name = 'PAYMENT'
                AND REGEXP_LIKE(column_name, '(^|_)(CURRENCY|DEVISE|CCY|CUR)(_|$|[0-9])')
              ORDER BY column_id) LOOP
      v_cur := v_cur || CASE WHEN v_cur IS NOT NULL THEN ',' END || r.column_name;
      tab(LOWER(r.column_name),
          'SELECT NVL(TO_CHAR(' || r.column_name || '), ''(empty)'') || ''   ('''
       || ' || COUNT(CASE WHEN nominal_1 <> TRUNC(nominal_1) THEN 1 END) || '' / '''
       || ' || COUNT(CASE WHEN nominal_1 * 100 <> TRUNC(nominal_1 * 100) THEN 1 END) || '')'','
       || ' COUNT(*) FROM oppayments.payment GROUP BY ' || r.column_name
       || ' ORDER BY COUNT(*) DESC', 40);
   END LOOP;
   IF curs = 0 THEN
      say('  no PAYMENT column is named after a currency - please send the PAYMENT column names');
   END IF;
   FOR i IN 1 .. curs LOOP
      FOR j IN i + 1 .. curs LOOP
         num('payments where ' || LOWER(cur(i)) || ' <> ' || LOWER(cur(j)),
             'SELECT COUNT(*) FROM oppayments.payment WHERE ' || cur(i) || ' <> ' || cur(j));
      END LOOP;
   END LOOP;

   say('');
   say('A4 - Bulk totals against the sum of their payments');
   num('bulk payments', 'SELECT COUNT(*) FROM oppayments.bulk_payment');
   num('bulks with no payment',
       'SELECT COUNT(*) FROM oppayments.bulk_payment b WHERE NOT EXISTS'
    || ' (SELECT 1 FROM oppayments.payment p WHERE p.bulk_payment_id = b.bulk_payment_id)');
   num('total_amount empty', 'SELECT COUNT(*) FROM oppayments.bulk_payment WHERE total_amount IS NULL');
   num('total_amount = SUM(nominal_1) of its payments',
       'SELECT COUNT(*) FROM oppayments.bulk_payment b JOIN (SELECT bulk_payment_id,'
    || ' SUM(nominal_1) s1 FROM oppayments.payment GROUP BY bulk_payment_id) p'
    || ' ON p.bulk_payment_id = b.bulk_payment_id WHERE b.total_amount = p.s1');
   num('total_amount <> SUM(nominal_1)',
       'SELECT COUNT(*) FROM oppayments.bulk_payment b JOIN (SELECT bulk_payment_id,'
    || ' SUM(nominal_1) s1 FROM oppayments.payment GROUP BY bulk_payment_id) p'
    || ' ON p.bulk_payment_id = b.bulk_payment_id WHERE b.total_amount <> p.s1');
   num('  of these, = SUM(nominal_2)',
       'SELECT COUNT(*) FROM oppayments.bulk_payment b JOIN (SELECT bulk_payment_id,'
    || ' SUM(nominal_1) s1, SUM(nominal_2) s2 FROM oppayments.payment GROUP BY bulk_payment_id) p'
    || ' ON p.bulk_payment_id = b.bulk_payment_id WHERE b.total_amount <> p.s1 AND b.total_amount = p.s2');
   num('  of these, = SUM(countervalue_nominal)',
       'SELECT COUNT(*) FROM oppayments.bulk_payment b JOIN (SELECT bulk_payment_id,'
    || ' SUM(nominal_1) s1, SUM(countervalue_nominal) s3 FROM oppayments.payment GROUP BY bulk_payment_id) p'
    || ' ON p.bulk_payment_id = b.bulk_payment_id WHERE b.total_amount <> p.s1 AND b.total_amount = p.s3');
   FOR i IN 1 .. curs LOOP
      num('bulks whose payments have 2+ values of ' || LOWER(cur(i)),
          'SELECT COUNT(*) FROM (SELECT bulk_payment_id FROM oppayments.payment'
       || ' WHERE bulk_payment_id IS NOT NULL GROUP BY bulk_payment_id'
       || ' HAVING COUNT(DISTINCT ' || cur(i) || ') > 1)');
   END LOOP;

   say('');
   say('A5 - Workflow conditions (meta_condition): the column compared, the operator, the');
   say('     value type. No condition value is printed. The legacy script reads the');
   say('     NOMINAL_1 thresholds into a table and never uses them.');
   tab('conditions',
       'SELECT c.meta_column || ''  '' || NVL(o.code, ''?'') || ''  '' || NVL(c.value_type, ''-'')'
    || ' || CASE WHEN c.join_type IS NOT NULL THEN ''  (joined)'' END, COUNT(*)'
    || ' FROM oppayments.meta_condition c'
    || ' LEFT JOIN oppayments.meta_operator o ON o.meta_operator_id = c.meta_operator_id'
    || ' GROUP BY c.meta_column, o.code, c.value_type,'
    || ' CASE WHEN c.join_type IS NOT NULL THEN ''  (joined)'' END ORDER BY 1', 100);
   tab('conditions by column (in case the line above is n/a)',
       'SELECT meta_column, COUNT(*) FROM oppayments.meta_condition GROUP BY meta_column ORDER BY 1', 100);
   num('distinct values compared with NOMINAL_1',
       'SELECT COUNT(DISTINCT value) FROM oppayments.meta_condition WHERE meta_column = ''NOMINAL_1''');
   num('distinct values compared with COUNTERVALUE_NOMINAL',
       'SELECT COUNT(DISTINCT value) FROM oppayments.meta_condition'
    || ' WHERE meta_column = ''COUNTERVALUE_NOMINAL''');
   num('workflows with a condition on an amount',
       'SELECT COUNT(DISTINCT w.ROWID) FROM oppayments.workflow w'
    || ' JOIN oppayments.meta_condition c ON c.meta_rule_id = w.meta_rule_id'
    || ' WHERE c.meta_column IN (''NOMINAL_1'', ''NOMINAL_2'', ''COUNTERVALUE_NOMINAL'')');
   num('payments a 0.5-1.5 factor can push across a NOMINAL_1 limit (about)',
       'SELECT COUNT(*) FROM oppayments.payment p WHERE EXISTS (SELECT 1'
    || ' FROM oppayments.meta_condition c WHERE c.meta_column = ''NOMINAL_1'''
    || ' AND REGEXP_LIKE(TRIM(c.value), ''^[0-9]+'')'
    || ' AND p.nominal_1 >= TO_NUMBER(REGEXP_SUBSTR(TRIM(c.value), ''^[0-9]+'')) / 1.5'
    || ' AND p.nominal_1 < 2 * TO_NUMBER(REGEXP_SUBSTR(TRIM(c.value), ''^[0-9]+'')))');
   num('  the same for countervalue_nominal and its limits (about)',
       'SELECT COUNT(*) FROM oppayments.payment p WHERE EXISTS (SELECT 1'
    || ' FROM oppayments.meta_condition c WHERE c.meta_column = ''COUNTERVALUE_NOMINAL'''
    || ' AND REGEXP_LIKE(TRIM(c.value), ''^[0-9]+'')'
    || ' AND p.countervalue_nominal >= TO_NUMBER(REGEXP_SUBSTR(TRIM(c.value), ''^[0-9]+'')) / 1.5'
    || ' AND p.countervalue_nominal < 2 * TO_NUMBER(REGEXP_SUBSTR(TRIM(c.value), ''^[0-9]+'')))');

   say('');
   say('A6 - Invoices. The legacy scripts give each invoice amount its own random factor.');
   num('invoices', 'SELECT COUNT(*) FROM oppayments.invoice');
   lst('invoice columns (names)',
       'SELECT LOWER(column_name) || '' '' || LOWER(data_type) FROM all_tab_columns'
    || ' WHERE owner = ''OPPAYMENTS'' AND table_name = ''INVOICE'' ORDER BY column_id', 60);
   num('payments with invoices', 'SELECT COUNT(DISTINCT payment_id) FROM oppayments.invoice');
   num('  of these, the invoice amounts add up to nominal_1',
       'SELECT COUNT(*) FROM oppayments.payment p JOIN (SELECT payment_id, SUM(amount) s'
    || ' FROM oppayments.invoice GROUP BY payment_id) i ON i.payment_id = p.payment_id'
    || ' WHERE i.s = p.nominal_1');

   say('');
   say('A7 - Key-value rows that carry an amount (SWIFT 19, 32x, 33x, 34x, 71F/G; keys');
   say('     named Amt, Amount or Sum). The legacy scripts leave them as they are.');
   FOR t IN (SELECT 'PAYMENT_ADDITIONAL_INFO' tn, 'KEY' kc FROM dual
             UNION ALL SELECT 'BULK_PAYMENT_ADDITIONAL_INFO', 'KEY' FROM dual
             UNION ALL SELECT 'CONFIRMATION_EXCHANGE_INFO', 'KEY' FROM dual
             UNION ALL SELECT 'CONFIRMATION_EXCHANGE_DETAILS', 'KEY_SENDER' FROM dual
             UNION ALL SELECT 'CONFIRMATION_EXCHANGE_DETAILS', 'KEY_RECIVER' FROM dual) LOOP
      tab(LOWER(t.tn) || ', by ' || LOWER(t.kc),
          'SELECT ' || t.kc || ', COUNT(*) FROM oppayments.' || t.tn
       || ' WHERE REGEXP_LIKE(' || t.kc || ', ''^(19|3[2-4][A-Z]?|71[FG])$'')'
       || ' OR REGEXP_LIKE(' || t.kc || ', ''amt|amount|sum|montant'', ''i'')'
       || ' GROUP BY ' || t.kc || ' ORDER BY 2 DESC', 40);
   END LOOP;

   say('');
   say('A8 - Where payments come from, and where they stand');
   tab('payments by origin',
       'SELECT TO_CHAR(origin), COUNT(*) FROM oppayments.payment GROUP BY origin ORDER BY 2 DESC', 30);
   tab('payments by status',
       'SELECT NVL(TO_CHAR(s.code), ''id '' || p.payment_status_id), COUNT(*)'
    || ' FROM oppayments.payment p'
    || ' LEFT JOIN oppayments.payment_status s ON s.payment_status_id = p.payment_status_id'
    || ' GROUP BY NVL(TO_CHAR(s.code), ''id '' || p.payment_status_id) ORDER BY 2 DESC', 40);
   tab('payments by status id (in case the line above is n/a)',
       'SELECT ''id '' || payment_status_id, COUNT(*) FROM oppayments.payment'
    || ' GROUP BY payment_status_id ORDER BY 2 DESC', 40);

   say('');
   say('A9 - Tables with a HASHCODE column: their rows, and the rows with a hashcode');
   FOR r IN (SELECT c.table_name
               FROM all_tab_columns c
              WHERE c.owner = 'OPPAYMENTS'
                AND c.column_name = 'HASHCODE'
                AND EXISTS (SELECT 1 FROM all_tables t
                             WHERE t.owner = c.owner AND t.table_name = c.table_name)
              ORDER BY c.table_name) LOOP
      num(LOWER(r.table_name) || ' rows', 'SELECT COUNT(*) FROM oppayments.' || r.table_name);
      num(LOWER(r.table_name) || '   with a hashcode',
          'SELECT COUNT(hashcode) FROM oppayments.' || r.table_name);
   END LOOP;
END;
/

PROMPT
PROMPT ==== B. BIC ===================================================================
PROMPT A BIC is bank(4) country(2) location(2), and a branch(3) when it has 11
PROMPT characters. The legacy scripts map each part through one table, by position
PROMPT and case-sensitively. These figures say what the BIC places really hold. No
PROMPT BIC is printed.

DECLARE
   -- A BIC, ISO 9362: bank, country, location (not 0 or 1 first, not O second),
   -- optional branch.
   c_bic   CONSTANT VARCHAR2(80) := '^[A-Z]{6}[A-Z2-9][A-NP-Z0-9]([A-Z0-9]{3})?$';
   -- The same shape in any case, for the places compared in upper case.
   c_bic_i CONSTANT VARCHAR2(80) := '^[A-Za-z]{6}[A-Za-z0-9]{2}([A-Za-z0-9]{3})?$';
   -- The SWIFT keys that hold a BIC (option A) or a common reference (22C).
   c_keys  CONSTANT VARCHAR2(400) :=
      '''BIC'', ''22C'', ''50A'', ''51A'', ''52A'', ''53A'', ''54A'', ''55A'', ''56A'', ''57A'','
   || ' ''58A'', ''59A'', ''82A'', ''83A'', ''84A'', ''85A'', ''86A'', ''87A'', ''88A''';
   -- The bank codes of every BIC place, as (s = kind of place, b = code).
   v_banks VARCHAR2(32767);
   -- The other columns named after a BIC, found by B2.
   v_others PLS_INTEGER := 0;

   -- Helpers: the same in the three blocks ----------------------------------
   PROCEDURE say(p IN VARCHAR2) IS
   BEGIN
      DBMS_OUTPUT.PUT_LINE(p);
   END;

   FUNCTION fig(p IN NUMBER) RETURN VARCHAR2 IS
   BEGIN
      RETURN LPAD(NVL(TO_CHAR(p, 'FM999,999,999,990'), '-'), 13);
   END;

   FUNCTION na(p_error IN VARCHAR2) RETURN VARCHAR2 IS
   BEGIN
      RETURN ' n/a (' || NVL(REGEXP_SUBSTR(p_error, 'ORA-[0-9]+'), SUBSTR(p_error, 1, 60)) || ')';
   END;

   FUNCTION here(p_owner IN VARCHAR2, p_table IN VARCHAR2, p_column IN VARCHAR2 DEFAULT NULL)
      RETURN BOOLEAN IS
      n PLS_INTEGER;
   BEGIN
      SELECT COUNT(*) INTO n
        FROM all_tab_columns
       WHERE owner = p_owner
         AND table_name = p_table
         AND column_name = NVL(p_column, column_name);
      RETURN n > 0;
   END;

   PROCEDURE num(p_label IN VARCHAR2, p_sql IN VARCHAR2) IS
      n NUMBER;
   BEGIN
      EXECUTE IMMEDIATE p_sql INTO n;
      say('  ' || RPAD(p_label, 70, '.') || fig(n));
   EXCEPTION
      WHEN OTHERS THEN
         say('  ' || RPAD(p_label, 70, '.') || na(SQLERRM));
   END;

   PROCEDURE tab(p_title IN VARCHAR2, p_sql IN VARCHAR2, p_max IN PLS_INTEGER DEFAULT 60) IS
      c SYS_REFCURSOR;
      k VARCHAR2(4000);
      n NUMBER;
      i PLS_INTEGER := 0;
   BEGIN
      say('  ' || p_title);
      OPEN c FOR p_sql;
      LOOP
         FETCH c INTO k, n;
         EXIT WHEN c%NOTFOUND;
         i := i + 1;
         IF i <= p_max THEN
            say('    ' || RPAD(NVL(k, '(empty)'), 64, '.') || fig(n));
         END IF;
      END LOOP;
      CLOSE c;
      IF i = 0 THEN
         say('    (none)');
      ELSIF i > p_max THEN
         say('    ... and ' || (i - p_max) || ' more');
      END IF;
   EXCEPTION
      WHEN OTHERS THEN
         IF c%ISOPEN THEN
            CLOSE c;
         END IF;
         say('   ' || na(SQLERRM));
   END;

   PROCEDURE lst(p_title IN VARCHAR2, p_sql IN VARCHAR2, p_max IN PLS_INTEGER DEFAULT 200) IS
      c SYS_REFCURSOR;
      k VARCHAR2(4000);
      i PLS_INTEGER := 0;
   BEGIN
      say('  ' || p_title);
      OPEN c FOR p_sql;
      LOOP
         FETCH c INTO k;
         EXIT WHEN c%NOTFOUND;
         i := i + 1;
         IF i <= p_max THEN
            say('    ' || k);
         END IF;
      END LOOP;
      CLOSE c;
      IF i = 0 THEN
         say('    (none)');
      ELSIF i > p_max THEN
         say('    ... and ' || (i - p_max) || ' more');
      END IF;
   EXCEPTION
      WHEN OTHERS THEN
         IF c%ISOPEN THEN
            CLOSE c;
         END IF;
         say('   ' || na(SQLERRM));
   END;
   -- End of helpers ----------------------------------------------------------

   PROCEDURE head(p_last IN VARCHAR2) IS
   BEGIN
      say('  ' || RPAD('column', 50) || '    filled  distinct  well-formed  lower  ' || p_last);
   END;

   -- One BIC place: rows filled, distinct values, well-formed for its kind, with a
   -- lower-case letter; for a branch the XXX (head office) values, for a whole BIC
   -- the 11-character ones.
   PROCEDURE part(p_owner IN VARCHAR2, p_table IN VARCHAR2, p_column IN VARCHAR2,
                  p_kind IN VARCHAR2) IS
      v_re   VARCHAR2(100) := CASE p_kind
                                 WHEN 'BANK'     THEN '^[A-Z]{4}$'
                                 WHEN 'COUNTRY'  THEN '^[A-Z]{2}$'
                                 WHEN 'LOCATION' THEN '^[A-Z2-9][A-NP-Z0-9]$'
                                 WHEN 'BRANCH'   THEN '^(XXX|[A-WYZ0-9][A-Z0-9]{2})$'
                                 ELSE c_bic END;
      v_name VARCHAR2(200) := LOWER(CASE WHEN p_owner = 'OP' THEN 'op.' END
                                    || p_table || '.' || p_column);
      v_row  VARCHAR2(400);
   BEGIN
      IF NOT here(p_owner, p_table, p_column) THEN
         say('  ' || RPAD(v_name, 50) || '    not here');
         RETURN;
      END IF;
      EXECUTE IMMEDIATE
            'SELECT LPAD(COUNT(x), 10) || LPAD(COUNT(DISTINCT x), 10)'
         || ' || LPAD(COUNT(CASE WHEN REGEXP_LIKE(x, :re, ''c'') THEN 1 END), 13)'
         || ' || LPAD(COUNT(CASE WHEN REGEXP_LIKE(x, ''[a-z]'', ''c'') THEN 1 END), 7)'
         || ' || LPAD(COUNT(CASE WHEN '
         || CASE p_kind WHEN 'BRANCH' THEN 'x = ''XXX''' WHEN 'BIC' THEN 'LENGTH(x) = 11' ELSE '1 = 0' END
         || ' THEN 1 END), 7)'
         || ' FROM (SELECT TRIM(' || p_column || ') x FROM ' || p_owner || '.' || p_table || ')'
         INTO v_row USING v_re;
      say('  ' || RPAD(v_name, 50) || v_row);
   EXCEPTION
      WHEN OTHERS THEN
         say('  ' || RPAD(v_name, 50) || na(SQLERRM));
   END;

   -- The BIC tags of one key-value table, by key, in five kinds:
   --   exact     the value is a BIC (for 22C a common reference) and nothing else
   --   lower     the same with lower-case letters
   --   acct+BIC  several lines, the last one a BIC (option A with a party line)
   --   /line     starts with '/' and no BIC on its last line
   --   other     anything else
   PROCEDURE tags(p_table IN VARCHAR2, p_key IN VARCHAR2, p_value IN VARCHAR2) IS
      c  SYS_REFCURSOR;
      k  VARCHAR2(200);
      n0 NUMBER;
      n1 NUMBER;
      n2 NUMBER;
      n3 NUMBER;
      n4 NUMBER;
      n5 NUMBER;
      v_keys     PLS_INTEGER := 0;
      v_22c_rows NUMBER := 0;
      v_22c CONSTANT VARCHAR2(80) := '^[A-Z]{4}[A-Z0-9]{2}[0-9]{4}[A-Z]{4}[A-Z0-9]{2}$';
   BEGIN
      IF NOT here('OPPAYMENTS', p_table, p_value) THEN
         say('  ' || LOWER(p_table || '.' || p_value) || ': not here');
         RETURN;
      END IF;
      say('  ' || LOWER(p_table || '.' || p_value) || ', by ' || LOWER(p_key));
      say('    ' || RPAD('key', 8) || LPAD('rows', 11) || LPAD('exact', 10) || LPAD('lower', 8)
          || LPAD('acct+BIC', 10) || LPAD('/line', 8) || LPAD('other', 8));
      OPEN c FOR
            'SELECT k, COUNT(*), COUNT(CASE WHEN cat = 1 THEN 1 END),'
         || ' COUNT(CASE WHEN cat = 2 THEN 1 END), COUNT(CASE WHEN cat = 3 THEN 1 END),'
         || ' COUNT(CASE WHEN cat = 4 THEN 1 END), COUNT(CASE WHEN cat = 5 THEN 1 END)'
         || ' FROM (SELECT k, CASE'
         || ' WHEN k = ''22C'' AND REGEXP_LIKE(v, :p1, ''c'') THEN 1'
         || ' WHEN k <> ''22C'' AND REGEXP_LIKE(v, :p2, ''c'') THEN 1'
         || ' WHEN REGEXP_LIKE(v, :p3, ''c'') THEN 2'
         || ' WHEN INSTR(v, CHR(10)) > 0 AND REGEXP_LIKE(TRIM(REPLACE(REGEXP_SUBSTR(v,'
         || ' ''[^'' || CHR(10) || '']+$''), CHR(13))), :p4, ''c'') THEN 3'
         || ' WHEN v LIKE ''/%'' THEN 4'
         || ' ELSE 5 END cat'
         || ' FROM (SELECT ' || p_key || ' k, TRIM(' || p_value || ') v FROM oppayments.' || p_table
         || ' WHERE ' || p_key || ' IN (' || c_keys || ')))'
         || ' GROUP BY k ORDER BY k'
         USING v_22c, c_bic, c_bic_i, c_bic;
      LOOP
         FETCH c INTO k, n0, n1, n2, n3, n4, n5;
         EXIT WHEN c%NOTFOUND;
         v_keys := v_keys + 1;
         IF k = '22C' THEN
            v_22c_rows := n0;
         END IF;
         say('    ' || RPAD(k, 8) || LPAD(n0, 11) || LPAD(n1, 10) || LPAD(n2, 8) || LPAD(n3, 10)
             || LPAD(n4, 8) || LPAD(n5, 8));
      END LOOP;
      CLOSE c;
      IF v_keys = 0 THEN
         say('    (none)');
      END IF;
      IF v_22c_rows > 0 THEN
         num('    22C values with their two party prefixes in alphabetical order',
             'SELECT COUNT(*) FROM oppayments.' || p_table || ' WHERE ' || p_key || ' = ''22C'''
          || ' AND SUBSTR(TRIM(' || p_value || '), 1, 4) <= SUBSTR(TRIM(' || p_value || '), 11, 4)');
      END IF;
   EXCEPTION
      WHEN OTHERS THEN
         IF c%ISOPEN THEN
            CLOSE c;
         END IF;
         say('   ' || na(SQLERRM));
   END;

   -- Adds one place to v_banks when its table and column are on this instance.
   PROCEDURE bank_place(p_kind IN VARCHAR2, p_owner IN VARCHAR2, p_table IN VARCHAR2,
                        p_column IN VARCHAR2, p_code IN VARCHAR2, p_where IN VARCHAR2) IS
   BEGIN
      IF here(p_owner, p_table, p_column) THEN
         v_banks := v_banks || CASE WHEN v_banks IS NOT NULL THEN ' UNION ALL ' END
                 || 'SELECT ''' || p_kind || ''' s, ' || p_code || ' b FROM '
                 || p_owner || '.' || p_table || ' WHERE ' || p_where;
      END IF;
   END;

   -- ISO 13616: BBAN, then country, then check digits, letters as 10..35, mod 97 = 1.
   FUNCTION iban_ok(p_country IN VARCHAR2, p_key IN VARCHAR2, p_bban IN VARCHAR2) RETURN BOOLEAN IS
      v_s VARCHAR2(200);
      v_m PLS_INTEGER := 0;
      v_c VARCHAR2(1);
   BEGIN
      IF p_country IS NULL OR p_bban IS NULL OR NOT REGEXP_LIKE(p_key, '^[0-9]{2}$') THEN
         RETURN FALSE;
      END IF;
      v_s := UPPER(REPLACE(p_bban, ' ')) || UPPER(p_country) || p_key;
      FOR i IN 1 .. LENGTH(v_s) LOOP
         v_c := SUBSTR(v_s, i, 1);
         IF v_c BETWEEN '0' AND '9' THEN
            v_m := MOD(v_m * 10 + TO_NUMBER(v_c), 97);
         ELSIF v_c BETWEEN 'A' AND 'Z' THEN
            v_m := MOD(v_m * 100 + ASCII(v_c) - 55, 97);
         ELSE
            RETURN FALSE;
         END IF;
      END LOOP;
      RETURN v_m = 1;
   END;

   -- French RIB key: 97 - (89 bank + 15 branch + 3 account) mod 97, letters of the
   -- account number as digits.
   FUNCTION rib_ok(p_bank IN VARCHAR2, p_branch IN VARCHAR2, p_account IN VARCHAR2,
                   p_key IN VARCHAR2) RETURN BOOLEAN IS
      v_account VARCHAR2(11);
   BEGIN
      IF NOT REGEXP_LIKE(p_bank, '^[0-9]{5}$') OR NOT REGEXP_LIKE(p_branch, '^[0-9]{5}$')
         OR NOT REGEXP_LIKE(p_account, '^[0-9A-Z]{11}$') OR NOT REGEXP_LIKE(p_key, '^[0-9]{2}$') THEN
         RETURN FALSE;
      END IF;
      v_account := TRANSLATE(p_account, 'ABCDEFGHIJKLMNOPQRSTUVWXYZ', '12345678912345678923456789');
      RETURN TO_NUMBER(p_key) = 97 - MOD(89 * TO_NUMBER(p_bank) + 15 * TO_NUMBER(p_branch)
                                         + 3 * TO_NUMBER(v_account), 97);
   END;
BEGIN
   say('');
   say('B1 - BIC parts held one per column. well-formed: bank AAAA, country AA, location');
   say('     not 0/1 first and not O second, branch XXX or not X first (ISO 9362)');
   head('XXX');
   FOR t IN (SELECT column_value tn
               FROM TABLE(sys.odcivarchar2list('PAYMENT', 'ADMIN_TEMPLATE', 'PAYMENT_ARCHIVE'))) LOOP
      IF NOT here('OPPAYMENTS', t.tn) THEN
         say('  ' || RPAD(LOWER(t.tn), 50) || '    not here');
         CONTINUE;
      END IF;
      FOR p IN (SELECT column_value px FROM TABLE(sys.odcivarchar2list('BENEF', 'FC', 'IC'))) LOOP
         part('OPPAYMENTS', t.tn, p.px || '_SWIFT_BANK_CODE', 'BANK');
         part('OPPAYMENTS', t.tn, p.px || '_SWIFT_COUNTRY_CODE', 'COUNTRY');
         part('OPPAYMENTS', t.tn, p.px || '_SWIFT_LOCATION_CODE', 'LOCATION');
         part('OPPAYMENTS', t.tn, p.px || '_SWIFT_BRANCH_CODE', 'BRANCH');
      END LOOP;
   END LOOP;
   FOR t IN (SELECT column_value tn FROM TABLE(sys.odcivarchar2list('REF_TIERS', 'REF_BANK_BRANCHE'))) LOOP
      part('OPPAYMENTS', t.tn, 'BANK_CODE', 'BANK');
      part('OPPAYMENTS', t.tn, 'ISO_COUNTRY_CODE', 'COUNTRY');
      part('OPPAYMENTS', t.tn, 'LOCATION_CODE', 'LOCATION');
      part('OPPAYMENTS', t.tn, CASE t.tn WHEN 'REF_BANK_BRANCHE' THEN 'BRANCHE_CODE' ELSE 'BRANCH_CODE' END,
           'BRANCH');
   END LOOP;
   part('OP', 'TIERS', 'BANK_CODE', 'BANK');
   part('OP', 'TIERS', 'ISO_COUNTRY_CODE', 'COUNTRY');
   part('OP', 'TIERS', 'LOCATION_CODE', 'LOCATION');
   part('OP', 'TIERS', 'BRANCH_CODE', 'BRANCH');
   num('op.tiers: bank_code empty, another BIC part filled',
       'SELECT COUNT(*) FROM op.tiers WHERE bank_code IS NULL'
    || ' AND COALESCE(iso_country_code, location_code, branch_code) IS NOT NULL');
   num('payment: benef_swift_bank_code empty, another part filled',
       'SELECT COUNT(*) FROM oppayments.payment WHERE benef_swift_bank_code IS NULL'
    || ' AND COALESCE(benef_swift_country_code, benef_swift_location_code, benef_swift_branch_code)'
    || ' IS NOT NULL');

   say('');
   say('B2 - Columns that hold a whole BIC');
   head('11-char');
   part('OPPAYMENTS', 'BULK_PAYMENT', 'FILE_BIC', 'BIC');
   part('OPPAYMENTS', 'BULK_PAYMENT', 'REST_API_BIC', 'BIC');
   part('OPPAYMENTS', 'BULK_PAYMENT', 'COUNTERPARTY_BIC', 'BIC');
   part('OPPAYMENTS', 'CONFIRMATION_EXCHANGE_AUDIT', 'BANKBIC', 'BIC');
   part('OPPAYMENTS', 'REST_API_CLIENT_MESSAGE', 'SENDER_BIC', 'BIC');
   part('OPPAYMENTS', 'REF_BANK_BRANCHE', 'CODE', 'BIC');
   part('OP', 'SPEC_REGLEMENT', 'CPTY_BANK_BIC', 'BIC');
   part('OP', 'SPEC_AFB320_CSV', 'CPTY_BANK_BIC', 'BIC');
   part('OP', 'SPEC_REGLEMENT_AFB320', 'BIC_BQE_BENEF5', 'BIC');
   say('  other columns named after a BIC or SWIFT, in either schema:');
   FOR r IN (SELECT c.owner, c.table_name, c.column_name
               FROM all_tab_columns c
              WHERE c.owner IN ('OP', 'OPPAYMENTS')
                AND REGEXP_LIKE(c.column_name, '(^|_)BIC(_|$|[0-9])|BIC$|SWIFT')
                AND c.column_name NOT LIKE '%PUBLIC%'
                AND NOT REGEXP_LIKE(c.column_name, '_SWIFT_(BANK|COUNTRY|LOCATION|BRANCH)_CODE$')
                AND c.data_type IN ('VARCHAR2', 'CHAR', 'NVARCHAR2', 'NCHAR')
                AND EXISTS (SELECT 1 FROM all_tables t
                             WHERE t.owner = c.owner AND t.table_name = c.table_name)
                AND (c.owner, c.table_name, c.column_name) NOT IN (
                       ('OPPAYMENTS', 'BULK_PAYMENT', 'FILE_BIC'),
                       ('OPPAYMENTS', 'BULK_PAYMENT', 'REST_API_BIC'),
                       ('OPPAYMENTS', 'BULK_PAYMENT', 'COUNTERPARTY_BIC'),
                       ('OPPAYMENTS', 'CONFIRMATION_EXCHANGE_AUDIT', 'BANKBIC'),
                       ('OPPAYMENTS', 'REST_API_CLIENT_MESSAGE', 'SENDER_BIC'),
                       ('OP', 'SPEC_REGLEMENT', 'CPTY_BANK_BIC'),
                       ('OP', 'SPEC_AFB320_CSV', 'CPTY_BANK_BIC'),
                       ('OP', 'SPEC_REGLEMENT_AFB320', 'BIC_BQE_BENEF5'))
              ORDER BY c.owner, c.table_name, c.column_name) LOOP
      part(r.owner, r.table_name, r.column_name, 'BIC');
      v_others := v_others + 1;
   END LOOP;
   IF v_others = 0 THEN
      say('    (none)');
   END IF;

   say('');
   say('B3 - BIC tags in the key-value tables. exact: the value is a BIC (for 22C a common');
   say('     reference) and nothing else. lower: the same in lower case. acct+BIC: a party');
   say('     line, then the BIC on the last line. /line: starts with / and no BIC on its');
   say('     last line. The legacy scripts cut every 87A, BIC and 82A value at fixed');
   say('     positions, whatever it holds, and no other key.');
   tags('PAYMENT_ADDITIONAL_INFO', 'KEY', 'VALUE');
   tags('BULK_PAYMENT_ADDITIONAL_INFO', 'KEY', 'VALUE');
   tags('CONFIRMATION_EXCHANGE_INFO', 'KEY', 'VALUE');
   tags('CONFIRMATION_EXCHANGE_DETAILS', 'KEY_SENDER', 'VALUE_SENDER');
   tags('CONFIRMATION_EXCHANGE_DETAILS', 'KEY_RECIVER', 'VALUE_RECIVER');

   say('');
   say('B4 - SwiftNet DNs (o=<bic8>,o=swift). The legacy scripts take attribute 1 of');
   say('     transmission_contract_attv only, read its first o=, and match the bank code');
   say('     case-sensitively against the upper-case codes of the BICs.');
   tab('transmission_contract_attv, values holding a DN, by attribute id',
       'SELECT ''attribute '' || transmission_contract_att_id, COUNT(*)'
    || ' FROM oppayments.transmission_contract_attv'
    || ' WHERE REGEXP_LIKE(value, ''o=[^,]+,\s*o=swift'', ''i'')'
    || ' GROUP BY transmission_contract_att_id ORDER BY 1');
   tab('  of these, the BIC part written in lower case',
       'SELECT ''attribute '' || transmission_contract_att_id, COUNT(*)'
    || ' FROM oppayments.transmission_contract_attv'
    || ' WHERE REGEXP_LIKE(value, ''o=[a-z]{6}[a-z0-9]{2}([a-z0-9]{3})?,\s*o=swift'', ''c'')'
    || ' GROUP BY transmission_contract_att_id ORDER BY 1');
   tab('  of these, the BIC part written in upper case',
       'SELECT ''attribute '' || transmission_contract_att_id, COUNT(*)'
    || ' FROM oppayments.transmission_contract_attv'
    || ' WHERE REGEXP_LIKE(value, ''o=[A-Z]{6}[A-Z0-9]{2}([A-Z0-9]{3})?,\s*o=swift'', ''c'')'
    || ' GROUP BY transmission_contract_att_id ORDER BY 1');
   tab('  of these, more than two o= parts',
       'SELECT ''attribute '' || transmission_contract_att_id, COUNT(*)'
    || ' FROM oppayments.transmission_contract_attv'
    || ' WHERE REGEXP_LIKE(value, ''o=[^,]+,\s*o=swift'', ''i'')'
    || ' AND REGEXP_COUNT(value, ''(^|,)\s*o='', 1, ''i'') > 2'
    || ' GROUP BY transmission_contract_att_id ORDER BY 1');
   tab('transmission_bank_param, values holding a DN, by key',
       'SELECT key, COUNT(*) FROM oppayments.transmission_bank_param'
    || ' WHERE REGEXP_LIKE(value, ''o=[^,]+,\s*o=swift'', ''i'') GROUP BY key ORDER BY 1');
   tab('  of these, the BIC part written in lower case',
       'SELECT key, COUNT(*) FROM oppayments.transmission_bank_param'
    || ' WHERE REGEXP_LIKE(value, ''o=[a-z]{6}[a-z0-9]{2}([a-z0-9]{3})?,\s*o=swift'', ''c'')'
    || ' GROUP BY key ORDER BY 1');
   num('admin_parameter values holding a DN',
       'SELECT COUNT(*) FROM oppayments.admin_parameter'
    || ' WHERE REGEXP_LIKE(value, ''o=[^,]+,\s*o=swift'', ''i'')');

   say('');
   say('B5 - One bank in many places: the bank codes (BIC characters 1-4) of the places');
   say('     above, compared in upper case');
   FOR t IN (SELECT column_value tn FROM TABLE(sys.odcivarchar2list('PAYMENT', 'ADMIN_TEMPLATE'))) LOOP
      FOR p IN (SELECT column_value px FROM TABLE(sys.odcivarchar2list('BENEF', 'FC', 'IC'))) LOOP
         bank_place('BIC parts, ' || LOWER(t.tn), 'OPPAYMENTS', t.tn, p.px || '_SWIFT_BANK_CODE',
                    'TRIM(' || p.px || '_swift_bank_code)', p.px || '_swift_bank_code IS NOT NULL');
      END LOOP;
   END LOOP;
   bank_place('BIC parts, ref tables', 'OPPAYMENTS', 'REF_TIERS', 'BANK_CODE',
              'TRIM(bank_code)', 'bank_code IS NOT NULL');
   bank_place('BIC parts, ref tables', 'OPPAYMENTS', 'REF_BANK_BRANCHE', 'BANK_CODE',
              'TRIM(bank_code)', 'bank_code IS NOT NULL');
   bank_place('BIC parts, op.tiers', 'OP', 'TIERS', 'BANK_CODE',
              'TRIM(bank_code)', 'bank_code IS NOT NULL');
   FOR r IN (SELECT 'OPPAYMENTS' ow, 'BULK_PAYMENT' tn, 'FILE_BIC' cn FROM dual
             UNION ALL SELECT 'OPPAYMENTS', 'BULK_PAYMENT', 'REST_API_BIC' FROM dual
             UNION ALL SELECT 'OPPAYMENTS', 'BULK_PAYMENT', 'COUNTERPARTY_BIC' FROM dual
             UNION ALL SELECT 'OPPAYMENTS', 'CONFIRMATION_EXCHANGE_AUDIT', 'BANKBIC' FROM dual
             UNION ALL SELECT 'OPPAYMENTS', 'REST_API_CLIENT_MESSAGE', 'SENDER_BIC' FROM dual
             UNION ALL SELECT 'OP', 'SPEC_REGLEMENT', 'CPTY_BANK_BIC' FROM dual) LOOP
      bank_place('whole BIC columns', r.ow, r.tn, r.cn, 'SUBSTR(TRIM(' || r.cn || '), 1, 4)',
                 'REGEXP_LIKE(TRIM(' || r.cn || '), ''' || c_bic_i || ''')');
   END LOOP;
   FOR r IN (SELECT 'PAYMENT_ADDITIONAL_INFO' tn, 'KEY' kc, 'VALUE' vc FROM dual
             UNION ALL SELECT 'BULK_PAYMENT_ADDITIONAL_INFO', 'KEY', 'VALUE' FROM dual
             UNION ALL SELECT 'CONFIRMATION_EXCHANGE_INFO', 'KEY', 'VALUE' FROM dual
             UNION ALL SELECT 'CONFIRMATION_EXCHANGE_DETAILS', 'KEY_SENDER', 'VALUE_SENDER' FROM dual
             UNION ALL SELECT 'CONFIRMATION_EXCHANGE_DETAILS', 'KEY_RECIVER', 'VALUE_RECIVER' FROM dual) LOOP
      bank_place('SWIFT tags', 'OPPAYMENTS', r.tn, r.vc, 'SUBSTR(TRIM(' || r.vc || '), 1, 4)',
                 r.kc || ' IN (' || c_keys || ') AND ' || r.kc || ' <> ''22C'''
              || ' AND REGEXP_LIKE(TRIM(' || r.vc || '), ''' || c_bic_i || ''')');
   END LOOP;
   bank_place('SwiftNet DNs', 'OPPAYMENTS', 'TRANSMISSION_CONTRACT_ATTV', 'VALUE',
              'REGEXP_SUBSTR(value, ''o=([A-Za-z]{4})[A-Za-z0-9]{4}([A-Za-z0-9]{3})?,\s*o=swift'', 1, 1, ''i'', 1)',
              'REGEXP_LIKE(value, ''o=[A-Za-z]{6}[A-Za-z0-9]{2}([A-Za-z0-9]{3})?,\s*o=swift'', ''i'')');
   bank_place('SwiftNet DNs', 'OPPAYMENTS', 'TRANSMISSION_BANK_PARAM', 'VALUE',
              'REGEXP_SUBSTR(value, ''o=([A-Za-z]{4})[A-Za-z0-9]{4}([A-Za-z0-9]{3})?,\s*o=swift'', 1, 1, ''i'', 1)',
              'REGEXP_LIKE(value, ''o=[A-Za-z]{6}[A-Za-z0-9]{2}([A-Za-z0-9]{3})?,\s*o=swift'', ''i'')');
   IF v_banks IS NULL THEN
      say('  no BIC place on this instance');
   ELSE
      num('distinct bank codes, all places together',
          'SELECT COUNT(DISTINCT UPPER(b)) FROM (' || v_banks || ')');
      tab('distinct bank codes by kind of place',
          'SELECT s, COUNT(DISTINCT UPPER(b)) FROM (' || v_banks || ') GROUP BY s ORDER BY 1');
      num('bank codes found in two or more kinds of place',
          'SELECT COUNT(*) FROM (SELECT UPPER(b) FROM (' || v_banks || ')'
       || ' GROUP BY UPPER(b) HAVING COUNT(DISTINCT s) > 1)');
      num('bank codes in lower case in one place, upper case in another',
          'SELECT COUNT(*) FROM (SELECT UPPER(b) FROM (' || v_banks || ') GROUP BY UPPER(b)'
       || ' HAVING MAX(CASE WHEN b = LOWER(b) THEN 1 ELSE 0 END) = 1'
       || ' AND MAX(CASE WHEN b = UPPER(b) THEN 1 ELSE 0 END) = 1)');
   END IF;

   say('');
   say('B6 - Country codes (the plan keeps them). well-formed: two capital letters');
   head('');
   part('OPPAYMENTS', 'PAYMENT', 'BENEF_ACCOUNT_ISOCOUNTRY', 'COUNTRY');
   part('OPPAYMENTS', 'PAYMENT', 'SUBSIDIARY_ACCOUNT_ISOCOUNTRY', 'COUNTRY');
   part('OPPAYMENTS', 'PAYMENT', 'BENEF_COUNTRY', 'COUNTRY');
   part('OPPAYMENTS', 'PAYMENT', 'BENEF_BANK_COUNTRY', 'COUNTRY');
   part('OPPAYMENTS', 'ADMIN_TEMPLATE', 'BENEF_ACCOUNT_ISOCOUNTRY', 'COUNTRY');
   part('OPPAYMENTS', 'ADMIN_USER', 'COUNTRY', 'COUNTRY');
   part('OPPAYMENTS', 'REF_BANK_ACCOUNT', 'ISO_COUNTRY_CODE', 'COUNTRY');
   num('payment_additional_info CtryOfRes rows',
       'SELECT COUNT(*) FROM oppayments.payment_additional_info WHERE key = ''CtryOfRes''');
   num('  of these, not two capital letters',
       'SELECT COUNT(*) FROM oppayments.payment_additional_info WHERE key = ''CtryOfRes'''
    || ' AND NOT REGEXP_LIKE(TRIM(value), ''^[A-Z]{2}$'', ''c'')');
   num('payments whose BIC country is not their account country',
       'SELECT COUNT(*) FROM oppayments.payment'
    || ' WHERE benef_swift_country_code <> benef_account_isocountry');

   say('');
   say('B7 - Account numbers beside the BICs (for the DERIVE rule): beneficiary BBANs by');
   say('     account country and length, and whether country + key + BBAN form a valid IBAN');
   tab('payment.benef_account_bban by account country / length',
       'SELECT NVL(TRIM(benef_account_isocountry), ''(none)'') || '' / '''
    || ' || LENGTH(TRIM(benef_account_bban)), COUNT(*) FROM oppayments.payment'
    || ' WHERE benef_account_bban IS NOT NULL'
    || ' GROUP BY NVL(TRIM(benef_account_isocountry), ''(none)'') || '' / '''
    || ' || LENGTH(TRIM(benef_account_bban)) ORDER BY 2 DESC', 40);
   num('payment.benef_account_iban filled', 'SELECT COUNT(benef_account_iban) FROM oppayments.payment');
   num('  of these, two digits',
       'SELECT COUNT(*) FROM oppayments.payment'
    || ' WHERE REGEXP_LIKE(TRIM(benef_account_iban), ''^[0-9]{2}$'')');
   DECLARE
      c     SYS_REFCURSOR;
      v_cc  VARCHAR2(40);
      v_key VARCHAR2(40);
      v_bb  VARCHAR2(200);
      v_all PLS_INTEGER := 0;
      v_ok  PLS_INTEGER := 0;
      v_fr  PLS_INTEGER := 0;
      v_rib PLS_INTEGER := 0;
   BEGIN
      OPEN c FOR
            'SELECT cc, k, b FROM (SELECT DISTINCT TRIM(benef_account_isocountry) cc,'
         || ' TRIM(benef_account_iban) k, TRIM(benef_account_bban) b FROM oppayments.payment'
         || ' WHERE benef_account_bban IS NOT NULL AND benef_account_iban IS NOT NULL)'
         || ' WHERE ROWNUM <= 50000';
      LOOP
         FETCH c INTO v_cc, v_key, v_bb;
         EXIT WHEN c%NOTFOUND;
         v_all := v_all + 1;
         IF iban_ok(v_cc, v_key, v_bb) THEN
            v_ok := v_ok + 1;
         END IF;
         IF v_cc = 'FR' AND LENGTH(v_bb) = 23 THEN
            v_fr := v_fr + 1;
            IF rib_ok(SUBSTR(v_bb, 1, 5), SUBSTR(v_bb, 6, 5), SUBSTR(v_bb, 11, 11), SUBSTR(v_bb, 22, 2)) THEN
               v_rib := v_rib + 1;
            END IF;
         END IF;
      END LOOP;
      CLOSE c;
      say('  ' || RPAD('distinct country + key + BBAN checked (up to 50,000)', 70, '.') || fig(v_all));
      say('  ' || RPAD('  of these, a valid IBAN', 70, '.') || fig(v_ok));
      say('  ' || RPAD('  French 23-character BBANs among them', 70, '.') || fig(v_fr));
      say('  ' || RPAD('    of these, a valid RIB key', 70, '.') || fig(v_rib));
   EXCEPTION
      WHEN OTHERS THEN
         IF c%ISOPEN THEN
            CLOSE c;
         END IF;
         say('  IBAN check:' || na(SQLERRM));
   END;
   lst('op.compte_banque columns that hold account numbers (names)',
       'SELECT LOWER(column_name) || '' '' || LOWER(data_type) || ''('' || char_length || '')'''
    || ' FROM all_tab_columns WHERE owner = ''OP'' AND table_name = ''COMPTE_BANQUE'''
    || ' AND REGEXP_LIKE(column_name, ''BBAN|IBAN|NUMERO|CLE|SWIFT|BIC|PAYS|RIB'') ORDER BY column_id');
   tab('op.compte_banque.code_bban by length',
       'SELECT TO_CHAR(LENGTH(TRIM(code_bban))), COUNT(*) FROM op.compte_banque'
    || ' WHERE code_bban IS NOT NULL GROUP BY LENGTH(TRIM(code_bban)) ORDER BY 2 DESC', 20);
   num('op.compte_banque: code_bban empty, an account number part filled',
       'SELECT COUNT(*) FROM op.compte_banque WHERE code_bban IS NULL AND COALESCE(numero_banque,'
    || ' numero_guichet, numero_compte, numero_cle, cle_iban, swift_tag25) IS NOT NULL');
   num('op.compte_banque: code_bban = banque || guichet || compte || cle',
       'SELECT COUNT(*) FROM op.compte_banque'
    || ' WHERE code_bban = numero_banque || numero_guichet || numero_compte || numero_cle');
   DECLARE
      c     SYS_REFCURSOR;
      v_b   VARCHAR2(40);
      v_g   VARCHAR2(40);
      v_c   VARCHAR2(40);
      v_k   VARCHAR2(40);
      v_all PLS_INTEGER := 0;
      v_ok  PLS_INTEGER := 0;
   BEGIN
      OPEN c FOR
            'SELECT TRIM(numero_banque), TRIM(numero_guichet), TRIM(numero_compte), TRIM(numero_cle)'
         || ' FROM op.compte_banque WHERE numero_banque IS NOT NULL AND numero_compte IS NOT NULL';
      LOOP
         FETCH c INTO v_b, v_g, v_c, v_k;
         EXIT WHEN c%NOTFOUND;
         v_all := v_all + 1;
         IF rib_ok(v_b, v_g, v_c, v_k) THEN
            v_ok := v_ok + 1;
         END IF;
      END LOOP;
      CLOSE c;
      say('  ' || RPAD('op.compte_banque rows with a bank and an account number', 70, '.') || fig(v_all));
      say('  ' || RPAD('  of these, a valid French RIB key', 70, '.') || fig(v_ok));
   EXCEPTION
      WHEN OTHERS THEN
         IF c%ISOPEN THEN
            CLOSE c;
         END IF;
         say('  RIB check on op.compte_banque:' || na(SQLERRM));
   END;
END;
/

PROMPT
PROMPT ==== C. FACTS BEHIND THE PLAN'S DECISIONS =====================================

DECLARE
   -- Helpers: the same in the three blocks ----------------------------------
   PROCEDURE say(p IN VARCHAR2) IS
   BEGIN
      DBMS_OUTPUT.PUT_LINE(p);
   END;

   FUNCTION fig(p IN NUMBER) RETURN VARCHAR2 IS
   BEGIN
      RETURN LPAD(NVL(TO_CHAR(p, 'FM999,999,999,990'), '-'), 13);
   END;

   FUNCTION na(p_error IN VARCHAR2) RETURN VARCHAR2 IS
   BEGIN
      RETURN ' n/a (' || NVL(REGEXP_SUBSTR(p_error, 'ORA-[0-9]+'), SUBSTR(p_error, 1, 60)) || ')';
   END;

   FUNCTION here(p_owner IN VARCHAR2, p_table IN VARCHAR2, p_column IN VARCHAR2 DEFAULT NULL)
      RETURN BOOLEAN IS
      n PLS_INTEGER;
   BEGIN
      SELECT COUNT(*) INTO n
        FROM all_tab_columns
       WHERE owner = p_owner
         AND table_name = p_table
         AND column_name = NVL(p_column, column_name);
      RETURN n > 0;
   END;

   PROCEDURE num(p_label IN VARCHAR2, p_sql IN VARCHAR2) IS
      n NUMBER;
   BEGIN
      EXECUTE IMMEDIATE p_sql INTO n;
      say('  ' || RPAD(p_label, 70, '.') || fig(n));
   EXCEPTION
      WHEN OTHERS THEN
         say('  ' || RPAD(p_label, 70, '.') || na(SQLERRM));
   END;

   PROCEDURE lst(p_title IN VARCHAR2, p_sql IN VARCHAR2, p_max IN PLS_INTEGER DEFAULT 200) IS
      c SYS_REFCURSOR;
      k VARCHAR2(4000);
      i PLS_INTEGER := 0;
   BEGIN
      say('  ' || p_title);
      OPEN c FOR p_sql;
      LOOP
         FETCH c INTO k;
         EXIT WHEN c%NOTFOUND;
         i := i + 1;
         IF i <= p_max THEN
            say('    ' || k);
         END IF;
      END LOOP;
      CLOSE c;
      IF i = 0 THEN
         say('    (none)');
      ELSIF i > p_max THEN
         say('    ... and ' || (i - p_max) || ' more');
      END IF;
   EXCEPTION
      WHEN OTHERS THEN
         IF c%ISOPEN THEN
            CLOSE c;
         END IF;
         say('   ' || na(SQLERRM));
   END;
   -- End of helpers ----------------------------------------------------------

   -- One column that names a user: rows filled, distinct values, rows whose value
   -- is an admin_user code, and the values (distinct, then rows) that are not.
   PROCEDURE usr(p_table IN VARCHAR2, p_column IN VARCHAR2) IS
      v_type VARCHAR2(128);
      v_row  VARCHAR2(400);
      v_name VARCHAR2(200) := LOWER(p_table || '.' || p_column);
   BEGIN
      SELECT MAX(data_type) INTO v_type
        FROM all_tab_columns
       WHERE owner = 'OPPAYMENTS' AND table_name = p_table AND column_name = p_column;
      IF v_type IS NULL THEN
         RETURN;
      ELSIF v_type NOT IN ('VARCHAR2', 'CHAR', 'NVARCHAR2', 'NCHAR') THEN
         say('  ' || RPAD(v_name, 46) || '  ' || LOWER(v_type) || ': a numeric key, not a login');
         RETURN;
      END IF;
      EXECUTE IMMEDIATE
            'SELECT LPAD(COUNT(t.x), 11) || LPAD(COUNT(DISTINCT t.x), 10)'
         || ' || LPAD(COUNT(u.code), 11)'
         || ' || LPAD(COUNT(DISTINCT CASE WHEN u.code IS NULL THEN t.x END), 9)'
         || ' || LPAD(COUNT(CASE WHEN u.code IS NULL AND t.x IS NOT NULL THEN 1 END), 11)'
         || ' FROM (SELECT ' || p_column || ' x FROM oppayments.' || p_table || ') t'
         || ' LEFT JOIN (SELECT DISTINCT code FROM oppayments.admin_user) u ON u.code = t.x'
         INTO v_row;
      say('  ' || RPAD(v_name, 46) || v_row);
   EXCEPTION
      WHEN OTHERS THEN
         say('  ' || RPAD(v_name, 46) || na(SQLERRM));
   END;
BEGIN
   say('');
   say('C1 - User references: rows whose value is an admin_user code, and the values that');
   say('     are not one (technical names such as OP or FILE, or users deleted since)');
   num('admin_user rows', 'SELECT COUNT(*) FROM oppayments.admin_user');
   say('  ' || RPAD('column', 46) || '     filled  distinct  user rows   others  other rows');
   usr('PAYMENT', 'USER_ID');
   usr('PAYMENT', 'SIGNER_USER_ID');
   usr('PAYMENT_AUDIT', 'USER_ID');
   usr('PAYMENT_ARCHIVE', 'USER_ID');
   usr('PAYMENT_AUDIT_ARCHIVE', 'USER_ID');
   usr('ADMIN_TEMPLATE', 'USER_ID');
   usr('APPROBATION_GROUP_USERS', 'USER_ID');
   usr('USER_SETTING', 'USER_ID');
   usr('NOTIFICATION_USER', 'USER_ID');
   usr('MANDATORY_SIGNERS', 'USER_CODE');
   usr('LOGGED_USER', 'USER_ID');
   FOR r IN (SELECT c.table_name, c.column_name
               FROM all_tab_columns c
              WHERE c.owner = 'OPPAYMENTS'
                AND c.column_name IN ('USER_CREATION', 'USER_LAST_MODIF')
                AND EXISTS (SELECT 1 FROM all_tables t
                             WHERE t.owner = c.owner AND t.table_name = c.table_name)
              ORDER BY c.table_name, c.column_name) LOOP
      usr(r.table_name, r.column_name);
   END LOOP;
   lst('every other OPPAYMENTS text column named like a user or a login (names)',
       'SELECT LOWER(c.table_name || ''.'' || c.column_name) FROM all_tab_columns c'
    || ' WHERE c.owner = ''OPPAYMENTS'''
    || ' AND REGEXP_LIKE(c.column_name, ''USER|LOGIN|SIGNER|OPERATOR|UTILISATEUR|AUTHOR'')'
    || ' AND c.column_name NOT IN (''USER_CREATION'', ''USER_LAST_MODIF'')'
    || ' AND (c.table_name, c.column_name) NOT IN ((''PAYMENT'', ''USER_ID''),'
    || ' (''PAYMENT'', ''SIGNER_USER_ID''), (''PAYMENT_AUDIT'', ''USER_ID''),'
    || ' (''PAYMENT_ARCHIVE'', ''USER_ID''), (''PAYMENT_AUDIT_ARCHIVE'', ''USER_ID''),'
    || ' (''ADMIN_TEMPLATE'', ''USER_ID''), (''APPROBATION_GROUP_USERS'', ''USER_ID''),'
    || ' (''USER_SETTING'', ''USER_ID''), (''NOTIFICATION_USER'', ''USER_ID''),'
    || ' (''MANDATORY_SIGNERS'', ''USER_CODE''), (''LOGGED_USER'', ''USER_ID''))'
    || ' AND c.data_type IN (''VARCHAR2'', ''CHAR'', ''NVARCHAR2'', ''NCHAR'')'
    || ' AND EXISTS (SELECT 1 FROM all_tables t WHERE t.owner = c.owner AND t.table_name = c.table_name)'
    || ' ORDER BY 1', 120);
   num('payment_audit.user_id values that match a login only by case/blanks',
       'SELECT COUNT(DISTINCT a.user_id) FROM oppayments.payment_audit a'
    || ' WHERE NOT EXISTS (SELECT 1 FROM oppayments.admin_user u WHERE u.code = a.user_id)'
    || ' AND EXISTS (SELECT 1 FROM oppayments.admin_user u'
    || ' WHERE UPPER(TRIM(u.code)) = UPPER(TRIM(a.user_id)))');

   say('');
   say('C2 - OP logins (op.utilisateur.code, kept as they are by OP 0.5.0) against EPF logins');
   num('op.utilisateur rows', 'SELECT COUNT(*) FROM op.utilisateur');
   num('admin_user codes that are also an op.utilisateur code',
       'SELECT COUNT(*) FROM oppayments.admin_user a'
    || ' WHERE EXISTS (SELECT 1 FROM op.utilisateur u WHERE u.code = a.code)');
   num('  the same, ignoring case',
       'SELECT COUNT(*) FROM oppayments.admin_user a'
    || ' WHERE EXISTS (SELECT 1 FROM op.utilisateur u WHERE UPPER(u.code) = UPPER(a.code))');
   num('OP text columns named like a user (where OP may keep logins)',
       'SELECT COUNT(*) FROM all_tab_columns c WHERE c.owner = ''OP'''
    || ' AND REGEXP_LIKE(c.column_name, ''USER|UTILISATEUR|OPERATEUR|LOGIN'')'
    || ' AND c.data_type IN (''VARCHAR2'', ''CHAR'', ''NVARCHAR2'', ''NCHAR'')'
    || ' AND EXISTS (SELECT 1 FROM all_tables t WHERE t.owner = c.owner AND t.table_name = c.table_name)');

   say('');
   say('C3 - OPPAYMENTS triggers (the run disables them; it must enable again only those');
   say('     that were enabled)');
   lst('trigger  on table  status',
       'SELECT trigger_name || ''  on '' || table_name || ''  '' || status FROM all_triggers'
    || ' WHERE owner = ''OPPAYMENTS'' ORDER BY trigger_name');

   say('');
   say('C4 - Perimeters: admin_perimeter.code must stay equal to op.secu_table.groupe and');
   say('     op.secu_autorise.groupe');
   num('admin_perimeter codes', 'SELECT COUNT(DISTINCT code) FROM oppayments.admin_perimeter');
   num('  of these, an op.secu_table group',
       'SELECT COUNT(DISTINCT p.code) FROM oppayments.admin_perimeter p'
    || ' WHERE EXISTS (SELECT 1 FROM op.secu_table s WHERE s.groupe = p.code)');
   num('  of these, an op.secu_autorise group',
       'SELECT COUNT(DISTINCT p.code) FROM oppayments.admin_perimeter p'
    || ' WHERE EXISTS (SELECT 1 FROM op.secu_autorise s WHERE s.groupe = p.code)');
   num('  of these, also a party code (op.tiers.code)',
       'SELECT COUNT(DISTINCT p.code) FROM oppayments.admin_perimeter p'
    || ' WHERE EXISTS (SELECT 1 FROM op.tiers t WHERE t.code = p.code)');
   num('op.secu_table groups that are no admin_perimeter code',
       'SELECT COUNT(DISTINCT s.groupe) FROM op.secu_table s'
    || ' WHERE NOT EXISTS (SELECT 1 FROM oppayments.admin_perimeter p WHERE p.code = s.groupe)');

   say('');
   say('C5 - Unique indexes on text columns of OPPAYMENTS (a fixed marker cannot go into');
   say('     a unique column)');
   lst('index: table(columns)',
       'SELECT i.index_name || '': '' || LOWER(i.table_name) || ''('''
    || ' || LISTAGG(LOWER(ic.column_name), '', '') WITHIN GROUP (ORDER BY ic.column_position) || '')'''
    || ' FROM all_indexes i'
    || ' JOIN all_ind_columns ic ON ic.index_owner = i.owner AND ic.index_name = i.index_name'
    || ' LEFT JOIN all_tab_columns tc ON tc.owner = i.table_owner AND tc.table_name = i.table_name'
    || ' AND tc.column_name = ic.column_name'
    || ' WHERE i.owner = ''OPPAYMENTS'' AND i.uniqueness = ''UNIQUE'''
    || ' GROUP BY i.index_name, i.table_name'
    || ' HAVING MAX(CASE WHEN tc.data_type IN (''VARCHAR2'', ''CHAR'', ''NVARCHAR2'', ''NCHAR'')'
    || ' THEN 1 ELSE 0 END) = 1'
    || ' ORDER BY i.table_name, i.index_name', 150);

   say('');
   say('C6 - Large-object columns (file contents, XML, certificates) and the rows that fill');
   say('     them. not null = cannot be emptied, only replaced by an empty value');
   FOR r IN (SELECT c.owner, c.table_name, c.column_name, c.data_type, c.nullable
               FROM all_tab_columns c
              WHERE c.owner IN ('OPPAYMENTS', 'OP')
                AND c.data_type IN ('CLOB', 'NCLOB', 'BLOB', 'LONG', 'LONG RAW', 'XMLTYPE')
                AND EXISTS (SELECT 1 FROM all_tables t
                             WHERE t.owner = c.owner AND t.table_name = c.table_name)
              ORDER BY c.owner DESC, c.table_name, c.column_name) LOOP
      num(LOWER(CASE WHEN r.owner = 'OP' THEN 'op.' END || r.table_name || '.' || r.column_name)
          || ' ' || LOWER(r.data_type) || CASE WHEN r.nullable = 'N' THEN ' not null' END,
          'SELECT COUNT(*) FROM ' || r.owner || '.' || r.table_name
       || ' WHERE ' || r.column_name || ' IS NOT NULL');
   END LOOP;
END;
/

PROMPT
PROMPT ==== End. Please send the whole output. ========================================
