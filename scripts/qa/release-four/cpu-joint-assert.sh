#!/usr/bin/env bash
# usage: cpu-joint-assert.sh <fingerprint-after-CPU-migrations> <fingerprint-after-the-five-migrations>
# The five post-release migrations may change ONLY the body of inbox_conversation_order_states, and only by wrapping order_ui_status() with
# order_ui_status_closed(). Everything else CPU-01/CPU-02 (helpers, ACLs, schema, every conversations policy, RPC attributes/ACL) must be identical,
# and the RPC body with that wrapper reverted must be byte-for-byte (whitespace-normalised) the CPU-01 body (md5 2b200f4d...).
set -euo pipefail
a="$1"; b="$2"; fail=0
ok(){ echo "PASS  $1"; }; ko(){ echo "FAIL  $1"; fail=1; }
cmp <(grep -v '^rpc_md5|' "$a") <(grep -v '^rpc_md5|' "$b") >/dev/null && ok 'RPC attributes/ACL, three helpers, schema ACL and all conversations policies identical after the five migrations' || { ko 'CPU objects changed (other than the RPC body)'; diff <(grep -v '^rpc_md5|' "$a") <(grep -v '^rpc_md5|' "$b") | sed -E 's/(\|[0-9a-f]{32})$/\1/' | head -20; }
grep -q '^rpc_md5|2b200f4dfd6a8d519318c6cb021a9147$' "$a" && ok 'after CPU-01 the RPC md5 is the expected 2b200f4d...' || ko 'CPU-01 md5 not reached before the five migrations'
body="$(docker exec -i supabase_db_wacrm psql -X -At -U postgres -d postgres -c "select prosrc from pg_proc where oid='public.inbox_conversation_order_states(uuid,uuid[])'::regprocedure")"
[ "$(printf '%s' "$body" | grep -c '/\* cpu01[+-] \*/')" = 4 ] && ok 'both CPU-01 filter blocks (4 markers) present in the final RPC' || ko 'CPU-01 markers missing from the final RPC'
reverted="$(BODY="$body" python3 - <<'P'
import os,re,hashlib
s=os.environ['BODY']
w=re.compile(r"public\.order_ui_status_closed\(o\.account_id, o\.id, (public\.order_ui_status\(public\.order_state_logistics\(o\.account_id, o\.id, l\.status\), s\.logistic_status, s\.tracking_state, s\.last_error_kind, s\.last_error_code\))\)")
r,n=w.subn(r"\1",s)
print(n, hashlib.md5(re.sub(r'\s+',' ',r).strip().encode()).hexdigest())
P
)"
[ "$reverted" = "1 2b200f4dfd6a8d519318c6cb021a9147" ] && ok 'final RPC = CPU-01 body + exactly one order_ui_status_closed() wrapper (reverting it gives md5 2b200f4d...)' || ko "final RPC differs from CPU-01 beyond the wrapper: $reverted"
exit $fail
