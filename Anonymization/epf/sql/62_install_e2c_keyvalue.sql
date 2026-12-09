-- ============================================================================
-- EPF-E2c (key/value half): NULL_OUT keys of the key/value tables
-- ============================================================================
-- Install after 10_create_metadata_schema.sql and 30_install_engine.sql.
-- Usage: @epf/sql/62_install_e2c_keyvalue.sql ANON_META OPPAYMENTS
--
-- Empties the value of every inventory NULL_OUT key in PAYMENT_ADDITIONAL_INFO,
-- BULK_PAYMENT_ADDITIONAL_INFO, CONFIRMATION_EXCHANGE_INFO and
-- CONFIRMATION_EXCHANGE_DETAILS (sender and receiver). The keys CODE, TRANSLATE and
-- KEEP are handled elsewhere or kept. The three RIB keys per layout (bank, branch,
-- account number) follow the run's PAYMENT_BANK_DETAILS choice, given as 'Y' (empty)
-- or 'N' (keep for troubleshooting; the run reports INCOMPLETE), with no default.
-- A populated value under a key that the inventory does not know blocks the run
-- before anything changes (EPF-D8): the run's checks call check_unknown_keys, and
-- the part checks again before its change. The payment and bulk hashes do not read
-- these tables, and none of them has an UPDATE trigger (the apply refuses if one
-- appears).
-- ============================================================================

DEFINE meta_owner = &1
DEFINE epf_owner = &2

SET SERVEROUTPUT ON SIZE UNLIMITED FORMAT WRAPPED
SET FEEDBACK OFF
SET VERIFY OFF
SET ECHO OFF
SET DEFINE ON
WHENEVER SQLERROR EXIT SQL.SQLCODE

CREATE OR REPLACE PACKAGE &epf_owner..epf_e2c_keyvalue AUTHID DEFINER AS
   -- Inside a DRYRUN: blocks on an unknown populated key, counts the values each
   -- key group would empty, and changes nothing.
   PROCEDURE rehearse(p_run_id IN NUMBER, p_mask_bank_details IN VARCHAR2);

   -- Empties the values, and commits.
   PROCEDURE apply_keyvalue(p_run_id IN NUMBER, p_mask_bank_details IN VARCHAR2);

   -- Columns holding values under keys the inventory does not know (each logged, phase
   -- KV_KEYS): the run's checks call it, so that such a value refuses the run before
   -- anything changes (EPF-D8).
   FUNCTION check_unknown_keys(p_run_id IN NUMBER) RETURN PLS_INTEGER;
END epf_e2c_keyvalue;
/

SHOW ERRORS PACKAGE &epf_owner..epf_e2c_keyvalue

CREATE OR REPLACE PACKAGE BODY &epf_owner..epf_e2c_keyvalue AS
   c_meta_owner CONSTANT VARCHAR2(128) := UPPER('&meta_owner');
   c_epf_owner  CONSTANT VARCHAR2(128) := UPPER('&epf_owner');

   TYPE t_entry IS RECORD (
      tab     VARCHAR2(30),
      col     VARCHAR2(30),
      keycol  VARCHAR2(30),
      keys    VARCHAR2(2000),
      bank    BOOLEAN,
      present BOOLEAN);
   TYPE t_entries IS TABLE OF t_entry;
   TYPE t_known IS RECORD (
      tab     VARCHAR2(30),
      col     VARCHAR2(30),
      keycol  VARCHAR2(30),
      keys    VARCHAR2(4000),
      present BOOLEAN);
   TYPE t_knowns IS TABLE OF t_known;
   TYPE t_names IS TABLE OF VARCHAR2(30);
   TYPE t_groups IS TABLE OF VARCHAR2(100);
   g_entries t_entries;
   g_knowns  t_knowns;
   g_tables  t_names;

   FUNCTION column_present(p_tab IN VARCHAR2, p_col IN VARCHAR2) RETURN BOOLEAN IS
      v_count PLS_INTEGER;
   BEGIN
      SELECT COUNT(*) INTO v_count FROM all_tab_columns
       WHERE owner = c_epf_owner AND table_name = p_tab AND column_name = p_col;
      RETURN v_count = 1;
   END column_present;

   PROCEDURE note_table(p_tab IN VARCHAR2) IS
   BEGIN
      IF p_tab NOT MEMBER OF g_tables THEN
         g_tables.EXTEND;
         g_tables(g_tables.COUNT) := p_tab;
      END IF;
   END note_table;

   PROCEDURE add(
      p_tab    IN VARCHAR2,
      p_col    IN VARCHAR2,
      p_keycol IN VARCHAR2,
      p_keys   IN VARCHAR2,
      p_bank   IN BOOLEAN) IS
   BEGIN
      g_entries.EXTEND;
      g_entries(g_entries.COUNT).tab := p_tab;
      g_entries(g_entries.COUNT).col := p_col;
      g_entries(g_entries.COUNT).keycol := p_keycol;
      g_entries(g_entries.COUNT).keys := p_keys;
      g_entries(g_entries.COUNT).bank := p_bank;
      g_entries(g_entries.COUNT).present := column_present(p_tab, p_col) AND column_present(p_tab, p_keycol);
      IF g_entries(g_entries.COUNT).present THEN
         note_table(p_tab);
      END IF;
   END add;

   PROCEDURE add_known(
      p_tab    IN VARCHAR2,
      p_col    IN VARCHAR2,
      p_keycol IN VARCHAR2,
      p_keys   IN VARCHAR2) IS
   BEGIN
      g_knowns.EXTEND;
      g_knowns(g_knowns.COUNT).tab := p_tab;
      g_knowns(g_knowns.COUNT).col := p_col;
      g_knowns(g_knowns.COUNT).keycol := p_keycol;
      g_knowns(g_knowns.COUNT).keys := p_keys;
      g_knowns(g_knowns.COUNT).present := column_present(p_tab, p_col) AND column_present(p_tab, p_keycol);
      IF g_knowns(g_knowns.COUNT).present THEN
         note_table(p_tab);
      END IF;
   END add_known;

   -- Mirrors the NULL_OUT key rows of config/inventory_epf.csv. Keys are compared
   -- exactly, which lets the KEY indexes serve the statements.
   PROCEDURE load_entries IS
   BEGIN
      g_entries := t_entries();
      g_knowns := t_knowns();
      g_tables := t_names();
      add('PAYMENT_ADDITIONAL_INFO', 'VALUE', 'KEY',
          'codeGuichetDomiciliataireD4_06LCR,codeEtablissementDomiciliataireD3_06LCR,numeroCompteDuTireD5_06LCR', TRUE);
      add('PAYMENT_ADDITIONAL_INFO', 'VALUE', 'KEY', 'nomDuTireC2_06LCR,domiciliationBancaireDuTireD1_06LCR', FALSE);
      add('PAYMENT_ADDITIONAL_INFO', 'VALUE', 'KEY', 'referenceTireurG_06LCR,referenceTireC12_06LCR', FALSE);
      add('PAYMENT_ADDITIONAL_INFO', 'VALUE', 'KEY', 'CdtTrfTxInfUltmtCdtrNm,InstrForDbtrAgt,RgltryDtlsInf', FALSE);
      add('PAYMENT_ADDITIONAL_INFO', 'VALUE', 'KEY',
          'CdtTrfTxInfCdtrOtherId_1,CdtTrfTxInfCdtrTaxIdNb,CREDITOR_CNPJ,BELETO_NM,GEDLINK', FALSE);
      add('BULK_PAYMENT_ADDITIONAL_INFO', 'VALUE', 'KEY', '83J,57J,57D,50H,50L,59,70,77B', FALSE);
      add('BULK_PAYMENT_ADDITIONAL_INFO', 'VALUE', 'KEY',
          'codeEtablissementBancaireCedantD3_03LCR,codeGuichetCedantD4_03LCR,numeroCompteCedantD5_03LCR', TRUE);
      add('BULK_PAYMENT_ADDITIONAL_INFO', 'VALUE', 'KEY',
          'raisonSocialeCedantC3_03LCR,domiciliationBancaireCedantD1_03LCR', FALSE);
      add('BULK_PAYMENT_ADDITIONAL_INFO', 'VALUE', 'KEY',
          'numeroEmmetteurB3_03LCR,numeroSirenCedantF3_03LCR,referenceRemiseG_03LCR', FALSE);
      add('BULK_PAYMENT_ADDITIONAL_INFO', 'VALUE', 'KEY', 'AFB320_ID_CONTRACT_CLIENT', FALSE);
      add('BULK_PAYMENT_ADDITIONAL_INFO', 'VALUE', 'KEY', 'PmtTpInfPmtInfId', FALSE);
      add('BULK_PAYMENT_ADDITIONAL_INFO', 'VALUE', 'KEY',
          'GrpHdrInitPartyNm,GrpHdrInitPartyPstlAdr_1,GrpHdrInitPartyPstlAdr_2', FALSE);
      add('BULK_PAYMENT_ADDITIONAL_INFO', 'VALUE', 'KEY', 'GrpHdrInitPartyOtherId_1,PmtInfDbtrOtherId_1', FALSE);
      add('CONFIRMATION_EXCHANGE_INFO', 'VALUE', 'KEY',
          '83J,57J,58J,53J,87J,91J,57D,53D,58D,72,77A,77D,29A,88D', FALSE);
      add('CONFIRMATION_EXCHANGE_DETAILS', 'VALUE_SENDER', 'KEY_SENDER',
          '83J,57J,58J,53J,87J,57D,53D,58D,72,77A,77D', FALSE);
      add('CONFIRMATION_EXCHANGE_DETAILS', 'VALUE_RECIVER', 'KEY_RECIVER',
          '83J,57J,58J,53J,87J,57D,53D,58D,72,77A,77D', FALSE);

      -- Every key the inventory classifies in these tables (any rule), generated from the CSV.
      add_known('BULK_PAYMENT_ADDITIONAL_INFO', 'VALUE', 'KEY',
         'BIC,82A,87A,50C,GrpHdrInitPartyBeiOrBic,GrpHdrInitPtyBei,52A,56A,57A,22C,83J,57J,57D,50H,50L,59,70,77B,20,21,21R,SWIFT_MUR,NUM_COUR,NUM_MSG,'
         || 'NUM_OP,30,30T,30V,31E,31G,32B,33B,34P,36,37K,15A,15B,15C,22,22A,23,23E,26F,28D,71A,CURRENCY,EPFTIER,EPFTIERLAB,25,codeEnregistrementA_03LCR,'
         || 'codeEntreeD21_03LCR,codeMonnaieD23_03LCR,codeOperationB1_03LCR,numerotationEnregistrementB2_03LCR,codeEnregistrementA_08LCR,'
         || 'codeOperationB1_08LCR,numerotationEnregistrementB2_08LCR,zoneReserveeD22_08LCR,zoneReserveeG2_08LCR,zoneReserveeD5_08LCR,codeDailyD22_03LCR,'
         || 'dateDeRemiseC2_03LCR,dateDeValeurF1_03LCR,montantTotalE1_08LCR,codeEtablissementBancaireCedantD3_03LCR,codeGuichetCedantD4_03LCR,'
         || 'numeroCompteCedantD5_03LCR,raisonSocialeCedantC3_03LCR,domiciliationBancaireCedantD1_03LCR,numeroEmmetteurB3_03LCR,'
         || 'numeroSirenCedantF3_03LCR,referenceRemiseG_03LCR,AFB320_ID_CONTRACT_CLIENT,AFB320_INST_PRIORITE,AFB320_QUALIF_DATE,MsgId,PmtTpInfPmtInfId,'
         || 'GrpHdrInitPartyNm,GrpHdrInitPartyPstlAdr_1,GrpHdrInitPartyPstlAdr_2,GrpHdrInitPartyOtherId_1,PmtInfDbtrOtherId_1,PmtInfUltmtDbtrNm,'
         || 'GrpHdrInitPartyAdrCtry,GrpHdrInitPartyctryOfRes,PmtInfSvcLvl,PmtInfCtgyPurp,PmtInfInstrPrty,PmtInfCcy,isPmtInfDbtrPstlAdr,'
         || 'GrpHdrInitPartyOtherSchmeNm_1,GrpHdrInitPartyId');
      add_known('CONFIRMATION_EXCHANGE_DETAILS', 'VALUE_RECIVER', 'KEY_RECIVER',
         'BIC,82A,87A,53A,56A,57A,22C,83J,57J,58J,53J,87J,57D,53D,58D,72,77A,77D,20,21,21A,SWIFT_MUR,NUM_COUR,NUM_MSG,NUM_OP,22N,30T,30U,30V,98D,32B,'
         || '32E,33B,36,15A,15B,15C,15E,22A,22L,22M,22P,22R,22V,24D,77H,94A,14E,14S,17F,17O,35B');
      add_known('CONFIRMATION_EXCHANGE_DETAILS', 'VALUE_SENDER', 'KEY_SENDER',
         'BIC,82A,87A,53A,56A,57A,22C,83J,57J,58J,53J,87J,57D,53D,58D,72,77A,77D,20,21,21A,SWIFT_MUR,NUM_COUR,NUM_MSG,NUM_OP,22N,30T,30U,30V,98D,32B,'
         || '32E,33B,36,15A,15B,15C,15E,22A,22L,22M,22P,22R,22V,24D,77H,94A,14E,14S,17F,17O,35B');
      add_known('CONFIRMATION_EXCHANGE_INFO', 'VALUE', 'KEY',
         'BIC,82A,87A,53A,56A,57A,58A,22C,83J,57J,58J,53J,87J,91J,57D,53D,58D,72,77A,77D,29A,88D,20,21,21A,SWIFT_MUR,NUM_COUR,NUM_MSG,NUM_OP,22N,30,'
         || '30T,30U,30V,31E,31G,98D,32B,32E,33B,34C,34R,36,37K,15A,15B,15C,15E,22,22A,22L,22M,22P,22R,22V,23,24D,26F,39M,77H,94A,14E,14S,17F,17O,17T,'
         || '35B');
      add_known('PAYMENT_ADDITIONAL_INFO', 'VALUE', 'KEY',
         'codeEnregistrementA_06LCR,codeOperationB1_06LCR,numerotationEnregistrementB2_06LCR,acceptationD21_06LCR,zoneReserveeD22_06LCR,'
         || 'dateEcheanceF1_06LCR,dateCreationF21_06LCR,montantE1_06LCR,codeGuichetDomiciliataireD4_06LCR,codeEtablissementDomiciliataireD3_06LCR,'
         || 'numeroCompteDuTireD5_06LCR,nomDuTireC2_06LCR,domiciliationBancaireDuTireD1_06LCR,referenceTireurG_06LCR,referenceTireC12_06LCR,'
         || 'AFB320_BULK_EXTERNAL_ID,MsgId,CdtTrfTxInfUltmtCdtrNm,InstrForDbtrAgt,RgltryDtlsInf,CdtTrfTxInfCdtrOtherId_1,CdtTrfTxInfCdtrTaxIdNb,'
         || 'CREDITOR_CNPJ,BELETO_NM,GEDLINK,CtryOfRes,isCdtTrfCdtrPstlAdr,CdtTrfTxInfPurpCd,CdtTrfTxInfCdtrOtherSchmeNm_1,RgltryDtlsCd,Cd,'
         || 'Insert form EPF,PAYMENT_NATURE');
   END load_entries;

   PROCEDURE log_step(
      p_run_id  IN NUMBER,
      p_phase   IN VARCHAR2,
      p_object  IN VARCHAR2,
      p_status  IN VARCHAR2,
      p_rows    IN NUMBER,
      p_message IN VARCHAR2 DEFAULT NULL) IS
      PRAGMA AUTONOMOUS_TRANSACTION;
   BEGIN
      EXECUTE IMMEDIATE 'INSERT INTO ' || c_meta_owner || '.epf_step_log'
         || ' (run_id, step_id, phase, object_name, rule, status, rows_affected, message)'
         || ' VALUES (:1, ' || c_meta_owner || '.seq_epf_step_log.NEXTVAL,'
         || ' :2, :3, ''NULL_OUT'', :4, :5, :6)'
         USING p_run_id, p_phase, p_object, p_status, p_rows, SUBSTR(p_message, 1, 4000);
      COMMIT;
      DBMS_OUTPUT.PUT_LINE('EPF_E2C_KV|' || p_phase || '|' || p_object || '|' || p_status
                           || '|rows=' || TO_CHAR(p_rows)
                           || CASE WHEN p_message IS NOT NULL THEN '|' || p_message END);
   END log_step;

   FUNCTION seconds_since(p_start IN PLS_INTEGER) RETURN VARCHAR2 IS
   BEGIN
      RETURN 'elapsed_s=' || TO_CHAR((DBMS_UTILITY.GET_TIME - p_start) / 100);
   END seconds_since;

   -- 'a,b' -> 'a', 'b' for an IN list.
   FUNCTION key_list(p_keys IN VARCHAR2) RETURN VARCHAR2 IS
      v_list VARCHAR2(8000);
      v_key  VARCHAR2(400);
      i      PLS_INTEGER := 1;
   BEGIN
      LOOP
         v_key := REGEXP_SUBSTR(p_keys, '[^,]+', 1, i);
         EXIT WHEN v_key IS NULL;
         v_list := v_list || CASE WHEN i > 1 THEN ', ' END || DBMS_ASSERT.ENQUOTE_LITERAL(v_key);
         i := i + 1;
      END LOOP;
      RETURN v_list;
   END key_list;

   FUNCTION valid_choice(p_choice IN VARCHAR2) RETURN VARCHAR2 IS
   BEGIN
      IF UPPER(TRIM(p_choice)) NOT IN ('Y', 'N') OR p_choice IS NULL THEN
         RAISE_APPLICATION_ERROR(-20991,
            'PAYMENT_BANK_DETAILS must be given as Y (empty the bank, branch and account numbers) or N (keep them); there is no default.');
      END IF;
      RETURN UPPER(TRIM(p_choice));
   END valid_choice;

   -- A populated value under a key the inventory does not know blocks the run (EPF-D8).
   FUNCTION check_keys(p_run_id IN NUMBER) RETURN PLS_INTEGER IS
      v_blocked PLS_INTEGER := 0;
      v_count   NUMBER;
      v_keys    VARCHAR2(4000);
      v_start   PLS_INTEGER;
      k         t_known;
      v_where   VARCHAR2(8000);
   BEGIN
      FOR i IN 1 .. g_knowns.COUNT LOOP
         k := g_knowns(i);
         IF NOT k.present THEN
            log_step(p_run_id, 'KV_KEYS', LOWER(k.tab || '.' || k.col), 'SKIPPED', 0,
                     'Column not present in ' || c_epf_owner || '.');
            CONTINUE;
         END IF;
         v_start := DBMS_UTILITY.GET_TIME;
         v_where := ' WHERE t.' || k.col || ' IS NOT NULL AND (t.' || k.keycol || ' IS NULL OR t.'
                 || k.keycol || ' NOT IN (' || key_list(k.keys) || '))';
         EXECUTE IMMEDIATE 'SELECT COUNT(*) FROM ' || c_epf_owner || '.' || k.tab || ' t' || v_where INTO v_count;
         IF v_count > 0 THEN
            EXECUTE IMMEDIATE 'SELECT LISTAGG(x, '','') WITHIN GROUP (ORDER BY x) FROM ('
               || 'SELECT DISTINCT NVL(t.' || k.keycol || ', ''<NULL>'') x FROM ' || c_epf_owner || '.' || k.tab
               || ' t' || v_where || ' FETCH FIRST 15 ROWS ONLY)' INTO v_keys;
            v_blocked := v_blocked + 1;
            log_step(p_run_id, 'KV_KEYS', LOWER(k.tab || '.' || k.col), 'BLOCK', v_count,
                     'populated values under keys the inventory does not know: ' || v_keys);
         ELSE
            log_step(p_run_id, 'KV_KEYS', LOWER(k.tab || '.' || k.col), 'OK', 0,
                     'every populated key is classified ' || seconds_since(v_start));
         END IF;
      END LOOP;
      RETURN v_blocked;
   END check_keys;

   -- The keys of one (table, column) group to empty: every non-bank entry, plus the
   -- bank-details entries when the choice is Y.
   FUNCTION active_keys(p_tab IN VARCHAR2, p_col IN VARCHAR2, p_mask IN VARCHAR2, p_bank IN BOOLEAN) RETURN VARCHAR2 IS
      v_keys VARCHAR2(8000);
   BEGIN
      FOR i IN 1 .. g_entries.COUNT LOOP
         IF g_entries(i).present AND g_entries(i).tab = p_tab AND g_entries(i).col = p_col
            AND ((p_bank AND g_entries(i).bank) OR (NOT p_bank AND NOT g_entries(i).bank)) THEN
            v_keys := v_keys || CASE WHEN v_keys IS NOT NULL THEN ',' END || g_entries(i).keys;
         END IF;
      END LOOP;
      RETURN v_keys;
   END active_keys;

   PROCEDURE count_entries(p_run_id IN NUMBER, p_mask IN VARCHAR2) IS
      v_count NUMBER;
      v_start PLS_INTEGER;
      e       t_entry;
      v_id    VARCHAR2(100);
   BEGIN
      FOR i IN 1 .. g_entries.COUNT LOOP
         e := g_entries(i);
         v_id := e.tab || '.' || e.col;
         IF NOT e.present THEN
            log_step(p_run_id, 'KV_COUNT', LOWER(v_id), 'SKIPPED', 0, 'Column not present in ' || c_epf_owner || '.');
            CONTINUE;
         END IF;
         v_start := DBMS_UTILITY.GET_TIME;
         EXECUTE IMMEDIATE 'SELECT COUNT(*) FROM ' || c_epf_owner || '.' || e.tab || ' t WHERE t.' || e.keycol
            || ' IN (' || key_list(e.keys) || ') AND t.' || e.col || ' IS NOT NULL' INTO v_count;
         log_step(p_run_id, 'KV_COUNT', LOWER(v_id) || ' [' || SUBSTR(e.keys, 1, 60) || CASE WHEN LENGTH(e.keys) > 60 THEN '...' END || ']',
                  CASE WHEN e.bank AND p_mask = 'N' THEN 'DISABLED' ELSE 'OK' END, v_count,
                  CASE WHEN e.bank THEN 'PAYMENT_BANK_DETAILS=' || p_mask || ' ' END || seconds_since(v_start));
      END LOOP;
   END count_entries;

   PROCEDURE assert_no_update_trigger IS
      v_count PLS_INTEGER := 0;
   BEGIN
      FOR i IN 1 .. g_tables.COUNT LOOP
         SELECT v_count + COUNT(*) INTO v_count FROM all_triggers
          WHERE owner = c_epf_owner AND table_name = g_tables(i) AND status = 'ENABLED'
            AND triggering_event LIKE '%UPDATE%';
      END LOOP;
      IF v_count > 0 THEN
         RAISE_APPLICATION_ERROR(-20998,
            v_count || ' enabled UPDATE trigger(s) on the key/value tables; E2c key/value has no trigger guard, so it refuses to run.');
      END IF;
   END assert_no_update_trigger;

   PROCEDURE assert_run(p_run_id IN NUMBER, p_mode IN VARCHAR2) IS
      v_mode   VARCHAR2(20);
      v_status VARCHAR2(20);
   BEGIN
      EXECUTE IMMEDIATE 'SELECT run_mode, status FROM ' || c_meta_owner
                     || '.epf_run WHERE run_id = :1'
         INTO v_mode, v_status USING p_run_id;
      -- A run of all the parts (EXECUTE) applies each one; a dry run rehearses it.
      IF (v_mode <> p_mode AND NOT (v_mode = 'EXECUTE' AND p_mode <> 'DRYRUN')) OR v_status <> 'RUNNING' THEN
         RAISE_APPLICATION_ERROR(-20999, 'E2c key/value requires a RUNNING ' || p_mode || ' run.');
      END IF;
   END assert_run;

   PROCEDURE rehearse(p_run_id IN NUMBER, p_mask_bank_details IN VARCHAR2) IS
      v_mask    VARCHAR2(1) := valid_choice(p_mask_bank_details);
      v_blocked PLS_INTEGER;
      v_start   PLS_INTEGER := DBMS_UTILITY.GET_TIME;
   BEGIN
      assert_run(p_run_id, 'DRYRUN');
      load_entries;
      v_blocked := check_keys(p_run_id);
      IF v_blocked > 0 THEN
         log_step(p_run_id, 'REHEARSAL', 'E2C KEY/VALUE', 'BLOCK', v_blocked, seconds_since(v_start));
         RAISE_APPLICATION_ERROR(-20992, v_blocked || ' key/value column(s) hold populated values under unknown keys; see EPF_STEP_LOG phase KV_KEYS.');
      END IF;
      count_entries(p_run_id, v_mask);
      log_step(p_run_id, 'REHEARSAL', 'E2C KEY/VALUE', 'OK', 0, 'PAYMENT_BANK_DETAILS=' || v_mask || ' ' || seconds_since(v_start));
   END rehearse;

   -- Each column in one UPDATE, in batches on a big table (epf_anon_engine.run_batched):
   -- it empties only what still holds a value, so a run that stopped during it goes on
   -- where its batches ended.
   PROCEDURE apply_keyvalue(p_run_id IN NUMBER, p_mask_bank_details IN VARCHAR2) IS
      v_mask     VARCHAR2(1) := valid_choice(p_mask_bank_details);
      v_blocked  PLS_INTEGER;
      v_code     PLS_INTEGER;
      v_error    VARCHAR2(4000);
      v_list     VARCHAR2(4000);
      v_start    PLS_INTEGER := DBMS_UTILITY.GET_TIME;
      v_step     PLS_INTEGER;
      v_rows     NUMBER;
      v_left     NUMBER;
      v_kept     NUMBER := 0;
      v_keys     VARCHAR2(8000);
      v_done     t_groups := t_groups();
      e          t_entry;
      v_group    VARCHAR2(100);
   BEGIN
      assert_run(p_run_id, 'E2C_EXEC');
      load_entries;
      assert_no_update_trigger;
      FOR i IN 1 .. g_tables.COUNT LOOP
         v_list := v_list || CASE WHEN i > 1 THEN ',' END || g_tables(i);
      END LOOP;
      epf_anon_engine.hold('KEYVALUE', v_list);

      v_blocked := check_keys(p_run_id);
      IF v_blocked > 0 THEN
         RAISE_APPLICATION_ERROR(-20992,
            v_blocked || ' key/value column(s) hold populated values under unknown keys; no data was changed.');
      END IF;

      FOR i IN 1 .. g_entries.COUNT LOOP
         e := g_entries(i);
         v_group := e.tab || '.' || e.col;
         IF NOT e.present OR v_group MEMBER OF v_done THEN
            CONTINUE;
         END IF;
         v_done.EXTEND;
         v_done(v_done.COUNT) := v_group;
         v_step := DBMS_UTILITY.GET_TIME;

         v_keys := active_keys(e.tab, e.col, v_mask, FALSE);
         IF v_mask = 'Y' THEN
            v_keys := v_keys || CASE WHEN v_keys IS NOT NULL THEN ',' END || active_keys(e.tab, e.col, v_mask, TRUE);
         END IF;
         v_rows := epf_anon_engine.run_batched('KEYVALUE|' || v_group, e.tab, LOWER(v_group),
                      'UPDATE /*+ {ROWID:t} */ ' || c_epf_owner || '.' || e.tab || ' t SET t.' || e.col || ' = NULL'
                   || ' WHERE t.' || e.keycol || ' IN (' || key_list(v_keys) || ') AND t.' || e.col || ' IS NOT NULL{RANGE:t}');
         -- No recount here: in the same transaction it could only read 0 (the verification
         -- counts afterwards, from another session).
         log_step(p_run_id, 'KV_APPLY', LOWER(v_group), 'OK', v_rows, 'PAYMENT_BANK_DETAILS=' || v_mask || ' ' || seconds_since(v_step));

         IF v_mask = 'N' THEN
            v_keys := active_keys(e.tab, e.col, v_mask, TRUE);
            IF v_keys IS NOT NULL THEN
               EXECUTE IMMEDIATE 'SELECT COUNT(*) FROM ' || c_epf_owner || '.' || e.tab || ' t WHERE t.' || e.keycol
                  || ' IN (' || key_list(v_keys) || ') AND t.' || e.col || ' IS NOT NULL' INTO v_left;
               v_kept := v_kept + v_left;
               log_step(p_run_id, 'KV_APPLY', LOWER(v_group) || ' bank details', 'DISABLED', v_left,
                        'kept as they are: PAYMENT_BANK_DETAILS=N');
            END IF;
         END IF;
      END LOOP;

      epf_anon_engine.part_done('KEYVALUE');
      COMMIT;
      IF v_kept > 0 THEN
         log_step(p_run_id, 'KV_VERDICT', 'E2C KEY/VALUE', 'INCOMPLETE', v_kept,
                  'real bank, branch and account numbers were kept (PAYMENT_BANK_DETAILS=N)');
      END IF;
      log_step(p_run_id, 'APPLY', 'E2C KEY/VALUE', 'OK', v_done.COUNT,
               'Key/value NULL_OUT keys emptied. PAYMENT_BANK_DETAILS=' || v_mask || ' ' || seconds_since(v_start));
   EXCEPTION
      WHEN OTHERS THEN
         v_code := SQLCODE;
         v_error := SUBSTR(SQLERRM, 1, 4000);
         ROLLBACK;
         log_step(p_run_id, 'APPLY', 'E2C KEY/VALUE', CASE WHEN v_code = -20850 THEN 'STOPPED' ELSE 'ERROR' END, 0,
                  epf_anon_engine.part_note(v_error));
         RAISE;
   END apply_keyvalue;

   FUNCTION check_unknown_keys(p_run_id IN NUMBER) RETURN PLS_INTEGER IS
   BEGIN
      load_entries;
      RETURN check_keys(p_run_id);
   END check_unknown_keys;
END epf_e2c_keyvalue;
/

SHOW ERRORS PACKAGE BODY &epf_owner..epf_e2c_keyvalue

DECLARE
   c_epf_owner CONSTANT VARCHAR2(128) := UPPER('&epf_owner');
   v_invalid   PLS_INTEGER;
   v_errors    VARCHAR2(2000);
BEGIN
   SELECT COUNT(*) INTO v_invalid
     FROM dba_objects
    WHERE owner = c_epf_owner
      AND object_name = 'EPF_E2C_KEYVALUE'
      AND object_type IN ('PACKAGE', 'PACKAGE BODY')
      AND status <> 'VALID';
   IF v_invalid > 0 THEN
      SELECT LISTAGG(type || ' line ' || line || ': ' || text, CHR(10))
             WITHIN GROUP (ORDER BY type, sequence)
        INTO v_errors
        FROM dba_errors
       WHERE owner = c_epf_owner AND name = 'EPF_E2C_KEYVALUE';
      RAISE_APPLICATION_ERROR(-20990, 'EPF_E2C_KEYVALUE did not compile: ' || SUBSTR(v_errors, 1, 1800));
   END IF;
   DBMS_OUTPUT.PUT_LINE('EPF_E2C_KEYVALUE is VALID in ' || c_epf_owner || '.');
END;
/
