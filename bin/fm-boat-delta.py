"""Optional transfer of an exact Firstmate tar stream through a heavy-run base."""

import base64
import gzip
import hashlib
import io
import json
import os
from pathlib import Path
import re
import subprocess
import tarfile
import time
from datetime import datetime


BRIDGE = r'''
const fs = require('fs');
const lib = process.argv[1];
const {readRecord, savedBases} = require(lib + '/backends');
const {nameReason, contentReason, SCAN_LIMIT} = require(lib + '/screen');
const {repo, listing, names, changes} = JSON.parse(fs.readFileSync(0, 'utf8'));
const rows = readRecord({}).filter(row => row.repo === repo);

if (changes && changes.some(encoded => {
  const data = Buffer.from(encoded, 'base64').subarray(0, SCAN_LIMIT);
  return !data.subarray(0,8192).includes(0) && contentReason(data.toString('utf8'));
})) process.exit(3);
const valid = listing ? savedBases(JSON.stringify(listing), rows) : rows.filter(r => !r.retiredAt)
  .sort((a,b) => Date.parse(b.recordedAt) - Date.parse(a.recordedAt));
const snapshots = valid.flatMap(b => {
  const matches = rows.filter(r => r.name === b.name);
  if (matches.length !== 1 || (listing && listing.named.filter(s => s.name === b.name).length !== 1)) return [];
  const {name,main,commit,snapshotId,sourceSandboxId,createdAt,recordedAt} = matches[0];
  return [{name,main,commit,snapshotId,sourceSandboxId,createdAt,recordedAt}];
});
process.stdout.write(JSON.stringify(names ? names.filter(n => nameReason(n)) : snapshots));
'''


class Unavailable(ValueError):
    pass


def heavy_run(home, repo, **request):
    registry = home / '.local/state/heavy-run/bases.json'
    info = registry.lstat()
    if not registry.is_file() or registry.is_symlink() or info.st_uid != os.getuid() or info.st_mode & 0o022:
        raise Unavailable('untrusted base registry')
    directory = home / '.local/share/heavy-run'
    launcher = (directory / 'heavy-run').read_text()
    pin = re.search(r'^pin=(.+)$', launcher, re.M)
    if not pin or not re.fullmatch(re.escape(str(directory)) + r'/pin-[\w.-]+', pin[1]):
        raise Unavailable('unknown heavy-run installation')
    lib = Path(pin[1]) / 'tools/heavy-run/lib'
    commit = re.search(r' rev-parse HEAD\)" = ([0-9a-f]{40})', launcher)
    if not commit or subprocess.check_output(['/usr/bin/git', '-C', pin[1], 'rev-parse', 'HEAD'],
                                             timeout=5, stderr=subprocess.DEVNULL).strip() != commit[1].encode():
        raise Unavailable('unverified heavy-run pin')
    data = subprocess.run([home / '.local/bin/node', '-e', BRIDGE, lib],
                          input=json.dumps(dict(repo=str(repo), **request)).encode(),
                          env={'HOME': str(home), 'PATH': '/usr/bin:/bin'}, cwd=home,
                          capture_output=True, timeout=12, check=True)
    return json.loads(data.stdout)


def fresh(row, now):
    main, commit = row['main'], row['commit']
    if not all(isinstance(row.get(k), str) and row[k] for k in
               ('name', 'createdAt', 'recordedAt', 'sourceSandboxId', 'snapshotId')):
        return False
    if not all(isinstance(s, str) and re.fullmatch('[0-9a-f]{40}', s) for s in (main, commit)):
        return False
    prefix = f'heavy-run-{main[:12]}-{commit[:12]}'
    return row['name'] in (prefix, prefix + '-pnpm') and all(
        0 <= now - datetime.fromisoformat(row[k].replace('Z', '+00:00')).timestamp() < 48 * 3600
        for k in ('createdAt', 'recordedAt'))


def objects(git, root, rev):
    entries = git(root, '--no-replace-objects', 'ls-tree', '-rz', '--full-tree', rev)
    blobs = {}
    for entry in entries.split(b'\0'):
        if entry:
            meta, name = entry.split(b'\t', 1)
            mode, kind, oid = meta.split()
            if kind == b'blob' and mode in (b'100644', b'100755'):
                blobs[os.fsdecode(name)] = oid.decode()
    return blobs


def pack(archive, dest, blobs, published, inline_names):
    changes, spans = [], []
    with gzip.open(archive, 'rb') as f:
        raw = f.read()
    with tarfile.open(fileobj=io.BytesIO(raw), mode='r:') as tar:
        names = tar.getnames()
        if len(names) != len(set(names)):
            raise Unavailable('duplicate archive member')
        inline = set(inline_names(names))
        for m in tar:
            if m.issym():
                changes.append(base64.b64encode(os.fsencode(m.linkname)).decode())
                continue
            if not m.isfile():
                raise Unavailable('unsupported archive entry')
            data = memoryview(raw)[m.offset_data:m.offset_data + m.size]
            h = hashlib.sha1(b'blob %d\0' % m.size)
            h.update(data)
            oid = h.hexdigest()
            if m.name in inline or oid not in published:
                changes.append(base64.b64encode(data[:2 << 20]).decode())
            if m.name not in inline and m.size and blobs.get(m.name) == oid:
                spans.append((m.offset_data, m.size, oid))
    if not spans:
        raise Unavailable('no usable base members')
    with gzip.open(dest, 'wb', compresslevel=1) as out:
        out.write(json.dumps(spans, separators=(',', ':')).encode() + b'\n')
        pos = 0
        for offset, size, oid in spans:
            out.write(memoryview(raw)[pos:offset])
            pos = offset + size
        out.write(memoryview(raw)[pos:])
    return hashlib.sha256(raw).hexdigest(), len(inline), changes


class Delta:
    def __init__(self, home, root, git, archive, directory):
        self.home = home
        self.repo = (root / os.fsdecode(git(root, 'rev-parse', '--git-common-dir')).strip()).resolve()
        if self.repo != home / 'core/.git':
            raise Unavailable('not a core worktree')
        rows = heavy_run(home, self.repo)
        self.row = next((r for r in rows if fresh(r, time.time())), None)
        if not self.row:
            raise Unavailable('no recent recorded core snapshot')
        blobs = objects(git, root, self.row['main'])
        published = set(objects(git, root, 'refs/remotes/origin/main').values())
        self.directory = directory
        path = directory / 'source.tar.gz'
        self.tree, self.inline_count, changes = pack(
            archive, path, blobs, published, lambda names: heavy_run(home, self.repo, names=names))
        if self.row not in heavy_run(home, self.repo, changes=changes):
            raise Unavailable('snapshot changed during packing')
        self.size = path.stat().st_size
        if self.size >= archive.stat().st_size:
            raise Unavailable('delta is no smaller')
        self.digest = hashlib.sha256(path.read_bytes()).hexdigest()
        self.selected = False
        self.result = {}

    def registry_stamp(self):
        info = (self.home / '.local/state/heavy-run/bases.json').lstat()
        return info.st_dev, info.st_ino, info.st_ctime_ns

    def still_current(self, stamp):
        return stamp == self.registry_stamp() and fresh(self.row, time.time())

    def select(self, boat):
        self.selected = False
        if boat.account.environment not in ('', 'base'):
            return False
        listing = boat.call('snapshots', '--json', timeout=10)
        if not isinstance(listing, dict) or not isinstance(listing.get('named'), list):
            return False
        self.selected = (self.row in heavy_run(self.home, self.repo, listing=listing)
                         and fresh(self.row, time.time()))
        return self.selected

    def restore(self, boat, vm, remote):
        status = boat.command(vm, ['python3', '-c', RESTORE, remote, self.digest, self.row['commit'], self.tree],
                              remote_timeout=120, timeout=140).strip()
        if status == b'verified':
            return None
        return {b'delta-check': 'delta-check', b'base-check': 'base-check',
                b'tree-check': 'tree-check'}.get(status, 'restore')

    def clean(self, boat, vm, remote, failed):
        home = str(Path(remote).parent)
        boat.command(vm, ['python3', '-c', CLEAN, home], remote_timeout=90, timeout=110)
        if failed:
            boat.command(vm, ['bash', '-ec', 'rm -rf -- "$1"; test ! -e "$1"', 'reset', remote])


CLEAN = r'''
import os, shutil, sys
from pathlib import Path
home = Path(sys.argv[1])
for name in ('.heavy-run-base.git', 'heavy-run-warm', 'heavy-run', 'push', 'node_modules',
             '.pnpm-store', '.npm', '.cache', '.local/share/pnpm', '.local/state/pnpm',
             '.local/share/heavy-run', '.local/share/corepack', '.config/pnpm', '.bun/install/cache'):
    path = home / name
    if path.parent.resolve() != path.parent:
        raise ValueError('unsafe cache directory')
    if path.is_symlink() or path.is_file():
        path.unlink()
    elif path.exists():
        shutil.rmtree(path)
    if os.path.lexists(path):
        raise ValueError('base cleanup failed')
'''


RESTORE = r'''
import gzip, hashlib, json, os, stat, subprocess, sys, tarfile
from pathlib import Path
def reject(kind):
    print(kind)
    sys.exit(0)


job = Path(sys.argv[1])
base = job.parent / '.heavy-run-base.git'
patch = job / 'source.tar.gz'
if base.is_symlink() or job.is_symlink() or hashlib.sha256(patch.read_bytes()).hexdigest() != sys.argv[2]:
    reject('delta-check')
git = ['git', '--no-replace-objects', '--git-dir=' + str(base)]
if subprocess.check_output(git + ['rev-parse', 'refs/heads/main']).decode().strip() != sys.argv[3]:
    reject('base-check')
raw = job / 'source.tar'
with gzip.open(patch, 'rb') as src, raw.open('xb') as dst:
    spans = json.loads(src.readline())
    requests = b''.join(oid.encode() + b'\n' for _, _, oid in spans)
    batch = subprocess.check_output(git + ['cat-file', '--batch'], input=requests)
    pos = 0
    for offset, size, oid in spans:
        dst.write(src.read(offset - dst.tell()))
        header = ('%s blob %d\n' % (oid, size)).encode()
        if not batch.startswith(header, pos):
            raise ValueError('missing base object')
        pos += len(header)
        dst.write(memoryview(batch)[pos:pos+size])
        pos += size + 1
    dst.write(src.read())
if hashlib.sha256(raw.read_bytes()).hexdigest() != sys.argv[4]:
    reject('tree-check')
root = job / 'source'
root.mkdir()
subprocess.run(['tar', 'xf', str(raw), '-C', str(root)], check=True)
with tarfile.open(raw, 'r:') as tar:
    expected = set()
    for m in tar:
        p = root / m.name
        expected.add(p)
        expected.update(parent for parent in p.parents if root in parent.parents)
        info = p.lstat()
        if m.issym():
            if not stat.S_ISLNK(info.st_mode) or os.readlink(p) != m.linkname:
                reject('tree-check')
        elif (not stat.S_ISREG(info.st_mode) or info.st_mode & 0o777 != m.mode & 0o777
              or p.read_bytes() != tar.extractfile(m).read()):
            reject('tree-check')
    if set(root.rglob('*')) != expected:
        reject('tree-check')
raw.unlink()
patch.unlink()
print('verified')
'''
