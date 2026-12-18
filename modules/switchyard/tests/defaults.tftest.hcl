# Plan-mode tests with a mocked kubernetes provider: no cluster, no apply. Rendered JSON/YAML comes
# from module locals, so the assertions exercise the real config rather than a mocked value.

mock_provider "kubernetes" {}

variables {
  environment = "staging"
  image       = "registry.example.com/platform/switchyard:test"
}

run "defaults_need_no_keys_and_no_operator" {
  command = plan
  assert {
    condition     = length(kubernetes_manifest.provider_keys) == 0 && length(kubernetes_config_map_v1.upstreams) == 0
    error_message = "With no upstreams there must be no ExternalSecret: a first plan has to work before the operator's CRDs exist."
  }
  assert {
    condition     = kubernetes_service_v1.switchyard.spec[0].type == "ClusterIP"
    error_message = "The gateway is unauthenticated and must never be exposed outside the cluster."
  }
}

run "pod_is_hardened" {
  command = plan
  assert {
    condition = alltrue([
      kubernetes_deployment_v1.switchyard.spec[0].template[0].spec[0].security_context[0].run_as_non_root,
      kubernetes_deployment_v1.switchyard.spec[0].template[0].spec[0].security_context[0].seccomp_profile[0].type == "RuntimeDefault",
      kubernetes_deployment_v1.switchyard.spec[0].template[0].spec[0].container[0].security_context[0].read_only_root_filesystem,
      !kubernetes_deployment_v1.switchyard.spec[0].template[0].spec[0].container[0].security_context[0].allow_privilege_escalation,
      contains(kubernetes_deployment_v1.switchyard.spec[0].template[0].spec[0].container[0].security_context[0].capabilities[0].drop, "ALL"),
      !kubernetes_deployment_v1.switchyard.spec[0].template[0].spec[0].automount_service_account_token,
    ])
    error_message = "The pod must satisfy the restricted Pod Security Standard and mount no API token."
  }
  assert {
    condition = alltrue([
      kubernetes_deployment_v1.switchyard.spec[0].template[0].spec[0].container[0].liveness_probe[0].http_get[0].path == "/healthz",
      kubernetes_deployment_v1.switchyard.spec[0].template[0].spec[0].container[0].readiness_probe[0].http_get[0].path == "/readyz",
    ])
    error_message = "Liveness must be /healthz (process up) and readiness /readyz (a provider can serve), not the other way round."
  }
}

run "synthetic_traffic_is_paused_by_default" {
  command = plan
  assert {
    condition     = length(kubernetes_deployment_v1.switchyard.spec[0].template[0].spec[0].container[0].lifecycle[0].post_start) == 1
    error_message = "The load generator cannot be started at zero, so the default must pause it through the admin API."
  }
  assert {
    condition     = !contains(["0", ""], one([for e in kubernetes_deployment_v1.switchyard.spec[0].template[0].spec[0].container[0].env : e.value if e.name == "SWITCHYARD_RPS"]))
    error_message = "SWITCHYARD_RPS=0 means 12 requests per second to the gateway; it must never be what the pod starts with."
  }
}

run "synthetic_traffic_can_be_turned_on_for_a_demo" {
  command = plan
  variables {
    synthetic_rps = 10
  }
  assert {
    condition     = length(kubernetes_deployment_v1.switchyard.spec[0].template[0].spec[0].container[0].lifecycle[0].post_start) == 0
    error_message = "Asking for synthetic traffic must not also install the hook that pauses it."
  }
}

run "synthetic_traffic_is_refused_with_a_billable_upstream" {
  command = plan
  variables {
    synthetic_rps   = 10
    upstreams       = [{ name = "hosted", base_url = "https://llm.example.com/v1", model = "example-model", api_key_env = "HOSTED_API_KEY" }]
    external_secret = { enabled = true, keys = { HOSTED_API_KEY = { remote_key = "staging/switchyard/provider-keys" } } }
  }
  expect_failures = [kubernetes_deployment_v1.switchyard]
}

run "keys_are_passed_by_reference_only" {
  command = plan
  variables {
    upstreams = [{ name = "hosted", base_url = "https://llm.example.com/v1", model = "example-model", api_key_env = "HOSTED_API_KEY" }]
    external_secret = {
      enabled = true
      keys    = { HOSTED_API_KEY = { remote_key = "staging/switchyard/provider-keys", property = "hosted" } }
    }
  }
  assert {
    condition = alltrue([
      kubernetes_manifest.provider_keys[0].manifest.kind == "ExternalSecret",
      kubernetes_manifest.provider_keys[0].manifest.spec.secretStoreRef.name == "aws-secrets-manager",
      kubernetes_manifest.provider_keys[0].manifest.spec.data[0].remoteRef.key == "staging/switchyard/provider-keys",
      kubernetes_manifest.provider_keys[0].manifest.spec.data[0].remoteRef.property == "hosted",
    ])
    error_message = "The ExternalSecret must point at the named Secrets Manager entry."
  }
  assert {
    condition = one([
      for e in kubernetes_deployment_v1.switchyard.spec[0].template[0].spec[0].container[0].env :
      e.value_from[0].secret_key_ref[0].name if e.name == "HOSTED_API_KEY"
    ]) == kubernetes_manifest.provider_keys[0].manifest.spec.target.name
    error_message = "The pod must read the key from the Secret the ExternalSecret produces."
  }
  assert {
    condition     = !can(regex("null", kubernetes_config_map_v1.upstreams[0].data["upstreams.json"]))
    error_message = "Unset upstream fields must be omitted: the gateway rejects a null duration."
  }
}

run "an_upstream_key_nobody_supplies_is_refused" {
  command = plan
  variables {
    upstreams = [{ name = "hosted", base_url = "https://llm.example.com/v1", model = "example-model", api_key_env = "HOSTED_API_KEY" }]
  }
  expect_failures = [kubernetes_deployment_v1.switchyard]
}

run "a_key_is_never_sent_in_plaintext" {
  command = plan
  variables {
    upstreams       = [{ name = "hosted", base_url = "http://llm.example.com/v1", model = "example-model", api_key_env = "HOSTED_API_KEY" }]
    external_secret = { enabled = true, keys = { HOSTED_API_KEY = { remote_key = "staging/switchyard/provider-keys" } } }
  }
  expect_failures = [var.upstreams]
}

run "a_simulated_provider_name_cannot_be_reused" {
  command = plan
  variables {
    upstreams = [{ name = "apex", base_url = "https://llm.example.com/v1", model = "example-model" }]
  }
  expect_failures = [var.upstreams]
}

run "an_unpinned_image_is_refused" {
  command = plan
  variables {
    image = "registry.example.com/platform/switchyard:latest"
  }
  expect_failures = [var.image]
}

run "scrape_config_finds_the_pods_this_module_creates" {
  command = plan
  assert {
    condition = alltrue([
      kubernetes_config_map_v1.scrape.metadata[0].namespace == "observability",
      yamldecode(kubernetes_config_map_v1.scrape.data["switchyard.yaml"]).scrape_configs[0].kubernetes_sd_configs[0].namespaces.names[0] == kubernetes_deployment_v1.switchyard.metadata[0].namespace,
      yamldecode(kubernetes_config_map_v1.scrape.data["switchyard.yaml"]).scrape_configs[0].relabel_configs[0].regex == kubernetes_deployment_v1.switchyard.spec[0].template[0].metadata[0].labels["app.kubernetes.io/name"],
      yamldecode(kubernetes_config_map_v1.scrape.data["switchyard.yaml"]).scrape_configs[0].relabel_configs[1].regex == kubernetes_deployment_v1.switchyard.spec[0].template[0].spec[0].container[0].port[0].name,
    ])
    error_message = "The relabel rules must keep the pod label and port name the deployment actually uses, or nothing is scraped."
  }
}

run "every_dashboard_file_ships_and_follows_the_datasource" {
  command = plan
  variables {
    grafana_datasource_uid = "platform-prometheus"
  }
  assert {
    condition     = length(kubernetes_config_map_v1.dashboard) == length(fileset("./dashboards", "*.json")) && contains(keys(kubernetes_config_map_v1.dashboard), "switchyard.json")
    error_message = "Every file in dashboards/ must become a ConfigMap."
  }
  assert {
    condition = alltrue([
      for file, cm in kubernetes_config_map_v1.dashboard :
      cm.metadata[0].labels["grafana_dashboard"] == "1" && can(jsondecode(cm.data[file])) && !strcontains(cm.data[file], "switchyard-prom")
    ])
    error_message = "Dashboards must be valid JSON, carry the sidecar label, and not point at the upstream compose stack's datasource."
  }
  assert {
    condition     = strcontains(kubernetes_config_map_v1.dashboard["switchyard.json"].data["switchyard.json"], "\"platform-prometheus\"")
    error_message = "Dashboards must query the configured datasource uid."
  }
}

run "a_single_replica_does_not_block_node_drains" {
  command = plan
  variables {
    replicas = 1
  }
  assert {
    condition     = length(kubernetes_pod_disruption_budget_v1.switchyard) == 0
    error_message = "A budget on one replica either blocks every drain or protects nothing."
  }
}

run "network_policy_admits_only_named_namespaces" {
  command = plan
  variables {
    client_namespaces = ["web"]
  }
  assert {
    condition     = toset(one(one(kubernetes_network_policy_v1.switchyard.spec[0].ingress[0].from[1].namespace_selector).match_expressions).values) == toset(["observability", "web"])
    error_message = "Only the monitoring namespace and the listed clients may reach the gateway from outside its own namespace."
  }
}
