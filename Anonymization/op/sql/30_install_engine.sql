-- ============================================================================
-- 30 - anon_engine package
-- ============================================================================
-- The whole anonymization engine. Everything it does is driven by
-- anon_meta.anon_inventory and by the identity plan it builds from the data;
-- there are no hardcoded table or column names outside the three core tables
-- the identities are read from (tiers, compte_banque, structure).
--
-- Run as SYS (the wrapper's worker session). The package is owned by OP, so
-- that it modifies OP tables under definer rights - with OP's own privileges,
-- not ones granted through a role - whoever calls it.
--
-- ----------------------------------------------------------------------------
-- IDENTITIES ARE TYPED
--
-- Every original code belongs to a DOMAIN, and only that domain's translation
-- is ever written where it is used:
--
--   PARTY    a tiers row, a w_tiers structure node, or a confirmed reference.
--            Classified once into exactly one category:
--              PORTFOLIO          P_  flag_portefeuille 'O' + a w_tiers node
--              ENTITY             E_  flag 'N' + an Entite w_tiers node
--              COUNTERPARTY       T_  flag 'N' + another w_tiers node, no Entite;
--                                     or flag 'N' and no structure node at all
--                                     (an archived party)
--              UNCLASSIFIED_PARTY X_  anything else, with a recorded reason
--   ACCOUNT  a compte_banque row or a structure node on the w_compte_banque
--            screen - the screen alone decides; the node's own classification
--            (normally Compte) does not.
--              BANK_ACCOUNT       CB_
--
-- The same text can be a party AND an account. They are different objects and
-- each keeps its own replacement; the shared text proves nothing.
--
-- CODES FOUND ONLY IN REFERENCES. A value of a CODE,PARTY or CODE,BANK_ACCOUNT
-- column that is no identity of that domain is the code of a master row
-- deleted in the past. It is captured too, as found only in references
-- (REFERENCE_ONLY): a party is UNCLASSIFIED_PARTY, reason MISSING_MASTER; an
-- account is a BANK_ACCOUNT. A column whose notes say [no-harvest] holds other
-- codes as well (a BBAN, a condition code) and is not read for them.
--
-- THE STRUCTURE TREE, tree by tree. A node is renamed by its screen - an
-- account node or party node. A no-screen folder, even one named for an
-- identity, is configuration: its code and description stay unchanged. Any other
-- node keeps its code. A child's pere takes exactly what its parent node in
-- the SAME tree became (anon_meta.node_lookup). A pere with no parent node in
-- the child's tree takes the translation of the one domain its text belongs
-- to. One that is both takes the kind of its text's nodes in the other trees
-- when they are all party nodes or all account nodes (0.5.3), and is left for
-- review when they are of both kinds or there are none.
--
-- BANK IDENTIFIER CODES (CODE rows of category BIC, BIC_BANK, BIC_LOCATION,
-- BIC_BRANCH) are no identity of the plan. plan_bic gives each bank, location
-- and branch code of the data one replacement of the same shape, records it in
-- anon_meta.component_map, and the same bank is the same replacement in every
-- column. The country of a BIC and a branch XXX are kept. Always on.
--
-- WATCHING A RUN. The engine's own lines (DBMS_OUTPUT) appear only when a
-- call ends, so a run also writes, as it goes and in autonomous transactions:
-- one row per inventory item in anon_meta.anon_step_log, where it is now in
-- anon_meta.anon_progress, and each check it made before changing anything in
-- anon_meta.anon_check. The session's module names the run (ANON R-000001).
-- A second session reads them while the run works.
-- ============================================================================

SET DEFINE OFF
SET FEEDBACK OFF
SET ECHO OFF

CREATE OR REPLACE PACKAGE op.anon_engine AS

   -- The version of the tool. Recorded with every run (anon_run.tool_version)
   -- and shown on its screen and in its report.
   c_version CONSTANT VARCHAR2(10) := '0.5.4';

   -- Prefixes for generated identifiers, one per category. X_ is a party
   -- whose category the data cannot establish.
   c_prefix_entity       CONSTANT VARCHAR2(4) := 'E_';
   c_prefix_portfolio    CONSTANT VARCHAR2(4) := 'P_';
   c_prefix_counterparty CONSTANT VARCHAR2(4) := 'T_';
   c_prefix_unclassified CONSTANT VARCHAR2(4) := 'X_';
   c_prefix_bank_account CONSTANT VARCHAR2(4) := 'CB_';

   -- Number of digits after the prefix. 7 gives room for 10M codes per
   -- category; widest generated value is CB_ + 7 = 10 characters.
   c_code_digits CONSTANT PLS_INTEGER := 7;

   -- Tables at or above this row count get a PARALLEL hint. Below it the
   -- coordination overhead outweighs the benefit.
   c_parallel_threshold CONSTANT NUMBER := 100000;

   -- What a NULL_OUT column is set to when it cannot be set to NULL.
   --
   -- A NOT NULL free-text column would raise ORA-01407 on SET ... = NULL and
   -- take the run with it. Leaving it alone leaves the client data in place.
   -- Overwriting with a fixed marker removes the content, which is the point,
   -- and keeps the constraint satisfied.
   --
   -- Truncated to the column width where necessary. A NOT NULL column that is
   -- not character-typed has no valid masking value at all, and preflight
   -- refuses to start rather than skip it.
   c_mask_text CONSTANT VARCHAR2(30) := 'ANONYMIZED';

   -- A NOT NULL text column that is part of a unique key cannot take one marker
   -- for every row (ORA-00001 on the second one). It takes the row's own id
   -- instead - unique, and as opaque as the marker. Only on a column wide enough
   -- for it (an extended ROWID is 18 characters); a narrower one keeps the marker.
   FUNCTION in_unique_key(p_table VARCHAR2, p_column VARCHAR2) RETURN BOOLEAN;

   -- The name of an inventory row in the log and the report: table.column, and
   -- which row it is when the column carries several, each with its own scope.
   FUNCTION row_label(p_table IN VARCHAR2, p_column IN VARCHAR2, p_rule IN VARCHAR2,
                      p_category IN VARCHAR2) RETURN VARCHAR2;

   -- Set the run parameters. Each switch is y or n (also yes/no, true/false,
   -- 1/0, o/n); anything else is an error rather than a silent "no". A switch
   -- left NULL takes its default: every masking switch defaults to y.
   --
   -- Per category, three INDEPENDENT operations:
   --   p_<category>       rename identifiers and their typed references
   --   p_<category>_desc  mask descriptions / display labels
   --   p_<category>_attr  mask sensitive attributes, addresses included
   PROCEDURE configure(
      p_mode                   IN VARCHAR2,            -- EXECUTE | DRYRUN
      p_entity                 IN VARCHAR2 DEFAULT 'Y',
      p_portfolio              IN VARCHAR2 DEFAULT 'Y',
      p_counterparty           IN VARCHAR2 DEFAULT 'Y',
      p_unclassified           IN VARCHAR2 DEFAULT 'Y',
      p_bank_account           IN VARCHAR2 DEFAULT 'Y',
      p_entity_desc            IN VARCHAR2 DEFAULT 'Y',
      p_portfolio_desc         IN VARCHAR2 DEFAULT 'Y',
      p_counterparty_desc      IN VARCHAR2 DEFAULT 'Y',
      p_unclassified_desc      IN VARCHAR2 DEFAULT 'Y',
      p_bank_account_desc      IN VARCHAR2 DEFAULT 'Y',
      p_entity_attr            IN VARCHAR2 DEFAULT 'Y',
      p_portfolio_attr         IN VARCHAR2 DEFAULT 'Y',
      p_counterparty_attr      IN VARCHAR2 DEFAULT 'Y',
      p_unclassified_attr      IN VARCHAR2 DEFAULT 'Y',
      p_bank_account_attr      IN VARCHAR2 DEFAULT 'Y',
      p_parallel_degree        IN VARCHAR2 DEFAULT '4',
      p_fail_on_missing        IN VARCHAR2 DEFAULT 'N',
      p_approve_structure_only IN VARCHAR2 DEFAULT 'Y',
      p_mask_master_details    IN VARCHAR2 DEFAULT NULL,
      p_mask_tx_details        IN VARCHAR2 DEFAULT NULL);

   FUNCTION bank_group(p_table VARCHAR2, p_column VARCHAR2) RETURN VARCHAR2 DETERMINISTIC;
   FUNCTION bank_value(p_id VARCHAR2, p_column VARCHAR2, p_country VARCHAR2, p_layout VARCHAR2 DEFAULT NULL)
      RETURN VARCHAR2 DETERMINISTIC;

   PROCEDURE start_run;

   -- p_status: COMPLETED, FAILED, REFUSED (the checks found the run unsafe),
   -- CANCELLED (not confirmed) or STOPPED (asked to stop, and stopped
   -- between two columns).
   PROCEDURE finish_run(p_status IN VARCHAR2, p_error IN VARCHAR2 DEFAULT NULL);
   FUNCTION  current_run_id RETURN NUMBER;
   FUNCTION  tool_version RETURN VARCHAR2;

   -- Asks a run to stop. Called from another session: the run reads it
   -- between two columns, and between two batches of a big table, and ends
   -- STOPPED. What it did stays done (each batch is committed); a new run
   -- resumes from there, and finishes a column stopped between two batches.
   PROCEDURE request_stop(p_run_id IN NUMBER);

   -- How big tables are changed: in batches, each committed, so that the undo
   -- tablespace never holds more than one batch of a column (see run_change).
   --   p_size      rows a batch reads; NULL, 0 or AUTO: each batch sized from
   --               what the one before cost (undo, redo, time)
   --   p_min_rows  a table with fewer rows (optimizer statistics) is changed
   --               in one statement; NULL: 100000
   -- Called before apply_inventory; without it, the defaults.
   PROCEDURE set_batches(p_size IN VARCHAR2 DEFAULT NULL, p_min_rows IN VARCHAR2 DEFAULT NULL);

   -- Everything that must be known before a single target row changes:
   --   1. resolve every inventory row against the data dictionary and check
   --      that what it writes fits the column
   --   2. capture the identities, classify them, decide each one's single
   --      translation - reusing, never regenerating - and check the result
   -- Each check is recorded by name in anon_meta.anon_check, met or not.
   -- Raises ORA-20011, -20012, -20013 or -20016 when the run is unsafe: the
   -- run is then refused, and nothing has changed. A dry run stops after
   -- estimating against this same plan.
   PROCEDURE preflight;

   -- Persist the planned translations (EXECUTE only) and build the typed
   -- lookups the apply phase reads. An existing translation is REUSED, never
   -- regenerated - that is what makes a failed run resumable.
   PROCEDURE generate_code_map;

   -- Walk the inventory and apply it. Before each table or column, and after
   -- each batch of a big table, it reads the stop request: once one is made it
   -- raises ORA-20018. Every column done so far is complete; one stopped
   -- between two batches keeps what its batches changed, and a new run
   -- finishes it.
   PROCEDURE apply_inventory;

   PROCEDURE set_triggers(p_enable IN BOOLEAN);

   PROCEDURE print_summary;

   -- How long a run would take, from a completed dry run: seconds, then '|',
   -- then what the figure is based on - the last completed run on this
   -- database that changed enough rows to measure ('R-000002'), or 'default'
   -- for a default rate. A rough estimate, said as such wherever it is shown.
   FUNCTION estimate(p_dry_run_id IN NUMBER) RETURN VARCHAR2;

END anon_engine;
/

SHOW ERRORS


CREATE OR REPLACE PACKAGE BODY op.anon_engine AS

   -- ---------------------------------------------------------------- state --
   TYPE t_names IS TABLE OF VARCHAR2(30);
   TYPE t_flags IS TABLE OF VARCHAR2(1) INDEX BY VARCHAR2(30);

   -- The width an extended ROWID, written as text, needs.
   c_row_id_width CONSTANT PLS_INTEGER := 18;

   -- A bank identifier code (BIC): bank 4 letters or digits (ISO 9362:2014), country
   -- 2 letters, location 2 letters or digits, and an optional branch of 3. The
   -- letters are listed rather than ranged: a range follows the session's sort order.
   c_bic_shape CONSTANT VARCHAR2(200) :=
      '^[ABCDEFGHIJKLMNOPQRSTUVWXYZ0-9]{4}[ABCDEFGHIJKLMNOPQRSTUVWXYZ]{2}[ABCDEFGHIJKLMNOPQRSTUVWXYZ0-9]{2}([ABCDEFGHIJKLMNOPQRSTUVWXYZ0-9]{3})?$';
   -- A column whose value holds no letter or digit (a dash, a dot) has no
   -- bank in it: it is left as it is.
   c_has_alnum CONSTANT VARCHAR2(30) := '[A-Za-z0-9]';
   -- A primary office. Kept, as the legacy anonymization keeps it.
   c_bic_primary CONSTANT VARCHAR2(3) := 'XXX';

   TYPE t_bic_map IS TABLE OF VARCHAR2(80) INDEX BY VARCHAR2(1000);

   g_run_id                 NUMBER;
   g_mode                   VARCHAR2(10) := 'DRYRUN';
   g_dry_run                BOOLEAN      := TRUE;
   g_parallel_degree        PLS_INTEGER  := 4;
   g_fail_on_missing        BOOLEAN      := FALSE;
   g_approve_structure_only BOOLEAN      := TRUE;
   g_mask_master            VARCHAR2(1);
   g_mask_tx                VARCHAR2(1);

   -- The three switches of each category: 'Y' or 'N'.
   g_id   t_flags;
   g_desc t_flags;
   g_attr t_flags;

   g_count_ok          PLS_INTEGER := 0;
   g_count_noop        PLS_INTEGER := 0;
   g_count_skipped     PLS_INTEGER := 0;
   g_count_disabled    PLS_INTEGER := 0;
   g_count_review      PLS_INTEGER := 0;
   g_count_error       PLS_INTEGER := 0;
   g_rows_total        NUMBER      := 0;

   -- Preflight findings that make the run unsafe. Every one is also logged
   -- with status ERROR, so the full list is queryable afterwards.
   g_blocking          PLS_INTEGER := 0;

   -- Translations that could not be numbered (allocate_maps), for the check
   -- that says so.
   g_overflow          VARCHAR2(1000);

   -- The phase anon_progress shows now, and when it began.
   g_phase             VARCHAR2(20);
   g_phase_started     TIMESTAMP;

   -- Raised between two items once a stop was requested (request_stop).
   c_stopped           CONSTANT PLS_INTEGER := -20018;

   -- Batches (run_change, set_batches).
   --   g_batch_size      BATCH_SIZE: rows a batch reads; 0 = sized as they go
   --   g_batch_min_rows  BATCH_MIN_ROWS: smaller tables take one statement
   g_batch_size        NUMBER      := 0;
   g_batch_min_rows    NUMBER      := 100000;
   -- What one batch may cost, read once per run (read_budgets): bytes of
   -- undo and of redo, and the block size the undo is counted in.
   g_budget_undo       NUMBER;
   g_budget_redo       NUMBER;
   g_block_size        NUMBER;
   g_budget_text       VARCHAR2(400);
   -- Seconds a batch may take, so that the screen moves and a stop is soon.
   c_budget_seconds    CONSTANT NUMBER      := 60;
   -- The first batch of a table is at most this many blocks; none is fewer
   -- than the least.
   c_first_blocks      CONSTANT PLS_INTEGER := 1024;
   c_least_blocks      CONSTANT PLS_INTEGER := 8;
   -- Before a batch has measured them: the undo of one changed row, and the
   -- rows of a block of a table without statistics.
   c_undo_per_row      CONSTANT NUMBER      := 1000;
   c_rows_per_block    CONSTANT NUMBER      := 200;
   -- The most undo one changed row has taken so far in this run.
   g_undo_per_row      NUMBER;
   -- The extents of the table batched last (read_extents), in rowid order.
   TYPE t_extent  IS RECORD (obj NUMBER, fno NUMBER, block NUMBER, blocks NUMBER);
   TYPE t_extents IS TABLE OF t_extent INDEX BY PLS_INTEGER;
   g_ext_table         VARCHAR2(128);
   g_ext               t_extents;
   g_ext_blocks        NUMBER;
   g_ext_refused       VARCHAR2(400);
   -- The item worked on now (batch_reset): rows its statements changed and
   -- committed so far, those that got an X_ value, and its batches.
   g_part_rows         NUMBER      := 0;
   g_part_x            NUMBER;
   g_part_batches      PLS_INTEGER := 0;
   -- Batches of the whole run, and the items changed in batches.
   g_batches_run       PLS_INTEGER := 0;
   g_batched_items     PLS_INTEGER := 0;


   -- =========================================================================
   -- Helpers
   -- =========================================================================

   -- The five categories, in display order. The four party categories first.
   FUNCTION categories RETURN t_names IS
   BEGIN
      RETURN t_names('ENTITY', 'PORTFOLIO', 'COUNTERPARTY', 'UNCLASSIFIED_PARTY', 'BANK_ACCOUNT');
   END categories;


   -- No ELSE branch that returns a value: an unknown category must never be
   -- treated as one of the others.
   FUNCTION prefix_of(p_category IN VARCHAR2) RETURN VARCHAR2 IS
   BEGIN
      RETURN CASE p_category
                WHEN 'ENTITY'             THEN c_prefix_entity
                WHEN 'PORTFOLIO'          THEN c_prefix_portfolio
                WHEN 'COUNTERPARTY'       THEN c_prefix_counterparty
                WHEN 'UNCLASSIFIED_PARTY' THEN c_prefix_unclassified
                WHEN 'BANK_ACCOUNT'       THEN c_prefix_bank_account
             END;
   END prefix_of;


   FUNCTION label_of(p_category IN VARCHAR2) RETURN VARCHAR2 IS
   BEGIN
      RETURN CASE p_category
                WHEN 'ENTITY'             THEN 'Entity'
                WHEN 'PORTFOLIO'          THEN 'Portfolio'
                WHEN 'COUNTERPARTY'       THEN 'Counterparty'
                WHEN 'UNCLASSIFIED_PARTY' THEN 'Unclassified party'
                WHEN 'BANK_ACCOUNT'       THEN 'Bank account'
             END;
   END label_of;


   -- Whether any of the given categories has the switch on.
   FUNCTION any_on(p_flags IN t_flags, p_categories IN t_names) RETURN BOOLEAN IS
   BEGIN
      FOR i IN 1 .. p_categories.COUNT LOOP
         IF p_flags(p_categories(i)) = 'Y' THEN
            RETURN TRUE;
         END IF;
      END LOOP;
      RETURN FALSE;
   END any_on;


   FUNCTION party_categories RETURN t_names IS
   BEGIN
      RETURN t_names('ENTITY', 'PORTFOLIO', 'COUNTERPARTY', 'UNCLASSIFIED_PARTY');
   END party_categories;


   -- The categories a rule's inventory category can touch.
   FUNCTION categories_of(p_category IN VARCHAR2) RETURN t_names IS
   BEGIN
      IF p_category = 'PARTY' THEN
         RETURN party_categories;
      ELSIF p_category IN ('MIXED', 'NODE_ROLE') THEN
         RETURN categories;
      END IF;
      RETURN t_names(p_category);
   END categories_of;


   -- Log one step. Autonomous so entries are visible from another session while
   -- the run is still going, and survive a rollback of the work they describe.
   PROCEDURE log_step(
      p_phase   IN VARCHAR2,
      p_object  IN VARCHAR2,
      p_rule    IN VARCHAR2,
      p_status  IN VARCHAR2,
      p_rows    IN NUMBER   DEFAULT NULL,
      p_ms      IN NUMBER   DEFAULT NULL,
      p_message IN VARCHAR2 DEFAULT NULL,
      p_x_rows  IN NUMBER   DEFAULT NULL)
   IS
      PRAGMA AUTONOMOUS_TRANSACTION;
   BEGIN
      INSERT INTO anon_meta.anon_step_log
         (run_id, step_id, phase, object_name, rule, status, rows_affected, elapsed_ms, message, x_rows)
      VALUES
         (g_run_id, anon_meta.seq_step_log.NEXTVAL, p_phase, p_object, p_rule, p_status, p_rows, p_ms,
          SUBSTR(p_message, 1, 4000), p_x_rows);
      COMMIT;

      -- Preflight is logged but NOT counted. It reports on every inventory item
      -- before the work starts, and the apply phase then reports on the same
      -- items again: counting both would show every missing object twice.
      --
      -- The summary describes the WORK done, so it counts the phases that do
      -- work: MAPPING, NULL_OUT, CODE, DESCRIPTION, SELF_CODE, TRIGGERS.
      -- METADATA is the run's own bookkeeping, not work on the data.
      IF p_phase NOT IN ('PREFLIGHT', 'METADATA') THEN
         CASE p_status
            WHEN 'OK'       THEN g_count_ok       := g_count_ok + 1;
            WHEN 'NOOP'     THEN g_count_noop     := g_count_noop + 1;
            WHEN 'SKIPPED'  THEN g_count_skipped  := g_count_skipped + 1;
            WHEN 'DISABLED' THEN g_count_disabled := g_count_disabled + 1;
            WHEN 'REVIEW'   THEN g_count_review   := g_count_review + 1;
            WHEN 'ERROR'    THEN g_count_error    := g_count_error + 1;
            ELSE NULL;
         END CASE;

         -- REVIEW rows were deliberately NOT changed, so they are not work done.
         IF p_status <> 'REVIEW' THEN
            g_rows_total := g_rows_total + NVL(p_rows, 0);
         END IF;
      END IF;
   END log_step;


   PROCEDURE say(p_text IN VARCHAR2) IS
   BEGIN
      DBMS_OUTPUT.PUT_LINE(p_text);
   END say;


   -- Report one inventory item on screen in a fixed-width form so a long run
   -- stays readable.
   -- p_x_rows: how many of the rows got (or would get) an unclassified
   -- party's X_ value.
   PROCEDURE report(p_object IN VARCHAR2, p_status IN VARCHAR2, p_rows IN NUMBER DEFAULT NULL,
                    p_x_rows IN NUMBER DEFAULT NULL) IS
      v_detail VARCHAR2(80);
   BEGIN
      v_detail := CASE
                     WHEN p_status = 'OK'     THEN TO_CHAR(p_rows, 'FM999,999,999') || ' rows'
                     WHEN p_status = 'DRYRUN' THEN TO_CHAR(p_rows, 'FM999,999,999') || ' rows would change'
                     WHEN p_status = 'NOOP'   THEN 'no rows matched'
                     WHEN p_status = 'REVIEW' THEN TO_CHAR(p_rows, 'FM999,999,999') || ' rows left for review'
                     WHEN p_status = 'STOPPED' THEN TO_CHAR(NVL(p_rows, 0), 'FM999,999,999')
                                                 || ' rows, then stopped between two batches'
                     ELSE ''
                  END
               || CASE WHEN p_x_rows > 0 THEN ', ' || TO_CHAR(p_x_rows, 'FM999,999,999') || ' to X_' END;
      say('    ' || RPAD(SUBSTR(p_object, 1, 60), 62) || RPAD(p_status, 10) || v_detail);
   END report;


   -- A paragraph under a label, wrapped so a long reason stays readable in
   -- the run output and the log.
   PROCEDURE say_wrapped(p_indent IN PLS_INTEGER, p_label IN VARCHAR2, p_label_width IN PLS_INTEGER,
                         p_text IN VARCHAR2) IS
      c_width CONSTANT PLS_INTEGER := 100;
      v_room  PLS_INTEGER := c_width - p_indent - p_label_width;
      v_rest  VARCHAR2(4000) := TRIM(p_text);
      v_line  VARCHAR2(4000);
      v_cut   PLS_INTEGER;
      v_first BOOLEAN := TRUE;
   BEGIN
      WHILE v_rest IS NOT NULL LOOP
         IF LENGTH(v_rest) <= v_room THEN
            v_line := v_rest;
            v_rest := NULL;
         ELSE
            v_cut := INSTR(SUBSTR(v_rest, 1, v_room + 1), ' ', -1);
            IF v_cut <= 1 THEN
               v_cut := v_room + 1;
            END IF;
            v_line := RTRIM(SUBSTR(v_rest, 1, v_cut - 1));
            v_rest := LTRIM(SUBSTR(v_rest, v_cut));
         END IF;
         say(RPAD(' ', p_indent) || RPAD(CASE WHEN v_first THEN p_label ELSE ' ' END, p_label_width)
             || v_line);
         v_first := FALSE;
      END LOOP;
   END say_wrapped;


   -- A preflight finding that makes the run unsafe: logged, shown, counted.
   PROCEDURE block(p_object IN VARCHAR2, p_message IN VARCHAR2, p_rows IN NUMBER DEFAULT NULL) IS
   BEGIN
      g_blocking := g_blocking + 1;
      log_step('PREFLIGHT', p_object, NULL, 'ERROR', p_rows, NULL, p_message);
      say('    BLOCKED     ' || p_object);
      say('                ' || p_message);
   END block;


   -- One check made before anything changes, by name, met or not. Autonomous
   -- so that a refused run keeps its checks. p_seq orders them in the table
   -- the screen and the report show.
   PROCEDURE record_check(
      p_seq     IN NUMBER,
      p_code    IN VARCHAR2,
      p_title   IN VARCHAR2,
      p_needed  IN VARCHAR2,
      p_status  IN VARCHAR2,
      p_state   IN VARCHAR2,
      p_measure IN VARCHAR2,
      p_happens IN VARCHAR2 DEFAULT NULL,
      p_todo    IN VARCHAR2 DEFAULT NULL)
   IS
      PRAGMA AUTONOMOUS_TRANSACTION;
   BEGIN
      MERGE INTO anon_meta.anon_check c
      USING (SELECT g_run_id AS run_id, p_code AS code FROM dual) s
         ON (c.run_id = s.run_id AND c.code = s.code)
       WHEN MATCHED THEN UPDATE SET
            c.seq = p_seq, c.title = p_title, c.needed = p_needed, c.status = p_status,
            c.state = SUBSTR(p_state, 1, 60), c.measure = SUBSTR(p_measure, 1, 1000),
            c.what_happens = SUBSTR(p_happens, 1, 1000), c.what_to_do = SUBSTR(p_todo, 1, 1000),
            c.checked_at = SYSTIMESTAMP
       WHEN NOT MATCHED THEN INSERT
            (run_id, seq, code, title, needed, status, state, measure, what_happens, what_to_do)
            VALUES (g_run_id, p_seq, p_code, p_title, p_needed, p_status, SUBSTR(p_state, 1, 60),
                    SUBSTR(p_measure, 1, 1000), SUBSTR(p_happens, 1, 1000), SUBSTR(p_todo, 1, 1000));
      COMMIT;
   END record_check;


   -- Where the run is now (anon_meta.anon_progress), for a second session to
   -- read while the run works, and the same in the session's action
   -- (v$session.action). Autonomous: it never commits the run's own work.
   --   p_phase         PLAN | MAPPING | NULL_OUT | CODE | LABELS | DONE
   --   p_stage         what the engine does, in words
   --   p_done/p_total  items of the phase done, and planned
   --   p_object        the table or column worked on now
   --   p_weight...     the same weighed by table rows (table_weight)
   PROCEDURE progress(
      p_phase        IN VARCHAR2,
      p_stage        IN VARCHAR2,
      p_done         IN NUMBER   DEFAULT NULL,
      p_total        IN NUMBER   DEFAULT NULL,
      p_object       IN VARCHAR2 DEFAULT NULL,
      p_weight_done  IN NUMBER   DEFAULT NULL,
      p_weight       IN NUMBER   DEFAULT NULL,
      p_weight_total IN NUMBER   DEFAULT NULL)
   IS
      PRAGMA AUTONOMOUS_TRANSACTION;
   BEGIN
      IF g_run_id IS NULL THEN
         RETURN;
      END IF;
      IF g_phase IS NULL OR g_phase <> p_phase THEN
         g_phase         := p_phase;
         g_phase_started := SYSTIMESTAMP;
      END IF;

      MERGE INTO anon_meta.anon_progress p
      USING (SELECT g_run_id AS run_id FROM dual) s
         ON (p.run_id = s.run_id)
       WHEN MATCHED THEN UPDATE SET
            p.phase = p_phase, p.stage = SUBSTR(p_stage, 1, 100), p.items_done = p_done,
            p.items_total = p_total, p.object_name = SUBSTR(p_object, 1, 300),
            p.object_weight = p_weight, p.weight_done = p_weight_done, p.weight_total = p_weight_total,
            p.phase_started = g_phase_started, p.object_started = SYSTIMESTAMP,
            p.batch_no = NULL, p.batch_about = NULL, p.batch_rows = NULL, p.batch_blocks = NULL,
            p.batch_done = NULL, p.batch_started = NULL, p.batch_at = NULL,
            p.updated_at = SYSTIMESTAMP
       WHEN NOT MATCHED THEN INSERT
            (run_id, phase, stage, items_done, items_total, object_name, object_weight, weight_done,
             weight_total, phase_started, object_started, updated_at)
            VALUES (g_run_id, p_phase, SUBSTR(p_stage, 1, 100), p_done, p_total, SUBSTR(p_object, 1, 300),
                    p_weight, p_weight_done, p_weight_total, g_phase_started, SYSTIMESTAMP, SYSTIMESTAMP);
      COMMIT;

      DBMS_APPLICATION_INFO.SET_ACTION(SUBSTR(NVL(p_object, p_stage), 1, 64));
   END progress;


   -- Raises ORA-20018 once a stop was requested for this run (request_stop).
   -- Read between two items only, so every item is either done or not begun.
   PROCEDURE check_stop IS
      v_requested VARCHAR2(1);
   BEGIN
      SELECT MAX(stop_requested) INTO v_requested FROM anon_meta.anon_run WHERE run_id = g_run_id;
      IF v_requested = 'Y' THEN
         RAISE_APPLICATION_ERROR(c_stopped,
            'Stopped on request, between two columns. Every column done so far is complete.');
      END IF;
   END check_stop;


   FUNCTION column_exists(p_table IN VARCHAR2, p_column IN VARCHAR2) RETURN BOOLEAN IS
      v_count PLS_INTEGER;
   BEGIN
      SELECT COUNT(*) INTO v_count
        FROM all_tab_columns
       WHERE owner = 'OP'
         AND table_name  = UPPER(p_table)
         AND column_name = UPPER(p_column);
      RETURN v_count > 0;
   END column_exists;


   -- Deliberately resolved through all_tab_columns rather than all_tables: the
   -- inventory includes a few updatable views (vue_affilie_tiers,
   -- vue_affilie_compte), and all_tables does not list views, so an all_tables
   -- check would silently skip them.
   FUNCTION table_exists(p_table IN VARCHAR2) RETURN BOOLEAN IS
      v_count PLS_INTEGER;
   BEGIN
      SELECT COUNT(*) INTO v_count
        FROM all_tab_columns
       WHERE owner = 'OP' AND table_name = UPPER(p_table) AND ROWNUM = 1;
      RETURN v_count > 0;
   END table_exists;


   FUNCTION column_type(p_table IN VARCHAR2, p_column IN VARCHAR2) RETURN VARCHAR2 IS
      v_type VARCHAR2(128);
   BEGIN
      SELECT MAX(data_type) INTO v_type
        FROM all_tab_columns
       WHERE owner = 'OP' AND table_name = UPPER(p_table) AND column_name = UPPER(p_column);
      RETURN v_type;
   END column_type;


   FUNCTION in_unique_key(p_table VARCHAR2, p_column VARCHAR2) RETURN BOOLEAN IS
      v_count PLS_INTEGER;
   BEGIN
      SELECT COUNT(*) INTO v_count
        FROM all_ind_columns c
        JOIN all_indexes i ON i.owner = c.index_owner AND i.index_name = c.index_name
       WHERE c.table_owner = 'OP' AND c.table_name = UPPER(p_table)
         AND c.column_name = UPPER(p_column) AND i.uniqueness = 'UNIQUE';
      RETURN v_count > 0;
   END in_unique_key;


   -- The name of an inventory row in the log: table.column, and which row it is
   -- when the column carries several (each with a scope of its own).
   FUNCTION row_label(p_table IN VARCHAR2, p_column IN VARCHAR2, p_rule IN VARCHAR2,
                      p_category IN VARCHAR2) RETURN VARCHAR2 IS
      v_n PLS_INTEGER;
   BEGIN
      SELECT COUNT(*) INTO v_n
        FROM anon_meta.anon_inventory
       WHERE table_name = UPPER(p_table) AND column_name = UPPER(p_column);
      RETURN LOWER(p_table || '.' || p_column)
          || CASE WHEN v_n > 1
                  THEN ' [' || CASE WHEN p_rule = 'NULL_OUT' THEN 'free text'
                                    ELSE LOWER(p_category) END || ' rows]'
             END;
   END row_label;


   FUNCTION bank_group(p_table VARCHAR2, p_column VARCHAR2) RETURN VARCHAR2 DETERMINISTIC IS
   BEGIN
      IF p_table = 'COMPTE_BANQUE' AND p_column IN ('CODE_BBAN', 'NUMERO_BANQUE', 'NUMERO_GUICHET',
              'NUMERO_COMPTE', 'NUMERO_CLE', 'CLE_IBAN', 'SWIFT_TAG25') THEN RETURN 'MASTER'; END IF;
      IF p_table IN ('HISTO_OPERATION', 'IMPORT_OPERATION') AND p_column IN ('TIERS_IBAN_PAYS',
              'TIERS_IBAN_CLE', 'TIERS_IBAN_COMPTE', 'TIERS_RIB_BANQUE', 'TIERS_RIB_GUICHET',
              'TIERS_RIB_COMPTE', 'TIERS_RIB_CLE') THEN RETURN 'TRANSACTION'; END IF;
      -- The account numbers of bank statements (IRC_*) and of payment files
      -- staged in SPEC_* are copies of what the bank sent: the same choice as
      -- the counterparty IBAN/RIB of a transaction.
      IF (p_table = 'IRC_MESSAGE' AND p_column = 'ACCOUNT_SWIFT')
         OR (p_table = 'IRC_STATEMENT' AND p_column = 'ACCOUNT_SWIFT')
         OR (p_table = 'SPEC_REGLEMENT' AND p_column IN ('CPTY_BBAN', 'CPTY_CLE_IBAN', 'ENT_BBAN', 'ENT_CLE_IBAN'))
         OR (p_table = 'SPEC_AFB320_CSV' AND p_column IN ('CPTY_BBAN', 'CPTY_CLE_IBAN'))
         OR (p_table = 'SPEC_AFB160_CSV' AND p_column IN ('ENT_BBAN', 'CPTY_BBAN'))
         OR (p_table = 'SPEC_REGLEMENT_AFB160' AND p_column IN ('NUMERO_GUICHET_DO', 'NUMERO_COMPTE_DO',
              'NUMERO_BANQUE_DO', 'NUM_GUICHET_BENEF', 'NUM_COMPTE_BENEF', 'NUM_BANQUE_BENEF'))
         OR (p_table = 'SPEC_REGLEMENT_AFB320' AND p_column IN ('ID_CPT_DEBIT3', 'ID_CPT_BENEF4'))
      THEN RETURN 'TRANSACTION'; END IF;
      RETURN NULL;
   END bank_group;

   FUNCTION detail_off(p_table VARCHAR2, p_column VARCHAR2) RETURN BOOLEAN IS
      v_group VARCHAR2(12) := bank_group(p_table, p_column);
   BEGIN
      RETURN (v_group = 'MASTER' AND g_mask_master = 'N')
          OR (v_group = 'TRANSACTION' AND g_mask_tx = 'N');
   END detail_off;

   FUNCTION bank_value(p_id VARCHAR2, p_column VARCHAR2, p_country VARCHAR2, p_layout VARCHAR2 DEFAULT NULL)
      RETURN VARCHAR2 DETERMINISTIC IS
      v_seq     VARCHAR2(7);
      v_rib     VARCHAR2(23);
      v_country VARCHAR2(100) := UPPER(TRIM(p_country));
      v_bban    VARCHAR2(4000);
      v_char    VARCHAR2(4);
      v_class   PLS_INTEGER;
      v_rank    NUMBER;
      v_base    PLS_INTEGER;
      v_mod     PLS_INTEGER := 0;
      v_input   VARCHAR2(4010);
   BEGIN
      IF p_id IS NULL OR NOT REGEXP_LIKE(p_id, '^CB_[0-9]{7}$', 'c') THEN
         RAISE_APPLICATION_ERROR(-20014, 'Account details require a planned CB_ translation.');
      END IF;
      v_seq := SUBSTR(p_id, 4);
      v_rib := '99' || SUBSTR(v_seq,1,3) || '9' || SUBSTR(v_seq,4,4) || LPAD(v_seq,11,'0');
      v_rib := v_rib || TO_CHAR(97 - MOD(TO_NUMBER(v_rib || '00'),97),'FM00');
      v_bban := v_rib;
      -- Encode the account sequence, not the original account number. Only the
      -- layout influences the foreign BBAN; applying this again gives the same value.
      IF p_column IN ('CODE_BBAN','CLE_IBAN') AND NVL(v_country,'?') <> 'FR'
         AND p_layout IS NOT NULL AND NOT REGEXP_LIKE(p_layout,'^[0-9]{23}$','c') THEN
         v_rank := TO_NUMBER(v_seq);
         v_bban := NULL;
         FOR i IN REVERSE 1..LENGTH(p_layout) LOOP
            v_char := SUBSTR(p_layout,i,1);
            IF REGEXP_LIKE(v_char,'^[a-zA-Z]$','c') THEN
               v_class := CASE WHEN REGEXP_LIKE(v_char,'^[a-z]$','c') THEN ASCII('a') ELSE ASCII('A') END;
               v_base := 26;
            ELSIF v_char IN (' ', '-', '/', '.') THEN
               v_bban := v_char || v_bban;
               CONTINUE;
            ELSE
               v_class := ASCII('0');
               v_base := 10;
            END IF;
            v_bban := CHR(v_class + MOD(v_rank + MOD(i*7,v_base),v_base)) || v_bban;
            v_rank := TRUNC(v_rank/v_base);
         END LOOP;
         -- A very short or separator-only layout cannot encode this ID.
         IF v_rank > 0 OR NOT REGEXP_LIKE(v_bban,'[0-9A-Za-z]','c') THEN v_bban := v_rib; END IF;
      END IF;
      CASE p_column
         WHEN 'NUMERO_BANQUE'  THEN RETURN SUBSTR(v_rib,1,5);
         WHEN 'NUMERO_GUICHET' THEN RETURN SUBSTR(v_rib,6,5);
         WHEN 'NUMERO_COMPTE'  THEN RETURN SUBSTR(v_rib,11,11);
         WHEN 'NUMERO_CLE'     THEN RETURN SUBSTR(v_rib,22,2);
         WHEN 'CODE_BBAN'      THEN RETURN v_bban;
         WHEN 'CLE_IBAN' THEN
            -- An account with no real two-letter country (blank, or a placeholder
            -- such as '..' or '__') has no valid IBAN to keep valid. Its check
            -- digits are computed for the private-use country ZZ: still a
            -- deterministic two-digit value of the account's own replacement,
            -- and the run is not stopped by one account in the client's data.
            IF v_country IS NULL OR NOT REGEXP_LIKE(v_country,'^[A-Z]{2}$','c') THEN
               v_country := 'ZZ';
            END IF;
            -- ISO 13616: process digits incrementally (the expanded IBAN can exceed 38 digits).
            v_input := REGEXP_REPLACE(UPPER(v_bban),'[^A-Z0-9]') || v_country || '00';
            FOR i IN 1..LENGTH(v_input) LOOP
               v_char := SUBSTR(v_input,i,1);
               IF v_char BETWEEN '0' AND '9' THEN
                  v_mod := MOD(v_mod*10 + TO_NUMBER(v_char),97);
               ELSE
                  v_mod := MOD(v_mod*100 + ASCII(v_char)-ASCII('A')+10,97);
               END IF;
            END LOOP;
            RETURN TO_CHAR(98-v_mod,'FM00');
         ELSE RAISE_APPLICATION_ERROR(-20014, 'Not a derived bank-account field.');
      END CASE;
   END bank_value;


   -- PARALLEL hint, but only where it pays. Missing statistics are treated as
   -- "probably big" - the tables that matter here are the ones nobody has
   -- gathered stats on recently.
   FUNCTION parallel_hint(p_table IN VARCHAR2) RETURN VARCHAR2 IS
      v_rows NUMBER;
   BEGIN
      IF g_parallel_degree <= 1 THEN
         RETURN '';
      END IF;

      SELECT MAX(num_rows) INTO v_rows
        FROM all_tables
       WHERE owner = 'OP' AND table_name = UPPER(p_table);

      IF v_rows IS NULL OR v_rows >= c_parallel_threshold THEN
         RETURN '/*+ PARALLEL(' || g_parallel_degree || ') */ ';
      END IF;
      RETURN '';
   END parallel_hint;


   FUNCTION elapsed_ms(p_start IN NUMBER) RETURN NUMBER IS
   BEGIN
      -- DBMS_UTILITY.GET_TIME counts hundredths of a second.
      RETURN (DBMS_UTILITY.GET_TIME - p_start) * 10;
   END elapsed_ms;


   FUNCTION n(p IN NUMBER) RETURN VARCHAR2 IS
   BEGIN
      RETURN TO_CHAR(NVL(p, 0), 'FM999,999,999');
   END n;


   -- "1 code has", "3 codes have": a count with the words that agree with it.
   FUNCTION counted(p IN NUMBER, p_one IN VARCHAR2, p_many IN VARCHAR2) RETURN VARCHAR2 IS
   BEGIN
      RETURN n(p) || ' ' || CASE WHEN p = 1 THEN p_one ELSE p_many END;
   END counted;


   -- How much of a phase's work one table is, for its progress: its rows as
   -- the optimizer statistics know them, plus 1. A table without statistics
   -- counts as 10,000 rows; one that is not here, or a view, as 1. The phase
   -- totals in apply_inventory weigh tables the same way.
   FUNCTION table_weight(p_table IN VARCHAR2) RETURN NUMBER IS
      v_rows NUMBER;
      v_n    PLS_INTEGER;
   BEGIN
      SELECT MAX(num_rows), COUNT(*) INTO v_rows, v_n
        FROM all_tables
       WHERE owner = 'OP' AND table_name = UPPER(p_table);
      IF v_n = 0 THEN
         RETURN 1;
      END IF;
      RETURN NVL(v_rows, 10000) + 1;
   END table_weight;


   -- Width of the widest replacement a rule with this inventory category can
   -- write. A party column holds E_/P_/T_/X_ values, an account column CB_. A
   -- BIC replacement has the length of the value it replaces: it always fits.
   FUNCTION needed_width(p_category IN VARCHAR2) RETURN PLS_INTEGER IS
      v_party   PLS_INTEGER := GREATEST(LENGTH(c_prefix_entity), LENGTH(c_prefix_portfolio),
                                        LENGTH(c_prefix_counterparty), LENGTH(c_prefix_unclassified))
                               + c_code_digits;
      v_account PLS_INTEGER := LENGTH(c_prefix_bank_account) + c_code_digits;
   BEGIN
      RETURN CASE
                WHEN p_category LIKE 'BIC%' THEN 0
                WHEN p_category = 'BANK_ACCOUNT' THEN v_account
                WHEN p_category IN ('PARTY', 'ENTITY', 'PORTFOLIO', 'COUNTERPARTY',
                                    'UNCLASSIFIED_PARTY') THEN v_party
                ELSE GREATEST(v_party, v_account)
             END;
   END needed_width;


   -- =========================================================================
   -- Batches
   -- =========================================================================
   --
   -- A big table is changed in batches: successive ranges of its rows by
   -- rowid, one statement and one COMMIT each, so that the undo tablespace
   -- holds one batch of a column at a time, never the whole column. (One
   -- UPDATE of a column of 110 million rows filled 30 GB of undo, failed, and
   -- took hours to roll back.) What a batch changed stays committed: a stop or
   -- a failure leaves the column part done, and a new run finishes it - each
   -- statement changes only what still has to change.
   --
   -- Each batch is sized from what the one before cost - its undo, its redo
   -- and its time - against three budgets read once per run (read_budgets):
   --   undo  a quarter of what the undo tablespace can hold, with every row of
   --         the range counted as changing, so that a range full of values
   --         after a range of NULLs still fits
   --   redo  half the smallest online redo log, as the purge tool sizes its
   --         batches
   --   time  60 seconds, so that the screen moves and a stop comes soon
   -- The first batch of a table is at most 1,024 blocks, each next one at most
   -- four times the one before. BATCH_SIZE fixes the rows a batch reads
   -- instead (the undo budget still caps it). A batch the undo tablespace
   -- cannot hold after all (ORA-30036) is undone by Oracle and done again a
   -- quarter as big, every later batch sized for a quarter of the undo.
   --
   -- One statement, as before, for a dry run (it only counts), a view, an
   -- index-organized or clustered table (no rowid ranges), and a table with
   -- fewer rows than BATCH_MIN_ROWS.

   -- 1.5 GB, 512 MB: a size in words.
   FUNCTION size_text(p_bytes IN NUMBER) RETURN VARCHAR2 IS
   BEGIN
      IF p_bytes IS NULL THEN
         RETURN 'unknown';
      ELSIF p_bytes >= 1073741824 THEN
         RETURN TO_CHAR(ROUND(p_bytes / 1073741824, 1), 'FM999,990.0') || ' GB';
      END IF;
      RETURN TO_CHAR(ROUND(p_bytes / 1048576), 'FM999,990') || ' MB';
   END size_text;


   -- What one batch may cost (see above), read once per run. A figure the
   -- session cannot read - no grant, or an undo tablespace the container
   -- shares - takes a default: 512 MB of undo, 128 MB of redo, 8 KB blocks.
   PROCEDURE read_budgets IS
      v_block   VARCHAR2(100);
      v_undo_ts VARCHAR2(128);
      v_undo    NUMBER;
      v_log     NUMBER;
   BEGIN
      IF g_block_size IS NOT NULL THEN
         RETURN;
      END IF;
      BEGIN
         EXECUTE IMMEDIATE
            'SELECT MAX(CASE WHEN name = ''db_block_size'' THEN value END),'
         || '       MAX(CASE WHEN name = ''undo_tablespace'' THEN value END)'
         || '  FROM v$parameter WHERE name IN (''db_block_size'', ''undo_tablespace'')'
            INTO v_block, v_undo_ts;
         EXECUTE IMMEDIATE
            'SELECT SUM(CASE WHEN autoextensible = ''YES'' THEN GREATEST(maxbytes, bytes) ELSE bytes END)'
         || '  FROM dba_data_files WHERE tablespace_name = :t'
            INTO v_undo USING v_undo_ts;
      EXCEPTION
         WHEN OTHERS THEN
            NULL;
      END;
      BEGIN
         EXECUTE IMMEDIATE 'SELECT MIN(bytes) FROM v$log' INTO v_log;
      EXCEPTION
         WHEN OTHERS THEN
            NULL;
      END;
      g_block_size  := NVL(TO_NUMBER(v_block), 8192);
      g_budget_undo := NVL(NULLIF(v_undo, 0) / 4, 512 * 1048576);
      g_budget_redo := NVL(NULLIF(v_log, 0) / 2, 128 * 1048576);
      g_budget_text := 'undo ' || size_text(g_budget_undo)
                    || CASE WHEN v_undo > 0 THEN ' (a quarter of ' || v_undo_ts || ', ' || size_text(v_undo) || ')'
                            ELSE ' (the undo tablespace could not be read)' END
                    || ', redo ' || size_text(g_budget_redo)
                    || CASE WHEN v_log > 0 THEN ' (half a ' || size_text(v_log) || ' online log)'
                            ELSE ' (the online logs could not be read)' END
                    || ', ' || c_budget_seconds || ' s';
   END read_budgets;


   -- The rowid of row p_row of block p_block of file p_fno (relative) of the
   -- object p_obj (data object id). A bigfile tablespace has one file, number
   -- 1024 in dba_extents, and 32-bit block numbers: the file bits of its
   -- rowids are the top bits of the block number.
   FUNCTION rowid_at(p_obj IN NUMBER, p_fno IN NUMBER, p_block IN NUMBER, p_row IN NUMBER) RETURN ROWID IS
   BEGIN
      IF p_fno = 1024 THEN
         RETURN DBMS_ROWID.ROWID_CREATE(1, p_obj, TRUNC(p_block / 4194304), MOD(p_block, 4194304), p_row);
      END IF;
      RETURN DBMS_ROWID.ROWID_CREATE(1, p_obj, p_fno, p_block, p_row);
   END rowid_at;


   -- The undo the run's open transaction holds, in bytes; NULL when the
   -- session cannot read it.
   FUNCTION undo_held RETURN NUMBER IS
      v NUMBER;
   BEGIN
      EXECUTE IMMEDIATE
         'SELECT NVL(MAX(t.used_ublk), 0) FROM v$transaction t JOIN v$session s ON s.taddr = t.addr'
      || ' WHERE s.sid = TO_NUMBER(SYS_CONTEXT(''USERENV'', ''SID''))'
         INTO v;
      RETURN v * g_block_size;
   EXCEPTION
      WHEN OTHERS THEN
         RETURN NULL;
   END undo_held;


   -- The redo the run's session has written so far, in bytes; NULL when the
   -- session cannot read it.
   FUNCTION redo_written RETURN NUMBER IS
      v NUMBER;
   BEGIN
      EXECUTE IMMEDIATE
         'SELECT MAX(m.value) FROM v$mystat m JOIN v$statname n ON n.statistic# = m.statistic#'
      || ' WHERE n.name = ''redo size'''
         INTO v;
      RETURN v;
   EXCEPTION
      WHEN OTHERS THEN
         RETURN NULL;
   END redo_written;


   -- The extents of a table in rowid order - by object (a partition is one),
   -- file and block - into g_ext; none for a view, an index-organized table or
   -- a cluster. Kept for the next item of the same table.
   PROCEDURE read_extents(p_table IN VARCHAR2) IS
      TYPE t_nums IS TABLE OF NUMBER;
      v_obj    t_nums;
      v_fno    t_nums;
      v_block  t_nums;
      v_blocks t_nums;
   BEGIN
      IF g_ext_table = UPPER(p_table) THEN
         RETURN;
      END IF;
      g_ext.DELETE;
      g_ext_blocks := 0;
      g_ext_table  := UPPER(p_table);
      BEGIN
         EXECUTE IMMEDIATE
            'SELECT o.data_object_id, e.relative_fno, e.block_id, e.blocks'
         || '  FROM dba_extents e'
         || '  JOIN dba_objects o ON o.owner = e.owner AND o.object_name = e.segment_name'
         || '   AND o.object_type = e.segment_type'
         || '   AND NVL(o.subobject_name, ''-'') = NVL(e.partition_name, ''-'')'
         || ' WHERE e.owner = ''OP'' AND e.segment_name = :t'
         || '   AND e.segment_type IN (''TABLE'', ''TABLE PARTITION'', ''TABLE SUBPARTITION'')'
         || ' ORDER BY o.data_object_id, e.relative_fno, e.block_id'
            BULK COLLECT INTO v_obj, v_fno, v_block, v_blocks
            USING UPPER(p_table);
      EXCEPTION
         WHEN OTHERS THEN
            -- dba_extents not readable (10_create_metadata_schema.sql grants
            -- it): one statement per table, as before - said once.
            IF g_ext_refused IS NULL THEN
               g_ext_refused := SUBSTR(SQLERRM, 1, 400);
               say('    NOTE: big tables are changed in one statement each: dba_extents cannot be read ('
                   || g_ext_refused || ')');
               log_step('METADATA', 'batches', NULL, 'NOOP', NULL, NULL,
                        'one statement per table: dba_extents cannot be read: ' || g_ext_refused);
            END IF;
            RETURN;
      END;
      FOR i IN 1 .. v_obj.COUNT LOOP
         g_ext(i).obj    := v_obj(i);
         g_ext(i).fno    := v_fno(i);
         g_ext(i).block  := v_block(i);
         g_ext(i).blocks := v_blocks(i);
         g_ext_blocks    := g_ext_blocks + v_blocks(i);
      END LOOP;
   END read_extents;


   -- An item begins: nothing of it done yet.
   PROCEDURE batch_reset IS
   BEGIN
      g_part_rows    := 0;
      g_part_x       := NULL;
      g_part_batches := 0;
   END batch_reset;


   -- How an item was changed, for its step: in how many batches.
   FUNCTION batch_note RETURN VARCHAR2 IS
   BEGIN
      RETURN CASE WHEN g_part_batches > 1 THEN 'in ' || n(g_part_batches) || ' batches' END;
   END batch_note;


   -- What an item that failed had done, for its step: the batches before the
   -- error are committed.
   FUNCTION failed_note RETURN VARCHAR2 IS
   BEGIN
      RETURN CASE WHEN g_part_rows > 0
                  THEN ' (' || n(g_part_rows) || ' rows of ' || counted(g_part_batches, 'batch', 'batches')
                    || ' before it are committed; a new run finishes the column)' END;
   END failed_note;


   -- Where the batches of the item are, for a second session (anon_progress),
   -- as a batch begins: the batch, about how many the item takes, the rows
   -- changed so far, and the blocks read so far of all. The first batch
   -- (none read yet) sets when the batches began. Autonomous, as progress.
   -- Not DBMS_APPLICATION_INFO.SET_SESSION_LONGOPS: on Oracle 21c it gave
   -- back no row to call again with, so each call began a row of
   -- v$session_longops of its own and none grew.
   PROCEDURE batch_progress(p_no IN NUMBER, p_about IN NUMBER, p_rows IN NUMBER,
                            p_done IN NUMBER, p_blocks IN NUMBER) IS
      PRAGMA AUTONOMOUS_TRANSACTION;
   BEGIN
      UPDATE anon_meta.anon_progress
         SET batch_no = p_no, batch_about = p_about, batch_rows = p_rows,
             batch_blocks = p_blocks, batch_done = p_done,
             batch_started = CASE WHEN p_done = 0 OR batch_started IS NULL THEN SYSTIMESTAMP ELSE batch_started END,
             batch_at = SYSTIMESTAMP, updated_at = SYSTIMESTAMP
       WHERE run_id = g_run_id;
      COMMIT;
   END batch_progress;

   -- The batches of the item ended, before its row is logged: a second
   -- session then never counts their rows twice, in the row and here.
   PROCEDURE batch_clear IS
      PRAGMA AUTONOMOUS_TRANSACTION;
   BEGIN
      UPDATE anon_meta.anon_progress
         SET batch_no = NULL, batch_about = NULL, batch_rows = NULL, batch_blocks = NULL, batch_done = NULL,
             batch_started = NULL, batch_at = NULL, updated_at = SYSTIMESTAMP
       WHERE run_id = g_run_id;
      COMMIT;
   END batch_clear;


   -- The hint of a statement over p_table: PARALLEL where it pays
   -- (parallel_hint), and ROWID(t) for a batch, so that the batch reads the
   -- blocks of its range and no others. One comment: Oracle reads the first.
   FUNCTION statement_hint(p_table IN VARCHAR2, p_parallel IN BOOLEAN, p_batch IN BOOLEAN) RETURN VARCHAR2 IS
      v_hint VARCHAR2(100);
   BEGIN
      IF p_parallel AND parallel_hint(p_table) IS NOT NULL THEN
         v_hint := 'PARALLEL(' || g_parallel_degree || ')';
      END IF;
      IF p_batch THEN
         v_hint := LTRIM(v_hint || ' ROWID(t)');
      END IF;
      RETURN CASE WHEN v_hint IS NOT NULL THEN '/*+ ' || v_hint || ' */ ' END;
   END statement_hint;


   -- Runs the change p_sql over p_table - in one statement, or batch after
   -- batch (see above) - and returns the rows it changed. In p_sql, {HINT}
   -- becomes the statement's hint (statement_hint), and {RANGE} either
   -- nothing or " AND t.ROWID BETWEEN :lo AND :hi": p_sql puts it where the
   -- range of a batch belongs, after a condition on the table's alias t.
   --   p_object     the item, for the screen (v$session_longops)
   --   p_returning  "RETURNING <count> INTO :x": the counts are added up in
   --                g_part_x - NULL where Oracle refuses the clause (a view
   --                with an INSTEAD OF trigger)
   --   p_mask       bound to :m and :m2, ahead of the range
   --   p_parallel   whether the statement may take a PARALLEL hint
   -- Each statement is committed, and its rows added to g_part_rows as it is:
   -- a caller that fails or stops knows what is done.
   FUNCTION run_change(
      p_table     IN VARCHAR2,
      p_object    IN VARCHAR2,
      p_sql       IN VARCHAR2,
      p_returning IN VARCHAR2 DEFAULT NULL,
      p_mask      IN VARCHAR2 DEFAULT NULL,
      p_parallel  IN BOOLEAN  DEFAULT TRUE) RETURN NUMBER
   IS
      e_undo_full EXCEPTION;
      PRAGMA EXCEPTION_INIT(e_undo_full, -30036);
      e_returning_unsupported EXCEPTION;
      PRAGMA EXCEPTION_INIT(e_returning_unsupported, -22816);

      v_sql      VARCHAR2(32767);
      v_count_x  BOOLEAN     := p_returning IS NOT NULL;
      v_batched  BOOLEAN;
      v_n        NUMBER;
      v_x        NUMBER;
      v_rows     NUMBER      := 0;
      v_nrows    NUMBER;
      v_nblocks  NUMBER;
      v_tables   PLS_INTEGER;
      -- What the batches of this item cost: undo of a changed row (the most),
      -- rows of a block, redo and seconds of a block (the last batch).
      v_upr      NUMBER;
      v_rpb      NUMBER;
      v_redo_pb  NUMBER;
      v_secs_pb  NUMBER;
      -- Where the batches are: extent, blocks into it, blocks done.
      v_i        PLS_INTEGER := 1;
      v_k        NUMBER      := 0;
      v_done     NUMBER      := 0;
      v_batch    PLS_INTEGER := 0;
      v_want     NUMBER;
      v_about    NUMBER;
      -- One batch.
      v_lo       ROWID;
      v_hi       ROWID;
      v_take     NUMBER;
      v_end_i    PLS_INTEGER;
      v_end_k    NUMBER;
      v_t0       NUMBER;
      v_r0       NUMBER;
      v_r1       NUMBER;
      v_undo     NUMBER;
      v_full     BOOLEAN;
      v_stop     VARCHAR2(1);

      -- One statement: over the range [v_lo, v_hi], or over the table.
      PROCEDURE execute_it(p_batch IN BOOLEAN) IS
      BEGIN
         v_x := NULL;
         IF v_count_x THEN
            IF p_batch THEN
               EXECUTE IMMEDIATE v_sql || p_returning USING v_lo, v_hi RETURNING INTO v_x;
            ELSE
               EXECUTE IMMEDIATE v_sql || p_returning RETURNING INTO v_x;
            END IF;
         ELSIF p_mask IS NOT NULL THEN
            IF p_batch THEN
               EXECUTE IMMEDIATE v_sql USING p_mask, p_mask, v_lo, v_hi;
            ELSE
               EXECUTE IMMEDIATE v_sql USING p_mask, p_mask;
            END IF;
         ELSIF p_batch THEN
            EXECUTE IMMEDIATE v_sql USING v_lo, v_hi;
         ELSE
            EXECUTE IMMEDIATE v_sql;
         END IF;
         v_n := SQL%ROWCOUNT;
      END execute_it;

      -- What the statement changed, now committed.
      PROCEDURE add_up IS
      BEGIN
         v_rows      := v_rows + v_n;
         g_part_rows := g_part_rows + v_n;
         IF v_count_x THEN
            g_part_x := NVL(g_part_x, 0) + NVL(v_x, 0);
         END IF;
      END add_up;

      -- The blocks a batch may have: the undo budget with every row of the
      -- range changing; then BATCH_SIZE, or the redo and time budgets by what
      -- the last batch cost.
      FUNCTION size_by_budget RETURN NUMBER IS
         v NUMBER := g_budget_undo / (NVL(v_upr, NVL(g_undo_per_row, c_undo_per_row)) * v_rpb);
      BEGIN
         IF g_batch_size > 0 THEN
            v := LEAST(v, g_batch_size / v_rpb);
         ELSE
            IF v_redo_pb > 0 THEN
               v := LEAST(v, g_budget_redo / v_redo_pb);
            END IF;
            IF v_secs_pb > 0 THEN
               v := LEAST(v, c_budget_seconds / v_secs_pb);
            END IF;
         END IF;
         RETURN GREATEST(c_least_blocks, FLOOR(v));
      END size_by_budget;

      -- About how many batches p_left blocks take: the next one p_next blocks,
      -- each after it up to four times the one before, none over the budget.
      FUNCTION batches_for(p_left IN NUMBER, p_next IN NUMBER) RETURN NUMBER IS
         v_cap  NUMBER := size_by_budget;
         v_size NUMBER := LEAST(GREATEST(p_next, 1), v_cap);
         v_left NUMBER := p_left;
         v_more NUMBER := 0;
      BEGIN
         WHILE v_left > 0 AND v_size < v_cap LOOP
            v_more := v_more + 1;
            v_left := v_left - v_size;
            v_size := LEAST(v_cap, v_size * 4);
         END LOOP;
         RETURN v_more + CASE WHEN v_left > 0 THEN CEIL(v_left / v_size) ELSE 0 END;
      END batches_for;

      -- The range of v_want blocks from where the batches are (v_i, v_k),
      -- within one object: into v_lo, v_hi and v_take, and where the next
      -- batch begins into v_end_i, v_end_k.
      PROCEDURE take_range IS
         v_obj  NUMBER      := g_ext(v_i).obj;
         v_j    PLS_INTEGER := v_i;
         v_off  NUMBER      := v_k;
         v_room NUMBER;
         v_fno  NUMBER;
         v_last NUMBER;
      BEGIN
         v_lo   := rowid_at(v_obj, g_ext(v_j).fno, g_ext(v_j).block + v_off, 0);
         v_take := 0;
         LOOP
            v_room := g_ext(v_j).blocks - v_off;
            v_fno  := g_ext(v_j).fno;
            IF v_want - v_take < v_room THEN
               v_off  := v_off + (v_want - v_take);
               v_last := g_ext(v_j).block + v_off - 1;
               v_take := v_want;
               EXIT;
            END IF;
            v_take := v_take + v_room;
            v_last := g_ext(v_j).block + g_ext(v_j).blocks - 1;
            v_j    := v_j + 1;
            v_off  := 0;
            EXIT WHEN v_take >= v_want OR v_j > g_ext.COUNT;
            EXIT WHEN g_ext(v_j).obj <> v_obj;
         END LOOP;
         v_hi    := rowid_at(v_obj, v_fno, v_last, 32767);
         v_end_i := v_j;
         v_end_k := v_off;
      END take_range;
   BEGIN
      SELECT MAX(num_rows), MAX(blocks), COUNT(*) INTO v_nrows, v_nblocks, v_tables
        FROM all_tables
       WHERE owner = 'OP' AND table_name = UPPER(p_table);
      -- A table without statistics: its rows as its blocks could hold them
      -- (c_rows_per_block a block), on the high side.
      IF v_tables > 0 AND v_nrows IS NULL THEN
         SELECT SUM(blocks) * c_rows_per_block INTO v_nrows
           FROM user_segments
          WHERE segment_name = UPPER(p_table) AND segment_type IN ('TABLE', 'TABLE PARTITION', 'TABLE SUBPARTITION');
         v_nrows := NVL(v_nrows, 0);
      END IF;
      v_batched := NOT g_dry_run AND v_tables > 0 AND v_nrows >= g_batch_min_rows;
      IF v_batched THEN
         read_budgets;
         read_extents(p_table);
         v_batched := g_ext.COUNT > 0;
      END IF;

      IF NOT v_batched THEN
         v_sql := REPLACE(REPLACE(p_sql, '{HINT}', statement_hint(p_table, p_parallel, FALSE)), '{RANGE}');
         BEGIN
            execute_it(FALSE);
         EXCEPTION
            WHEN e_returning_unsupported THEN
               -- A view with an INSTEAD OF trigger takes no RETURNING clause.
               -- The failed statement changed nothing: again, without it.
               v_count_x := FALSE;
               execute_it(FALSE);
         END;
         COMMIT;
         add_up;
         RETURN v_rows;
      END IF;

      g_batched_items := g_batched_items + 1;
      v_rpb  := CASE WHEN v_nrows > 0 AND v_nblocks > 0 THEN v_nrows / v_nblocks ELSE c_rows_per_block END;
      v_sql  := REPLACE(REPLACE(p_sql, '{HINT}', statement_hint(p_table, p_parallel, TRUE)),
                        '{RANGE}', ' AND t.ROWID BETWEEN :lo AND :hi');
      v_want := size_by_budget;
      IF g_batch_size = 0 THEN
         v_want := LEAST(v_want, c_first_blocks);
      END IF;

      WHILE v_i <= g_ext.COUNT LOOP
         take_range;
         v_batch := v_batch + 1;
         v_about := v_batch + batches_for(g_ext_blocks - v_done - v_take, v_take * 4);
         batch_progress(v_batch, v_about, g_part_rows, v_done, g_ext_blocks);
         v_t0   := DBMS_UTILITY.GET_TIME;
         v_r0   := redo_written;
         v_full := FALSE;
         BEGIN
            execute_it(TRUE);
         EXCEPTION
            WHEN e_undo_full THEN
               IF v_take <= c_least_blocks THEN
                  RAISE;
               END IF;
               v_full := TRUE;
         END;

         IF v_full THEN
            -- The undo tablespace could not hold this batch after all, and
            -- Oracle has undone it. The same range again, a quarter as big;
            -- every later batch sized for a quarter of the undo.
            ROLLBACK;
            g_budget_undo := g_budget_undo / 4;
            v_want  := GREATEST(c_least_blocks, FLOOR(v_take / 4));
            v_batch := v_batch - 1;
            say('    ' || p_object || ': the undo tablespace could not hold a batch of ' || n(v_take)
                || ' blocks; again in batches of ' || n(v_want));
         ELSE
            v_undo := undo_held;
            COMMIT;
            v_r1 := redo_written;
            add_up;
            g_part_batches := g_part_batches + 1;
            g_batches_run  := g_batches_run + 1;
            v_done := v_done + v_take;
            v_i    := v_end_i;
            v_k    := v_end_k;

            -- What the batch cost. Undo is counted in blocks: a batch that
            -- changed few rows says nothing of the undo of one.
            IF v_n > 0 AND v_undo >= 16 * g_block_size THEN
               v_upr          := GREATEST(NVL(v_upr, 0), v_undo / v_n);
               g_undo_per_row := GREATEST(NVL(g_undo_per_row, 0), v_undo / v_n);
            END IF;
            v_rpb     := GREATEST(v_rpb, v_n / v_take);
            v_redo_pb := CASE WHEN v_r1 > v_r0 THEN (v_r1 - v_r0) / v_take END;
            v_secs_pb := GREATEST(DBMS_UTILITY.GET_TIME - v_t0, 0) / 100 / v_take;
            EXIT WHEN v_i > g_ext.COUNT;

            -- A stop asked for is read here too, between two batches.
            SELECT MAX(stop_requested) INTO v_stop FROM anon_meta.anon_run WHERE run_id = g_run_id;
            IF v_stop = 'Y' THEN
               RAISE_APPLICATION_ERROR(c_stopped,
                  'Stopped on request in ' || p_object || ', after batch ' || v_batch || ' of about ' || v_about
               || '. What its batches changed is committed; a new run finishes it.');
            END IF;

            v_want := size_by_budget;
            IF g_batch_size = 0 THEN
               v_want := LEAST(v_want, v_take * 4);
            END IF;
         END IF;
      END LOOP;
      batch_clear;
      RETURN v_rows;
   EXCEPTION
      WHEN OTHERS THEN
         -- Stopped or failed between two batches: the caller logs the rows
         -- they committed.
         IF v_batched THEN
            batch_clear;
         END IF;
         RAISE;
   END run_change;


   PROCEDURE set_batches(p_size IN VARCHAR2 DEFAULT NULL, p_min_rows IN VARCHAR2 DEFAULT NULL) IS
      -- A whole number, or nothing (or AUTO) for the default; anything else
      -- is an error rather than a quiet default.
      FUNCTION whole(p_value IN VARCHAR2, p_name IN VARCHAR2, p_default IN NUMBER) RETURN NUMBER IS
         v VARCHAR2(100) := UPPER(TRIM(p_value));
      BEGIN
         IF v IS NULL OR v = 'AUTO' THEN
            RETURN p_default;
         ELSIF REGEXP_LIKE(v, '^[0-9]{1,12}$') THEN
            RETURN TO_NUMBER(v);
         END IF;
         RAISE_APPLICATION_ERROR(-20014,
            p_name || ' must be a whole number, not "' || SUBSTR(p_value, 1, 30) || '". Nothing has been changed.');
      END whole;
   BEGIN
      g_batch_size     := whole(p_size, 'BATCH_SIZE', 0);
      g_batch_min_rows := whole(p_min_rows, 'BATCH_MIN_ROWS', 100000);
      IF g_dry_run THEN
         RETURN;
      END IF;
      read_budgets;
      say('  Batches ............. ' || CASE WHEN g_batch_size > 0 THEN n(g_batch_size) || ' rows each'
                                          ELSE 'sized as they go' END
          || ', for tables of ' || n(g_batch_min_rows) || ' rows or more');
      say('                        each at most ' || g_budget_text);
      log_step('METADATA', 'batches', NULL, 'OK', NULL, NULL,
               CASE WHEN g_batch_size > 0 THEN n(g_batch_size) || ' rows each' ELSE 'sized as they go' END
            || ', tables of ' || n(g_batch_min_rows) || ' rows or more; each at most ' || g_budget_text);
   END set_batches;


   -- =========================================================================
   -- Lifecycle
   -- =========================================================================

   PROCEDURE configure(
      p_mode                   IN VARCHAR2,
      p_entity                 IN VARCHAR2 DEFAULT 'Y',
      p_portfolio              IN VARCHAR2 DEFAULT 'Y',
      p_counterparty           IN VARCHAR2 DEFAULT 'Y',
      p_unclassified           IN VARCHAR2 DEFAULT 'Y',
      p_bank_account           IN VARCHAR2 DEFAULT 'Y',
      p_entity_desc            IN VARCHAR2 DEFAULT 'Y',
      p_portfolio_desc         IN VARCHAR2 DEFAULT 'Y',
      p_counterparty_desc      IN VARCHAR2 DEFAULT 'Y',
      p_unclassified_desc      IN VARCHAR2 DEFAULT 'Y',
      p_bank_account_desc      IN VARCHAR2 DEFAULT 'Y',
      p_entity_attr            IN VARCHAR2 DEFAULT 'Y',
      p_portfolio_attr         IN VARCHAR2 DEFAULT 'Y',
      p_counterparty_attr      IN VARCHAR2 DEFAULT 'Y',
      p_unclassified_attr      IN VARCHAR2 DEFAULT 'Y',
      p_bank_account_attr      IN VARCHAR2 DEFAULT 'Y',
      p_parallel_degree        IN VARCHAR2 DEFAULT '4',
      p_fail_on_missing        IN VARCHAR2 DEFAULT 'N',
      p_approve_structure_only IN VARCHAR2 DEFAULT 'Y',
      p_mask_master_details    IN VARCHAR2 DEFAULT NULL,
      p_mask_tx_details        IN VARCHAR2 DEFAULT NULL)
   IS
      -- A value that is neither yes nor no is an error, not a quiet "no". A
      -- typo in a masking switch must not turn the masking off.
      FUNCTION flag(p_value IN VARCHAR2, p_name IN VARCHAR2, p_default IN VARCHAR2) RETURN VARCHAR2 IS
         v VARCHAR2(30) := UPPER(TRIM(p_value));
      BEGIN
         IF v IS NULL THEN
            RETURN p_default;
         ELSIF v IN ('Y', 'YES', 'TRUE', '1', 'O', 'OUI') THEN
            RETURN 'Y';
         ELSIF v IN ('N', 'NO', 'FALSE', '0', 'NON') THEN
            RETURN 'N';
         END IF;
         RAISE_APPLICATION_ERROR(-20014,
            p_name || ' must be y or n, not "' || SUBSTR(p_value, 1, 30) || '". Nothing has been changed.');
      END flag;
   BEGIN
      g_mode    := CASE WHEN UPPER(p_mode) = 'EXECUTE' THEN 'EXECUTE' ELSE 'DRYRUN' END;
      g_dry_run := (g_mode = 'DRYRUN');

      -- Three independent switches per category. Renaming identifiers is no
      -- longer a master switch: with ANONYMIZE_ENTITY=n and the description
      -- and attribute switches y, entity labels and attributes are still
      -- masked - with the entity's safe mapped value, never its original code.
      g_id('ENTITY')               := flag(p_entity,            'ANONYMIZE_ENTITY',                         'Y');
      g_id('PORTFOLIO')            := flag(p_portfolio,         'ANONYMIZE_PORTFOLIO',                      'Y');
      g_id('COUNTERPARTY')         := flag(p_counterparty,      'ANONYMIZE_COUNTERPARTY',                   'Y');
      g_id('UNCLASSIFIED_PARTY')   := flag(p_unclassified,      'ANONYMIZE_UNCLASSIFIED_PARTY',             'Y');
      g_id('BANK_ACCOUNT')         := flag(p_bank_account,      'ANONYMIZE_BANK_ACCOUNT',                   'Y');

      g_desc('ENTITY')             := flag(p_entity_desc,       'ANONYMIZE_ENTITY_DESCRIPTION',             'Y');
      g_desc('PORTFOLIO')          := flag(p_portfolio_desc,    'ANONYMIZE_PORTFOLIO_DESCRIPTION',          'Y');
      g_desc('COUNTERPARTY')       := flag(p_counterparty_desc, 'ANONYMIZE_COUNTERPARTY_DESCRIPTION',       'Y');
      g_desc('UNCLASSIFIED_PARTY') := flag(p_unclassified_desc, 'ANONYMIZE_UNCLASSIFIED_PARTY_DESCRIPTION', 'Y');
      g_desc('BANK_ACCOUNT')       := flag(p_bank_account_desc, 'ANONYMIZE_BANK_ACCOUNT_DESCRIPTION',       'Y');

      g_attr('ENTITY')             := flag(p_entity_attr,       'ANONYMIZE_ENTITY_ATTRIBUTES',              'Y');
      g_attr('PORTFOLIO')          := flag(p_portfolio_attr,    'ANONYMIZE_PORTFOLIO_ATTRIBUTES',           'Y');
      g_attr('COUNTERPARTY')       := flag(p_counterparty_attr, 'ANONYMIZE_COUNTERPARTY_ATTRIBUTES',        'Y');
      g_attr('UNCLASSIFIED_PARTY') := flag(p_unclassified_attr, 'ANONYMIZE_UNCLASSIFIED_PARTY_ATTRIBUTES',  'Y');
      g_attr('BANK_ACCOUNT')       := flag(p_bank_account_attr, 'ANONYMIZE_BANK_ACCOUNT_ATTRIBUTES',        'Y');

      BEGIN
         g_parallel_degree := GREATEST(1, LEAST(32, TO_NUMBER(NVL(TRIM(p_parallel_degree), '4'))));
      EXCEPTION
         WHEN VALUE_ERROR THEN
            RAISE_APPLICATION_ERROR(-20014,
               'PARALLEL_DEGREE must be a number, not "' || SUBSTR(p_parallel_degree, 1, 30)
            || '". Nothing has been changed.');
      END;

      g_fail_on_missing        := flag(p_fail_on_missing, 'FAIL_ON_MISSING_OBJECT', 'N') = 'Y';
      -- Allowed unless refused: a w_compte_banque node with no compte_banque
      -- row is a bank account by default.
      g_approve_structure_only := flag(p_approve_structure_only,
                                       'APPROVE_STRUCTURE_ONLY_ACCOUNTS', 'Y') = 'Y';
      g_mask_master := flag(p_mask_master_details, 'MASK_BANK_ACCOUNT_DETAILS', NULL);
      g_mask_tx     := flag(p_mask_tx_details, 'MASK_TRANSACTION_BANK_DETAILS', NULL);
      IF g_mask_master IS NULL OR g_mask_tx IS NULL THEN
         RAISE_APPLICATION_ERROR(-20014, 'Both bank identifier choices are required (y/n).');
      END IF;
   END configure;


   PROCEDURE start_run IS
      v_cats  t_names := categories;
      v_cat   VARCHAR2(30);
      v_i     VARCHAR2(1);
      v_d     VARCHAR2(1);
      v_a     VARCHAR2(1);
      v_id    VARCHAR2(200);
      v_desc  VARCHAR2(200);
      v_attr  VARCHAR2(200);
      v_on    PLS_INTEGER := 0;
      v_config VARCHAR2(2000);

      PROCEDURE add(p_list IN OUT VARCHAR2, p_value IN VARCHAR2) IS
      BEGIN
         p_list := CASE WHEN p_list IS NULL THEN p_value ELSE p_list || ',' || p_value END;
      END add;
   BEGIN
      FOR i IN 1 .. v_cats.COUNT LOOP
         IF g_id(v_cats(i))   = 'Y' THEN add(v_id,   v_cats(i)); v_on := v_on + 1; END IF;
         IF g_desc(v_cats(i)) = 'Y' THEN add(v_desc, v_cats(i)); v_on := v_on + 1; END IF;
         IF g_attr(v_cats(i)) = 'Y' THEN add(v_attr, v_cats(i)); v_on := v_on + 1; END IF;
      END LOOP;

      SELECT anon_meta.seq_anon_run.NEXTVAL INTO g_run_id FROM dual;

      -- Built in PL/SQL: a BOOLEAN cannot appear inside a SQL statement before
      -- Oracle 23.
      v_config := '{"identifiers":"'  || v_id
               || '","descriptions":"' || v_desc
               || '","attributes":"'   || v_attr
               || '","parallel":'       || g_parallel_degree
               || ',"fail_on_missing":"' || CASE WHEN g_fail_on_missing THEN 'Y' ELSE 'N' END
               || '","approve_structure_only_accounts":"'
               || CASE WHEN g_approve_structure_only THEN 'Y' ELSE 'N' END
               || '","mask_bank_account_details":"' || g_mask_master
               || '","mask_transaction_bank_details":"' || g_mask_tx || '"}';

      INSERT INTO anon_meta.anon_run (run_id, run_mode, status, db_name, os_user, config_json, tool_version)
      VALUES (g_run_id, g_mode, 'RUNNING',
              SYS_CONTEXT('USERENV', 'DB_NAME'),
              SYS_CONTEXT('USERENV', 'OS_USER'),
              v_config, c_version);

      -- The session names the run, so that a second session can find it in
      -- v$session - and the progress of a long statement in
      -- v$session_longops.
      DBMS_APPLICATION_INFO.SET_MODULE('ANON R-' || LPAD(g_run_id, 6, '0'), 'starting');
      g_phase := NULL;

      -- The switches in a form SQL can join to: the plan, the verifier and the
      -- report all read what THIS run used.
      FOR i IN 1 .. v_cats.COUNT LOOP
         v_cat := v_cats(i);
         v_i   := g_id(v_cat);
         v_d   := g_desc(v_cat);
         v_a   := g_attr(v_cat);
         INSERT INTO anon_meta.anon_run_setting (run_id, category, id_on, desc_on, attr_on)
         VALUES (g_run_id, v_cat, v_i, v_d, v_a);
      END LOOP;
      COMMIT;

      say('');
      say('  Run id .............. ' || g_run_id);
      say('  Mode ................ ' || g_mode ||
          CASE WHEN g_dry_run THEN '   (no changes will be made)' ELSE '' END);
      say('');
      say('  Category                    Rename IDs   Descriptions   Attributes');
      say('  --------------------------  -----------  -------------  ----------');
      FOR i IN 1 .. v_cats.COUNT LOOP
         say('  ' || RPAD(label_of(v_cats(i)) || ' (' || prefix_of(v_cats(i)) || ')', 28)
                  || RPAD(LOWER(g_id(v_cats(i))), 13) || RPAD(LOWER(g_desc(v_cats(i))), 15)
                  || LOWER(g_attr(v_cats(i))));
      END LOOP;
      say('  Free text (NULL_OUT)        always - not affected by any switch');
      say('');
      say('  Parallel degree ..... ' || g_parallel_degree);
      say('  Structure-only accounts approved ... '
          || CASE WHEN g_approve_structure_only THEN 'y' ELSE 'n' END);
      say('');

      -- The three switches of a category are independent: ANONYMIZE_<CATEGORY>=n
      -- does not switch off its descriptions and attributes. Said on every run
      -- where it applies, so that nobody reads more into the n than it does.
      FOR i IN 1 .. v_cats.COUNT LOOP
         IF g_id(v_cats(i)) = 'N' AND (g_desc(v_cats(i)) = 'Y' OR g_attr(v_cats(i)) = 'Y') THEN
            say('  NOTE  ANONYMIZE_' || v_cats(i) || '=n switches off ONLY the renaming of');
            say('        identifiers. Its descriptions and attributes are still anonymized, because');
            say('        their own switches are y. To leave everything of this category');
            say('        untouched, set all three switches to n.');
            say('');
         END IF;
      END LOOP;

      IF v_on = 0 THEN
         say('  NOTE  Every switch is n. Only free text (NULL_OUT) will be erased, and the');
         say('        verification result can be no better than INCOMPLETE.');
         say('');
      END IF;
   END start_run;


   PROCEDURE finish_run(p_status IN VARCHAR2, p_error IN VARCHAR2 DEFAULT NULL) IS
   BEGIN
      UPDATE anon_meta.anon_run
         SET status      = p_status,
             finished_at = SYSTIMESTAMP,
             error_text  = SUBSTR(p_error, 1, 4000)
       WHERE run_id = g_run_id;
      COMMIT;
      progress('DONE', LOWER(p_status));
      DBMS_APPLICATION_INFO.SET_MODULE(NULL, NULL);
   END finish_run;


   FUNCTION current_run_id RETURN NUMBER IS
   BEGIN
      RETURN g_run_id;
   END current_run_id;


   FUNCTION tool_version RETURN VARCHAR2 IS
   BEGIN
      RETURN c_version;
   END tool_version;


   PROCEDURE request_stop(p_run_id IN NUMBER) IS
   BEGIN
      UPDATE anon_meta.anon_run
         SET stop_requested = 'Y'
       WHERE run_id = p_run_id AND status = 'RUNNING';
      IF SQL%ROWCOUNT = 0 THEN
         RAISE_APPLICATION_ERROR(-20019, 'Run ' || p_run_id || ' is not running: nothing to stop.');
      END IF;
      COMMIT;
   END request_stop;


   -- =========================================================================
   -- Preflight, part 1 - the inventory against the data dictionary
   -- =========================================================================

   PROCEDURE check_inventory(p_missing OUT PLS_INTEGER) IS
      v_missing_table  PLS_INTEGER := 0;
      v_missing_column PLS_INTEGER := 0;
      v_too_narrow     PLS_INTEGER := 0;
      v_wrong_type     PLS_INTEGER := 0;
      v_unmaskable     PLS_INTEGER := 0;
      v_derive_bad     PLS_INTEGER := 0;
      v_no_country     PLS_INTEGER := 0;
      v_masked         PLS_INTEGER := 0;
      v_bad_scope      PLS_INTEGER := 0;
      v_ok             PLS_INTEGER := 0;
      v_width          PLS_INTEGER;
      v_type           VARCHAR2(30);
      v_nullable       VARCHAR2(1);
      v_needed         PLS_INTEGER;
      v_object         VARCHAR2(300);
      v_tables_absent  PLS_INTEGER;
      -- The first columns of each finding, named in its check.
      v_unfit          VARCHAR2(1000);
      v_masked_names   VARCHAR2(1000);
      v_measure        VARCHAR2(1000);

      PROCEDURE note(p_list IN OUT VARCHAR2, p_name IN VARCHAR2) IS
      BEGIN
         IF p_list IS NULL THEN
            p_list := p_name;
         ELSIF LENGTH(p_list) < 300 THEN
            p_list := p_list || ', ' || p_name;
         ELSIF SUBSTR(p_list, -5) <> ', ...' THEN
            p_list := p_list || ', ...';
         END IF;
      END note;
   BEGIN
      -- Every inventory row is processed by its rule. There is no exception for
      -- narrow columns or short values: a column listed in the inventory is a
      -- column someone decided holds client data. A control
      -- field that must not be touched is left OUT of the inventory, where the
      -- decision is visible - not guessed from its width.
      FOR r IN (SELECT table_name, column_name, rule, category, row_scope, pipe_domain
                  FROM anon_meta.anon_inventory
                 ORDER BY seq) LOOP

         v_object := row_label(r.table_name, r.column_name, r.rule, r.category);

         IF NOT table_exists(r.table_name) THEN
            v_missing_table := v_missing_table + 1;
            log_step('PREFLIGHT', v_object, r.rule, 'SKIPPED', NULL, NULL, 'table not found');
            CONTINUE;
         ELSIF NOT column_exists(r.table_name, r.column_name) THEN
            v_missing_column := v_missing_column + 1;
            log_step('PREFLIGHT', v_object, r.rule, 'SKIPPED', NULL, NULL, 'column not found');
            CONTINUE;
         END IF;

         SELECT MAX(char_length), MAX(data_type), MAX(nullable)
           INTO v_width, v_type, v_nullable
           FROM all_tab_columns
          WHERE owner = 'OP'
            AND table_name  = UPPER(r.table_name)
            AND column_name = UPPER(r.column_name);

         IF detail_off(r.table_name, r.column_name) THEN
            CONTINUE;
         ELSIF r.rule = 'DERIVE' THEN
            v_needed := CASE r.column_name WHEN 'CODE_BBAN' THEN 23 WHEN 'NUMERO_COMPTE' THEN 11
                          WHEN 'NUMERO_GUICHET' THEN 5 WHEN 'NUMERO_BANQUE' THEN 5 ELSE 2 END;
            IF v_type NOT IN ('VARCHAR2','CHAR','NVARCHAR2','NCHAR') OR v_width < v_needed THEN
               v_derive_bad := v_derive_bad + 1;
               note(v_unfit, v_object || ' (synthetic bank details do not fit)');
               log_step('PREFLIGHT', v_object, r.rule, 'ERROR', NULL, NULL, 'synthetic bank details do not fit');
            ELSE
               v_ok := v_ok + 1;
               IF r.column_name = 'CLE_IBAN' THEN
                  -- Not a reason to stop: bank_value gives such an account a key
                  -- computed for the placeholder country ZZ. Counted, and said.
                  DECLARE
                     v_count NUMBER;
                     v_sql VARCHAR2(1000) := 'SELECT COUNT(*) FROM op.compte_banque WHERE cle_iban IS NOT NULL';
                  BEGIN
                     IF column_exists('COMPTE_BANQUE','CODE_PAYSISO') THEN
                        v_sql := v_sql || ' AND (TRIM(code_paysiso) IS NULL OR NOT REGEXP_LIKE(UPPER(TRIM(code_paysiso)), ''^[A-Z]{2}$'', ''c''))';
                     END IF;
                     EXECUTE IMMEDIATE v_sql INTO v_count;
                     IF v_count > 0 THEN
                        v_no_country := v_count;
                        log_step('PREFLIGHT', v_object, r.rule, 'OK', NULL, NULL,
                                 v_count || ' account(s) have IBAN check digits and no valid two-letter country: '
                              || 'their check digits are computed for the placeholder country ZZ. No originals are printed.');
                     END IF;
                  END;
               END IF;
            END IF;
         ELSIF r.rule IN ('CODE', 'DESCRIPTION', 'SELF_CODE') THEN
            -- A column that receives a generated identifier has to be able to
            -- hold one: character typed, and wide enough for the widest value
            -- its domain can produce. Checked here so that a mismatch stops
            -- the run before anything changes, not with ORA-12899 or
            -- ORA-01722 partway through it.
            v_needed := needed_width(r.category);

            -- A value joined by | holds the replacement of each part.
            IF r.rule = 'CODE' AND r.pipe_domain IS NOT NULL THEN
               v_needed := v_needed + 1 + needed_width(CASE r.pipe_domain WHEN 'ACCOUNT' THEN 'BANK_ACCOUNT'
                                                                          ELSE 'PARTY' END);
            END IF;

            -- DESCRIPTION and SELF_CODE find their owner through the table's
            -- code column, so an older schema without one cannot support them.
            IF r.rule IN ('DESCRIPTION', 'SELF_CODE')
               AND NOT column_exists(r.table_name, 'code') THEN
               v_missing_column := v_missing_column + 1;
               log_step('PREFLIGHT', v_object, r.rule, 'SKIPPED', NULL, NULL,
                        'table has no code column to find the owning identity');

            ELSIF v_type NOT IN ('VARCHAR2', 'CHAR', 'NVARCHAR2', 'NCHAR') THEN
               v_wrong_type := v_wrong_type + 1;
               note(v_unfit, v_object || ' (' || v_type || ')');
               log_step('PREFLIGHT', v_object, r.rule, 'ERROR', NULL, NULL,
                        'column is ' || v_type || '; a generated identifier is text');
               say('    WRONG TYPE  ' || v_object || '  (' || v_type || ')');

            ELSIF v_width < v_needed THEN
               v_too_narrow := v_too_narrow + 1;
               note(v_unfit, v_object || ' (' || v_width || ' characters)');
               log_step('PREFLIGHT', v_object, r.rule, 'ERROR', NULL, NULL,
                        'column holds ' || v_width || ' chars; ' || r.rule || ' ' || r.category
                     || ' writes values of up to ' || v_needed || '. Correct the inventory rule or '
                     || 'the schema - the column is not skipped and the value is never truncated.');
               say('    TOO NARROW  ' || v_object || '  (' || v_type || '(' || v_width || ') < '
                   || v_needed || ')');

            ELSE
               v_ok := v_ok + 1;
            END IF;

         ELSE
            -- NULL_OUT. A nullable column is emptied. A NOT NULL character
            -- column is overwritten with the marker, cut to its width - which
            -- removes the content as surely as emptying it, so it is said
            -- nowhere but in the log. A NOT NULL column of any other type has
            -- no valid masking value: it is not skipped and it is not reported
            -- clean - the run does not start.
            IF v_nullable = 'N' AND v_type NOT IN ('VARCHAR2', 'CHAR', 'NVARCHAR2', 'NCHAR') THEN
               v_unmaskable := v_unmaskable + 1;
               note(v_unfit, v_object || ' (NOT NULL ' || v_type || ')');
               log_step('PREFLIGHT', v_object, r.rule, 'ERROR', NULL, NULL,
                        'NOT NULL ' || v_type || ' - it can be neither emptied nor anonymized. Remove it '
                     || 'from the inventory with a recorded decision, or change the schema.');
               say('    NOT TEXT    ' || v_object || '  (NOT NULL ' || v_type || ')');
            ELSE
               IF v_nullable = 'N' THEN
                  v_masked := v_masked + 1;
                  IF in_unique_key(r.table_name, r.column_name) AND v_width >= c_row_id_width THEN
                     note(v_masked_names, v_object || ' (unique key: the row''s own id)');
                     log_step('PREFLIGHT', v_object, r.rule, 'OK', NULL, NULL,
                              'NOT NULL and part of a unique key - overwritten with the row''s own id '
                           || 'instead of emptied');
                  ELSE
                     note(v_masked_names, v_object);
                     log_step('PREFLIGHT', v_object, r.rule, 'OK', NULL, NULL,
                              'NOT NULL - overwritten with ''' || SUBSTR(c_mask_text, 1, v_width)
                           || ''' instead of emptied');
                  END IF;
               END IF;
               v_ok := v_ok + 1;
            END IF;
         END IF;

         -- [only-where: ...] names a table and columns of its own, and
         -- [only-if: ...] a column. Tried here, once, so that a name that does
         -- not exist on this instance stops the run before anything changes
         -- rather than partway through.
         IF r.rule IN ('CODE', 'NULL_OUT') AND r.row_scope IS NOT NULL THEN
            BEGIN
               EXECUTE IMMEDIATE 'SELECT COUNT(*) FROM op.' || r.table_name || ' t WHERE '
                              || r.row_scope || ' AND ROWNUM = 1'
                  INTO v_needed;
            EXCEPTION
               WHEN OTHERS THEN
                  v_bad_scope := v_bad_scope + 1;
                  note(v_unfit, v_object || ' (scope cannot be applied)');
                  log_step('PREFLIGHT', v_object, r.rule, 'ERROR', NULL, NULL,
                           'its [only-where: ...] or [only-if: ...] cannot be applied here: ' || SQLERRM);
                  say('    NO SCOPE    ' || v_object || '  (' || SQLERRM || ')');
            END;
         END IF;
      END LOOP;

      say('    resolved .......... ' || v_ok);
      say('    missing tables .... ' || v_missing_table);
      say('    missing columns ... ' || v_missing_column);
      say('    too narrow ........ ' || v_too_narrow);
      say('    wrong type ........ ' || v_wrong_type);
      say('    cannot be emptied . ' || (v_unmaskable + v_derive_bad));
      IF v_bad_scope > 0 THEN
         say('    scope invalid ..... ' || v_bad_scope || '   ([only-where: ...] or [only-if: ...] cannot be applied)');
      END IF;
      say('');

      g_blocking := g_blocking + v_too_narrow + v_wrong_type + v_unmaskable + v_derive_bad + v_bad_scope;
      p_missing  := v_missing_table + v_missing_column;

      -- The checks. Column names only.
      IF v_too_narrow + v_wrong_type + v_unmaskable + v_derive_bad + v_bad_scope = 0 THEN
         record_check(5, 'REPLACEMENTS_FIT', 'Replacements fit their columns', 'REQUIRED', 'MET', 'ok',
                      counted(v_ok, 'column', 'columns') || ' checked; the widest replacement has '
                   || needed_width('MIXED') || ' characters');
      ELSE
         v_measure := RTRIM(
              CASE WHEN v_too_narrow > 0 THEN counted(v_too_narrow, 'column too narrow', 'columns too narrow') || ', ' END
           || CASE WHEN v_wrong_type > 0 THEN counted(v_wrong_type, 'column not of a character type', 'columns not of a character type') || ', ' END
           || CASE WHEN v_unmaskable > 0 THEN counted(v_unmaskable, 'NOT NULL free-text column that is not text', 'NOT NULL free-text columns that are not text') || ', ' END
           || CASE WHEN v_derive_bad > 0 THEN counted(v_derive_bad, 'bank-detail column that cannot hold its synthetic values', 'bank-detail columns that cannot hold their synthetic values') || ', ' END
           || CASE WHEN v_bad_scope  > 0 THEN counted(v_bad_scope, 'scope that cannot be applied', 'scopes that cannot be applied') || ', ' END,
              ', ');
         record_check(5, 'REPLACEMENTS_FIT', 'Replacements fit their columns', 'REQUIRED', 'NOT_MET', 'NOT MET',
                      v_measure || ': ' || v_unfit,
                      'A value that does not fit its column would stop the run partway, or the column would '
                   || 'keep its client data.',
                      'Correct the rule of these columns in config/inventory_op_custom.csv, or the schema. '
                   || 'report.txt lists each one.');
      END IF;

      IF v_masked = 0 THEN
         record_check(7, 'FREE_TEXT_NOT_NULL', 'Free text that cannot be emptied', 'INFO', 'MET', 'none',
                      'every free-text column can be emptied');
      ELSE
         record_check(7, 'FREE_TEXT_NOT_NULL', 'Free text that cannot be emptied', 'INFO', 'NOTE',
                      v_masked || CASE WHEN v_masked = 1 THEN ' column' ELSE ' columns' END,
                      v_masked_names || CASE WHEN v_masked = 1 THEN ' is' ELSE ' are' END
                   || ' NOT NULL: overwritten with ' || c_mask_text || ' instead of emptied');
      END IF;

      SELECT COUNT(DISTINCT i.table_name) INTO v_tables_absent
        FROM anon_meta.anon_inventory i
       WHERE NOT EXISTS (SELECT 1 FROM all_tab_columns c
                          WHERE c.owner = 'OP' AND c.table_name = i.table_name);
      IF p_missing = 0 THEN
         record_check(8, 'INVENTORY_PRESENT', 'Inventory objects in this database',
                      CASE WHEN g_fail_on_missing THEN 'REQUIRED' ELSE 'OPTIONAL' END, 'MET', 'all here',
                      'every table and column of the inventory is in this database');
      ELSE
         v_measure := counted(p_missing, 'item of the inventory is', 'items of the inventory are') || ' not in this database: '
                   || v_tables_absent || CASE WHEN v_tables_absent = 1 THEN ' table' ELSE ' tables' END
                   || ' and ' || v_missing_column
                   || CASE WHEN v_missing_column = 1 THEN ' column' ELSE ' columns' END
                   || ' of tables that are here.';
         IF g_fail_on_missing THEN
            record_check(8, 'INVENTORY_PRESENT', 'Inventory objects in this database', 'REQUIRED', 'NOT_MET',
                         'NOT MET', v_measure,
                         'FAIL_ON_MISSING_OBJECT=y: a run does not start while an inventory object is missing.',
                         'Check that this is the database you meant; or set FAIL_ON_MISSING_OBJECT=n to skip '
                      || 'what is not here.');
         ELSE
            record_check(8, 'INVENTORY_PRESENT', 'Inventory objects in this database', 'OPTIONAL', 'NOTE',
                         p_missing || ' not here',
                         v_measure || ' They are skipped (FAIL_ON_MISSING_OBJECT=n).');
         END IF;
      END IF;

      -- Recorded only when there are such accounts: a note, never a reason to stop.
      IF v_no_country > 0 THEN
         record_check(9, 'IBAN_KEY_NO_COUNTRY', 'Accounts with no valid country', 'INFO', 'NOTE',
                      counted(v_no_country, 'account', 'accounts'),
                      counted(v_no_country, 'account has', 'accounts have')
                   || ' IBAN check digits but no valid two-letter country (blank, or a placeholder such as .. or __): '
                   || 'their check digits are computed for the placeholder country ZZ.');
      END IF;
   END check_inventory;


   -- =========================================================================
   -- Preflight, part 2 - the identity plan
   -- =========================================================================

   -- Codes found only in references: the values of a CODE,PARTY or
   -- CODE,BANK_ACCOUNT column that are no identity of the column's domain -
   -- the codes of master rows deleted in the past (a deal still names a bank
   -- account closed and removed years ago). Recorded per column with the rows
   -- that hold them; capture_identities then captures them like any other
   -- identity, found only in references.
   --
   -- Not read for them:
   --   a column whose notes say [no-harvest] - it holds other codes as well
   --   the rows outside the column's [only-where: ...]
   --   a blank value, or one longer than the master's own code column: no
   --     deleted master can have had it
   --   a replacement already in code_map - an earlier run's work
   --   a CHAR column: its blank padding would make 'ABC  ' a code of its own
   PROCEDURE harvest_references IS
      v_domain VARCHAR2(10);
      v_width  PLS_INTEGER;
      v_known  VARCHAR2(1000);
      v_type   VARCHAR2(128);
      v_col    VARCHAR2(140);
   BEGIN
      DELETE FROM anon_meta.reference_harvest
       WHERE run_id = g_run_id
          OR run_id <> NVL((SELECT MAX(run_id) FROM anon_meta.anon_run
                             WHERE run_mode = 'EXECUTE' AND status = 'COMPLETED'), -1);

      FOR r IN (SELECT table_name, column_name, category, row_scope, pipe_domain
                  FROM anon_meta.anon_inventory
                 WHERE rule = 'CODE' AND category IN ('PARTY', 'BANK_ACCOUNT') AND harvest = 'Y'
                 ORDER BY seq) LOOP
         CONTINUE WHEN NOT column_exists(r.table_name, r.column_name);

         v_type := column_type(r.table_name, r.column_name);
         IF v_type NOT IN ('VARCHAR2', 'NVARCHAR2') THEN
            log_step('PREFLIGHT', 'references: ' || LOWER(r.table_name || '.' || r.column_name), 'CODE',
                     'SKIPPED', NULL, NULL, v_type || ' column - not read for codes found only in references');
            CONTINUE;
         END IF;

         v_col := 't.' || r.column_name;
         IF r.category = 'PARTY' THEN
            v_domain := 'PARTY';
            SELECT MAX(char_length) INTO v_width
              FROM all_tab_columns WHERE owner = 'OP' AND table_name = 'TIERS' AND column_name = 'CODE';
            v_known := ' AND NOT EXISTS (SELECT 1 FROM op.tiers m WHERE m.code = ' || v_col || ')'
                    || ' AND NOT EXISTS (SELECT 1 FROM op.structure s WHERE s.code = ' || v_col
                    || '                    AND s.ecran = ''w_tiers'')';
         ELSE
            v_domain := 'ACCOUNT';
            SELECT MAX(char_length) INTO v_width
              FROM all_tab_columns WHERE owner = 'OP' AND table_name = 'COMPTE_BANQUE' AND column_name = 'CODE';
            v_known := ' AND NOT EXISTS (SELECT 1 FROM op.compte_banque m WHERE m.code = ' || v_col || ')'
                    || ' AND NOT EXISTS (SELECT 1 FROM op.structure s WHERE s.code = ' || v_col
                    || '                    AND s.ecran = ''w_compte_banque'')';
         END IF;

         EXECUTE IMMEDIATE
            'INSERT INTO anon_meta.reference_harvest (run_id, domain, old_code, table_name, column_name, n_rows)'
         || ' SELECT :run_id, :domain, ' || v_col || ', :tab, :col, COUNT(*)'
         || '   FROM op.' || r.table_name || ' t'
         || '  WHERE TRIM(' || v_col || ') IS NOT NULL'
         || '    AND LENGTH(' || v_col || ') <= :width'
         || CASE WHEN r.row_scope IS NOT NULL THEN ' AND ' || r.row_scope END
         -- A value joined by | holds two codes: it is not the code of a deleted
         -- master, and its parts are not read for one.
         || CASE WHEN r.pipe_domain IS NOT NULL THEN ' AND INSTR(' || v_col || ', ''|'') = 0' END
         || v_known
         || '    AND NOT EXISTS (SELECT 1 FROM anon_meta.identity_inventory i'
         || '                     WHERE i.domain = :domain2 AND i.old_code = ' || v_col || ')'
         || '    AND NOT EXISTS (SELECT 1 FROM anon_meta.confirmed_identity c'
         || '                     WHERE c.domain = :domain3 AND c.old_code = ' || v_col || ')'
         || '    AND NOT EXISTS (SELECT 1 FROM anon_meta.code_map c WHERE c.new_code = ' || v_col || ')'
         || '  GROUP BY ' || v_col
            USING g_run_id, v_domain, r.table_name, r.column_name, v_width, v_domain, v_domain;
      END LOOP;
      COMMIT;
   END harvest_references;


   -- Capture every identity, classify it, and decide its single translation.
   --
   -- One statement reads the three core tables, so the whole inventory comes
   -- from one consistent view of the data. Rows an earlier run already renamed
   -- are resolved back to their original through THEIR OWN domain's mapping -
   -- so a resumed run sees the same identities as the first, and a value of the
   -- wrong domain sitting in a master row stays visible instead of being
   -- mistaken for a new identity.
   PROCEDURE capture_identities IS
      v_sql VARCHAR2(32767);
   BEGIN
      v_sql := q'[
INSERT INTO anon_meta.identity_plan
   (run_id, domain, old_code, identity_status, category, x_reason, membership,
    has_master, flag_state, has_party_node, has_entity_node, has_other_class_node,
    has_other_screen_node, has_account_node, entity_overlap, class_now,
    seen_renamed, map_category, new_code, map_status)
WITH pmap AS (
   SELECT i.old_code, c.new_code
     FROM anon_meta.identity_inventory i
     JOIN anon_meta.code_map c ON c.category = i.map_category AND c.old_code = i.old_code
    WHERE i.domain = 'PARTY'
), amap AS (
   SELECT i.old_code, c.new_code
     FROM anon_meta.identity_inventory i
     JOIN anon_meta.code_map c ON c.category = i.map_category AND c.old_code = i.old_code
    WHERE i.domain = 'ACCOUNT'
), tm AS (
   SELECT NVL(m.old_code, x.code) AS k, x.flag_portefeuille AS flag,
          NVL2(m.old_code, 1, 0) AS r
     FROM op.tiers x
     LEFT JOIN pmap m ON m.new_code = x.code
    WHERE x.code IS NOT NULL
), bm AS (
   SELECT NVL(m.old_code, x.code) AS k, MAX(NVL2(m.old_code, 1, 0)) AS r
     FROM op.compte_banque x
     LEFT JOIN amap m ON m.new_code = x.code
    WHERE x.code IS NOT NULL
    GROUP BY NVL(m.old_code, x.code)
), nd AS (
   -- A node's role is its screen: w_compte_banque an account, w_tiers a
   -- party, any other screen - or none - neither. A folder row an earlier
   -- run renamed is read back as its original, party first.
   SELECT CASE WHEN x.ecran = 'w_compte_banque' THEN 'A'
               WHEN x.ecran = 'w_tiers' THEN 'P'
               ELSE 'O' END AS role,
          x.structure AS cls,
          CASE WHEN x.ecran = 'w_compte_banque' THEN NVL(am.old_code, x.code)
               WHEN x.ecran = 'w_tiers' THEN NVL(pm.old_code, x.code)
               WHEN x.ecran IS NULL THEN COALESCE(pm.old_code, am.old_code, x.code)
               ELSE x.code END AS k,
          CASE WHEN x.ecran = 'w_compte_banque' THEN NVL2(am.old_code, 1, 0)
               WHEN x.ecran = 'w_tiers' THEN NVL2(pm.old_code, 1, 0)
               ELSE 0 END AS r
     FROM op.structure x
     LEFT JOIN pmap pm ON pm.new_code = x.code
     LEFT JOIN amap am ON am.new_code = x.code
    WHERE x.code IS NOT NULL
), nf AS (
   SELECT k,
          MAX(CASE WHEN role = 'P' THEN 1 ELSE 0 END)                       AS party_node,
          MAX(CASE WHEN role = 'P' AND cls = 'Entite' THEN 1 ELSE 0 END)    AS entity_node,
          MAX(CASE WHEN role = 'P' AND cls <> 'Entite' THEN 1 ELSE 0 END)   AS other_class_node,
          MAX(CASE WHEN role = 'O' THEN 1 ELSE 0 END)                       AS other_screen_node,
          MAX(CASE WHEN role = 'A' THEN 1 ELSE 0 END)                       AS account_node,
          MAX(CASE WHEN role = 'P' THEN r ELSE 0 END)                       AS party_node_r,
          MAX(CASE WHEN role = 'A' THEN r ELSE 0 END)                       AS account_node_r
     FROM nd
    GROUP BY k
), tf AS (
   SELECT k,
          COUNT(*) AS n_master,
          MAX(r) AS master_r,
          CASE WHEN COUNT(DISTINCT NVL(flag, '~')) > 1 THEN 'CONFLICT'
               WHEN MAX(flag) = 'O' THEN 'O'
               WHEN MAX(flag) = 'N' THEN 'N'
               WHEN MAX(flag) IS NULL THEN 'NULL'
               ELSE 'OTHER' END AS flag_state
     FROM tm
    GROUP BY k
), keys AS (
         SELECT 'PARTY' AS domain, k FROM tm
   UNION SELECT 'PARTY', k FROM nd WHERE role = 'P'
   UNION SELECT 'PARTY', old_code FROM anon_meta.confirmed_identity WHERE domain = 'PARTY'
   UNION SELECT 'PARTY', old_code FROM anon_meta.identity_inventory WHERE domain = 'PARTY'
   UNION SELECT 'ACCOUNT', k FROM bm
   UNION SELECT 'ACCOUNT', k FROM nd WHERE role = 'A'
   UNION SELECT 'ACCOUNT', old_code FROM anon_meta.confirmed_identity WHERE domain = 'ACCOUNT'
   UNION SELECT 'ACCOUNT', old_code FROM anon_meta.identity_inventory WHERE domain = 'ACCOUNT'
   -- codes found only in references (harvest_references)
   UNION SELECT domain, old_code FROM anon_meta.reference_harvest WHERE run_id = :run_id
), f AS (
   SELECT ky.domain, ky.k,
          NVL(tf.n_master, 0)                     AS n_master,
          tf.flag_state,
          CASE WHEN bm.k IS NULL THEN 0 ELSE 1 END AS in_bank,
          NVL(nf.party_node, 0)                   AS party_node,
          NVL(nf.entity_node, 0)                  AS entity_node,
          NVL(nf.other_class_node, 0)             AS other_class_node,
          NVL(nf.other_screen_node, 0)            AS other_screen_node,
          NVL(nf.account_node, 0)                 AS account_node,
          CASE WHEN ky.domain = 'ACCOUNT'
               THEN GREATEST(NVL(bm.r, 0), NVL(nf.account_node_r, 0))
               ELSE GREATEST(NVL(tf.master_r, 0), NVL(nf.party_node_r, 0)) END AS seen_r,
          ii.category                             AS known_category,
          ii.x_reason                             AS known_reason,
          ii.membership                           AS known_membership,
          ii.map_category                         AS known_map_category,
          cm.new_code                             AS known_new_code
     FROM keys ky
     LEFT JOIN tf ON tf.k = ky.k
     LEFT JOIN bm ON bm.k = ky.k
     LEFT JOIN nf ON nf.k = ky.k
     LEFT JOIN anon_meta.identity_inventory ii ON ii.domain = ky.domain AND ii.old_code = ky.k
     LEFT JOIN anon_meta.code_map cm ON cm.category = ii.map_category AND cm.old_code = ii.old_code
), c AS (
   SELECT f.*,
          -- The classification, tested in this order. A missing master is X_
          -- even for a Compte/w_tiers node; an O flag needs a w_tiers node of
          -- any classification; ENTITY wins over another classification on
          -- the same party; a NULL classification is not a counterparty. A
          -- flag N tiers row with no structure node at all - an archived
          -- party, removed from the tree - is a counterparty; one whose only
          -- nodes are on other screens is not.
          CASE WHEN domain = 'ACCOUNT'                                 THEN 'BANK_ACCOUNT'
               WHEN n_master = 0                                       THEN 'UNCLASSIFIED_PARTY'
               WHEN flag_state = 'O' AND party_node = 1                THEN 'PORTFOLIO'
               WHEN flag_state = 'N' AND entity_node = 1               THEN 'ENTITY'
               WHEN flag_state = 'N' AND (other_class_node = 1
                                          OR (party_node = 0 AND other_screen_node = 0))
                                                                       THEN 'COUNTERPARTY'
               ELSE 'UNCLASSIFIED_PARTY' END AS cls_category,
          CASE WHEN domain = 'ACCOUNT'                                 THEN NULL
               WHEN n_master = 0                                       THEN 'MISSING_MASTER'
               WHEN party_node = 0 AND other_screen_node = 0           THEN 'NO_STRUCTURE'
               WHEN party_node = 0                                     THEN 'NO_PARTY_SCREEN'
               WHEN flag_state NOT IN ('O', 'N')                       THEN 'UNKNOWN_FLAG'
               ELSE 'UNKNOWN_CLASSIFICATION' END AS cls_reason,
          CASE WHEN domain = 'ACCOUNT' THEN
                    CASE WHEN in_bank = 1 AND account_node = 1 THEN 'BOTH'
                         WHEN in_bank = 1                      THEN 'MASTER_ONLY'
                         WHEN account_node = 1                 THEN 'STRUCTURE_ONLY'
                         ELSE 'REFERENCE_ONLY' END
               ELSE CASE WHEN n_master > 0 AND party_node = 1  THEN 'BOTH'
                         WHEN n_master > 0                     THEN 'MASTER_ONLY'
                         WHEN party_node = 1                   THEN 'STRUCTURE_ONLY'
                         ELSE 'REFERENCE_ONLY' END
          END AS cls_membership,
          CASE WHEN domain = 'ACCOUNT' THEN in_bank + account_node
               ELSE n_master + party_node END AS presence
     FROM f
)
SELECT :run_id, domain, k,
       CASE WHEN known_category IS NULL THEN 'NEW' ELSE 'KNOWN' END,
       NVL(known_category, cls_category),
       CASE WHEN known_category IS NOT NULL THEN known_reason
            WHEN cls_category = 'UNCLASSIFIED_PARTY' THEN cls_reason END,
       NVL(known_membership, cls_membership),
       CASE WHEN domain = 'ACCOUNT' THEN DECODE(in_bank, 1, 'Y', 'N')
            WHEN n_master > 0 THEN 'Y' ELSE 'N' END,
       CASE WHEN domain = 'PARTY' THEN flag_state END,
       DECODE(party_node, 1, 'Y', 'N'),
       DECODE(entity_node, 1, 'Y', 'N'),
       DECODE(other_class_node, 1, 'Y', 'N'),
       DECODE(other_screen_node, 1, 'Y', 'N'),
       DECODE(account_node, 1, 'Y', 'N'),
       CASE WHEN domain = 'PARTY' AND flag_state = 'N' AND entity_node = 1
                 AND other_class_node = 1 THEN 'Y' ELSE 'N' END,
       CASE WHEN presence > 0 THEN cls_category END,
       DECODE(seen_r, 1, 'Y', 'N'),
       known_map_category,
       known_new_code,
       CASE WHEN known_map_category IS NULL THEN NULL
            WHEN known_new_code IS NULL THEN 'MISSING'
            ELSE 'EXISTING' END
  FROM c]';

      -- Two placeholders, in the order they appear: the harvest's run, then
      -- the run the plan rows are written for.
      EXECUTE IMMEDIATE v_sql USING g_run_id, g_run_id;
   EXCEPTION
      WHEN OTHERS THEN
         IF SQLCODE = -12899 THEN
            record_check(1, 'IDENTITY_TABLES', 'Identity tables', 'REQUIRED', 'NOT_MET', 'NOT MET',
                         'an identifier in tiers, compte_banque or structure is longer than 80 characters',
                         'anon_meta records identifiers of up to 80 characters: this one cannot be translated.',
                         'Look for the long value in tiers.code, compte_banque.code and structure.code; it is '
                      || 'most likely not an identifier.');
            RAISE_APPLICATION_ERROR(-20016,
               'An identifier in tiers, compte_banque or structure is longer than the 80 '
            || 'characters anon_meta can record. Nothing has been changed.');
         END IF;
         RAISE;
   END capture_identities;


   -- A NEW identity can already have rows in code_map: from an earlier version
   -- of this tool, or from an earlier import of the same client's data. Such a
   -- row is REUSED, never regenerated, when it is unambiguous - a party with a
   -- single earlier party translation keeps it. Two or more earlier party
   -- translations for one party are reused only if one of them matches the
   -- category the party has now; otherwise there is no safe choice and the run
   -- stops. The unused ones are counted as superseded.
   PROCEDURE adopt_existing_maps IS
   BEGIN
      MERGE INTO anon_meta.identity_plan p
      USING (SELECT domain, old_code, map_category, new_code, n, has_match
               FROM (SELECT q.domain, q.old_code, c.category AS map_category, c.new_code,
                            COUNT(*) OVER (PARTITION BY q.domain, q.old_code) AS n,
                            MAX(CASE WHEN c.category = q.category THEN 1 ELSE 0 END)
                               OVER (PARTITION BY q.domain, q.old_code) AS has_match,
                            ROW_NUMBER() OVER (PARTITION BY q.domain, q.old_code
                                               ORDER BY CASE WHEN c.category = q.category THEN 0 ELSE 1 END,
                                                        c.category) AS rn
                       FROM anon_meta.identity_plan q
                       JOIN anon_meta.code_map c
                         ON c.old_code = q.old_code
                        AND (   (q.domain = 'ACCOUNT' AND c.category = 'BANK_ACCOUNT')
                             OR (q.domain = 'PARTY'   AND c.category IN ('ENTITY', 'PORTFOLIO',
                                                        'COUNTERPARTY', 'UNCLASSIFIED_PARTY')))
                      WHERE q.run_id = g_run_id
                        AND q.identity_status = 'NEW')
              WHERE rn = 1) s
         ON (p.run_id = g_run_id AND p.domain = s.domain AND p.old_code = s.old_code)
       WHEN MATCHED THEN UPDATE SET
            p.map_category = CASE WHEN s.n > 1 AND s.has_match = 0 THEN NULL ELSE s.map_category END,
            p.new_code     = CASE WHEN s.n > 1 AND s.has_match = 0 THEN NULL ELSE s.new_code END,
            p.map_status   = CASE WHEN s.n > 1 AND s.has_match = 0 THEN 'CONFLICT' ELSE 'EXISTING' END;

      -- Earlier translations of the same identity that are not its one
      -- translation. Reported; never used. If one of them is found in the data
      -- after the run, the verifier fails it.
      UPDATE anon_meta.identity_plan p
         SET superseded_maps =
                (SELECT COUNT(*)
                   FROM anon_meta.code_map c
                  WHERE c.old_code = p.old_code
                    AND (   (p.domain = 'ACCOUNT' AND c.category = 'BANK_ACCOUNT')
                         OR (p.domain = 'PARTY'   AND c.category IN ('ENTITY', 'PORTFOLIO',
                                                     'COUNTERPARTY', 'UNCLASSIFIED_PARTY')))
                    AND (p.map_category IS NULL OR c.category <> p.map_category))
       WHERE p.run_id = g_run_id;
   END adopt_existing_maps;


   -- Each identity's three switches. Normally those of its category. When its
   -- one translation belongs to a different category - an earlier translation
   -- kept after the data changed - an operation runs only if BOTH categories
   -- allow it, so recategorising can never get round a switch that is off.
   PROCEDURE apply_switches IS
   BEGIN
      UPDATE anon_meta.identity_plan p
         SET id_on =
                CASE WHEN (SELECT s.id_on FROM anon_meta.anon_run_setting s
                            WHERE s.run_id = p.run_id AND s.category = p.category) = 'Y'
                      AND (   p.map_category IS NULL OR p.map_category = p.category
                           OR (SELECT s.id_on FROM anon_meta.anon_run_setting s
                                WHERE s.run_id = p.run_id AND s.category = p.map_category) = 'Y')
                     THEN 'Y' ELSE 'N' END,
             desc_on =
                CASE WHEN (SELECT s.desc_on FROM anon_meta.anon_run_setting s
                            WHERE s.run_id = p.run_id AND s.category = p.category) = 'Y'
                      AND (   p.map_category IS NULL OR p.map_category = p.category
                           OR (SELECT s.desc_on FROM anon_meta.anon_run_setting s
                                WHERE s.run_id = p.run_id AND s.category = p.map_category) = 'Y')
                     THEN 'Y' ELSE 'N' END,
             attr_on =
                CASE WHEN (SELECT s.attr_on FROM anon_meta.anon_run_setting s
                            WHERE s.run_id = p.run_id AND s.category = p.category) = 'Y'
                      AND (   p.map_category IS NULL OR p.map_category = p.category
                           OR (SELECT s.attr_on FROM anon_meta.anon_run_setting s
                                WHERE s.run_id = p.run_id AND s.category = p.map_category) = 'Y')
                     THEN 'Y' ELSE 'N' END
       WHERE p.run_id = g_run_id;
   END apply_switches;


   -- New translations, appended after every existing one of the same category.
   --
   -- A translation is needed when ANY of the identity's three switches is on -
   -- a label masked while the identifier stays original still needs a safe
   -- value. Existing rows are never renumbered or regenerated, so extending a
   -- map that already exists cannot move an identity to a different value. The
   -- order is the binary order of the original text, so the same data always
   -- gets the same numbers.
   PROCEDURE allocate_maps IS
      v_cats   t_names := categories;
      v_cat    VARCHAR2(30);
      v_prefix VARCHAR2(4);
      v_base   NUMBER;
      v_need   NUMBER;
      v_digits PLS_INTEGER := c_code_digits;
      v_limit  NUMBER := POWER(10, c_code_digits) - 1;
   BEGIN
      FOR i IN 1 .. v_cats.COUNT LOOP
         v_cat    := v_cats(i);
         v_prefix := prefix_of(v_cat);

         SELECT COUNT(*) INTO v_need
           FROM anon_meta.identity_plan
          WHERE run_id = g_run_id
            AND category = v_cat
            AND map_category IS NULL
            AND map_status IS NULL
            AND (id_on = 'Y' OR desc_on = 'Y' OR attr_on = 'Y'
                 OR (category = 'BANK_ACCOUNT' AND has_master = 'Y' AND g_mask_master = 'Y'));

         IF v_need > 0 THEN
            SELECT NVL(MAX(TO_NUMBER(SUBSTR(new_code, LENGTH(v_prefix) + 1))), 0)
              INTO v_base
              FROM anon_meta.code_map
             WHERE category = v_cat
               AND REGEXP_LIKE(new_code, '^' || v_prefix || '[0-9]{' || v_digits || '}$');

            IF v_base + v_need > v_limit THEN
               block(LOWER(v_cat) || ' mapping',
                     v_need || ' new ' || v_prefix || ' identifiers do not fit after the existing '
                  || v_base || ' in ' || v_digits || ' digits.', v_need);
               g_overflow := SUBSTR(g_overflow || CASE WHEN g_overflow IS NOT NULL THEN '; ' END
                                 || v_need || ' new ' || v_prefix || ' values do not fit after the existing '
                                 || v_base || ' in ' || v_digits || ' digits', 1, 1000);
            ELSE
               MERGE INTO anon_meta.identity_plan p
               USING (SELECT domain, old_code,
                             ROW_NUMBER() OVER (ORDER BY NLSSORT(old_code, 'NLS_SORT=BINARY')) AS rn
                        FROM anon_meta.identity_plan
                       WHERE run_id = g_run_id
                         AND category = v_cat
                         AND map_category IS NULL
                         AND map_status IS NULL
                         AND (id_on = 'Y' OR desc_on = 'Y' OR attr_on = 'Y'
                              OR (category = 'BANK_ACCOUNT' AND has_master = 'Y' AND g_mask_master = 'Y'))) s
                  ON (p.run_id = g_run_id AND p.domain = s.domain AND p.old_code = s.old_code)
                WHEN MATCHED THEN UPDATE SET
                     p.map_category = v_cat,
                     p.new_code     = v_prefix || LPAD(TO_CHAR(v_base + s.rn), v_digits, '0'),
                     p.map_status   = 'NEW';
            END IF;
         END IF;
      END LOOP;

      -- Everything left needs no translation this run: all three switches off
      -- and nothing to reuse.
      UPDATE anon_meta.identity_plan
         SET map_status = 'NONE'
       WHERE run_id = g_run_id
         AND map_status IS NULL;
   END allocate_maps;


   -- Everything that makes the plan unsafe stops the run before any target row
   -- changes. Everything that is merely unusual is reported. Each finding is
   -- recorded with the check it belongs to (record_check).
   PROCEDURE validate_plan IS
      v_like       NUMBER;
      v_other      NUMBER;
      v_seen       NUMBER;
      v_conflict   NUMBER;
      v_missing    NUMBER;
      v_existing   NUMBER;
      v_superseded NUMBER;
      v_struct_new NUMBER;
      v_struct_all NUMBER;
      v_taken      NUMBER;
      v_equal      NUMBER;
      v_unowned    NUMBER;
      v_codes      NUMBER;
      v_measure    VARCHAR2(1000);
   BEGIN
      -- Original text that looks exactly like a generated replacement. Either
      -- the data was anonymized before without the mapping that would prove it,
      -- or a real code collides with the generated format. Both are unsafe:
      -- the first would translate a translation, the second would make an
      -- original indistinguishable from a replacement.
      SELECT COUNT(*) INTO v_like
        FROM anon_meta.identity_plan p
       WHERE p.run_id = g_run_id
         AND p.identity_status = 'NEW'
         AND REGEXP_LIKE(p.old_code, '^(E|P|T|X|CB)_[0-9]{' || c_code_digits || '}$')
         AND NOT EXISTS (SELECT 1 FROM anon_meta.code_map c WHERE c.new_code = p.old_code);
      IF v_like > 0 THEN
         block('identity inventory',
               v_like || ' identifier(s) in tiers, compte_banque, structure or a reference column look '
            || 'like generated replacements but no mapping owns them. This copy looks already '
            || 'anonymized without trustworthy provenance - reimport the raw data.', v_like);
      END IF;

      -- A replacement from code_map found where an original should be, and not
      -- one this domain's translations can explain: an account node holding a
      -- party's E_ value, a tiers row holding a CB_ value, or a translation
      -- made by an earlier version whose roles cannot be trusted. Lookup logic
      -- cannot undo a substitution that has already happened.
      SELECT COUNT(*) INTO v_other
        FROM anon_meta.identity_plan p
       WHERE p.run_id = g_run_id
         AND p.identity_status = 'NEW'
         AND EXISTS (SELECT 1 FROM anon_meta.code_map c WHERE c.new_code = p.old_code);
      IF v_other > 0 THEN
         block('mapping history',
               v_other || ' master or structure row(s) already hold a replacement value that is not '
            || 'their own domain''s translation. This copy was anonymized before with incompatible '
            || 'mappings. Reimport the raw data; a repair in place needs a reviewed migration.', v_other);
      END IF;

      SELECT COUNT(CASE WHEN seen_renamed = 'Y' THEN 1 END) INTO v_seen
        FROM anon_meta.identity_plan WHERE run_id = g_run_id;
      IF v_like + v_other = 0 THEN
         record_check(2, 'NOT_ANONYMIZED', 'Data not anonymized before', 'REQUIRED', 'MET', 'ok',
                      CASE WHEN v_seen = 0
                           THEN 'no code in tiers, compte_banque or structure has the form of a replacement'
                           ELSE counted(v_seen, 'identity already holds its', 'identities already hold their') || ' own replacement, from an earlier '
                             || 'run on this same data: this run resumes it' END);
      ELSE
         record_check(2, 'NOT_ANONYMIZED', 'Data not anonymized before', 'REQUIRED', 'NOT_MET', 'NOT MET',
                      RTRIM(CASE WHEN v_like > 0 THEN counted(v_like, 'code has', 'codes have') || ' the form of a replacement and no '
                                 || 'recorded translation; ' END
                         || CASE WHEN v_other > 0 THEN counted(v_other, 'row of tiers, compte_banque or structure holds', 'rows of tiers, compte_banque and structure hold')
                                 || ' a replacement that is not the translation of their own kind of code' END,
                            '; '),
                      'This copy of OP was anonymized before, without the translations that would prove it or '
                   || 'with translations of another kind. A run on it would translate translations, and its '
                   || 'result could not be verified.',
                      'Import the raw data of OP again. The translations recorded here stay, '
                   || 'and are reused where they are consistent.');
      END IF;

      SELECT COUNT(CASE WHEN map_status = 'CONFLICT' THEN 1 END),
             COUNT(CASE WHEN map_status = 'MISSING' THEN 1 END),
             COUNT(CASE WHEN map_status = 'EXISTING' THEN 1 END),
             NVL(SUM(superseded_maps), 0)
        INTO v_conflict, v_missing, v_existing, v_superseded
        FROM anon_meta.identity_plan
       WHERE run_id = g_run_id;
      IF v_conflict > 0 THEN
         block('mapping history',
               v_conflict || ' party identit(ies) have two or more earlier translations in code_map and '
            || 'none matches their category now. One party must have exactly one translation; '
            || 'choosing one would silently change values already written.', v_conflict);
      END IF;
      IF v_missing > 0 THEN
         block('mapping history',
               v_missing || ' recorded identit(ies) point at a translation that is no longer in '
            || 'code_map. Their provenance is lost.', v_missing);
      END IF;
      IF v_conflict + v_missing = 0 THEN
         record_check(3, 'EARLIER_TRANSLATIONS', 'Earlier translations', 'REQUIRED', 'MET', 'ok',
                      CASE WHEN v_existing = 0 THEN 'none on this database: every translation is new'
                           ELSE v_existing || ' recorded before and reused, none in conflict' END
                   || CASE WHEN v_superseded > 0 THEN '; ' || counted(v_superseded, 'earlier translation', 'earlier translations')
                           || ' superseded (kept, never used)' END);
      ELSE
         record_check(3, 'EARLIER_TRANSLATIONS', 'Earlier translations', 'REQUIRED', 'NOT_MET', 'NOT MET',
                      RTRIM(CASE WHEN v_conflict > 0 THEN counted(v_conflict, 'party has', 'parties have') || ' two or more earlier '
                                 || 'translations, none matching its category now; ' END
                         || CASE WHEN v_missing > 0 THEN counted(v_missing, 'recorded identity points', 'recorded identities point') || ' at a '
                                 || 'translation that is no longer in code_map' END, '; '),
                      'One identity must have exactly one translation. Choosing one would silently change '
                   || 'values already written.',
                      'Review anon_meta.code_map for these identities with the DBA before any run '
                   || '(tests/manual/inspect_code_map.sql); a run does not choose for them.');
      END IF;

      -- Account nodes with no account master. Bank accounts by default; a
      -- client where they are not sets APPROVE_STRUCTURE_ONLY_ACCOUNTS=n.
      SELECT COUNT(CASE WHEN identity_status = 'NEW' THEN 1 END), COUNT(*)
        INTO v_struct_new, v_struct_all
        FROM anon_meta.identity_plan
       WHERE run_id = g_run_id
         AND domain = 'ACCOUNT'
         AND membership = 'STRUCTURE_ONLY';
      IF v_struct_new > 0 AND NOT g_approve_structure_only THEN
         block('account scope',
               v_struct_new || ' w_compte_banque structure node(s) have no compte_banque row, and '
            || 'APPROVE_STRUCTURE_ONLY_ACCOUNTS=n says they are not bank accounts here. Set '
            || 'APPROVE_STRUCTURE_ONLY_ACCOUNTS=y to anonymize them as bank accounts. Scope review '
            || 'needed before any update.', v_struct_new);
         record_check(6, 'STRUCTURE_ONLY_ACCOUNTS', 'Bank accounts only on the structure', 'REQUIRED',
                      'NOT_MET', 'NOT MET',
                      v_struct_new || CASE WHEN v_struct_new = 1 THEN ' w_compte_banque node has'
                                           ELSE ' w_compte_banque nodes have' END || ' no compte_banque row',
                      'The setting says such nodes are not bank accounts here (APPROVE_STRUCTURE_ONLY_ACCOUNTS'
                   || ' is n), so the run cannot tell what they are.',
                      'After a review of what these nodes are, set APPROVE_STRUCTURE_ONLY_ACCOUNTS to y in '
                   || 'config/anonymization.ini to anonymize them as bank accounts.');
      ELSIF v_struct_all = 0 THEN
         record_check(6, 'STRUCTURE_ONLY_ACCOUNTS', 'Bank accounts only on the structure', 'INFO', 'MET',
                      'none', 'every w_compte_banque node has its compte_banque row');
      ELSE
         record_check(6, 'STRUCTURE_ONLY_ACCOUNTS', 'Bank accounts only on the structure', 'INFO', 'NOTE',
                      v_struct_all || CASE WHEN v_struct_all = 1 THEN ' node' ELSE ' nodes' END,
                      v_struct_all || CASE WHEN v_struct_all = 1 THEN ' w_compte_banque node has'
                                           ELSE ' w_compte_banque nodes have' END
                   || ' no compte_banque row: anonymized as bank accounts (APPROVE_STRUCTURE_ONLY_ACCOUNTS'
                   || CASE WHEN g_approve_structure_only THEN ' is y' ELSE ' is n; recorded before' END || ')');
      END IF;

      -- Every replacement - kept or new - must be unique, and must not equal
      -- any original. Either failure would let one value mean two things.
      SELECT COUNT(*) INTO v_taken
        FROM anon_meta.identity_plan p
       WHERE p.run_id = g_run_id
         AND p.map_status = 'NEW'
         AND EXISTS (SELECT 1 FROM anon_meta.code_map c WHERE c.new_code = p.new_code);
      IF v_taken > 0 THEN
         block('mapping', v_taken || ' planned replacement(s) already exist in code_map.', v_taken);
      END IF;

      SELECT COUNT(*) INTO v_equal
        FROM anon_meta.identity_plan p
       WHERE p.run_id = g_run_id
         AND p.new_code IS NOT NULL
         AND EXISTS (SELECT 1 FROM anon_meta.identity_plan q
                      WHERE q.run_id = g_run_id AND q.old_code = p.new_code);
      IF v_equal > 0 THEN
         block('mapping', v_equal || ' replacement(s) equal an original identifier.', v_equal);
      END IF;

      -- Every identity that needs a translation has exactly one, of its own
      -- domain. Guaranteed by construction; checked because the consequence of
      -- being wrong is a silent leak.
      SELECT COUNT(*) INTO v_unowned
        FROM anon_meta.identity_plan
       WHERE run_id = g_run_id
         AND (id_on = 'Y' OR desc_on = 'Y' OR attr_on = 'Y'
              OR (category = 'BANK_ACCOUNT' AND has_master = 'Y' AND g_mask_master = 'Y'))
         AND (   new_code IS NULL
              OR (domain = 'ACCOUNT' AND map_category <> 'BANK_ACCOUNT')
              OR (domain = 'PARTY'   AND map_category NOT IN ('ENTITY', 'PORTFOLIO',
                                                              'COUNTERPARTY', 'UNCLASSIFIED_PARTY')))
         AND map_status NOT IN ('CONFLICT', 'MISSING');
      IF v_unowned > 0 THEN
         block('mapping', v_unowned || ' identit(ies) needing a translation have none of their own domain.',
               v_unowned);
      END IF;

      SELECT COUNT(new_code) INTO v_codes FROM anon_meta.identity_plan WHERE run_id = g_run_id;
      IF v_taken + v_equal + v_unowned = 0 AND g_overflow IS NULL THEN
         record_check(4, 'REPLACEMENTS_UNIQUE', 'Replacements unique', 'REQUIRED', 'MET', 'ok',
                      counted(v_codes, 'replacement', 'replacements') || ', each used once, none equal to an original code');
      ELSE
         v_measure := RTRIM(CASE WHEN v_taken > 0 THEN counted(v_taken, 'planned replacement is', 'planned replacements are') || ' already in '
                                 || 'code_map; ' END
                         || CASE WHEN v_equal > 0 THEN counted(v_equal, 'replacement equals', 'replacements equal') || ' an original code; ' END
                         || CASE WHEN v_unowned > 0 THEN counted(v_unowned, 'identity has no translation of its', 'identities have no translation of their')
                                 || ' own kind; ' END
                         || g_overflow, '; ');
         record_check(4, 'REPLACEMENTS_UNIQUE', 'Replacements unique', 'REQUIRED', 'NOT_MET', 'NOT MET',
                      v_measure,
                      'Two identities would share one value, or a value would be both an original and a '
                   || 'replacement: the result could not be told apart from client data.',
                      'Keep report.txt and anon_meta as they are and report it: this is not expected.');
      END IF;
   END validate_plan;


   -- The unclassified parties: how many, why, and where they were found.
   --
   -- Every run shows the counts by reason with the reason in words. A dry run
   -- - the time to act on them - also says what would let the data classify
   -- them, and prints one query per reason that lists them, so they can be
   -- fixed in the data before the real run or knowingly left X_. The queries
   -- are printed, not run: the run output never holds an identifier.
   PROCEDURE report_unclassified IS
      v_total NUMBER;

      PROCEDURE say_sql(p_sql IN VARCHAR2) IS
         v_rest VARCHAR2(4000) := REPLACE(p_sql, ':run_id', TO_CHAR(g_run_id));
         v_pos  PLS_INTEGER;
      BEGIN
         LOOP
            v_pos := INSTR(v_rest, CHR(10));
            EXIT WHEN v_pos = 0;
            say('        ' || SUBSTR(v_rest, 1, v_pos - 1));
            v_rest := SUBSTR(v_rest, v_pos + 1);
         END LOOP;
         IF v_rest IS NOT NULL THEN
            say('        ' || v_rest);
         END IF;
      END say_sql;
   BEGIN
      SELECT COUNT(*) INTO v_total
        FROM anon_meta.identity_plan
       WHERE run_id = g_run_id AND domain = 'PARTY' AND category = 'UNCLASSIFIED_PARTY';
      IF v_total = 0 THEN
         RETURN;
      END IF;

      say('    Unclassified parties (X_) ' || n(v_total));
      say('      The data does not say which kind of party these are. By reason, and by');
      say('      where each party was found (parties, not rows):');
      say('');
      say('      reason                     parties      tiers   w_tiers node   other screen'
          || '   only in references');
      FOR r IN (SELECT p.x_reason, NVL(MAX(d.label), LOWER(p.x_reason)) AS label,
                       COUNT(*)                                                   AS parties,
                       COUNT(CASE WHEN p.has_master = 'Y' THEN 1 END)            AS in_tiers,
                       COUNT(CASE WHEN p.has_party_node = 'Y' THEN 1 END)        AS party_node,
                       COUNT(CASE WHEN p.has_other_screen_node = 'Y' THEN 1 END) AS other_screen,
                       COUNT(CASE WHEN p.membership = 'REFERENCE_ONLY' THEN 1 END) AS refs_only
                  FROM anon_meta.identity_plan p
                  LEFT JOIN anon_meta.unclassified_reason d ON d.x_reason = p.x_reason
                 WHERE p.run_id = g_run_id AND p.domain = 'PARTY'
                   AND p.category = 'UNCLASSIFIED_PARTY'
                 GROUP BY p.x_reason
                 ORDER BY MAX(d.sort_order), p.x_reason) LOOP
         say('      ' || RPAD(r.label, 25) || LPAD(n(r.parties), 9) || LPAD(n(r.in_tiers), 11)
             || LPAD(n(r.party_node), 15) || LPAD(n(r.other_screen), 15) || LPAD(n(r.refs_only), 21));
         log_step('PREFLIGHT', 'unclassified: ' || r.label, NULL, 'OK', r.parties, NULL,
                  'parties found in tiers ' || r.in_tiers || ', on a w_tiers node ' || r.party_node
               || ', on another screen ' || r.other_screen || ', only in references ' || r.refs_only);
      END LOOP;

      IF g_id('UNCLASSIFIED_PARTY') = 'N' THEN
         say('');
         say('      ANONYMIZE_UNCLASSIFIED_PARTY=n: their codes are kept everywhere. Their labels');
         say('      and attributes follow their own switches.');
      END IF;

      say('');
      say('      Why they are X_:');
      FOR r IN (SELECT d.label, d.why
                  FROM anon_meta.unclassified_reason d
                 WHERE d.x_reason IN (SELECT p.x_reason FROM anon_meta.identity_plan p
                                       WHERE p.run_id = g_run_id AND p.domain = 'PARTY'
                                         AND p.category = 'UNCLASSIFIED_PARTY')
                 ORDER BY d.sort_order) LOOP
         say_wrapped(8, r.label, 25, r.why);
      END LOOP;

      IF g_dry_run THEN
         say('');
         say('      Before the real run, fix the data or leave them X_:');
         FOR r IN (SELECT d.label, d.fix
                     FROM anon_meta.unclassified_reason d
                    WHERE d.x_reason IN (SELECT p.x_reason FROM anon_meta.identity_plan p
                                          WHERE p.run_id = g_run_id AND p.domain = 'PARTY'
                                            AND p.category = 'UNCLASSIFIED_PARTY')
                    ORDER BY d.sort_order) LOOP
            say_wrapped(8, r.label, 25, r.fix);
         END LOOP;

         say('');
         say('      To list them - one query per reason. They read this dry run''s plan, so');
         say('      run them before the next run starts:');
         FOR r IN (SELECT d.label, d.list_sql
                     FROM anon_meta.unclassified_reason d
                    WHERE d.x_reason IN (SELECT p.x_reason FROM anon_meta.identity_plan p
                                          WHERE p.run_id = g_run_id AND p.domain = 'PARTY'
                                            AND p.category = 'UNCLASSIFIED_PARTY')
                    ORDER BY d.sort_order) LOOP
            say('');
            say('        -- ' || r.label);
            say_sql(r.list_sql);
         END LOOP;
      END IF;
      say('');
   END report_unclassified;


   -- Codes found only in references, by column, and the structure nodes that
   -- hold a client code but are left as they are by design. Counts only.
   PROCEDURE report_references IS
      v_other  NUMBER;
      v_folder NUMBER;
      v_any    BOOLEAN := FALSE;
   BEGIN
      -- The row totals are NOT aliased n_rows: an alias with the column's name
      -- shadows it in ORDER BY and nests the SUM (ORA-00935).
      FOR d IN (SELECT domain, COUNT(DISTINCT old_code) AS codes,
                       COUNT(DISTINCT table_name || '.' || column_name) AS cols, SUM(n_rows) AS rows_held
                  FROM anon_meta.reference_harvest
                 WHERE run_id = g_run_id
                 GROUP BY domain
                 ORDER BY DECODE(domain, 'PARTY', 1, 2)) LOOP
         IF NOT v_any THEN
            say('    Codes found only in references - their master row was deleted');
            v_any := TRUE;
         END IF;
         say('      ' || RPAD(CASE d.domain WHEN 'PARTY' THEN 'parties (X_, missing master) '
                                            ELSE 'bank accounts (CB_) ' END, 34, '.')
             || ' ' || RPAD(n(d.codes), 8) || 'in ' || d.cols || ' column' || CASE WHEN d.cols <> 1 THEN 's' END
             || ', ' || n(d.rows_held) || ' row' || CASE WHEN d.rows_held <> 1 THEN 's' END);
      END LOOP;
      IF v_any THEN
         FOR c IN (SELECT LOWER(table_name || '.' || column_name) AS obj, domain,
                          COUNT(*) AS codes, SUM(n_rows) AS rows_held
                     FROM anon_meta.reference_harvest
                    WHERE run_id = g_run_id
                    GROUP BY table_name, column_name, domain
                    ORDER BY SUM(n_rows) DESC, 1) LOOP
            say('        ' || RPAD(c.obj || ' ', 44, '.') || ' ' || RPAD(LOWER(c.domain), 9)
                || LPAD(n(c.codes), 7) || ' code' || CASE WHEN c.codes <> 1 THEN 's' ELSE ' ' END
                || LPAD(n(c.rows_held), 10) || ' row' || CASE WHEN c.rows_held <> 1 THEN 's' END);
            log_step('PREFLIGHT', 'references: ' || c.obj, 'CODE', 'OK', c.rows_held, NULL,
                     c.codes || ' ' || LOWER(c.domain) || ' code(s) found only in references');
         END LOOP;
         say('');
      END IF;

      -- Nodes on other screens, and folder rows in every tree,
      -- keep their code even when it is also a client identifier: a screen
      -- other than w_tiers and w_compte_banque is not a party or an account.
      EXECUTE IMMEDIATE
         'SELECT COUNT(CASE WHEN t.ecran IS NOT NULL THEN 1 END), COUNT(CASE WHEN t.ecran IS NULL THEN 1 END)'
      || '  FROM op.structure t'
      || ' WHERE NVL(t.ecran, ''~'') NOT IN (''w_tiers'', ''w_compte_banque'')'
      || '   AND t.code IN (SELECT p.old_code FROM anon_meta.identity_plan p WHERE p.run_id = :run_id)'
         INTO v_other, v_folder USING g_run_id;
      IF v_other + v_folder > 0 THEN
         say('    Structure nodes that keep a code that is also a client identifier (by design)');
         say('      on another screen ......................... ' || n(v_other));
         say('      no-screen configuration folders ........... ' || n(v_folder));
         say('');
         log_step('PREFLIGHT', 'structure: nodes kept', NULL, 'OK', v_other + v_folder, NULL,
                  v_other || ' on other screens, ' || v_folder || ' no-screen configuration folders');
      END IF;
   END report_references;


   -- Counts only: never an identifier.
   PROCEDURE report_plan IS
      v_cats    t_names := categories;
      v_cat     VARCHAR2(30);
      v_total   NUMBER;
      v_new     NUMBER;
      v_known   NUMBER;
      v_n       NUMBER;
      v_line    VARCHAR2(400);
      v_db      VARCHAR2(400);
      v_created VARCHAR2(30);
      v_t       NUMBER;
      v_s       NUMBER;
      v_b       NUMBER;
   BEGIN
      say('    Identities');

      -- Bank accounts, by where they were found.
      SELECT COUNT(*),
             COUNT(CASE WHEN identity_status = 'NEW' THEN 1 END)
        INTO v_total, v_new
        FROM anon_meta.identity_plan WHERE run_id = g_run_id AND domain = 'ACCOUNT';

      SELECT LISTAGG(LOWER(REPLACE(membership, '_', ' ')) || ' ' || TO_CHAR(cnt, 'FM999,999,999'), ' . ')
                WITHIN GROUP (ORDER BY DECODE(membership, 'MASTER_ONLY', 1, 'BOTH', 2,
                                              'STRUCTURE_ONLY', 3, 4))
        INTO v_line
        FROM (SELECT membership, COUNT(*) AS cnt
                FROM anon_meta.identity_plan
               WHERE run_id = g_run_id AND domain = 'ACCOUNT'
               GROUP BY membership);
      say('      bank accounts ............. ' || RPAD(n(v_total), 10) || NVL(v_line, '-'));
      log_step('PREFLIGHT', 'identities: bank accounts', NULL, 'OK', v_total, NULL,
               'membership: ' || NVL(v_line, 'none'));

      -- Parties, by category.
      SELECT COUNT(*) INTO v_total
        FROM anon_meta.identity_plan WHERE run_id = g_run_id AND domain = 'PARTY';
      say('      parties ................... ' || n(v_total));
      FOR i IN 1 .. v_cats.COUNT LOOP
         v_cat := v_cats(i);
         CONTINUE WHEN v_cat = 'BANK_ACCOUNT';
         SELECT COUNT(*) INTO v_n
           FROM anon_meta.identity_plan
          WHERE run_id = g_run_id AND domain = 'PARTY' AND category = v_cat;
         say('        ' || RPAD(LOWER(label_of(v_cats(i))) || ' (' || prefix_of(v_cats(i)) || ') ', 24, '.')
             || ' ' || n(v_n)
             || CASE WHEN v_cat = 'UNCLASSIFIED_PARTY' AND v_n > 0 THEN '   (by reason below)' END);
         log_step('PREFLIGHT', 'identities: ' || LOWER(v_cats(i)), NULL, 'OK', v_n);
      END LOOP;

      SELECT COUNT(*) INTO v_n
        FROM (SELECT old_code FROM anon_meta.identity_plan WHERE run_id = g_run_id
               GROUP BY old_code HAVING COUNT(DISTINCT domain) = 2);
      say('      same text, party AND account ' || n(v_n)
          || CASE WHEN v_n > 0 THEN '   (each keeps its own translation)' END);

      SELECT COUNT(*) INTO v_n
        FROM anon_meta.identity_plan WHERE run_id = g_run_id AND entity_overlap = 'Y';
      say('      entity precedence applied . ' || n(v_n)
          || CASE WHEN v_n > 0 THEN '   (flag N with Entite and other w_tiers nodes: E_ only)' END);
      IF v_n > 0 THEN
         log_step('PREFLIGHT', 'identities: entity precedence', NULL, 'OK', v_n, NULL,
                  'flag N parties with both Entite and other w_tiers nodes, given one ENTITY translation');
      END IF;

      SELECT COUNT(CASE WHEN identity_status = 'NEW' THEN 1 END),
             COUNT(CASE WHEN identity_status = 'KNOWN' THEN 1 END)
        INTO v_new, v_known
        FROM anon_meta.identity_plan WHERE run_id = g_run_id;
      say('      found this run ............ ' || n(v_new)
          || '   already recorded ' || n(v_known));

      -- Drift: the recorded category is kept - a replacement already written
      -- does not change silently - but someone has to look at why.
      SELECT COUNT(*) INTO v_n
        FROM anon_meta.identity_plan
       WHERE run_id = g_run_id
         AND (   (identity_status = 'KNOWN' AND class_now IS NOT NULL AND class_now <> category)
              OR (map_category IS NOT NULL AND map_category <> category));
      IF v_n > 0 THEN
         say('      REVIEW  ' || n(v_n) || ' identit(ies) would be classified differently today than');
         say('              their recorded translation. The recorded one is kept.');
         log_step('PREFLIGHT', 'identities: classification drift', NULL, 'REVIEW', v_n, NULL,
                  'recorded translation kept; master data changed since it was made, or an earlier '
               || 'translation of another category was reused');
      END IF;

      say('');
      say('    Translations');
      FOR i IN 1 .. v_cats.COUNT LOOP
         v_cat := v_cats(i);
         SELECT COUNT(CASE WHEN map_status = 'EXISTING' THEN 1 END),
                COUNT(CASE WHEN map_status = 'NEW' THEN 1 END),
                COUNT(CASE WHEN map_status = 'NONE' THEN 1 END)
           INTO v_known, v_new, v_n
           FROM anon_meta.identity_plan
          WHERE run_id = g_run_id
            AND NVL(map_category, category) = v_cat;
         say('      ' || RPAD(LOWER(label_of(v_cats(i))) || ' ', 28, '.') || ' reused ' || RPAD(n(v_known), 9)
             || CASE WHEN g_dry_run THEN 'would add ' ELSE 'to add ' END || RPAD(n(v_new), 9)
             || CASE WHEN v_n > 0 THEN 'not needed ' || n(v_n) END);
      END LOOP;

      SELECT NVL(SUM(superseded_maps), 0) INTO v_n
        FROM anon_meta.identity_plan WHERE run_id = g_run_id;
      IF v_n > 0 THEN
         say('      earlier translations superseded ' || n(v_n) || '   (kept in code_map, never used)');
         log_step('PREFLIGHT', 'mapping: superseded', NULL, 'REVIEW', v_n, NULL,
                  'earlier translations of an identity that are not its one translation');
      END IF;
      say('');

      report_references;
      report_unclassified;

      -- The dataset, as counts, so the run record says what it ran against.
      SELECT MAX(TO_CHAR(created, 'YYYY-MM-DD HH24:MI:SS')) INTO v_created
        FROM all_users WHERE username = 'OP';
      EXECUTE IMMEDIATE 'SELECT (SELECT COUNT(*) FROM op.tiers), (SELECT COUNT(*) FROM op.structure), '
                     || '(SELECT COUNT(*) FROM op.compte_banque) FROM dual' INTO v_t, v_s, v_b;
      record_check(1, 'IDENTITY_TABLES', 'Identity tables', 'REQUIRED', 'MET', 'ok',
                   'tiers ' || n(v_t) || ' rows, structure ' || n(v_s) || ' rows, compte_banque '
                || n(v_b) || ' rows');
      SELECT COUNT(CASE WHEN domain = 'PARTY' THEN 1 END),
             COUNT(CASE WHEN domain = 'ACCOUNT' THEN 1 END),
             COUNT(CASE WHEN identity_status = 'NEW' THEN 1 END)
        INTO v_total, v_n, v_new
        FROM anon_meta.identity_plan WHERE run_id = g_run_id;
      v_db := '{"db":"' || SYS_CONTEXT('USERENV', 'DB_NAME') || '","op_created":"' || v_created
           || '","tiers":' || v_t || ',"structure":' || v_s || ',"compte_banque":' || v_b
           || ',"party_identities":' || v_total || ',"account_identities":' || v_n
           || ',"new_identities":' || v_new || '}';
      UPDATE anon_meta.anon_run SET dataset_json = v_db WHERE run_id = g_run_id;
      COMMIT;
   END report_plan;


   PROCEDURE build_plan IS
      v_missing VARCHAR2(400);
   BEGIN
      -- The identity sources. Everything else in the engine tolerates a missing
      -- object, but if the schema cannot even describe its own parties and
      -- accounts there is nothing to anonymize - so say which piece is absent
      -- rather than letting a raw ORA-00942 surface from a dynamic statement.
      IF NOT column_exists('structure', 'code')          THEN v_missing := v_missing || ' structure.code';          END IF;
      IF NOT column_exists('structure', 'structure')     THEN v_missing := v_missing || ' structure.structure';     END IF;
      IF NOT column_exists('structure', 'ecran')         THEN v_missing := v_missing || ' structure.ecran';         END IF;
      IF NOT column_exists('tiers', 'code')              THEN v_missing := v_missing || ' tiers.code';              END IF;
      IF NOT column_exists('tiers', 'flag_portefeuille') THEN v_missing := v_missing || ' tiers.flag_portefeuille'; END IF;
      IF NOT column_exists('compte_banque', 'code')      THEN v_missing := v_missing || ' compte_banque.code';      END IF;

      IF v_missing IS NOT NULL THEN
         record_check(1, 'IDENTITY_TABLES', 'Identity tables', 'REQUIRED', 'NOT_MET', 'NOT MET',
                      'missing in OP:' || v_missing,
                      'The identities are read from tiers, structure and compte_banque: without these columns '
                   || 'there is nothing to translate.',
                      'Check that this is the OP schema of the application, and that its import is complete.');
         RAISE_APPLICATION_ERROR(-20013,
            'The core entity tables are not shaped as expected on this instance. Missing:'
         || v_missing || '. Identifiers are derived from these, so nothing can be mapped. '
         || 'Nothing has been changed.');
      END IF;

      -- Keep this run's plan, and the plan of the latest completed EXECUTE run -
      -- the verifier checks the data against that one.
      DELETE FROM anon_meta.identity_plan
       WHERE run_id = g_run_id
          OR run_id <> NVL((SELECT MAX(run_id) FROM anon_meta.anon_run
                             WHERE run_mode = 'EXECUTE' AND status = 'COMPLETED'), -1);
      COMMIT;

      progress('PLAN', 'looking for codes found only in references', 2, 7);
      harvest_references;
      progress('PLAN', 'capturing the identities', 3, 7);
      capture_identities;
      progress('PLAN', 'looking for earlier translations', 4, 7);
      adopt_existing_maps;
      progress('PLAN', 'planning the translations', 5, 7);
      apply_switches;
      allocate_maps;
      COMMIT;

      progress('PLAN', 'checking the plan', 6, 7);
      validate_plan;
      progress('PLAN', 'counting the identities', 7, 7);
      report_plan;
   END build_plan;


   PROCEDURE preflight IS
      v_missing PLS_INTEGER;
   BEGIN
      say('  --- Preflight -------------------------------------------------');
      g_blocking := 0;
      g_overflow := NULL;

      progress('PLAN', 'checking the inventory against the database', 1, 7);
      check_inventory(v_missing);
      build_plan;

      IF g_blocking > 0 THEN
         RAISE_APPLICATION_ERROR(-20011,
            g_blocking || ' preflight finding(s) make this run unsafe. Nothing has been changed. '
         || 'The list is in anon_meta.anon_step_log: '
         || 'SELECT object_name, message FROM anon_meta.anon_step_log '
         || 'WHERE run_id = ' || g_run_id || ' AND status = ''ERROR'';');
      END IF;

      IF g_fail_on_missing AND v_missing > 0 THEN
         RAISE_APPLICATION_ERROR(-20012,
            v_missing || ' inventory item(s) do not exist on this '
         || 'instance and FAIL_ON_MISSING_OBJECT=y. Nothing has been changed.');
      END IF;
   END preflight;


   -- =========================================================================
   -- Bank identifier codes (BIC)
   -- =========================================================================
   --
   -- A BIC names a bank, and the bank is the client's. It is replaced by one
   -- that looks like a BIC and names nothing, and the same bank is the same
   -- replacement wherever it is written: a whole BIC in a transaction, the same
   -- BIC in a party's attributes, the parts of it in the columns of tiers.
   --
   -- Kept: the country (with the bank and the location replaced it names no
   -- bank, the account country stays readable in compte_banque.code_paysiso,
   -- and the BIC should still agree with it), a branch XXX
   -- (the primary office, as the legacy anonymization keeps it), the length and
   -- the kind of each character. A value that is no BIC - a RIB typed in the
   -- field, a BIC with a space in it - is masked as it is, with its length and
   -- the kind of each character kept. A value without a letter or a digit has
   -- no bank in it and stays.
   --
   -- A replacement is allocated in the order of the originals, as the party
   -- and account codes are, recorded in anon_meta.component_map before
   -- anything is changed, and reused by every later run. It is never an
   -- original of the same kind: a value already replaced is told from one still
   -- to do, so that a second run changes nothing.

   -- What a position of a part of a BIC may hold. A replacement still passes
   -- the usual BIC check: a location starts with a letter or 2-9 and does not
   -- end with O, and a branch does not start with X (XXX is the primary office).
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


   -- The k-th replacement for a part of a BIC that has p_len characters. The
   -- positions are taken in a fixed order that scatters consecutive k, and no
   -- two k below the number of possible values give the same text.
   FUNCTION bic_fake(p_kind IN VARCHAR2, p_len IN PLS_INTEGER, p_k IN NUMBER) RETURN VARCHAR2 IS
      v_space NUMBER := 1;
      v_idx   NUMBER;
      v_out   VARCHAR2(20);
      v_alpha VARCHAR2(40);
   BEGIN
      FOR i IN 1 .. p_len LOOP
         v_space := v_space * LENGTH(bic_alphabet(p_kind, i));
      END LOOP;
      -- 100003 has no factor in common with the size of any alphabet (2, 3, 5,
      -- 7, 13, 17), so this is a bijection of 0 .. v_space - 1.
      v_idx := MOD(p_k * 100003 + 7919, v_space);
      FOR i IN REVERSE 1 .. p_len LOOP
         v_alpha := bic_alphabet(p_kind, i);
         v_out   := SUBSTR(v_alpha, MOD(v_idx, LENGTH(v_alpha)) + 1, 1) || v_out;
         v_idx   := TRUNC(v_idx / LENGTH(v_alpha));
      END LOOP;
      RETURN v_out;
   END bic_fake;


   -- The k-th replacement for a value that is no BIC: each letter moves to
   -- another letter of its case and each digit to another digit, by a shift that
   -- changes with the position and with k; any other character stays. ASCII
   -- codes, not ranges: a range of letters follows the session's sort order.
   FUNCTION other_fake(p_value IN VARCHAR2, p_k IN NUMBER) RETURN VARCHAR2 IS
      v_out   VARCHAR2(400);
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


   -- What a value of a column that holds one part of a BIC is: that part, or no
   -- BIC part at all (OTHER).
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


   -- Plans the BIC replacements of this database and puts them where the apply
   -- phase reads them: anon_meta.code_lookup, one domain per BIC category (BIC
   -- for a whole value, BIC_BANK, BIC_LOCATION and BIC_BRANCH for a part), with
   -- the original values of the data that are still to be replaced. In an
   -- EXECUTE run what was allocated is recorded in anon_meta.component_map
   -- first. Called by build_lookups, in both modes: a dry run counts exactly what
   -- an EXECUTE run would change.
   PROCEDURE plan_bic IS
      TYPE t_vals IS TABLE OF VARCHAR2(4000);

      v_start   NUMBER := DBMS_UTILITY.GET_TIME;
      v_orig    t_bic_map;   -- kind, original -> replacement: the map, and what this run allocates
      v_used    t_bic_map;   -- kind, replacement -> original
      v_added   t_bic_map;   -- kind, original -> replacement: only what this run allocates
      v_pend    t_bic_map;   -- kind, original: asked for in this run, not yet allocated
      v_ask     t_bic_map;   -- sorted key -> original: what has to be allocated, in order
      v_seen    t_bic_map;   -- kind, original: every part the data needs, allocated or not
      v_look    t_bic_map;   -- domain, original: what each lookup must hold
      v_next    t_bic_map;   -- kind and length -> the last k taken
      v_vals    t_vals;
      v_value   VARCHAR2(4000);
      v_kind    VARCHAR2(10);
      v_domain  VARCHAR2(12);
      v_key     VARCHAR2(1000);
      v_fake    VARCHAR2(400);
      v_tl      VARCHAR2(30);
      v_k       NUMBER;
      v_here    PLS_INTEGER := 0;
      v_parts   PLS_INTEGER := 0;
      v_status  VARCHAR2(10);
      c_max_k   CONSTANT NUMBER := 3000000;

      -- The part a value needs, unless the map has it already.
      PROCEDURE want(p_kind IN VARCHAR2, p_value IN VARCHAR2) IS
      BEGIN
         v_seen(p_kind || CHR(1) || p_value) := '';
         IF v_orig.EXISTS(p_kind || CHR(1) || p_value) OR v_pend.EXISTS(p_kind || CHR(1) || p_value) THEN
            RETURN;
         END IF;
         v_pend(p_kind || CHR(1) || p_value) := '';
         -- Kind, length, then the bytes: the order does not depend on the
         -- session's sort order.
         v_ask(p_kind || '|' || LPAD(LENGTH(p_value), 3, '0') || '|'
               || RAWTOHEX(UTL_RAW.CAST_TO_RAW(p_value))) := p_value;
      END want;
   BEGIN
      -- What the map holds already.
      FOR m IN (SELECT component_type, original_value, anonymized_value FROM anon_meta.component_map) LOOP
         v_orig(m.component_type || CHR(1) || m.original_value)   := m.anonymized_value;
         v_used(m.component_type || CHR(1) || m.anonymized_value) := m.original_value;
      END LOOP;

      -- What the data holds, column by column: the distinct values, each sorted
      -- into a whole BIC, a part, or no BIC at all. A value that is a
      -- replacement already (an earlier run, or an earlier statement of this
      -- one) is not asked for again.
      FOR r IN (SELECT table_name, column_name, category, row_scope
                  FROM anon_meta.anon_inventory
                 WHERE rule = 'CODE' AND category IN ('BIC', 'BIC_BANK', 'BIC_LOCATION', 'BIC_BRANCH')
                 ORDER BY seq) LOOP
         CONTINUE WHEN NOT column_exists(r.table_name, r.column_name);
         v_here := v_here + 1;

         EXECUTE IMMEDIATE
            'SELECT DISTINCT t.' || r.column_name || ' FROM op.' || r.table_name || ' t'
         || ' WHERE t.' || r.column_name || ' IS NOT NULL AND LENGTHB(t.' || r.column_name || ') <= 80'
         || CASE WHEN r.row_scope IS NOT NULL THEN ' AND ' || r.row_scope END
            BULK COLLECT INTO v_vals;

         FOR i IN 1 .. v_vals.COUNT LOOP
            v_value := v_vals(i);
            CONTINUE WHEN NOT REGEXP_LIKE(v_value, c_has_alnum, 'c');

            IF r.category = 'BIC' THEN
               IF REGEXP_LIKE(v_value, c_bic_shape, 'c') THEN
                  CONTINUE WHEN v_used.EXISTS('BANK' || CHR(1) || SUBSTR(v_value, 1, 4));
                  v_look('BIC' || CHR(1) || v_value) := '';
                  want('BANK', SUBSTR(v_value, 1, 4));
                  want('LOCATION', SUBSTR(v_value, 7, 2));
                  IF LENGTH(v_value) = 11 AND SUBSTR(v_value, 9, 3) <> c_bic_primary THEN
                     want('BRANCH', SUBSTR(v_value, 9, 3));
                  END IF;
               ELSE
                  CONTINUE WHEN v_used.EXISTS('OTHER' || CHR(1) || v_value);
                  v_look('BIC' || CHR(1) || v_value) := '';
                  want('OTHER', v_value);
               END IF;
            ELSE
               v_kind := bic_part_kind(r.category, v_value);
               CONTINUE WHEN v_kind = 'BRANCH' AND v_value = c_bic_primary;
               CONTINUE WHEN v_used.EXISTS(v_kind || CHR(1) || v_value);
               v_look(r.category || CHR(1) || v_value) := '';
               want(v_kind, v_value);
            END IF;
         END LOOP;
      END LOOP;

      IF v_here = 0 THEN
         RETURN;
      END IF;

      -- The replacements to allocate: each kind and length on its own
      -- sequence, in the order of the originals, skipping a candidate that is
      -- an original or already a replacement of its kind.
      v_key := v_ask.FIRST;
      WHILE v_key IS NOT NULL LOOP
         v_kind  := SUBSTR(v_key, 1, INSTR(v_key, '|') - 1);
         v_value := v_ask(v_key);
         v_tl    := v_kind || '|' || LENGTH(v_value);
         v_k     := CASE WHEN v_next.EXISTS(v_tl) THEN TO_NUMBER(v_next(v_tl)) ELSE 0 END;
         LOOP
            v_k := v_k + 1;
            IF v_k > c_max_k THEN
               RAISE_APPLICATION_ERROR(-20041,
                  'BIC replacements: no unused replacement is left for a ' || v_kind || ' of '
               || LENGTH(v_value) || ' character(s). Nothing has been changed.');
            END IF;
            v_fake := CASE WHEN v_kind = 'OTHER' THEN other_fake(v_value, v_k)
                           ELSE bic_fake(v_kind, LENGTH(v_value), v_k) END;
            EXIT WHEN v_fake <> v_value
                  AND NOT v_used.EXISTS(v_kind || CHR(1) || v_fake)
                  AND NOT v_orig.EXISTS(v_kind || CHR(1) || v_fake)
                  AND NOT v_pend.EXISTS(v_kind || CHR(1) || v_fake);
         END LOOP;
         v_next(v_tl) := TO_CHAR(v_k);
         v_orig(v_kind || CHR(1) || v_value)  := v_fake;
         v_used(v_kind || CHR(1) || v_fake)   := v_value;
         v_added(v_kind || CHR(1) || v_value) := v_fake;
         v_key := v_ask.NEXT(v_key);
      END LOOP;
      v_parts := v_added.COUNT;

      -- What each lookup holds: a whole BIC is its parts put together, with its
      -- country and a branch XXX as they were.
      v_key := v_look.FIRST;
      WHILE v_key IS NOT NULL LOOP
         v_domain := SUBSTR(v_key, 1, INSTR(v_key, CHR(1)) - 1);
         v_value  := SUBSTR(v_key, INSTR(v_key, CHR(1)) + 1);
         IF v_domain = 'BIC' AND REGEXP_LIKE(v_value, c_bic_shape, 'c') THEN
            IF v_orig.EXISTS('BIC' || CHR(1) || v_value) THEN
               v_fake := v_orig('BIC' || CHR(1) || v_value);
            ELSE
               v_fake := v_orig('BANK' || CHR(1) || SUBSTR(v_value, 1, 4))
                      || SUBSTR(v_value, 5, 2)
                      || v_orig('LOCATION' || CHR(1) || SUBSTR(v_value, 7, 2))
                      || CASE WHEN LENGTH(v_value) < 11 THEN NULL
                              WHEN SUBSTR(v_value, 9, 3) = c_bic_primary THEN c_bic_primary
                              ELSE v_orig('BRANCH' || CHR(1) || SUBSTR(v_value, 9, 3)) END;
               v_orig('BIC' || CHR(1) || v_value)  := v_fake;
               v_used('BIC' || CHR(1) || v_fake)   := v_value;
               v_added('BIC' || CHR(1) || v_value) := v_fake;
            END IF;
         ELSIF v_domain = 'BIC' THEN
            v_fake := v_orig('OTHER' || CHR(1) || v_value);
         ELSE
            v_fake := v_orig(bic_part_kind(v_domain, v_value) || CHR(1) || v_value);
         END IF;
         INSERT INTO anon_meta.code_lookup (domain, old_code, new_code) VALUES (v_domain, v_value, v_fake);
         v_key := v_look.NEXT(v_key);
      END LOOP;

      IF NOT g_dry_run AND v_added.COUNT > 0 THEN
         v_key := v_added.FIRST;
         WHILE v_key IS NOT NULL LOOP
            INSERT INTO anon_meta.component_map (component_type, original_value, anonymized_value, run_id)
            VALUES (SUBSTR(v_key, 1, INSTR(v_key, CHR(1)) - 1), SUBSTR(v_key, INSTR(v_key, CHR(1)) + 1),
                    v_added(v_key), g_run_id);
            v_key := v_added.NEXT(v_key);
         END LOOP;
      END IF;

      v_status := CASE WHEN g_dry_run THEN 'DRYRUN' WHEN v_parts > 0 THEN 'OK' ELSE 'NOOP' END;
      log_step('MAPPING', 'bank identifier codes', 'CODE', v_status, NULL, elapsed_ms(v_start),
               n(v_look.COUNT) || ' value(s) to replace; ' || n(v_seen.COUNT - v_parts) || ' part(s) reused, '
            || n(v_parts) || CASE WHEN g_dry_run THEN ' would be added' ELSE ' added' END);
      say('    ' || RPAD('Bank identifier codes (BIC)', 54) || RPAD(CASE WHEN v_status = 'NOOP' THEN 'REUSED' ELSE v_status END, 10)
          || n(v_look.COUNT) || ' value(s); ' || n(v_seen.COUNT) || ' part(s): '
          || n(GREATEST(v_seen.COUNT - v_parts, 0)) || ' reused, ' || n(v_parts) || ' added');
   END plan_bic;


   -- =========================================================================
   -- Mapping persistence and lookups
   -- =========================================================================

   -- The typed lookups the apply phase reads. Built from the plan in both
   -- modes, so a dry run estimates exactly what an EXECUTE run would do.
   PROCEDURE build_lookups IS
   BEGIN
      DELETE FROM anon_meta.code_lookup;

      -- One lookup per domain. A party column never sees an account's
      -- translation, and an account column never sees a party's.
      INSERT INTO anon_meta.code_lookup (domain, old_code, new_code)
      SELECT domain, old_code, new_code
        FROM anon_meta.identity_plan
       WHERE run_id = g_run_id AND id_on = 'Y' AND new_code IS NOT NULL;

      -- MIXED: a value known in exactly one domain takes that domain's
      -- translation. A value known in both is AMBIGUOUS - left as it is and
      -- reported, never guessed.
      INSERT INTO anon_meta.code_lookup (domain, old_code, new_code)
      SELECT 'MIXED', p.old_code, p.new_code
        FROM anon_meta.identity_plan p
       WHERE p.run_id = g_run_id AND p.id_on = 'Y' AND p.new_code IS NOT NULL
         AND NOT EXISTS (SELECT 1 FROM anon_meta.identity_plan q
                          WHERE q.run_id = g_run_id AND q.old_code = p.old_code
                            AND q.domain <> p.domain);

      INSERT INTO anon_meta.code_lookup (domain, old_code, new_code)
      SELECT 'AMBIGUOUS', old_code, NULL
        FROM anon_meta.identity_plan
       WHERE run_id = g_run_id
       GROUP BY old_code
      HAVING COUNT(DISTINCT domain) = 2;

      -- Every value that says which domain it belongs to - an original or a
      -- replacement - for MIXED groups ([group: ...]): a group's other values
      -- decide what a value that is both is in that group. A text that is a
      -- party AND an account says nothing, so it is in neither list.
      INSERT INTO anon_meta.code_lookup (domain, old_code, new_code)
      SELECT 'VALUE_P', v, NULL
        FROM (SELECT old_code AS v FROM anon_meta.identity_plan WHERE run_id = g_run_id AND domain = 'PARTY'
              UNION
              SELECT new_code FROM anon_meta.identity_plan
               WHERE run_id = g_run_id AND domain = 'PARTY' AND new_code IS NOT NULL)
       WHERE v NOT IN (SELECT old_code FROM anon_meta.identity_plan WHERE run_id = g_run_id AND domain = 'ACCOUNT');

      INSERT INTO anon_meta.code_lookup (domain, old_code, new_code)
      SELECT 'VALUE_A', v, NULL
        FROM (SELECT old_code AS v FROM anon_meta.identity_plan WHERE run_id = g_run_id AND domain = 'ACCOUNT'
              UNION
              SELECT new_code FROM anon_meta.identity_plan
               WHERE run_id = g_run_id AND domain = 'ACCOUNT' AND new_code IS NOT NULL)
       WHERE v NOT IN (SELECT old_code FROM anon_meta.identity_plan WHERE run_id = g_run_id AND domain = 'PARTY');

      -- The structure tree, node by node: what each node of each tree becomes.
      --   w_compte_banque  the account's translation
      --   w_tiers          the party's translation
      --   no screen: configuration, not an identity route
      --   anything else    its own code
      -- A node an earlier run already renamed is keyed by its original, so a
      -- resumed run still finds it - and its children still find it as their
      -- parent. An identity whose renaming is off keeps its code.
      DELETE FROM anon_meta.node_lookup;
      EXECUTE IMMEDIATE q'[
INSERT INTO anon_meta.node_lookup (tree, old_code, new_code, kind)
WITH s AS (
   SELECT DISTINCT NVL(x.structure, CHR(1)) AS tree, x.code,
          CASE WHEN x.ecran = 'w_compte_banque' THEN 'ACCOUNT'
               WHEN x.ecran = 'w_tiers' THEN 'PARTY'
               ELSE 'OTHER' END AS kind
     FROM op.structure x
    WHERE x.code IS NOT NULL
), d AS (
   SELECT s.tree, s.code, s.kind,
          pa.old_code AS pa_old, pa.new_code AS pa_new, pa.id_on AS pa_on, pb.old_code AS pb_old,
          aa.old_code AS aa_old, aa.new_code AS aa_new, aa.id_on AS aa_on, ab.old_code AS ab_old,
          CASE WHEN pa.old_code IS NOT NULL OR pb.old_code IS NOT NULL THEN 'P'
               WHEN aa.old_code IS NOT NULL OR ab.old_code IS NOT NULL THEN 'A' END AS dom
     FROM s
     LEFT JOIN anon_meta.identity_plan pa
            ON pa.run_id = :r1 AND pa.domain = 'PARTY' AND pa.old_code = s.code AND s.kind = 'PARTY'
     LEFT JOIN anon_meta.identity_plan pb
            ON pb.run_id = :r2 AND pb.domain = 'PARTY' AND pb.new_code = s.code AND s.kind = 'PARTY'
     LEFT JOIN anon_meta.identity_plan aa
            ON aa.run_id = :r3 AND aa.domain = 'ACCOUNT' AND aa.old_code = s.code AND s.kind = 'ACCOUNT'
     LEFT JOIN anon_meta.identity_plan ab
            ON ab.run_id = :r4 AND ab.domain = 'ACCOUNT' AND ab.new_code = s.code AND s.kind = 'ACCOUNT'
)
SELECT tree, old_code, MAX(new_code), MAX(kind)
  FROM (SELECT tree, kind,
               CASE dom WHEN 'P' THEN NVL(pa_old, pb_old) WHEN 'A' THEN NVL(aa_old, ab_old) ELSE code END AS old_code,
               CASE WHEN dom = 'P' AND pa_old IS NOT NULL AND pa_on = 'Y' AND pa_new IS NOT NULL THEN pa_new
                    WHEN dom = 'A' AND aa_old IS NOT NULL AND aa_on = 'Y' AND aa_new IS NOT NULL THEN aa_new
                    ELSE code END AS new_code
          FROM d)
 GROUP BY tree, old_code]'
         USING g_run_id, g_run_id, g_run_id, g_run_id;

      -- Owner keys for DESCRIPTION and SELF_CODE: the original and the
      -- replacement both lead to the same identity and its one safe value.
      DELETE FROM anon_meta.owner_key;
      INSERT INTO anon_meta.owner_key (domain, key_code, new_code, category, desc_on, attr_on)
      SELECT domain, old_code, new_code, category, desc_on, attr_on
        FROM anon_meta.identity_plan
       WHERE run_id = g_run_id AND new_code IS NOT NULL AND (desc_on = 'Y' OR attr_on = 'Y')
      UNION ALL
      SELECT domain, new_code, new_code, category, desc_on, attr_on
        FROM anon_meta.identity_plan
       WHERE run_id = g_run_id AND new_code IS NOT NULL AND (desc_on = 'Y' OR attr_on = 'Y');

      -- The bank identifier codes: their replacements, and the values of the
      -- data that are still to be replaced.
      plan_bic;

      COMMIT;
   END build_lookups;


   PROCEDURE generate_code_map IS
      v_cats    t_names := categories;
      v_cat     VARCHAR2(30);
      v_reused  NUMBER;
      v_new     NUMBER;
      v_unused  NUMBER;
      v_start   NUMBER;
   BEGIN
      say('  --- Identifier mapping ----------------------------------------');
      progress('MAPPING', CASE WHEN g_dry_run THEN 'preparing the lookups' ELSE 'recording the translations' END,
               0, 2);

      FOR i IN 1 .. v_cats.COUNT LOOP
         v_cat   := v_cats(i);
         v_start := DBMS_UTILITY.GET_TIME;

         SELECT COUNT(CASE WHEN map_status = 'EXISTING' THEN 1 END),
                COUNT(CASE WHEN map_status = 'NEW' THEN 1 END),
                COUNT(CASE WHEN new_code IS NOT NULL AND id_on = 'N' AND desc_on = 'N'
                            AND attr_on = 'N' THEN 1 END)
           INTO v_reused, v_new, v_unused
           FROM anon_meta.identity_plan
          WHERE run_id = g_run_id AND map_category = v_cat;

         IF g_id(v_cats(i)) = 'N' AND g_desc(v_cats(i)) = 'N' AND g_attr(v_cats(i)) = 'N'
            AND NOT (v_cat = 'BANK_ACCOUNT' AND g_mask_master = 'Y') THEN
            -- No new translation for a category with every switch off. One
            -- that already exists stays in code_map, unused by this run.
            log_step('MAPPING', v_cats(i), 'CODE', 'DISABLED', NULL, NULL,
                     CASE WHEN v_unused > 0 THEN v_unused || ' existing translation(s) kept, unused' END);
            report(v_cats(i), 'DISABLED');
         ELSIF g_dry_run THEN
            log_step('MAPPING', v_cats(i), 'CODE', 'DRYRUN', v_new, elapsed_ms(v_start),
                     v_reused || ' existing translation(s) reused');
            say('    ' || RPAD(v_cats(i), 54) || RPAD('DRYRUN', 10) || n(v_reused) || ' reused, '
                || n(v_new) || ' would be added');
         ELSE
            log_step('MAPPING', v_cats(i), 'CODE', CASE WHEN v_new > 0 THEN 'OK' ELSE 'NOOP' END,
                     v_new, elapsed_ms(v_start), v_reused || ' existing translation(s) reused');
            say('    ' || RPAD(v_cats(i), 54) || RPAD(CASE WHEN v_new > 0 THEN 'OK' ELSE 'REUSED' END, 10)
                || n(v_reused) || ' reused, ' || n(v_new) || ' added');
         END IF;
      END LOOP;

      IF NOT g_dry_run THEN
         -- Persist before anything is changed. New identities are recorded with
         -- the category and reason they were captured with, new translations
         -- are appended, and an identity recorded earlier without a translation
         -- gets the one allocated now.
         INSERT INTO anon_meta.identity_inventory
                (domain, old_code, category, x_reason, membership, map_category, first_run_id)
         SELECT domain, old_code, category, x_reason, membership, map_category, run_id
           FROM anon_meta.identity_plan
          WHERE run_id = g_run_id AND identity_status = 'NEW';

         INSERT INTO anon_meta.code_map (category, old_code, new_code, run_id)
         SELECT map_category, old_code, new_code, run_id
           FROM anon_meta.identity_plan
          WHERE run_id = g_run_id AND map_status = 'NEW';

         MERGE INTO anon_meta.identity_inventory i
         USING (SELECT domain, old_code, map_category
                  FROM anon_meta.identity_plan
                 WHERE run_id = g_run_id AND identity_status = 'KNOWN' AND map_status = 'NEW') s
            ON (i.domain = s.domain AND i.old_code = s.old_code)
          WHEN MATCHED THEN UPDATE SET i.map_category = s.map_category
                                 WHERE i.map_category IS NULL;
         COMMIT;
      END IF;

      progress('MAPPING', 'preparing the lookups', 1, 2);
      build_lookups;
      say('');
   END generate_code_map;


   -- =========================================================================
   -- Applying the inventory
   -- =========================================================================

   -- One typed lookup over one column, optionally limited to the rows of one
   -- role. The lookup domain is the ONLY source of replacements: there is no
   -- fallback to another domain when this one has no translation.
   --
   -- Also counts how many of the rows get an unclassified party's X_ value,
   -- in the same pass: a dry run in its count, an EXECUTE run in the UPDATE's
   -- RETURNING clause. The run summary adds them up by table.
   PROCEDURE apply_lookup(
      p_table   IN VARCHAR2,
      p_column  IN VARCHAR2,
      p_lookup  IN VARCHAR2,
      p_filter  IN VARCHAR2,
      p_object  IN VARCHAR2,
      p_enabled IN BOOLEAN)
   IS
      v_start  NUMBER := DBMS_UTILITY.GET_TIME;
      v_where  VARCHAR2(4000);
      v_update VARCHAR2(32767);
      v_rows   NUMBER;
      v_x      NUMBER;
      -- X_ followed by anything; ESCAPE because '_' is a LIKE wildcard.
      v_x_like VARCHAR2(20) := REPLACE(c_prefix_unclassified, '_', '\_') || '%';
   BEGIN
      batch_reset;
      IF NOT p_enabled THEN
         log_step('CODE', p_object, 'CODE', 'DISABLED', NULL, NULL,
                  'identifier renaming is off for every category this column can hold');
         report(p_object, 'DISABLED');
         RETURN;
      END IF;

      v_where := 't.' || p_column || ' IN (SELECT l.old_code FROM anon_meta.code_lookup l'
              || ' WHERE l.domain = ''' || p_lookup || ''')'
              || CASE WHEN p_filter IS NOT NULL THEN ' AND ' || p_filter END;

      IF g_dry_run THEN
         -- A join rather than IN: each (domain, old_code) is in the lookup
         -- once, so it counts the same rows - and can see their replacement.
         EXECUTE IMMEDIATE
            'SELECT COUNT(*), COUNT(CASE WHEN l.new_code LIKE ''' || v_x_like || ''' ESCAPE ''\'' THEN 1 END)'
         || '  FROM op.' || p_table || ' t'
         || '  JOIN anon_meta.code_lookup l ON l.domain = ''' || p_lookup || ''''
         || '   AND l.old_code = t.' || p_column
         || CASE WHEN p_filter IS NOT NULL THEN ' WHERE ' || p_filter END
            INTO v_rows, v_x;
         log_step('CODE', p_object, 'CODE', 'DRYRUN', v_rows, elapsed_ms(v_start), NULL, v_x);
         report(p_object, 'DRYRUN', v_rows, v_x);
         RETURN;
      END IF;

      -- A correlated UPDATE rather than a MERGE: MERGE cannot update a column
      -- that appears in its ON clause (ORA-38104). In one statement or in
      -- batches (run_change). A single-set aggregate in RETURNING counts the
      -- X_ values written without a second scan; a view with an INSTEAD OF
      -- trigger takes no RETURNING clause, and is updated without the count.
      v_update :=
         'UPDATE {HINT}op.' || p_table || ' t '
      || '   SET t.' || p_column || ' = (SELECT l.new_code FROM anon_meta.code_lookup l'
      || '                                WHERE l.domain = ''' || p_lookup || ''''
      || '                                  AND l.old_code = t.' || p_column || ') '
      || ' WHERE (' || v_where || '){RANGE}';
      v_rows := run_change(p_table, p_object, v_update,
                           ' RETURNING COUNT(CASE WHEN t.' || p_column || ' LIKE ''' || v_x_like
                        || ''' ESCAPE ''\'' THEN 1 END) INTO :x');
      v_x := g_part_x;

      log_step('CODE', p_object, 'CODE',
               CASE WHEN v_rows > 0 THEN 'OK' ELSE 'NOOP' END, v_rows, elapsed_ms(v_start), batch_note, v_x);
      report(p_object, CASE WHEN v_rows > 0 THEN 'OK' ELSE 'NOOP' END, v_rows, v_x);

   EXCEPTION
      WHEN OTHERS THEN
         -- Stopped between two batches: what they changed is committed, and
         -- the step says how much. A new run finishes the column.
         IF SQLCODE = c_stopped THEN
            log_step('CODE', p_object, 'CODE', 'STOPPED', g_part_rows, elapsed_ms(v_start), SQLERRM, g_part_x);
            report(p_object, 'STOPPED', g_part_rows, g_part_x);
            RAISE;
         END IF;
         log_step('CODE', p_object, 'CODE', 'ERROR', NULLIF(g_part_rows, 0), elapsed_ms(v_start),
                  SQLERRM || failed_note, g_part_x);
         say('    ERROR on ' || p_object || ': ' || SQLERRM);
         RAISE;
   END apply_lookup;


   -- Rows deliberately left unchanged because their role or domain cannot be
   -- established. Counted in both modes and logged REVIEW: they are client
   -- values still in place, and the verifier will not report a PASS while
   -- they remain.
   -- p_less: rows of the set a dry run has counted as settled elsewhere.
   PROCEDURE count_review(
      p_table   IN VARCHAR2,
      p_column  IN VARCHAR2,
      p_set     IN VARCHAR2,
      p_filter  IN VARCHAR2,
      p_object  IN VARCHAR2,
      p_message IN VARCHAR2,
      p_less    IN NUMBER DEFAULT 0)
   IS
      v_rows NUMBER;
   BEGIN
      EXECUTE IMMEDIATE 'SELECT COUNT(*) FROM op.' || p_table || ' t WHERE t.' || p_column
                     || ' IN (' || p_set || ')'
                     || CASE WHEN p_filter IS NOT NULL THEN ' AND ' || p_filter END
         INTO v_rows;
      v_rows := v_rows - NVL(p_less, 0);

      IF v_rows > 0 THEN
         log_step('CODE', p_object, 'CODE', 'REVIEW', v_rows, NULL, p_message);
         report(p_object, 'REVIEW', v_rows);
      END IF;
   END count_review;


   -- A value of a CODE,PARTY or CODE,BANK_ACCOUNT column that is two codes joined
   -- by | ([pipe: ...]) - a perimeter names an account together with its entity,
   -- account|entity (OUTIL.gf_secu_table_sql compares code || '|' || entite).
   -- The part before the | takes the translation of the column's own domain, the
   -- part after it the one of the domain the option names. A part that is no
   -- identity of its domain stays as it is.
   PROCEDURE apply_pipe(p_table IN VARCHAR2, p_column IN VARCHAR2, p_first IN VARCHAR2,
                        p_second IN VARCHAR2, p_scope IN VARCHAR2, p_object IN VARCHAR2) IS
      v_start  NUMBER := DBMS_UTILITY.GET_TIME;
      v_object VARCHAR2(300) := SUBSTR(p_object, 1, 270) || ' [two codes in one value]';
      v_a      VARCHAR2(200) := 'SUBSTR(t.' || p_column || ', 1, INSTR(t.' || p_column || ', ''|'') - 1)';
      v_b      VARCHAR2(200) := 'SUBSTR(t.' || p_column || ', INSTR(t.' || p_column || ', ''|'') + 1)';
      v_known  VARCHAR2(1000);
      v_where  VARCHAR2(8000);
      v_rows   NUMBER;
   BEGIN
      v_known := '(' || v_a || ' IN (SELECT l.old_code FROM anon_meta.code_lookup l WHERE l.domain = '''
              || p_first || ''')'
              || ' OR ' || v_b || ' IN (SELECT l.old_code FROM anon_meta.code_lookup l WHERE l.domain = '''
              || p_second || '''))';
      v_where := 'INSTR(t.' || p_column || ', ''|'') > 0 AND ' || v_known
              || CASE WHEN p_scope IS NOT NULL THEN ' AND ' || p_scope END;

      IF g_dry_run THEN
         EXECUTE IMMEDIATE 'SELECT COUNT(*) FROM op.' || p_table || ' t WHERE ' || v_where INTO v_rows;
         IF v_rows > 0 THEN
            log_step('CODE', v_object, 'CODE', 'DRYRUN', v_rows, elapsed_ms(v_start));
            report(v_object, 'DRYRUN', v_rows);
         END IF;
         RETURN;
      END IF;

      EXECUTE IMMEDIATE
         'UPDATE ' || parallel_hint(p_table) || 'op.' || p_table || ' t SET t.' || p_column || ' = '
      || 'NVL((SELECT l.new_code FROM anon_meta.code_lookup l WHERE l.domain = ''' || p_first
      || ''' AND l.old_code = ' || v_a || '), ' || v_a || ')'
      || ' || ''|'' || '
      || 'NVL((SELECT l.new_code FROM anon_meta.code_lookup l WHERE l.domain = ''' || p_second
      || ''' AND l.old_code = ' || v_b || '), ' || v_b || ')'
      || ' WHERE ' || v_where;
      v_rows := SQL%ROWCOUNT;
      COMMIT;

      -- Silent when there is none: most instances have no such value.
      IF v_rows > 0 THEN
         log_step('CODE', v_object, 'CODE', 'OK', v_rows, elapsed_ms(v_start));
         report(v_object, 'OK', v_rows);
      END IF;

   EXCEPTION
      WHEN OTHERS THEN
         log_step('CODE', v_object, 'CODE', 'ERROR', NULL, elapsed_ms(v_start), SQLERRM);
         say('    ERROR on ' || v_object || ': ' || SQLERRM);
         RAISE;
   END apply_pipe;


   -- structure.code or structure.pere, from node_lookup. A node takes what its
   -- own row of its tree became; a child's pere takes what its parent node in
   -- the SAME tree became - so a parent and its children cannot disagree, and
   -- a text that is a party node in one tree and an account node in another
   -- is never a question. p_kind limits a structure.code pass to one kind of
   -- node, so that each is counted on its own line.
   PROCEDURE apply_node_set(p_column IN VARCHAR2, p_kind IN VARCHAR2, p_object IN VARCHAR2,
                            p_enabled IN BOOLEAN) IS
      v_start  NUMBER := DBMS_UTILITY.GET_TIME;
      v_col    VARCHAR2(40) := 't.' || p_column;
      v_match  VARCHAR2(1000);
      v_screen VARCHAR2(80) := CASE p_kind WHEN 'PARTY' THEN ' AND t.ecran = ''w_tiers'''
                                   WHEN 'ACCOUNT' THEN ' AND t.ecran = ''w_compte_banque''' END;
      v_rows   NUMBER;
      v_x      NUMBER;
      v_x_like VARCHAR2(20) := REPLACE(c_prefix_unclassified, '_', '\_') || '%';
   BEGIN
      IF NOT p_enabled THEN
         log_step('CODE', p_object, 'CODE', 'DISABLED', NULL, NULL,
                  'identifier renaming is off for every category these nodes can hold');
         report(p_object, 'DISABLED');
         RETURN;
      END IF;

      v_match := ' FROM anon_meta.node_lookup n WHERE n.tree = NVL(t.structure, CHR(1))'
              || ' AND n.old_code = ' || v_col || ' AND n.new_code <> n.old_code'
              || CASE WHEN p_kind IS NOT NULL THEN ' AND n.kind = ''' || p_kind || '''' END || v_screen;

      IF g_dry_run THEN
         EXECUTE IMMEDIATE
            'SELECT COUNT(*), COUNT(CASE WHEN n.new_code LIKE ''' || v_x_like || ''' ESCAPE ''\'' THEN 1 END)'
         || '  FROM op.structure t JOIN anon_meta.node_lookup n ON n.tree = NVL(t.structure, CHR(1))'
         || '   AND n.old_code = ' || v_col || ' AND n.new_code <> n.old_code'
         || CASE WHEN p_kind IS NOT NULL THEN ' AND n.kind = ''' || p_kind || '''' END || v_screen
            INTO v_rows, v_x;
         log_step('CODE', p_object, 'CODE', 'DRYRUN', v_rows, elapsed_ms(v_start), NULL, v_x);
         report(p_object, 'DRYRUN', v_rows, v_x);
         RETURN;
      END IF;

      EXECUTE IMMEDIATE
         'UPDATE op.structure t SET ' || v_col || ' = (SELECT n.new_code' || v_match || ')'
      || ' WHERE EXISTS (SELECT 1' || v_match || ')'
      || ' RETURNING COUNT(CASE WHEN ' || v_col || ' LIKE ''' || v_x_like || ''' ESCAPE ''\'' THEN 1 END)'
      || ' INTO :x'
         RETURNING INTO v_x;
      v_rows := SQL%ROWCOUNT;
      COMMIT;

      log_step('CODE', p_object, 'CODE',
               CASE WHEN v_rows > 0 THEN 'OK' ELSE 'NOOP' END, v_rows, elapsed_ms(v_start), NULL, v_x);
      report(p_object, CASE WHEN v_rows > 0 THEN 'OK' ELSE 'NOOP' END, v_rows, v_x);

   EXCEPTION
      WHEN OTHERS THEN
         log_step('CODE', p_object, 'CODE', 'ERROR', NULL, elapsed_ms(v_start), SQLERRM);
         say('    ERROR on ' || p_object || ': ' || SQLERRM);
         RAISE;
   END apply_node_set;


   -- A MIXED value that is a party AND an account, in a column whose rows
   -- form groups of one kind ([group: col] - a breakdown code, say): it takes
   -- the kind of its group's other values, an original or a replacement. A
   -- group whose other values are of both kinds cannot say: those rows are
   -- left for review. A group whose other values in the column hold no
   -- identifier at all - no party, no account, no replacement - but two
   -- different codes or more holds codes of another kind (0.5.4): the value
   -- is one of them, a code that happens to be named like a client, and stays
   -- as it is; it is no review item. The verifier judges it the same way. A
   -- group with one other code only, or none, cannot say: one value could be
   -- a default entry (ALL, say) next to a client code. Rows with no group key
   -- are never settled. Only a table is changed: a view has no ROWID to merge
   -- on.
   PROCEDURE resolve_mixed_groups(p_table IN VARCHAR2, p_column IN VARCHAR2, p_group IN VARCHAR2,
                                  p_scope IN VARCHAR2, p_object IN VARCHAR2) IS
      v_start  NUMBER := DBMS_UTILITY.GET_TIME;
      v_kind   VARCHAR2(4000);
      v_pick   VARCHAR2(4000);
      v_review VARCHAR2(8000);
      v_rows   NUMBER;
      v_x      NUMBER;
      v_kept   NUMBER;
      v_n      NUMBER;
      v_x_like VARCHAR2(20) := REPLACE(c_prefix_unclassified, '_', '\_') || '%';
      c_set    CONSTANT VARCHAR2(200) :=
         'SELECT l.old_code FROM anon_meta.code_lookup l WHERE l.domain = ''AMBIGUOUS''';
      c_why    CONSTANT VARCHAR2(400) :=
         'values that are both a party and a bank-account identifier, in a group whose other values '
      || 'are of both kinds, or are no identifier and fewer than two codes - left unchanged; '
      || 'a reviewed decision is needed';
   BEGIN
      SELECT COUNT(*) INTO v_n FROM all_tables WHERE owner = 'OP' AND table_name = UPPER(p_table);
      IF NOT column_exists(p_table, p_group) THEN
         count_review(p_table, p_column, c_set, p_scope, p_object || ' [party AND account]',
                      c_why || CASE WHEN v_n > 0
                                    THEN ' ([group: ' || LOWER(p_group) || '] names no column here)' END);
         RETURN;
      END IF;

      -- Each group, with the one kind of its other values in the column:
      -- PARTY, ACCOUNT, OTHER (codes of another kind) or NULL (both kinds, or
      -- too little to say). The values that are both say nothing.
      v_kind :=
         'SELECT h.' || p_group || ' AS grp,'
      || '       CASE WHEN COUNT(CASE WHEN d.domain = ''VALUE_P'' THEN 1 END) > 0'
      || '             AND COUNT(CASE WHEN d.domain = ''VALUE_A'' THEN 1 END) = 0 THEN ''PARTY'''
      || '            WHEN COUNT(CASE WHEN d.domain = ''VALUE_A'' THEN 1 END) > 0'
      || '             AND COUNT(CASE WHEN d.domain = ''VALUE_P'' THEN 1 END) = 0 THEN ''ACCOUNT'''
      || '            WHEN COUNT(d.domain) = 0 AND COUNT(CASE WHEN m.old_code IS NULL THEN c.new_code END) = 0'
      || '             AND COUNT(DISTINCT CASE WHEN m.old_code IS NULL'
      || '                                      AND REGEXP_LIKE(h.' || p_column || ', ''[[:alnum:]]'')'
      || '                                     THEN h.' || p_column || ' END) >= 2 THEN ''OTHER'''
      || '       END AS dom'
      || '  FROM op.' || p_table || ' h'
      || '  LEFT JOIN anon_meta.code_lookup d'
      || '    ON d.domain IN (''VALUE_P'', ''VALUE_A'') AND d.old_code = h.' || p_column
      || '  LEFT JOIN anon_meta.code_lookup m ON m.domain = ''AMBIGUOUS'' AND m.old_code = h.' || p_column
      || '  LEFT JOIN (SELECT DISTINCT new_code FROM anon_meta.code_map) c ON c.new_code = h.' || p_column
      || ' WHERE h.' || p_column || ' IS NOT NULL'
      || ' GROUP BY h.' || p_group;

      -- The values of a group of codes of another kind stay: no review item.
      v_review := CASE WHEN p_scope IS NOT NULL THEN p_scope || ' AND ' END
               || 'NOT EXISTS (SELECT 1 FROM (' || v_kind || ') o'
               || ' WHERE o.grp = t.' || p_group || ' AND o.dom = ''OTHER'')';
      EXECUTE IMMEDIATE
         'SELECT COUNT(*) FROM op.' || p_table || ' t'
      || ' WHERE t.' || p_column || ' IN (' || c_set || ')'
      || CASE WHEN p_scope IS NOT NULL THEN ' AND ' || p_scope END
      || '   AND EXISTS (SELECT 1 FROM (' || v_kind || ') o'
      || '                WHERE o.grp = t.' || p_group || ' AND o.dom = ''OTHER'')'
         INTO v_kept;
      IF v_kept > 0 THEN
         say('    ' || RPAD(SUBSTR(p_object || ' [party AND account, kept]', 1, 60), 62) || RPAD('KEPT', 10)
             || TO_CHAR(v_kept, 'FM999,999,999') || ' rows: their group holds codes of another kind');
      END IF;

      IF v_n = 0 OR NOT any_on(g_id, categories) THEN
         count_review(p_table, p_column, c_set, v_review, p_object || ' [party AND account]', c_why);
         RETURN;
      END IF;

      -- The rows to settle, each with the replacement it takes.
      v_pick :=
         'SELECT t.ROWID AS rid, l.new_code'
      || '  FROM op.' || p_table || ' t'
      || '  JOIN (' || v_kind || ') g ON g.grp = t.' || p_group || ' AND g.dom IN (''PARTY'', ''ACCOUNT'')'
      || '  JOIN anon_meta.code_lookup l ON l.domain = g.dom AND l.old_code = t.' || p_column
      || ' WHERE t.' || p_column || ' IN (' || c_set || ')'
      || CASE WHEN p_scope IS NOT NULL THEN ' AND ' || p_scope END;

      EXECUTE IMMEDIATE
         'SELECT COUNT(*), COUNT(CASE WHEN s.new_code LIKE ''' || v_x_like || ''' ESCAPE ''\'' THEN 1 END)'
      || '  FROM (' || v_pick || ') s'
         INTO v_rows, v_x;

      IF g_dry_run THEN
         IF v_rows > 0 THEN
            log_step('CODE', p_object || ' [party AND account, by group]', 'CODE', 'DRYRUN', v_rows,
                     elapsed_ms(v_start), NULL, v_x);
            report(p_object || ' [party AND account, by group]', 'DRYRUN', v_rows, v_x);
         END IF;
         count_review(p_table, p_column, c_set, v_review, p_object || ' [party AND account]', c_why, v_rows);
         RETURN;
      END IF;

      IF v_rows > 0 THEN
         EXECUTE IMMEDIATE
            'MERGE INTO op.' || p_table || ' t USING (' || v_pick || ') s ON (t.ROWID = s.rid)'
         || ' WHEN MATCHED THEN UPDATE SET t.' || p_column || ' = s.new_code';
         v_rows := SQL%ROWCOUNT;
         COMMIT;
         log_step('CODE', p_object || ' [party AND account, by group]', 'CODE', 'OK', v_rows,
                  elapsed_ms(v_start), NULL, v_x);
         report(p_object || ' [party AND account, by group]', 'OK', v_rows, v_x);
      END IF;
      count_review(p_table, p_column, c_set, v_review, p_object || ' [party AND account]', c_why);

   EXCEPTION
      WHEN OTHERS THEN
         log_step('CODE', p_object || ' [party AND account, by group]', 'CODE', 'ERROR', NULL,
                  elapsed_ms(v_start), SQLERRM);
         say('    ERROR on ' || p_object || ': ' || SQLERRM);
         RAISE;
   END resolve_mixed_groups;


   -- A child whose parent text has no node in the child's own tree, and is a
   -- party AND an account (0.5.3). A parent is a node: when every node that
   -- has this text, in the other trees, is of one kind - party nodes
   -- (w_tiers) only, or account nodes (w_compte_banque) only - the parent is
   -- of that kind and takes its translation, as those nodes do. (A node moved
   -- alone to another tree keeps the parent it had in the tree it came from.)
   -- Nodes of both kinds, or none: left for review. Nodes on other screens do
   -- not count. A node an earlier run renamed is found by its replacement.
   -- The nodes are read from op.structure, not from node_lookup: it keeps one
   -- row per tree and code, so a text that is a party node and an account
   -- node of the same tree would show there as one kind.
   -- p_filter selects the children with no parent in their tree (alias t).
   PROCEDURE resolve_orphan_parents(p_filter IN VARCHAR2, p_object IN VARCHAR2) IS
      v_start  NUMBER := DBMS_UTILITY.GET_TIME;
      v_kind   VARCHAR2(4000);
      v_pick   VARCHAR2(4000);
      v_rows   NUMBER;
      v_x      NUMBER;
      v_x_like VARCHAR2(20) := REPLACE(c_prefix_unclassified, '_', '\_') || '%';
      v_object VARCHAR2(300) := p_object || ' [parent not in its tree, by its nodes]';
      c_set    CONSTANT VARCHAR2(200) :=
         'SELECT l.old_code FROM anon_meta.code_lookup l WHERE l.domain = ''AMBIGUOUS''';
      c_party  CONSTANT VARCHAR2(100) := 'x.ecran = ''w_tiers'' AND x.code IN (a.txt, a.p_new)';
      c_acct   CONSTANT VARCHAR2(100) := 'x.ecran = ''w_compte_banque'' AND x.code IN (a.txt, a.a_new)';
      c_why    CONSTANT VARCHAR2(400) :=
         'parents with no node in the child''s tree whose text is both a party and a bank account, '
      || 'and a node of both kinds or of none elsewhere - left unchanged; the intended parent needs review';
   BEGIN
      IF NOT any_on(g_id, categories) THEN
         count_review('STRUCTURE', 'PERE', c_set, p_filter,
                      p_object || ' [parent not in its tree, party AND account]', c_why);
         RETURN;
      END IF;

      -- Each such parent text, with the one kind of its nodes (NULL: both
      -- kinds, or none).
      v_kind :=
         'SELECT a.txt,'
      || '       CASE WHEN COUNT(CASE WHEN ' || c_party || ' THEN 1 END) > 0'
      || '             AND COUNT(CASE WHEN ' || c_acct  || ' THEN 1 END) = 0 THEN ''PARTY'''
      || '            WHEN COUNT(CASE WHEN ' || c_acct  || ' THEN 1 END) > 0'
      || '             AND COUNT(CASE WHEN ' || c_party || ' THEN 1 END) = 0 THEN ''ACCOUNT'''
      || '       END AS dom'
      || '  FROM (SELECT DISTINCT t.pere AS txt, p.new_code AS p_new, b.new_code AS a_new'
      || '          FROM op.structure t'
      || '          LEFT JOIN anon_meta.code_lookup p ON p.domain = ''PARTY'' AND p.old_code = t.pere'
      || '          LEFT JOIN anon_meta.code_lookup b ON b.domain = ''ACCOUNT'' AND b.old_code = t.pere'
      || '         WHERE t.pere IN (' || c_set || ') AND ' || p_filter || ') a'
      || '  JOIN op.structure x'
      || '    ON x.ecran IN (''w_tiers'', ''w_compte_banque'') AND x.code IN (a.txt, a.p_new, a.a_new)'
      || ' GROUP BY a.txt';

      -- The rows to settle, each with the replacement it takes.
      v_pick :=
         'SELECT t.ROWID AS rid, l.new_code'
      || '  FROM op.structure t'
      || '  JOIN (' || v_kind || ') g ON g.txt = t.pere'
      || '  JOIN anon_meta.code_lookup l ON l.domain = g.dom AND l.old_code = t.pere'
      || ' WHERE t.pere IN (' || c_set || ') AND ' || p_filter;

      EXECUTE IMMEDIATE
         'SELECT COUNT(*), COUNT(CASE WHEN s.new_code LIKE ''' || v_x_like || ''' ESCAPE ''\'' THEN 1 END)'
      || '  FROM (' || v_pick || ') s'
         INTO v_rows, v_x;

      IF g_dry_run THEN
         IF v_rows > 0 THEN
            log_step('CODE', v_object, 'CODE', 'DRYRUN', v_rows, elapsed_ms(v_start), NULL, v_x);
            report(v_object, 'DRYRUN', v_rows, v_x);
         END IF;
         count_review('STRUCTURE', 'PERE', c_set, p_filter,
                      p_object || ' [parent not in its tree, party AND account]', c_why, v_rows);
         RETURN;
      END IF;

      IF v_rows > 0 THEN
         EXECUTE IMMEDIATE
            'MERGE INTO op.structure t USING (' || v_pick || ') s ON (t.ROWID = s.rid)'
         || ' WHEN MATCHED THEN UPDATE SET t.pere = s.new_code';
         v_rows := SQL%ROWCOUNT;
         COMMIT;
         log_step('CODE', v_object, 'CODE', 'OK', v_rows, elapsed_ms(v_start), NULL, v_x);
         report(v_object, 'OK', v_rows, v_x);
      END IF;
      count_review('STRUCTURE', 'PERE', c_set, p_filter,
                   p_object || ' [parent not in its tree, party AND account]', c_why);

   EXCEPTION
      WHEN OTHERS THEN
         log_step('CODE', v_object, 'CODE', 'ERROR', NULL, elapsed_ms(v_start), SQLERRM);
         say('    ERROR on ' || p_object || ': ' || SQLERRM);
         RAISE;
   END resolve_orphan_parents;


   -- One CODE column, by its domain. The scope, the group and the | domain are
   -- those of the inventory row: a column can carry several rows.
   PROCEDURE apply_code(p_table IN VARCHAR2, p_column IN VARCHAR2, p_category IN VARCHAR2,
                        p_scope IN VARCHAR2 DEFAULT NULL, p_group IN VARCHAR2 DEFAULT NULL,
                        p_pipe IN VARCHAR2 DEFAULT NULL) IS
      v_object VARCHAR2(300)  := row_label(p_table, p_column, 'CODE', p_category);
      v_scope  VARCHAR2(4000) := p_scope;
      v_group  VARCHAR2(128)  := p_group;
      v_n      NUMBER;
      c_set    CONSTANT VARCHAR2(200) :=
         'SELECT l.old_code FROM anon_meta.code_lookup l WHERE l.domain = ''AMBIGUOUS''';
      -- A child whose parent has no node in the child's own tree - by its
      -- original code, or by what it became.
      c_no_parent CONSTANT VARCHAR2(400) :=
         'NOT EXISTS (SELECT 1 FROM anon_meta.node_lookup n WHERE n.tree = NVL(t.structure, CHR(1))'
      || ' AND n.old_code = t.pere)'
      || ' AND NOT EXISTS (SELECT 1 FROM anon_meta.node_lookup n WHERE n.tree = NVL(t.structure, CHR(1))'
      || ' AND n.new_code = t.pere)';
   BEGIN
      IF NOT column_exists(p_table, p_column) THEN
         log_step('CODE', v_object, 'CODE', 'SKIPPED', NULL, NULL, 'object not found');
         report(v_object, 'SKIPPED');
         RETURN;
      END IF;

      IF p_category = 'PARTY' THEN
         apply_lookup(p_table, p_column, 'PARTY', v_scope, v_object, any_on(g_id, party_categories));
         IF p_pipe IS NOT NULL THEN
            apply_pipe(p_table, p_column, 'PARTY', p_pipe, v_scope, v_object);
         END IF;

      ELSIF p_category = 'BANK_ACCOUNT' THEN
         apply_lookup(p_table, p_column, 'ACCOUNT', v_scope, v_object, g_id('BANK_ACCOUNT') = 'Y');
         IF p_pipe IS NOT NULL THEN
            apply_pipe(p_table, p_column, 'ACCOUNT', p_pipe, v_scope, v_object);
         END IF;

      ELSIF p_category = 'MIXED' THEN
         apply_lookup(p_table, p_column, 'MIXED', v_scope, v_object, any_on(g_id, categories));
         IF v_group IS NOT NULL THEN
            resolve_mixed_groups(p_table, p_column, v_group, v_scope, v_object);
         ELSE
            count_review(p_table, p_column, c_set, v_scope, v_object || ' [party AND account]',
                         'values that are both a party and a bank-account identifier - left unchanged; '
                      || 'a reviewed decision on what this column holds is needed');
         END IF;

      ELSIF p_category = 'NODE_ROLE' AND UPPER(p_table) = 'STRUCTURE' AND UPPER(p_column) = 'CODE' THEN
         -- Only the two identity screens are rename targets.
         apply_node_set('CODE', 'ACCOUNT', v_object || ' [account nodes]', g_id('BANK_ACCOUNT') = 'Y');
         apply_node_set('CODE', 'PARTY',   v_object || ' [party nodes]',   any_on(g_id, party_categories));

      ELSIF p_category = 'NODE_ROLE' AND UPPER(p_table) = 'STRUCTURE' AND UPPER(p_column) = 'PERE' THEN
         -- What the parent node of the same tree became.
         apply_node_set('PERE', NULL, v_object || ' [parent in its tree]', any_on(g_id, categories));

         -- A parent with no node in the child's tree. It takes the translation
         -- of the one domain its text belongs to; a text that is both takes
         -- the kind of its nodes in the other trees, and is left for review
         -- when they are of both kinds or there are none.
         EXECUTE IMMEDIATE 'SELECT COUNT(*) FROM op.structure t WHERE t.pere IS NOT NULL AND ' || c_no_parent
            INTO v_n;
         IF v_n > 0 THEN
            apply_lookup(p_table, p_column, 'MIXED', c_no_parent, v_object || ' [parent not in its tree]',
                         any_on(g_id, categories));
            resolve_orphan_parents(c_no_parent, v_object);
         END IF;

      ELSIF p_category IN ('BIC', 'BIC_BANK', 'BIC_LOCATION', 'BIC_BRANCH') THEN
         -- Never switched off. plan_bic has put what each value becomes in the
         -- lookup that has the name of the category.
         apply_lookup(p_table, p_column, p_category, v_scope, v_object, TRUE);

      ELSE
         RAISE_APPLICATION_ERROR(-20015,
            v_object || ': category ' || p_category || ' is not valid for a CODE rule. '
         || '21_validate_inventory.sql should have stopped this.');
      END IF;
   END apply_code;


   -- Empties one free-text column on the rows p_filter selects (alias t): NULL
   -- where the column takes it; the marker, cut to the column's width, where it
   -- does not - a NOT NULL column, or one whose NULL Oracle refuses at run time
   -- (ORA-01407: a NOT NULL constraint that is not validated, so the
   -- dictionary calls the column nullable). Both remove the content, and
   -- neither is reported as anything but done. Returns the rows changed.
   --
   -- Each statement in one go or in batches (run_change), committed.
   FUNCTION empty_text(p_table IN VARCHAR2, p_column IN VARCHAR2, p_filter IN VARCHAR2,
                       p_object IN VARCHAR2) RETURN NUMBER IS
      v_nullable VARCHAR2(1);
      v_type     VARCHAR2(128);
      v_width    PLS_INTEGER;
      v_mask     VARCHAR2(30);
      v_where    VARCHAR2(4000) := CASE WHEN p_filter IS NOT NULL THEN ' AND (' || p_filter || ')' END;
      e_null_refused EXCEPTION;
      PRAGMA EXCEPTION_INIT(e_null_refused, -1407);
   BEGIN
      SELECT MAX(nullable), MAX(data_type), MAX(char_length)
        INTO v_nullable, v_type, v_width
        FROM all_tab_columns
       WHERE owner = 'OP' AND table_name = UPPER(p_table) AND column_name = UPPER(p_column);

      IF v_nullable = 'Y' THEN
         BEGIN
            RETURN run_change(p_table, p_object,
                              'UPDATE {HINT}op.' || p_table || ' t SET t.' || p_column || ' = NULL'
                           || ' WHERE t.' || p_column || ' IS NOT NULL' || v_where || '{RANGE}',
                              p_parallel => FALSE);
         EXCEPTION
            WHEN e_null_refused THEN
               NULL;   -- the failed statement changed nothing: the marker below
         END;
      END IF;

      IF v_type NOT IN ('VARCHAR2', 'CHAR', 'NVARCHAR2', 'NCHAR') THEN
         RAISE_APPLICATION_ERROR(-20017,
            LOWER(p_table) || '.' || LOWER(p_column) || ' refuses NULL and is ' || v_type
         || ': it can be neither emptied nor anonymized.');
      END IF;

      IF in_unique_key(p_table, p_column) AND v_width >= c_row_id_width THEN
         RETURN run_change(p_table, p_object,
                           'UPDATE {HINT}op.' || p_table || ' t SET t.' || p_column || ' = ROWIDTOCHAR(t.ROWID)'
                        || ' WHERE t.' || p_column || ' <> ROWIDTOCHAR(t.ROWID)' || v_where || '{RANGE}',
                           p_parallel => FALSE);
      END IF;

      v_mask := SUBSTR(c_mask_text, 1, v_width);
      RETURN run_change(p_table, p_object,
                        'UPDATE {HINT}op.' || p_table || ' t SET t.' || p_column || ' = :m'
                     || ' WHERE t.' || p_column || ' <> :m2' || v_where || '{RANGE}',
                        p_mask => v_mask, p_parallel => FALSE);
   END empty_text;


   -- The label of a grouped step: table.[col1,col2,...]. anon_step_log keeps 300
   -- characters of it, and a table with many such columns (histo_operation has
   -- more than twenty) needs more: the first columns are named, the rest counted.
   FUNCTION grouped_label(p_table IN VARCHAR2, p_cols IN VARCHAR2, p_count IN PLS_INTEGER)
      RETURN VARCHAR2
   IS
      v_full VARCHAR2(4000) := LOWER(p_table) || '.[' || p_cols || ']';
      v_head VARCHAR2(300);
   BEGIN
      IF LENGTH(v_full) <= 300 THEN
         RETURN v_full;
      END IF;
      v_head := SUBSTR(v_full, 1, 280);
      v_head := SUBSTR(v_head, 1, INSTR(v_head, ',', -1) - 1);
      RETURN v_head || ',+' || (p_count - (REGEXP_COUNT(v_head, ',') + 1)) || ' more]';
   END grouped_label;


   -- All NULL_OUT columns of one table, in a single statement - over the
   -- whole table, or batch after batch of a big one (run_change).
   --
   -- Grouping matters: histo_reglement has four such columns and is one of the
   -- largest tables in the schema. Four separate statements would mean four
   -- full scans.
   PROCEDURE apply_null_out(p_table IN VARCHAR2) IS
      v_start    NUMBER := DBMS_UTILITY.GET_TIME;
      v_set      VARCHAR2(4000);
      v_where    VARCHAR2(4000);
      v_cols     VARCHAR2(1000);
      v_sql      VARCHAR2(32767);
      v_rows     NUMBER;
      v_present  PLS_INTEGER := 0;
      v_object   VARCHAR2(300);
      v_nullable VARCHAR2(1);
      v_type     VARCHAR2(30);
      v_width    PLS_INTEGER;
      v_mask     VARCHAR2(30);
      e_null_refused EXCEPTION;
      PRAGMA EXCEPTION_INIT(e_null_refused, -1407);

      -- One column's share of the statement. A column with a scope
      -- ([only-if: ...]) changes on the rows the scope selects and keeps its
      -- value on the others; p_differs says when a row still has to change, so
      -- that a re-run is a no-op.
      PROCEDURE add_change(p_column IN VARCHAR2, p_value IN VARCHAR2, p_differs IN VARCHAR2,
                           p_scope IN VARCHAR2, p_name IN VARCHAR2) IS
      BEGIN
         v_present := v_present + 1;
         v_set   := v_set   || CASE WHEN v_set   IS NULL THEN '' ELSE ', ' END
                            || p_column || ' = '
                            || CASE WHEN p_scope IS NULL THEN p_value
                                    ELSE 'CASE WHEN ' || p_scope || ' THEN ' || p_value
                                      || ' ELSE ' || p_column || ' END' END;
         v_where := v_where || CASE WHEN v_where IS NULL THEN '' ELSE ' OR ' END
                            || CASE WHEN p_scope IS NULL THEN p_differs
                                    ELSE '(' || p_scope || ' AND ' || p_differs || ')' END;
         v_cols  := v_cols  || CASE WHEN v_cols  IS NULL THEN '' ELSE ',' END || p_name;
      END add_change;
   BEGIN
      batch_reset;
      IF NOT table_exists(p_table) THEN
         FOR r IN (SELECT column_name FROM anon_meta.anon_inventory
                    WHERE table_name = p_table AND rule = 'NULL_OUT') LOOP
            log_step('NULL_OUT', LOWER(p_table) || '.' || LOWER(r.column_name), 'NULL_OUT',
                     'SKIPPED', NULL, NULL, 'table not found');
         END LOOP;
         report(LOWER(p_table) || '.*', 'SKIPPED');
         RETURN;
      END IF;

      FOR r IN (SELECT column_name, row_scope FROM anon_meta.anon_inventory
                 WHERE table_name = p_table AND rule = 'NULL_OUT'
                 ORDER BY seq) LOOP
         IF detail_off(p_table, r.column_name) THEN
            log_step('NULL_OUT', LOWER(p_table || '.' || r.column_name), 'NULL_OUT', 'DISABLED',
                     NULL, NULL, 'Retained for bank-statement troubleshooting by client choice.');
            CONTINUE;
         END IF;
         IF NOT column_exists(p_table, r.column_name) THEN
            log_step('NULL_OUT', LOWER(p_table) || '.' || LOWER(r.column_name), 'NULL_OUT',
                     'SKIPPED', NULL, NULL, 'column not found');
            CONTINUE;
         END IF;

         SELECT MAX(nullable), MAX(data_type), MAX(char_length)
           INTO v_nullable, v_type, v_width
           FROM all_tab_columns
          WHERE owner = 'OP'
            AND table_name  = UPPER(p_table)
            AND column_name = UPPER(r.column_name);

         IF v_nullable = 'N' THEN
            -- Cannot be emptied - SET ... = NULL would raise ORA-01407 and take
            -- the run with it. Overwrite with a marker instead: the client data
            -- is still removed, and the constraint is still satisfied.
            --
            -- A NOT NULL column that is not character-typed has no marker.
            -- Preflight refuses to start on one, so reaching it here means the
            -- preflight was bypassed: fail rather than skip it quietly.
            IF v_type NOT IN ('VARCHAR2', 'CHAR', 'NVARCHAR2', 'NCHAR') THEN
               RAISE_APPLICATION_ERROR(-20017,
                  LOWER(p_table) || '.' || LOWER(r.column_name) || ' is NOT NULL ' || v_type
               || ' and can be neither emptied nor anonymized.');
            END IF;

            -- A column of a unique key cannot take one marker for every row: it
            -- takes the row's own id, which is unique (in_unique_key).
            IF in_unique_key(p_table, r.column_name) AND v_width >= c_row_id_width THEN
               add_change(r.column_name, 'ROWIDTOCHAR(ROWID)', r.column_name || ' <> ROWIDTOCHAR(ROWID)',
                          r.row_scope,
                          LOWER(r.column_name) || CASE WHEN r.row_scope IS NULL THEN '(anonymized)'
                                                       ELSE '(anonymized+scoped)' END);
               CONTINUE;
            END IF;

            -- Excluding rows already masked keeps a re-run a no-op.
            v_mask := SUBSTR(c_mask_text, 1, v_width);
            add_change(r.column_name, '''' || v_mask || '''', r.column_name || ' <> ''' || v_mask || '''',
                       r.row_scope,
                       LOWER(r.column_name) || CASE WHEN r.row_scope IS NULL THEN '(anonymized)'
                                                    ELSE '(anonymized+scoped)' END);
            CONTINUE;
         END IF;

         add_change(r.column_name, 'NULL', r.column_name || ' IS NOT NULL', r.row_scope,
                    LOWER(r.column_name) || CASE WHEN r.row_scope IS NULL THEN '' ELSE '(scoped)' END);
      END LOOP;

      IF v_present = 0 THEN
         RETURN;
      END IF;

      v_object := grouped_label(p_table, v_cols, v_present);

      IF g_dry_run THEN
         EXECUTE IMMEDIATE 'SELECT COUNT(*) FROM op.' || p_table || ' t WHERE ' || v_where INTO v_rows;
         log_step('NULL_OUT', v_object, 'NULL_OUT', 'DRYRUN', v_rows, elapsed_ms(v_start));
         report(v_object, 'DRYRUN', v_rows);
         RETURN;
      END IF;

      -- The OR of the columns' conditions in parentheses: a batch's range is
      -- ANDed to all of it.
      v_sql := 'UPDATE {HINT}op.' || p_table || ' t'
            || ' SET ' || v_set || ' WHERE (' || v_where || '){RANGE}';

      BEGIN
         v_rows := run_change(p_table, v_object, v_sql);
      EXCEPTION
         WHEN e_null_refused THEN
            -- A column the dictionary calls nullable refused NULL. Column by
            -- column, then: each emptied where it can be, the marker where it
            -- cannot (empty_text). The failed statement changed nothing; the
            -- batches before it are committed, and counted.
            FOR r IN (SELECT column_name, row_scope FROM anon_meta.anon_inventory
                       WHERE table_name = p_table AND rule = 'NULL_OUT'
                       ORDER BY seq) LOOP
               CONTINUE WHEN detail_off(p_table, r.column_name) OR NOT column_exists(p_table, r.column_name);
               v_rows := empty_text(p_table, r.column_name, r.row_scope, v_object);
            END LOOP;
      END;
      v_rows := g_part_rows;

      log_step('NULL_OUT', v_object, 'NULL_OUT',
               CASE WHEN v_rows > 0 THEN 'OK' ELSE 'NOOP' END, v_rows, elapsed_ms(v_start), batch_note);
      report(v_object, CASE WHEN v_rows > 0 THEN 'OK' ELSE 'NOOP' END, v_rows);

   EXCEPTION
      WHEN OTHERS THEN
         -- Stopped between two batches: see apply_lookup.
         IF SQLCODE = c_stopped THEN
            log_step('NULL_OUT', v_object, 'NULL_OUT', 'STOPPED', g_part_rows, elapsed_ms(v_start), SQLERRM);
            report(v_object, 'STOPPED', g_part_rows);
            RAISE;
         END IF;
         log_step('NULL_OUT', v_object, 'NULL_OUT', 'ERROR', NULLIF(g_part_rows, 0), elapsed_ms(v_start),
                  SQLERRM || failed_note);
         say('    ERROR on ' || v_object || ': ' || SQLERRM);
         RAISE;
   END apply_null_out;


   -- DESCRIPTION and SELF_CODE columns of one table sharing one category, for
   -- the owners of one domain, in a single statement.
   --
   -- Both rules write the OWNING IDENTITY'S mapped value - never the row's own
   -- code column. That matters when renaming is off for the category: the code
   -- column then still holds the original, and copying it into a label would
   -- be no mask at all. The owner is found through owner_key, which knows the
   -- identity by its original and by its replacement, so this works whether or
   -- not the identifier phase renamed the row.
   --
   --   SELF_CODE   each field keeps its NULL. An empty phone number is not
   --               client data, and a populated sibling must not fill it in -
   --               the old grouped statement did exactly that.
   --   DESCRIPTION a label: set even when empty, so a screen shows the safe
   --               value rather than a blank.
   PROCEDURE merge_owned(
      p_table    IN VARCHAR2,
      p_rule     IN VARCHAR2,
      p_columns  IN t_names,
      p_domain   IN VARCHAR2,
      p_category IN VARCHAR2,
      p_filter   IN VARCHAR2,
      p_object   IN VARCHAR2)
   IS
      v_start  NUMBER := DBMS_UTILITY.GET_TIME;
      v_switch VARCHAR2(10) := CASE p_rule WHEN 'SELF_CODE' THEN 'attr_on' ELSE 'desc_on' END;
      v_set    VARCHAR2(4000);
      v_change VARCHAR2(4000);
      v_join   VARCHAR2(2000);
      v_merge  VARCHAR2(32767);
      v_rows   NUMBER;
   BEGIN
      batch_reset;
      FOR i IN 1 .. p_columns.COUNT LOOP
         IF p_rule = 'SELF_CODE' THEN
            v_set := v_set || CASE WHEN v_set IS NULL THEN '' ELSE ', ' END
                  || 't.' || p_columns(i) || ' = CASE WHEN t.' || p_columns(i)
                  || ' IS NOT NULL THEN s.new_code END';
            v_change := v_change || CASE WHEN v_change IS NULL THEN '' ELSE ' OR ' END
                     || '(t.' || p_columns(i) || ' IS NOT NULL AND t.' || p_columns(i) || ' <> s.new_code)';
         ELSE
            v_set := v_set || CASE WHEN v_set IS NULL THEN '' ELSE ', ' END
                  || 't.' || p_columns(i) || ' = s.new_code';
            v_change := v_change || CASE WHEN v_change IS NULL THEN '' ELSE ' OR ' END
                     || '(t.' || p_columns(i) || ' IS NULL OR t.' || p_columns(i) || ' <> s.new_code)';
         END IF;
      END LOOP;

      v_join := ' FROM op.' || p_table || ' t'
             || ' JOIN anon_meta.owner_key k ON k.domain = ''' || p_domain || ''''
             || ' AND k.key_code = t.code AND k.' || v_switch || ' = ''Y'''
             || CASE WHEN p_category IS NOT NULL THEN ' AND k.category = ''' || p_category || '''' END
             || CASE WHEN p_filter IS NOT NULL THEN ' WHERE ' || p_filter END;

      IF g_dry_run THEN
         EXECUTE IMMEDIATE 'SELECT COUNT(*)' || v_join
                        || CASE WHEN p_filter IS NOT NULL THEN ' AND (' ELSE ' WHERE (' END
                        || REPLACE(v_change, 's.new_code', 'k.new_code') || ')'
            INTO v_rows;
         log_step(p_rule, p_object, p_rule, 'DRYRUN', v_rows, elapsed_ms(v_start));
         report(p_object, 'DRYRUN', v_rows);
         RETURN;
      END IF;

      -- In one statement or in batches (run_change): the range of a batch
      -- limits the rows the USING query reads.
      v_merge := 'MERGE INTO op.' || p_table || ' t'
              || ' USING (SELECT {HINT}t.ROWID AS rid, k.new_code'
              || '          FROM op.' || p_table || ' t'
              || '          JOIN anon_meta.owner_key k ON k.domain = ''' || p_domain || ''''
              || '           AND k.key_code = t.code AND k.' || v_switch || ' = ''Y'''
              || CASE WHEN p_category IS NOT NULL THEN ' AND k.category = ''' || p_category || '''' END
              || '         WHERE (' || NVL(p_filter, '1 = 1') || '){RANGE}) s'
              || '    ON (t.ROWID = s.rid)'
              || '  WHEN MATCHED THEN UPDATE SET ' || v_set
              || '       WHERE ' || v_change;
      v_rows := run_change(p_table, p_object, v_merge, p_parallel => FALSE);

      log_step(p_rule, p_object, p_rule,
               CASE WHEN v_rows > 0 THEN 'OK' ELSE 'NOOP' END, v_rows, elapsed_ms(v_start), batch_note);
      report(p_object, CASE WHEN v_rows > 0 THEN 'OK' ELSE 'NOOP' END, v_rows);

   EXCEPTION
      WHEN OTHERS THEN
         -- Stopped between two batches: see apply_lookup.
         IF SQLCODE = c_stopped THEN
            log_step(p_rule, p_object, p_rule, 'STOPPED', g_part_rows, elapsed_ms(v_start), SQLERRM);
            report(p_object, 'STOPPED', g_part_rows);
            RAISE;
         END IF;
         log_step(p_rule, p_object, p_rule, 'ERROR', NULLIF(g_part_rows, 0), elapsed_ms(v_start),
                  SQLERRM || failed_note);
         say('    ERROR on ' || p_object || ': ' || SQLERRM);
         RAISE;
   END merge_owned;


   PROCEDURE apply_self_code(
      p_table    IN VARCHAR2,
      p_category IN VARCHAR2,
      p_rule     IN VARCHAR2)
   IS
      v_object   VARCHAR2(300);
      v_columns  t_names := t_names();
      v_names    VARCHAR2(1000);
      v_switches t_flags;
      c_account  CONSTANT VARCHAR2(100) := 't.ecran = ''w_compte_banque''';
      c_party    CONSTANT VARCHAR2(100) := 't.ecran = ''w_tiers''';
   BEGIN
      v_object := LOWER(p_table) || '.[' || LOWER(p_rule) || '/' || LOWER(p_category) || ']';

      IF NOT table_exists(p_table) OR NOT column_exists(p_table, 'code') THEN
         log_step(p_rule, v_object, p_rule, 'SKIPPED', NULL, NULL,
                  'table or its code column not found');
         report(v_object, 'SKIPPED');
         RETURN;
      END IF;

      -- DESCRIPTION and SELF_CODE are gated by their own switches - labels by
      -- _DESCRIPTION, attributes and addresses by _ATTRIBUTES - and neither
      -- depends on whether identifiers are renamed.
      IF p_rule = 'SELF_CODE' THEN
         v_switches := g_attr;
      ELSE
         v_switches := g_desc;
      END IF;

      IF NOT any_on(v_switches, categories_of(p_category)) THEN
         log_step(p_rule, v_object, p_rule, 'DISABLED');
         report(v_object, 'DISABLED');
         RETURN;
      END IF;

      FOR r IN (SELECT column_name FROM anon_meta.anon_inventory
                 WHERE table_name = p_table AND rule = p_rule AND category = p_category
                 ORDER BY seq) LOOP
         IF NOT column_exists(p_table, r.column_name) THEN
            log_step(p_rule, LOWER(p_table) || '.' || LOWER(r.column_name), p_rule,
                     'SKIPPED', NULL, NULL, 'column not found');
            CONTINUE;
         END IF;
         v_columns.EXTEND;
         v_columns(v_columns.COUNT) := r.column_name;
         v_names := v_names || CASE WHEN v_names IS NULL THEN '' ELSE ',' END || LOWER(r.column_name);
      END LOOP;

      IF v_columns.COUNT = 0 THEN
         RETURN;
      END IF;

      v_object := LOWER(p_table) || '.[' || v_names || ']';

      IF p_category = 'NODE_ROLE' THEN
         -- A node's label belongs to the identity its role names.
         IF v_switches('BANK_ACCOUNT') = 'Y' THEN
            merge_owned(p_table, p_rule, v_columns, 'ACCOUNT', NULL, c_account,
                        v_object || ' [account nodes]');
         END IF;
         IF any_on(v_switches, party_categories) THEN
            merge_owned(p_table, p_rule, v_columns, 'PARTY', NULL, c_party,
                        v_object || ' [party nodes]');
         END IF;
      ELSIF p_category = 'BANK_ACCOUNT' THEN
         merge_owned(p_table, p_rule, v_columns, 'ACCOUNT', NULL, NULL, v_object);
      ELSIF p_category = 'PARTY' THEN
         merge_owned(p_table, p_rule, v_columns, 'PARTY', NULL, NULL, v_object);
      ELSIF p_category IN ('ENTITY', 'PORTFOLIO', 'COUNTERPARTY', 'UNCLASSIFIED_PARTY') THEN
         merge_owned(p_table, p_rule, v_columns, 'PARTY', p_category, NULL, v_object);
      ELSE
         RAISE_APPLICATION_ERROR(-20015,
            v_object || ': category ' || p_category || ' is not valid for a ' || p_rule || ' rule. '
         || '21_validate_inventory.sql should have stopped this.');
      END IF;
   END apply_self_code;


   PROCEDURE apply_bank_details IS
      v_start NUMBER := DBMS_UTILITY.GET_TIME;
      v_source VARCHAR2(32767);
      v_select VARCHAR2(6000);
      v_set VARCHAR2(6000);
      v_diff VARCHAR2(6000);
      v_country VARCHAR2(100) := 'NULL';
      v_layout VARCHAR2(100) := 'NULL';
      v_rows NUMBER;
      v_status VARCHAR2(10);
      v_cols VARCHAR2(500);
      v_obj VARCHAR2(600) := 'compte_banque [synthetic bank details]';
   BEGIN
      IF column_exists('COMPTE_BANQUE','CODE_PAYSISO') THEN
         v_country := 't.code_paysiso';
      END IF;
      IF column_exists('COMPTE_BANQUE','CODE_BBAN') THEN v_layout := 't.code_bban'; END IF;
      FOR r IN (SELECT column_name FROM anon_meta.anon_inventory
                 WHERE table_name = 'COMPTE_BANQUE' AND rule = 'DERIVE' ORDER BY seq) LOOP
         IF NOT column_exists('COMPTE_BANQUE',r.column_name) THEN
            log_step('DERIVE', LOWER('compte_banque.' || r.column_name), 'DERIVE', 'SKIPPED', NULL, NULL, 'not present');
         ELSIF g_mask_master = 'N' THEN
            log_step('DERIVE', LOWER('compte_banque.' || r.column_name), 'DERIVE', 'DISABLED', NULL, NULL,
                     'Retained for bank-statement troubleshooting by client choice.');
         ELSE
            v_select := v_select || ', t.' || r.column_name || ' old_' || r.column_name
               || ', CASE WHEN t.' || r.column_name || ' IS NOT NULL THEN op.anon_engine.bank_value(k.new_code,'''
               || r.column_name || ''',' || v_country || ',' || v_layout || ') END ' || r.column_name;
            v_cols := v_cols || CASE WHEN v_cols IS NOT NULL THEN ',' END || LOWER(r.column_name);
            v_set := v_set || CASE WHEN v_set IS NOT NULL THEN ', ' END
                     || 't.' || r.column_name || '=s.' || r.column_name;
            v_diff := v_diff || CASE WHEN v_diff IS NOT NULL THEN ' OR ' END
                      || 's.old_' || r.column_name || ' <> s.' || r.column_name;
         END IF;
      END LOOP;
      IF v_set IS NULL THEN RETURN; END IF;
      v_obj := 'compte_banque.[' || v_cols || ']';
      -- Both sides of the plan resolve the same account on fresh, resumed and ID-off runs.
      v_source := 'SELECT t.rowid rid' || v_select || ' FROM op.compte_banque t LEFT JOIN ('
               || 'SELECT old_code key_code,new_code FROM anon_meta.identity_plan WHERE run_id=:r1 AND domain=''ACCOUNT'''
               || ' UNION ALL SELECT new_code,new_code FROM anon_meta.identity_plan WHERE run_id=:r2 AND domain=''ACCOUNT'''
               || ' AND new_code IS NOT NULL AND new_code<>old_code) k ON k.key_code=t.code';
      IF g_dry_run THEN
         EXECUTE IMMEDIATE 'SELECT COUNT(*) FROM (' || v_source || ') s WHERE ' || v_diff
            INTO v_rows USING g_run_id, g_run_id;
         v_status := 'DRYRUN';
      ELSE
         EXECUTE IMMEDIATE 'MERGE INTO op.compte_banque t USING (' || v_source || ') s ON (t.rowid=s.rid)'
                        || ' WHEN MATCHED THEN UPDATE SET ' || v_set || ' WHERE ' || v_diff
            USING g_run_id, g_run_id;
         v_rows := SQL%ROWCOUNT;
         COMMIT;
         v_status := CASE WHEN v_rows > 0 THEN 'OK' ELSE 'NOOP' END;
      END IF;
      log_step('DERIVE', v_obj, 'DERIVE', v_status, v_rows, elapsed_ms(v_start));
      report(v_obj, v_status, v_rows);
   EXCEPTION
      WHEN OTHERS THEN
         log_step('DERIVE', v_obj, 'DERIVE', 'ERROR', NULL, elapsed_ms(v_start), SQLERRM);
         RAISE;
   END apply_bank_details;


   -- NULL counts of every SELF_CODE column before masking, so the verifier can
   -- prove that no empty field was filled in.
   PROCEDURE capture_baseline IS
      v_total NUMBER;
      v_null  NUMBER;
   BEGIN
      DELETE FROM anon_meta.field_baseline
       WHERE run_id <> NVL((SELECT MAX(run_id) FROM anon_meta.anon_run
                             WHERE run_mode = 'EXECUTE' AND status = 'COMPLETED'), -1);

      FOR r IN (SELECT table_name, column_name FROM anon_meta.anon_inventory
                 WHERE rule IN ('SELF_CODE','DERIVE') ORDER BY seq) LOOP
         CONTINUE WHEN NOT column_exists(r.table_name, r.column_name);
         EXECUTE IMMEDIATE 'SELECT COUNT(*), COUNT(*) - COUNT(' || r.column_name || ') FROM op.'
                        || r.table_name INTO v_total, v_null;
         INSERT INTO anon_meta.field_baseline (run_id, table_name, column_name, total_rows, null_rows)
         VALUES (g_run_id, r.table_name, r.column_name, v_total, v_null);
      END LOOP;
      COMMIT;
   END capture_baseline;


   PROCEDURE apply_inventory IS
      v_rows   NUMBER;
      v_total  NUMBER;
      v_done   NUMBER;
      v_wtotal NUMBER;
      v_wdone  NUMBER;
      v_weight NUMBER;
      v_stage  VARCHAR2(40);
   BEGIN
      -- Order is not arbitrary.
      --
      -- 1. NULL_OUT first. Clearing the free text on the big history tables up
      --    front keeps the largest statements at the start of the run.
      -- 2. CODE second.
      -- 3. DESCRIPTION and SELF_CODE last. They find their owner by original
      --    or replacement, so they do not depend on step 2 having run - the
      --    order is kept so that the log reads in the same order every time.
      --
      -- Each phase reports its progress (progress) before every table or
      -- column, weighed by the rows of the tables (table_weight), and reads
      -- the stop request (check_stop).

      -- ORDER BY MIN(seq) keeps the inventory's own order, so the sequence of
      -- work matches the CSV and the log reads in the same order as the file.
      --
      -- MIN(seq) is deliberately NOT given an alias of "seq": an alias with the
      -- same name as the column shadows it in ORDER BY, which turns MIN(seq)
      -- into MIN(MIN(seq)) and fails with ORA-00935.
      say('  --- Free text and PII -----------------------------------------');
      v_stage  := CASE WHEN g_dry_run THEN 'counting free text' ELSE 'emptying free text' END;

      -- The progress of each phase counts what is in this database: the
      -- tables of free text, the identifier columns, the label and attribute
      -- columns. What is not here is logged SKIPPED and takes no time.
      SELECT COUNT(*), NVL(SUM(CASE WHEN t.table_name IS NULL THEN 1 ELSE NVL(t.num_rows, 10000) + 1 END), 0)
        INTO v_total, v_wtotal
        FROM (SELECT DISTINCT table_name FROM anon_meta.anon_inventory WHERE rule = 'NULL_OUT') i
        JOIN (SELECT DISTINCT table_name FROM all_tab_columns WHERE owner = 'OP') h ON h.table_name = i.table_name
        LEFT JOIN all_tables t ON t.owner = 'OP' AND t.table_name = i.table_name;
      v_done  := 0;
      v_wdone := 0;
      FOR t IN (SELECT table_name
                  FROM anon_meta.anon_inventory
                 WHERE rule = 'NULL_OUT'
                 GROUP BY table_name
                 ORDER BY MIN(seq)) LOOP
         check_stop;
         IF table_exists(t.table_name) THEN
            v_weight := table_weight(t.table_name);
            progress('NULL_OUT', v_stage, v_done, v_total, LOWER(t.table_name), v_wdone, v_weight, v_wtotal);
            apply_null_out(t.table_name);
            v_done  := v_done + 1;
            v_wdone := v_wdone + v_weight;
         ELSE
            apply_null_out(t.table_name);
         END IF;
      END LOOP;

      check_stop;
      apply_bank_details;
      say('');

      say('  --- Identifiers -----------------------------------------------');
      v_stage := CASE WHEN g_dry_run THEN 'counting identifiers' ELSE 'renaming identifiers' END;
      SELECT COUNT(*), NVL(SUM(CASE WHEN t.table_name IS NULL THEN 1 ELSE NVL(t.num_rows, 10000) + 1 END), 0)
        INTO v_total, v_wtotal
        FROM anon_meta.anon_inventory i
        JOIN all_tab_columns c ON c.owner = 'OP' AND c.table_name = i.table_name AND c.column_name = i.column_name
        LEFT JOIN all_tables t ON t.owner = 'OP' AND t.table_name = i.table_name
       WHERE i.rule = 'CODE';
      v_done  := 0;
      v_wdone := 0;
      FOR r IN (SELECT table_name, column_name, category, row_scope, group_by, pipe_domain
                  FROM anon_meta.anon_inventory
                 WHERE rule = 'CODE'
                 ORDER BY seq) LOOP
         check_stop;
         IF column_exists(r.table_name, r.column_name) THEN
            v_weight := table_weight(r.table_name);
            progress('CODE', v_stage, v_done, v_total,
                     row_label(r.table_name, r.column_name, 'CODE', r.category),
                     v_wdone, v_weight, v_wtotal);
            apply_code(r.table_name, r.column_name, r.category, r.row_scope, r.group_by, r.pipe_domain);
            v_done  := v_done + 1;
            v_wdone := v_wdone + v_weight;
         ELSE
            apply_code(r.table_name, r.column_name, r.category, r.row_scope, r.group_by, r.pipe_domain);
         END IF;
      END LOOP;

      -- Record which translations are now applied to identifiers IN THIS DATA:
      -- renamed by this run, or found already renamed by an earlier run on the
      -- same data. EPF carries only those over. A translation used only to mask
      -- a label must not rename anything downstream - and neither must one that
      -- was applied to an earlier import of the data, since replaced.
      IF NOT g_dry_run THEN
         UPDATE anon_meta.code_map c
            SET c.id_applied =
                   (SELECT CASE WHEN p.id_on = 'Y' OR p.seen_renamed = 'Y' THEN 'Y' END
                      FROM anon_meta.identity_plan p
                     WHERE p.run_id = g_run_id
                       AND p.map_category = c.category
                       AND p.old_code = c.old_code)
          WHERE (c.category, c.old_code) IN (SELECT p.map_category, p.old_code
                                               FROM anon_meta.identity_plan p
                                              WHERE p.run_id = g_run_id
                                                AND p.new_code IS NOT NULL);
         SELECT COUNT(*) INTO v_rows
           FROM anon_meta.identity_plan p
          WHERE p.run_id = g_run_id AND p.new_code IS NOT NULL
            AND (p.id_on = 'Y' OR p.seen_renamed = 'Y');
         COMMIT;
         log_step('METADATA', 'code_map.id_applied', NULL, 'OK', v_rows, NULL,
                  'translations applied to identifiers in this data');
      END IF;
      say('');

      say('  --- Labels and attributes -------------------------------------');
      v_stage := CASE WHEN g_dry_run THEN 'counting labels and attributes' ELSE 'masking labels and attributes' END;
      -- Counted by column: one statement covers the columns of a table that
      -- share a rule and a category, and weighs as its table.
      SELECT COUNT(*), NVL(SUM(w), 0)
        INTO v_total, v_wtotal
        FROM (SELECT i.table_name, i.column_name,
                     CASE WHEN ROW_NUMBER() OVER (PARTITION BY i.table_name, i.category, i.rule ORDER BY i.seq) = 1
                          THEN CASE WHEN t.table_name IS NULL THEN 1 ELSE NVL(t.num_rows, 10000) + 1 END
                          ELSE 0 END AS w
                FROM anon_meta.anon_inventory i
                JOIN all_tab_columns c ON c.owner = 'OP' AND c.table_name = i.table_name AND c.column_name = i.column_name
                LEFT JOIN all_tables t ON t.owner = 'OP' AND t.table_name = i.table_name
               WHERE i.rule IN ('DESCRIPTION', 'SELF_CODE'));
      v_done  := 0;
      v_wdone := 0;
      progress('LABELS', v_stage, v_done, v_total, NULL, v_wdone, NULL, v_wtotal);
      IF NOT g_dry_run THEN
         capture_baseline;
      END IF;
      FOR g IN (SELECT i.table_name, i.category, i.rule,
                       COUNT(c.column_name) AS here
                  FROM anon_meta.anon_inventory i
                  LEFT JOIN all_tab_columns c
                         ON c.owner = 'OP' AND c.table_name = i.table_name AND c.column_name = i.column_name
                 WHERE i.rule IN ('DESCRIPTION', 'SELF_CODE')
                 GROUP BY i.table_name, i.category, i.rule
                 ORDER BY MIN(i.seq)) LOOP
         check_stop;
         IF g.here > 0 THEN
            v_weight := table_weight(g.table_name);
            progress('LABELS', v_stage, v_done, v_total, LOWER(g.table_name) || ' (' || LOWER(g.rule) || ')',
                     v_wdone, v_weight, v_wtotal);
            apply_self_code(g.table_name, g.category, g.rule);
            v_done  := v_done + g.here;
            v_wdone := v_wdone + v_weight;
         ELSE
            apply_self_code(g.table_name, g.category, g.rule);
         END IF;
      END LOOP;
      progress('LABELS', v_stage, v_done, v_total, NULL, v_wdone, NULL, v_wtotal);
      say('');
   END apply_inventory;


   -- =========================================================================
   -- Triggers
   -- =========================================================================

   PROCEDURE set_triggers(p_enable IN BOOLEAN) IS
      v_action  VARCHAR2(10) := CASE WHEN p_enable THEN 'ENABLE' ELSE 'DISABLE' END;
      v_done    PLS_INTEGER := 0;
      v_failed  PLS_INTEGER := 0;
      v_start   NUMBER := DBMS_UTILITY.GET_TIME;
   BEGIN
      FOR t IN (SELECT trigger_name FROM all_triggers WHERE owner = 'OP') LOOP
         BEGIN
            EXECUTE IMMEDIATE 'ALTER TRIGGER op."' || t.trigger_name || '" ' || v_action;
            v_done := v_done + 1;
         EXCEPTION
            WHEN OTHERS THEN
               v_failed := v_failed + 1;
         END;
      END LOOP;

      log_step('TRIGGERS', v_action, NULL,
               CASE WHEN v_failed = 0 THEN 'OK' ELSE 'NOOP' END,
               v_done, elapsed_ms(v_start),
               CASE WHEN v_failed > 0 THEN v_failed || ' could not be altered' END);

      say('    triggers ' || LOWER(v_action) || 'd: ' || v_done
          || CASE WHEN v_failed > 0 THEN '   (' || v_failed || ' failed)' ELSE '' END);
   END set_triggers;


   -- =========================================================================
   -- Summary
   -- =========================================================================

   -- Where the unclassified parties' X_ values went - or would go - by table,
   -- from the counts each CODE step logged. Counts only.
   PROCEDURE print_unclassified_by_table IS
      v_parties NUMBER;
      v_rows    NUMBER := 0;
      v_tables  PLS_INTEGER := 0;
   BEGIN
      SELECT COUNT(*) INTO v_parties
        FROM anon_meta.identity_plan
       WHERE run_id = g_run_id AND domain = 'PARTY' AND category = 'UNCLASSIFIED_PARTY';
      IF v_parties = 0 THEN
         RETURN;
      END IF;

      say('');
      say('    Unclassified parties (X_): ' || n(v_parties) || ' - identifiers '
          || CASE WHEN g_dry_run THEN 'that would be renamed to X_' ELSE 'renamed to X_ by this run' END
          || ', by table');
      -- The total is NOT aliased x_rows: an alias with the column's name
      -- shadows it in ORDER BY and nests the SUM (ORA-00935).
      FOR t IN (SELECT REGEXP_SUBSTR(object_name, '^[^.]+')                     AS table_name,
                       SUM(x_rows)                                               AS n_x,
                       COUNT(DISTINCT REGEXP_SUBSTR(object_name, '^[^ ]+'))      AS cols
                  FROM anon_meta.anon_step_log
                 WHERE run_id = g_run_id AND phase = 'CODE' AND x_rows > 0
                 GROUP BY REGEXP_SUBSTR(object_name, '^[^.]+')
                 ORDER BY n_x DESC, table_name) LOOP
         say('      ' || RPAD(t.table_name || ' ', 38, '.') || ' ' || RPAD(n(t.n_x) || ' row'
             || CASE WHEN t.n_x <> 1 THEN 's' END, 14) || t.cols || ' column'
             || CASE WHEN t.cols <> 1 THEN 's' END);
         v_rows   := v_rows + t.n_x;
         v_tables := v_tables + 1;
      END LOOP;

      IF v_tables = 0 THEN
         say('      none' || CASE WHEN g_id('UNCLASSIFIED_PARTY') = 'N'
                                THEN ' - ANONYMIZE_UNCLASSIFIED_PARTY=n keeps their codes' END);
      ELSE
         say('      ' || RPAD('total ', 38, '.') || ' ' || n(v_rows) || ' row' || CASE WHEN v_rows <> 1 THEN 's' END
             || ' in ' || v_tables || ' table' || CASE WHEN v_tables <> 1 THEN 's' END);
      END IF;
      say('      Why each is X_ is under "Unclassified parties (X_)" in Preflight'
          || CASE WHEN g_dry_run THEN ', with one query per reason to list them.' ELSE '.' END);
   END print_unclassified_by_table;


   PROCEDURE print_summary IS
      v_elapsed NUMBER;
   BEGIN
      SELECT NVL(SUM(elapsed_ms), 0) / 1000 INTO v_elapsed
        FROM anon_meta.anon_step_log WHERE run_id = g_run_id;

      say('');
      say('  ==============================================================');
      say('   Run ' || g_run_id || ' summary (' || g_mode || ')');
      say('  ==============================================================');
      say('    applied ........... ' || g_count_ok);
      say('    no rows matched ... ' || g_count_noop);
      say('    skipped ........... ' || g_count_skipped || '   (not present on this instance)');
      say('    disabled .......... ' || g_count_disabled || '   (excluded by configuration)');
      say('    review required ... ' || g_count_review || '   (left unchanged: role or domain ambiguous)');
      say('    errors ............ ' || g_count_error);
      say('    rows affected ..... ' || TO_CHAR(g_rows_total, 'FM999,999,999,999'));
      IF g_batched_items > 0 THEN
         say('    in batches ........ ' || counted(g_batched_items, 'item', 'items') || ', '
             || counted(g_batches_run, 'batch', 'batches') || ' committed one by one');
      END IF;
      say('    step time ......... ' || TO_CHAR(ROUND(v_elapsed), 'FM999,999') || 's');
      say('  ==============================================================');

      IF g_count_review > 0 THEN
         say('');
         say('    ' || g_count_review || ' item(s) hold values that were deliberately left alone');
         say('    because their role could not be established. They are client');
         say('    identifiers still in place; verification reports REVIEW until a');
         say('    reviewed decision covers them:');
         say('      SELECT object_name, rows_affected, message FROM anon_meta.anon_step_log');
         say('       WHERE run_id = ' || g_run_id || ' AND status = ''REVIEW'';');
      END IF;

      IF g_count_noop > 0 THEN
         say('');
         say('    ' || g_count_noop || ' item(s) matched no rows. That is expected for a');
         say('    column that was already clean, but on a column you expected to');
         say('    change it means the name is wrong or the mapping is empty:');
         say('      SELECT object_name FROM anon_meta.anon_step_log');
         say('       WHERE run_id = ' || g_run_id || ' AND status = ''NOOP'';');
      END IF;

      print_unclassified_by_table;
      say('');
   END print_summary;


   -- A run takes, roughly: the planning the dry run took; the writing, at
   -- the rate of the last completed run on this database (rows changed per
   -- second of work), or else the dry run's own scans plus the rows to change
   -- at a default rate; and the verification, about one more pass of scans.
   -- The default rate is what two complete runs of 19.5 million rows measured
   -- on a shared test server (about 10,000 to 11,000 rows a second of work,
   -- 12,000 once the planning and the verification are counted in).
   FUNCTION estimate(p_dry_run_id IN NUMBER) RETURN VARCHAR2 IS
      c_work        CONSTANT VARCHAR2(100) := ',NULL_OUT,CODE,DESCRIPTION,SELF_CODE,';
      c_default_rps CONSTANT NUMBER := 12000;
      v_db          VARCHAR2(30);
      v_started     DATE;
      v_planned     DATE;
      v_plan_s      NUMBER;
      v_count_s     NUMBER;
      v_rows        NUMBER;
      v_basis       NUMBER;
      v_rows_e      NUMBER;
      v_work_e      NUMBER;
      v_write_s     NUMBER;
   BEGIN
      SELECT MAX(db_name), MAX(CAST(started_at AS DATE)) INTO v_db, v_started
        FROM anon_meta.anon_run WHERE run_id = p_dry_run_id;
      SELECT MIN(CAST(logged_at AS DATE)),
             NVL(SUM(CASE WHEN INSTR(c_work, ',' || phase || ',') > 0 THEN elapsed_ms END), 0) / 1000,
             NVL(SUM(CASE WHEN INSTR(c_work, ',' || phase || ',') > 0 AND status = 'DRYRUN'
                          THEN rows_affected END), 0)
        INTO v_planned, v_count_s, v_rows
        FROM anon_meta.anon_step_log
       WHERE run_id = p_dry_run_id AND phase NOT IN ('PREFLIGHT', 'METADATA', 'TRIGGERS');
      v_plan_s := GREATEST(NVL((v_planned - v_started) * 86400, 0), 0);

      SELECT MAX(r.run_id) INTO v_basis
        FROM anon_meta.anon_run r
       WHERE r.run_mode = 'EXECUTE' AND r.status = 'COMPLETED' AND r.db_name = v_db
         AND (SELECT NVL(SUM(s.rows_affected), 0) FROM anon_meta.anon_step_log s
               WHERE s.run_id = r.run_id AND s.status = 'OK'
                 AND INSTR(c_work, ',' || s.phase || ',') > 0) >= 10000;

      IF v_basis IS NOT NULL THEN
         SELECT SUM(CASE WHEN status = 'OK' THEN rows_affected END), SUM(elapsed_ms) / 1000
           INTO v_rows_e, v_work_e
           FROM anon_meta.anon_step_log
          WHERE run_id = v_basis AND INSTR(c_work, ',' || phase || ',') > 0;
         v_write_s := v_rows * v_work_e / v_rows_e;
         RETURN ROUND(v_plan_s + v_write_s + v_count_s) || '|R-' || LPAD(v_basis, 6, '0');
      END IF;

      v_write_s := v_count_s + v_rows / c_default_rps;
      RETURN ROUND(v_plan_s + v_write_s + v_count_s) || '|default';
   END estimate;

END anon_engine;
/

SHOW ERRORS

SET DEFINE ON
