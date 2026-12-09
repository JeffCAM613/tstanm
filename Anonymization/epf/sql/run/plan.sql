-- ============================================================================
-- run/plan - Checks and plan of a run (read-only)
-- ============================================================================
-- Sent to the worker session (as SYS) after start.sql. Records every check of
-- the run in anon_meta.epf_check - the database and its sessions here, then
-- the engine's own (OP completed, the parts, the hash functions, the REVIEW
-- columns) - and says what each part will do. Nothing in OPPAYMENTS changes.
-- A run a required check refuses ends REFUSED here; any other error ends it
-- FAILED.
--
-- Prints the engine's lines, then
--   ANON_RESULT|OK | REFUSED|<code>|<message> | FAILED|<code>|<message>
--   ANON_CHECK|<seq>|<code>|<needed>|<status>|<state>|<title>|<measure>|<what happens>|<what to do>
--   ANON_SLICE|<part>|<TODO | DONE>|<run that did it>|<tables here>|<inventory rows>
--   ANON_PLAN|<tables here of the parts to do, each once>|<their inventory rows>
-- Counts and names of tables and columns only: never a value.
-- ============================================================================

SET ECHO OFF TAB OFF FEEDBACK OFF VERIFY OFF HEADING OFF PAGESIZE 0 LINESIZE 32767 TRIMOUT ON
SET SERVEROUTPUT ON SIZE UNLIMITED FORMAT WRAPPED
SET DEFINE ON
WHENEVER SQLERROR CONTINUE

VARIABLE run NUMBER

DECLARE
   v_code   NUMBER;
   v_error  VARCHAR2(4000);
   v_mode   VARCHAR2(10);
   v_need   VARCHAR2(10);
   v_n      NUMBER;
   v_m      NUMBER;
   v_list   VARCHAR2(4000);

   PROCEDURE chk(p_seq IN NUMBER, p_code IN VARCHAR2, p_title IN VARCHAR2, p_needed IN VARCHAR2,
                 p_met IN VARCHAR2, p_state IN VARCHAR2, p_measure IN VARCHAR2,
                 p_happens IN VARCHAR2 DEFAULT NULL, p_todo IN VARCHAR2 DEFAULT NULL) IS
   BEGIN
      oppayments.epf_anon_engine.add_check(p_seq, p_code, p_title, p_needed, p_met, p_state, p_measure,
                                           CASE WHEN p_met <> 'MET' THEN p_happens END,
                                           CASE WHEN p_met <> 'MET' THEN p_todo END);
   END chk;
BEGIN
   :run := oppayments.epf_anon_engine.current_run_id;
   SELECT run_mode INTO v_mode FROM anon_meta.epf_run WHERE run_id = :run;
   -- What a dry run only reads is a hint for it, and a condition of a run.
   v_need := CASE WHEN v_mode = 'EXECUTE' THEN 'REQUIRED' ELSE 'OPTIONAL' END;

   -- The application packages the hashes are refreshed with.
   SELECT COUNT(*) INTO v_n
     FROM dba_objects
    WHERE owner = 'OPPAYMENTS' AND object_name IN ('PAYMENT_UTILS', 'EPF_UTILS')
      AND object_type IN ('PACKAGE', 'PACKAGE BODY') AND status = 'VALID';
   chk(11, 'APP_PACKAGES', 'Application packages valid', 'REQUIRED',
       CASE WHEN v_n = 4 THEN 'MET' ELSE 'NOT_MET' END, CASE WHEN v_n = 4 THEN 'ok' ELSE 'NOT MET' END,
       'payment_utils and epf_utils: ' || v_n || ' of 4 parts valid',
       'The hashes of the changed rows cannot be refreshed.',
       'Compile them (ALTER PACKAGE oppayments.payment_utils COMPILE; and the same for epf_utils), then run again.');

   -- The translations OP recorded: the codes and the bank identifiers follow them.
   SELECT COUNT(*) INTO v_n FROM anon_meta.code_map WHERE id_applied = 'Y';
   chk(12, 'OP_TRANSLATIONS', 'Translations of OP recorded', 'REQUIRED',
       CASE WHEN v_n > 0 THEN 'MET' ELSE 'NOT_MET' END, CASE WHEN v_n > 0 THEN 'ok' ELSE 'NOT MET' END,
       TO_CHAR(v_n, 'FM999,999,999,990') || ' codes OP replaced (anon_meta.code_map)',
       'EPF would keep the original party and account codes OP replaced.',
       'Run the OP anonymization on this database first.');

   -- Other sessions working in OPPAYMENTS: each part locks its tables.
   SELECT COUNT(DISTINCT l.session_id), COUNT(DISTINCT o.object_name)
     INTO v_n, v_m
     FROM v$locked_object l
     JOIN dba_objects o ON o.object_id = l.object_id
    WHERE o.owner = 'OPPAYMENTS'
      AND l.session_id <> SYS_CONTEXT('USERENV', 'SID');
   chk(13, 'NO_OTHER_SESSIONS', 'No other session in OPPAYMENTS', v_need,
       CASE WHEN v_n = 0 THEN 'MET' ELSE 'NOT_MET' END, CASE WHEN v_n = 0 THEN 'ok' ELSE 'NOT MET' END,
       CASE WHEN v_n = 0 THEN 'no lock held on its tables'
            ELSE v_n || ' session(s) hold locks on ' || v_m || ' table(s)' END,
       'Each part locks its tables: the run would wait for those sessions.',
       'Stop the EPF application and its jobs on this database, then run again.');

   -- UPDATE triggers of other users on OPPAYMENTS tables: the run cannot disable them.
   SELECT COUNT(*),
          LISTAGG(LOWER(owner || '.' || trigger_name), ', ' ON OVERFLOW TRUNCATE) WITHIN GROUP (ORDER BY owner, trigger_name)
     INTO v_n, v_list
     FROM dba_triggers
    WHERE table_owner = 'OPPAYMENTS' AND owner <> 'OPPAYMENTS' AND base_object_type = 'TABLE'
      AND status = 'ENABLED' AND triggering_event LIKE '%UPDATE%';
   chk(14, 'FOREIGN_TRIGGERS', 'No trigger of another user', v_need,
       CASE WHEN v_n = 0 THEN 'MET' ELSE 'NOT_MET' END, CASE WHEN v_n = 0 THEN 'ok' ELSE 'NOT MET' END,
       CASE WHEN v_n = 0 THEN 'no UPDATE trigger of another user on OPPAYMENTS tables'
            ELSE v_n || ': ' || SUBSTR(v_list, 1, 900) END,
       'They would fire on every anonymized row: the run disables the triggers of OPPAYMENTS only.',
       'Disable them for the run (ALTER TRIGGER ... DISABLE) and enable them again after it.');

   -- The UPDATE triggers of OPPAYMENTS: disabled for the run, enabled again at its end.
   SELECT COUNT(*) INTO v_n
     FROM dba_triggers
    WHERE owner = 'OPPAYMENTS' AND table_owner = 'OPPAYMENTS' AND base_object_type = 'TABLE'
      AND status = 'ENABLED' AND triggering_event LIKE '%UPDATE%';
   chk(15, 'OWN_TRIGGERS', 'Triggers of OPPAYMENTS', 'INFO', 'MET',
       CASE WHEN v_n = 0 THEN 'none' ELSE TO_CHAR(v_n) END,
       CASE WHEN v_mode = 'EXECUTE'
            THEN v_n || ' UPDATE trigger(s) enabled: disabled during the run, enabled again at its end'
            ELSE v_n || ' UPDATE trigger(s) enabled: a run disables them, and enables them again' END);

   -- Text and LOB columns of OPPAYMENTS in no row of the inventory: nothing anonymizes them.
   SELECT COUNT(*) INTO v_n
     FROM dba_tab_columns c
     JOIN dba_tables t ON t.owner = c.owner AND t.table_name = c.table_name
    WHERE c.owner = 'OPPAYMENTS'
      AND t.temporary = 'N' AND t.table_name NOT LIKE 'MLOG$%' AND t.table_name NOT LIKE 'BIN$%'
      AND t.table_name NOT LIKE 'SYS\_%' ESCAPE '\'
      AND c.data_type IN ('VARCHAR2', 'CHAR', 'NVARCHAR2', 'NCHAR', 'CLOB', 'NCLOB', 'BLOB', 'LONG')
      AND NOT EXISTS (SELECT 1 FROM anon_meta.epf_item i
                       WHERE i.table_name = c.table_name AND i.column_name IN (c.column_name, '*'));
   chk(16, 'ALL_CLASSIFIED', 'Every text column in the inventory', 'OPTIONAL',
       CASE WHEN v_n = 0 THEN 'MET' ELSE 'NOT_MET' END, CASE WHEN v_n = 0 THEN 'ok' ELSE 'NOT MET' END,
       CASE WHEN v_n = 0 THEN 'every text and LOB column of OPPAYMENTS has its rule'
            ELSE v_n || ' text or LOB column(s) of OPPAYMENTS have no rule (the report lists them)' END,
       'They stay as they are, and the verification asks for a review.',
       'Give each one its rule in config/inventory_epf.csv.');

   -- The hash of a bulk payment reads PAYMENT by BULK_PAYMENT_ID, once a bulk:
   -- with no index, a full read of PAYMENT each time. A run builds one while
   -- it works (run/tune.sql) when there is none.
   SELECT MAX(LOWER(i.owner || '.' || i.index_name))
     INTO v_list
     FROM dba_ind_columns c
     JOIN dba_indexes i ON i.owner = c.index_owner AND i.index_name = c.index_name
    WHERE c.table_owner = 'OPPAYMENTS' AND c.table_name = 'PAYMENT'
      AND c.column_name = 'BULK_PAYMENT_ID' AND c.column_position = 1
      AND i.status IN ('VALID', 'N/A') AND i.visibility = 'VISIBLE';
   chk(17, 'PAYMENT_BULK_INDEX', 'Index on payment.bulk_payment_id', 'INFO', 'MET',
       CASE WHEN v_list IS NOT NULL THEN 'present' ELSE 'none' END,
       CASE WHEN v_list IS NOT NULL THEN v_list || ': the hash of a bulk reads its payments through it'
            ELSE 'a run builds one while it works and drops it at its end (not with --no-tune)' END);

   -- The redo of the run is archived in ARCHIVELOG mode.
   SELECT COUNT(*) INTO v_n FROM v$database WHERE log_mode = 'ARCHIVELOG';
   chk(18, 'ARCHIVELOG', 'Archived redo', 'INFO', 'MET',
       CASE WHEN v_n > 0 THEN 'ARCHIVELOG' ELSE 'none' END,
       CASE WHEN v_n > 0 THEN 'the database archives its redo: the run fills the archive destination'
            ELSE 'NOARCHIVELOG: the redo of the run is not archived' END);

   -- The passwords are reset with the application's bcrypt, a Java class a copy can lack:
   -- the run then writes a fixed bcrypt of EPF. (No part installed: check 4 refuses.)
   BEGIN
      EXECUTE IMMEDIATE 'BEGIN :1 := oppayments.epf_e2e.password_mode; END;' USING OUT v_list;
   EXCEPTION
      WHEN OTHERS THEN
         IF SQLCODE IN (-28, -1012, -1013, -1089, -3113, -3114, -3135) THEN
            RAISE;
         END IF;
         v_list := NULL;
   END;
   IF v_list IS NOT NULL THEN
      chk(21, 'PASSWORD_FUNCTION', 'Password function', 'INFO',
          CASE WHEN v_list LIKE 'APP|%' THEN 'MET' ELSE 'NOT_MET' END,
          CASE WHEN v_list LIKE 'APP|%' THEN 'bcrypt' ELSE 'fixed' END,
          CASE WHEN v_list = 'APP|Y' THEN 'epf_utils.bcrypt_encrypt runs here: every password becomes its bcrypt of EPF'
                                          || ' (it takes the fixed bcrypt of EPF too)'
               WHEN v_list LIKE 'APP|%' THEN 'epf_utils.bcrypt_encrypt runs here: every password becomes its bcrypt of EPF'
                                          || ' (it does not take the fixed bcrypt of EPF)'
               ELSE 'the application''s bcrypt does not run here (' || SUBSTR(v_list, 7, 300)
                    || '): every password becomes a fixed bcrypt of EPF, and EPF still logs in' END);
   END IF;

   oppayments.epf_anon_engine.preflight;
   DBMS_OUTPUT.PUT_LINE('ANON_RESULT|OK');
EXCEPTION
   WHEN OTHERS THEN
      v_code  := SQLCODE;
      v_error := SQLERRM;
      IF v_code IN (-20810, -20811, -20812, -20813, -20814, -20818) THEN
         oppayments.epf_anon_engine.finish_run('REFUSED', v_error);
         DBMS_OUTPUT.PUT_LINE('ANON_RESULT|REFUSED|' || v_code || '|' || REPLACE(v_error, CHR(10), ' '));
      ELSE
         IF oppayments.epf_anon_engine.current_run_id IS NOT NULL THEN
            oppayments.epf_anon_engine.finish_run('FAILED', v_error);
         END IF;
         DBMS_OUTPUT.PUT_LINE('ANON_RESULT|FAILED|' || v_code || '|' || REPLACE(v_error, CHR(10), ' '));
      END IF;
END;
/

-- The checks, as the screen shows them. The engine's own checks of 0.8.0 have
-- no needed or state: a block is required, a warning optional.
SELECT 'ANON_CHECK|' || seq || '|' || code
       || '|' || NVL(needed, CASE status WHEN 'WARN' THEN 'OPTIONAL' ELSE 'REQUIRED' END)
       || '|' || CASE WHEN status = 'PASS' THEN 'MET' WHEN needed = 'INFO' THEN 'NOTE' ELSE 'NOT_MET' END
       || '|' || NVL(state, CASE status WHEN 'PASS' THEN 'ok' ELSE 'NOT MET' END)
       || '|' || title || '|' || REPLACE(measure, '|', '/')
       || '|' || REPLACE(NVL(what_happens, detail), '|', '/') || '|' || REPLACE(what_to_do, '|', '/')
  FROM anon_meta.epf_check
 WHERE run_id = :run
 ORDER BY seq;

-- What each part will do: its tables here, its rows of the inventory, and
-- whether an earlier run on this database did it already (it is skipped,
-- unless it is one done again: its inventory rows changed since).
DECLARE
   v_mask   VARCHAR2(1);
   v_key    VARCHAR2(30);
   v_done   NUMBER;
   v_tables NUMBER;
   v_items  NUMBER;
   v_todo   VARCHAR2(32767);
BEGIN
   SELECT MAX(mask_bank) INTO v_mask FROM anon_meta.epf_run WHERE run_id = :run;
   FOR i IN 1 .. REGEXP_COUNT(oppayments.epf_anon_engine.slice_keys, '[^ ]+') LOOP
      v_key := REGEXP_SUBSTR(oppayments.epf_anon_engine.slice_keys, '[^ ]+', 1, i);
      v_done := NULL;
      IF oppayments.epf_anon_engine.slice_state(v_key, v_mask) = 'DONE' THEN
         v_done := oppayments.epf_anon_engine.slice_done_in(v_key, v_mask);
      END IF;
      EXECUTE IMMEDIATE 'SELECT COUNT(*), COUNT(DISTINCT CASE WHEN t.table_name IS NOT NULL THEN i.table_name END)'
         || ' FROM anon_meta.epf_item i LEFT JOIN dba_tables t ON t.owner = ''OPPAYMENTS'' AND t.table_name = i.table_name'
         || ' WHERE ' || oppayments.epf_anon_engine.slice_items(v_key)
         INTO v_items, v_tables;
      DBMS_OUTPUT.PUT_LINE('ANON_SLICE|' || v_key || '|' || CASE WHEN v_done IS NULL THEN 'TODO' ELSE 'DONE' END
                        || '|' || v_done || '|' || v_tables || '|' || v_items);
      IF v_done IS NULL THEN
         v_todo := v_todo || CASE WHEN v_todo IS NOT NULL THEN ' OR ' END
                || '(' || oppayments.epf_anon_engine.slice_items(v_key) || ')';
      END IF;
   END LOOP;
   -- The parts to do together: their tables here, each counted once, and their rows of the inventory.
   v_tables := 0;
   v_items := 0;
   IF v_todo IS NOT NULL THEN
      EXECUTE IMMEDIATE 'SELECT COUNT(*), COUNT(DISTINCT CASE WHEN t.table_name IS NOT NULL THEN i.table_name END)'
         || ' FROM anon_meta.epf_item i LEFT JOIN dba_tables t ON t.owner = ''OPPAYMENTS'' AND t.table_name = i.table_name'
         || ' WHERE ' || v_todo
         INTO v_items, v_tables;
   END IF;
   DBMS_OUTPUT.PUT_LINE('ANON_PLAN|' || v_tables || '|' || v_items);
END;
/
