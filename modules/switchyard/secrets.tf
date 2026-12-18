# Provider API keys and gateway keys, by reference.
#
# This module only ever handles the NAME of a secret. An ExternalSecret tells the External Secrets
# Operator which Secrets Manager entry to copy into a Kubernetes Secret, and the pod reads that
# Secret as environment variables. Reading the value with a data source instead would be shorter
# and would write every key into state.
#
# kubernetes_manifest needs the CRD to exist at PLAN time, not just at apply. That is why this is
# off by default: on, it would fail the first plan of a cluster that does not exist yet.

locals {
  provider_keys_secret = "switchyard-provider-keys"
}

resource "kubernetes_manifest" "provider_keys" {
  count = var.external_secret.enabled ? 1 : 0

  manifest = {
    apiVersion = "external-secrets.io/v1"
    kind       = "ExternalSecret"
    metadata = {
      name      = local.provider_keys_secret
      namespace = var.namespace
      labels    = local.common_labels
    }
    spec = {
      refreshInterval = var.external_secret.refresh_interval
      secretStoreRef = {
        name = var.external_secret.store_name
        kind = var.external_secret.store_kind
      }
      target = {
        name           = local.provider_keys_secret
        creationPolicy = "Owner"
      }
      data = [
        for env_name, ref in var.external_secret.keys : {
          secretKey = env_name
          remoteRef = merge({ key = ref.remote_key }, ref.property == null ? {} : { property = ref.property })
        }
      ]
    }
  }
}
