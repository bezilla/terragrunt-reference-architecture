variable "namespace" {
  description = "Kubernetes namespace Switchyard runs in. Must already exist (see the k8s-namespace module)."
  type        = string
  default     = "switchyard"
  nullable    = false
}

variable "environment" {
  description = "Environment name, applied as a label so in-cluster objects filter the same way tagged AWS resources do."
  type        = string
  nullable    = false
}

variable "labels" {
  description = "Additional labels merged onto every object this module creates."
  type        = map(string)
  default     = {}
  nullable    = false
}

variable "image" {
  description = <<-EOT
    Switchyard container image, with a tag or digest. REQUIRED, and deliberately without a default:
    the project publishes no image, so there is nothing honest to default to. Build one from its
    Dockerfile and push it to a registry the cluster can pull from (see the README).
  EOT
  type        = string
  nullable    = false

  validation {
    condition     = can(regex("(:[A-Za-z0-9_][A-Za-z0-9._-]{0,127}|@sha256:[0-9a-f]{64})$", var.image)) && !endswith(var.image, ":latest")
    error_message = "image must carry an explicit tag or a sha256 digest, and the tag must not be latest."
  }
}

variable "replicas" {
  description = <<-EOT
    Number of gateway replicas. Breaker state, the admin API's changes and every max_concurrent cap
    live in one process's memory and are not shared, so N replicas means N independent breakers per
    provider and up to N times each cap. Two survives a node drain; see the README before raising it.
  EOT
  type        = number
  default     = 2
  nullable    = false

  validation {
    condition     = var.replicas >= 1 && floor(var.replicas) == var.replicas
    error_message = "replicas must be a whole number of at least 1."
  }
}

variable "resources" {
  description = "Container resource requests and limits."
  type = object({
    requests = optional(map(string), { cpu = "100m", memory = "64Mi" })
    limits   = optional(map(string), { cpu = "1", memory = "256Mi" })
  })
  default  = {}
  nullable = false
}

variable "routing_policy" {
  description = "Order providers are tried in: failover (by priority) or cost (cheapest first)."
  type        = string
  default     = "failover"
  nullable    = false

  validation {
    condition     = contains(["failover", "cost"], var.routing_policy)
    error_message = "routing_policy must be failover or cost."
  }
}

variable "synthetic_rps" {
  description = <<-EOT
    Requests per second, PER REPLICA, from Switchyard's built-in load generator. 0 (the default)
    sends none, on an image new enough to honour it (see the README). Raise it only to watch the
    dashboards move on simulated providers: the generator routes like any caller, so it is refused
    when an upstream has an API key that could be billed.
  EOT
  type        = number
  default     = 0
  nullable    = false

  validation {
    condition     = var.synthetic_rps >= 0
    error_message = "synthetic_rps must not be negative."
  }
}

variable "upstreams" {
  description = <<-EOT
    OpenAI-compatible providers to route to, in addition to Switchyard's three built-in simulated
    ones. Field names match the gateway's own upstreams file. api_key_env names the environment
    variable holding the bearer token, which must be a key of external_secret.keys; there is
    nowhere to put the token itself. Lower priority is tried first; the simulated providers sit at
    10, 20 and 30. max_concurrent is per replica, and unset means uncapped. rates is what the model
    costs in US dollars, with an optional note of where and when you read it; it is rendered into
    the gateway's pricing file. Write 0 for free: unset means unpriced, which no budget can count.
  EOT
  type = list(object({
    name           = string
    base_url       = string
    model          = string
    api_key_env    = optional(string)
    priority       = optional(number, 5)
    max_concurrent = optional(number)
    start_timeout  = optional(string)
    idle_timeout   = optional(string)
    probe_timeout  = optional(string)
    rates = optional(object({
      prompt_usd_per_mtok     = number
      completion_usd_per_mtok = number
      source                  = optional(string)
      as_of                   = optional(string)
    }))
  }))
  default  = []
  nullable = false

  validation {
    condition     = length(distinct(concat(["apex", "bargain", "local"], var.upstreams[*].name))) == length(var.upstreams) + 3
    error_message = "Upstream names must be unique and must not reuse a simulated provider's name (apex, bargain, local)."
  }

  validation {
    condition = alltrue([
      for u in var.upstreams : u.api_key_env == null || can(regex("^(https://|http://[^/]+\\.svc(\\.cluster\\.local)?(:[0-9]+)?(/|$))", u.base_url))
    ])
    error_message = "An upstream with an api_key_env must use https, or a .svc address inside the cluster: anything else sends the key in plaintext."
  }
}

variable "accounts" {
  description = <<-EOT
    Gateway keys, and what they may spend. Each key has a name and a team, and is given as the
    sha256 of a long random key or as key_env, the environment variable holding it, which must be a
    key of external_secret.keys. A budget limits one key or one team per period (a duration such as
    "24h", or "month") and either warns or rejects. Limits are PER REPLICA and reset when a pod
    restarts: divide what you mean by the replica count. Without require_key a caller avoids every
    budget by leaving its key out; with it, /admin/* and /metrics are still open.
  EOT
  type = object({
    require_key = optional(bool, false)
    keys = optional(list(object({
      name    = string
      team    = string
      sha256  = optional(string)
      key_env = optional(string)
    })), [])
    budgets = optional(list(object({
      key       = optional(string)
      team      = optional(string)
      limit_usd = number
      period    = string
      action    = string
      warn_at   = optional(number)
    })), [])
  })
  default  = {}
  nullable = false

  validation {
    condition = alltrue([
      for k in var.accounts.keys : (k.sha256 == null) != (k.key_env == null) && (k.sha256 == null || can(regex("^[0-9a-fA-F]{64}$", k.sha256)))
    ])
    error_message = "Each accounts key needs exactly one of sha256 (64 hex characters) and key_env."
  }

  validation {
    condition     = !var.accounts.require_key || length(var.accounts.keys) > 0
    error_message = "accounts.require_key with no keys would refuse every caller."
  }

  validation {
    condition = alltrue([
      for b in var.accounts.budgets : (b.key == null) != (b.team == null) && contains(["warn", "reject"], b.action) && b.limit_usd > 0
    ])
    error_message = "Each budget needs exactly one of key and team, a limit_usd above 0, and an action of warn or reject."
  }
}

variable "external_secret" {
  description = <<-EOT
    Provider API keys and gateway keys, synced from AWS Secrets Manager by the External Secrets Operator. DEFAULT
    OFF, because the operator and its CRDs must be installed before this can even be planned. keys
    maps an environment variable name to WHERE its value lives (secret name or ARN, and optionally
    a JSON property), never to the value, so no key passes through a plan or state.
  EOT
  type = object({
    enabled          = optional(bool, false)
    store_name       = optional(string, "aws-secrets-manager")
    store_kind       = optional(string, "ClusterSecretStore")
    refresh_interval = optional(string, "1h")
    keys = optional(map(object({
      remote_key = string
      property   = optional(string)
    })), {})
  })
  default  = {}
  nullable = false

  validation {
    condition     = !var.external_secret.enabled || length(var.external_secret.keys) > 0
    error_message = "external_secret.enabled needs at least one entry in external_secret.keys."
  }

  validation {
    condition     = contains(["ClusterSecretStore", "SecretStore"], var.external_secret.store_kind)
    error_message = "external_secret.store_kind must be ClusterSecretStore or SecretStore."
  }
}

variable "extra_env" {
  description = "Additional NON-SECRET environment variables. These are stored in state in plaintext; keys belong in external_secret."
  type        = map(string)
  default     = {}
  nullable    = false
}

variable "otlp_http_endpoint" {
  description = "OTLP/HTTP endpoint for traces, scheme included (the observability module's gateway collector). Null disables trace export."
  type        = string
  default     = null
}

variable "client_namespaces" {
  description = "Namespaces allowed to call the gateway, besides its own and the monitoring namespace. Gateway keys (accounts) do not cover /admin or /metrics, so this list is the only access control those have."
  type        = list(string)
  default     = []
  nullable    = false
}

variable "monitoring_namespace" {
  description = "Namespace Prometheus and Grafana run in. Receives the scrape config and dashboards, and is allowed through the NetworkPolicy."
  type        = string
  default     = "observability"
  nullable    = false
}

variable "scrape_interval" {
  description = "Prometheus scrape interval for the gateway."
  type        = string
  default     = "15s"
  nullable    = false
}

variable "grafana_datasource_uid" {
  description = "UID of the Prometheus datasource the dashboards query. Must match the observability module's grafana_datasources.prometheus_uid."
  type        = string
  default     = "prometheus"
  nullable    = false
}
