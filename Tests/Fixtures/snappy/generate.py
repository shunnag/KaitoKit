#!/usr/bin/env python3
"""Project-owned framed Snappy fixtures written by snzip (kubo/snzip, BSD-2-Clause) and decoded back with it.

The stream format is Google's framing_format.txt (chunk types 0xff / 0x00 / 0x01) around the raw Snappy
format of format_description.txt. KaitoKit decodes Snappy with its own Swift decoder, so snzip is the
independent writer / reader oracle. The chunk list and every masked CRC-32C are also re-checked here with
a CRC-32C written from RFC 3720 (check value 0xE3069283 for "123456789").

Run on a host with Homebrew snzip (`brew install snzip`); the payloads are deterministic.
"""
import base64
import hashlib
import io
import json
import pathlib
import random
import subprocess
import tarfile
import tempfile

SNZIP = '/opt/homebrew/bin/snzip'

root = pathlib.Path(__file__).resolve().parent
rng = random.Random(20261201)

words = ['kaito', 'snappy', 'frame', 'chunk', 'copy', 'literal', 'offset', 'stream', 'archive', 'tar']
lines = []
size = 0
index = 0
while size < 140_000:
    if index % 7 == 0:
        # 1 / 2 / 3 byte periods make copies whose offset is shorter than their length.
        period = (b'a', b'ab', b'xyz')[index % 3]
        line = period * (200 + index % 50) + b'\n'
    else:
        line = (' '.join(rng.choice(words) for _ in range(12)) + '\n').encode()
    lines.append(line)
    size += len(line)
    index += 1
text = b''.join(lines)[:140_000]
random_bytes = bytes(rng.getrandbits(8) for _ in range(12_000))

buffer = io.BytesIO()
with tarfile.open(fileobj=buffer, mode='w', format=tarfile.USTAR_FORMAT) as tar:
    for name, data in (('a.txt', text[:5_000]), ('b.bin', random_bytes[:3_000])):
        info = tarfile.TarInfo(name)
        info.size = len(data)
        info.mtime = 1_600_000_000
        tar.addfile(info, io.BytesIO(data))

cases = {
    'text.sz': text,
    'random.sz': random_bytes,
    'empty.sz': b'',
    'bundle.tar.sz': buffer.getvalue(),
}


def crc32c(data):
    crc = 0xFFFFFFFF
    for byte in data:
        crc ^= byte
        for _ in range(8):
            crc = (crc >> 1) ^ 0x82F63B78 if crc & 1 else crc >> 1
    return crc ^ 0xFFFFFFFF


def masked(crc):
    return ((((crc >> 15) | (crc << 17)) & 0xFFFFFFFF) + 0xA282EAD8) & 0xFFFFFFFF


assert crc32c(b'123456789') == 0xE3069283


def chunks(blob, payload):
    """Lists (type, length) and checks every data chunk's masked CRC-32C against the payload slice."""
    out = []
    cursor = 0
    produced = 0
    while cursor < len(blob):
        kind = blob[cursor]
        length = int.from_bytes(blob[cursor + 1:cursor + 4], 'little')
        body = blob[cursor + 4:cursor + 4 + length]
        assert len(body) == length
        if kind in (0x00, 0x01):
            stored = int.from_bytes(body[:4], 'little')
            if kind == 0x01:
                piece = body[4:]
            else:
                # The uncompressed length is the leading varint of the raw Snappy block.
                n, shift, i = 0, 0, 4
                while True:
                    b = body[i]
                    n |= (b & 0x7F) << shift
                    i += 1
                    if b < 0x80:
                        break
                    shift += 7
                piece = payload[produced:produced + n]
            assert masked(crc32c(piece)) == stored, (kind, cursor)
            produced += len(piece)
        out.append([f'{kind:02x}', length])
        cursor += 4 + length
    assert produced == len(payload)
    return out


usage = subprocess.run([SNZIP, '-h'], capture_output=True, text=True)
version = (usage.stdout + usage.stderr).splitlines()[0].strip()
manifest = {'writer': version + ' (-t framing2)', 'reader': version + ' (-d -t framing2)', 'fixtures': []}
with tempfile.TemporaryDirectory() as tmp:
    for name, data in cases.items():
        source = pathlib.Path(tmp) / 'input'
        source.write_bytes(data)
        blob = subprocess.run([SNZIP, '-c', '-t', 'framing2', str(source)], check=True, capture_output=True).stdout
        packed = pathlib.Path(tmp) / 'input.sz'
        packed.write_bytes(blob)
        decoded = subprocess.run([SNZIP, '-d', '-c', '-t', 'framing2', str(packed)], check=True, capture_output=True).stdout
        assert decoded == data, name
        listing = chunks(blob, data)
        (root / (name + '.b64')).write_bytes(base64.encodebytes(blob))
        manifest['fixtures'].append({
            'file': name + '.b64', 'size': len(blob), 'sha256': hashlib.sha256(blob).hexdigest(),
            'dataSize': len(data), 'dataSHA256': hashlib.sha256(data).hexdigest(),
            'chunks': listing,
        })
(root / 'manifest.json').write_text(json.dumps(manifest, indent=2) + '\n')
print(json.dumps(manifest, indent=2))
