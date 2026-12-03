#!/usr/bin/env bash
# CI only. The repo has reserved future versions; generate with the pinned CLI,
# then order the new file strictly after every existing version. Never touch a hosted project.
set -euo pipefail
[[ "${GITHUB_ACTIONS:-}" == true ]] || { echo "CI runner only"; exit 2; }
supabase migration new --help >/dev/null
latest="$(find supabase/migrations -maxdepth 1 -type f -name '*.sql' -printf '%f\n' | sort | tail -n 1)"
supabase migration new shalom_provider_circuit
generated="$(find supabase/migrations -maxdepth 1 -type f -name '*_shalom_provider_circuit.sql')"
[[ -n "$generated" && "$(printf '%s\n' "$generated" | wc -l)" == 1 ]]
version="$(python3 - "$latest" <<'PY'
import datetime,sys
v=sys.argv[1].split('_')[0]
print((datetime.datetime.strptime(v,'%Y%m%d%H%M%S')+datetime.timedelta(seconds=1)).strftime('%Y%m%d%H%M%S'))
PY
)"
target="supabase/migrations/${version}_shalom_provider_circuit.sql"
if [[ "$generated" != "$target" ]]; then [[ ! -e "$target" ]]; mv "$generated" "$target"; fi
cp scripts/qa/shalom-h2/circuit-schema.sql "$target"
node - "$target" <<'JS'
const fs=require('node:fs'),path=require('node:path'),crypto=require('node:crypto');
const f=process.argv[2],mf='supabase/release/migration-manifest.json',m=JSON.parse(fs.readFileSync(mf,'utf8'));
const name=path.basename(f),v=name.split('_')[0],sha=crypto.createHash('sha256').update(fs.readFileSync(f,'utf8').replace(/\r\n/g,'\n')).digest('hex');
if(m.patch_migrations.some(x=>x.new_version===v)) throw Error('migration collision');
m.patch_migrations.push({new_version:v,new_file:name,sha256:sha,depends_on:['20261220000000'],status:'pending',note:'H2 provider-wide persistent circuit and fenced lease. Requires separate production approval.'});
fs.writeFileSync(mf,JSON.stringify(m,null,2)+'\n');
fs.mkdirSync('shalom-h2-migration-evidence',{recursive:true});
fs.copyFileSync(f,'shalom-h2-migration-evidence/'+name);
fs.copyFileSync(mf,'shalom-h2-migration-evidence/migration-manifest.json');
fs.writeFileSync('shalom-h2-migration-evidence/SHA256SUMS',sha+'  '+name+'\n');
JS
node scripts/release/migration-ledger.cjs verify
