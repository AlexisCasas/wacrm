#!/usr/bin/env bash
# READ-ONLY gate for the joint release (Drag & Drop + Drafts + Camera). Changes NOTHING (every SQL runs in a read-only transaction).
# Usage: IMAGE_SHA=<40 hex, approved image source> KIT_SHA=<40 hex, commit of this kit> R=<checkout of KIT_SHA> ARTIFACT_DIR=<approved artifact> precheck.sh pre-migration|pre-deploy
#   IMAGE=wacrm-app:vouchers-camera-<IMAGE_SHA:0:8> is derived; it is never taken from the environment.
# Exit 0 only when every control passes. Never prints environment variables or secrets.
set -uo pipefail
STAGE="${1:-pre-migration}"; case "$STAGE" in pre-migration|pre-deploy) ;; *) echo "usage: precheck.sh pre-migration|pre-deploy"; exit 2 ;; esac
: "${IMAGE_SHA:?set IMAGE_SHA (40 hex)}"; : "${KIT_SHA:?set KIT_SHA (40 hex)}"; : "${R:?set R (checkout of KIT_SHA)}"; : "${ARTIFACT_DIR:?set ARTIFACT_DIR (approved artifact)}"
for v in "$IMAGE_SHA" "$KIT_SHA"; do [[ "$v" =~ ^[0-9a-f]{40}$ ]] || { echo "FAIL IMAGE_SHA/KIT_SHA format"; exit 2; }; done
IMAGE="wacrm-app:vouchers-camera-${IMAGE_SHA:0:8}"
KITDIR="$(cd "$(dirname "$0")" && pwd)"
BASE_SHA=1719cfd049fd291b811bae5c92944b02276c3c94          # production base at preparation time (2026-12-02)
LIVE_IMAGE=wacrm-app:orders-ui-1719cfd0
LIVE_ID=sha256:07450a0d77cab2ef2a2bca9e3e36e5a9817d1b9be3eb06b1a4254b52fb891193
MIG=20261219000000_order_voucher_drafts
MIG_SHA=5be68f954748f0bc2f3c6e6222801ec4195beef7c28cecab30b3130da2493bf8
APPLIED=/opt/backups/wacrm/migrations-applied
fails=0
check() { if [ "$2" = "$3" ]; then echo "PASS $1 ($2)"; else echo "FAIL $1: got '$2', want '$3'"; fails=$((fails + 1)); fi; }
q() { printf 'begin transaction read only; %s; rollback;' "$1" | docker exec -i -e PGOPTIONS='-c statement_timeout=5s -c lock_timeout=500ms' supabase-db psql -U postgres -d postgres -XqAt -v ON_ERROR_STOP=1 2>&1; }
ready() { curl -s -o /dev/null -w '%{http_code}' --max-time 8 https://crm.globaltechup.com/api/health/ready; }

# --- image/kit correspondence (offline): the kit checkout is IMAGE_SHA + QA/docs only; the artifact is the approved one
check kit_matches_image "$(IMAGE_SHA=$IMAGE_SHA KIT_SHA=$KIT_SHA R=$R bash "$KITDIR/verify-kit.sh" >/tmp/precheck-kit.log 2>&1 && echo pass || echo fail)" pass
[ -s /tmp/precheck-kit.log ] && grep -E '^(FAIL|RESULT)' /tmp/precheck-kit.log | sed 's/^/  verify-kit: /'
check artifact_verified "$(IMAGE_SHA=$IMAGE_SHA bash "$KITDIR/verify-artifact.sh" "$ARTIFACT_DIR" >/tmp/precheck-artifact.log 2>&1 && echo pass || echo fail)" pass
grep -E '^(FAIL|RESULT)' /tmp/precheck-artifact.log | sed 's/^/  verify-artifact: /'
ART_IMAGE_ID="$(grep -m1 '^IMAGE_ID=' /tmp/precheck-artifact.log | cut -d= -f2)"; ART_CONFIG_ID="$(grep -m1 '^CONFIG_DIGEST=' /tmp/precheck-artifact.log | cut -d= -f2)"
check migration_sha "$(sha256sum "$R/supabase/migrations/$MIG.sql" 2>/dev/null | cut -d' ' -f1)" "$MIG_SHA"
check no_newer_migration_in_prod "$(ls $APPLIED 2>/dev/null | awk '$0 >= "20261219000001"' | wc -l)" 0
# --- database state (read-only)
if [ "$STAGE" = pre-migration ]; then
  check migration_not_recorded "$(ls $APPLIED 2>/dev/null | grep -c "^$MIG")" 0
  check draft_functions_absent "$(q "select count(*) from pg_proc where proname in ('save_order_voucher_draft','submit_order_voucher_draft','discard_order_voucher_draft','order_voucher_draft_transition')")" 0
  check status_check_has_no_draft "$(q "select count(*) from pg_constraint where conname='order_documents_status_check' and pg_get_constraintdef(oid) like '%draft%'")" 0
fi
# The migration and ROLLBACK.sql must run as the TABLE OWNER (supabase_admin in production; postgres is not a member of it).
check order_tables_owned_by_supabase_admin "$(q "select count(*) from pg_tables where schemaname='public' and tablename in ('order_documents','order_logistics','order_logistics_events') and tableowner<>'supabase_admin'")" 0
# The executing role must be the table owner AND able to create objects in public; nothing is bypassed and no credentials are read or printed.
qa() { printf 'begin transaction read only; %s; rollback;' "$1" | docker exec -i -e PGOPTIONS='-c statement_timeout=5s -c lock_timeout=500ms' supabase-db psql -U supabase_admin -d postgres -XqAt -v ON_ERROR_STOP=1 2>&1; }
check owner_role_connects_as_owner "$(qa "select current_user")" supabase_admin
check owner_role_may_alter_order_tables "$(qa "select count(*) from pg_tables t where schemaname='public' and tablename in ('order_documents','order_logistics','order_logistics_events') and pg_has_role(current_user, t.tableowner, 'USAGE')")" 3
check owner_role_may_create_in_public "$(qa "select has_schema_privilege(current_user,'public','CREATE')::text")" true
check no_draft_or_discarded_rows "$(q "select count(*) from public.order_documents where status in ('draft','discarded')")" 0
check db_connections_ok "$(q "select (count(*) < 90)::text from pg_stat_activity where datname=current_database()")" true
check no_ungranted_locks "$(q "select count(*) from pg_locks where not granted")" 0
check no_long_transactions "$(q "select count(*) from pg_stat_activity where datname=current_database() and state<>'idle' and xact_start < now() - interval '30 seconds'")" 0
# --- live app
check live_image "$(docker inspect -f '{{.Config.Image}}' wacrm-app-1 2>/dev/null)" "$LIVE_IMAGE"
check live_image_id "$(docker inspect -f '{{.Image}}' wacrm-app-1 2>/dev/null)" "$LIVE_ID"
check live_healthy "$(docker inspect -f '{{.State.Health.Status}}' wacrm-app-1 2>/dev/null)" healthy
check public_readiness "$(ready)" 200
# --- host
read -r l1 l5 _ < /proc/loadavg
check load_below_6 "$(awk -v a="$l1" -v b="$l5" 'BEGIN{print (a<=6 && b<=6) ? "ok" : "high"}')" ok
check disk_free_ge_10GB "$([ "$(df -k --output=avail / | tail -1)" -ge 10485760 ] && echo ok || echo low)" ok
check mem_available_ge_3GB "$(awk '/MemAvailable/{print ($2>=3145728)?"ok":"low"}' /proc/meminfo)" ok
check no_apt_running "$({ pgrep -x 'apt|apt-get|dpkg' >/dev/null || systemctl is-active --quiet apt-daily.service; } && echo running || echo none)" none
check no_qa_cpu_hog "$(ps -eo pcpu,args | awk '$1>15' | grep -cE 'vitest|playwright|next build|docker build|buildx|supabase start' )" 0
# --- candidate image (required from the pre-deploy stage)
if [ "$STAGE" = pre-deploy ]; then
  check image_loaded "$(docker image inspect -f '{{.Id}}' "$IMAGE" >/dev/null 2>&1 && echo yes || echo no)" yes
  # the loaded image must be byte-for-byte the verified artifact: containerd store reports the OCI index digest; a classic store reports the config digest
  LOADED_ID="$(docker image inspect -f '{{.Id}}' "$IMAGE" 2>/dev/null)"
  check loaded_image_id_equals_artifact "$([ -n "$LOADED_ID" ] && { [ "$LOADED_ID" = "$ART_IMAGE_ID" ] || [ "$LOADED_ID" = "$ART_CONFIG_ID" ]; } && echo yes || echo no)" yes
  check loaded_image_differs_from_live "$([ "$LOADED_ID" != "$LIVE_ID" ] && echo yes || echo no)" yes
  check image_revision_label "$(docker image inspect -f '{{index .Config.Labels "org.opencontainers.image.revision"}}' "$IMAGE" 2>/dev/null)" "$IMAGE_SHA"
  check image_platform "$(docker image inspect -f '{{.Os}}/{{.Architecture}}' "$IMAGE" 2>/dev/null)" linux/amd64
  check migration_recorded "$(ls $APPLIED 2>/dev/null | grep -c "^$MIG")" 1
  check drafts_schema_present "$(q "select count(*) from pg_proc where proname in ('save_order_voucher_draft','submit_order_voucher_draft','discard_order_voucher_draft')")" 3
fi
echo; if [ $fails -eq 0 ]; then echo "RESULT=GO ($STAGE) at $(date -u +%FT%TZ)"; else echo "RESULT=NO-GO ($STAGE): $fails control(s) failed at $(date -u +%FT%TZ)"; exit 1; fi
