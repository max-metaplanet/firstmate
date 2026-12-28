import json, random, runpy
from pathlib import Path
repo = Path.cwd()
base = repo / '.fm-test-validation'
api = runpy.run_path(str(repo / 'bin/fm-boat-run.py'))

def decode(frames):
    boat = api['Boat'](base, base, None)
    boat.call = lambda *args, **kwargs: ''.join(json.dumps(frame) + '\n' for frame in frames).encode()
    return boat.command('vm_fixture', ['true'])

for name in ('stdout', 'stderr'):
    frames = [{'type': name, 'data': '\ufffd', 'nextOffset': 3},
              {'type': 'exit', 'exitCode': 0, 'stdoutOffset': 0, 'stderrOffset': 0}]
    frames[-1][name + 'Offset'] = 3
    assert decode(frames) == ('\ufffd'.encode() if name == 'stdout' else b'')
    for raw_size in (1, 2, 3):
        raw_frames = [dict(frame) for frame in frames]
        raw_frames[0]['nextOffset'] = raw_size
        raw_frames[1][name + 'Offset'] = raw_size
        assert decode(raw_frames) == ('\ufffd'.encode() if name == 'stdout' else b'')
        raw_frames.insert(1, {'type': name, 'data': 'ok', 'nextOffset': raw_size + 2})
        raw_frames[-1][name + 'Offset'] = raw_size + 2
        assert decode(raw_frames) == ('\ufffdok'.encode() if name == 'stdout' else b'')
    invalid = []
    for index, field in ((0, 'nextOffset'), (1, 'stdoutOffset'), (1, 'stderrOffset')):
        for value in (None, False, True, 0.0, 3.0, '3', -1, 7):
            changed = [dict(frame) for frame in frames]
            changed[index][field] = value
            invalid.append(changed)
        changed = [dict(frame) for frame in frames]
        del changed[index][field]
        invalid.append(changed)
    changed = [dict(frame) for frame in frames]
    changed[0]['nextOffset'] = 7
    changed[1][name + 'Offset'] = 7
    invalid.append(changed)
    changed = [dict(frame) for frame in frames]
    changed[0]['nextOffset'] = 0
    invalid.append(changed)
    for raw_size in (1, 3):
        changed = [dict(frame) for frame in frames]
        changed[0]['nextOffset'] = raw_size
        changed[1][name + 'Offset'] = raw_size + 4
        invalid.append(changed)
        changed = [dict(frame) for frame in frames]
        changed[0]['nextOffset'] = raw_size
        changed[1][name + 'Offset'] = raw_size + 6
        changed.insert(1, {'type': name, 'data': 'ok', 'nextOffset': raw_size + 6})
        invalid.append(changed)
    for changed in invalid:
        try:
            decode(changed)
        except api['Failure']:
            continue
        raise AssertionError(('accepted unproven stream continuity', name, changed))
assert decode([{'type': 'exit', 'exitCode': 0, 'stdoutOffset': 0, 'stderrOffset': 0}]) == b''
assert decode([{'exitCode': 0, 'stdout': 'blocking', 'stderr': ''}]) == b'blocking'
assert decode([{'exitCode': 0}]) == b''
assert decode([{'exitCode': 0, 'stdout': '0'}]) == b'0'
print('ok - both streams validate raw byte offsets and final totals after lossy decoding')

for seed in range(100):
    rng = random.Random(seed)
    chunks = [''.join(rng.choice('a\n"\u00e9\u2028\U0001f6a2') for _ in range(rng.randint(1, 8)))
              for _ in range(rng.randint(1, 6))]
    frames, sent = [{'type': 'attached', 'processId': 7}], 0
    for chunk in chunks:
        sent += len(chunk.encode())
        frames.append({'type': 'stdout', 'data': chunk, 'nextOffset': sent})
    frames.append({'type': 'exit', 'exitCode': 0, 'stdoutOffset': sent, 'stderrOffset': 0})
    assert decode(frames) == ''.join(chunks).encode(), (seed, frames)
    lost = rng.randrange(1, len(frames))
    try:
        decode(frames[:lost] + frames[lost + 1:])
    except api['Failure']:
        continue
    raise AssertionError(('accepted a response missing a frame', seed, lost, frames))
print('ok - split Boat output round-trips and a response missing any frame is refused')

