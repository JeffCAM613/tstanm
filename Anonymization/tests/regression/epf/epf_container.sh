#!/usr/bin/env bash
# ============================================================================
# EPF test helpers for the regression container: Docker, Oracle XE 21c, PDB
# XEPDB1, container anonv4-xe (CT=<name> for another). From Git Bash:
#
#   source tests/regression/epf/epf_container.sh [output folder]
#
# The container must hold the OP fixture with one completed OP run (the EPF
# fixture reads anon_meta.code_map). The helpers log in / as sysdba inside
# the container. The wrapper (ct_run) logs in as SYS with the password the
# container holds (its ORACLE_PASSWORD), read inside the container: no
# password is printed or put on a command line of this host.
#
#   ct_sync [y|n]      the tree (op, config, tests, epf) into /tmp/v4, with the
#                      EPF ini (localhost:1521/XEPDB1, tablespaces left to the
#                      tool); n: MASK_TRANSACTION_BANK_DETAILS=n (INCOMPLETE)
#   ct_epf             only the epf folder again (keeps the ini)
#   ct_sys "SQL"       SQL as SYSDBA in XEPDB1, one statement per line (or stdin)
#   ct_script F ARGS   a script of the tree (path from Anonymization_v4)
#   ct_fixture         drops and rebuilds OPPAYMENTS from config/inventory_epf.csv
#   ct_install         installs the EPF tables, engine and parts by hand (a
#                      compile check; the wrapper installs them itself)
#   ct_run NAME ARGS   the wrapper with its options (the SYS password in its
#                      environment): the screen in OUT/NAME.txt,
#                      its exit code printed
#   ct_ask NAME ARGS   the same with no ini, its questions answered on its input
#   ct_folder NAME     the newest run folder, copied to OUT/NAME/
#   ct_corrupt         damages the anonymized fixture on purpose: the negative
#                      test of epf/verify/verify_epf_coverage.sql (epf_corrupt.sql)
# ============================================================================
export MSYS_NO_PATHCONV=1
CT=${CT:-anonv4-xe}
V4=$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)
CT_OUT=${1:-${TMPDIR:-/tmp}/epf_container}
mkdir -p "$CT_OUT"

ct_sync() {
  docker exec "$CT" bash -c 'rm -rf /tmp/v4 && mkdir -p /tmp/v4' > /dev/null
  (cd "$V4" && tar cf - op config tests epf) | docker exec -i "$CT" bash -c 'cd /tmp/v4 && tar xf -'
  printf 'ORACLE_SID=localhost:1521/XEPDB1\nSYS_PASSWORD=\nTABLESPACE_DATA=\nTABLESPACE_INDEX=\nMASK_TRANSACTION_BANK_DETAILS=%s\n' "${1:-y}" \
    | docker exec -i "$CT" bash -c 'cat > /tmp/v4/config/anonymization_epf.ini'
}

ct_epf() {
  docker exec "$CT" bash -c 'rm -rf /tmp/v4/epf' > /dev/null
  (cd "$V4" && tar cf - epf) | docker exec -i "$CT" bash -c 'cd /tmp/v4 && tar xf -'
}

ct_sys() {
  { printf 'SET PAGESIZE 0 FEEDBACK OFF HEADING OFF LINESIZE 32767 TRIMOUT ON TAB OFF VERIFY OFF\nALTER SESSION SET CONTAINER=XEPDB1;\n'
    if [ $# -gt 0 ]; then printf '%s\n' "$1"; else cat; fi
    printf 'EXIT\n'; } | docker exec -i -w /tmp/v4 "$CT" sqlplus -S -L / as sysdba
}

ct_script() {
  local f=$1; shift
  printf 'ALTER SESSION SET CONTAINER=XEPDB1;\n@%s %s\nEXIT\n' "$f" "$*" | docker exec -i -w /tmp/v4 "$CT" sqlplus -S -L / as sysdba
}

ct_fixture() {
  docker exec -w /tmp/v4 "$CT" bash -c 'bash tests/regression/epf/epf_fixture.sh --pdb XEPDB1 > /tmp/fx.sql; sqlplus -S -L / as sysdba @/tmp/fx.sql' \
    > "$CT_OUT/fixture.log" 2>&1
  grep -E 'FIXTURE|ORA-|SP2-' "$CT_OUT/fixture.log" | head
}

ct_install() {
  local line name
  for line in "10 epf/sql/10_create_metadata_schema.sql ANON_META OPPAYMENTS USERS USERS" \
              "20 epf/sql/20_load_a3_inventory.sql ANON_META" \
              "30 epf/sql/30_install_engine.sql ANON_META OPPAYMENTS" \
              "40 epf/sql/40_install_a3_synthetic.sql ANON_META OPPAYMENTS" \
              "50 epf/sql/50_install_e2b_codes.sql ANON_META OPPAYMENTS" \
              "55 epf/sql/55_install_e2b_bic.sql ANON_META OPPAYMENTS" \
              "60 epf/sql/60_install_e2c_refs.sql ANON_META OPPAYMENTS OP" \
              "62 epf/sql/62_install_e2c_keyvalue.sql ANON_META OPPAYMENTS" \
              "63 epf/sql/63_install_e2d_nullout.sql ANON_META OPPAYMENTS" \
              "64 epf/sql/64_install_e2d_labels.sql ANON_META OPPAYMENTS" \
              "65 epf/sql/65_install_e2d_text.sql ANON_META OPPAYMENTS" \
              "66 epf/sql/66_install_e2e.sql ANON_META OPPAYMENTS"; do
    set -- $line; name=$1; shift
    ct_script "$@" > "$CT_OUT/install_$name.log" 2>&1
    if grep -qE 'ORA-|PLS-|SP2-|Warning: ' "$CT_OUT/install_$name.log"; then
      echo "install $name: FAIL"
      grep -E 'ORA-|PLS-|SP2-|LINE/COL|^[0-9]+/[0-9]+' "$CT_OUT/install_$name.log" | head -12
      return 1
    fi
    echo "install $name: ok"
  done
}

ct_run() {
  local name=$1; shift
  docker exec -w /tmp/v4 "$CT" bash -c 'ANON_SYS_PASSWORD=$ORACLE_PASSWORD exec bash epf/run_epf_anonymization.sh "$@"' ct "$@" \
    > "$CT_OUT/$name.txt" 2>&1
  echo "exit $?"
}

# The wrapper as the user runs it, with no ini: its questions answered on its
# input, in order - the database, the SYS password (the container's, never
# printed), y for the bank details, YES to start. The ini is put back after.
ct_ask() {
  local name=$1; shift
  docker exec -w /tmp/v4 "$CT" bash -c 'mv -f config/anonymization_epf.ini /tmp/ct_epf.ini 2> /dev/null
    printf "%s\n" localhost:1521/XEPDB1 "$ORACLE_PASSWORD" y YES | bash epf/run_epf_anonymization.sh "$@"; rc=$?
    mv -f /tmp/ct_epf.ini config/anonymization_epf.ini 2> /dev/null; exit $rc' ct "$@" > "$CT_OUT/$name.txt" 2>&1
  echo "exit $?"
}

ct_folder() {
  local name=$1 f
  f=$(docker exec "$CT" bash -c 'ls -1d /tmp/v4/epf/logs/*/ 2> /dev/null | tail -1')
  mkdir -p "$CT_OUT/$name"
  docker exec "$CT" bash -c "cd '$f' && tar cf - ." | (cd "$CT_OUT/$name" && tar xf -)
  echo "$f"
}

ct_corrupt() { ct_script tests/regression/epf/epf_corrupt.sql; }
