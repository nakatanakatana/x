# Agent Sandbox Runtime Architecture

This document describes the current architecture of the AI coding agent (OpenCode) runtime environment deployed inside the `vcluster-agent` virtual cluster on the `home` host cluster. For the planned redesign (`agentgateway`, `credential-broker`, owner-scoped `sandbox-router`, and TUI/OSC 7501 & 7577 runtime), see [agent-sandbox-redesign-plan.md](agent-sandbox-redesign-plan.md).

## Overview

The agent runtime is isolated in a vCluster (`vcluster-agent`) hosted in the `agent` namespace of the `home` cluster. Inside `vcluster-agent`, workloads are separated into three namespaces—control (`agent-sandbox-system`), proxy (`proxy`), and execution (`sandbox`)—so that sandbox Pods never hold external LLM API keys or GitHub credentials.

```mermaid
---
config:
  layout: dagre
---
flowchart TB
  User["User (via Tailscale)"]

  subgraph Host["Host Cluster (home)"]
    ESO["External Secrets Operator<br/>(1password-sdk)"]
    StrataHost["strata (ns: strata)<br/>AMD GPU Local LLM"]

    subgraph VC["vcluster-agent (host ns: agent)"]
      subgraph SysNS["ns: agent-sandbox-system"]
        Ctrl["agent-sandbox controller<br/>& sandbox-router"]
        SbxCtl["sandbox-control<br/>HTTP :8080 / SSH :2222"]
      end

      subgraph ProxyNS["ns: proxy"]
        Bifrost["bifrost (LLM Gateway)<br/>HTTP :8080"]
        Egress["egress-proxy (mitmproxy + custom addon)<br/>Proxy :3128 / Admin :3129"]
        StrataSvc["Service: strata<br/>(replicated from host)"]
      end

      subgraph SbxNS["ns: sandbox"]
        WarmPool["SandboxWarmPool<br/>(opencode-ephemeral-pool, replicas: 1)"]
        SbxPod["OpenCode Sandbox Pod<br/>(opencode serve :4096)"]
      end
    end
  end

  ExtLLM["OpenCode Inference API<br/>(opencode.ai/inference/go)"]
  ExtAllow["Allowed Hosts<br/>(GitHub / Go / npm / PyPI / crates.io)"]

  User -- "Ingress: sandbox-control<br/>LB: sandbox-ctl:22" --> SbxCtl
  User -- "Ingress: llm-proxy" --> Bifrost
  ESO -- "fromHost.secrets sync" --> VC
  StrataHost -. "replicateServices" .-> StrataSvc

  SbxCtl -- "K8s API (ns: sandbox only)" --> SbxNS
  SbxCtl -- "PUT/DELETE user-token (:3129)" --> Egress
  Ctrl -- "TCP 3000-9999" --> SbxPod
  WarmPool --> SbxPod

  SbxPod -- "HTTP :8080" --> Bifrost
  SbxPod -- "HTTP/HTTPS Proxy :3128" --> Egress
  Bifrost -- "OPENCODE_API_KEY" --> ExtLLM
  Bifrost -- "STRATA_API_KEY" --> StrataSvc
  Egress -- "Allowlist + GitHub auth injection" --> ExtAllow

  classDef custom fill:#fef3c7,stroke:#d97706,stroke-width:2px,color:#78350f
  class SbxCtl,Egress custom
```

> Highlighted amber nodes (`sandbox-control` and `egress-proxy`) indicate custom-built components; all other nodes are upstream or third-party components.

## Components

### 1. agent-sandbox Controller and Router (`agent-sandbox-system`)

[components/agent-sandbox/kustomization.yaml](../components/agent-sandbox/kustomization.yaml) installs `kubernetes-sigs/agent-sandbox` `v1.0.13` (`sandbox-with-extensions.yaml`) together with `sandbox-router`.

Because vCluster CoreDNS listens on port `1053`, a JSON patch appends UDP/TCP `1053` to the egress rules of the upstream `NetworkPolicy/sandbox-router`.

### 2. sandbox-control (`agent-sandbox-system`)

[components/sandbox-control](../components/sandbox-control/kustomization.yaml) runs the control plane (`ghcr.io/nakatanakatana/sandbox-control:0.17.0`) for managing sandboxes, snapshots, and `egress-proxy` GitHub user tokens.

- **Exposure**:
  - HTTP (container `:8080`): Exposed via Tailscale Ingress `sandbox-control` (`ingress-proxies`).
  - SSH (container `:2222`): Exposed via Tailscale LoadBalancer `sandbox-control-ssh` (`tailscale.com/hostname: sandbox-ctl`, port `22`). Allowed SSH identities are restricted by `SSH_GITHUB_USERS=nakatanakatana`.
- **egress-proxy integration**: Configured with `EGRESS_PROXY_ADMIN_URL=http://egress-proxy-admin.proxy.svc.cluster.local:3129` and `GITHUB_APP_CLIENT_ID` from `sandbox-control-secret` to register or clear GitHub user OAuth tokens.
- **Scoped RBAC**: `ServiceAccount/sandbox-control` has only a namespace-scoped `RoleBinding` in the `sandbox` namespace (no `ClusterRoleBinding`). Granted permissions are limited to:
  - `extensions.agents.x-k8s.io`: `sandboxclaims` (`get`, `list`, `watch`, `create`, `delete`), `sandboxtemplates` and `sandboxwarmpools` (`get`, `list`, `watch`)
  - `agents.x-k8s.io`: `sandboxes` (`get`, `list`, `watch`, `create`, `patch`, `delete`)
  - `snapshot.storage.k8s.io`: `volumesnapshots` (`get`, `list`, `watch`, `create`, `delete`)
  - Core API: `pods` and `pods/log` (`get`, `list`, `watch`), `pods/exec` (`create`)

### 3. OpenCode Sandboxes (`sandbox`)

[components/opencode-sandbox](../components/opencode-sandbox/kustomization.yaml) defines two `SandboxTemplate` resources and one `SandboxWarmPool`:

| Property | `opencode-ephemeral` | `opencode-persistent` |
| --- | --- | --- |
| Image | `ghcr.io/anomalyco/opencode:2.5.0` (sha256 digest pinned) | Same |
| Command | `opencode serve --hostname 0.0.0.0 --port 4096` | Same |
| `/workspace` storage | `emptyDir` (`10Gi` limit) | `volumeClaimTemplates` (`rook-ceph-block`, `ReadWriteOnce`, `20Gi`) |
| `/home/opencode` | `emptyDir` (`2Gi` limit) | Same |
| Resources | requests: `500m` CPU / `1Gi` memory; limits: `4` CPU / `8Gi` memory | Same |
| WarmPool | `opencode-ephemeral-pool` (`replicas: 1`, `readinessGracePeriodSeconds: 120`) | None |
| Network policy management | `networkPolicyManagement: Unmanaged` (managed explicitly in namespace) | Same |

Both templates require node affinity `network != slow`.

[components/opencode-sandbox/opencode-configmap.yaml](../components/opencode-sandbox/opencode-configmap.yaml) is mounted read-only at `/etc/opencode/opencode.json`. It restricts `enabled_providers` to `bifrost`, pointing `baseURL` to `http://bifrost.proxy.svc.cluster.local:8080/v1` with a placeholder key (`unused-proxied-by-bifrost`). Each Pod populates `SANDBOX_ID` (`metadata.name`) and `SANDBOX_TEMPLATE` (`metadata.labels['sandbox.nakatanakatana.app/template']`) via the Downward API, and `opencode.json` sends them as `x-bf-lh-sandbox-id` and `x-bf-lh-sandbox-template` headers so `bifrost` records per-sandbox usage in log metadata. The default model is `bifrost/deepseek-v4.1-flash`, with `glm-5.3-flash`, `hy4-flash-free`, `deepseek-v4.1-flash-free`, and local `strata/qwen4-35b-a3b-gsq-rco-iq3_xxs` also configured.

For outbound HTTP/HTTPS access, sandboxes set `HTTP_PROXY` and `HTTPS_PROXY` to `http://egress-proxy.proxy.svc.cluster.local:3128` and `NO_PROXY` to `localhost,127.0.0.1,.svc,.cluster.local`. The proxy's public CA certificate (`/etc/egress-proxy-ca/ca.crt`) is wired into `SSL_CERT_FILE`, `NODE_EXTRA_CA_CERTS`, `GIT_SSL_CAINFO`, `REQUESTS_CA_BUNDLE`, and `CURL_CA_BUNDLE`.

### 4. LLM Gateway `bifrost` and Local Inference `strata` (`proxy` / host `strata`)

[components/bifrost](../components/bifrost/kustomization.yaml) (`ghcr.io/maximhq/bifrost:v2.9.0`) runs in the `proxy` namespace as the central LLM gateway.

- **Authentication**: Inference authentication is disabled (`enforce_auth_on_inference: false`, `disable_auth_on_inference: true`) so sandboxes can call the gateway without credentials. Administrative access requires `BIFROST_ADMIN_USERNAME` and `BIFROST_ADMIN_PASSWORD`, and is exposed over Tailscale via Ingress `llm-proxy` ([clusters/vcluster-agent/ingress.yaml](../clusters/vcluster-agent/ingress.yaml)).
- **Header allowlist**: Only `x-opencode-session` is forwarded.
- **Upstream providers** ([components/bifrost/config.json](../components/bifrost/config.json)):
  - `openai`: `https://opencode.ai/inference/go` (authenticated with `OPENCODE_API_KEY`)
  - `strata`: `http://strata.proxy.svc.cluster.local:8000` (authenticated with `STRATA_API_KEY`, 300s timeout, model `qwen4-35b-a3b-gsq-rco-iq3_xxs`)

The `strata` Deployment itself runs on the host cluster in the `strata` namespace ([components/strata/deployment.yaml](../components/strata/deployment.yaml)). It allocates one AMD GPU (`amd.com/gpu: 1`, ROCm `gfx120x` image) to serve `qwen4-35b-a3b` (`GSQ-RCO-IQ3_XXS`, `128k` context, parallelism `2`). vCluster's `replicateServices` exposes host `strata/strata` as `proxy/strata` inside `vcluster-agent`.

### 5. Outbound Proxy `egress-proxy` (`proxy`)

[components/egress-proxy](../components/egress-proxy/kustomization.yaml) runs `mitmproxy` (`mitmdump` `12.3.1`) with a custom Python addon (`addon.py` in [components/egress-proxy/configmap.yaml](../components/egress-proxy/configmap.yaml)).

- **CA initialization**: The `prepare-ca` initContainer reads `PROXY_CA_KEY` and `PROXY_CA_CERT` from `egress-proxy-secret` and writes `mitmproxy-ca.pem`, `mitmproxy-ca-cert.pem`, and DH parameters to an in-memory `emptyDir` (`/mitmproxy-ca`, `medium: Memory`, `1Mi` limit).
- **Host allowlist (`ALLOWED_HOSTS`)**: Only the following hosts are permitted:
  - GitHub: `github.com`, `api.github.com`, `objects.githubusercontent.com`, `raw.githubusercontent.com`
  - Go: `proxy.golang.org`, `sum.golang.org`, `storage.googleapis.com`
  - npm: `registry.npmjs.org`
  - Python: `pypi.org`, `files.pythonhosted.org`
  - Rust: `crates.io`, `static.crates.io`, `index.crates.io`
- **Fail-closed enforcement**: `CONNECT` is restricted to port `443`. Disallowed hosts and `Host` header mismatches return `403`, and unexpected exceptions return `500`.
- **Transparent GitHub authentication injection**: For `https://github.com:443`, the addon injects `Authorization: Basic <base64("x-access-token:<token>")>`. For `https://api.github.com:443`, it injects `Authorization: Bearer <token>`. Tokens are resolved in priority order:
  1. **In-memory user OAuth / Device Flow token**: Registered via the Admin API. Refreshed automatically using `refresh_token` and `GITHUB_APP_CLIENT_ID` within 60 seconds of expiry; cleared with fallback to mode 2 if refresh fails.
  2. **GitHub App Installation Token**: Issued and cached by signing an RS256 JWT with `GITHUB_APP_ID`, `GITHUB_APP_INSTALLATION_ID`, and `/etc/egress-proxy-github/private-key.pem`. Renewed 300 seconds before expiry.
- **Admin API (port `3129`)**: Exposed internally via `Service/egress-proxy-admin`:
  - `GET /v1/github/status`: Reports the active mode (`user_oauth`, `app_installation`, or `unconfigured`) and user token expiration.
  - `PUT /v1/github/user-token`: Stores a user token in memory.
  - `DELETE /v1/github/user-token`: Clears the in-memory user token.
- **Audit logging**: Every request (`ts`, `component`, `client_ip`, `host`, `method`, `action`, `status`) and token lifecycle event is emitted as JSON to stdout.

## Network Isolation and Security

### NetworkPolicies

`vcluster-agent` syncs NetworkPolicies to the host cluster (`sync.toHost.networkPolicies: true`). Traffic is constrained by the following policies:

| Target | Policy | Direction | Allowed Traffic |
| --- | --- | --- | --- |
| All Pods in `sandbox` | `sandbox-default-deny` | Ingress / Egress | None (default-deny baseline) |
| `sandbox` (`app.kubernetes.io/name: opencode-sandbox`) | `sandbox-allow-router-ingress` | Ingress | TCP `3000–9999` from namespace `agent-sandbox-system` |
| `sandbox` (`app.kubernetes.io/name: opencode-sandbox`) | `sandbox-allow-dns-and-proxy-egress` | Egress | DNS (`kube-system` Pods `kube-dns` / `vcluster-kube-dns`, UDP/TCP `53` and `1053`), `proxy/bifrost` (TCP `8080`), `proxy/egress-proxy` (TCP `3128`) |
| `proxy` (`app: egress-proxy`) | `egress-proxy-ingress` | Ingress | TCP `3128` from namespace `sandbox`; TCP `3129` from namespace `agent-sandbox-system` |

As a result, sandbox Pods cannot reach the internet directly and cannot access the `egress-proxy` Admin API (`:3129`).

### Pod Security and Hardening

The `sandbox` namespace enforces Pod Security Standards `baseline` and warns on `restricted`. Workload hardening settings are summarized below:

| Workload | `automountServiceAccountToken` | User | Seccomp | Privilege Escalation / Capabilities | Root Filesystem |
| --- | --- | --- | --- | --- | --- |
| `opencode-ephemeral` / `opencode-persistent` | `false` | `runAsNonRoot: true` (`1000:1000`) | `RuntimeDefault` | `allowPrivilegeEscalation: false`, `drop: [ALL]` | Writable (`/workspace` and `/home/opencode` mounted separately) |
| `egress-proxy` (including initContainer) | `false` | `runAsNonRoot: true` (`1000:1000`) | `RuntimeDefault` | `allowPrivilegeEscalation: false`, `drop: [ALL]` | `readOnlyRootFilesystem: true` |
| `sandbox-control` | `true` (`sandbox-control` SA) | `runAsNonRoot: true` (`1000:1000`) | `RuntimeDefault` | `allowPrivilegeEscalation: false`, `drop: [ALL]` | `readOnlyRootFilesystem: true` |

## Secret Management

Secrets are stored in 1Password (`ClusterSecretStore/1password-sdk`) and synced into the host `agent` namespace by External Secrets Operator. `vcluster-agent` mirrors only the five Secrets listed below into specific namespaces via `sync.fromHost.secrets.mappings.byName`:

| Host Secret (`agent` ns) | vCluster Target | Consumer | Keys |
| --- | --- | --- | --- |
| `bifrost-secret` | `proxy/bifrost-secret` | `bifrost` | `OPENCODE_API_KEY`, `BIFROST_ADMIN_USERNAME`, `BIFROST_ADMIN_PASSWORD`, `STRATA_API_KEY` |
| `egress-proxy-secret` | `proxy/egress-proxy-secret` | `egress-proxy` | `GITHUB_APP_ID`, `GITHUB_APP_INSTALLATION_ID`, `GITHUB_APP_PRIVATE_KEY`, `GITHUB_APP_CLIENT_ID`, `PROXY_CA_CERT`, `PROXY_CA_KEY` |
| `egress-proxy-ca-public` | `sandbox/egress-proxy-ca-public` | OpenCode sandboxes | `ca.crt` (public CA certificate only) |
| `opencode-server-auth` | `sandbox/opencode-server-auth` | OpenCode sandboxes | `OPENCODE_SERVER_PASSWORD` |
| `sandbox-control-secret` | `agent-sandbox-system/sandbox-control-secret` | `sandbox-control` | `GITHUB_APP_CLIENT_ID` |

`strata/strata-secret` (`HUGGING_FACE_HUB_TOKEN`, `API_KEY`) remains strictly in the host `strata` namespace and is not synced into `vcluster-agent`.

## Storage and Snapshots

Persistent workspaces use `SandboxTemplate/opencode-persistent`, which provisions a `20Gi` `ReadWriteOnce` PVC on `StorageClass/rook-ceph-block` mounted at `/workspace`.

On the host cluster, [clusters/home/resources/ceph-snapshot-class.yaml](../clusters/home/resources/ceph-snapshot-class.yaml) defines `VolumeSnapshotClass/rook-ceph-rbd-snapshot` (`deletionPolicy: Delete`). Because `vcluster-agent` enables `fromHost.volumeSnapshotClasses` along with `toHost.volumeSnapshots` and `toHost.volumeSnapshotContents`, `sandbox-control` can create and delete `VolumeSnapshot` objects in the `sandbox` namespace backed by Rook-Ceph RBD snapshots on the host.

## Policy Testing

Security and configuration invariants are verified automatically by [tests/policies/agent_sandbox.rego](../tests/policies/agent_sandbox.rego) and [tests/agent_sandbox_policy_test.go](../tests/agent_sandbox_policy_test.go) against the rendered `clusters/vcluster-agent` manifests:

- `SandboxTemplate`: requires `automountServiceAccountToken: false`, `runAsNonRoot: true`, `seccompProfile.type: RuntimeDefault`, `allowPrivilegeEscalation: false`, `capabilities.drop: [ALL]`, sha256 digest-pinned images (no `latest`), and `valueFrom.secretKeyRef` for credential environment variables.
- `sandbox` network isolation: requires `NetworkPolicy/sandbox-default-deny` with both `Ingress` and `Egress` policy types.
- `egress-proxy`: requires `automountServiceAccountToken: false`, `runAsNonRoot: true`, `readOnlyRootFilesystem: true`, `allowPrivilegeEscalation: false`, and `NetworkPolicy/egress-proxy-ingress` restricting admin port `3129` (and portless rules) exclusively to `agent-sandbox-system`.
- `SandboxWarmPool`: requires `spec.sandboxTemplateRef.name` to reference an existing `SandboxTemplate` in the same namespace.
- `sandbox-control` RBAC: forbids `ClusterRoleBinding`, restricts `RoleBinding` to namespace `sandbox`, and forbids `secrets`, `configmaps`, or wildcard `apiGroups` / `resources` / `verbs` in its `Role`.
- `opencode-persistent`: requires a `workspace` `volumeClaimTemplate` using `storageClassName: rook-ceph-block` and `ReadWriteOnce`.

Run the policy test suite with:

```sh
go test ./tests -run TestAgentSandboxPolicies
```

## Planned Redesign

The next iteration of this architecture is specified in [agent-sandbox-redesign-plan.md](agent-sandbox-redesign-plan.md) and introduces five structural changes:

- **Replace `egress-proxy` with `agentgateway` (no TLS MITM)**: Unify MCP gateway routing (GitHub, in-cluster Grafana, GCP), Git/API L7 reverse proxying (`git` `url.insteadOf`), and TLS passthrough `CONNECT` for package registries while retiring the custom proxy CA.
- **Dedicated `credential-broker` (Envoy `extAuthz` v3 gRPC + Admin API)**: Decouple credential management from the proxy, persist only non-reissuable state (grants and AES-256-GCM encrypted OAuth refresh tokens) in SQLite on a dedicated PVC, and authenticate to GCP via Pocket ID OIDC Workload Identity Federation (WIF) without static keys.
- **Per-sandbox permission profiles and two-layer downscoping**: Combine provider-side token downscoping / least-privilege Service Accounts with gateway-side L7 and MCP tool filtering (with a path toward per-sandbox OIDC/SPIFFE identity metadata).
- **Owner-scoped `sandbox-router` and `pods/exec` removal**: Remove `pods/exec` from `sandbox-control`, enable `--authz-mode=scoped-token` on `sandbox-router`, and restrict access to sandboxes owned by the authenticated user.
- **TUI runtime with PTY supervisor (OSC 7501 / OSC 7577)**: Replace `opencode serve` with an allowlisted TUI supervisor that uses OSC 7501 for safe idle suspend and HMAC-verified OSC 7577 for session resume, persisting `/home/opencode` alongside `/workspace` on the Ceph PVC.

## Related Files

| Path | Description |
| --- | --- |
| [clusters/home/_system/namespaces/agent.yaml](../clusters/home/_system/namespaces/agent.yaml) | Host `agent` namespace |
| [clusters/home/configs/external-secrets/agent-sandbox.yaml](../clusters/home/configs/external-secrets/agent-sandbox.yaml) | ExternalSecrets for sandboxes, `egress-proxy`, and `sandbox-control` |
| [clusters/home/configs/external-secrets/bifrost.yaml](../clusters/home/configs/external-secrets/bifrost.yaml) | ExternalSecret for `bifrost` |
| [clusters/home/resources/vcluster-agent.yaml](../clusters/home/resources/vcluster-agent.yaml) | Flux Kustomization and Helm values override for `vcluster-agent` |
| [clusters/home/resources/vcluster-agent-sandbox-controller-sync.yaml](../clusters/home/resources/vcluster-agent-sandbox-controller-sync.yaml) | Flux Kustomization syncing `agent-sandbox` controller |
| [clusters/home/resources/vcluster-agent-sync.yaml](../clusters/home/resources/vcluster-agent-sync.yaml) | Flux Kustomization syncing `clusters/vcluster-agent` |
| [clusters/home/resources/ceph-snapshot-class.yaml](../clusters/home/resources/ceph-snapshot-class.yaml) | Rook-Ceph RBD `VolumeSnapshotClass` |
| [clusters/vcluster-agent/kustomization.yaml](../clusters/vcluster-agent/kustomization.yaml) | Root Kustomization inside `vcluster-agent` |
| [clusters/vcluster-agent/ingress.yaml](../clusters/vcluster-agent/ingress.yaml) | Tailscale Ingress (`llm-proxy`) for `bifrost` |
| [components/agent-sandbox/kustomization.yaml](../components/agent-sandbox/kustomization.yaml) | `kubernetes-sigs/agent-sandbox` controller and `sandbox-router` |
| [components/opencode-sandbox/](../components/opencode-sandbox/kustomization.yaml) | `SandboxTemplate` (ephemeral / persistent), `SandboxWarmPool`, `opencode-config`, NetworkPolicies |
| [components/sandbox-control/](../components/sandbox-control/kustomization.yaml) | `sandbox-control` Deployment, Services (HTTP / SSH), Ingress, RBAC |
| [components/bifrost/](../components/bifrost/kustomization.yaml) | `bifrost` LLM gateway Deployment, Service, and configuration |
| [components/egress-proxy/](../components/egress-proxy/kustomization.yaml) | `egress-proxy` (`mitmproxy` + `addon.py`) Deployment, Services, NetworkPolicy |
| [components/strata/](../components/strata/deployment.yaml) | Host-side local LLM inference server `strata` |
| [tests/policies/agent_sandbox.rego](../tests/policies/agent_sandbox.rego) | OPA/Rego policies for the agent runtime |
| [tests/agent_sandbox_policy_test.go](../tests/agent_sandbox_policy_test.go) | Go test suite for the agent sandbox policies |
| [docs/agent-sandbox-redesign-plan.md](agent-sandbox-redesign-plan.md) | Target redesign specification and phased migration plan |
