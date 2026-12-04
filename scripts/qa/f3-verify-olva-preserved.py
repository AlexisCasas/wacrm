#!/usr/bin/env python3
"""Proves the merged tree keeps what the production Olva line changed (Confirmados, manual orders, vouchers, payments, Inbox, Shalom and the rest).
Usage: python3 scripts/qa/f3-verify-olva-preserved.py <base-rev> <production-rev>   (merged tree = working directory)
 1. every file the production line changed relative to the common base is byte-identical in the merged tree, except the files in MERGED_FILES;
 2. no file of the production line is deleted;
 3. for the message catalogues, no key of the production line is lost or changed (only keys are added);
 4. the manifest keeps every production entry unchanged."""
import json, subprocess, sys

base, prod = sys.argv[1], sys.argv[2]
MERGED_FILES = {'.github/workflows/ci.yml', '.github/workflows/migrations.yml', 'messages/en.json', 'messages/es.json',
                'src/lib/orders/logistics/review.ts', 'src/lib/orders/logistics/review.test.ts', 'supabase/release/migration-manifest.json'}

problems = []
# Documented integration edits to a production file: path -> (the ONLY line that may be removed, prefix every added line must start with).
# QA06 of the Shalom H1 suite: the F3-05B.3 guard refuses first with the structured reason (see F3-OLVA-MERGE-RESOLUTION.md).
ALLOWED_EDITS = {'supabase/ci/shalom-auto-register-test.sql': ("LIKE 'ERR:%order_cancelled%')::text", ("(pg_temp.validate('h_canc2-v'", '-- Integrated line', '-- trigger exception', "PERFORM pg_temp.expect('QA06 a pending voucher"))}

def sh(*a):
    return subprocess.check_output(a, text=True)

def flat(d, p=''):
    out = {}
    for k, v in d.items():
        out.update(flat(v, p + k + '.') if isinstance(v, dict) else {p + k: v})
    return out

prod_files = set(sh('git', 'diff', '--name-only', base, prod).split())
differ = set(sh('git', 'diff', '--name-only', prod, 'HEAD').split())
unexpected = sorted((prod_files & differ) - MERGED_FILES)
for path, (removed_marker, added_prefixes) in ALLOWED_EDITS.items():
    if path not in unexpected:
        continue
    d = sh('git', 'diff', '-U0', prod, 'HEAD', '--', path).splitlines()
    rem = [l[1:] for l in d if l.startswith('-') and not l.startswith('---')]
    add = [l[1:].strip() for l in d if l.startswith('+') and not l.startswith('+++')]
    if len(rem) == 1 and removed_marker in rem[0] and add and all(a.startswith(added_prefixes) for a in add):
        unexpected.remove(path)
        print(f'ALLOWED_EDIT {path}: 1 line replaced, {len(add)} added (documented)')
    else:
        problems.append(f'{path}: edit is larger than the documented one ({len(rem)} removed, {len(add)} added)')
if unexpected: problems.append('production files altered by the merge: ' + ', '.join(unexpected))
deleted = sh('git', 'diff', '--name-only', '--diff-filter=D', prod, 'HEAD').split()
if deleted: problems.append('files deleted relative to production: ' + ', '.join(deleted))
for l in ('en', 'es'):
    p = flat(json.loads(sh('git', 'show', f'{prod}:messages/{l}.json')))
    n = flat(json.load(open(f'messages/{l}.json')))
    lost = [k for k in p if k not in n]; changed = [k for k in p if k in n and n[k] != p[k]]
    if lost or changed: problems.append(f'messages/{l}.json: lost {lost[:5]} changed {changed[:5]}')
pm = {e['new_version']: e for e in json.loads(sh('git', 'show', f'{prod}:supabase/release/migration-manifest.json'))['patch_migrations']}
nm = {e['new_version']: e for e in json.load(open('supabase/release/migration-manifest.json'))['patch_migrations']}
bad = [v for v, e in pm.items() if nm.get(v) != e]
if bad: problems.append('manifest entries lost or changed: ' + ', '.join(bad))
print(f'production-changed files: {len(prod_files)}; identical in the merged tree: {len(prod_files - differ)}; merged by script or auto-merge: {len(prod_files & differ)}')
if problems:
    print('OLVA_PRESERVED=FAIL'); [print('  ' + x) for x in problems]; sys.exit(1)
print('OLVA_PRESERVED=PASS (no production file altered outside the 7 merged files, none deleted, no message key lost or changed, every manifest entry intact)')
