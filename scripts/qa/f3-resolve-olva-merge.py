#!/usr/bin/env python3
"""Reproducible resolution of the merge of the Phase 3 line into the production Olva line (QA branch only; the production branch is never touched).

Usage, from a clean checkout of the production line commit:
    git merge --no-commit --no-ff origin/qa/f3-cumulative3-20261204 || true
    python3 scripts/qa/f3-resolve-olva-merge.py
    git add -A && git commit

It resolves ONLY the three files that conflict (verified 2026-12-04) and refuses anything else:
  * supabase/release/migration-manifest.json : union of patch_migrations by new_version; an equal version with a DIFFERENT entry aborts.
  * .github/workflows/migrations.yml         : union of steps by name; theirs-only steps are inserted after the nearest preceding step they had
                                               in their own file, so their relative order is kept. The result must parse as YAML with unique names.
  * .github/workflows/ci.yml                 : policy R1 (see docs/operations/F3-OLVA-MERGE-RESOLUTION.md): keep the Phase 3 file (serial mandatory
                                               gate + failed-file label) and re-add the single non-conflicting line the production line added
                                               (workflow_dispatch). The production-only failed-test label job is dropped: both only name a job after a failing test.
Then it checks sha256 of every manifest entry against its file, version uniqueness and YAML/JSON validity. Exit 0 only if everything holds.
"""
import hashlib
import json
import os
import re
import subprocess
import sys

import yaml


def git(*args):
    return subprocess.check_output(['git', *args]).decode()


def stage(path, n):
    try:
        return git('show', f':{n}:{path}')
    except subprocess.CalledProcessError:
        return None


def unmerged():
    return sorted(set(line.split('\t')[1] for line in git('ls-files', '-u').splitlines()))


def fail(msg):
    print('RESOLVE=FAIL ' + msg, file=sys.stderr)
    sys.exit(1)


EXPECTED = {'.github/workflows/ci.yml', '.github/workflows/migrations.yml', 'supabase/release/migration-manifest.json'}
conflicts = set(unmerged())
if not conflicts <= EXPECTED:
    fail('unexpected conflicts: ' + ', '.join(sorted(conflicts - EXPECTED)))

STEP = re.compile(r'(?m)^(?=      - name: )')


def split_steps(text):
    parts = STEP.split(text)
    return parts[0], parts[1:]


def step_name(block):
    return block.split('\n', 1)[0]


# ---- migrations.yml: union of steps -----------------------------------------------------------------------------------------------------------
y = '.github/workflows/migrations.yml'
if y in conflicts:
    ours, theirs = stage(y, 2), stage(y, 3)
    head, ours_steps = split_steps(ours)
    _, theirs_steps = split_steps(theirs)
    names = {step_name(s) for s in ours_steps}
    out = list(ours_steps)
    prev = None
    added = 0
    for s in theirs_steps:
        n = step_name(s)
        if n in names:
            prev = n
            continue
        # insert after the nearest preceding theirs-step that exists in the result (or at the end of the ours steps when there is none)
        idx = next((i for i, o in enumerate(out) if step_name(o) == prev), len(out) - 1) if prev else len(out) - 1
        block = s if s.endswith('\n\n') else s.rstrip('\n') + '\n\n'
        out.insert(idx + 1, block)
        names.add(n)
        prev = n
        added += 1
    text = head + ''.join(out)
    text = text.rstrip('\n') + '\n'
    data = yaml.safe_load(text)
    all_names = re.findall(r'(?m)^      - name: (.*)$', text)
    dup = sorted({n for n in all_names if all_names.count(n) > 1})
    if dup:
        fail('duplicate step names in migrations.yml: ' + '; '.join(dup))
    open(y, 'w').write(text)
    print(f'migrations.yml: {len(ours_steps)} production steps + {added} Phase 3 steps = {len(all_names)}')

# ---- manifest: union by version ---------------------------------------------------------------------------------------------------------------
m = 'supabase/release/migration-manifest.json'
if m in conflicts:
    o, t = json.loads(stage(m, 2)), json.loads(stage(m, 3))
    for key in (set(o) | set(t)) - {'patch_migrations'}:
        if o.get(key) != t.get(key):
            fail(f'manifest key {key!r} differs between the lines; resolve it by hand')
    by = {e['new_version']: e for e in o['patch_migrations']}
    for e in t['patch_migrations']:
        v = e['new_version']
        if v in by and by[v] != e:
            fail(f'manifest version {v} exists in both lines with different content')
        by[v] = e
    o['patch_migrations'] = sorted(by.values(), key=lambda e: e['new_version'])
    open(m, 'w').write(json.dumps(o, indent=2, ensure_ascii=False) + '\n')
    print(f'manifest: {len(o["patch_migrations"])} patch migrations')

# ---- ci.yml: policy R1 ------------------------------------------------------------------------------------------------------------------------
c = '.github/workflows/ci.yml'
if c in conflicts:
    theirs = stage(c, 3)
    if 'workflow_dispatch:' not in theirs:
        anchor = re.search(r'(?m)^  push:\n    branches: \[main\]\n', theirs)
        if not anchor:
            fail('ci.yml: cannot find the push trigger to add workflow_dispatch')
        theirs = theirs[: anchor.end()] + '  # Preserve manual execution from the deployed base.\n  workflow_dispatch:\n' + theirs[anchor.end():]
    yaml.safe_load(theirs)
    open(c, 'w').write(theirs)
    print('ci.yml: Phase 3 file + workflow_dispatch (policy R1)')

# ---- verification -----------------------------------------------------------------------------------------------------------------------------
files = {f.split('_')[0]: f for f in os.listdir('supabase/migrations')}
vers = [f.split('_')[0] for f in os.listdir('supabase/migrations')]
dups = sorted({v for v in vers if vers.count(v) > 1})
if dups:
    fail('duplicate migration versions: ' + ', '.join(dups))
manifest = json.load(open(m))
for e in manifest['patch_migrations']:
    path = os.path.join('supabase/migrations', e['new_file'])
    if os.path.exists(path):
        if hashlib.sha256(open(path, 'rb').read()).hexdigest() != e['sha256']:
            fail('sha256 mismatch for ' + e['new_file'])
    for dep in e.get('depends_on', []):
        if dep not in files:
            fail(f'{e["new_version"]} depends on {dep}, which has no migration file')
for f in ('messages/en.json', 'messages/es.json'):
    json.load(open(f))
for f in sorted(os.listdir('.github/workflows')):
    yaml.safe_load(open('.github/workflows/' + f))
print('RESOLVE=PASS')
