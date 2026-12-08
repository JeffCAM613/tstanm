-- ============================================================================
-- EPF-E2e: REVIEW guard, INERT placeholders, RESET passwords and the remaining HASH rows
-- ============================================================================
-- Install after 10_create_metadata_schema.sql and 30_install_engine.sql.
-- Usage: @epf/sql/66_install_e2e.sql ANON_META OPPAYMENTS
--
-- REVIEW: classified but undecided columns (payment_mtxxx_info, meta_condition.join_val_value,
--   invoice_additional_info, ref_regroup_by_label.value, transmission_contract_attv.value for
--   the listed attributes). Their values are left as they are, for review, as OP does: the
--   run's checks log each one that holds values (phase REVIEW_CHECK), and the run ends
--   REVIEW REQUIRED.
-- INERT: the copy must not reach anything real. A value of ADMIN_APP_PROPERTIES.VALUE (by
--   property name) and ADMIN_PARAMETER.VALUE (by key) and ADMIN_DIRECTORY (ftp config, paths)
--   becomes the placeholder of its kind (a property matching two kinds takes the first of
--   SECRET, USER, URL, HOST, MAIL, PATH):
--     SECRET ANONYMIZED, USER epf_user, URL http://localhost.invalid, HOST localhost.invalid,
--     MAIL epf@example.invalid, PATH /tmp/epf_inert.
--   Values already equal to the placeholder are not touched (a rerun changes nothing).
-- RESET: every ADMIN_USER.PASSWORD becomes epf_utils.BCRYPT_ENCRYPT('EPF') (legacy phase H);
--   a user whose password already matches EPF is left alone. Where the application's bcrypt
--   does not run (its Java class missing: ORA-29540), every password becomes a fixed bcrypt
--   of EPF instead (c_epf_bcrypt): EPF still logs in. The run's checks say which (check 21).
-- HASH: the data hash of every table of the inventory is recomputed with
--   epf_utils.GetDataHashCode, last. A table of up to 100,000 rows is recomputed whole; a larger
--   one (AUDIT_TRAIL on a large copy) is checked on 3,000 rows chosen at random and recomputed
--   whole only if one of them is stale. A row whose hash the application function cannot
--   compute keeps its hash: such rows are counted and logged as a warning (phase HASH_FAILED).
--   A cancel or a lost session is never taken for such a row: it ends the part.
-- One transaction, rolled back on any error. The tables have no UPDATE trigger; the apply
-- refuses if one is enabled. No value is written to the log, only names and counts.
-- ============================================================================

DEFINE meta_owner = &1
DEFINE epf_owner = &2

SET SERVEROUTPUT ON SIZE UNLIMITED FORMAT WRAPPED
SET FEEDBACK OFF
SET VERIFY OFF
SET ECHO OFF
SET DEFINE ON
WHENEVER SQLERROR EXIT SQL.SQLCODE

CREATE OR REPLACE PACKAGE &epf_owner..epf_e2e AUTHID DEFINER AS
   PROCEDURE rehearse(p_run_id IN NUMBER);
   PROCEDURE apply_e2e(p_run_id IN NUMBER);
   -- REVIEW columns that hold a value (each one logged, phase REVIEW_CHECK): the run's
   -- checks call it before anything changes.
   FUNCTION check_review(p_run_id IN NUMBER) RETURN PLS_INTEGER;
   -- How the passwords are reset on this database: APP|Y or APP|N when the application's
   -- bcrypt runs (Y: it takes the fixed bcrypt of EPF too), FIXED|<error> when it does not
   -- (the fixed bcrypt of EPF is written instead). The run's checks show it.
   FUNCTION password_mode RETURN VARCHAR2;
END epf_e2e;
/

SHOW ERRORS PACKAGE &epf_owner..epf_e2e

CREATE OR REPLACE PACKAGE BODY &epf_owner..epf_e2e AS
   c_meta_owner  CONSTANT VARCHAR2(128) := UPPER('&meta_owner');
   c_epf_owner   CONSTANT VARCHAR2(128) := UPPER('&epf_owner');
   c_big_table   CONSTANT PLS_INTEGER := 100000;
   c_sample_rows CONSTANT PLS_INTEGER := 3000;
   -- bcrypt of EPF (cost 10): written where the application's bcrypt does not run. Made with
   -- a bcrypt that gives the published test vectors (OpenBSD, jBCrypt).
   c_epf_bcrypt  CONSTANT VARCHAR2(60) := '$2a$10$EPFAnonymization0Salte7qccK1TDjrr0JKe4//YXE7c19eXDg1q';

   c_props_cat CONSTANT VARCHAR2(4000) :=
      'CASE'
      || ' WHEN LOWER(t.property) LIKE ''%password%'' OR LOWER(t.property) LIKE ''%secret%'' OR LOWER(t.property) LIKE ''%key-store-password%'''
      || ' OR LOWER(t.property) LIKE ''%keystorepassword%'' OR LOWER(t.property) = ''jasypt.encryptor.password'' THEN ''SECRET'''
      || ' WHEN LOWER(t.property) LIKE ''%datasource.username'' OR LOWER(t.property) = ''spring.mail.username'' OR LOWER(t.property) LIKE ''%yui.user'''
      || ' OR LOWER(t.property) LIKE ''%client-id'' THEN ''USER'''
      || ' WHEN LOWER(t.property) LIKE ''%.url'' OR LOWER(t.property) LIKE ''%connectionurl'' OR LOWER(t.property) LIKE ''%issuer-uri'''
      || ' OR LOWER(t.property) LIKE ''%well-known-fullpath'' OR LOWER(t.property) LIKE ''%postlogoutredirecturi'' OR LOWER(t.property) LIKE ''%redirect-uri%'''
      || ' OR LOWER(t.property) LIKE ''%allowed-origins'' THEN ''URL'''
      || ' WHEN LOWER(t.property) IN (''spring.mail.host'', ''server.address'') THEN ''HOST'''
      || ' WHEN LOWER(t.property) = ''ktp.paymentfactory.notification.from'' THEN ''MAIL'''
      || ' WHEN LOWER(t.property) LIKE ''%directories.%.path'' OR LOWER(t.property) LIKE ''%backuppath'' OR LOWER(t.property) LIKE ''%.directorypath'''
      || ' OR LOWER(t.property) LIKE ''%breakdown%dir%'' OR LOWER(t.property) LIKE ''%keystorefullpath'' OR LOWER(t.property) = ''server.ssl.key-store'''
      || ' OR LOWER(t.property) LIKE ''ssb.directories%'' OR LOWER(t.property) LIKE ''%privatekeyfilefullpath'' THEN ''PATH'''
      || ' END';

   c_param_cat CONSTANT VARCHAR2(4000) :=
      'CASE'
      || ' WHEN t.key IN (''CONFIG_KEYS_SEALING_KEY_CODA'', ''CONFIG_KEYS_SEALING_KEY_DOM'', ''CONFIG_KEYS_SEALING_KEY_IBM'', ''FTP_RECEIVER_PASSWORD'','
      || ' ''FTP_SENDER_PASSWORD'', ''LAU_LEFT_KEY'', ''LAU_RIGHT_KEY'', ''LAU_FIN_LEFT_KEY'', ''LAU_FIN_RIGHT_KEY'') THEN ''SECRET'''
      || ' WHEN t.key IN (''FTP_RECEIVER_USER_NAME'', ''FTP_SENDER_USER_NAME'') THEN ''USER'''
      || ' WHEN t.key IN (''FTP_RECEIVER_HOST'', ''FTP_SENDER_HOST'', ''MAIL_SERVER_HOST'', ''APP_URL'', ''SA_DEAMON'') THEN ''HOST'''
      || ' WHEN t.key IN (''ADMIN_NOTIF'', ''EPF_MAIL'') THEN ''MAIL'''
      || ' END';

   PROCEDURE log_step(
      p_run_id  IN NUMBER,
      p_phase   IN VARCHAR2,
      p_object  IN VARCHAR2,
      p_rule    IN VARCHAR2,
      p_status  IN VARCHAR2,
      p_rows    IN NUMBER,
      p_message IN VARCHAR2 DEFAULT NULL) IS
      PRAGMA AUTONOMOUS_TRANSACTION;
   BEGIN
      EXECUTE IMMEDIATE 'INSERT INTO ' || c_meta_owner || '.epf_step_log'
         || ' (run_id, step_id, phase, object_name, rule, status, rows_affected, message)'
         || ' VALUES (:1, ' || c_meta_owner || '.seq_epf_step_log.NEXTVAL, :2, :3, :4, :5, :6, :7)'
         USING p_run_id, p_phase, p_object, p_rule, p_status, p_rows, SUBSTR(p_message, 1, 4000);
      COMMIT;
      DBMS_OUTPUT.PUT_LINE('EPF_E2E|' || p_phase || '|' || p_object || '|' || p_status
                           || '|rows=' || TO_CHAR(p_rows)
                           || CASE WHEN p_message IS NOT NULL THEN '|' || p_message END);
   END log_step;

   FUNCTION seconds_since(p_start IN PLS_INTEGER) RETURN VARCHAR2 IS
   BEGIN
      RETURN 'elapsed_s=' || TO_CHAR((DBMS_UTILITY.GET_TIME - p_start) / 100);
   END seconds_since;

   -- An error that ends the session or cancels the call: never one row's failure.
   FUNCTION fatal(p_code IN PLS_INTEGER) RETURN BOOLEAN IS
   BEGIN
      RETURN p_code IN (-28, -1012, -1013, -1089, -3113, -3114, -3135);
   END fatal;

   FUNCTION table_present(p_tab IN VARCHAR2, p_cols IN VARCHAR2) RETURN BOOLEAN IS
      v_count PLS_INTEGER;
      v_want  PLS_INTEGER := REGEXP_COUNT(p_cols, ',') + 1;
   BEGIN
      SELECT COUNT(*) INTO v_count FROM all_tab_columns
       WHERE owner = c_epf_owner AND table_name = p_tab
         AND INSTR(',' || p_cols || ',', ',' || column_name || ',') > 0;
      RETURN v_count = v_want;
   END table_present;

   FUNCTION placeholder(p_cat IN VARCHAR2) RETURN VARCHAR2 IS
   BEGIN
      RETURN CASE p_cat
                WHEN 'SECRET' THEN 'ANONYMIZED'
                WHEN 'USER' THEN 'epf_user'
                WHEN 'URL' THEN 'http://localhost.invalid'
                WHEN 'HOST' THEN 'localhost.invalid'
                WHEN 'MAIL' THEN 'epf@example.invalid'
                WHEN 'PATH' THEN '/tmp/epf_inert'
             END;
   END placeholder;

   FUNCTION pk_column(p_tab IN VARCHAR2) RETURN VARCHAR2 IS
      v_col VARCHAR2(128);
   BEGIN
      SELECT cc.column_name INTO v_col
        FROM all_constraints c
        JOIN all_cons_columns cc ON cc.owner = c.owner AND cc.constraint_name = c.constraint_name
       WHERE c.owner = c_epf_owner AND c.table_name = p_tab AND c.constraint_type = 'P';
      RETURN v_col;
   EXCEPTION
      WHEN OTHERS THEN
         RETURN NULL;
   END pk_column;

   PROCEDURE assert_run(p_run_id IN NUMBER, p_mode IN VARCHAR2) IS
      v_mode   VARCHAR2(20);
      v_status VARCHAR2(20);
   BEGIN
      EXECUTE IMMEDIATE 'SELECT run_mode, status FROM ' || c_meta_owner || '.epf_run WHERE run_id = :1'
         INTO v_mode, v_status USING p_run_id;
      -- A run of all the parts (EXECUTE) applies each one; a dry run rehearses it.
      IF (v_mode <> p_mode AND NOT (v_mode = 'EXECUTE' AND p_mode <> 'DRYRUN')) OR v_status <> 'RUNNING' THEN
         RAISE_APPLICATION_ERROR(-20964, 'E2e requires a RUNNING ' || p_mode || ' run.');
      END IF;
   END assert_run;

   PROCEDURE assert_no_update_trigger IS
      v_count PLS_INTEGER;
   BEGIN
      SELECT COUNT(*) INTO v_count FROM all_triggers
       WHERE owner = c_epf_owner
         AND table_name IN ('ADMIN_USER', 'ADMIN_PARAMETER', 'ADMIN_DIRECTORY', 'ADMIN_APP_PROPERTIES', 'FILE_INTEGRATION', 'AUDIT_TRAIL',
                            'AUDIT_ARCHIVE', 'ADMIN_PERIMETER', 'APPROBATION_GROUP', 'NOTIFICATION_RULES', 'NOTIFICATION_LIST', 'ADMIN_PROFILE',
                            'REF_BANK_ACCOUNT', 'REF_TIERS', 'REF_BANK_BRANCHE', 'REF_LABEL', 'TRANSMISSION_CONTRACT', 'REF_SIGNATURE_TYPE')
         AND status = 'ENABLED' AND triggering_event LIKE '%UPDATE%';
      IF v_count > 0 THEN
         RAISE_APPLICATION_ERROR(-20965, v_count || ' enabled UPDATE trigger(s) on the E2e tables; no trigger guard here, so it refuses to run.');
      END IF;
   END assert_no_update_trigger;

   -- REVIEW rows: a populated column is logged for review and left as it is.
   FUNCTION check_review(p_run_id IN NUMBER) RETURN PLS_INTEGER IS
      v_blocked PLS_INTEGER := 0;

      PROCEDURE one(p_tab IN VARCHAR2, p_col IN VARCHAR2, p_where IN VARCHAR2 DEFAULT NULL) IS
         v_count NUMBER;
      BEGIN
         IF NOT table_present(p_tab, p_col) THEN
            log_step(p_run_id, 'REVIEW_CHECK', LOWER(p_tab || '.' || p_col), 'REVIEW', 'SKIPPED', 0, 'Table or column not present in ' || c_epf_owner || '.');
            RETURN;
         END IF;
         EXECUTE IMMEDIATE 'SELECT COUNT(*) FROM ' || c_epf_owner || '.' || p_tab || ' t WHERE t.' || p_col || ' IS NOT NULL'
            || CASE WHEN p_where IS NOT NULL THEN ' AND (' || p_where || ')' END INTO v_count;
         IF v_count > 0 THEN
            v_blocked := v_blocked + 1;
            log_step(p_run_id, 'REVIEW_CHECK', LOWER(p_tab || '.' || p_col), 'REVIEW', 'REVIEW', v_count,
                     'Undecided column holds values: left as they are, for review');
         ELSE
            log_step(p_run_id, 'REVIEW_CHECK', LOWER(p_tab || '.' || p_col), 'REVIEW', 'OK', 0);
         END IF;
      END one;
   BEGIN
      FOR c IN (SELECT column_value col FROM TABLE(sys.odcivarchar2list('T35B', 'T95P_REAG', 'T95P_SETPRTY_BUYER', 'T95R_REAG', 'T97A_FIAC_SAFE', 'T97A_SETPRTY_SAFE', 'T98_SETT'))) LOOP
         one('PAYMENT_MTXXX_INFO', c.col);
      END LOOP;
      one('META_CONDITION', 'JOIN_VAL_VALUE');
      one('INVOICE_ADDITIONAL_INFO', 'VALUE');
      one('REF_REGROUP_BY_LABEL', 'VALUE');
      one('TRANSMISSION_CONTRACT_ATTV', 'VALUE', 't.transmission_contract_att_id IN (4, 6, 14, 16, 17, 18, 19, 20, 21, 22)');
      RETURN v_blocked;
   END check_review;

   -- Replaces, per kind, the values of one table by the placeholder of the kind.
   PROCEDURE inert_by_kind(
      p_run_id IN NUMBER,
      p_tab    IN VARCHAR2,
      p_col    IN VARCHAR2,
      p_cat    IN VARCHAR2,
      p_apply  IN BOOLEAN) IS
      v_rows  NUMBER;
      v_start PLS_INTEGER;
   BEGIN
      FOR k IN (SELECT column_value cat FROM TABLE(sys.odcivarchar2list('SECRET', 'USER', 'URL', 'HOST', 'MAIL', 'PATH'))) LOOP
         v_start := DBMS_UTILITY.GET_TIME;
         IF p_apply THEN
            EXECUTE IMMEDIATE 'UPDATE ' || c_epf_owner || '.' || p_tab || ' t SET t.' || p_col || ' = :1 WHERE t.' || p_col
               || ' IS NOT NULL AND t.' || p_col || ' <> :2 AND (' || p_cat || ') = :3'
               USING placeholder(k.cat), placeholder(k.cat), k.cat;
            v_rows := SQL%ROWCOUNT;
            epf_anon_engine.part_rows(v_rows);
         ELSE
            EXECUTE IMMEDIATE 'SELECT COUNT(*) FROM ' || c_epf_owner || '.' || p_tab || ' t WHERE t.' || p_col
               || ' IS NOT NULL AND t.' || p_col || ' <> :1 AND (' || p_cat || ') = :2'
               INTO v_rows USING placeholder(k.cat), k.cat;
         END IF;
         IF v_rows > 0 OR NOT p_apply THEN
            log_step(p_run_id, CASE WHEN p_apply THEN 'INERT_APPLY' ELSE 'INERT_COUNT' END, LOWER(p_tab || '.' || p_col || ' ' || k.cat), 'INERT', 'OK', v_rows,
                     seconds_since(v_start));
         END IF;
      END LOOP;
   END inert_by_kind;

   PROCEDURE inert_directory(p_run_id IN NUMBER, p_apply IN BOOLEAN) IS
      v_rows   NUMBER;
      v_total  NUMBER;
      v_unique PLS_INTEGER;
      v_cols   VARCHAR2(200);
   BEGIN
      IF NOT table_present('ADMIN_DIRECTORY', 'FTP_DIRECTORY_CONFIG,DIRECTORY_PATH,BACKUP_PATH') THEN
         log_step(p_run_id, 'INERT_COUNT', 'admin_directory', 'INERT', 'SKIPPED', 0, 'Table or column not present in ' || c_epf_owner || '.');
         RETURN;
      END IF;
      EXECUTE IMMEDIATE 'SELECT COUNT(*) FROM ' || c_epf_owner || '.admin_directory' INTO v_total;
      SELECT COUNT(*) INTO v_unique
        FROM all_constraints c JOIN all_cons_columns cc ON cc.owner = c.owner AND cc.constraint_name = c.constraint_name
       WHERE c.owner = c_epf_owner AND c.table_name = 'ADMIN_DIRECTORY' AND c.constraint_type IN ('U', 'P')
         AND cc.column_name IN ('FTP_DIRECTORY_CONFIG', 'DIRECTORY_PATH', 'BACKUP_PATH');
      IF v_unique > 0 AND v_total > 1 THEN
         log_step(p_run_id, 'INERT_CHECK', 'admin_directory', 'INERT', 'BLOCK', v_total,
                  'A unique key covers a column to be replaced by one placeholder');
         RAISE_APPLICATION_ERROR(-20966, 'ADMIN_DIRECTORY has a unique key on a column that E2e replaces by one placeholder.');
      END IF;
      FOR k IN 1 .. 3 LOOP
         v_cols := CASE k WHEN 1 THEN 'FTP_DIRECTORY_CONFIG' WHEN 2 THEN 'DIRECTORY_PATH' ELSE 'BACKUP_PATH' END;
         IF p_apply THEN
            EXECUTE IMMEDIATE 'UPDATE ' || c_epf_owner || '.admin_directory SET ' || v_cols || ' = :1 WHERE ' || v_cols || ' IS NOT NULL AND ' || v_cols || ' <> :2'
               USING placeholder(CASE k WHEN 1 THEN 'SECRET' ELSE 'PATH' END), placeholder(CASE k WHEN 1 THEN 'SECRET' ELSE 'PATH' END);
            v_rows := SQL%ROWCOUNT;
            epf_anon_engine.part_rows(v_rows);
         ELSE
            EXECUTE IMMEDIATE 'SELECT COUNT(*) FROM ' || c_epf_owner || '.admin_directory WHERE ' || v_cols || ' IS NOT NULL AND ' || v_cols || ' <> :1'
               INTO v_rows USING placeholder(CASE k WHEN 1 THEN 'SECRET' ELSE 'PATH' END);
         END IF;
         log_step(p_run_id, CASE WHEN p_apply THEN 'INERT_APPLY' ELSE 'INERT_COUNT' END, LOWER('admin_directory.' || v_cols), 'INERT', 'OK', v_rows);
      END LOOP;
   END inert_directory;

   PROCEDURE run_inert(p_run_id IN NUMBER, p_apply IN BOOLEAN) IS
   BEGIN
      IF table_present('ADMIN_APP_PROPERTIES', 'PROPERTY,VALUE') THEN
         inert_by_kind(p_run_id, 'ADMIN_APP_PROPERTIES', 'VALUE', c_props_cat, p_apply);
      ELSE
         log_step(p_run_id, 'INERT_COUNT', 'admin_app_properties.value', 'INERT', 'SKIPPED', 0, 'Table or column not present in ' || c_epf_owner || '.');
      END IF;
      IF table_present('ADMIN_PARAMETER', 'KEY,VALUE') THEN
         inert_by_kind(p_run_id, 'ADMIN_PARAMETER', 'VALUE', c_param_cat, p_apply);
      ELSE
         log_step(p_run_id, 'INERT_COUNT', 'admin_parameter.value', 'INERT', 'SKIPPED', 0, 'Table or column not present in ' || c_epf_owner || '.');
      END IF;
      inert_directory(p_run_id, p_apply);
   END run_inert;

   -- The application's bcrypt is a Java class: a copy can lack it (ORA-29540). Tried once,
   -- on the fixed bcrypt of EPF.
   FUNCTION password_mode RETURN VARCHAR2 IS
      v_match NUMBER;
   BEGIN
      EXECUTE IMMEDIATE 'BEGIN :1 := CASE WHEN ' || c_epf_owner || '.epf_utils.bcrypt_matches(:2, :3) THEN 1 ELSE 0 END; END;'
         USING OUT v_match, IN 'EPF', IN c_epf_bcrypt;
      RETURN 'APP|' || CASE WHEN v_match = 1 THEN 'Y' ELSE 'N' END;
   EXCEPTION
      WHEN OTHERS THEN
         IF fatal(SQLCODE) THEN
            RAISE;
         END IF;
         RETURN 'FIXED|' || SUBSTR(REPLACE(REPLACE(SQLERRM, CHR(10), ' '), '|', '/'), 1, 300);
   END password_mode;

   -- Every ADMIN_USER.PASSWORD becomes the bcrypt of EPF; a password that already matches stays.
   -- Where the application's bcrypt does not run, the fixed bcrypt of EPF, compared as it is.
   PROCEDURE run_reset(p_run_id IN NUMBER, p_apply IN BOOLEAN) IS
      TYPE t_cur IS REF CURSOR;
      c        t_cur;
      v_rowid  ROWID;
      v_pass   VARCHAR2(255);
      v_match  NUMBER;
      v_total  NUMBER := 0;
      v_rows   NUMBER := 0;
      v_hash   VARCHAR2(255);
      v_mode   VARCHAR2(400);
      v_fixed  BOOLEAN;
      v_start  PLS_INTEGER := DBMS_UTILITY.GET_TIME;
   BEGIN
      IF NOT table_present('ADMIN_USER', 'PASSWORD') THEN
         log_step(p_run_id, 'RESET_COUNT', 'admin_user.password', 'RESET', 'SKIPPED', 0, 'Table or column not present in ' || c_epf_owner || '.');
         RETURN;
      END IF;
      v_mode := password_mode;
      v_fixed := v_mode LIKE 'FIXED|%';
      OPEN c FOR 'SELECT t.ROWID, t.password FROM ' || c_epf_owner || '.admin_user t';
      LOOP
         FETCH c INTO v_rowid, v_pass;
         EXIT WHEN c%NOTFOUND;
         v_total := v_total + 1;
         IF v_fixed THEN
            v_match := CASE WHEN v_pass = c_epf_bcrypt THEN 1 ELSE 0 END;
         ELSE
            BEGIN
               EXECUTE IMMEDIATE 'BEGIN :1 := CASE WHEN ' || c_epf_owner || '.epf_utils.bcrypt_matches(:2, :3) THEN 1 ELSE 0 END; END;'
                  USING OUT v_match, IN 'EPF', IN v_pass;
            EXCEPTION
               WHEN OTHERS THEN
                  IF fatal(SQLCODE) THEN
                     RAISE;
                  END IF;
                  -- A password the function cannot read is reset like any other.
                  v_match := 0;
            END;
         END IF;
         IF v_match <> 1 THEN
            v_rows := v_rows + 1;
            IF p_apply THEN
               IF v_fixed THEN
                  v_hash := c_epf_bcrypt;
               ELSE
                  EXECUTE IMMEDIATE 'BEGIN :1 := ' || c_epf_owner || '.epf_utils.bcrypt_encrypt(:2); END;' USING OUT v_hash, IN 'EPF';
               END IF;
               EXECUTE IMMEDIATE 'UPDATE ' || c_epf_owner || '.admin_user SET password = :1 WHERE ROWID = :2' USING v_hash, v_rowid;
            END IF;
         END IF;
      END LOOP;
      CLOSE c;
      IF p_apply THEN
         epf_anon_engine.part_rows(v_rows);
      END IF;
      log_step(p_run_id, CASE WHEN p_apply THEN 'RESET_APPLY' ELSE 'RESET_COUNT' END, 'admin_user.password', 'RESET', 'OK', v_rows,
               'users=' || v_total
               || CASE WHEN v_fixed THEN ' fixed bcrypt of EPF (the application''s bcrypt does not run here: '
                                         || SUBSTR(v_mode, 7, 200) || ')' END
               || ' ' || seconds_since(v_start));
   EXCEPTION
      WHEN OTHERS THEN
         IF c%ISOPEN THEN
            CLOSE c;
         END IF;
         RAISE;
   END run_reset;

   -- Compares (and when p_update recomputes) the data hash of p_limit rows chosen at random
   -- (NULL = all rows). A recompute goes by pages of 500 primary keys, each committed on a big table
   -- (epf_anon_engine.page_done), from the first key: it changes only stale hashes, so a
   -- run that stopped during it does it again.
   FUNCTION scan_hash(p_tab IN VARCHAR2, p_pk IN VARCHAR2, p_limit IN PLS_INTEGER, p_update IN BOOLEAN, p_failed OUT NUMBER) RETURN NUMBER IS
      TYPE t_cursor IS REF CURSOR;
      TYPE t_ids IS TABLE OF NUMBER INDEX BY PLS_INTEGER;
      TYPE t_hashes IS TABLE OF VARCHAR2(128) INDEX BY PLS_INTEGER;
      c_first  CONSTANT NUMBER := -1E125;
      v_cursor t_cursor;
      v_ids    t_ids;
      v_old    t_hashes;
      v_new    t_hashes;
      v_stale  NUMBER := 0;
      v_read   NUMBER := 0;
      v_last   NUMBER := c_first;
      v_before NUMBER;
      v_paged  BOOLEAN := p_update AND p_limit IS NULL;
   BEGIN
      p_failed := 0;
      IF v_paged THEN
         epf_anon_engine.page_start(p_tab);
      ELSE
         OPEN v_cursor FOR 'SELECT ' || p_pk || ', hashcode FROM ' || c_epf_owner || '.' || p_tab
            || CASE WHEN p_limit IS NOT NULL THEN ' ORDER BY DBMS_RANDOM.VALUE FETCH FIRST ' || p_limit || ' ROWS ONLY' END;
      END IF;
      LOOP
         IF v_paged THEN
            EXECUTE IMMEDIATE 'SELECT ' || p_pk || ', hashcode FROM ' || c_epf_owner || '.' || p_tab
                           || ' WHERE ' || p_pk || ' > :1 ORDER BY ' || p_pk || ' FETCH FIRST 500 ROWS ONLY'
               BULK COLLECT INTO v_ids, v_old USING v_last;
         ELSE
            FETCH v_cursor BULK COLLECT INTO v_ids, v_old LIMIT 500;
         END IF;
         EXIT WHEN v_ids.COUNT = 0;
         v_new.DELETE;
         v_before := v_stale;
         FOR i IN 1 .. v_ids.COUNT LOOP
            BEGIN
               v_new(i) := epf_utils.getdatahashcode(v_ids(i), p_pk, p_tab);
            EXCEPTION
               WHEN OTHERS THEN
                  IF fatal(SQLCODE) THEN
                     RAISE;
                  END IF;
                  v_new(i) := NULL;
                  p_failed := p_failed + 1;
            END;
            IF v_new(i) IS NOT NULL AND NVL(v_old(i), CHR(0)) <> v_new(i) THEN
               v_stale := v_stale + 1;
            END IF;
         END LOOP;
         IF p_update THEN
            FORALL i IN 1 .. v_ids.COUNT
               EXECUTE IMMEDIATE 'UPDATE ' || c_epf_owner || '.' || p_tab || ' SET hashcode = :1 WHERE ' || p_pk
                  || ' = :2 AND :3 IS NOT NULL AND NVL(hashcode, CHR(0)) <> :4'
                  USING v_new(i), v_ids(i), v_new(i), v_new(i);
         END IF;
         IF v_paged THEN
            -- The hashes of the page, kept with it (the rows of the part).
            epf_anon_engine.part_rows(v_stale - v_before);
            v_read := v_read + v_ids.COUNT;
            v_last := v_ids(v_ids.COUNT);
            epf_anon_engine.page_done('CONFIG|HASH|' || p_tab, LOWER(p_tab) || ' hashes', v_last, v_read, v_stale);
         END IF;
      END LOOP;
      IF v_paged THEN
         epf_anon_engine.page_end('CONFIG|HASH|' || p_tab);
      ELSE
         CLOSE v_cursor;
      END IF;
      RETURN v_stale;
   EXCEPTION
      WHEN OTHERS THEN
         IF v_cursor%ISOPEN THEN
            CLOSE v_cursor;
         END IF;
         RAISE;
   END scan_hash;

   -- The application's hash function builds one literal statement per row; cursor sharing keeps it from
   -- hard-parsing each one. Needs the ALTER SESSION privilege; without it the run is just slower.
   PROCEDURE set_cursor_sharing(p_value IN VARCHAR2) IS
   BEGIN
      EXECUTE IMMEDIATE 'ALTER SESSION SET cursor_sharing = ' || p_value;
   EXCEPTION
      WHEN OTHERS THEN
         NULL;
   END set_cursor_sharing;

   -- Rows whose hash the application function could not compute: a warning of the run.
   PROCEDURE hash_failed(p_run_id IN NUMBER, p_tab IN VARCHAR2, p_failed IN NUMBER, p_of IN VARCHAR2) IS
   BEGIN
      IF p_failed > 0 THEN
         log_step(p_run_id, 'HASH_FAILED', p_tab, 'HASH', 'WARN', p_failed,
                  p_failed || ' row(s) of ' || p_of || ': the application function could not compute their hash,'
                  || ' so they keep the hash they had');
      END IF;
   END hash_failed;

   PROCEDURE run_hash(p_run_id IN NUMBER, p_apply IN BOOLEAN) IS
      v_pk     VARCHAR2(128);
      v_rows   NUMBER;
      v_shown  VARCHAR2(40);
      v_stale  NUMBER;
      v_failed NUMBER;
      v_start  PLS_INTEGER;
   BEGIN
      set_cursor_sharing('FORCE');
      FOR t IN (SELECT column_value tab FROM TABLE(sys.odcivarchar2list(
                  'FILE_INTEGRATION', 'AUDIT_TRAIL', 'AUDIT_ARCHIVE', 'ADMIN_USER', 'ADMIN_PERIMETER', 'APPROBATION_GROUP', 'NOTIFICATION_RULES',
                  'NOTIFICATION_LIST', 'ADMIN_PROFILE', 'REF_BANK_ACCOUNT', 'REF_TIERS', 'REF_BANK_BRANCHE', 'REF_LABEL', 'TRANSMISSION_CONTRACT',
                  'ADMIN_PARAMETER', 'REF_SIGNATURE_TYPE'))) LOOP
         v_start := DBMS_UTILITY.GET_TIME;
         IF NOT table_present(t.tab, 'HASHCODE') THEN
            log_step(p_run_id, 'HASH_CHECK', t.tab, 'HASH', 'SKIPPED', 0, 'Table or column not present in ' || c_epf_owner || '.');
            CONTINUE;
         END IF;
         v_pk := pk_column(t.tab);
         IF v_pk IS NULL THEN
            log_step(p_run_id, 'HASH_CHECK', t.tab, 'HASH', 'SKIPPED', 0, 'no single-column primary key');
            CONTINUE;
         END IF;
         EXECUTE IMMEDIATE 'SELECT COUNT(*) FROM (SELECT 1 FROM ' || c_epf_owner || '.' || t.tab || ' WHERE ROWNUM <= ' || (c_big_table + 1) || ')' INTO v_rows;
         v_shown := CASE WHEN v_rows > c_big_table THEN 'more than ' || c_big_table ELSE TO_CHAR(v_rows) END;
         -- A recompute an earlier run stopped during is done again, whatever a sample says: the rows
         -- it had not reached yet may be too few for one.
         IF v_rows > c_big_table
            AND NOT (p_apply AND NVL(epf_anon_engine.batch_state('CONFIG|HASH|' || t.tab), '-') = 'PART') THEN
            v_stale := scan_hash(t.tab, v_pk, c_sample_rows, FALSE, v_failed);
            IF v_stale = 0 THEN
               log_step(p_run_id, 'HASH_CHECK', t.tab, 'HASH', 'OK', 0,
                        'rows=' || v_shown || ' ' || c_sample_rows || ' rows chosen at random current, not recomputed hash_failed='
                        || v_failed || ' ' || seconds_since(v_start));
               hash_failed(p_run_id, t.tab, v_failed, 'the ' || c_sample_rows || ' chosen at random in ' || LOWER(t.tab));
               CONTINUE;
            END IF;
            log_step(p_run_id, 'HASH_CHECK', t.tab, 'HASH', 'STALE', v_stale, 'rows=' || v_shown || ' stale in a random sample of ' || c_sample_rows);
            IF NOT p_apply THEN
               CONTINUE;
            END IF;
         END IF;
         v_stale := scan_hash(t.tab, v_pk, NULL, p_apply, v_failed);
         log_step(p_run_id, CASE WHEN p_apply THEN 'HASH_APPLY' ELSE 'HASH_CHECK' END, t.tab, 'HASH', 'OK', v_stale,
                  'rows=' || v_shown || ' ' || CASE WHEN p_apply THEN 'recomputed' ELSE 'stale' END || ' hash_failed=' || v_failed || ' ' || seconds_since(v_start));
         hash_failed(p_run_id, t.tab, v_failed, LOWER(t.tab));
      END LOOP;
      set_cursor_sharing('EXACT');
   EXCEPTION
      WHEN OTHERS THEN
         set_cursor_sharing('EXACT');
         RAISE;
   END run_hash;

   PROCEDURE rehearse(p_run_id IN NUMBER) IS
      v_start PLS_INTEGER := DBMS_UTILITY.GET_TIME;
   BEGIN
      assert_run(p_run_id, 'DRYRUN');
      -- The REVIEW columns: logged by the run's checks (epf_anon_engine.preflight), left as they are.
      run_inert(p_run_id, FALSE);
      run_reset(p_run_id, FALSE);
      run_hash(p_run_id, FALSE);
      log_step(p_run_id, 'REHEARSAL', 'E2E', NULL, 'OK', 0, seconds_since(v_start));
   END rehearse;

   PROCEDURE apply_e2e(p_run_id IN NUMBER) IS
      v_code  PLS_INTEGER;
      v_error VARCHAR2(4000);
      v_list  VARCHAR2(4000);
      v_start PLS_INTEGER := DBMS_UTILITY.GET_TIME;
   BEGIN
      assert_run(p_run_id, 'E2E_EXEC');
      assert_no_update_trigger;
      -- The REVIEW columns: logged by the run's checks (epf_anon_engine.preflight), left as they are.
      FOR t IN (SELECT table_name FROM all_tables WHERE owner = c_epf_owner
                   AND table_name IN ('ADMIN_USER', 'ADMIN_PARAMETER', 'ADMIN_DIRECTORY', 'ADMIN_APP_PROPERTIES')) LOOP
         v_list := v_list || CASE WHEN v_list IS NOT NULL THEN ',' END || t.table_name;
      END LOOP;
      -- Held again after each page of hashes commits.
      epf_anon_engine.hold('CONFIG', v_list);
      run_inert(p_run_id, TRUE);
      run_reset(p_run_id, TRUE);
      run_hash(p_run_id, TRUE);
      epf_anon_engine.part_done('CONFIG');
      COMMIT;
      log_step(p_run_id, 'APPLY', 'E2E', NULL, 'OK', 0, 'Placeholders set, passwords reset, hashes recomputed. ' || seconds_since(v_start));
   EXCEPTION
      WHEN OTHERS THEN
         v_code := SQLCODE;
         v_error := SUBSTR(SQLERRM, 1, 4000);
         ROLLBACK;
         log_step(p_run_id, 'APPLY', 'E2E', NULL, CASE WHEN v_code = -20850 THEN 'STOPPED' ELSE 'ERROR' END, 0,
                  epf_anon_engine.part_note(v_error));
         RAISE;
   END apply_e2e;
END epf_e2e;
/

SHOW ERRORS PACKAGE BODY &epf_owner..epf_e2e

DECLARE
   c_epf_owner CONSTANT VARCHAR2(128) := UPPER('&epf_owner');
   v_invalid   PLS_INTEGER;
   v_errors    VARCHAR2(2000);
BEGIN
   SELECT COUNT(*) INTO v_invalid
     FROM dba_objects
    WHERE owner = c_epf_owner AND object_name = 'EPF_E2E'
      AND object_type IN ('PACKAGE', 'PACKAGE BODY') AND status <> 'VALID';
   IF v_invalid > 0 THEN
      SELECT LISTAGG(type || ' line ' || line || ': ' || text, CHR(10)) WITHIN GROUP (ORDER BY type, sequence)
        INTO v_errors FROM dba_errors WHERE owner = c_epf_owner AND name = 'EPF_E2E';
      RAISE_APPLICATION_ERROR(-20961, 'EPF_E2E did not compile: ' || SUBSTR(v_errors, 1, 1800));
   END IF;
   DBMS_OUTPUT.PUT_LINE('EPF_E2E is VALID in ' || c_epf_owner || '.');
END;
/
