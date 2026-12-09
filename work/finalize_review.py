"""Refresh delivery hashes after verifying a complete run against the current source."""
import argparse
import hashlib
import json
import re
from pathlib import Path
from tempfile import NamedTemporaryFile

from test_cases import CASES

root = Path(__file__).resolve().parents[1]
parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument('--results-dir', type=Path, default=root / 'work/logic-tests')
area = parser.parse_args().results_dir
results = json.loads((area / 'results.json').read_text(encoding='utf-8'))
if (len(results) != len(CASES) or {item['case'] for item in results} != set(CASES)
        or any(item['passed'] is not True for item in results)):
    raise SystemExit('A complete passing run of all current scenarios is required.')

data = (root / 'update-mihomo.sh').read_bytes()
if b'\r' in data or data.startswith(b'\xef\xbb\xbf'):
    raise SystemExit('Expected LF and UTF-8 without BOM.')
source = data.decode('utf-8')
comments = [s for s in source.splitlines() if s.lstrip().startswith('#') and not s.startswith('#!')]
if not all(re.search(r'[\u4e00-\u9fff]', s) for s in comments):
    raise SystemExit('Expected Chinese explanatory comments.')
lock_line = b'\nLOCK_DIR=/run/mihomo-binary-updater\n'
if data.count(lock_line) != 1:
    raise SystemExit('Cannot identify the lock path for the test fixture.')
fixture = data.replace(lock_line, b'\nLOCK_DIR=$TEST_ROOT/run-lock\n')
for name in CASES:
    if (area / name / 'updater.sh').read_bytes() != fixture:
        raise SystemExit(f'Tested script differs from the current source: {name}')

digest = hashlib.sha256(data).hexdigest()
report_path = root / '测试报告.md'
report = report_path.read_text(encoding='utf-8')
pattern = r'(?m)^当前交付脚本 SHA256：`[0-9a-f]{64}`$'
report, matches = re.subn(pattern, f'当前交付脚本 SHA256：`{digest}`', report)
if matches != 1:
    raise SystemExit('Expected one current delivery hash field in the test report.')

paths = ['update-mihomo.sh', '使用说明.md', '测试报告.md']
payloads = [data, (root / paths[1]).read_bytes(), report.encode('utf-8')]
manifest = ''.join(f'{hashlib.sha256(content).hexdigest()}  {name}\n'
                   for name, content in zip(paths, payloads))
def publish(path, content):
    if path.is_file() and path.read_bytes() == content:
        return
    with NamedTemporaryFile(dir=path.parent, delete=False) as f:
        staged = Path(f.name)
    try:
        staged.write_bytes(content)
        staged.replace(path)
    finally:
        staged.unlink(missing_ok=True)


publish(report_path, payloads[2])
publish(root / 'SHA256SUMS', manifest.encode('utf-8'))
print(f'{len(results)}/{len(CASES)} verified. Script SHA256: {digest}')
