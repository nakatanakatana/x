# Agent Sandbox Runtime Architecture

This document describes the current architecture of the AI coding agent (`pi`) runtime environment deployed inside the `vcluster-agent` virtual cluster on the `home` host cluster.

## Overview

The agent runtime is isolated in a vCluster (`vcluster-agent`) hosted in the `agent` namespace of the `home` cluster. Inside `vcluster-agent`, workloads are separated into three namespaces—control (`agent-sandbox-system`), execution (`sandbox`), and proxy (`proxy`)—so that sandbox Pods never hold external LLM API keys, GitHub/Slack/GCP credentials, or direct cluster credentials.

Users access sandboxes exclusively over the Web (Tailscale HTTPS) through `sandbox-control`, which authenticates the Tailscale user, verifies sandbox ownership, mints short-lived `sandbox-router` v2 Ed25519 scoped tokens, and reverse-proxies path-separated browser terminal sessions (`/preview/<sandbox>/<port>/...`).

```mermaid
---
config:
  layout: dagre
---
flowchart TB
  User["User Browser (via Tailscale)"]

  subgraph Host["Host Cluster (home)"]
    direction TB
    ESO["External Secrets Operator<br/>(1password-sdk)"]
    StrataHost["strata (ns: strata)<br/>AMD GPU Local LLM"]
    GrafanaHost["grafana + grafana-mcp-agent (ns: monitoring)<br/>Keyless Projected SA Token (Viewer)"]

    subgraph VC["vcluster-agent (host ns: agent)"]
      direction TB
      subgraph SysNS["ns: agent-sandbox-system"]
        SbxCtl["sandbox-control<br/>Web UI / Preview / Idle Suspend / Web Push (:8080)"]
        Router["sandbox-router (v1.0.14)<br/>scoped-token v2 Ed25519 (:8080)"]
        Ctrl["agent-sandbox controller (v1.0.13)"]
      end

      subgraph SbxNS["ns: sandbox"]
        WarmPool["SandboxWarmPool<br/>(pi-ephemeral-pool, replicas: 1)"]
        SbxPod["Pi Sandbox Pod<br/>(pty-supervisor :4096 + pi TUI)"]
      end

      subgraph ProxyNS["ns: proxy"]
        direction TB
        Broker["credential-broker<br/>extAuthz gRPC :9001 / Admin :9002 / SQLite"]
        Bifrost["bifrost (LLM Gateway)<br/>HTTP :8080"]
        AGW["agentgateway (v1.8.1)<br/>MCP & L7 :3000 / CONNECT :3128"]
        StrataSvc["Service: strata<br/>(replicated from host)"]
        GrafanaSvc["Service: grafana-mcp<br/>(replicated from host)"]
      end
    end
  end

  subgraph Ext["External Services"]
    direction LR
    ExtLLM["OpenCode Inference API<br/>(opencode.ai/inference/go)"]
    ExtGitHub["GitHub<br/>(Git / API / MCP)"]
    ExtSlack["Slack MCP<br/>(mcp.slack.com)"]
    ExtGCP["GCP APIs / WIF"]
    ExtReg["Package Registries<br/>(Go / npm / PyPI / crates.io)"]
    ExtPush["Browser Push Services<br/>(FCM / Autopush / Apple Push)"]
  end

  User -- "Ingress: sandbox-control (HTTPS)<br/>/preview/<sandbox>/4096/" --> SbxCtl
  User -- "Ingress: llm-proxy" --> Bifrost
  ESO -- "fromHost.secrets sync" --> VC
  StrataHost -. "replicateServices" .-> StrataSvc
  GrafanaHost -. "replicateServices" .-> GrafanaSvc

  SbxCtl -- "K8s API (ns: sandbox only)" --> SbxNS
  SbxCtl -- "Admin API (:9002)<br/>Grants / GitHub Device Flow" --> Broker
  SbxCtl -- "v2 scoped-token (:8080)<br/>Preview / Status / Profile" --> Router
  SbxCtl -- "Web Push (VAPID)" --> ExtPush
  Ctrl --> SbxNS
  WarmPool --> SbxPod
  Router -- "TCP 3000-9999" --> SbxPod

  SbxPod -- "HTTP :8080 (direct)" --> Bifrost
  SbxPod -- "MCP & Git L7 (:3000)<br/>TLS CONNECT (:3128)" --> AGW
  AGW -- "Envoy extAuthz v3 (:9001)" --> Broker

  Bifrost -- "OPENCODE_API_KEY" --> ExtLLM
  Bifrost -- "STRATA_API_KEY" --> StrataSvc
  AGW -- "Injected GitHub Auth" --> ExtGitHub
  AGW -- "Injected Slack OAuth" --> ExtSlack
  AGW -- "Injected GCP Token" --> ExtGCP
  AGW -- "Keyless (Viewer)" --> GrafanaSvc
  AGW -- "TLS Passthrough" --> ExtReg

  classDef custom fill:#fef3c7,stroke:#d97706,stroke-width:2px,color:#78350f
  class SbxCtl,Broker,SbxPod custom
```

> Highlighted amber nodes (`sandbox-control`, `credential-broker`, and `pi-sandbox` / `pty-supervisor`) indicate custom-built components maintained in `nakatanakatana/mytools`; all other nodes are upstream or third-party components.

## Components

### 1. `agent-sandbox` Controller and `sandbox-router` (`agent-sandbox-system`)

[components/agent-sandbox/kustomization.yaml](../components/agent-sandbox/kustomization.yaml) installs `kubernetes-sigs/agent-sandbox` controller `v1.0.13` (`sandbox-with-extensions.yaml`) together with `sandbox-router` `v1.0.14`.

- **Scoped-token authorization**: `sandbox-router` runs with `--authz-mode=scoped-token` and `--authz-scoped-token-verification-keys-file=/etc/sandbox-router/verification-keys.json` (mounted from `Secret/sandbox-router-verification-keys`). Every proxied request requires a short-lived Ed25519 v2 token bound to namespace, sandbox name, Sandbox UID, port, HTTP method, and path.
- **vCluster DNS patch**: Because vCluster CoreDNS listens on port `1053`, a JSON patch appends UDP/TCP `1053` to the egress rules of `NetworkPolicy/sandbox-router`.

### 2. `sandbox-control` (`agent-sandbox-system`)

[components/sandbox-control](../components/sandbox-control/kustomization.yaml) runs the Web-only control plane (`ghcr.io/nakatanakatana/sandbox-control:0.18.5`) with a `1Gi` `rook-ceph-block` PVC (`sandbox-control-data`, `strategy: Recreate`).

- **Web-only exposure**:
  - HTTP (container `:8080`): Exposed via Tailscale Ingress `sandbox-control` (`ingress-proxies`). There is no SSH gateway and no `pods/exec` permission (`DISABLE_POD_EXEC=true`).
  - **Path-based preview routing**: `/preview/<sandbox>/<port>/...` proxies directly to `sandbox-router` without cookie redirection, allowing multiple sandbox terminals to run concurrently across browser tabs.
- **Ownership and token minting**:
  - Identifies users via `Tailscale-User-Login`, stamps `sandbox.nakatanakatana.app/owner` on created `Sandbox` / `SandboxClaim` / `VolumeSnapshot` resources, and enforces owner checks on all actions.
  - Loads `/etc/sandbox-control/router-signing.key` from `sandbox-control-secret` to mint v2 Ed25519 scoped tokens for preview traffic, `/status` queries, and `/profile` updates.
- **Credential and MCP Grants UI**:
  - Connects to `credential-broker` (`CREDENTIAL_BROKER_ADMIN_URL=http://credential-broker.proxy.svc.cluster.local:9002`) to grant or revoke per-sandbox access for `grafana`, `github`, `gcp`, and `slack`, and to run GitHub App Device Flow (`GITHUB_APP_CLIENT_ID`).
- **Pi Profile customization**:
  - The sandbox creation form lets users pick an `AGENTS.md` preset (`default`, `infra-ops`, `code-review`), filter skills, and append task-specific `AGENTS.md` instructions.
  - Persistent sandboxes receive these via `podTemplate` annotations (Downward API `/etc/pi-runtime/`); ephemeral WarmPool sandboxes receive them via `POST /profile` through `sandbox-router` right after Claim adoption.
- **Automatic idle suspend**:
  - `IDLE_SUSPEND_ENABLED=true` (`IDLE_SUSPEND_INTERVAL=1m`) polls `GET /status` on ready persistent sandboxes and automatically suspends sandboxes whose `can_suspend` is `true` (never while OSC 7501 reports `working`).
- **Web Push notifications**:
  - Uses the shared `mytools/internal/webpush` client with auto-generated VAPID keys and per-owner subscriptions persisted in `PUSH_DATA_DIR=/var/lib/sandbox-control`.
  - Serves `/sw.js`, `/manifest.json`, and `/_control/api/push/*`, and polls active sandboxes every 10s (`PUSH_POLL_INTERVAL=10s`) to notify owners when an agent transitions from `working` to `done`, `idle`, `blocked`, or `error` with a direct link to `/preview/<sandbox>/4096/`.
- **Scoped RBAC**: `ServiceAccount/sandbox-control` has only a namespace-scoped `RoleBinding` in `sandbox` (no `ClusterRoleBinding`, no `pods/exec`, no `secrets`, no `configmaps`):
  - `extensions.agents.x-k8s.io`: `sandboxclaims` (`get`, `list`, `watch`, `create`, `delete`), `sandboxtemplates` and `sandboxwarmpools` (`get`, `list`, `watch`)
  - `agents.x-k8s.io`: `sandboxes` (`get`, `list`, `watch`, `create`, `patch`, `delete`)
  - `snapshot.storage.k8s.io`: `volumesnapshots` (`get`, `list`, `watch`, `create`, `delete`)
  - Core API: `pods` and `pods/log` (`get`, `list`, `watch`)

### 3. Pi Sandboxes (`sandbox`)

[components/pi-sandbox](../components/pi-sandbox/kustomization.yaml) defines two `SandboxTemplate` resources and one `SandboxWarmPool`:

| Property | `pi-ephemeral` | `pi-persistent` |
| --- | --- | --- |
| Image | `ghcr.io/nakatanakatana/pi-sandbox:0.18.5` (sha256 digest pinned; Node.js 26 + `pi-coding-agent` + `pty-supervisor` + `fd` + `rg` + offline `@xterm/xterm` v6) | Same |
| Entrypoint | `/usr/local/bin/pty-supervisor -- pi` (`:4096`) | Same |
| `/workspace` & `/home/pi` | `emptyDir` (`10Gi` / `2Gi`) | Single `20Gi` `rook-ceph-block` PVC (`workspace`) mounted via `subPath: workspace` (`/workspace`) and `subPath: home` (`/home/pi`) |
| Probes | HTTP `GET /readyz` & `GET /healthz` on `:4096` | Same |
| Resources | requests: `500m` CPU / `1Gi` memory; limits: `4` CPU / `8Gi` memory | Same |
| WarmPool | `pi-ephemeral-pool` (`replicas: 1`, `readinessGracePeriodSeconds: 120`) | None |
| Network policy management | `networkPolicyManagement: Unmanaged` (managed explicitly in namespace) | Same |

Both templates require node affinity `network != slow` and set `PTY_SUPERVISOR_IDLE_THRESHOLD=5m`.

- **`pty-supervisor`**:
  - Supervises `pi` inside a PTY with a 64KiB scrollback ring buffer and serves an embedded offline xterm.js v6 + FitAddon web terminal (`GET /`, `GET /ws/pty`, `GET /status`, `GET/POST /profile`, `GET /static/`) with `Ctrl+Shift+C`/`Ctrl+Shift+V`/`Cmd+C`, write-only OSC 52 clipboard support, and OSC 7501 tab title badges.
  - Parses **OSC 7501** (`working`/`idle`/`done`/`blocked`/`error`) to compute `can_suspend` and **OSC 7577** (validated with `SHA-256(body + ":" + OSC7577_TOKEN)`, ±60s window, and `argv[0]` allowlist `pi`) to persist session resume state atomically in `~/.local/state/pty-supervisor/resume.json`.
  - Syncs `/etc/pi/{models,mcp,settings}.json` (expanding `$SANDBOX_ID` and `$SANDBOX_TEMPLATE` in `models.json`) and composes `~/.pi/agent/AGENTS.md` and `~/.pi/agent/skills/` from the ConfigMap base, selected preset, and optional extra instructions.
- **Configuration ([components/pi-sandbox/pi-configmap.yaml](../components/pi-sandbox/pi-configmap.yaml) & [components/llm-models/models.json](../components/llm-models/models.json))**:
  - `models.json`: Shared single source of truth (`components/llm-models`) mounted into both `pi-sandbox` (`namespace: sandbox`, projected into `/etc/pi/models.json`) and `pi-durable-runner` (`namespace: agent-sandbox-system`, `/etc/pi-models/models.json`). Routes LLM requests through `http://agentgateway.proxy.svc.cluster.local:3000/llm/v1` with `compat: { supportsDeveloperRole: false, supportsStore: false }`. Default model: `bifrost/deepseek-v4.1-flash` (with `glm-5.3-flash`, `hy4-flash-free`, `deepseek-v4.1-flash-free`, and local `strata/nemochonk-ultra`). `x-opencode-session` and `x-bf-lh-sandbox-id` are injected authoritatively at the proxy layer by `credential-broker`.
  - `mcp.json`: Configures Streamable HTTP MCP endpoints on `http://agentgateway.proxy.svc.cluster.local:3000/mcp/{github,grafana,gcp,slack}`.
  - `gitconfig`: Rewrites `https://github.com/` to `http://agentgateway.proxy.svc.cluster.local:3000/github/` via `GIT_CONFIG_GLOBAL=/etc/pi/gitconfig` so Git works without TLS MITM.
  - `AGENTS.md`, `preset-*.md`, and `skill-*.md`: Base agent guidelines, role presets (`infra-ops`, `code-review`), and skill catalog (`k8s-debug`, `git-review`).
  - Outbound package registry traffic uses `HTTP_PROXY` / `HTTPS_PROXY=http://agentgateway.proxy.svc.cluster.local:3128` with `NO_PROXY=localhost,127.0.0.1,.svc,.cluster.local`.

### 4. `agentgateway` (`proxy`)

[components/agentgateway](../components/agentgateway/kustomization.yaml) runs standalone `agentgateway` (`v1.8.1`) with two listeners and no TLS MITM:

- **L7 MCP, LLM & Git/API Gateway (`:3000`)**:
  - Enforces Envoy `extAuthz` v3 against `credential-broker.proxy.svc.cluster.local:9001` with `failureMode: deny`.
  - Routes `/mcp/github` (`https://api.githubcopilot.com/mcp/`), `/mcp/grafana` (`http://grafana-mcp.proxy.svc.cluster.local/`), `/mcp/gcp`, `/mcp/slack` (`https://mcp.slack.com/mcp`), `/github/*` (`https://github.com`), `/github-api/*` (`https://api.github.com`), and `/llm/*` (`http://bifrost.proxy.svc.cluster.local:8080/`, with `x-opencode-session` and `x-bf-lh-sandbox-id` injected by `credential-broker`).
- **TLS Passthrough `CONNECT` Proxy (`:3128`)**:
  - Permits `CONNECT :443` only to allowlisted package registries (`proxy.golang.org`, `sum.golang.org`, `storage.googleapis.com`, `registry.npmjs.org`, `pypi.org`, `files.pythonhosted.org`, `crates.io`, `static.crates.io`, `index.crates.io`).

### 5. `credential-broker` (`proxy`)

[components/credential-broker](../components/credential-broker/kustomization.yaml) runs the custom credential broker (`ghcr.io/nakatanakatana/credential-broker:0.18.2`) backed by a `1Gi` `rook-ceph-block` PVC (`credential-broker-data`, SQLite with AES-256-GCM encryption via `KEK`).

- **Caller identification**: Maps source Pod IP → `Sandbox` identity via a read-only Pod informer in namespace `sandbox`, and automatically revokes grants when a sandbox Pod is deleted.
- **Envoy `extAuthz` v3 gRPC (`:9001`)**: Fail-closed authorization per `(sandbox_id, provider)`. Injects short-lived provider credentials only when a non-expired grant exists:
  - **GitHub**: Per-sandbox GitHub App Installation Token or user OAuth / Device Flow token.
  - **Slack**: Rotating Slack OAuth v2 token refreshed on demand via `SLACK_CLIENT_ID` / `SLACK_CLIENT_SECRET`.
  - **Grafana**: Grant/profile authorization for the keyless read-only `grafana-mcp-agent`.
  - **Kubernetes (`k8s`)**: Grant authorization for `k8s-ops-mcp` with per-tool allowlists (`allowed_tools`) and namespace scoping (`x-k8s-allowed-namespaces`).
  - **GCP**: Workload Identity Federation (OIDC JWT → STS → downscoped GCP access token).
  - **Runner Auth (`pi-durable-runner`)**: In addition to pod-IP sandbox resolution, `extAuthz` accepts requests from the trusted `pi-durable-runner` carrying a constant-time verified `X-Runner-Token` and `X-Runner-Sandbox-ID` (both stripped before forwarding upstream), enforcing the exact same per-Run grants and Mode B TTL escalations.
- **Admin API (`:9002`)**: Reachable only from `agent-sandbox-system` (`sandbox-control`) for `GET/PUT/DELETE /v1/sandboxes/{sandbox_id}/grants/{provider}` and sandbox cleanup.

### 6. `bifrost` (`proxy`), `strata` (host `strata`), `grafana-mcp-agent` (host `monitoring`), and `k8s-ops-mcp` (host `agent`)

- **`bifrost`** ([components/bifrost](../components/bifrost/kustomization.yaml)): Central LLM gateway in `proxy` (`:8080`, Tailscale Ingress `llm-proxy`). Inference auth is disabled for internal sandboxes while admin UI requires `BIFROST_ADMIN_USERNAME` / `BIFROST_ADMIN_PASSWORD`. Forwards `x-opencode-session` to `openai` (`https://opencode.ai/inference/go` with `OPENCODE_API_KEY`) and routes local models to `strata` (`http://strata.proxy.svc.cluster.local:8000` with `STRATA_API_KEY`).
- **`strata`** ([components/strata/deployment.yaml](../components/strata/deployment.yaml)): Runs on the host cluster in `strata` with one AMD GPU serving `NemoChonk-Nano-95B-A7B` (`nemochonk-ultra`), replicated into `vcluster-agent` as `proxy/strata`.
- **`grafana-mcp-agent`** (host `monitoring`): Dedicated read-only Grafana MCP instance authenticated to Grafana via a Kubernetes Projected ServiceAccount Token (`audience: grafana`, verified by Grafana `[auth.jwt]` as `Viewer` — no static API key), replicated into `vcluster-agent` as `proxy/grafana-mcp`.
- **`k8s-ops-mcp`** ([components/k8s-ops-mcp/](../components/k8s-ops-mcp/kustomization.yaml)): Runs on the host cluster in `agent` with least-privilege RBAC (no `secrets` access), replicated into `vcluster-agent` as `proxy/k8s-ops-mcp` and fronted by `agentgateway` (`/mcp/k8s`). Provides tiered Kubernetes/Flux/ESO/cert-manager/Ceph operations (Tier 0 read-only, Tier 1 safe remediation, Tier 2 approval-gated mutations).

### 7. `pi-durable-runner` (`agent-sandbox-system`)

- **`pi-durable-runner`** ([components/pi-durable-runner/](../components/pi-durable-runner/kustomization.yaml)): Always-on TypeScript durable agent worker built on `@earendil-works/pi-durable` with SQLite WAL storage (`/var/lib/pi-durable/sessions.db`, continuously replicated to S3 via `litestream-controller`).
- Decouples durable conversation/execution state from transient Sandbox Pods:
  - LLM calls go through `bifrost`; MCP calls (`/mcp/k8s`, `/mcp/grafana`, `/mcp/github`, `/mcp/approval`) go through `agentgateway` + `credential-broker` using the Run's grants.
  - Approval waits (`waiting_approval`), operator steering (`whenBusy: 'steer'`), and live event timelines survive worker restarts and multi-day waits with zero sandbox CPU/memory consumption.
  - When code edits, builds, or tests are required, `pi-durable-runner` lazily acquires a `pi-ephemeral` sandbox via `sandbox-control` and delegates `bash`/`read`/`write`/`edit` calls over HTTP via `sandbox-router` to `pty-supervisor` (`POST /exec`, `/fs/read`, `/fs/write`), preserving all `sandbox` OPA invariants (no `pods/exec`, no SA token, default-deny egress).

## Network Isolation and Security

### NetworkPolicies

`vcluster-agent` syncs NetworkPolicies to the host cluster (`sync.toHost.networkPolicies: true`):

| Target | Policy | Direction | Allowed Traffic |
| --- | --- | --- | --- |
| All Pods in `sandbox` | `sandbox-default-deny` | Ingress / Egress | None (default-deny baseline) |
| `sandbox` (`app.kubernetes.io/name: pi-sandbox`) | `sandbox-allow-router-ingress` | Ingress | TCP `3000–9999` from namespace `agent-sandbox-system` |
| `sandbox` (`app.kubernetes.io/name: pi-sandbox`) | `sandbox-allow-dns-and-proxy-egress` | Egress | DNS (`kube-dns` / `vcluster-kube-dns`, UDP/TCP `53` & `1053`), `proxy/bifrost` (TCP `8080`), `proxy/agentgateway` (TCP `3000` & `3128`) |
| `proxy` (`app: agentgateway`) | `agentgateway-ingress` | Ingress | TCP `3000` & `3128` from namespace `sandbox` |
| `proxy` (`app: credential-broker`) | `credential-broker-ingress` | Ingress | TCP `9001` from `proxy/agentgateway`; TCP `9002` from namespace `agent-sandbox-system` |

Sandbox Pods cannot reach the internet directly, cannot access `credential-broker` directly, and cannot be accessed directly without a valid `sandbox-router` v2 scoped token.

### Pod Security and Hardening

The `sandbox` namespace enforces Pod Security Standards `baseline` and warns on `restricted`:

| Workload | `automountServiceAccountToken` | User | Seccomp | Privilege Escalation / Capabilities | Root Filesystem |
| --- | --- | --- | --- | --- | --- |
| `pi-ephemeral` / `pi-persistent` | `false` | `runAsNonRoot: true` (`1000:1000`) | `RuntimeDefault` | `allowPrivilegeEscalation: false`, `drop: [ALL]` | Writable (`/workspace`, `/home/pi` mounted) |
| `agentgateway` | `false` | `runAsNonRoot: true` (`1000:1000`) | `RuntimeDefault` | `allowPrivilegeEscalation: false`, `drop: [ALL]` | `readOnlyRootFilesystem: true` |
| `credential-broker` | `true` (`credential-broker` SA) | `runAsNonRoot: true` (`1000:1000`) | `RuntimeDefault` | `allowPrivilegeEscalation: false`, `drop: [ALL]` | `readOnlyRootFilesystem: true` (PVC at `/var/lib/credential-broker`) |
| `sandbox-control` | `true` (`sandbox-control` SA) | `runAsNonRoot: true` (`1000:1000`) | `RuntimeDefault` | `allowPrivilegeEscalation: false`, `drop: [ALL]` | `readOnlyRootFilesystem: true` (PVC at `/var/lib/sandbox-control`) |

## Secret Management

External credentials (GitHub App, Slack OAuth, Bifrost API keys, S3 storage credentials) are stored in 1Password (`ClusterSecretStore/1password-sdk`) and synced into the host `agent` namespace by External Secrets Operator. Cluster-internal secrets are generated idempotently at deploy time by Bootstrap Jobs (`components/agent-bootstrap-secrets` on the host cluster and `components/vcluster-agent-bootstrap-secrets` inside `vcluster-agent`) with zero 1Password dependency. Zero Secrets are synced into the `sandbox` namespace:

| Secret | Source | Consumer | Keys |
| --- | --- | --- | --- |
| `bifrost-secret` | ExternalSecret (`agent` → `proxy`) | `bifrost` | `OPENCODE_API_KEY`, `BIFROST_ADMIN_USERNAME`, `BIFROST_ADMIN_PASSWORD` |
| `bifrost-strata-api-key` / `strata-api-key-auto` | Host Bootstrap Job (`agent-bootstrap-secrets`) | `bifrost` / `strata` | `STRATA_API_KEY` / `API_KEY` |
| `sandbox-control-alertmanager-webhook` / `mimir-alertmanager-sandbox-webhook-auto` | Host Bootstrap Job (`agent-bootstrap-secrets`) | `sandbox-control` / `mimir-alertmanager` | `ALERTMANAGER_HOOK_ID`, `ALERTMANAGER_HOOK_TOKEN` |
| `credential-broker-secret` | ExternalSecret (`agent` → `proxy`) | `credential-broker` | `GITHUB_APP_ID`, `GITHUB_APP_INSTALLATION_ID`, `GITHUB_APP_PRIVATE_KEY`, `SLACK_CLIENT_ID`, `SLACK_CLIENT_SECRET` |
| `credential-broker-kek` | vCluster Bootstrap Job (`vcluster-agent-bootstrap-secrets`) | `credential-broker` | `KEK` |
| `pi-durable-runner-token` | vCluster Bootstrap Job (`vcluster-agent-bootstrap-secrets`) | `pi-durable-runner` / `credential-broker` | `RUNNER_AUTH_TOKEN` |
| `sandbox-control-secret` | ExternalSecret (`agent` → `agent-sandbox-system`) | `sandbox-control` | `GITHUB_APP_CLIENT_ID`, `SLACK_CLIENT_ID`, `SLACK_CLIENT_SECRET` |
| `sandbox-control-storage` / `pi-durable-runner-storage` | ExternalSecret (`agent`) | `litestream` sidecars | `access_key`, `access_secret` |
| `sandbox-router-signing-key` / `sandbox-router-verification-keys-auto` | vCluster Bootstrap Job (`vcluster-agent-bootstrap-secrets`) | `sandbox-control` / `sandbox-router` | `ROUTER_SCOPED_TOKEN_PRIVATE_KEY` / `verification-keys.json` (Ed25519 keypair) |

## Storage, Backups, and Snapshots

- **`pi-persistent`**: Provisions a single `20Gi` `ReadWriteOnce` PVC (`rook-ceph-block`) mounted at `/workspace` (`subPath: workspace`) and `/home/pi` (`subPath: home`) so workspace files, `pi` sessions, and OSC 7577 resume state survive suspend/resume and checkpoint forks.
- **Control, broker, and durable runner state**:
  - `credential-broker-data` (`1Gi`, `proxy`) persists encrypted grants/OAuth tokens.
  - `sandbox-control-data` (`1Gi`, `agent-sandbox-system`) persists VAPID keys, Web Push subscriptions, and `automation.db` (SQLite WAL), continuously backed up to S3 via host `litestream-controller` (`Litestream/agent/sandbox-control-db`).
  - `pi-durable-runner-data` (`2Gi`, `agent-sandbox-system`) persists durable agent sessions (`sessions.db`, SQLite WAL), continuously backed up to S3 via host `litestream-controller` (`Litestream/agent/pi-durable-runner-db`).
- **VolumeSnapshots**: [clusters/home/resources/ceph-snapshot-class.yaml](../clusters/home/resources/ceph-snapshot-class.yaml) defines `VolumeSnapshotClass/rook-ceph-rbd-snapshot` (`deletionPolicy: Delete`), mirrored into `vcluster-agent` so `sandbox-control` can create, fork, and delete workspace checkpoints.

## Policy Testing

Security and configuration invariants are verified automatically by [tests/policies/agent_sandbox.rego](../tests/policies/agent_sandbox.rego) and [tests/agent_sandbox_policy_test.go](../tests/agent_sandbox_policy_test.go) against the rendered `clusters/vcluster-agent` manifests:

- `SandboxTemplate`: requires `automountServiceAccountToken: false`, `runAsNonRoot: true`, `seccompProfile.type: RuntimeDefault`, `allowPrivilegeEscalation: false`, `capabilities.drop: [ALL]`, sha256 digest-pinned images (no `latest`), and `valueFrom.secretKeyRef` for credential environment variables.
- `sandbox` network isolation: requires `NetworkPolicy/sandbox-default-deny` with both `Ingress` and `Egress` policy types.
- `SandboxWarmPool`: requires `spec.sandboxTemplateRef.name` to reference an existing `SandboxTemplate` in the same namespace.
- `sandbox-control` RBAC: forbids `ClusterRoleBinding`, restricts `RoleBinding` to namespace `sandbox`, and forbids `pods/exec`, `secrets`, `configmaps`, or wildcard `apiGroups` / `resources` / `verbs`.
- `pi-persistent`: requires a `workspace` `volumeClaimTemplate` using `storageClassName: rook-ceph-block` and `ReadWriteOnce`.

Run the policy test suite with:

```sh
go test ./tests -run TestAgentSandboxPolicies
```

## Related Files

| Path | Description |
| --- | --- |
| [clusters/home/_system/namespaces/agent.yaml](../clusters/home/_system/namespaces/agent.yaml) | Host `agent` namespace |
| [clusters/home/configs/external-secrets/agent-sandbox.yaml](../clusters/home/configs/external-secrets/agent-sandbox.yaml) | ExternalSecrets for `credential-broker`, `sandbox-router`, and `sandbox-control` |
| [clusters/home/configs/external-secrets/bifrost.yaml](../clusters/home/configs/external-secrets/bifrost.yaml) | ExternalSecret for `bifrost` |
| [clusters/home/resources/vcluster-agent.yaml](../clusters/home/resources/vcluster-agent.yaml) | Flux Kustomization and Helm values override for `vcluster-agent` |
| [clusters/home/resources/vcluster-agent-sandbox-controller-sync.yaml](../clusters/home/resources/vcluster-agent-sandbox-controller-sync.yaml) | Flux Kustomization syncing `agent-sandbox` controller and `sandbox-router` |
| [clusters/home/resources/vcluster-agent-sync.yaml](../clusters/home/resources/vcluster-agent-sync.yaml) | Flux Kustomization syncing `clusters/vcluster-agent` |
| [clusters/home/resources/ceph-snapshot-class.yaml](../clusters/home/resources/ceph-snapshot-class.yaml) | Rook-Ceph RBD `VolumeSnapshotClass` |
| [clusters/vcluster-agent/kustomization.yaml](../clusters/vcluster-agent/kustomization.yaml) | Root Kustomization inside `vcluster-agent` |
| [clusters/vcluster-agent/ingress.yaml](../clusters/vcluster-agent/ingress.yaml) | Tailscale Ingress (`llm-proxy`) for `bifrost` |
| [components/agent-sandbox/kustomization.yaml](../components/agent-sandbox/kustomization.yaml) | `kubernetes-sigs/agent-sandbox` controller and `sandbox-router` |
| [components/pi-sandbox/](../components/pi-sandbox/kustomization.yaml) | `SandboxTemplate` (`pi-ephemeral` / `pi-persistent`), `SandboxWarmPool`, `pi-config`, NetworkPolicies |
| [components/sandbox-control/](../components/sandbox-control/kustomization.yaml) | `sandbox-control` Deployment, PVC, Service, Ingress, RBAC, Trigger Rules ConfigMap |
| [components/pi-durable-runner/](../components/pi-durable-runner/kustomization.yaml) | `pi-durable-runner` Deployment, PVC, Service (Litestream-backed durable agent worker) |
| [components/k8s-ops-mcp/](../components/k8s-ops-mcp/kustomization.yaml) | Host-side tiered Kubernetes/Flux/ESO/cert-manager/Ceph MCP server |
| [components/agent-bootstrap-secrets/](../components/agent-bootstrap-secrets/kustomization.yaml) | Host Bootstrap Job auto-generating Alertmanager webhook & Strata API key Secrets |
| [components/vcluster-agent-bootstrap-secrets/](../components/vcluster-agent-bootstrap-secrets/kustomization.yaml) | vCluster Bootstrap Job auto-generating Router Ed25519 keys, Broker KEK, and Runner auth token |
| [components/agentgateway/](../components/agentgateway/kustomization.yaml) | `agentgateway` Deployment, ConfigMap, Service, NetworkPolicy |
| [components/credential-broker/](../components/credential-broker/kustomization.yaml) | `credential-broker` Deployment, PVC, Service, RBAC, NetworkPolicy |
| [components/bifrost/](../components/bifrost/kustomization.yaml) | `bifrost` LLM gateway Deployment, Service, and configuration |
| [components/strata/](../components/strata/deployment.yaml) | Host-side local LLM inference server `strata` |
| [tests/policies/agent_sandbox.rego](../tests/policies/agent_sandbox.rego) | OPA/Rego policies for the agent runtime |
| [tests/agent_sandbox_policy_test.go](../tests/agent_sandbox_policy_test.go) | Go test suite for the agent sandbox policies |
