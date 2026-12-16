#!/usr/bin/env python3
"""Compares the EFFECTIVE workflows (parsed jobs, steps, triggers), not their text, of the merged tree against the two parents:
production Olva line and Phase 3 cumulative. Every job and step of either parent must exist, identical, in the merged tree, except the items
listed in ALLOWED_DROPS (policy R1, docs/operations/F3-OLVA-MERGE-RESOLUTION.md). Exit 0 only if nothing else is lost or altered.
Usage: python3 scripts/qa/f3-verify-effective-workflows.py <production-rev> <phase3-rev>   (merged tree = working directory)"""
import json, os, subprocess, sys
import yaml

prod = sys.argv[1]
extra = sys.argv[3:]  # further Phase 3 parents (each one is checked separately; e.g. the audit-kit PR #261)
ALLOWED_DROPS = {
    # production line, replaced by the Phase 3 mandatory serial gate (both only label a failing test; the suite and its blocking stay)
    ('ci.yml', 'job', 'diagnose'),
    ('ci.yml', 'step', 'check', 'Test'),
    ('ci.yml', 'step', 'check', 'Summarize failed test titles (no test data or secrets)'),
}
# A job a parent runs unconditionally may be narrowed ONLY with exactly this condition, and only while its replacement workflow exists.
RESCOPED_JOBS = {
    ('flow01-late-reply-qa.yml', 'regression'): ("github.head_ref != 'integ/f3-prod-line-20261208'", 'f3-flow-engine-regression.yml'),
}

# The production commit a job compares against may be moved forward as production itself moves (the pinned commit must stay a production
# commit; nothing else in that env may change). (workflow, job) -> the env keys that may differ.
PINNED_ENV_KEYS = {
    ('flow01-late-reply-qa.yml', 'regression'): {'PRODUCTION_SHA'},
}

# The one step whose command may differ from production: it compares on branches that only ADD migrations (each side applies its own set).
PINNED_STEP_RUN = {
    ('flow01-late-reply-qa.yml', 'regression', 'Production commit checkout (same dependencies, no new migrations in this branch)'): (
        'set -euo pipefail\n'
        'git merge-base --is-ancestor "$PRODUCTION_SHA" HEAD\n'
        'git diff --quiet "$PRODUCTION_SHA" HEAD -- package.json package-lock.json\n'
        '# migrations may only be ADDED (each side applies its own set); none that production has is edited or removed\n'
        'test -z "$(git diff --no-renames --name-status "$PRODUCTION_SHA" HEAD -- supabase/migrations | grep -v \'^A\' || true)"\n'
        'git worktree add --detach "$RUNNER_TEMP/base" "$PRODUCTION_SHA"\n'
        'ln -s "$PWD/node_modules" "$RUNNER_TEMP/base/node_modules"\n'
    ),
}

def same_env(wf, jn, a, b):
    allowed = PINNED_ENV_KEYS.get((wf, jn), set())
    strip = lambda e: {k: v for k, v in (e or {}).items() if k not in allowed}
    return strip(a) == strip(b)

def show(rev, path):
    try:
        return subprocess.check_output(['git', 'show', f'{rev}:{path}'], stderr=subprocess.DEVNULL).decode()
    except subprocess.CalledProcessError:
        return None

def parse(text):
    d = yaml.safe_load(text)
    if 'on' not in d and True in d:
        d['on'] = d.pop(True)
    return d

def steps(job):
    return {s.get('name') or s.get('uses') or s.get('run', '')[:60]: s for s in job.get('steps', [])}

def listing(rev):
    out = subprocess.check_output(['git', 'ls-tree', '--name-only', rev, '.github/workflows/']).decode().split()
    return [os.path.basename(p) for p in out]

problems, checked = [], {'workflows': 0, 'jobs': 0, 'steps': 0}
for label, rev in [('production', prod)] + [('phase3', r) for r in sys.argv[2:3]] + [('phase3-extra', r) for r in extra]:
    for wf in listing(rev):
        checked['workflows'] += 1
        mine = '.github/workflows/' + wf
        if not os.path.exists(mine):
            problems.append(f'{label}: workflow {wf} is missing in the merged tree'); continue
        parent, merged = parse(show(rev, mine)), parse(open(mine).read())
        # triggers: the merged workflow must run on every event the parent did
        pt, mt = parent.get('on') or {}, merged.get('on') or {}
        for ev in (pt if isinstance(pt, dict) else {e: None for e in ([pt] if isinstance(pt, str) else pt)}):
            if ev not in (mt if isinstance(mt, dict) else {e: None for e in ([mt] if isinstance(mt, str) else mt)}):
                problems.append(f'{label}: {wf} lost the trigger {ev}')
        for jn, job in (parent.get('jobs') or {}).items():
            checked['jobs'] += 1
            if jn not in (merged.get('jobs') or {}):
                if (wf, 'job', jn) not in ALLOWED_DROPS:
                    problems.append(f'{label}: {wf} lost job {jn}')
                continue
            mj = merged['jobs'][jn]
            if job.get('if') != mj.get('if'):
                condition, replacement = RESCOPED_JOBS.get((wf, jn), (None, None))
                if condition is None or mj.get('if') != condition or not os.path.exists('.github/workflows/' + replacement):
                    problems.append(f'{label}: {wf} job {jn} changed if')
            for k in ('runs-on', 'needs', 'timeout-minutes', 'permissions', 'strategy', 'services', 'env'):
                if k == 'env' and same_env(wf, jn, job.get(k), mj.get(k)):
                    continue
                if job.get(k) != mj.get(k) and (wf, 'job', jn) not in ALLOWED_DROPS:
                    problems.append(f'{label}: {wf} job {jn} changed {k}')
            ms = steps(mj)
            for sn, st in steps(job).items():
                checked['steps'] += 1
                if sn not in ms:
                    if (wf, 'step', jn, sn) not in ALLOWED_DROPS:
                        problems.append(f'{label}: {wf}/{jn} lost step "{sn}"')
                    continue
                for k in ('run', 'uses', 'with', 'env', 'if', 'shell', 'timeout-minutes', 'continue-on-error', 'working-directory'):
                    if k == 'run' and PINNED_STEP_RUN.get((wf, jn, sn)) == ms[sn].get(k):
                        continue
                    if st.get(k) != ms[sn].get(k):
                        problems.append(f'{label}: {wf}/{jn} step "{sn}" changed {k}')
print(json.dumps(checked))
if problems:
    print('EFFECTIVE_WORKFLOWS=FAIL')
    for p in problems: print('  ' + p)
    sys.exit(1)
print('EFFECTIVE_WORKFLOWS=PASS (every job, step and trigger of both parents is present and identical, except the documented R1 drops)')
