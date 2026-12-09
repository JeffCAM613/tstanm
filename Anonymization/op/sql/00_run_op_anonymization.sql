-- ============================================================================
-- 00 - OP anonymization in one sqlplus session
-- ============================================================================
-- The whole run as one script, for sqlplus without the wrapper and for the
-- regression suite. The wrapper - run_op_anonymization.bat on Windows,
-- run_op_anonymization.sh on Linux - runs the same steps through the entry
-- scripts of sql/run, in sessions it watches, and shows them live.
--
-- To run it directly, as SYS only (the engine is OP's package and works with
-- OP's rights; the OP password is not needed):
--   sqlplus /nolog @00_run_op_anonymization.sql <sid> <syspwd> \
--       <tbs_data> <tbs_index> <mode> \
--       <ent> <ptf> <cpty> <unclassified> <acct>                    (rename IDs) \
--       <ent_desc> <ptf_desc> <cpty_desc> <uncl_desc> <acct_desc>   (labels) \
--       <ent_attr> <ptf_attr> <cpty_attr> <uncl_attr> <acct_attr>   (attributes) \
--       <parallel> <fail_on_missing> <approve_structure_only> <inventory_data_file> <mask_master> <mask_transactions>
--
-- Parameters
--   &1  ORACLE_SID                      &14 ANONYMIZE_UNCLASSIFIED_PARTY_DESCRIPTION
--   &2  SYS password                    &15 ANONYMIZE_BANK_ACCOUNT_DESCRIPTION
--   &3  TABLESPACE_DATA                 &16 ANONYMIZE_ENTITY_ATTRIBUTES
--   &4  TABLESPACE_INDEX                &17 ANONYMIZE_PORTFOLIO_ATTRIBUTES
--   &5  mode EXECUTE|DRYRUN             &18 ANONYMIZE_COUNTERPARTY_ATTRIBUTES
--   &6  ANONYMIZE_ENTITY                &19 ANONYMIZE_UNCLASSIFIED_PARTY_ATTRIBUTES
--   &7  ANONYMIZE_PORTFOLIO             &20 ANONYMIZE_BANK_ACCOUNT_ATTRIBUTES
--   &8  ANONYMIZE_COUNTERPARTY          &21 PARALLEL_DEGREE
--   &9  ANONYMIZE_UNCLASSIFIED_PARTY    &22 FAIL_ON_MISSING_OBJECT
--   &10 ANONYMIZE_BANK_ACCOUNT          &23 APPROVE_STRUCTURE_ONLY_ACCOUNTS
--   &11 ANONYMIZE_ENTITY_DESCRIPTION    &24 generated inventory INSERT file
--   &12 ANONYMIZE_PORTFOLIO_DESCRIPTION &25 MASK_BANK_ACCOUNT_DETAILS
--   &13 ANONYMIZE_COUNTERPARTY_DESCRIPTION &26 MASK_TRANSACTION_BANK_DETAILS
--
-- Each category's three switches are independent: the first renames
-- identifiers, the second masks labels, the third masks attributes and
-- addresses. Free text (NULL_OUT) is always erased.
-- ============================================================================

DEFINE db_sid          = &1
DEFINE sys_password    = &2
DEFINE tbs_data        = &3
DEFINE tbs_index       = &4
DEFINE run_mode        = &5
DEFINE do_entity       = &6
DEFINE do_portfolio    = &7
DEFINE do_counterparty = &8
DEFINE do_unclassified = &9
DEFINE do_account      = &10
DEFINE desc_entity     = &11
DEFINE desc_portfolio  = &12
DEFINE desc_cpty       = &13
DEFINE desc_uncl       = &14
DEFINE desc_account    = &15
DEFINE attr_entity     = &16
DEFINE attr_portfolio  = &17
DEFINE attr_cpty       = &18
DEFINE attr_uncl       = &19
DEFINE attr_account    = &20
DEFINE parallel_degree = &21
DEFINE fail_missing    = &22
DEFINE approve_struct  = &23
DEFINE inventory_data  = &24
DEFINE mask_master     = &25
DEFINE mask_tx         = &26

SET ECHO OFF
SET VERIFY OFF
SET FEEDBACK OFF
SET HEADING OFF
SET LINESIZE 200
SET TAB OFF
SET PAGESIZE 0
SET TRIMSPOOL ON
-- FORMAT WRAPPED keeps the engine's indentation and blank lines. The default
-- (WORD_WRAPPED) strips both, which flattens the tables and the queries the
-- run prints.
SET SERVEROUTPUT ON SIZE UNLIMITED FORMAT WRAPPED

-- Any error from here on ends the run and returns a non-zero exit code: a
-- failure never scrolls past as if the run had succeeded.
WHENEVER SQLERROR EXIT FAILURE
WHENEVER OSERROR EXIT FAILURE


-- ============================================================================
-- Connect and open the log
-- ============================================================================
-- The password is quoted so that one containing @ / " or other punctuation does
-- not get parsed as part of the connect string.
CONNECT sys/"&sys_password"@&db_sid AS SYSDBA

COLUMN log_file NEW_VALUE log_file
SELECT 'logs/op_anon_' || TO_CHAR(SYSDATE, 'YYYYMMDD_HH24MISS') || '.log' AS log_file FROM dual;
SPOOL &log_file

PROMPT
PROMPT ====================================================================
PROMPT  OP Anonymization
PROMPT ====================================================================


-- ============================================================================
-- Metadata schema (as SYS)
-- ============================================================================
-- @@ resolves relative to THIS script rather than the working directory, so the
-- orchestrator can be invoked from anywhere.
@@10_create_metadata_schema.sql &tbs_data &tbs_index


-- ============================================================================
-- Everything else runs in the same session, as SYS: the engine is OP's package
-- (definer rights), so it works with OP's privileges whoever calls it.
-- ============================================================================
SET HEADING OFF
SELECT 'Connected as ' || USER || ' on ' || SYS_CONTEXT('USERENV', 'DB_NAME')
       || ' (session ' || SYS_CONTEXT('USERENV', 'SID') || ')' AS connected FROM dual;
SET SERVEROUTPUT ON SIZE UNLIMITED FORMAT WRAPPED
SET FEEDBACK OFF
SET VERIFY OFF
SET HEADING OFF

@@30_install_engine.sql

-- Inventory load.
--
-- The table was cleared by 10_create_metadata_schema.sql, using TRUNCATE
-- rather than a DELETE here - see the comment there for why.
--
-- The generated INSERT file is run directly rather than @-included from inside
-- another @-included script: a nested @ with the path arriving through a second
-- DEFINE names neither the file nor the line when it fails.
--
-- The path is echoed first so that a load failure says which file to look at.
PROMPT
PROMPT Inventory file: &inventory_data
@&inventory_data
@@21_validate_inventory.sql


-- ============================================================================
-- Configure and open the run
-- ============================================================================
BEGIN
   op.anon_engine.configure(
      p_mode                   => '&run_mode',
      p_entity                 => '&do_entity',
      p_portfolio              => '&do_portfolio',
      p_counterparty           => '&do_counterparty',
      p_unclassified           => '&do_unclassified',
      p_bank_account           => '&do_account',
      p_entity_desc            => '&desc_entity',
      p_portfolio_desc         => '&desc_portfolio',
      p_counterparty_desc      => '&desc_cpty',
      p_unclassified_desc      => '&desc_uncl',
      p_bank_account_desc      => '&desc_account',
      p_entity_attr            => '&attr_entity',
      p_portfolio_attr         => '&attr_portfolio',
      p_counterparty_attr      => '&attr_cpty',
      p_unclassified_attr      => '&attr_uncl',
      p_bank_account_attr      => '&attr_account',
      p_parallel_degree        => '&parallel_degree',
      p_fail_on_missing        => '&fail_missing',
      p_approve_structure_only => '&approve_struct',
      p_mask_master_details    => '&mask_master',
      p_mask_tx_details        => '&mask_tx');

   op.anon_engine.start_run;
END;
/


-- ============================================================================
-- Preflight - resolve the inventory and check it can be applied.
-- Raises before anything is modified if it cannot: the run is then REFUSED
-- (its checks found it unsafe), or FAILED on any other error.
-- ============================================================================
BEGIN
   op.anon_engine.preflight;
EXCEPTION
   WHEN OTHERS THEN
      op.anon_engine.finish_run(CASE WHEN SQLCODE IN (-20011, -20012, -20013, -20016) THEN 'REFUSED'
                                     ELSE 'FAILED' END, SQLERRM);
      RAISE;
END;
/


-- ============================================================================
-- Work
-- ============================================================================
PROMPT
PROMPT ====================================================================
PROMPT  The engine's lines appear when each phase ends. Its progress is in
PROMPT  anon_meta.anon_step_log and anon_meta.anon_progress as it happens:
PROMPT  to watch a long run, use tests/manual/monitor_op_progress.sql in a
PROMPT  second session. run_op_anonymization.bat (Windows) and
PROMPT  run_op_anonymization.sh (Linux) show the run live.
PROMPT ====================================================================

DECLARE
   v_error VARCHAR2(4000);
   v_code  NUMBER;
BEGIN
   IF '&run_mode' = 'DRYRUN' THEN
      -- Rehearsal: the same code path, counting instead of updating.
      BEGIN
         op.anon_engine.generate_code_map;
         op.anon_engine.apply_inventory;
      EXCEPTION
         WHEN OTHERS THEN
            v_code  := SQLCODE;
            v_error := SQLERRM;
            op.anon_engine.finish_run(CASE WHEN v_code = -20018 THEN 'STOPPED' ELSE 'FAILED' END, v_error);
            RAISE;
      END;
      op.anon_engine.print_summary;
      op.anon_engine.finish_run('COMPLETED');
      RETURN;
   END IF;

   -- Triggers off for the duration. The nested handler guarantees they come
   -- back on even when the run fails or is stopped - leaving them disabled
   -- would leave the application silently broken.
   op.anon_engine.set_triggers(FALSE);

   BEGIN
      op.anon_engine.generate_code_map;
      op.anon_engine.apply_inventory;
   EXCEPTION
      WHEN OTHERS THEN
         v_code  := SQLCODE;
         v_error := SQLERRM;
         op.anon_engine.set_triggers(TRUE);
         op.anon_engine.finish_run(CASE WHEN v_code = -20018 THEN 'STOPPED' ELSE 'FAILED' END, v_error);
         RAISE;
   END;

   op.anon_engine.set_triggers(TRUE);
   op.anon_engine.print_summary;
   op.anon_engine.finish_run('COMPLETED');
END;
/


PROMPT
PROMPT ====================================================================
PROMPT  Complete
PROMPT ====================================================================
PROMPT
PROMPT  Next: verify the result.
PROMPT      sqlplus sys@<TNS> as sysdba @verify\verify_op_coverage.sql
PROMPT

SPOOL OFF
EXIT SUCCESS
