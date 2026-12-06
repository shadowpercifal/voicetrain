# voicetrain, containerized.
#
# One container: the Go server (UI embedded from ui/dist) plus the Praat
# analyzer run in-process via --analysis-command. No Docker socket, no
# sidecar, no outbound network at runtime.
#
#   docker compose up -d --build

# ---- server -----------------------------------------------------------
# Keep this image at or above the `go` directive in go.mod. GOTOOLCHAIN=auto
# lets the builder fetch a newer toolchain if go.mod moves ahead of it.
FROM golang:1.27.4-bookworm AS build

WORKDIR /src
ENV CGO_ENABLED=0 \
    GOTOOLCHAIN=auto

# Cache the module graph before copying the rest of the tree.
COPY go.mod go.sum ./
COPY telemetry/ ./telemetry/
COPY version/ ./version/
RUN go mod download

COPY . .

# ui/dist is committed, so the UI does not need a Node build here. Fail
# early with a useful message if someone deleted it.
RUN test -f ui/dist/index.html || { \
      echo "ui/dist/index.html is missing: run 'cd ui && pnpm install && pnpm build'" >&2; \
      exit 1; \
    }

ARG VERSION=dev
ARG GIT_COMMIT=unknown
ARG BUILD_TIME=unknown

RUN mkdir -p /out && go build -trimpath -buildvcs=false \
      -ldflags "-s -w \
        -X github.com/jazware/voicetrain/version.Version=${VERSION} \
        -X github.com/jazware/voicetrain/version.GitCommit=${GIT_COMMIT} \
        -X github.com/jazware/voicetrain/version.BuildTime=${BUILD_TIME}" \
      -o /out/voicetrain ./cmd/voicetrain

# ---- analyzer venv ----------------------------------------------------
FROM ghcr.io/astral-sh/uv:python3.12-bookworm-slim AS analysis

# parselmouth ships no linux/arm64 wheel, so on arm64 uv builds Praat from
# source; on amd64 these tools sit idle and the wheel is used.
RUN apt-get update \
 && apt-get install -y --no-install-recommends build-essential cmake ninja-build \
 && rm -rf /var/lib/apt/lists/*

WORKDIR /app
ENV UV_LINK_MODE=copy UV_COMPILE_BYTECODE=1

COPY analysis/pyproject.toml analysis/uv.lock ./
RUN uv sync --frozen --no-dev

# ---- runtime ----------------------------------------------------------
FROM python:3.12-slim-bookworm AS runtime

ARG APP_UID=1000
ARG APP_GID=1000

# libgomp1 is what a locally built (arm64) Praat links against; tzdata
# makes the TZ environment variable meaningful.
RUN apt-get update \
 && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends libgomp1 tzdata \
 && rm -rf /var/lib/apt/lists/* \
 && groupadd --gid "${APP_GID}" voicetrain \
 && useradd --uid "${APP_UID}" --gid "${APP_GID}" \
      --no-create-home --home-dir /data --shell /usr/sbin/nologin voicetrain \
 && install -d -o "${APP_UID}" -g "${APP_GID}" -m 0755 /data /data/tmp

WORKDIR /app
COPY --from=analysis /app/.venv /app/.venv
COPY analysis/analyze.py /app/analyze.py
COPY --from=build /out/voicetrain /usr/local/bin/voicetrain

# The app only trusts loopback Hosts unless --trusted-proxies is set, so
# the compose port mapping stays on 127.0.0.1. Listening on 0.0.0.0 is
# required for that mapping to reach it.
ENV VOICETRAIN_LISTEN_ADDRESS=0.0.0.0:8100 \
    VOICETRAIN_DATA_DIR=/data \
    VOICETRAIN_ANALYSIS_COMMAND="/app/.venv/bin/python /app/analyze.py" \
    HOME=/data \
    TMPDIR=/data/tmp \
    PYTHONDONTWRITEBYTECODE=1 \
    PYTHONUNBUFFERED=1

USER ${APP_UID}:${APP_GID}
EXPOSE 8100
VOLUME ["/data"]

HEALTHCHECK --interval=30s --timeout=5s --start-period=30s --retries=3 \
  CMD ["/app/.venv/bin/python", "-c", "import urllib.request; urllib.request.urlopen('http://127.0.0.1:8100/healthz', timeout=3)"]

ENTRYPOINT ["/usr/local/bin/voicetrain"]
