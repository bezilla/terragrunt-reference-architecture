# switchyard

[Switchyard](https://github.com/bezilla/switchyard), an LLM gateway, running in the cluster: a
hardened Deployment behind a ClusterIP Service, provider keys by reference through External
Secrets, a Prometheus scrape config and its Grafana dashboards. The decisions are in
[ADR-0013](../../docs/adr/0013-switchyard-llm-gateway-on-eks.md).

## Read this before pointing it at a real provider

Switchyard's own README calls it a demonstration of routing, not a production gateway. Three
behaviours matter once it is deployed, and this module can only contain them:

- **The three simulated providers are always in the routing table.** If every real upstream fails,
  the request falls through to a simulated one and the caller gets **HTTP 200 with meaningless
  text**. Check `X-Switchyard-Provider` on the response and reject `apex`, `bargain` and `local`.
- **It has a load generator that no startup setting turns off.** `SWITCHYARD_RPS=0` starts it at 12
  requests per second, and with a real upstream those are real, billed requests. With
  `synthetic_rps = 0` (the default) a `postStart` hook pauses it through the admin API; at most one
  synthetic request escapes per pod start. Anything else is refused when an upstream has an API key.
- **Nothing is authenticated**, including `/admin/*`, which shares the API's port. The Service is
  ClusterIP only, and a NetworkPolicy admits the gateway's own namespace, `monitoring_namespace` and
  `client_namespaces`. On EKS that policy does nothing until the VPC CNI add-on is configured with
  `enableNetworkPolicy = "true"`, which the `eks-addons` unit here does not do.

## The image

`image` has no default because none is published. Build it for the architecture your nodes run (the
stacks here use x86 instances) and push it somewhere the cluster can pull from:

```bash
git clone https://github.com/bezilla/switchyard && cd switchyard
docker build --platform linux/amd64 --build-arg VERSION=v0.2.0 -t <your-registry>/switchyard:v0.2.0 .
docker push <your-registry>/switchyard:v0.2.0
```

## Provider keys

Keys never pass through OpenTofu. Put a JSON object in Secrets Manager, tell this module its name,
and the External Secrets Operator copies the value into a Secret the pod reads:

```hcl
upstreams = [{
  name           = "hosted"
  base_url       = "https://llm.example.com/v1"
  model          = "example-model"
  api_key_env    = "HOSTED_API_KEY"
  max_concurrent = 4
}]
external_secret = {
  enabled = true
  keys    = { HOSTED_API_KEY = { remote_key = "staging/switchyard/provider-keys", property = "hosted" } }
}
```

It assumes the operator (serving `external-secrets.io/v1`) and a `ClusterSecretStore` named
`aws-secrets-manager` already exist; nothing in this repository installs them. `enabled` defaults to
`false` because the CRD has to exist at *plan* time, so turning it on is a second step after the
cluster is up.

A rotated key reaches the Secret within `refresh_interval`, but pods read it only at start:
`kubectl -n switchyard rollout restart deployment/switchyard`.

## What more than one replica means

Replicas share nothing. Each holds its own breakers, concurrency counts and admin settings:

- Each replica discovers an outage separately, from its own share of traffic, so a provider can be
  open on one and closed on the other.
- `max_concurrent` is per replica. Two replicas at 4 can open 8 streams. Divide the provider's limit
  by the replica count, and treat any other limit the gateway keeps in memory the same way.
- `/admin/*` calls change whichever pod answers, and are lost when it restarts.
- Dashboard panels that do not aggregate, such as breaker state, show one series per pod.

Two is the default because it keeps the gateway up through a node drain or a rollout. Run one if an
exact cap matters more than that.

## Dashboards and scraping

Every `dashboards/*.json` becomes a ConfigMap labelled `grafana_dashboard=1`. The files are verbatim
copies of `deploy/grafana/dashboards/` in the Switchyard repository: to add or update one, copy it
in. The datasource uid is rewritten to `grafana_datasource_uid` on the way through.

The scrape config is a ConfigMap shaped like the one `modules/observability` ships. A self-managed
Prometheus loads both by mounting them into one directory and globbing it:

```yaml
scrape_config_files: ["/etc/prometheus/scrape.d/*.yaml"]
```

Prometheus needs permission to list pods in the gateway's namespace.

<!-- BEGIN_TF_DOCS -->
## Requirements

| Name | Version |
| ---- | ------- |
| <a name="requirement_terraform"></a> [terraform](#requirement\_terraform) | ~> 1.8 |
| <a name="requirement_kubernetes"></a> [kubernetes](#requirement\_kubernetes) | ~> 2.30 |

## Providers

| Name | Version |
| ---- | ------- |
| <a name="provider_kubernetes"></a> [kubernetes](#provider\_kubernetes) | 2.38.0 |

## Modules

No modules.

## Resources

| Name | Type |
| ---- | ---- |
| [kubernetes_config_map_v1.dashboard](https://registry.terraform.io/providers/hashicorp/kubernetes/latest/docs/resources/config_map_v1) | resource |
| [kubernetes_config_map_v1.scrape](https://registry.terraform.io/providers/hashicorp/kubernetes/latest/docs/resources/config_map_v1) | resource |
| [kubernetes_config_map_v1.upstreams](https://registry.terraform.io/providers/hashicorp/kubernetes/latest/docs/resources/config_map_v1) | resource |
| [kubernetes_deployment_v1.switchyard](https://registry.terraform.io/providers/hashicorp/kubernetes/latest/docs/resources/deployment_v1) | resource |
| [kubernetes_manifest.provider_keys](https://registry.terraform.io/providers/hashicorp/kubernetes/latest/docs/resources/manifest) | resource |
| [kubernetes_network_policy_v1.switchyard](https://registry.terraform.io/providers/hashicorp/kubernetes/latest/docs/resources/network_policy_v1) | resource |
| [kubernetes_pod_disruption_budget_v1.switchyard](https://registry.terraform.io/providers/hashicorp/kubernetes/latest/docs/resources/pod_disruption_budget_v1) | resource |
| [kubernetes_service_account_v1.switchyard](https://registry.terraform.io/providers/hashicorp/kubernetes/latest/docs/resources/service_account_v1) | resource |
| [kubernetes_service_v1.switchyard](https://registry.terraform.io/providers/hashicorp/kubernetes/latest/docs/resources/service_v1) | resource |

## Inputs

| Name | Description | Type | Default | Required |
| ---- | ----------- | ---- | ------- | :------: |
| <a name="input_client_namespaces"></a> [client\_namespaces](#input\_client\_namespaces) | Namespaces allowed to call the gateway, besides its own and the monitoring namespace. The API has no authentication, so this list is the access control. | `list(string)` | `[]` | no |
| <a name="input_environment"></a> [environment](#input\_environment) | Environment name, applied as a label so in-cluster objects filter the same way tagged AWS resources do. | `string` | n/a | yes |
| <a name="input_external_secret"></a> [external\_secret](#input\_external\_secret) | Provider API keys, synced from AWS Secrets Manager by the External Secrets Operator. DEFAULT<br/>OFF, because the operator and its CRDs must be installed before this can even be planned. keys<br/>maps an environment variable name to WHERE its value lives (secret name or ARN, and optionally<br/>a JSON property), never to the value, so no key passes through a plan or state. | <pre>object({<br/>    enabled          = optional(bool, false)<br/>    store_name       = optional(string, "aws-secrets-manager")<br/>    store_kind       = optional(string, "ClusterSecretStore")<br/>    refresh_interval = optional(string, "1h")<br/>    keys = optional(map(object({<br/>      remote_key = string<br/>      property   = optional(string)<br/>    })), {})<br/>  })</pre> | `{}` | no |
| <a name="input_extra_env"></a> [extra\_env](#input\_extra\_env) | Additional NON-SECRET environment variables. These are stored in state in plaintext; keys belong in external\_secret. | `map(string)` | `{}` | no |
| <a name="input_grafana_datasource_uid"></a> [grafana\_datasource\_uid](#input\_grafana\_datasource\_uid) | UID of the Prometheus datasource the dashboards query. Must match the observability module's grafana\_datasources.prometheus\_uid. | `string` | `"prometheus"` | no |
| <a name="input_image"></a> [image](#input\_image) | Switchyard container image, with a tag or digest. REQUIRED, and deliberately without a default:<br/>the project publishes no image, so there is nothing honest to default to. Build one from its<br/>Dockerfile and push it to a registry the cluster can pull from (see the README). | `string` | n/a | yes |
| <a name="input_labels"></a> [labels](#input\_labels) | Additional labels merged onto every object this module creates. | `map(string)` | `{}` | no |
| <a name="input_monitoring_namespace"></a> [monitoring\_namespace](#input\_monitoring\_namespace) | Namespace Prometheus and Grafana run in. Receives the scrape config and dashboards, and is allowed through the NetworkPolicy. | `string` | `"observability"` | no |
| <a name="input_namespace"></a> [namespace](#input\_namespace) | Kubernetes namespace Switchyard runs in. Must already exist (see the k8s-namespace module). | `string` | `"switchyard"` | no |
| <a name="input_otlp_http_endpoint"></a> [otlp\_http\_endpoint](#input\_otlp\_http\_endpoint) | OTLP/HTTP endpoint for traces, scheme included (the observability module's gateway collector). Null disables trace export. | `string` | `null` | no |
| <a name="input_replicas"></a> [replicas](#input\_replicas) | Number of gateway replicas. Breaker state, the admin API's changes and every max\_concurrent cap<br/>live in one process's memory and are not shared, so N replicas means N independent breakers per<br/>provider and up to N times each cap. Two survives a node drain; see the README before raising it. | `number` | `2` | no |
| <a name="input_resources"></a> [resources](#input\_resources) | Container resource requests and limits. | <pre>object({<br/>    requests = optional(map(string), { cpu = "100m", memory = "64Mi" })<br/>    limits   = optional(map(string), { cpu = "1", memory = "256Mi" })<br/>  })</pre> | `{}` | no |
| <a name="input_routing_policy"></a> [routing\_policy](#input\_routing\_policy) | Order providers are tried in: failover (by priority) or cost (cheapest first). | `string` | `"failover"` | no |
| <a name="input_scrape_interval"></a> [scrape\_interval](#input\_scrape\_interval) | Prometheus scrape interval for the gateway. | `string` | `"15s"` | no |
| <a name="input_synthetic_rps"></a> [synthetic\_rps](#input\_synthetic\_rps) | Requests per second, PER REPLICA, from Switchyard's built-in load generator. 0 (the default)<br/>pauses it. Raise it only to watch the dashboards move on simulated providers: the generator<br/>routes like any caller, so it is refused when an upstream has an API key that could be billed. | `number` | `0` | no |
| <a name="input_upstreams"></a> [upstreams](#input\_upstreams) | OpenAI-compatible providers to route to, in addition to Switchyard's three built-in simulated<br/>ones. Field names match the gateway's own upstreams file. api\_key\_env names the environment<br/>variable holding the bearer token, which must be a key of external\_secret.keys; there is<br/>nowhere to put the token itself. Lower priority is tried first; the simulated providers sit at<br/>10, 20 and 30. max\_concurrent is per replica, and unset means uncapped. | <pre>list(object({<br/>    name           = string<br/>    base_url       = string<br/>    model          = string<br/>    api_key_env    = optional(string)<br/>    priority       = optional(number, 5)<br/>    max_concurrent = optional(number)<br/>    start_timeout  = optional(string)<br/>    idle_timeout   = optional(string)<br/>    probe_timeout  = optional(string)<br/>    rates = optional(object({<br/>      prompt_usd_per_mtok     = number<br/>      completion_usd_per_mtok = number<br/>    }))<br/>  }))</pre> | `[]` | no |

## Outputs

| Name | Description |
| ---- | ----------- |
| <a name="output_dashboard_config_maps"></a> [dashboard\_config\_maps](#output\_dashboard\_config\_maps) | Names of the Grafana dashboard ConfigMaps, in the monitoring namespace. |
| <a name="output_endpoint"></a> [endpoint](#output\_endpoint) | In-cluster base URL of the gateway. |
| <a name="output_openai_base_url"></a> [openai\_base\_url](#output\_openai\_base\_url) | Base URL to give an OpenAI-compatible client. The endpoint does not stream; POST /v1/chat does. |
| <a name="output_service_name"></a> [service\_name](#output\_service\_name) | Name of the Kubernetes Service in front of the gateway. |
<!-- END_TF_DOCS -->
