# Mechanism-neutral shell helpers for this image's entrypoints.
#
# This replaces repmgr-common.sh (#290). That file bundled the PG_BINDIR derivation --
# needed by everything -- with repmgr topology/timeline helpers (tl_to_int,
# remote_node_timeline_int, local_node_timeline_int) whose only callers were the repmgr
# code paths deleted with the mechanism. What survives is the part that was never
# repmgr-specific.
#
# Sourced, not executed. PG_MAJOR comes from the image ENV (Dockerfile ARG PG_MAJOR);
# the fallback keeps an older env-less image working.

PG_MAJOR="${PG_MAJOR:-18}"

# Debian installs the server binaries per major under /usr/lib/postgresql/<major>/bin, and
# pg_ctl / pg_controldata / initdb / pg_basebackup are NOT on the default PATH (unlike the
# pg_wrapper-provided psql), so every caller needs this on PATH (#269).
PG_BINDIR="/usr/lib/postgresql/${PG_MAJOR}/bin"

# Refuse to run when PG_MAJOR names a major this image does not bundle. The chart passes
# PG_MAJOR from the image's majorVersion value, so this is where a values file asking for 17
# against a PG18 image (or vice versa) stops -- with both majors named. Without it the PATH
# export in each entrypoint would silently point nowhere and the failure would surface as
# `initdb: command not found` or, worse, a clone loop. Called by the entrypoints rather than
# at source time so the shell unit tests can source this file anywhere.
require_pg_bindir() {
    [ -x "${PG_BINDIR}/postgres" ] && return 0
    local installed
    installed=$(ls -1d /usr/lib/postgresql/*/ 2>/dev/null | sed 's#.*/postgresql/##; s#/$##' | paste -sd, -)
    echo "FATAL: PG_MAJOR=${PG_MAJOR} but ${PG_BINDIR}/postgres is missing; this image bundles PostgreSQL ${installed:-none}." >&2
    echo "       The image tag decides the major: set the chart's image majorVersion (and postgresql.majorVersion) to ${installed:-the bundled major}, or point the image tag at one built for ${PG_MAJOR} (e.g. a -pg${PG_MAJOR} tag)." >&2
    return 1
}

# Prints the --sync-method flag for a flush of the data directory <pgdata> on a kernel whose
# release is <kernel-release> (`uname -r`) by PostgreSQL <pg-major>: `--sync-method=syncfs`
# when it is accepted and one syncfs(2) is as durable as an fsync per file there (#401),
# nothing (PostgreSQL's fsync default) otherwise. Mirrors the agent's syncMethodArgs
# (#402 review):
#   - --sync-method exists from PostgreSQL 17; a 16 initdb rejects it.
#   - Linux before 5.8 does not report writeback errors through syncfs(2), so a failed write
#     would let the tool exit 0 over a torn directory.
#   - syncfs reaches pg_wal only through a symlink; a separate filesystem mounted directly at
#     <pgdata>/pg_wal would be skipped.
#   - syncfs(2) flushes nothing on FUSE without FUSE_SYNCFS, so the data directory's
#     filesystem must be ext2/3/4, xfs, btrfs or tmpfs, or overlay on Linux 5.15+ (statfs f_type).
# Anything unparseable selects fsync: slower, never less durable. A stat that fails is
# reported on stderr, not swallowed.
sync_method_flag() {
    local pgdata="$1" release="$2" pgmajor="$3" major minor rest dev_data dev_wal fsdir fstype
    case "$pgmajor" in ''|*[!0-9]*) echo "sync_method_flag: PostgreSQL major '${pgmajor}' unparseable; keeping per-file fsync" >&2; return 0 ;; esac
    [ "$pgmajor" -ge 17 ] || { echo "sync_method_flag: PostgreSQL ${pgmajor} has no --sync-method; keeping per-file fsync" >&2; return 0; }
    major="${release%%.*}"
    rest="${release#*.}"
    [ "$rest" != "$release" ] || { echo "sync_method_flag: kernel release '${release}' unparseable; keeping per-file fsync" >&2; return 0; }
    minor="${rest%%[!0-9]*}"
    case "$major" in ''|*[!0-9]*) echo "sync_method_flag: kernel release '${release}' unparseable; keeping per-file fsync" >&2; return 0 ;; esac
    [ -n "$minor" ] || { echo "sync_method_flag: kernel release '${release}' unparseable; keeping per-file fsync" >&2; return 0; }
    if [ "$major" -lt 5 ] || { [ "$major" -eq 5 ] && [ "$minor" -lt 8 ]; }; then
        echo "sync_method_flag: kernel ${release} predates 5.8 (syncfs does not report write errors); keeping per-file fsync" >&2
        return 0
    fi
    fsdir="$pgdata"
    [ -e "$fsdir" ] || fsdir="$(dirname "$pgdata")"
    if ! fstype="$(stat -f -c %t "$fsdir")" || [ -z "$fstype" ]; then
        echo "sync_method_flag: cannot read the filesystem type of ${fsdir}; keeping per-file fsync" >&2
        return 0
    fi
    case "$fstype" in
        ef53|58465342|9123683e|1021994) ;;
        794c7630)
            # overlay hands its upper filesystem's writeback errors back to syncfs only from 5.15.
            if [ "$major" -lt 5 ] || { [ "$major" -eq 5 ] && [ "$minor" -lt 15 ]; }; then
                echo "sync_method_flag: overlay on kernel ${release} (before 5.15) does not report syncfs write errors; keeping per-file fsync" >&2
                return 0
            fi
            ;;
        *) echo "sync_method_flag: filesystem type 0x${fstype} of ${fsdir} is not on the syncfs allow-list; keeping per-file fsync" >&2; return 0 ;;
    esac
    if [ -d "$pgdata/pg_wal" ] && [ ! -L "$pgdata/pg_wal" ]; then
        # A stat that fails prints nothing; two empty results would compare equal and pass a
        # separate pg_wal mount as same-device, so an unreadable device selects fsync.
        dev_data="$(stat -c %d "$pgdata")"
        dev_wal="$(stat -c %d "$pgdata/pg_wal")"
        if [ -z "$dev_data" ] || [ -z "$dev_wal" ]; then
            echo "sync_method_flag: cannot read the device of ${pgdata} or its pg_wal; keeping per-file fsync" >&2
            return 0
        fi
        [ "$dev_data" = "$dev_wal" ] || { echo "sync_method_flag: ${pgdata}/pg_wal is a separate mount syncfs would skip; keeping per-file fsync" >&2; return 0; }
    fi
    echo "--sync-method=syncfs"
}
