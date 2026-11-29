# Test runner: browser, Playwright and psql are baked in during the preparation phase (the isolated phase has no network).
FROM mcr.microsoft.com/playwright:v1.55.0-noble
RUN apt-get update && apt-get install -y --no-install-recommends postgresql-client && rm -rf /var/lib/apt/lists/*
WORKDIR /qa
RUN npm install --no-audit --no-fund @playwright/test@1.55.0
