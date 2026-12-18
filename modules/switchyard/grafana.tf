# Every dashboards/*.json becomes one ConfigMap labelled for the Grafana sidecar, in the monitoring
# namespace because the sidecar watches its own namespace by default. Dropping a file in is all it
# takes to ship another dashboard.
#
# The files are verbatim copies of deploy/grafana/dashboards in the Switchyard repository, so that
# updating one is a copy. Upstream hardcodes its compose stack's datasource uid, and that one token
# is rewritten here. Not templatefile, which the observability module uses on dashboards it owns:
# it would interpret any Grafana ${variable} in a file this repository does not control.

locals {
  upstream_datasource_uid = "switchyard-prom"
  dashboards              = fileset("${path.module}/dashboards", "*.json")
}

resource "kubernetes_config_map_v1" "dashboard" {
  for_each = local.dashboards

  metadata {
    name      = "grafana-dashboard-${trimsuffix(each.value, ".json")}"
    namespace = var.monitoring_namespace
    labels    = merge(local.common_labels, { grafana_dashboard = "1" })
  }
  data = {
    (each.value) = replace(
      file("${path.module}/dashboards/${each.value}"),
      jsonencode(local.upstream_datasource_uid),
      jsonencode(var.grafana_datasource_uid),
    )
  }
}
