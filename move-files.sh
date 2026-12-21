#!/usr/bin/env bash
#
# move-data.sh: move a package directory between areas of /var/data and set
# its ownership and permissions in one consistent step.
#
#   Sources:      /var/data/curation/<pkg>  or  /var/data/apps/<...>
#   Destinations: any directory under one of ALLOWED_DEST_ROOTS below
#
# After the move everything is owned by <user>:<group> (group defaults to
# datateam), ACLs are removed, directories are set to DIR_MODE and files to
# FILE_MODE, and setuid/setgid/sticky bits are cleared. The script then
# verifies nothing is left world-writable.
#
# Refuses to run if the destination already exists, so it never overwrites or
# merges into existing data.
#
# Usage:
#   sudo move-data.sh [-n] [-g GROUP] -u USER SOURCE DEST
#
#   -u USER   owner to assign (e.g. adc-data, knb-data)       [required]
#   -g GROUP  group to assign                                  [default: datateam]
#   -n        dry run: run all checks, print what would happen, change nothing
#   -h        show this help
#
# Examples:
#   sudo move-data.sh -u adc-data /var/data/curation/pkg123 /var/data/10.18739/A2XXXXX
#   sudo move-data.sh -n -u adc-data /var/data/apps/ogdc/seal-tags /var/data/10.18739/A2YYYYY

set -euo pipefail

# ---------------------------------------------------------------------------
# Configuration: edit these to match the server.
# ---------------------------------------------------------------------------
DATA_ROOT="/mnt/ceph/data"
ALLOWED_SRC_ROOTS=("$DATA_ROOT/curation" "$DATA_ROOT/apps")
ALLOWED_DEST_ROOTS=("$DATA_ROOT/10.18739" "$DATA_ROOT/10.5063" "$DATA_ROOT/curation" "$DATA_ROOT/tiles")
DEFAULT_GROUP="datateam"
DIR_MODE="u=rwx,g=rx,o=rx"   # 755: drwxr-xr-x
FILE_MODE="u=rw,g=r,o=r"     # 644: -rw-r--r--
# ---------------------------------------------------------------------------

PROG=$(basename "$0")

usage() { sed -n '2,/^set -euo/{/^set -euo/d;s/^# \{0,1\}//;p}' "$0"; }
die()   { echo "$PROG: ERROR: $*" >&2; exit 1; }
info()  { echo "$PROG: $*"; }
run()   { if [[ $DRY_RUN -eq 1 ]]; then echo "  [dry-run] $*"; else "$@"; fi; }

# Is $1 strictly inside directory $2? (both already canonical)
is_under() { [[ "$1" == "$2"/* ]]; }

# Canonicalize an allowed root. Roots may be symlinks (e.g. /var/data ->
# /mnt/ceph/data), so compare everything by its resolved path.
resolve_root() { realpath -m -- "$1"; }

USER_NAME=""
GROUP_NAME="$DEFAULT_GROUP"
DRY_RUN=0

while getopts ":u:g:nh" opt; do
  case $opt in
    u) USER_NAME=$OPTARG ;;
    g) GROUP_NAME=$OPTARG ;;
    n) DRY_RUN=1 ;;
    h) usage; exit 0 ;;
    :) die "option -$OPTARG needs a value (see -h)" ;;
    *) die "unknown option -$OPTARG (see -h)" ;;
  esac
done
shift $((OPTIND - 1))
[[ $# -eq 2 ]] || { usage >&2; exit 2; }
SRC_ARG=$1
DEST_ARG=$2

# --- Preconditions ----------------------------------------------------------
[[ -n "$USER_NAME" ]] || die "an owner is required: -u USER"
[[ $DRY_RUN -eq 1 || $EUID -eq 0 ]] || die "must run as root (use sudo), or use -n for a dry run"
id -u -- "$USER_NAME" >/dev/null 2>&1 || die "user '$USER_NAME' does not exist"
getent group -- "$GROUP_NAME" >/dev/null || die "group '$GROUP_NAME' does not exist"

# --- Source checks ----------------------------------------------------------
[[ -e "$SRC_ARG" ]] || die "source does not exist: $SRC_ARG"
[[ -d "$SRC_ARG" && ! -L "$SRC_ARG" ]] || die "source must be a directory (not a file or symlink): $SRC_ARG"
SRC=$(realpath -e -- "$SRC_ARG")

src_ok=0
for root in "${ALLOWED_SRC_ROOTS[@]}"; do
  if is_under "$SRC" "$(resolve_root "$root")"; then src_ok=1; break; fi
done
[[ $src_ok -eq 1 ]] || die "source must be inside one of: ${ALLOWED_SRC_ROOTS[*]} (got $SRC)"

# --- Destination checks -----------------------------------------------------
DEST=$(realpath -m -- "$DEST_ARG")
DEST_PARENT=$(dirname -- "$DEST")

dest_ok=0
for root in "${ALLOWED_DEST_ROOTS[@]}"; do
  if is_under "$DEST" "$(resolve_root "$root")"; then dest_ok=1; break; fi
done
[[ $dest_ok -eq 1 ]] || die "destination must be inside one of: ${ALLOWED_DEST_ROOTS[*]} (got $DEST)"

# Never overwrite or merge: the destination must not exist in any form,
# including a dangling symlink.
if [[ -e "$DEST" || -L "$DEST" ]]; then
  die "destination already exists, refusing to overwrite: $DEST"
fi
[[ -d "$DEST_PARENT" ]] || die "destination's parent directory does not exist: $DEST_PARENT"
[[ "$SRC" != "$DEST" ]] || die "source and destination are the same"
! is_under "$DEST" "$SRC" || die "destination is inside the source"

SAME_FS=1
if [[ $(stat -c %d -- "$SRC") != $(stat -c %d -- "$DEST_PARENT") ]]; then
  SAME_FS=0
fi

# --- Plan -------------------------------------------------------------------
info "source:      $SRC"
info "destination: $DEST"
info "owner:       $USER_NAME:$GROUP_NAME"
[[ $SAME_FS -eq 1 ]] || info "note: source and destination are on different filesystems; the move will copy then delete"
[[ $DRY_RUN -eq 0 ]] || info "dry run: no changes will be made"

# --- Move -------------------------------------------------------------------
# -T: treat DEST as the target name, never "move into DEST/".
# -n: never clobber, in case DEST appeared since the check above.
run mv -n -T -- "$SRC" "$DEST"

if [[ $DRY_RUN -eq 0 ]]; then
  # mv -n can exit 0 without moving anything, so confirm the result.
  [[ -d "$DEST" && ! -e "$SRC" ]] || die "move did not complete: check $SRC and $DEST"
fi

# --- Ownership and permissions ----------------------------------------------
run chown -R -- "$USER_NAME:$GROUP_NAME" "$DEST"

# Remove ACLs so the mode bits below are exactly what applies.
if command -v setfacl >/dev/null 2>&1; then
  run setfacl -R -b -- "$DEST"
else
  info "setfacl not found; skipping ACL removal"
fi

# Clear setuid/setgid/sticky explicitly (chmod keeps them on directories
# otherwise), then set exact modes.
run find "$DEST" -type d -exec chmod u-s,g-s,-t,"$DIR_MODE" {} +
run find "$DEST" -type f -exec chmod u-s,g-s,"$FILE_MODE" {} +

# --- Verify -----------------------------------------------------------------
if [[ $DRY_RUN -eq 0 ]]; then
  bad=$(find "$DEST" \( -perm -o+w -o -perm -u+s -o -perm -g+s -o -perm -1000 \) -print -quit)
  [[ -z "$bad" ]] || die "permissions not fixed (world-writable or special bits remain), e.g.: $bad"

  logger -t "$PROG" "moved $SRC -> $DEST owner=$USER_NAME:$GROUP_NAME by ${SUDO_USER:-$(id -un)}" 2>/dev/null || true
  info "done"
fi
