# 13. Run Switchyard, an LLM gateway, as an in-cluster workload

Status: Accepted

## Context
The stacks provision a platform and then run nothing on it but telemetry. An LLM gateway is a useful
first workload because it needs the awkward parts: third-party API keys, metrics the platform did not
define, dashboards owned by another repository, and state that does not survive being replicated.

[Switchyard](https://github.com/bezilla/switchyard) is a single Go binary that routes between
providers and fails over when one breaks. What shapes this decision is what it lacks: no published
image, no chart, no authentication, no shared state, and, as of v0.2.0, no way to start with its
synthetic load generator off.

## Decision
**Plain `kubernetes_*` resources, not a Helm chart.** Every other in-cluster module here is written
that way and upstream publishes no chart to consume. Writing one only to call it from OpenTofu would
add a second templating language and hide the objects from `tofu test` and the policy gate.

**Keys by reference, through External Secrets.** The module writes an `ExternalSecret` naming a
Secrets Manager entry, and the operator copies the value into the cluster. OpenTofu only ever sees
the name.

**Off in the example, as a first-class switch.** `kubernetes_manifest` reads the CRD at plan time, so
an enabled `ExternalSecret` fails the first plan of a cluster that does not exist yet. Staging carries
the whole placeholder with `enabled = false`, the same shape as `kafka = { enabled = false }`.

**Two replicas, with the consequences written down.** Breakers, concurrency caps and admin changes are
per process. Two replicas survive a node drain at the cost of each learning about an outage
separately and of every cap being doubled. The module README says so where the number is set.

**Synthetic load paused by a `postStart` hook.** `SWITCHYARD_RPS=0` is read as unset and becomes 12
requests per second, which against a real provider is a bill nobody asked for. The pod starts at a
rate that sends nothing for two seconds and the hook pauses the generator inside that window. If the
hook fails the container is killed. Synthetic load together with a keyed upstream is refused at plan.

**Staging only.** The unit is instantiated in staging, where `make validate-all` covers it.

## Consequences
- Offline validation, module tests and the policy gate cover this like any other unit. The policy gate
  gained a rule for `kubernetes_manifest`, whose labels the existing rule could not see.
- **Tradeoff: the staging image is a placeholder.** Applied as committed, the rollout fails, and
  because the apply workflow runs staging before prod it stops prod too. That is loud and deliberate,
  and it makes the image a required input for anyone who wires up the apply role.
- **Tradeoff: a separate examples directory was the alternative.** It would keep staging untouched,
  but nothing in CI validates one, and an example nothing checks stops working without telling anyone.
- The External Secrets Operator joins Prometheus and Grafana on the list of things assumed present.
- The access control is a NetworkPolicy, and EKS ignores it until the VPC CNI's policy agent is
  enabled. Until then any pod in the cluster can reach the gateway, admin API included.
- **This is not a production gateway.** Simulated providers cannot be removed, so when every real one
  is down callers get a 200 with meaningless text rather than an error. They have to check
  `X-Switchyard-Provider`. That needs fixing upstream, and no manifest can do it. It is also why prod
  does not get this unit.

### Rejected
- **A `data "aws_secretsmanager_secret_version"` feeding a Kubernetes Secret.** Shorter, needs no
  operator, and writes every provider key into state.
- **IRSA on the gateway pod.** It would let the pod read Secrets Manager directly, but Switchyard only
  reads environment variables, and a pod with no AWS identity has nothing to leak beyond its keys.
- **A generic workload job in `modules/observability`'s scrape config.** One mount instead of two, but
  it changes what prod's Prometheus scrapes for the sake of a staging example.

## Cost controls (amendment)
Switchyard gained per-key budgets and a pricing file after this was accepted, and fixed the load
generator. The module now requires commit `0f29463` or later, and three things above change.

**The `postStart` hook is gone.** `SWITCHYARD_RPS=0` now means none, so the module sets it and nothing
else. The cost is a hard floor on the image: v0.2.0 still reads 0 as 12 requests per second, and
OpenTofu cannot see what is inside an image. The module README says how to check a running pod.

**"No authentication" is now "keys on the inference endpoints, if you ask for them".** `accounts`
configures keys, teams and budgets. `/admin/*` and `/metrics` stay open either way, so the
NetworkPolicy is still the only control on those and still inert on EKS until it is enabled.

**Replicas matter more.** Budgets join the list of things held per process: two replicas allow twice the
limit, and a restart forgets what was spent. The module does not divide the limit itself. A number
that changed with the replica count, or during a rollout's surge, would be harder to reason about than
one documented as per replica.

Prices stay on the upstream they belong to and the module splits them into the pricing file. The
gateway moved them because two places to write a price is two answers; one place in the module's inputs
keeps that property, and a price cannot name an upstream that does not exist.
