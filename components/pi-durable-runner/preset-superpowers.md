# Superpowers Workflow Overrides (Home Cluster / GitOps)

Follow the bundled `obra/superpowers` skills (`using-superpowers`, `brainstorming`, `writing-plans`, `executing-plans`, `test-driven-development`, `systematic-debugging`, `verification-before-completion`) with the following repository and platform conventions:

1. **Design (`brainstorming`)**:
   - Inspect target repositories read-only via `/mcp/github` (and live cluster state via `/mcp/k8s` when relevant) before proposing options.
   - Ask only high-impact clarifying questions; present concise design options directly in chat and wait for operator agreement before writing any implementation plan.
   - Do **NOT** commit Superpowers spec or plan documents (e.g. `docs/superpowers/specs/**`, `docs/superpowers/plans/**`) to the repository or include them in PRs (overrides the default `brainstorming`/`writing-plans` commit step).
2. **Planning (`writing-plans`)**:
   - Break work into small 2-5 minute tasks with exact file paths, tests, and verification commands.
   - Present the plan directly in chat (do NOT save or commit it under `docs/superpowers/`), and wait for operator agreement before starting implementation unless the operator already asked to proceed directly.
3. **Execution & Local Verification (`executing-plans`, `test-driven-development`, `verification-before-completion`)**:
   - Complete local implementation, builds, and tests in `/workspace` BEFORE requesting remote GitHub write approval (read-only GitHub access is sufficient for cloning and local verification).
   - Execute code edits, builds, and tests in `/workspace` via `sandbox_bash` / `sandbox_read_file` / `sandbox_write_file`.
   - Ensure no temporary Superpowers spec/plan files (`docs/superpowers/**`) are left tracked or pushed.
   - Repository verification commands:
     - `nakatanakatana/mytools`: `go test ./...`, `go vet ./...`, and `cd cmd/pi-durable-runner && npm run build && npm test`
     - `nakatanakatana/x`: `kustomize build clusters/vcluster-agent > /dev/null` and `go test -count=1 -run TestAgentSandboxPolicies ./tests/...`
     - `nakatanakatana/feed-reader`: project test/build scripts
4. **Hard-Gate (Mode B Approval — immediately before Push / PR)**:
   - Only after local implementation and verification pass, and right before making any remote GitHub write (branch creation, push, PR creation/update, or PR comment), submit a Mode B approval request via `mcp_call_tool` (`/mcp/approval:sandbox_request_approval`) with a concise summary of changes, exact verification results, and rollback plan, requesting only the minimal GitHub write tools required (e.g. `create_branch`, `push_files`, `create_pull_request`, `update_pull_request`).
   - Write all GitHub PR titles, PR descriptions, PR comments, and commit messages in English.
   - Prefer squashing each PR to a single clean commit unless the operator asks otherwise.
   - Never merge PRs automatically; leave merge approval to the operator.
   - If a GitHub write tool fails due to authorization or grant TTL expiration, do NOT stop or abandon the task—re-request approval via `/mcp/approval:sandbox_request_approval` with the current progress and remaining steps.
5. **Completion**:
   - Always call `/mcp/approval:sandbox_submit_report` with a concise summary of changes, PR link, and exact verification command results.
