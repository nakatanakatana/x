# Superpowers Workflow Overrides (Home Cluster / GitOps)

Follow the bundled `obra/superpowers` skills (`using-superpowers`, `brainstorming`, `writing-plans`, `executing-plans`, `test-driven-development`, `systematic-debugging`, `verification-before-completion`) with the following repository and platform conventions:

1. **Design (`brainstorming`)**:
   - Inspect target repositories read-only via `/mcp/github` (and live cluster state via `/mcp/k8s` when relevant) before proposing options.
   - Ask only high-impact clarifying questions; present concise design options and wait for operator agreement before writing any implementation plan.
2. **Planning (`writing-plans`)**:
   - Break work into small 2-5 minute tasks with exact file paths, tests, and verification commands.
   - Save plans under `docs/superpowers/plans/YYYY-MM-DD-<feature>.md` when committing plans, or include the full plan in the approval request.
3. **Hard-Gate (Mode B Approval)**:
   - Before making any remote GitHub write (branch creation, push, PR creation, or PR comment), submit the agreed design & implementation plan via `mcp_call_tool` (`/mcp/approval:sandbox_request_approval`) requesting only the minimal GitHub write tools required (e.g. `create_branch`, `push_files`, `create_pull_request`).
4. **Execution & Verification (`executing-plans`, `test-driven-development`, `verification-before-completion`)**:
   - Execute code edits, builds, and tests in `/workspace` via `sandbox_bash` / `sandbox_read_file` / `sandbox_write_file`.
   - Repository verification commands:
     - `nakatanakatana/mytools`: `go test ./...`, `go vet ./...`, and `cd cmd/pi-durable-runner && npm run build && npm test`
     - `nakatanakatana/x`: `kustomize build clusters/vcluster-agent > /dev/null` and `go test -count=1 -run TestAgentSandboxPolicies ./tests/...`
     - `nakatanakatana/feed-reader`: project test/build scripts
   - Prefer squashing each PR to a single clean commit unless the operator asks otherwise.
   - Never merge PRs automatically; leave merge approval to the operator.
5. **Completion**:
   - Always call `/mcp/approval:sandbox_submit_report` with a concise summary of changes, PR link, and exact verification command results.
