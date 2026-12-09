-- ============================================================================
-- EPF: party and account codes with no OP translation - read-only, counts only
-- ============================================================================
--   sqlplus sys@<TNS> as sysdba @tests/manual/epf_untranslated_codes.sql
--
-- When the check "Every party and account code translatable" of an EPF run
-- is not met (or, before EPF 0.9.3, its codes part refused: ORA-20965), on
-- the same database; or before a run, to see what it will do. The codes part
-- gives every party and bank-account code of OPPAYMENTS the replacement OP
-- applied (anon_meta.code_map, id_applied = 'Y'). A value with none is, from
-- 0.9.3, the first that holds (part 2 names each kind with its outcome):
--   - a value with no letter or digit: no code, kept as it is;
--   - a code OP's map or OP's identities hold as it is, or a value over 80
--     bytes: the run stops on it;
--   - one code OP translated in its domain but for case or spaces: it takes
--     that code's translation;
--   - else: a replacement of EPF's own (U_0000001, CU_0000001), the same in
--     every column, kept in anon_meta.epf_code_own.
-- For each column of that part, this prints:
--   1  OP's translations, by category, and EPF's own replacements
--   2  each column: its rows and different values with no OP translation;
--      what each value is to OP, its shape, and the party of its row
--   3  the same values in several columns
--   4  the payments that hold them: by status, by origin, by year
-- Every result is a count, a kind, a length, a status, an origin or a year:
-- no code is printed, so the output can be shared. It changes nothing.
--
-- The columns are those of the codes part (epf/sql/50_install_e2b_codes.sql,
-- load_entries), with the same conditions. A column marked [else: NULL_OUT]
-- does not stop the run: its values with no translation are emptied.
-- ============================================================================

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
   TYPE t_entry IS RECORD (
      tab       VARCHAR2(30),
      col       VARCHAR2(30),
      dom       VARCHAR2(20),
      cond      VARCHAR2(200),
      else_null BOOLEAN,
      party_col VARCHAR2(30));
   TYPE t_entries IS TABLE OF t_entry;
   TYPE t_vals IS TABLE OF VARCHAR2(4000);
   TYPE t_lists IS TABLE OF t_vals INDEX BY PLS_INTEGER;
   TYPE t_seen IS TABLE OF PLS_INTEGER INDEX BY VARCHAR2(4100);

   g        t_entries := t_entries();
   v_lists  t_lists;
   v_seen   t_seen;
   v_plan   NUMBER;
   v_op     NUMBER;
   v_n      NUMBER;
   v_d      NUMBER;
   v_k      PLS_INTEGER;
   v_key    VARCHAR2(4100);
   v_from   VARCHAR2(4000);
   v_line   VARCHAR2(4000);
   v_cols   PLS_INTEGER := 0;
   v_own    BOOLEAN;
   v_stop   VARCHAR2(60);
   v_tr     VARCHAR2(60);
   v_ow     VARCHAR2(60);
   c        SYS_REFCURSOR;
   c_party  CONSTANT VARCHAR2(100) := '''ENTITY'', ''PORTFOLIO'', ''COUNTERPARTY'', ''UNCLASSIFIED_PARTY''';
   c_acct   CONSTANT VARCHAR2(100) := '''BANK_ACCOUNT''';

   PROCEDURE say(p IN VARCHAR2) IS BEGIN DBMS_OUTPUT.PUT_LINE(p); END;

   FUNCTION fig(p IN NUMBER) RETURN VARCHAR2 IS
   BEGIN
      RETURN TO_CHAR(NVL(p, 0), 'FM999,999,999,990');
   END;

   FUNCTION lit(p IN VARCHAR2) RETURN VARCHAR2 IS
   BEGIN
      RETURN '''' || REPLACE(p, '''', '''''') || '''';
   END;

   FUNCTION na(p_error IN VARCHAR2) RETURN VARCHAR2 IS
   BEGIN
      RETURN 'n/a (' || NVL(REGEXP_SUBSTR(p_error, 'ORA-[0-9]+'), SUBSTR(p_error, 1, 60)) || ')';
   END;

   FUNCTION here(p_table IN VARCHAR2, p_column IN VARCHAR2) RETURN BOOLEAN IS
      n PLS_INTEGER;
   BEGIN
      SELECT COUNT(*) INTO n FROM all_tab_columns
       WHERE owner = 'OPPAYMENTS' AND table_name = p_table AND column_name = p_column;
      RETURN n > 0;
   END;

   PROCEDURE add(p_tab IN VARCHAR2, p_col IN VARCHAR2, p_dom IN VARCHAR2, p_cond IN VARCHAR2 DEFAULT '1 = 1',
                 p_else IN BOOLEAN DEFAULT FALSE, p_party IN VARCHAR2 DEFAULT NULL) IS
   BEGIN
      g.EXTEND;
      g(g.COUNT).tab := p_tab;
      g(g.COUNT).col := p_col;
      g(g.COUNT).dom := p_dom;
      g(g.COUNT).cond := p_cond;
      g(g.COUNT).else_null := p_else;
      g(g.COUNT).party_col := p_party;
   END;

   -- The code_map categories of a domain, and of the other one.
   FUNCTION cats(p_dom IN VARCHAR2) RETURN VARCHAR2 IS
   BEGIN
      RETURN CASE p_dom WHEN 'BANK_ACCOUNT' THEN c_acct ELSE c_party END;
   END;
   FUNCTION others(p_dom IN VARCHAR2) RETURN VARCHAR2 IS
   BEGIN
      RETURN CASE p_dom WHEN 'BANK_ACCOUNT' THEN c_party ELSE c_acct END;
   END;

   -- A value of this domain OP translated: an original it replaced, or a
   -- replacement (p_v: the value); from EPF 0.9.3 also a code EPF gave a
   -- replacement of its own, or that replacement.
   FUNCTION known(p_dom IN VARCHAR2, p_v IN VARCHAR2) RETURN VARCHAR2 IS
   BEGIN
      RETURN '(EXISTS (SELECT 1 FROM anon_meta.code_map m WHERE m.id_applied = ''Y'''
          || ' AND m.category IN (' || cats(p_dom) || ') AND m.old_code = ' || p_v || ')'
          || ' OR EXISTS (SELECT 1 FROM anon_meta.code_map m WHERE m.id_applied = ''Y'''
          || ' AND m.category IN (' || cats(p_dom) || ') AND m.new_code = ' || p_v || ')'
          || CASE WHEN v_own THEN
                ' OR EXISTS (SELECT 1 FROM anon_meta.epf_code_own o WHERE o.domain = ''' || p_dom || ''''
             || ' AND (o.src = ' || p_v || ' OR o.dst = ' || p_v || '))' END
          || ')';
   END;

   -- The rows of an entry that hold a value with no OP translation (alias t).
   FUNCTION untranslated(e IN t_entry) RETURN VARCHAR2 IS
   BEGIN
      RETURN 't.' || e.col || ' IS NOT NULL AND (' || e.cond || ') AND NOT ' || known(e.dom, 't.' || e.col);
   END;

   -- A title, then one line per row of p_sql: (text, values, rows).
   PROCEDURE tab3(p_title IN VARCHAR2, p_sql IN VARCHAR2) IS
      k  VARCHAR2(4000);
      n1 NUMBER;
      n2 NUMBER;
   BEGIN
      say('      ' || p_title);
      OPEN c FOR p_sql;
      LOOP
         FETCH c INTO k, n1, n2;
         EXIT WHEN c%NOTFOUND;
         say('        ' || RPAD(k || ' ', 70, '.') || ' ' || LPAD(fig(n1), 9) || ' value(s) '
             || LPAD(fig(n2), 11) || ' row(s)');
      END LOOP;
      CLOSE c;
   EXCEPTION
      WHEN OTHERS THEN
         IF c%ISOPEN THEN CLOSE c; END IF;
         say('        ' || na(SQLERRM));
   END;

   -- A title, then one line per row of p_sql: (text, number).
   PROCEDURE tab2(p_title IN VARCHAR2, p_sql IN VARCHAR2, p_max IN PLS_INTEGER DEFAULT 40) IS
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
            say('    ' || RPAD(NVL(k, '(empty)') || ' ', 50, '.') || ' ' || LPAD(fig(n), 11));
         END IF;
      END LOOP;
      CLOSE c;
      IF i > p_max THEN say('    ... and ' || (i - p_max) || ' more'); END IF;
      IF i = 0 THEN say('    none'); END IF;
   EXCEPTION
      WHEN OTHERS THEN
         IF c%ISOPEN THEN CLOSE c; END IF;
         say('    ' || na(SQLERRM));
   END;

BEGIN
   SELECT COUNT(*) INTO v_k FROM all_tables WHERE owner = 'ANON_META' AND table_name = 'EPF_CODE_OWN';
   v_own := v_k > 0;

   -- The columns of the codes part, as epf/sql/50_install_e2b_codes.sql lists
   -- them, each with the party column of its row where it has one.
   FOR k IN 1 .. 2 LOOP
      DECLARE
         t VARCHAR2(30) := CASE k WHEN 1 THEN 'PAYMENT' ELSE 'ADMIN_TEMPLATE' END;
      BEGIN
         add(t, 'ENTITY_CODE', 'PARTY');
         add(t, 'BENEFICIARY_CODE', 'PARTY');
         add(t, 'BENEF_BANK_CODE', 'PARTY');
         add(t, 'PORTFOLIO_CODE', 'PARTY');
         add(t, 'FINAL_CORRESP_CODE', 'PARTY');
         add(t, 'INTERM_CORRESP_CODE', 'PARTY');
         add(t, 'SUBSIDIARY_CODE', 'PARTY');
         add(t, 'ENTITY_ACCOUNT_CODE', 'BANK_ACCOUNT', p_party => 'ENTITY_CODE');
         add(t, 'BENEF_ACCOUNT_CODE', 'BANK_ACCOUNT', p_party => 'BENEFICIARY_CODE');
         add(t, 'SUBSIDIARY_ACCOUNT_CODE', 'BANK_ACCOUNT', p_party => 'SUBSIDIARY_CODE');
      END;
   END LOOP;
   add('BULK_PAYMENT', 'ENTITY_CODE', 'PARTY');
   add('BULK_PAYMENT', 'PORTFOLIO_CODE', 'PARTY');
   add('BULK_PAYMENT', 'ENTITY_BANK_CODE', 'PARTY');
   add('BULK_PAYMENT', 'ENTITY_ACCOUNT_CODE', 'BANK_ACCOUNT', p_party => 'ENTITY_CODE');
   add('PAYMENT_ARCHIVE', 'ENTITY_CODE', 'PARTY');
   add('PAYMENT_ARCHIVE', 'BENEFICIARY_CODE', 'PARTY');
   add('PAYMENT_ARCHIVE', 'PORTFOLIO_CODE', 'PARTY');
   add('PAYMENT_ARCHIVE', 'ENTITY_ACCOUNT_CODE', 'BANK_ACCOUNT', p_party => 'ENTITY_CODE');
   add('PAYMENT_ARCHIVE', 'BENEF_ACCOUNT_CODE', 'BANK_ACCOUNT', p_party => 'BENEFICIARY_CODE');
   add('BULK_PAYMENT_ADDITIONAL_INFO', 'VALUE', 'PARTY', 't.key IN (''PmtInfUltmtDbtrNm'')', TRUE);
   add('FILE_DISPATCHING', 'BANK', 'PARTY');
   add('FILE_DISPATCHING', 'BANK_ACCOUNT', 'BANK_ACCOUNT', p_party => 'BANK');
   add('SECURED_DATA', 'CODE', 'PARTY', 'LOWER(t.nom_table) IN (''op.epf_entity'')');
   add('SECURED_DATA', 'CODE', 'BANK_ACCOUNT', 'LOWER(t.nom_table) IN (''op.epf_entity_acc_sec'')');
   add('USER_SETTING', 'ENTITY_CODE', 'PARTY');
   add('USER_SETTING', 'BANK_CODE', 'PARTY');
   add('USER_SETTING', 'PORTFOLIO_CODE', 'PARTY');
   add('USER_SETTING', 'ACCOUNT_CODE', 'BANK_ACCOUNT', p_party => 'ENTITY_CODE');
   add('REF_BANK_ACCOUNT', 'CODE', 'BANK_ACCOUNT', '1 = 1', TRUE);
   add('TRANSMISSION_CONTRACT', 'ENTITY_CODE', 'PARTY');
   add('TRANSMISSION_CONTRACT', 'ENTITY_BANK_CODE', 'PARTY');
   add('TRANSMISSION_CONTRACT', 'ENTITY_ACCOUNT_CODE', 'BANK_ACCOUNT', p_party => 'ENTITY_CODE');
   add('TRANSMISSION_BANK_PARAM', 'BANK_CODE', 'PARTY');

   say('');
   say('==== 1. OP''s translations ======================================================');
   SELECT MAX(run_id) INTO v_op FROM anon_meta.anon_run WHERE run_mode = 'EXECUTE' AND status = 'COMPLETED';
   SELECT MAX(run_id) INTO v_plan FROM anon_meta.identity_plan;
   say('  last completed OP run ' || NVL(TO_CHAR(v_op), '-') || '; its identity plan: run '
       || NVL(TO_CHAR(v_plan), '-'));
   tab2('anon_meta.code_map by category (applied / not applied)',
        'SELECT category || CASE WHEN id_applied = ''Y'' THEN '' applied'' ELSE '' not applied'' END, COUNT(*)'
     || '  FROM anon_meta.code_map GROUP BY category, id_applied ORDER BY 1');
   IF v_own THEN
      tab2('anon_meta.epf_code_own by domain: codes OP never had, with a replacement of EPF''s own',
           'SELECT LOWER(domain), COUNT(*) FROM anon_meta.epf_code_own GROUP BY domain ORDER BY 1');
   ELSE
      say('  anon_meta.epf_code_own is not here: no EPF 0.9.3 or later installed (codes OP never had stop the run)');
   END IF;

   say('');
   say('==== 2. Each column: values with no OP translation ==============================');
   FOR i IN 1 .. g.COUNT LOOP
      IF NOT here(g(i).tab, g(i).col) THEN
         CONTINUE;
      END IF;
      v_from := ' FROM oppayments.' || g(i).tab || ' t WHERE ' || untranslated(g(i));
      BEGIN
         EXECUTE IMMEDIATE 'SELECT COUNT(*), COUNT(DISTINCT t.' || g(i).col || ')' || v_from INTO v_n, v_d;
      EXCEPTION
         WHEN OTHERS THEN
            say('  ' || LOWER(g(i).tab || '.' || g(i).col) || ' ' || g(i).dom || ': ' || na(SQLERRM));
            CONTINUE;
      END;
      CONTINUE WHEN v_n = 0;
      v_cols := v_cols + 1;
      say('');
      say('  ' || LOWER(g(i).tab || '.' || g(i).col) || ' (' || LOWER(g(i).dom) || '): '
          || fig(v_n) || ' row(s), ' || fig(v_d) || ' different value(s) with no OP translation'
          || CASE WHEN g(i).else_null THEN ' - [else: NULL_OUT]: the run empties those no other column holds' END);

      -- What each value is to OP, the first that holds, in the order of the codes
      -- part (50, resolve_unknown), with what EPF 0.9.3 does with it. In a column
      -- marked [else: NULL_OUT] it is emptied unless another column holds it.
      v_stop := CASE WHEN g(i).else_null THEN 'emptied' ELSE 'the run stops' END;
      v_tr := CASE WHEN g(i).else_null THEN 'emptied, unless shared' ELSE 'takes its translation' END;
      v_ow := CASE WHEN g(i).else_null THEN 'emptied, unless shared' ELSE 'EPF''s own replacement' END;
      tab3('what OP knows of them: what the run does',
           'SELECT kind, COUNT(*), SUM(n) FROM ('
        || ' SELECT CASE'
        || '   WHEN NOT REGEXP_LIKE(x.v, ''[[:alnum:]]'')'
        || '        THEN ' || lit('00 no letter or digit: ' || CASE WHEN g(i).else_null THEN 'emptied, unless shared'
                                                                ELSE 'no code, kept as it is' END)
        || '   WHEN LENGTHB(x.v) > 80 THEN ' || lit('00 over 80 bytes: ' || v_stop)
        || '   WHEN EXISTS (SELECT 1 FROM anon_meta.code_map m WHERE m.category IN (' || cats(g(i).dom) || ')'
        || '                 AND (m.old_code = x.v OR m.new_code = x.v))'
        || '        THEN ' || lit('01 recorded by OP, its translation not applied: ' || v_stop)
        || '   WHEN EXISTS (SELECT 1 FROM anon_meta.code_map m WHERE m.category IN (' || others(g(i).dom) || ')'
        || '                 AND m.old_code = x.v) THEN ' || lit('02 an original of the other domain: ' || v_stop)
        || '   WHEN EXISTS (SELECT 1 FROM anon_meta.code_map m WHERE m.category IN (' || others(g(i).dom) || ')'
        || '                 AND m.new_code = x.v) THEN ' || lit('03 a replacement of the other domain: ' || v_stop)
        || '   WHEN EXISTS (SELECT 1 FROM anon_meta.code_map m'
        || '                 WHERE m.category NOT IN (' || c_party || ', ' || c_acct || ')'
        || '                   AND (m.old_code = x.v OR m.new_code = x.v))'
        || '        THEN ' || lit('04 a bank identifier OP recorded: ' || v_stop)
        || '   WHEN EXISTS (SELECT 1 FROM anon_meta.identity_inventory p'
        || '                 WHERE p.old_code = x.v) THEN ' || lit('05 an identity of OP with no translation: ' || v_stop)
        || '   WHEN (SELECT COUNT(DISTINCT m.new_code) FROM anon_meta.code_map m'
        || '          WHERE m.id_applied = ''Y'' AND m.category IN (' || cats(g(i).dom) || ')'
        || '            AND UPPER(TRIM(m.old_code)) = UPPER(TRIM(x.v))) = 1'
        || '        THEN ' || lit('06 one OP code but for case or spaces: ' || v_tr)
        || '   WHEN EXISTS (SELECT 1 FROM anon_meta.code_map m'
        || '          WHERE m.id_applied = ''Y'' AND m.category IN (' || cats(g(i).dom) || ')'
        || '            AND UPPER(TRIM(m.old_code)) = UPPER(TRIM(x.v)))'
        || '        THEN ' || lit('07 several OP codes but for case or spaces: ' || v_ow)
        || '   WHEN EXISTS (SELECT 1 FROM op.' || CASE g(i).dom WHEN 'BANK_ACCOUNT' THEN 'compte_banque' ELSE 'tiers' END
        || '                 o WHERE o.code = x.v) THEN ' || lit('08 still a code of OP''s master table: ' || v_ow)
        || '   WHEN EXISTS (SELECT 1 FROM op.structure s WHERE s.code = x.v)'
        || '        THEN ' || lit('09 a node of OP''s structure: ' || v_ow)
        || '   WHEN REGEXP_LIKE(x.v, ''^(CB|E|P|T|X|CU|U)_'')'
        || '        THEN ' || lit('10 named like a replacement, none of OP''s: ' || v_ow)
        || '   ELSE ' || lit('11 nowhere in OP: ' || v_ow) || ' END AS kind, x.n'
        || '   FROM (SELECT t.' || g(i).col || ' AS v, COUNT(*) AS n' || v_from || ' GROUP BY t.' || g(i).col || ') x)'
        || ' GROUP BY kind ORDER BY kind');

      tab3('their shape',
           'SELECT shape, COUNT(*), SUM(n) FROM ('
        || ' SELECT CASE'
        || '   WHEN REGEXP_LIKE(x.v, ''^[A-Z]{2}[0-9]{2}[A-Z0-9]{10,30}$'') THEN ''like an IBAN'''
        || '   WHEN REGEXP_LIKE(x.v, ''^[0-9]+$'') THEN ''digits only'''
        || '   WHEN REGEXP_LIKE(x.v, ''^[[:space:]]|[[:space:]]$'') THEN ''a space before or after'''
        || '   WHEN REGEXP_LIKE(x.v, ''[[:space:]]'') THEN ''a space inside'''
        || '   WHEN REGEXP_LIKE(x.v, ''[a-z]'') THEN ''lower-case letters'''
        || '   WHEN REGEXP_LIKE(x.v, ''[^A-Z0-9_./-]'') THEN ''other signs'''
        || '   ELSE ''capitals, digits, _ . / -'' END'
        || '   || '', '' || CASE WHEN LENGTH(x.v) <= 8 THEN ''1-8'' WHEN LENGTH(x.v) <= 12 THEN ''9-12'''
        || '                    WHEN LENGTH(x.v) <= 20 THEN ''13-20'' ELSE ''21+'' END || '' characters'' AS shape, x.n'
        || '   FROM (SELECT t.' || g(i).col || ' AS v, COUNT(*) AS n' || v_from || ' GROUP BY t.' || g(i).col || ') x)'
        || ' GROUP BY shape ORDER BY shape');

      IF g(i).party_col IS NOT NULL AND here(g(i).tab, g(i).party_col) THEN
         tab3('the party of their row (' || LOWER(g(i).party_col) || ')',
              'SELECT kind, COUNT(DISTINCT v), COUNT(*) FROM ('
           || ' SELECT CASE WHEN t.' || g(i).party_col || ' IS NULL THEN ''empty'''
           || '             WHEN ' || known('PARTY', 't.' || g(i).party_col) || ' THEN ''a party OP translated'''
           || '             ELSE ''no OP translation either'' END AS kind, t.' || g(i).col || ' AS v'
           || v_from || ')'
           || ' GROUP BY kind ORDER BY 1');
      END IF;

      -- Kept for part 3.
      EXECUTE IMMEDIATE 'SELECT DISTINCT t.' || g(i).col || v_from BULK COLLECT INTO v_lists(i);
      FOR j IN 1 .. v_lists(i).COUNT LOOP
         v_key := g(i).dom || '|' || v_lists(i)(j);
         v_seen(v_key) := CASE WHEN v_seen.EXISTS(v_key) THEN v_seen(v_key) + 1 ELSE 1 END;
      END LOOP;
   END LOOP;
   IF v_cols = 0 THEN
      say('  none: every party and account code has a translation (OP''s, or from EPF 0.9.3 one of EPF''s own)');
   END IF;

   IF v_cols > 0 THEN
      say('');
      say('==== 3. The same values in several columns =====================================');
      FOR d IN 1 .. 2 LOOP
         DECLARE
            v_dom VARCHAR2(20) := CASE d WHEN 1 THEN 'BANK_ACCOUNT' ELSE 'PARTY' END;
            v_all PLS_INTEGER := 0;
            v_one PLS_INTEGER := 0;
            v_two PLS_INTEGER := 0;
            v_more PLS_INTEGER := 0;
         BEGIN
            v_key := v_seen.FIRST;
            WHILE v_key IS NOT NULL LOOP
               IF v_key LIKE v_dom || '|%' THEN
                  v_all := v_all + 1;
                  IF v_seen(v_key) = 1 THEN v_one := v_one + 1;
                  ELSIF v_seen(v_key) = 2 THEN v_two := v_two + 1;
                  ELSE v_more := v_more + 1; END IF;
               END IF;
               v_key := v_seen.NEXT(v_key);
            END LOOP;
            IF v_all > 0 THEN
               say('  ' || LOWER(v_dom) || ': ' || fig(v_all) || ' different value(s) in all; in one column '
                   || fig(v_one) || ', in two ' || fig(v_two) || ', in three or more ' || fig(v_more));
            END IF;
         END;
      END LOOP;
      FOR i IN 1 .. g.COUNT LOOP
         IF v_lists.EXISTS(i) THEN
            v_k := 0;
            FOR j IN 1 .. v_lists(i).COUNT LOOP
               IF v_seen(g(i).dom || '|' || v_lists(i)(j)) > 1 THEN v_k := v_k + 1; END IF;
            END LOOP;
            say('    ' || RPAD(LOWER(g(i).tab || '.' || g(i).col) || ' ', 50, '.') || ' '
                || LPAD(fig(v_k), 7) || ' of ' || fig(v_lists(i).COUNT) || ' also in another column');
         END IF;
      END LOOP;

      say('');
      say('==== 4. The payments that hold them =============================================');
      v_from := NULL;
      FOR i IN 1 .. g.COUNT LOOP
         IF g(i).tab = 'PAYMENT' AND v_lists.EXISTS(i) THEN
            v_from := v_from || CASE WHEN v_from IS NOT NULL THEN ' OR ' END || '(' || untranslated(g(i)) || ')';
         END IF;
      END LOOP;
      IF v_from IS NULL THEN
         say('  none in payment');
      ELSE
         EXECUTE IMMEDIATE 'SELECT COUNT(*) FROM oppayments.payment t WHERE ' || v_from INTO v_n;
         EXECUTE IMMEDIATE 'SELECT COUNT(*) FROM oppayments.payment' INTO v_d;
         say('  ' || fig(v_n) || ' of ' || fig(v_d) || ' payments hold one');
         tab2('by status',
              'SELECT NVL(TO_CHAR(s.code), ''id '' || t.payment_status_id), COUNT(*) FROM oppayments.payment t'
           || ' LEFT JOIN oppayments.payment_status s ON s.payment_status_id = t.payment_status_id'
           || ' WHERE ' || v_from
           || ' GROUP BY NVL(TO_CHAR(s.code), ''id '' || t.payment_status_id) ORDER BY 2 DESC');
         tab2('by origin',
              'SELECT TO_CHAR(t.origin), COUNT(*) FROM oppayments.payment t WHERE ' || v_from
           || ' GROUP BY t.origin ORDER BY 2 DESC');
         -- Each date column of PAYMENT: the years of those payments, and of all.
         FOR dc IN (SELECT column_name FROM all_tab_columns
                     WHERE owner = 'OPPAYMENTS' AND table_name = 'PAYMENT'
                       AND (data_type = 'DATE' OR data_type LIKE 'TIMESTAMP%')
                     ORDER BY column_id) LOOP
            BEGIN
               v_line := NULL;
               OPEN c FOR 'SELECT TO_CHAR(t.' || dc.column_name || ', ''YYYY''), COUNT(*) FROM oppayments.payment t'
                       || ' WHERE (' || v_from || ') AND t.' || dc.column_name || ' IS NOT NULL'
                       || ' GROUP BY TO_CHAR(t.' || dc.column_name || ', ''YYYY'') ORDER BY 1';
               LOOP
                  DECLARE
                     y VARCHAR2(4);
                     n NUMBER;
                  BEGIN
                     FETCH c INTO y, n;
                     EXIT WHEN c%NOTFOUND;
                     v_line := v_line || CASE WHEN v_line IS NOT NULL THEN ', ' END || y || ' ' || fig(n);
                  END;
               END LOOP;
               CLOSE c;
               EXECUTE IMMEDIATE 'SELECT MIN(TO_CHAR(' || dc.column_name || ', ''YYYY'')) || ''-'''
                              || ' || MAX(TO_CHAR(' || dc.column_name || ', ''YYYY'')) FROM oppayments.payment'
                  INTO v_key;
               say('  ' || RPAD(LOWER(dc.column_name) || ' ', 30, '.') || ' ' || NVL(v_line, 'empty')
                   || '   (all payments: ' || NVL(NULLIF(v_key, '-'), 'empty') || ')');
            EXCEPTION
               WHEN OTHERS THEN
                  IF c%ISOPEN THEN CLOSE c; END IF;
                  say('  ' || LOWER(dc.column_name) || ': ' || na(SQLERRM));
            END;
         END LOOP;
      END IF;
   END IF;
   say('');
END;
/
