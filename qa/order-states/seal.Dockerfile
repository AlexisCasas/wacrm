# Replaces the build placeholder with the one-run anon key. Fails if the placeholder is absent or survives.
FROM qa-orders-app:build
ARG QA_ANON_KEY
USER root
RUN set -eu; ph=qa-anon-placeholder-not-a-key-7f3a91; \
    [ -n "$QA_ANON_KEY" ] || { echo "SEAL: no key"; exit 1; }; \
    grep -rlF -- "$ph" /app > /tmp/seal.list || { echo "SEAL: placeholder not found under /app"; exit 1; }; \
    while IFS= read -r f; do sed -i "s|$ph|$QA_ANON_KEY|g" "$f"; done < /tmp/seal.list; \
    rc=0; grep -rqF -- "$ph" /app || rc=$?; \
    [ "$rc" = 1 ] || { echo "SEAL: placeholder survived or the search failed (grep $rc)"; exit 1; }; \
    echo "SEAL: replaced in $(wc -l < /tmp/seal.list) files"; rm /tmp/seal.list
USER nextjs
