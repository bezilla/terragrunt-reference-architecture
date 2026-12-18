# Staging workload stack.
#
# The full application platform for one environment, expressed once. prod/ instantiates the same
# catalog units with production-scaled values — the DRY payoff over hand-copying a unit directory
# per component into every environment. Run `terragrunt stack generate` then
# `terragrunt run --all <cmd>` from here (or `make plan ENV=staging`).

# The S3 bucket and KMS key these units keep their state in are NOT part of this stack.
# They are bootstrapped once per account from live/staging/us-west-2/bootstrap/state-backend
# (`make bootstrap ACCOUNT=staging`) and must already exist before the first `run --all apply`.
# Keeping the bootstrap out of the generated tree is what makes `run --all` safe to repeat:
# .terragrunt-stack is regenerated on every checkout, so a unit holding local state there
# would come back empty and try to recreate a bucket that already exists. See docs/adr/0011.

unit "vpc" {
  source = "${get_repo_root()}/catalog/units/vpc"
  path   = "vpc"
  values = {
    cidr_block         = "10.10.0.0/16"
    azs                = ["us-west-2a", "us-west-2b", "us-west-2c"]
    private_subnets    = ["10.10.0.0/19", "10.10.32.0/19", "10.10.64.0/19"]
    public_subnets     = ["10.10.96.0/22", "10.10.100.0/22", "10.10.104.0/22"]
    database_subnets   = ["10.10.108.0/24", "10.10.109.0/24", "10.10.110.0/24"]
    single_nat_gateway = true # staging: one NAT to save cost
  }
}

unit "eks" {
  source = "${get_repo_root()}/catalog/units/eks"
  path   = "eks"
  values = {
    kubernetes_version     = "1.34"
    endpoint_public_access = false
  }
}

unit "eks_node_group" {
  source = "${get_repo_root()}/catalog/units/eks-managed-node-group"
  path   = "eks-node-group"
  values = {
    instance_types = ["m6i.large"]
    capacity_type  = "SPOT" # staging tolerates spot interruptions
    desired_size   = 2
    min_size       = 1
    max_size       = 4
  }
}

unit "eks_addons" {
  source = "${get_repo_root()}/catalog/units/eks-addons"
  path   = "eks-addons"
  values = {}
}

unit "aurora" {
  source = "${get_repo_root()}/catalog/units/aurora-postgres"
  path   = "aurora-postgres"
  values = {
    engine_version      = "16.4"
    instance_count      = 1
    instance_class      = "db.t4g.medium"
    deletion_protection = false
  }
}

unit "redis" {
  source = "${get_repo_root()}/catalog/units/redis"
  path   = "redis"
  values = {
    node_type = "cache.t4g.small"
  }
}

unit "dns" {
  source = "${get_repo_root()}/catalog/units/route53-zone"
  path   = "route53-zone"
  values = {
    zone_name = "staging.example.com"
  }
}

unit "namespace_web" {
  source = "${get_repo_root()}/catalog/units/k8s-namespace"
  path   = "namespace-web"
  values = {
    namespace = "web"
  }
}

unit "monitors" {
  source = "${get_repo_root()}/catalog/units/datadog-monitors"
  path   = "datadog-monitors"
  values = {}
}

unit "observability" {
  source = "${get_repo_root()}/catalog/units/observability"
  path   = "observability"
  values = {
    slo_target = 0.99
    kafka      = { enabled = false }
  }
}

unit "namespace_switchyard" {
  source = "${get_repo_root()}/catalog/units/k8s-namespace"
  path   = "namespace-switchyard"
  values = {
    namespace = "switchyard"
    labels    = { "pod-security.kubernetes.io/enforce" = "restricted" }
  }
}

# LLM gateway. Staging only: it routes to simulated providers until you give it a real one, and it
# is a demonstration of routing rather than a production gateway. See docs/adr/0013.
#
# `image` is a placeholder that cannot be pulled. No image is published, so build and push your own
# before applying; until then this unit fails its rollout, and the apply workflow stops short of
# prod when staging fails.
unit "switchyard" {
  source = "${get_repo_root()}/catalog/units/switchyard"
  path   = "switchyard"
  values = {
    image             = "registry.example.com/platform/switchyard:replace-me"
    replicas          = 2
    client_namespaces = ["web"]

    # Simulated providers only. To add a real one, list it here with
    # api_key_env = "HOSTED_API_KEY" and set external_secret.enabled below.
    upstreams = []

    # No gateway keys yet, so every caller is anonymous and shares this budget. limit_usd is per
    # replica: two replicas at 5 is 10 a day. Nothing is refused, only flagged in a header.
    accounts = {
      budgets = [{ key = "anonymous", limit_usd = 5, period = "24h", action = "warn" }]
    }

    # Off until the External Secrets Operator is installed in the cluster. These are the NAMES of
    # a Secrets Manager entry and a field in it, never a key.
    external_secret = {
      enabled = false
      keys = {
        HOSTED_API_KEY = {
          remote_key = "staging/switchyard/provider-keys"
          property   = "hosted"
        }
      }
    }
  }
}
