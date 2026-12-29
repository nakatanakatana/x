package manifest_policy

import rego.v1

violations contains violation if {
	resource := input.resources[_]
	sandbox_template(resource.document)
	pod := sandbox_template_pod_spec(resource.document)
	object.get(pod, "automountServiceAccountToken", true) != false

	violation := {
		"policy": "sandbox-template-must-disable-service-account-token",
		"resource": resource_ref(resource.document),
		"path": "spec.podTemplate.spec.automountServiceAccountToken",
		"message": "SandboxTemplate must set spec.podTemplate.spec.automountServiceAccountToken to false",
	}
}

violations contains violation if {
	resource := input.resources[_]
	sandbox_template(resource.document)
	pod_security := object.get(sandbox_template_pod_spec(resource.document), "securityContext", {})
	object.get(pod_security, "runAsNonRoot", false) != true

	violation := {
		"policy": "sandbox-template-must-run-as-non-root",
		"resource": resource_ref(resource.document),
		"path": "spec.podTemplate.spec.securityContext.runAsNonRoot",
		"message": "SandboxTemplate must set spec.podTemplate.spec.securityContext.runAsNonRoot to true",
	}
}

violations contains violation if {
	resource := input.resources[_]
	sandbox_template(resource.document)
	pod_security := object.get(sandbox_template_pod_spec(resource.document), "securityContext", {})
	seccomp := object.get(pod_security, "seccompProfile", {})
	object.get(seccomp, "type", "") != "RuntimeDefault"

	violation := {
		"policy": "sandbox-template-must-run-as-non-root",
		"resource": resource_ref(resource.document),
		"path": "spec.podTemplate.spec.securityContext.seccompProfile.type",
		"message": "SandboxTemplate must set spec.podTemplate.spec.securityContext.seccompProfile.type to RuntimeDefault",
	}
}

violations contains violation if {
	resource := input.resources[_]
	sandbox_template(resource.document)
	container := sandbox_template_containers(resource.document)[index]
	container_security := object.get(container, "securityContext", {})
	object.get(container_security, "allowPrivilegeEscalation", true) != false

	violation := {
		"policy": "sandbox-template-must-harden-containers",
		"resource": resource_ref(resource.document),
		"path": sprintf("spec.podTemplate.spec.containers[%d].securityContext.allowPrivilegeEscalation", [index]),
		"message": "SandboxTemplate container must set securityContext.allowPrivilegeEscalation to false",
	}
}

violations contains violation if {
	resource := input.resources[_]
	sandbox_template(resource.document)
	container := sandbox_template_containers(resource.document)[index]
	container_security := object.get(container, "securityContext", {})
	not drop_all_capabilities(container_security)

	violation := {
		"policy": "sandbox-template-must-harden-containers",
		"resource": resource_ref(resource.document),
		"path": sprintf("spec.podTemplate.spec.containers[%d].securityContext.capabilities.drop", [index]),
		"message": "SandboxTemplate container must drop ALL Linux capabilities",
	}
}

violations contains violation if {
	resource := input.resources[_]
	sandbox_template(resource.document)
	container := sandbox_template_init_containers(resource.document)[index]
	container_security := object.get(container, "securityContext", {})
	object.get(container_security, "allowPrivilegeEscalation", true) != false

	violation := {
		"policy": "sandbox-template-must-harden-containers",
		"resource": resource_ref(resource.document),
		"path": sprintf("spec.podTemplate.spec.initContainers[%d].securityContext.allowPrivilegeEscalation", [index]),
		"message": "SandboxTemplate initContainer must set securityContext.allowPrivilegeEscalation to false",
	}
}

violations contains violation if {
	resource := input.resources[_]
	sandbox_template(resource.document)
	container := sandbox_template_init_containers(resource.document)[index]
	container_security := object.get(container, "securityContext", {})
	not drop_all_capabilities(container_security)

	violation := {
		"policy": "sandbox-template-must-harden-containers",
		"resource": resource_ref(resource.document),
		"path": sprintf("spec.podTemplate.spec.initContainers[%d].securityContext.capabilities.drop", [index]),
		"message": "SandboxTemplate initContainer must drop ALL Linux capabilities",
	}
}

violations contains violation if {
	resource := input.resources[_]
	sandbox_template(resource.document)
	container := sandbox_template_containers(resource.document)[index]
	image := object.get(container, "image", "")
	not sandbox_template_image_pinned(image)

	violation := {
		"policy": "sandbox-template-image-must-be-digest-pinned",
		"resource": resource_ref(resource.document),
		"path": sprintf("spec.podTemplate.spec.containers[%d].image", [index]),
		"message": "SandboxTemplate container image must include a valid sha256 digest and must not use the latest tag",
	}
}

violations contains violation if {
	resource := input.resources[_]
	sandbox_template(resource.document)
	container := sandbox_template_init_containers(resource.document)[index]
	image := object.get(container, "image", "")
	not sandbox_template_image_pinned(image)

	violation := {
		"policy": "sandbox-template-image-must-be-digest-pinned",
		"resource": resource_ref(resource.document),
		"path": sprintf("spec.podTemplate.spec.initContainers[%d].image", [index]),
		"message": "SandboxTemplate initContainer image must include a valid sha256 digest and must not use the latest tag",
	}
}

violations contains violation if {
	resource := input.resources[_]
	sandbox_template(resource.document)
	container := sandbox_template_containers(resource.document)[index]
	env := object.get(container, "env", [])[env_index]
	env_name := upper(object.get(env, "name", ""))
	credential_env_name(env_name)
	not credential_uses_secret_key_ref(env)

	violation := {
		"policy": "sandbox-template-credentials-must-use-secret-key-ref",
		"resource": resource_ref(resource.document),
		"path": sprintf("spec.podTemplate.spec.containers[%d].env[%d]", [index, env_index]),
		"message": sprintf("credential environment variable %s must use valueFrom.secretKeyRef", [object.get(env, "name", "")]),
	}
}

violations contains violation if {
	resource := input.resources[_]
	sandbox_template(resource.document)
	container := sandbox_template_init_containers(resource.document)[index]
	env := object.get(container, "env", [])[env_index]
	env_name := upper(object.get(env, "name", ""))
	credential_env_name(env_name)
	not credential_uses_secret_key_ref(env)

	violation := {
		"policy": "sandbox-template-credentials-must-use-secret-key-ref",
		"resource": resource_ref(resource.document),
		"path": sprintf("spec.podTemplate.spec.initContainers[%d].env[%d]", [index, env_index]),
		"message": sprintf("credential environment variable %s must use valueFrom.secretKeyRef", [object.get(env, "name", "")]),
	}
}

violations contains violation if {
	agent_sandbox_scope
	not sandbox_default_deny_networkpolicy_exists

	violation := {
		"policy": "sandbox-namespace-must-have-default-deny-networkpolicy",
		"resource": "networking.k8s.io/NetworkPolicy/sandbox/sandbox-default-deny",
		"path": "spec.policyTypes",
		"message": "agent-sandbox manifests must include NetworkPolicy/sandbox-default-deny in namespace sandbox with both Ingress and Egress policyTypes",
	}
}

violations contains violation if {
	agent_sandbox_scope
	not agentgateway_deployment_exists

	violation := {
		"policy": "agentgateway-must-be-hardened",
		"resource": "apps/Deployment/proxy/agentgateway",
		"path": "spec.template.spec",
		"message": "agent-sandbox manifests must include hardened Deployment/agentgateway in namespace proxy",
	}
}

violations contains violation if {
	agent_sandbox_scope
	not agentgateway_ingress_networkpolicy_exists

	violation := {
		"policy": "agentgateway-admin-must-be-isolated",
		"resource": "networking.k8s.io/NetworkPolicy/proxy/agentgateway-ingress",
		"path": "spec.ingress",
		"message": "agent-sandbox manifests must include NetworkPolicy/agentgateway-ingress in namespace proxy with Ingress policyType isolating admin port 15000",
	}
}

violations contains violation if {
	agent_sandbox_scope
	resource := input.resources[_]
	agentgateway_ingress_networkpolicy(resource.document)
	rule := object.get(object.get(resource.document, "spec", {}), "ingress", [])[rule_index]
	ingress_rule_allows_port(rule, 15000, "admin")
	not ingress_rule_restricted_to_agent_sandbox_system(rule)

	violation := {
		"policy": "agentgateway-admin-must-be-isolated",
		"resource": resource_ref(resource.document),
		"path": sprintf("spec.ingress[%d]", [rule_index]),
		"message": "NetworkPolicy/agentgateway-ingress must not expose admin port 15000 (or rules without explicit ports) outside namespace agent-sandbox-system",
	}
}

violations contains violation if {
	agent_sandbox_scope
	resource := input.resources[_]
	agentgateway_deployment(resource.document)
	pod := pod_spec(resource.document)
	object.get(pod, "automountServiceAccountToken", true) != false

	violation := {
		"policy": "agentgateway-must-be-hardened",
		"resource": resource_ref(resource.document),
		"path": "spec.template.spec.automountServiceAccountToken",
		"message": "Deployment/agentgateway must set automountServiceAccountToken to false",
	}
}

violations contains violation if {
	agent_sandbox_scope
	resource := input.resources[_]
	agentgateway_deployment(resource.document)
	pod_security := object.get(pod_spec(resource.document), "securityContext", {})
	object.get(pod_security, "runAsNonRoot", false) != true

	violation := {
		"policy": "agentgateway-must-be-hardened",
		"resource": resource_ref(resource.document),
		"path": "spec.template.spec.securityContext.runAsNonRoot",
		"message": "Deployment/agentgateway must set securityContext.runAsNonRoot to true",
	}
}

violations contains violation if {
	agent_sandbox_scope
	resource := input.resources[_]
	agentgateway_deployment(resource.document)
	count(pod_spec_containers(resource.document)) == 0

	violation := {
		"policy": "agentgateway-must-be-hardened",
		"resource": resource_ref(resource.document),
		"path": "spec.template.spec.containers",
		"message": "Deployment/agentgateway must define at least one hardened container",
	}
}

violations contains violation if {
	agent_sandbox_scope
	resource := input.resources[_]
	agentgateway_deployment(resource.document)
	container := pod_spec_containers(resource.document)[index]
	container_security := object.get(container, "securityContext", {})
	object.get(container_security, "readOnlyRootFilesystem", false) != true

	violation := {
		"policy": "agentgateway-must-be-hardened",
		"resource": resource_ref(resource.document),
		"path": sprintf("spec.template.spec.containers[%d].securityContext.readOnlyRootFilesystem", [index]),
		"message": "Deployment/agentgateway container must set securityContext.readOnlyRootFilesystem to true",
	}
}

violations contains violation if {
	agent_sandbox_scope
	resource := input.resources[_]
	agentgateway_deployment(resource.document)
	container := pod_spec_containers(resource.document)[index]
	container_security := object.get(container, "securityContext", {})
	object.get(container_security, "allowPrivilegeEscalation", true) != false

	violation := {
		"policy": "agentgateway-must-be-hardened",
		"resource": resource_ref(resource.document),
		"path": sprintf("spec.template.spec.containers[%d].securityContext.allowPrivilegeEscalation", [index]),
		"message": "Deployment/agentgateway container must set securityContext.allowPrivilegeEscalation to false",
	}
}

violations contains violation if {
	agent_sandbox_scope
	resource := input.resources[_]
	agentgateway_deployment(resource.document)
	container := pod_spec_init_containers(resource.document)[index]
	container_security := object.get(container, "securityContext", {})
	object.get(container_security, "readOnlyRootFilesystem", false) != true

	violation := {
		"policy": "agentgateway-must-be-hardened",
		"resource": resource_ref(resource.document),
		"path": sprintf("spec.template.spec.initContainers[%d].securityContext.readOnlyRootFilesystem", [index]),
		"message": "Deployment/agentgateway initContainer must set securityContext.readOnlyRootFilesystem to true",
	}
}

violations contains violation if {
	agent_sandbox_scope
	resource := input.resources[_]
	agentgateway_deployment(resource.document)
	container := pod_spec_init_containers(resource.document)[index]
	container_security := object.get(container, "securityContext", {})
	object.get(container_security, "allowPrivilegeEscalation", true) != false

	violation := {
		"policy": "agentgateway-must-be-hardened",
		"resource": resource_ref(resource.document),
		"path": sprintf("spec.template.spec.initContainers[%d].securityContext.allowPrivilegeEscalation", [index]),
		"message": "Deployment/agentgateway initContainer must set securityContext.allowPrivilegeEscalation to false",
	}
}

violations contains violation if {
	agent_sandbox_scope
	not credential_broker_deployment_exists

	violation := {
		"policy": "credential-broker-must-be-hardened",
		"resource": "apps/Deployment/proxy/credential-broker",
		"path": "spec.template.spec",
		"message": "agent-sandbox manifests must include hardened Deployment/credential-broker in namespace proxy",
	}
}

violations contains violation if {
	agent_sandbox_scope
	resource := input.resources[_]
	credential_broker_deployment(resource.document)
	pod_security := object.get(pod_spec(resource.document), "securityContext", {})
	object.get(pod_security, "runAsNonRoot", false) != true

	violation := {
		"policy": "credential-broker-must-be-hardened",
		"resource": resource_ref(resource.document),
		"path": "spec.template.spec.securityContext.runAsNonRoot",
		"message": "Deployment/credential-broker must set securityContext.runAsNonRoot to true",
	}
}

violations contains violation if {
	agent_sandbox_scope
	resource := input.resources[_]
	credential_broker_deployment(resource.document)
	count(pod_spec_containers(resource.document)) == 0

	violation := {
		"policy": "credential-broker-must-be-hardened",
		"resource": resource_ref(resource.document),
		"path": "spec.template.spec.containers",
		"message": "Deployment/credential-broker must define at least one hardened container",
	}
}

violations contains violation if {
	agent_sandbox_scope
	resource := input.resources[_]
	credential_broker_deployment(resource.document)
	container := pod_spec_containers(resource.document)[index]
	container_security := object.get(container, "securityContext", {})
	object.get(container_security, "readOnlyRootFilesystem", false) != true

	violation := {
		"policy": "credential-broker-must-be-hardened",
		"resource": resource_ref(resource.document),
		"path": sprintf("spec.template.spec.containers[%d].securityContext.readOnlyRootFilesystem", [index]),
		"message": "Deployment/credential-broker container must set securityContext.readOnlyRootFilesystem to true",
	}
}

violations contains violation if {
	agent_sandbox_scope
	resource := input.resources[_]
	credential_broker_deployment(resource.document)
	container := pod_spec_containers(resource.document)[index]
	container_security := object.get(container, "securityContext", {})
	object.get(container_security, "allowPrivilegeEscalation", true) != false

	violation := {
		"policy": "credential-broker-must-be-hardened",
		"resource": resource_ref(resource.document),
		"path": sprintf("spec.template.spec.containers[%d].securityContext.allowPrivilegeEscalation", [index]),
		"message": "Deployment/credential-broker container must set securityContext.allowPrivilegeEscalation to false",
	}
}

violations contains violation if {
	agent_sandbox_scope
	not credential_broker_ingress_networkpolicy_exists

	violation := {
		"policy": "credential-broker-must-be-isolated",
		"resource": "networking.k8s.io/NetworkPolicy/proxy/credential-broker-ingress",
		"path": "spec.ingress",
		"message": "agent-sandbox manifests must include NetworkPolicy/credential-broker-ingress in namespace proxy with Ingress policyType isolating ports 9001 and 9002",
	}
}

violations contains violation if {
	agent_sandbox_scope
	resource := input.resources[_]
	credential_broker_ingress_networkpolicy(resource.document)
	rule := object.get(object.get(resource.document, "spec", {}), "ingress", [])[rule_index]
	ingress_rule_allows_port(rule, 9002, "admin")
	not ingress_rule_restricted_to_agent_sandbox_system(rule)

	violation := {
		"policy": "credential-broker-must-be-isolated",
		"resource": resource_ref(resource.document),
		"path": sprintf("spec.ingress[%d]", [rule_index]),
		"message": "NetworkPolicy/credential-broker-ingress must restrict admin port 9002 (and rules without explicit ports) strictly to namespace agent-sandbox-system",
	}
}

violations contains violation if {
	agent_sandbox_scope
	resource := input.resources[_]
	credential_broker_ingress_networkpolicy(resource.document)
	rule := object.get(object.get(resource.document, "spec", {}), "ingress", [])[rule_index]
	ingress_rule_allows_port(rule, 9001, "grpc")
	not ingress_rule_restricted_to_agentgateway(rule)

	violation := {
		"policy": "credential-broker-must-be-isolated",
		"resource": resource_ref(resource.document),
		"path": sprintf("spec.ingress[%d]", [rule_index]),
		"message": "NetworkPolicy/credential-broker-ingress must restrict extAuthz port 9001 strictly to app=agentgateway in namespace proxy",
	}
}

violations contains violation if {
	agent_sandbox_scope
	resource := input.resources[_]
	sandbox_warmpool(resource.document)
	template_name := sandbox_warmpool_template_ref_name(resource.document)
	not sandbox_template_exists(resource_namespace(resource.document), template_name)

	violation := {
		"policy": "sandbox-warmpool-must-reference-existing-template",
		"resource": resource_ref(resource.document),
		"path": "spec.sandboxTemplateRef.name",
		"message": sprintf("SandboxWarmPool must reference an existing SandboxTemplate in namespace %s (got %q)", [resource_namespace(resource.document), template_name]),
	}
}

violations contains violation if {
	resource := input.resources[_]
	object.get(resource.document, "kind", "") == "ClusterRoleBinding"
	subject := object.get(resource.document, "subjects", [])[index]
	sandbox_control_service_account_subject(subject)

	violation := {
		"policy": "sandbox-control-rbac-must-be-namespace-scoped",
		"resource": resource_ref(resource.document),
		"path": sprintf("subjects[%d]", [index]),
		"message": "ServiceAccount/sandbox-control must not be bound via a ClusterRoleBinding",
	}
}

violations contains violation if {
	resource := input.resources[_]
	object.get(resource.document, "kind", "") == "RoleBinding"
	not (resource_namespace(resource.document) in {"sandbox", "agent-sandbox-system"})
	subject := object.get(resource.document, "subjects", [])[index]
	sandbox_control_service_account_subject(subject)

	violation := {
		"policy": "sandbox-control-rbac-must-be-namespace-scoped",
		"resource": resource_ref(resource.document),
		"path": sprintf("subjects[%d]", [index]),
		"message": "RoleBinding for ServiceAccount/sandbox-control must be in namespace sandbox or agent-sandbox-system",
	}
}

violations contains violation if {
	resource := input.resources[_]
	sandbox_control_role(resource.document)
	resource_namespace(resource.document) == "agent-sandbox-system"
	rule := object.get(resource.document, "rules", [])[rule_index]
	res := object.get(rule, "resources", [])[_]
	not (res in {"cronjobs", "jobs"})

	violation := {
		"policy": "sandbox-control-rbac-must-be-namespace-scoped",
		"resource": resource_ref(resource.document),
		"path": sprintf("rules[%d].resources", [rule_index]),
		"message": sprintf("Role for sandbox-control in agent-sandbox-system may only grant cronjobs/jobs access, got %q", [res]),
	}
}

violations contains violation if {
	resource := input.resources[_]
	sandbox_control_role(resource.document)
	rule := object.get(resource.document, "rules", [])[rule_index]
	forbidden := object.get(rule, "resources", [])[_]
	forbidden in {"secrets", "configmaps", "pods/exec", "*"}

	violation := {
		"policy": "sandbox-control-rbac-must-be-namespace-scoped",
		"resource": resource_ref(resource.document),
		"path": sprintf("rules[%d].resources", [rule_index]),
		"message": sprintf("Role for sandbox-control must not grant access to %q", [forbidden]),
	}
}

violations contains violation if {
	resource := input.resources[_]
	sandbox_control_role(resource.document)
	rule := object.get(resource.document, "rules", [])[rule_index]
	object.get(rule, "apiGroups", [])[_] == "*"

	violation := {
		"policy": "sandbox-control-rbac-must-be-namespace-scoped",
		"resource": resource_ref(resource.document),
		"path": sprintf("rules[%d].apiGroups", [rule_index]),
		"message": "Role for sandbox-control must not use wildcard apiGroups",
	}
}

violations contains violation if {
	resource := input.resources[_]
	sandbox_control_role(resource.document)
	rule := object.get(resource.document, "rules", [])[rule_index]
	object.get(rule, "verbs", [])[_] == "*"

	violation := {
		"policy": "sandbox-control-rbac-must-be-namespace-scoped",
		"resource": resource_ref(resource.document),
		"path": sprintf("rules[%d].verbs", [rule_index]),
		"message": "Role for sandbox-control must not use wildcard verbs",
	}
}

violations contains violation if {
	resource := input.resources[_]
	sandbox_persistent_template(resource.document)
	not sandbox_persistent_template_has_ceph_workspace_vct(resource.document)

	violation := {
		"policy": "sandbox-persistent-template-must-use-ceph-block",
		"resource": resource_ref(resource.document),
		"path": "spec.volumeClaimTemplates",
		"message": "SandboxTemplate/pi-persistent must define a workspace volumeClaimTemplate with storageClassName rook-ceph-block and ReadWriteOnce access mode",
	}
}

agent_sandbox_scope if {
	object.get(object.get(input, "context", {}), "policyScope", "") == "agent-sandbox"
}

agent_sandbox_scope if {
	object.get(object.get(input, "context", {}), "scope", "") == "agent-sandbox"
}

sandbox_template(document) if {
	object.get(document, "kind", "") == "SandboxTemplate"
}

sandbox_template_pod_spec(document) := object.get(
	object.get(object.get(document, "spec", {}), "podTemplate", {}),
	"spec",
	{},
)

sandbox_template_containers(document) := object.get(sandbox_template_pod_spec(document), "containers", [])

sandbox_template_init_containers(document) := object.get(sandbox_template_pod_spec(document), "initContainers", [])

sandbox_template_image_pinned(image) if {
	image != ""
	not uses_latest_tag(image)
	has_valid_sha256_digest(image)
}

sandbox_default_deny_networkpolicy_exists if {
	resource := input.resources[_]
	document := resource.document
	object.get(document, "kind", "") == "NetworkPolicy"
	resource_namespace(document) == "sandbox"
	resource_name(document) == "sandbox-default-deny"
	policy_types := object.get(object.get(document, "spec", {}), "policyTypes", [])
	policy_types[_] == "Ingress"
	policy_types[_] == "Egress"
}

agentgateway_deployment(document) if {
	object.get(document, "kind", "") == "Deployment"
	resource_namespace(document) == "proxy"
	resource_name(document) == "agentgateway"
}

agentgateway_deployment_exists if {
	resource := input.resources[_]
	agentgateway_deployment(resource.document)
}

agentgateway_ingress_networkpolicy(document) if {
	object.get(document, "kind", "") == "NetworkPolicy"
	resource_namespace(document) == "proxy"
	resource_name(document) == "agentgateway-ingress"
}

agentgateway_ingress_networkpolicy_exists if {
	resource := input.resources[_]
	document := resource.document
	agentgateway_ingress_networkpolicy(document)
	spec := object.get(document, "spec", {})
	object.get(object.get(object.get(spec, "podSelector", {}), "matchLabels", {}), "app", "") == "agentgateway"
	object.get(spec, "policyTypes", [])[_] == "Ingress"
}

credential_broker_deployment(document) if {
	object.get(document, "kind", "") == "Deployment"
	resource_namespace(document) == "proxy"
	resource_name(document) == "credential-broker"
}

credential_broker_deployment_exists if {
	resource := input.resources[_]
	credential_broker_deployment(resource.document)
}

credential_broker_ingress_networkpolicy(document) if {
	object.get(document, "kind", "") == "NetworkPolicy"
	resource_namespace(document) == "proxy"
	resource_name(document) == "credential-broker-ingress"
}

credential_broker_ingress_networkpolicy_exists if {
	resource := input.resources[_]
	document := resource.document
	credential_broker_ingress_networkpolicy(document)
	spec := object.get(document, "spec", {})
	object.get(object.get(object.get(spec, "podSelector", {}), "matchLabels", {}), "app", "") == "credential-broker"
	object.get(spec, "policyTypes", [])[_] == "Ingress"
}

ingress_rule_allows_port(rule, target_port, target_name) if {
	ports := object.get(rule, "ports", [])
	count(ports) == 0
}

ingress_rule_allows_port(rule, target_port, target_name) if {
	port := object.get(rule, "ports", [])[_]
	object.get(port, "port", null) == null
}

ingress_rule_allows_port(rule, target_port, target_name) if {
	port := object.get(rule, "ports", [])[_]
	object.get(port, "port", null) in {target_port, target_name}
}

ingress_rule_allows_port(rule, target_port, target_name) if {
	port := object.get(rule, "ports", [])[_]
	start := object.get(port, "port", 0)
	end := object.get(port, "endPort", 0)
	is_number(start)
	is_number(end)
	start <= target_port
	target_port <= end
}

ingress_rule_restricted_to_agent_sandbox_system(rule) if {
	peers := object.get(rule, "from", [])
	count(peers) > 0
	every peer in peers {
		peer_is_agent_sandbox_system_namespace(peer)
	}
}

peer_is_agent_sandbox_system_namespace(peer) if {
	ns_selector := object.get(peer, "namespaceSelector", {})
	match_labels := object.get(ns_selector, "matchLabels", {})
	object.get(match_labels, "kubernetes.io/metadata.name", "") == "agent-sandbox-system"
}

ingress_rule_restricted_to_agentgateway(rule) if {
	peers := object.get(rule, "from", [])
	count(peers) > 0
	every peer in peers {
		peer_is_agentgateway_pod(peer)
	}
}

peer_is_agentgateway_pod(peer) if {
	ns_selector := object.get(peer, "namespaceSelector", {})
	ns_labels := object.get(ns_selector, "matchLabels", {})
	object.get(ns_labels, "kubernetes.io/metadata.name", "") == "proxy"
	pod_selector := object.get(peer, "podSelector", {})
	pod_labels := object.get(pod_selector, "matchLabels", {})
	object.get(pod_labels, "app", "") == "agentgateway"
}

sandbox_warmpool(document) if {
	object.get(document, "kind", "") == "SandboxWarmPool"
}

sandbox_warmpool_template_ref_name(document) := object.get(
	object.get(object.get(document, "spec", {}), "sandboxTemplateRef", {}),
	"name",
	"",
)

sandbox_template_exists(namespace, name) if {
	name != ""
	resource := input.resources[_]
	sandbox_template(resource.document)
	resource_namespace(resource.document) == namespace
	resource_name(resource.document) == name
}

sandbox_control_service_account_subject(subject) if {
	object.get(subject, "kind", "") == "ServiceAccount"
	object.get(subject, "name", "") == "sandbox-control"
}

sandbox_control_role(document) if {
	object.get(document, "kind", "") == "Role"
	resource_name(document) == "sandbox-control"
}

sandbox_control_role(document) if {
	object.get(document, "kind", "") == "Role"
	binding := input.resources[_].document
	object.get(binding, "kind", "") == "RoleBinding"
	resource_namespace(binding) == resource_namespace(document)
	role_ref := object.get(binding, "roleRef", {})
	object.get(role_ref, "kind", "") == "Role"
	object.get(role_ref, "name", "") == resource_name(document)
	subject := object.get(binding, "subjects", [])[_]
	sandbox_control_service_account_subject(subject)
}

sandbox_persistent_template(document) if {
	sandbox_template(document)
	resource_namespace(document) == "sandbox"
	resource_name(document) == "pi-persistent"
}

sandbox_persistent_template_has_ceph_workspace_vct(document) if {
	vct := object.get(object.get(document, "spec", {}), "volumeClaimTemplates", [])[_]
	object.get(object.get(vct, "metadata", {}), "name", "") == "workspace"
	vct_spec := object.get(vct, "spec", {})
	object.get(vct_spec, "storageClassName", "") == "rook-ceph-block"
	object.get(vct_spec, "accessModes", [])[_] == "ReadWriteOnce"
}
