ARG NODE_IMAGE_VERSION="22-alpine"
ARG PNPM_VERSION="10"

# ==============================================================================
# STAGE 1: Install dependencies only when needed
# ==============================================================================
FROM node:${NODE_IMAGE_VERSION} AS deps
RUN apk add --no-cache libc6-compat
WORKDIR /app
COPY package.json pnpm-lock.yaml pnpm-workspace.yaml ./
RUN npm install -g pnpm@${PNPM_VERSION}
RUN pnpm install --frozen-lockfile --config.strict-dep-builds=false

# ==============================================================================
# STAGE 2: Rebuild the source code only when needed
# ==============================================================================
FROM node:${NODE_IMAGE_VERSION} AS builder
WORKDIR /app
COPY --from=deps /app/node_modules ./node_modules
COPY . .
COPY docker/proxy.ts ./src

ARG BASE_PATH

ENV BASE_PATH=$BASE_PATH
ENV NEXT_TELEMETRY_DISABLED=1
ENV DATABASE_URL="postgresql://user:pass@localhost:5432/dummy"

RUN npm run build-docker

# ==============================================================================
# STAGE 3: Production image, copy all the files and run next
# ==============================================================================
FROM node:${NODE_IMAGE_VERSION} AS runner
WORKDIR /app

ARG PRISMA_VERSION="7.6.0"
ARG NODE_OPTIONS

ENV NODE_ENV=production
ENV NEXT_TELEMETRY_DISABLED=1
ENV NODE_OPTIONS=$NODE_OPTIONS

# 1. Run setup as root to ensure full file write permissions for dependency installs
USER root

RUN addgroup --system --gid 1001 nodejs
RUN adduser --system --uid 1001 nextjs
RUN set -x \
    && apk add --no-cache curl \
    && npm install -g pnpm@${PNPM_VERSION}

# Create the /storage directory required natively by ONCE
RUN mkdir -p /storage

# 2. Run the pnpm additions safely as root to avoid directory lockfile blockages
RUN pnpm --allow-build=@prisma/client --allow-build=@prisma/engines --allow-build=prisma add npm-run-all dotenv chalk semver \
    prisma@${PRISMA_VERSION} \
    @prisma/client@${PRISMA_VERSION} \
    @prisma/adapter-pg@${PRISMA_VERSION}

# 3. Copy application files over from the builder stage
COPY --from=builder --chown=nextjs:nodejs /app/public ./public
COPY --from=builder /app/prisma ./prisma
COPY --from=builder /app/prisma.config.ts ./prisma.config.ts
COPY --from=builder /app/scripts ./scripts
COPY --from=builder /app/generated ./generated

# Automatically leverage output traces to reduce image size
COPY --from=builder --chown=nextjs:nodejs /app/.next/standalone ./
COPY --from=builder --chown=nextjs:nodejs /app/.next/static ./.next/static

# 4. Inject the double health check files so Next.js standalone intercepts the ONCE /up query
RUN mkdir -p /app/public && echo "OK" > /app/public/up && \
    mkdir -p /app/.next/standalone/public && echo "OK" > /app/.next/standalone/public/up

# 5. Hand complete ownership of ALL files over to nextjs before dropping privileges
RUN chown -R nextjs:nodejs /app /storage

# 6. Securely drop privileges back to nextjs for the production runtime environment
USER nextjs

# Expose standard web traffic port for ONCE
EXPOSE 80

ENV HOSTNAME=0.0.0.0
ENV PORT=80

# Map local SQLite database routing directly to the ONCE persistent volume
ENV DATABASE_TYPE=sqlite
ENV DATABASE_URL=file:/storage/umami.db

CMD ["pnpm", "start-docker"]
