#!/usr/bin/env python3
"""Focused rehearsal of kit V3.3: provenance and build-configuration gate, load/deploy against incomplete and unhealthy states,
observe -> human approval -> activate, one rollback. Real Docker, real PostgreSQL/PostgREST/Auth/Storage, synthetic data.
Runs as root, ONLY on a disposable GitHub-hosted runner (lab.py refuses anything else). No server is contacted."""
import base64
import hashlib
import importlib.util
import io
import json
import os
import pathlib
import re
import shutil
import subprocess
import sys
import threading
import time
import zipfile

import lab
import synth

sys.dont_write_bytecode = True
lab.JWT_SECRET, lab.ANON, lab.SERVICE = synth.secret(), synth.token('anon'), synth.token('service_role')

import world  # noqa: E402  (must come after the synthetic keys are set)
from world import APP, BACKUPS, IDS, KIT, PG, counts_sql, data_digest, expect, foreign, kit, query, psql, seal  # noqa: E402
from lab import BASE_SHA, BASE_TAG, CAND_SHA, CAND_TAG, EV, LIVE, WORK, docker, log, result, sh, state_of, wait  # noqa: E402

HERE = pathlib.Path(__file__).resolve().parent
WS = pathlib.Path(os.environ['GITHUB_WORKSPACE'])
PF = 'wacrm-preflight-62973a82'
E = {}
OTHER_WORKFLOW = {**world.IMAGE_WORKFLOW, 'name': 'PR188 V33 rehearsal image with OTHER configuration (SYNTHETIC, must be rejected)',
                  'path': '.github/workflows/pr188-v33-image-other.yml'}


def sha(path):
    return hashlib.sha256(pathlib.Path(path).read_bytes()).hexdigest()


def image_id(ref):
    p = sh('docker', 'image', 'inspect', '-f', '{{.Id}}', ref, check=False)
    return p.stdout.strip() if p.returncode == 0 else None


def snapshot():
    return (docker('ps', '-a', '--no-trunc', '--format', '{{.ID}} {{.Names}} {{.State}}'), image_id(CAND_TAG), image_id(BASE_TAG),
            query('select count(*) from public.order_integration_settings'))


def refused(title, args, must):
    """The command fails, says exactly why, and changes no container, image tag or settings row."""
    before = snapshot()
    rc, out = kit(*args, name=title)
    missing = [m for m in must if m not in out]
    changed = snapshot() != before
    lines = [x for x in out.splitlines() if x.startswith(('FAIL', 'ABORT'))]
    result(title, rc != 0 and 'ABORT' in out and not missing and not changed,
           f'exit={rc} ' + ' || '.join(lines)[-420:] + (f' | MISSING {missing}' if missing else '') + (' | STATE CHANGED' if changed else ''))


def load_args(zip_path, run_id, execute=True):
    return ('load', '--artifact', str(zip_path), '--run-id', str(run_id)) + (('--execute',) if execute else ())


def kit_module():
    spec = importlib.util.spec_from_file_location('kit_under_test', KIT / 'kit.py')
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


def set_env(key, value):
    """Rewrites one line of the lab .env.local; returns the original text."""
    path = APP / '.env.local'
    original = path.read_text()
    lines = [f'{key}={value}' if x.startswith(key + '=') else x for x in original.splitlines()]
    path.write_text('\n'.join(lines) + '\n')
    return original


def relabel(source, target, build_config):
    """A real artifact whose manifest declares another build configuration (checksums recomputed)."""
    with zipfile.ZipFile(source) as z:
        files = {n: z.read(n) for n in z.namelist()}
    manifest = json.loads(files['manifest.json'])
    manifest['build_config'] = build_config
    files['manifest.json'] = json.dumps(manifest).encode()
    names = ('image.tar.gz', 'manifest.json', 'scan-report.json')
    files['SHA256SUMS'] = ''.join(f'{hashlib.sha256(files[n]).hexdigest()}  {n}\n' for n in names).encode()
    with zipfile.ZipFile(target, 'w') as z:
        for name, data in files.items():
            z.writestr(name, data)


def gateway_up():
    sh('docker', 'start', 'gw', check=False)
    wait(lambda: lab.http(LIVE, '/api/health/ready') == '200', 'application ready again', 120)


# ------------------------------------------------------------------ 1 and 2: provenance and build configuration
def provenance_and_config():
    runs = json.loads((WORK / 'runs.json').read_text())
    good, other = WORK / 'image.zip', WORK / 'other.zip'
    refused('provenance: a run of the other workflow', load_args(good, runs['other']), ["the run is not the production image workflow: ['name', 'path'] differ"])
    refused('provenance: an unfinished run of another workflow (this one)', load_args(good, runs['self']), ['the run is not the production image workflow', 'status'])
    refused('provenance: a run that does not exist', load_args(good, 1), ['GitHub could not be queried'])
    refused('provenance: another zip with the good run', load_args(other, runs['image']), ['artifact zip digest differs'])
    altered = WORK / 'altered.zip'
    data = bytearray(good.read_bytes())
    data[len(data) // 2] ^= 0xFF
    altered.write_bytes(bytes(data))
    refused('provenance: one byte changed in the zip', load_args(altered, runs['image']), ['artifact zip digest differs'])
    for local in ('build/pr188-image.yml', 'build/scan_image.py'):
        original = (KIT / local).read_text()
        (KIT / local).write_text(original + '\n# local change\n')
        seal(E)
        refused(f'provenance: the run used a file that differs from the kit ({local})', load_args(good, runs['image']), ['differs from the audited file in this kit'])
        (KIT / local).write_text(original)
        seal(E)
    for key, value, field in (('NEXT_PUBLIC_SUPABASE_URL', 'https://supabase.changed.test', 'supabase_url'),
                              ('NEXT_PUBLIC_SITE_URL', 'https://crm.changed.test', 'site_url'),
                              ('NEXT_PUBLIC_SUPABASE_ANON_KEY', synth.token('anon', 'another-commit'), 'anon_key_sha256'),
                              ('NEXT_PUBLIC_APP_LOCALE', 'en', 'app_locale')):
        original = set_env(key, value)
        refused(f'environment: {key} differs from the build', load_args(good, runs['image']), [f"declared build configuration differs from production: ['{field}']"])
        (APP / '.env.local').write_text(original)

    # a really wrong image whose provenance IS valid for the expected workflow: only the build configuration can stop it
    kept = (KIT / 'build' / 'pr188-image.yml').read_text()
    shutil.copy(WS / OTHER_WORKFLOW['path'], KIT / 'build' / 'pr188-image.yml')
    seal({**E, 'image_workflow': OTHER_WORKFLOW})
    refused('wrong image with valid provenance: rejected for its build configuration', load_args(other, runs['other']),
            ["declared build configuration differs from production: ['supabase_url']"])
    (KIT / 'build' / 'pr188-image.yml').write_text(kept)
    seal(E)

    mod = kit_module()
    want = mod.production_build_config(E['env_file'])

    def verify(zip_path):
        try:
            mod.Kit(KIT).verify_artifact(str(zip_path), 'sha256:' + sha(zip_path))
            return 'ACCEPTED'
        except mod.Abort as exc:
            return str(exc)

    answer = verify(good)
    result('compiled content: the real build carries the expected Supabase URL, site URL and only the expected key', answer == 'ACCEPTED', answer)
    lying = WORK / 'lying.zip'
    relabel(other, lying, want)
    answer = verify(lying)
    result('compiled content: wrong image with a manifest that lies', answer == "the compiled application does not contain production's Supabase URL", answer)
    for key, value, message in (('NEXT_PUBLIC_SITE_URL', 'https://never-compiled.qa.test', "the compiled application does not contain production's site URL"),
                                ('NEXT_PUBLIC_SUPABASE_ANON_KEY', synth.token('anon', 'another-commit'), "the compiled application carries a key other than production's anon key")):
        original = set_env(key, value)
        relabel(good, lying, mod.production_build_config(E['env_file']))
        answer = verify(lying)
        result(f'compiled content: declaration matches the environment but the compiled {key} does not', answer == message, answer)
        (APP / '.env.local').write_text(original)
    result('after every rejection: no candidate image and no protecting container', image_id(CAND_TAG) is None and sh('docker', 'inspect', PF, check=False).returncode != 0, '')


# ------------------------------------------------------------------ 6: cost of verifying the compiled content
def timed(args):
    start = time.time()
    p = subprocess.Popen(args, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
    out = p.stdout.read()
    _, status, usage = os.wait4(p.pid, 0)
    p.returncode = os.waitstatus_to_exitcode(status)
    return {'exit': p.returncode, 'wall_s': round(time.time() - start, 1), 'cpu_user_s': round(usage.ru_utime, 1), 'cpu_system_s': round(usage.ru_stime, 1),
            'max_rss_mb': round(usage.ru_maxrss / 1024)}, out


def measurements():
    good = WORK / 'image.zip'
    with zipfile.ZipFile(good) as z:
        archive = z.read('image.tar.gz')
        sizes = {'zip_mb': round(good.stat().st_size / 1e6, 1), 'image_tar_gz_mb': round(len(archive) / 1e6, 1)}
    info = {'nproc': os.cpu_count(), 'mem_total_gb': round(int(pathlib.Path('/proc/meminfo').read_text().split()[1]) / 1e6, 1),
            'cpu': next((x.split(':', 1)[1].strip() for x in pathlib.Path('/proc/cpuinfo').read_text().splitlines() if x.startswith('model name')), '?'),
            'python': sys.version.split()[0], **sizes}
    del archive
    runs = {}
    base = [sys.executable, '-B', '-I', str(HERE / 'measure.py'), str(KIT / 'kit.py'), str(good)]
    for label, prefix in (('normal', []), ('one_cpu_nice19', ['taskset', '-c', '0', 'nice', '-n', '19'])):
        runs[label] = [timed(prefix + base)[0] for _ in range(3)]
        result(f'measure: verification completes ({label})', all(r['exit'] == 0 for r in runs[label]), json.dumps(runs[label]))
    IDS['measure'] = {'runner': info, 'verify_artifact': runs}
    (EV / 'measurements.json').write_text(json.dumps(IDS['measure'], indent=2))
    log('MEASURE|' + json.dumps(info))


# ------------------------------------------------------------------ 3: load against incomplete and unhealthy states
def backup_and_migration():
    refused('order: deploy before backup, migration and load', ('deploy', '--execute'), ['guards of pre-deploy did not pass', 'FAIL  candidate_image', 'FAIL  backup'])
    expect('setup: backup', ('backup', '--execute'), 'BACKUP=')
    expect('setup: migration', ('migrate', '--execute'), 'MIGRATED')


def load_states():
    runs = json.loads((WORK / 'runs.json').read_text())
    good = WORK / 'image.zip'
    args = load_args(good, runs['image'])
    refused('order: deploy before load', ('deploy', '--execute'), ['guards of pre-deploy did not pass', 'FAIL  candidate_image'])
    docker('stop', '-t', '5', 'gw')
    refused('load: refused while production is not ready (gateway down)', args, ['guards of pre-load did not pass', 'FAIL  healthy'])
    gateway_up()
    before = snapshot()
    expect('load: dry-run', load_args(good, runs['image'], execute=False), 'DRY-RUN')
    result('load: dry-run loaded and created nothing', snapshot() == before, '')
    metrics, out = timed([sys.executable, '-B', '-I', str(KIT / 'kit.py'), *args])
    (EV / 'load-output.log').write_text(out)
    result('load: real, from the verified artifact', metrics['exit'] == 0 and 'LOADED' in out and image_id(CAND_TAG) is not None, json.dumps(metrics))
    IDS.setdefault('measure', {})['load_execute_command'] = metrics
    (EV / 'measurements.json').write_text(json.dumps(IDS['measure'], indent=2))
    loaded = image_id(CAND_TAG)
    IDS['loaded'] = loaded
    docker('tag', CAND_TAG, 'qa-keep:candidate')
    docker('tag', BASE_TAG, 'qa-keep:base')
    protector = lambda: sh('docker', 'inspect', '-f', '{{.Image}} {{.State.Running}}', PF, check=False).stdout.strip()
    before = snapshot()
    expect('load: verified second run is a no-op', args, 'ALREADY LOADED')
    result('load: no-op changed nothing', snapshot() == before, '')

    docker('rm', PF)
    expect('load: missing protecting container is not "already loaded" (dry-run)', load_args(good, runs['image'], execute=False), 'DRY-RUN: would load the verified image (or finish a partial load)')
    expect('load: missing protecting container is recreated', args, 'LOADED sha256')
    result('load: protector holds the loaded image and is stopped', protector() == f'{loaded} false', protector())

    docker('rm', PF)
    docker('create', '--name', PF, '--network', 'none', BASE_TAG)
    refused('load: protector holding another image', args, ['the protecting container holds another image'])
    docker('rm', '-f', PF)
    docker('run', '-d', '--name', PF, '--network', 'none', '--entrypoint', 'sleep', CAND_TAG, 'infinity')
    refused('load: protector running', args, ['the protecting container is running'])
    docker('rm', '-f', PF)
    expect('load: finish after the protector was removed', args, 'LOADED sha256')

    docker('tag', 'qa-keep:candidate', BASE_TAG)
    refused('load: rollback tag moved to another image', args, ['CRITICAL: the rollback tag'])
    docker('tag', 'qa-keep:base', BASE_TAG)

    (KIT / 'state' / 'candidate-image.json').unlink()
    expect('load: missing record is verified and written again', args, 'LOADED sha256')
    result('load: record restored', json.loads((KIT / 'state' / 'candidate-image.json').read_text())['docker_id'] == loaded, '')

    docker('tag', 'qa-keep:base', CAND_TAG)
    refused('load: candidate tag holds another image', args, ['already exists with another id; not overwriting it'])
    docker('tag', 'qa-keep:candidate', CAND_TAG)
    expect('load: verified again after restoring the tag', args, 'ALREADY LOADED')


# ------------------------------------------------------------------ 3: deploy against incomplete and unhealthy states
def live_is(revision):
    return state_of(LIVE, '{{index .Config.Labels "org.opencontainers.image.revision"}}') == revision


def candidates():
    return [n for n in docker('ps', '-a', '--format', '{{.Names}}').split() if n.startswith('wacrm-app-cand-')]


def deploy_states():
    docker('stop', '-t', '5', 'gw')
    refused('deploy: refused while production is not ready (gateway down)', ('deploy', '--execute'), ['guards of pre-deploy did not pass', 'FAIL  healthy'])
    gateway_up()
    extra = 'wacrm-app-cand-20261201T000000Z'
    docker('run', '-d', '--name', extra, '--network', 'none', '--label', 'com.docker.compose.project=wacrm-cand-leftover', '--label', 'com.docker.compose.service=app',
           '--entrypoint', 'sleep', BASE_TAG, 'infinity')
    refused('deploy: refused with a leftover second instance running', ('deploy', '--execute'), ['guards of pre-deploy did not pass', 'FAIL  no_partial_state'])
    docker('rm', '-f', extra)
    wait(lambda: state_of(LIVE, '{{.State.Health.Status}}') == 'healthy', 'base healthy', 180)
    before = snapshot()
    expect('deploy: real dry-run of deploy.sh', ('deploy',), 'DRY-RUN OK')
    result('deploy: dry-run changed nothing', snapshot() == before, '')

    # the candidate never becomes ready: the database gateway dies as soon as the candidate container appears
    def cut():
        for _ in range(3000):
            if candidates():
                sh('docker', 'kill', 'gw', check=False)
                return
            time.sleep(0.1)

    digest, others_before = data_digest(), [x for x in foreign() if not x.startswith('gw ')]
    watcher = threading.Thread(target=cut, daemon=True)
    watcher.start()
    rc, out = kit('deploy', '--execute', name='deploy with a candidate that never becomes ready')
    watcher.join(timeout=5)
    gateway_up()
    result('deploy: candidate never ready -> kit fails and says not to retry',
           rc != 0 and 'candidate never became ready' in out and 'deploy failed. Do not retry' in out, f'exit={rc} tail={out.strip()[-300:]}')
    result('deploy: after that failure the base still serves, no candidate is left, data and other services untouched',
           live_is(BASE_SHA) and not candidates() and data_digest() == digest and [x for x in foreign() if not x.startswith('gw ')] == others_before,
           f'candidates={candidates()}')
    expect('deploy: rollback plan after the failed deploy finds nothing to do', ('rollback-app',), 'NOTHING TO DO')
    wait(lambda: state_of(LIVE, '{{.State.Health.Status}}') == 'healthy', 'base healthy', 180)

    expect('deploy: real', ('deploy', '--execute'), 'DEPLOYED with the cutoff still NULL')
    result('deploy: candidate revision is live', live_is(CAND_SHA), '')
    wait(lambda: state_of(LIVE, '{{.State.Health.Status}}') == 'healthy', 'candidate healthy', 180)
    expect('deploy: verified second run is a no-op', ('deploy', '--execute'), 'ALREADY DEPLOYED')

    previous = [n for n in docker('ps', '-a', '--format', '{{.Names}}').split() if n.startswith(LIVE + '-prev-')]
    result('deploy: exactly one parked previous container', len(previous) == 1, str(previous))
    docker('start', previous[0])
    refused('already-deployed is not accepted: previous instance running', ('deploy', '--execute'), ['its state is NOT verified', 'FAIL  no_partial_state'])
    docker('stop', '-t', '10', previous[0])
    docker('stop', '-t', '5', 'gw')
    refused('already-deployed is not accepted: application not ready', ('deploy', '--execute'), ['its state is NOT verified', 'FAIL  healthy'])
    gateway_up()
    docker('tag', 'qa-keep:base', CAND_TAG)
    refused('already-deployed is not accepted: candidate tag replaced', ('deploy', '--execute'), ['its state is NOT verified', 'FAIL  candidate_image'])
    docker('tag', 'qa-keep:candidate', CAND_TAG)
    docker('stop', '-t', '10', LIVE)
    refused('already-deployed is not accepted: application stopped', ('deploy', '--execute'), ['its state is NOT verified', 'FAIL  healthy'])
    docker('start', LIVE)
    wait(lambda: state_of(LIVE, '{{.State.Health.Status}}') == 'healthy', 'candidate healthy', 180)
    expect('deploy: verified again once everything is restored', ('deploy', '--execute'), 'ALREADY DEPLOYED')


# ------------------------------------------------------------------ 4: observe -> approval -> activate
def window_status():
    complete, detail, code = kit_module().Kit(KIT).observation_status()
    return complete, detail, code


def samples():
    f = KIT / 'state' / 'observations.jsonl'
    return len(f.read_text().splitlines()) if f.is_file() else 0


def collect_window(title):
    """Real samples 65 s apart until the window is complete (expected: 4 samples)."""
    for n in range(1, 8):
        rc, out = kit('observe', '--execute', name=f'{title} sample {n}')
        complete, detail, code = window_status()
        log(f'{title}: sample {n} exit={rc} {detail}')
        if complete or rc != 0:
            break
        time.sleep(65)
    result(f'{title}: window completes with good samples', complete and rc == 0, detail)
    return code


def approval(code, reviewed=True, who='Persona sintetica'):
    lines = ([E['approval_reviewed_line']] if reviewed else []) + [f"{E['approval_code_prefix']} {code}"] + ([f'Aprobado por: {who}'] if who else ['Aprobado por:'])
    (KIT / 'state' / 'OBSERVATION-APPROVAL.txt').write_text('\n'.join(lines) + '\n')


def cutoffs():
    return query("select account_id || '|' || (confirmed_orders_visible_from at time zone 'UTC') from public.order_integration_settings where confirmed_orders_visible_from is not null")


NO_WINDOW = ['guards of pre-activate did not pass', 'FAIL  observation_window', 'FAIL  human_approval']


def window_is_void():
    complete, detail, _ = window_status()
    return not complete and 'no good observation sample' in detail, detail


def dead_webhook(mark):
    psql(f"insert into public.whatsapp_webhook_inbox (payload_sha256, payload, state) values (repeat('{mark}', 64), '{{}}'::jsonb, 'dead')")


def observe_and_activate():
    activate = ('activate', '--execute')
    (KIT / 'state' / 'OWNER-CONFIRMATION.txt').write_text('\n'.join(E['owner_confirmation_lines']) + '\n')  # synthetic owner, synthetic account
    dead_webhook('0')  # an OLD failure: it exists before any window and must not block
    refused('activate: refused without any observation', activate, NO_WINDOW)
    expect('observe: dry-run', ('observe',), 'DRY-RUN')
    result('observe: dry-run records nothing', samples() == 0, f'{samples()} samples')
    expect('observe: first real sample, with an old dead webhook present', ('observe', '--execute'), 'SAMPLE GOOD')
    approval(window_status()[2])
    refused('activate: refused with a short window even if approved', activate, NO_WINDOW)
    docker('stop', '-t', '5', 'dentalpin-caddy-1')
    expect('observe: proxy down is a BAD sample', ('observe', '--execute'), 'the proxy cannot reach the application', code=1)
    docker('start', 'dentalpin-caddy-1')
    result('observe: the BAD sample voids the window', *window_is_void())
    wait(lambda: sh('curl', '--noproxy', '*', '-s', '-o', '/dev/null', '--max-time', '5', '--resolve', 'crm.globaltechup.com:443:127.0.0.1', 'https://crm.globaltechup.com/login', check=False).returncode == 0, 'public route back', 60)
    (KIT / 'state' / 'OBSERVATION-APPROVAL.txt').unlink()
    collect_window('observe')

    # defect 3: an unreadable database is a recorded BAD sample; the approved window is not reused
    approval(window_status()[2])
    count = samples()
    docker('pause', 'supabase-db')
    rc, out = kit('observe', '--execute', name='observe with the database paused')
    docker('unpause', 'supabase-db')
    result('defect 3: unreadable database -> command fails and a BAD sample is recorded', rc != 0 and 'observation sample BAD' in out and samples() == count + 1,
           f'exit={rc} samples {count}->{samples()} ' + out.strip()[-200:])
    result('defect 3: the earlier window is void', *window_is_void())
    wait(lambda: lab.http(LIVE, '/api/health/ready') == '200', 'ready after unpause', 120)
    refused('defect 3: the earlier approval cannot activate', activate, NO_WINDOW)
    collect_window('defect 3 recovery: a new window')

    code = window_status()[2]
    refused('activate: refused without a fresh approval', activate, ['FAIL  human_approval', 'no approval for the CURRENT observation code'])
    (KIT / 'state' / 'OBSERVATION-APPROVAL.txt').unlink()
    refused('activate: refused without written approval', activate, ['FAIL  human_approval', 'OBSERVATION-APPROVAL.txt is missing'])
    approval(code, reviewed=False)
    refused('activate: refused without the review line', activate, ['FAIL  human_approval', 'the review line is missing'])
    approval(code, who='')
    refused('activate: refused without a named approver', activate, ['FAIL  human_approval', 'no named approver'])
    approval(code)
    expect('observe: one more sample after the approval', ('observe', '--execute'), 'SAMPLE GOOD')
    refused('activate: refused with the code of an earlier window', activate, ['FAIL  human_approval', 'no approval for the CURRENT observation code'])

    # failures right before activating void the window; the repaired state needs a new one
    approval(window_status()[2])
    docker('stop', '-t', '5', 'gw')
    refused('activate: a failure right before activating is refused', activate, ['a failure appeared before activating'])
    gateway_up()
    result('activate: that failure voided the window', *window_is_void())
    refused('activate: still refused once the application is healthy again', activate, NO_WINDOW)
    collect_window('recovery after the gateway failure')

    approval(window_status()[2])
    dead_webhook('a')  # defect 1: a NEW failure after the approval
    refused('defect 1: a new dead webhook right before activating is refused', activate, ['a failure appeared before activating', 'counters grew within the window'])
    result('defect 1: that failure voided the window', *window_is_void())
    collect_window('defect 1 recovery: the same dead rows, a new window')

    approval(window_status()[2])
    before = data_digest()
    kept = samples()
    expect('activate: dry-run with approval', ('activate',), 'DRY-RUN')
    result('activate: no cutoff after the dry-run', cutoffs() == '', cutoffs())
    expect('activate: real', activate, 'ACTIVATED')
    result('activate: exactly the authorised account and instant; no record changed', cutoffs() == f"{IDS['account']}|2026-11-29 05:00:00" and data_digest() == before, '')
    result('activate: a good last look does not change the approved window', samples() == kept, f'{kept}->{samples()}')
    expect('activate: second run is a no-op', activate, 'ALREADY ACTIVE')
    expect('deactivate: real', ('deactivate', '--execute'), 'FILTER OFF')
    result('deactivate: cutoff NULL, data unchanged', cutoffs() == '' and data_digest() == before, '')


def late_sample():
    """Defect 2: an interruption voids the affected window only."""
    time.sleep(E['max_observation_gap_minutes'] * 60 + 10)
    expect('defect 2: the late sample opens a new window', ('observe', '--execute'), 'observed 0 min of')
    time.sleep(65)
    collect_window('defect 2 recovery: punctual samples complete the new window')


# ------------------------------------------------------------------ 5: one rollback after the kit's own load and deploy
def rollback_regression():
    others, before = foreign(), data_digest()
    expect('rollback: plan', ('rollback-app',), 'DRY-RUN')
    expect('rollback: real, after the V3.3 load and deploy', ('rollback-app', '--execute'), 'ROLLED BACK')
    result('rollback: base release serving and ready; data and other services untouched',
           live_is(BASE_SHA) and lab.http(LIVE, '/api/health/ready') == '200' and data_digest() == before and foreign() == others, '')
    expect('rollback: second run does nothing', ('rollback-app', '--execute'), 'NOTHING TO DO')


# ------------------------------------------------------------------ 7: nothing sensitive in logs, outputs or the artifact
def zip_text(path):
    with zipfile.ZipFile(path) as z:
        return ''.join(z.read(n).decode('utf-8', 'replace') for n in z.namelist() if not n.endswith('/'))


def forms(token):
    """The token as printed, its signature and payload alone, and base64 of it."""
    _, payload, signature = token.split('.')
    return [token, payload, signature, base64.b64encode(token.encode()).decode()]


def leak_checks():
    jwt = re.compile(r'eyJ[A-Za-z0-9_-]{10,}\.eyJ[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,}')
    logs = {k: zip_text(WORK / f'{k}-logs.zip') for k in ('image', 'other')}
    for name, text in logs.items():
        result(f'leaks: the {name} workflow log was really read and the key was masked in it', 'ANON_KEY_GATE=PASS' in text and '***' in text, f'{len(text)} characters')
        found = [i for i, form in enumerate(forms(lab.ANON)) if form in text]
        result(f'leaks: no form of the build key and no token in the {name} workflow log', not found and not jwt.search(text), f'forms={found}')
    secrets_ = {'anon': lab.ANON, 'service_role': lab.SERVICE, 'jwt_secret': lab.JWT_SECRET, 'db_password': PG}
    with zipfile.ZipFile(WORK / 'image.zip') as z:
        metadata = z.read('manifest.json').decode() + z.read('scan-report.json').decode()
    outputs = {'kit output': ''.join(p.read_text(errors='replace') for p in (EV / 'kit-output.log', EV / 'load-output.log', KIT / 'state' / 'journal.jsonl', KIT / 'state' / 'observations.jsonl') if p.is_file()),
               'manifest and scan report': metadata,
               'image configuration and history': sh('docker', 'image', 'inspect', 'qa-keep:candidate').stdout + sh('docker', 'history', '--no-trunc', 'qa-keep:candidate').stdout,
               'evidence directory': ''.join(p.read_text(errors='replace') for p in EV.rglob('*') if p.is_file())}
    for where, text in outputs.items():
        found = sorted(k for k, v in secrets_.items() if v in text)
        result(f'leaks: no key, secret or password in {where}', not found and not jwt.search(text), f'found={found} tokens={len(jwt.findall(text))}')


# ------------------------------------------------------------------
def prepare():
    ws = str(WS)
    sh('git', 'config', '--global', '--add', 'safe.directory', ws)
    src = WORK / 'src-base'
    src.mkdir()
    sh('bash', '-c', f'git -C "{ws}" archive {BASE_SHA} | tar -x -C "{src}"')
    for commit in (BASE_SHA, CAND_SHA):
        lab.TREES[commit] = sh('git', '-C', ws, 'rev-parse', f'{commit}^{{tree}}').stdout.strip()
    # base release only: the candidate arrives through the artifact and the kit
    docker('build', '--provenance=false', '--build-arg', 'NEXT_PUBLIC_SUPABASE_URL=https://supabase.qa.test', '--build-arg', f'NEXT_PUBLIC_SUPABASE_ANON_KEY={lab.ANON}',
           '--build-arg', 'NEXT_PUBLIC_SITE_URL=https://crm.qa.test', '--build-arg', 'NEXT_PUBLIC_APP_LOCALE=es', '--label', f'org.opencontainers.image.revision={BASE_SHA}',
           '--label', f'io.wacrm.source-tree={lab.TREES[BASE_SHA]}', '-t', BASE_TAG, str(src), timeout=1500)
    sh('bash', '-c', f'docker save {BASE_TAG} | gzip -1 > "{WORK}/images.tar.gz"')
    lab.switch_to_containerd_store()
    world.backend()
    world.synthetic_data()
    (KIT / 'sql' / 'counts_and_fingerprint.sql').write_text(counts_sql())  # synthetic account: the real file is not published
    world.application_and_proxy()
    shutil.copy(WS / world.IMAGE_WORKFLOW['path'], KIT / 'build' / 'pr188-image.yml')
    shutil.copy(WS / world.IMAGE_WORKFLOW['scanner_path'], KIT / 'build' / 'scan_image.py')
    E.update(world.configure_kit())
    for net in ('edge_proxy', 'lab_back'):
        result(f'isolation: network {net} is internal', docker('network', 'inspect', '-f', '{{.Internal}}', net) == 'true', '')


def main():
    if os.geteuid() != 0:
        sys.exit('run with sudo -E')
    EV.mkdir(parents=True, exist_ok=True)
    BACKUPS.mkdir(parents=True, exist_ok=True)
    shutil.copytree(HERE / 'kit', KIT)
    (KIT / 'build').mkdir(exist_ok=True)
    (KIT / 'state').mkdir(mode=0o700)
    prepare()
    for step in (provenance_and_config, measurements, backup_and_migration, load_states, deploy_states, observe_and_activate,
                 late_sample, rollback_regression, leak_checks):
        try:
            step()
        except Exception as exc:
            result(f'step {step.__name__} did not finish', False, f'{type(exc).__name__}: {exc}'[:900])
            sh('docker', 'unpause', 'supabase-db', check=False)
            sh('docker', 'start', 'gw', 'dentalpin-caddy-1', check=False)
    for name in ('journal.jsonl', 'observations.jsonl'):
        if (KIT / 'state' / name).exists():
            shutil.copy(KIT / 'state' / name, EV / name)
    failed = [r for r in lab.RESULTS if not r[1]]
    (EV / 'results.tsv').write_text(''.join(f"{'PASS' if ok else 'FAIL'}\t{s}\t{d}\n" for s, ok, d in lab.RESULTS))
    log(f'TOTAL {len(lab.RESULTS)} scenarios, {len(failed)} FAIL')
    # last line of defence before the evidence is published
    jwt = re.compile(rb'eyJ[A-Za-z0-9_-]{10,}\.eyJ[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,}')
    for p in EV.rglob('*'):
        if p.is_file():
            data = p.read_bytes()
            clean = jwt.sub(b'<redacted-token>', data).replace(PG.encode(), b'<redacted>').replace(lab.JWT_SECRET.encode(), b'<redacted>')
            if clean != data:
                p.write_bytes(clean)
                log(f'WARNING: redacted a sensitive value in evidence file {p.name}')
    sh('chmod', '-R', 'a+rX', str(EV))
    return 1 if failed else 0


if __name__ == '__main__':
    sys.exit(main())
