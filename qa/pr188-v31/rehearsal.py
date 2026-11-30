#!/usr/bin/env python3
"""Full rehearsal of the kit's own commands (backup, storage, migrate, load, deploy, activate, deactivate, rollback) with a real Docker
engine, real PostgreSQL/PostgREST/Auth/Storage and synthetic data. Runs as root, ONLY on a disposable GitHub-hosted runner.
Production-like paths (/opt/apps/wacrm, /opt/backups/wacrm) exist only on that runner. No server is contacted."""
import hashlib
import json
import os
import pathlib
import re
import secrets
import shutil
import subprocess
import sys
import time

import lab  # shared helpers; refuses to import outside a GitHub-hosted runner
from lab import BASE_SHA, BASE_TAG, CAND_SHA, CAND_TAG, EV, LIVE, WORK, docker, log, result, sh, state_of, wait

HERE = pathlib.Path(__file__).resolve().parent
APP = pathlib.Path('/opt/apps/wacrm')
BACKUPS = pathlib.Path('/opt/backups/wacrm')
KIT = BACKUPS / 'pr188-kit-v3.1-rehearsal'
STORAGE = pathlib.Path('/opt/apps/supabase/volumes/storage')
OLD_OVERRIDE = pathlib.Path('/opt/apps/wacrm-releases/older/ops/deploy/candidate.override.yml')
PG = secrets.token_hex(24)
CUTOFF = '2026-11-29 05:00:00+00'
IDS = {}


def psql(sql, user='postgres', db='postgres', check=True):
    return sh('docker', 'exec', '-i', 'supabase-db', 'psql', '-U', user, '-d', db, '-XqAt', '-v', 'ON_ERROR_STOP=1', stdin=sql, check=check)


def query(sql):
    return psql(sql).stdout.strip()


def kit(*args, name):
    p = sh(sys.executable, '-B', '-I', str(KIT / 'kit.py'), *args, check=False, timeout=1500)
    out = p.stdout + p.stderr
    with open(EV / 'kit-output.log', 'a') as fh:
        fh.write(f'\n=== [{name}] kit.py {" ".join(args)} -> exit {p.returncode}\n{out}')
    return p.returncode, out


def expect(title, args, ok_text, code=0):
    rc, out = kit(*args, name=title)
    good = (rc == 0) == (code == 0) and ok_text in out
    fails = [x for x in out.splitlines() if x.startswith(('FAIL', 'ABORT', 'DECISION'))]
    result(title, good, f'exit={rc} expected "{ok_text}" | ' + ' || '.join(fails)[-500:] + ('' if good else ' | tail: ' + out.strip()[-600:]))
    return good, out


# ---------------------------------------------------------------- backend with real schemas
def backend():
    for image in ('supabase/postgres:17.6.1.136', 'supabase/gotrue:v2.189.0', 'postgrest/postgrest:v14.12', 'supabase/storage-api:v1.60.4', 'caddy:2-alpine', 'alpine:3.20'):
        docker('pull', '-q', image, timeout=900)
    docker('network', 'create', '--internal', '--subnet', '172.31.99.0/24', 'edge_proxy')  # fixed subnet: the proxy keeps its address across restarts
    for net in ('lab_back', 'other_net'):
        docker('network', 'create', '--internal', net)
    docker('run', '-d', '--name', 'supabase-db', '--network', 'lab_back', '--network-alias', 'db', '-e', f'POSTGRES_PASSWORD={PG}', '-e', f'JWT_SECRET={lab.JWT_SECRET}', 'supabase/postgres:17.6.1.136')
    wait(lambda: psql('select 1', user='supabase_admin', check=False).stdout.strip() == '1', 'database', 180)
    time.sleep(5)
    wait(lambda: psql('select 1', user='supabase_admin', check=False).stdout.strip() == '1', 'database stable', 120)
    for role in ('authenticator', 'supabase_auth_admin', 'supabase_storage_admin', 'postgres'):
        psql(f"alter role {role} with login password '{PG}';", user='supabase_admin')
    docker('run', '-d', '--name', 'auth', '--network', 'lab_back', '-e', 'GOTRUE_API_HOST=0.0.0.0', '-e', 'GOTRUE_API_PORT=9999', '-e', 'API_EXTERNAL_URL=http://gw:8000',
           '-e', 'GOTRUE_SITE_URL=http://app:3000', '-e', 'GOTRUE_DB_DRIVER=postgres', '-e', f'GOTRUE_DB_DATABASE_URL=postgres://supabase_auth_admin:{PG}@db:5432/postgres',
           '-e', f'GOTRUE_JWT_SECRET={lab.JWT_SECRET}', '-e', 'GOTRUE_JWT_AUD=authenticated', '-e', 'GOTRUE_JWT_DEFAULT_GROUP_NAME=authenticated',
           '-e', 'GOTRUE_JWT_ADMIN_ROLES=service_role', '-e', 'GOTRUE_DISABLE_SIGNUP=true', '-e', 'GOTRUE_EXTERNAL_EMAIL_ENABLED=true', '-e', 'GOTRUE_MAILER_AUTOCONFIRM=true',
           'supabase/gotrue:v2.189.0')
    docker('run', '-d', '--name', 'storage', '--network', 'lab_back', '-e', f'ANON_KEY={lab.ANON}', '-e', f'SERVICE_KEY={lab.SERVICE}', '-e', f'PGRST_JWT_SECRET={lab.JWT_SECRET}',
           '-e', f'AUTH_JWT_SECRET={lab.JWT_SECRET}', '-e', 'POSTGREST_URL=http://rest:3000', '-e', f'DATABASE_URL=postgres://supabase_storage_admin:{PG}@db:5432/postgres',
           '-e', 'STORAGE_BACKEND=file', '-e', 'FILE_STORAGE_BACKEND_PATH=/var/lib/storage', '-e', 'FILE_SIZE_LIMIT=52428800', '-e', 'ENABLE_IMAGE_TRANSFORMATION=false',
           '-e', 'TENANT_ID=qa', '-e', 'REGION=local', '-e', 'GLOBAL_S3_BUCKET=qa', 'supabase/storage-api:v1.60.4')
    for q in ('select id, email, raw_user_meta_data from auth.users limit 0', 'select provider_id from auth.identities limit 0',
              'select id, public, file_size_limit, allowed_mime_types from storage.buckets limit 0', 'select bucket_id, name, storage.foldername(name) from storage.objects limit 0', 'select auth.uid()'):
        wait(lambda: psql(q, check=False).returncode == 0, q, 240)
    ws = pathlib.Path(os.environ['GITHUB_WORKSPACE'])
    new = '20261207000000_confirmed_orders_visibility_cutoff.sql'
    applied = 0
    for f in sorted((ws / 'supabase' / 'migrations').glob('*.sql')):
        if f.name != new:
            p = psql(f.read_text(), check=False)
            if p.returncode:
                raise RuntimeError(f'migration {f.name}: {p.stderr[-400:]}')
            applied += 1
    psql((ws / 'supabase' / 'ci' / 'verify-schema.sql').read_text())
    result('backend: production migrations applied without the new one', applied == 142, f'{applied} migrations')
    psql('create database _supabase with owner supabase_admin', user='supabase_admin')
    psql('create table public.analytics_placeholder (id int); insert into public.analytics_placeholder values (1)', user='supabase_admin', db='_supabase')
    docker('run', '-d', '--name', 'rest', '--network', 'lab_back', '-e', f'PGRST_DB_URI=postgres://authenticator:{PG}@db:5432/postgres', '-e', 'PGRST_DB_SCHEMAS=public',
           '-e', 'PGRST_DB_EXTRA_SEARCH_PATH=public,extensions', '-e', 'PGRST_DB_ANON_ROLE=anon', '-e', f'PGRST_JWT_SECRET={lab.JWT_SECRET}', 'postgrest/postgrest:v14.12')
    (WORK / 'gw.Caddyfile').write_text(':8000 {\n\thandle_path /rest/v1/* {\n\t\treverse_proxy rest:3000\n\t}\n\thandle_path /auth/v1/* {\n\t\treverse_proxy auth:9999\n\t}\n}\n')
    docker('run', '-d', '--name', 'gw', '--network', 'lab_back', '-v', f'{WORK}/gw.Caddyfile:/etc/caddy/Caddyfile:ro', 'caddy:2-alpine')


def synthetic_data():
    users = ('owner', 'logistica', 'supervisor', 'comercial', 'viewer', 'sinarea', 'otracuenta', 'flagoff')
    js = ('const key=process.env.K;(async()=>{for(const n of ' + json.dumps(users) + "){const r=await fetch('http://gw:8000/auth/v1/admin/users',{method:'POST',"
          "headers:{apikey:key,authorization:'Bearer '+key,'content-type':'application/json'},body:JSON.stringify({email:n+'@qa.example.invalid',password:process.env.P,email_confirm:true,user_metadata:{full_name:'QA '+n}})});"
          "if(!r.ok)throw new Error(n+' '+r.status+' '+await r.text())}console.log('ok')})()")
    wait(lambda: sh('docker', 'run', '--rm', '--network', 'lab_back', '--entrypoint', 'node', BASE_TAG, '-e', "fetch('http://gw:8000/auth/v1/health').then(r=>process.exit(r.ok?0:1)).catch(()=>process.exit(1))", check=False).returncode == 0, 'auth', 180)
    sh('docker', 'run', '--rm', '--network', 'lab_back', '-e', f'K={lab.SERVICE}', '-e', f'P={secrets.token_hex(16)}', '--entrypoint', 'node', BASE_TAG, '-e', js)
    psql((HERE / 'seed.sql').read_text().replace(':\'bulk\'', "'0'"))
    IDS.update(account=query('select a from qa.ids'), phone='900000000000001')
    psql(f"""insert into public.whatsapp_config (account_id, user_id, phone_number_id, access_token, status)
             select a, owner, '{IDS['phone']}', 'synthetic', 'connected' from qa.ids;
             with f as (insert into public.flows (account_id, user_id, name, trigger_type) select a, owner, 'flujo sintetico', 'manual' from qa.ids returning id)
             insert into public.flow_nodes (flow_id, node_key, node_type, config) select id, 'n1', 'send_message', '{{"text": "Somos InkaClick (texto sintetico)"}}'::jsonb from f;
             notify pgrst, 'reload schema';""")
    STORAGE.mkdir(parents=True, exist_ok=True)
    for i in range(40):
        (STORAGE / 'stub' / f'account-{i % 4}').mkdir(parents=True, exist_ok=True)
        (STORAGE / 'stub' / f'account-{i % 4}' / f'file-{i}.bin').write_bytes(secrets.token_bytes(64 * 1024))
    result('backend: synthetic data', int(query('select count(*) from public.order_confirmations')) >= 100, query('select count(*) from public.order_confirmations') + ' orders')


# ---------------------------------------------------------------- production-like application, proxy and paths
def application_and_proxy():
    for d in (APP, BACKUPS / 'deploy-state', BACKUPS / 'migrations-applied', OLD_OVERRIDE.parent):
        d.mkdir(parents=True, exist_ok=True)
    os.chmod(BACKUPS / 'deploy-state', 0o700)
    (APP / '.env.local').write_text('\n'.join([
        'NEXT_PUBLIC_SUPABASE_URL=http://gw:8000', f'NEXT_PUBLIC_SUPABASE_ANON_KEY={lab.ANON}', f'SUPABASE_SERVICE_ROLE_KEY={lab.SERVICE}', f'ENCRYPTION_KEY={"0" * 64}',
        'META_APP_SECRET=synthetic', 'FLOW_RECOVERY_ACTIVE=true', 'INKACLICK_ORDERS_ENABLED=false', 'SHALOM_TRACKING_ENABLED=false']) + '\n')
    os.chmod(APP / '.env.local', 0o600)
    # same healthcheck and restart policy as the repository's production compose file
    (APP / 'docker-compose.yml').write_text("""name: wacrm
services:
  app:
    image: wacrm-app:placeholder
    env_file:
      - .env.local
    environment:
      PORT: 3000
      HOSTNAME: 0.0.0.0
    restart: unless-stopped
    healthcheck:
      test: ['CMD', 'node', '-e', "fetch('http://localhost:3000').then((r)=>process.exit(r.ok||r.status<500?0:1)).catch(()=>process.exit(1))"]
      interval: 30s
      timeout: 5s
      retries: 3
      start_period: 15s
    networks:
      lab_back: {}
      edge_proxy: {}
networks:
  lab_back:
    external: true
  edge_proxy:
    external: true
""")
    shutil.copy(KIT / 'release' / 'ops' / 'deploy' / 'candidate.override.yml', OLD_OVERRIDE)
    first = 'wacrm-app-cand-20261130T062513Z'
    image_override = BACKUPS / 'deploy-state' / '20261130T062513Z-image-override.yml'
    image_override.write_text(f'services:\n  app:\n    image: {BASE_TAG}\n')
    sh('docker', 'compose', '--project-directory', str(APP), '-p', 'wacrm-cand-20261130t062513z', '-f', str(APP / 'docker-compose.yml'), '-f', str(OLD_OVERRIDE),
       '-f', str(image_override), '-f', str(KIT / 'release' / 'ops' / 'deploy' / 'candidate.override.yml'), 'up', '-d', '--no-build', '--no-deps', 'app', env={**os.environ, 'CAND_NAME': first})
    lab.publish(first)
    docker('rename', first, LIVE)
    wait(lambda: lab.http(LIVE, '/api/health/ready') == '200', 'application ready')
    wait(lambda: state_of(LIVE, '{{.State.Health.Status}}') == 'healthy', 'application healthy', 120)
    (WORK / 'Caddyfile').write_text(f'{{\n\tskip_install_trust\n}}\ncrm.globaltechup.com {{\n\ttls internal\n\treverse_proxy {LIVE}:3000\n}}\n')
    docker('run', '-d', '--name', 'dentalpin-caddy-1', '--network', 'edge_proxy', '--ip', '172.31.99.250', '-v', f'{WORK}/Caddyfile:/etc/caddy/Caddyfile:ro', 'caddy:2-alpine')
    wait(lambda: sh('docker', 'exec', 'dentalpin-caddy-1', 'test', '-s', '/data/caddy/pki/authorities/local/root.crt', check=False).returncode == 0, 'proxy CA', 60)
    docker('cp', 'dentalpin-caddy-1:/data/caddy/pki/authorities/local/root.crt', '/usr/local/share/ca-certificates/rblab-caddy.crt')
    sh('update-ca-certificates')
    (WORK / 'forward.py').write_text(FORWARDER)
    ip = state_of('dentalpin-caddy-1', '{{(index .NetworkSettings.Networks "edge_proxy").IPAddress}}')
    subprocess.Popen([sys.executable, str(WORK / 'forward.py'), ip], stdout=open(EV / 'forwarder.log', 'w'), stderr=subprocess.STDOUT)
    wait(lambda: sh('curl', '--noproxy', '*', '-s', '-o', '/dev/null', '--max-time', '5', '--resolve', 'crm.globaltechup.com:443:127.0.0.1', 'https://crm.globaltechup.com/login', check=False).returncode == 0, 'public route', 60)
    for name in ('dentalpin-backend-1', 'dentalpin-frontend-1', 'supabase-spa-db'):
        docker('run', '-d', '--name', name, '--network', 'other_net', '--restart', 'unless-stopped', 'alpine:3.20', 'sleep', 'infinity')
    docker('run', '-d', '--name', 'lab-probe', '--network', 'edge_proxy', 'alpine:3.20', 'sleep', 'infinity')
    (BACKUPS / 'migrations-applied' / '20261206000002_order_state_filters.applied').write_text('synthetic record\n')


FORWARDER = '''import socket, sys, threading
target = sys.argv[1]
def pipe(a, b):
    try:
        while True:
            d = a.recv(65536)
            if not d:
                break
            b.sendall(d)
    except OSError:
        pass
    finally:
        for s in (a, b):
            try: s.shutdown(socket.SHUT_RDWR)
            except OSError: pass
srv = socket.socket(); srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1); srv.bind(('127.0.0.1', 443)); srv.listen(64)
while True:
    c, _ = srv.accept()
    try:
        u = socket.create_connection((target, 443), timeout=10); u.settimeout(None)
    except OSError:
        c.close(); continue
    threading.Thread(target=pipe, args=(c, u), daemon=True).start(); threading.Thread(target=pipe, args=(u, c), daemon=True).start()
'''


def configure_kit():
    """expected.json for THIS disposable world. Same keys as the real one; only values differ."""
    sha = lambda p: hashlib.sha256(pathlib.Path(p).read_bytes()).hexdigest()
    files = docker('inspect', '-f', '{{index .Config.Labels "com.docker.compose.project.config_files"}}', LIVE)
    e = {
        'live_container': LIVE, 'base_tag': BASE_TAG, 'base_image_id': docker('image', 'inspect', '-f', '{{.Id}}', BASE_TAG), 'base_commit': BASE_SHA, 'base_tree': lab.TREES[BASE_SHA],
        'candidate_tag': CAND_TAG, 'candidate_commit': CAND_SHA, 'candidate_tree': lab.TREES[CAND_SHA], 'env_file': str(APP / '.env.local'),
        'compose_list_sha': hashlib.sha256((files + '\n').encode()).hexdigest(),
        'compose_content_sha': hashlib.sha256(''.join(sha(p) + '\n' for p in files.split(',')).encode()).hexdigest(), 'compose_env_sha': sha(APP / '.env.local'),
        'account_id': IDS['account'], 'phone_number_id': IDS['phone'], 'migration_file': '20261207000000_confirmed_orders_visibility_cutoff.sql',
        'migration_sha256': sha(KIT / 'sql' / '20261207000000_confirmed_orders_visibility_cutoff.sql'),
        'column_comment': 'Fixed per-account confirmed_at cutoff for /confirmed-orders list ONLY. NULL keeps all records visible.',
        'applied_dir': str(BACKUPS / 'migrations-applied'), 'latest_applied': '20261206000002', 'deploy_state': str(BACKUPS / 'deploy-state' / 'last.env'),
        'backup_files': ['postgres.dump', '_supabase.dump', 'globals.sql', 'config/operativa.tar.gz'],
        'backup_tables': ['public order_confirmations', 'public order_integration_settings', 'public order_financials', 'public messages', 'auth users', 'storage objects'],
        'max_backup_age_hours': 6, 'min_disk_free_gb': 5, 'min_mem_available_gb': 2, 'max_load': 1000,
        'min_observation_minutes': 3,  # production: 30
        'owner_confirmation_lines': [f'CONFIRMO que la cuenta {IDS["account"]} es la operacion WACRM de InkaClick',
                                     'ACEPTO ocultar de la lista pedidos anteriores al 29/11/2026 aunque tengan saldo, logistica o envio pendientes'],
        'bin_path': '/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin', 'deploy_script': 'release/ops/deploy/deploy.sh', 'deploy_lock': '/var/lock/wacrm-deploy.lock',
        'edge_network': 'edge_proxy', 'public_alias': LIVE, 'proxy_container': 'dentalpin-caddy-1', 'db_container': 'supabase-db', 'preflight_container': 'wacrm-preflight-62973a82',
        'storage_dir': str(STORAGE), 'backup_root': str(BACKUPS), 'load_samples': 2, 'load_sample_seconds': 2, 'ready_attempts': 45, 'ready_seconds': 2,
    }
    seal(e)
    return e


def seal(e):
    (KIT / 'expected.json').write_text(json.dumps(e, indent=2))
    files = [p for p in KIT.rglob('*') if p.is_file() and p.relative_to(KIT).parts[0] != 'state' and p.name != 'SHA256SUMS']
    (KIT / 'SHA256SUMS').write_text(''.join(f'{hashlib.sha256(p.read_bytes()).hexdigest()}  {p.relative_to(KIT).as_posix()}\n' for p in sorted(files)))


def counts_sql():
    return f"""BEGIN TRANSACTION ISOLATION LEVEL REPEATABLE READ READ ONLY;
SELECT count(*) total, count(*) FILTER (WHERE confirmed_at < '{CUTOFF}') hasta_28,
       md5(string_agg(id::text || '|' || extract(epoch from confirmed_at)::text || '|' || price::text, ',' ORDER BY id) FILTER (WHERE confirmed_at < '{CUTOFF}')) huella
FROM public.order_confirmations WHERE account_id = '{IDS['account']}';
ROLLBACK;
"""


def foreign():
    rows = []
    for name in ('supabase-db', 'auth', 'storage', 'rest', 'gw', 'dentalpin-caddy-1', 'dentalpin-backend-1', 'dentalpin-frontend-1', 'supabase-spa-db', 'lab-probe'):
        rows.append(name + ' ' + state_of(name, '{{.Id}} {{.State.Running}} {{.State.StartedAt}} {{.RestartCount}}'))
    return rows


def data_digest():
    return query("select md5(string_agg(t, ',')) from (select 'o' || count(*) || md5(string_agg((to_jsonb(x))::text, '' order by x.id)) t from public.order_confirmations x "
                 "union all select 'f' || count(*) from public.order_financials union all select 'c' || count(*) from public.contacts "
                 "union all select 'm' || count(*) from public.messages union all select 's' || count(*) from public.order_shipments) q")


# ---------------------------------------------------------------- scenarios
def order_before_anything():
    for title, args, text in (('order: deploy before backup and migration is refused', ('deploy', '--execute'), 'NO-GO'),
                              ('order: activation before deploy is refused', ('activate', '--execute'), 'guards of pre-activate did not pass'),
                              ('order: migration before backup is refused', ('migrate', '--execute'), 'guards of pre-migration did not pass')):
        expect(title, args, 'ABORT' if text == 'NO-GO' else text, code=1)
    result('order: nothing was changed by the refused commands', query("select count(*) from information_schema.columns where column_name='confirmed_orders_visible_from'") == '0' and state_of(LIVE, '{{.Config.Image}}') == BASE_TAG, '')


def backups():
    expect('backup: dry-run writes nothing', ('backup',), 'DRY-RUN')
    result('backup: no directory after the dry-run', not list(BACKUPS.glob('pr188-predeploy-*')), '')
    good, out = expect('backup: real pg_dump of both databases, globals and configuration', ('backup', '--execute'), 'BACKUP=')
    if not good:
        return
    b = pathlib.Path((KIT / 'state' / 'backup-dir').read_text().strip())
    IDS['backup'] = str(b)
    listing = {p.relative_to(b).as_posix(): p.stat().st_size for p in b.rglob('*') if p.is_file()}
    shutil.copy(b / 'reference_counts.txt', EV / 'reference_counts.txt')
    result('backup: files present and checksums verify', sh('bash', '-c', f'cd "{b}" && sha256sum -c --quiet SHA256SUMS', check=False).returncode == 0 and all(v > 0 for k, v in listing.items() if k.endswith(('.dump', '.sql'))), json.dumps(listing))
    expect('storage backup: real tar', ('backup-storage', '--execute'), 'STORAGE=')
    expect('storage backup: verified archive is reused', ('backup-storage', '--execute'), 'verified')
    archive = b / 'storage.tar'
    original = archive.read_bytes()
    archive.write_bytes(original[:-1] + bytes([original[-1] ^ 1]))
    expect('storage backup: a corrupted archive is refused', ('backup-storage', '--execute'), 'checksum differs', code=1)
    archive.write_bytes(original)
    marker = b / 'storage.complete.json'
    kept = marker.read_text()
    marker.unlink()
    expect('storage backup: an unfinished archive is refused', ('backup-storage', '--execute'), 'storage.complete.json', code=1)
    marker.write_text(kept)
    expect('storage backup: restored evidence verifies again', ('backup-storage', '--execute'), 'verified')


def restore_rehearsal():
    """RESTORE-PLAN in a second, network-less PostgreSQL: globals, restore, same reference counts, same files."""
    if 'backup' not in IDS:
        return result('restore: skipped, no backup', False, '')
    b = pathlib.Path(IDS['backup'])
    docker('run', '-d', '--name', 'restore-db', '--network', 'none', '-e', f'POSTGRES_PASSWORD={PG}', 'supabase/postgres:17.6.1.136')
    run = lambda *a, stdin=None: sh('docker', 'exec', '-i', 'restore-db', *a, stdin=stdin, check=False, timeout=900)
    wait(lambda: run('psql', '-U', 'supabase_admin', '-d', 'postgres', '-Atc', 'select 1').stdout.strip() == '1', 'restore database', 180)
    time.sleep(5)
    globals_errors = [x for x in run('psql', '-U', 'supabase_admin', '-d', 'postgres', stdin=(b / 'globals.sql').read_text()).stderr.splitlines() if 'ERROR' in x]
    run('psql', '-U', 'supabase_admin', '-d', 'postgres', '-c', 'create database restore_test template template0')
    docker('cp', str(b / 'postgres.dump'), 'restore-db:/tmp/postgres.dump')
    p = sh('docker', 'exec', 'restore-db', 'pg_restore', '-U', 'supabase_admin', '-d', 'restore_test', '/tmp/postgres.dump', check=False, timeout=900)
    errors = [x for x in p.stderr.splitlines() if 'error:' in x.lower()]
    (EV / 'restore-errors.log').write_text('\n'.join(globals_errors + errors) + '\n')
    counts = run('psql', '-U', 'supabase_admin', '-d', 'restore_test', '-XqAt', stdin=(KIT / 'sql' / 'reference_counts.sql').read_text()).stdout
    (EV / 'restore-counts.txt').write_text(counts)
    reference = (b / 'reference_counts.txt').read_text()
    diff = sorted(set(reference.split('\n')) ^ set(counts.split('\n')))
    result('restore: reference counts and fingerprint identical after pg_restore', counts.strip() == reference.strip(), f'differences={diff[:8]} pg_restore_errors={len(errors)} globals_errors={len(globals_errors)}')
    result('restore: pg_restore without errors', not errors, f'{len(errors)} errors, first: {errors[:3]}')
    out = WORK / 'storage-restore'
    out.mkdir()
    sh('tar', '-C', str(out), '-xf', str(b / 'storage.tar'))
    same = lambda root: {p.relative_to(root).as_posix(): hashlib.sha256(p.read_bytes()).hexdigest() for p in root.rglob('*') if p.is_file()}
    result('restore: storage files identical', same(out / 'storage') == same(STORAGE), f'{len(same(out / "storage"))} files')
    docker('rm', '-f', '-v', 'restore-db')


def migration():
    before = data_digest()
    others = foreign()
    expect('migrate: dry-run', ('migrate',), 'DRY-RUN')
    result('migrate: column absent after the dry-run', query("select count(*) from information_schema.columns where column_name='confirmed_orders_visible_from'") == '0', '')
    expect('migrate: real, with real PostgREST reload', ('migrate', '--execute'), 'MIGRATED')
    expect('migrate: post-migration guard', ('check', 'post-migration'), 'GO')
    result('migrate: data untouched, old application still ready, other services untouched',
           data_digest() == before and lab.http(LIVE, '/api/health/ready') == '200' and foreign() == others, '')
    expect('migrate: second run is verified no-op', ('migrate', '--execute'), 'ALREADY APPLIED')
    record = BACKUPS / 'migrations-applied' / '20261207000000_confirmed_orders_visibility_cutoff.applied'
    kept = record.read_text()
    record.unlink()
    expect('finding 1 (real): verified column without record is only announced in dry-run', ('migrate',), 'PARTIAL STATE')
    comment = query("select col_description('public.order_integration_settings'::regclass, (select attnum from pg_attribute where attrelid='public.order_integration_settings'::regclass and attname='confirmed_orders_visible_from'))")
    psql("comment on column public.order_integration_settings.confirmed_orders_visible_from is 'someone else'")
    expect('finding 1 (real): another structure is not recorded', ('migrate', '--execute'), 'guards of migration-recovery did not pass', code=1)
    result('finding 1 (real): no record written', not record.exists(), '')
    psql("comment on column public.order_integration_settings.confirmed_orders_visible_from is '" + comment.replace("'", "''") + "'")
    journal = KIT / 'state' / 'journal.jsonl'
    saved = journal.read_text()
    journal.write_text('')
    expect('finding 1 (real): a column this kit did not create is not recorded', ('migrate', '--execute'), 'guards of migration-recovery did not pass', code=1)
    journal.write_text(saved)
    record.write_text('sha256: 0000\n')
    expect('finding 1 (real): a foreign record is not overwritten', ('migrate', '--execute'), 'guards of migration-recovery did not pass', code=1)
    result('finding 1 (real): foreign record preserved', record.read_text() == 'sha256: 0000\n', '')
    record.unlink()
    expect('finding 1 (real): verified recovery writes the record', ('migrate', '--execute'), 'RECOVERED')
    result('finding 1 (real): record has the migration checksum', 'sha256: ' in record.read_text() and kept.splitlines()[2] in record.read_text(), '')


def artifact_zip():
    z = WORK / 'artifact.zip'
    digest = (WORK / 'artifact.digest').read_text().strip()
    return z, digest


def probe_start():
    sh('docker', 'exec', '-d', 'lab-probe', 'sh', '-c', lab.PROBE.replace('http://dentalpin-caddy-1/login', f'http://{LIVE}:3000/login'))
    time.sleep(3)


def probe_stop(name):
    docker('exec', 'lab-probe', 'touch', '/tmp/stop')
    wait(lambda: 'end' in sh('docker', 'exec', 'lab-probe', 'cat', '/tmp/p', check=False).stdout, 'probe end', 30)
    rows = docker('exec', 'lab-probe', 'cat', '/tmp/p')
    (EV / f'probe-{name}.tsv').write_text(rows + '\n')
    return sum(r.endswith('ok') for r in rows.split('\n')), sum(r.endswith('fail') for r in rows.split('\n'))


def load_and_deploy():
    z, digest = artifact_zip()
    expect('load: the zip published by upload-artifact, with the digest from the GitHub API', ('load', '--artifact', str(z), '--github-digest', digest, '--execute'), 'LOADED')
    expect('load: second run is a no-op', ('load', '--artifact', str(z), '--github-digest', digest, '--execute'), 'ALREADY LOADED')
    others = foreign()
    snapshot = lambda: docker('ps', '-a', '--no-trunc', '--format', '{{.ID}} {{.Names}} {{.State}}')
    before = snapshot()
    expect('deploy: real dry-run of deploy.sh passes', ('deploy',), 'DRY-RUN OK')
    result('deploy: dry-run changed no container', snapshot() == before, '')
    docker('stop', '-t', '5', 'dentalpin-caddy-1')
    expect('finding 2 (real): failing dry-run is NO-GO with a failing exit status', ('deploy',), 'NO-GO', code=1)
    docker('start', 'dentalpin-caddy-1')
    wait(lambda: sh('curl', '--noproxy', '*', '-s', '-o', '/dev/null', '--max-time', '5', '--resolve', 'crm.globaltechup.com:443:127.0.0.1', 'https://crm.globaltechup.com/login', check=False).returncode == 0, 'public route back', 60)
    others = foreign()
    digest_before = data_digest()
    probe_start()
    rc, out = kit('deploy', '--execute', name='deploy execute')
    ok_count, fail_count = probe_stop('deploy')
    swapped = state_of(LIVE, '{{index .Config.Labels "org.opencontainers.image.revision"}}') == CAND_SHA
    failed_checks = [x for x in out.splitlines() if x.startswith('FAIL')]
    result('deploy: real blue/green swap done by deploy.sh', swapped and 'CADDY_TO_CANDIDATE=PASS' in out, f'live revision is candidate={swapped}; probe ok={ok_count} fail={fail_count}')
    result('deploy: kit command ends successfully', rc == 0 and 'DEPLOYED' in out, f'exit={rc} failed post-deploy checks={failed_checks} tail={out.strip()[-250:]}')
    result('deploy: no cutoff, data and other services untouched', query('select count(*) from public.order_integration_settings where confirmed_orders_visible_from is not null') == '0' and data_digest() == digest_before and foreign() == others, '')
    expect('deploy: second run does nothing', ('deploy', '--execute'), 'ALREADY DEPLOYED')


def activation():
    wait(lambda: state_of(LIVE, '{{.State.Health.Status}}') == 'healthy', 'candidate healthy', 180)
    expect('observation: post-deploy guard with the filter off', ('check', 'post-deploy'), 'GO')
    expect('order: activation before the observation time is refused', ('activate', '--execute'), 'guards of pre-activate did not pass', code=1)
    e = json.loads((KIT / 'expected.json').read_text())
    started = time.time()
    time.sleep(e['min_observation_minutes'] * 60 + 15)
    log(f'observed {time.time() - started:.0f}s without the filter')
    expect('order: activation without owner confirmation is refused', ('activate', '--execute'), 'guards of pre-activate did not pass', code=1)
    (KIT / 'state' / 'OWNER-CONFIRMATION.txt').write_text('\n'.join(e['owner_confirmation_lines']) + '\n')  # synthetic owner, synthetic account
    before = data_digest()
    visible_all = query(f"select count(*) from public.order_confirmations where account_id='{IDS['account']}'")
    expect('activate: dry-run', ('activate',), 'DRY-RUN')
    result('activate: no cutoff after the dry-run', query('select count(*) from public.order_integration_settings where confirmed_orders_visible_from is not null') == '0', '')
    expect('activate: real', ('activate', '--execute'), 'ACTIVATED')
    rows = query("select account_id || '|' || (confirmed_orders_visible_from at time zone 'UTC') from public.order_integration_settings where confirmed_orders_visible_from is not null")
    result('activate: exactly the authorised account, the fixed instant', rows == f"{IDS['account']}|2026-11-29 05:00:00", rows)
    result('activate: no record changed', data_digest() == before and query(f"select count(*) from public.order_confirmations where account_id='{IDS['account']}'") == visible_all, f'{visible_all} orders')
    expect('activate: second run is a no-op', ('activate', '--execute'), 'ALREADY ACTIVE')
    expect('activate: post-activate guard', ('check', 'post-activate'), 'GO')
    containers = docker('ps', '-a', '--no-trunc', '--format', '{{.ID}} {{.Names}} {{.State}}')
    expect('deactivate: dry-run', ('deactivate',), 'DRY-RUN')
    expect('deactivate: real', ('deactivate', '--execute'), 'FILTER OFF')
    result('deactivate: cutoff NULL, column kept, containers and data untouched',
           query('select count(*) from public.order_integration_settings where confirmed_orders_visible_from is not null') == '0'
           and query("select count(*) from information_schema.columns where column_name='confirmed_orders_visible_from'") == '1'
           and docker('ps', '-a', '--no-trunc', '--format', '{{.ID}} {{.Names}} {{.State}}') == containers and data_digest() == before, '')
    expect('deactivate: second run is a no-op', ('deactivate', '--execute'), 'ALREADY INACTIVE')


def rollback_after_real_deploy():
    others = foreign()
    before = data_digest()
    expect('rollback: plan after a real deploy.sh cutover', ('rollback-app',), 'DRY-RUN')
    probe_start()
    expect('rollback: real, after the kit deployed', ('rollback-app', '--execute'), 'ROLLED BACK')
    ok_count, fail_count = probe_stop('rollback')
    result('rollback: base release serving and DB-ready; data and other services untouched',
           state_of(LIVE, '{{index .Config.Labels "org.opencontainers.image.revision"}}') == BASE_SHA and lab.http(LIVE, '/api/health/ready') == '200'
           and data_digest() == before and foreign() == others, f'probe ok={ok_count} fail={fail_count}')
    expect('rollback: second run does nothing', ('rollback-app', '--execute'), 'NOTHING TO DO')


def build_candidate_artifact():
    """First job: what build/pr188-image.yml does (synthetic build arguments); upload-artifact publishes the zip."""
    WORK.mkdir(parents=True, exist_ok=True)
    EV.mkdir(exist_ok=True)
    src = WORK / 'src'
    src.mkdir()
    ws = os.environ['GITHUB_WORKSPACE']
    sh('bash', '-c', f'git -C "{ws}" archive {CAND_SHA} | tar -x -C "{src}"')
    tree = sh('git', '-C', ws, 'rev-parse', f'{CAND_SHA}^{{tree}}').stdout.strip()
    docker('build', '--provenance=false', '--platform', 'linux/amd64', '--build-arg', 'NEXT_PUBLIC_SUPABASE_URL=http://gw:8000', '--build-arg', f'NEXT_PUBLIC_SUPABASE_ANON_KEY={lab.ANON}',
           '--build-arg', 'NEXT_PUBLIC_SITE_URL=http://app:3000', '--build-arg', 'NEXT_PUBLIC_APP_LOCALE=es', '--label', f'org.opencontainers.image.revision={CAND_SHA}',
           '--label', f'io.wacrm.source-tree={tree}', '-t', CAND_TAG, str(src), timeout=1500)
    release = pathlib.Path(ws) / 'release'
    release.mkdir()
    sh('bash', '-c', f'docker save {CAND_TAG} | gzip -1 > "{release}/image.tar.gz"')
    sh(sys.executable, '-I', str(HERE / 'kit' / 'build' / 'scan_image.py'), str(release / 'image.tar.gz'), str(release / 'scan-report.json'))
    (release / 'manifest.json').write_text(json.dumps({'source_sha': CAND_SHA, 'source_tree': tree, 'image_id': docker('image', 'inspect', '-f', '{{.Id}}', CAND_TAG), 'tag': CAND_TAG, 'platform': 'linux/amd64', 'deployed': False}, indent=2))
    sh('bash', '-c', f'cd "{release}" && sha256sum image.tar.gz manifest.json scan-report.json > SHA256SUMS && sha256sum -c SHA256SUMS')


def main():
    if os.geteuid() != 0:
        sys.exit('run with sudo -E')
    WORK.mkdir(parents=True, exist_ok=True)
    EV.mkdir(exist_ok=True)
    BACKUPS.mkdir(parents=True, exist_ok=True)
    shutil.copytree(HERE / 'kit', KIT)
    (KIT / 'state').mkdir(mode=0o700)
    ws = os.environ['GITHUB_WORKSPACE']
    sh('git', 'config', '--global', '--add', 'safe.directory', ws)
    # base image only: the candidate must arrive through the artifact and the kit
    src = WORK / 'src-base'
    src.mkdir()
    sh('bash', '-c', f'git -C "{ws}" archive {BASE_SHA} | tar -x -C "{src}"')
    for sha in (BASE_SHA, CAND_SHA):
        lab.TREES[sha] = sh('git', '-C', ws, 'rev-parse', f'{sha}^{{tree}}').stdout.strip()
    docker('build', '--provenance=false', '--build-arg', 'NEXT_PUBLIC_SUPABASE_URL=http://gw:8000', '--build-arg', f'NEXT_PUBLIC_SUPABASE_ANON_KEY={lab.ANON}',
           '--build-arg', 'NEXT_PUBLIC_SITE_URL=http://app:3000', '--build-arg', 'NEXT_PUBLIC_APP_LOCALE=es', '--label', f'org.opencontainers.image.revision={BASE_SHA}',
           '--label', f'io.wacrm.source-tree={lab.TREES[BASE_SHA]}', '-t', BASE_TAG, str(src), timeout=1500)
    sh('bash', '-c', f'docker save {BASE_TAG} | gzip -1 > "{WORK}/images.tar.gz"')
    lab.switch_to_containerd_store()
    backend()
    synthetic_data()
    # synthetic account in the data-count query (the real one is not published)
    (KIT / 'sql' / 'counts_and_fingerprint.sql').write_text(counts_sql())
    application_and_proxy()
    configure_kit()
    for net in ('edge_proxy', 'lab_back'):
        result(f'isolation: network {net} is internal', docker('network', 'inspect', '-f', '{{.Internal}}', net) == 'true', '')
    for step in (order_before_anything, backups, restore_rehearsal, migration, load_and_deploy, activation, rollback_after_real_deploy):
        try:
            step()
        except Exception as exc:
            result(f'step {step.__name__} did not finish', False, f'{type(exc).__name__}: {exc}'[:900])
    shutil.copy(KIT / 'state' / 'journal.jsonl', EV / 'journal.jsonl') if (KIT / 'state' / 'journal.jsonl').exists() else None
    failed = [r for r in lab.RESULTS if not r[1]]
    (EV / 'results.tsv').write_text(''.join(f"{'PASS' if ok else 'FAIL'}\t{s}\t{d}\n" for s, ok, d in lab.RESULTS))
    log(f'TOTAL {len(lab.RESULTS)} scenarios, {len(failed)} FAIL')
    sh('chmod', '-R', 'a+rX', str(EV))
    return 1 if failed else 0


if __name__ == '__main__':
    sys.exit(build_candidate_artifact() if sys.argv[1:] == ['artifact'] else main())
