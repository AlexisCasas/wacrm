#!/usr/bin/env bash
set -euo pipefail
url="$(bash scripts/qa/voucher-drafts/db-url.sh)"
dir="$(mktemp -d)"
trap 'rm -rf "$dir"' EXIT
for i in 1 2; do
  psql "$url" -XAt -v ON_ERROR_STOP=1 -c "SELECT public.acquire_shalom_provider_circuit(1796310000000,10,150,false)" >"$dir/$i.json" &
  pids[$i]=$!
done
wait "${pids[1]}"
wait "${pids[2]}"
token="$(node - "$dir" <<'JS'
const fs=require('node:fs'); const rows=[1,2].map(i=>JSON.parse(fs.readFileSync(process.argv[2]+'/'+i+'.json','utf8')));
const winners=rows.filter(r=>r.ok===true);
if(winners.length!==1 || rows.filter(r=>r.ok===false&&r.reason==='busy').length!==1) throw Error('double admission or unexpected denial');
if(!/^[0-9a-f-]{36}$/.test(winners[0].token)) throw Error('invalid token');
console.log(winners[0].token);
JS
)"
result="$(psql "$url" -XAt -v ON_ERROR_STOP=1 -v token="$token" <<'SQL'
SELECT public.save_shalom_provider_circuit(:'token'::uuid,'{"mode":"normal","failures":0,"level":0,"recoveryStage":0,"nextProbeAt":null,"reason":null}'::jsonb,true,false,NULL,NULL,NULL);
SQL
)"
[[ "$result" == t ]]
echo "H2_CONCURRENT_ADMISSION=PASS (one winner, one busy, release verified)"
