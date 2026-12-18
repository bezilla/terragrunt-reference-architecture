# 14. Comment a plan review on pull requests, as advice

Status: Accepted

## Context
The `plan` workflow comments the raw plan for every changed stack. A change to a shared module plans
most of the units in three stacks, and the line that replaces a database looks like the lines around
it. The policy gate stops what should never merge. Nothing points at what is allowed but deserves a
second look.

[Switchyard](https://github.com/bezilla/switchyard) has an action for this. Fixed rules list the
destroys, IAM changes and public exposure in a plan, and a model behind the gateway explains them.

## Decision
**A step in the `plan` job, not a workflow of its own.** The review needs plan JSON, and plan JSON
holds state in the clear. A separate workflow would have to assume the AWS role and plan a second
time, or receive the JSON as an artifact, which on a public repository any GitHub user can download.
In the same job it reads the files the policy check already wrote, and they never leave the runner.

**Two gates, both quiet.** Without `AWS_PLAN_ROLE_ARN` there is no plan to review. Without the
`SWITCHYARD_API_KEY` secret and the `SWITCHYARD_URL` variable there is no review. Either way the job
is green and says which one is missing. The fork guard the plan already has covers the review too.

**Advice, not a gate.** The step runs after the policy check and has `continue-on-error`. A gateway
that is down must not block a merge, and a model's opinion must not allow one.

**One comment per stack, updated in place.**

## Consequences
- What reaches the gateway, and the provider behind it, is names, actions and short statements written
  by the rules. Attribute values, policy documents, variables, outputs and state do not. The
  [action's README](https://github.com/bezilla/switchyard/blob/main/actions/plan-review/README.md)
  has the exact list.
- When the gateway falls back to its simulated providers, which is the failure
  [ADR-0013](0013-switchyard-llm-gateway-on-eks.md) warns about, the comment has the findings and says
  why there is no explanation.
- **Tradeoff: the action runs in a job that holds AWS credentials.** They are the plan role's, which is
  read-only, and the action is pinned to a commit and has no dependencies. That was judged better than
  moving plan JSON to a job without them.
- **Tradeoff: a plan that fails the policy check gets no review.** The job stops there, as it did
  before. The violation is the thing to fix first.
- **Tradeoff: a GitHub-hosted runner cannot reach the gateway this repository deploys.** That one is a
  ClusterIP service with an open admin API, and should stay private. Using it takes a runner inside
  the network, or a TLS proxy that passes only `POST /v1/chat/completions`.
- This has not run against a real plan here, because there is no AWS account behind this repository.
  The action is tested upstream, on fixture plans.

### Rejected
- **Letting the model find the risks.** It would miss some, and say so with the same confidence as
  the ones it got right. Names in a plan are also written by the pull request's author, who could ask
  it to look away.
- **`pull_request_target`**, which would make this work for forks by giving their code the secret.
- **Reviewing with only the rules when the secret is missing.** The action supports it, but a second
  bot comment should be something the repository's owner turned on.

## The raw plan comment is gone (amendment)
The raw plan described in the context above is no longer posted, or printed to the job log. Both can
be read by anyone on a public repository. The `plan` workflow now comments the add/change/destroy
counts and a link to the run. This review is unchanged: it reads the plan JSON on the runner.
