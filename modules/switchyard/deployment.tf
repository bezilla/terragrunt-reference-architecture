locals {
  env = merge(
    {
      SWITCHYARD_POLICY = var.routing_policy
      SWITCHYARD_RPS    = tostring(var.synthetic_rps)
    },
    { for name, file in local.config_files : name => "@/etc/switchyard/config/${file}" },
    var.otlp_http_endpoint == null ? {} : { OTEL_EXPORTER_OTLP_ENDPOINT = var.otlp_http_endpoint },
    var.extra_env,
  )

  secret_env    = var.external_secret.enabled ? keys(var.external_secret.keys) : []
  billable_keys = [for u in var.upstreams : u.api_key_env if u.api_key_env != null]
  gateway_keys  = [for k in var.accounts.keys : k.key_env if k.key_env != null]
}

resource "kubernetes_deployment_v1" "switchyard" {
  metadata {
    name      = local.name
    namespace = var.namespace
    labels    = local.common_labels
  }
  spec {
    replicas = var.replicas
    selector { match_labels = local.selector_labels }

    strategy {
      type = "RollingUpdate"
      rolling_update {
        max_unavailable = "0"
        max_surge       = "1"
      }
    }

    template {
      metadata {
        labels = local.common_labels
        # The gateway reads its config once, at start. Without this a change would update the
        # ConfigMap and leave every running pod on the old upstreams, prices and budgets.
        annotations = { "checksum/config" = sha256(jsonencode(local.config)) }
      }
      spec {
        service_account_name             = kubernetes_service_account_v1.switchyard.metadata[0].name
        automount_service_account_token  = false
        termination_grace_period_seconds = 30

        security_context {
          run_as_non_root = true
          run_as_user     = 10001
          run_as_group    = 10001
          seccomp_profile { type = "RuntimeDefault" }
        }

        topology_spread_constraint {
          max_skew           = 1
          topology_key       = "kubernetes.io/hostname"
          when_unsatisfiable = "ScheduleAnyway"
          label_selector { match_labels = local.selector_labels }
        }
        topology_spread_constraint {
          max_skew           = 1
          topology_key       = "topology.kubernetes.io/zone"
          when_unsatisfiable = "ScheduleAnyway"
          label_selector { match_labels = local.selector_labels }
        }

        container {
          name  = "switchyard"
          image = var.image

          port {
            name           = "http"
            container_port = local.port
          }

          dynamic "env" {
            for_each = local.env
            content {
              name  = env.key
              value = env.value
            }
          }

          # Not optional: a missing key holds the pod in CreateContainerConfigError, which names the
          # secret. The gateway would otherwise exit at start, and a crash loop says less.
          dynamic "env" {
            for_each = toset(local.secret_env)
            content {
              name = env.value
              value_from {
                secret_key_ref {
                  name = local.provider_keys_secret
                  key  = env.value
                }
              }
            }
          }

          resources {
            requests = var.resources.requests
            limits   = var.resources.limits
          }

          security_context {
            run_as_non_root            = true
            allow_privilege_escalation = false
            read_only_root_filesystem  = true
            capabilities { drop = ["ALL"] }
          }

          # Liveness never depends on providers: every upstream being down is not a reason to
          # restart the gateway, and a restart would discard the breaker state that knows it.
          liveness_probe {
            http_get {
              path = "/healthz"
              port = "http"
            }
            period_seconds    = 10
            timeout_seconds   = 3
            failure_threshold = 3
          }

          # Ready means at least one breaker is not open.
          readiness_probe {
            http_get {
              path = "/readyz"
              port = "http"
            }
            period_seconds    = 5
            timeout_seconds   = 3
            failure_threshold = 2
          }

          lifecycle {
            # Endpoint removal and SIGTERM race. Waiting first lets the Service stop sending before
            # the listener closes; the gateway then gives open streams ten seconds to finish.
            pre_stop {
              exec { command = ["sleep", "5"] }
            }
          }

          dynamic "volume_mount" {
            for_each = kubernetes_config_map_v1.config
            content {
              name       = "config"
              mount_path = "/etc/switchyard/config"
              read_only  = true
            }
          }
        }

        dynamic "volume" {
          for_each = kubernetes_config_map_v1.config
          content {
            name = "config"
            config_map { name = volume.value.metadata[0].name }
          }
        }
      }
    }
  }

  lifecycle {
    precondition {
      condition     = length(setsubtract(concat(local.billable_keys, local.gateway_keys), local.secret_env)) == 0
      error_message = "Every upstream api_key_env and accounts key_env must be a key of external_secret.keys with external_secret.enabled = true, or the gateway refuses to start."
    }
    precondition {
      condition     = var.synthetic_rps == 0 || length(local.billable_keys) == 0
      error_message = "synthetic_rps must be 0 when an upstream has an api_key_env: synthetic traffic would be sent to, and billed by, a real provider."
    }
    precondition {
      condition     = !var.accounts.require_key || !contains(var.accounts.budgets[*].action, "reject") || length(local.priced) == length(var.upstreams)
      error_message = "With require_key and a budget that rejects, every upstream needs rates (0 for free): the gateway refuses to start on a limit that cannot count some of the spending."
    }
  }

  depends_on = [kubernetes_manifest.provider_keys]
}
