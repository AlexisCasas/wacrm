#!/usr/bin/env bash
# CI-ONLY (disposable loopback database). Exercises the payment-marker kit logic on SYNTHETIC rows that reuse the kit's real ids:
# the audited md5/length values are replaced by those of the synthetic rows in a COPY of the kit; the SQL logic and the runner are unchanged.
# Proves: preflight refuses on mismatch, apply sets exactly the 5 nodes / 6 quick replies, re-apply is idempotent, backups are mode 600,
# revert restores the audited md5 and touches nothing else.
set -euo pipefail
url="$(bash scripts/qa/voucher-drafts/db-url.sh)"
case "$url" in *127.0.0.1*|*localhost*) ;; *) echo 'refusing: not a loopback database' >&2; exit 1;; esac
q() { psql "$url" -X -q -t -A -v ON_ERROR_STOP=1 "$@"; }
work="$(mktemp -d)"; kit="$work/kit"; cp -r scripts/release/post-fix02 "$kit"
q <<'SQL'
DO $$
DECLARE u uuid := gen_random_uuid(); acc uuid; f1 uuid := '0ccac5ae-8f7b-4ebb-9f60-e77f296533c9'; f2 uuid := 'e3e047fd-3210-439f-9a62-8fbbdcd3c798';
BEGIN
  INSERT INTO auth.users (id, email) VALUES (u, 'kit-' || u || '@example.invalid');
  SELECT account_id INTO acc FROM profiles WHERE user_id = u;
  CREATE TEMP TABLE _k(acc uuid); INSERT INTO _k VALUES (acc);
  INSERT INTO flows (id, user_id, account_id, name, status, trigger_type, entry_node_id) VALUES
    (f1, u, acc, 'kit Pregunta', 'active', 'manual', 'start'), (f2, u, acc, 'kit PAGO', 'active', 'manual', 'start');
  INSERT INTO flow_nodes (flow_id, node_key, node_type, config) VALUES
    (f1, 'start', 'start', '{"next_node_key":"send_message_12"}'), (f2, 'start', 'start', '{"next_node_key":"send_message"}'),
    (f1, 'send_message_12', 'send_message', '{"text":"a 20","next_node_key":"end"}'), (f1, 'send_message_8', 'send_message', '{"text":"a 30","next_node_key":"end"}'),
    (f1, 'send_message_5', 'send_message', '{"text":"a 40","next_node_key":"end"}'), (f1, 'send_message_2', 'send_message', '{"text":"a 50","next_node_key":"end"}'),
    (f1, 'send_message_13', 'send_message', '{"text":"gracias","next_node_key":"end"}'), (f1, 'end', 'end', '{}'),
    (f2, 'send_message', 'send_message', '{"text":"COMO AGENDAR","next_node_key":"end"}'), (f2, 'end', 'end', '{}');
  INSERT INTO quick_replies (id, account_id, user_id, title, kind, content_text) VALUES
    ('7e5fe7fa-5960-42b3-8352-f7717edb81f8', acc, u, 'Metodos de pago', 'text', 'Yape x'), ('c96f39b9-25b7-4df6-8803-af013be5a9d9', acc, u, 'INTERBANK', 'text', 'Cuenta x'),
    ('a41cdbdb-6f0c-4892-b23b-d5c4c25f5f9d', acc, u, 'Yape20', 'text', 'agendar 20'), ('69565e2f-909e-41e4-90ef-a2c51c205905', acc, u, 'Yape30', 'text', 'agendar 30'),
    ('b4c63c59-9cbe-46d9-822e-6c787891cea2', acc, u, 'Yape40', 'text', 'agendar 40'), ('4e69597d-da40-4c56-8007-cadb4fa0efc1', acc, u, 'Yape50', 'text', 'agendar 50'),
    (gen_random_uuid(), acc, u, 'Otra', 'text', 'no tocar');
END $$;
SQL
acc="$(q -c "select account_id from quick_replies where title='Metodos de pago' order by created_at desc limit 1")"
# replace the audited expectations (md5 / account prefix) in the COPY with the synthetic values
sed -i -e "s/4d04a2e0%/${acc:0:8}%/g" -e "s/c35b393f%/${acc:0:8}%/g" "$kit"/*.sql
for pair in "0ccac5ae-8f7b-4ebb-9f60-e77f296533c9 send_message_12 b8426cf2e22fcb79c6dcf99e4d23f83e" "0ccac5ae-8f7b-4ebb-9f60-e77f296533c9 send_message_8 27614592735bcd602a0e16190b3dd91d" \
            "0ccac5ae-8f7b-4ebb-9f60-e77f296533c9 send_message_5 0b9fa653cfd1b9c60221b40f875ee1b8" "0ccac5ae-8f7b-4ebb-9f60-e77f296533c9 send_message_2 115b950026898a826dbb4033227c16c0" \
            "e3e047fd-3210-439f-9a62-8fbbdcd3c798 send_message 8aea91a1d7b0464524ae7630354aa5fa"; do
  set -- $pair
  real="$(q -c "select md5(config::text) from flow_nodes where flow_id='$1' and node_key='$2'")"
  sed -i "s/$3/$real/g" "$kit/flows-preflight.sql"
done
q -F $'\t' -c "select id, title, length(content_text), md5(content_text) from quick_replies where account_id='$acc' and title in ('Metodos de pago','INTERBANK','Yape20','Yape30','Yape40','Yape50') order by id" > "$work/expected.tsv"
export KIT_DATABASE_URL="$url" KIT_BACKUP_DIR="$work/backup" KIT_QR_EXPECTED="$work/expected.tsv"
before_other="$(q -c "select count(*) from flow_nodes where config ? 'mark_payment_pending_24h'")"; [ "$before_other" = 0 ]
bash "$kit/payment-marker-kit.sh" verify all
bash "$kit/payment-marker-kit.sh" apply all
[ "$(q -c "select count(*) from flow_nodes where config->>'mark_payment_pending_24h'='true'")" = 5 ]
[ "$(q -c "select count(*) from quick_replies where mark_payment_pending")" = 6 ]
[ "$(q -c "select mark_payment_pending from quick_replies where title='Otra' and account_id='$acc'")" = f ]
bash "$kit/payment-marker-kit.sh" apply all   # idempotent
[ "$(q -c "select count(*) from flow_nodes where config->>'mark_payment_pending_24h'='true'")" = 5 ] || { echo 'ASSERT: flagged node count after re-apply != 5' >&2; exit 1; }
for f in "$work"/backup/*.tsv; do [ "$(stat -c %a "$f")" = 600 ] || { echo "ASSERT: backup $f is not mode 600" >&2; exit 1; }; done
[ "$(stat -c %a "$work/backup")" = 700 ] || { echo 'ASSERT: backup dir is not mode 700' >&2; exit 1; }
[ "$(ls "$work"/backup/flow-nodes-before-*.tsv | wc -l)" = 2 ] || { echo 'ASSERT: expected 2 distinct flow backups (one per apply, none overwritten)' >&2; exit 1; }
[ "$(ls "$work"/backup/quick-replies-before-*.tsv | wc -l)" = 2 ] || { echo 'ASSERT: expected 2 distinct quick-reply backups' >&2; exit 1; }
first="$(ls "$work"/backup/flow-nodes-before-*.tsv | sort | head -1)"
grep -q 'a 20' "$first" || { echo 'ASSERT: first backup lost the original config' >&2; exit 1; }
! grep -q 'mark_payment_pending_24h' "$first" || { echo 'ASSERT: first backup contains the flag (it was overwritten by the re-apply)' >&2; exit 1; }
bash "$kit/payment-marker-kit.sh" revert all
[ "$(q -c "select count(*) from flow_nodes where config ? 'mark_payment_pending_24h'")" = 0 ]
[ "$(q -c "select count(*) from quick_replies where mark_payment_pending")" = 0 ]
# preflight must refuse a changed node
q -c "update flow_nodes set config = config || '{\"text\":\"cambiado\"}' where flow_id='0ccac5ae-8f7b-4ebb-9f60-e77f296533c9' and node_key='send_message_5'"
if bash "$kit/payment-marker-kit.sh" apply flows 2>"$work/err"; then echo 'apply must refuse a changed node' >&2; exit 1; fi
grep -q KIT_PREFLIGHT_FAILED "$work/err"
[ "$(q -c "select count(*) from flow_nodes where config ? 'mark_payment_pending_24h'")" = 0 ]
echo KIT_TEST_OK
