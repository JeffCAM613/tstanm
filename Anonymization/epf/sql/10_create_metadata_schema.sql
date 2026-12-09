-- ============================================================================
-- EPF v4 metadata
-- ============================================================================
-- Run as SYS after the OP v4 metadata schema has been installed.
--
-- Usage:
--   @epf/sql/10_create_metadata_schema.sql ANON_META OPPAYMENTS USERS USERS
--
-- EPF state is kept in separate tables so the EPF engine cannot overwrite OP
-- run state or inventory. The target-data owner is OPPAYMENTS; only the
-- metadata owner and engine owner are parameterized for isolated fixtures.
-- Existing objects are preserved.
-- ============================================================================

DEFINE meta_owner = &1
DEFINE epf_owner = &2
DEFINE tbs_data = &3
DEFINE tbs_index = &4

SET SERVEROUTPUT ON SIZE UNLIMITED FORMAT WRAPPED
SET FEEDBACK OFF
SET VERIFY OFF
SET ECHO OFF
WHENEVER SQLERROR EXIT SQL.SQLCODE

DECLARE
   c_meta_owner CONSTANT VARCHAR2(128) := UPPER('&meta_owner');
   c_epf_owner  CONSTANT VARCHAR2(128) := UPPER('&epf_owner');
   c_tbs_data   CONSTANT VARCHAR2(128) := UPPER('&tbs_data');
   c_tbs_index  CONSTANT VARCHAR2(128) := UPPER('&tbs_index');
   v_count      PLS_INTEGER;

   PROCEDURE ensure_table(p_name IN VARCHAR2, p_ddl IN VARCHAR2) IS
      v_exists PLS_INTEGER;
   BEGIN
      SELECT COUNT(*)
        INTO v_exists
        FROM dba_tables
       WHERE owner = c_meta_owner
         AND table_name = UPPER(p_name);
      IF v_exists = 0 THEN
         EXECUTE IMMEDIATE p_ddl;
         DBMS_OUTPUT.PUT_LINE('  created ' || LOWER(c_meta_owner) || '.' || LOWER(p_name));
      ELSE
         DBMS_OUTPUT.PUT_LINE('  kept ' || LOWER(c_meta_owner) || '.' || LOWER(p_name));
      END IF;
   END ensure_table;

   PROCEDURE ensure_sequence(p_name IN VARCHAR2) IS
      v_exists PLS_INTEGER;
   BEGIN
      SELECT COUNT(*)
        INTO v_exists
        FROM dba_sequences
       WHERE sequence_owner = c_meta_owner
         AND sequence_name = UPPER(p_name);
      IF v_exists = 0 THEN
         EXECUTE IMMEDIATE 'CREATE SEQUENCE ' || c_meta_owner || '.' || p_name
                        || ' START WITH 1 INCREMENT BY 1 CACHE 100';
         DBMS_OUTPUT.PUT_LINE('  created ' || LOWER(c_meta_owner) || '.' || LOWER(p_name));
      END IF;
   END ensure_sequence;

   -- A privilege on an object outside ANON_META, given only when OPPAYMENTS
   -- holds none (directly or through PUBLIC), and then written to epf_grant:
   -- --cleanup (run/cleanup.sql) revokes what the tool gave, never what it found.
   PROCEDURE give(p_owner IN VARCHAR2, p_object IN VARCHAR2, p_privilege IN VARCHAR2) IS
      v_held PLS_INTEGER;
   BEGIN
      SELECT COUNT(*) INTO v_held FROM dba_tab_privs
       WHERE owner = p_owner AND table_name = p_object AND privilege = p_privilege
         AND grantee IN (c_epf_owner, 'PUBLIC');
      IF v_held = 0 THEN
         EXECUTE IMMEDIATE 'GRANT ' || p_privilege || ' ON ' || p_owner || '.' || p_object || ' TO ' || c_epf_owner;
         EXECUTE IMMEDIATE 'MERGE INTO ' || c_meta_owner || '.epf_grant g'
                        || ' USING (SELECT :1 o, :2 n, :3 p FROM dual) s'
                        || ' ON (g.object_owner = s.o AND g.object_name = s.n AND g.privilege = s.p)'
                        || ' WHEN NOT MATCHED THEN INSERT (object_owner, object_name, privilege) VALUES (s.o, s.n, s.p)'
            USING p_owner, p_object, p_privilege;
         DBMS_OUTPUT.PUT_LINE('  granted ' || p_privilege || ' on ' || LOWER(p_owner || '.' || p_object)
                              || ' to ' || LOWER(c_epf_owner));
      END IF;
   END give;

   -- ANON_META may write in a tablespace of the EPF tables: OP gave it a quota
   -- on OP's tablespaces only, and these are those of OPPAYMENTS unless
   -- config/anonymization_epf.ini names others.
   PROCEDURE ensure_quota(p_tbs IN VARCHAR2) IS
      v_unlimited PLS_INTEGER;
   BEGIN
      SELECT COUNT(*) INTO v_unlimited FROM dba_ts_quotas
       WHERE username = c_meta_owner AND tablespace_name = p_tbs AND max_bytes = -1;
      IF v_unlimited = 0 THEN
         EXECUTE IMMEDIATE 'ALTER USER ' || c_meta_owner || ' QUOTA UNLIMITED ON ' || p_tbs;
         DBMS_OUTPUT.PUT_LINE('  quota on ' || LOWER(p_tbs) || ' given to ' || LOWER(c_meta_owner));
      END IF;
   END ensure_quota;
BEGIN
   IF NOT REGEXP_LIKE(c_meta_owner, '^[A-Z][A-Z0-9_$#]{0,29}$')
      OR NOT REGEXP_LIKE(c_epf_owner, '^[A-Z][A-Z0-9_$#]{0,29}$')
      OR NOT REGEXP_LIKE(c_tbs_data, '^[A-Z][A-Z0-9_$#]{0,29}$')
      OR NOT REGEXP_LIKE(c_tbs_index, '^[A-Z][A-Z0-9_$#]{0,29}$') THEN
      RAISE_APPLICATION_ERROR(-20801, 'Invalid owner or tablespace name.');
   END IF;

   SELECT COUNT(*) INTO v_count FROM dba_users WHERE username = c_meta_owner;
   IF v_count = 0 THEN
      RAISE_APPLICATION_ERROR(-20802, c_meta_owner || ' must exist before EPF metadata is installed.');
   END IF;

   SELECT COUNT(*) INTO v_count FROM dba_users WHERE username = c_epf_owner;
   IF v_count = 0 THEN
      RAISE_APPLICATION_ERROR(-20803, c_epf_owner || ' must exist before the EPF engine is installed.');
   END IF;

   ensure_quota(c_tbs_data);
   IF c_tbs_index <> c_tbs_data THEN
      ensure_quota(c_tbs_index);
   END IF;

   ensure_table('EPF_RUN', 'CREATE TABLE ' || c_meta_owner || '.epf_run (
      run_id NUMBER NOT NULL,
      op_run_id NUMBER NOT NULL,
      run_mode VARCHAR2(10) NOT NULL,
      status VARCHAR2(20) NOT NULL,
      started_at TIMESTAMP DEFAULT SYSTIMESTAMP NOT NULL,
      finished_at TIMESTAMP,
      db_name VARCHAR2(30) NOT NULL,
      os_user VARCHAR2(60),
      tool_version VARCHAR2(20) NOT NULL,
      error_text VARCHAR2(4000),
      stop_requested VARCHAR2(1) DEFAULT ''N'' NOT NULL,
      CONSTRAINT pk_epf_run PRIMARY KEY (run_id)
         USING INDEX TABLESPACE ' || c_tbs_index || ',
      CONSTRAINT ck_epf_run_mode CHECK (run_mode IN (''EXECUTE'', ''DRYRUN'', ''A3_EXECUTE'', ''E2B_EXEC'', ''E2C_EXEC'', ''E2D_EXEC'', ''E2E_EXEC'')),
      CONSTRAINT ck_epf_run_status CHECK (status IN
         (''RUNNING'', ''COMPLETED'', ''FAILED'', ''REFUSED'', ''CANCELLED'', ''STOPPED'')),
      CONSTRAINT ck_epf_run_stop CHECK (stop_requested IN (''Y'', ''N''))
   ) TABLESPACE ' || c_tbs_data);

   ensure_sequence('SEQ_EPF_RUN');

   ensure_table('EPF_STEP_LOG', 'CREATE TABLE ' || c_meta_owner || '.epf_step_log (
      run_id NUMBER NOT NULL,
      step_id NUMBER NOT NULL,
      logged_at TIMESTAMP DEFAULT SYSTIMESTAMP NOT NULL,
      phase VARCHAR2(40) NOT NULL,
      object_name VARCHAR2(300),
      rule VARCHAR2(20),
      status VARCHAR2(20) NOT NULL,
      rows_affected NUMBER,
      elapsed_ms NUMBER,
      message VARCHAR2(4000),
      CONSTRAINT pk_epf_step_log PRIMARY KEY (run_id, step_id)
         USING INDEX TABLESPACE ' || c_tbs_index || '
   ) TABLESPACE ' || c_tbs_data);

   ensure_sequence('SEQ_EPF_STEP_LOG');

   ensure_table('EPF_CHECK', 'CREATE TABLE ' || c_meta_owner || '.epf_check (
      run_id NUMBER NOT NULL,
      seq NUMBER NOT NULL,
      code VARCHAR2(40) NOT NULL,
      title VARCHAR2(200) NOT NULL,
      status VARCHAR2(12) NOT NULL,
      measure VARCHAR2(1000),
      detail VARCHAR2(2000),
      checked_at TIMESTAMP DEFAULT SYSTIMESTAMP NOT NULL,
      CONSTRAINT pk_epf_check PRIMARY KEY (run_id, code)
         USING INDEX TABLESPACE ' || c_tbs_index || ',
      CONSTRAINT ck_epf_check_status CHECK (status IN (''PASS'', ''WARN'', ''BLOCK''))
   ) TABLESPACE ' || c_tbs_data);

   ensure_table('EPF_INVENTORY', 'CREATE TABLE ' || c_meta_owner || '.epf_inventory (
      table_name VARCHAR2(128) NOT NULL,
      column_name VARCHAR2(128) NOT NULL,
      rule VARCHAR2(20) NOT NULL,
      category VARCHAR2(20) NOT NULL,
      source VARCHAR2(10) DEFAULT ''BASE'' NOT NULL,
      notes VARCHAR2(2000),
      seq NUMBER,
      CONSTRAINT pk_epf_inventory PRIMARY KEY (table_name, column_name, rule, category)
         USING INDEX TABLESPACE ' || c_tbs_index || ',
      CONSTRAINT ck_epf_inv_rule CHECK (rule IN
         (''CODE'', ''NULL_OUT'', ''DESCRIPTION'', ''SELF_CODE'', ''DERIVE'', ''LABEL'',
          ''RANDOM_DIGITS'', ''SYNTHETIC'', ''CODE_IN_TEXT'', ''TRANSLATE'', ''KEEP'',
          ''HASH'', ''RESET'', ''INERT'', ''REVIEW''))
   ) TABLESPACE ' || c_tbs_data);

   SELECT COUNT(*) INTO v_count
     FROM dba_constraints
    WHERE owner = c_meta_owner
      AND table_name = 'EPF_RUN'
      AND constraint_name = 'CK_EPF_RUN_MODE';
   IF v_count > 0 THEN
      EXECUTE IMMEDIATE 'ALTER TABLE ' || c_meta_owner
                     || '.epf_run DROP CONSTRAINT ck_epf_run_mode';
   END IF;
   EXECUTE IMMEDIATE 'ALTER TABLE ' || c_meta_owner
                  || '.epf_run ADD CONSTRAINT ck_epf_run_mode'
                  || ' CHECK (run_mode IN (''EXECUTE'', ''DRYRUN'', ''A3_EXECUTE'', ''E2B_EXEC'', ''E2C_EXEC'', ''E2D_EXEC'', ''E2E_EXEC''))';

   ensure_table('EPF_SYNTHETIC_SECRET', 'CREATE TABLE ' || c_meta_owner || '.epf_synthetic_secret (
      secret_id VARCHAR2(30) NOT NULL,
      secret_value RAW(32) NOT NULL,
      created_at TIMESTAMP DEFAULT SYSTIMESTAMP NOT NULL,
      CONSTRAINT pk_epf_synthetic_secret PRIMARY KEY (secret_id)
         USING INDEX TABLESPACE ' || c_tbs_index || '
   ) TABLESPACE ' || c_tbs_data);

   ensure_table('EPF_SYNTHETIC_MAP', 'CREATE TABLE ' || c_meta_owner || '.epf_synthetic_map (
      rule_name VARCHAR2(40) NOT NULL,
      scope_key VARCHAR2(40) NOT NULL,
      source_hash RAW(32) NOT NULL,
      synthetic_value VARCHAR2(4000),
      synthetic_aux VARCHAR2(4000),
      created_run_id NUMBER NOT NULL,
      created_at TIMESTAMP DEFAULT SYSTIMESTAMP NOT NULL,
      CONSTRAINT pk_epf_synthetic_map PRIMARY KEY (rule_name, scope_key, source_hash)
         USING INDEX TABLESPACE ' || c_tbs_index || '
   ) TABLESPACE ' || c_tbs_data);

   ensure_table('EPF_SYNTHETIC_STATE', 'CREATE TABLE ' || c_meta_owner || '.epf_synthetic_state (
      state_key VARCHAR2(40) NOT NULL,
      state_value VARCHAR2(100) NOT NULL,
      updated_at TIMESTAMP DEFAULT SYSTIMESTAMP NOT NULL,
      CONSTRAINT pk_epf_synthetic_state PRIMARY KEY (state_key)
         USING INDEX TABLESPACE ' || c_tbs_index || '
   ) TABLESPACE ' || c_tbs_data);

   SELECT COUNT(*) INTO v_count
     FROM dba_indexes
    WHERE owner = c_meta_owner
      AND index_name = 'IX_EPF_SYNTH_MAP_OUTPUT';
   IF v_count = 0 THEN
      EXECUTE IMMEDIATE 'CREATE INDEX ' || c_meta_owner || '.ix_epf_synth_map_output'
                     || ' ON ' || c_meta_owner
                     || '.epf_synthetic_map (rule_name, scope_key, synthetic_value)'
                     || ' TABLESPACE ' || c_tbs_index;
   END IF;

   -- E2b typed translations from OP's code_map, plus replacement -> itself so a
   -- rerun finds nothing to change. The key rejects an ambiguous or overlapping map.
   ensure_table('EPF_CODE_LOOKUP', 'CREATE TABLE ' || c_meta_owner || '.epf_code_lookup (
      domain VARCHAR2(20) NOT NULL,
      src VARCHAR2(80) NOT NULL,
      dst VARCHAR2(80) NOT NULL,
      CONSTRAINT pk_epf_code_lookup PRIMARY KEY (domain, src)
         USING INDEX TABLESPACE ' || c_tbs_index || '
   ) TABLESPACE ' || c_tbs_data);

   -- E2b (0.9.3): the party and account codes OP's map never had - a client or
   -- an account deleted from OP whose payments are kept - each with the
   -- replacement EPF gave it (U_0000001, CU_0000001). Kept from run to run: a
   -- code keeps its replacement in every column, and a run that resumes finds
   -- it. The key rejects a replacement given twice.
   ensure_table('EPF_CODE_OWN', 'CREATE TABLE ' || c_meta_owner || '.epf_code_own (
      domain VARCHAR2(20) NOT NULL,
      src VARCHAR2(80) NOT NULL,
      dst VARCHAR2(80) NOT NULL,
      run_id NUMBER,
      created_at DATE DEFAULT SYSDATE NOT NULL,
      CONSTRAINT pk_epf_code_own PRIMARY KEY (domain, src)
         USING INDEX TABLESPACE ' || c_tbs_index || ',
      CONSTRAINT uq_epf_code_own UNIQUE (domain, dst)
         USING INDEX TABLESPACE ' || c_tbs_index || '
   ) TABLESPACE ' || c_tbs_data);

   -- E2c's two tables of the session, kept over the commits of its batches
   -- (0.9.1): emptied at every commit before, they would lose their rows at the
   -- first batch. One made before is made again.
   FOR g IN (SELECT table_name FROM dba_tables
              WHERE owner = c_meta_owner AND table_name IN ('EPF_REF_SOURCE', 'EPF_OP_NUMBERS')
                AND temporary = 'Y' AND duration = 'SYS$TRANSACTION') LOOP
      EXECUTE IMMEDIATE 'DROP TABLE ' || c_meta_owner || '.' || g.table_name;
      DBMS_OUTPUT.PUT_LINE('  dropped ' || LOWER(c_meta_owner || '.' || g.table_name) || ': made again, kept over commits');
   END LOOP;

   -- E2c: the distinct originals of one reference domain with their source hash,
   -- visible only to the session; emptied by E2c itself, kept over commits.
   ensure_table('EPF_REF_SOURCE', 'CREATE GLOBAL TEMPORARY TABLE ' || c_meta_owner || '.epf_ref_source (
      src_value VARCHAR2(4000) NOT NULL,
      source_hash RAW(32) NOT NULL,
      keep_flag NUMBER(1) NOT NULL,
      state NUMBER(1) DEFAULT 0 NOT NULL
   ) ON COMMIT PRESERVE ROWS');

   -- E2c: the OP operation numbers (histo_operation.num_operation, histo_reglement.op_finance),
   -- loaded once per run so that "is this an OP number" is a primary-key probe even on a copy
   -- whose OP tables have no index on those columns.
   ensure_table('EPF_OP_NUMBERS', 'CREATE GLOBAL TEMPORARY TABLE ' || c_meta_owner || '.epf_op_numbers (
      num NUMBER NOT NULL,
      CONSTRAINT pk_epf_op_numbers PRIMARY KEY (num)
   ) ON COMMIT PRESERVE ROWS');

   -- 0.9.0: the one-run shape (run/*.sql and run_epf_anonymization.sh).
   -- The bank-details answer of the run.
   SELECT COUNT(*) INTO v_count FROM dba_tab_columns
    WHERE owner = c_meta_owner AND table_name = 'EPF_RUN' AND column_name = 'MASK_BANK';
   IF v_count = 0 THEN
      EXECUTE IMMEDIATE 'ALTER TABLE ' || c_meta_owner || '.epf_run ADD (mask_bank VARCHAR2(1))';
      DBMS_OUTPUT.PUT_LINE('  migrated ' || LOWER(c_meta_owner) || '.epf_run: mask_bank');
   END IF;
   -- The checks as the screen shows them: needed, state, what happens, what to do.
   FOR c IN (SELECT 'NEEDED' col, 'VARCHAR2(10)' typ FROM dual
             UNION ALL SELECT 'STATE', 'VARCHAR2(60)' FROM dual
             UNION ALL SELECT 'WHAT_HAPPENS', 'VARCHAR2(1000)' FROM dual
             UNION ALL SELECT 'WHAT_TO_DO', 'VARCHAR2(1000)' FROM dual) LOOP
      SELECT COUNT(*) INTO v_count FROM dba_tab_columns
       WHERE owner = c_meta_owner AND table_name = 'EPF_CHECK' AND column_name = c.col;
      IF v_count = 0 THEN
         EXECUTE IMMEDIATE 'ALTER TABLE ' || c_meta_owner || '.epf_check ADD (' || c.col || ' ' || c.typ || ')';
         DBMS_OUTPUT.PUT_LINE('  migrated ' || LOWER(c_meta_owner) || '.epf_check: ' || LOWER(c.col));
      END IF;
   END LOOP;

   -- Where a run is now, for its live view (one row per run, autonomous writes).
   ensure_table('EPF_PROGRESS', 'CREATE TABLE ' || c_meta_owner || '.epf_progress (
      run_id NUMBER NOT NULL,
      phase VARCHAR2(30),
      stage VARCHAR2(200),
      items_done NUMBER,
      items_total NUMBER,
      weight_done NUMBER,
      object_weight NUMBER,
      weight_total NUMBER,
      object_name VARCHAR2(300),
      first_step NUMBER,
      object_started TIMESTAMP,
      phase_started TIMESTAMP,
      CONSTRAINT pk_epf_progress PRIMARY KEY (run_id)
         USING INDEX TABLESPACE ' || c_tbs_index || '
   ) TABLESPACE ' || c_tbs_data);
   -- 0.9.1: the statement a part runs in batches now, for the live view:
   --   batch_no      the batch it works on (1, 2, ...)
   --   batch_about   about how many batches the statement takes
   --   batch_rows    the rows its batches have changed so far
   --   batch_blocks  the blocks (or, for a hash, the rows) it reads in all
   --   batch_done    those its committed batches have read
   --   batch_started when its first batch began
   --   batch_at      when the batch worked on now began
   --   batch_object  what it changes: a table, or a table and a column
   -- NULL while the part runs no statement in batches.
   FOR c IN (SELECT 'BATCH_NO' col, 'NUMBER' typ FROM dual
             UNION ALL SELECT 'BATCH_ABOUT', 'NUMBER' FROM dual
             UNION ALL SELECT 'BATCH_ROWS', 'NUMBER' FROM dual
             UNION ALL SELECT 'BATCH_BLOCKS', 'NUMBER' FROM dual
             UNION ALL SELECT 'BATCH_DONE', 'NUMBER' FROM dual
             UNION ALL SELECT 'BATCH_STARTED', 'TIMESTAMP' FROM dual
             UNION ALL SELECT 'BATCH_AT', 'TIMESTAMP' FROM dual
             UNION ALL SELECT 'BATCH_OBJECT', 'VARCHAR2(300)' FROM dual) LOOP
      SELECT COUNT(*) INTO v_count FROM dba_tab_columns
       WHERE owner = c_meta_owner AND table_name = 'EPF_PROGRESS' AND column_name = c.col;
      IF v_count = 0 THEN
         EXECUTE IMMEDIATE 'ALTER TABLE ' || c_meta_owner || '.epf_progress ADD (' || c.col || ' ' || c.typ || ')';
         DBMS_OUTPUT.PUT_LINE('  migrated ' || LOWER(c_meta_owner) || '.epf_progress: ' || LOWER(c.col));
      END IF;
   END LOOP;

   -- 0.9.1: how far each statement run in batches has got, written with each
   -- batch in its own transaction: a run that stopped or failed during a part
   -- leaves its committed batches, and the next run goes on after the last
   -- one instead of changing those rows a second time (a RANDOM_DIGITS column,
   -- a remittance text, cannot tell a changed value from an original).
   --   batch_key  the part and its statement (LABELS|PAYMENT|...)
   --   sql_hash   the statement: another statement starts again from the first block
   --   state      PART (batches left) or DONE (the whole statement)
   --   object_id, file_no, block_no   the last block done, in rowid order
   --   last_id    for the hashes, the last primary key done
   -- A part deletes its rows in the transaction that completes it.
   ensure_table('EPF_BATCH', 'CREATE TABLE ' || c_meta_owner || '.epf_batch (
      batch_key VARCHAR2(300) NOT NULL,
      sql_hash VARCHAR2(64),
      state VARCHAR2(10) NOT NULL,
      object_id NUMBER,
      file_no NUMBER,
      block_no NUMBER,
      last_id NUMBER,
      rows_done NUMBER,
      batches NUMBER,
      run_id NUMBER,
      updated_at TIMESTAMP DEFAULT SYSTIMESTAMP NOT NULL,
      CONSTRAINT pk_epf_batch PRIMARY KEY (batch_key)
         USING INDEX TABLESPACE ' || c_tbs_index || '
   ) TABLESPACE ' || c_tbs_data);

   -- config/inventory_epf.csv as the run loaded it, row by row: what the
   -- verification checks, independently of the lists inside the packages. From
   -- 0.9.4 the codes and free-text parts add to their lists the site rows of
   -- their rules (source CUSTOM), and a part's rows decide whether a new run
   -- does it again (epf_part_rows).
   ensure_table('EPF_ITEM', 'CREATE TABLE ' || c_meta_owner || '.epf_item (
      seq NUMBER NOT NULL,
      table_name VARCHAR2(128) NOT NULL,
      column_name VARCHAR2(128) NOT NULL,
      rule VARCHAR2(20) NOT NULL,
      category VARCHAR2(30) NOT NULL,
      source VARCHAR2(10) NOT NULL,
      notes VARCHAR2(4000),
      CONSTRAINT pk_epf_item PRIMARY KEY (seq)
         USING INDEX TABLESPACE ' || c_tbs_index || '
   ) TABLESPACE ' || c_tbs_data);

   -- Every trigger a run disabled, written before it is disabled: the run (or
   -- run/recover.sql) enables exactly these again, and no other.
   ensure_table('EPF_TRIGGER_STATE', 'CREATE TABLE ' || c_meta_owner || '.epf_trigger_state (
      run_id NUMBER NOT NULL,
      trigger_owner VARCHAR2(128) NOT NULL,
      trigger_name VARCHAR2(128) NOT NULL,
      table_name VARCHAR2(128),
      disabled_at TIMESTAMP DEFAULT SYSTIMESTAMP NOT NULL,
      enabled_at TIMESTAMP,
      CONSTRAINT pk_epf_trigger_state PRIMARY KEY (run_id, trigger_owner, trigger_name)
         USING INDEX TABLESPACE ' || c_tbs_index || '
   ) TABLESPACE ' || c_tbs_data);

   -- The latest verification (epf/verify/verify_epf_coverage.sql), of the run it names.
   ensure_table('EPF_VERIFY_RESULT', 'CREATE TABLE ' || c_meta_owner || '.epf_verify_result (
      run_id NUMBER,
      part VARCHAR2(30) NOT NULL,
      status VARCHAR2(10) NOT NULL,
      bad_rows NUMBER,
      total_rows NUMBER,
      check_name VARCHAR2(300) NOT NULL,
      detail VARCHAR2(2000),
      checked_at TIMESTAMP DEFAULT SYSTIMESTAMP NOT NULL
   ) TABLESPACE ' || c_tbs_data);

   -- How to settle a check the verification left for review (0.9.4): a query
   -- that lists its values, and the lines of the site inventory that decide
   -- them (report.html, verify.txt).
   ensure_table('EPF_VERIFY_FIX', 'CREATE TABLE ' || c_meta_owner || '.epf_verify_fix (
      run_id NUMBER,
      seq NUMBER NOT NULL,
      check_name VARCHAR2(300) NOT NULL,
      query_text VARCHAR2(4000),
      rows_text VARCHAR2(4000),
      checked_at TIMESTAMP DEFAULT SYSTIMESTAMP NOT NULL
   ) TABLESPACE ' || c_tbs_data);

   -- The inventory rows each part was done with (0.9.4): a new run applies a part
   -- that can run again when its rows changed since (30_install_engine.sql).
   ensure_table('EPF_PART_ROWS', 'CREATE TABLE ' || c_meta_owner || '.epf_part_rows (
      run_id NUMBER NOT NULL,
      part VARCHAR2(20) NOT NULL,
      rows_key VARCHAR2(100) NOT NULL,
      done_at DATE DEFAULT SYSDATE NOT NULL,
      CONSTRAINT pk_epf_part_rows PRIMARY KEY (run_id, part) USING INDEX TABLESPACE ' || c_tbs_index || '
   ) TABLESPACE ' || c_tbs_data);

   -- The undo settings of the database before a run changed them for its work
   -- (run/tune.sql): put back at the end of the run, or by run/recover.sql.
   ensure_table('EPF_TUNE', 'CREATE TABLE ' || c_meta_owner || '.epf_tune (
      name VARCHAR2(30) NOT NULL,
      value VARCHAR2(200),
      run_id NUMBER,
      saved_at TIMESTAMP DEFAULT SYSTIMESTAMP NOT NULL,
      CONSTRAINT pk_epf_tune PRIMARY KEY (name) USING INDEX TABLESPACE ' || c_tbs_index || '
   ) TABLESPACE ' || c_tbs_data);

   -- The privileges the tool gave OPPAYMENTS on objects outside ANON_META that it
   -- did not hold before (SYS.DBMS_CRYPTO, the views the batches are sized from;
   -- the OP tables of part 60): --cleanup
   -- revokes these, with every privilege OPPAYMENTS holds on ANON_META.
   ensure_table('EPF_GRANT', 'CREATE TABLE ' || c_meta_owner || '.epf_grant (
      object_owner VARCHAR2(128) NOT NULL,
      object_name VARCHAR2(128) NOT NULL,
      privilege VARCHAR2(40) NOT NULL,
      granted_at TIMESTAMP DEFAULT SYSTIMESTAMP NOT NULL,
      CONSTRAINT pk_epf_grant PRIMARY KEY (object_owner, object_name, privilege)
         USING INDEX TABLESPACE ' || c_tbs_index || '
   ) TABLESPACE ' || c_tbs_data);

   EXECUTE IMMEDIATE 'INSERT INTO ' || c_meta_owner
                  || '.epf_synthetic_secret (secret_id, secret_value)'
                  || ' SELECT ''A3'', SYS.DBMS_CRYPTO.RANDOMBYTES(32) FROM dual'
                  || ' WHERE NOT EXISTS (SELECT 1 FROM ' || c_meta_owner
                  || '.epf_synthetic_secret WHERE secret_id = ''A3'')';

   IF c_meta_owner <> c_epf_owner THEN
      EXECUTE IMMEDIATE 'GRANT SELECT, INSERT, UPDATE, DELETE ON ' || c_meta_owner
                     || '.epf_inventory TO ' || c_epf_owner;
      EXECUTE IMMEDIATE 'GRANT SELECT ON ' || c_meta_owner
                     || '.epf_synthetic_secret TO ' || c_epf_owner;
      EXECUTE IMMEDIATE 'GRANT SELECT, INSERT, UPDATE, DELETE ON ' || c_meta_owner
                     || '.epf_synthetic_map TO ' || c_epf_owner;
      EXECUTE IMMEDIATE 'GRANT SELECT, INSERT, UPDATE, DELETE ON ' || c_meta_owner
                     || '.epf_synthetic_state TO ' || c_epf_owner;
      give('SYS', 'DBMS_CRYPTO', 'EXECUTE');
      EXECUTE IMMEDIATE 'GRANT SELECT, INSERT, UPDATE ON ' || c_meta_owner
                     || '.epf_run TO ' || c_epf_owner;
      EXECUTE IMMEDIATE 'GRANT SELECT, INSERT ON ' || c_meta_owner
                     || '.epf_step_log TO ' || c_epf_owner;
      EXECUTE IMMEDIATE 'GRANT SELECT, INSERT, UPDATE ON ' || c_meta_owner
                     || '.epf_check TO ' || c_epf_owner;
      EXECUTE IMMEDIATE 'GRANT SELECT ON ' || c_meta_owner || '.seq_epf_run TO ' || c_epf_owner;
      EXECUTE IMMEDIATE 'GRANT SELECT ON ' || c_meta_owner || '.seq_epf_step_log TO ' || c_epf_owner;
      EXECUTE IMMEDIATE 'GRANT SELECT, INSERT, UPDATE, DELETE ON ' || c_meta_owner || '.epf_progress TO ' || c_epf_owner;
      EXECUTE IMMEDIATE 'GRANT SELECT ON ' || c_meta_owner || '.epf_item TO ' || c_epf_owner;
      EXECUTE IMMEDIATE 'GRANT SELECT, INSERT, UPDATE ON ' || c_meta_owner || '.epf_trigger_state TO ' || c_epf_owner;
      EXECUTE IMMEDIATE 'GRANT SELECT, INSERT, UPDATE, DELETE ON ' || c_meta_owner || '.epf_batch TO ' || c_epf_owner;
      EXECUTE IMMEDIATE 'GRANT SELECT, INSERT ON ' || c_meta_owner || '.epf_part_rows TO ' || c_epf_owner;

      SELECT COUNT(*) INTO v_count
        FROM dba_tables
       WHERE owner = c_meta_owner AND table_name = 'ANON_RUN';
      IF v_count = 0 THEN
         RAISE_APPLICATION_ERROR(-20804,
            c_meta_owner || '.ANON_RUN is missing; install OP v4 metadata before EPF.');
      END IF;
      EXECUTE IMMEDIATE 'GRANT SELECT ON ' || c_meta_owner || '.anon_run TO ' || c_epf_owner;
      EXECUTE IMMEDIATE 'GRANT SELECT, INSERT, UPDATE, DELETE ON ' || c_meta_owner
                     || '.epf_code_lookup TO ' || c_epf_owner;
      EXECUTE IMMEDIATE 'GRANT SELECT, INSERT, UPDATE, DELETE ON ' || c_meta_owner
                     || '.epf_ref_source TO ' || c_epf_owner;
      EXECUTE IMMEDIATE 'GRANT SELECT, INSERT, UPDATE, DELETE ON ' || c_meta_owner
                     || '.epf_op_numbers TO ' || c_epf_owner;

      SELECT COUNT(*) INTO v_count
        FROM dba_tables
       WHERE owner = c_meta_owner AND table_name = 'CODE_MAP';
      IF v_count = 0 THEN
         RAISE_APPLICATION_ERROR(-20805,
            c_meta_owner || '.CODE_MAP is missing; run the OP anonymization before EPF.');
      END IF;
      EXECUTE IMMEDIATE 'GRANT SELECT ON ' || c_meta_owner || '.code_map TO ' || c_epf_owner;
      -- E2b's own codes (0.9.3): a code is one OP never had when it is no
      -- identity of OP either (an identity OP kept, its switches off, still
      -- refuses the run).
      EXECUTE IMMEDIATE 'GRANT SELECT, INSERT ON ' || c_meta_owner || '.epf_code_own TO ' || c_epf_owner;
      SELECT COUNT(*) INTO v_count
        FROM dba_tables
       WHERE owner = c_meta_owner AND table_name = 'IDENTITY_INVENTORY';
      IF v_count = 0 THEN
         RAISE_APPLICATION_ERROR(-20807,
            c_meta_owner || '.IDENTITY_INVENTORY is missing; run the OP anonymization before EPF.');
      END IF;
      EXECUTE IMMEDIATE 'GRANT SELECT ON ' || c_meta_owner || '.identity_inventory TO ' || c_epf_owner;

      -- E2b records BIC parts first seen in EPF in OP's map, so a bank is one
      -- replacement in OP and in EPF.
      SELECT COUNT(*) INTO v_count
        FROM dba_tables
       WHERE owner = c_meta_owner AND table_name = 'COMPONENT_MAP';
      IF v_count = 0 THEN
         RAISE_APPLICATION_ERROR(-20806,
            c_meta_owner || '.COMPONENT_MAP is missing; run the OP anonymization before EPF.');
      END IF;
      EXECUTE IMMEDIATE 'GRANT SELECT, INSERT ON ' || c_meta_owner || '.component_map TO ' || c_epf_owner;
   ELSE
      give('SYS', 'DBMS_CRYPTO', 'EXECUTE');
   END IF;

   -- 0.9.1: what the batches of a big table are sized from - its extents, the
   -- undo tablespace, the online logs, what a batch cost - read by the engine
   -- (OPPAYMENTS, definer's rights: no role counts). --cleanup revokes them.
   FOR v IN (SELECT 'DBA_EXTENTS' n FROM dual UNION ALL SELECT 'DBA_OBJECTS' FROM dual
             UNION ALL SELECT 'DBA_DATA_FILES' FROM dual UNION ALL SELECT 'V_$PARAMETER' FROM dual
             UNION ALL SELECT 'V_$LOG' FROM dual UNION ALL SELECT 'V_$TRANSACTION' FROM dual
             UNION ALL SELECT 'V_$SESSION' FROM dual UNION ALL SELECT 'V_$MYSTAT' FROM dual
             UNION ALL SELECT 'V_$STATNAME' FROM dual) LOOP
      give('SYS', v.n, 'SELECT');
   END LOOP;

   COMMIT;
   DBMS_OUTPUT.PUT_LINE('EPF metadata ready. OP metadata and OP tables were not changed.');
END;
/

