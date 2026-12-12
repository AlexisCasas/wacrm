#!/usr/bin/env bash
# Verify the committed migration, not a generated replacement. No production access.
set -euo pipefail
target="supabase/migrations/20261220000001_shalom_provider_circuit.sql"
cmp "$target" scripts/qa/shalom-h2/circuit-schema.sql
node scripts/release/migration-ledger.cjs verify
mkdir -p shalom-h2-migration-evidence
cp "$target" supabase/release/migration-manifest.json shalom-h2-migration-evidence/
(cd shalom-h2-migration-evidence && sha256sum "$(basename "$target")" > SHA256SUMS && sha256sum -c SHA256SUMS && cat SHA256SUMS)
echo "H2_COMMITTED_MIGRATION=PASS"
