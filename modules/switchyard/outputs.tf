output "service_name" {
  description = "Name of the Kubernetes Service in front of the gateway."
  value       = kubernetes_service_v1.switchyard.metadata[0].name
}

output "endpoint" {
  description = "In-cluster base URL of the gateway."
  value       = "http://${local.name}.${var.namespace}.svc.cluster.local:${local.port}"
}

output "openai_base_url" {
  description = "Base URL to give an OpenAI-compatible client. The endpoint does not stream; POST /v1/chat does."
  value       = "http://${local.name}.${var.namespace}.svc.cluster.local:${local.port}/v1"
}

output "dashboard_config_maps" {
  description = "Names of the Grafana dashboard ConfigMaps, in the monitoring namespace."
  value       = [for cm in kubernetes_config_map_v1.dashboard : cm.metadata[0].name]
}
