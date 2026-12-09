#!/usr/bin/env bash
# Mihomo binary updater for Debian LXC / Linux x86_64, Bash 4.4+.
# Run INSIDE the LXC as root: bash ./update-mihomo.sh
# Dependencies: curl ca-certificates python3 gzip coreutils util-linux systemd
# Only the binary is replaced. Online Zashboard needs no update.
# Supported service: already running as root, direct Mihomo executable,
# absolute -d directory, optional absolute -f file; no other startup flags,
# CLASH_* overrides, chroot, or encrypted/stdin/inline configuration.
# SHA256 from the official GitHub release API is REQUIRED (fail closed).
# Each update keeps a permanent backup beside the binary in <binary>.backups/.
# SIGINT/SIGTERM/HUP and ordinary errors trigger rollback after commit starts.
# SIGKILL, container/host power loss, and disk failure cannot be trapped.

set -Eeuo pipefail
umask 077
export LC_ALL=C

BIN=/usr/local/bin/mihomo
CONFIG_DIR=/etc/mihomo
CONFIG_FILE=
SERVICE=mihomo.service
HEALTH_SECONDS=15
CONFIG_TIMEOUT=120
TXN=
BACKUP=
ARMED=0
COMMITTED=0
KEEP_TXN=0
OLD_VERSION=unknown

log() { printf '[mihomo-update] %s\n' "$*" >&2; }
die() { log "ERROR: $*"; exit 1; }
usage() {
    cat <<'HELP'
Usage (inside Debian LXC, as root):
  bash update-mihomo.sh [options]

  --bin /absolute/path       Installed executable (default /usr/local/bin/mihomo)
  --config-dir /abs/dir      Mihomo -d directory (default /etc/mihomo)
  --config-file /abs/file    Mihomo -f file (default <config-dir>/config.yaml)
  --service NAME.service    systemd unit (default mihomo.service)
  --health-seconds N         Continuous health window, 5..300 (default 15)
  --config-timeout N         Config-test limit, 10..1800 seconds (default 120)
  -h, --help                Show help

Needs curl, CA certificates, python3, gzip, coreutils, util-linux and systemd.
Uses HTTPS to api.github.com and GitHub release/CDN endpoints; no mirror.
Existing HTTPS_PROXY/ALL_PROXY may be used for downloading while old Mihomo runs.
No service-file edits, package installation, or scheduled updates are performed.
Exit 0: updated or already current; 1: refused/failed (rollback attempted);
exit 2: rollback/recovery failed; 129/130/143: interrupted, recovery attempted.
HELP
}

while (($#)); do
    case "$1" in
        --bin|--config-dir|--config-file|--service|--health-seconds|--config-timeout)
            (($# >= 2)) || die "Missing value for $1"
            [[ -n $2 ]] || die "Empty value for $1"
            case "$1" in
                --bin) BIN=$2;;
                --config-dir) CONFIG_DIR=$2;;
                --config-file) CONFIG_FILE=$2;;
                --service) SERVICE=$2;;
                --health-seconds) HEALTH_SECONDS=$2;;
                --config-timeout) CONFIG_TIMEOUT=$2;;
            esac
            shift 2;;
        -h|--help) usage; exit 0;;
        *) die "Unknown option: $1 (see --help)";;
    esac
done

[[ $(id -u) == 0 ]] || die 'Run as root inside the Debian LXC.'
for cmd in curl python3 gzip sha256sum install mktemp mv cp chmod stat realpath \
           flock timeout sync sleep uname systemctl rm cat date mkdir; do
    command -v "$cmd" >/dev/null 2>&1 || die "Missing dependency: $cmd. See README."
done
[[ $(uname -s) == Linux && $(uname -m) == x86_64 ]] || die 'Only Linux x86_64 / amd64 is supported.'
[[ $HEALTH_SECONDS =~ ^[0-9]{1,3}$ && $CONFIG_TIMEOUT =~ ^[0-9]{1,4}$ ]] || die 'Timeouts must be decimal integers.'
HEALTH_SECONDS=$((10#$HEALTH_SECONDS))
CONFIG_TIMEOUT=$((10#$CONFIG_TIMEOUT))
((HEALTH_SECONDS >= 5 && HEALTH_SECONDS <= 300)) || die 'health-seconds must be 5..300.'
((CONFIG_TIMEOUT >= 10 && CONFIG_TIMEOUT <= 1800)) || die 'config-timeout must be 10..1800.'
[[ $SERVICE =~ ^[A-Za-z0-9_][A-Za-z0-9_.@-]*$ ]] || die 'Invalid service name.'
[[ $SERVICE == *.service ]] || SERVICE+=.service
for path in "$BIN" "$CONFIG_DIR" "${CONFIG_FILE:-/}"; do
    [[ $path == /* && $path != *$'\n'* && $path != *$'\r'* ]] || die 'Paths must be absolute and contain no line breaks.'
done
[[ ! -L $BIN && -f $BIN && -x $BIN ]] || die "Binary must be an existing regular executable, not a symlink: $BIN"
BIN=$(realpath -e -- "$BIN")
CONFIG_DIR=$(realpath -e -- "$CONFIG_DIR")
[[ -d $CONFIG_DIR ]] || die "Not a configuration directory: $CONFIG_DIR"
CONFIG_FILE=$(realpath -e -- "${CONFIG_FILE:-$CONFIG_DIR/config.yaml}")
[[ -f $CONFIG_FILE && -r $CONFIG_FILE ]] || die "Configuration is not readable: $CONFIG_FILE"
BIN_DIR=${BIN%/*}
[[ -n $BIN_DIR ]] || BIN_DIR=/

# Refuse locations writable by other users; never follow a backup/lock symlink.
secure_dir() {
    [[ -d $1 && ! -L $1 ]] || die "Unsafe directory: $1"
    local owner mode
    owner=$(stat -c %u -- "$1")
    mode=$(stat -c %a -- "$1")
    if [[ $owner != 0 ]] || (( (8#$mode & 0022) != 0 )); then
        die "Directory must be root-owned and not group/world writable: $1"
    fi
}
secure_dir "$BIN_DIR"
BIN_OWNER=$(stat -c %u -- "$BIN")
BIN_MODE=$(stat -c %a -- "$BIN")
if [[ $BIN_OWNER != 0 ]] || (( (8#$BIN_MODE & 0022) != 0 )); then
    die 'Installed executable must be root-owned and not group/world writable.'
fi
LOCK_DIR=/run/mihomo-binary-updater
if [[ ! -e $LOCK_DIR && ! -L $LOCK_DIR ]]; then
    mkdir -m 0700 -- "$LOCK_DIR" || die "Cannot create lock directory: $LOCK_DIR"
fi
secure_dir "$LOCK_DIR"
[[ ! -L $LOCK_DIR/lock ]] || die 'Unsafe lock file.'
exec 9>"$LOCK_DIR/lock"
flock -n 9 || die 'Another updater is running.'
# Keep this lock file in place. Deleting it while locked permits lock races.

show() { systemctl show "$SERVICE" --property="$1" --value; }
[[ $(show LoadState) == loaded ]] || die "Unit not loaded: $SERVICE"
systemctl is-active --quiet "$SERVICE" || die "Service must already be running: $SERVICE"
[[ $(show User) == '' || $(show User) == root || $(show User) == 0 ]] || die 'Only a root-run Mihomo unit is supported.'
[[ $(show DynamicUser) != yes && -z $(show RootDirectory) && -z $(show RootImage) ]] || die 'DynamicUser / chroot units are not supported.'

# Bind arguments to the actual live service, not a guessed installation path.
# Also checks inode identity after restart, so active status alone is insufficient.
verify_process() {
    local pid
    pid=$(show MainPID) || return 1
    [[ $pid =~ ^[1-9][0-9]*$ ]] || return 1
    python3 - "$pid" "$BIN" "$CONFIG_DIR" "$CONFIG_FILE" <<'PY'
# VERIFY_RUNNING_PROCESS
import os, sys
pid, binary, directory, config = sys.argv[1:]
try:
    proc = '/proc/' + pid
    if not os.path.samefile(proc + '/exe', binary):
        raise ValueError('MainPID executable differs from --bin (or was replaced/deleted).')
    args = open(proc + '/cmdline', 'rb').read().split(b'\0')
    args = [os.fsdecode(x) for x in args if x]
    env = open(proc + '/environ', 'rb').read().split(b'\0')
    for item in env:
        key, _, value = item.partition(b'=')
        if key.startswith(b'CLASH_') and value:
            raise ValueError('CLASH_* service environment overrides are unsupported.')
    flags = {}
    i = 1
    while i < len(args):
        flag, sep, value = args[i].partition('=')
        flag = flag.lstrip('-') if flag.startswith('-') else ''
        if flag not in ('d', 'f') or flag in flags:
            raise ValueError('Only one -d and optional -f are supported; no extra flags.')
        if not sep:
            i += 1
            if i == len(args):
                raise ValueError('Missing startup flag value.')
            value = args[i]
        if not os.path.isabs(value):
            raise ValueError('Service -d/-f must use absolute paths.')
        flags[flag] = os.path.realpath(value)
        i += 1
    if flags.get('d') != directory:
        raise ValueError('Service -d differs from --config-dir (explicit -d required).')
    actual = flags.get('f', os.path.join(directory, 'config.yaml'))
    if os.path.realpath(actual) != config:
        raise ValueError('Service -f differs from --config-file.')
except (OSError, ValueError) as exc:
    print('Service verification failed: ' + str(exc), file=sys.stderr)
    sys.exit(1)
PY
}
verify_process || die 'Service executable/configuration does not match the supplied paths. See README.'
PID=$(show MainPID)
WORKING_DIR=$(realpath -e -- "/proc/$PID/cwd")

healthy() {
    local elapsed pid initial_pid restarts initial_restarts
    initial_pid=$(show MainPID) || return 1
    initial_restarts=$(show NRestarts) || return 1
    [[ $initial_pid =~ ^[1-9][0-9]*$ && $initial_restarts =~ ^[0-9]+$ ]] || return 1
    for ((elapsed=0; elapsed<=HEALTH_SECONDS; elapsed++)); do
        systemctl is-active --quiet "$SERVICE" || return 1
        [[ $(show SubState) == running ]] || return 1
        pid=$(show MainPID) || return 1
        restarts=$(show NRestarts) || return 1
        [[ $pid == "$initial_pid" && $restarts == "$initial_restarts" ]] || return 1
        verify_process || return 1
        if ((elapsed < HEALTH_SECONDS)); then sleep 1; fi
    done
}

rollback() {
    local current_sha
    log "Rolling back to $OLD_VERSION; backup: $BACKUP"
    current_sha=$(sha256sum -- "$BIN") || current_sha=unknown
    current_sha=${current_sha%% *}
    # A failed initial rename (e.g. a bind-mounted executable) may have left the
    # old file untouched. Avoid another impossible rename and still recover it.
    if [[ $current_sha != "$BACKUP_SHA" ]]; then
        if ! cp --preserve=all -- "$BACKUP" "$TXN/restore" ||
           ! sync -f "$TXN/restore" ||
           ! mv -fT -- "$TXN/restore" "$BIN" ||
           ! sync -f "$BIN_DIR"; then
            log "CRITICAL: binary restore failed. Keep backup for manual recovery: $BACKUP"
            return 1
        fi
    fi
    # Restore disk contents BEFORE stopping anything. Stop failures must not
    # prevent a subsequent restart/recovery attempt.
    timeout --signal=TERM --kill-after=5s 90s systemctl stop "$SERVICE" || log 'WARNING: stop failed/timed out; attempting recovery anyway.'
    systemctl reset-failed "$SERVICE" || true
    if ! timeout --signal=TERM --kill-after=5s 90s systemctl restart "$SERVICE" || ! healthy; then
        log "CRITICAL: old binary restored, but service recovery failed. Inspect: systemctl status $SERVICE"
        return 1
    fi
    log 'Rollback complete; old binary restored and service verified.'
}

finish() {
    local rc=$?
    trap - EXIT INT TERM HUP
    set +e
    if ((rc != 0 && rc != 129 && rc != 130 && rc != 143)); then rc=1; fi
    if ((ARMED && !COMMITTED)); then
        if ! rollback; then rc=2; KEEP_TXN=1; fi
        ((rc != 0)) || rc=1
    fi
    if [[ -n $TXN && $TXN == "$BIN_DIR"/.mihomo-update.* && -d $TXN ]]; then
        if ((KEEP_TXN)); then
            log "Recovery files retained: $TXN"
        else
            rm -rf -- "$TXN" || log "WARNING: could not clean temporary directory: $TXN"
        fi
    fi
    exit "$rc"
}
trap finish EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
trap 'exit 129' HUP
TXN=$(mktemp -d -- "$BIN_DIR/.mihomo-update.XXXXXXXX")
# The temporary executable lives on the binary filesystem, avoiding /tmp noexec
# and ensuring rename(2) remains atomic. All downloaded files are private to root.

# Disable inherited config overrides for version/config tests; service overrides
# have already been rejected. Retain the caller's HTTPS proxy for downloading.
while IFS= read -r variable; do unset "$variable"; done < <(compgen -v CLASH_)

get_version() {
    local output
    output=$(timeout --signal=TERM --kill-after=2s 15s "$1" -v) || return 1
    python3 -c '
import re, sys
m = re.search(r"(?m)^Mihomo Meta (v[0-9]+\.[0-9]+\.[0-9]+(?:[-+][A-Za-z0-9.-]+)?) linux amd64(?:\s|$)", sys.argv[1])
if not m:
    print("Unexpected Mihomo version/platform output.", file=sys.stderr)
    sys.exit(1)
print(m.group(1))
' "$output"
}
OLD_VERSION=$(get_version "$BIN") || die 'Installed program failed its version/platform check.'
log "Installed: $OLD_VERSION; binary: $BIN; service: $SERVICE"

download() {
    # -q ignores ~/.curlrc (e.g. accidental --insecure); redirects must stay HTTPS.
    # No token is required or placed in command-line arguments.
    curl -q --fail --show-error --silent --location \
        --proto '=https' --proto-redir '=https' --tlsv1.2 \
        --connect-timeout 20 --max-time 600 --retry 3 --retry-delay 2 \
        --retry-max-time 900 --retry-connrefused \
        --user-agent 'mihomo-binary-updater/1.0' \
        --header 'Accept: application/vnd.github+json' \
        --output "$2" "$1"
}
log 'Fetching latest official stable release from GitHub...'
download 'https://api.github.com/repos/MetaCubeX/mihomo/releases/latest' "$TXN/release.json" || die 'GitHub API request failed (network/TLS/rate limit). Existing service was not restarted.'
python3 - "$TXN/release.json" >"$TXN/asset.info" <<'PY'
import json, re, sys
try:
    with open(sys.argv[1], encoding='utf-8') as f:
        release = json.load(f)
    if release.get('draft') is not False or release.get('prerelease') is not False:
        raise ValueError('Refusing a draft/prerelease or malformed response.')
    tag = release.get('tag_name', '')
    if not re.fullmatch(r'v[0-9]+\.[0-9]+\.[0-9]+', tag):
        raise ValueError('Release tag is not a stable vX.Y.Z version.')
    # Explicit amd64-v1 is the baseline x86_64 build; never pick v2/v3 blindly.
    candidates = (f'mihomo-linux-amd64-v1-{tag}.gz', f'mihomo-linux-amd64-{tag}.gz')
    asset = None
    for name in candidates:
        matches = [a for a in release['assets'] if a.get('name') == name]
        if len(matches) > 1:
            raise ValueError('Duplicate release asset.')
        if matches:
            asset = matches[0]
            break
    if asset is None or asset.get('state') != 'uploaded':
        raise ValueError('Official baseline linux-amd64 gzip asset is unavailable.')
    url = f'https://github.com/MetaCubeX/mihomo/releases/download/{tag}/{asset["name"]}'
    if asset.get('browser_download_url') != url:
        raise ValueError('Unexpected asset URL/repository.')
    digest = asset.get('digest') or ''
    if not re.fullmatch(r'sha256:[0-9a-fA-F]{64}', digest):
        raise ValueError('Official API has no usable SHA256 digest; refusing an unchecked download.')
    size = asset.get('size')
    if type(size) is not int or not 0 < size <= 256 * 1024 * 1024:
        raise ValueError('Unexpected asset size.')
    print(tag, asset['name'], url, digest[7:].lower(), size, sep='\n')
except (ValueError, KeyError, TypeError, AttributeError, OSError) as exc:
    print('Release validation failed: ' + str(exc), file=sys.stderr)
    sys.exit(1)
PY
mapfile -t ASSET <"$TXN/asset.info"
[[ ${#ASSET[@]} == 5 ]] || die 'Invalid release metadata.'
LATEST=${ASSET[0]}
if [[ $OLD_VERSION == "$LATEST" ]]; then
    log "Already on the latest stable release ($LATEST); nothing to replace or restart."
    exit 0
fi
python3 - "$OLD_VERSION" "$LATEST" <<'PY'
import re, sys
old, new = sys.argv[1:]
if re.fullmatch(r'v\d+\.\d+\.\d+', old):
    if tuple(map(int, old[1:].split('.'))) > tuple(map(int, new[1:].split('.'))):
        sys.exit('Installed stable version is newer than GitHub latest; automatic downgrade refused.')
PY
log "Downloading ${ASSET[1]} (target $LATEST)..."
download "${ASSET[2]}" "$TXN/mihomo.gz" || die 'Asset download failed. Existing service was not restarted.'
[[ $(stat -c %s -- "$TXN/mihomo.gz") == "${ASSET[4]}" ]] || die 'Downloaded size does not match the release metadata.'
ACTUAL_SHA=$(sha256sum -- "$TXN/mihomo.gz")
ACTUAL_SHA=${ACTUAL_SHA%% *}
[[ $ACTUAL_SHA == "${ASSET[3]}" ]] || die 'SHA256 mismatch; refusing to execute downloaded content.'
log 'Official SHA256 verified.'
gzip -t -- "$TXN/mihomo.gz" || die 'gzip integrity check failed.'
gzip -dc -- "$TXN/mihomo.gz" >"$TXN/mihomo.new" || die 'Decompression failed.'
chmod 0700 -- "$TXN/mihomo.new"
NEW_VERSION=$(get_version "$TXN/mihomo.new") || die 'New binary could not run or reported an invalid platform/version.'
[[ $NEW_VERSION == "$LATEST" ]] || die "New binary reports $NEW_VERSION, expected $LATEST."
log 'Testing the existing configuration with the new binary...'
# Match the live process working directory for relative ancillary resources.
# Mihomo itself may initialize/download missing GeoData/provider cache during -t.
if ! (cd -- "$WORKING_DIR" && timeout --signal=TERM --kill-after=5s "${CONFIG_TIMEOUT}s" \
    "$TXN/mihomo.new" -t -d "$CONFIG_DIR" -f "$CONFIG_FILE"); then
    die 'New binary rejected the configuration or the test timed out. Existing service was not restarted.'
fi

# Recheck after downloads/tests, before touching the installed executable.
if ! systemctl is-active --quiet "$SERVICE" || ! verify_process; then
    die 'Service changed/stopped during preparation.'
fi
[[ $(get_version "$BIN") == "$OLD_VERSION" ]] || die 'Installed binary changed during preparation.'
BACKUP_DIR=$BIN.backups
if [[ ! -e $BACKUP_DIR && ! -L $BACKUP_DIR ]]; then
    mkdir -m 0700 -- "$BACKUP_DIR"
fi
secure_dir "$BACKUP_DIR"
STAMP=$(date -u +%Y%m%dT%H%M%SZ)
BACKUP=$BACKUP_DIR/mihomo-$OLD_VERSION-$STAMP-$$
[[ ! -e $BACKUP && ! -L $BACKUP ]] || die 'Backup name collision.'
cp --preserve=all -- "$BIN" "$BACKUP"
sync -f "$BACKUP"
# Confirm a byte-for-byte backup before arming the recovery trap.
OLD_SHA=$(sha256sum -- "$BIN"); OLD_SHA=${OLD_SHA%% *}
BACKUP_SHA=$(sha256sum -- "$BACKUP"); BACKUP_SHA=${BACKUP_SHA%% *}
[[ $OLD_SHA == "$BACKUP_SHA" ]] || die 'Backup verification failed.'
install -m 0755 -o root -g root -- "$TXN/mihomo.new" "$TXN/install"
sync -f "$TXN/install"
log "Backup saved: $BACKUP"
ARMED=1
# Linux permits renaming over a running executable; existing connections run
# until systemd restart. Source and destination are on the same filesystem.
mv -fT -- "$TXN/install" "$BIN"
sync -f "$BIN_DIR"
log "Binary replaced atomically; restarting $SERVICE..."
timeout --signal=TERM --kill-after=5s 90s systemctl restart "$SERVICE" || die 'Restart failed/timed out; rolling back.'
[[ $(get_version "$BIN") == "$LATEST" ]] || die 'Installed version changed after replacement; rolling back.'
healthy || die 'Service did not remain active/running with the expected executable; rolling back.'
COMMITTED=1
log "SUCCESS: $OLD_VERSION -> $LATEST. Service stable for ${HEALTH_SECONDS}s."
log "Previous binary retained at: $BACKUP"
