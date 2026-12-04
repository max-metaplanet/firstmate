import ast
import json
import os
from pathlib import Path
import sys
repo = Path.cwd()
base = repo / '.boat-validation/cases'
base.mkdir(parents=True)
os.environ['CASE_ROOT'] = str(base)
for name in ('FM_TASK_ID', 'FM_TASK_GENERATION', 'NO_MISTAKES_EXECUTION_REF', 'NO_MISTAKES_EXECUTION_SOCKET'):
    os.environ.pop(name, None)
os.environ['GIT_CONFIG_GLOBAL'] = '/dev/null'
os.environ['GIT_CONFIG_NOSYSTEM'] = '1'
sys.argv = [str(repo / 'tests/fm-boat-run.test.sh'), str(repo)]
source = (repo / 'tests/fm-boat-run.test.sh').read_text().split("<<'PY'\n", 1)[1].rsplit('\nPY', 1)[0]
tree = ast.parse(source)
helpers = [n for n in tree.body if isinstance(n, (ast.Import, ast.ImportFrom, ast.FunctionDef))]
assignments = [n for n in tree.body if isinstance(n, ast.Assign) and any(isinstance(t, ast.Name) and t.id in ('repo', 'base', 'fixture') for t in n.targets)]
exec(compile(ast.Module(body=[*helpers, *assignments], type_ignores=[]), str(repo / 'tests/fm-boat-run.test.sh'), 'exec'))
start = source.index('for paid_index in (0, 1):')
end = source.index("if sys.argv[2:] == ['--paid-account-aggregation']:", start)
exec(compile(source[start:end], 'paid-account-aggregation', 'exec'))
start = source.index('help_text = subprocess.run', source.index('def configure_paid'))
end = source.index('seed = 20261203', start)
exec(compile(source[start:end], 'paid-admission-focused', 'exec'))
evidence = Path('~/.no-mistakes/evidence/01M8ZQF0J9PTZT3FJGR09JBX7X/paid-product-outputs.json')
outputs = {}
for case_dir in sorted(base.iterdir()):
    outputs[case_dir.name] = {
        'results': {str(p.relative_to(case_dir)): json.loads(p.read_text()) for p in case_dir.glob('*/result.json')},
        'daily': {str(p.relative_to(case_dir)): json.loads(p.read_text()) for p in case_dir.glob('home/state/boat-offload/daily*.json')}
    }
evidence.write_text(json.dumps({'provider': 'simulated Boat CLI, not live', 'cases': outputs}, indent=2))
print('Captured runner result.json and persisted daily accounting with a simulated provider.')
