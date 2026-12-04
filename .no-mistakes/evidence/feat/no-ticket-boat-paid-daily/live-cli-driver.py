import json
import os
from pathlib import Path
import shutil
import subprocess
repo = Path.cwd()
base = repo / '.boat-validation/live'
base.mkdir(parents=True)
env = dict(os.environ, FM_HOME=str(base / 'home'), HOME=str(base / 'user'))
for name in ('FM_BOAT_BIN', 'FM_TASK_ID', 'FM_TASK_GENERATION', 'NO_MISTAKES_EXECUTION_REF', 'NO_MISTAKES_EXECUTION_SOCKET', 'FM_ROOT_OVERRIDE', 'FM_STATE_OVERRIDE', 'FM_DATA_OVERRIDE', 'FM_CONFIG_OVERRIDE', 'FM_PROJECTS_OVERRIDE'):
    env.pop(name, None)
config = base / 'home/config/boat-keys'
config.parent.mkdir(parents=True)
(base / 'user').mkdir()
help_result = subprocess.run(['bash', 'bin/fm-boat-run.sh', '--help'], env=env, capture_output=True, text=True, timeout=10)
assert help_result.returncode == 0
assert 'paid_daily_usd' in help_result.stdout and 'paid daily cap reached' in help_result.stdout
report = {'boat_on_PATH': shutil.which('boat'), 'help': help_result.stdout, 'invalid_config': []}
for index, value in enumerate(('0', '-1', 'abc', '', 'NaN', 'inf', '1 paid_daily_usd=2')):
    config.write_text(str(base / 'absent-key') + ' paid_daily_usd=' + value + '\n')
    r = subprocess.run(['bash', 'bin/fm-boat-run.sh', 'run', '--worktree', str(repo / '.boat-validation/cases/paid-account-aggregation-0/work'), '--output', str(base / ('output-' + str(index))), '--', 'true'], env=env, capture_output=True, text=True, timeout=10)
    assert r.returncode == 2, (value, r.returncode, r.stderr)
    report['invalid_config'].append({'value': value, 'exit': r.returncode, 'stderr': r.stderr})
Path('~/.no-mistakes/evidence/01M8ZQF0J9PTZT3FJGR09JBX7X/live-cli.json').write_text(json.dumps(report, indent=2))
print('Real CLI help documents the paid cap. Invalid zero, negative, malformed, empty, nonfinite and duplicate caps refuse with exit 2 before contacting a provider.')
