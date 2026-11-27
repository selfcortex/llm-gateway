# llm-gateway

A lightweight, self-hosted LLM gateway built on standalone [agentgateway](https://agentgateway.dev/) (`v1.7.0`, Linux Foundation) that sits in front of a local `llama.cpp` inference server (`llama-server`).

It provides a single controlled OpenAI-compatible entrypoint with strict virtual API-key authentication, token rate limiting, metadata-only SQLite audit logging, and Prometheus/Grafana observability — without modifying prompts or breaking `llama.cpp`'s KV/prefix cache.

---

## Architecture

```
  Clients (OpenCode, Chatbox, Dify, curl, etc.)
        │  Authorization: Bearer <virtual-key>
        ▼
  127.0.0.1:8088  +  ${LAN_IP}:8088           ← only published host ports
 ┌────────────────────────────── ai-net (Docker) ──────────────────────────────┐
 │                                                                             │
 │  llm-gateway (agentgateway :4000)                                           │
 │    1. CORS preflight handling                                               │
 │    2. Strict API-key check (SHA-256 hash) ──► 401 on invalid/missing key    │
 │    3. Model allowlist check               ──► 404 on unknown model          │
 │    4. Token budget check (in-memory)      ──► 429 when exhausted            │
 │    5. Swap virtual key → llama_api_key (read from mounted file)             │
 │    6. Passthrough proxy (body untouched, SSE streaming)                     │
 │    7. Async telemetry: Prometheus (:15020) + SQLite audit (metadata only)   │
 │                │                                   ▲                        │
 │                │ Bearer <llama_api_key>            │ scrape :15020          │
 │                ▼                                   │                        │
 │  llama-server (alias: llama :8080)         Prometheus ──► Grafana           │
 │    • No host ports exposed                   • job: gateway                 │
 │    • Inference, GPU, slots, KV cache         • job: llama                   │
 │                                              • Dashboard: LLM Gateway       │
 └─────────────────────────────────────────────────────────────────────────────┘
        │
        ▼
  gw-data/audit.db (SQLite: status, model, key name, token counts, TTFT)
```

---

## Components and How They Interact

| Service | Network / Ports | Role | What It Provides |
|---|---|---|---|
| **llm-gateway** (`agentgateway`) | Host: `127.0.0.1:8088`, `${LAN_IP}:8088` → `:4000`<br>Internal (`ai-net`): `:15020` (metrics)<br>Container loopback: `:15000` (admin), `:15021` (readiness) | Single API entrypoint and policy enforcement layer | Virtual API keys (SHA-256 hashed), upstream credential isolation, model allowlist, token rate limiting, CORS, SSE streaming, Prometheus metrics, SQLite audit log |
| **llama-server** (`llama.cpp`, alias `llama`) | Internal (`ai-net`): `:8080` (no host ports) | Inference engine | Model execution (`qwen-27b`), GPU scheduling, slot management, KV/prefix caching |
| **Prometheus** (`llama-prometheus`) | Internal (`ai-net`) | Metrics scraper | Scrapes `gateway:15020` (`file_sd`) alongside `llama-server:8080` without requiring a second monitoring stack |
| **Grafana** (`llama-grafana`) | LAN `:3000` | Visualization | File-provisioned `LLM Gateway` dashboard showing gateway health (`up`), request rate by HTTP status (`200/401/404/429`), and input/output token throughput |
| **SQLite** (`gw-data/audit.db`) | Local bind mount (`0700`) | Audit store | Records request timestamp, HTTP status, model, key metadata, token usage, TTFT, and duration. **Prompt and completion bodies are never stored.** |

---

## Request Lifecycle

1. A client sends `POST /v1/chat/completions` (or `GET /v1/models`) to `:8088/v1` with `Authorization: Bearer <virtual-key>`.
2. `llm-gateway` validates the key against the SHA-256 hash in `/config/gateway.yaml` (`strict` mode — missing or unknown keys return `401`).
3. Requests for any model not declared in `llm.models` return `404`.
4. The gateway checks the token rate limit (`localRateLimit`). If the bucket is depleted, it returns `429`.
5. `llm-gateway` replaces the client's virtual key with the upstream `llama_api_key` (mounted read-only from `ai-compose`) and forwards the request to `http://llama:8080/v1` in `passthrough: detect` mode.
6. `llama-server` runs inference (reusing KV prefix cache) and streams SSE chunks back through the gateway.
7. After completion, `llm-gateway` extracts token `usage`, deducts tokens from the rate-limit bucket, updates Prometheus counters, and writes a metadata-only row to `gw-data/audit.db`.

---

## Security & Design Choices

- **Credential separation:** Clients only hold virtual keys (`secrets/keys/default.key`). The backend `llama_api_key` is never shared with clients and is read directly from a read-only mounted file; `agentgateway` watches the file so upstream key rotation requires no restart.
- **No raw keys in config:** `make render` hashes the client key with SHA-256 and injects only `sha256:<hash>` into `config/gateway.yaml` (gitignored, mounted `:ro`).
- **Prompt transparency:** `passthrough: detect` forwards OpenAI payloads unmodified and avoids guardrails/transformations so `llama.cpp` prefix/KV caching stays intact.
- **Minimal attack surface:** The image is pinned by SHA-256 digest, runs as a non-root host UID/GID with `cap_drop: [ALL]` and `no-new-privileges:true`. Admin (`:15000`), readiness (`:15021`), and stats (`:15020`) ports are never published on the host.
- **Privacy-safe auditing:** SQLite logs operational metadata only (`request_log_payloads` stays empty).

---

## Prerequisites

- Docker & Docker Compose v2
- An existing external Docker network named `ai-net` with `llama-server` reachable as `http://llama:8080`
- An upstream stack directory (`AI_COMPOSE_DIR`, default `~/ai-compose`) containing:
  - `.env` with `LAN_IP=<host-lan-ip>`
  - `secrets/llama_api_key`

---

## Quick Start

```bash
# Generate client key (if missing), render config, validate, and start the gateway
make up

# Run smoke tests (401, 404, 200, SSE streaming + usage)
make test

# View the client API key to configure your LLM clients
cat secrets/keys/default.key
```

### Client Configuration

- **Host clients:** `http://127.0.0.1:8088/v1`
- **LAN clients:** `http://<LAN_IP>:8088/v1`
- **Model:** `qwen-27b`
- **API Key:** contents of `secrets/keys/default.key`

---

## Make Targets

| Command | Description |
|---|---|
| `make init` | Checks `ai-net` and `llama_api_key`, creates `secrets/keys/` and `gw-data/` (`0700`), generates `secrets/keys/default.key` if absent |
| `make render` | Hashes the client key and renders `config/gateway.tmpl.yaml` → `config/gateway.yaml` |
| `make validate` | Validates both `compose.yaml` and `config/gateway.yaml` (`agentgateway --validate-only`) |
| `make up` | Runs `validate` and recreates the `llm-gateway` container |
| `make test` | Runs `scripts/smoke.sh` (verifies `401`, `404`, `200`, and SSE streaming with `usage` and `[DONE]`) |
| `make logs` | Tails container logs |
| `make down` | Stops and removes the gateway container |

---

## Repository Layout

```
.
├── compose.yaml              # Single gateway service on external ai-net, digest-pinned image
├── Makefile                  # init / render / validate / up / down / logs / test
├── config/
│   └── gateway.tmpl.yaml     # Source-of-truth gateway config template
├── scripts/
│   └── smoke.sh              # End-to-end API & SSE smoke test suite
├── secrets/keys/             # Gitignored: raw virtual API key(s)
└── gw-data/                  # Gitignored: SQLite audit database (audit.db)
```

---

## Extending the Gateway

- **Multiple clients / per-client keys:** Add entries under `llm.policies.apiKey.keys` with separate `keyHash` values, `metadata` (e.g. `user: chatbox`), and optional `allowedModels`. Add `key: apiKey.user` to `localRateLimit` for per-key token buckets and `config.metrics.fields.add.user_id: apiKey.user` for per-client Prometheus metrics.
- **Multiple models / providers:** Add entries to `llm.models` (local `llama.cpp` servers or cloud providers) so all clients keep using the same `:8088/v1` endpoint.
- **Prometheus integration:** Add a `file_sd` target pointing to `gateway:15020` on `ai-net` to scrape `agentgateway_requests_total` and `agentgateway_gen_ai_client_token_usage_sum`.
