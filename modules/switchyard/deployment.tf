locals {
  # v0.2.0 cannot be started with its load generator off: SWITCHYARD_RPS=0 is read as "unset" and
  # becomes 12, and any positive rate, however small, still fires every two seconds. Only the admin
  # API can pause it, so when no synthetic traffic is wanted the pod starts at a rate that sends
  # nothing for two seconds and a postStart hook pauses it inside that window. At most one synthetic
  # request gets out per pod start. The hook failing kills the container, which is the right way
  # round: the alternative is a gateway quietly sending billable traffic.
  synthetic_paused  = var.synthetic_rps == 0
  startup_rps       = local.synthetic_paused ? "0.000001" : tostring(var.synthetic_rps)
  pause_load_script = <<-EOT
    i=0
    until wget -q -T 2 -O /dev/null --header 'content-type: application/json' \
      --post-data '{"rps":0}' http://127.0.0.1:${local.port}/admin/traffic; do
      i=$((i+1))
      [ "$i" -ge 50 ] && exit 1
      sleep 0.1
    done
  EOT

  env = merge(
    {
      SWITCHYARD_POLICY = var.routing_policy
      SWITCHYARD_RPS    = local.startup_rps
    },
    local.upstreams_enabled ? { SWITCHYARD_UPSTREAMS = "@/etc/switchyard/upstreams/upstreams.json" } : {},
    var.otlp_http_endpoint == null ? {} : { OTEL_EXPORTER_OTLP_ENDPOINT = var.otlp_http_endpoint },
    var.extra_env,
  )

  secret_env    = var.external_secret.enabled ? keys(var.external_secret.keys) : []
  required_keys = distinct([for u in var.upstreams : u.api_key_env if u.api_key_env != null])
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
        # The gateway reads its upstreams once, at start. Without this a config change would update
        # the ConfigMap and leave every running pod routing on the old one.
        annotations = { "checksum/upstreams" = sha256(local.upstreams_json) }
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
            dynamic "post_start" {
              for_each = local.synthetic_paused ? [1] : []
              content {
                exec { command = ["/bin/sh", "-c", local.pause_load_script] }
              }
            }
            # Endpoint removal and SIGTERM race. Waiting first lets the Service stop sending before
            # the listener closes; the gateway then gives open streams ten seconds to finish.
            pre_stop {
              exec { command = ["sleep", "5"] }
            }
          }

          dynamic "volume_mount" {
            for_each = kubernetes_config_map_v1.upstreams
            content {
              name       = "upstreams"
              mount_path = "/etc/switchyard/upstreams"
              read_only  = true
            }
          }
        }

        dynamic "volume" {
          for_each = kubernetes_config_map_v1.upstreams
          content {
            name = "upstreams"
            config_map { name = volume.value.metadata[0].name }
          }
        }
      }
    }
  }

  lifecycle {
    precondition {
      condition     = length(setsubtract(local.required_keys, local.secret_env)) == 0
      error_message = "Every upstream api_key_env must be a key of external_secret.keys with external_secret.enabled = true, or the gateway refuses to start."
    }
    precondition {
      condition     = local.synthetic_paused || length(local.required_keys) == 0
      error_message = "synthetic_rps must be 0 when an upstream has an api_key_env: synthetic traffic would be sent to, and billed by, a real provider."
    }
  }

  depends_on = [kubernetes_manifest.provider_keys]
}
