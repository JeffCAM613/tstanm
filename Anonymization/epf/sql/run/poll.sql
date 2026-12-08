-- ============================================================================
-- run/poll - One look at a run while it works (read-only)
-- ============================================================================
-- Sent by the wrapper (run_epf_anonymization.sh) to its monitor session (as
-- SYS) about every two seconds while the worker session runs: what the run
-- has logged since the last look, where it is now, and the progress of a long
-- statement.
--
--   @poll.sql <run id> <last step id seen> <RUN | VERIFY>
--
-- All three arguments are always given: a missing one would make sqlplus
-- prompt for it, and read the next line of the session as its value.
--
-- Prints
--   ANON_STEP|<step id>|<phase>|<status>|<rows>||<ms>|<rule>|<object>|<message>
--   ANON_PROGRESS|<part>|<stage>|<tables done>|<tables>|<rows of the tables done>|<rows of the table now>
--                |<rows of the tables>|<seconds on the table>|<seconds in the part>|<table now>
--   ANON_LONGOP|<percent>|<seconds left>|<operation>  a long statement, or the batches of a big table
--   ANON_BATCH|<batch>|<about how many>|<rows changed so far>|<what>   a big table, in batches
--   ANON_RUNSTATE|<status>|<stop requested>
--   ANON_VERIFY|<part>|<checks so far>                 with VERIFY
-- The phase of a row that does a part's work (an UPDATE, or a count in a dry
-- run) is the part itself (A3 ... CONFIG); every other row keeps its phase.
-- The message is printed for ERROR, BLOCK, REVIEW, INCOMPLETE and STOPPED rows
-- and for the SLICE and BATCHES rows. Counts and names of tables and columns
-- only: never a value.
-- ============================================================================

SET ECHO OFF TAB OFF FEEDBACK OFF VERIFY OFF HEADING OFF PAGESIZE 0 LINESIZE 32767 TRIMOUT ON
SET SERVEROUTPUT ON SIZE UNLIMITED FORMAT WRAPPED
SET DEFINE ON
WHENEVER SQLERROR CONTINUE
ALTER SESSION SET NLS_NUMERIC_CHARACTERS = '.,';

DECLARE
   v_run     NUMBER := TO_NUMBER('&1');
   v_after   NUMBER := TO_NUMBER('&2');
   v_dry     BOOLEAN;
   v_mode    VARCHAR2(10);
   v_part    VARCHAR2(30);
   v_phase   VARCHAR2(40);
   v_ms      NUMBER;
   v_done    NUMBER;
   v_wdone   NUMBER;
   v_pct     NUMBER;
   v_left    NUMBER;
   v_op      VARCHAR2(200);
   v_target  VARCHAR2(200);
   v_table   VARCHAR2(128);
   v_object  VARCHAR2(300);
   v_weight  NUMBER;
   v_since   DATE;
   v_last    DATE;
   v_n       NUMBER;
   v_w       NUMBER;
   TYPE t_seen IS TABLE OF PLS_INTEGER INDEX BY VARCHAR2(128);
   v_seen    t_seen;

   -- The phases that do a part's work: the UPDATEs of a run, the counts of a dry run.
   FUNCTION work(p_part IN VARCHAR2, p_phase IN VARCHAR2) RETURN BOOLEAN IS
   BEGIN
      IF v_dry THEN
         RETURN (p_part = 'A3' AND p_phase = 'MAP') OR (p_part = 'CODES' AND p_phase = 'COUNT')
             OR (p_part = 'BIC' AND p_phase = 'BIC_COUNT') OR (p_part = 'REFS' AND p_phase = 'REF_COUNT')
             OR (p_part = 'KEYVALUE' AND p_phase = 'KV_COUNT') OR (p_part = 'NULLOUT' AND p_phase = 'NULL_COUNT')
             OR (p_part = 'LABELS' AND p_phase = 'LABEL_COUNT') OR (p_part = 'TEXT' AND p_phase = 'TEXT_COUNT')
             OR (p_part = 'CONFIG' AND p_phase IN ('INERT_COUNT', 'RESET_COUNT', 'HASH_CHECK'));
      END IF;
      RETURN (p_part = 'A3' AND p_phase = 'FIELDS') OR (p_part = 'CODES' AND p_phase = 'CODES')
          OR (p_part = 'BIC' AND p_phase = 'BIC_CODES') OR (p_part = 'REFS' AND p_phase = 'REF_APPLY')
          OR (p_part = 'KEYVALUE' AND p_phase = 'KV_APPLY') OR (p_part = 'NULLOUT' AND p_phase = 'NULL_APPLY')
          OR (p_part = 'LABELS' AND p_phase = 'LABEL_APPLY') OR (p_part = 'TEXT' AND p_phase = 'TEXT_APPLY')
          OR (p_part = 'CONFIG' AND p_phase IN ('INERT_APPLY', 'RESET_APPLY', 'HASH_APPLY'));
   END work;

   -- The time a part logged in its message (elapsed_s=12.34), in ms.
   FUNCTION ms_of(p_message IN VARCHAR2) RETURN NUMBER IS
   BEGIN
      RETURN ROUND(1000 * TO_NUMBER(REPLACE(REGEXP_SUBSTR(p_message, 'elapsed_s=([0-9.,]+)', 1, 1, NULL, 1), ',', '.')));
   EXCEPTION
      WHEN OTHERS THEN
         RETURN NULL;
   END ms_of;

   -- The table a logged object names: "admin_template.benef_code PARTY", "PAYMENT".
   FUNCTION table_of(p_object IN VARCHAR2) RETURN VARCHAR2 IS
   BEGIN
      RETURN UPPER(REGEXP_SUBSTR(p_object, '^[A-Za-z0-9_$#]+'));
   END table_of;
BEGIN
   SELECT MAX(run_mode) INTO v_mode FROM anon_meta.epf_run WHERE run_id = v_run;
   v_dry := v_mode = 'DRYRUN';

   -- The part the rows after the last look belong to: the last one begun before them.
   SELECT MAX(object_name) KEEP (DENSE_RANK LAST ORDER BY step_id)
     INTO v_part
     FROM anon_meta.epf_step_log
    WHERE run_id = v_run AND phase = 'SLICE' AND status = 'BEGIN' AND step_id <= v_after;

   FOR s IN (SELECT step_id, phase, status, rows_affected, elapsed_ms, rule, object_name, message
               FROM anon_meta.epf_step_log
              WHERE run_id = v_run AND step_id > v_after
              ORDER BY step_id
              FETCH FIRST 500 ROWS ONLY) LOOP
      IF s.phase = 'SLICE' AND s.status = 'BEGIN' THEN
         v_part := s.object_name;
      END IF;
      v_phase := s.phase;
      IF v_part IS NOT NULL AND s.phase <> 'SLICE' AND work(v_part, s.phase) THEN
         v_phase := v_part;
      END IF;
      v_ms := NVL(s.elapsed_ms, ms_of(s.message));
      DBMS_OUTPUT.PUT_LINE('ANON_STEP|' || s.step_id || '|' || v_phase || '|' || s.status || '|' || s.rows_affected
                        || '||' || v_ms || '|' || s.rule || '|' || s.object_name
                        || '|' || CASE WHEN s.status IN ('ERROR', 'BLOCK', 'REVIEW', 'INCOMPLETE', 'STOPPED')
                                         OR s.phase IN ('SLICE', 'BATCHES')
                                       THEN REPLACE(REPLACE(s.message, CHR(10), ' '), '|', '/') END);
      IF s.phase = 'SLICE' AND s.status <> 'BEGIN' THEN
         v_part := NULL;
      END IF;
   END LOOP;

   FOR p IN (SELECT phase, stage, items_total, weight_total, first_step,
                    CAST(phase_started AS DATE) AS phase_started,
                    ROUND((SYSDATE - CAST(phase_started AS DATE)) * 86400) AS in_phase,
                    batch_no, batch_about, batch_rows, batch_blocks, batch_done, batch_object,
                    CAST(batch_started AS DATE) AS batch_started,
                    ROUND((CAST(batch_at AS DATE) - CAST(batch_started AS DATE)) * 86400) AS batch_secs,
                    ROUND((SYSDATE - CAST(batch_at AS DATE)) * 86400) AS since_batch
               FROM anon_meta.epf_progress
              WHERE run_id = v_run) LOOP
      -- The tables of the part done so far: the tables its work rows named since it began.
      v_done := 0;
      v_wdone := 0;
      v_last := NULL;
      v_seen.DELETE;
      FOR d IN (SELECT l.phase, UPPER(REGEXP_SUBSTR(l.object_name, '^[A-Za-z0-9_$#]+')) AS tab,
                       CAST(l.logged_at AS DATE) AS logged
                  FROM anon_meta.epf_step_log l
                 WHERE l.run_id = v_run AND l.step_id > p.first_step AND l.status IN ('OK', 'DRYRUN')) LOOP
         IF work(p.phase, d.phase) THEN
            v_last := GREATEST(NVL(v_last, d.logged), d.logged);
            IF d.tab IS NOT NULL AND NOT v_seen.EXISTS(d.tab) THEN
               v_seen(d.tab) := 1;
               SELECT COUNT(*), NVL(SUM(NVL(num_rows, 0)), 0) INTO v_n, v_w
                 FROM dba_tables WHERE owner = 'OPPAYMENTS' AND table_name = d.tab;
               v_done := v_done + v_n;
               v_wdone := v_wdone + v_w;
            END IF;
         END IF;
      END LOOP;

      -- What the run works on now. A big table in batches, or the hashes of one by pages
      -- (30_install_engine.sql, run_batched and page_done): the batch under way, the part of
      -- the table its committed batches have read and the time left at their pace - a batch
      -- reads the table by itself, what Oracle shows of it says nothing of the table. Else a
      -- long statement of the run's session (or of its parallel servers), begun in this part.
      v_pct := NULL;
      v_left := NULL;
      v_table := NULL;
      v_weight := NULL;
      v_since := NULL;
      v_object := NULL;
      IF p.batch_no IS NOT NULL THEN
         v_table := table_of(p.batch_object);
         v_object := p.batch_object;
         v_since := p.batch_started;
         IF p.batch_blocks > 0 AND p.batch_done < p.batch_blocks THEN
            v_pct := FLOOR(100 * p.batch_done / p.batch_blocks);
            v_left := CASE WHEN p.batch_done > 0 AND p.batch_secs > 0
                           THEN GREATEST(0, ROUND(p.batch_secs * (p.batch_blocks - p.batch_done) / p.batch_done
                                                  - p.since_batch)) END;
            v_op := 'EPF batches';
         END IF;
      ELSE
         BEGIN
            SELECT pct, time_remaining, opname, target, start_time
              INTO v_pct, v_left, v_op, v_target, v_since
              FROM (SELECT ROUND(100 * l.sofar / l.totalwork) AS pct, l.time_remaining, l.opname, l.target, l.start_time
                      FROM v$session s
                      JOIN v$session_longops l
                        ON (l.sid = s.sid AND l.serial# = s.serial#) OR l.qcsid = s.sid
                     WHERE s.module = 'EPF E-' || LPAD(v_run, 6, '0')
                       AND l.totalwork > 0 AND l.sofar < l.totalwork
                       AND l.start_time >= p.phase_started - 1 / 86400
                     ORDER BY l.start_time DESC)
             WHERE ROWNUM = 1;
            v_table := REGEXP_SUBSTR(v_target, '[^.]+$');
         EXCEPTION
            WHEN NO_DATA_FOUND THEN
               NULL;
         END;
      END IF;
      IF v_table IS NOT NULL THEN
         SELECT MAX(NVL(num_rows, 0)) INTO v_weight FROM dba_tables WHERE owner = 'OPPAYMENTS' AND table_name = v_table;
         IF v_weight IS NULL THEN
            v_table := NULL;   -- not a table of OPPAYMENTS (a sort, an index)
            v_object := NULL;
         ELSIF v_seen.EXISTS(v_table) THEN
            v_weight := 0;     -- counted with the tables done already: another column of it, its hashes
         END IF;
      END IF;

      DBMS_OUTPUT.PUT_LINE('ANON_PROGRESS|' || p.phase || '|' || p.stage
                        || '|' || LEAST(v_done, NVL(p.items_total, v_done)) || '|' || p.items_total
                        || '|' || LEAST(v_wdone, NVL(p.weight_total, v_wdone)) || '|' || v_weight || '|' || p.weight_total
                        || '|' || ROUND((SYSDATE - NVL(v_since, NVL(v_last, p.phase_started))) * 86400)
                        || '|' || p.in_phase || '|' || REPLACE(NVL(v_object, LOWER(v_table)), '|', '/'));
      IF p.batch_no IS NOT NULL THEN
         -- The rows its batches changed so far, not logged yet. The hashes of a page are rows
         -- of CONFIG only: the other parts count the rows they change, not the hashes they
         -- refresh.
         DBMS_OUTPUT.PUT_LINE('ANON_BATCH|' || p.batch_no || '|' || p.batch_about || '|'
            || CASE WHEN p.batch_object LIKE '% hashes' AND p.phase <> 'CONFIG' THEN 0 ELSE p.batch_rows END);
      END IF;
      IF v_pct IS NOT NULL THEN
         DBMS_OUTPUT.PUT_LINE('ANON_LONGOP|' || v_pct || '|' || v_left || '|' || v_op);
      END IF;
   END LOOP;

   FOR r IN (SELECT status, stop_requested FROM anon_meta.epf_run WHERE run_id = v_run) LOOP
      DBMS_OUTPUT.PUT_LINE('ANON_RUNSTATE|' || r.status || '|' || r.stop_requested);
   END LOOP;

   IF UPPER('&3') = 'VERIFY' THEN
      FOR v IN (SELECT part, COUNT(*) AS checks FROM anon_meta.epf_verify_result WHERE run_id = v_run GROUP BY part) LOOP
         DBMS_OUTPUT.PUT_LINE('ANON_VERIFY|' || v.part || '|' || v.checks);
      END LOOP;
   END IF;
END;
/
