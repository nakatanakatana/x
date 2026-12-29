# Event-Driven Agent Automation and Approval Gate Design

This document describes the architecture for event-driven automation on top of the `agent-sandbox` runtime ([agent-sandbox-architecture.md](./agent-sandbox-architecture.md)). The design is source-agnostic—supporting cluster-internal and external event sources via a normalized trigger model—with **Mimir Alertmanager (all 104 rules)** as the first integrated source.

## Goals and Non-Goals

### Goals

- **Generic event ingestion**: Accept events from arbitrary sources (Mimir Alertmanager, Flux Notification Controller, CronJobs, and future external sources such as GitHub Webhooks or Slack Socket Mode) through a unified event schema and declarative trigger rules.
- **Scoped, ephemeral webhook endpoints (Dynamic Hooks)**: Create webhook endpoints bound to a specific `Sandbox` (by `sandbox_uid`) or `TriggerRule`, so unused endpoints do not exist (`404 Not Found`) and events can never be misrouted to another sandbox.
- **Full Mimir alert coverage**: Handle all 104 Mimir alerting rules (Flux, cert-manager, External Secrets, Rook-Ceph/Node/Hardware) with automatic investigation and safe low-risk remediation.
- **Human-in-the-loop approval for high-risk actions (Mode B)**: Require explicit user approval via **Web Push notification → Tailscale-authenticated `sandbox-control` UI**, then temporarily escalate tool grants in `credential-broker` (TTL-bound and revoked immediately upon completion) so the agent can execute the approved plan and verify recovery.
- **Preserve existing security boundaries**: Sandbox Pods continue to hold zero cluster credentials, zero external secrets, `automountServiceAccountToken: false`, and `sandbox-default-deny` NetworkPolicies ([agent_sandbox.rego](../tests/policies/agent_sandbox.rego)).

### Non-Goals

- Exposing `sandbox-control` directly to the public internet.
- Granting `kubectl` / kubeconfig or `cluster-admin` permissions to sandbox Pods.
- Removing the existing Mimir Alertmanager → Slack `#alert` notification path (kept as a resilience fallback).

---

## Architecture Overview

```mermaid
flowchart TB
  subgraph Sources["Event Sources"]
    AM["Mimir Alertmanager<br/>(home / monitoring)"]
    Flux["Flux Notification / Cron<br/>(home / cluster-internal)"]
    Ext["Future External Sources<br/>(GitHub Webhook / Slack Socket Mode)"]
  end

  subgraph Host["Host Cluster (home)"]
    AdpExt["Future External Adapter<br/>(Signature verify / Socket Mode)"]
    K8sMCP["k8s-ops-mcp (ns: agent)<br/>Least-privilege RBAC + Tiered Tools"]
    GrafanaMCP["grafana-mcp-agent (ns: monitoring)<br/>Read-only Viewer (existing)"]
  end

  subgraph VC["vcluster-agent (host ns: agent)"]
    subgraph SysNS["ns: agent-sandbox-system"]
      SbxCtl["sandbox-control (extended)<br/>Dynamic Hooks / Trigger Rules /<br/>Run & Approval UI / Web Push"]
      Router["sandbox-router (existing)<br/>v2 Ed25519 scoped-token"]
    end

    subgraph SbxNS["ns: sandbox"]
      Sbx["Pi Sandbox (pty-supervisor + pi)<br/>POST /prompt + sandbox_request_approval"]
    end

    subgraph ProxyNS["ns: proxy"]
      AGW["agentgateway (extended)<br/>/mcp/k8s + mcpAuthorization"]
      Broker["credential-broker (extended)<br/>TTL Grants + Scope + Immediate Revoke"]
      K8sSvc["Service: k8s-ops-mcp<br/>(replicated from host)"]
      GrafanaSvc["Service: grafana-mcp<br/>(replicated from host)"]
    end
  end

  User["User Browser<br/>(Tailscale HTTPS + Web Push)"]

  AM & Flux -- "Cluster-internal POST /hooks/<id><br/>(via replicateServices.toHost)" --> SbxCtl
  Ext --> AdpExt -- "Normalized Event<br/>(internal)" --> SbxCtl

  SbxCtl -- "Initial / Escalated / Revoked Grants (:9002)" --> Broker
  SbxCtl -- "v2 scoped-token (:8080)<br/>POST /prompt / GET /status" --> Router
  Router --> Sbx
  Sbx -- "MCP (Tier 0/1/2) & Approval Request" --> AGW
  AGW -- "extAuthz + allowed_tools/scopes (:9001)" --> Broker
  AGW --> K8sSvc -.-> K8sMCP
  AGW --> GrafanaSvc -.-> GrafanaMCP

  SbxCtl -- "Web Push (VAPID)" --> User
  User -- "Tailscale UI: Approve / Reject /<br/>Terminal Takeover (/preview/...)" --> SbxCtl
```

### End-to-End Execution Flow

```mermaid
sequenceDiagram
  autonumber
  participant Src as Event Source (e.g. Mimir Alertmanager)
  participant SC as sandbox-control
  participant CB as credential-broker
  participant Sbx as Pi Sandbox
  participant AGW as agentgateway + k8s-ops-mcp
  participant User as User (Web Push + Browser)

  Src->>SC: POST /hooks/<hook_id> (Bearer / HMAC)
  Note over SC: Validate Hook & Normalize Event<br/>Dedupe / Cooldown / Concurrency Check
  SC->>CB: Put initial grants (grafana: RO, k8s: Tier 0+1, github: RO)
  SC->>Sbx: Claim Sandbox + POST /prompt (via sandbox-router scoped-token)
  Sbx->>AGW: Investigate via Grafana MCP + k8s-ops-mcp (Tier 0)
  opt Safe remediation available (Tier 1)
    Sbx->>AGW: Execute Tier 1 tool (e.g. flux_reconcile / eso_force_sync)
    Sbx->>AGW: Verify recovery
  end
  opt High-risk action required (Tier 2)
    Sbx->>SC: Submit Approval Request (cause, plan, requested tools & scope)
    SC->>User: Web Push notification -> /runs/<run_id>
    User->>SC: Review plan & tools -> Approve (Tailscale UI)
    SC->>CB: Escalate grant (approved Tier 2 tools + scope, TTL 10m)
    SC->>Sbx: POST /prompt (approval granted, resume execution)
    Sbx->>AGW: Execute approved Tier 2 action + verify recovery
    Sbx-->>SC: Status transition (OSC 7501: done / idle)
    SC->>CB: Immediately revoke Tier 2 grant
    SC->>User: Web Push notification (final report)
  end
```

---

## 1. Dynamic Webhook Endpoints (Hook Model)

Rather than provisioning per-sandbox Kubernetes Ingresses (which adds DNS/TLS latency and operational overhead), `sandbox-control` manages **dynamic webhook bindings ("Hooks")** persisted in SQLite (`sandbox-control-data`).

### Hook Endpoint Contract

- **URL**: `POST /hooks/<hook_id>` where `<hook_id>` is a cryptographically random identifier (e.g., 128-bit base64url).
- **Authentication**: Each Hook has its own independent secret (Bearer token or source-specific HMAC secret) and an explicit `allowed_source` type.
- **Non-existence when unneeded**:
  - Hooks exist only while explicitly active.
  - Any request to an unknown, disabled, expired, or deleted `<hook_id>` returns `404 Not Found`.
- **Target isolation (no cross-sandbox delivery)**:
  - Hooks support two target types:

| `target_type` | Binding Target | Lifecycle | Primary Use Cases |
| --- | --- | --- | --- |
| `sandbox` | `(sandbox_name, sandbox_uid)` | Created on demand for a running Sandbox; **automatically deleted when the Sandbox terminates/is deleted** (watched via K8s informer) or when TTL expires | Delivering follow-up callbacks (CI results, PR comments, external job completions) to a specific Sandbox, or routing events to a dedicated persistent watcher Sandbox |
| `trigger_rule` | `rule_name` | Active only while the rule is enabled; **immediately returns `404` when disabled/removed** | On-demand Sandbox launch from zero replicas (e.g., Mimir Alertmanager firing alerts) |

- **Cryptographic delivery binding**: When forwarding a `sandbox`-targeted Hook, `sandbox-control` mints a `sandbox-router` v2 Ed25519 scoped token bound to `(namespace, sandbox_name, sandbox_uid, port, method, path)`. Even if a new Sandbox is later created with the same name, its `sandbox_uid` differs, making cross-sandbox delivery impossible at the router layer.
- **Persistent Sandbox wake-on-hook (optional)**: For a `pi-persistent` Sandbox in Idle Suspend state, a `sandbox`-targeted Hook can optionally resume the Sandbox before delivering the event.

### Internal vs. External Ingestion Boundary

- **Cluster-internal sources** (Mimir Alertmanager, Flux Notification Controller, CronJobs): Reach `sandbox-control`'s internal webhook Service via vCluster `networking.replicateServices.toHost` (`agent-sandbox-system/sandbox-control-webhook` → host `agent` namespace). No public internet exposure is required.
- **Future external sources** (GitHub Webhooks, Slack Events/Socket Mode): Deploy a minimal stateless **External Adapter** outside `sandbox-control` (e.g., on the host cluster) that handles public TLS, signature verification (`X-Hub-Signature-256`, Slack Socket Mode), and normalization, then forwards normalized events to the internal Hook endpoint. `sandbox-control` itself remains strictly Tailscale-only.

---

## 2. Normalized Event Schema and Declarative Trigger Rules

### Normalized Event Schema

Source adapters (or built-in parsers for standard formats such as Alertmanager) translate raw payloads into a common JSON envelope:

```json
{
  "source": "alertmanager",
  "event_type": "alert.firing",
  "dedupe_key": "alertmanager:<groupKey>",
  "title": "CephOSDDown (rook-ceph)",
  "severity": "critical",
  "scope": {
    "namespace": "rook-ceph"
  },
  "payload": {}
}
```

- **Lifecycle / cancellation events**: Closing events (e.g., `alert.resolved`, `pr.closed`) carry the same `dedupe_key`. When received, `sandbox-control` automatically cancels any `waiting_approval` Run for that key to prevent stale approvals from being executed.

### Declarative Trigger Rules (`ConfigMap`)

Automation behavior is configured declaratively via a `ConfigMap` mounted into `sandbox-control`, so adding new alert rules or new event sources requires only GitOps manifest changes:

```yaml
rules:
  - name: mimir-alerts
    match:
      source: alertmanager
      event_type: alert.firing
    close_on:
      event_type: alert.resolved
    dedupe:
      window: 30m
      max_concurrent: 3
      coalesce_window: 30s
    sandbox:
      template: pi-ephemeral
      preset: infra-ops
      skills:
        - k8s-debug
      ttl: 30m
    initial_grants:
      grafana:
        allowed_tools: ["*"]
      k8s:
        allowed_tools:
          - "k8s_get_*"
          - "k8s_logs"
          - "k8s_events"
          - "flux_status"
          - "ceph_status_readonly"
          - "flux_reconcile"
          - "eso_force_sync"
      github:
        allowed_tools: ["get_*", "list_*"]
    approval_policy:
      allowed_escalation:
        k8s:
          - "k8s_rollout_restart"
          - "k8s_delete_pod"
          - "k8s_scale"
          - "k8s_cordon_drain"
          - "cert_force_reissue"
          - "ceph_ops_*"
        github:
          - "create_pull_request"
      grant_ttl: 10m
    prompt_template: |
      An alert has fired: {{ .title }} (severity: {{ .severity }}, scope: {{ .scope }})
      1. Gather evidence using Grafana MCP and read-only k8s-ops-mcp tools.
      2. If a safe Tier 1 remediation is permitted and appropriate, execute it and verify recovery.
      3. If a Tier 2 action is required, do NOT attempt it directly—call `sandbox_request_approval`
         with root cause, evidence, exact steps, blast radius, rollback plan, and required tools.
```

---

## 3. Operation Tiers and `k8s-ops-mcp`

Following the same host-replicated pattern as [components/grafana/mcp-agent.yaml](../components/grafana/mcp-agent.yaml), a dedicated **`k8s-ops-mcp`** server runs in the host cluster (`agent` namespace) and is replicated into `vcluster-agent` as `proxy/k8s-ops-mcp`, exposed behind `agentgateway` at `/mcp/k8s`.

### Risk Tiers Enforced by `agentgateway` + `credential-broker`

Permissions are enforced technically (fail-closed) via `agentgateway` `mcpAuthorization` (`extauthz.k8s_allowed_tools` and optional `extauthz.k8s_allowed_namespaces`), never by prompt instructions alone:

- **Tier 0 — Read-only Investigation (auto-granted)**:
  - `k8s_get_*`, `k8s_events`, `k8s_logs`, `flux_status`, `ceph_status_readonly` (`ceph status`, `ceph health detail`, `ceph osd tree`), plus existing read-only `grafana-mcp-agent`.
- **Tier 1 — Safe, Idempotent Remediation (auto-granted per rule)**:
  - `flux_reconcile` (trigger Flux reconciliation)
  - `eso_force_sync` (annotate `ExternalSecret` to force refresh)
  - Scoped, low-impact restarts only where explicitly allowlisted.
- **Tier 2 — High-Risk Operations (denied by default; requires Mode B approval)**:
  - `k8s_rollout_restart`, `k8s_delete_pod`, `k8s_scale`, `k8s_cordon_drain`, `cert_force_reissue`, `ceph_ops_*`, GitHub PR creation/mutation, or any state-changing operation on storage/control-plane components.

### Mimir Alert Coverage Matrix (104 Rules)

All 104 rules currently configured in Mimir fall into four categories:

| Category (Rules) | Tier 0 (Auto-Investigate) | Tier 1 (Auto-Remediate) | Tier 2 (Approval Gate) |
| --- | --- | --- | --- |
| **Flux GitOps** (4) | Kustomization / HelmRelease / Source status, controller logs, Git diff | `flux_reconcile` | HelmRelease rollback/uninstall, suspend/resume, GitOps fix PR |
| **External Secrets** (5) | `ExternalSecret` / `ClusterSecretStore` status, events, controller logs | `eso_force_sync` | SecretStore changes, controller restart, Secret recreation |
| **cert-manager** (5) | `Certificate` / `Order` / `Challenge` / `Issuer` status and logs | Diagnostic checks only | Forced certificate reissue, Issuer changes |
| **Rook-Ceph / Node / Hardware / NVMeoF / Prometheus** (90) | Grafana metrics + `ceph_status_readonly`, pod/node events and logs | None by default (report-only for hardware errors) | Mgr/OSD/Mon/MDS restarts, Ceph config changes, Node cordon/drain, PVC expansion |

---

## 4. Generic Run / Approval Model and Mode B Grant Escalation

### Data Model in `sandbox-control`

`sandbox-control` stores two source-agnostic entities in SQLite:

- **`Run`**: `id`, `source`, `rule_name`, `dedupe_key`, `title`, `severity`, `scope`, `sandbox_name`, `sandbox_uid`, `status` (`queued` | `running` | `waiting_approval` | `completed` | `failed` | `resolved`), `summary_md`, `created_at`, `updated_at`.
- **`Approval`**: `id`, `run_id`, `status` (`pending` | `approved` | `rejected` | `expired` | `cancelled`), `root_cause_md`, `plan_md`, `rollback_md`, `requested_grants` (provider → tools + scope), `approved_grants`, `approved_by` (`Tailscale-User-Login`), `grant_expires_at`, `decided_at`.

### Approval Workflow (Web Push + Tailscale UI + Mode B)

1. **Proposal**: When the agent determines a Tier 2 action is needed, it calls `sandbox_request_approval` (proxied to `sandbox-control` with the Sandbox's identity) containing the root cause, evidence, step-by-step plan, rollback procedure, and requested provider/tools/scope.
2. **Notification**: `sandbox-control` transitions the `Run` to `waiting_approval` and sends a **Web Push** notification (via existing VAPID/`webpush` support) linking directly to `https://sandbox-control.mora-egret.ts.net/runs/<run_id>`.
3. **Review & Decision**: In the Tailscale-authenticated UI, the user inspects:
   - Trigger details, root cause, and evidence
   - Proposed steps, blast radius, and rollback plan
   - **Per-tool checkboxes** for the requested escalation grants (allowing the user to narrow the granted tools before approving)
   - Actions: **Approve**, **Reject** (with optional feedback sent back to the agent), or **Open Terminal** (`/preview/<sandbox>/4096/`) to take over interactively.
4. **Mode B Escalation & Auto-Revoke**:
   - On **Approve**, `sandbox-control` validates the requested tools against the rule's `approval_policy.allowed_escalation`, calls `credential-broker` Admin API (`:9002`) to grant only the approved tools + target scope with a short TTL (e.g., 10 minutes), and posts a resume prompt to the Sandbox via `sandbox-router` (`POST /prompt`).
   - When the Sandbox transitions to `done`, `idle`, or `error` (detected via existing 10s `/status` polling / OSC 7501) or when TTL elapses, **`sandbox-control` immediately revokes the escalated Tier 2 grant** and sends a final Web Push summary.

---

## 5. Mimir Alertmanager Integration and Resilience

- **Add `webhook_configs` alongside Slack**: In [components/mimir/values.yaml](../components/mimir/values.yaml), add a `webhook_configs` receiver targeting the replicated internal `sandbox-control` Hook Service (with `send_resolved: true` and Bearer token mounted from Secret) while keeping `slack-alert` (`#alert`) active.
- **Chicken-and-egg resilience during Ceph outages**: Because `vcluster-agent`, `sandbox-control-data`, and `credential-broker-data` rely on `rook-ceph-block` PVCs, a severe Ceph outage (`CephOSDFull`, `CephMonDownQuorumAtRisk`) could prevent Sandbox startup. Retaining the direct Mimir Alertmanager → Slack `#alert` path guarantees human alerting remains unaffected.
- **Alert storm protection**: Cascading alerts (e.g., `CephHealthWarning` + `CephOSDDown` + `CephPGsUnclean`) are coalesced via Alertmanager `group_by` and `sandbox-control`'s `dedupe_key` + `coalesce_window` + `max_concurrent` limits so a single outage spawns one Run rather than flooding the cluster.

---

## 6. Security Guardrails

- **Mode B scope hardening**: Escalated grants in `credential-broker` enforce both **tool allowlists** (`allowed_tools`) and **resource scopes** (e.g., `allowed_namespaces` derived from the Run's `scope`), combined with short TTLs and immediate post-completion revocation.
- **Prompt injection containment**: Alert labels, pod logs, and external payloads are treated as untrusted input. Agents cannot self-escalate beyond `initial_grants`; any Tier 2 action requires explicit Tailscale-authenticated human approval.
- **Audit trail**: All Hook invocations, Run state transitions, Approval decisions (`Tailscale-User-Login`), grant escalations/revocations, and `k8s-ops-mcp` tool calls are emitted as structured JSON logs collected by Alloy into Loki.
- **OPA policy compatibility**: No relaxation of [tests/policies/agent_sandbox.rego](../tests/policies/agent_sandbox.rego) is required—`sandbox` Pods remain non-root, `automountServiceAccountToken: false`, digest-pinned, and default-deny.

---

## 7. Component Changes and Phased Rollout

### Repository Scope

| Repository / Component | Changes |
| --- | --- |
| `mytools` / `sandbox-control` | Dynamic Hook table & `POST /hooks/<id>` handler; normalized event + Trigger Rules loader; `Run` / `Approval` SQLite tables, API, and Tailscale UI; Web Push for approvals; Mode B grant escalation & immediate revoke |
| `mytools` / `credential-broker` | `k8s` provider support; per-grant `allowed_tools`, `allowed_namespaces`, TTL enforcement, and explicit revoke endpoint |
| `mytools` / `pty-supervisor` | `POST /prompt` endpoint (protected by `sandbox-router` scoped-token) for initial task injection and post-approval resume |
| `mytools` / `k8s-ops-mcp` (new) | Streamable HTTP MCP server with tiered Kubernetes/Flux/ESO/cert-manager/Ceph-readonly tools and structured audit logging |
| `agent-platform` | `components/k8s-ops-mcp/` (Deployment, least-privilege RBAC, Service); `vcluster-agent.yaml` (`replicateServices.fromHost` for `k8s-ops-mcp`, `toHost` for `sandbox-control-webhook`); `agentgateway` `/mcp/k8s` route; `sandbox-control` Trigger Rules ConfigMap & webhook Secret; `mimir/values.yaml` `webhook_configs`; `pi-configmap.yaml` `preset-infra-ops` updates |

### Rollout Phases

1. **Phase 1 — Generic Trigger Engine + Mimir Read-Only Triage** *(Implemented)*:
   - Dynamic Hooks, Trigger Rules, `Run` UI, `pty-supervisor` `POST /prompt`, Alertmanager parser, and `k8s-ops-mcp` Tier 0 tools.
2. **Phase 2 — Tier 1 Safe Auto-Remediation** *(Implemented)*:
   - Tier 1 tools (`flux_reconcile`, `eso_force_sync`) enabled in `mimir-alerts` `initial_grants`, plus `sandbox_submit_report` for post-remediation reports persisted to `runs.summary_md` (backed up via Litestream).
3. **Phase 3 — Approval Gate UI & Mode B Grant Escalation (Tier 2)** *(Implemented)*:
   - `Approval` workflow, Web Push approval links, per-tool approval checkboxes, TTL grant escalation, `escalated_permissions` (GitHub read→write escalation), immediate revoke, Tier 2 tools in `k8s-ops-mcp`, and 72h approval-wait suspend/resume with automatic sandbox recreation.
4. **Phase 4 — Durable Execution Engine (`pi-durable-runner`)** *(Implemented)*:
   - Introduces a central TypeScript durable worker (`@earendil-works/pi-durable` + SQLite WAL + Litestream) that decouples conversation/execution state from transient Sandbox Pods:
     - **MCP-only runs** execute directly from `pi-durable-runner` via `agentgateway` + `credential-broker` (authenticated via `X-Runner-Token` + `X-Runner-Sandbox-ID`) with zero Sandbox Pod startup overhead.
     - **Approval waits & Steering**: Durable checkpoints survive multi-day waits and worker restarts; operators can watch live event timelines on `/runs/<id>` and inject mid-flight steering instructions (`whenBusy: 'steer'`).
     - **Code changes / PRs with build & test verification**: `pi-durable-runner` lazily acquires a `pi-ephemeral` sandbox via `sandbox-control` and delegates `bash`, `read`, `write`, and `edit` tools over HTTP via `sandbox-router` to `pty-supervisor` (`POST /exec`, `/fs/read`, `/fs/write`), preserving all `sandbox` OPA security invariants.
   - Rules opt in via `runner: pi-durable` (defaulting to `sandbox` for backward compatibility).
