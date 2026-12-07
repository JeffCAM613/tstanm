set heading on feedback off pagesize 100 linesize 220
column phase format a12
column object_name format a32
column status format a12
column message format a60
select run_id, status from anon_meta.epf_run where run_id = (select max(run_id) from anon_meta.epf_run);
select phase, object_name, status, rows_affected, substr(message,1,60) message from anon_meta.epf_step_log where run_id = (select max(run_id) from anon_meta.epf_run) order by step_id;
exit
