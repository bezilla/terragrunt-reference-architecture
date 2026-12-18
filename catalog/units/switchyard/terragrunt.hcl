# Catalog unit: switchyard. Depends on eks for the cluster, on its own namespace, and on observability
# for the namespace its dashboards and scrape config land in and the collector its traces go to.
include "root" {
  path   = find_in_parent_folders("root.hcl")
  expose = true
}

terraform {
  source = "${get_repo_root()}//modules/switchyard"
}

dependency "eks" {
  config_path = "../eks"
  mock_outputs = {
    cluster_name                       = "mock-cluster"
    cluster_endpoint                   = "https://mock.eks.amazonaws.com"
    cluster_certificate_authority_data = "bW9jaw=="
  }
  mock_outputs_allowed_terraform_commands = ["validate", "plan", "init"]
}

dependency "namespace" {
  config_path = "../namespace-switchyard"
  mock_outputs = {
    namespace = "switchyard"
  }
  mock_outputs_allowed_terraform_commands = ["validate", "plan", "init"]
}

dependency "observability" {
  config_path = "../observability"
  mock_outputs = {
    namespace          = "observability"
    otlp_http_endpoint = "otel-gateway.observability.svc.cluster.local:4318"
  }
  mock_outputs_allowed_terraform_commands = ["validate", "plan", "init"]
}

generate "k8s_provider" {
  path      = "provider_k8s.tf"
  if_exists = "overwrite_terragrunt"
  contents  = <<PROV
provider "kubernetes" {
  host                   = "${dependency.eks.outputs.cluster_endpoint}"
  cluster_ca_certificate = base64decode("${dependency.eks.outputs.cluster_certificate_authority_data}")

  # The token comes from the AWS CLI, not from an aws_eks_cluster_auth data source. That data
  # source was the only reason this Kubernetes-only unit needed the AWS provider at all, and it
  # also resolves at plan time and lands a 15-minute token in state. exec fetches one per
  # invocation instead. It needs the `aws` CLI on PATH wherever plan/apply runs.
  exec {
    api_version = "client.authentication.k8s.io/v1beta1"
    command     = "aws"
    args = [
      "eks", "get-token",
      "--cluster-name", "${dependency.eks.outputs.cluster_name}",
      "--region", "${include.root.locals.region}",
    ]
  }
}
PROV
}

# No provider key appears here or in the stack file. external_secret carries Secrets Manager names.
inputs = {
  environment          = include.root.locals.environment
  namespace            = dependency.namespace.outputs.namespace
  monitoring_namespace = dependency.observability.outputs.namespace
  otlp_http_endpoint   = "http://${dependency.observability.outputs.otlp_http_endpoint}"
  image                = values.image
  replicas             = values.replicas
  client_namespaces    = values.client_namespaces
  upstreams            = values.upstreams
  accounts             = values.accounts
  external_secret      = values.external_secret
}
