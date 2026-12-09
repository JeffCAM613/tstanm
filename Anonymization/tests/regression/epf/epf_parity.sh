#!/bin/bash
# ============================================================================
# EPF: the Windows screen against the Linux one, on one run folder
# ============================================================================
# The end of the run and report.html, as epf/lib/epf_screen.ps1 and
# epf_html.ps1 write them on Windows and as epf_end.awk and epf_html.awk
# write them on Linux, from the same files: they must be the same, line for
# line and byte for byte, once the Linux paths are written as Windows writes
# them. Run from Git Bash on Windows (powershell.exe), on a run folder taken
# out of the container (ct_folder in epf_container.sh):
#
#   bash tests/regression/epf/epf_parity.sh <run folder> <work folder> \
#        [STATUS VERDICT COLOR [ERROR...]]
#
# STATUS, VERDICT and COLOR are what the run ended with (default: those of
# its manifest.txt and Green); each ERROR is an error line of the screen.
# Prints "end: same" or "end: different" and "html: same" or
# "html: different", with the first difference.
# ============================================================================

V4=$(cd "$(dirname "$0")/../../.." && pwd)
src=$1 work=$2
shift 2
man=$src/manifest.txt
status=${1:-$(sed -n 's/^status=//p' "$man")}
verdict=${2:-$(sed -n 's/^verdict=//p' "$man")}
color=${3:-Green}
shift 3 2> /dev/null || shift $#
rm -rf "$work"
mkdir -p "$work/awk" "$work/ps"
cp "$src"/*.txt "$work/awk/"
cp "$src"/*.txt "$work/ps/"

# The Linux texts written as on Windows: the paths the awk programs keep.
winpaths() { sed 's#config/inventory_epf\.csv#config\\inventory_epf.csv#g; s#config/inventory_epf_custom\.csv#config\\inventory_epf_custom.csv#g; s#epf/sql/run/recover\.sql#epf\\sql\\run\\recover.sql#g'; }

# The first difference of two files, with what is around it.
show_diff() {
    local n
    n=$(cmp "$1" "$2" 2> /dev/null | awk '{ print $5 }' | tr -d ,)
    n=${n:-1}
    printf '  linux:   %s\n' "$(head -c $((n + 120)) "$1" | tail -c 240 | tr '\n\t' '|>')"
    printf '  windows: %s\n' "$(head -c $((n + 120)) "$2" | tail -c 240 | tr '\n\t' '|>')"
}

# The end of the run.
dry=0
grep -q '^mode=DRYRUN' "$man" && dry=1
{
    printf '%s\n' "STATUS|$status" "DRY|$dry" 'TNS|EPFDB' 'LAUNCHER|run_epf_anonymization.bat' 'WIDTH|100' "VERDICT|$verdict" \
                  "COLOR|$color" 'OPTION|/' 'CONFIG|config\anonymization_epf.ini' \
                  'VERIFY_CMD|sqlplus sys@EPFDB as sysdba @epf\verify\verify_epf_coverage.sql 7'
    sed -n 's/^step\.\([A-Z]*\)=\([^|]*\)|\(.*\)$/DURATION|\1|\2|\3/p' "$man"
    for e in "$@"; do printf 'ERROR|%s\n' "$e"; done
    sed -n 's/^ANON_R_CHECK|/ANON_CHECK|/p' "$src/results.txt"
} > "$work/end_state.txt"
LC_ALL=C ANON_RESULTS="$work/awk/results.txt" ANON_STATE="$work/end_state.txt" \
    awk -f "$V4/epf/lib/epf_results.awk" -f "$V4/epf/lib/epf_end.awk" | winpaths > "$work/end_linux.txt"
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "$(cygpath -w "$V4/tests/regression/epf/epf_end_screen.ps1")" \
    "$(cygpath -w "$work/ps/results.txt")" "$(cygpath -w "$work/end_state.txt")" | tr -d '\r' > "$work/end_windows.txt"
if [ -s "$work/end_linux.txt" ] && cmp -s "$work/end_linux.txt" "$work/end_windows.txt"; then
    echo "end: same ($(wc -l < "$work/end_linux.txt") lines)"
else
    echo 'end: different'
    show_diff "$work/end_linux.txt" "$work/end_windows.txt"
fi

# report.html.
( cd "$V4/epf/lib" && LC_ALL=C ANON_FOLDER="$work/awk" ANON_HTML_LAUNCHER='epf\run_epf_anonymization.bat' ANON_HTML_OPTION='/' \
      ANON_HTML_CONFIG='config\anonymization_epf.ini' awk -f epf_results.awk -f epf_html.awk )
lib=$(cygpath -w "$V4/epf/lib")
powershell.exe -NoProfile -ExecutionPolicy Bypass -Command "Set-StrictMode -Version 2.0; \$ErrorActionPreference = 'Stop'; . '$lib\\epf_screen.ps1'; . '$lib\\epf_html.ps1'; \$null = Write-HtmlReport '$(cygpath -w "$work/ps")'"
winpaths < "$work/awk/report.html" | tr -d '\r' > "$work/html_linux.html"
tr -d '\r' < "$work/ps/report.html" > "$work/html_windows.html"
if [ -s "$work/html_linux.html" ] && cmp -s "$work/html_linux.html" "$work/html_windows.html"; then
    echo "html: same ($(wc -c < "$work/html_linux.html") bytes)"
else
    echo 'html: different'
    show_diff "$work/html_linux.html" "$work/html_windows.html"
fi
