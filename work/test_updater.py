"""Isolated Bash transaction tests on Windows/Git Bash; no real service is touched.
Only the lock directory in a temporary script copy is redirected. Commands for
GitHub/systemd/identity/platform/ownership/fsync/sleep/flock are fixtures. The
embedded process checker runs against fixture proc files through python3 stdin
path substitution. Real Bash, cp/mv/gzip/sha256sum and embedded parsers execute.
"""
import gzip
import hashlib
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import time

from test_cases import CASES

ROOT = Path(__file__).resolve().parents[1]
selected = sys.argv[1:] or CASES
unknown = set(selected) - set(CASES)
if unknown:
    sys.exit('Unknown test case: ' + ', '.join(sorted(unknown)))
if len(set(selected)) != len(selected):
    sys.exit('Duplicate test case')
partial = bool(sys.argv[1:] or os.environ.get('TEST_SCRIPT'))
AREA = ROOT / 'work' / ('logic-tests-selected' if partial else 'logic-tests')
git = shutil.which('git')
default_bash = Path(git).resolve().parents[1] / 'bin' / 'bash.exe' if git else None
BASH = os.environ.get('GIT_BASH') or default_bash
if not BASH or not Path(BASH).is_file():
    sys.exit('Set GIT_BASH to the full path of Git for Windows bash.exe.')
SCRIPT = Path(os.environ.get('TEST_SCRIPT', str(ROOT / 'update-mihomo.sh')))
source = SCRIPT.read_text(encoding='utf-8')
lock_line = '\nLOCK_DIR=/run/mihomo-binary-updater\n'
if source.count(lock_line) != 1:
    sys.exit('Cannot redirect the updater lock into the test workspace.')
source = source.replace(lock_line, '\nLOCK_DIR=$TEST_ROOT/run-lock\n')

def posix(path):
    s = str(Path(path).resolve()).replace('\\', '/')
    return '/' + s[0].lower() + s[2:]

def write(path, value):
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(value, encoding='utf-8', newline='\n')

HELPERS = AREA / 'helpers'
HELPERS.mkdir(parents=True, exist_ok=True)
write(HELPERS / 'python_dispatch.py', r'''
import os, re, sys
sys.stdout.reconfigure(newline='\n')
sys.stderr.reconfigure(newline='\n')
def native(s):
    return s[1].upper() + ':' + s[2:] if re.match(r'^/[a-z]/', s) else s
sys.argv = [native(x) for x in sys.argv[1:]]
mode = sys.argv.pop(0)
if mode == '-':
    code = sys.stdin.read()
    sys.argv.insert(0, '-')
    if 'VERIFY_RUNNING_PROCESS' in code:
        base = native(os.environ['TEST_ROOT']) + '/proc/'
        code = code.replace("'/proc/'", repr(base))
        sys.argv[2:] = [os.path.realpath(x) for x in sys.argv[2:]]
    exec(compile(code, '<updater-embedded-python>', 'exec'))
elif mode == '-c':
    code = sys.argv.pop(0)
    sys.argv.insert(0, '-c')
    exec(compile(code, '<updater-inline-python>', 'exec'))
else:
    raise SystemExit('unexpected interpreter mode: ' + mode)
''')
write(HELPERS / 'systemctl.py', r'''
import json, os, re, sys
from pathlib import Path
sys.stdout.reconfigure(newline='\n')
sys.stderr.reconfigure(newline='\n')
root = os.environ['TEST_ROOT']
if re.match(r'^/[a-z]/', root): root = root[1].upper() + ':' + root[2:]
root = Path(root)
statefile = root / 'state.json'
state = json.loads(statefile.read_text())
case = os.environ['TEST_CASE']
args = sys.argv[1:]
command = args[0]
def save(): statefile.write_text(json.dumps(state))
if command == 'show':
    key = next(x.split('=', 1)[1] for x in args if x.startswith('--property='))
    values = {'LoadState': 'loaded', 'User': '', 'DynamicUser': 'no',
        'RootDirectory': '', 'RootImage': '', 'MainPID': '4242',
        'SubState': 'running' if state['active'] else 'failed', 'NRestarts': '0'}
    failed_reads = {'read_user_fail': 'User', 'read_dynamic_user_fail': 'DynamicUser',
                    'read_root_dir_fail': 'RootDirectory', 'read_root_image_fail': 'RootImage'}
    if failed_reads.get(case) == key: sys.exit(1)
    if case == 'unit_user': values['User'] = 'nobody'
    if case == 'chroot': values['RootDirectory'] = '/srv/chroot'
    if case == 'missing_unit': values['LoadState'] = 'not-found'
    if case == 'late_crash' and state['new_running'] and key == 'NRestarts':
        state['samples'] += 1
        save()
        if state['samples'] > 2: values['NRestarts'] = '1'
    print(values[key])
elif command == 'is-active':
    sys.exit(0 if state['active'] else 3)
elif command == 'stop':
    state['stops'] += 1
    state['active'] = False
    save()
    sys.exit(1 if case == 'stop_fails' else 0)
elif command == 'reset-failed':
    pass
elif command == 'restart':
    state['restarts'] += 1
    binary = root / 'install dir' / 'mihomo'
    is_new = 'v1.2.3' in binary.read_text()
    state['new_running'] = is_new
    state['active'] = not ((is_new and case in ('restart_fail', 'rollback_fail', 'stop_fails', 'backup_corrupt', 'restore_corrupt')) or
                          (not is_new and case == 'rollback_fail'))
    state['samples'] = 0
    proc_exe = root / 'proc' / '4242' / 'exe'
    proc_exe.unlink(missing_ok=True)
    if not (is_new and case == 'wrong_running_exe'):
        os.link(binary, proc_exe)
    else:
        proc_exe.write_bytes(b'wrong exe')
    save()
    sys.exit(0 if state['active'] else 1)
else:
    raise SystemExit('Unexpected systemctl operation: ' + str(args))
''')

def binary(version, new=False):
    return f'''#!/usr/bin/env bash
if [[ $1 == -v ]]; then
    [[ $TEST_CASE != new_exec_fails || {'1' if new else '0'} == 0 ]] || exit 126
    printf 'Mihomo Meta {version} linux amd64 with go1.25 test\\n'
    exit 0
fi
if [[ $1 == -t ]]; then
    printf '%s\\n' "$*" >> "$TEST_ROOT/config-tests.log"
    [[ $TEST_CASE != config_fail ]] || exit 1
    [[ $TEST_CASE != config_timeout ]] || exit 124
    exit 0
fi
exit 1
'''

results = []
for case in selected:
    root = (AREA / case).resolve()
    root.relative_to(AREA.resolve())
    if root == AREA.resolve(): raise ValueError('Refusing to delete test root')
    if root.exists(): shutil.rmtree(root)
    root.mkdir()
    if case == 'sleep_fail':
        write(root / 'fail-next-sleep', '')
    bins = root / 'mockbin'
    bins.mkdir()
    installed = root / 'install dir' / 'mihomo'
    confdir = root / 'config dir'
    config = confdir / ('alternate.yaml' if case == 'custom_config' else 'config.yaml')
    write(config, 'mode: rule\nrules:\n  - MATCH,DIRECT\n')
    oldver = 'v1.2.3' if case == 'already_latest' else ('v9.0.0' if case == 'newer_local' else 'v1.0.0')
    oldbytes = binary(oldver).encode()
    write(installed, binary(oldver))
    procdir = root / 'proc' / '4242'
    procdir.mkdir(parents=True)
    if case == 'wrong_process': write(procdir / 'exe', 'wrong')
    else: os.link(installed, procdir / 'exe')
    args = [str(installed), '-d', str(confdir)]
    if case == 'wrong_config': args[2] = str(root)
    if case == 'custom_config': args += ['-f', str(config)]
    if case == 'extra_flag': args += ['-m']
    (procdir / 'cmdline').write_bytes(b'\0'.join(os.fsencode(x) for x in args) + b'\0')
    (procdir / 'environ').write_bytes(b'CLASH_CONFIG_FILE=wrong\0' if case == 'clash_environment' else b'PATH=/usr/bin\0')
    payload = binary('v5.6.7' if case == 'version_mismatch' else 'v1.2.3', new=True).encode()
    archive = gzip.compress(payload, mtime=0)
    if case == 'gzip_bad': archive = b'not-a-gzip'
    (root / 'asset.gz').write_bytes(archive)
    tag = 'v1.2.3'
    assetname = f'mihomo-linux-amd64-{"" if case == "fallback_asset" else "v1-"}{tag}.gz'
    digest = hashlib.sha256(archive).hexdigest()
    release = {'tag_name': tag, 'prerelease': case == 'prerelease', 'draft': case == 'draft',
        'assets': [{'name': assetname, 'state': 'uploaded', 'size': len(archive),
         'digest': 'sha256:' + digest,
         'browser_download_url': f'https://github.com/MetaCubeX/mihomo/releases/download/{tag}/{assetname}'}]}
    if case == 'sha_mismatch': release['assets'][0]['digest'] = 'sha256:' + '0' * 64
    if case == 'missing_digest': release['assets'][0].pop('digest')
    if case == 'wrong_asset_url': release['assets'][0]['browser_download_url'] = 'https://example.org/mihomo.gz'
    if case == 'missing_asset': release['assets'] = []
    if case == 'malformed_tag': release['tag_name'] = 'v1.2.3-alpha'
    if case == 'size_mismatch': release['assets'][0]['size'] += 1
    write(root / 'release.json', '{bad' if case == 'invalid_json' else json.dumps(release))
    write(root / 'state.json', json.dumps({'active': case != 'inactive', 'restarts': 0,
        'stops': 0, 'new_running': False, 'samples': 0}))
    write(root / 'updater.sh', source)
    common = '#!/usr/bin/env bash\n'
    mocks = {
      'id': '[[ $TEST_CASE != permission ]] && echo 0 || echo 1000\n',
      'uname': 'if [[ $1 == -s ]]; then echo Linux; elif [[ $TEST_CASE == wrong_arch ]]; then echo aarch64; else echo x86_64; fi\n',
      'flock': '[[ $TEST_CASE != lock_busy ]]\n',
      'sleep': 'if [[ -f "$TEST_ROOT/fail-next-sleep" ]]; then rm -- "$TEST_ROOT/fail-next-sleep"; exit 1; fi\n',
      'sync': 'exit 0\n',
      'python3': 'exec "$TEST_PYTHON" "$TEST_HELPERS/python_dispatch.py" "$@"\n',
      'systemctl': 'exec "$TEST_PYTHON" "$TEST_HELPERS/systemctl.py" "$@"\n',
      'realpath': 'if [[ ${*: -1} == /proc/*/cwd ]]; then echo "$TEST_ROOT/config dir"; else exec /usr/bin/realpath "$@"; fi\n',
      'stat': 'if [[ $1 == -c && $2 == %u ]]; then echo 0; else exec /usr/bin/stat "$@"; fi\n',
      'install': 'args=(); while (($#)); do case "$1" in -o|-g) shift 2;; *) args+=("$1"); shift;; esac; done; exec /usr/bin/install "${args[@]}"\n',
      'sha256sum': r'''if [[ $TEST_CASE == hash_filename_escape && $# -gt 0 ]]; then
    value=$(/usr/bin/sha256sum "$@") || exit
    printf '\\%s\n' "$value"
else
    exec /usr/bin/sha256sum "$@"
fi
''',
      'cp': '''/usr/bin/cp "$@" || exit
if [[ $TEST_CASE == restore_corrupt && ${*: -1} == */restore ]]; then
    printf 'damaged recovery copy\\n' > "${*: -1}"
fi
''',
      'curl': '''out=; url=${*: -1}
while (($#)); do if [[ $1 == --output ]]; then out=$2; break; fi; shift; done
if [[ $url == *api.github.com* ]]; then
    [[ $TEST_CASE != api_fail ]] || exit 22
    exec /usr/bin/cp "$TEST_ROOT/release.json" "$out"
else
    [[ $TEST_CASE != asset_fail ]] || exit 22
    exec /usr/bin/cp "$TEST_ROOT/asset.gz" "$out"
fi
''',
      'mv': '''if [[ ${*: -2:1} == */install && $TEST_CASE == replace_fail ]]; then exit 1; fi
/usr/bin/mv "$@" || exit
if [[ ${*: -2:1} == */install && $TEST_CASE == backup_corrupt ]]; then
    for backup in "$TEST_ROOT/install dir/mihomo.backups/"*; do printf 'damaged backup\\n' > "$backup"; done
fi
if [[ ${*: -2:1} == */install && $TEST_CASE == term_after_replace ]]; then kill -TERM "$PPID"; fi
''',
    }
    for name, body in mocks.items(): write(bins / name, common + body)
    if case == 'missing_binary':
        installed.unlink()
    if case == 'backup_not_directory':
        write(Path(str(installed) + '.backups'), 'not a directory')
    env = os.environ.copy()
    env.update(TEST_PYTHON=posix(sys.executable), TEST_ROOT=posix(root), TEST_HELPERS=posix(HELPERS), TEST_CASE=case,
               PYTHONUTF8='1', MSYS='winsymlinks:nativestrict')
    command = 'export PATH="$TEST_ROOT/mockbin:/usr/bin:/bin"; chmod +x "$TEST_ROOT"/mockbin/* "$TEST_ROOT/install dir/mihomo" 2>/dev/null; '
    command += 'bash "$TEST_ROOT/updater.sh" --bin '
    command += 'relative-mihomo' if case == 'relative_path' else '"$TEST_ROOT/install dir/mihomo"'
    command += ' --config-dir "$TEST_ROOT/config dir" --health-seconds 5'
    if case == 'custom_config': command += ' --config-file "$TEST_ROOT/config dir/alternate.yaml" --service custom-mihomo'
    if case == 'invalid_timeout': command += ' --health-seconds 0'
    start = time.time()
    proc = subprocess.run([BASH, '-c', command], env=env, capture_output=True, timeout=30)
    output = (proc.stdout + proc.stderr).decode('utf-8', errors='replace')
    write(root / 'output.log', output)
    state = json.loads((root / 'state.json').read_text())
    errors = []
    successful = case in ('success', 'fallback_asset', 'custom_config', 'hash_filename_escape')
    unsafe_recovery = case in ('backup_corrupt', 'restore_corrupt')
    recovery_failure = case == 'rollback_fail' or unsafe_recovery
    rollback = case in ('restart_fail', 'late_crash', 'wrong_running_exe', 'stop_fails', 'replace_fail', 'term_after_replace', 'sleep_fail')
    expected_rc = 0 if successful or case == 'already_latest' else (2 if recovery_failure else (143 if case == 'term_after_replace' else 1))
    if proc.returncode != expected_rc: errors.append(f'exit={proc.returncode}, expected={expected_rc}')
    if successful:
        if 'v1.2.3' not in installed.read_text(): errors.append('new binary missing')
        if state['restarts'] != 1 or not state['active']: errors.append('success service state wrong')
    elif rollback:
        if installed.read_bytes() != oldbytes: errors.append('old bytes not restored')
        if not state['active']: errors.append('old service not recovered')
        if 'Rollback complete' not in output: errors.append('rollback not verified')
        if case == 'sleep_fail' and (state['restarts'] != 2 or state['stops'] != 1):
            errors.append('health failure did not trigger one recovery')
    elif case == 'rollback_fail':
        if installed.read_bytes() != oldbytes: errors.append('binary not restored on recovery failure')
        if 'CRITICAL' not in output: errors.append('recovery failure not disclosed')
    elif unsafe_recovery:
        if installed.read_bytes() != payload: errors.append('damaged recovery bytes installed')
        if state['stops'] != 0 or state['restarts'] != 1: errors.append('damaged recovery binary was started')
        if 'CRITICAL' not in output: errors.append('recovery failure not disclosed')
    else:
        if case != 'missing_binary' and installed.read_bytes() != oldbytes: errors.append('preflight altered binary')
        if state['restarts'] != 0: errors.append('preflight restarted service')
    backups = list(Path(str(installed) + '.backups').glob('mihomo-*'))
    if successful or rollback or case == 'rollback_fail':
        if len(backups) != 1 or backups[0].read_bytes() != oldbytes: errors.append('backup missing or changed')
    if case == 'restore_corrupt' and (len(backups) != 1 or backups[0].read_bytes() != oldbytes):
        errors.append('valid backup was changed')
    temps = list(installed.parent.glob('.mihomo-update.*'))
    if not recovery_failure and temps: errors.append('temporary directory leaked')
    if recovery_failure and not temps: errors.append('recovery evidence not retained')
    if config.read_text() != 'mode: rule\nrules:\n  - MATCH,DIRECT\n': errors.append('configuration altered')
    expected_text = {
        'success': 'SUCCESS:', 'fallback_asset': 'SUCCESS:', 'custom_config': 'SUCCESS:',
        'already_latest': 'Already on the latest', 'api_fail': 'GitHub API request failed',
        'asset_fail': 'Asset download failed', 'sha_mismatch': 'SHA256 mismatch',
        'gzip_bad': 'gzip integrity check failed', 'version_mismatch': 'expected v1.2.3',
        'new_exec_fails': 'New binary could not run', 'config_fail': 'rejected the configuration',
        'config_timeout': 'rejected the configuration', 'missing_digest': 'no usable SHA256',
        'prerelease': 'Refusing a draft/prerelease', 'draft': 'Refusing a draft/prerelease',
        'wrong_asset_url': 'Unexpected asset URL', 'missing_asset': 'asset is unavailable',
        'invalid_json': 'Release validation failed', 'malformed_tag': 'not a stable',
        'size_mismatch': 'Downloaded size does not match', 'newer_local': 'downgrade refused',
        'backup_not_directory': 'Unsafe directory', 'missing_binary': 'Binary must be an existing',
        'read_user_fail': 'Cannot read systemd property User',
        'read_dynamic_user_fail': 'Cannot read systemd property DynamicUser',
        'read_root_dir_fail': 'Cannot read systemd property RootDirectory',
        'read_root_image_fail': 'Cannot read systemd property RootImage',
        'sleep_fail': 'Service did not remain active/running',
        'permission': 'Run as root inside the Debian LXC',
        'wrong_arch': 'Only Linux x86_64 / amd64 is supported',
        'lock_busy': 'Another updater is running',
        'missing_unit': 'Unit not loaded',
        'inactive': 'Service must already be running',
        'unit_user': 'Only a root-run Mihomo unit is supported',
        'chroot': 'DynamicUser / chroot units are not supported',
        'relative_path': 'Paths must be absolute',
        'invalid_timeout': 'health-seconds must be 5..300',
        'wrong_config': 'Service -d differs',
        'wrong_process': 'MainPID executable differs', 'extra_flag': 'no extra flags',
        'clash_environment': 'CLASH_* service environment',
        'hash_filename_escape': 'SUCCESS:', 'backup_corrupt': 'backup checksum failed',
        'restore_corrupt': 'recovery copy checksum failed',
    }.get(case)
    if expected_text and expected_text not in output: errors.append('expected branch was not reached: ' + expected_text)
    results.append({'case': case, 'passed': not errors, 'exit': proc.returncode,
                    'restarts': state['restarts'], 'errors': errors, 'seconds': round(time.time()-start, 2)})
    print(('PASS ' if not errors else 'FAIL ') + case + (': ' + '; '.join(errors) if errors else ''), flush=True)
    if errors: print(output[-3000:], flush=True)

write(AREA / 'results.json', json.dumps(results, indent=2))
passed = sum(r['passed'] for r in results)
print(f'{passed}/{len(results)} scenarios passed', flush=True)
sys.exit(0 if passed == len(results) else 1)
