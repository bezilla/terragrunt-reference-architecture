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
    condition     = length(kubernetes_manifest.provider_keys) == 0 && length(kubernetes_config_map_v1.config) == 0
    error_message = "With nothing configured there must be no ExternalSecret: a first plan has to work before the operator's CRDs exist."
  }
  assert {
    condition     = kubernetes_service_v1.switchyard.spec[0].type == "ClusterIP"
    error_message = "Nothing protects /admin, so the gateway must never be exposed outside the cluster."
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

run "synthetic_traffic_is_off_by_default" {
  command = plan
  assert {
    condition     = one([for e in kubernetes_deployment_v1.switchyard.spec[0].template[0].spec[0].container[0].env : e.value if e.name == "SWITCHYARD_RPS"]) == "0"
    error_message = "SWITCHYARD_RPS must be set to 0 explicitly: left out, the gateway generates traffic."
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
    condition     = !can(regex("null", kubernetes_config_map_v1.config[0].data["upstreams.json"]))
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

run "prices_go_in_the_pricing_file_and_not_on_the_upstream" {
  command = plan
  variables {
    upstreams = [
      { name = "hosted", base_url = "https://llm.example.com/v1", model = "example-model", rates = { prompt_usd_per_mtok = 1, completion_usd_per_mtok = 4 } },
      { name = "unpriced", base_url = "https://llm.example.com/v1", model = "other-model" },
    ]
  }
  assert {
    condition     = !strcontains(kubernetes_config_map_v1.config[0].data["upstreams.json"], "rates")
    error_message = "The gateway refuses to start on an upstream that carries rates."
  }
  assert {
    condition     = kubernetes_config_map_v1.config[0].data["pricing.json"] == jsonencode([{ provider = "hosted", model = "example-model", prompt_usd_per_mtok = 1, completion_usd_per_mtok = 4 }])
    error_message = "Each priced upstream must have one pricing entry, and an unpriced one must not be reported as free."
  }
  assert {
    condition = alltrue([
      for e in kubernetes_deployment_v1.switchyard.spec[0].template[0].spec[0].container[0].env :
      contains(keys(kubernetes_config_map_v1.config[0].data), trimprefix(e.value, "@${kubernetes_deployment_v1.switchyard.spec[0].template[0].spec[0].container[0].volume_mount[0].mount_path}/"))
      if contains(["SWITCHYARD_UPSTREAMS", "SWITCHYARD_PRICING"], e.name)
    ])
    error_message = "Each config variable must point at a file the ConfigMap holds, at the path it is mounted on."
  }
}

run "gateway_keys_and_budgets_are_rendered" {
  command = plan
  variables {
    accounts = {
      require_key = true
      keys        = [{ name = "plan-review", team = "platform", key_env = "PLAN_REVIEW_KEY" }]
      budgets     = [{ key = "plan-review", limit_usd = 5, period = "24h", action = "reject", warn_at = 0.8 }]
    }
    external_secret = { enabled = true, keys = { PLAN_REVIEW_KEY = { remote_key = "staging/switchyard/gateway-keys" } } }
  }
  assert {
    condition = kubernetes_config_map_v1.config[0].data["accounts.json"] == jsonencode({
      require_key = true
      keys        = [{ name = "plan-review", team = "platform", key_env = "PLAN_REVIEW_KEY" }]
      budgets     = [{ key = "plan-review", limit_usd = 5, period = "24h", action = "reject", warn_at = 0.8 }]
    })
    error_message = "accounts must reach the gateway as given, with unset fields left out."
  }
}

run "a_gateway_key_nobody_supplies_is_refused" {
  command = plan
  variables {
    accounts = { keys = [{ name = "plan-review", team = "platform", key_env = "PLAN_REVIEW_KEY" }] }
  }
  expect_failures = [kubernetes_deployment_v1.switchyard]
}

run "an_enforced_budget_needs_every_upstream_priced" {
  command = plan
  variables {
    upstreams = [{ name = "hosted", base_url = "https://llm.example.com/v1", model = "example-model" }]
    accounts = {
      require_key = true
      keys        = [{ name = "plan-review", team = "platform", sha256 = "00000000000000000000000000000000000000000000000000000000000000aa" }]
      budgets     = [{ team = "platform", limit_usd = 5, period = "month", action = "reject" }]
    }
  }
  expect_failures = [kubernetes_deployment_v1.switchyard]
}

run "a_raw_key_does_not_pass_as_a_hash" {
  command = plan
  variables {
    accounts = { keys = [{ name = "plan-review", team = "platform", sha256 = "not-a-hash" }] }
  }
  expect_failures = [var.accounts]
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
    condition     = length(kubernetes_config_map_v1.dashboard) == length(fileset("./dashboards", "*.json")) && length(setsubtract(["switchyard.json", "ai-spend.json"], keys(kubernetes_config_map_v1.dashboard))) == 0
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
    condition     = alltrue([for file, cm in kubernetes_config_map_v1.dashboard : strcontains(cm.data[file], "\"platform-prometheus\"")])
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
