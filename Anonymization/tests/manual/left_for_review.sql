-- ============================================================================
-- Left for review - read-only, kinds and counts only
-- ============================================================================
--   sqlplus sys@<TNS> as sysdba @tests/manual/left_for_review.sql
--
-- After a run that ended REVIEW REQUIRED, on the same database. A run leaves
-- a value as it is when the value is a party code AND a bank-account code
-- and the data does not say which one is meant there:
--   - in a MIXED column with [group: <col>], when the value's group holds
--     values of both kinds, or no other identifier. (Since 0.5.4, a group
--     whose other values are no client code but two different codes or more
--     holds codes of another kind: the value is kept as it is, as a note, no
--     review item; an earlier version left it for review.)
--   - in a MIXED column without [group:];
--   - in structure.pere, when the parent has no node in its child's tree,
--     and its text is a party node and an account node in the other trees,
--     or neither. (Since 0.5.3, a run gives a parent whose text is a node of
--     one kind only the translation of that kind; an earlier version left it
--     for review too, and a new run on that copy settles it.)
-- For each, this prints what the data around it says, to decide what it is.
-- Every result is a kind, a count, a category, a screen or a structure name:
-- no identifier is printed, so the output can be shared. A group is named
-- only when its key is no identifier.
--
-- Reads op and ANON_META as the last run left them (anon_inventory,
-- code_lookup, node_lookup, identity_plan). Changes nothing.
--
-- The kind of a value, after the run:
--   party    a party's original code or its replacement (E_, P_, T_, X_)
--   account  a bank account's original code or its replacement (CB_)
--   both     a text that is a party AND an account: what is left for review
--   none     no identifier the run knows
--   empty    NULL
--
--   1  the last run, how many texts are both, and what it left for review
--   2  MIXED columns holding a value that is both: what it is on each side,
--      the other values of its group - in its column and in the group's
--      other columns - and what a run of 0.5.4 does with it
--   3  structure.pere: each parent that has no node in its child's tree and
--      is both - what it is on each side, where it is a node, what the
--      child's siblings on the same screen hang under, and what a run of
--      0.5.3 does with it
-- ============================================================================

SET SERVEROUTPUT ON SIZE UNLIMITED FORMAT WRAPPED
SET FEEDBACK OFF
SET VERIFY OFF
SET LINESIZE 200
SET TAB OFF

DECLARE
   TYPE t_cur IS REF CURSOR;
   v_cur     t_cur;
   v_run     NUMBER;
   v_plan    NUMBER;
   v_mode    VARCHAR2(10);
   v_status  VARCHAR2(20);
   v_n       NUMBER;
   v_items   PLS_INTEGER := 0;
   v_k       PLS_INTEGER;
   v_group   VARCHAR2(4000);
   v_others  VARCHAR2(32767);
   v_names   VARCHAR2(4000);
   v_where   VARCHAR2(400);
   v_line    VARCHAR2(4000);
   v_np      NUMBER;
   v_na      NUMBER;

   c_both    CONSTANT VARCHAR2(100) :=
      '(SELECT old_code FROM anon_meta.code_lookup WHERE domain = ''AMBIGUOUS'')';
   c_group   CONSTANT VARCHAR2(60) := '\[group:\s*([A-Za-z0-9_$#]+)\s*\]';

   PROCEDURE say(p IN VARCHAR2) IS BEGIN DBMS_OUTPUT.PUT_LINE(p); END;

   -- The values p_from gives (one column, v), by kind: "party 2, account 1".
   -- p_bind is the value of :b in p_from, if it has one.
   FUNCTION kinds(p_from IN VARCHAR2, p_bind IN VARCHAR2 DEFAULT NULL) RETURN VARCHAR2 IS
      v_sql VARCHAR2(32767);
      v_txt VARCHAR2(4000);
   BEGIN
      v_sql :=
         'SELECT NVL(LISTAGG(kind || '' '' || n, '', '') WITHIN GROUP (ORDER BY ord), ''none at all'')'
      || '  FROM (SELECT kind, ord, COUNT(*) AS n FROM ('
      || '          SELECT CASE WHEN x.v IS NULL THEN ''empty'''
      || '                      WHEN kb.old_code IS NOT NULL THEN ''both'''
      || '                      WHEN kp.old_code IS NOT NULL THEN ''party'''
      || '                      WHEN ka.old_code IS NOT NULL THEN ''account'''
      || '                      ELSE ''none'' END AS kind,'
      || '                 CASE WHEN x.v IS NULL THEN 5'
      || '                      WHEN kb.old_code IS NOT NULL THEN 3'
      || '                      WHEN kp.old_code IS NOT NULL THEN 1'
      || '                      WHEN ka.old_code IS NOT NULL THEN 2'
      || '                      ELSE 4 END AS ord'
      || '            FROM (' || p_from || ') x'
      || '            LEFT JOIN anon_meta.code_lookup kb ON kb.domain = ''AMBIGUOUS'' AND kb.old_code = x.v'
      || '            LEFT JOIN anon_meta.code_lookup kp ON kp.domain = ''VALUE_P'' AND kp.old_code = x.v'
      || '            LEFT JOIN anon_meta.code_lookup ka ON ka.domain = ''VALUE_A'' AND ka.old_code = x.v)'
      || '         GROUP BY kind, ord)';
      IF INSTR(p_from, ':b') > 0 THEN
         EXECUTE IMMEDIATE v_sql INTO v_txt USING p_bind;
      ELSE
         EXECUTE IMMEDIATE v_sql INTO v_txt;
      END IF;
      RETURN v_txt;
   END kinds;

   -- What the texts p_from gives are on each side, from the plan of the last
   -- run that changed the data: "party counterparty, master row and node: 1".
   FUNCTION sides(p_from IN VARCHAR2, p_bind IN VARCHAR2 DEFAULT NULL) RETURN VARCHAR2 IS
      v_sql VARCHAR2(32767);
      v_txt VARCHAR2(4000);
   BEGIN
      v_sql :=
         'SELECT NVL(LISTAGG(side || '': '' || n, ''; '') WITHIN GROUP (ORDER BY side), ''not in the plan'')'
      || '  FROM (SELECT LOWER(p.domain) || '' '' || LOWER(p.category) || '', '''
      || '               || DECODE(p.membership, ''MASTER_ONLY'', ''master row only'','
      || '                         ''BOTH'', ''master row and node'', ''STRUCTURE_ONLY'', ''node only'','
      || '                         ''REFERENCE_ONLY'', ''references only (its master row deleted)'','
      || '                         LOWER(p.membership)) AS side, COUNT(*) AS n'
      || '          FROM (' || p_from || ') x'
      || '          JOIN anon_meta.identity_plan p ON p.run_id = ' || NVL(v_plan, -1) || ' AND p.old_code = x.v'
      || '         GROUP BY p.domain, p.category, p.membership)';
      IF INSTR(p_from, ':b') > 0 THEN
         EXECUTE IMMEDIATE v_sql INTO v_txt USING p_bind;
      ELSE
         EXECUTE IMMEDIATE v_sql INTO v_txt;
      END IF;
      RETURN v_txt;
   END sides;

   -- What a run of 0.5.4 does with the values that are both in one group of
   -- a MIXED column (p_key: the group's key, in column p_g), by the group's
   -- other values in that column - as the engine judges them.
   FUNCTION by_group(p_t IN VARCHAR2, p_c IN VARCHAR2, p_g IN VARCHAR2, p_key IN VARCHAR2) RETURN VARCHAR2 IS
      v_p NUMBER;
      v_a NUMBER;
      v_r NUMBER;
      v_o NUMBER;
      v_any NUMBER;
   BEGIN
      IF p_key IS NULL THEN
         RETURN 'leaves them for review: rows with no group key are never settled';
      END IF;
      EXECUTE IMMEDIATE
         'SELECT COUNT(CASE WHEN d.domain = ''VALUE_P'' THEN 1 END),'
      || '       COUNT(CASE WHEN d.domain = ''VALUE_A'' THEN 1 END),'
      || '       COUNT(CASE WHEN m.old_code IS NULL THEN 1 END),'
      || '       COUNT(CASE WHEN m.old_code IS NULL THEN c.new_code END),'
      || '       COUNT(DISTINCT CASE WHEN m.old_code IS NULL AND REGEXP_LIKE(h.' || p_c || ', ''[[:alnum:]]'')'
      || '                           THEN h.' || p_c || ' END)'
      || '  FROM op.' || p_t || ' h'
      || '  LEFT JOIN anon_meta.code_lookup d'
      || '    ON d.domain IN (''VALUE_P'', ''VALUE_A'') AND d.old_code = h.' || p_c
      || '  LEFT JOIN anon_meta.code_lookup m ON m.domain = ''AMBIGUOUS'' AND m.old_code = h.' || p_c
      || '  LEFT JOIN (SELECT DISTINCT new_code FROM anon_meta.code_map) c ON c.new_code = h.' || p_c
      || ' WHERE h.' || p_c || ' IS NOT NULL AND h.' || p_g || ' = :b'
         INTO v_p, v_a, v_any, v_r, v_o USING p_key;
      RETURN CASE
                WHEN v_p > 0 AND v_a = 0 THEN 'gives them the party''s translation: the group''s other values are parties'
                WHEN v_a > 0 AND v_p = 0 THEN 'gives them the account''s translation: the group''s other values are accounts'
                WHEN v_p > 0 THEN 'leaves them for review: the group''s other values are of both kinds'
                WHEN v_any = 0 THEN 'leaves them for review: the group has no other value'
                WHEN v_r > 0 THEN 'leaves them for review: a value of the group is a replacement of another kind'
                WHEN v_o >= 2 THEN 'keeps them as they are: the group''s other values are ' || v_o
                                || ' different codes and no client code - codes of another kind (a note, no review item)'
                WHEN v_o = 1 THEN 'leaves them for review: the group''s other values are no client code, but one code only'
                ELSE 'leaves them for review: the group''s other values hold no letter or digit'
             END;
   END by_group;

   -- A group's key, if it is no identifier; else what it is.
   FUNCTION key_text(p_key IN VARCHAR2) RETURN VARCHAR2 IS
      v_n NUMBER;
   BEGIN
      IF p_key IS NULL THEN RETURN '(empty)'; END IF;
      SELECT COUNT(*) INTO v_n FROM anon_meta.code_lookup
       WHERE domain IN ('AMBIGUOUS', 'VALUE_P', 'VALUE_A') AND old_code = p_key;
      IF v_n > 0 THEN RETURN '(its key is a client code)'; END IF;
      RETURN SUBSTR(p_key, 1, 40);
   END key_text;

BEGIN
   SELECT MAX(run_id) INTO v_run FROM anon_meta.anon_run;
   IF v_run IS NULL THEN
      say('No run in anon_meta.anon_run: nothing was left for review.');
      RETURN;
   END IF;
   SELECT run_mode, status INTO v_mode, v_status FROM anon_meta.anon_run WHERE run_id = v_run;
   SELECT MAX(run_id) INTO v_plan FROM anon_meta.identity_plan;

   say('');
   say('==== 1. The last run ==========================================================');
   say('  run ' || v_run || ' (' || v_mode || ', ' || v_status || '); its identity plan: run '
       || NVL(TO_CHAR(v_plan), '-'));
   SELECT COUNT(*) INTO v_n FROM anon_meta.code_lookup WHERE domain = 'AMBIGUOUS';
   say('  texts that are a party AND a bank account: ' || TO_CHAR(v_n, 'FM999G999G990'));
   say('  left for review by this run (anon_step_log):');
   v_k := 0;
   FOR s IN (SELECT object_name, rows_affected FROM anon_meta.anon_step_log
              WHERE run_id = v_run AND status = 'REVIEW' ORDER BY object_name) LOOP
      v_k := v_k + 1;
      say('    ' || RPAD(s.object_name || ' ', 64, '.') || ' ' || NVL(TO_CHAR(s.rows_affected), '-'));
   END LOOP;
   IF v_k = 0 THEN say('    nothing'); END IF;

   -- Only the MIXED columns the run left values in: a column of a big table
   -- is read only when it has something to show.
   say('');
   say('==== 2. MIXED columns holding a value that is both ===========================');
   FOR r IN (SELECT LOWER(i.table_name) AS t, LOWER(i.column_name) AS c,
                    LOWER(REGEXP_SUBSTR(i.notes, c_group, 1, 1, 'i', 1)) AS g
               FROM anon_meta.anon_inventory i
              WHERE i.rule = 'CODE' AND i.category = 'MIXED'
                AND EXISTS (SELECT 1 FROM all_tables a
                             WHERE a.owner = 'OP' AND a.table_name = UPPER(i.table_name))
                AND EXISTS (SELECT 1 FROM all_tab_columns a
                             WHERE a.owner = 'OP' AND a.table_name = UPPER(i.table_name)
                               AND a.column_name = UPPER(i.column_name))
                AND EXISTS (SELECT 1 FROM anon_meta.anon_step_log s
                             WHERE s.run_id = v_run AND s.status = 'REVIEW'
                               AND s.object_name LIKE LOWER(i.table_name) || '.' || LOWER(i.column_name) || ' %')
              ORDER BY i.table_name, i.column_name) LOOP
      EXECUTE IMMEDIATE 'SELECT COUNT(*) FROM op.' || r.t || ' WHERE ' || r.c || ' IN ' || c_both
         INTO v_n;
      CONTINUE WHEN v_n = 0;
      v_items := v_items + 1;
      say('');
      say('  ' || r.t || '.' || r.c || CASE WHEN r.g IS NOT NULL THEN ' [group: ' || r.g || ']' END
          || ': ' || v_n || ' value(s) that are both');
      say('    on each side ......... '
          || sides('SELECT ' || r.c || ' AS v FROM op.' || r.t || ' WHERE ' || r.c || ' IN ' || c_both));
      IF r.g IS NULL THEN
         say('    the whole column ..... ' || kinds('SELECT ' || r.c || ' AS v FROM op.' || r.t));
      ELSE
         -- The table's other MIXED columns grouped by the same column.
         v_others := NULL;
         v_names := NULL;
         FOR o IN (SELECT LOWER(i.column_name) AS c
                     FROM anon_meta.anon_inventory i
                    WHERE i.rule = 'CODE' AND i.category = 'MIXED'
                      AND LOWER(i.table_name) = r.t AND LOWER(i.column_name) <> r.c
                      AND LOWER(REGEXP_SUBSTR(i.notes, c_group, 1, 1, 'i', 1)) = r.g
                      AND EXISTS (SELECT 1 FROM all_tab_columns a
                                   WHERE a.owner = 'OP' AND a.table_name = UPPER(i.table_name)
                                     AND a.column_name = UPPER(i.column_name))
                    ORDER BY i.column_name) LOOP
            v_others := v_others || CASE WHEN v_others IS NOT NULL THEN ' UNION ALL ' END
                     || 'SELECT ' || r.g || ' AS grp, ' || o.c || ' AS v FROM op.' || r.t;
            v_names := v_names || CASE WHEN v_names IS NOT NULL THEN ', ' END || o.c;
         END LOOP;

         v_k := 0;
         OPEN v_cur FOR 'SELECT ' || r.g || ', COUNT(*) FROM op.' || r.t
                     || ' WHERE ' || r.c || ' IN ' || c_both || ' GROUP BY ' || r.g || ' ORDER BY 1';
         LOOP
            FETCH v_cur INTO v_group, v_n;
            EXIT WHEN v_cur%NOTFOUND;
            v_k := v_k + 1;
            v_where := CASE WHEN v_group IS NULL THEN r.g || ' IS NULL' ELSE r.g || ' = :b' END;
            IF v_group IS NULL THEN
               EXECUTE IMMEDIATE 'SELECT COUNT(*) FROM op.' || r.t || ' WHERE ' || v_where INTO v_n;
            ELSE
               EXECUTE IMMEDIATE 'SELECT COUNT(*) FROM op.' || r.t || ' WHERE ' || v_where INTO v_n USING v_group;
            END IF;
            say('    group ' || v_k || ' ' || key_text(v_group) || ': ' || v_n || ' row(s)');
            say('      in ' || RPAD(r.c || ' ', 19, '.') || ' '
                || kinds('SELECT ' || r.c || ' AS v FROM op.' || r.t || ' WHERE ' || v_where, v_group));
            IF v_others IS NOT NULL THEN
               say('      in ' || RPAD('its other columns ', 19, '.') || ' '
                   || kinds('SELECT v FROM (' || v_others || ') WHERE '
                            || CASE WHEN v_group IS NULL THEN 'grp IS NULL' ELSE 'grp = :b' END, v_group)
                   || '   (' || v_names || ')');
            END IF;
            say('      ' || RPAD('a run of 0.5.4 ', 22, '.') || ' ' || by_group(r.t, r.c, r.g, v_group));
         END LOOP;
         CLOSE v_cur;
      END IF;
   END LOOP;
   IF v_items = 0 THEN say('  none'); END IF;

   say('');
   say('==== 3. structure.pere: a parent with no node in its child''s tree, both =====');
   v_k := 0;
   FOR ch IN (SELECT t.ROWID AS rid, NVL(t.structure, CHR(1)) AS tree, t.structure AS tree_name,
                     t.ecran, t.pere
                FROM op.structure t
               WHERE t.pere IN (SELECT old_code FROM anon_meta.code_lookup WHERE domain = 'AMBIGUOUS')
                 AND NOT EXISTS (SELECT 1 FROM anon_meta.node_lookup n
                                  WHERE n.tree = NVL(t.structure, CHR(1)) AND n.old_code = t.pere)
                 AND NOT EXISTS (SELECT 1 FROM anon_meta.node_lookup n
                                  WHERE n.tree = NVL(t.structure, CHR(1)) AND n.new_code = t.pere)
               ORDER BY t.structure, t.ecran) LOOP
      v_k := v_k + 1;
      SELECT COUNT(*) INTO v_n FROM anon_meta.node_lookup WHERE tree = ch.tree;
      say('');
      say('  child ' || v_k || ': on screen ' || NVL(ch.ecran, '(none)') || ', in tree '
          || NVL(ch.tree_name, '(none)') || ' (' || v_n || ' node' || CASE WHEN v_n <> 1 THEN 's' END || ')');
      say('    its parent text ...... '
          || sides('SELECT :b AS v FROM dual', ch.pere));

      SELECT NVL(LISTAGG(NVL(NULLIF(tree, CHR(1)), '(none)') || ' (' || LOWER(kind) || ' node)', ', ')
                    WITHIN GROUP (ORDER BY tree), 'no other tree')
        INTO v_line
        FROM anon_meta.node_lookup
       WHERE old_code = ch.pere AND tree <> ch.tree;
      say('    a node of ............ ' || v_line);

      SELECT NVL(LISTAGG(k || ' ' || c, ', ') WITHIN GROUP (ORDER BY k), 'no other child on this screen')
        INTO v_line
        FROM (SELECT CASE WHEN n.kind IS NULL THEN 'no node' ELSE LOWER(n.kind) || ' node' END AS k,
                     COUNT(*) AS c
                FROM op.structure s
                LEFT JOIN anon_meta.node_lookup n
                  ON n.tree = NVL(s.structure, CHR(1)) AND (n.old_code = s.pere OR n.new_code = s.pere)
               WHERE NVL(s.structure, CHR(1)) = ch.tree
                 AND NVL(s.ecran, CHR(1)) = NVL(ch.ecran, CHR(1))
                 AND s.pere IS NOT NULL
                 AND s.ROWID <> ch.rid
               GROUP BY CASE WHEN n.kind IS NULL THEN 'no node' ELSE LOWER(n.kind) || ' node' END);
      say('    its siblings hang on . ' || v_line);

      -- What a run of 0.5.3 or later does with it: the kind of its text's
      -- nodes, read from op.structure (a node renamed by the run is found by
      -- its replacement).
      SELECT COUNT(CASE WHEN x.ecran = 'w_tiers' AND x.code IN (ch.pere, p.new_code) THEN 1 END),
             COUNT(CASE WHEN x.ecran = 'w_compte_banque' AND x.code IN (ch.pere, b.new_code) THEN 1 END)
        INTO v_np, v_na
        FROM op.structure x
        LEFT JOIN anon_meta.code_lookup p ON p.domain = 'PARTY' AND p.old_code = ch.pere
        LEFT JOIN anon_meta.code_lookup b ON b.domain = 'ACCOUNT' AND b.old_code = ch.pere
       WHERE x.ecran IN ('w_tiers', 'w_compte_banque');
      say('    a run of 0.5.3 ....... '
          || CASE WHEN v_np > 0 AND v_na = 0 THEN 'gives it the party''s translation: its text is a party node only'
                  WHEN v_na > 0 AND v_np = 0 THEN 'gives it the account''s translation: its text is an account node only'
                  WHEN v_np > 0 THEN 'leaves it for review: its text is a party node and an account node'
                  ELSE 'leaves it for review: its text is no party node or account node' END);
   END LOOP;
   IF v_k = 0 THEN say('  none'); END IF;
   say('');
END;
/
