#!/usr/bin/env python3
"""Real-Docker lab for `kit.py rollback-app`, ONLY on a disposable GitHub-hosted runner.

Real: Docker Engine (containerd image store), both application images built from their exact commits, compose-created containers,
network aliases, renames, restart loops, `docker save`/`load`. Synthetic: a tiny PostgreSQL + PostgREST with fake rows, a fake
storage volume, and stand-ins for the other applications of the server. Nothing here knows the production host.
"""
import base64
import hashlib
import hmac
import io
import json
import os
import pathlib
import re
import secrets
import shutil
import subprocess
import sys
import tarfile
import time
import zipfile

if os.environ.get('RUNNER_ENVIRONMENT') != 'github-hosted' or os.environ.get('GITHUB_ACTIONS') != 'true':
    sys.exit('REFUSED: this lab runs only on a GitHub-hosted runner')

HERE = pathlib.Path(__file__).resolve().parent
WORK = pathlib.Path(os.environ['RUNNER_TEMP']) / 'rblab'
EV = WORK / 'evidence'
KIT = WORK / 'kit'
SHIM = WORK / 'shim'
BASE_SHA, CAND_SHA = os.environ['BASE_SHA'], os.environ['CANDIDATE_SHA']
BASE_TAG, CAND_TAG = 'wacrm-app:integ-503-086d311e', 'wacrm-app:pr188-62973a82'
LIVE = 'wacrm-app-1'
OLD_PREV = 'wacrm-app-1-prev-20261101T000000Z'
APP_RX = re.compile(r'^(wacrm-app-1(-(prev|failed)-\d{8}T\d{6}Z)?|wacrm-app-cand-\d{8}T\d{6}Z)$')
RESULTS = []


def sh(*args, check=True, stdin=None, timeout=600, env=None):
    p = subprocess.run(list(args), input=stdin, capture_output=True, text=True, timeout=timeout, env=env)
    if check and p.returncode != 0:
        raise RuntimeError(f"{' '.join(args)[:160]} -> {p.returncode}: {(p.stderr or p.stdout)[-800:]}")
    return p


def docker(*args, **kw):
    return sh('docker', *args, **kw).stdout.strip()


def log(text):
    print(text, flush=True)
    with open(EV / 'lab.log', 'a') as fh:
        fh.write(text + '\n')


def result(scenario, ok, detail=''):
    RESULTS.append((scenario, ok, detail))
    log(f"RESULT|{'PASS' if ok else 'FAIL'}|{scenario}|{detail}")


def b64(data):
    return base64.urlsafe_b64encode(data).rstrip(b'=').decode()


JWT_SECRET = secrets.token_hex(32)
PG_PASSWORD = secrets.token_hex(16)


def jwt(role):
    body = b64(json.dumps({'alg': 'HS256', 'typ': 'JWT'}).encode()) + '.' + b64(json.dumps({'role': role, 'iss': 'rblab', 'exp': int(time.time()) + 7200}).encode())
    return body + '.' + b64(hmac.new(JWT_SECRET.encode(), body.encode(), hashlib.sha256).digest())


ANON, SERVICE = jwt('anon'), jwt('service_role')


# ---------------------------------------------------------------- images (classic store, like the image build workflow)
def build_images():
    for tag, sha in ((BASE_TAG, BASE_SHA), (CAND_TAG, CAND_SHA)):
        src = WORK / f'src-{sha[:8]}'
        src.mkdir()
        sh('bash', '-c', f'git -C "{os.environ["GITHUB_WORKSPACE"]}" archive {sha} | tar -x -C "{src}"')
        tree = sh('git', '-C', os.environ['GITHUB_WORKSPACE'], 'rev-parse', f'{sha}^{{tree}}').stdout.strip()
        docker('build', '--provenance=false', '--build-arg', 'NEXT_PUBLIC_SUPABASE_URL=http://gw:8000', '--build-arg', f'NEXT_PUBLIC_SUPABASE_ANON_KEY={ANON}',
               '--build-arg', 'NEXT_PUBLIC_SITE_URL=http://app:3000', '--build-arg', 'NEXT_PUBLIC_APP_LOCALE=es',
               '--label', f'org.opencontainers.image.revision={sha}', '--label', f'io.wacrm.source-tree={tree}', '-t', tag, str(src), timeout=1500)
        log(f'built {tag} from {sha} tree {tree}')
        TREES[sha] = tree
    for tag, revision in (('wacrm-app:older', 'e4ec5c61' + '0' * 32), ('wacrm-app:newer', 'f' * 40)):
        sh('docker', 'build', '-t', tag, '-', stdin=f'FROM {BASE_TAG}\nLABEL org.opencontainers.image.revision={revision}\n')


TREES = {}


def repack(src, dst, change):
    """Rewrites a real `docker save` archive: change(list of (name, bytes or None)) -> list."""
    with tarfile.open(src, 'r:gz') as tin:
        members = [(m.name, tin.extractfile(m).read() if m.isfile() else None) for m in tin]
    with tarfile.open(dst, 'w:gz', compresslevel=1) as tout:
        for name, data in change(members):
            info = tarfile.TarInfo(name)
            if data is None:
                info.type = tarfile.DIRTYPE
                info.mode = 0o755
                tout.addfile(info)
            else:
                info.size = len(data)
                tout.addfile(info, io.BytesIO(data))


def legacy_members(members):
    """Names of the unreferenced legacy layer JSON files, top one last."""
    out = []
    for name, data in members:
        if name.startswith('blobs/sha256/') and data and data[:7] == b'{"id":"':
            out.append(('"config":' in data.decode(), name))
    return [n for _, n in sorted(out)]


def blob(data):
    return 'blobs/sha256/' + hashlib.sha256(data).hexdigest()


def alter_legacy(index, fn):
    def change(members):
        target = legacy_members(members)[index]
        return [(blob(fn(d)), fn(d)) if n == target else (n, d) for n, d in members]
    return change


# name -> reason the kit must give
EXPECTED_REASON = {}


def make_artifacts():
    """Same steps as build/pr188-image.yml (save, scan, manifest, checksums, zip) plus altered variants of REAL archives."""
    out = WORK / 'artifacts'
    out.mkdir()
    good_id = docker('image', 'inspect', '-f', '{{.Id}}', CAND_TAG)

    def package(name, image_tar, image_id, manifest_change=None):
        d = out / name
        d.mkdir()
        shutil.copy(image_tar, d / 'image.tar.gz')
        scan = sh(sys.executable, '-I', str(KIT / 'build' / 'scan_image.py'), str(d / 'image.tar.gz'), str(d / 'scan-report.json'), check=False)
        manifest = {'source_sha': CAND_SHA, 'source_tree': TREES[CAND_SHA], 'tag': CAND_TAG, 'platform': 'linux/amd64', 'image_id': image_id, **(manifest_change or {})}
        (d / 'manifest.json').write_text(json.dumps(manifest))
        names = ['image.tar.gz', 'manifest.json', 'scan-report.json']
        (d / 'SHA256SUMS').write_text(''.join(f'{hashlib.sha256((d / n).read_bytes()).hexdigest()}  {n}\n' for n in names))
        with zipfile.ZipFile(out / f'{name}.zip', 'w') as z:
            for n in names + ['SHA256SUMS']:
                z.write(d / n, n)
        return scan

    def save(name, *refs):
        path = out / f'{name}.tar.gz'
        sh('bash', '-c', f'docker save {" ".join(refs)} | gzip -1 > "{path}"')
        return path

    good = save('good-save', CAND_TAG)
    scan = package('good', good, good_id)
    shutil.copy(out / 'good' / 'scan-report.json', EV / 'scan-report-candidate.json')
    result('scanner: real candidate image', scan.returncode == 0, scan.stdout.replace('\n', ' ')[:300])
    sh(sys.executable, '-I', str(HERE / 'inventory.py'), str(good), str(EV / 'save-inventory-of-loaded-artifact.json'))

    def case(name, reason, image_tar, image_id=good_id, manifest_change=None):
        package(name, image_tar, image_id, manifest_change)
        EXPECTED_REASON[name] = reason

    # altered with Docker itself
    case('second-image', 'exactly one image with exactly the candidate tag', save('two', CAND_TAG, BASE_TAG))
    docker('tag', CAND_TAG, 'wacrm-app:other-tag')
    case('wrong-tag', 'exactly one image with exactly the candidate tag', save('othertag', 'wacrm-app:other-tag'))
    for name, reason, dockerfile in (('other-image-same-tag', 'image labels differ', f'FROM wacrm-app:newer\n'),
                                     ('image-with-env-file', 'secret scan report is missing, failed', f'FROM {CAND_TAG}\nUSER root\nRUN echo X=1 > /app/.env.local\nUSER nextjs\n'),
                                     ('image-with-secret-variable', 'secret-looking variables', f'FROM {CAND_TAG}\nENV SUPABASE_SERVICE_ROLE_KEY=not-a-key\n')):
        sh('docker', 'build', '--provenance=false', '-t', f'wacrm-app:{name}', '-', stdin=dockerfile)
        docker('tag', f'wacrm-app:{name}', CAND_TAG)
        case(name, reason, save(name, CAND_TAG), docker('image', 'inspect', '-f', '{{.Id}}', CAND_TAG))
        docker('tag', good_id, CAND_TAG)
    case('wrong-image-id', 'image_id does not identify this image', good, 'sha256:' + '0' * 64)

    # altered by rewriting the real archive
    def rewritten(name, reason, change):
        path = out / f'{name}.tar.gz'
        repack(good, path, change)
        case(name, reason, path)

    rewritten('legacy-malformed', 'an unreferenced blob is not valid JSON', alter_legacy(0, lambda d: d[:-4]))
    rewritten('legacy-extra-field', 'missing or unexpected fields', alter_legacy(0, lambda d: d[:-1] + b',"extra":1}'))
    rewritten('legacy-with-command', 'non-empty container_config', alter_legacy(0, lambda d: d.replace(b'"Cmd":null', b'"Cmd":["sh"]', 1)))
    rewritten('legacy-one-too-many', 'expected none or exactly one legacy JSON per layer',
              lambda m: m + [(blob(dict(m)[legacy_members(m)[0]] + b' '), dict(m)[legacy_members(m)[0]] + b' ')])
    rewritten('arbitrary-blob', 'expected none or exactly one legacy JSON per layer', lambda m: m + [(blob(b'junk'), b'junk')])
    rewritten('arbitrary-file', 'unexpected entry in the image archive', lambda m: m + [('extra.bin', b'x')])
    rewritten('repositories-other-tag', 'repositories names something other',
              lambda m: [(n, d.replace(b'pr188-62973a82', b'integ-503-086d311e') if n == 'repositories' else d) for n, d in m])
    rewritten('repositories-removed', 'repositories is missing', lambda m: [(n, d) for n, d in m if n != 'repositories'])
    data = bytearray((out / 'good.zip').read_bytes())
    data[len(data) // 2] ^= 0xFF
    (out / 'altered-zip.zip').write_bytes(bytes(data))
    EXPECTED_REASON['altered-zip'] = 'artifact zip digest differs'

    result('image restored to the good candidate after building variants', docker('image', 'inspect', '-f', '{{.Id}}', CAND_TAG) == good_id, good_id)
    sh('bash', '-c', f'docker save {BASE_TAG} {CAND_TAG} wacrm-app:older wacrm-app:newer | gzip -1 > "{WORK}/images.tar.gz"')


def switch_to_containerd_store():
    """Production uses the containerd image store; images are moved over exactly as an artifact would be (save -> load)."""
    sh('bash', '-c', 'cur=$(sudo cat /etc/docker/daemon.json 2>/dev/null || echo "{}"); echo "$cur" | python3 -c \'import json,sys;d=json.load(sys.stdin);d.setdefault("features",{})["containerd-snapshotter"]=True;print(json.dumps(d))\' | sudo tee /etc/docker/daemon.json >/dev/null')
    sh('sudo', 'systemctl', 'restart', 'docker', timeout=120)
    docker('load', '-i', str(WORK / 'images.tar.gz'), timeout=900)
    info = docker('info', '--format', 'server={{.ServerVersion}} driver={{.Driver}} status={{.DriverStatus}}')
    (EV / 'docker-info.txt').write_text(info + '\n' + docker('version', '--format', '{{.Client.Version}} / {{.Server.Version}}') + '\n' + docker('compose', 'version') + '\n')
    result('runner uses the containerd image store like production', 'containerd' in info, info)


# ---------------------------------------------------------------- synthetic backend, proxy and the other applications
def start_world():
    for image in ('postgres:17-alpine', 'postgrest/postgrest:v14.12', 'caddy:2-alpine', 'alpine:3.20'):
        docker('pull', '-q', image)
    for net in ('edge_proxy', 'lab_back', 'other_net'):
        docker('network', 'create', '--internal', net)
    (WORK / 'init.sql').write_text(f"""
create role anon nologin; create role service_role nologin bypassrls; create role authenticator login password '{PG_PASSWORD}' noinherit;
grant anon, service_role to authenticator;
create table public.accounts (id uuid primary key default gen_random_uuid(), name text); insert into public.accounts (name) values ('sintetica');
create table public.order_confirmations (id serial primary key, price numeric); insert into public.order_confirmations (price) select g from generate_series(1,50) g;
create table public.order_payments (id serial primary key, amount numeric); insert into public.order_payments (amount) select g from generate_series(1,20) g;
create table public.order_logistics (id serial primary key, status text); insert into public.order_logistics (status) select 'pending_voucher' from generate_series(1,10);
create table public.storage_objects (id serial primary key, name text); insert into public.storage_objects (name) select 'f'||g from generate_series(1,5) g;
grant usage on schema public to anon, service_role; grant select on all tables in schema public to service_role;
""")
    docker('run', '-d', '--name', 'supabase-db', '--network', 'lab_back', '-e', f'POSTGRES_PASSWORD={PG_PASSWORD}', '-v', f'{WORK}/init.sql:/docker-entrypoint-initdb.d/init.sql:ro',
           'postgres:17-alpine', '-c', 'log_statement=all')
    for _ in range(60):
        if sh('docker', 'exec', 'supabase-db', 'psql', '-h', '127.0.0.1', '-U', 'postgres', '-Atc', 'select count(*) from public.accounts', check=False).stdout.strip() == '1':
            break
        time.sleep(2)
    else:
        raise RuntimeError('synthetic database did not start')
    docker('run', '-d', '--name', 'supabase-rest', '--network', 'lab_back', '-e', f'PGRST_DB_URI=postgres://authenticator:{PG_PASSWORD}@supabase-db:5432/postgres',
           '-e', 'PGRST_DB_SCHEMAS=public', '-e', 'PGRST_DB_ANON_ROLE=anon', '-e', f'PGRST_JWT_SECRET={JWT_SECRET}', 'postgrest/postgrest:v14.12')
    (WORK / 'gw.Caddyfile').write_text(':8000 {\n\thandle_path /rest/v1/* {\n\t\treverse_proxy supabase-rest:3000\n\t}\n}\n')
    (WORK / 'proxy.Caddyfile').write_text(f':80 {{\n\treverse_proxy {LIVE}:3000\n}}\n')
    docker('run', '-d', '--name', 'gw', '--network', 'lab_back', '-v', f'{WORK}/gw.Caddyfile:/etc/caddy/Caddyfile:ro', 'caddy:2-alpine')
    docker('run', '-d', '--name', 'dentalpin-caddy-1', '--network', 'edge_proxy', '-v', f'{WORK}/proxy.Caddyfile:/etc/caddy/Caddyfile:ro', 'caddy:2-alpine')
    docker('run', '-d', '--name', 'lab-probe', '--network', 'edge_proxy', 'alpine:3.20', 'sleep', 'infinity')
    # the other applications of the server
    docker('volume', 'create', 'storage_files')
    docker('run', '--rm', '-v', 'storage_files:/s', 'alpine:3.20', 'sh', '-c', 'for i in 1 2 3 4 5; do head -c 4096 /dev/urandom > /s/f$i; done')
    for name in ('dentalpin-backend-1', 'dentalpin-frontend-1', 'supabase-spa-db'):
        docker('run', '-d', '--name', name, '--network', 'other_net', '--restart', 'unless-stopped', 'alpine:3.20', 'sleep', 'infinity')
    docker('create', '--name', 'wacrm-preflight-086d311e', '--network', 'none', BASE_TAG)
    docker('create', '--name', OLD_PREV, '--network', 'edge_proxy', '--network-alias', OLD_PREV, '--label', 'com.docker.compose.project=wacrm-cand-old',
           '--label', 'com.docker.compose.service=app', 'wacrm-app:older')


def isolation_proofs():
    for net in ('edge_proxy', 'lab_back'):
        internal = docker('network', 'inspect', '-f', '{{.Internal}}', net)
        result(f'isolation: network {net} is internal', internal == 'true', internal)
    probe = sh('docker', 'exec', 'lab-probe', 'sh', '-c', 'wget -q -T 5 -O /dev/null https://example.com && echo REACHED || echo blocked; wget -q -T 5 -O /dev/null http://169.254.169.254/ && echo REACHED || echo blocked', check=False).stdout.split()
    result('isolation: containers reach neither the internet nor cloud metadata', probe == ['blocked', 'blocked'], str(probe))
    leaked = [k for k in os.environ if re.match(r'(SUPABASE_|NEXT_PUBLIC_|META_|INKACLICK_|SSH_|VPS_|DEPLOY_)', k)]
    result('isolation: no application, SSH or deploy credential in the runner environment', not leaked, str(leaked))


# ---------------------------------------------------------------- application states, built with the same docker steps as deploy.sh
def compose_files(variant):
    env = {'PORT': '3000', 'HOSTNAME': '0.0.0.0', 'NEXT_PUBLIC_SUPABASE_URL': 'http://gw:8000', 'NEXT_PUBLIC_SUPABASE_ANON_KEY': ANON, 'SUPABASE_SERVICE_ROLE_KEY': SERVICE,
           'ENCRYPTION_KEY': '0' * 64, 'META_APP_SECRET': 'lab'}
    extra = {}
    if variant == 'no-answer':
        env['PORT'] = '3999'  # the process runs but nothing answers on the application port
    if variant == 'bad-db-key':
        env['SUPABASE_SERVICE_ROLE_KEY'] = 'not-a-key'
    if variant == 'crash-loop':
        extra['command'] = ['node', '-e', 'setTimeout(()=>process.exit(1),5000)']  # starts, dies, restarts, forever
    service = {'image': '${APP_IMAGE}', 'environment': env, 'restart': 'unless-stopped', 'stop_grace_period': '10s', 'networks': {'lab_back': {}, 'edge_proxy': {}},
               'healthcheck': {'test': ['CMD', 'node', '-e', "fetch('http://localhost:3000').then((r)=>process.exit(r.status<500?0:1)).catch(()=>process.exit(1))"],
                               'interval': '2s', 'timeout': '3s', 'retries': 2, 'start_period': '3s'}, **extra}
    base = WORK / f'compose-{variant}.json'
    base.write_text(json.dumps({'name': 'wacrm', 'services': {'app': service}, 'networks': {'lab_back': {'external': True}, 'edge_proxy': {'external': True}}}))
    return base


def up(name, image, variant, project):
    override = KIT / 'release' / 'ops' / 'deploy' / 'candidate.override.yml'
    sh('docker', 'compose', '-p', project, '-f', str(compose_files(variant)), '-f', str(override), 'up', '-d', '--no-build', '--no-deps', 'app',
       env={**os.environ, 'APP_IMAGE': image, 'CAND_NAME': name})


def publish(name):
    docker('network', 'disconnect', 'edge_proxy', name)
    docker('network', 'connect', '--alias', name, '--alias', LIVE, 'edge_proxy', name)


def lib(command):
    sh('bash', '-c', f'. "{KIT}/release/ops/deploy/lib.sh"; EDGE_NETWORK=edge_proxy; PUBLIC_ALIAS={LIVE}; {command}')


def http(name, path='/login'):
    p = sh('docker', 'exec', name, 'node', '-e', f"fetch('http://127.0.0.1:3000{path}',{{redirect:'manual'}}).then(r=>console.log(r.status)).catch(()=>console.log(0))", check=False, timeout=30)
    return p.stdout.strip()


def wait(predicate, what, seconds=90):
    for _ in range(seconds):
        if predicate():
            return
        time.sleep(1)
    raise RuntimeError('timeout waiting for ' + what)


def state_of(name, fmt):
    return sh('docker', 'inspect', '-f', fmt, name, check=False).stdout.strip()


def clean_app():
    for name in docker('ps', '-a', '--format', '{{.Names}}').split():
        if (APP_RX.match(name) and name != OLD_PREV) or name in ('wacrm-preflight-62973a82', 'not-the-app'):
            docker('rm', '-f', name)
    for net in docker('network', 'ls', '--format', '{{.Name}}').split():
        if net.startswith('wacrm-cand-'):
            sh('docker', 'network', 'rm', net, check=False)
    sh('docker', 'start', 'supabase-db', 'supabase-rest', 'gw', check=False)


TS = '20261202T080000Z'
PREV, CAND = f'wacrm-app-1-prev-{TS}', f'wacrm-app-cand-{TS}'


def base_live(base_variant='ok'):
    first = 'wacrm-app-cand-20261130T062513Z'
    up(first, BASE_TAG, base_variant, 'wacrm-cand-20261130t062513z')
    publish(first)
    docker('rename', first, LIVE)
    if base_variant == 'ok':
        wait(lambda: http(LIVE, '/api/health/ready') == '200', 'base ready')


def start_candidate(variant):
    up(CAND, CAND_TAG, variant, f'wacrm-cand-{TS.lower()}')
    publish(CAND)


def make_state(kind, candidate='ok', base_variant='ok'):
    clean_app()
    base_live(base_variant)
    if kind == 'base-only':
        return
    start_candidate(candidate)
    if candidate == 'ok':
        wait(lambda: http(CAND) == '200', 'candidate http')
    if kind == 'dual':  # deploy died with both serving, names not swapped
        return
    docker('rename', LIVE, PREV)
    if kind == 'half-renamed':  # old renamed away, candidate not yet renamed
        docker('stop', '-t', '10', PREV)
        lib(f'park_stopped_previous {PREV} {PREV}')
        return
    docker('rename', CAND, LIVE)
    if kind == 'old-still-running':
        return
    docker('stop', '-t', '10', PREV)
    lib(f'park_stopped_previous {PREV} {PREV}')
    if candidate == 'crash-loop':
        wait(lambda: state_of(LIVE, '{{.RestartCount}}') not in ('0', ''), 'restart loop')
    if candidate == 'no-answer':
        wait(lambda: state_of(LIVE, '{{.State.Health.Status}}') == 'unhealthy', 'unhealthy')


# ---------------------------------------------------------------- kit
def expected():
    e = {'live_container': LIVE, 'base_tag': BASE_TAG, 'base_image_id': docker('image', 'inspect', '-f', '{{.Id}}', BASE_TAG), 'base_commit': BASE_SHA,
         'base_tree': TREES[BASE_SHA], 'candidate_tag': CAND_TAG, 'candidate_commit': CAND_SHA, 'candidate_tree': TREES[CAND_SHA], 'env_file': str(WORK / 'env'),
         'compose_list_sha': '', 'compose_content_sha': '', 'compose_env_sha': '', 'edge_network': 'edge_proxy', 'public_alias': LIVE, 'proxy_container': 'dentalpin-caddy-1',
         'db_container': 'supabase-db', 'preflight_container': 'wacrm-preflight-62973a82', 'deploy_lock': str(WORK / 'deploy.lock'), 'deploy_script': 'release/ops/deploy/deploy.sh',
         'bin_path': f'{SHIM}:/usr/bin:/bin', 'ready_attempts': 30, 'ready_seconds': 1, 'load_samples': 1, 'load_sample_seconds': 0, 'max_load': 1000, 'min_disk_free_gb': 1,
         'min_mem_available_gb': 0.5, 'account_id': '00000000-0000-4000-8000-000000000000'}
    return e


def write_expected(extra=None):
    e = {**expected(), **(extra or {})}
    (KIT / 'expected.json').write_text(json.dumps(e))
    files = [p for p in KIT.rglob('*') if p.is_file() and 'state' not in p.relative_to(KIT).parts and p.name != 'SHA256SUMS']
    (KIT / 'SHA256SUMS').write_text(''.join(f'{hashlib.sha256(p.read_bytes()).hexdigest()}  {p.relative_to(KIT).as_posix()}\n' for p in sorted(files)))


def install_shim():
    """A pass-through `docker` that records every call and can interrupt the kit around its N-th mutating call."""
    SHIM.mkdir(exist_ok=True)
    (SHIM / 'docker').write_text(f"""#!/bin/bash
d="{SHIM}"
printf '%s\\n' "$*" >> "$d/calls.log"
case "$1" in start|stop|rename|network|load|create|rm|update|kill|restart) ;; *) exec /usr/bin/docker "$@" ;; esac
n=$(( $(cat "$d/count" 2>/dev/null || echo 0) + 1 )); echo "$n" > "$d/count"
read -r mode at < "$d/mode" 2>/dev/null || mode=none
if [ "$n" = "${{at:-0}}" ]; then
  case "$mode" in
    fail) echo "injected failure" >&2; exit 1 ;;
    kill-before) kill -9 "$PPID"; exit 137 ;;
    kill-after) /usr/bin/docker "$@" >/dev/null 2>&1; kill -9 "$PPID"; exit 137 ;;
  esac
fi
exec /usr/bin/docker "$@"
""")
    (SHIM / 'docker').chmod(0o755)


def arm(mode='none', at=0):
    (SHIM / 'mode').write_text(f'{mode} {at}\n')
    (SHIM / 'count').write_text('0\n')
    (SHIM / 'calls.log').write_text('')


def calls():
    return (SHIM / 'calls.log').read_text().splitlines()


def mutations():
    return [c for c in calls() if c.split()[0] in ('start', 'stop', 'rename', 'network', 'load', 'create', 'rm', 'update', 'kill', 'restart')]


def kit(*args, name=None):
    p = sh(sys.executable, '-B', '-I', str(KIT / 'kit.py'), *args, check=False, timeout=600)
    out = p.stdout + p.stderr
    with open(EV / 'kit-output.log', 'a') as fh:
        fh.write(f'\n=== [{name}] kit.py {" ".join(args)} -> exit {p.returncode}\n{out}')
    return p.returncode, out


# ---------------------------------------------------------------- observations
def foreign_snapshot():
    rows = []
    for name in sorted(docker('ps', '-a', '--format', '{{.Names}}').split()):
        if APP_RX.match(name) and name != OLD_PREV:
            continue
        if name in ('supabase-db', 'supabase-rest', 'gw'):  # stopped on purpose in the database scenarios
            rows.append(name + ' ' + state_of(name, '{{.Id}} {{.Image}}'))
        else:
            rows.append(name + ' ' + state_of(name, '{{.Id}} {{.Image}} {{.State.Running}} {{.State.StartedAt}} {{.RestartCount}} {{json .NetworkSettings.Networks}}'))
    images = sorted(docker('images', '--format', '{{.Repository}}:{{.Tag}} {{.ID}}').splitlines())
    volume = docker('run', '--rm', '--network', 'none', '-v', 'storage_files:/s:ro', 'alpine:3.20', 'sh', '-c', 'sha256sum /s/*')
    return rows, images, volume


def db_digest():
    q = ' union all '.join(f"select '{t}', count(*), md5(string_agg(x::text, ',' order by id::text)) from public.{t} x" for t in ('accounts', 'order_confirmations', 'order_payments', 'order_logistics', 'storage_objects'))
    return docker('exec', 'supabase-db', 'psql', '-U', 'postgres', '-Atc', q)


WRITE_RX = re.compile(r'(statement|execute [^:]*):\s*(insert|update|delete|alter|drop|truncate|create|grant|revoke|copy)\b', re.I)


def db_writes_since(since):
    p = sh('docker', 'logs', '--since', since, 'supabase-db', check=False)
    return [x for x in (p.stdout + p.stderr).splitlines() if WRITE_RX.search(x)]


def now():
    return f'{time.time():.6f}'


def event_violations(since, until):
    """Real Docker events of the window: nothing but application containers may change; only the app and the proxy are exec'd into."""
    names = {}
    for line in docker('ps', '-a', '--no-trunc', '--format', '{{.ID}} {{.Names}}').splitlines():
        cid, name = line.split()
        names[cid] = name
    bad = []
    for line in sh('docker', 'events', '--since', since, '--until', until, '--format', '{{json .}}').stdout.splitlines():
        ev = json.loads(line)
        action, attrs = ev.get('Action', ''), ev.get('Actor', {}).get('Attributes', {})
        if ev.get('Type') == 'container':
            name = attrs.get('name', '')
            app = bool(APP_RX.match(name)) and name != OLD_PREV
            if action.split(':')[0] in ('start', 'stop', 'die', 'kill', 'rename', 'update', 'destroy', 'create', 'restart', 'pause') and not app:
                bad.append(f'{action} {name}')
            if action.startswith('exec_create') and not (app or name in ('dentalpin-caddy-1',)) and name != 'lab-probe':
                bad.append(f'{action} {name}')
        elif ev.get('Type') == 'network' and action in ('connect', 'disconnect'):
            name = names.get(attrs.get('container', ''), '?')
            if not APP_RX.match(name) or name == OLD_PREV:
                bad.append(f'network {action} {name}')
        elif ev.get('Type') in ('image', 'volume') and action in ('delete', 'untag', 'destroy', 'prune'):
            bad.append(f"{ev['Type']} {action}")
    return bad


def base_is_serving(e):
    problems = []
    if state_of(LIVE, '{{.Image}}') != e['base_image_id']:
        problems.append('live image is not the base image')
    if state_of(LIVE, '{{index .Config.Labels "org.opencontainers.image.revision"}}') != BASE_SHA:
        problems.append('live revision is not 086d311e')
    if state_of(LIVE, '{{.State.Running}}') != 'true':
        problems.append('live not running')
    ip = state_of(LIVE, '{{(index .NetworkSettings.Networks "edge_proxy").IPAddress}}')
    resolved = sorted(set(re.findall(r'^(\d+\.\d+\.\d+\.\d+)', docker('exec', 'lab-probe', 'getent', 'ahostsv4', LIVE), re.M)))
    if resolved != [ip]:
        problems.append(f'public name resolves to {resolved}, base is {ip}')
    code = sh('docker', 'exec', 'lab-probe', 'wget', '-S', '-q', '-T', '8', '-O', '/dev/null', 'http://dentalpin-caddy-1/login', check=False)
    if code.returncode != 0:
        problems.append('the proxy does not serve /login')
    for name in docker('ps', '--format', '{{.Names}}').split():
        if APP_RX.match(name) and name != LIVE:
            problems.append(f'another application instance is running: {name}')
    return problems


def scenario(title, setup, *, expect='ROLLED BACK', before_rollback=None, check_ready=True, serving=True):
    try:
        setup()
        if before_rollback:
            before_rollback()
        write_expected()
        e = expected()
        others = foreign_snapshot()
        db_up = state_of('supabase-db', '{{.State.Running}}') == 'true'
        digest = db_digest() if db_up else None
        arm()
        since = now()
        code, out = kit('rollback-app', '--execute', name=title)
        until = now()
        problems = []
        if expect not in out:
            problems.append(f'unexpected output: {out.strip()[-300:]}')
        if serving:
            problems += base_is_serving(e)
            if check_ready and http(LIVE, '/api/health/ready') != '200':
                problems.append('base is not DB-ready')
        problems += event_violations(since, until)
        if [c for c in calls() if 'psql' in c or 'supabase' in c]:
            problems.append('the kit addressed the database')
        if foreign_snapshot() != others:
            problems.append('other containers, images or storage changed')
        if digest is not None and state_of('supabase-db', '{{.State.Running}}') == 'true':
            writes = db_writes_since(since)
            if writes or db_digest() != digest:
                problems.append(f'database changed or received writes: {writes[:3]}')
        (EV / 'calls').mkdir(exist_ok=True)
        (EV / 'calls' / (re.sub(r'\W+', '_', title) + '.txt')).write_text('\n'.join(calls()) + '\n')
        result(title, not problems, '; '.join(problems) or f'{len(mutations())} docker mutations; exit {code}')
    except Exception as exc:
        result(title, False, f'{type(exc).__name__}: {exc}'[:600])


def refusal(title, setup, message):
    try:
        setup()
        write_expected()
        before = (docker('ps', '-a', '--no-trunc', '--format', '{{.ID}} {{.Names}} {{.State}}'), foreign_snapshot())
        arm()
        code, out = kit('rollback-app', '--execute', name=title)
        after = (docker('ps', '-a', '--no-trunc', '--format', '{{.ID}} {{.Names}} {{.State}}'), foreign_snapshot())
        ok = code != 0 and message in out and not mutations() and before == after
        result(title, ok, out.strip()[-200:] if ok else f'exit={code} mutations={mutations()} output={out.strip()[-300:]}')
    except Exception as exc:
        result(title, False, f'{type(exc).__name__}: {exc}'[:600])


def uptime():
    return float(pathlib.Path('/proc/uptime').read_text().split()[0])


PROBE = ('rm -f /tmp/p /tmp/stop; while [ ! -f /tmp/stop ]; do s=$(cut -d" " -f1 /proc/uptime); '
         'if wget -q -T 2 -O /dev/null http://dentalpin-caddy-1/login 2>/dev/null; then r=ok; else r=fail; fi; '
         'echo "$s $(cut -d" " -f1 /proc/uptime) $r" >>/tmp/p; sleep 0.2; done; echo end >>/tmp/p')


def measured(title, setup, before_rollback=None, timing=None):
    """Probe from 5 s before the rollback until 5 s after it returns; report what a client saw, with times."""
    try:
        setup()
        if before_rollback:
            before_rollback()
        write_expected(timing or {})
        sh('docker', 'exec', '-d', 'lab-probe', 'sh', '-c', PROBE)
        time.sleep(5)
        arm()
        start = uptime()
        code, out = kit('rollback-app', '--execute', name=title)
        end = uptime()
        time.sleep(5)
        docker('exec', 'lab-probe', 'touch', '/tmp/stop')
        wait(lambda: 'end' in sh('docker', 'exec', 'lab-probe', 'cat', '/tmp/p', check=False).stdout, 'probe end', 30)
        rows = [(float(a), float(b), c) for a, b, c in (x.split() for x in docker('exec', 'lab-probe', 'cat', '/tmp/p').splitlines() if x != 'end')]
        (EV / 'probes').mkdir(exist_ok=True)
        (EV / 'probes' / (re.sub(r'\W+', '_', title) + '.tsv')).write_text(f'rollback_start\t{start}\nrollback_end\t{end}\n' + ''.join(f'{a}\t{b}\t{c}\n' for a, b, c in rows))
        during = [r for r in rows if r[1] >= start and r[0] <= end]
        covered = bool(rows) and rows[0][0] < start - 3 and rows[-1][1] > end + 3 and max(y[0] - x[1] for x, y in zip(rows, rows[1:])) < 3
        # outage: from the first failed request of a run to the next successful answer
        outages, down_since = [], None
        for a_, b_, r in rows:
            if r == 'fail' and down_since is None:
                down_since = a_
            if r == 'ok' and down_since is not None:
                outages.append(b_ - down_since)
                down_since = None
        restored = next((b_ - start for a_, b_, r in rows if r == 'ok' and a_ >= start), None)
        detail = (f'rollback={end - start:.1f}s probes={len(rows)} during={len(during)} ok={sum(r[2] == "ok" for r in during)} fail={sum(r[2] == "fail" for r in during)} '
                  f'longest_outage={max(outages, default=0):.1f}s first_answer_after_start={restored if restored is None else round(restored, 1)}s '
                  f'failing_before_start={any(r[2] == "fail" for r in rows if r[1] < start)} covered_whole_rollback={covered}')
        result(f'availability: {title}', code == 0 and covered and down_since is None, detail)
    except Exception as exc:
        result(f'availability: {title}', False, f'{type(exc).__name__}: {exc}'[:500])
    finally:
        sh('docker', 'unpause', 'supabase-rest', check=False)
        sh('docker', 'start', 'supabase-db', 'supabase-rest', 'gw', check=False)


PRODUCTION_TIMING = {'ready_attempts': 45, 'ready_seconds': 2}  # the values in the kit's real expected.json


def timings():
    t = PRODUCTION_TIMING
    measured('healthy candidate', lambda: make_state('swapped'), timing=t)
    measured('candidate not answering', lambda: make_state('swapped', 'no-answer'), timing=t)
    measured('candidate in a restart loop', lambda: make_state('swapped', 'crash-loop'), timing=t)
    measured('PostgREST stopped, candidate answering', lambda: make_state('swapped'), lambda: docker('stop', '-t', '5', 'supabase-rest'), timing=t)
    measured('PostgREST stopped, candidate not answering', lambda: make_state('swapped', 'no-answer'), lambda: docker('stop', '-t', '5', 'supabase-rest'), timing=t)
    measured('PostgREST hung (paused), candidate not answering', lambda: make_state('swapped', 'no-answer'), lambda: docker('pause', 'supabase-rest'), timing=t)


def scenarios():
    scenario('healthy candidate', lambda: make_state('swapped'))
    scenario('candidate unhealthy and not answering', lambda: make_state('swapped', 'no-answer'))
    scenario('candidate in a real restart loop', lambda: make_state('swapped', 'crash-loop'))
    scenario('candidate container stopped', lambda: (make_state('swapped'), docker('stop', '-t', '10', LIVE)))
    scenario('candidate container removed', lambda: (make_state('swapped'), docker('rm', '-f', LIVE)))
    scenario('candidate process killed', lambda: (make_state('swapped'), docker('kill', LIVE)))
    scenario('PostgREST down', lambda: make_state('swapped'), before_rollback=lambda: docker('stop', '-t', '5', 'supabase-rest'), check_ready=False)
    scenario('database and gateway down, candidate not answering', lambda: make_state('swapped', 'no-answer'),
             before_rollback=lambda: docker('stop', '-t', '5', 'gw', 'supabase-rest', 'supabase-db'), check_ready=False)
    sh('docker', 'start', 'supabase-db', 'supabase-rest', 'gw', check=False)
    scenario('deploy died with both instances serving', lambda: make_state('dual'))
    scenario('names swapped, previous still running', lambda: make_state('old-still-running'))
    scenario('half renamed (no wacrm-app-1)', lambda: make_state('half-renamed'))

    # repeated execution
    try:
        make_state('swapped')
        write_expected()
        arm()
        kit('rollback-app', '--execute', name='repeat 1')
        before = docker('ps', '-a', '--no-trunc', '--format', '{{.ID}} {{.Names}} {{.State}}')
        problems = []
        for n in (2, 3):
            arm()
            code, out = kit('rollback-app', '--execute', name=f'repeat {n}')
            if code != 0 or 'NOTHING TO DO' not in out or mutations():
                problems.append(f'run {n}: exit={code} mutations={mutations()} {out.strip()[-150:]}')
        if docker('ps', '-a', '--no-trunc', '--format', '{{.ID}} {{.Names}} {{.State}}') != before:
            problems.append('containers changed on repeat')
        result('repeated execution is a no-op', not problems, '; '.join(problems) or 'runs 2 and 3: NOTHING TO DO, zero docker mutations')
    except Exception as exc:
        result('repeated execution is a no-op', False, str(exc)[:400])

    # dry run
    try:
        make_state('swapped', 'crash-loop')
        write_expected()
        before = docker('ps', '-a', '--no-trunc', '--format', '{{.ID}} {{.Names}}')
        arm()
        code, out = kit('rollback-app', name='dry-run')
        ok = code == 0 and 'DRY-RUN' in out and not mutations() and docker('ps', '-a', '--no-trunc', '--format', '{{.ID}} {{.Names}}') == before
        result('without --execute nothing is mutated', ok, out.strip()[-200:])
    except Exception as exc:
        result('without --execute nothing is mutated', False, str(exc)[:400])

    # refusals and inconsistent states
    def only_candidate():
        make_state('swapped')
        docker('rm', '-f', PREV)
    refusal('refuses: no container with the base image', only_candidate, 'no container with the base image')

    def newer_release():
        make_state('swapped')
        docker('rm', '-f', LIVE)
        docker('run', '-d', '--name', LIVE, '--network', 'edge_proxy', '--network-alias', LIVE, '--label', 'com.docker.compose.project=wacrm-cand-newer',
               '--label', 'com.docker.compose.service=app', 'wacrm-app:newer')
    refusal('refuses: production is a different release', newer_release, 'neither this candidate nor the base')

    def two_bases():
        make_state('swapped')
        docker('create', '--name', 'wacrm-app-1-prev-20261120T000000Z', '--network', 'edge_proxy', '--label', 'com.docker.compose.project=wacrm-cand-x',
               '--label', 'com.docker.compose.service=app', BASE_TAG)
    refusal('refuses: two base containers, neither live', two_bases, 'several containers hold the base image')

    def foreign_live():
        make_state('swapped')
        docker('rm', '-f', LIVE)
        docker('run', '-d', '--name', LIVE, '--label', 'com.docker.compose.project=other', '--label', 'com.docker.compose.service=web', 'alpine:3.20', 'sleep', '600')
    refusal('refuses: wacrm-app-1 belongs to another project', foreign_live, 'not a WACRM app container')

    for title, base_variant, message in (('refuses: base container does not answer, current kept', 'no-answer', 'does not answer HTTP'),
                                         ('refuses: only the base cannot reach the database, current kept', 'bad-db-key', 'keeping the current release')):
        try:
            make_state('swapped', 'ok', base_variant)
            write_expected()
            others = foreign_snapshot()
            arm()
            code, out = kit('rollback-app', '--execute', name=title)
            ok = (code != 0 and message in out and state_of(LIVE, '{{index .Config.Labels "org.opencontainers.image.revision"}}') == CAND_SHA
                  and state_of(LIVE, '{{.State.Running}}') == 'true' and state_of(PREV, '{{.State.Running}}') == 'false' and http(LIVE) == '200' and foreign_snapshot() == others)
            result(title, ok, out.strip()[-250:])
        except Exception as exc:
            result(title, False, str(exc)[:400])


def interruptions():
    """Interrupt the real kit around every mutating docker call, then simply run it again."""
    for kind, candidate in (('swapped', 'ok'), ('swapped', 'crash-loop'), ('dual', 'ok'), ('old-still-running', 'ok'), ('half-renamed', 'ok')):
        label = f'{kind}/{candidate}'
        try:
            make_state(kind, candidate)
            write_expected()
            arm()
            kit('rollback-app', '--execute', name=f'count {label}')
            steps = len(mutations())
        except Exception as exc:
            result(f'interrupted rollback {label}', False, str(exc)[:400])
            continue
        failures, runs = [], 0
        for mode in ('kill-before', 'kill-after', 'fail'):
            for at in range(1, steps + 1):
                try:
                    make_state(kind, candidate)
                    write_expected()
                    e = expected()
                    others = foreign_snapshot()
                    arm(mode, at)
                    code, first = kit('rollback-app', '--execute', name=f'{label} {mode} #{at}')
                    interrupted = code != 0
                    arm()
                    code2, second = kit('rollback-app', '--execute', name=f'{label} resume after {mode} #{at}')
                    problems = base_is_serving(e) + ([] if foreign_snapshot() == others else ['others changed'])
                    if not interrupted:
                        problems.append('the interruption did not happen')
                    if code2 != 0:
                        problems.append(f'resume exit {code2}: {second.strip()[-200:]}')
                    if problems:
                        failures.append(f'{mode}#{at}: {problems}')
                except Exception as exc:
                    failures.append(f'{mode}#{at}: {type(exc).__name__}: {exc}'[:300])
                runs += 1
        result(f'interrupted and resumed: {label}', not failures and steps > 0, f'{steps} mutating calls, {runs} interruptions' + (f'; FAILURES: {failures[:6]}' if failures else ', all recovered'))


def artifacts_and_gates():
    out = WORK / 'artifacts'
    try:
        make_state('base-only')
        wait(lambda: state_of(LIVE, '{{.State.Health.Status}}') == 'healthy', 'base healthy')
        # guards of `load` need the analysed compose chain and env file of the live container
        (WORK / 'env').write_text('LAB=1\n')
        files = docker('inspect', '-f', '{{index .Config.Labels "com.docker.compose.project.config_files"}}', LIVE)
        sha = lambda p: hashlib.sha256(pathlib.Path(p).read_bytes()).hexdigest()
        extra = {'compose_list_sha': hashlib.sha256((files + '\n').encode()).hexdigest(),
                 'compose_content_sha': hashlib.sha256(''.join(sha(p) + '\n' for p in files.split(',')).encode()).hexdigest(), 'compose_env_sha': sha(WORK / 'env')}
        write_expected(extra)
        sh('docker', 'image', 'rm', CAND_TAG, check=False)
        base_id = docker('image', 'inspect', '-f', '{{.Id}}', BASE_TAG)

        def load(name, digest=None):
            z = out / f'{name}.zip'
            digest = digest or 'sha256:' + sha(z)
            arm()
            return kit('load', '--artifact', str(z), '--github-digest', digest, '--execute', name=f'load {name}')

        for name, reason in EXPECTED_REASON.items():
            digest = 'sha256:' + sha(out / 'good.zip') if name == 'altered-zip' else None
            code, text = load(name, digest)
            present = sh('docker', 'image', 'inspect', CAND_TAG, check=False).returncode == 0
            ok = code != 0 and f'ABORT:' in text and reason in text and not mutations() and not present and docker('image', 'inspect', '-f', '{{.Id}}', BASE_TAG) == base_id
            result(f'rejected for its own reason: {name}', ok, f'expected "{reason}" | got: {text.strip()[-200:]}')
        before = foreign_snapshot()[0]
        code, text = load('good')
        loaded = sh('docker', 'image', 'inspect', '-f', '{{.Id}}', CAND_TAG, check=False).stdout.strip()
        inv = json.loads((EV / 'save-inventory-of-loaded-artifact.json').read_text())
        ids = {inv['index.json']['manifests'][0]['digest'], inv['oci_manifest']['config']['digest']}
        result('real docker save artifact accepted and loaded by id', code == 0 and 'LOADED' in text and loaded in ids, f'loaded={loaded} | {text.strip()[-200:]}')
        result('rollback image untouched by the load', docker('image', 'inspect', '-f', '{{.Id}}', BASE_TAG) == base_id, base_id)
        result('load protects the image with a stopped container and touches nothing else',
               state_of('wacrm-preflight-62973a82', '{{.State.Running}}') == 'false' and [r for r in foreign_snapshot()[0] if not r.startswith('wacrm-preflight-62973a82 ')] == before, '')
        images = sorted(docker('images', '--no-trunc', '--format', '{{.Repository}}:{{.Tag}} {{.ID}}').splitlines())
        code, text = load('good')
        result('second load is a no-op', code == 0 and 'ALREADY LOADED' in text and not mutations()
               and sorted(docker('images', '--no-trunc', '--format', '{{.Repository}}:{{.Tag}} {{.ID}}').splitlines()) == images, text.strip()[-200:])
        docker('rm', 'wacrm-preflight-62973a82')
        scenario('rollback with the candidate image loaded by the kit', lambda: make_state('swapped'))
    except Exception as exc:
        result('artifact tests', False, f'{type(exc).__name__}: {exc}'[:600])
    codes = [sh('bash', str(KIT / 'release' / 'ops' / 'deploy' / script), '--execute', CAND_TAG, check=False).returncode for script in ('deploy.sh', 'lab-private-rollback.sh')]
    result('internal scripts refuse to run without the kit', codes == [64, 64], str(codes))


def main():
    WORK.mkdir(parents=True, exist_ok=True)
    EV.mkdir(exist_ok=True)
    shutil.copytree(HERE / 'kit', KIT)
    (KIT / 'state').mkdir(mode=0o700)
    (WORK / 'env').write_text('LAB=1\n')
    install_shim()
    arm()
    build_images()
    make_artifacts()
    switch_to_containerd_store()
    start_world()
    isolation_proofs()
    scenarios()
    interruptions()
    artifacts_and_gates()
    timings()
    failed = [r for r in RESULTS if not r[1]]
    (EV / 'results.tsv').write_text(''.join(f"{'PASS' if ok else 'FAIL'}\t{s}\t{d}\n" for s, ok, d in RESULTS))
    log(f'TOTAL {len(RESULTS)} scenarios, {len(failed)} FAIL')
    return 1 if failed else 0


if __name__ == '__main__':
    sys.exit(main())
