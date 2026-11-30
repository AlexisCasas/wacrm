#!/usr/bin/env python3
"""PR #188 release kit, V3.3. One entry point:  python3 -B -I kit.py <command> [--execute] [options]

Without --execute NOTHING is written (no local file either; `deploy` runs the repository dry-run, which only takes its lock file).
Forward steps (backup, backup-storage, migrate, load, deploy, activate) are blocked by load and by every guard of their stage.
Emergency steps (rollback-app, deactivate) are NOT blocked by load or health. rollback-app never touches the database.
"""
import argparse
import base64
import datetime
import fcntl
import hashlib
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
import tempfile
import time
import zipfile
import calendar

LIVE_RX = r'wacrm-app-1'
APP_RX = re.compile(rf'^({LIVE_RX}(-(prev|failed)-\d{{8}}T\d{{6}}Z)?|wacrm-app-cand-\d{{8}}T\d{{6}}Z)$')
# files whose alteration blocks an emergency step; anything else only warns
EMERGENCY_ESSENTIAL = {'rollback-app': ('kit.py', 'expected.json'), 'deactivate': ('kit.py', 'expected.json', 'sql/deactivate.sql')}

STAGES = {
    'pre-backup': ['prod_is_base', 'healthy', 'resources', 'compose_env'],
    'pre-migration': ['prod_is_base', 'healthy', 'resources', 'compose_env', 'backup', 'migration_ready', 'no_cutoff'],
    'post-migration': ['prod_is_base', 'healthy', 'column_present', 'rest_sees_column', 'no_cutoff'],
    'migration-recovery': ['prod_is_base', 'healthy', 'compose_env', 'migration_file', 'column_exact', 'migration_started_by_kit', 'migration_records', 'no_cutoff', 'rest_sees_column'],
    'pre-load': ['prod_is_base', 'healthy', 'resources', 'compose_env'],
    'pre-deploy': ['prod_is_base', 'healthy', 'resources', 'compose_env', 'backup', 'column_present', 'rest_sees_column', 'no_cutoff', 'candidate_image', 'no_partial_state'],
    'post-deploy': ['prod_is_candidate', 'healthy', 'column_present', 'no_cutoff', 'app_rollback_path', 'no_resolver_errors'],
    'deployed-state': ['prod_is_candidate', 'candidate_image', 'healthy', 'column_present', 'no_partial_state', 'app_rollback_path', 'no_resolver_errors'],
    'pre-activate': ['prod_is_candidate', 'healthy', 'resources', 'column_present', 'no_cutoff', 'observation_window', 'human_approval', 'account_identity', 'owner_confirmation', 'app_rollback_path', 'no_resolver_errors'],
    'post-activate': ['prod_is_candidate', 'healthy', 'one_cutoff_on_account', 'no_resolver_errors'],
}


class Abort(Exception):
    pass


JWT_RX = re.compile(rb'eyJ[A-Za-z0-9_-]{10,}\.eyJ[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,}')
# log lines that would mean this change is hurting; counted during the observation
ERROR_PATTERNS = ('settings_lookup_failed', 'confirmed list failed', 'confirmed items failed', 'access check failed')


def sha_text(text):
    return hashlib.sha256(text.encode()).hexdigest()


def production_build_config(env_file):
    """What production is really configured with. The anon key is only ever handled as a digest."""
    values = {}
    for line in pathlib.Path(env_file).read_text().splitlines():
        key, sep, value = line.partition('=')
        if sep and key.startswith('NEXT_PUBLIC_'):
            value = value.strip()
            values[key] = value[1:-1] if len(value) > 1 and value[0] == value[-1] and value[0] in '\'"' else value
    need = ('NEXT_PUBLIC_SUPABASE_URL', 'NEXT_PUBLIC_SUPABASE_ANON_KEY', 'NEXT_PUBLIC_SITE_URL', 'NEXT_PUBLIC_APP_LOCALE')
    missing = [k for k in need if not values.get(k)]
    if missing:
        raise Abort(f'production env file lacks build variables, nothing to compare with: {missing}')
    return {'supabase_url': values['NEXT_PUBLIC_SUPABASE_URL'], 'site_url': values['NEXT_PUBLIC_SITE_URL'], 'app_locale': values['NEXT_PUBLIC_APP_LOCALE'],
            'anon_key_sha256': sha_text(values['NEXT_PUBLIC_SUPABASE_ANON_KEY'])}


def check_compiled_config(layer_blobs, want):
    """The declaration is not enough: the compiled application itself must carry production's values, and no other key."""
    url, site = want['supabase_url'].encode(), want['site_url'].encode()
    found_url = found_site = False
    keys = set()
    for blob in layer_blobs:
        try:
            with tarfile.open(fileobj=io.BytesIO(blob), mode='r:*') as layer:
                for member in layer:
                    if not member.isfile() or not member.name.startswith('app/') or member.name.startswith('app/node_modules/'):
                        continue
                    data = layer.extractfile(member).read()
                    found_url = found_url or url in data
                    found_site = found_site or site in data
                    keys.update(hashlib.sha256(t).hexdigest() for t in JWT_RX.findall(data))
        except tarfile.TarError:
            raise Abort('an image layer cannot be read, its compiled configuration cannot be verified')
    if not found_url:
        raise Abort("the compiled application does not contain production's Supabase URL")
    if not found_site:
        raise Abort("the compiled application does not contain production's site URL")
    if not keys:
        raise Abort('no public key is compiled into the application')
    if keys != {want['anon_key_sha256']}:
        raise Abort("the compiled application carries a key other than production's anon key")


# --- image archive format of `docker save` (classic image store), as recorded from a real 28.0.4 archive ---
LEGACY_MAX_BYTES = 16 * 1024
EPOCH = '1970-01-01T00:00:00Z'
# every legacy layer file carries this container_config, with every value empty
EMPTY_CONTAINER_CONFIG = {'Hostname': '', 'Domainname': '', 'User': '', 'AttachStdin': False, 'AttachStdout': False, 'AttachStderr': False, 'Tty': False,
                          'OpenStdin': False, 'StdinOnce': False, 'Env': None, 'Cmd': None, 'Image': '', 'Volumes': None, 'WorkingDir': '', 'Entrypoint': None,
                          'OnBuild': None, 'Labels': None}
EMPTY_VALUES = (None, '', False, [], {})


def strict_json(data, what):
    def pairs(items):
        keys = [k for k, _ in items]
        if len(keys) != len(set(keys)):
            raise Abort(f'duplicated keys in {what}')
        return dict(items)
    try:
        return json.loads(data, object_pairs_hook=pairs)
    except ValueError:
        raise Abort(f'{what} is not valid JSON')


def check_legacy_layers(extras, blobs, layer_count, config):
    """The only unreferenced blobs allowed: none, or exactly one legacy v1 JSON per layer, forming one chain that ends in the image config."""
    if not extras:
        return
    if len(extras) != layer_count:
        raise Abort('unreferenced blobs: expected none or exactly one legacy JSON per layer')
    docs = {}
    for name in sorted(extras):
        data = blobs[name]
        if len(data) > LEGACY_MAX_BYTES:
            raise Abort('legacy layer JSON is too large')
        doc = strict_json(data, 'an unreferenced blob')
        if not isinstance(doc, dict):
            raise Abort('an unreferenced blob is not a legacy layer JSON object')
        required = {'id', 'created', 'container_config', 'os'}
        top = 'config' in doc or 'architecture' in doc
        allowed = required | {'parent'} | ({'config', 'architecture'} if top else set())
        if not (required | ({'config', 'architecture'} if top else set())) <= set(doc) <= allowed:
            raise Abort('legacy layer JSON has missing or unexpected fields')
        ident = doc['id']
        if not isinstance(ident, str) or not re.fullmatch(r'[0-9a-f]{64}', ident) or ident in docs:
            raise Abort('legacy layer JSON has an invalid or repeated id')
        if doc['container_config'] != EMPTY_CONTAINER_CONFIG:
            raise Abort('legacy layer JSON carries a non-empty container_config')
        if doc['os'] != config.get('os'):
            raise Abort('legacy layer JSON has another os')
        docs[ident] = (doc, top)
    roots = [i for i, (d, _) in docs.items() if 'parent' not in d]
    children = {}
    for ident, (doc, _) in docs.items():
        if 'parent' in doc:
            children.setdefault(doc['parent'], []).append(ident)
    chain = roots[:1]
    while len(roots) == 1 and len(children.get(chain[-1], [])) == 1 and len(chain) <= len(docs):
        chain.append(children[chain[-1]][0])
    if len(roots) != 1 or len(chain) != len(docs) or len(set(chain)) != len(docs):
        raise Abort('legacy layer files do not form a single chain')
    if [docs[i][1] for i in chain] != [False] * (len(chain) - 1) + [True]:
        raise Abort('only the last legacy layer file may carry the image configuration')
    if any(docs[i][0]['created'] != EPOCH for i in chain[:-1]):
        raise Abort('a lower legacy layer file has an unexpected creation date')
    last = docs[chain[-1]][0]
    if last['created'] != config.get('created') or last['architecture'] != config.get('architecture'):
        raise Abort('the last legacy layer file does not belong to this image')
    mine, theirs = last['config'] or {}, config.get('config') or {}
    for key in set(mine) | set(theirs):
        a, b = mine.get(key), theirs.get(key)
        if a != b and not (a in EMPTY_VALUES and b in EMPTY_VALUES):
            raise Abort(f'the last legacy layer file configuration differs from the image configuration ({key})')


def sha_file(path):
    h = hashlib.sha256()
    with open(path, 'rb') as fh:
        for block in iter(lambda: fh.read(1 << 20), b''):
            h.update(block)
    return h.hexdigest()


class Kit:
    """All system access goes through run(), host() and snapshot_dump(), so the tests replace exactly those."""

    def __init__(self, root, out=print):
        self.root = pathlib.Path(root)
        self.e = json.loads((self.root / 'expected.json').read_text())
        self.out = out
        self.env = {'PATH': self.e['bin_path'], 'HOME': '/root', 'LANG': 'C.UTF-8'}  # no caller variable (DOCKER_HOST...) is inherited

    # ---------------------------------------------------------------- system access
    def run(self, args, stdin=None, timeout=120, env=None):
        try:
            p = subprocess.run(args, input=stdin, capture_output=True, text=True, timeout=timeout, env=env or self.env)
        except subprocess.TimeoutExpired:  # a wedged container must not kill an emergency step
            return 124, '', f'timed out after {timeout}s'
        return p.returncode, p.stdout, p.stderr

    def host(self):
        mem = dict(line.split(':', 1) for line in pathlib.Path('/proc/meminfo').read_text().splitlines())
        return {'disk_free_gb': shutil.disk_usage('/').free / 1e9, 'mem_available_gb': int(mem['MemAvailable'].split()[0]) / 1e6,
                'load1': os.getloadavg()[0], 'load5': os.getloadavg()[1]}

    def sleep(self, seconds):
        time.sleep(seconds)

    def now(self):
        return time.time()

    def ok(self, args, **kw):
        rc, out, err = self.run(args, **kw)
        if rc != 0:
            raise Abort(f"command failed ({' '.join(args[:3])}...): {err.strip()[:200]}")
        return out

    # ---------------------------------------------------------------- docker, restricted to this application
    def inspect(self, name):
        rc, out, _ = self.run(['docker', 'inspect', name])
        return json.loads(out)[0] if rc == 0 else None

    def container(self, name):
        c = self.inspect(name)
        if c is None:
            return None
        labels = c['Config'].get('Labels') or {}
        endpoint = (c.get('NetworkSettings', {}).get('Networks') or {}).get(self.e['edge_network'])
        return {'name': name, 'image_id': c['Image'], 'image': c['Config']['Image'], 'revision': labels.get('org.opencontainers.image.revision'),
                'tree': labels.get('io.wacrm.source-tree'), 'project': labels.get('com.docker.compose.project', ''),
                'service': labels.get('com.docker.compose.service'), 'running': c['State']['Running'], 'restarting': c['State'].get('Restarting', False),
                'health': (c['State'].get('Health') or {}).get('Status'), 'restarts': c.get('RestartCount', 0), 'started': c['State'].get('StartedAt', ''),
                'aliases': None if endpoint is None else list(endpoint.get('Aliases') or []),
                'compose_files': labels.get('com.docker.compose.project.config_files', '')}

    def inventory(self):
        names = self.ok(['docker', 'ps', '-a', '--format', '{{.Names}}']).split()
        found = [self.container(n) for n in names if APP_RX.match(n)]
        return {c['name']: c for c in found if c and c['service'] == 'app' and c['project'].startswith('wacrm')}

    def mutate(self, args, *targets):
        """The only way a container or its network is changed: every target must be a name of THIS application."""
        for name in targets:
            if not APP_RX.match(name):
                raise Abort(f'refusing to touch container {name!r}: outside this application')
        self.ok(args, timeout=200)

    def http_status(self, name, path):
        js = (f"const c=new AbortController();setTimeout(()=>c.abort(),4000);fetch('http://127.0.0.1:3000{path}',{{redirect:'manual',signal:c.signal}})"
              ".then(r=>{console.log(r.status);process.exit(0)}).catch(()=>{console.log(0);process.exit(0)})")
        rc, out, _ = self.run(['docker', 'exec', name, 'node', '-e', js], timeout=20)
        try:
            return int(out.strip()) if rc == 0 else 0
        except ValueError:
            return 0

    # ---------------------------------------------------------------- database
    def sql_read(self, sql):
        rc, out, err = self.run(['docker', 'exec', '-i', '-e', 'PGOPTIONS=-c default_transaction_read_only=on -c statement_timeout=15000', self.e['db_container'],
                                 'psql', '-U', 'postgres', '-d', 'postgres', '-XqAt', '-v', 'ON_ERROR_STOP=1'], stdin=sql, timeout=40)
        if rc != 0:
            raise Abort('database read failed: ' + err.strip()[:200])
        return out.strip()

    def sql_write(self, sql, *psql_args, pgoptions=None):
        opts = ['-e', f'PGOPTIONS={pgoptions}'] if pgoptions else []
        return self.ok(['docker', 'exec', '-i', *opts, self.e['db_container'], 'psql', '-U', 'postgres', '-d', 'postgres', '-X', '-v', 'ON_ERROR_STOP=1', *psql_args], stdin=sql)

    def db_state(self):
        acc = self.e['account_id']
        return json.loads(self.sql_read(f"""SELECT json_build_object(
 'column', (SELECT data_type || '|' || is_nullable FROM information_schema.columns WHERE table_schema='public' AND table_name='order_integration_settings' AND column_name='confirmed_orders_visible_from'),
 'table_owner', (SELECT pg_get_userbyid(relowner) FROM pg_class WHERE oid = to_regclass('public.order_integration_settings')),
 'column_default', (SELECT column_default FROM information_schema.columns WHERE table_schema='public' AND table_name='order_integration_settings' AND column_name='confirmed_orders_visible_from'),
 'column_comment', (SELECT col_description(a.attrelid, a.attnum) FROM pg_attribute a WHERE a.attrelid = to_regclass('public.order_integration_settings') AND a.attname = 'confirmed_orders_visible_from' AND NOT a.attisdropped),
 'cutoffs', (SELECT coalesce(json_object_agg(account_id, to_jsonb(s)->>'confirmed_orders_visible_from') FILTER (WHERE to_jsonb(s)->>'confirmed_orders_visible_from' IS NOT NULL), '{{}}'::json) FROM public.order_integration_settings s),
 'account', (SELECT json_build_object('logistics', s.logistics_mvp_enabled) FROM public.order_integration_settings s WHERE s.account_id='{acc}'),
 'phone_number_id', (SELECT phone_number_id FROM public.whatsapp_config WHERE account_id='{acc}' AND status='connected'),
 'brand_nodes', (SELECT count(*) FROM public.flow_nodes n JOIN public.flows f ON f.id=n.flow_id WHERE f.account_id='{acc}' AND n.config::text ~* 'inka[ _-]?click'),
 'brand_other_accounts', (SELECT count(*) FROM public.flow_nodes n JOIN public.flows f ON f.id=n.flow_id WHERE f.account_id<>'{acc}' AND n.config::text ~* 'inka[ _-]?click'));"""))

    # ---------------------------------------------------------------- guards (each check reads only what it needs)
    def check(self, name, ctx):
        e = self.e
        live = lambda: ctx.setdefault('live', self.container(e['live_container'])) or {}
        db = lambda: ctx.setdefault('db', self.db_state())
        state = self.root / 'state'

        if name == 'prod_is_base':
            c = live()
            bad = [k for k, want in (('image', e['base_tag']), ('image_id', e['base_image_id']), ('revision', e['base_commit']), ('tree', e['base_tree'])) if c.get(k) != want]
            return not bad, 'image, id, revision and tree match' if not bad else f'live differs from the analysed base in {bad}'
        if name == 'prod_is_candidate':
            c, rec = live(), self.read_json(state / 'candidate-image.json')
            ok = (c.get('revision') == e['candidate_commit'] and c.get('tree') == e['candidate_tree'] and c.get('image') == e['candidate_tag'] and c.get('image_id') == rec.get('docker_id'))
            return ok, f"live image {c.get('image')}"
        if name == 'healthy':
            c = live()
            ready = self.http_status(e['live_container'], '/api/health/ready') if c.get('running') else 0
            ok = c.get('health') == 'healthy' and ready == 200 and c.get('restarts') == 0 and not c.get('restarting')
            return ok, f"health={c.get('health')} ready={ready} restarts={c.get('restarts')}"
        if name == 'resources':
            worst = {'load': 0.0, 'disk': 1e9, 'mem': 1e9}
            for i in range(e['load_samples']):
                if i:
                    self.sleep(e['load_sample_seconds'])
                h = self.host()
                worst = {'load': max(worst['load'], h['load1'], h['load5']), 'disk': min(worst['disk'], h['disk_free_gb']), 'mem': min(worst['mem'], h['mem_available_gb'])}
                if worst['load'] >= e['max_load']:
                    break
            ok = worst['load'] < e['max_load'] and worst['disk'] >= e['min_disk_free_gb'] and worst['mem'] >= e['min_mem_available_gb']
            return ok, f"worst load={worst['load']:.2f} (limit {e['max_load']}) disk_free={worst['disk']:.1f}GB mem={worst['mem']:.1f}GB"
        if name == 'compose_env':
            files = [p for p in live().get('compose_files', '').split(',') if p]
            if not files or any(not os.path.isfile(p) for p in files):
                return False, 'compose files missing'
            got = {'compose_list_sha': hashlib.sha256((live()['compose_files'] + '\n').encode()).hexdigest(),
                   'compose_content_sha': hashlib.sha256(''.join(sha_file(p) + '\n' for p in files).encode()).hexdigest(),
                   'compose_env_sha': sha_file(e['env_file'])}
            bad = [k for k, v in got.items() if v != e[k]]
            return not bad, 'compose chain and env file unchanged' if not bad else f'changed: {bad}'
        if name == 'backup':
            ptr = state / 'backup-dir'
            if not ptr.is_file():
                return False, 'no backup recorded by the backup step'
            b = pathlib.Path(ptr.read_text().strip())
            need = e['backup_files'] + ['reference_counts.txt', 'postgres.contents.txt', 'SHA256SUMS']
            missing = [n for n in need if not (b / n).is_file() or (b / n).stat().st_size == 0]
            if missing:
                return False, f'missing: {missing}'
            listed = {x.split('  ', 1)[1].strip(): x.split()[0] for x in (b / 'SHA256SUMS').read_text().splitlines() if x}
            altered = [n for n in e['backup_files'] + ['reference_counts.txt'] if listed.get(n) != sha_file(b / n)]
            age = (self.now() - (b / 'postgres.dump').stat().st_mtime) / 3600
            absent = [t for t in e['backup_tables'] if f'TABLE DATA {t} ' not in (b / 'postgres.contents.txt').read_text()]
            ok = not altered and not absent and age <= e['max_backup_age_hours']
            return ok, f'altered={altered} tables_missing={absent} age_h={age:.1f} (a listing is not a restore test)'
        if name == 'migration_ready':
            d, problems = db(), []
            applied = sorted(p.name.split('_', 1)[0] for p in pathlib.Path(e['applied_dir']).glob('*.applied'))
            if d.get('column') is not None:
                problems.append('column already exists')
            if d.get('table_owner') != 'postgres':
                problems.append(f"table owner is {d.get('table_owner')}")
            if sha_file(self.root / 'sql' / e['migration_file']) != e['migration_sha256']:
                problems.append('migration checksum differs')
            if [v for v in applied if v > e['latest_applied']] or e['latest_applied'] not in applied:
                problems.append('applied-migration records are not the expected ones')
            return not problems, '; '.join(problems) or 'table present, column absent, records as expected'
        if name == 'column_present':
            return db().get('column') == 'timestamp with time zone|YES', f"column={db().get('column')}"
        if name == 'column_exact':
            problems = self.structure_problems(db())
            return not problems, '; '.join(problems) or 'type, nullability, default, comment and table owner are those of the migration'
        if name == 'migration_file':
            ok = sha_file(self.root / 'sql' / e['migration_file']) == e['migration_sha256']
            return ok, 'migration file checksum matches' if ok else 'migration checksum differs'
        if name == 'migration_started_by_kit':
            journal = state / 'journal.jsonl'
            entries = [json.loads(x) for x in journal.read_text().splitlines() if x] if journal.is_file() else []
            ok = any(x.get('step') == 'migrate' and x.get('event') == f"started {e['migration_sha256']}" for x in entries)
            return ok, 'this kit started this migration' if ok else 'no journal entry: this kit did not start the migration (verify and record by hand)'
        if name == 'migration_records':
            applied = sorted(p.name.split('_', 1)[0] for p in pathlib.Path(e['applied_dir']).glob('*.applied'))
            mine = e['migration_file'].split('_', 1)[0]
            problems = []
            if self.record_path().is_file():
                problems.append('a record for this migration already exists and is not ours')
            if e['latest_applied'] not in applied or [v for v in applied if v > e['latest_applied'] and v != mine]:
                problems.append('applied-migration records are not the expected ones')
            return not problems, '; '.join(problems) or 'no record yet for this migration; the others are as expected'
        if name == 'rest_sees_column':
            js = ("const u=process.env.NEXT_PUBLIC_SUPABASE_URL,k=process.env.SUPABASE_SERVICE_ROLE_KEY;fetch(u+'/rest/v1/order_integration_settings?select=confirmed_orders_visible_from&limit=0',"
                  "{headers:{apikey:k,authorization:'Bearer '+k}}).then(r=>console.log(r.status)).catch(()=>console.log(0))")
            rc, out, _ = self.run(['docker', 'exec', e['live_container'], 'node', '-e', js], timeout=20)
            return rc == 0 and out.strip() == '200', f'PostgREST status={out.strip() or "unavailable"}'
        if name == 'no_cutoff':
            return db().get('cutoffs') == {}, f"accounts with a cutoff: {len(db().get('cutoffs') or {})}"
        if name == 'one_cutoff_on_account':
            return self.is_active(db().get('cutoffs') or {}), f"accounts with a cutoff: {len(db().get('cutoffs') or {})}"
        if name == 'account_identity':
            d, problems = db(), []
            if not (d.get('account') or {}).get('logistics'):
                problems.append('no logistics settings')
            if d.get('phone_number_id') != e['phone_number_id']:
                problems.append('connected WhatsApp number differs')
            if not d.get('brand_nodes') or d.get('brand_other_accounts'):
                problems.append('self-identification as InkaClick is not exclusive to this account')
            return not problems, '; '.join(problems) or 'phone_number_id and self-identification match'
        if name == 'owner_confirmation':
            f = state / 'OWNER-CONFIRMATION.txt'
            lines = [x.strip() for x in f.read_text().splitlines()] if f.is_file() else []
            missing = [x for x in e['owner_confirmation_lines'] if x not in lines]
            return not missing, f'{len(missing)} line(s) missing in state/OWNER-CONFIRMATION.txt'
        if name == 'candidate_image':
            rec = self.read_json(state / 'candidate-image.json')
            rc, out, _ = self.run(['docker', 'image', 'inspect', e['candidate_tag']])
            if rc != 0 or not rec:
                return False, 'candidate image not loaded through the load step'
            img = json.loads(out)[0]
            labels = img['Config'].get('Labels') or {}
            ok = (img['Id'] == rec.get('docker_id') and labels.get('org.opencontainers.image.revision') == e['candidate_commit']
                  and labels.get('io.wacrm.source-tree') == e['candidate_tree'] and f"{img['Os']}/{img['Architecture']}" == 'linux/amd64')
            return ok, 'tag, id, revision, tree and platform' if ok else 'loaded image differs from the verified artifact'
        if name == 'no_partial_state':
            extra = [c['name'] for c in self.inventory().values() if c['running'] and c['name'] != e['live_container']]
            return not extra, 'no other running instance' if not extra else f'other running instances: {extra}'
        if name == 'app_rollback_path':
            targets = [c for c in self.inventory().values() if c['image_id'] == e['base_image_id'] and c['name'].startswith(e['live_container'] + '-prev-')
                       and not c['running'] and e['public_alias'] not in (c['aliases'] or [])]
            return len(targets) == 1, f'stopped, private containers with the base image: {len(targets)}'
        if name == 'observation_window':
            ok, detail, _ = self.observation_status()
            return ok, detail
        if name == 'human_approval':
            complete, _, code = self.observation_status()
            f = state / 'OBSERVATION-APPROVAL.txt'
            lines = [x.strip() for x in f.read_text().splitlines()] if f.is_file() else []
            problems = [] if complete else ['there is no complete observation window to approve']
            if not lines:
                problems.append('state/OBSERVATION-APPROVAL.txt is missing')
            else:
                if e['approval_reviewed_line'] not in lines:
                    problems.append('the review line is missing')
                if f"{e['approval_code_prefix']} {code}" not in lines:
                    problems.append('no approval for the CURRENT observation code')
                if not any(x.startswith('Aprobado por:') and len(x.split(':', 1)[1].strip()) >= 3 for x in lines):
                    problems.append('no named approver')
            return not problems, '; '.join(problems) or 'approval written for this observation'
        if name == 'no_resolver_errors':
            rc, out, err = self.run(['docker', 'logs', e['live_container'], '--since', '30m'])
            n = (out + err).count('settings_lookup_failed') if rc == 0 else None
            return n == 0, f'settings_lookup_failed in 30 min: {n}'
        raise Abort(f'unknown check {name}')

    def guard(self, stage):
        ctx, passed = {}, True
        # resources last-but-fresh: re-read right before the write, after the slower checks
        for name in sorted(STAGES[stage], key=lambda n: n == 'resources'):
            try:
                ok, detail = self.check(name, ctx)
            except Exception as exc:  # unreadable is never a pass, and one unreadable check does not hide the others
                ok, detail = False, f'could not be read ({type(exc).__name__})'
            self.out(f"{'PASS' if ok else 'FAIL'}  {name}: {detail}")
            passed = passed and ok
        self.out(f"DECISION: {'GO' if passed else 'NO-GO'} ({stage})")
        return passed

    def require(self, stage):
        if not self.guard(stage):
            raise Abort(f'guards of {stage} did not pass; nothing was changed')

    # ---------------------------------------------------------------- observation
    def read_observations(self):
        f = self.root / 'state' / 'observations.jsonl'
        return [json.loads(x) for x in f.read_text().splitlines() if x] if f.is_file() else []

    def observation_status(self):
        """(complete?, explanation, code). Only the unbroken run of good samples of the CURRENT container counts (see window_of)."""
        e = self.e
        live = self.inspect(e['live_container'])
        if live is None:
            return False, 'no live container', None
        window = self.window_of(self.read_observations(), [live.get('Id'), live.get('State', {}).get('StartedAt')])
        if not window:
            return False, 'no good observation sample of the running container (run `kit.py observe --execute`)', None
        span = (window[-1]['at'] - window[0]['at']) / 60
        age = (self.now() - window[-1]['at']) / 60
        code = sha_text(json.dumps(window, sort_keys=True))[:12]
        problems = []
        if span < e['min_observation_minutes']:
            problems.append(f"observed {span:.0f} min of {e['min_observation_minutes']}")
        if len(window) < e['min_observation_samples']:
            problems.append(f"{len(window)} samples of {e['min_observation_samples']}")
        if not 0 <= age <= e['max_observation_age_minutes']:
            problems.append(f'the last sample is {age:.0f} min old')
        return not problems, '; '.join(problems) or f'{len(window)} good samples over {span:.0f} min, code {code}', code

    def indicators(self):
        counts = json.loads(self.sql_read("""SELECT json_build_object(
 'webhook_dead', (SELECT count(*) FROM public.whatsapp_webhook_inbox WHERE state = 'dead'),
 'dispatch_failed', (SELECT count(*) FROM public.inbound_dispatch_ledger WHERE state IN ('failed', 'needs_reconciliation')));"""))
        if not isinstance(counts, dict) or sorted(counts) != ['dispatch_failed', 'webhook_dead'] or any(type(v) is not int for v in counts.values()):
            raise Abort('the indicators could not be verified')
        return counts

    def store_observations(self, samples):
        self.write_private(self.root / 'state' / 'observations.jsonl', ''.join(json.dumps(x) + '\n' for x in samples))

    def window_of(self, samples, identity):
        """The unbroken run at the end of the samples: all good, same container, no two further apart than the limit."""
        limit = self.e['max_observation_gap_minutes'] * 60
        window = []
        for sample in samples:
            if not sample.get('ok') or [sample.get('container_id'), sample.get('started')] != identity:
                window = []
            elif window and 0 <= sample['at'] - window[-1]['at'] <= limit:
                window.append(sample)
            else:
                window = [sample]
        return window

    def evaluate(self, history, began):
        """Everything one sample verifies. What cannot be read raises or is listed as a problem: it is never a pass."""
        e = self.e
        ok = self.guard('post-deploy')
        live = self.inspect(e['live_container']) or {}
        identity = {'container_id': live.get('Id'), 'started': live.get('State', {}).get('StartedAt')}
        seen = [x for x in history if x.get('ok') and all(x.get(k) == v for k, v in identity.items())]
        since = int(min(max(self.now() - seen[-1].get('began', seen[-1]['at']), 60), 3600)) + 5 if seen else 1800
        rc, out, err = self.run(['docker', 'logs', e['live_container'], '--since', f'{since}s'])
        errors = {x: (out + err).count(x) for x in ERROR_PATTERNS} if rc == 0 else None
        counters = self.indicators()
        # counters are compared inside the window this sample would extend; a sample that opens a window starts from its own values
        window = self.window_of(history, [identity['container_id'], identity['started']])
        extends = window and 0 <= began - window[-1]['at'] <= e['max_observation_gap_minutes'] * 60
        previous = window[-1]['counters'] if extends else counters
        grew = sorted(k for k, v in counters.items() if v > previous[k])
        rc_proxy, _, _ = self.run(['docker', 'exec', e['proxy_container'], 'wget', '-q', '-T', '8', '-O', '/dev/null', f"http://{e['public_alias']}:3000/login"], timeout=20)
        problems = []
        if not ok:
            problems.append('post-deploy guard')
        if errors is None or any(errors.values()):
            problems.append(f'application errors: {errors}')
        if grew:
            problems.append(f'counters grew within the window: {grew}')
        if rc_proxy != 0:
            problems.append('the proxy cannot reach the application')
        return {**identity, 'ok': not problems, 'errors': errors, 'counters': counters, 'problems': problems}

    def take_sample(self, execute, keep_good):
        """With execute, a BAD placeholder is on disk BEFORE anything is checked: interrupted, killed or crashed, the sample still voids the window."""
        history = self.read_observations()
        began = self.now()
        if execute:
            self.store_observations(history + [{'at': began, 'ok': False, 'problems': ['sample started and never finished']}])
        try:
            sample = self.evaluate(history, began)
        except Exception as exc:
            sample = {'ok': False, 'problems': [f'could not be verified: {type(exc).__name__}: {str(exc)[:160]}']}
        sample = {'at': self.now(), 'began': began, **sample}
        if execute:
            self.store_observations(history + ([sample] if keep_good or not sample['ok'] else []))
        return sample

    def void_window(self, reason):
        self.store_observations(self.read_observations() + [{'at': self.now(), 'ok': False, 'problems': [reason]}])

    def step_observe(self, execute):
        """One sample of the observation, with the filter off. Writes only local evidence, and only with --execute."""
        e = self.e
        sample = self.take_sample(execute, keep_good=True)
        problems = sample['problems']
        verdict = 'GOOD' if not problems else f'BAD {problems} (this breaks the window)'
        if not execute:
            return f'DRY-RUN: sample would be {verdict}; nothing recorded.'
        if problems:
            raise Abort(f'observation sample {verdict}')
        complete, detail, code = self.observation_status()
        return f"SAMPLE {verdict}. Window: {detail}." + (f' To approve, the owner writes: "{e["approval_code_prefix"]} {code}"' if complete else '')

    # ---------------------------------------------------------------- helpers
    @staticmethod
    def read_json(path):
        return json.loads(path.read_text()) if path.is_file() else {}

    def is_active(self, cutoffs):
        value = cutoffs.get(self.e['account_id'], '')
        return list(cutoffs) == [self.e['account_id']] and value.replace(' ', 'T').startswith('2026-11-29T05:00:00') and value.endswith('+00:00')

    def stamp(self):
        return datetime.datetime.fromtimestamp(self.now(), datetime.timezone.utc).strftime('%Y%m%dT%H%M%SZ')

    def journal(self, step, event):
        with open(self.root / 'state' / 'journal.jsonl', 'a') as fh:
            fh.write(json.dumps({'at': self.stamp(), 'step': step, 'event': event}) + '\n')

    def write_private(self, path, text):
        tmp = path.with_name('.' + path.name + '.tmp')
        with open(os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600), 'w') as fh:
            fh.write(text)
        os.replace(tmp, path)

    def integrity(self, command):
        sums = self.root / 'SHA256SUMS'
        listed = {x.split('  ', 1)[1]: x.split()[0] for x in sums.read_text().splitlines() if x}
        bad = [n for n, h in listed.items() if not (self.root / n).is_file() or sha_file(self.root / n) != h]
        if not bad:
            return
        if command in EMERGENCY_ESSENTIAL and not set(bad) & set(EMERGENCY_ESSENTIAL[command]):
            self.out(f'WARNING: non-essential kit files differ from SHA256SUMS, continuing with the emergency step: {bad}')
            return
        raise Abort(f'kit files differ from SHA256SUMS: {bad}')

    # ---------------------------------------------------------------- forward steps
    def step_backup(self, execute):
        self.require('pre-backup')
        if not execute:
            return 'DRY-RUN: would create a new private backup directory (database, globals, config, reference counts).'
        target = pathlib.Path(self.e['backup_root']) / f'pr188-predeploy-{self.stamp()}'
        if target.exists():
            raise Abort(f'{target} already exists (a previous or concurrent attempt); nothing changed')
        os.mkdir(target, 0o700)
        os.mkdir(target / 'config', 0o700)
        self.journal('backup', f'started {target.name}')
        self.snapshot_dump(target)
        for db in ('postgres', '_supabase'):
            self.ok(['sh', '-c', 'docker exec -i "$1" pg_restore --list < "$2" > "$3"', 'sh', self.e['db_container'], str(target / f'{db}.dump'), str(target / f'{db}.contents.txt')])
        self.ok(['sh', '-c', 'docker exec "$1" pg_dumpall -U supabase_admin --globals-only > "$2"', 'sh', self.e['db_container'], str(target / 'globals.sql')], timeout=300)
        files = self.container(self.e['live_container'])['compose_files'].split(',')
        self.ok(['tar', '-czf', str(target / 'config/operativa.tar.gz'), *files, self.e['env_file']])
        names = self.e['backup_files'] + ['reference_counts.txt']
        missing = [n for n in names if not (target / n).is_file() or (target / n).stat().st_size == 0]
        if missing:
            raise Abort(f'backup incomplete, not recorded: {missing}')
        self.write_private(target / 'SHA256SUMS', ''.join(f'{sha_file(target / n)}  {n}\n' for n in names))
        self.write_private(self.root / 'state' / 'backup-dir', str(target) + '\n')  # only a complete backup is recorded
        self.journal('backup', f'completed {target.name}')
        return f'BACKUP={target}'

    def snapshot_dump(self, target):
        """pg_dump of both databases; the reference counts come from the SAME snapshot as the postgres dump."""
        db = self.e['db_container']
        holder = subprocess.Popen(['docker', 'exec', '-i', db, 'psql', '-U', 'supabase_admin', '-d', 'postgres', '-XqAt', '-v', 'ON_ERROR_STOP=1'],
                                  stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True, env=self.env)
        try:
            holder.stdin.write('BEGIN ISOLATION LEVEL REPEATABLE READ READ ONLY;\nSELECT pg_export_snapshot();\n')
            holder.stdin.flush()
            snapshot = holder.stdout.readline().strip()
            if not re.fullmatch(r'[0-9A-F-]+', snapshot):
                raise Abort('could not export a snapshot')
            for name, extra in (('postgres', [f'--snapshot={snapshot}']), ('_supabase', [])):
                with open(target / f'{name}.dump', 'wb') as fh:
                    p = subprocess.run(['docker', 'exec', db, 'nice', '-n', '10', 'pg_dump', '-U', 'supabase_admin', '-d', name, '-Fc', *extra],
                                       stdout=fh, stderr=subprocess.PIPE, timeout=1800, env=self.env)
                if p.returncode or p.stderr:
                    raise Abort(f'pg_dump {name} failed or warned')
            holder.stdin.write((self.root / 'sql' / 'reference_counts.sql').read_text() + '\n\\echo __END__\nCOMMIT;\n')
            holder.stdin.close()
            lines = []
            for line in holder.stdout:
                if line.strip() == '__END__':
                    break
                lines.append(line)
            self.write_private(target / 'reference_counts.txt', ''.join(lines))
        finally:
            if holder.poll() is None:
                try:
                    holder.wait(timeout=30)
                except subprocess.TimeoutExpired:
                    holder.kill()

    def step_backup_storage(self, execute):
        self.require('pre-backup')
        ptr = self.root / 'state' / 'backup-dir'
        if not ptr.is_file():
            raise Abort('run the database backup first')
        target = pathlib.Path(ptr.read_text().strip())
        archive = target / 'storage.tar'
        if archive.exists():
            problem = self.storage_problem(target)
            if problem:
                raise Abort(f'{archive} exists but is not verified complete ({problem}); nothing was changed or deleted. Move it aside and run again')
            return f'ALREADY DONE: {archive} verified (completion record, checksum, size and listing).'
        if not execute:
            return f"DRY-RUN: would archive {self.e['storage_dir']} (several GB) into {archive}."
        partial = target / 'storage.tar.partial'
        src = pathlib.Path(self.e['storage_dir'])
        size_gb = int(self.ok(['du', '-sb', str(src)], timeout=600).split()[0]) / 1e9
        free_gb = self.host()['disk_free_gb']
        if free_gb < size_gb + self.e['min_disk_free_gb']:
            raise Abort(f'not enough disk: storage {size_gb:.1f}GB, free {free_gb:.1f}GB, reserve {self.e["min_disk_free_gb"]}GB')
        self.ok(['ionice', '-c3', 'nice', '-n', '19', 'tar', '-C', str(src.parent), '-cf', str(partial), src.name], timeout=3600)
        listing = self.ok(['ionice', '-c3', 'tar', '-tvf', str(partial)], timeout=3600)
        os.chmod(partial, 0o600)
        digest, size = sha_file(partial), partial.stat().st_size
        (target / 'storage.complete.json').unlink(missing_ok=True)  # an old completion record must never vouch for a new archive
        os.replace(partial, archive)
        self.write_private(target / 'storage.contents.txt', listing)
        self.write_private(target / 'storage.sha256', f'{digest}  storage.tar\n')
        # written LAST: its presence means every step above finished
        self.write_private(target / 'storage.complete.json', json.dumps({'sha256': digest, 'bytes': size, 'entries': len(listing.splitlines())}) + '\n')
        problem = self.storage_problem(target)
        if problem:
            raise Abort(f'the new storage archive does not verify ({problem}); do not rely on it')
        self.journal('backup-storage', 'completed')
        return f'STORAGE={archive}'

    def storage_problem(self, target):
        """Why storage.tar cannot be trusted, or None."""
        names = ('storage.tar', 'storage.sha256', 'storage.contents.txt', 'storage.complete.json')
        missing = [n for n in names if not (target / n).is_file() or (target / n).stat().st_size == 0]
        if missing:
            return f'missing or empty: {missing}'
        try:
            done = json.loads((target / 'storage.complete.json').read_text())
            recorded = (target / 'storage.sha256').read_text().split()[0]
        except (ValueError, IndexError):
            return 'unreadable completion record or checksum'
        archive = target / 'storage.tar'
        if archive.stat().st_size != done.get('bytes'):
            return 'size differs from the completion record'
        if not (sha_file(archive) == recorded == done.get('sha256')):
            return 'checksum differs'
        rc, out, _ = self.run(['ionice', '-c3', 'tar', '-tvf', str(archive)], timeout=3600)
        if rc != 0:
            return 'the archive cannot be listed'
        if not (len(out.splitlines()) == len((target / 'storage.contents.txt').read_text().splitlines()) == done.get('entries')):
            return 'number of entries differs'
        return None

    def record_path(self):
        return pathlib.Path(self.e['applied_dir']) / (self.e['migration_file'][:-4] + '.applied')

    def structure_problems(self, d):
        """Differences between the live column and what exactly this migration creates."""
        problems = []
        if d.get('column') != 'timestamp with time zone|YES':
            problems.append(f"column is {d.get('column')}")
        if d.get('column_default') is not None:
            problems.append('column has a default')
        if d.get('column_comment') != self.e['column_comment']:
            problems.append('column comment differs')
        if d.get('table_owner') != 'postgres':
            problems.append(f"table owner is {d.get('table_owner')}")
        return problems

    def step_migrate(self, execute):
        e = self.e
        record = self.record_path()
        d = self.db_state()
        if d.get('column') == 'timestamp with time zone|YES':
            if record.is_file() and f"sha256: {e['migration_sha256']}" in record.read_text().splitlines():
                problems = self.structure_problems(d)
                if problems:
                    raise Abort(f'a record exists but the structure differs: {problems}; nothing changed')
                return 'ALREADY APPLIED: column and record present and verified; nothing changed.'
            self.require('migration-recovery')
            if not execute:
                return 'PARTIAL STATE: verified column without its record. --execute would only write the record.'
            self.write_private(record, self.record_text('recovered record after verification; the column was already present'))
            self.journal('migrate', 'record recovered')
            return 'RECOVERED: record written after verification; the database was not changed.'
        self.require('pre-migration')
        if not execute:
            return f"DRY-RUN: would apply sql/{e['migration_file']} with lock_timeout=2s statement_timeout=10s."
        baseline = self.root / 'state' / f'baseline-counts-{self.stamp()}.txt'
        self.write_private(baseline, self.sql_read((self.root / 'sql' / 'counts_and_fingerprint.sql').read_text()) + '\n')
        self.journal('migrate', f"started {e['migration_sha256']}")
        self.sql_write((self.root / 'sql' / e['migration_file']).read_text(), '-1', pgoptions='-c lock_timeout=2s -c statement_timeout=10s')
        problems = self.structure_problems(self.db_state())
        if problems:
            raise Abort(f'the migration ran but the result is not the expected one, NOT recorded: {problems}')
        self.write_private(record, self.record_text('ALTER TABLE; COMMIT; structure verified'))
        self.journal('migrate', 'completed')
        self.sleep(5)
        self.require('post-migration')
        return 'MIGRATED. Use the CURRENT application before deploying.'

    def record_text(self, result):
        e = self.e
        return (f"migration: supabase/migrations/{e['migration_file']}\ncommit: {e['candidate_commit']}\nsha256: {e['migration_sha256']}\n"
                f'recorded_at_utc: {self.stamp()}\napplied_by: kit V3.2\nresult: {result}\n')

    # ---------------------------------------------------------------- artifact
    def verify_artifact(self, zip_path, github_digest):
        """Accepts exactly ONE image, whose every byte is referenced and identified. Returns (bytes of image.tar.gz, accepted docker ids)."""
        e = self.e
        if 'sha256:' + sha_file(zip_path) != github_digest:
            raise Abort('artifact zip digest differs from the one GitHub published')
        with zipfile.ZipFile(zip_path) as z:
            if sorted(z.namelist()) != ['SHA256SUMS', 'image.tar.gz', 'manifest.json', 'scan-report.json']:
                raise Abort('artifact must contain exactly image.tar.gz, manifest.json, scan-report.json and SHA256SUMS')
            files = {n: z.read(n) for n in z.namelist()}
        sums = {x.split()[1]: x.split()[0] for x in files['SHA256SUMS'].decode().splitlines() if x}
        for n in ('image.tar.gz', 'manifest.json', 'scan-report.json'):
            if sums.get(n) != hashlib.sha256(files[n]).hexdigest():
                raise Abort(f'checksum of {n}')
        meta, report = json.loads(files['manifest.json']), json.loads(files['scan-report.json'])
        for key, want in (('source_sha', e['candidate_commit']), ('source_tree', e['candidate_tree']), ('tag', e['candidate_tag']), ('platform', 'linux/amd64')):
            if meta.get(key) != want:
                raise Abort(f'manifest {key} differs')
        blobs, docs = {}, {}
        with tarfile.open(fileobj=io.BytesIO(files['image.tar.gz']), mode='r:gz') as tar:
            for m in tar:
                if m.isdir() and m.name.rstrip('/') in ('blobs', 'blobs/sha256'):
                    continue
                if not m.isfile() or not re.fullmatch(r'manifest\.json|index\.json|oci-layout|repositories|blobs/sha256/[0-9a-f]{64}', m.name):
                    raise Abort(f'unexpected entry in the image archive: {m.name!r}')
                data = tar.extractfile(m).read()
                if m.name in blobs or m.name in docs:
                    raise Abort('duplicated entry in the image archive')
                if m.name.startswith('blobs/'):
                    if hashlib.sha256(data).hexdigest() != m.name.rsplit('/', 1)[1]:
                        raise Abort('a blob does not match its digest')
                    blobs[m.name] = data
                else:
                    docs[m.name] = data
        if not {'manifest.json', 'index.json', 'oci-layout'} <= set(docs):
            raise Abort('the image archive lacks manifest.json, index.json or oci-layout')
        if strict_json(docs['oci-layout'], 'oci-layout') != {'imageLayoutVersion': '1.0.0'}:
            raise Abort('unexpected oci-layout')
        entries, index = strict_json(docs['manifest.json'], 'manifest.json'), strict_json(docs['index.json'], 'index.json')
        if len(entries) != 1 or entries[0].get('RepoTags') != [e['candidate_tag']]:
            raise Abort('the archive must hold exactly one image with exactly the candidate tag')
        manifests = index.get('manifests', [])
        if len(manifests) != 1 or manifests[0].get('annotations', {}).get('io.containerd.image.name') != 'docker.io/library/' + e['candidate_tag']:
            raise Abort('index.json must reference exactly one image with the candidate name')
        if not manifests[0].get('mediaType', '').endswith('manifest.v1+json'):
            raise Abort('index.json must point to a single image manifest')
        repository, tag = e['candidate_tag'].rsplit(':', 1)
        annotations = manifests[0]['annotations']
        if set(annotations) - {'io.containerd.image.name', 'org.opencontainers.image.ref.name'} or annotations.get('org.opencontainers.image.ref.name', tag) != tag:
            raise Abort('index.json carries unexpected annotations')
        path = lambda digest: 'blobs/sha256/' + digest.split(':', 1)[1]
        if path(manifests[0]['digest']) not in blobs:
            raise Abort('a referenced blob is missing')
        image_manifest = strict_json(blobs[path(manifests[0]['digest'])], 'the image manifest')
        config_digest = image_manifest['config']['digest']
        layers = image_manifest['layers']
        referenced = {path(manifests[0]['digest']), path(config_digest)} | {path(layer['digest']) for layer in layers}
        if referenced - set(blobs):
            raise Abort('a referenced blob is missing')
        if any(layer.get('size') != len(blobs[path(layer['digest'])]) for layer in layers):
            raise Abort('a layer size differs from the image manifest')
        if set(entries[0]) - {'Config', 'RepoTags', 'Layers', 'LayerSources'}:
            raise Abort('manifest.json carries unexpected fields')
        if entries[0].get('Config') != path(config_digest):
            raise Abort('manifest.json and index.json describe different images')
        if entries[0].get('Layers') != [path(layer['digest']) for layer in layers]:
            raise Abort('manifest.json lists other layers than the image manifest')
        sources = entries[0].get('LayerSources')
        if sources is not None and sources != {layer['digest']: {'mediaType': layer['mediaType'], 'size': layer['size'], 'digest': layer['digest']} for layer in layers}:
            raise Abort('manifest.json LayerSources differ from the image manifest')
        config = strict_json(blobs[path(config_digest)], 'the image configuration')
        extras = set(blobs) - referenced
        check_legacy_layers(extras, blobs, len(layers), config)
        if extras and 'repositories' not in docs:
            raise Abort('repositories is missing')
        if 'repositories' in docs and strict_json(docs['repositories'], 'repositories') != {repository: {tag: layers[-1]['digest'].split(':', 1)[1]}}:
            raise Abort('repositories names something other than the authorised candidate tag')
        labels = config.get('config', {}).get('Labels') or {}
        if labels.get('org.opencontainers.image.revision') != e['candidate_commit'] or labels.get('io.wacrm.source-tree') != e['candidate_tree']:
            raise Abort('image labels differ from the candidate')
        if f"{config.get('os')}/{config.get('architecture')}" != 'linux/amd64':
            raise Abort('image platform')
        secret_env = [v.split('=', 1)[0] for v in config.get('config', {}).get('Env') or [] if re.search(r'SERVICE_ROLE|SECRET|PASSWORD|TOKEN|PRIVATE|ENCRYPTION', v.split('=', 1)[0])]
        if secret_env:
            raise Abort(f'image environment carries secret-looking variables: {secret_env}')
        ids = {config_digest, manifests[0]['digest']}
        if meta.get('image_id') not in ids:
            raise Abort('manifest image_id does not identify this image')
        if report.get('result') != 'PASS' or report.get('config_digest') != config_digest or report.get('findings') != []:
            raise Abort('secret scan report is missing, failed or belongs to another image')
        want = production_build_config(e['env_file'])
        declared = meta.get('build_config')
        if not isinstance(declared, dict):
            raise Abort('the artifact carries no evidence of its build configuration')
        differs = sorted(k for k in want if declared.get(k) != want[k])
        if differs:
            raise Abort(f'declared build configuration differs from production: {differs}')
        check_compiled_config([blobs[path(layer['digest'])] for layer in layers], want)
        return files['image.tar.gz'], ids

    def github(self, path):
        rc, out, _ = self.run(['gh', 'api', f"repos/{self.e['github_repository']}/{path}"], timeout=60)
        if rc != 0:
            raise Abort('GitHub could not be queried: provenance cannot be verified')
        try:
            return json.loads(out)
        except ValueError:
            raise Abort('GitHub answered something unreadable: provenance cannot be verified')

    def provenance(self, run_id):
        """The digest to trust comes from GitHub, and only for a run of the audited image workflow. Returns that digest."""
        e, w = self.e, self.e['image_workflow']
        if not re.fullmatch(r'\d+', str(run_id)):
            raise Abort('--run-id must be a number')
        r = self.github(f'actions/runs/{run_id}')
        wanted = {'name': w['name'], 'path': w['path'], 'head_branch': w['branch'], 'event': 'push', 'status': 'completed', 'conclusion': 'success'}
        differs = sorted(k for k, v in wanted.items() if r.get(k) != v)
        if differs:
            raise Abort(f'the run is not the production image workflow: {differs} differ')
        if any((r.get(k) or {}).get('full_name') != e['github_repository'] for k in ('repository', 'head_repository')):
            raise Abort('the run belongs to another repository')
        for remote, local in ((w['path'], 'build/pr188-image.yml'), (w['scanner_path'], 'build/scan_image.py')):
            body = self.github(f"contents/{remote}?ref={r.get('head_sha')}")
            if hashlib.sha256(base64.b64decode(body.get('content', ''))).hexdigest() != sha_file(self.root / local):
                raise Abort(f'the run used a {remote} that differs from the audited file in this kit')
        found = [a for a in self.github(f'actions/runs/{run_id}/artifacts').get('artifacts', []) if a.get('name') == w['artifact']]
        if len(found) != 1 or found[0].get('expired') or not str(found[0].get('digest', '')).startswith('sha256:'):
            raise Abort('the run does not publish exactly one live artifact of that name with a digest')
        return found[0]['digest']

    def step_load(self, execute, zip_path, run_id):
        e = self.e
        if not zip_path or not run_id:
            raise Abort('load needs --artifact <zip> and --run-id <GitHub run of the image workflow>')
        archive, ids = self.verify_artifact(zip_path, self.provenance(run_id))
        self.out('ARTIFACT=PASS (provenance, one image, identity, scan report and production build configuration verified)')
        rc, out, _ = self.run(['docker', 'image', 'inspect', e['candidate_tag']])
        present = json.loads(out)[0]['Id'] if rc == 0 else None
        if present and present not in ids:
            raise Abort(f"{e['candidate_tag']} already exists with another id; not overwriting it")
        rec = self.read_json(self.root / 'state' / 'candidate-image.json')
        guard = self.inspect(e['preflight_container'])
        if guard is not None:
            if not present or guard.get('Image') != present:
                raise Abort('the protecting container holds another image; nothing changed (remove it by hand after review)')
            if guard.get('State', {}).get('Running'):
                raise Abort('the protecting container is running; it must stay stopped. Nothing changed')
        protected = guard is not None
        if present:
            self.require_loaded_identity(present)
        if present and rec.get('docker_id') == present and protected:
            return 'ALREADY LOADED: image, record, protecting container and rollback tag verified; nothing changed.'
        self.require('pre-load')
        if not execute:
            return 'DRY-RUN: would load the verified image (or finish a partial load) without starting it.'
        self.journal('load', 'started')
        if not present:
            with tempfile.TemporaryDirectory(dir=self.root / 'state') as tmp:
                p = pathlib.Path(tmp) / 'image.tar.gz'
                p.write_bytes(archive)
                self.ok(['docker', 'load', '-i', str(p)], timeout=900)
        loaded = json.loads(self.ok(['docker', 'image', 'inspect', e['candidate_tag']]))[0]['Id']
        if loaded not in ids:
            raise Abort('the loaded image id is not the verified one')
        if json.loads(self.ok(['docker', 'image', 'inspect', e['base_tag']]))[0]['Id'] != e['base_image_id']:
            raise Abort('CRITICAL: the rollback tag no longer points to the production image')
        if not protected:
            self.ok(['docker', 'create', '--name', e['preflight_container'], '--network', 'none', e['candidate_tag']])
        self.write_private(self.root / 'state' / 'candidate-image.json', json.dumps({'docker_id': loaded, 'tag': e['candidate_tag']}))
        self.journal('load', 'completed')
        return f'LOADED {loaded} (not running)'

    def require_loaded_identity(self, present):
        e = self.e
        img = json.loads(self.ok(['docker', 'image', 'inspect', e['candidate_tag']]))[0]
        labels = img['Config'].get('Labels') or {}
        if (img['Id'] != present or labels.get('org.opencontainers.image.revision') != e['candidate_commit'] or labels.get('io.wacrm.source-tree') != e['candidate_tree']
                or f"{img['Os']}/{img['Architecture']}" != 'linux/amd64'):
            raise Abort('the image under the candidate tag does not have the candidate identity')
        rc, out, _ = self.run(['docker', 'image', 'inspect', e['base_tag']])
        if rc != 0 or json.loads(out)[0]['Id'] != e['base_image_id']:
            raise Abort('CRITICAL: the rollback tag is missing or no longer points to the production image')

    def step_deploy(self, execute):
        e = self.e
        live = self.container(e['live_container'])
        if live and live['revision'] == e['candidate_commit']:
            if not self.guard('deployed-state'):
                raise Abort('the candidate is live but its state is NOT verified; nothing changed. Review the failures; `rollback-app` shows the recovery plan')
            return 'ALREADY DEPLOYED: image, health and rollback protection verified; nothing changed.'
        self.require('pre-deploy')
        token_file = self.root / 'state' / 'run-token'
        token = secrets.token_hex(16)
        self.write_private(token_file, token)
        try:
            script = str(self.root / e['deploy_script'])
            args = ['bash', script] + (['--execute'] if execute else []) + [e['candidate_tag']]
            if execute:
                self.journal('deploy', 'started')
            rc, out, err = self.run(args, timeout=900, env={**self.env, 'WACRM_KIT_TOKEN': token})
        finally:
            token_file.unlink()
        self.out((out + err).rstrip())
        if not execute:
            if rc != 0 or 'DRY-RUN complete' not in out:
                raise Abort(f'NO-GO: the deploy dry-run failed (code {rc}, completion line {"present" if "DRY-RUN complete" in out else "missing"}); nothing was changed')
            return 'DRY-RUN OK: the repository deploy script completed its preflight.'
        if rc != 0:
            self.journal('deploy', f'FAILED rc={rc}')
            raise Abort('deploy failed. Do not retry: run `kit.py rollback-app` (dry-run) to see the state and the recovery plan')
        self.journal('deploy', 'completed')
        self.require('post-deploy')
        return 'DEPLOYED with the cutoff still NULL.'

    def step_activate(self, execute):
        try:
            cutoffs = self.db_state().get('cutoffs') or {}
        except Exception:
            cutoffs = {}  # unreadable: the guards and the last look below fail, and the failure is recorded
        if self.is_active(cutoffs):
            return 'ALREADY ACTIVE for the confirmed account only: nothing changed.'
        passed = self.guard('pre-activate')
        # after the slow guards, right before the write; only a failure is recorded (a good look must not change the approved window)
        self.out('Last look before activating:')
        last = self.take_sample(execute, keep_good=False)
        if not last['ok']:
            raise Abort(f"a failure appeared before activating: {last['problems']}. The observation window and its approval are void; production was not changed")
        if not passed:
            raise Abort('guards of pre-activate did not pass; nothing was changed')
        complete, detail, _ = self.observation_status()
        if not complete:
            raise Abort(f'the observation window expired while checking ({detail}); nothing was changed')
        if not execute:
            return f"DRY-RUN: would run sql/activate.sql for {self.e['account_id']}."
        try:
            counts = (self.root / 'sql' / 'counts_and_fingerprint.sql').read_text()
            self.write_private(self.root / 'state' / f'counts-before-activate-{self.stamp()}.txt', self.sql_read(counts) + '\n')
            self.journal('activate', 'started')
            self.sql_write((self.root / 'sql' / 'activate.sql').read_text(), '-v', f"account_id={self.e['account_id']}", '-f', '-')
        except BaseException:
            self.void_window('the activation itself failed')
            raise
        self.journal('activate', 'completed')
        self.require('post-activate')
        return 'ACTIVATED.'

    # ---------------------------------------------------------------- emergency steps
    def step_deactivate(self, execute):
        try:
            cutoffs = self.db_state().get('cutoffs') or {}
        except Exception as exc:
            raise Abort(f'the database does not answer: no write attempted ({exc})')
        if self.e['account_id'] not in cutoffs:
            return f'ALREADY INACTIVE for this account (accounts with a cutoff: {len(cutoffs)}): nothing changed.'
        if not execute:
            return 'DRY-RUN: would set the cutoff back to NULL (column kept).'
        self.journal('deactivate', 'started')
        self.sql_write((self.root / 'sql' / 'deactivate.sql').read_text(), '-v', f"account_id={self.e['account_id']}", '-f', '-')
        self.journal('deactivate', 'completed')
        return 'FILTER OFF.'

    def edge_publish(self, c, aliases):
        net = self.e['edge_network']
        if c['aliases'] is not None:
            self.mutate(['docker', 'network', 'disconnect', '-f', net, c['name']], c['name'])
            c['aliases'] = None
        flags = [x for a in aliases for x in ('--alias', a)]
        self.mutate(['docker', 'network', 'connect', *flags, net, c['name']], c['name'])
        c['aliases'] = list(aliases)

    def wait_http(self, name, path, accept):
        for i in range(self.e['ready_attempts']):
            if i:
                self.sleep(self.e['ready_seconds'])
            if self.http_status(name, path) in accept:
                return True
        return False

    def step_rollback_app(self, execute):
        """Back to the container of the base image (086d311e) and nothing older. State-driven: safe to repeat after any partial failure.
        No load or health gate, no SQL."""
        e = self.e
        live_name, public = e['live_container'], e['public_alias']
        inv = self.inventory()
        live = inv.get(live_name)
        bads = [c for c in inv.values() if c['revision'] == e['candidate_commit']]
        targets = [c for c in inv.values() if c['image_id'] == e['base_image_id'] and c['revision'] == e['base_commit']]
        if self.inspect(live_name) is not None and live is None:
            raise Abort(f'{live_name} exists but is not a WACRM app container; manual intervention')
        if live and live not in bads and live not in targets:
            raise Abort('production is neither this candidate nor the base: this rollback does not apply (it never downgrades another release)')
        if len(targets) > 1:
            named = [t for t in targets if t['name'] == live_name]
            if len(named) != 1:
                raise Abort(f"several containers hold the base image: {[t['name'] for t in targets]}")
            targets = named
        if not targets:
            raise Abort('no container with the base image remains: recover by redeploying the base tag (docs/RECOVERY.md)')
        t = targets[0]
        serving = t['name'] == live_name and t['running'] and public in (t['aliases'] or [])
        dirty = [b for b in bads if b['running'] or public in (b['aliases'] or [])]
        if serving and not dirty and self.http_status(t['name'], '/login') in range(200, 400):
            return 'NOTHING TO DO: the base release is serving and no candidate instance is active.'
        self.out(f"target={t['name']} (base, running={t['running']}) candidate_instances={[(b['name'], 'running' if b['running'] else 'stopped') for b in bads]}")
        if not execute:
            return 'DRY-RUN: would start the base container, publish it, give it the live name, then stop and unpublish the candidate. No SQL.'
        self.journal('rollback-app', 'started')
        started_here = False
        if not t['running']:
            if t['name'] != live_name and public in (t['aliases'] or []):
                self.edge_publish(t, [t['name']])  # never let it answer before it is ready
            self.mutate(['docker', 'start', t['name']], t['name'])
            t['running'] = started_here = True
        if not self.wait_http(t['name'], '/login', range(200, 400)):
            if started_here:
                self.mutate(['docker', 'stop', '-t', '10', t['name']], t['name'])
            raise Abort('the base container does not answer HTTP; the current release was left as it was')
        if not self.wait_http(t['name'], '/api/health/ready', (200,)):
            healthier = [b for b in bads if b['running'] and not b['restarting'] and public in (b['aliases'] or []) and self.http_status(b['name'], '/api/health/ready') == 200]
            if healthier and public not in (t['aliases'] or []):
                if started_here:
                    self.mutate(['docker', 'stop', '-t', '10', t['name']], t['name'])
                raise Abort('the base container cannot reach the database but the current release can: keeping the current release')
            self.out('WARNING: database readiness is not 200 (database down?). Restoring the application anyway; no SQL is executed.')
        if public not in (t['aliases'] or []):
            self.edge_publish(t, [public, t['name']] if t['name'] != public else [public])
        ts = self.stamp()
        for b in bads:
            if b['name'] == live_name:
                new = f'{live_name}-failed-{ts}'
                self.mutate(['docker', 'rename', b['name'], new], b['name'], new)
                b['name'] = new
        if t['name'] != live_name:
            self.mutate(['docker', 'rename', t['name'], live_name], t['name'], live_name)
            t['name'] = live_name
        for b in bads:
            if b['running']:
                self.mutate(['docker', 'stop', '-t', '70', b['name']], b['name'])
                b['running'] = False
            if public in (b['aliases'] or []):
                self.edge_publish(b, [b['name']])
        final = self.container(live_name)
        if not (final and final['image_id'] == e['base_image_id'] and final['running'] and public in (final['aliases'] or [])):
            raise Abort('CRITICAL: final state is not the expected one; run rollback-app again, then docs/RECOVERY.md')
        rc, _, _ = self.run(['docker', 'exec', e['proxy_container'], 'wget', '-q', '-T', '8', '-O', '/dev/null', f'http://{public}:3000/login'], timeout=20)
        self.journal('rollback-app', 'completed' if rc == 0 else 'completed, proxy check FAILED')
        if rc != 0:
            return 'ROLLED BACK, but CRITICAL: the shared proxy cannot reach the application; check the edge network alias.'
        return 'ROLLED BACK to the base release. The column and any cutoff are untouched (the old application ignores them).'


COMMANDS = {'backup': 'step_backup', 'backup-storage': 'step_backup_storage', 'migrate': 'step_migrate', 'load': 'step_load', 'deploy': 'step_deploy',
            'observe': 'step_observe', 'activate': 'step_activate', 'deactivate': 'step_deactivate', 'rollback-app': 'step_rollback_app'}


def execute_command(kit, command, execute=False, artifact=None, run_id=None, stage=None):
    """Runs one command with the kit lock. Raises Abort; returns the final message."""
    kit.integrity(command)
    if command == 'check':
        return 'GO' if kit.guard(stage) else 'NO-GO'
    locks = []
    try:
        if execute:
            paths = [kit.root / 'state' / 'kit.lock']
            if command == 'rollback-app':
                paths.append(pathlib.Path(kit.e['deploy_lock']))  # same lock the deploy scripts take
            for p in paths:
                fh = open(p, 'a')
                locks.append(fh)
                try:
                    fcntl.flock(fh, fcntl.LOCK_EX | fcntl.LOCK_NB)
                except BlockingIOError:
                    raise Abort(f'another operation holds {p}')
        method = getattr(kit, COMMANDS[command])
        return method(execute, artifact, run_id) if command == 'load' else method(execute)
    finally:
        for fh in locks:
            fh.close()


def main(argv=None):
    ap = argparse.ArgumentParser()
    ap.add_argument('command', choices=sorted(COMMANDS) + ['check'])
    ap.add_argument('stage', nargs='?', choices=sorted(STAGES))
    ap.add_argument('--execute', action='store_true')
    ap.add_argument('--artifact')
    ap.add_argument('--run-id')
    a = ap.parse_args(argv)
    if (a.command == 'check') != bool(a.stage):
        ap.error('a stage is required for check, and only for check')
    os.umask(0o077)
    kit = Kit(pathlib.Path(__file__).resolve().parent)
    try:
        message = execute_command(kit, a.command, a.execute, a.artifact, a.run_id, a.stage)
    except Abort as exc:
        print(f'ABORT: {exc}')
        return 1
    except Exception as exc:  # timeouts, unreadable files...: never a traceback that hides what to do next
        print(f'ABORT: unexpected {type(exc).__name__}: {str(exc)[:200]}. Check state/journal.jsonl; do not repeat a forward step blindly.')
        return 2
    print(message)
    return 1 if message == 'NO-GO' else 0


if __name__ == '__main__':
    sys.exit(main())
