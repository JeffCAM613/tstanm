-- ============================================================================
-- EPF-E2b: bank identifier codes (BIC) in OPPAYMENTS
-- ============================================================================
-- Install after 50_install_e2b_codes.sql. Every inventory CODE column of a BIC
-- category is replaced with the replacements OP recorded in
-- anon_meta.component_map (one per bank, location, branch, or non-BIC value).
-- A part OP never saw is allocated here with OP's own algorithm (30_install_engine.sql,
-- plan_bic) and recorded in the same table, so a bank is one replacement in OP
-- and in EPF. A whole BIC is its replaced bank, its own country, its replaced
-- location and its branch (XXX kept). Layouts: BIC12, SWIFT-A, 22C, DN, PARTS.
-- ============================================================================

DEFINE meta_owner = &1
DEFINE epf_owner = &2

SET SERVEROUTPUT ON SIZE UNLIMITED FORMAT WRAPPED
SET FEEDBACK OFF
SET VERIFY OFF
SET ECHO OFF
SET DEFINE ON
WHENEVER SQLERROR EXIT SQL.SQLCODE

CREATE OR REPLACE PACKAGE &epf_owner..epf_e2b_bic AUTHID DEFINER AS
   -- Plans every BIC replacement inside a DRYRUN and reports per column what
   -- would change and how many parts would be allocated; changes nothing.
   PROCEDURE rehearse(p_run_id IN NUMBER);

   -- Allocates missing parts into component_map, replaces every BIC column,
   -- refreshes hashes, verifies and commits.
   PROCEDURE apply_bic(p_run_id IN NUMBER);

   -- The replacement of one value under a category and layout, from the map
   -- loaded by the running plan. Public only so the apply UPDATEs can call it.
   FUNCTION map_value(p_category IN VARCHAR2, p_layout IN VARCHAR2, p_value IN VARCHAR2)
      RETURN VARCHAR2;
END epf_e2b_bic;
/

SHOW ERRORS PACKAGE &epf_owner..epf_e2b_bic

CREATE OR REPLACE PACKAGE BODY &epf_owner..epf_e2b_bic AS
   c_meta_owner CONSTANT VARCHAR2(128) := UPPER('&meta_owner');
   c_epf_owner  CONSTANT VARCHAR2(128) := UPPER('&epf_owner');

   -- Same constants as OP's engine.
   c_bic_shape CONSTANT VARCHAR2(200) :=
      '^[ABCDEFGHIJKLMNOPQRSTUVWXYZ0-9]{4}[ABCDEFGHIJKLMNOPQRSTUVWXYZ]{2}[ABCDEFGHIJKLMNOPQRSTUVWXYZ0-9]{2}([ABCDEFGHIJKLMNOPQRSTUVWXYZ0-9]{3})?$';
   c_22c_shape CONSTANT VARCHAR2(200) :=
      '^[ABCDEFGHIJKLMNOPQRSTUVWXYZ0-9]{6}[0-9]{4}[ABCDEFGHIJKLMNOPQRSTUVWXYZ0-9]{6}$';
   c_has_alnum   CONSTANT VARCHAR2(30) := '[A-Za-z0-9]';
   c_bic_primary CONSTANT VARCHAR2(3) := 'XXX';
   c_max_k       CONSTANT NUMBER := 3000000;

   TYPE t_map IS TABLE OF VARCHAR2(4000) INDEX BY VARCHAR2(4000);
   g_orig  t_map;   -- kind CHR(1) original    -> replacement (map plus this run)
   g_used  t_map;   -- kind CHR(1) replacement -> original
   g_added t_map;   -- kind CHR(1) original    -> replacement allocated by this run
   g_pend  t_map;   -- kind CHR(1) original    -> asked for, not yet allocated
   g_ask   t_map;   -- sort key -> original, in allocation order
   g_want  BOOLEAN := FALSE;

   TYPE t_entry IS RECORD (
      tab     VARCHAR2(30),
      col     VARCHAR2(30),
      cat     VARCHAR2(20),
      layout  VARCHAR2(10),
      cond    VARCHAR2(300),
      present BOOLEAN);
   TYPE t_entries IS TABLE OF t_entry;
   TYPE t_names IS TABLE OF VARCHAR2(30);
   g_entries t_entries;
   g_tables  t_names;

   -- ---------------------------------------------------------------------
   -- OP's replacement functions, unchanged (op/sql/30_install_engine.sql).
   -- ---------------------------------------------------------------------
   FUNCTION bic_alphabet(p_kind IN VARCHAR2, p_pos IN PLS_INTEGER) RETURN VARCHAR2 IS
   BEGIN
      RETURN CASE
                WHEN p_kind = 'LOCATION' AND p_pos = 1 THEN 'ABCDEFGHIJKLMNOPQRSTUVWXYZ23456789'
                WHEN p_kind = 'LOCATION'                THEN 'ABCDEFGHIJKLMNPQRSTUVWXYZ0123456789'
                WHEN p_kind = 'BRANCH' AND p_pos = 1    THEN 'ABCDEFGHIJKLMNOPQRSTUVWYZ0123456789'
                WHEN p_kind = 'BRANCH'                  THEN 'ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789'
                ELSE 'ABCDEFGHIJKLMNOPQRSTUVWXYZ'
             END;
   END bic_alphabet;

   FUNCTION bic_fake(p_kind IN VARCHAR2, p_len IN PLS_INTEGER, p_k IN NUMBER) RETURN VARCHAR2 IS
      v_space NUMBER := 1;
      v_idx   NUMBER;
      v_out   VARCHAR2(20);
      v_alpha VARCHAR2(40);
   BEGIN
      FOR i IN 1 .. p_len LOOP
         v_space := v_space * LENGTH(bic_alphabet(p_kind, i));
      END LOOP;
      v_idx := MOD(p_k * 100003 + 7919, v_space);
      FOR i IN REVERSE 1 .. p_len LOOP
         v_alpha := bic_alphabet(p_kind, i);
         v_out   := SUBSTR(v_alpha, MOD(v_idx, LENGTH(v_alpha)) + 1, 1) || v_out;
         v_idx   := TRUNC(v_idx / LENGTH(v_alpha));
      END LOOP;
      RETURN v_out;
   END bic_fake;

   FUNCTION other_fake(p_value IN VARCHAR2, p_k IN NUMBER) RETURN VARCHAR2 IS
      v_out   VARCHAR2(4000);
      v_c     VARCHAR2(4);
      v_code  PLS_INTEGER;
      v_shift PLS_INTEGER;
   BEGIN
      FOR i IN 1 .. LENGTH(p_value) LOOP
         v_c     := SUBSTR(p_value, i, 1);
         v_code  := ASCII(v_c);
         v_shift := 1 + MOD(p_k * (31 * i + 7), 25);
         IF v_code BETWEEN 65 AND 90 THEN
            v_out := v_out || CHR(65 + MOD(v_code - 65 + v_shift, 26));
         ELSIF v_code BETWEEN 97 AND 122 THEN
            v_out := v_out || CHR(97 + MOD(v_code - 97 + v_shift, 26));
         ELSIF v_code BETWEEN 48 AND 57 THEN
            v_out := v_out || CHR(48 + MOD(v_code - 48 + 1 + MOD(v_shift, 9), 10));
         ELSE
            v_out := v_out || v_c;
         END IF;
      END LOOP;
      RETURN v_out;
   END other_fake;

   FUNCTION bic_part_kind(p_category IN VARCHAR2, p_value IN VARCHAR2) RETURN VARCHAR2 IS
   BEGIN
      IF p_category = 'BIC_BANK'
         AND REGEXP_LIKE(p_value, '^[ABCDEFGHIJKLMNOPQRSTUVWXYZ0-9]{1,4}$', 'c') THEN
         RETURN 'BANK';
      ELSIF p_category = 'BIC_LOCATION'
         AND REGEXP_LIKE(p_value, '^[ABCDEFGHIJKLMNOPQRSTUVWXYZ0-9]{1,2}$', 'c') THEN
         RETURN 'LOCATION';
      ELSIF p_category = 'BIC_BRANCH'
         AND REGEXP_LIKE(p_value, '^[ABCDEFGHIJKLMNOPQRSTUVWXYZ0-9]{1,3}$', 'c') THEN
         RETURN 'BRANCH';
      END IF;
      RETURN 'OTHER';
   END bic_part_kind;

   -- ---------------------------------------------------------------------
   -- One transform for planning (g_want: collect missing parts) and for
   -- mapping (return the replacement). A value that is already a replacement
   -- is left as it is, as OP does, so a second run changes nothing.
   -- ---------------------------------------------------------------------
   FUNCTION part(p_kind IN VARCHAR2, p_value IN VARCHAR2) RETURN VARCHAR2 IS
      v_key VARCHAR2(4000) := p_kind || CHR(1) || p_value;
   BEGIN
      IF g_used.EXISTS(v_key) THEN
         RETURN p_value;
      ELSIF g_orig.EXISTS(v_key) THEN
         RETURN g_orig(v_key);
      ELSIF LENGTHB(p_value) > 80 THEN
         -- component_map holds at most 80 bytes; refuse rather than leave it as it is.
         RAISE_APPLICATION_ERROR(-20982, 'A ' || p_kind || ' value of ' || LENGTHB(p_value)
            || ' bytes exceeds component_map; no data was changed.');
      ELSIF g_want THEN
         IF NOT g_pend.EXISTS(v_key) THEN
            g_pend(v_key) := '';
            g_ask(p_kind || '|' || LPAD(LENGTH(p_value), 4, '0') || '|'
                  || RAWTOHEX(UTL_RAW.CAST_TO_RAW(p_value))) := p_value;
         END IF;
         RETURN p_value;
      END IF;
      RAISE_APPLICATION_ERROR(-20980, 'No BIC replacement planned for a ' || p_kind || ' value.');
   END part;

   FUNCTION whole_bic(p_value IN VARCHAR2) RETURN VARCHAR2 IS
      v_new VARCHAR2(20);
   BEGIN
      IF NOT REGEXP_LIKE(p_value, c_bic_shape, 'c') THEN
         RETURN part('OTHER', p_value);
      END IF;
      IF g_used.EXISTS('BANK' || CHR(1) || SUBSTR(p_value, 1, 4)) THEN
         RETURN p_value;
      END IF;
      v_new := part('BANK', SUBSTR(p_value, 1, 4)) || SUBSTR(p_value, 5, 2)
            || part('LOCATION', SUBSTR(p_value, 7, 2))
            || CASE WHEN LENGTH(p_value) < 11 THEN NULL
                    WHEN SUBSTR(p_value, 9, 3) = c_bic_primary THEN c_bic_primary
                    ELSE part('BRANCH', SUBSTR(p_value, 9, 3)) END;
      IF NOT g_want AND NOT g_orig.EXISTS('BIC' || CHR(1) || p_value) THEN
         g_orig('BIC' || CHR(1) || p_value) := v_new;
         g_used('BIC' || CHR(1) || v_new) := p_value;
         g_added('BIC' || CHR(1) || p_value) := v_new;
      END IF;
      RETURN v_new;
   END whole_bic;

   FUNCTION map_value(p_category IN VARCHAR2, p_layout IN VARCHAR2, p_value IN VARCHAR2)
      RETURN VARCHAR2 IS
      v_kind VARCHAR2(10);
      v_cut  PLS_INTEGER;
      v_last VARCHAR2(4000);
      v_bic  VARCHAR2(20);
      v_new  VARCHAR2(20);
      v_pos  PLS_INTEGER;
   BEGIN
      IF p_value IS NULL OR NOT REGEXP_LIKE(p_value, c_has_alnum, 'c') THEN
         RETURN p_value;
      END IF;

      IF p_category IN ('BIC_BANK', 'BIC_LOCATION', 'BIC_BRANCH') THEN
         v_kind := bic_part_kind(p_category, p_value);
         IF v_kind = 'BRANCH' AND p_value = c_bic_primary THEN
            RETURN p_value;
         END IF;
         RETURN part(v_kind, p_value);
      END IF;

      CASE NVL(p_layout, 'BIC')
         WHEN 'BIC' THEN
            RETURN whole_bic(p_value);
         WHEN 'OTHER' THEN
            RETURN part('OTHER', p_value);
         WHEN 'BIC12' THEN
            -- BIC8, a terminal letter, then the branch: the terminal letter stays.
            IF LENGTH(p_value) = 12
               AND REGEXP_LIKE(SUBSTR(p_value, 1, 8) || SUBSTR(p_value, 10, 3), c_bic_shape, 'c') THEN
               v_new := whole_bic(SUBSTR(p_value, 1, 8) || SUBSTR(p_value, 10, 3));
               RETURN SUBSTR(v_new, 1, 8) || SUBSTR(p_value, 9, 1) || SUBSTR(v_new, 9, 3);
            END IF;
            RETURN whole_bic(p_value);
         WHEN 'SWIFT-A' THEN
            -- An optional /account line, then the BIC; lines end with a newline or <br>.
            v_cut := GREATEST(INSTR(p_value, CHR(10), -1),
                              INSTR(LOWER(p_value), '<br>', -1) + CASE WHEN INSTR(LOWER(p_value), '<br>', -1) > 0 THEN 3 ELSE 0 END);
            v_last := SUBSTR(p_value, v_cut + 1);
            IF REGEXP_LIKE(v_last, c_bic_shape, 'c') THEN
               RETURN SUBSTR(p_value, 1, v_cut) || whole_bic(v_last);
            END IF;
            RETURN part('OTHER', p_value);
         WHEN '22C' THEN
            -- bank1(4) location1(2) rate(4) bank2(4) location2(2)
            IF REGEXP_LIKE(p_value, c_22c_shape, 'c') THEN
               RETURN part('BANK', SUBSTR(p_value, 1, 4)) || part('LOCATION', SUBSTR(p_value, 5, 2))
                   || SUBSTR(p_value, 7, 4)
                   || part('BANK', SUBSTR(p_value, 11, 4)) || part('LOCATION', SUBSTR(p_value, 15, 2));
            END IF;
            RETURN part('OTHER', p_value);
         WHEN 'DN' THEN
            -- cn=...,o=<bic8 or bic11>,o=swift; the BIC keeps its case.
            v_pos := REGEXP_INSTR(p_value, 'o=[a-z0-9]{8,11},o=swift', 1, 1, 0, 'i');
            IF v_pos > 0 THEN
               v_bic := REGEXP_SUBSTR(p_value, 'o=([a-z0-9]{8,11}),o=swift', 1, 1, 'i', 1);
               IF REGEXP_LIKE(UPPER(v_bic), c_bic_shape, 'c') THEN
                  v_new := whole_bic(UPPER(v_bic));
                  IF v_bic = LOWER(v_bic) THEN
                     v_new := LOWER(v_new);
                  END IF;
                  RETURN SUBSTR(p_value, 1, v_pos + 1) || v_new
                      || SUBSTR(p_value, v_pos + 2 + LENGTH(v_bic));
               END IF;
            END IF;
            RETURN part('OTHER', p_value);
      END CASE;
      RETURN p_value;
   END map_value;

   -- ---------------------------------------------------------------------
   -- Inventory: the BIC CODE rows of config/inventory_epf.csv, corrected by
   -- the 4 Dec 2026 trace (no DN found under DNValue: the DN layout replaces such a
   -- value whole, as OTHER; SWIFT-A may use <br>).
   -- ---------------------------------------------------------------------
   PROCEDURE add_entry(p_tab VARCHAR2, p_col VARCHAR2, p_cat VARCHAR2,
                       p_layout VARCHAR2 DEFAULT NULL, p_cond VARCHAR2 DEFAULT '1 = 1') IS
      v_count PLS_INTEGER;
   BEGIN
      g_entries.EXTEND;
      g_entries(g_entries.COUNT).tab := p_tab;
      g_entries(g_entries.COUNT).col := p_col;
      g_entries(g_entries.COUNT).cat := p_cat;
      g_entries(g_entries.COUNT).layout := p_layout;
      g_entries(g_entries.COUNT).cond := p_cond;
      SELECT COUNT(*) INTO v_count FROM all_tab_columns
       WHERE owner = c_epf_owner AND table_name = p_tab AND column_name = p_col;
      g_entries(g_entries.COUNT).present := v_count = 1;
      IF v_count = 1 AND p_tab NOT MEMBER OF g_tables THEN
         g_tables.EXTEND;
         g_tables(g_tables.COUNT) := p_tab;
      END IF;
   END add_entry;

   PROCEDURE load_entries IS
      v_tab VARCHAR2(30);
      v_pre VARCHAR2(10);
      v_sfx VARCHAR2(10);
   BEGIN
      g_entries := t_entries();
      g_tables := t_names();
      FOR t IN 1 .. 2 LOOP
         v_tab := CASE t WHEN 1 THEN 'PAYMENT' ELSE 'ADMIN_TEMPLATE' END;
         FOR x IN 1 .. 3 LOOP
            v_pre := CASE x WHEN 1 THEN 'BENEF' WHEN 2 THEN 'FC' ELSE 'IC' END;
            add_entry(v_tab, v_pre || '_SWIFT_BANK_CODE', 'BIC_BANK');
            add_entry(v_tab, v_pre || '_SWIFT_LOCATION_CODE', 'BIC_LOCATION');
            add_entry(v_tab, v_pre || '_SWIFT_BRANCH_CODE', 'BIC_BRANCH');
         END LOOP;
      END LOOP;
      add_entry('BULK_PAYMENT', 'COUNTERPARTY_BIC', 'BIC');
      add_entry('BULK_PAYMENT', 'REST_API_BIC', 'BIC');
      add_entry('BULK_PAYMENT', 'FILE_BIC', 'BIC', 'BIC12');
      add_entry('CONFIRMATION_EXCHANGE_INFO', 'VALUE', 'BIC', 'BIC', 't.key IN (''BIC'', ''82A'', ''87A'')');
      add_entry('CONFIRMATION_EXCHANGE_INFO', 'VALUE', 'BIC', 'SWIFT-A', 't.key IN (''53A'', ''56A'', ''57A'', ''58A'')');
      add_entry('CONFIRMATION_EXCHANGE_INFO', 'VALUE', 'BIC', '22C', 't.key IN (''22C'')');
      add_entry('BULK_PAYMENT_ADDITIONAL_INFO', 'VALUE', 'BIC', 'BIC',
                't.key IN (''BIC'', ''82A'', ''87A'', ''50C'', ''GrpHdrInitPartyBeiOrBic'', ''GrpHdrInitPtyBei'')');
      add_entry('BULK_PAYMENT_ADDITIONAL_INFO', 'VALUE', 'BIC', 'SWIFT-A', 't.key IN (''52A'', ''56A'', ''57A'')');
      add_entry('BULK_PAYMENT_ADDITIONAL_INFO', 'VALUE', 'BIC', '22C', 't.key IN (''22C'')');
      FOR s IN 1 .. 2 LOOP
         v_sfx := CASE s WHEN 1 THEN 'SENDER' ELSE 'RECIVER' END;
         add_entry('CONFIRMATION_EXCHANGE_DETAILS', 'VALUE_' || v_sfx, 'BIC', 'BIC',
                   't.key_' || v_sfx || ' IN (''BIC'', ''82A'', ''87A'')');
         add_entry('CONFIRMATION_EXCHANGE_DETAILS', 'VALUE_' || v_sfx, 'BIC', 'SWIFT-A',
                   't.key_' || v_sfx || ' IN (''53A'', ''56A'', ''57A'')');
         add_entry('CONFIRMATION_EXCHANGE_DETAILS', 'VALUE_' || v_sfx, 'BIC', '22C',
                   't.key_' || v_sfx || ' IN (''22C'')');
      END LOOP;
      add_entry('CONFIRMATION_EXCHANGE_AUDIT', 'BANKBIC', 'BIC');
      add_entry('REST_API_CLIENT_MESSAGE', 'SENDER_BIC', 'BIC');
      add_entry('REF_TIERS', 'BANK_CODE', 'BIC_BANK');
      add_entry('REF_TIERS', 'LOCATION_CODE', 'BIC_LOCATION');
      add_entry('REF_TIERS', 'BRANCH_CODE', 'BIC_BRANCH');
      add_entry('REF_BANK_BRANCHE', 'BANK_CODE', 'BIC_BANK');
      add_entry('REF_BANK_BRANCHE', 'LOCATION_CODE', 'BIC_LOCATION');
      add_entry('REF_BANK_BRANCHE', 'BRANCHE_CODE', 'BIC_BRANCH');
      add_entry('TRANSMISSION_CONTRACT_ATTV', 'VALUE', 'BIC', 'DN', 't.transmission_contract_att_id IN (1, 11)');
      -- DN: a DN has its BIC replaced, a value of another shape is replaced whole (OTHER).
      add_entry('TRANSMISSION_BANK_PARAM', 'VALUE', 'BIC', 'DN', 't.key = ''DNValue''');
   END load_entries;

   PROCEDURE log_step(p_run_id IN NUMBER, p_phase IN VARCHAR2, p_object IN VARCHAR2,
                      p_status IN VARCHAR2, p_rows IN NUMBER, p_message IN VARCHAR2 DEFAULT NULL) IS
      PRAGMA AUTONOMOUS_TRANSACTION;
   BEGIN
      EXECUTE IMMEDIATE 'INSERT INTO ' || c_meta_owner || '.epf_step_log'
         || ' (run_id, step_id, phase, object_name, rule, status, rows_affected, message)'
         || ' VALUES (:1, ' || c_meta_owner || '.seq_epf_step_log.NEXTVAL, :2, :3, ''CODE'', :4, :5, :6)'
         USING p_run_id, p_phase, p_object, p_status, p_rows, SUBSTR(p_message, 1, 4000);
      COMMIT;
      DBMS_OUTPUT.PUT_LINE('EPF_BIC|' || p_phase || '|' || p_object || '|' || p_status
                           || '|rows=' || TO_CHAR(p_rows)
                           || CASE WHEN p_message IS NOT NULL THEN '|' || p_message END);
   END log_step;

   FUNCTION seconds_since(p_start IN PLS_INTEGER) RETURN VARCHAR2 IS
   BEGIN
      RETURN 'elapsed_s=' || TO_CHAR((DBMS_UTILITY.GET_TIME - p_start) / 100);
   END seconds_since;

   -- An error that ends the session or the call is no row's failure: it is raised.
   FUNCTION fatal(p_code IN PLS_INTEGER) RETURN BOOLEAN IS
   BEGIN
      RETURN p_code IN (-28, -1012, -1013, -1089, -3113, -3114, -3135);
   END fatal;

   -- Rows whose hash the application function could not compute keep the hash they
   -- had (the UPDATE skips a NULL): a warning of the run, not its failure.
   PROCEDURE warn_failed(p_run_id IN NUMBER, p_tab IN VARCHAR2, p_failed IN NUMBER) IS
   BEGIN
      IF p_failed > 0 THEN
         log_step(p_run_id, 'HASH_FAILED', p_tab, 'WARN', p_failed, p_failed || ' row(s) of ' || LOWER(p_tab)
                  || ': the application function could not compute their hash, so they keep the hash they had');
      END IF;
   END warn_failed;

   FUNCTION entry_name(p_entry IN t_entry) RETURN VARCHAR2 IS
   BEGIN
      RETURN LOWER(p_entry.tab || '.' || p_entry.col)
          || CASE WHEN p_entry.layout IS NOT NULL THEN ' [' || p_entry.layout || ']' END
          || CASE WHEN p_entry.cond <> '1 = 1' THEN ' ' || SUBSTR(p_entry.cond, 1, 40) END;
   END entry_name;

   FUNCTION parts_match_sql RETURN VARCHAR2 IS
   BEGIN
      -- Null-safe: rows with missing parts must fall to the row-id branch, not be skipped.
      RETURN '(t.bank_code IS NOT NULL AND t.iso_country_code IS NOT NULL AND t.location_code IS NOT NULL'
          || ' AND (t.code = t.bank_code || t.iso_country_code || t.location_code || t.branche_code'
          || ' OR t.code = t.bank_code || t.iso_country_code || t.location_code))';
   END parts_match_sql;
   FUNCTION map_sql(p_entry IN t_entry, p_column IN VARCHAR2) RETURN VARCHAR2 IS
   BEGIN
      RETURN '(SELECT ' || c_epf_owner || '.epf_e2b_bic.map_value('
          || DBMS_ASSERT.ENQUOTE_LITERAL(p_entry.cat) || ', '
          || CASE WHEN p_entry.layout IS NULL THEN 'NULL'
                  ELSE DBMS_ASSERT.ENQUOTE_LITERAL(p_entry.layout) END
          || ', ' || p_column || ') FROM dual)';
   END map_sql;

   -- ---------------------------------------------------------------------
   -- Plan: load the map, walk every distinct value, allocate what is missing.
   -- ---------------------------------------------------------------------
   PROCEDURE plan(p_run_id IN NUMBER) IS
      TYPE t_vals IS TABLE OF VARCHAR2(4000);
      TYPE t_next IS TABLE OF NUMBER INDEX BY VARCHAR2(40);
      v_vals  t_vals;
      v_next  t_next;
      v_key   VARCHAR2(4000);
      v_kind  VARCHAR2(10);
      v_value VARCHAR2(4000);
      v_tl    VARCHAR2(40);
      v_k     NUMBER;
      v_fake  VARCHAR2(4000);
      v_dummy VARCHAR2(4000);
      v_start PLS_INTEGER := DBMS_UTILITY.GET_TIME;
      v_count PLS_INTEGER := 0;
      v_new_bank PLS_INTEGER := 0;
      v_new_loc  PLS_INTEGER := 0;
      v_new_br   PLS_INTEGER := 0;
      v_new_oth  PLS_INTEGER := 0;
   BEGIN
      g_orig.DELETE; g_used.DELETE; g_added.DELETE; g_pend.DELETE; g_ask.DELETE;
      DECLARE
         TYPE t_cm IS TABLE OF VARCHAR2(80);
         v_t t_cm; v_o t_cm; v_a t_cm;
      BEGIN
         EXECUTE IMMEDIATE 'SELECT component_type, original_value, anonymized_value FROM '
                        || c_meta_owner || '.component_map'
            BULK COLLECT INTO v_t, v_o, v_a;
         FOR i IN 1 .. v_t.COUNT LOOP
            g_orig(v_t(i) || CHR(1) || v_o(i)) := v_a(i);
            g_used(v_t(i) || CHR(1) || v_a(i)) := v_o(i);
         END LOOP;
         v_count := v_t.COUNT;
      END;

      g_want := TRUE;
      FOR i IN 1 .. g_entries.COUNT LOOP
         CONTINUE WHEN NOT g_entries(i).present;
         EXECUTE IMMEDIATE 'SELECT DISTINCT t.' || g_entries(i).col || ' FROM '
            || c_epf_owner || '.' || g_entries(i).tab || ' t WHERE t.' || g_entries(i).col
            || ' IS NOT NULL AND (' || g_entries(i).cond || ')'
            BULK COLLECT INTO v_vals;
         FOR j IN 1 .. v_vals.COUNT LOOP
            v_dummy := map_value(g_entries(i).cat, g_entries(i).layout, v_vals(j));
         END LOOP;
      END LOOP;
      g_want := FALSE;

      -- OP's allocation: each kind and length on its own sequence, in the order
      -- of the originals, skipping a candidate that is an original or in use.
      v_key := g_ask.FIRST;
      WHILE v_key IS NOT NULL LOOP
         v_kind  := SUBSTR(v_key, 1, INSTR(v_key, '|') - 1);
         v_value := g_ask(v_key);
         v_tl    := v_kind || '|' || LENGTH(v_value);
         v_k     := CASE WHEN v_next.EXISTS(v_tl) THEN v_next(v_tl) ELSE 0 END;
         LOOP
            v_k := v_k + 1;
            IF v_k > c_max_k THEN
               RAISE_APPLICATION_ERROR(-20981, 'BIC replacements: no unused replacement is left for a '
                  || v_kind || ' of ' || LENGTH(v_value) || ' character(s). Nothing has been changed.');
            END IF;
            v_fake := CASE WHEN v_kind = 'OTHER' THEN other_fake(v_value, v_k)
                           ELSE bic_fake(v_kind, LENGTH(v_value), v_k) END;
            EXIT WHEN v_fake <> v_value
                  AND NOT g_used.EXISTS(v_kind || CHR(1) || v_fake)
                  AND NOT g_orig.EXISTS(v_kind || CHR(1) || v_fake)
                  AND NOT g_pend.EXISTS(v_kind || CHR(1) || v_fake);
         END LOOP;
         v_next(v_tl) := v_k;
         g_orig(v_kind || CHR(1) || v_value)  := v_fake;
         g_used(v_kind || CHR(1) || v_fake)   := v_value;
         g_added(v_kind || CHR(1) || v_value) := v_fake;
         CASE v_kind WHEN 'BANK' THEN v_new_bank := v_new_bank + 1;
                     WHEN 'LOCATION' THEN v_new_loc := v_new_loc + 1;
                     WHEN 'BRANCH' THEN v_new_br := v_new_br + 1;
                     ELSE v_new_oth := v_new_oth + 1;
         END CASE;
         v_key := g_ask.NEXT(v_key);
      END LOOP;
      log_step(p_run_id, 'BIC_PLAN', 'component_map', 'OK', g_added.COUNT,
               'existing=' || v_count || ' new bank=' || v_new_bank || ' location=' || v_new_loc
               || ' branch=' || v_new_br || ' other=' || v_new_oth || ' ' || seconds_since(v_start));
   END plan;

   -- Per entry: rows to change (read-only).
   PROCEDURE count_entries(p_run_id IN NUMBER) IS
      v_rows  NUMBER;
      v_start PLS_INTEGER;
   BEGIN
      FOR i IN 1 .. g_entries.COUNT LOOP
         IF NOT g_entries(i).present THEN
            log_step(p_run_id, 'BIC_COUNT', entry_name(g_entries(i)), 'SKIPPED', 0, 'Column not present.');
            CONTINUE;
         END IF;
         v_start := DBMS_UTILITY.GET_TIME;
         EXECUTE IMMEDIATE 'SELECT COUNT(*) FROM ' || c_epf_owner || '.' || g_entries(i).tab || ' t'
            || ' WHERE t.' || g_entries(i).col || ' IS NOT NULL AND (' || g_entries(i).cond || ')'
            || ' AND t.' || g_entries(i).col || ' <> ' || map_sql(g_entries(i), 't.' || g_entries(i).col)
            INTO v_rows;
         log_step(p_run_id, 'BIC_COUNT', entry_name(g_entries(i)), 'OK', v_rows, seconds_since(v_start));
      END LOOP;
      DECLARE
         v_parts NUMBER;
         v_start2 PLS_INTEGER := DBMS_UTILITY.GET_TIME;
      BEGIN
         IF 'REF_BANK_BRANCHE' MEMBER OF g_tables THEN
            EXECUTE IMMEDIATE 'SELECT COUNT(CASE WHEN ' || parts_match_sql || ' THEN 1 END),'
               || ' COUNT(CASE WHEN NOT (' || parts_match_sql || ') THEN 1 END)'
               || ' FROM ' || c_epf_owner || '.ref_bank_branche t WHERE t.code IS NOT NULL'
               INTO v_rows, v_parts;
            log_step(p_run_id, 'BIC_COUNT', 'ref_bank_branche.code [PARTS]', 'OK', v_rows,
                     'rebuilt=' || v_rows || ' row_id=' || v_parts || ' ' || seconds_since(v_start2));
         END IF;
      END;
   END count_entries;

   -- One UPDATE per table: each column takes the branch of the entry whose row
   -- scope the row is in; REF_BANK_BRANCHE.CODE is rebuilt from its own parts.
   PROCEDURE translate_table(p_run_id IN NUMBER, p_tab IN VARCHAR2) IS
      TYPE t_cols IS TABLE OF VARCHAR2(30);
      v_seen  t_cols := t_cols();
      v_set   VARCHAR2(32767);
      v_where VARCHAR2(32767);
      v_case  VARCHAR2(8000);
      v_rows  NUMBER;
      v_start PLS_INTEGER := DBMS_UTILITY.GET_TIME;
      e       t_entry;
   BEGIN
      FOR i IN 1 .. g_entries.COUNT LOOP
         e := g_entries(i);
         CONTINUE WHEN NOT e.present OR e.tab <> p_tab;
         v_where := v_where || CASE WHEN v_where IS NOT NULL THEN ' OR ' END
                 || '((' || e.cond || ') AND t.' || e.col || ' IS NOT NULL AND t.' || e.col
                 || ' <> ' || map_sql(e, 't.' || e.col) || ')';
         IF e.col NOT MEMBER OF v_seen THEN
            v_seen.EXTEND;
            v_seen(v_seen.COUNT) := e.col;
            v_case := NULL;
            FOR j IN i .. g_entries.COUNT LOOP
               IF g_entries(j).present AND g_entries(j).tab = p_tab AND g_entries(j).col = e.col THEN
                  v_case := v_case || ' WHEN (' || g_entries(j).cond || ') THEN '
                         || map_sql(g_entries(j), 't.' || e.col);
               END IF;
            END LOOP;
            v_set := v_set || CASE WHEN v_set IS NOT NULL THEN ', ' END
                  || 't.' || e.col || ' = CASE' || v_case || ' ELSE t.' || e.col || ' END';
         END IF;
      END LOOP;

      IF p_tab = 'REF_BANK_BRANCHE' THEN
         -- Each part of the rebuilt code follows its own category.
         v_set := v_set || ', t.code = CASE'
               || ' WHEN ' || parts_match_sql || ' THEN '
               || '(SELECT ' || c_epf_owner || '.epf_e2b_bic.map_value(''BIC_BANK'', NULL, t.bank_code) FROM dual)'
               || ' || t.iso_country_code'
               || ' || (SELECT ' || c_epf_owner || '.epf_e2b_bic.map_value(''BIC_LOCATION'', NULL, t.location_code) FROM dual)'
               || ' || CASE WHEN t.code = t.bank_code || t.iso_country_code || t.location_code || t.branche_code'
               || '          THEN (SELECT ' || c_epf_owner || '.epf_e2b_bic.map_value(''BIC_BRANCH'', NULL, t.branche_code) FROM dual) END'
               || ' ELSE TO_CHAR(t.ref_bank_branche_id) END';
         v_where := v_where || ' OR (t.code IS NOT NULL AND NOT ' || parts_match_sql
                 || ' AND t.code <> TO_CHAR(t.ref_bank_branche_id))';
      END IF;

      -- In batches on a big table (epf_anon_engine.run_batched): a replacement maps to
      -- itself, so a run that stopped goes on where its batches ended.
      v_rows := epf_anon_engine.run_batched('BIC|' || p_tab, p_tab, LOWER(p_tab),
                   'UPDATE /*+ {ROWID:t} */ ' || c_epf_owner || '.' || p_tab || ' t SET ' || v_set
                || ' WHERE (' || v_where || '){RANGE:t}');
      log_step(p_run_id, 'BIC_CODES', p_tab, 'OK', v_rows, seconds_since(v_start));
   END translate_table;

   -- After the apply, every in-scope value must map to itself.
   PROCEDURE verify_tables(p_run_id IN NUMBER) IS
      v_count NUMBER;
      v_start PLS_INTEGER := DBMS_UTILITY.GET_TIME;
   BEGIN
      FOR i IN 1 .. g_entries.COUNT LOOP
         CONTINUE WHEN NOT g_entries(i).present;
         EXECUTE IMMEDIATE 'SELECT COUNT(*) FROM ' || c_epf_owner || '.' || g_entries(i).tab || ' t'
            || ' WHERE t.' || g_entries(i).col || ' IS NOT NULL AND (' || g_entries(i).cond || ')'
            || ' AND t.' || g_entries(i).col || ' <> ' || map_sql(g_entries(i), 't.' || g_entries(i).col)
            INTO v_count;
         IF v_count > 0 THEN
            RAISE_APPLICATION_ERROR(-20983, v_count || ' value(s) in ' || entry_name(g_entries(i))
               || ' are not replacements after E2b BIC; rolling back.');
         END IF;
      END LOOP;
      IF 'REF_BANK_BRANCHE' MEMBER OF g_tables THEN
         EXECUTE IMMEDIATE 'SELECT COUNT(*) FROM ' || c_epf_owner || '.ref_bank_branche t'
            || ' WHERE t.code IS NOT NULL AND NOT ' || parts_match_sql
            || ' AND t.code <> TO_CHAR(t.ref_bank_branche_id)' INTO v_count;
         IF v_count > 0 THEN
            RAISE_APPLICATION_ERROR(-20983, v_count
               || ' REF_BANK_BRANCHE code(s) are neither rebuilt nor the row id; rolling back.');
         END IF;
      END IF;
      log_step(p_run_id, 'BIC_VERIFY', 'E2B BIC columns', 'OK', 0, seconds_since(v_start));
   END verify_tables;

   -- Records what was added to the map since the last call, and forgets it: first the
   -- parts the plan allocated (committed with the first batch, so that a run that
   -- stopped goes on with the same replacements), then the whole BICs put together.
   PROCEDURE record_map(p_run_id IN NUMBER, p_what IN VARCHAR2) IS
      v_key   VARCHAR2(4000);
      v_rows  PLS_INTEGER := 0;
   BEGIN
      v_key := g_added.FIRST;
      WHILE v_key IS NOT NULL LOOP
         EXECUTE IMMEDIATE 'INSERT INTO ' || c_meta_owner || '.component_map'
            || ' (component_type, original_value, anonymized_value, created_at, run_id)'
            || ' VALUES (:1, :2, :3, SYSDATE, NULL)'
            USING SUBSTR(v_key, 1, INSTR(v_key, CHR(1)) - 1),
                  SUBSTR(v_key, INSTR(v_key, CHR(1)) + 1), g_added(v_key);
         v_rows := v_rows + 1;
         v_key := g_added.NEXT(v_key);
      END LOOP;
      g_added.DELETE;
      log_step(p_run_id, 'BIC_MAP', 'component_map', 'OK', v_rows,
               p_what || ' first seen in EPF, recorded with run_id NULL.');
   END record_map;

   FUNCTION table_has_hash(p_tab IN VARCHAR2) RETURN BOOLEAN IS
      v_count PLS_INTEGER;
   BEGIN
      SELECT COUNT(*) INTO v_count FROM all_tab_columns
       WHERE owner = c_epf_owner AND table_name = p_tab AND column_name = 'HASHCODE';
      RETURN v_count = 1;
   END table_has_hash;

   -- Same hash rules as E2b codes: payments by GetPaymentHash's formula without
   -- its log; bulks and reference tables by the application functions. By pages
   -- of 500 primary keys, each committed on a big table (epf_anon_engine.page_done): a run
   -- stopped here goes on after the last page.
   PROCEDURE refresh_hashes(p_run_id IN NUMBER) IS
      TYPE t_ids IS TABLE OF NUMBER INDEX BY PLS_INTEGER;
      TYPE t_hashes IS TABLE OF VARCHAR2(128) INDEX BY PLS_INTEGER;
      c_first  CONSTANT NUMBER := -1E125;
      v_ids    t_ids;
      v_hashes t_hashes;
      v_char   VARCHAR2(32767);
      v_rows   NUMBER;
      v_read   NUMBER;
      v_last   NUMBER;
      v_start  PLS_INTEGER;
      v_tab    VARCHAR2(30);
      v_pk     VARCHAR2(30);
      v_failed NUMBER := 0;
   BEGIN
      v_start := DBMS_UTILITY.GET_TIME;
      v_rows := 0;
      v_read := 0;
      v_last := epf_anon_engine.page_from('BIC|HASH|PAYMENT', 'PAYMENT');
      LOOP
         EXECUTE IMMEDIATE 'SELECT payment_id FROM ' || c_epf_owner || '.payment WHERE payment_id > :1'
                        || ' ORDER BY payment_id FETCH FIRST 500 ROWS ONLY'
            BULK COLLECT INTO v_ids USING NVL(v_last, c_first);
         EXIT WHEN v_ids.COUNT = 0;
         v_hashes.DELETE;
         FOR i IN 1 .. v_ids.COUNT LOOP
            BEGIN
               v_char := payment_utils.getpaymentcharacteristic(TO_CHAR(v_ids(i)));
               v_hashes(i) := CASE WHEN v_char IS NOT NULL THEN
                  LOWER(SUBSTR(RAWTOHEX(UTL_RAW.CAST_TO_RAW(
                     DBMS_OBFUSCATION_TOOLKIT.MD5(input_string => v_char))), 1, 128)) END;
            EXCEPTION
               WHEN OTHERS THEN
                  IF fatal(SQLCODE) THEN RAISE; END IF;
                  v_hashes(i) := NULL;
                  v_failed := v_failed + 1;
            END;
         END LOOP;
         FORALL i IN 1 .. v_ids.COUNT
            UPDATE payment SET hashcode = v_hashes(i)
             WHERE payment_id = v_ids(i) AND v_hashes(i) IS NOT NULL
               AND NVL(hashcode, CHR(0)) <> v_hashes(i);
         v_rows := v_rows + SQL%ROWCOUNT;
         v_read := v_read + v_ids.COUNT;
         v_last := v_ids(v_ids.COUNT);
         epf_anon_engine.page_done('BIC|HASH|PAYMENT', 'payment hashes', v_last, v_read, v_rows);
      END LOOP;
      epf_anon_engine.page_end('BIC|HASH|PAYMENT');
      warn_failed(p_run_id, 'PAYMENT', v_failed);
      v_failed := 0;
      log_step(p_run_id, 'BIC_HASH', 'PAYMENT', 'OK', v_rows, seconds_since(v_start));

      v_start := DBMS_UTILITY.GET_TIME;
      v_rows := 0;
      v_read := 0;
      v_last := epf_anon_engine.page_from('BIC|HASH|BULK_PAYMENT', 'BULK_PAYMENT');
      LOOP
         EXECUTE IMMEDIATE 'SELECT bulk_payment_id FROM ' || c_epf_owner || '.bulk_payment WHERE bulk_payment_id > :1'
                        || ' ORDER BY bulk_payment_id FETCH FIRST 500 ROWS ONLY'
            BULK COLLECT INTO v_ids USING NVL(v_last, c_first);
         EXIT WHEN v_ids.COUNT = 0;
         v_hashes.DELETE;
         FOR i IN 1 .. v_ids.COUNT LOOP
            BEGIN
               v_hashes(i) := payment_utils.getbulkpaymenthash(TO_CHAR(v_ids(i)));
            EXCEPTION
               WHEN OTHERS THEN
                  IF fatal(SQLCODE) THEN RAISE; END IF;
                  v_hashes(i) := NULL;
                  v_failed := v_failed + 1;
            END;
         END LOOP;
         FORALL i IN 1 .. v_ids.COUNT
            UPDATE bulk_payment SET hashcode = v_hashes(i)
             WHERE bulk_payment_id = v_ids(i) AND v_hashes(i) IS NOT NULL
               AND NVL(hashcode, CHR(0)) <> v_hashes(i);
         v_rows := v_rows + SQL%ROWCOUNT;
         v_read := v_read + v_ids.COUNT;
         v_last := v_ids(v_ids.COUNT);
         epf_anon_engine.page_done('BIC|HASH|BULK_PAYMENT', 'bulk_payment hashes', v_last, v_read, v_rows);
      END LOOP;
      epf_anon_engine.page_end('BIC|HASH|BULK_PAYMENT');
      warn_failed(p_run_id, 'BULK_PAYMENT', v_failed);
      v_failed := 0;
      log_step(p_run_id, 'BIC_HASH', 'BULK_PAYMENT', 'OK', v_rows, seconds_since(v_start));

      FOR k IN 1 .. 2 LOOP
         v_tab := CASE k WHEN 1 THEN 'REF_TIERS' ELSE 'REF_BANK_BRANCHE' END;
         IF v_tab MEMBER OF g_tables AND table_has_hash(v_tab) THEN
            v_start := DBMS_UTILITY.GET_TIME;
            v_rows := 0;
            v_read := 0;
            v_pk := v_tab || '_ID';
            v_last := epf_anon_engine.page_from('BIC|HASH|' || v_tab, v_tab);
            LOOP
               EXECUTE IMMEDIATE 'SELECT ' || v_pk || ' FROM ' || c_epf_owner || '.' || v_tab || ' WHERE ' || v_pk
                              || ' > :1 ORDER BY ' || v_pk || ' FETCH FIRST 500 ROWS ONLY'
                  BULK COLLECT INTO v_ids USING NVL(v_last, c_first);
               EXIT WHEN v_ids.COUNT = 0;
               v_hashes.DELETE;
               FOR i IN 1 .. v_ids.COUNT LOOP
                  BEGIN
                     v_hashes(i) := epf_utils.getdatahashcode(v_ids(i), v_pk, v_tab);
                  EXCEPTION
                     WHEN OTHERS THEN
                        IF fatal(SQLCODE) THEN RAISE; END IF;
                        v_hashes(i) := NULL;
                        v_failed := v_failed + 1;
                  END;
               END LOOP;
               FORALL i IN 1 .. v_ids.COUNT
                  EXECUTE IMMEDIATE 'UPDATE ' || c_epf_owner || '.' || v_tab
                     || ' SET hashcode = :1 WHERE ' || v_pk || ' = :2'
                     || ' AND :3 IS NOT NULL AND NVL(hashcode, CHR(0)) <> :4'
                     USING v_hashes(i), v_ids(i), v_hashes(i), v_hashes(i);
               v_rows := v_rows + SQL%ROWCOUNT;
               v_read := v_read + v_ids.COUNT;
               v_last := v_ids(v_ids.COUNT);
               epf_anon_engine.page_done('BIC|HASH|' || v_tab, LOWER(v_tab) || ' hashes', v_last, v_read, v_rows);
            END LOOP;
            epf_anon_engine.page_end('BIC|HASH|' || v_tab);
            warn_failed(p_run_id, v_tab, v_failed);
            v_failed := 0;
            log_step(p_run_id, 'BIC_HASH', v_tab, 'OK', v_rows, seconds_since(v_start));
         END IF;
      END LOOP;
   END refresh_hashes;

   PROCEDURE assert_run(p_run_id IN NUMBER, p_mode IN VARCHAR2) IS
      v_mode   VARCHAR2(20);
      v_status VARCHAR2(20);
   BEGIN
      EXECUTE IMMEDIATE 'SELECT run_mode, status FROM ' || c_meta_owner || '.epf_run WHERE run_id = :1'
         INTO v_mode, v_status USING p_run_id;
      -- A run of all the parts (EXECUTE) applies each one; a dry run rehearses it.
      IF (v_mode <> p_mode AND NOT (v_mode = 'EXECUTE' AND p_mode <> 'DRYRUN')) OR v_status <> 'RUNNING' THEN
         RAISE_APPLICATION_ERROR(-20984, 'E2b BIC requires a RUNNING ' || p_mode || ' run.');
      END IF;
   END assert_run;

   PROCEDURE rehearse(p_run_id IN NUMBER) IS
      v_start PLS_INTEGER := DBMS_UTILITY.GET_TIME;
   BEGIN
      assert_run(p_run_id, 'DRYRUN');
      load_entries;
      plan(p_run_id);
      count_entries(p_run_id);
      log_step(p_run_id, 'REHEARSAL', 'E2B BIC', 'OK', g_added.COUNT, seconds_since(v_start));
   END rehearse;

   PROCEDURE apply_bic(p_run_id IN NUMBER) IS
      v_code  PLS_INTEGER;
      v_error VARCHAR2(4000);
      v_list  VARCHAR2(4000);
      v_start PLS_INTEGER := DBMS_UTILITY.GET_TIME;
   BEGIN
      assert_run(p_run_id, 'E2B_EXEC');
      load_entries;
      FOR i IN 1 .. g_tables.COUNT LOOP
         v_list := v_list || g_tables(i) || ',';
      END LOOP;
      epf_anon_engine.hold('BIC', v_list || c_meta_owner || '.COMPONENT_MAP');
      plan(p_run_id);
      record_map(p_run_id, 'Parts');
      FOR i IN 1 .. g_tables.COUNT LOOP
         translate_table(p_run_id, g_tables(i));
      END LOOP;
      verify_tables(p_run_id);
      record_map(p_run_id, 'BICs');
      refresh_hashes(p_run_id);
      epf_anon_engine.part_done('BIC');
      COMMIT;
      log_step(p_run_id, 'APPLY', 'E2B BIC', 'OK', g_tables.COUNT,
               'BIC values replaced; component_map extended; hashes refreshed. ' || seconds_since(v_start));
   EXCEPTION
      WHEN OTHERS THEN
         v_code := SQLCODE;
         v_error := SUBSTR(SQLERRM, 1, 4000);
         ROLLBACK;
         log_step(p_run_id, 'APPLY', 'E2B BIC', CASE WHEN v_code = -20850 THEN 'STOPPED' ELSE 'ERROR' END, 0,
                  epf_anon_engine.part_note(v_error));
         RAISE;
   END apply_bic;
END epf_e2b_bic;
/

SHOW ERRORS PACKAGE BODY &epf_owner..epf_e2b_bic

DECLARE
   c_epf_owner CONSTANT VARCHAR2(128) := UPPER('&epf_owner');
   v_invalid   PLS_INTEGER;
   v_errors    VARCHAR2(2000);
BEGIN
   SELECT COUNT(*) INTO v_invalid FROM dba_objects
    WHERE owner = c_epf_owner AND object_name = 'EPF_E2B_BIC'
      AND object_type IN ('PACKAGE', 'PACKAGE BODY') AND status <> 'VALID';
   IF v_invalid > 0 THEN
      SELECT LISTAGG(type || ' line ' || line || ': ' || text, CHR(10))
             WITHIN GROUP (ORDER BY type, sequence)
        INTO v_errors FROM dba_errors WHERE owner = c_epf_owner AND name = 'EPF_E2B_BIC';
      RAISE_APPLICATION_ERROR(-20985, 'EPF_E2B_BIC did not compile: ' || SUBSTR(v_errors, 1, 1800));
   END IF;
   DBMS_OUTPUT.PUT_LINE('EPF_E2B_BIC is VALID in ' || c_epf_owner || '.');
END;
/
