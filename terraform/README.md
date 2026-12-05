# terraform/ — Weather AI infrastructure

Everything AWS-side for Weather AI: the account structure (IAM, VPC, KMS), the
data and compute layer (DynamoDB, Lambda), the public API
(API Gateway HTTP API + custom domain), and cost guardrails.

DNS is *not* here — `amberdeneal.dev` lives entirely on Cloudflare (see the root
README for why). Terraform reads the existing ACM certificate as a data source
but manages no DNS records.

## What this creates

| File | Resources | Purpose |
|---|---|---|
| `iam.tf` | `aws_iam_role.lambda_exec` + inline policy | Least-privilege Lambda execution role |
| `vpc.tf` | VPC, 2 private subnets, route table, VPC endpoints, 2 security groups, 1 NACL | Network layer — **no longer what the Lambda runs in**, see below |
| `kms.tf` | `aws_kms_key.secrets` + alias + key policy | CMK with rotation enabled — **nothing encrypts with it now**, see below |
| `dynamodb.tf` | `aws_dynamodb_table.cache` | On-demand cache table with TTL |
| `wif.tf` | Workload identity pool, AWS provider, `roles/aiplatform.user` binding | Lets the Lambda's AWS role reach Vertex AI with no stored key |
| `lambda.tf` | `aws_lambda_function.api`, log group, `terraform_data` build step | The function itself, plus the vendored-dependency packaging |
| `apigateway.tf` | HTTP API, integration, route, `$default` stage, Lambda permission, custom domain, API mapping | The public API — imported, not created (see below) |
| `budgets.tf` | `aws_budgets_budget.monthly_cost` | Account-wide spend alerts, actual + forecasted |
| `resume.tf` | `aws_dynamodb_table.visits`, counter Lambda + role + log group, `GET /visits` route | The Cloud Resume Challenge visitor counter (Step 3) |
| `hosting.tf` | Private S3 bucket + objects, OAC, CloudFront distribution, ACM certificate, bucket policy | Public HTTPS hosting for the resume site (Steps 4-5) |
| `versions.tf`, `variables.tf`, `main.tf`, `outputs.tf` | — | Provider config, inputs, tags, outputs |

## Design notes

**IAM role.** Every statement is scoped to a specific resource ARN — the
function's own log group, the cache table, and the Bedrock inference profile with
its underlying foundation models — rather than `*`. There is no `kms:*` or
`secretsmanager:*` statement at all any more. Both existed only to read the GCP
service-account key, and Workload Identity Federation retired that secret, so the
grants went with it rather than sitting on `resources = ["*"]` with nothing left
to decrypt.

Bedrock needs **two** statements rather than one, because Claude Haiku 4.5 is
reachable in `us-east-1` only through a cross-Region inference profile. AWS
authorizes against both the profile ARN the caller names and the foundation-model
ARN in whichever region the profile routes to, so `InvokeViaInferenceProfileOnly`
grants the profile and `InvokePrimaryModelViaProfileOnly` grants the model across
all four destination regions — scoped by a `bedrock:InferenceProfileArn`
condition, so the model can't be invoked directly and bypass the profile.

**Cross-cloud auth.** `wif.tf` is what lets the Vertex AI failover authenticate
without a stored credential. The workload identity pool trusts exactly one AWS
account, and the provider's `attribute_condition` narrows that further to a single
role — the Lambda's own execution role. `roles/aiplatform.user` is granted to a
`principalSet://` for that role rather than to a service account, so there is
nothing in GCP left to impersonate. This is the only GCP-side resource Terraform
manages here, and the `hashicorp/google` provider in `versions.tf` exists for it.

**VPC — deployed, correct, and not in the request path.** Private-subnet-only, no
NAT gateway, no internet gateway, AWS services reached through VPC endpoints. The
Lambda ran here originally, and the design is sound for a function that only talks
to AWS. It stopped being right the moment the function needed `api.weather.gov`,
which is a third-party service on the public internet that VPC endpoints cannot
reach. Rather than add a NAT gateway (~$32/mo for a portfolio app), the Lambda
dropped its VPC attachment entirely — the standard pattern when nothing being
called lives inside a VPC. This module still builds the VPC because it's a real,
working artifact of the networking work; it just isn't load-bearing anymore.

One lesson preserved in `vpc.tf`'s comments: NACLs can't reference prefix lists,
only literal CIDRs. Because DynamoDB gateway-endpoint traffic uses DynamoDB's own
service IP ranges rather than anything inside the VPC CIDR, NACL rules scoped to
`var.vpc_cidr` silently dropped every packet — which presented as a Lambda that
timed out at exactly 10s, every time. Two rules are widened to `0.0.0.0/0` as a
documented tradeoff, since the security groups do the real access control.

**KMS.** One customer-managed key, rotation enabled. The policy grants account
root full administrative access (the standard guardrail against locking every
principal out) and grants the Lambda role decrypt-only rights. Note that
`AWSKeyManagementServicePowerUser` deliberately omits `kms:PutKeyPolicy`, so the
key policy also names the calling principal explicitly — without that,
`CreateKey` fails validation.

**API Gateway was imported, not created.** These resources were built by hand in
the console before Terraform covered them. `terraform import` brought the real
ones under management rather than creating duplicates — creating them fresh would
have meant destroying and recreating a live custom domain for no reason. Two
details make the import clean: `aws_lambda_permission.apigw` pins the
console-generated statement ID UUID (that attribute forces replacement, and a
replacement would briefly break invocation), and the `$default` stage import ID
needs single quotes in zsh or `$default` expands to an empty string.

**Budgets.** `budgets.tf` carries the account's real measured cost breakdown in
its comments, including the reason a `RECORD_TYPE=Usage` filter is required to
see anything but `$0.00` on a credit-covered account.

## Cost

Both interface-endpoint toggles (`enable_interface_endpoints`,
`enable_lambda_logs_endpoint`) default to off and should stay off — an off-VPC
Lambda reaches CloudWatch Logs and every other AWS API directly and for free, so
those endpoints would be pure waste. When on, they run ~$0.01/hr each.

Everything else here is effectively free at this scale: the VPC, subnets, security
groups, NACL, IAM role, DynamoDB gateway endpoint, on-demand DynamoDB, and the
Lambda itself. The KMS key carries a small fixed monthly charge and is now the one
thing here paying for nothing — the Secrets Manager secret it encrypted is gone, so
the CMK is a deletion candidate rather than a cost of doing business. Measured
August run-rate for the whole account, before free-tier credits, was ~$4 — and most
of that was an unrelated EC2 instance.

The resume site's hosting adds effectively nothing on top. A pay-as-you-go
CloudFront distribution sits inside a permanent free tier of 1 TB egress and 10
million requests a month, public ACM certificates are free including automatic
renewal, three text files in S3 round to zero, and S3-to-CloudFront transfer
isn't billed at all. Keeping DNS at Cloudflare also avoids Route 53's fixed
$0.50/month per hosted zone, which would otherwise be the only guaranteed
monthly charge anywhere in this stack. One warning: CloudFront sells flat-rate
per-distribution plans in the console starting at $15/month — several times
this account's entire bill — and Terraform can neither see nor manage that
setting, so don't switch the distribution onto one.

## Usage

```bash
cd terraform
cp terraform.tfvars.example terraform.tfvars   # then edit
terraform init
terraform plan
terraform apply
```

One variable has **no default** and must be set in `terraform.tfvars`, which is
gitignored:

- `budget_alert_email` — where AWS Budgets sends threshold alerts. Kept out of the
  repo because this repo is public and committed email addresses get scraped.

No backend is configured — state is local (`terraform.tfstate`, gitignored).
Before this manages anything you'd be upset to lose, add an S3 + DynamoDB backend
(see the commented block in `versions.tf`), provisioned outside this module so
state isn't managing its own storage.

### `hosting.tf` takes two applies the first time

DNS for `amberdeneal.dev` lives at Cloudflare, and there's no Cloudflare
provider in this module, so the ACM validation record goes in by hand. The
certificate therefore has to exist before there's a record to copy:

```bash
terraform apply -target=aws_acm_certificate.site
terraform output resume_acm_validation_record
```

Add that CNAME in the Cloudflare dashboard as **DNS-only** (grey cloud), then:

```bash
terraform apply
terraform output resume_site_cloudfront_domain
```

The second apply blocks on `aws_acm_certificate_validation` until ACM sees the
record, then builds the distribution, which takes another 5-15 minutes on its
own. Add the apex CNAME pointing at that CloudFront domain last, also
DNS-only — proxying it would put two TLS-terminating CDNs in series.

**Leave the validation CNAME in place permanently.** ACM reuses that same
record for automatic renewal, so deleting it once the certificate is issued
makes renewal fail silently about eleven months later, and the site starts
serving an expired certificate.

## Not yet in this module

- A CI/CD pipeline (GitHub Actions: `pytest`, lint, `terraform plan` on push)
- A remote Terraform backend
- Separate dev/prod workspaces — there's currently one environment

## A note on `../iam/`

`terraform-deployer` — the IAM user that runs `terraform apply` — has its own
policies managed by CLI rather than by this module, with the documents checked in
under `../iam/` for reference. That's the bootstrapping problem: an identity can't
safely manage its own permissions through the same apply that uses them without
risking locking itself out mid-run. See `../iam/README.md`.
