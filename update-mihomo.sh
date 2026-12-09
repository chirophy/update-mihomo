#!/usr/bin/env bash
# 适用于 Debian LXC / Linux x86_64 的 Mihomo 二进制更新脚本，需要 Bash 4.4 及以上版本。
# 必须在 LXC 容器内部以 root 身份运行：bash ./update-mihomo.sh
# 所需依赖：curl、ca-certificates、python3、gzip、coreutils、util-linux、systemd。
# 仅替换二进制程序；在线版 Zashboard 无需更新。
# 支持已启动、以 root 身份直接运行 Mihomo 的服务；
# 必须使用绝对路径的 -d 目录，可选绝对路径的 -f 文件；不支持额外启动参数、
# CLASH_* 环境覆盖、chroot，以及加密、标准输入或内联配置。
# 必须取得 GitHub 官方发布 API 提供的 SHA256；缺失或校验失败均中止更新。
# 每次更新均在二进制文件旁的 <二进制路径>.backups/ 目录永久保留独立备份。
# 开始替换后，普通错误和 SIGINT、SIGTERM、SIGHUP 信号会触发自动回滚。
# 无法通过退出陷阱处理 SIGKILL、容器或宿主机掉电；磁盘故障也可能阻止恢复。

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
    command -v "$cmd" >/dev/null 2>&1 || die "Missing dependency: $cmd. See 使用说明.md."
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

# 拒绝组用户或其他用户可写的目录；备份目录和锁路径不能是符号链接。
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
# 保留锁文件；持锁期间删除它，会导致不同进程锁住不同文件，并发保护随之失效。

show() { systemctl show "$SERVICE" --property="$1" --value; }
[[ $(show LoadState) == loaded ]] || die "Unit not loaded: $SERVICE"
systemctl is-active --quiet "$SERVICE" || die "Service must already be running: $SERVICE"
unit_user=$(show User) || die 'Cannot read systemd property User.'
[[ -z $unit_user || $unit_user == root || $unit_user == 0 ]] || die 'Only a root-run Mihomo unit is supported.'
dynamic_user=$(show DynamicUser) || die 'Cannot read systemd property DynamicUser.'
root_directory=$(show RootDirectory) || die 'Cannot read systemd property RootDirectory.'
root_image=$(show RootImage) || die 'Cannot read systemd property RootImage.'
[[ $dynamic_user != yes && -z $root_directory && -z $root_image ]] || die 'DynamicUser / chroot units are not supported.'

# 将指定路径与正在运行的实际服务核对，防止更新或测试错误的安装位置。
# 重启后还会核对主进程与安装文件的 inode，不能仅凭 active 状态判定成功。
verify_process() {
    local pid
    pid=$(show MainPID) || return 1
    [[ $pid =~ ^[1-9][0-9]*$ ]] || return 1
    python3 - "$pid" "$BIN" "$CONFIG_DIR" "$CONFIG_FILE" <<'PY'
# 核对正在运行的服务进程（VERIFY_RUNNING_PROCESS，供测试定位此代码段）。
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
verify_process || die 'Service executable/configuration does not match the supplied paths. See 使用说明.md.'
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
        if ((elapsed < HEALTH_SECONDS)); then sleep 1 || return 1; fi
    done
}

# 从标准输入计算哈希，避免 sha256sum 对含反斜杠等文件名转义后影响摘要解析。
file_sha256() {
    local output
    output=$(sha256sum < "$1") || return 1
    printf '%s\n' "${output%% *}"
}

rollback() {
    local current_sha backup_sha restore_sha
    log "Rolling back to $OLD_VERSION; backup: $BACKUP"
    current_sha=$(file_sha256 "$BIN") || current_sha=unknown
    # 首次重命名失败时（例如程序文件是绑定挂载点），旧文件可能完全没有变化。
    # 此时无需再次执行注定失败的重命名，直接使用原文件恢复服务。
    if [[ $current_sha != "$BACKUP_SHA" ]]; then
        # 备份和恢复副本都必须匹配替换前记录的摘要，避免把损坏的程序装回去。
        backup_sha=$(file_sha256 "$BACKUP") || backup_sha=unknown
        if [[ $backup_sha != "$BACKUP_SHA" ]]; then
            log "CRITICAL: backup checksum failed; refusing to restore damaged content: $BACKUP"
            return 1
        fi
        if ! cp --preserve=all -- "$BACKUP" "$TXN/restore"; then
            log "CRITICAL: could not prepare recovery file. Keep backup: $BACKUP"
            return 1
        fi
        restore_sha=$(file_sha256 "$TXN/restore") || restore_sha=unknown
        if [[ $restore_sha != "$BACKUP_SHA" ]]; then
            log "CRITICAL: recovery copy checksum failed; installed file was not replaced. Keep backup: $BACKUP"
            return 1
        fi
        if ! sync -f "$TXN/restore" ||
           ! mv -fT -- "$TXN/restore" "$BIN" ||
           ! sync -f "$BIN_DIR"; then
            log "CRITICAL: binary restore failed. Keep backup for manual recovery: $BACKUP"
            return 1
        fi
    fi
    if [[ $(get_version "$BIN") != "$OLD_VERSION" ]]; then
        log "CRITICAL: restored binary version check failed. Keep backup: $BACKUP"
        return 1
    fi
    # 先恢复磁盘上的旧程序，再停止服务；即使停止操作失败，也继续尝试重启恢复。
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
# 将临时程序放在二进制所在文件系统内，避开 /tmp 的 noexec 限制，并确保重命名是原子操作。
# 临时目录仅允许 root 访问，下载内容也保存在其中。

# 版本和配置测试前，清除当前 shell 继承的 CLASH_* 覆盖变量；服务端的此类覆盖已被拒绝。
# 保留调用者的 HTTPS 代理环境变量，供下载使用。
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
    # -q 忽略 ~/.curlrc，避免其中的 --insecure 等选项改变行为；重定向也必须保持 HTTPS。
    # 无需 GitHub Token，也不向命令行参数写入 Token。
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
    # 优先选择基础 x86_64 指令集的 amd64-v1 构建，不自动选择可能不兼容的 v2/v3 构建。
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
ACTUAL_SHA=$(file_sha256 "$TXN/mihomo.gz")
[[ $ACTUAL_SHA == "${ASSET[3]}" ]] || die 'SHA256 mismatch; refusing to execute downloaded content.'
log 'Official SHA256 verified.'
gzip -t -- "$TXN/mihomo.gz" || die 'gzip integrity check failed.'
gzip -dc -- "$TXN/mihomo.gz" >"$TXN/mihomo.new" || die 'Decompression failed.'
chmod 0700 -- "$TXN/mihomo.new"
NEW_VERSION=$(get_version "$TXN/mihomo.new") || die 'New binary could not run or reported an invalid platform/version.'
[[ $NEW_VERSION == "$LATEST" ]] || die "New binary reports $NEW_VERSION, expected $LATEST."
log 'Testing the existing configuration with the new binary...'
# 使用与当前服务进程相同的工作目录，确保相对路径的辅助资源按相同位置解析。
# Mihomo 执行 -t 时，可能自行初始化或下载缺失的 GeoData、provider 缓存。
if ! (cd -- "$WORKING_DIR" && timeout --signal=TERM --kill-after=5s "${CONFIG_TIMEOUT}s" \
    "$TXN/mihomo.new" -t -d "$CONFIG_DIR" -f "$CONFIG_FILE"); then
    die 'New binary rejected the configuration or the test timed out. Existing service was not restarted.'
fi

# 下载和测试完成后、替换已安装程序之前，再次核对服务状态、实际进程和程序版本。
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
# 启用自动回滚前，确认备份与旧二进制的内容逐字节一致。
OLD_SHA=$(file_sha256 "$BIN")
BACKUP_SHA=$(file_sha256 "$BACKUP")
[[ $OLD_SHA == "$BACKUP_SHA" ]] || die 'Backup verification failed.'
install -m 0755 -o root -g root -- "$TXN/mihomo.new" "$TXN/install"
sync -f "$TXN/install"
log "Backup saved: $BACKUP"
ARMED=1
# Linux 允许通过重命名原子替换正在运行的可执行文件；现有连接会保留至 systemd 重启。
# 临时文件与目标文件位于同一文件系统内，避免跨文件系统复制破坏原子性。
mv -fT -- "$TXN/install" "$BIN"
sync -f "$BIN_DIR"
log "Binary replaced atomically; restarting $SERVICE..."
timeout --signal=TERM --kill-after=5s 90s systemctl restart "$SERVICE" || die 'Restart failed/timed out; rolling back.'
[[ $(get_version "$BIN") == "$LATEST" ]] || die 'Installed version changed after replacement; rolling back.'
healthy || die 'Service did not remain active/running with the expected executable; rolling back.'
COMMITTED=1
log "SUCCESS: $OLD_VERSION -> $LATEST. Service stable for ${HEALTH_SECONDS}s."
log "Previous binary retained at: $BACKUP"
