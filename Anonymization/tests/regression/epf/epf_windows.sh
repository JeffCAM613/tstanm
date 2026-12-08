#!/bin/bash
# ============================================================================
# EPF: the Windows wrapper end to end, against the Linux one
# ============================================================================
# Runs epf\run_epf_anonymization.bat on this host and
# epf/run_epf_anonymization.sh in the regression container, on the same data,
# and compares their screens once what differs by nature is set aside (paths,
# run numbers, times). sqlplus.exe on this host is a stand-in that runs
# sqlplus in the container (tests/regression/windows/Relay.cs); Ctrl+C is
# typed into a console of the wrapper's own (tests/regression/windows/Keys.cs).
#
#   dry      a dry run (exit 0), then --cleanup (exit 0)
#   run      a run (exit 0, PASS)
#   noindex  the name of the run's index taken (exit 1, FAILED, nothing changed)
#   kill     the worker session killed in the first part (exit 1, FAILED)
#   stop     Ctrl+C in the first part (exit 5, STOPPED; on Linux kill -INT, as
#            its help says), then the same command again (exit 0, PASS)
#
# Each system starts each scenario from a fresh OPPAYMENTS fixture; kill and
# stop slow the payment hash stand-in down (epf_slow.sql). The answers are
# piped (stop on Windows: typed), the SYS password is the container's, read
# in it, and never printed. Needs Git Bash and Docker Desktop on Windows, the
# container of epf_container.sh with the OP fixture and one completed OP run,
# and the .NET Framework 4 compiler (csc.exe). From the Anonymization
# folder:
#
#   bash tests/regression/epf/epf_windows.sh [work folder] [scenario...]
#
# Prints a line per run compared: both exit codes, and "same" or the first
# differences. The screens stay in <work folder>/out. Exit code: the number
# of runs that failed.
# ============================================================================
set -u
V4=$(cd "$(dirname "$0")/../../.." && pwd)
# A PATH entry cannot hold the colon of C:, so the folder is made /c/... first.
WORK=$(cygpath -u "${1:-${TMPDIR:-/tmp}/epf_windows}")
[ $# -gt 0 ] && shift
SCENARIOS=${*:-dry run noindex kill stop}
source "$V4/tests/regression/epf/epf_container.sh" "$WORK/ct" > /dev/null
CSC=${CSC:-/c/Windows/Microsoft.NET/Framework64/v4.0.30319/csc.exe}
DB=localhost:1521/XEPDB1
FAILED=0
STARTED=$(date +%s)

# The helpers, and the tree the Windows wrapper runs from (no ini: it asks).
mkdir -p "$WORK/relay" "$WORK/keys" "$WORK/out"
"$CSC" /nologo /optimize /target:exe "/out:$(cygpath -w "$WORK/relay/sqlplus.exe")" \
       "$(cygpath -w "$V4/tests/regression/windows/Relay.cs")" || exit 1
"$CSC" /nologo /optimize /target:winexe "/out:$(cygpath -w "$WORK/keys/keys.exe")" \
       "$(cygpath -w "$V4/tests/regression/windows/Keys.cs")" || exit 1
rm -rf "$WORK/tree"
mkdir -p "$WORK/tree"
(cd "$V4" && tar cf - --exclude=epf/logs --exclude=config/anonymization_epf.ini --exclude=config/anonymization.ini epf config) \
    | (cd "$WORK/tree" && tar xf -)
ct_sync y

fresh() { ct_fixture > /dev/null; }
slow() { ct_script tests/regression/epf/epf_slow.sql "$1" | grep -q "^FIXTURE|SLOW|$1|VALID" || echo "  the stand-in could not be made $1"; }

# win NAME OPTIONS ANSWER...: the Windows wrapper, started from the tree's
# root, its questions answered on its input (PASSWORD: the SYS password).
win() {
  local name=$1 options=$2
  shift 2
  ( cd "$WORK/tree" || exit 1
    unset MSYS_NO_PATHCONV
    export PATH="$WORK/relay:$PATH" ANON_RELAY_ROOT="$(cygpath -w "$WORK/tree")"
    for a in "$@"; do
      if [ "$a" = PASSWORD ]; then docker exec "$CT" printenv ORACLE_PASSWORD; else printf '%s\n' "$a"; fi
    done | cmd.exe //c "epf\\run_epf_anonymization.bat $options" > "$WORK/out/$name.win.txt" 2>&1
    echo $? > "$WORK/out/$name.win.rc" )
}

# lin NAME OPTIONS [ENV] ANSWER...: the Linux wrapper in the container, with
# no ini, its questions answered on its input (ENV: the SYS password in
# ANON_SYS_PASSWORD rather than asked).
lin() {
  local name=$1 options=$2 env=0
  shift 2
  [ "${1:-}" = ENV ] && { env=1; shift; }
  docker exec -i -w /tmp/v4 "$CT" bash -c '
    env=$1 options=$2
    shift 2
    mv -f config/anonymization_epf.ini /tmp/ct_epf.ini 2> /dev/null
    [ "$env" = 1 ] && export ANON_SYS_PASSWORD=$ORACLE_PASSWORD
    for a in "$@"; do
      if [ "$a" = PASSWORD ]; then printf "%s\n" "$ORACLE_PASSWORD"; else printf "%s\n" "$a"; fi
    done | bash epf/run_epf_anonymization.sh $options
    rc=$?
    mv -f /tmp/ct_epf.ini config/anonymization_epf.ini 2> /dev/null
    exit $rc' ct "$env" "$options" "$@" > "$WORK/out/$name.lin.txt" 2>&1
  echo $? > "$WORK/out/$name.lin.rc"
}

# The worker session of the run once it works on the first part (A3):
# "sid,serial#", or nothing after two minutes.
worker() {
  local i target
  for i in $(seq 1 240); do
    target=$(ct_sys "SELECT sid || ',' || serial# FROM v\$session WHERE module LIKE 'EPF E-%' AND action LIKE 'A3%';" \
             | grep -E '^[0-9]+,[0-9]+$' | head -1)
    [ -n "$target" ] && { echo "$target"; return 0; }
    sleep 0.5
  done
  return 1
}

kill_worker() {
  local target
  target=$(worker) || { echo '  no worker found on the first part'; return 1; }
  sleep 3
  ct_sys "ALTER SYSTEM KILL SESSION '$target' IMMEDIATE;" > /dev/null
}

# SIGINT to the Linux wrapper, as its help says (kill -INT <pid> from another
# terminal): the launcher has become bash epf/lib/epf.sh; its subshells have
# the same command line, the wrapper is the one whose parent is not one.
interrupt() {
  docker exec -i "$CT" bash -s <<'EOF'
is_epf() { case "$(tr '\0' ' ' < "/proc/$1/cmdline" 2> /dev/null)" in *'/epf/lib/epf.sh'*) return 0 ;; esac; return 1; }
for p in /proc/[0-9]*; do
  p=${p#/proc/}
  is_epf "$p" || continue
  is_epf "$(awk '/^PPid:/ { print $2 }' "/proc/$p/status" 2> /dev/null)" || kill -INT "$p"
done
EOF
}

# The Windows run of "stop": its answers typed in a console of its own, the
# SYS password in ANON_SYS_PASSWORD, Ctrl+C four seconds into the first part.
win_stop() {
  local name=$1 out steps
  out=$(cygpath -w "$WORK/out/$name.win.txt")
  steps=$WORK/out/$name.steps
  { printf 'out %s\n' "$out"
    printf 'run cmd.exe /d /s /c ""epf\\run_epf_anonymization.bat" > "%s" 2>&1"\n' "$out"
    printf '%s\n' 'wait > Database (its alias in tnsnames.ora, or host:port/service):' "type $DB" \
                  'wait > Anonymize the bank details of the payments? [Y/n]:' 'type y' \
                  'wait > Type YES to start:' 'type YES' 'wait 3 of 4  Anonymizing' 'sleep 4000' 'ctrlc'
  } > "$steps"
  ( cd "$WORK/tree" || exit 1
    unset MSYS_NO_PATHCONV
    export PATH="$WORK/relay:$PATH" ANON_RELAY_ROOT="$(cygpath -w "$WORK/tree")"
    ANON_SYS_PASSWORD=$(docker exec "$CT" printenv ORACLE_PASSWORD) "$WORK/keys/keys.exe" "$(cygpath -w "$steps")"
    echo $? > "$WORK/out/$name.win.rc" )
}

# A screen with what differs by nature set aside: the sqlplus line, path
# separators, the launcher, run numbers and folders, times, the answers a
# console echoes, and the note only a console shows (Ctrl+C read as a key).
norm() {
  tr -d '\r' < "$1" | sed -E \
    -e '/^   sqlplus  /d' \
    -e '/Ctrl\+C stops safely/d' \
    -e 's#\\#/#g' \
    -e 's#run_epf_anonymization\.(sh|bat)#LAUNCHER#g' \
    -e 's#[0-9]{4}-[0-9]{2}-[0-9]{2}_[0-9]{6}_E-[0-9]{6}#FOLDER#g' \
    -e 's#E-[0-9]{6}#E-N#g' \
    -e 's#\b[0-9]+:[0-9]{2}\b#T#g' \
    -e 's#^( > .*: ).*$#\1#' \
    -e 's#[[:space:]]+$##'
}

# compare NAME EXIT: both runs ended with EXIT and show the same screen.
compare() {
  local name=$1 expected=$2 w l
  w=$(cat "$WORK/out/$name.win.rc" 2> /dev/null || echo '?')
  l=$(cat "$WORK/out/$name.lin.rc" 2> /dev/null || echo '?')
  if [ "$w" != "$expected" ] || [ "$l" != "$expected" ]; then
    printf '  %-8s FAIL  exit codes: windows %s, linux %s (expected %s)\n' "$name" "$w" "$l" "$expected"
    FAILED=$((FAILED + 1))
  elif diff <(norm "$WORK/out/$name.lin.txt") <(norm "$WORK/out/$name.win.txt") > "$WORK/out/$name.diff"; then
    printf '  %-8s ok    exit %s on both, the same screen (%s lines)\n' "$name" "$w" "$(norm "$WORK/out/$name.win.txt" | wc -l)"
  else
    printf '  %-8s FAIL  exit %s on both, different screens (< linux, > windows):\n' "$name" "$w"
    head -20 "$WORK/out/$name.diff" | sed 's/^/          /'
    FAILED=$((FAILED + 1))
  fi
}

for s in $SCENARIOS; do
  case $s in
    dry)
      fresh
      win dry /dryrun "$DB" PASSWORD y
      win cleanup /cleanup "$DB" PASSWORD
      lin dry --dryrun "$DB" PASSWORD y
      lin cleanup --cleanup "$DB" PASSWORD
      compare dry 0
      compare cleanup 0 ;;
    run)
      fresh
      win run '' "$DB" PASSWORD y YES
      fresh
      lin run '' "$DB" PASSWORD y YES
      compare run 0 ;;
    noindex)
      fresh
      ct_sys 'CREATE INDEX oppayments.epf_anon_payment_bulk ON oppayments.payment (entity_code);'
      win noindex '' "$DB" PASSWORD y YES
      lin noindex '' "$DB" PASSWORD y YES
      ct_sys 'DROP INDEX oppayments.epf_anon_payment_bulk;'
      compare noindex 1 ;;
    kill)
      fresh
      slow ON
      win kill '' "$DB" PASSWORD y YES &
      kill_worker
      wait
      fresh
      slow ON
      lin kill '' "$DB" PASSWORD y YES &
      kill_worker
      wait
      compare kill 1 ;;
    stop)
      fresh
      slow ON
      win_stop stop
      slow OFF
      win resume '' "$DB" PASSWORD y YES
      fresh
      slow ON
      lin stop '' ENV "$DB" y YES &
      worker > /dev/null && sleep 4 && interrupt
      wait
      slow OFF
      lin resume '' "$DB" PASSWORD y YES
      compare stop 5
      compare resume 0 ;;
    *)
      echo "  unknown scenario: $s"
      FAILED=$((FAILED + 1)) ;;
  esac
done

# The password is never on a screen (the files that hold it are named, never
# their lines).
leaked=$(grep -l -F -f <(docker exec "$CT" printenv ORACLE_PASSWORD) "$WORK"/out/*.txt 2> /dev/null)
if [ -n "$leaked" ]; then
  echo "  FAIL  the SYS password is in: $leaked"
  FAILED=$((FAILED + 1))
fi
echo "  $FAILED failed, in $(( $(date +%s) - STARTED )) s"
exit $FAILED
