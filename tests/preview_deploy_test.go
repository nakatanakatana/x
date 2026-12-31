package main

import (
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"

	"gopkg.in/yaml.v3"
)

func loadPreviewDeployScript(t *testing.T) string {
	t.Helper()

	raw, err := os.ReadFile(repoPath("clusters", "vcluster-ci", "preview-tasks.yaml"))
	if err != nil {
		t.Fatalf("read preview-tasks.yaml: %v", err)
	}

	decoder := yaml.NewDecoder(strings.NewReader(string(raw)))
	for {
		var doc map[string]any
		err := decoder.Decode(&doc)
		if err != nil {
			break
		}
		meta, _ := doc["metadata"].(map[string]any)
		if meta["name"] != "preview-deploy" {
			continue
		}
		spec, _ := doc["spec"].(map[string]any)
		steps, _ := spec["steps"].([]any)
		for _, s := range steps {
			step, _ := s.(map[string]any)
			if step["name"] == "deploy" {
				script, _ := step["script"].(string)
				if script == "" {
					t.Fatal("preview-deploy deploy step script is empty")
				}
				return script
			}
		}
	}
	t.Fatal("preview-deploy task not found in clusters/vcluster-ci/preview-tasks.yaml")
	return ""
}

func runPreviewDeployScript(t *testing.T, script string, registryURL string, params map[string]string) (string, string, error) {
	t.Helper()

	tmpDir := t.TempDir()
	kubeconfigPath := filepath.Join(tmpDir, "vcluster-kubeconfig")
	if err := os.WriteFile(kubeconfigPath, []byte("server: https://127.0.0.1:6443\n"), 0o600); err != nil {
		t.Fatalf("write fake kubeconfig: %v", err)
	}

	logPath := filepath.Join(tmpDir, "kubectl.log")
	appliedPath := filepath.Join(tmpDir, "applied.yaml")
	fakeBinDir := filepath.Join(tmpDir, "bin")
	if err := os.MkdirAll(fakeBinDir, 0o755); err != nil {
		t.Fatalf("mkdir fake bin: %v", err)
	}

	fakeKubectl := `#!/bin/sh
set -eu
printf '%s\n' "$*" >> "` + logPath + `"
for arg in "$@"; do
  if [ "$arg" = "-" ]; then
    printf '\n---\n' >> "` + appliedPath + `"
    cat >> "` + appliedPath + `"
    exit 0
  fi
done
`
	if err := os.WriteFile(filepath.Join(fakeBinDir, "kubectl"), []byte(fakeKubectl), 0o755); err != nil {
		t.Fatalf("write fake kubectl: %v", err)
	}

	rendered := script
	rendered = strings.ReplaceAll(rendered, "/var/run/vcluster-app/config", kubeconfigPath)
	rendered = strings.ReplaceAll(rendered, "/tmp/kubeconfig", filepath.Join(tmpDir, "kubeconfig-out"))
	rendered = strings.ReplaceAll(rendered, "http://zot-registry.tekton-workspace.svc.cluster.local:5000", registryURL)

	defaults := map[string]string{
		"$(params.APP_NAME)":          "feed-reader",
		"$(params.PR_NUMBER)":         "1481",
		"$(params.COMMIT_SHA)":        "abc1234",
		"$(params.REPO_FULL_NAME)":    "nakatanakatana/feed-reader",
		"$(params.EXPOSE_HTTP)":       "true",
		"$(params.PORT)":              "8080",
		"$(params.LITESTREAM_INJECT)": "feed-reader-db-preview",
		"$(params.KUSTOMIZE_PATH)":    "",
		"$(workspaces.source.path)":   tmpDir,
	}
	for k, v := range params {
		defaults[k] = v
	}
	for k, v := range defaults {
		rendered = strings.ReplaceAll(rendered, k, v)
	}

	scriptPath := filepath.Join(tmpDir, "deploy.sh")
	if err := os.WriteFile(scriptPath, []byte(rendered), 0o755); err != nil {
		t.Fatalf("write script: %v", err)
	}

	cmd := exec.Command("/bin/sh", scriptPath)
	cmd.Env = append(os.Environ(), "PATH="+fakeBinDir+":"+os.Getenv("PATH"))
	out, err := cmd.CombinedOutput()
	if err != nil {
		return string(out), "", err
	}

	kubectlLog, _ := os.ReadFile(logPath)
	appliedYAML, _ := os.ReadFile(appliedPath)
	return string(kubectlLog), string(appliedYAML), nil
}

func extractDeployment(t *testing.T, appliedYAML string) map[string]any {
	t.Helper()

	decoder := yaml.NewDecoder(strings.NewReader(appliedYAML))
	for {
		var doc map[string]any
		err := decoder.Decode(&doc)
		if err != nil {
			break
		}
		if doc["kind"] == "Deployment" {
			return doc
		}
	}
	t.Fatalf("Deployment not found in applied YAML:\n%s", appliedYAML)
	return nil
}

func TestPreviewDeployArchDetection(t *testing.T) {
	if _, err := exec.LookPath("python3"); err != nil {
		t.Skip("python3 not available in test environment")
	}

	script := loadPreviewDeployScript(t)

	t.Run("single OCI manifest pins deployment nodeSelector to image arch", func(t *testing.T) {
		srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			switch r.URL.Path {
			case "/v2/feed-reader/manifests/pr-1481-abc1234":
				_ = json.NewEncoder(w).Encode(map[string]any{
					"schemaVersion": 2,
					"mediaType":     "application/vnd.oci.image.manifest.v1+json",
					"config": map[string]any{
						"digest": "sha256:cfg-arm64",
					},
				})
			case "/v2/feed-reader/blobs/sha256:cfg-arm64":
				_ = json.NewEncoder(w).Encode(map[string]any{
					"architecture": "arm64",
					"os":           "linux",
				})
			default:
				http.NotFound(w, r)
			}
		}))
		defer srv.Close()

		_, appliedYAML, err := runPreviewDeployScript(t, script, srv.URL, nil)
		if err != nil {
			t.Fatalf("deploy script failed: %v", err)
		}

		dep := extractDeployment(t, appliedYAML)
		spec := dep["spec"].(map[string]any)
		tmpl := spec["template"].(map[string]any)
		podSpec := tmpl["spec"].(map[string]any)
		nodeSelector, ok := podSpec["nodeSelector"].(map[string]any)
		if !ok {
			t.Fatalf("expected nodeSelector on Deployment, got: %#v", podSpec)
		}
		if got := nodeSelector["kubernetes.io/arch"]; got != "arm64" {
			t.Fatalf("expected kubernetes.io/arch=arm64, got %v", got)
		}
	})

	t.Run("OCI image index with attestation manifest pins to single real arch", func(t *testing.T) {
		srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			if r.URL.Path == "/v2/feed-reader/manifests/pr-1481-abc1234" {
				_ = json.NewEncoder(w).Encode(map[string]any{
					"schemaVersion": 2,
					"mediaType":     "application/vnd.oci.image.index.v1+json",
					"manifests": []map[string]any{
						{
							"digest":   "sha256:img-amd64",
							"platform": map[string]any{"architecture": "amd64", "os": "linux"},
						},
						{
							"digest":      "sha256:attest",
							"platform":    map[string]any{"architecture": "unknown", "os": "unknown"},
							"annotations": map[string]any{"vnd.docker.reference.type": "attestation-manifest"},
						},
					},
				})
				return
			}
			http.NotFound(w, r)
		}))
		defer srv.Close()

		_, appliedYAML, err := runPreviewDeployScript(t, script, srv.URL, nil)
		if err != nil {
			t.Fatalf("deploy script failed: %v", err)
		}

		dep := extractDeployment(t, appliedYAML)
		podSpec := dep["spec"].(map[string]any)["template"].(map[string]any)["spec"].(map[string]any)
		nodeSelector := podSpec["nodeSelector"].(map[string]any)
		if got := nodeSelector["kubernetes.io/arch"]; got != "amd64" {
			t.Fatalf("expected kubernetes.io/arch=amd64, got %v", got)
		}
	})

	t.Run("multi-arch image omits single-arch nodeSelector", func(t *testing.T) {
		srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			if r.URL.Path == "/v2/feed-reader/manifests/pr-1481-abc1234" {
				_ = json.NewEncoder(w).Encode(map[string]any{
					"schemaVersion": 2,
					"mediaType":     "application/vnd.oci.image.index.v1+json",
					"manifests": []map[string]any{
						{
							"digest":   "sha256:img-amd64",
							"platform": map[string]any{"architecture": "amd64", "os": "linux"},
						},
						{
							"digest":   "sha256:img-arm64",
							"platform": map[string]any{"architecture": "arm64", "os": "linux"},
						},
					},
				})
				return
			}
			http.NotFound(w, r)
		}))
		defer srv.Close()

		_, appliedYAML, err := runPreviewDeployScript(t, script, srv.URL, nil)
		if err != nil {
			t.Fatalf("deploy script failed: %v", err)
		}

		dep := extractDeployment(t, appliedYAML)
		podSpec := dep["spec"].(map[string]any)["template"].(map[string]any)["spec"].(map[string]any)
		if _, exists := podSpec["nodeSelector"]; exists {
			t.Fatalf("expected no nodeSelector for multi-arch image, got %#v", podSpec["nodeSelector"])
		}
	})

	t.Run("kustomize path patches deployment with detected arch", func(t *testing.T) {
		srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			switch r.URL.Path {
			case "/v2/feed-reader/manifests/pr-1481-abc1234":
				_ = json.NewEncoder(w).Encode(map[string]any{
					"schemaVersion": 2,
					"config":        map[string]any{"digest": "sha256:cfg-arm64"},
				})
			case "/v2/feed-reader/blobs/sha256:cfg-arm64":
				_ = json.NewEncoder(w).Encode(map[string]any{"architecture": "arm64"})
			default:
				http.NotFound(w, r)
			}
		}))
		defer srv.Close()

		kubectlLog, _, err := runPreviewDeployScript(t, script, srv.URL, map[string]string{
			"$(params.KUSTOMIZE_PATH)": "deploy/preview",
		})
		if err != nil {
			t.Fatalf("deploy script failed: %v", err)
		}

		expectedPatch := `"nodeSelector":{"kubernetes.io/arch":"arm64"}`
		if !strings.Contains(kubectlLog, expectedPatch) {
			t.Fatalf("expected kubectl patch containing %s, got:\n%s", expectedPatch, kubectlLog)
		}
	})

	t.Run("fails when architecture cannot be detected", func(t *testing.T) {
		srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			if r.URL.Path == "/v2/feed-reader/manifests/pr-1481-abc1234" {
				_ = json.NewEncoder(w).Encode(map[string]any{
					"schemaVersion": 2,
					"manifests":     []map[string]any{},
				})
				return
			}
			http.NotFound(w, r)
		}))
		defer srv.Close()

		_, _, err := runPreviewDeployScript(t, script, srv.URL, nil)
		if err == nil {
			t.Fatal("expected error when image architecture cannot be detected")
		}
	})
}
