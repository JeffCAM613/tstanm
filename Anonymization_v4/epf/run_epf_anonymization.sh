#!/bin/sh
# ===========================================================================
# EPF Anonymization - Launcher
# ===========================================================================
# Purpose : Starts the run (lib/epf.sh) in bash with the given options, and
#           returns its exit code. The EPF counterpart of
#           op/run_op_anonymization.sh: run it after OP, on the same database.
# Usage   : run_epf_anonymization.sh [--dryrun] [--auto] [--force] [--verbose]
#           [--no-open] [--no-color] [--sid <SID>] [--bank y|n] [--no-tune],
#           or --cleanup [--auto] [--sid <SID>], or --inventory <file>, or --help
# Exit    : 0 PASS (a dry run: completed), 1 failed or not started,
#           2 FAIL, 3 REVIEW REQUIRED, 4 INCOMPLETE, 5 stopped with Ctrl+C.
# ===========================================================================
script=$(readlink -f "$0" 2> /dev/null) || script=$0
here=$(cd "$(dirname "$script")" && pwd) || exit 1
bash=$(command -v bash) || {
    echo ' EPF Anonymization needs bash 4.2 or later, and there is no bash in PATH.' >&2
    exit 1
}
exec "$bash" "$here/lib/epf.sh" "$@"
