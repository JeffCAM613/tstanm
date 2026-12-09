-- ============================================================================
-- run/apply - Anonymize
-- ============================================================================
-- Sent to the worker session (as SYS) after record.sql, for a run. Disables
-- the triggers of OP, applies the inventory - free text, identifiers, then
-- labels and attributes, each column in its own transaction, a big table's
-- in batches of their own - enables the triggers again and ends the run
-- COMPLETED.
--
--   @apply.sql <BATCH_SIZE> <BATCH_MIN_ROWS>
--
--   BATCH_SIZE      rows a batch reads, or auto (each batch sized from what
--                   the one before cost: undo, redo, time)
--   BATCH_MIN_ROWS  a table with fewer rows is changed in one statement
-- The wrapper always gives both. A session keeps the arguments of the last
-- script it ran (&1, &2), so a script run by hand after another one gives
-- them too: @apply.sql auto 100000.
--
-- The triggers are enabled again on every way out: a failure (FAILED) and a
-- stop request (STOPPED, between two columns or two batches) included. What
-- was done stays done, and a new run resumes from there with the same
-- translations - and finishes a column stopped between two batches.
--
-- Prints the engine's lines, then
--   ANON_RESULT|COMPLETED | STOPPED|<code>|<message> | FAILED|<code>|<message>
-- ============================================================================

SET ECHO OFF TAB OFF FEEDBACK OFF VERIFY OFF HEADING OFF PAGESIZE 0 LINESIZE 32767 TRIMOUT ON
SET SERVEROUTPUT ON SIZE UNLIMITED FORMAT WRAPPED
SET DEFINE ON
WHENEVER SQLERROR CONTINUE

-- Both optional when this session has run no script with arguments: defined
-- as empty when they were not given (the defaults).
SET TERMOUT OFF
COLUMN arg1 NEW_VALUE 1 NOPRINT
COLUMN arg2 NEW_VALUE 2 NOPRINT
SELECT NULL AS arg1, NULL AS arg2 FROM dual WHERE ROWNUM = 0;
SET TERMOUT ON

DECLARE
   v_code   NUMBER;
   v_error  VARCHAR2(4000);
   v_status VARCHAR2(20);
BEGIN
   BEGIN
      op.anon_engine.set_batches('&1', '&2');
   EXCEPTION
      WHEN OTHERS THEN
         v_code  := SQLCODE;
         v_error := SQLERRM;
         op.anon_engine.finish_run('FAILED', v_error);
         DBMS_OUTPUT.PUT_LINE('ANON_RESULT|FAILED|' || v_code || '|' || REPLACE(v_error, CHR(10), ' '));
         RETURN;
   END;
   op.anon_engine.set_triggers(FALSE);
   BEGIN
      op.anon_engine.apply_inventory;
   EXCEPTION
      WHEN OTHERS THEN
         v_code   := SQLCODE;
         v_error  := SQLERRM;
         v_status := CASE WHEN v_code = -20018 THEN 'STOPPED' ELSE 'FAILED' END;
         op.anon_engine.set_triggers(TRUE);
         op.anon_engine.finish_run(v_status, v_error);
         DBMS_OUTPUT.PUT_LINE('ANON_RESULT|' || v_status || '|' || v_code || '|' || REPLACE(v_error, CHR(10), ' '));
         RETURN;
   END;
   op.anon_engine.set_triggers(TRUE);
   op.anon_engine.print_summary;
   op.anon_engine.finish_run('COMPLETED');
   DBMS_OUTPUT.PUT_LINE('ANON_RESULT|COMPLETED');
END;
/
