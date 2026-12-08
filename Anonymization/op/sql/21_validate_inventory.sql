-- ============================================================================
-- 21 - Validate the loaded inventory
-- ============================================================================
-- Runs after the generated INSERT file. Confirms something was loaded, that
-- every row pairs a rule with a category the engine actually enforces, and
-- records the breakdown in the run log so the log says exactly what scope was
-- used.
--
-- Takes no parameters.
--
-- ----------------------------------------------------------------------------
-- WHICH CATEGORY A RULE MAY USE
--
--   CODE         PARTY         party identifiers only - E_, P_, T_, X_
--                BANK_ACCOUNT  bank-account identifiers only - CB_
--                MIXED         reviewed columns that hold either; a value
--                              that is both a party and an account is left
--                              alone and reported for review
--                NODE_ROLE     structure.code and structure.pere only: the
--                              domain comes from each row's node role
--                BIC           a whole bank identifier code (SWIFT BIC, 8 or
--                              11 characters); a value that is no BIC is
--                              masked as it is, keeping its length and the
--                              kind of each character
--                BIC_BANK, BIC_LOCATION, BIC_BRANCH
--                              one part of a BIC in a column of its own
--                              (tiers.bank_code, location_code, branch_code).
--                              The country part is kept and has no category.
--                A BIC is never a party or an account: its replacement is
--                recorded in anon_meta.component_map, the same one in every
--                table, and a BIC is always masked - there is no switch.
--                The country part of a BIC is kept and has no category
--                (BIC_COUNTRY is refused with that explanation).
--   DESCRIPTION  PARTY, BANK_ACCOUNT, NODE_ROLE (structure only), or one party
--   SELF_CODE    category - ENTITY, PORTFOLIO, COUNTERPARTY, UNCLASSIFIED_PARTY
--   NULL_OUT     NONE
--
-- ANY is refused. It would mean "whichever domain matches this text" - and a
-- party reference could then receive a bank account's replacement. Each
-- column says which domain it holds.
--
-- ENTITY, PORTFOLIO, COUNTERPARTY and UNCLASSIFIED_PARTY are refused on CODE.
-- A single-category lookup would leave an unclassified (X_) party untouched in
-- a column that holds parties.
--
-- A few contracts are fixed, because the identity model depends on them:
--   tiers.code is PARTY, compte_banque.code is BANK_ACCOUNT, structure.code
--   and structure.pere are NODE_ROLE; tiers labels and attributes belong to
--   parties and compte_banque ones to accounts.
--
-- ----------------------------------------------------------------------------
-- COLUMN OPTIONS - the [bracketed] words of the notes field
--
--   [no-harvest]     CODE,PARTY or CODE,BANK_ACCOUNT. Without it, a value of
--                    the column that is no identity of its domain is the code
--                    of a master row deleted in the past, and is captured as
--                    one (a party X_ MISSING_MASTER, an account CB_). With it,
--                    such a value is something else - a BBAN, an IBAN, a
--                    condition code - and stays as it is. A value of such a
--                    column that equals an original of the OTHER domain (a
--                    condition named after a bank account) stays too: the
--                    verification counts it as information, not as a failure.
--   [only-where: <col> in <table>.<col> where <col> = <value>]
--                    CODE. The column holds identifiers only on the rows whose
--                    <col> names a <table> row with that value; the other rows
--                    are left out of the renaming, the harvest and the checks.
--   [only-if: <col> in (<v>, <v>, ...)]   or   [only-if: <col> not in (...)]
--                    CODE (not structure) and NULL_OUT. The rule applies only
--                    to the rows of this table whose <col> is, or is not, one
--                    of the values (compared without regard to case). The
--                    other rows are left out of the renaming, the harvest, the
--                    emptying and the checks. With [only-where: ...] a row
--                    must satisfy both. A column that carries several rows of
--                    the inventory - a party row and an account row, or a CODE
--                    row and a NULL_OUT row - needs one of these on each.
--   [pipe: PARTY] or [pipe: BANK_ACCOUNT]
--                    CODE,PARTY and CODE,BANK_ACCOUNT. A value may be two
--                    codes joined by | (an account and its entity): the part
--                    before takes the column's own domain, the part after the
--                    one named here.
--   [group: <col>]   CODE,MIXED. Rows with the same <col> hold one kind of
--                    code: a value that is a party AND an account takes the
--                    kind of the group's other values. Without one, or when
--                    the group holds both kinds, it is left for review.
--   No-screen STRUCTURE rows are configuration. The retired [folders: ...]
--   option must not re-enable masking on them.
--
-- They are parsed here into anon_inventory (harvest, row_scope, group_by,
-- pipe_domain, folder_trees), where the engine and the verifier read them. An
-- option that is misspelt or on the wrong kind of column stops the run here.
-- ============================================================================

SET SERVEROUTPUT ON SIZE UNLIMITED FORMAT WRAPPED
SET FEEDBACK OFF
SET VERIFY OFF
SET ECHO OFF

DECLARE
   v_total   PLS_INTEGER;
   v_base    PLS_INTEGER;
   v_custom  PLS_INTEGER;
   v_bad     PLS_INTEGER := 0;

   PROCEDURE bad(p_table IN VARCHAR2, p_column IN VARCHAR2, p_rule IN VARCHAR2,
                 p_category IN VARCHAR2, p_source IN VARCHAR2, p_why IN VARCHAR2) IS
   BEGIN
      v_bad := v_bad + 1;
      DBMS_OUTPUT.PUT_LINE('  INVALID  ' || LOWER(p_table) || '.' || LOWER(p_column) || ','
                        || p_rule || ',' || p_category || '  (' || LOWER(p_source) || ')');
      DBMS_OUTPUT.PUT_LINE('           ' || p_why);
   END bad;
BEGIN
   SELECT COUNT(*) INTO v_total FROM anon_meta.anon_inventory;

   IF v_total = 0 THEN
      RAISE_APPLICATION_ERROR(-20020,
         'The inventory is empty. config/inventory_op.csv was not found, or every line in it '
      || 'was a comment. There is nothing to anonymize - stopping before any changes are made.');
   END IF;

   SELECT COUNT(*) INTO v_base   FROM anon_meta.anon_inventory WHERE source = 'BASE';
   SELECT COUNT(*) INTO v_custom FROM anon_meta.anon_inventory WHERE source = 'CUSTOM';

   DBMS_OUTPUT.PUT_LINE('  loaded ............ ' || v_total || ' items');
   DBMS_OUTPUT.PUT_LINE('    shipped ......... ' || v_base);
   DBMS_OUTPUT.PUT_LINE('    site-specific ... ' || v_custom);

   -- A rule paired with a category it cannot apply would silently do nothing,
   -- or - worse - something other than what the row says. Catch every one
   -- here, rather than at run time.
   FOR r IN (SELECT table_name, column_name, rule, category, source
               FROM anon_meta.anon_inventory
              ORDER BY seq) LOOP

      IF r.rule = 'DERIVE' AND (NVL(op.anon_engine.bank_group(r.table_name,r.column_name),'OTHER') <> 'MASTER'
             OR r.column_name = 'SWIFT_TAG25' OR r.category <> 'BANK_ACCOUNT') THEN
         bad(r.table_name,r.column_name,r.rule,r.category,r.source,'DERIVE,BANK_ACCOUNT is for the six master BBAN/RIB/check-digit columns only.');
      ELSIF op.anon_engine.bank_group(r.table_name,r.column_name) IS NOT NULL
         AND ((r.table_name = 'COMPTE_BANQUE' AND r.column_name <> 'SWIFT_TAG25' AND r.rule <> 'DERIVE')
           OR ((r.table_name <> 'COMPTE_BANQUE' OR r.column_name = 'SWIFT_TAG25') AND r.rule <> 'NULL_OUT')) THEN
         bad(r.table_name,r.column_name,r.rule,r.category,r.source,'Use the bank-identifier switch, not a generic code or attribute rule.');
      ELSIF r.table_name = 'STRUCTURE' AND r.column_name = 'DESCRIPTION'
         AND NOT (r.rule = 'DESCRIPTION' AND r.category = 'NODE_ROLE') THEN
         bad(r.table_name,r.column_name,r.rule,r.category,r.source,'structure.description must preserve no-screen configuration rows.');
      ELSIF r.category = 'ANY' THEN
         bad(r.table_name, r.column_name, r.rule, r.category, r.source,
             'ANY is not accepted: name the domain the column holds - PARTY, '
          || 'BANK_ACCOUNT, or MIXED once reviewed (CODE); PARTY or a party category '
          || '(DESCRIPTION, SELF_CODE).');

      ELSIF r.rule = 'NULL_OUT' AND r.category <> 'NONE' THEN
         bad(r.table_name, r.column_name, r.rule, r.category, r.source,
             'NULL_OUT requires category NONE - free text is never category-dependent.');

      ELSIF r.rule <> 'NULL_OUT' AND r.category = 'NONE' THEN
         bad(r.table_name, r.column_name, r.rule, r.category, r.source,
             r.rule || ' needs a domain; NONE is for NULL_OUT only.');

      ELSIF r.category = 'BIC_COUNTRY' THEN
         -- Accepted by the table so that this message can say why; never applied.
         bad(r.table_name, r.column_name, r.rule, r.category, r.source,
             'The country of a BIC is kept (it names no bank once the bank and the location are replaced, '
          || 'and it stays in agreement with the account country): it has no category. '
          || 'Leave the column out of the inventory.');

      ELSIF r.rule = 'CODE'
            AND r.category NOT IN ('PARTY', 'BANK_ACCOUNT', 'MIXED', 'NODE_ROLE', 'BIC', 'BIC_BANK',
                                   'BIC_LOCATION', 'BIC_BRANCH') THEN
         bad(r.table_name, r.column_name, r.rule, r.category, r.source,
             'a CODE column takes PARTY, BANK_ACCOUNT, MIXED, or BIC, BIC_BANK, BIC_LOCATION, BIC_BRANCH '
          || 'for a bank identifier code. A single party category '
          || 'would leave an unclassified (X_) party in this column untouched - use PARTY.');

      ELSIF r.category IN ('BIC', 'BIC_BANK', 'BIC_LOCATION', 'BIC_BRANCH') AND r.rule <> 'CODE' THEN
         bad(r.table_name, r.column_name, r.rule, r.category, r.source,
             r.category || ' is for CODE rows only.');

      ELSIF r.category = 'NODE_ROLE'
            AND NOT (r.table_name = 'STRUCTURE'
                     AND (   (r.rule = 'CODE' AND r.column_name IN ('CODE', 'PERE'))
                          OR  r.rule IN ('DESCRIPTION', 'SELF_CODE'))) THEN
         bad(r.table_name, r.column_name, r.rule, r.category, r.source,
             'NODE_ROLE is the structure handler: structure.code and structure.pere (CODE), '
          || 'and structure labels and attributes.');

      ELSIF r.table_name = 'STRUCTURE' AND r.column_name IN ('CODE', 'PERE')
            AND NOT (r.rule = 'CODE' AND r.category = 'NODE_ROLE') THEN
         bad(r.table_name, r.column_name, r.rule, r.category, r.source,
             'structure holds party AND account nodes: its code and pere must be CODE,NODE_ROLE '
          || 'so each row takes the translation of its own role.');

      ELSIF r.table_name = 'TIERS' AND r.column_name = 'CODE'
            AND NOT (r.rule = 'CODE' AND r.category = 'PARTY') THEN
         bad(r.table_name, r.column_name, r.rule, r.category, r.source,
             'tiers.code is the party master: it must be CODE,PARTY.');

      ELSIF r.table_name = 'COMPTE_BANQUE' AND r.column_name = 'CODE'
            AND NOT (r.rule = 'CODE' AND r.category = 'BANK_ACCOUNT') THEN
         bad(r.table_name, r.column_name, r.rule, r.category, r.source,
             'compte_banque.code is the account master: it must be CODE,BANK_ACCOUNT.');

      ELSIF r.rule IN ('DESCRIPTION', 'SELF_CODE') AND r.table_name = 'TIERS'
            AND r.category NOT IN ('PARTY', 'ENTITY', 'PORTFOLIO', 'COUNTERPARTY',
                                   'UNCLASSIFIED_PARTY') THEN
         bad(r.table_name, r.column_name, r.rule, r.category, r.source,
             'a tiers row is owned by a party: use PARTY or one party category.');

      ELSIF r.rule IN ('DESCRIPTION', 'SELF_CODE') AND r.table_name = 'COMPTE_BANQUE'
            AND r.category <> 'BANK_ACCOUNT' THEN
         bad(r.table_name, r.column_name, r.rule, r.category, r.source,
             'a compte_banque row is owned by a bank account: use BANK_ACCOUNT.');

      ELSIF r.rule IN ('DESCRIPTION', 'SELF_CODE') AND r.category = 'MIXED' THEN
         bad(r.table_name, r.column_name, r.rule, r.category, r.source,
             'MIXED is for CODE columns; a label or attribute has one owner.');
      END IF;
   END LOOP;

   -- The column options. Every CODE,PARTY and CODE,BANK_ACCOUNT column is
   -- harvested unless its notes say [no-harvest].
   UPDATE anon_meta.anon_inventory
      SET harvest      = CASE WHEN rule = 'CODE' AND category IN ('PARTY', 'BANK_ACCOUNT') THEN 'Y' END,
          row_scope    = NULL,
          group_by     = NULL,
          pipe_domain  = NULL,
          folder_trees = NULL;

   FOR r IN (SELECT ROWID AS rid, table_name, column_name, rule, category, source, notes
               FROM anon_meta.anon_inventory
              WHERE INSTR(notes, '[') > 0
              ORDER BY seq) LOOP
      DECLARE
         c_scope CONSTANT VARCHAR2(300) :=
            '^\[only-where:\s*([a-z][a-z0-9_$#]*)\s+in\s+([a-z][a-z0-9_$#]*)\.([a-z][a-z0-9_$#]*)'
         || '\s+where\s+([a-z][a-z0-9_$#]*)\s*=\s*([a-z0-9_-]+)\s*\]$';
         c_if    CONSTANT VARCHAR2(100) :=
            '^\[only-if:\s*([a-z][a-z0-9_$#]*)\s+(not\s+)?in\s*\(([^()]*)\)\s*\]$';
         c_pipe  CONSTANT VARCHAR2(100) := '^\[pipe:\s*(party|bank_account)\s*\]$';
         c_group CONSTANT VARCHAR2(100) := '^\[group:\s*([a-z][a-z0-9_$#]*)\s*\]$';
         v_opt   VARCHAR2(2500);
         v_n     PLS_INTEGER := 1;
         v_where_scope VARCHAR2(1000);
         v_if_scope    VARCHAR2(3000);
         v_list  VARCHAR2(2500);
         v_value VARCHAR2(200);
         v_values VARCHAR2(2500);
         v_ok    BOOLEAN;
         v_i     PLS_INTEGER;
      BEGIN
         LOOP
            v_opt := REGEXP_SUBSTR(r.notes, '\[[^]]*\]', 1, v_n);
            EXIT WHEN v_opt IS NULL;
            v_n := v_n + 1;

            IF REGEXP_LIKE(v_opt, '^\[no-harvest\]$', 'i') THEN
               IF r.rule = 'CODE' AND r.category IN ('PARTY', 'BANK_ACCOUNT') THEN
                  UPDATE anon_meta.anon_inventory SET harvest = 'N' WHERE ROWID = r.rid;
               ELSE
                  bad(r.table_name, r.column_name, r.rule, r.category, r.source,
                      '[no-harvest] is for CODE,PARTY and CODE,BANK_ACCOUNT columns.');
               END IF;

            ELSIF REGEXP_LIKE(v_opt, '^\[only-where:', 'i') THEN
               IF NOT REGEXP_LIKE(v_opt, c_scope, 'i') THEN
                  bad(r.table_name, r.column_name, r.rule, r.category, r.source,
                      v_opt || ' - write it [only-where: <col> in <table>.<col> where <col> = <value>].');
               ELSIF r.rule <> 'CODE' OR r.category = 'NODE_ROLE' THEN
                  bad(r.table_name, r.column_name, r.rule, r.category, r.source,
                      '[only-where: ...] is for CODE columns other than structure.');
               ELSE
                  -- Built from names and a value the pattern has already
                  -- limited to letters, digits and _ $ # -: nothing else can
                  -- reach the statement.
                  v_where_scope := 'EXISTS (SELECT 1 FROM op.'
                                || LOWER(REGEXP_SUBSTR(v_opt, c_scope, 1, 1, 'i', 2)) || ' scope_row'
                                || ' WHERE scope_row.' || LOWER(REGEXP_SUBSTR(v_opt, c_scope, 1, 1, 'i', 3))
                                || ' = t.' || LOWER(REGEXP_SUBSTR(v_opt, c_scope, 1, 1, 'i', 1))
                                || ' AND scope_row.' || LOWER(REGEXP_SUBSTR(v_opt, c_scope, 1, 1, 'i', 4))
                                || ' = ''' || REGEXP_SUBSTR(v_opt, c_scope, 1, 1, 'i', 5) || ''')';
               END IF;

            ELSIF REGEXP_LIKE(v_opt, '^\[only-if:', 'i') THEN
               IF NOT REGEXP_LIKE(v_opt, c_if, 'i') THEN
                  bad(r.table_name, r.column_name, r.rule, r.category, r.source,
                      v_opt || ' - write it [only-if: <col> in (<value>, <value>)] or [only-if: <col> not in (...)].');
               ELSIF r.rule NOT IN ('CODE', 'NULL_OUT') OR r.category = 'NODE_ROLE' THEN
                  bad(r.table_name, r.column_name, r.rule, r.category, r.source,
                      '[only-if: ...] is for CODE columns other than structure, and for NULL_OUT columns.');
               ELSIF v_if_scope IS NOT NULL THEN
                  bad(r.table_name, r.column_name, r.rule, r.category, r.source,
                      'a row takes one [only-if: ...]; list every value in it.');
               ELSE
                  -- Each value is limited to letters, digits and _ $ # . : / -
                  -- before it reaches the statement, and is compared in
                  -- capitals.
                  v_list   := REGEXP_SUBSTR(v_opt, c_if, 1, 1, 'i', 3);
                  v_values := NULL;
                  v_ok     := v_list IS NOT NULL;
                  v_i      := 1;
                  LOOP
                     v_value := TRIM(REGEXP_SUBSTR(v_list, '[^,]+', 1, v_i));
                     EXIT WHEN v_value IS NULL;
                     IF NOT REGEXP_LIKE(v_value, '^[A-Za-z0-9_.$#:/-]+$') THEN
                        v_ok := FALSE;
                        EXIT;
                     END IF;
                     v_values := v_values || CASE WHEN v_values IS NULL THEN '' ELSE ',' END
                              || '''' || UPPER(v_value) || '''';
                     v_i := v_i + 1;
                  END LOOP;
                  IF NOT v_ok OR v_values IS NULL THEN
                     bad(r.table_name, r.column_name, r.rule, r.category, r.source,
                         v_opt || ' - the values are separated by commas and made of letters, digits '
                      || 'and _ $ # . : / - only.');
                  ELSE
                     v_if_scope := 'UPPER(t.' || LOWER(REGEXP_SUBSTR(v_opt, c_if, 1, 1, 'i', 1)) || ') '
                                || CASE WHEN REGEXP_SUBSTR(v_opt, c_if, 1, 1, 'i', 2) IS NOT NULL
                                        THEN 'NOT ' END
                                || 'IN (' || v_values || ')';
                  END IF;
               END IF;

            ELSIF REGEXP_LIKE(v_opt, '^\[pipe:', 'i') THEN
               IF NOT REGEXP_LIKE(v_opt, c_pipe, 'i') THEN
                  bad(r.table_name, r.column_name, r.rule, r.category, r.source,
                      v_opt || ' - write it [pipe: PARTY] or [pipe: BANK_ACCOUNT].');
               ELSIF NOT (r.rule = 'CODE' AND r.category IN ('PARTY', 'BANK_ACCOUNT')) THEN
                  bad(r.table_name, r.column_name, r.rule, r.category, r.source,
                      '[pipe: ...] is for CODE,PARTY and CODE,BANK_ACCOUNT columns.');
               ELSE
                  UPDATE anon_meta.anon_inventory
                     SET pipe_domain = CASE WHEN REGEXP_LIKE(v_opt, 'party', 'i') THEN 'PARTY' ELSE 'ACCOUNT' END
                   WHERE ROWID = r.rid;
               END IF;

            ELSIF REGEXP_LIKE(v_opt, '^\[group:', 'i') THEN
               IF NOT REGEXP_LIKE(v_opt, c_group, 'i') THEN
                  bad(r.table_name, r.column_name, r.rule, r.category, r.source,
                      v_opt || ' - write it [group: <col>].');
               ELSIF NOT (r.rule = 'CODE' AND r.category = 'MIXED') THEN
                  bad(r.table_name, r.column_name, r.rule, r.category, r.source,
                      '[group: ...] is for CODE,MIXED columns.');
               ELSE
                  UPDATE anon_meta.anon_inventory
                     SET group_by = UPPER(REGEXP_SUBSTR(v_opt, c_group, 1, 1, 'i', 1))
                   WHERE ROWID = r.rid;
               END IF;

            ELSIF REGEXP_LIKE(v_opt, '^\[folders:', 'i') THEN
               bad(r.table_name,r.column_name,r.rule,r.category,r.source,
                   'Remove [folders: ...]: no-screen configuration codes and labels must be preserved.');

            ELSE
               bad(r.table_name, r.column_name, r.rule, r.category, r.source,
                   'unknown option ' || v_opt || '. The options are [no-harvest], [only-where: ...], '
                || '[only-if: ...], [pipe: ...] and [group: ...]; a note must not use [ ] otherwise.');
            END IF;
         END LOOP;

         -- The conditions of a row, as one condition on the row (alias t).
         IF v_where_scope IS NOT NULL OR v_if_scope IS NOT NULL THEN
            UPDATE anon_meta.anon_inventory
               SET row_scope = CASE WHEN v_where_scope IS NOT NULL AND v_if_scope IS NOT NULL
                                    THEN '(' || v_where_scope || ') AND (' || v_if_scope || ')'
                                    ELSE NVL(v_where_scope, v_if_scope) END
             WHERE ROWID = r.rid;
         END IF;
      END;
   END LOOP;

   -- Rows that share a column act on different rows of it, or they would act
   -- twice on the same ones.
   FOR r IN (SELECT i.table_name, i.column_name, i.rule, i.category, i.source, n.rows_n
               FROM anon_meta.anon_inventory i
               JOIN (SELECT table_name, column_name, COUNT(*) AS rows_n
                       FROM anon_meta.anon_inventory
                      GROUP BY table_name, column_name
                     HAVING COUNT(*) > 1) n
                 ON n.table_name = i.table_name AND n.column_name = i.column_name
              WHERE i.row_scope IS NULL
              ORDER BY i.seq) LOOP
      bad(r.table_name, r.column_name, r.rule, r.category, r.source,
          'the column has ' || r.rows_n || ' inventory rows: each needs a scope that selects its own '
       || 'rows - [only-if: <col> in (...)] or [only-where: ...].');
   END LOOP;
   COMMIT;

   IF v_bad > 0 THEN
      RAISE_APPLICATION_ERROR(-20021,
         v_bad || ' inventory row(s) cannot be applied as written - a rule with a category that '
      || 'cannot apply, or a column option that is misspelt or misplaced - listed above. '
      || 'Nothing has been changed. Correct them in config/inventory_op_custom.csv.');
   END IF;
END;
/

-- ----------------------------------------------------------------------------
-- Breakdown, so the run log records exactly what scope was loaded.
-- ----------------------------------------------------------------------------
COLUMN rule     FORMAT A14
COLUMN category FORMAT A20
COLUMN items    FORMAT 9999
SET HEADING ON

PROMPT
SELECT rule, category, COUNT(*) AS items
  FROM anon_meta.anon_inventory
 GROUP BY rule, category
 ORDER BY DECODE(rule, 'NULL_OUT', 1, 'CODE', 2, 'DESCRIPTION', 3, 4), category;

SET HEADING OFF
PROMPT
