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

  upstreams_enabled = length(var.upstreams) > 0

  # Unset fields are dropped rather than sent as null, so the gateway applies its own defaults.
  upstreams_json = jsonencode([
    for u in var.upstreams : { for k, v in u : k => v if v != null }
  ])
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

resource "kubernetes_config_map_v1" "upstreams" {
  count = local.upstreams_enabled ? 1 : 0

  metadata {
    name      = "switchyard-upstreams"
    namespace = var.namespace
    labels    = local.common_labels
  }
  data = { "upstreams.json" = local.upstreams_json }
}

resource "kubernetes_service_v1" "switchyard" {
  metadata {
    name      = local.name
    namespace = var.namespace
    labels    = local.common_labels
  }
  spec {
    # Never a LoadBalancer. /admin/* is unauthenticated and shares this port.
    type     = "ClusterIP"
    selector = local.selector_labels
    port {
      name        = "http"
      port        = local.port
      target_port = "http"
    }
  }
}

# The gateway has no authentication, and /admin/inject can break providers on request, so who can
# open a connection is the only access control there is. A NetworkPolicy works on ports, not paths:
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
