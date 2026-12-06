# Decisions

A record of the choices that were not obvious, with the reasoning — including the ones that turned out wrong. The point of this page is that a reader can tell what was *decided* from what merely *happened*.

---

## Retire the GCP service-account key for Workload Identity Federation
**Nov 18, 2026 · done**

A long-lived JSON key in Secrets Manager has to be stored, granted decrypt rights, rotated and audited, and if it leaks it stays valid until someone notices. Federation removes the credential rather than protecting it.

Verified in production *before* deleting anything: a cold start that lost Bedrock logged the Vertex failover on a build with no Secrets Manager code path at all. Only then were the secret, the service account, the `kms:Decrypt` grant on `resources = ["*"]`, and the local key file removed.

**Left behind, and still open:** the KMS CMK now encrypts nothing. It is about a dollar a month for a key with no ciphertext, which is defensible only as an actual decision — so it needs deciding.

---

## Give the visitor counter its own Lambda and its own table
**Nov 23, 2026**

Two reasons, both worth saying out loud. Least privilege: the weather handler has no business holding write access to a counter. Blast radius: a counter outage should not be able to take the weather API down. They share an API Gateway and nothing else.

The counter's IAM policy grants `dynamodb:UpdateItem` on one table and nothing else — no `GetItem`, no `Scan`, no `DeleteItem`. The function does exactly one operation, so the policy grants exactly one.

---

## Keep the résumé's S3 bucket private behind Origin Access Control
**Dec 5, 2026**

A public bucket with static website hosting is simpler and would work. It also means the bucket is readable directly, bypassing CloudFront and its TLS, and it undoes the least-privilege habit the rest of the stack keeps. OAC means CloudFront signs its requests with SigV4 and the bucket policy accepts exactly one distribution ARN.

Proven in the right order: `curl` against the raw `*.cloudfront.net` hostname returned 200 **before any DNS existed**, which isolates the OAC and bucket-policy chain from every DNS question. Only then was the apex CNAME added.

---

## Apex only, no `www`
**Dec 5, 2026**

`resume_site_origin` pins the counter's CORS header to a single origin. A visitor arriving on `www` would get a page that looks perfect with a silently missing visit count — the worst kind of bug, because nothing appears broken.

Adding `www` later means putting it in `subject_alternative_names`, which replaces the certificate and produces another manual validation record, plus widening the allowed origin. A deliberate deferral, not an oversight.

---

## SSE-S3 for the Terraform state bucket, not the project's own CMK
**Dec 5, 2026**

Tempting to give the orphaned CMK a job. Rejected: pointing state at a key Terraform manages recreates the exact circular dependency that bootstrapping out-of-band exists to avoid. A wrong key policy or a key pending deletion would lock Terraform out of its own state, and that is a very bad afternoon.

So the CMK found no new job and remains a deletion candidate.

---

## Native S3 locking instead of a DynamoDB lock table
**Dec 5, 2026**

`dynamodb_table` predates S3 conditional writes, is deprecated, and warns on every command. `use_lockfile = true` takes the lock in the bucket that already holds the state. One fewer resource to maintain and pay for.

Done in the safe order: `terraform plan` was run *before* deleting the table — plan has to take and release the lock to run at all, so "No changes" proved the new mechanism worked while the old one still existed as a fallback.

---

## A credential-free CI pipeline, and no `terraform plan` in it
**Dec 5, 2026**

Tests and validation need no AWS access, so they are given none. A pipeline with no secrets cannot leak any, runs identically on a fork's PR, and never fails because a key rotated.

`terraform plan` would need the state and, because this configuration carries the `google` provider, GCP credentials too — a second OIDC federation for a read-only convenience. Deferred, with the reason recorded rather than left as an unexplained gap.

---

## Return which cloud served the summary
**Dec 5, 2026**

The cross-cloud failover is the most interesting thing about this project and, until this change, it existed only in CloudWatch log lines nobody reads. `get_ai_insight` now returns `(text, provider)`, the response carries `ai_provider`, and the page renders a badge — green for Bedrock, **amber for Vertex**, amber specifically so a visitor registers that something switched clouds.

`_to_body` reads it with `.get("ai_provider", "unknown")`, because cache entries written before the change have no such field and a `KeyError` would have turned every cache hit from the preceding ten minutes into a 500.

---

## A narrow lint ruleset, excluding pyupgrade
**Dec 5, 2026**

`ruff`'s defaults flagged three working `.format()` calls as "should be f-strings" — identical behaviour, no defect addressed, and changing them means redeploying a Lambda for a style preference. The selected rules are `E, F, I, B`: real defects, import order, and bugbear traps.

`RUF032` and `FURB157` are excluded specifically because they flag `Decimal()` construction patterns the tests use **on purpose**, to demonstrate why `Decimal(str(value))` is required over `Decimal(value)`.

`ruff` is version-pinned. An unpinned linter means a pipeline that is green today can fail tomorrow on a release nobody asked for.

---

## Walk several NWS stations rather than trusting the nearest
**Dec 5, 2026**

`observationStations` comes back ordered by distance, and the original code took `features[0]`. But plenty of stations do not measure temperature, and any station can miss a reporting cycle — so whether a given city showed a temperature depended entirely on what happened to be closest to it. It looked random and was not.

Up to three stations are tried, keeping the first observation with an actual temperature, falling back to the nearest station's data if none have one. Each retry uses a 3-second timeout, because **API Gateway abandons an integration after 30 seconds** regardless of the Lambda's own setting.

---

## Hardcode the city list instead of adding a geocoder
**Dec 5, 2026**

A geocoder means a third-party API, another CORS surface and another rate limit, in order to turn a typed name into two numbers. NWS is US-only, so the useful set is small and finite, and "use my location" covers the rest of the country without anyone typing coordinates.

---

## No VPC for the Lambda
**Sept 2026, reaffirmed**

It was built with one and taken out. An off-VPC Lambda reaches CloudWatch Logs and every AWS API directly and for free. In a VPC it needs interface endpoints at roughly $7/month each, or a NAT gateway costing more than everything else combined. The VPC remains defined and unused, as the study artifact it was built to be — which is worth stating plainly rather than letting a reader assume it is load-bearing.

---

# Mistakes

Kept because the pattern is more useful than the individual errors.

## Committing a file that did not contain the fix — twice
**Dec 5, 2026**

`terraform/github-oidc.tf` was applied to AWS but left uncommitted, so the repository did not contain the thing that was running. Then `site/weather.js` was committed *without* the endpoint fix, and the verification that followed checked the working copy rather than the committed artifact — so it was reported as fixed when it was not.

**The lesson: verify the committed file, not the scratch copy.** Both failures look like success from where the change was made.

## Reasoning about the OIDC claim four times instead of decoding the token once
**Dec 5, 2026**

The trust policy looked correct, there was exactly one matching OIDC provider, and the error named no claim. Four rounds of theorising followed. What settled it in thirty seconds was a workflow step that fetched the token and printed its payload.

**The lesson: when a system tells you authorization failed but not why, make it tell you.** That step stays in `deploy.yml` permanently.

## Hiding a failure inside a multi-command paste
**Dec 5, 2026**

`aws iam create-policy` followed immediately by `attach-user-policy` in one block looked like it worked. The attach had actually raced IAM's eventual consistency and failed, and the error scrolled past — surfacing two steps later as a baffling `AccessDenied` on `CreateBucket`.

**The lesson: IAM commands go on their own line, where their output can be read.**

## An unexplained CI failure, left unexplained
**Dec 5, 2026**

`terraform validate` failed once in CI and has not recurred. Reproducing CI's exact commands against a clean copy of the repository passed. The leading theory — a missing required variable — was **wrong**, and ruled out by evidence: that variable has had no default for months and could not explain a job that was green the same morning.

It is recorded as unexplained rather than as solved. Most likely a provider-download hiccup on the runner.
