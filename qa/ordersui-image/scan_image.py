#!/usr/bin/env python3
"""Runs in CI, on the `docker save` archive, BEFORE it is uploaded. Writes scan-report.json and exits 1 on any finding.
Never prints a value. Usage: scan_image.py <image.tar.gz> <report.json>"""
import base64, collections, io, json, re, sys, tarfile

JWT = re.compile(rb'eyJ[A-Za-z0-9_-]{10,}\.eyJ[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,}')
PATTERNS = {'private-key': re.compile(rb'-----BEGIN (?:RSA |EC |OPENSSH )?PRIVATE KEY-----[\r\n]+[A-Za-z0-9+/]{40}'),
            'supabase-secret-key': re.compile(rb'sb_secret_[A-Za-z0-9_-]{20,}'), 'github-token': re.compile(rb'gh[pousr]_[A-Za-z0-9]{36}')}
FILES = re.compile(r'(^|/)\.env(\.(?!example$)[^/]*)?$|\.pem$|\.p12$|\.pfx$|(^|/)id_(rsa|ed25519)$|\.dump$')
SYSTEM = ('etc/ssl/', 'usr/share/ca-certificates/', 'etc/apk/keys/', 'usr/lib/ssl/')


def jwt_role(token):
    try:
        p = token.split(b'.')[1]
        return str(json.loads(base64.urlsafe_b64decode(p + b'=' * (-len(p) % 4))).get('role'))
    except Exception:
        return 'undecodable'


def scan(path):
    findings, roles, count, config_digest = set(), collections.Counter(), 0, None

    def look(data, where):
        for token in JWT.findall(data):
            role = jwt_role(token)
            roles[role] += 1
            if role != 'anon':
                findings.add(f'jwt-role-{role}:{where}')
        for kind, rx in PATTERNS.items():
            if rx.search(data):
                findings.add(f'{kind}:{where}')

    with tarfile.open(path, 'r|gz') as outer:
        for m in outer:
            if not m.isfile():
                continue
            data = outer.extractfile(m).read()
            if m.name == 'manifest.json':
                config_digest = 'sha256:' + json.loads(data)[0]['Config'].rsplit('/', 1)[1]
            try:
                with tarfile.open(fileobj=io.BytesIO(data), mode='r:*') as layer:
                    for f in layer:
                        if not f.isfile():
                            continue
                        count += 1
                        if FILES.search(f.name) and not f.name.startswith(SYSTEM):
                            findings.add(f'private-file:{f.name}')
                        look(layer.extractfile(f).read(), f.name)
            except tarfile.ReadError:
                look(data, 'metadata/' + m.name[-12:])
    if not count:
        findings.add('nothing-scanned')
    return {'result': 'PASS' if not findings else 'FAIL', 'config_digest': config_digest, 'findings': sorted(findings), 'files': count, 'jwt_roles': dict(roles)}


if __name__ == '__main__':
    report = scan(sys.argv[1])
    open(sys.argv[2], 'w').write(json.dumps(report, indent=2) + '\n')
    print(json.dumps(report, indent=2))
    sys.exit(0 if report['result'] == 'PASS' else 1)
