# Scrape config, in the shape the observability module ships its own: a ConfigMap in the monitoring
# namespace whose file is a complete `scrape_configs` document. That module's otel-collectors job
# looks only at its own namespace, so it will not find the gateway; this adds a job beside it. A
# Prometheus that globs both files with `scrape_config_files` picks up either module on its own.
#
# The file is not named scrape.yaml like that one, so both can be projected into one directory.

resource "kubernetes_config_map_v1" "scrape" {
  metadata {
    name      = "prometheus-scrape-switchyard"
    namespace = var.monitoring_namespace
    labels    = local.common_labels
  }
  data = {
    "switchyard.yaml" = yamlencode({
      scrape_configs = [{
        job_name              = "switchyard"
        scrape_interval       = var.scrape_interval
        metrics_path          = "/metrics"
        kubernetes_sd_configs = [{ role = "pod", namespaces = { names = [var.namespace] } }]
        relabel_configs = [
          { source_labels = ["__meta_kubernetes_pod_label_app_kubernetes_io_name"], regex = local.name, action = "keep" },
          { source_labels = ["__meta_kubernetes_pod_container_port_name"], regex = "http", action = "keep" },
          { source_labels = ["__meta_kubernetes_namespace"], target_label = "namespace" },
          { source_labels = ["__meta_kubernetes_pod_name"], target_label = "pod" },
        ]
      }]
    })
  }
}
