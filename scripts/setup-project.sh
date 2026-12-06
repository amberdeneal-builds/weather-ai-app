#!/usr/bin/env bash
# Create a GitHub Project board for weather-ai-app and file the real remaining
# work as issues on it.
#
# Everything here comes from the repo's own docs/Decisions.md and
# docs/Operations.md - these are the items actually known to be open, not a
# generic backlog. Each issue says why it matters and what "done" means, so a
# reader can tell the difference between a decision and a leftover.
#
# Prerequisites:
#   brew install gh
#   gh auth login                 # browser flow, you do this yourself
#   gh auth refresh -s project    # the project scope is NOT granted by default
#
# Safe to re-run: it checks for an existing project and existing issue titles
# before creating anything.

set -euo pipefail

REPO="amberdeneal-builds/weather-ai-app"
PROJECT_TITLE="Weather AI"
OWNER="amberdeneal-builds"

echo "Repo:    ${REPO}"
echo "Project: ${PROJECT_TITLE}"
echo

# ---------------------------------------------------------------------------
# Labels
# ---------------------------------------------------------------------------

ensure_label() {
  local name="$1" color="$2" desc="$3"
  if gh label list --repo "${REPO}" --json name --jq '.[].name' | grep -qx "${name}"; then
    echo "[skip] label ${name}"
  else
    echo "[create] label ${name}"
    gh label create "${name}" --repo "${REPO}" --color "${color}" --description "${desc}"
  fi
}

ensure_label "cleanup"       "c5def5" "Leftovers from a change that already shipped"
ensure_label "cost"          "d4c5f9" "Affects the monthly bill"
ensure_label "observability" "bfd4f2" "Alarms, dashboards, logs"
ensure_label "writing"       "fef2c0" "Documentation or a published post"
ensure_label "security"      "f9d0c4" "Credentials, IAM, exposure"
ensure_label "nice-to-have"  "e4e669" "Real, but nothing depends on it"

# ---------------------------------------------------------------------------
# Project
# ---------------------------------------------------------------------------

PROJECT_NUMBER="$(gh project list --owner "${OWNER}" --format json \
  --jq ".projects[] | select(.title == \"${PROJECT_TITLE}\") | .number" 2>/dev/null || true)"

if [ -z "${PROJECT_NUMBER}" ]; then
  echo "[create] project ${PROJECT_TITLE}"
  PROJECT_NUMBER="$(gh project create --owner "${OWNER}" --title "${PROJECT_TITLE}" \
    --format json --jq '.number')"
else
  echo "[skip] project already exists as #${PROJECT_NUMBER}"
fi
echo "Project number: ${PROJECT_NUMBER}"
echo

# ---------------------------------------------------------------------------
# Issues
# ---------------------------------------------------------------------------

EXISTING="$(gh issue list --repo "${REPO}" --state all --limit 200 --json title --jq '.[].title')"

file_issue() {
  local title="$1" labels="$2" body="$3"
  if printf '%s\n' "${EXISTING}" | grep -qxF "${title}"; then
    echo "[skip] ${title}"
    return
  fi
  echo "[create] ${title}"
  local url
  url="$(gh issue create --repo "${REPO}" --title "${title}" --label "${labels}" --body "${body}")"
  gh project item-add "${PROJECT_NUMBER}" --owner "${OWNER}" --url "${url}" >/dev/null
}

file_issue "Decide the orphaned KMS CMK" "cleanup,cost" \
'The CMK in `terraform/kms.tf` encrypts nothing.

It was created to protect a Secrets Manager secret holding a GCP service-account key. That secret was destroyed on 2026-11-18 when the Vertex AI failover moved to Workload Identity Federation, and nothing has encrypted anything with the key since. Key rotation is enabled, so it is quietly rotating a key with no ciphertext.

It did not find a new job: the Terraform state bucket deliberately uses SSE-S3 rather than this CMK, because pointing state at a key Terraform manages would mean a wrong key policy or a pending deletion could lock Terraform out of its own state.

Roughly $1/month.

**Done when:** the key is either destroyed, or kept with the reason written down in `kms.tf`. Either is defensible; drifting is not. Note `kms_key_deletion_window_days` is 7, and deletion is reversible during that window with `CancelKeyDeletion`.

See `docs/Decisions.md`.'

file_issue "Strip Secrets Manager from the deployer policy" "cleanup,security" \
'`weather-ai-deployer-iam-ai-secrets` still grants Secrets Manager actions.

The deployer manages no Secrets Manager resources any more - the only secret this project ever had was destroyed in the WIF migration on 2026-11-18. A permission with nothing behind it is the same shape as the `kms:Decrypt` grant on `resources = ["*"]` that the migration already removed.

**Done when:** the Secrets Manager statements are gone from `iam/deployer-iam-ai-secrets-policy.json`, a new policy version is the default, and `terraform plan` still runs clean.

Scheduled as the Week 16 lab (2026-12-20), but it is a ten-minute change.'

file_issue "Re-run the AWS cost check" "cost" \
'The last real cost check was 2026-10-15: September $5.33, October tracking to roughly $2.87/month.

Five things have changed since: Secrets Manager came off the bill (Nov 18), the resume counter went on (Nov 23), S3 + CloudFront went on (Dec 5), the Terraform state bucket and lock table went on (Dec 5, lock table since deleted), and CloudWatch alarms plus a dashboard went on (Dec 5).

Expected impact is close to zero - CloudFront sits in a permanent free tier, ACM is free, the alarms are pennies - but "expected" is not "measured", and one flagged oddity was never chased: September ran *higher* than August, the opposite of what you would expect right after turning something off.

```bash
aws ce get-cost-and-usage \
  --time-period Start=$(date -v-60d +%Y-%m-%d),End=$(date +%Y-%m-%d) \
  --granularity MONTHLY --metrics UnblendedCost \
  --group-by Type=DIMENSION,Key=SERVICE \
  --filter '"'"'{"Dimensions":{"Key":"RECORD_TYPE","Values":["Usage"]}}'"'"'
```

**The `RECORD_TYPE=Usage` filter is not optional** - without it the query returns credits alongside usage and can report $0.00 for an account that is spending money. This project walked into that once already.

**Done when:** the per-service numbers are recorded and `terraform/budgets.tf`s thresholds are either confirmed or changed with a reason.'

file_issue "Confirm no dangling GCP service-account binding" "cleanup,security" \
'After `weather-ai-vertex-failover` was deleted in the WIF migration, the GCP project IAM policy may still carry a `deleted:serviceAccount:` member - a tombstone entry that grants nothing but clutters the policy and confuses an audit.

Unverified since 2026-11-24. One read-only command:

```bash
gcloud projects get-iam-policy weather-ai-507817 \
  --flatten="bindings[].members" \
  --filter="bindings.members:deleted" \
  --format="table(bindings.role,bindings.members)"
```

**Done when:** the output is either empty, or the stale bindings have been removed.'

file_issue "Tag v1.0" "writing" \
'Weather AI has no release tag, and it has earned one.

As of 2026-12-05 it is: live, tested (52 tests at 92% coverage), monitored (7 alarms to a confirmed subscription), self-deploying over OIDC, with remote locked state, a working cross-cloud failover, a public front end, and no long-lived credential anywhere in it.

**Done when:** `v1.0.0` is tagged and pushed, with release notes that say what it does rather than listing commits. `docs/Home.md` is a reasonable starting point.'

file_issue "Publish the decoupled public proof-of-concept repo" "writing" \
'A separate public repo demonstrating the serverless ingestion pattern - Lambda plus EventBridge - cleanly separated from anything proprietary.

The point of the split: the public repo shows the pattern, the private repo holds the product. `pacer-ai-core` stays private.

**Done when:** the repo stands alone, builds, and reveals nothing from `pacer-ai-core`.

Scheduled for Week 22.'

file_issue "Refactor bedrock_service.py to the Converse API" "nice-to-have" \
'The Bedrock call currently uses raw `invoke_model` with a hand-built `anthropic_version` body. The Converse API is the current best practice: a unified message format across models, with inference configuration, tool use and streaming available.

**The failover test is the acceptance criterion.** After the refactor, forcing a Bedrock failure must still produce `ai_insight served by: vertex (bedrock failover)` in CloudWatch, and the existing tests covering both providers must still pass.

Scheduled for Week 37, and genuinely optional - the current call works.'

file_issue "Write the Cloud Resume Challenge post (Step 11)" "writing" \
'The last remaining step of the Challenge. Steps 1-10 are complete.

There is more material than one post can carry, so pick three and tell them properly:

- **Retiring a long-lived cross-cloud credential.** What Workload Identity Federation actually does, and the detail the whole thing depended on: `google-auth` reads AWS credentials from environment variables *before* trying the EC2 metadata service, which Lambda does not have.
- **The OIDC subject claim nobody documents.** Every AWS guide shows `repo:OWNER/REPO:ref:...`; GitHub sends `repo:OWNER@ID/REPO@ID:ref:...`. The error names no claim. Four failed runs, fixed by decoding the token.
- **The Pub/Sub schema mismatch that failed silently for hours** with zero logging anywhere, while every individual health check looked fine.
- The domain-registration detour and the Cloudflare pivot.
- The `$0.00` Cost Explorer trap.
- A total AI outage that returned a 502 and logged **nothing at all** - found while writing the alarms.

**Done when:** it is published and linked from the resume site.

Worth saying in it: the Challenge got done out of order. Step 1 was a certification already held, and Steps 7-9 were finished before Step 2. That is what actually happens.'

file_issue "Add a synthetic check from outside the system" "observability,nice-to-have" \
'Nothing currently checks the site from outside on a schedule.

Every alarm in place is internal - Lambda errors, API Gateway 5xx, log metric filters. A total DNS failure, an expired certificate, or a CloudFront misconfiguration would produce **no alarm at all**, because from AWS metrics nothing is wrong. A human would notice first.

Options: a CloudWatch Synthetics canary (a few dollars a month), or a scheduled GitHub Actions job that curls the site and opens an issue on failure (free, less reliable, and down when GitHub is).

**Done when:** something outside this account checks that `https://amberdeneal.dev` returns 200 on a schedule, and complains when it does not.'

file_issue "Add www.amberdeneal.dev" "nice-to-have" \
'Only the apex is served. `www.amberdeneal.dev` is not on the certificate and not in the distribution aliases, so it does not resolve to the site.

This was deliberate: `resume_site_origin` pins the counter CORS header to one origin, and a visitor arriving on `www` would get a page that looks perfect with a silently missing visit count.

Adding it is not just a DNS record. It needs `www` in `subject_alternative_names` (which **replaces the certificate** and produces another manual Cloudflare validation record), in the distribution `aliases`, a second DNS record, a redirect to one canonical host, and a widened allowed origin.

**Done when:** `www` either redirects to the apex with a working counter, or is consciously left alone with the reason recorded.'

echo
echo "Done."
echo "Board: https://github.com/orgs/${OWNER}/projects/${PROJECT_NUMBER}"
echo "   or: https://github.com/users/${OWNER}/projects/${PROJECT_NUMBER}"
echo "Issues: https://github.com/${REPO}/issues"
