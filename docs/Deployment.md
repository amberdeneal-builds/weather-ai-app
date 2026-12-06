# Deployment

Nothing here is deployed by hand except the Terraform apply, and that is deliberate: infrastructure changes should be reviewed as a plan, while content changes should not need a human at all.

## Who owns what

| Thing | Owner | Trigger |
|---|---|---|
| Bucket, distribution, certificate, policies, Lambdas, tables, alarms | Terraform, run locally | `terraform apply` |
| The site's files inside the bucket | GitHub Actions | push to `main` touching `site/**` |
| Tests, lint, Terraform validation | GitHub Actions | every push, every PR |

**Two owners for the same objects would be a bug.** Terraform used to manage the three site files as `aws_s3_object` resources. Once CI started publishing them, every `terraform plan` would have reported drift the moment CI shipped a content change — and sooner or later somebody applies that plan and silently reverts the live site to whatever git-as-Terraform-saw-it last contained.

The handover was done with `terraform state rm`, not a destroy, so the live objects were never deleted and the site never went down:

```bash
terraform state rm 'aws_s3_object.site["index.html"]'
```

## State

Remote, in S3, since December 5 2026.

- **Bucket** `weather-ai-tfstate-<account>` — versioned, SSE-S3, all public access blocked, noncurrent versions expiring after 90 days
- **Locking** native to the S3 backend (`use_lockfile = true`), which takes the lock with a conditional write of a `.tflock` object beside the state. This replaced a DynamoDB lock table, which predated S3 conditional writes and is now deprecated
- **Bootstrapped out-of-band** by `scripts/bootstrap-backend.sh`, idempotently

The bootstrap is outside Terraform on purpose: state cannot sensibly manage the storage it lives in, because a destroy would delete the bucket holding the state file describing the destroy.

**Encryption is SSE-S3, not the project's own KMS CMK**, and that is also on purpose. Pointing state at a key Terraform manages recreates exactly the circular dependency the out-of-band bootstrap exists to avoid: a wrong key policy, or a key pending deletion, would lock Terraform out of its own state. SSE-S3 is free, always on, and has no such failure mode.

## CI

`.github/workflows/ci.yml`, two jobs, **neither needing a single AWS credential**:

- `ruff + pytest` — lint, then tests with an 85% coverage floor
- `terraform validate` — `fmt -check -recursive`, `init -backend=false`, `validate`

That credential-free property is the design decision worth defending. A pipeline with no secrets cannot leak any, runs identically on a fork's pull request, and never fails because a key rotated.

**`terraform plan` is deliberately absent.** It would need the state *and* GCP credentials, because this configuration carries the `google` provider for the federation pool. Adding it means federating GitHub Actions to GCP as well — a second OIDC setup for a read-only convenience. Not worth it yet.

The pinned Terraform version in CI must match the one used locally. It drifted to 1.9.8 against a local 1.16.0, which only surfaced because `use_lockfile` needs 1.10+ — a silent bug for weeks, where CI validated with a different compiler than the one doing the applying.

## Deploying the site

`.github/workflows/deploy.yml`, on push to `main` touching `site/**`:

1. Assume the deploy role over OIDC — no stored key
2. `aws s3 sync site/ s3://...` with `--delete`, 300-second cache
3. Re-upload `index.html` with a 60-second cache, so a typo fix is live in a minute
4. Invalidate CloudFront `/*`
5. `curl -f` the live site, which fails the build on any non-2xx

`--delete` is on the first pass only. On the second, which excludes everything but HTML, it would delete the stylesheet and the script.

## The OIDC trust, and the thing that is not documented

The role's trust policy requires two conditions. Checking only `aud` would let **any repository on GitHub** assume the role, because every Actions token in existence carries `aud=sts.amazonaws.com`. The `sub` claim is what identifies the repository.

And `sub` is pinned with `StringEquals` to one ref, never a wildcard. A wildcard would also match `pull_request` tokens from forked branches — meaning anyone who opened a PR could run a workflow that writes to the live site.

**Every AWS integration guide shows the subject claim as `repo:OWNER/REPO:ref:refs/heads/main`. GitHub actually sends an ID-suffixed form:**

```
repo:amberdeneal-builds@320317254/weather-ai-app@1352871433:ref:refs/heads/main
```

Those numbers are the account ID and the repository ID, appended so the claim survives a rename and cannot be hijacked by anyone re-registering an abandoned repository name. It is better security and entirely undocumented in the integration guides, and the resulting AWS error — `Not authorized to perform sts:AssumeRoleWithWebIdentity` — names no claim and offers no hint. It cost four failed runs.

The trust policy lists **both** forms as exact values, since `StringEquals` against a list matches if any entry matches. That accepts whichever format GitHub sends without ever loosening to a pattern.

**`deploy.yml` keeps a step that decodes the token and prints `sub`, `aud`, `repository` and `ref`.** It prints no signature and nothing sensitive, and it converts this entire class of error from guesswork into one line of output. Do not remove it.

## Applying infrastructure changes

```bash
cd terraform
terraform fmt -recursive
terraform plan
terraform apply
```

Editing `src/handler.py` will also show `terraform_data.lambda_deps` being replaced and the Lambda updating in place. That is the build step re-running `pip install` and the new zip being deployed — expected, not drift.

Changing `aws_region` would break `hosting.tf`: CloudFront requires its ACM certificate in **us-east-1**, and the configuration currently relies on that being the default region rather than using an aliased provider. The fix would be a `us_east_1` provider alias on the two ACM resources only — CloudFront itself is global and takes no region.

## The deployer's permissions

`terraform-deployer` is an IAM user whose policies are managed by CLI, not by this module — the bootstrapping problem again: an identity cannot safely rewrite its own permissions mid-apply. The documents are checked in under `iam/` as a record of what is actually attached.

Six of AWS's limit of ten managed policies are in use. Every new service this project touches has needed one added, and the symptom is always the same: an `AccessDenied` on the first call to the new service, partway through an apply.

**Run `aws iam create-policy` and `attach-user-policy` on separate lines.** Pasting them as one block hides a failure: `create-policy` returns before the policy is consistent enough to attach, the attach fails, and the error scrolls past — surfacing two steps later as a baffling `AccessDenied` on something unrelated.

## One thing to never do

**Never delete the ACM validation CNAME from Cloudflare.** ACM reuses that same record for automatic renewal. Removing it once the certificate is issued makes renewal fail silently roughly eleven months later, and the site starts serving an expired certificate. It looks like leftover clutter and it is not.
