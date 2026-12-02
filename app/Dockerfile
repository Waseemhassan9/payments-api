# syntax=docker/dockerfile:1.7

# ---- build stage: install production dependencies only ----
FROM node:22-bookworm-slim AS deps
WORKDIR /app
COPY package.json package-lock.json ./
# --ignore-scripts: no third-party install scripts run during the build.
RUN npm ci --omit=dev --ignore-scripts --no-audit --no-fund \
    && npm cache clean --force

# ---- runtime stage: distroless, no shell, no npm, non-root ----
# The ":nonroot" variant runs as uid/gid 65532. Pin by digest in a real
# setup (Dependabot keeps it fresh); tag kept here for readability.
FROM gcr.io/distroless/nodejs22-debian12:nonroot
WORKDIR /app
ENV NODE_ENV=production \
    PORT=8080

# Files are owned by root and only readable by the app user, so a
# compromised process cannot rewrite its own code. The ECS task also sets
# readonlyRootFilesystem = true.
COPY --from=deps --chown=0:0 /app/node_modules ./node_modules
COPY --chown=0:0 package.json ./
COPY --chown=0:0 src ./src

USER 65532:65532
EXPOSE 8080

HEALTHCHECK --interval=30s --timeout=3s --start-period=10s --retries=3 \
  CMD ["/nodejs/bin/node", "-e", "fetch('http://127.0.0.1:8080/health').then(r=>process.exit(r.ok?0:1)).catch(()=>process.exit(1))"]

# The distroless entrypoint is already the node binary.
CMD ["src/server.js"]
