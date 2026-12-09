#!/bin/bash
# ============================================================================
# EPF test fixture: prints the SQL that builds a fictional OPPAYMENTS schema
# from config/inventory_epf.csv, for the regression container only.
# ============================================================================
# Every table of the inventory gets its listed columns, a numeric primary key
# and fictional rows shaped for each rule (codes OP translated, BICs, account
# numbers, references, key/value rows for every [only-if] key, ...).
# Stand-ins replace the application packages EPF calls (PAYMENT_UTILS and
# EPF_UTILS) and, on Oracle 21c and later, DBMS_OBFUSCATION_TOOLKIT.
# It needs the OP fixture and one completed OP run (it reads anon_meta.code_map).
#
# Never run it on a client database: it drops and recreates OPPAYMENTS.
#
# Usage, from the Anonymization folder:
#   bash tests/regression/epf/epf_fixture.sh [--pdb XEPDB1] | sqlplus -S -L / as sysdba
# ============================================================================
set -eu
pdb=
if [ "${1:-}" = "--pdb" ]; then pdb=$2; shift 2; fi
csv=${1:-config/inventory_epf.csv}
[ -r "$csv" ] || { echo "PROMPT Inventory not found: $csv"; echo "EXIT 1"; exit 1; }

cat <<EOF
SET DEFINE OFF
SET FEEDBACK OFF
SET SERVEROUTPUT ON SIZE UNLIMITED
WHENEVER SQLERROR EXIT SQL.SQLCODE
${pdb:+ALTER SESSION SET CONTAINER = $pdb;}
DECLARE
   v NUMBER;
BEGIN
   SELECT COUNT(*) INTO v FROM v\$database WHERE UPPER(name) NOT IN ('XE', 'XEPDB1', 'FREE', 'FREEPDB1', 'ORCLCDB', 'ORCLPDB1');
   IF v > 0 AND NVL(SYS_CONTEXT('USERENV', 'CON_NAME'), 'X') NOT IN ('XEPDB1', 'FREEPDB1', 'ORCLPDB1') THEN
      RAISE_APPLICATION_ERROR(-20000, 'The EPF fixture runs only in a test container.');
   END IF;
   FOR u IN (SELECT username FROM dba_users WHERE username IN ('OPPAYMENTS', 'EPF_FIXTURE')) LOOP
      EXECUTE IMMEDIATE 'DROP USER ' || u.username || ' CASCADE';
   END LOOP;
   -- The EPF runs of an earlier fixture: their parts would count as done on this one.
   FOR t IN (SELECT table_name FROM dba_tables
              WHERE owner = 'ANON_META'
                AND table_name IN ('EPF_RUN', 'EPF_STEP_LOG', 'EPF_CHECK', 'EPF_PROGRESS', 'EPF_ITEM',
                                   'EPF_TRIGGER_STATE', 'EPF_VERIFY_RESULT', 'EPF_SYNTHETIC_MAP',
                                   'EPF_SYNTHETIC_STATE', 'EPF_CODE_LOOKUP', 'EPF_CODE_OWN', 'EPF_BATCH',
                                   'EPF_VERIFY_FIX', 'EPF_PART_ROWS')) LOOP
      EXECUTE IMMEDIATE 'DELETE FROM anon_meta.' || t.table_name;
   END LOOP;
   COMMIT;
   EXECUTE IMMEDIATE 'CREATE USER oppayments NO AUTHENTICATION DEFAULT TABLESPACE users QUOTA UNLIMITED ON users';
   EXECUTE IMMEDIATE 'CREATE USER epf_fixture NO AUTHENTICATION DEFAULT TABLESPACE users QUOTA UNLIMITED ON users';
   EXECUTE IMMEDIATE 'GRANT EXECUTE ON sys.dbms_crypto TO oppayments';
   EXECUTE IMMEDIATE 'CREATE TABLE epf_fixture.inv (seq NUMBER, tab VARCHAR2(128), col VARCHAR2(128),'
      || ' rule VARCHAR2(30), cat VARCHAR2(30), opts VARCHAR2(2000))';
END;
/
EOF

# One row per inventory line; only the [bracket] options of the notes are kept.
tr -d '\r' < "$csv" | awk -F, '
   /^[[:space:]]*#/ || /^[[:space:]]*$/ { next }
   tolower($1) == "table_name" { next }
   {
      s = $0
      for (i = 1; i <= 5; i++) { k = index(s, ","); if (k == 0) { s = ""; break }; s = substr(s, k + 1) }
      o = ""
      while (match(s, /\[[^]]*\]/)) { o = o substr(s, RSTART, RLENGTH); s = substr(s, RSTART + RLENGTH) }
      gsub(/'\''/, "'\'''\''", o)
      seq++
      printf "INSERT INTO epf_fixture.inv VALUES (%d, '\''%s'\'', '\''%s'\'', '\''%s'\'', '\''%s'\'', '\''%s'\'');\n",
             seq, tolower($1), tolower($2), toupper($3), toupper($4), o
   }'
echo "COMMIT;"
echo "@tests/regression/epf/epf_fixture_build.sql"
echo "EXIT"
