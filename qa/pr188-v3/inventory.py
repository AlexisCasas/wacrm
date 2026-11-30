#!/usr/bin/env python3
"""Describes, member by member, what `docker save` really writes. Runs on a disposable runner with a synthetic build.
Usage: inventory.py <image.tar.gz> <out.json>"""
import hashlib, json, sys, tarfile

members = {}
with tarfile.open(sys.argv[1], 'r:gz') as tar:
    order = []
    for m in tar:
        kind = 'dir' if m.isdir() else 'file' if m.isfile() else 'other'
        data = tar.extractfile(m).read() if m.isfile() else b''
        order.append(m.name)
        members.setdefault(m.name, []).append((kind, data))
doc = lambda n: json.loads(members[n][0][1])
manifest, index = doc('manifest.json'), doc('index.json')
path = lambda d: 'blobs/sha256/' + d.split(':', 1)[1]
image_manifest = doc(path(index['manifests'][0]['digest']))
config = doc(path(image_manifest['config']['digest']))
role = {path(index['manifests'][0]['digest']): 'oci-manifest', path(image_manifest['config']['digest']): 'config'}
for i, layer in enumerate(image_manifest['layers']):
    role.setdefault(path(layer['digest']), f'layer[{i}]')
rows, legacy = [], []
for name, entries in members.items():
    kind, data = entries[0]
    r = {'name': name, 'type': kind, 'bytes': len(data), 'sha256': hashlib.sha256(data).hexdigest() if kind == 'file' else None,
         'copies': len(entries), 'role': role.get(name)}
    if name.startswith('blobs/sha256/') and kind == 'file':
        r['name_matches_digest'] = r['sha256'] == name.rsplit('/', 1)[1]
        if r['role'] is None:
            r['role'] = 'UNREFERENCED'
            try:
                obj = json.loads(data)
                r['json_keys'] = sorted(obj)
                legacy.append({'name': name, 'bytes': len(data), 'content': obj, 'canonical_raw': data.decode()})
            except Exception:
                r['json_keys'] = None
    rows.append(r)
report = {
    'summary': {'members': len(order), 'unique': len(members), 'layers_in_manifest': len(image_manifest['layers']), 'diff_ids': len(config['rootfs']['diff_ids']),
                'unreferenced_blobs': sum(r['role'] == 'UNREFERENCED' for r in rows)},
    'manifest.json': manifest, 'index.json': index, 'oci-layout': doc('oci-layout'),
    'repositories': doc('repositories') if 'repositories' in members else None,
    'oci_manifest': image_manifest,
    'config_without_history': {k: v for k, v in config.items() if k != 'history'},
    'members': rows, 'unreferenced_json': legacy,
}
open(sys.argv[2], 'w').write(json.dumps(report, indent=1) + '\n')
print(json.dumps(report['summary']))
for r in rows:
    print(f"{r['role'] or '-':14} {r['bytes']:>10} {r['name'][:90]} {'' if r.get('name_matches_digest') in (None, True) else 'DIGEST-MISMATCH'}")
