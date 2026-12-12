#!/usr/bin/env python3
"""FIN-08 pilot / batch runner. Money only: it calls the supervised per-order function and nothing else (no tracking, no incident, no message).

Dry run by default. Every write needs --execute. Environment:
  FIN08_PSQL        psql command (no SQL), e.g. "docker exec -i supabase-db psql -U postgres -d postgres"   [required]
  FIN08_ACCOUNT_ID  the account (uuid)                                                                      [required]
  ACTOR_USER_ID     the supervisor the owner names (uuid); the SQL functions refuse anyone else             [required for open/batch/close]
  FIN08_STATE       directory for run.json (default ./fin08-state)
  FIN08_GATE_CMD    optional shell command; a non-zero exit stops the runner before every order (load / circuit / webhooks)
Output: aggregates and 8-hex order hashes only (no personal data).
"""
import argparse, datetime, hashlib, json, os, re, shlex, subprocess, sys
from decimal import Decimal

UUID = re.compile(r'^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$')

def die(msg, code=2):
    print('STOP: ' + msg, file=sys.stderr); sys.exit(code)

def need(name):
    v = os.environ.get(name, '')
    if not v: die('missing environment variable ' + name)
    return v

def uuid_env(name):
    v = need(name).lower()
    if not UUID.match(v): die(name + ' is not a uuid')
    return v

def h8(order_id): return hashlib.md5(order_id.encode()).hexdigest()[:8]

def psql(sql, **variables):
    cmd = shlex.split(need('FIN08_PSQL')) + ['-X', '-qAt', '-v', 'ON_ERROR_STOP=1']
    for k, v in variables.items(): cmd += ['-v', f'{k}={v}']
    r = subprocess.run(cmd, input=sql, text=True, capture_output=True)
    if r.returncode != 0:
        first = (r.stderr.strip().splitlines() or ['psql failed'])[0][:240]
        die('SQL error: ' + first, 3)
    return r.stdout.strip()

def gate():
    cmd = os.environ.get('FIN08_GATE_CMD', '')
    if cmd and subprocess.run(['bash', '-c', cmd], capture_output=True).returncode != 0:
        die('a gate failed (load / circuit / webhooks / deploy); nothing more is processed', 4)

def sha256_file(path):
    with open(path, 'rb') as f: return hashlib.sha256(f.read()).hexdigest()

def state_path(): return os.path.join(os.environ.get('FIN08_STATE', './fin08-state'), 'run.json')

def load_state():
    try: return json.load(open(state_path()))
    except FileNotFoundError: die('no run is open here (run `open --execute` first)')

def load_manifest(st):
    if sha256_file(st['manifest']) != st['manifest_sha256']: die('the manifest file changed since the run was opened')
    return json.load(open(st['manifest']))

def eligible(m):
    out = []
    for r in m['rows']:
        if r['payment_action'] == 'reconcile_balance' and not r['blockers']:
            if not UUID.match(r['order_id']) or 'ledger_hash' not in r: die('manifest row without a valid order id or ledger_hash (regenerate it with dry-run-v2.sql from FIN-08 runner PR)')
            out.append(r)
    return sorted(out, key=lambda r: (r['closed_at'], r['order_id']))

def allowed_batch(reconciled):
    # progressive: pilot of 1, then 10, then 50, then up to 200
    return 1 if reconciled == 0 else 10 if reconciled < 11 else 50 if reconciled < 61 else 200

def done_orders(run):
    out = psql("select order_id, outcome, coalesce(amount::text,'') from public.fin08_reconciliation_items where run_id = :'run'::uuid order by created_at, order_id", run=run)
    return [tuple(l.split('|')) for l in out.splitlines() if l]

def verify(st, m):
    rows = {r['order_id']: r for r in m['rows']}
    items = done_orders(st['run_id'])
    rec = [(o, a) for o, oc, a in items if oc == 'reconciled']
    bad = []
    for o, a in rec:
        if Decimal(a) != Decimal(rows[o]['balance']): bad.append((h8(o), 'amount differs from the manifest balance'))
    sql = """select count(*) filter (where i.outcome='reconciled'),
      count(*) filter (where i.outcome='reconciled' and p.status='confirmed' and p.source='historical_formal_close' and p.paid_at is null and p.paid_at_precision='unknown'
        and p.amount=i.amount and p.reconciliation_run_id=i.run_id and f.financial_status='paid' and f.financial_origin='historical_formal_close' and f.paid_confirmed=(i.before_image->>'total')::numeric)
      from public.fin08_reconciliation_items i
      left join public.order_payments p on p.id=i.payment_id left join public.order_financials f on f.order_id=i.order_id
      where i.run_id=:'run'::uuid"""
    n, ok = [int(x) for x in psql(sql, run=st['run_id']).split('|')]
    return n, ok, bad, items

def cmd_open(a):
    acc = uuid_env('FIN08_ACCOUNT_ID')
    if sha256_file(a.manifest) != a.manifest_sha256.lower(): die('the manifest SHA256 given does not match the file')
    m = json.load(open(a.manifest)); s = m.get('summary', {})
    if m.get('schema') != 'FIN07_DRY_RUN_V2' or m.get('mode') != 'read_only': die('not a FIN07_DRY_RUN_V2 read-only manifest')
    if m.get('pen_verified') is not True: die('the manifest was not generated with pen_verified=true')
    if s.get('unknown_date_support') is not True: die('the database does not support unknown dates (FIN-08 migration not applied)')
    if m.get('account_id') != acc: die('the manifest belongs to another account')
    age = datetime.datetime.now(datetime.timezone.utc) - datetime.datetime.fromisoformat(m['audit_at'])
    if age > datetime.timedelta(minutes=a.max_age_minutes): die(f'the manifest is {int(age.total_seconds() // 60)} min old (max {a.max_age_minutes}); generate a fresh one')
    q = eligible(m)
    if len(q) != s.get('eligible_balance_orders'): die('eligible rows differ from the manifest summary')
    total = sum(Decimal(r['balance']) for r in q)
    if total != Decimal(s['eligible_balance_PEN']): die('eligible balance differs from the manifest summary')
    if os.path.exists(state_path()): die('a run is already recorded in FIN08_STATE; close it or use another directory')
    print(f'manifest OK: {len(q)} eligible orders, {total} PEN, {s.get("held", 0)} held, audit {int(age.total_seconds() // 60)} min old')
    if not a.execute: print('DRY RUN: nothing opened (use --execute with the owner GO and the written PEN attestation reference)'); return
    actor = uuid_env('ACTOR_USER_ID')
    run = psql("select public.fin08_open_reconciliation_run(:'acc'::uuid, :'actor'::uuid, :'msha', :'ssha', :'cutoff'::timestamptz, :'att')",
               acc=acc, actor=actor, msha=a.manifest_sha256.lower(), ssha=sha256_file(a.dry_run_sql), cutoff=m['closed_before'], att=a.attestation)
    os.makedirs(os.path.dirname(state_path()), exist_ok=True)
    json.dump({'run_id': run, 'manifest': os.path.abspath(a.manifest), 'manifest_sha256': a.manifest_sha256.lower(), 'account': acc, 'eligible': len(q), 'eligible_PEN': str(total)}, open(state_path(), 'w'))
    os.chmod(state_path(), 0o600); print('run opened: ' + run)

def require_open_run(st):
    if psql("select (finished_at is null)::text from public.fin08_reconciliation_runs where id = :'run'::uuid", run=st['run_id']) != 'true':
        die('the run is closed (or does not exist): open a new one with a fresh manifest', 7)

def cmd_batch(a):
    st = load_state(); m = load_manifest(st); acc = st['account']
    require_open_run(st)
    if a.execute: uuid_env('ACTOR_USER_ID')
    items = done_orders(st['run_id']); processed = {o for o, _, _ in items}
    reconciled = sum(1 for _, oc, _ in items if oc == 'reconciled')
    cap = allowed_batch(reconciled)
    if a.limit > cap: die(f'batch of {a.limit} refused: {reconciled} reconciled so far, the next batch may have at most {cap} orders (1 pilot, then 10, 50, 200)')
    queue = [r for r in eligible(m) if r['order_id'] not in processed][:a.limit]
    print(f'batch: {len(queue)} orders, {sum(Decimal(r["balance"]) for r in queue)} PEN; hashes {", ".join(h8(r["order_id"]) for r in queue)}')
    if not a.execute: print('DRY RUN: nothing reconciled (use --execute with the owner GO for this batch)'); return
    actor = os.environ['ACTOR_USER_ID'].lower(); counts = {}
    for r in queue:
        gate()
        out = psql("begin; set local role service_role; select public.fin08_reconcile_historical_order(:'acc'::uuid, :'actor'::uuid, :'ord'::uuid, :'run'::uuid, :'closed'::timestamptz, :'total', :'hash'); commit;",
                   acc=acc, actor=actor, ord=r['order_id'], run=st['run_id'], closed=r['closed_at'], total=r['total'], hash=r['ledger_hash'])
        res = json.loads([l for l in out.splitlines() if l.startswith('{')][0]); oc = res['outcome']
        counts[oc] = counts.get(oc, 0) + 1
        print(f'  {h8(r["order_id"])}: {oc}' + (f' {res["amount"]}' if oc == 'reconciled' else ''))
        if oc != 'reconciled': die(f'an order came out as {oc}; the batch stops here so the difference is looked at first (manifest and database disagree)', 5)
    n, ok, bad, _ = verify(st, m)
    print(f'verification of the run so far: reconciled {n}, fully consistent {ok}, anomalies {len(bad)}')
    if bad or n != ok: die('the verification found anomalies: ' + json.dumps(bad), 6)
    print('batch OK: ' + json.dumps(counts))

def cmd_status(a):
    st = load_state(); m = load_manifest(st); n, ok, bad, items = verify(st, m)
    by = {}
    for _, oc, am in items: by[oc] = by.get(oc, 0) + 1
    amount = sum(Decimal(am) for _, oc, am in items if oc == 'reconciled')
    print(json.dumps({'run': st['run_id'], 'eligible': st['eligible'], 'eligible_PEN': st['eligible_PEN'], 'items_by_outcome': by, 'reconciled_PEN': str(amount), 'reconciled': n, 'consistent': ok, 'anomalies': len(bad)}))
    if bad or n != ok: die('anomalies found', 6)

def cmd_close(a):
    st = load_state(); m = load_manifest(st); n, ok, bad, items = verify(st, m)
    if bad or n != ok: die('refusing to close: anomalies found', 6)
    rem = len(eligible(m)) - len({o for o, _, _ in items})
    print(f'orders of the manifest not yet processed: {rem}')
    if not a.execute: print('DRY RUN: the run is not closed (use --execute)'); return
    uuid_env('ACTOR_USER_ID')
    print('run closed, totals ' + psql("select public.fin08_close_reconciliation_run(:'acc'::uuid, :'actor'::uuid, :'run'::uuid)::text", acc=st['account'], actor=os.environ['ACTOR_USER_ID'].lower(), run=st['run_id']))

def main():
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter); sub = p.add_subparsers(dest='cmd', required=True)
    o = sub.add_parser('open'); o.add_argument('--manifest', required=True); o.add_argument('--manifest-sha256', required=True); o.add_argument('--dry-run-sql', required=True)
    o.add_argument('--attestation', required=True); o.add_argument('--max-age-minutes', type=int, default=90); o.add_argument('--execute', action='store_true'); o.set_defaults(f=cmd_open)
    b = sub.add_parser('batch'); b.add_argument('--limit', type=int, required=True); b.add_argument('--execute', action='store_true'); b.set_defaults(f=cmd_batch)
    sub.add_parser('status').set_defaults(f=cmd_status)
    c = sub.add_parser('close'); c.add_argument('--execute', action='store_true'); c.set_defaults(f=cmd_close)
    a = p.parse_args()
    if getattr(a, 'limit', 1) < 1: die('--limit must be at least 1')
    a.f(a)

if __name__ == '__main__': main()
