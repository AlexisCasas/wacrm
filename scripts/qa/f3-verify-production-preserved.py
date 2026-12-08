#!/usr/bin/env python3
"""Proves the Phase 3 integration keeps the CURRENT production line (the revision in supabase/release/f3-production-line.txt).
  1. HEAD contains that revision;
  2. no production file is deleted and no production migration is modified;
  3. the production files that are modified are exactly those in supabase/release/f3-approved-edits.json, and each removes exactly the
     lines listed there (additions are free; workflows are also checked step by step by f3-verify-effective-workflows.py);
  4. message catalogues lose or change no production key; the migration manifest keeps every production entry unchanged.
`--print` writes the current edits in the approved-list format, for a person to review before committing it."""
import json, subprocess, sys

prod = open('supabase/release/f3-production-line.txt').read().strip()
LIST = 'supabase/release/f3-approved-edits.json'
CATALOGUES = ('messages/en.json', 'messages/es.json', 'messages/ko.json')
MANIFEST = 'supabase/release/migration-manifest.json'

def sh(*a):
    return subprocess.check_output(a, text=True)

def changed(kind):
    return sh('git', 'diff', '--no-renames', '--name-only', f'--diff-filter={kind}', prod, 'HEAD').split()

def removed_lines(path):
    d = sh('git', 'diff', '--no-renames', '-U0', prod, 'HEAD', '--', path).splitlines()
    return [l[1:] for l in d if l.startswith('-') and not l.startswith('--- ')]

def flat(d, p=''):
    out = {}
    for k, v in d.items():
        out.update(flat(v, p + k + '.') if isinstance(v, dict) else {p + k: v})
    return out

modified = [p for p in changed('MT') if p not in CATALOGUES and p != MANIFEST]
actual = {p: removed_lines(p) for p in modified}
if '--print' in sys.argv:
    print(json.dumps(actual, indent=2, ensure_ascii=False))
    sys.exit(0)

problems = []
if subprocess.call(['git', 'merge-base', '--is-ancestor', prod, 'HEAD']) != 0:
    problems.append(f'HEAD does not contain the production revision {prod}')
if changed('D'):
    problems.append('production files deleted: ' + ', '.join(changed('D')))
migrations = [p for p in changed('MT') if p.startswith('supabase/migrations/')]
if migrations:
    problems.append('production migrations modified: ' + ', '.join(migrations))

approved = json.load(open(LIST))
for p in sorted(set(actual) - set(approved)):
    problems.append(f'{p}: modified without an approved entry')
for p in sorted(set(approved) - set(actual)):
    problems.append(f'{p}: approved entry for a file that is no longer modified')
for p in sorted(set(actual) & set(approved)):
    if actual[p] != approved[p]:
        problems.append(f'{p}: removes {len(actual[p])} production lines, the approved list has {len(approved[p])} (or other ones)')

for path in CATALOGUES:
    before = flat(json.loads(sh('git', 'show', f'{prod}:{path}')))
    after = flat(json.load(open(path)))
    bad = [k for k in before if after.get(k) != before[k]]
    if bad:
        problems.append(f'{path}: production keys lost or changed: {bad[:5]}')

key = 'patch_migrations'
before = {e['new_version']: e for e in json.loads(sh('git', 'show', f'{prod}:{MANIFEST}'))[key]}
after = {e['new_version']: e for e in json.load(open(MANIFEST))[key]}
bad = [v for v, e in before.items() if after.get(v) != e]
if bad:
    problems.append('manifest entries lost or changed: ' + ', '.join(bad))

print(f'production {prod[:8]}: {len(changed("A"))} files added, {len(changed("MT"))} modified, {len(changed("D"))} deleted')
if problems:
    print('PRODUCTION_PRESERVED=FAIL')
    for x in problems:
        print('  ' + x)
    sys.exit(1)
print('PRODUCTION_PRESERVED=PASS')
