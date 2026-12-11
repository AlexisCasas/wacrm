# syntax=docker/dockerfile:1

# ---------------------------------------------------------------
# Stage 1 — install dependencies (cached until package*.json change)
# ---------------------------------------------------------------
FROM node:24-alpine AS deps
WORKDIR /app
COPY package.json package-lock.json ./
RUN npm ci

# ---------------------------------------------------------------
# Stage 2 — build
#
# NEXT_PUBLIC_* values are inlined into the client bundle at build
# time, so they must be provided as build args (docker-compose.yml
# forwards them from .env.local). Server-only secrets (service role
# key, ENCRYPTION_KEY, META_APP_SECRET, ...) are read at runtime and
# must NOT be baked into the image.
# ---------------------------------------------------------------
FROM node:24-alpine AS builder
WORKDIR /app
COPY --from=deps /app/node_modules ./node_modules
COPY . .

ARG NEXT_PUBLIC_SUPABASE_URL
ARG NEXT_PUBLIC_SUPABASE_ANON_KEY
ARG NEXT_PUBLIC_SITE_URL
ARG NEXT_PUBLIC_APP_LOCALE=en
ARG NEXT_PUBLIC_WACRM_MANUAL_CARRIER_ENABLED=false
ARG NEXT_PUBLIC_WACRM_MANUAL_CARRIER_SELECTOR_ENABLED=false
ARG NEXT_PUBLIC_WACRM_MANUAL_CARRIER_PACKAGING_ENABLED=false
ARG NEXT_PUBLIC_WACRM_MANUAL_CARRIER_SEND_ENABLED=false
ARG NEXT_PUBLIC_WACRM_MANUAL_CARRIER_STATUS_ENABLED=false
ARG NEXT_PUBLIC_WACRM_MANUAL_CARRIER_RECEIPT_UPLOAD_ENABLED=false
ARG NEXT_PUBLIC_WACRM_MANUAL_CARRIER_RECEIPT_SEND_ENABLED=false
ARG NEXT_PUBLIC_WACRM_MANUAL_CARRIER_RECEIPT_WITHDRAW_ENABLED=false
ARG NEXT_PUBLIC_WACRM_MANUAL_CARRIER_PACKAGING_RESTART_ENABLED=false
ENV NEXT_PUBLIC_WACRM_MANUAL_CARRIER_ENABLED=$NEXT_PUBLIC_WACRM_MANUAL_CARRIER_ENABLED \
    NEXT_PUBLIC_WACRM_MANUAL_CARRIER_SELECTOR_ENABLED=$NEXT_PUBLIC_WACRM_MANUAL_CARRIER_SELECTOR_ENABLED \
    NEXT_PUBLIC_WACRM_MANUAL_CARRIER_PACKAGING_ENABLED=$NEXT_PUBLIC_WACRM_MANUAL_CARRIER_PACKAGING_ENABLED \
    NEXT_PUBLIC_WACRM_MANUAL_CARRIER_SEND_ENABLED=$NEXT_PUBLIC_WACRM_MANUAL_CARRIER_SEND_ENABLED \
    NEXT_PUBLIC_WACRM_MANUAL_CARRIER_STATUS_ENABLED=$NEXT_PUBLIC_WACRM_MANUAL_CARRIER_STATUS_ENABLED \
    NEXT_PUBLIC_WACRM_MANUAL_CARRIER_RECEIPT_UPLOAD_ENABLED=$NEXT_PUBLIC_WACRM_MANUAL_CARRIER_RECEIPT_UPLOAD_ENABLED \
    NEXT_PUBLIC_WACRM_MANUAL_CARRIER_RECEIPT_SEND_ENABLED=$NEXT_PUBLIC_WACRM_MANUAL_CARRIER_RECEIPT_SEND_ENABLED \
    NEXT_PUBLIC_WACRM_MANUAL_CARRIER_RECEIPT_WITHDRAW_ENABLED=$NEXT_PUBLIC_WACRM_MANUAL_CARRIER_RECEIPT_WITHDRAW_ENABLED \
    NEXT_PUBLIC_WACRM_MANUAL_CARRIER_PACKAGING_RESTART_ENABLED=$NEXT_PUBLIC_WACRM_MANUAL_CARRIER_PACKAGING_RESTART_ENABLED
ENV NEXT_PUBLIC_SUPABASE_URL=$NEXT_PUBLIC_SUPABASE_URL \
    NEXT_PUBLIC_SUPABASE_ANON_KEY=$NEXT_PUBLIC_SUPABASE_ANON_KEY \
    NEXT_PUBLIC_SITE_URL=$NEXT_PUBLIC_SITE_URL \
    NEXT_PUBLIC_APP_LOCALE=$NEXT_PUBLIC_APP_LOCALE \
    NEXT_TELEMETRY_DISABLED=1

RUN npm run build

# ---------------------------------------------------------------
# Stage 3 — minimal runtime (standalone output)
# ---------------------------------------------------------------
FROM node:24-alpine AS runner
WORKDIR /app
ENV NODE_ENV=production \
    NEXT_TELEMETRY_DISABLED=1 \
    PORT=3000 \
    HOSTNAME=0.0.0.0

RUN apk add --no-cache poppler-utils \
    && addgroup -S nextjs \
    && adduser -S nextjs -G nextjs

COPY --from=builder --chown=nextjs:nextjs /app/.next/standalone ./
COPY --from=builder --chown=nextjs:nextjs /app/.next/static ./.next/static
COPY --from=builder --chown=nextjs:nextjs /app/public ./public
# sharp needs its native libvips; Next standalone tracing omits it (Node 24 has no wasm fallback)
COPY --from=builder --chown=nextjs:nextjs /app/node_modules/@img ./node_modules/@img

USER nextjs
EXPOSE 3000
CMD ["node", "server.js"]
