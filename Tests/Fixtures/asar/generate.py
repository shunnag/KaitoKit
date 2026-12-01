#!/usr/bin/env python3
"""Project-owned Electron ASAR fixtures written by the official @electron/asar CLI (MIT) and extracted back with it.

`app.asar` holds files, an empty file, an executable, a SHA-256 integrity record per file, one file
packed with `--unpack '*.node'` and four symbolic links (root level, nested into a sibling subtree,
into the parent directory and to a directory). `asar extract` is the independent reader oracle: the
SHA-256 of every extracted file and the `readlink` value of every extracted link go into
manifest.json, next to the raw `link` values of the JSON header (root-relative in ASAR).
`root-link.asar` stores a link to the package root, for which asar writes an empty `link` value.

Usage (needs node; the CLI is installed into a scratch prefix):
    npm install --prefix /tmp/asar-cli --cache /tmp/asar-npm-cache @electron/asar@4.3.4
    python3 Tests/Fixtures/asar/generate.py /tmp/asar-cli/node_modules/.bin/asar
"""
import base64
import hashlib
import json
import os
import pathlib
import random
import struct
import subprocess
import sys
import tempfile

root = pathlib.Path(__file__).resolve().parent
asar = sys.argv[1]
rng = random.Random(20261201)


def header(blob):
    # Chromium Pickle: u32 4, u32 header pickle size, u32 payload size, u32 JSON length, JSON.
    size_payload, header_size, payload_size, json_size = struct.unpack_from('<4I', blob, 0)
    assert size_payload == 4 and payload_size + 4 <= header_size and json_size + 4 <= payload_size
    return json.loads(blob[16:16 + json_size])


def links_in(node, prefix=''):
    out = {}
    for name, child in sorted(node.get('files', {}).items()):
        path = prefix + name
        if 'files' in child:
            out.update(links_in(child, path + '/'))
        elif 'link' in child:
            out[path] = child['link']
    return out


def build(tree, links, mode_755):
    for rel, data in tree.items():
        path = src / rel
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_bytes(data)
        os.utime(path, (1_600_000_000, 1_600_000_000))
    for rel in mode_755:
        os.chmod(src / rel, 0o755)
    for rel, target in links.items():
        path = src / rel
        path.parent.mkdir(parents=True, exist_ok=True)
        os.symlink(target, path)


version = subprocess.run([asar, '--version'], check=True, capture_output=True, text=True).stdout.strip()
manifest = {'writer': f'@electron/asar {version} (asar pack)', 'reader': f'@electron/asar {version} (asar extract)', 'fixtures': []}
with tempfile.TemporaryDirectory() as tmp:
    tmp = pathlib.Path(tmp).resolve()

    # app.asar
    src = tmp / 'app'
    util = ''.join(f'export const value{i} = {rng.randrange(1_000_000)};\n' for i in range(120)).encode()
    tree = {
        'package.json': b'{"name":"kaito-asar-fixture","version":"1.0.0","main":"index.js"}\n',
        'index.js': b"console.log('kaito asar fixture');\n",
        'lib/util.js': util,
        'lib/empty.txt': b'',
        'bin/run.sh': b'#!/bin/sh\necho kaito\n',
        'node_modules/foo/package.json': b'{"name":"foo","bin":"bin/foo.js"}\n',
        'node_modules/foo/bin/foo.js': b"module.exports = 'foo';\n",
        'data/blob.bin': bytes(rng.getrandbits(8) for _ in range(70_000)),
        'native/addon.node': bytes(range(256)) * 4,
    }
    links = {
        'alias.js': 'index.js',
        'node_modules/.bin/foo': '../foo/bin/foo.js',
        'lib/up.js': '../index.js',
        'lib/foo-dir': '../node_modules/foo',
    }
    build(tree, links, ['bin/run.sh'])
    archive = tmp / 'app.asar'
    subprocess.run([asar, 'pack', str(src), str(archive), '--unpack', '*.node'], check=True)
    out = tmp / 'app-out'
    # asar extract reads the --unpack file from app.asar.unpacked next to the archive.
    subprocess.run([asar, 'extract', str(archive), str(out)], check=True)
    blob = archive.read_bytes()
    files, extracted_links = {}, {}
    for path in sorted(out.rglob('*')):
        rel = path.relative_to(out).as_posix()
        if path.is_symlink():
            extracted_links[rel] = os.readlink(path)
        elif path.is_file():
            files[rel] = {'size': path.stat().st_size, 'sha256': hashlib.sha256(path.read_bytes()).hexdigest(),
                          'executable': bool(path.stat().st_mode & 0o100)}
    for rel, data in tree.items():
        assert files[rel]['sha256'] == hashlib.sha256(data).hexdigest(), rel
    (root / 'app.asar.b64').write_bytes(base64.encodebytes(blob))
    manifest['fixtures'].append({
        'file': 'app.asar.b64', 'size': len(blob), 'sha256': hashlib.sha256(blob).hexdigest(),
        'command': "asar pack app app.asar --unpack '*.node'",
        'unpacked': ['native/addon.node'],
        'files': files,
        'headerLinks': links_in(header(blob)),
        'extractedLinks': extracted_links,
        'sourceLinks': links,
    })

    # root-link.asar
    src = tmp / 'rooted'
    build({'lib/x.txt': b'x\n'}, {'lib/root': '..'}, [])
    archive = tmp / 'root-link.asar'
    subprocess.run([asar, 'pack', str(src), str(archive)], check=True)
    blob = archive.read_bytes()
    result = subprocess.run([asar, 'extract', str(archive), str(tmp / 'rooted-out')], capture_output=True, text=True)
    (root / 'root-link.asar.b64').write_bytes(base64.encodebytes(blob))
    manifest['fixtures'].append({
        'file': 'root-link.asar.b64', 'size': len(blob), 'sha256': hashlib.sha256(blob).hexdigest(),
        'command': 'asar pack rooted root-link.asar',
        'headerLinks': links_in(header(blob)),
        'sourceLinks': {'lib/root': '..'},
        'asarExtractExitCode': result.returncode,
    })
(root / 'manifest.json').write_text(json.dumps(manifest, indent=2) + '\n')
print(json.dumps(manifest, indent=2))
