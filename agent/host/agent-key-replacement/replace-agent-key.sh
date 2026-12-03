#!/bin/sh
# (c) Copyright IBM Corp. 2026
#
# shellcheck disable=SC2016,SC2254,SC2329
# (SC2016: the awk programs are single-quoted on purpose. SC2254: the backend
# name is a glob pattern on purpose. SC2329: cleanup is called from trap.)
#
# Replace the Instana agent key in ONE backend configuration file.
#
#   - Only the "key=" line of one com.instana.agent.main.sender.Backend*.cfg
#     file is changed. The download key (etc/mvn-settings.xml) is never touched.
#   - The agent is not restarted. It reads the file while it is running.
#   - Nothing is written until every check has passed. Use --dry-run first.
#
# One script for Linux and AIX. It uses only the POSIX shell subset that also
# works on AIX 7.1 to 7.3 (ksh88 as /usr/bin/sh, base awk, grep, cp, mv, ls,
# cksum). No GNU tools.
#
# Run  ./replace-agent-key.sh --help  for the options.

SCRIPT_NAME="replace-agent-key.sh"
PATH="/usr/bin:/bin:/usr/sbin:/sbin"
PLATFORM_NAME=$(uname -s 2>/dev/null)
[ -n "$PLATFORM_NAME" ] || PLATFORM_NAME="unknown"

VERSION="1.0.0"
DEFAULT_HOME="/opt/instana/agent"
BACKEND_PREFIX="com.instana.agent.main.sender.Backend"
BACKEND_PATTERN="${BACKEND_PREFIX}*.cfg"
AWK="awk"

export PATH
LC_ALL=C
export LC_ALL
umask 077

# Exit codes (see the section "Exit codes" in --help).
EX_OK=0
EX_USAGE=2
EX_ENV=3
EX_NOTFOUND=4
EX_CONTENT=5
EX_FS=6

KEY_ARG=""
KEY_ARG_SET=0
KEY_FILE=""
KEY_FILE_SET=0
BACKEND_ARG=""
AGENT_HOME=""
DRY_RUN=0
BACKUP_DIR=""
NO_BACKUP=0
LOG_FILE=""
VERBOSE=0
CHANGED=0
TMP_FILE=""
NEW_KEY=""

# awk helpers shared by every awk program below. The key line is
#   [whitespace] key [whitespace] (= or :) [whitespace] value
# "keystore=..." and "key.other=..." do not match, commented lines do not match.
AWK_LIB='
function iskey(s) { return (s ~ /^[ \t]*key[ \t]*[=:]/) }
function keyvalue(s,   v, cr) {
  cr = sprintf("%c", 13)
  v = s
  sub(/^[ \t]*key[ \t]*[=:][ \t]*/, "", v)
  if (substr(v, length(v), 1) == cr) v = substr(v, 1, length(v) - 1)
  sub(/[ \t]+$/, "", v)
  return v
}
'

# ---------------------------------------------------------------------------
# Output and logging. A key is never passed to these functions.
# ---------------------------------------------------------------------------
id_out=$(id 2>/dev/null)
RUN_UID=$(printf '%s\n' "$id_out" | $AWK -F'[=(]' '{print $2}')
RUN_USER=$(printf '%s\n' "$id_out" | $AWK -F'[()]' '{print $2}')
[ -n "$RUN_USER" ] || RUN_USER="$RUN_UID"

log_line() {
    [ -n "$LOG_FILE" ] || return 0
    printf '%s %s %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$RUN_USER" "$1" >> "$LOG_FILE" 2>/dev/null
    return 0
}

out() {
    printf '%s\n' "$1"
    log_line "$1"
}

err() {
    printf '%s\n' "$1" >&2
    log_line "$1"
}

vout() {
    [ "$VERBOSE" -eq 1 ] || return 0
    out "  [check] $1"
}

dry() {
    out "[DRY RUN] $1"
}

cleanup() {
    if [ -n "$TMP_FILE" ]; then
        rm -f "$TMP_FILE"
    fi
}
trap cleanup EXIT
trap 'cleanup; exit 130' HUP INT TERM

# die CODE LINE1 [LINE2 ...]
# The first line gets the "ERROR: " prefix. Every failure that happens before
# the swap says that nothing was changed.
die() {
    die_code=$1
    shift
    die_first=1
    for die_line in "$@"; do
        if [ "$die_first" -eq 1 ]; then
            err "ERROR: $die_line"
            die_first=0
        else
            err "$die_line"
        fi
    done
    if [ "$CHANGED" -eq 0 ]; then
        err "No changes were made."
    fi
    exit "$die_code"
}

usage_error() {
    die "$EX_USAGE" "$1" "Run  ./$SCRIPT_NAME --help  to see the options."
}

usage() {
    cat <<EOF
Usage: ./$SCRIPT_NAME --key-file FILE [--backend-file NAME] [options]

Replaces the Instana AGENT key in one backend configuration file
(com.instana.agent.main.sender.Backend*.cfg). The DOWNLOAD key
(etc/mvn-settings.xml) is NOT changed. The agent is not restarted: it reads
the file while it is running. If it is not running, the new key is used at the
next start.

Run it locally on the agent host, as root, or as the user that owns the agent
files (non-root installs). Try it first with --dry-run.

Key (use exactly one):
  --key-file FILE      Read the new key from the first line of FILE. Recommended.
                       FILE must not be readable by group or others (chmod 600).
  --key VALUE          Pass the new key as an argument. Not recommended: other
                       users can see it in the process list and shell history.
  INSTANA_NEW_AGENT_KEY  Environment variable holding the new key.

Target:
  --backend-file NAME  The file to change, for example
                       com.instana.agent.main.sender.Backend.cfg. Required if
                       the agent has more than one backend file. Run the script
                       once per backend file, with the key for that backend.
  --agent-home PATH    The agent directory (the one that contains etc/ and bin/).
                       Default: $DEFAULT_HOME. Required for tar.gz installs or any
                       other location.

Other options:
  --dry-run            Run every check, show what would change, write nothing.
  --backup-dir PATH    Where to save the original file. Default: a directory
                       named agent-key-backup next to the agent home. It must be
                       outside etc/instana. The backup keeps the owner, group
                       and mode of the original and contains the OLD key, so
                       delete it after you have verified the result.
  --no-backup          Do not save the original file.
  --log-file PATH      Also write the output to PATH. It never contains a key.
  --verbose            Show every check as it runs.
  --help               Show this text.
  --version            Show the version.

Example, one agent with two backends:
  ./$SCRIPT_NAME --key-file ./key-a --backend-file com.instana.agent.main.sender.Backend.cfg
  ./$SCRIPT_NAME --key-file ./key-b --backend-file com.instana.agent.main.sender.Backend-2.cfg

If the key line uses an environment variable (key=\${env:INSTANA_KEY}) the
script stops and changes nothing: it cannot update such a key automatically.

Exit codes:
  0  Key replaced, already up to date, or dry-run succeeded.
  2  Invalid usage or key (unknown option, missing or conflicting key source,
     invalid key, key file readable by others).
  3  The key line uses an environment variable.
  4  Agent directory or backend file not found, or several backend files and
     none chosen with --backend-file.
  5  Unexpected file content (no key line, more than one, or a line continuation).
  6  File system or permission error (including running as the wrong user).
     The original file is left in place.
EOF
}

# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------

# Canonical absolute path. The last components do not have to exist.
canon_path() {
    cp_dir=$1
    cp_suffix=""
    while [ ! -d "$cp_dir" ]; do
        cp_suffix="/$(basename "$cp_dir")$cp_suffix"
        cp_next=$(dirname "$cp_dir")
        [ "$cp_next" = "$cp_dir" ] && break
        cp_dir=$cp_next
    done
    cp_base=$(cd "$cp_dir" 2>/dev/null && pwd -P) || return 1
    [ "$cp_base" = "/" ] && cp_base=""
    printf '%s%s\n' "$cp_base" "$cp_suffix"
}

# Sets M_PERMS, M_OWNER and M_GROUP for a path (from ls -ld, which is the same
# on Linux and AIX; there is no stat on AIX).
file_meta() {
    fm_out=$(ls -ld "$1" 2>/dev/null) || return 1
    set -f
    # shellcheck disable=SC2086
    set -- $fm_out
    set +f
    M_PERMS=$1
    M_OWNER=$3
    M_GROUP=$4
    return 0
}

# "key of N characters". Only the length is shown, never any part of the key.
describe_key() {
    dk_len=${#1}
    if [ "$dk_len" -eq 0 ]; then
        printf '%s' "empty value"
    else
        printf '%s' "key of $dk_len characters"
    fi
}

# scan_key FILE -> "COUNT LASTLINE ENV CONT"
scan_key() {
    $AWK "$AWK_LIB"'
    BEGIN { n = 0; ln = 0; env = 0; cont = 0 }
    iskey($0) {
        n++
        ln = NR
        v = keyvalue($0)
        if (index(v, "${") > 0) env = 1
        if (substr(v, length(v), 1) == "\\") cont = 1
    }
    END { print n, ln, env, cont }' "$1"
}

# get_value FILE LINE -> the value of the key on that line
get_value() {
    $AWK -v n="$2" "$AWK_LIB"'
    NR == n { print keyvalue($0); exit }' "$1"
}

# cfg_field FILE NAME -> value of host= or port= (shown to help pick a file)
cfg_field() {
    $AWK -v f="$2" '
    BEGIN { cr = sprintf("%c", 13) }
    {
        if (match($0, "^[ \t]*" f "[ \t]*[=:][ \t]*")) {
            v = substr($0, RLENGTH + 1)
            if (substr(v, length(v), 1) == cr) v = substr(v, 1, length(v) - 1)
            print v
            exit
        }
    }' "$1"
}

count_lines() {
    $AWK 'END { print NR }' "$1"
}

# 1 if the last byte of the file is a newline, else 0.
ends_with_newline() {
    ewn=$(tail -c 1 "$1" | wc -l)
    printf '%s\n' "$((ewn + 0))"
}

# Checksum of every line except line N, so "only the key line changed" is provable.
cksum_without_line() {
    $AWK -v n="$2" 'NR != n' "$1" | cksum
}

# ---------------------------------------------------------------------------
# Start
# ---------------------------------------------------------------------------
BANNER="$SCRIPT_NAME $VERSION ($PLATFORM_NAME)"
printf '%s\n' "$BANNER"

while [ $# -gt 0 ]; do
    case "$1" in
        --key)
            [ $# -ge 2 ] || usage_error "--key needs a value."
            KEY_ARG=$2
            KEY_ARG_SET=1
            shift 2
            ;;
        --key=*)
            KEY_ARG=${1#--key=}
            KEY_ARG_SET=1
            shift
            ;;
        --key-file)
            [ $# -ge 2 ] || usage_error "--key-file needs a value."
            KEY_FILE=$2
            KEY_FILE_SET=1
            shift 2
            ;;
        --key-file=*)
            KEY_FILE=${1#--key-file=}
            KEY_FILE_SET=1
            shift
            ;;
        --backend-file)
            [ $# -ge 2 ] || usage_error "--backend-file needs a value."
            BACKEND_ARG=$2
            shift 2
            ;;
        --backend-file=*)
            BACKEND_ARG=${1#--backend-file=}
            shift
            ;;
        --agent-home)
            [ $# -ge 2 ] || usage_error "--agent-home needs a value."
            AGENT_HOME=$2
            shift 2
            ;;
        --agent-home=*)
            AGENT_HOME=${1#--agent-home=}
            shift
            ;;
        --backup-dir)
            [ $# -ge 2 ] || usage_error "--backup-dir needs a value."
            BACKUP_DIR=$2
            shift 2
            ;;
        --backup-dir=*)
            BACKUP_DIR=${1#--backup-dir=}
            shift
            ;;
        --log-file)
            [ $# -ge 2 ] || usage_error "--log-file needs a value."
            LOG_FILE=$2
            shift 2
            ;;
        --log-file=*)
            LOG_FILE=${1#--log-file=}
            shift
            ;;
        --no-backup)
            NO_BACKUP=1
            shift
            ;;
        --dry-run)
            DRY_RUN=1
            shift
            ;;
        --verbose)
            VERBOSE=1
            shift
            ;;
        --version)
            exit "$EX_OK"
            ;;
        --help | -h)
            usage
            exit "$EX_OK"
            ;;
        *)
            usage_error "Unknown option: $1"
            ;;
    esac
done

if [ -n "$LOG_FILE" ]; then
    : >> "$LOG_FILE" 2>/dev/null || die "$EX_FS" "Cannot write to the log file: $LOG_FILE"
    log_line "$BANNER"
fi
if [ "$DRY_RUN" -eq 1 ]; then
    dry "Dry-run: every check runs, nothing is written."
fi

# ---------------------------------------------------------------------------
# Check 1: the new key (exactly one source, not empty)
# ---------------------------------------------------------------------------
vout "key source"
SRC_COUNT=0
[ "$KEY_ARG_SET" -eq 1 ] && SRC_COUNT=$((SRC_COUNT + 1))
[ "$KEY_FILE_SET" -eq 1 ] && SRC_COUNT=$((SRC_COUNT + 1))
[ "${INSTANA_NEW_AGENT_KEY+set}" = "set" ] && SRC_COUNT=$((SRC_COUNT + 1))

if [ "$SRC_COUNT" -eq 0 ]; then
    usage_error "No key given. Use --key-file FILE (recommended), --key VALUE or the INSTANA_NEW_AGENT_KEY environment variable."
fi
if [ "$SRC_COUNT" -gt 1 ]; then
    usage_error "More than one key source given (--key, --key-file, INSTANA_NEW_AGENT_KEY). Use exactly one."
fi

if [ "$KEY_ARG_SET" -eq 1 ]; then
    NEW_KEY=$KEY_ARG
    err "NOTICE: --key makes the key visible to other users in the process list and shell history. Prefer --key-file."
elif [ "$KEY_FILE_SET" -eq 1 ]; then
    [ -f "$KEY_FILE" ] || usage_error "Key file not found or not a regular file: $KEY_FILE"
    [ -r "$KEY_FILE" ] || usage_error "Key file is not readable: $KEY_FILE"
    kf_out=$(ls -ld "$KEY_FILE" 2>/dev/null)
    set -f
    # shellcheck disable=SC2086
    set -- $kf_out
    set +f
    case "$1" in
        ????------*) ;;
        *) usage_error "Key file must not be readable by group or others. Run: chmod 600 $KEY_FILE" ;;
    esac
    NEW_KEY=""
    IFS= read -r NEW_KEY < "$KEY_FILE" || [ -n "$NEW_KEY" ]
    # The key file may have been written on Windows.
    cr=$(printf '\r')
    NEW_KEY=${NEW_KEY%"$cr"}
else
    NEW_KEY=$INSTANA_NEW_AGENT_KEY
fi

[ -n "$NEW_KEY" ] || usage_error "The new key is empty."

# ---------------------------------------------------------------------------
# Check 2: agent home
# ---------------------------------------------------------------------------
vout "agent home"
[ -n "$AGENT_HOME" ] || AGENT_HOME=$DEFAULT_HOME
if [ ! -d "$AGENT_HOME" ]; then
    die "$EX_NOTFOUND" "Agent directory not found: $AGENT_HOME" \
        "If the agent is installed somewhere else (for example from a tar.gz), use --agent-home PATH."
fi
CANON_HOME=$(canon_path "$AGENT_HOME") || die "$EX_NOTFOUND" "Cannot resolve the agent directory: $AGENT_HOME"
ETC_DIR="$CANON_HOME/etc/instana"
if [ ! -d "$ETC_DIR" ]; then
    die "$EX_NOTFOUND" "This does not look like an Instana agent directory: $ETC_DIR does not exist." \
        "Use --agent-home with the directory that contains etc/ and bin/."
fi

# ---------------------------------------------------------------------------
# Check 3: which backend file
# ---------------------------------------------------------------------------
vout "backend files"
BACKENDS=""
NBACK=0
for p in "$ETC_DIR"/${BACKEND_PATTERN}; do
    [ -f "$p" ] || continue
    BACKENDS="$BACKENDS$p
"
    NBACK=$((NBACK + 1))
done

if [ "$NBACK" -eq 0 ]; then
    die "$EX_NOTFOUND" "No backend configuration file ($BACKEND_PATTERN) found in $ETC_DIR."
fi

if [ -n "$BACKEND_ARG" ]; then
    case "$BACKEND_ARG" in
        */*)
            be_dir=$(canon_path "$(dirname "$BACKEND_ARG")") || be_dir=""
            if [ "$be_dir" != "$ETC_DIR" ]; then
                die "$EX_NOTFOUND" "The backend file must be inside $ETC_DIR: $BACKEND_ARG"
            fi
            be_name=$(basename "$BACKEND_ARG")
            ;;
        *)
            be_name=$BACKEND_ARG
            ;;
    esac
    case "$be_name" in
        ${BACKEND_PATTERN}) ;;
        *) die "$EX_NOTFOUND" "Only $BACKEND_PATTERN can be changed, not: $be_name" ;;
    esac
    if [ ! -f "$ETC_DIR/$be_name" ]; then
        die "$EX_NOTFOUND" "Backend file not found: $ETC_DIR/$be_name"
    fi
    TARGET="$ETC_DIR/$be_name"
elif [ "$NBACK" -eq 1 ]; then
    TARGET=${BACKENDS%
}
else
    err "ERROR: Found $NBACK backend configuration files in $ETC_DIR:"
    last_name=""
    old_ifs=$IFS
    IFS='
'
    for p in $BACKENDS; do
        last_name=$(basename "$p")
        err "  $last_name     (host=$(cfg_field "$p" host), port=$(cfg_field "$p" port))"
    done
    IFS=$old_ifs
    err "One key cannot be applied to more than one backend. Run this script once for"
    err "each backend file, using the key for that backend, and choose the file with"
    err "--backend-file. For example:"
    err "  ./$SCRIPT_NAME --key-file ./key-for-$last_name --backend-file $last_name"
    err "No changes were made."
    exit "$EX_NOTFOUND"
fi
TARGET_NAME=$(basename "$TARGET")
vout "target: $TARGET_NAME"

# ---------------------------------------------------------------------------
# Check 4: the key line in that file
# ---------------------------------------------------------------------------
vout "key line"
if [ -L "$TARGET" ]; then
    die "$EX_CONTENT" "$TARGET_NAME is a symbolic link. Replacing it would break the link, so it is not changed."
fi
[ -r "$TARGET" ] || die "$EX_FS" "Cannot read $TARGET (running as $RUN_USER)."

scan=$(scan_key "$TARGET")
# shellcheck disable=SC2086
set -- $scan
KEY_COUNT=$1
KEY_LINE=$2
KEY_ENV=$3
KEY_CONT=$4

if [ "$KEY_ENV" -eq 1 ]; then
    die "$EX_ENV" "We've detected you are using environment variables for the agent key" \
        "(file: $TARGET_NAME), so we can't update your" \
        "keys automatically." \
        "Please reach out to Instana support."
fi
if [ "$KEY_COUNT" -eq 0 ]; then
    die "$EX_CONTENT" "No key= line found in $TARGET_NAME."
fi
if [ "$KEY_COUNT" -gt 1 ]; then
    die "$EX_CONTENT" "More than one key= line found in $TARGET_NAME. Not guessing which one to change."
fi
if [ "$KEY_CONT" -eq 1 ]; then
    die "$EX_CONTENT" "The key= line in $TARGET_NAME continues on the next line (ends with a backslash). Not changed."
fi
OLD_KEY=$(get_value "$TARGET" "$KEY_LINE")

# ---------------------------------------------------------------------------
# Check 5: already up to date?
# ---------------------------------------------------------------------------
if [ "$OLD_KEY" = "$NEW_KEY" ]; then
    out "The agent key in $TARGET is already up to date. No changes were made."
    exit "$EX_OK"
fi

# ---------------------------------------------------------------------------
# Check 6: right user, writable, backup location usable
# ---------------------------------------------------------------------------
vout "user and permissions"
file_meta "$TARGET" || die "$EX_FS" "Cannot read the permissions of $TARGET."
ORIG_PERMS=$M_PERMS
ORIG_OWNER=$M_OWNER
ORIG_GROUP=$M_GROUP

if [ "$RUN_UID" != "0" ] && [ "$ORIG_OWNER" != "$RUN_USER" ] && [ "$ORIG_OWNER" != "$RUN_UID" ]; then
    die "$EX_FS" "Wrong user. $TARGET_NAME is owned by '$ORIG_OWNER' and you are '$RUN_USER'." \
        "Run this script as root or as '$ORIG_OWNER', so the owner of the file does not change."
fi
if [ ! -w "$TARGET" ] || [ ! -w "$ETC_DIR" ]; then
    die "$EX_FS" "No permission to change $TARGET_NAME (running as $RUN_USER, file owner is $ORIG_OWNER)."
fi

if [ "$NO_BACKUP" -eq 0 ]; then
    [ -n "$BACKUP_DIR" ] || BACKUP_DIR="$(dirname "$CANON_HOME")/agent-key-backup"
    CANON_BACKUP=$(canon_path "$BACKUP_DIR") || die "$EX_FS" "Cannot resolve the backup directory: $BACKUP_DIR"
    case "$CANON_BACKUP/" in
        "$ETC_DIR"/*)
            die "$EX_FS" "The backup directory must be outside $ETC_DIR, because the agent watches that directory: $BACKUP_DIR"
            ;;
    esac
    if [ -d "$CANON_BACKUP" ]; then
        [ -w "$CANON_BACKUP" ] || die "$EX_FS" "The backup directory is not writable: $CANON_BACKUP" "Use --backup-dir PATH, or --no-backup."
    else
        bk_parent=$(dirname "$CANON_BACKUP")
        if [ ! -d "$bk_parent" ] || [ ! -w "$bk_parent" ]; then
            die "$EX_FS" "Cannot create the backup directory $CANON_BACKUP (its parent is missing or not writable)." "Use --backup-dir PATH, or --no-backup."
        fi
    fi
fi

# ---------------------------------------------------------------------------
# Dry run stops here
# ---------------------------------------------------------------------------
if [ "$DRY_RUN" -eq 1 ]; then
    dry "File:    $TARGET"
    dry "Line:    $KEY_LINE (key=)"
    dry "Current: $(describe_key "$OLD_KEY")"
    dry "New:     $(describe_key "$NEW_KEY")"
    if [ "$NO_BACKUP" -eq 1 ]; then
        dry "Backup:  none (--no-backup)"
    else
        dry "Backup:  would be saved to $CANON_BACKUP/"
    fi
    dry "No changes were made."
    exit "$EX_OK"
fi

# ---------------------------------------------------------------------------
# Write: back up, build the new file next to the old one, verify, swap
# ---------------------------------------------------------------------------
BACKUP_FILE=""
if [ "$NO_BACKUP" -eq 1 ]; then
    err "WARNING: --no-backup was used. The original file cannot be recovered."
else
    if [ ! -d "$CANON_BACKUP" ]; then
        mkdir "$CANON_BACKUP" || die "$EX_FS" "Cannot create the backup directory: $CANON_BACKUP"
    fi
    # The backup name must never end in .cfg (the agent could load it).
    BACKUP_FILE="$CANON_BACKUP/$TARGET_NAME.$(date '+%Y%m%d%H%M%S').$$.bak"
    cp -p "$TARGET" "$BACKUP_FILE" || die "$EX_FS" "Backup failed: $BACKUP_FILE"
    cmp -s "$TARGET" "$BACKUP_FILE" || die "$EX_FS" "Backup does not match the original: $BACKUP_FILE"
    vout "backup saved"
fi

HAD_NL=$(ends_with_newline "$TARGET")
# The temp file also must not end in .cfg. cp -p gives it the owner, group and
# mode of the original; awk then fills it.
TMP_FILE="$ETC_DIR/.$TARGET_NAME.keyupdate.$$.tmp"
cp -p "$TARGET" "$TMP_FILE" || die "$EX_FS" "Cannot create the temporary file in $ETC_DIR."

NEWKEY="$NEW_KEY" KEYLN="$KEY_LINE" HADNL="$HAD_NL" $AWK '
BEGIN {
    cr = sprintf("%c", 13)
    nk = ENVIRON["NEWKEY"]
    kl = ENVIRON["KEYLN"] + 0
    hn = ENVIRON["HADNL"]
}
{
    line = $0
    if (NR == kl) {
        match(line, /^[ \t]*key[ \t]*[=:][ \t]*/)
        pre = substr(line, 1, RLENGTH)
        tail = ""
        if (substr(line, length(line), 1) == cr) tail = cr
        line = pre nk tail
    }
    if (NR > 1) printf "\n"
    printf "%s", line
}
END { if (NR > 0 && hn == "1") printf "\n" }' "$TARGET" > "$TMP_FILE" \
    || die "$EX_FS" "Writing the temporary file failed." "The original file was not changed.${BACKUP_FILE:+ Backup: $BACKUP_FILE}"

vout "verify temporary file"
[ "$(count_lines "$TARGET")" = "$(count_lines "$TMP_FILE")" ] \
    || die "$EX_FS" "Verification failed: the line count differs. The original file was not changed."
[ "$(cksum_without_line "$TARGET" "$KEY_LINE")" = "$(cksum_without_line "$TMP_FILE" "$KEY_LINE")" ] \
    || die "$EX_FS" "Verification failed: a line other than the key line differs. The original file was not changed."
[ "$(ends_with_newline "$TMP_FILE")" = "$HAD_NL" ] \
    || die "$EX_FS" "Verification failed: the final newline differs. The original file was not changed."
[ "$(get_value "$TMP_FILE" "$KEY_LINE")" = "$NEW_KEY" ] \
    || die "$EX_FS" "Verification failed: the new key was not written correctly. The original file was not changed."

mv "$TMP_FILE" "$TARGET" || die "$EX_FS" "Replacing $TARGET failed. The original file was not changed."
TMP_FILE=""
CHANGED=1

# Final check on the real file. There is no automatic rollback (see --help).
vout "verify result"
if [ "$(get_value "$TARGET" "$KEY_LINE")" != "$NEW_KEY" ]; then
    die "$EX_FS" "Verification failed after the swap: $TARGET does not hold the new key." \
        "Restore it by hand${BACKUP_FILE:+ from $BACKUP_FILE}."
fi
file_meta "$TARGET" || true
if [ "$M_PERMS" != "$ORIG_PERMS" ] || [ "$M_OWNER" != "$ORIG_OWNER" ] || [ "$M_GROUP" != "$ORIG_GROUP" ]; then
    die "$EX_FS" "The owner, group or mode of $TARGET_NAME changed (was $ORIG_PERMS $ORIG_OWNER:$ORIG_GROUP, now $M_PERMS $M_OWNER:$M_GROUP)." \
        "Fix it by hand${BACKUP_FILE:+ or restore from $BACKUP_FILE}."
fi

out "Updated: $TARGET"
out "Line:    $KEY_LINE (key=)"
out "Old:     $(describe_key "$OLD_KEY")"
out "New:     $(describe_key "$NEW_KEY")"
if [ -n "$BACKUP_FILE" ]; then
    out "Backup:  $BACKUP_FILE"
    out "         It contains the OLD key. Delete it once you have verified the result."
fi
out "The download key (etc/mvn-settings.xml) was not changed."
out "The agent reads this file while it is running, so no restart is needed."
out "If the agent is not running, the new key is used at the next start."

if [ -n "$BACKEND_ARG" ] && [ "$NBACK" -gt 1 ]; then
    others=""
    old_ifs=$IFS
    IFS='
'
    for p in $BACKENDS; do
        [ "$p" = "$TARGET" ] && continue
        others="$others $(basename "$p")"
    done
    IFS=$old_ifs
    out "$((NBACK - 1)) other backend file(s) were not changed:$others"
fi
exit "$EX_OK"
