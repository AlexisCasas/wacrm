#!/usr/bin/env python3
"""World setup (from the V3.1 rehearsal) for the V3.3 rehearsal (backup, storage, migrate, load, deploy, activate, deactivate, rollback) with a real Docker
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
KIT = BACKUPS / 'pr188-kit-v3.3-rehearsal'
STORAGE = pathlib.Path('/opt/apps/supabase/volumes/storage')
OLD_OVERRIDE = pathlib.Path('/opt/apps/wacrm-releases/older/ops/deploy/candidate.override.yml')
PG = secrets.token_hex(24)
CUTOFF = '2026-11-29 05:00:00+00'
IDS = {}


IMAGE_WORKFLOW = {'name': 'PR188 V33 rehearsal image (SYNTHETIC, never deploy)', 'path': '.github/workflows/pr188-v33-image.yml',
                  'scanner_path': 'qa/pr188-image/scan_image.py', 'branch': 'qa/pr188-v33-rehearsal-20261130', 'artifact': 'synthetic-pr188-image-62973a82'}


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
    routes = '\thandle_path /rest/v1/* {\n\t\treverse_proxy rest:3000\n\t}\n\thandle_path /auth/v1/* {\n\t\treverse_proxy auth:9999\n\t}\n'
    (WORK / 'gw.Caddyfile').write_text('{\n\tskip_install_trust\n}\n:8000 {\n' + routes + '}\nhttps://supabase.qa.test {\n\ttls internal\n' + routes + '}\n')
    docker('run', '-d', '--name', 'gw', '--network', 'lab_back', '--network-alias', 'supabase.qa.test', '-v', f'{WORK}/gw.Caddyfile:/etc/caddy/Caddyfile:ro', 'caddy:2-alpine')
    root_ca = '/data/caddy/pki/authorities/local/root.crt'
    wait(lambda: sh('docker', 'exec', 'gw', 'test', '-s', root_ca, check=False).returncode == 0, 'gateway CA', 60)
    docker('cp', 'gw:' + root_ca, str(WORK / 'gw-ca.crt'))
    os.chmod(WORK / 'gw-ca.crt', 0o644)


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
        'NEXT_PUBLIC_SUPABASE_URL=https://supabase.qa.test', f'NEXT_PUBLIC_SUPABASE_ANON_KEY={lab.ANON}', f'SUPABASE_SERVICE_ROLE_KEY={lab.SERVICE}',
        'NEXT_PUBLIC_SITE_URL=https://crm.qa.test', 'NEXT_PUBLIC_APP_LOCALE=es', f'ENCRYPTION_KEY={"0" * 64}',
        'META_APP_SECRET=synthetic', 'FLOW_RECOVERY_ACTIVE=true', 'INKACLICK_ORDERS_ENABLED=false', 'SHALOM_TRACKING_ENABLED=false']) + '\n')
    os.chmod(APP / '.env.local', 0o600)
    # same healthcheck and restart policy as the repository's production compose file
    (APP / 'docker-compose.yml').write_text(f"""name: wacrm
services:
  app:
    image: wacrm-app:placeholder
    env_file:
      - .env.local
    environment:
      PORT: 3000
      HOSTNAME: 0.0.0.0
      NODE_EXTRA_CA_CERTS: /etc/qa-gateway-ca.crt
    volumes:
      - {WORK}/gw-ca.crt:/etc/qa-gateway-ca.crt:ro
    restart: unless-stopped
    healthcheck:
      test: ['CMD', 'node', '-e', "fetch('http://localhost:3000').then((r)=>process.exit(r.ok||r.status<500?0:1)).catch(()=>process.exit(1))"]
      interval: 30s
      timeout: 5s
      retries: 3
      start_period: 15s
    networks:
      lab_back: {{}}
      edge_proxy: {{}}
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
        'github_repository': 'AlexisCasas/wacrm', 'image_workflow': dict(IMAGE_WORKFLOW),
        'min_observation_samples': 4, 'max_observation_gap_minutes': 3, 'max_observation_age_minutes': 3,
        'approval_reviewed_line': 'REVISE pedidos, pagos, cobranza, logistica, Shalom, webhooks y los otros tenants: sin anomalias',
        'approval_code_prefix': 'APRUEBO activar el filtro. Codigo de observacion:',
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
