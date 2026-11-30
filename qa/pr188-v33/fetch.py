"""Waits for the two synthetic image runs of THIS commit, then downloads their artifacts and logs with the job's read-only token."""
import json
import os
import pathlib
import subprocess
import sys
import time

REPO, SHA = os.environ['GITHUB_REPOSITORY'], os.environ['GITHUB_SHA']
OUT = pathlib.Path(os.environ['RUNNER_TEMP']) / 'rblab'
WANTED = {'image': '.github/workflows/pr188-v33-image.yml', 'other': '.github/workflows/pr188-v33-image-other.yml'}


def api(path, binary=False):
    p = subprocess.run(['gh', 'api', f'repos/{REPO}/{path}'], capture_output=True, check=True, timeout=300)
    return p.stdout if binary else json.loads(p.stdout)


def main():
    OUT.mkdir(parents=True, exist_ok=True)
    runs = {}
    for _ in range(240):
        found = api(f'actions/runs?head_sha={SHA}&per_page=50')['workflow_runs']
        runs = {key: r for key, path in WANTED.items() for r in found if r['path'] == path}
        if len(runs) == 2 and all(r['status'] == 'completed' for r in runs.values()):
            break
        time.sleep(15)
    else:
        sys.exit('the image runs did not finish in time')
    bad = {k: r['conclusion'] for k, r in runs.items() if r['conclusion'] != 'success'}
    if bad:
        sys.exit(f'image workflow did not succeed: {bad}')
    summary = {'self': int(os.environ['GITHUB_RUN_ID'])}
    for key, r in runs.items():
        found = [a for a in api(f"actions/runs/{r['id']}/artifacts")['artifacts'] if a['name'] == 'synthetic-pr188-image-62973a82']
        assert len(found) == 1, f'{key}: expected one artifact'
        (OUT / f'{key}.zip').write_bytes(api(f"actions/artifacts/{found[0]['id']}/zip", binary=True))
        (OUT / f'{key}-logs.zip').write_bytes(api(f"actions/runs/{r['id']}/logs", binary=True))
        summary[key] = r['id']
        print(f"{key}: run {r['id']} artifact {found[0]['id']} {found[0]['digest']} {found[0]['size_in_bytes']} bytes")
    (OUT / 'runs.json').write_text(json.dumps(summary))


if __name__ == '__main__':
    main()
