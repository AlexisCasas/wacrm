#!/usr/bin/env python3
"""CPU-01 / CPU-02 baseline on the DISPOSABLE Supabase database of a GitHub Actions runner.

Phases: parity (overlay + fingerprint), settings, synthetic seed, permission matrix (reads and writes, checked against an
independent oracle), baseline metrics. No policy, function or query is optimised here. Refuses to run outside GitHub Actions.
"""
import hashlib
import json
import math
import os
import re
import statistics
import subprocess
import sys
import time
from pathlib import Path

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[2]
OUT = Path(os.environ.get("OUT", "cpu-baseline-out")).resolve()
CONTAINER = "supabase_db_wacrm"
# CPU_RELEASE_MIGRATIONS=1: instead of the QA-only variants, apply the candidate production migrations of ops/cpu01-cpu02 to the disposable
# database and run the same checks against them. REF_SCHEMA holds the original CPU-01 function, VAR_SCHEMA the one under test.
RELEASE = os.environ.get("CPU_RELEASE_MIGRATIONS") == "1"
MIG = ROOT / "ops/cpu01-cpu02/migrations"
ROLLBACK = ROOT / "ops/cpu01-cpu02/rollback"
MIG01, MIG02 = "20261226000001_cpu01_inbox_order_states_early_filter.sql", "20261226000002_cpu02_conversations_select_cached_context.sql"
RB01, RB02 = "20261226000001_cpu01_rollback.sql", "20261226000002_cpu02_rollback.sql"
CPU02_SCHEMA = "wacrm_rls_ctx" if RELEASE else "cpu02_qa"
REF_SCHEMA, VAR_SCHEMA = ("cpu01_qa", "public") if RELEASE else ("public", "cpu01_qa")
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
    ordered = sorted(times)
    return {"median_ms": round(statistics.median(times), 2), "min_ms": round(min(times), 2), "max_ms": round(max(times), 2),
            "p95_ms": round(ordered[max(0, math.ceil(0.95 * len(ordered)) - 1)], 2),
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
RPC = "inbox_conversation_order_states"


def cpu01_definition_guard():
    """The variant must be the effective public definition plus the marked filters: same body, signature and attributes."""
    def definition(schema):
        oid = f"'{schema}.{RPC}(uuid,uuid[])'::regprocedure"
        attrs = scalar("select concat_ws('|', l.lanname, p.prosecdef, p.provolatile, p.proisstrict, p.proparallel, pg_get_function_arguments(p.oid), "
                       f"pg_get_function_result(p.oid), coalesce(array_to_string(p.proconfig, ','), '')) from pg_proc p join pg_language l on l.oid = p.prolang where p.oid = {oid}")
        return attrs, scalar(f"select prosrc from pg_proc where oid = {oid}")
    ref_attrs, ref_body = definition(REF_SCHEMA)
    var_attrs, var_body = definition(VAR_SCHEMA)
    stripped, blocks = re.subn(r"/\* cpu01\+ \*/.*?/\* cpu01- \*/", " ", var_body, flags=re.S)
    check(blocks == 2, f"cpu01 definition: 2 marked blocks (got {blocks})")
    check(ref_attrs == var_attrs, f"cpu01 definition attributes: public={ref_attrs} variant={var_attrs}")
    check(" ".join(ref_body.split()) == " ".join(stripped.split()), "cpu01 definition: variant without marked blocks equals the effective public body")


def rows_of(source):
    """Complete payload: row count and digest of every column of every row (NULLs stay distinct from empty text)."""
    return f"select count(*)::text || ' ' || coalesce(md5(string_agg(t::text, E'\\n' order by t::text)), '-') from {source} t"


def cpu01_compare(person, label, account, ids, results=None):
    original = read_as(person, rows_of(f"{REF_SCHEMA}.{RPC}('{account}',{ids})"))
    variant = read_as(person, rows_of(f"{VAR_SCHEMA}.{RPC}('{account}',{ids})"))
    if original != variant:
        # Synthetic data only: report mismatching rows, not just a checksum.
        sample = read_as(person, f"with o as (select * from {REF_SCHEMA}.{RPC}('{account}',{ids})), n as (select * from {VAR_SCHEMA}.{RPC}('{account}',{ids})) "
                                 "select string_agg(x, ';') from (select concat_ws('|', conversation_id, o.ui_status, n.ui_status, o.financial_status, n.financial_status) x "
                                 "from o full join n using (conversation_id) where o::text is distinct from n::text order by conversation_id limit 12) q")
        print(f"CPU01 DIFF {person} {label}: {sample}")
    both_ran = not original.startswith("error") and not variant.startswith("error")
    check(original == variant and both_ran, f"cpu01 equality {person} {label}: old={original} new={variant}")
    if results is not None:
        results[f"{person}.{label}"] = {"match": original == variant, "reference": original, "variant": variant}
    return original


def id_array(sql):
    values = scalar(f"select string_agg(quote_literal(id::text), ',' order by id) from ({sql}) q")
    return f"array[{values}]::uuid[]"


def cpu01_samples(accounts):
    foreign = scalar("select id from qa.conv where acc='B' and n=1")
    samples = {}
    for label in "ABC":
        one = scalar(f"select id from qa.conv where acc='{label}' and n=1")
        first = id_array(f"select id from qa.conv where acc='{label}' and n <= 500")
        second_orders = id_array("select id from qa.conv where acc='A' and n <= 100")
        samples[label] = {"one": f"array['{one}']::uuid[]", "five_hundred": first, "all": "null::uuid[]", "empty": "array[]::uuid[]",
                          "duplicate": f"array['{one}','{one}']::uuid[]", "foreign": f"array['{foreign}']::uuid[]",
                          "mixed": f"array['{one}','{foreign}',null,'{uid(999999)}','{one}']::uuid[]", "null_element": "array[null]::uuid[]",
                          "multi_order": second_orders}
    return samples


def cpu01_equivalence(accounts, samples, results):
    for person, (_, label, _, _) in PERSONAS.items():
        own = label or "A"
        for test, ids in samples[own].items():
            cpu01_compare(person, test, accounts[own], ids, results)
        # Every other account as p_account_id, with NULL, its own ids and the caller's ids.
        for other in "ABC":
            if other == own:
                continue
            for test, ids in (("all", "null::uuid[]"), ("theirs", samples[other]["five_hundred"]), ("mine", samples[own]["five_hundred"])):
                got = cpu01_compare(person, f"account_{other}_{test}", accounts[other], ids, results)
                check(got.startswith("0 ") or got == "denied", f"cpu01 isolation {person} -> account {other} {test}: {got}")
    # Every visible conversation, requested in batches of 500 (as the Inbox does), must add up to the unfiltered answer.
    for person in ("supervisor", "logistics", "c_commercial"):
        account = accounts[PERSONAS[person][1]]
        whole = read_as(person, rows_of(f"{REF_SCHEMA}.{RPC}('{account}')"))
        batched = read_as(person, rows_of("(with b as (select array_agg(id) ids from (select id, (row_number() over (order by id) - 1) / 500 g "
                                          f"from public.conversations where account_id = '{account}') x group by g) "
                                          f"select r.* from b cross join lateral {VAR_SCHEMA}.{RPC}('{account}', b.ids) r)"))
        check(whole == batched and not whole.startswith("error"), f"cpu01 batches of 500 {person}: all={whole} batched={batched}")
    for person in ("supervisor", "logistics"):
        got = read_as(person, rows_of(f"{REF_SCHEMA}.{RPC}('{accounts['A']}')"))
        check(int(got.split()[0]) > 1000, f"cpu01 comparison is not vacuous for {person}: {got}")


def cpu01_performance(accounts, samples):
    performance = {}
    for person in ("supervisor", "commercial", "logistics", "b_owner_flag_off"):
        label = PERSONAS[person][1]
        performance[person] = {}
        for test in ("one", "five_hundred", "all"):
            ids = samples[label][test]
            pair = {}
            for name, schema in (("reference", REF_SCHEMA), ("variant", VAR_SCHEMA)):
                pair[name], plan = measure(person, f"select * from {schema}.{RPC}('{accounts[label]}',{ids})", repeats=7)
                (OUT / "plans" / f"cpu01.{person}.{test}.{name}.json").write_text(json.dumps(plan, indent=1))
            performance[person][test] = pair
            check(pair["reference"]["rows"] == pair["variant"]["rows"], f"cpu01 measured rows {person} {test}")
            for name, m in pair.items():
                print(f"CPU01 PERF {person} {test} {name}: median_ms={m['median_ms']} min_ms={m['min_ms']} max_ms={m['max_ms']} buffers={m['buffers']} "
                      f"rows={m['rows']} fn_calls={json.dumps(m['function_calls'], sort_keys=True)} scans={json.dumps(m['table_scans'], sort_keys=True)}")
    return performance


def cpu01_regressions(accounts, results):
    print(psql((HERE / "cpu01/regression.sql").read_text()).stdout.strip())
    every = id_array("select qa.id('regconv' || s) id from qa.reg")
    foreign = scalar("select id from qa.conv where acc='B' and n=1")
    first = scalar("select qa.id('regconvtwo_open')")
    cases = {"reg_all_ids": every, "reg_null": "null::uuid[]", "reg_empty": "array[]::uuid[]", "reg_duplicates": f"array['{first}','{first}']::uuid[]",
             "reg_mixed_foreign": f"{every} || array['{foreign}',null,'{uid(999999)}']::uuid[]"}
    for person in PERSONAS:
        for label in "ABC":
            for test, ids in cases.items():
                cpu01_compare(person, f"{test}_account_{label}", accounts[label], ids, results)
    # Hand-written expected answers: both functions, one conversation at a time and all together.
    expected = "(select qa.id('regconv' || s) conversation_id, ui_status, financial_status from qa.reg_expected {where})"
    visible = {"supervisor": "", "logistics": "where s <> 'hidden_from_logistics'"}
    for person, where in visible.items():
        for schema in (REF_SCHEMA, VAR_SCHEMA):
            want = scalar(rows_of(expected.format(where=where)))
            got = read_as(person, rows_of(f"{schema}.{RPC}('{accounts['A']}',{every})"))
            check(got == want, f"cpu01 expected states {person} {schema}: want {want} got {got}")
        for name in scalar("select string_agg(s, ',' order by s) from qa.reg").split(","):
            ids = id_array(f"select qa.id('regconv{name}') id")
            clause = f"where s = '{name}'" + (" and false" if where and name == "hidden_from_logistics" else "")
            want = scalar(rows_of(expected.format(where=clause)))
            for schema in (REF_SCHEMA, VAR_SCHEMA):
                got = read_as(person, rows_of(f"{schema}.{RPC}('{accounts['A']}',{ids})"))
                check(got == want, f"cpu01 scenario {name} {person} {schema}: want {want} got {got}")
    for person in ("commercial", "viewer_supervisor", "no_area", "b_owner_flag_off", "c_commercial", "authenticated_without_profile", "anon"):
        got = read_as(person, rows_of(f"{VAR_SCHEMA}.{RPC}('{accounts['A']}',{every})"))
        check(got.startswith("0 ") or got == "denied", f"cpu01 regression access {person}: {got}")


def cpu01_experiment():
    """Compare variant vs reference with the full result payload, RLS, and identical benchmark inputs."""
    if RELEASE:
        psql((MIG / MIG01).read_text(), user="postgres")
        print(f"CPU01 production migration applied: {MIG01}")
    else:
        psql((HERE / "cpu01/early-filter.sql").read_text(), user="postgres")
        print("CPU01 QA variant installed (schema cpu01_qa only)")
    cpu01_definition_guard()
    accounts = {label: scalar(f"select id from qa.accounts where label = '{label}'") for label in "ABC"}
    samples = cpu01_samples(accounts)
    results = {}
    cpu01_equivalence(accounts, samples, results)
    performance = cpu01_performance(accounts, samples)
    cpu01_regressions(accounts, results)
    cpu01_equivalence(accounts, samples, results)  # again, with the regression fixtures present
    (OUT / "cpu01-equivalence.json").write_text(json.dumps(results, indent=1))
    (OUT / "cpu01-comparison.json").write_text(json.dumps(performance, indent=1))
    return performance



# ---------------------------------------------------------------- CPU-02 SELECT policy experiment (disposable CI database only)
CPU02_QUERIES = ("cpu01_list_default_1000", "cpu01_search_contact", "cpu01_search_last_message", "cpu01_unread_total", "cpu02_count_conversations",
                 "cpu02_conversation_by_pk", "cpu02_thread_50_messages", "cpu02_update_by_pk")
CPU02_PERSONAS = ("supervisor", "commercial", "logistics", "b_owner_flag_off")


def plan_rows_examined(node, relation="conversations"):
    """Rows the plan looked at in the relation (returned + removed by filters), multiplied by loops."""
    total = 0
    if node.get("Relation Name") == relation:
        total += (node.get("Actual Rows", 0) + node.get("Rows Removed by Filter", 0)) * node.get("Actual Loops", 1)
    for child in node.get("Plans", []):
        total += plan_rows_examined(child, relation)
    return total


def cpu02_measure_all(repeats=7):
    out = {}
    for person in CPU02_PERSONAS:
        label = PERSONAS[person][1]
        account = scalar(f"select id from qa.accounts where label = '{label}'")
        out[person] = {}
        for key in CPU02_QUERIES:
            metric, plan = measure(person, queries(label, account)[key], repeats=repeats)
            examined = plan_rows_examined(plan["Plan"])
            metric["rows_examined"] = examined
            metric["profile_reads_per_row"] = round(metric["table_scans"].get("profiles", 0) / examined, 3) if examined else None
            out[person][key] = metric
    return out


def cpu02_context_checks():
    """The two helpers: shape, grants, answers per persona and attempts to forge the caller. Nothing here may relax a permission."""
    accounts = {label: scalar(f"select id from qa.accounts where label = '{label}'") for label in "ABC"}
    # Static properties: security definer owned by postgres with a pinned search_path, no authority parameter, never executable by PUBLIC.
    shape = {r.split("|")[0]: r.split("|") for r in scalar(
        "select string_agg(concat_ws('|', p.proname, pg_get_userbyid(p.proowner), p.prosecdef, coalesce(array_to_string(p.proconfig, ','), ''), "
        "pg_get_function_arguments(p.oid), has_function_privilege('public', p.oid, 'EXECUTE'), has_function_privilege('anon', p.oid, 'EXECUTE'), "
        "has_function_privilege('authenticated', p.oid, 'EXECUTE'), has_function_privilege('service_role', p.oid, 'EXECUTE')), E'\\n') "
        f"from pg_proc p where p.pronamespace = '{CPU02_SCHEMA}'::regnamespace").split("\n")}
    expect_args = {"caller_account": "", "caller_mode": "", "stage_visible": "p_account_id uuid, p_conversation_id uuid"}
    for name, args in expect_args.items():
        row = shape.get(name)
        check(row is not None and row[1:6] == ["postgres", "t", "search_path=public, pg_temp", args, "f"], f"cpu02 helper shape {name}: {row}")
        check(row is not None and row[6:] == ["t", "t", "f"], f"cpu02 helper grants {name} (anon, authenticated, not service_role): {row}")
    check(set(shape) == set(expect_args), f"cpu02 schema contains only the expected helpers: {sorted(shape)}")
    results = {}
    for name, (number, label, role, area) in PERSONAS.items():
        account, mode = read_as(name, f"select {CPU02_SCHEMA}.caller_account()::text"), read_as(name, f"select {CPU02_SCHEMA}.caller_mode()")
        if label is None:
            check(account == "" and mode == "none", f"cpu02 caller helpers {name} must answer nothing (never an error, never data): account={account!r} mode={mode!r}")
        else:
            want_mode = "all" if (not FLAG[label] or area == "supervisor") else ("stage" if area in ("commercial", "logistics") else "none")
            check(account == accounts[label] and mode == want_mode, f"cpu02 caller identity {name}: account={account} mode={mode} expected {accounts[label]} {want_mode}")
        results[name] = {"account": "own" if account else "", "mode": mode}
        # Attempts to use the helpers for somebody else's account: false for non-members, own answer for members.
        for other in "ABC":
            for target in ("a_logistics", "a_shared", "a_commercial_routed", "a_unrouted", "b", "c_logistics"):
                acc_label, n = {"a_logistics": ("A", 1), "a_shared": ("A", 1601), "a_commercial_routed": ("A", 1661), "a_unrouted": ("A", 30000),
                                "b": ("B", 1), "c_logistics": ("C", 1)}[target]
                conv = scalar(f"select id from qa.conv where acc = '{acc_label}' and n = {n}")
                direct = read_as(name, f"select {CPU02_SCHEMA}.stage_visible('{accounts[other]}', '{conv}')")
                if other != label:
                    check(direct in ("f", "false"), f"cpu02 stage_visible forged {name} account {other} target {target}: {direct}")
                else:
                    # Own account: the answer equals what the ORIGINAL helpers say for that caller (also for a conversation id of another account).
                    original = read_as(name, f"select (public.is_account_member('{accounts[other]}') and public.conversation_operational_access('{accounts[other]}', '{conv}'))")
                    check(direct == original, f"cpu02 stage_visible own account {name} {target}: helper={direct} original={original}")
        for first, second in (("null", "null"), (f"'{accounts['A']}'", "null"), ("null", f"'{uid(1)}'")):
            direct = read_as(name, f"select {CPU02_SCHEMA}.stage_visible({first}::uuid, {second}::uuid)")
            original = read_as(name, f"select coalesce(public.is_account_member({first}::uuid) and public.conversation_operational_access({first}::uuid, {second}::uuid), false)")
            check(direct == original, f"cpu02 stage_visible with null arguments {name} ({first}, {second}): helper={direct} original={original}")
    (OUT / "cpu02-context.json").write_text(json.dumps(results, indent=1))


def dict_diff(before, after, depth=2):
    changes = []
    for key in sorted(set(before) | set(after)):
        b, a = before.get(key), after.get(key)
        if isinstance(b, dict) and isinstance(a, dict):
            changes += [f"{key}.{c}" for c in dict_diff(b, a)]
        elif b != a:
            changes.append(f"{key}: {b} -> {a}")
    return changes


def cpu02_select_variant(baseline_reads, baseline_writes):
    """Same rows and same outcomes before and after a QA-only SELECT policy edit, with before/after measurements in the same run."""
    if RELEASE:
        before = cpu02_measure_all()
        psql((MIG / MIG02).read_text(), user="postgres")
        print(f"CPU02 production migration applied: {MIG02}")
    else:
        psql((HERE / "cpu02/context.sql").read_text(), user="postgres")
        print("CPU02 QA helpers installed (private QA schema; no caller-supplied authority)")
        before = cpu02_measure_all()
        psql((HERE / "cpu02/select-variant.sql").read_text(), user="postgres")
        print("CPU02 QA conversations SELECT variant applied; UPDATE/DELETE and other policies unchanged")
    cpu02_context_checks()
    after_reads = matrix_reads()
    read_changes = dict_diff(baseline_reads, after_reads)
    print(f"CPU02 SELECT matrix changes: {len(read_changes)} {read_changes[:20]}")
    check(not read_changes, f"cpu02 SELECT matrix equality: {read_changes[:20]}")
    after_writes = matrix_writes()
    write_changes = dict_diff(baseline_writes, after_writes)
    print(f"CPU02 write matrix changes: {len(write_changes)} {write_changes[:30]}")
    check(not write_changes, f"cpu02 write matrix identical after select policy change: {write_changes[:30]}")
    after = cpu02_measure_all()
    comparison = {}
    for person in CPU02_PERSONAS:
        comparison[person] = {}
        for key in CPU02_QUERIES:
            b, a = before[person][key], after[person][key]
            comparison[person][key] = {"before": b, "after": a}
            check(b["rows"] == a["rows"], f"cpu02 measured rows {person} {key}: {b['rows']} -> {a['rows']}")
            print(f"CPU02 COMPARE {person} {key}: p50_ms {b['median_ms']} -> {a['median_ms']} p95_ms {b['p95_ms']} -> {a['p95_ms']} "
                  f"buffers {b['buffers']} -> {a['buffers']} profiles_scans {b['table_scans'].get('profiles', 0)} -> {a['table_scans'].get('profiles', 0)} "
                  f"per_row {b['profile_reads_per_row']} -> {a['profile_reads_per_row']} rows_examined {b['rows_examined']} -> {a['rows_examined']} "
                  f"fn_calls {json.dumps(b['function_calls'], sort_keys=True)} -> {json.dumps(a['function_calls'], sort_keys=True)}")
    (OUT / "cpu02-select-comparison.json").write_text(json.dumps(comparison, indent=1))
    (OUT / "cpu02-select-matrix-changes.json").write_text(json.dumps({"reads": read_changes, "writes": write_changes}, indent=1))
    return comparison



# ---------------------------------------------------------------- release candidate: migration / rollback lifecycle (CPU_RELEASE_MIGRATIONS=1)
def listing():
    return set(l for l in psql((HERE / "fingerprint.sql").read_text()).stdout.split("\n") if l.count("\t") == 2)


def acl_listing():
    return set(l for l in psql((HERE / "acl.sql").read_text()).stdout.split("\n") if l)


def keys_of(lines):
    return sorted({tuple(l.split("\t")[:2]) for l in lines})


def run_file(path, label, expect_ok=True, contains=None):
    r = psql(path.read_text(), user="postgres", check_rc=False)
    ok = (r.returncode == 0) == expect_ok and (contains is None or contains in (r.stderr + r.stdout))
    check(ok, f"release {label}: rc={r.returncode} {(r.stderr or r.stdout).strip()[:300]}")
    return r


def release_reference_copy():
    """Frozen copy of the ORIGINAL public.inbox_conversation_order_states (taken before any migration) used as the reference of the CPU-01 harness."""
    definition = scalar(f"select pg_get_functiondef('public.{RPC}(uuid,uuid[])'::regprocedure)")
    check(definition.count(f"public.{RPC}") == 1, "release reference copy: definition names the function once")
    psql("create schema cpu01_qa; revoke all on schema cpu01_qa from public; grant usage on schema cpu01_qa to authenticated;", user="postgres")
    psql(definition.replace(f"public.{RPC}", f"cpu01_qa.{RPC}", 1), user="postgres")
    psql(f"revoke all on function cpu01_qa.{RPC}(uuid,uuid[]) from public, anon; grant execute on function cpu01_qa.{RPC}(uuid,uuid[]) to authenticated;", user="postgres")


def release_lifecycle():
    """Apply and roll back each migration alone and together, in both orders: every rollback must return the exact fingerprint and ACL listing."""
    base, base_acl = listing(), acl_listing()
    original_def = scalar(f"select pg_get_functiondef('public.{RPC}(uuid,uuid[])'::regprocedure)")
    prior = scalar(f"select md5(prosrc) from pg_proc where oid = 'public.{RPC}(uuid,uuid[])'::regprocedure")

    def state(label):
        return listing(), acl_listing()

    run_file(MIG / MIG01, "migration 01 alone")
    s01, a01 = state("01")
    changed = keys_of(base ^ s01)
    check(bool(changed) and all(c[0] == "function" and c[1].startswith(RPC) for c in changed), f"release 01 changes only the function row: {changed}")
    check(a01 == base_acl, f"release 01 leaves every ACL untouched: {sorted(a01 ^ base_acl)[:5]}")
    run_file(MIG / MIG01, "migration 01 is idempotent")
    run_file(ROLLBACK / RB01, "rollback 01 alone")
    s, a = state("rb01")
    check(s == base and a == base_acl, f"release rollback 01 restores the exact fingerprint and ACLs: {keys_of(s ^ base)[:5]}")
    check(scalar(f"select md5(prosrc) from pg_proc where oid = 'public.{RPC}(uuid,uuid[])'::regprocedure") == prior, "release rollback 01 restores the exact function source")

    run_file(MIG / MIG02, "migration 02 alone")
    s02, a02 = state("02")
    changed = keys_of(base ^ s02)
    check(bool(changed) and all(c == ("policy", "conversations.conversations_select") for c in changed), f"release 02 changes only conversations_select: {changed}")
    check(a02 == base_acl, f"release 02 leaves every public ACL untouched: {sorted(a02 ^ base_acl)[:5]}")
    run_file(MIG / MIG02, "migration 02 is idempotent")
    run_file(ROLLBACK / RB02, "rollback 02 alone")
    s, a = state("rb02")
    check(s == base and a == base_acl, f"release rollback 02 restores the exact fingerprint and ACLs: {keys_of(s ^ base)[:5]}")
    check(scalar("select count(*) from pg_namespace where nspname = 'wacrm_rls_ctx'") == "0", "release rollback 02 removes the helper schema")

    # Independence: either rollback with the other migration still applied.
    run_file(MIG / MIG01, "01 then")
    run_file(MIG / MIG02, "02 (deployment order)")
    run_file(ROLLBACK / RB01, "rollback 01 while 02 stays")
    s, a = state("only02")
    check(s == s02 and a == a02, f"release rollback 01 leaves CPU-02 exactly as applied alone: {keys_of(s ^ s02)[:5]}")
    run_file(MIG / MIG01, "01 again")
    run_file(ROLLBACK / RB02, "rollback 02 while 01 stays")
    s, a = state("only01")
    check(s == s01 and a == a01, f"release rollback 02 leaves CPU-01 exactly as applied alone: {keys_of(s ^ s01)[:5]}")
    run_file(ROLLBACK / RB01, "rollback 01 (all back)")
    s, a = state("none")
    check(s == base and a == base_acl, f"release both rolled back: exact original: {keys_of(s ^ base)[:5]}")

    # Guards refuse to overwrite anything unexpected, and leave it untouched.
    psql(f"create or replace function public.{RPC}(p_account_id uuid, p_conversation_ids uuid[] default null) returns table(conversation_id uuid, ui_status text, financial_status text) "
         "language sql stable as $$ select null::uuid, null::text, null::text where false $$;", user="postgres")
    run_file(MIG / MIG01, "guard 01 refuses a foreign body", expect_ok=False, contains="CPU-01 guard")
    run_file(ROLLBACK / RB01, "guard rollback 01 refuses a foreign body", expect_ok=False, contains="CPU-01 guard")
    check(scalar(f"select count(*) from pg_proc where oid = 'public.{RPC}(uuid,uuid[])'::regprocedure and prosrc like '%where false%'") == "1", "release guard 01 left the foreign body untouched")
    # Restore the original body (definition saved before any migration) for the next checks.
    psql(original_def, user="postgres")
    s, a = state("restored")
    check(s == base and a == base_acl, f"release original function restored after the guard test: {keys_of(s ^ base)[:5]}")
    psql("alter policy conversations_select on public.conversations using (true);", user="postgres")
    run_file(MIG / MIG02, "guard 02 refuses a foreign policy", expect_ok=False, contains="CPU-02 guard")
    run_file(ROLLBACK / RB02, "guard rollback 02 refuses a foreign policy", expect_ok=False, contains="CPU-02 guard")
    check(scalar("select pg_get_expr(polqual, polrelid) from pg_policy where polname = 'conversations_select' and polrelid = 'public.conversations'::regclass") == "true",
          "release guard 02 left the foreign policy untouched")
    psql("alter policy conversations_select on public.conversations using (is_account_member(account_id) AND conversation_operational_access(account_id, id));", user="postgres")
    s, a = state("restored2")
    check(s == base and a == base_acl, f"release original policy restored after the guard test: {keys_of(s ^ base)[:5]}")

    # Lock behaviour of the policy change. Probe the locks held by the session after each statement of the migration.
    text = (MIG / MIG02).read_text().rsplit("commit;", 1)[0]
    head, alter = text.split("\nalter policy", 1)
    probe = ("select 'LOCKS ' || coalesce(string_agg(distinct mode, ',' order by mode), '') from pg_locks "
             "where relation = 'public.conversations'::regclass and pid = pg_backend_pid();\n")
    r = psql(head + "\n" + probe + "select clock_timestamp()::text;\nalter policy" + alter + "\nselect clock_timestamp()::text;\n" + probe + "rollback;")
    lines = [l for l in r.stdout.split("\n") if l]
    locks = [l[6:] for l in lines if l.startswith("LOCKS ")]
    print(f"RELEASE lock modes on conversations before ALTER POLICY: {locks[0] if locks else '?'}; after: {locks[-1] if locks else '?'}")
    stamps = [l for l in lines if l[:2] == "20" and " " in l and "LOCKS" not in l]
    if len(stamps) >= 2:
        r2 = scalar(f"select round(extract(epoch from ('{stamps[-1]}'::timestamptz - '{stamps[0]}'::timestamptz)) * 1000)::text")
        print(f"RELEASE ALTER POLICY hold time on the disposable database: {r2} ms (synthetic, not a production measurement)")
    check(bool(locks) and "AccessExclusiveLock" not in locks[0], f"release 02 helpers/guard take no AccessExclusiveLock on conversations before the policy change: {locks}")
    # The policy change itself needs a strong table lock: it must fail fast (lock_timeout) behind a long reader instead of queueing, and change nothing.
    reader = subprocess.Popen(["docker", "exec", "-i", CONTAINER, "psql", "-U", "postgres", "-d", "postgres", "-X", "-q", "-A", "-t", "-v", "ON_ERROR_STOP=1"],
                              stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
    reader.stdin.write("begin; select count(*) from public.conversations; select pg_sleep(8); commit;\n")
    reader.stdin.flush()
    time.sleep(2)
    started = time.time()
    blocked = psql((MIG / MIG02).read_text(), user="postgres", check_rc=False)
    waited = time.time() - started
    check(blocked.returncode != 0 and "lock timeout" in blocked.stderr and waited < 6, f"release 02 behind a long reader fails fast on lock_timeout (waited {waited:.1f}s): {blocked.stderr.strip()[:200]}")
    reader.communicate(timeout=60)
    s, a = state("after-contention")
    check(s == base and a == base_acl, "release 02 blocked by a reader changed nothing")
    run_file(MIG / MIG02, "migration 02 succeeds once the reader is gone")
    run_file(ROLLBACK / RB02, "rollback 02 after the contention test")
    s, a = state("after-lock-test")
    check(s == base and a == base_acl, "release lock tests left no change")
    modes = {locks[-1]} if locks else set()
    print(f"RELEASE lifecycle: 01 and 02 apply, are idempotent, roll back independently and exactly; lock after ALTER POLICY: {sorted(modes)}")


# ---------------------------------------------------------------- CPU-02 dynamic authorization regression, disposable QA only
def cpu02_dynamic_authorization():
    """Check subsequent statements respect changed routing, user area, and logistics flag.
    The expected decision is calculated with the original (unaltered) production helper,
    never with the candidate policy or its cached helper.
    """
    acc_a = scalar("select id from qa.accounts where label = 'A'")
    acc_b = scalar("select id from qa.accounts where label = 'B'")
    conv_a = scalar("select id from qa.conv where acc = 'A' and n = 1")
    conv_b = scalar("select id from qa.conv where acc = 'B' and n = 1")
    results = []
    actors = ("supervisor", "commercial", "logistics", "no_area",
              "viewer_supervisor", "viewer_commercial", "viewer_logistics",
              "admin_no_area", "b_owner_flag_off", "b_agent_flag_off",
              "c_commercial", "authenticated_without_profile", "anon")

    def verify(person, acc, conv, case):
        # Two separate queries/transactions per identity: guard against a cached
        # authorization result inadvertently surviving a role/routing change.
        original = read_as(person, f"select coalesce(public.is_account_member('{acc}') and public.conversation_operational_access('{acc}', '{conv}'), false)")
        candidate = read_as(person, f"select count(*) from public.conversations where id = '{conv}' and account_id = '{acc}'")
        expected = "1" if original in ("t", "true") else "0"
        check(original in ("t", "f", "true", "false") and candidate == expected,
              f"cpu02 dynamic {case} {person}: original={original} candidate={candidate} want={expected}")
        results.append({"case": case, "persona": person, "matches": candidate == expected})

    # Alter only synthetic QA rows in temporary runner DB. RLS variant already installed.
    try:
        for stage in ("logistics", "shared", "commercial"):
            psql(f"update public.conversation_routing set stage='{stage}' where conversation_id='{conv_a}'", user="postgres")
            for person in actors:
                verify(person, acc_a, conv_a, f"routing_{stage}")
        for area in ("commercial", "logistics", "supervisor", None):
            value = f"'{area}'::public.operational_role_enum" if area else "null"
            psql(f"update public.profiles set operational_role={value} where user_id='{uid(2)}'", user="postgres")
            for person in ("commercial", "supervisor", "logistics", "no_area", "viewer_commercial"):
                verify(person, acc_a, conv_a, f"user2_area_{area or 'none'}")
        for enabled in (True, False):
            psql(f"insert into public.order_integration_settings(account_id,logistics_mvp_enabled) "
                 f"values ('{acc_b}', {str(enabled).lower()}) on conflict(account_id) do update set logistics_mvp_enabled=excluded.logistics_mvp_enabled", user="postgres")
            for person in actors:
                verify(person, acc_b, conv_b, f"account_B_flag_{enabled}")
    finally:
        # Restore synthetic state even if a later QA assertion fails.
        psql(f"update public.profiles set operational_role='commercial'::public.operational_role_enum where user_id='{uid(2)}'; "
             f"update public.conversation_routing set stage='logistics' where conversation_id='{conv_a}'; "
             f"delete from public.order_integration_settings where account_id='{acc_b}'", user="postgres")
    (OUT / "cpu02-dynamic-authorization.json").write_text(json.dumps(results, indent=1))
    print(f"CPU02 DYNAMIC checks={len(results)} with original-helper oracle; Realtime transport NOT tested")


# ---------------------------------------------------------------- CPU-02 concurrent SQL security gate (not HTTP/Realtime transport)
def cpu02_concurrent_sql_gate():
    """Concurrent independent JWT-scoped reads; no production connections or writes."""
    from concurrent.futures import ThreadPoolExecutor, as_completed
    accounts = {label: scalar(f"select id from qa.accounts where label='{label}'") for label in "ABC"}
    cases = [
        ("supervisor", "A", 1), ("commercial", "A", 1),
        ("logistics", "A", 1), ("supervisor", "A", 1661),
        ("commercial", "A", 1661), ("logistics", "A", 1661),
        ("no_area", "A", 1), ("viewer_logistics", "A", 1),
        ("b_owner_flag_off", "B", 1), ("b_agent_flag_off", "B", 1),
        ("c_commercial", "C", 1), ("authenticated_without_profile", "A", 1),
        ("anon", "A", 1), ("supervisor", "B", 1),
        ("logistics", "B", 1), ("b_owner_flag_off", "A", 1)
    ]
    ids = {(label, n): scalar(f"select id from qa.conv where acc='{label}' and n={n}")
           for _, label, n in cases}
    def task(case):
        person, label, n = case
        account, conversation = accounts[label], ids[(label, n)]
        expected = read_as(person, f"select coalesce(public.is_account_member('{account}') and public.conversation_operational_access('{account}','{conversation}'),false)")
        got = read_as(person, f"select count(*) from public.conversations where account_id='{account}' and id='{conversation}'")
        return person, label, n, expected, got
    completed = []
    # Eight independent psql sessions at once; repeat to reveal cross-session auth state contamination.
    with ThreadPoolExecutor(max_workers=8) as pool:
        futures = [pool.submit(task, case) for _ in range(3) for case in cases]
        for future in as_completed(futures):
            person, label, n, expected, got = future.result()
            want = "1" if expected in ("t", "true") else "0"
            check(expected in ("t","true","f","false") and got == want,
                  f"cpu02 parallel session {person} {label} {n}: {got} expected={want} helper={expected}")
            completed.append({"persona":person, "account":label, "conversation":n,
                              "equivalent":got == want})
    (OUT / "cpu02-concurrency.json").write_text(json.dumps({"workers":8,"queries":len(completed),"results":completed},indent=1))
    print(f"CPU02 CONCURRENCY SQL: independent connections=8 cases={len(completed)}; HTTP and Realtime NOT VERIFIED")

def cpu02_transport_metadata():
    """Inspect publication and policies as prerequisites; does not claim network transport works."""
    rows = scalar("select coalesce(string_agg(tablename, ',' order by tablename),'') from pg_publication_tables "
                  "where pubname='supabase_realtime' and schemaname='public'")
    names = [n for n in rows.split(",") if n]
    check(len(names) >= 1, "cpu02 realtime publication must contain at least one public relation")
    (OUT / "cpu02-transport-gates.json").write_text(json.dumps({
        "realtime_publication_tables":names,
        "realtime_websocket_authorization":"NOT_VERIFIED",
        "postgrest_http_authorization":"NOT_VERIFIED",
        "concurrency_sql":"EXECUTED",
        "concurrency_http":"NOT_VERIFIED",
        "release_gate":"NO_GO_UNTIL_TRANSPORT_E2E_AND_SECURITY_REVIEW"
    },indent=1))
    print("CPU02 TRANSPORT: catalog/publication checked; WebSocket auth and PostgREST HTTP NOT VERIFIED")

def summary(parity_result, settings_result, metric_result, cpu01_result, cpu02_result=None):
    lines = ["## CPU baseline (disposable database, synthetic data)", "",
             f"Checks passed: {passes} · failed: {len(failures)} · PostgreSQL {settings_result.get('server_version', '?')}", "",
             "| Parity category | Reference | CI | Result |", "|---|---|---|---|"]
    lines += [f"| {c} | {v['reference']} | {v['ci']} | {'MATCH' if v['match'] else 'DIFF'} |" for c, v in parity_result.items()]
    if metric_result:
        lines += ["", "| Persona | Query | median ms | buffers | rows | function calls | profiles scans |", "|---|---|---|---|---|---|---|"]
        for persona, items in metric_result.items():
            lines += [f"| {persona} | {k} | {m['median_ms']} | {m['buffers']} | {m['rows']} | {sum(m['function_calls'].values())} | {m['table_scans'].get('profiles', 0)} |"
                      for k, m in items.items()]
    if cpu01_result:
        lines += ["", "### CPU-01: reference vs variant (same run)", "", "| Persona | Request | rows | median ms | buffers | function calls |", "|---|---|---|---|---|---|"]
        for persona, items in cpu01_result.items():
            for test, pair in items.items():
                old, new = pair["reference"], pair["variant"]
                lines.append(f"| {persona} | {test} | {old['rows']} | {old['median_ms']} -> {new['median_ms']} | {old['buffers']} -> {new['buffers']} | "
                             f"{sum(old['function_calls'].values())} -> {sum(new['function_calls'].values())} |")
    if cpu02_result:
        lines += ["", "### CPU-02: conversations SELECT policy, before -> after (same run, same data)", "",
                  "| Persona | Query | p50 ms | p95 ms | buffers | profiles scans | profile reads per row |", "|---|---|---|---|---|---|---|"]
        for persona, items in cpu02_result.items():
            for key, pair in items.items():
                b, a = pair["before"], pair["after"]
                lines.append(f"| {persona} | {key} | {b['median_ms']} -> {a['median_ms']} | {b['p95_ms']} -> {a['p95_ms']} | {b['buffers']} -> {a['buffers']} | "
                             f"{b['table_scans'].get('profiles', 0)} -> {a['table_scans'].get('profiles', 0)} | {b['profile_reads_per_row']} -> {a['profile_reads_per_row']} |")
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
    parity_result, settings_result, metric_result, cpu01_result, cpu02_result = {}, {}, {}, {}, {}
    try:
        parity_result = parity()
        settings_result = settings()
        print(psql((HERE / "seed.sql").read_text()).stdout.strip())
        if RELEASE:
            release_lifecycle()
            release_reference_copy()
        baseline_reads = matrix_reads()
        baseline_writes = matrix_writes()
        (OUT / "matrix-reads.json").write_text(json.dumps(baseline_reads, indent=1))
        (OUT / "matrix-writes.json").write_text(json.dumps(baseline_writes, indent=1))
        metric_result = metrics()
        (OUT / "metrics.json").write_text(json.dumps(metric_result, indent=1))
        cpu02_result.update(cpu02_select_variant(baseline_reads, baseline_writes))
        cpu01_result.update(cpu01_experiment())
        cpu02_dynamic_authorization()
        cpu02_concurrent_sql_gate()
        cpu02_transport_metadata()
    except Exception as error:  # report what was collected, then fail
        failures.append(f"aborted: {str(error)[:1500]}")
        print(f"FAIL aborted: {error}")
    summary(parity_result, settings_result, metric_result, cpu01_result, cpu02_result)
    print(f"RESULT passed={passes} failed={len(failures)}")
    sys.exit(1 if failures else 0)


if __name__ == "__main__":
    main()
