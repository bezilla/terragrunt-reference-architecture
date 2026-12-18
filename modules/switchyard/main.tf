# Switchyard, an LLM gateway, as an in-cluster workload.
#
# Plain kubernetes_* resources rather than a Helm chart, like every other in-cluster module here:
# upstream publishes no chart, and a chart of our own would put a second templating language
# between a reader and the objects. See docs/adr/0013.

locals {
  name = "switchyard"
  port = 8080

  selector_labels = { "app.kubernetes.io/name" = local.name }

  common_labels = merge({
    "app.kubernetes.io/part-of"     = local.name
    "app.kubernetes.io/managed-by"  = "opentofu"
    "app.kubernetes.io/environment" = var.environment
  }, var.labels, local.selector_labels)

  # The gateway's config files, keyed by the environment variable that points at each. A price is
  # written on the upstream it belongs to and split out here, because the gateway takes prices only
  # from its pricing file and refuses to start on an upstream that still carries one. Unset fields
  # are dropped rather than sent as null, so the gateway applies its own defaults.
  config = merge(
    length(var.upstreams) == 0 ? {} : {
      SWITCHYARD_UPSTREAMS = jsonencode([
        for u in var.upstreams : { for k, v in u : k => v if v != null && k != "rates" }
      ])
    },
    length(local.priced) == 0 ? {} : {
      SWITCHYARD_PRICING = jsonencode([
        for u in local.priced : merge({ provider = u.name, model = u.model }, { for k, v in u.rates : k => v if v != null })
      ])
    },
    !local.accounts_enabled ? {} : {
      SWITCHYARD_ACCOUNTS = jsonencode({
        require_key = var.accounts.require_key
        keys        = [for x in var.accounts.keys : { for k, v in x : k => v if v != null }]
        budgets     = [for x in var.accounts.budgets : { for k, v in x : k => v if v != null }]
      })
    },
  )
  # SWITCHYARD_PRICING => pricing.json
  config_files = { for name in keys(local.config) : name => "${lower(trimprefix(name, "SWITCHYARD_"))}.json" }

  priced           = [for u in var.upstreams : u if u.rates != null]
  accounts_enabled = var.accounts.require_key || length(var.accounts.keys) + length(var.accounts.budgets) > 0
}

# No IAM role is attached, on purpose: the gateway never calls AWS. The External Secrets Operator
# reads Secrets Manager under its own identity, so a compromised gateway pod holds the keys it
# was given and no way to ask for more.
resource "kubernetes_service_account_v1" "switchyard" {
  metadata {
    name      = local.name
    namespace = var.namespace
    labels    = local.common_labels
  }
  automount_service_account_token = false
}

# No credential is in here: provider keys are named by environment variable, and gateway keys are
# that or a hash.
resource "kubernetes_config_map_v1" "config" {
  count = length(local.config) > 0 ? 1 : 0

  metadata {
    name      = "switchyard-config"
    namespace = var.namespace
    labels    = local.common_labels
  }
  data = { for name, file in local.config_files : file => local.config[name] }
}

resource "kubernetes_service_v1" "switchyard" {
  metadata {
    name      = local.name
    namespace = var.namespace
    labels    = local.common_labels
  }
  spec {
    # Never a LoadBalancer. /admin/* shares this port and no gateway key protects it.
    type     = "ClusterIP"
    selector = local.selector_labels
    port {
      name        = "http"
      port        = local.port
      target_port = "http"
    }
  }
}

# Gateway keys cover the inference endpoints and nothing else. /admin/inject can break providers on
# request and /metrics shows what each team spends, so who can open a connection is the only access
# control those have. A NetworkPolicy works on ports, not paths:
# anything allowed to send a prompt, or to scrape /metrics, can also reach /admin.
#
# EKS enforces this only when the VPC CNI's network policy agent is on, which it is not by default.
resource "kubernetes_network_policy_v1" "switchyard" {
  metadata {
    name      = local.name
    namespace = var.namespace
    labels    = local.common_labels
  }
  spec {
    pod_selector { match_labels = local.selector_labels }
    policy_types = ["Ingress"]

    ingress {
      from {
        pod_selector {}
      }
      from {
        namespace_selector {
          match_expressions {
            key      = "kubernetes.io/metadata.name"
            operator = "In"
            values   = distinct(concat([var.monitoring_namespace], var.client_namespaces))
          }
        }
      }
      ports {
        port     = "http"
        protocol = "TCP"
      }
    }
  }
}

# Skipped for a single replica, where the only budget that never blocks a node drain is one that
# protects nothing.
resource "kubernetes_pod_disruption_budget_v1" "switchyard" {
  count = var.replicas > 1 ? 1 : 0

  metadata {
    name      = local.name
    namespace = var.namespace
    labels    = local.common_labels
  }
  spec {
    max_unavailable = "1"
    selector { match_labels = local.selector_labels }
  }
}
