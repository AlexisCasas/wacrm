#!/usr/bin/env bash
# POST-FIX-02 payment-marker activation kit. NOT EXECUTED by CI or by the author; the owner decides when.
# Usage: KIT_DATABASE_URL=<production connection, never printed> KIT_BACKUP_DIR=<dir, will be created 700> \
#        KIT_QR_EXPECTED=<tsv: id<TAB>title<TAB>len<TAB>md5(content_text)> payment-marker-kit.sh verify|apply|revert [flows|quick-replies|all]
# verify  = read-only preflight (aborts on ANY mismatch). apply = backup (mode 600) + preflight + transactional update. revert = restores only the 5 nodes / 6 quick replies.
set -euo pipefail
mode="${1:?verify|apply|revert}"; scope="${2:-all}"
: "${KIT_DATABASE_URL:?}"; : "${KIT_BACKUP_DIR:?}"
here="$(cd "$(dirname "$0")" && pwd)"; cd "$here"
psqlq() { psql "$KIT_DATABASE_URL" -X -q -v ON_ERROR_STOP=1 "$@"; }
umask 077; mkdir -p "$KIT_BACKUP_DIR"; chmod 700 "$KIT_BACKUP_DIR"
# Backups are NEVER overwritten: nanosecond + pid in the name, and the kit aborts if the target already exists.
stamp="$(date -u +%Y%m%dT%H%M%S%N)Z-$$"
fresh() { [ ! -e "$1" ] || { echo "KIT_BACKUP_EXISTS: refusing to overwrite $1" >&2; exit 3; }; }

do_flows() {
  psqlq -f "$here/flows-preflight.sql"
  [ "$mode" = verify ] && return 0
  if [ "$mode" = apply ]; then
    fresh "$KIT_BACKUP_DIR/flow-nodes-before-$stamp.tsv"
    psqlq -c "\copy (SELECT n.id, n.flow_id, n.node_key, n.node_type, md5(n.config::text) AS md5_before, n.config::text AS config_before FROM flow_nodes n JOIN (VALUES ('0ccac5ae-8f7b-4ebb-9f60-e77f296533c9','send_message_12'),('0ccac5ae-8f7b-4ebb-9f60-e77f296533c9','send_message_8'),('0ccac5ae-8f7b-4ebb-9f60-e77f296533c9','send_message_5'),('0ccac5ae-8f7b-4ebb-9f60-e77f296533c9','send_message_2'),('e3e047fd-3210-439f-9a62-8fbbdcd3c798','send_message')) t(f,k) ON n.flow_id = t.f::uuid AND n.node_key = t.k ORDER BY 2,3) TO '$KIT_BACKUP_DIR/flow-nodes-before-$stamp.tsv'"
    chmod 600 "$KIT_BACKUP_DIR/flow-nodes-before-$stamp.tsv"
    psqlq -f "$here/flows-apply.sql"
  else
    psqlq -f "$here/flows-revert.sql"
  fi
}
do_qr() {
  [ -f "${KIT_QR_EXPECTED:-/nonexistent}" ] || { echo 'KIT_QR_EXPECTED (read-only audit of the 6 quick replies) is required' >&2; exit 2; }
  script="$here/quick-replies-$mode.sql"; [ "$mode" = verify ] && script="$here/quick-replies-preflight.sql"
  if [ "$mode" = apply ]; then
    fresh "$KIT_BACKUP_DIR/quick-replies-before-$stamp.tsv"
    psqlq -c "\copy (SELECT id, account_id, title, kind, mark_payment_pending, length(content_text) AS len, md5(content_text) AS md5 FROM quick_replies WHERE id IN ('7e5fe7fa-5960-42b3-8352-f7717edb81f8','c96f39b9-25b7-4df6-8803-af013be5a9d9','a41cdbdb-6f0c-4892-b23b-d5c4c25f5f9d','69565e2f-909e-41e4-90ef-a2c51c205905','b4c63c59-9cbe-46d9-822e-6c787891cea2','4e69597d-da40-4c56-8007-cadb4fa0efc1')) TO '$KIT_BACKUP_DIR/quick-replies-before-$stamp.tsv'"
    chmod 600 "$KIT_BACKUP_DIR/quick-replies-before-$stamp.tsv"
  fi
  psqlq -c 'CREATE TEMP TABLE _exp(id uuid, title text, len int, md5 text)' -c "\copy _exp FROM '$KIT_QR_EXPECTED'" -f "$script"
}
case "$scope" in flows) do_flows ;; quick-replies) do_qr ;; all) do_flows; do_qr ;; *) echo 'scope: flows|quick-replies|all' >&2; exit 2 ;; esac
echo "kit $mode $scope: OK"
