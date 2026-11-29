# Test runner: browser, Playwright and psql are baked in during the preparation phase (the isolated phase has no network).
FROM mcr.microsoft.com/playwright:v1.55.0-noble
# Transient upstream apt repository errors must not fail the isolated QA bootstrap.
# Keep the client mandatory; after three attempts the build fails closed.
RUN set -eu; \
    for attempt in 1 2 3; do \
      if apt-get -o Acquire::Retries=3 update \
          && apt-get -o Acquire::Retries=3 install -y --no-install-recommends postgresql-client; then \
        rm -rf /var/lib/apt/lists/*; \
        exit 0; \
      fi; \
      echo "postgresql-client apt install failed (attempt ${attempt}/3)" >&2; \
      sleep 5; \
    done; \
    echo "postgresql-client unavailable after 3 attempts" >&2; \
    exit 1
WORKDIR /qa
RUN npm install --no-audit --no-fund @playwright/test@1.55.0
