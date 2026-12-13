# Agent Sandbox Redesign: Design and Migration Plan

This document specifies the target architecture and phased migration plan for evolving the `vcluster-agent` runtime documented in [agent-sandbox-architecture.md](agent-sandbox-architecture.md).

## Goals

1. **Replace `egress-proxy` (`mitmproxy`) with `agentgateway` (Option A — no TLS MITM)** and provide a unified MCP gateway with dynamic credential injection for **GitHub**, **in-cluster Grafana**, **GCP**, and **Slack**.
2. **Introduce a custom `credential-broker`** (Go, Envoy `extAuthz` v3 gRPC + Admin HTTP API) backed by encrypted SQLite persistence for non-reissuable state only, using **Pocket ID OIDC Workload Identity Federation (WIF)** for GCP without static keys.
3. **Support per-sandbox permission profiles and downscoped credentials** via a two-layer model (provider-side token downscoping/role selection + gateway-side L7/MCP filtering).
4. **Eliminate direct external access to Sandbox Pods** (`pods/exec` removal) and enforce owner-scoped access through `sandbox-router` (`--authz-mode=scoped-token`).
5. **Transition to a TUI-based sandbox runtime** with a lightweight PTY supervisor using **OSC 7501** (status / idle detection) and **OSC 7577** (signed resume commands) for agent-agnostic suspend and resume.
6. **Prepare for per-sandbox OIDC identity/metadata** so external services and policies can authorize individual sandboxes directly in the future.

---

## Target Architecture

```mermaid
---
config:
  layout: dagre
---
flowchart TB
  User["User (TUI Client / Browser via Tailscale)"]
  PocketID["Pocket ID<br/>(https://id.nakatanakatana.app)<br/>OIDC IdP"]

  subgraph Host["Host Cluster (home)"]
    ESO["External Secrets Operator<br/>(1password-sdk)"]
    StrataHost["strata (ns: strata)<br/>AMD GPU Local LLM"]
    GrafanaMCPHost["grafana-mcp (ns: monitoring)<br/>MCP Server"]

    subgraph VC["vcluster-agent (host ns: agent)"]
      subgraph SysNS["ns: agent-sandbox-system"]
        Ctrl["agent-sandbox controller"]
        Router["sandbox-router<br/>(--authz-mode=scoped-token)"]
        SbxCtl["sandbox-control<br/>(Auth + Owner Check + Token Issuer)"]
      end

      subgraph SbxNS["ns: sandbox"]
        WarmPool["SandboxWarmPool<br/>(replicas: 1)"]
        SbxPod["Sandbox Pod<br/>(PTY Supervisor + Agent TUI)<br/>OSC 7501 / 7577"]
      end

      subgraph ProxyNS["ns: proxy"]
        Broker["credential-broker<br/>(extAuthz :9001 / Admin :9002)<br/>SQLite PVC (AES-256-GCM)"]
        Bifrost["bifrost (LLM Gateway)<br/>HTTP :8080"]
        AGW["agentgateway<br/>(MCP / L7 Proxy / CONNECT)"]
        StrataSvc["Service: strata<br/>(replicated)"]
        GrafanaSvc["Service: grafana-mcp<br/>(replicated)"]
      end
    end
  end

  subgraph External["External Services"]
    ExtLLM["OpenCode Inference API"]
    ExtGitHub["GitHub<br/>(github.com / api.github.com / MCP)"]
    ExtGCP["GCP<br/>(STS WIF / IAM / MCP)"]
    ExtPkg["Package Registries<br/>(Go / npm / PyPI / crates.io)"]
  end

  User -- "Auth + Session / Grants" --> SbxCtl
  User -. "OIDC" .-> PocketID
  PocketID -. "OIDC JWT (WIF)" ..-> Broker
  SbxCtl -- "Scoped Token + WS" --> Router
  SbxCtl -- "Admin API (:9002)" ---> Broker

  Router ~~~ WarmPool
  Router -- "WS (Verified Sandbox UID)" --> SbxPod
  WarmPool --> SbxPod

  SbxPod ~~~ Broker
  SbxPod -- "HTTP :8080" ---> Bifrost
  SbxPod -- "MCP / Git / CONNECT" ---> AGW

  Broker ~~~ Bifrost
  Broker <-- "extAuthz gRPC (:9001)" --> AGW
  Broker -. "STS / IAM Token Exchange" ..-> ExtGCP

  Bifrost --> StrataSvc
  AGW -- "Injected Grafana Auth / MCP" --> GrafanaSvc

  Bifrost ---> ExtLLM
  AGW -- "Injected GitHub Auth" ---> ExtGitHub
  AGW -- "Injected GCP Auth / MCP" ---> ExtGCP
  AGW -- "CONNECT Passthrough" ---> ExtPkg

  StrataSvc ~~~ ExtLLM
  StrataSvc ~~~ ExtGitHub
  GrafanaSvc ~~~ ExtGCP
  GrafanaSvc ~~~ ExtPkg

  StrataHost -. "replicateServices" .-> StrataSvc
  GrafanaMCPHost -. "replicateServices" .-> GrafanaSvc
  ESO -. "fromHost.secrets" .-> VC

  classDef custom fill:#fef3c7,stroke:#d97706,stroke-width:2px,color:#78350f
  class SbxCtl,Broker,SbxPod custom
```

> Highlighted amber nodes (`sandbox-control`, `credential-broker`, and the PTY supervisor inside `Sandbox Pod`) indicate custom-built components.

---

## Component Design

### 1. `agentgateway` (Replacing `egress-proxy` + MCP Gateway)

`egress-proxy` (`mitmproxy`), `egress-proxy-config`, and `egress-proxy-ca-public` (along with `SSL_CERT_FILE`, `NODE_EXTRA_CA_CERTS`, `GIT_SSL_CAINFO`, `REQUESTS_CA_BUNDLE`, and `CURL_CA_BUNDLE` in sandbox templates) are removed.

`agentgateway` runs in **standalone mode** (`Deployment` + `ConfigMap` in the `proxy` namespace, `agentgateway -f /etc/agentgateway/config.yaml`) and serves three roles:

1. **MCP Gateway (`/mcp/github`, `/mcp/grafana`, `/mcp/gcp`, `/mcp/slack`)**:
   - Connects directly to upstream MCP endpoints without extra self-hosted MCP proxy pods for external SaaS:
     - **GitHub**: Official remote MCP (`https://api.githubcopilot.com/mcp/` and read-only `https://api.githubcopilot.com/mcp/readonly`).
     - **GCP**: Google Cloud Managed Remote MCP endpoints (`https://*.googleapis.com/mcp`, e.g., Cloud Run / Logging / Storage / BigQuery).
     - **Slack**: Official remote MCP (`https://mcp.slack.com/mcp`), authenticated with rotating OAuth v2 tokens (`xoxe.xoxp-*` / `xoxe-1-*` refresh tokens persisted encrypted in SQLite and refreshed via `oauth.v2.access`).
     - **Grafana**: Dedicated least-privilege internal service `monitoring/grafana-mcp-agent` on the host cluster (running `mcp-grafana` with `--disable-write`, authenticating to Grafana via a short-lived Kubernetes projected ServiceAccount token (`audience: grafana`) verified by Grafana `[auth.jwt]` and mapped to the read-only `Viewer` role, with no static token, no `mcp-auth-proxy`, and no external Ingress), replicated into `vcluster-agent` as `proxy/grafana-mcp` via `replicateServices`.
   - Calls `credential-broker` via Envoy-compatible `extAuthz` gRPC (`:9001`, `failOpen: false`).
   - Applies tool-level `mcpAuthorization` CEL rules using `extauthz.*` dynamic metadata returned by `credential-broker`.
2. **L7 Reverse Proxy for Git and APIs**:
   - Sandboxes configure Git with `url."http://agentgateway.proxy.svc.cluster.local:3000/github/".insteadOf "https://github.com/"`.
   - `agentgateway` proxies `/github/*` to `https://github.com/*` and `/github-api/*` to `https://api.github.com/*`, injecting the `Authorization` header returned by `credential-broker` (`OkHttpResponse.headers`, overwrite mode).
3. **CONNECT Passthrough for Unauthenticated Registries**:
   - `frontendPolicies.connect` allows TLS passthrough on port `443` only for the package registry allowlist (`proxy.golang.org`, `sum.golang.org`, `storage.googleapis.com`, `registry.npmjs.org`, `pypi.org`, `files.pythonhosted.org`, `crates.io`, `static.crates.io`, `index.crates.io`, `objects.githubusercontent.com`, `raw.githubusercontent.com`).
   - No TLS MITM or custom CA distribution is required.

#### `bifrost` Traffic and Per-Sandbox Usage Attribution

`bifrost` remains directly reachable from `sandbox` Pods (`HTTP :8080`) without passing through `agentgateway`, avoiding a double-proxy hop on long-lived LLM SSE streams (such as local `strata` with its 300s timeout).

For initial per-sandbox usage tracking (already enabled in the current `opencode-sandbox` manifests), sandboxes inject `SANDBOX_ID` (`metadata.name`) and `SANDBOX_TEMPLATE` (`metadata.labels['sandbox.nakatanakatana.app/template']`) via the Kubernetes Downward API and send Bifrost's automatic log-metadata headers (`x-bf-lh-sandbox-id` and `x-bf-lh-sandbox-template`) on inference requests so Bifrost records usage per sandbox and template in its log metadata without extra gateway configuration. Because client-supplied headers are advisory (not tamper-proof) and do not enforce budgets, if strict per-sandbox budget limits or model restrictions are needed later, LLM traffic can be routed through `agentgateway` with `credential-broker` injecting per-sandbox Bifrost Virtual Keys (`x-bf-vk`) or consolidated directly into `agentgateway`.

---

### 2. `credential-broker` (Go, in `nakatanakatana/mytools`)

`credential-broker` is implemented alongside `sandbox-control` in `nakatanakatana/mytools` (published as `ghcr.io/nakatanakatana/credential-broker`) and deployed in the `proxy` namespace with two isolated listeners:
- **`:9001` (gRPC)**: Implements `envoy.service.auth.v3.Authorization` (`Check`) and `grpc.health.v1.Health`. Reachable only from `agentgateway` in `proxy`.
- **`:9002` (HTTP Admin API)**: Reachable only from `sandbox-control` in `agent-sandbox-system`.

#### Caller Identification
- Watches `Pod` objects in the `sandbox` namespace using a read-only Kubernetes Informer (`pods: [get, list, watch]`) to map `CheckRequest.attributes.source.address` (Pod IP) to `(sandbox_id, owner, profile)`.
- Rejects any request whose source IP does not map to a known running Sandbox Pod.

#### Selective Encrypted Persistence (SQLite)
Only data that cannot be automatically reissued is persisted in SQLite on a dedicated `rook-ceph-block` PVC (`/var/lib/credential-broker/broker.db`), while the container keeps `readOnlyRootFilesystem: true`:

| Data Category | Storage | Encryption | Cleanup |
| --- | --- | --- | --- |
| Sandbox grants & permission profiles (`sandbox_id`, `owner`, `provider`, `profile`, `allowed_tools`, `repositories`, `expires_at`) | SQLite PVC | Metadata in plaintext (no secrets) | Purged on Sandbox deletion (Informer) or expiry |
| User OAuth `refresh_token` (GitHub / Pocket ID) | SQLite PVC | **AES-256-GCM** (master KEK from 1Password via ExternalSecret) | Purged on revoke, Sandbox deletion, or expiry |
| Short-lived access tokens (GitHub App Installation Token, GCP WIF Access Token) | **Memory cache only** | N/A | Reissued automatically on restart (`singleflight`) |

#### Pocket ID WIF for GCP (No Static Keys)
- Pocket ID (`https://id.nakatanakatana.app`) is registered as the OIDC Provider in a GCP Workload Identity Pool (GCP fetches `/.well-known/openid-configuration` and JWKS directly from Pocket ID).
- `credential-broker` exchanges a Pocket ID OIDC JWT via `https://sts.googleapis.com/v1/token` (RFC 8693) for a federated token, then calls IAM Credentials API (`generateAccessToken` / `generateIdToken`) to impersonate the target GCP Service Account mapped to the sandbox's permission profile.
- No long-lived GCP JSON service account keys are stored in 1Password or the cluster.

#### Per-Sandbox Permission Profiles and Two-Layer Downscoping
Every sandbox starts with **default-deny** for external services. `sandbox-control` attaches explicit grants per sandbox via the Admin API (`PUT /v1/sandboxes/{sandbox_id}/grants/{provider}`), combining provider-side downscoping with gateway-side filtering:

| Provider | Layer 1: Provider-Side Downscoping / Role Selection | Layer 2: `agentgateway` / `extAuthz` L7 & MCP Filtering |
| --- | --- | --- |
| **GitHub** | GitHub App Installation Token issued per sandbox with explicit `repositories` subset and narrowed `permissions` (e.g., `contents: read`, `pull_requests: write`). | Git Smart HTTP path filtering (`git-upload-pack` only when read-only; block `git-receive-pack`). HTTP method and MCP tool allowlist via `extauthz.github_allowed_tools` (e.g., deny `merge_pull_request`, `delete_branch`). |
| **Grafana** | Dedicated `monitoring/grafana-mcp-agent` authenticating via a short-lived Kubernetes projected ServiceAccount token (`audience: grafana`) verified by Grafana `[auth.jwt]` and pinned to the `Viewer` role (no static credentials). | `mcpAuthorization` CEL rules using `extauthz.grafana_allowed_tools` to control per-sandbox access and block any mutating tools. |
| **GCP** | Role-scoped GCP Service Account impersonation via Pocket ID WIF (`agent-viewer`, `agent-dev`, etc.), narrowed OAuth `scope` (`cloud-platform.read-only`), and optional STS Credential Access Boundary (CAB) for GCS bucket/prefix restriction. | `mcpAuthorization` CEL rules using `extauthz.gcp_allowed_tools` to restrict operations to `get_*` / `list_*` tools for read-only profiles. |
| **Slack** | User OAuth v2 with Token Rotation (12h rotating access tokens + encrypted `refresh_token` in SQLite; narrowed OAuth scopes per use case). | `mcpAuthorization` CEL rules using `extauthz.slack_allowed_tools` to restrict read-only profiles to search/read tools and deny message posting/mutation tools. |

Example profiles:
- `readonly-investigator`: GitHub target repos read-only + Grafana `agent-viewer` query tools + GCP `agent-viewer` SA read-only MCP tools.
- `dev-coder`: GitHub target repos `contents: write` + `pull_requests: write` (no merge/admin) + GCP `agent-dev` SA (non-prod project); Grafana disabled by default.

#### Admin API Contract (`:9002`)
- `PUT /v1/sandboxes/{sandbox_id}/grants/{provider}` — Register or update a grant (profile, scope, optional encrypted OAuth tokens, TTL).
- `DELETE /v1/sandboxes/{sandbox_id}/grants/{provider}` — Revoke a specific provider grant immediately.
- `DELETE /v1/sandboxes/{sandbox_id}` — Revoke all grants for a sandbox (called on suspend/delete).
- `GET /v1/sandboxes/{sandbox_id}/grants` — Return active providers, modes, scopes, and expiration timestamps (**never returns raw token values**).

#### Future Extension: Per-Sandbox Identity and Metadata
To move from Pod-IP-based correlation toward cryptographic per-sandbox identity in a later phase:
- Issue a **per-sandbox workload identity** (either a sandbox-specific OIDC JWT minted by a cluster/Pocket ID token issuer or a SPIFFE SVID such as `spiffe://vcluster-agent/ns/sandbox/sbx/<sandbox-id>`) carrying structured claims (`sandbox_id`, `owner`, `profile`, `template`).
- Present that identity over mTLS or a dedicated internal header to `agentgateway` and `credential-broker`, and map `assertion.sandbox_id` / `assertion.profile` into GCP WIF `attribute-mapping` (`attribute.sandbox_id`, `attribute.profile`) so GCP IAM Conditions and external OIDC-aware services can authorize individual sandboxes natively.

---

### 3. Direct Pod Access Removal and Owner-Scoped `sandbox-router`

- **Remove `pods/exec`**: Delete `pods/exec` from `Role/sandbox-control` in [components/sandbox-control/rbac.yaml](../components/sandbox-control/rbac.yaml) and add a Rego rule in [tests/policies/agent_sandbox.rego](../tests/policies/agent_sandbox.rego) forbidding `pods/exec` on `sandbox-control`.
- **Owner metadata**: `sandbox-control` stamps `sandbox.nakatanakatana.app/owner` (from Tailscale/OIDC identity) on every created `Sandbox` / `SandboxClaim`.
- **`sandbox-router` enforcement (`v1.0.13`)**:
  - Enable `--authz-mode=scoped-token` on `sandbox-router` in [components/agent-sandbox/kustomization.yaml](../components/agent-sandbox/kustomization.yaml) (and ensure legacy `ROUTER_AUTH_TOKEN` is unset, as `v1.0.13` refuses to start with legacy env vars in incompatible modes).
  - Prefer v2 asymmetric Ed25519 verification keys (binding `namespace`, `name`, `SandboxUID`, method, path, port, and `exp`) over v1 symmetric HMAC (`--authz-scoped-token-secret-file`) so `sandbox-router` holds only the public verification key while `sandbox-control` holds the signing key.
  - Roll out `--authz-mode=scoped-token` in lockstep with `sandbox-control` token minting so active connections are not disrupted.
  - When a user connects via `sandbox-control`, `sandbox-control` verifies `owner` match and issues a short-lived scoped token bound to that specific Sandbox UID and supervisor port before proxying WebSocket/HTTP traffic through `sandbox-router`.
- **Remove shared password**: Retire the cluster-wide `opencode-server-auth` Secret once all access is authenticated and scoped through `sandbox-router`.

---

### 4. Web-Only `pi` TUI Runtime with PTY Supervisor + OSC 7501 / OSC 7577

Instead of running `opencode serve` or exposing an SSH gateway, each Sandbox Pod runs a lightweight **PTY supervisor** (`cmd/pty-supervisor` in `nakatanakatana/mytools`, packaged together with `@earendil-works/pi-coding-agent` in `ghcr.io/nakatanakatana/pi-sandbox`) listening on `:4096` behind `sandbox-router`:

1. **Web-only access & no raw shell exposure**:
   - All user access flows through `Browser -> sandbox-control (Web UI + Owner Check + v2 Scoped Token) -> sandbox-router -> pty-supervisor (:4096)`.
   - The embedded SSH gateway (`sshgw`, port `2222`, `Service/sandbox-control-ssh`) and shared `opencode-server-auth` Secret are retired.
   - `pty-supervisor` spawns only allowlisted `pi` invocations inside a PTY—users cannot drop to an arbitrary shell to plant credentials.
   - `GET /` serves an embedded xterm.js terminal UI (bundled offline in the container image, no external CDN dependency) connected to `GET /ws/pty` with scrollback replay and terminal resize support.
2. **OSC 7501 (Safe Auto-Suspend)**:
   - `pi` (`>= v1.1.0`) natively emits `ESC ] 7501 ; state=...` over the PTY.
   - `pty-supervisor` tracks `working` / `idle` / `done` / `blocked` / `error` and exposes `GET /status` (`state`, `idle_seconds`, `can_suspend`).
   - `state=working` blocks auto-suspend (`can_suspend: false`). When `idle`, `done`, or `blocked` persists beyond the configured idle threshold (default `30m`), `sandbox-control`'s background idle monitor safely suspends the Sandbox while preserving its PVC.
3. **OSC 7577 (Signed Session Resume)**:
   - On PTY startup, `pty-supervisor` injects a per-PTY random `OSC7577_TOKEN` environment variable.
   - `pi` (`>= v1.7.0`) natively emits `ESC ] 7577 ; ... ; mac=<hex>` with its resume command (`pi --session <id>`).
   - `pty-supervisor` verifies the timestamp window (±60s), `SHA-256(payload_body + ":" + OSC7577_TOKEN)` in constant time, and `argv[0] == "pi"`, then persists the verified `argv` in `/home/pi/.local/state/pty-supervisor/resume.json` (on the PVC).
   - On resume, `pty-supervisor` restarts `pi` with the persisted `argv` to restore the session.
4. **Persistent state storage (`pi-persistent`)**:
   - `SandboxTemplate` resources are renamed to `pi-ephemeral` (`SandboxWarmPool/pi-ephemeral-pool`) and `pi-persistent`.
   - `pi-persistent` mounts a single `rook-ceph-block` PVC (`workspace`, `20Gi`) via `subPath` for both `/workspace` (`subPath: workspace`) and `/home/pi` (`subPath: home`) so `~/.pi/agent/sessions/` and `resume.json` survive suspend/resume.
   - `pi` connects to `bifrost` via `~/.pi/agent/models.json` (with `x-bf-lh-sandbox-id` / `x-bf-lh-sandbox-template` headers) and to `agentgateway` via `~/.pi/agent/mcp.json` (`/mcp/github`, `/mcp/grafana`, `/mcp/gcp`, `/mcp/slack`).

---

## Phased Migration Plan

### Phase 1: Access Boundary Hardening (`sandbox-router` + `pods/exec` Removal)
- Add `sandbox.nakatanakatana.app/owner` ownership tracking in `sandbox-control`.
- Configure `sandbox-router` with `--authz-mode=scoped-token` and issue per-sandbox scoped tokens from `sandbox-control`.
- Remove `pods/exec` from `components/sandbox-control/rbac.yaml` and add a matching policy in `tests/policies/agent_sandbox.rego`.
- Verify that cross-user Sandbox access and direct `pods/exec` are rejected.

### Phase 2: `credential-broker` + `agentgateway` Rollout (Replacing `egress-proxy`)
- **`nakatanakatana/mytools` repo**:
  - Implement `credential-broker` (Go, `ghcr.io/nakatanakatana/credential-broker`):
    - Envoy `extAuthz` v3 gRPC server (`:9001`) + Admin HTTP API (`:9002`).
    - SQLite store on `rook-ceph-block` PVC with AES-256-GCM encryption for OAuth refresh tokens.
    - Pod IP Informer for `sandbox` namespace caller resolution and automatic purge on Sandbox deletion.
    - Providers: GitHub (App downscoped Installation Token + user OAuth), Grafana (sandbox authorization metadata for `grafana-mcp-agent`), GCP (Pocket ID WIF + STS + SA impersonation).
  - Update `sandbox-control` to call `credential-broker` Admin API (`:9002`) instead of `egress-proxy-admin` (`:3129`).
- **External / 1Password setup**:
  - Configure Pocket ID OIDC provider in GCP Workload Identity Pool and create least-privilege GCP Service Accounts (`agent-viewer`, `agent-dev`).
  - Provision 1Password items (SQLite KEK, `sandbox-router` Ed25519 keys, and Pocket ID WIF configuration).
- **This repo (`x`)**:
  - Deploy `monitoring/grafana-mcp-agent` (Kubernetes projected SA token + Grafana `[auth.jwt]` Viewer role, ClusterIP only) and replicate `monitoring/grafana-mcp-agent` -> `proxy/grafana-mcp` in `vcluster-agent`.
  - Deploy standalone `agentgateway` (`Deployment` + `ConfigMap`) and `credential-broker` (`Deployment` + `PVC` + `Service` + `NetworkPolicy`) in `proxy`.
  - Update sandbox templates (`gitconfig` `url.insteadOf`, `HTTP_PROXY`/`HTTPS_PROXY` pointing to `agentgateway`, remove CA env vars and `egress-proxy-ca-public`; Downward API + `x-bf-lh-sandbox-id` / `x-bf-lh-sandbox-template` headers are already applied).
  - Remove `components/egress-proxy` and update `tests/policies/agent_sandbox.rego` to enforce `agentgateway` and `credential-broker` hardening and NetworkPolicy isolation.

### Phase 3: Web-Only `pi` TUI Runtime + PTY Supervisor + OSC 7501 / 7577
- Implement `cmd/pty-supervisor` and `internal/ptysupervisor` in `nakatanakatana/mytools` (WebSocket PTY relay + scrollback ring buffer, embedded xterm.js Web terminal, OSC 7501 status tracking + `/status`, OSC 7577 SHA-256 verification + `argv` allowlist + `resume.json` persistence).
- Build and publish `ghcr.io/nakatanakatana/pi-sandbox` (Node.js LTS + `@earendil-works/pi-coding-agent` + `pty-supervisor` + bundled xterm.js static assets).
- Simplify `sandbox-control` to Web-only access (retire `sshgw`, `Service/sandbox-control-ssh`, and `pods/exec`), display OSC 7501 status badges in the dashboard, and enable automatic idle suspend for persistent sandboxes (`IDLE_SUSPEND_AFTER=30m`, suppressed while `state=working`).
- Migrate `components/opencode-sandbox/` to `components/pi-sandbox/` (`pi-ephemeral`, `pi-ephemeral-pool`, `pi-persistent` with `subPath` PVC for `/workspace` and `/home/pi`, `pi-config` with `models.json`/`mcp.json`/`gitconfig`), and retire `opencode-server-auth`.

### Phase 4: Per-Sandbox Workload Identity (Future)
- Introduce per-sandbox OIDC/SPIFFE identity tokens carrying `sandbox_id`, `owner`, and `profile` claims.
- Transition `credential-broker` caller identification from Pod IP lookup to cryptographic token verification and propagate sandbox attributes into GCP WIF `attribute-mapping`.
