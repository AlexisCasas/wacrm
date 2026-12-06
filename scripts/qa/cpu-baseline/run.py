#!/usr/bin/env python3
"""CPU-01 / CPU-02 baseline on the DISPOSABLE Supabase database of a GitHub Actions runner.

Phases: parity (overlay + fingerprint), settings, synthetic seed, permission matrix (reads and writes, checked against an
independent oracle), baseline metrics. No policy, function or query is optimised here. Refuses to run outside GitHub Actions.
"""
import hashlib
import json
import os
import statistics
import subprocess
import sys
from pathlib import Path

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[2]
OUT = Path(os.environ.get("OUT", "cpu-baseline-out")).resolve()
CONTAINER = "supabase_db_wacrm"
sys.path.insert(0, str(HERE))
from digest import digests  # noqa: E402

failures = []
passes = 0


def check(ok, label):
    global passes
    if ok:
        passes += 1
    else:
        failures.append(label)
        print(f"FAIL {label}")


def guard():
    if os.environ.get("GITHUB_ACTIONS") != "true":
        sys.exit("refusing: only runs inside GitHub Actions")
    url = subprocess.run(["bash", str(ROOT / "scripts/qa/voucher-drafts/db-url.sh")], cwd=ROOT, capture_output=True, text=True)
    if url.returncode != 0:
        sys.exit("refusing: the database is not the local disposable one")
    names = subprocess.run(["docker", "ps", "--format", "{{.Names}}"], capture_output=True, text=True, check=True).stdout.split()
    if CONTAINER not in names:
        sys.exit("refusing: disposable database container not found")


def psql(sql, user="supabase_admin", check_rc=True):
    r = subprocess.run(["docker", "exec", "-i", CONTAINER, "psql", "-U", user, "-d", "postgres", "-X", "-q", "-A", "-t", "-v", "ON_ERROR_STOP=1"],
                       input=sql, capture_output=True, text=True)
    if check_rc and r.returncode != 0:
        raise RuntimeError(r.stderr.strip()[:2000])
    return r


def scalar(sql):
    return psql(sql).stdout.strip()


# ---------------------------------------------------------------- parity
def parity():
    sums = (HERE / "overlay/SOURCES.sha256").read_text().split("\n")
    for line in filter(None, sums):
        want, name = line.split()
        check(hashlib.sha256((HERE / "overlay" / name).read_bytes()).hexdigest() == want, f"overlay checksum {Path(name).name}")
    for name in ("20261224000002_shalom_historical_silent_initial.sql", "20261225000000_customer_template_isolation.sql"):
        psql((HERE / "overlay" / name).read_text(), user="postgres")
        print(f"overlay applied: {name}")
    # Hardening applied by hand to the reference (SEC-CALL-ACL-01); it is not among the migrations of the base commit.
    psql((HERE / "overlay/calling-trigger-execute-acl.sql").read_text(), user="postgres")
    print("overlay applied: calling-trigger-execute-acl.sql")
    psql((ROOT / "scripts/ops/perf03a/index.sql").read_text(), user="postgres")
    print("overlay applied: inbox index (concurrently)")
    psql((HERE / "overlay/verify-customer-template-isolation.sql").read_text())
    check(True, "customer template isolation assertions")
    psql((HERE / "overlay/ownership.sql").read_text())
    print("overlay applied: reference ownership / grants")
    psql((HERE / "overlay/verify-customer-template-isolation.sql").read_text())
    check(True, "customer template isolation assertions after reference ownership")

    listing = psql((HERE / "fingerprint.sql").read_text()).stdout
    (OUT / "fingerprint.tsv").write_text(listing)
    # Full grant lists (every grantee, not only the API roles) for object-by-object review.
    (OUT / "acl.tsv").write_text(psql((HERE / "acl.sql").read_text()).stdout)
    got = digests(listing.split("\n"))
    ref = {}
    for line in (HERE / "parity/reference-digests.tsv").read_text().split("\n"):
        if line:
            c, n, d = line.split("\t")
            ref[c] = (int(n), d)
    informational = {"extension_version"}
    result = {}
    for c in sorted(set(ref) | set(got)):
        same = ref.get(c) == got.get(c)
        result[c] = {"reference": ref.get(c, (0, ""))[0], "ci": got.get(c, (0, ""))[0], "match": same}
        print(f"PARITY {c}: reference={result[c]['reference']} ci={result[c]['ci']} {'MATCH' if same else 'DIFF'}")
        if c not in informational:
            check(same, f"parity {c}")
    (OUT / "parity.json").write_text(json.dumps(result, indent=1))
    return result


def settings():
    want = {"shared_buffers": "128MB", "effective_cache_size": "128MB", "work_mem": "4MB", "random_page_cost": "4"}
    got = {k: scalar(f"show {k}") for k in want}
    got["server_version"] = scalar("show server_version")
    for k, v in want.items():
        check(got[k] == v, f"setting {k}={v} (got {got[k]})")
    check(got["server_version"].startswith("17."), "PostgreSQL major 17")
    print("SETTINGS " + json.dumps(got))
    return got


# ---------------------------------------------------------------- personas and oracle
# name: (user number | None, account label, account role, operational area)
PERSONAS = {
    "supervisor": (1, "A", "owner", "supervisor"), "commercial": (2, "A", "agent", "commercial"), "logistics": (3, "A", "agent", "logistics"),
    "no_area": (4, "A", "agent", None), "viewer_supervisor": (7, "A", "viewer", "supervisor"), "viewer_commercial": (8, "A", "viewer", "commercial"),
    "viewer_logistics": (9, "A", "viewer", "logistics"), "admin_no_area": (10, "A", "admin", None),
    "b_owner_flag_off": (5, "B", "owner", None), "b_agent_flag_off": (11, "B", "agent", None), "c_commercial": (6, "C", "owner", "commercial"),
    "authenticated_without_profile": (99, None, None, None), "anon": (None, None, None, None),
}
FLAG = {"A": True, "B": False, "C": True}


def uid(n):
    return f"00000000-0000-4000-8000-{n:012d}"


def as_persona(name, body, prelude=""):
    n = PERSONAS[name][0]
    if n is None:
        who = "select set_config('request.jwt.claims', '{\"role\":\"anon\"}', true) \\g /dev/null\nset local role anon;"
    else:
        who = (f"select set_config('request.jwt.claims', '{{\"sub\":\"{uid(n)}\",\"role\":\"authenticated\"}}', true) \\g /dev/null\n"
               "set local role authenticated;")
    return f"begin;\n{prelude}\n{who}\n{body}\nrollback;\n"


def conv_where(name, alias="c"):
    """Independent restatement of the visibility rule over the seed tables (evaluated as superuser)."""
    _, acc, _, area = PERSONAS[name]
    if acc is None:
        return "false"
    base = f"{alias}.acc = '{acc}'"
    if not FLAG[acc]:
        return base
    stage = f"coalesce((select r.stage from public.conversation_routing r where r.conversation_id = {alias}.id), 'commercial')"
    if area == "supervisor":
        return base
    if area == "commercial":
        return f"{base} and {stage} in ('commercial','shared')"
    if area == "logistics":
        return f"{base} and {stage} in ('logistics','shared')"
    return "false"


def expected_ids(name, table):
    _, acc, role, area = PERSONAS[name]
    writer = role in ("owner", "admin", "agent")
    logistics = acc is not None and FLAG[acc] and writer and area in ("logistics", "supervisor")
    in_acc = f"account_id = (select id from qa.accounts where label = '{acc}')" if acc else "false"
    visible = f"select c.id from qa.conv c where {conv_where(name)}"
    if table == "conversations":
        return visible
    if table == "messages":
        return f"select m.id from public.messages m where m.conversation_id in ({visible})"
    if table == "message_reactions":
        return f"select m.id from public.message_reactions m where m.conversation_id in ({visible})"
    if table == "conversation_routing":
        return f"select r.conversation_id from public.conversation_routing r where r.conversation_id in ({visible})"
    if table in ("contacts", "profiles"):
        return f"select {'user_id' if table == 'profiles' else 'id'} from public.{table} where {in_acc}"
    if table == "order_confirmations":
        return f"select id from qa.ord where {in_acc if writer else 'false'}"
    if table == "order_logistics":
        return f"select order_id from public.order_logistics where {in_acc if logistics else 'false'}"
    if table == "order_shipments":
        return f"select id from public.order_shipments where {in_acc if logistics and acc == 'A' else 'false'}"
    if table == "order_documents":
        return f"select id from public.order_documents where {in_acc if logistics else 'false'}"
    if table == "order_customer_template_dispatches":
        return f"select id from public.order_customer_template_dispatches where {in_acc if logistics else 'false'}"
    if table == "order_financials":
        if logistics:
            cond = in_acc
        elif acc and FLAG[acc] and writer and area == "commercial":
            cond = f"{in_acc} and order_id in (select o.id from qa.ord o where o.conversation_id in ({visible}))"
        else:
            cond = "false"
        return f"select order_id from public.order_financials where {cond}"
    if table == "rpc_order_states":
        if not logistics:
            return "select null::uuid where false"
        return f"select distinct o.conversation_id from qa.ord o where o.acc = '{acc}' and o.conversation_id in ({visible})"
    raise KeyError(table)


TABLES = {
    "conversations": "id", "messages": "id", "message_reactions": "id", "conversation_routing": "conversation_id", "contacts": "id",
    "profiles": "user_id", "order_confirmations": "id", "order_logistics": "order_id", "order_shipments": "id", "order_financials": "order_id",
    "order_documents": "id", "order_customer_template_dispatches": "id",
}


def digest_of(query_col, source):
    return f"select count(*)::text || ' ' || coalesce(md5(string_agg({query_col}::text, ',' order by {query_col}::text)), '-') from {source}"


def read_as(name, sql):
    r = psql(as_persona(name, sql + ";"), check_rc=False)
    if r.returncode != 0:
        if "permission denied" in r.stderr:
            return "denied"
        return "error: " + r.stderr.strip().split("\n")[0][:200]
    return r.stdout.strip().split("\n")[-1]


def matrix_reads():
    results = {}
    acc_a = scalar("select id from qa.accounts where label = 'A'")
    accounts = {label: scalar(f"select id from qa.accounts where label = '{label}'") for label in "ABC"}
    for name, (_, acc, _, _) in PERSONAS.items():
        row = {}
        for table, col in list(TABLES.items()) + [("rpc_order_states", "conversation_id")]:
            if table == "rpc_order_states":
                source = f"public.inbox_conversation_order_states('{accounts.get(acc, acc_a)}') t"
            else:
                source = f"public.{table} t"
            got = read_as(name, digest_of(f"t.{col}", source))
            want = scalar(digest_of("x.id", f"({expected_ids(name, table)}) x(id)"))
            if name == "anon" and got == "denied":
                ok = True
            else:
                ok = got == want
            row[table] = got
            check(ok, f"read {name}.{table}: expected {want} got {got}")
        # Full RPC payload (conversation, status, financial): golden value for later equivalence checks.
        row["rpc_order_states_payload"] = read_as(name, "select count(*)::text || ' ' || coalesce(md5(string_agg(concat_ws(':', conversation_id, ui_status, financial_status), ',' order by conversation_id)), '-') "
                                                        f"from public.inbox_conversation_order_states('{accounts.get(acc, acc_a)}')")
        results[name] = row
        print(f"MATRIX {name}: " + " ".join(f"{t}={v.split()[0]}" for t, v in row.items()))
    # Account isolation: nobody reads rows of another account, and the RPC returns nothing for a foreign account.
    for name, (_, acc, _, _) in PERSONAS.items():
        for label, ident in accounts.items():
            if label == acc:
                continue
            for table in ("conversations", "contacts", "order_confirmations", "order_logistics", "order_financials", "conversation_routing"):
                got = read_as(name, f"select count(*) from public.{table} where account_id = '{ident}'")
                check(got in ("0", "denied"), f"isolation {name} -> account {label} {table}: {got}")
            got = read_as(name, f"select count(*) from public.inbox_conversation_order_states('{ident}')")
            check(got in ("0", "denied"), f"isolation {name} -> account {label} rpc: {got}")
    # A caller passing foreign conversation ids with its own account gets nothing.
    foreign = scalar("select id from qa.conv where acc = 'B' and n = 1")
    got = read_as("supervisor", f"select count(*) from public.inbox_conversation_order_states('{acc_a}', array['{foreign}']::uuid[])")
    check(got == "0", f"isolation supervisor rpc with foreign ids: {got}")
    return results


def matrix_writes():
    targets = {"a_logistics": ("A", 1), "a_shared": ("A", 1601), "a_commercial_routed": ("A", 1661), "a_unrouted": ("A", 30000),
               "b": ("B", 1), "c_logistics": ("C", 1)}
    ids = {k: scalar(f"select id from qa.conv where acc = '{a}' and n = {n}") for k, (a, n) in targets.items()}
    results = {}
    for name, (_, acc, role, _) in PERSONAS.items():
        row = {}
        for key, conv in ids.items():
            visible = scalar(f"select count(*) from qa.conv c where {conv_where(name)} and c.id = '{conv}'") == "1"
            allowed = visible and role in ("owner", "admin", "agent")
            ops = {
                "read_pk": f"select count(*) from public.conversations where id = '{conv}'",
                "update": f"with u as (update public.conversations set unread_count = unread_count where id = '{conv}' returning 1) select count(*) from u",
                "insert_message": f"with i as (insert into public.messages (conversation_id, sender_type, content_text) values ('{conv}', 'agent', 'qa') returning 1) select 1",
                "delete": f"with d as (delete from public.conversations where id = '{conv}' returning 1) select count(*) from d",
                "write_routing": f"with u as (update public.conversation_routing set stage = 'shared' where conversation_id = '{conv}' returning 1) select count(*) from u",
            }
            for op, sql in ops.items():
                got = read_as(name, sql)
                if got.startswith("error:") and "row-level security" in got:
                    got = "denied"
                row[f"{key}.{op}"] = got
                if op == "read_pk":
                    check(got == ("1" if visible else "0") or (name == "anon" and got == "denied"), f"write-matrix {name} {key} read_pk: {got}")
                elif op == "update":
                    check(got == "1" if allowed else got in ("0", "denied"), f"write {name} {key} update: allowed={allowed} got {got}")
                elif op == "insert_message":
                    check(got == "1" if allowed else got == "denied", f"write {name} {key} insert_message: allowed={allowed} got {got}")
                elif op == "delete":
                    # Delete may additionally be restricted by triggers: assert only that it never succeeds without permission.
                    check(allowed or got != "1", f"write {name} {key} delete without permission: {got}")
                else:
                    check(got in ("0", "denied"), f"write {name} {key} direct routing write must not succeed: {got}")
        escalation = read_as(name, "with u as (update public.profiles set operational_role = 'supervisor' where user_id = auth.uid() and operational_role is distinct from 'supervisor' returning 1) select count(*) from u")
        row["self_escalation"] = escalation
        check(escalation != "1", f"{name} can escalate its own operational area: {escalation}")
        results[name] = row
    print(f"MATRIX writes: {len(results)} personas x {len(ids)} targets")
    return results


# ---------------------------------------------------------------- metrics
LIST_SQL = """select c.*, row_to_json(x.*)::jsonb as contact from public.conversations c
inner join lateral (select ct.*, coalesce(tg.t, '[]'::jsonb) as contact_tags from public.contacts ct
  left join lateral (select jsonb_agg(row_to_json(g.*)) t from public.contact_tags cta join public.tags g on g.id = cta.tag_id where cta.contact_id = ct.id) tg on true
  where ct.blocked = false and ct.id = c.contact_id {contact_filter} limit 1) x on true
where c.account_id = '{acc}' {conv_filter} order by c.last_message_at desc, c.id asc limit 1000 offset 0"""


def queries(acc_label, acc):
    some = scalar(f"select string_agg(id::text, ',' order by n) from qa.conv where acc = '{acc_label}' and n <= 500")
    one = some.split(",")[0]
    array = lambda s: "array[" + ",".join(f"'{i}'" for i in s.split(",")) + "]::uuid[]"
    q = {
        "cpu01_rpc_states_1_id": f"select * from public.inbox_conversation_order_states('{acc}', {array(one)})",
        "cpu01_rpc_states_500_ids": f"select * from public.inbox_conversation_order_states('{acc}', {array(some)})",
        "cpu01_rpc_states_all": f"select * from public.inbox_conversation_order_states('{acc}')",
        "cpu01_list_default_1000": LIST_SQL.format(acc=acc, contact_filter="", conv_filter=""),
        "cpu01_search_last_message": LIST_SQL.format(acc=acc, contact_filter="", conv_filter="and c.last_message_text ilike '%zeta%'"),
        "cpu01_search_contact": LIST_SQL.format(acc=acc, contact_filter="and (ct.name ilike '%1234%' or ct.phone ilike '%1234%')", conv_filter=""),
        "cpu01_filter_by_state": f"select * from public.inbox_conversations_by_order_state('{acc}', 'processed') c order by last_message_at desc, id limit 1000",
        "cpu01_unread_total": "select id, unread_count from public.conversations limit 1000",
        "cpu02_conversation_by_pk": f"select * from public.conversations where id = '{one}'",
        "cpu02_update_by_pk": f"update public.conversations set unread_count = 0 where id = '{one}'",
        "cpu02_thread_50_messages": f"select * from public.messages where conversation_id = '{one}' order by created_at desc limit 50",
        "cpu02_count_conversations": "select count(*) from public.conversations",
    }
    return q


STATS = """select json_build_object(
 'functions', coalesce((select json_object_agg(funcname, calls) from pg_stat_xact_user_functions where schemaname = 'public'), '{}'::json),
 'scans', coalesce((select json_object_agg(relname, coalesce(seq_scan, 0) + coalesce(idx_scan, 0)) from pg_stat_xact_user_tables
                    where relname in ('profiles', 'order_integration_settings', 'conversation_routing')), '{}'::json));"""


def measure(persona, sql, repeats=5):
    times, last = [], None
    for _ in range(repeats):
        script = ("begin;\nset local track_functions = 'all';\n"
                  + as_persona(persona, f"explain (analyze, buffers, format json) {sql};\nselect '@@';\nreset role;\n{STATS}").replace("begin;\n", "", 1))
        out = psql(script).stdout
        plan_text, stats_text = out.split("@@")
        plan = json.loads(plan_text[plan_text.index("["):])[0]
        stats = json.loads(stats_text.strip())
        times.append(plan["Execution Time"])
        last = (plan, stats)
    plan, stats = last
    top = plan["Plan"]
    rows = top["Actual Rows"]
    if top["Node Type"] == "ModifyTable":
        rows = top["Plans"][0]["Actual Rows"]
    return {"median_ms": round(statistics.median(times), 2), "min_ms": round(min(times), 2), "max_ms": round(max(times), 2),
            "buffers": top.get("Shared Hit Blocks", 0) + top.get("Shared Read Blocks", 0), "rows": rows,
            "function_calls": stats["functions"], "table_scans": stats["scans"]}, plan


def metrics():
    (OUT / "plans").mkdir(exist_ok=True)
    results = {}
    for persona in ("supervisor", "commercial", "logistics", "b_owner_flag_off"):
        label = PERSONAS[persona][1]
        acc = scalar(f"select id from qa.accounts where label = '{label}'")
        results[persona] = {}
        for key, sql in queries(label, acc).items():
            m, plan = measure(persona, sql)
            results[persona][key] = m
            (OUT / "plans" / f"{persona}.{key}.json").write_text(json.dumps(plan, indent=1))
            print(f"METRIC {persona} {key}: median_ms={m['median_ms']} buffers={m['buffers']} rows={m['rows']} "
                  f"fn_calls={sum(m['function_calls'].values())} profiles_scans={m['table_scans'].get('profiles', 0)}")
            check(bool(m["function_calls"]), f"metric {persona} {key} recorded function calls")
    return results



# ---------------------------------------------------------------- CPU-01 experiment (QA-only independent function)
def cpu01_experiment():
    """Compare variant vs reference with full result payload, RLS, and identical benchmark inputs."""
    psql((HERE / "cpu01/early-filter.sql").read_text(), user="postgres")
    print("CPU01 QA variant installed (schema cpu01_qa only)")
    accounts = {label: scalar(f"select id from qa.accounts where label = '{label}'") for label in "ABC"}
    # One, 500, all, empty and foreign IDs, plus repeated IDs to check array semantics.
    samples = {}
    for label in "ABC":
        one = scalar(f"select id from qa.conv where acc='{label}' and n=1")
        ids = scalar(f"select string_agg(quote_literal(id::text), ',' order by n) from (select id,n from qa.conv where acc='{label}' order by n limit 500) q")
        samples[label] = {
            "one": f"array['{one}']::uuid[]",
            "five_hundred": f"array[{ids}]::uuid[]",
            "all": "null::uuid[]",
            "empty": "array[]::uuid[]",
            "duplicate": f"array['{one}','{one}']::uuid[]",
        }
    foreign = scalar("select id from qa.conv where acc='B' and n=1")
    for label in "ABC":
        samples[label]["foreign"] = f"array['{foreign}']::uuid[]"
    def payload(schema, account, ids):
        return ("select count(*)::text || ' ' || coalesce(md5(string_agg("
                "concat_ws('|',conversation_id::text,ui_status,coalesce(financial_status,'<NULL>')),"
                "',' order by conversation_id::text)), '-') "
                f"from {schema}.inbox_conversation_order_states('{account}',{ids})")
    results = {}
    for person, (_, label, _, _) in PERSONAS.items():
        account = accounts.get(label, accounts["A"])
        for test, ids in samples.get(label or "A", samples["A"]).items():
            original = read_as(person, payload("public", account, ids))
            variant = read_as(person, payload("cpu01_qa", account, ids))
            if original != variant:
                # Synthetic data only: report mismatching rows, not just a checksum.
                diagnostic = (
                    "with old_rows as (select * from public.inbox_conversation_order_states('"
                    + account + "'," + ids + ")), new_rows as (select * from cpu01_qa.inbox_conversation_order_states('"
                    + account + "'," + ids + ")) "
                    "select coalesce(o.conversation_id,n.conversation_id)::text || '|' || "
                    "coalesce(o.ui_status,'<NULL>') || '|' || coalesce(n.ui_status,'<NULL>') || '|' || "
                    "coalesce(o.financial_status,'<NULL>') || '|' || coalesce(n.financial_status,'<NULL>') "
                    "from old_rows o full join new_rows n using (conversation_id) "
                    "where o.conversation_id is null or n.conversation_id is null "
                    "or o.ui_status is distinct from n.ui_status "
                    "or o.financial_status is distinct from n.financial_status "
                    "order by coalesce(o.conversation_id,n.conversation_id) limit 12"
                )
                sample = read_as(person, diagnostic)
                print(f"CPU01 DIFF {person} {test}: {sample}")
            check(original == variant, f"cpu01 equality {person} {test}: old={original} new={variant}")
            results[f"{person}.{test}"] = {"match": original == variant}
        # Call against a foreign account as well as foreign IDs.
        other = accounts["B"] if label != "B" else accounts["A"]
        orig = read_as(person, payload("public", other, "null::uuid[]"))
        new = read_as(person, payload("cpu01_qa", other, "null::uuid[]"))
        check(orig == new, f"cpu01 foreign account {person}: old={orig} new={new}")
    performance = {}
    for person in ("supervisor", "commercial", "logistics", "b_owner_flag_off"):
        label = PERSONAS[person][1]
        account = accounts[label]
        performance[person] = {}
        for test in ("one", "five_hundred", "all"):
            ids = samples[label][test]
            original, _ = measure(person, f"select * from public.inbox_conversation_order_states('{account}',{ids})", repeats=3)
            variant, _ = measure(person, f"select * from cpu01_qa.inbox_conversation_order_states('{account}',{ids})", repeats=3)
            performance[person][test] = {"reference": original, "variant": variant}
            print(f"CPU01 COMPARE {person} {test}: reference_ms={original['median_ms']} variant_ms={variant['median_ms']} "
                  f"reference_buffers={original['buffers']} variant_buffers={variant['buffers']}")
    (OUT / "cpu01-equivalence.json").write_text(json.dumps(results, indent=1))
    (OUT / "cpu01-comparison.json").write_text(json.dumps(performance, indent=1))

def summary(parity_result, settings_result, metric_result):
    lines = ["## CPU baseline (disposable database, synthetic data)", "",
             f"Checks passed: {passes} · failed: {len(failures)} · PostgreSQL {settings_result.get('server_version', '?')}", "",
             "| Parity category | Reference | CI | Result |", "|---|---|---|---|"]
    lines += [f"| {c} | {v['reference']} | {v['ci']} | {'MATCH' if v['match'] else 'DIFF'} |" for c, v in parity_result.items()]
    if metric_result:
        lines += ["", "| Persona | Query | median ms | buffers | rows | function calls | profiles scans |", "|---|---|---|---|---|---|---|"]
        for persona, items in metric_result.items():
            lines += [f"| {persona} | {k} | {m['median_ms']} | {m['buffers']} | {m['rows']} | {sum(m['function_calls'].values())} | {m['table_scans'].get('profiles', 0)} |"
                      for k, m in items.items()]
    if failures:
        lines += ["", "### Failures", ""] + [f"- {f}" for f in failures[:80]]
    text = "\n".join(lines) + "\n"
    (OUT / "summary.md").write_text(text)
    target = os.environ.get("GITHUB_STEP_SUMMARY")
    if target:
        with open(target, "a") as handle:
            handle.write(text)


def main():
    guard()
    OUT.mkdir(parents=True, exist_ok=True)
    parity_result, settings_result, metric_result = {}, {}, {}
    try:
        parity_result = parity()
        settings_result = settings()
        print(psql((HERE / "seed.sql").read_text()).stdout.strip())
        (OUT / "matrix-reads.json").write_text(json.dumps(matrix_reads(), indent=1))
        (OUT / "matrix-writes.json").write_text(json.dumps(matrix_writes(), indent=1))
        metric_result = metrics()
        cpu01_experiment()
        (OUT / "metrics.json").write_text(json.dumps(metric_result, indent=1))
    except Exception as error:  # report what was collected, then fail
        failures.append(f"aborted: {str(error)[:1500]}")
        print(f"FAIL aborted: {error}")
    summary(parity_result, settings_result, metric_result)
    print(f"RESULT passed={passes} failed={len(failures)}")
    sys.exit(1 if failures else 0)


if __name__ == "__main__":
    main()
