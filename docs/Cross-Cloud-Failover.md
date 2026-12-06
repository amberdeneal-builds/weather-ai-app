# Cross-Cloud Failover

The feature this project exists to demonstrate: when Amazon Bedrock is unavailable, the same Lambda gets its AI summary from **Google Vertex AI instead** — authenticating with no stored credential of any kind.

Visible evidence: load [/weather.html](https://amberdeneal.dev/weather.html) and look at the badge beside the summary. Green means Bedrock answered. **Amber means the request crossed clouds.**

## How the authentication works

The naive version of this is a GCP service-account JSON key sitting in AWS Secrets Manager. That is how it was built in September 2026, and it was replaced on **November 18, 2026**, because a long-lived key is a long-lived liability: it has to be stored, granted decrypt rights, rotated, and audited, and if it leaks it is valid until somebody notices.

Workload Identity Federation removes the key entirely.

```mermaid
sequenceDiagram
    autonumber
    participant L as Lambda<br/>weather-ai-api
    participant STS as AWS STS
    participant G as GCP STS<br/>sts.googleapis.com
    participant V as Vertex AI

    Note over L: Bedrock has just failed
    L->>L: google-auth reads AWS_ACCESS_KEY_ID,<br/>AWS_SECRET_ACCESS_KEY, AWS_SESSION_TOKEN,<br/>AWS_REGION from the environment
    L->>L: Sign a GetCallerIdentity request<br/>with the execution role's own credentials
    L->>G: Exchange the signed request<br/>for a federated token
    G->>STS: Verify the signature
    STS-->>G: This is weather-ai-dev-lambda-exec<br/>in account 3542...
    G->>G: Check attribute_condition:<br/>correct account AND correct role?
    G-->>L: Access token, valid one hour
    L->>V: generateContent, Bearer token
    V-->>L: Summary text
    Note over L: Log line:<br/>"ai_insight served by:<br/>vertex (bedrock failover)"
```

The key detail that makes this work on Lambda at all: **`google-auth` reads the AWS credentials and region from environment variables before it tries the EC2 metadata service.** Lambda has those variables and does not have metadata. Without that ordering the library would hang looking for an endpoint that isn't there. It is documented behaviour but not prominently, and it is the single fact the whole migration depended on.

## What GCP trusts, precisely

The workload identity pool's provider carries an `attribute_condition` pinning **both** the AWS account ID and the single IAM role name. Another role in the same account cannot use it; the same role in another account cannot use it.

And `roles/aiplatform.user` is granted to a `principalSet://` — the federated identity directly — rather than to a GCP service account. That distinction matters: with no service account in the path, there is nothing in GCP left to impersonate, and no key that could be created for it later.

Week 15's lab hardens exactly that, by applying the `iam.disableServiceAccountKeyCreation` Organization Policy constraint so the retired credential cannot be recreated by accident. A constraint nobody has seen bite is a setting, not a control.

## How it was verified

Not by reading the code. On **November 18, 2026**, a cold start that lost Bedrock logged:

```
ai_insight served by: vertex (bedrock failover)
```

on a build with **no Secrets Manager call path compiled in at all**. Only after that log line appeared were the secret, the service account, the `kms:Decrypt` grant and the local key file deleted. Proving the new path works before removing the old one is the whole discipline.

That exact string is now asserted by a unit test and matched by a CloudWatch metric filter. It stopped being incidental and became load-bearing evidence.

## Failure modes, and what each one does

| What fails | What happens | What you see |
|---|---|---|
| Bedrock throws | Vertex AI serves the summary | Amber badge; `BedrockFailoverCount` increments |
| Bedrock **and** Vertex fail | HTTP 502, nothing cached | `ALL PROVIDERS FAILED` logged; alarm fires |
| NWS unreachable | HTTP 502 before any model is called | Amber warning box on the page |
| Vertex misconfigured | Caught and reported as "both providers failed" | The error names which env vars are missing |

A total outage used to return a 502 and **log nothing at all** — `lambda_handler` caught the exception and turned it into a status code, so the worst possible failure left no trace beyond an HTTP code nobody was watching. That was found and fixed on December 5, 2026 while writing the alarms, which is a good argument for writing the alarms.

## One failover is success, not failure

The alarm on `BedrockFailoverCount` has a threshold of **five in fifteen minutes**, not one. A single failover is the system doing precisely what it was built to do, and paging someone for it would train them to ignore the alarm.

What matters is the **rate**. If it climbs from occasional to constant, Bedrock is degraded and the cross-cloud path is quietly carrying production traffic — which is worth knowing, and which is invisible without the metric filter, because the fact lived only in log lines nobody reads.

## The same pattern, twice more

Federated identity replaced stored credentials in three places in this project, and it is the same idea each time:

- **Lambda to Vertex AI** — the Lambda's AWS role, trusted by GCP.
- **GitHub Actions to AWS** — a workflow's OIDC token, trusted by an IAM role pinned to one repository and one branch. See [Deployment](Deployment.md).
- **`pacer-ai-core`'s publisher to Pub/Sub** — built this way from the start, in October 2026, deliberately not taking the key shortcut.

No access key exists anywhere in either project.
