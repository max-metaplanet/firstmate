import ast, json, os, shlex, shutil, subprocess, sys
from pathlib import Path
repo = Path.cwd()
base = repo / '.fm-test-validation' / 'cases'
base.mkdir(parents=True)
fixture = repo / 'tests/fixtures/boat-cli.py'
evidence = Path(__file__).parent
# Reuse only fixture construction and CLI launch helpers. The suite and its
# Python 3.9 import probe are not modified or claimed to have passed.
source = (repo / 'tests/fm-boat-run.test.sh').read_text().split("<<'PY'\n", 1)[1].rsplit('\nPY', 1)[0]
functions = [n for n in ast.parse(source).body if isinstance(n, ast.FunctionDef) and n.name in ('git', 'case', 'launch', 'result', 'empty')]
exec(compile(ast.Module(body=functions, type_ignores=[]), '<fixture-helpers>', 'exec'))
records = json.loads((evidence / 'adapter-transcript.json').read_text())
def drive(name, settings, command, code, kind, remote, output=None, transform=None):
    p, state, env = case(name, settings)
    if transform:
        transformer = p / 'transform.py'
        transformer.write_text("""import json, subprocess, sys
r = subprocess.run(['python3', sys.argv[1], sys.argv[2], *sys.argv[3:]], capture_output=True)
sys.stderr.buffer.write(r.stderr)
args = sys.argv[3:]
frames = [json.loads(line) for line in r.stdout.splitlines()] if args and args[0] == 'exec' else []
""" + transform + r"""
if frames:
    sys.stdout.write(''.join(json.dumps(f) + '\n' for f in frames))
else:
    sys.stdout.buffer.write(r.stdout)
sys.exit(r.returncode)
""")
        (p / 'boat').write_text('#!/bin/sh\nexec python3 ' + shlex.quote(str(transformer)) + ' ' + shlex.quote(str(fixture)) + ' ' + shlex.quote(str(state)) + ' "$@"\n')
    r = launch(p, env, command)
    value = result(p)
    log = (p / 'output/command.log').read_bytes()
    warning_path = p / 'output/boat-cli.log'
    warning = warning_path.read_text() if warning_path.exists() else ''
    calls = [json.loads(line)[0] for line in (state / 'calls.jsonl').read_text().splitlines()]
    record = dict(name=name, command=command, adapter_exit=r.returncode, result=value,
                  command_log=log.decode(errors='replace'), boat_cli_log=warning,
                  creates=calls.count('new'), stdout=r.stdout.decode(errors='replace'), stderr=r.stderr.decode(errors='replace'))
    records.append(record)
    (evidence / 'adapter-transcript.json').write_text(json.dumps(records, indent=2))
    assert (r.returncode, value['kind'], value['remote_exit']) == (code, kind, remote), record
    assert calls.count('new') == 1, record
    if output is not None:
        assert log == output, record
    if settings.get('stream') == 'none':
        assert 'unread support response' in warning, record
    empty(state)
    record['cleanup'] = 'deleted; no remaining VMs'
    (evidence / 'adapter-transcript.json').write_text(json.dumps(records, indent=2))
    print(json.dumps({k:record[k] for k in ('name','adapter_exit','command_log','cleanup')}, ensure_ascii=False), flush=True)

try:
    transform = "if '--stream' in args:\n    frames = [{'type': 'unexpected', 'exitCode': 0}]\n"
    drive('unknown-typed-bare-result', {'stream':'none'}, 'printf output', 74, 'execution-unknown', None, transform=transform)
finally:
    shutil.rmtree(base)
