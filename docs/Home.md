# Weather AI

A serverless weather API that pairs live National Weather Service data with an AI-written summary — and fails over to **a different cloud provider** if the primary model is unavailable, authenticating with no stored credential anywhere in the path.

Built as Forrest Brazeal's [Cloud Resume Challenge](https://cloudresumechallenge.dev/), then taken past it.

| | |
|---|---|
| **Try it** | [amberdeneal.dev/weather.html](https://amberdeneal.dev/weather.html) |
| **Raw API** | [api.amberdeneal.dev/?lat=38.9907&lon=-77.0261](https://api.amberdeneal.dev/?lat=38.9907&lon=-77.0261) |
| **Résumé site** | [amberdeneal.dev](https://amberdeneal.dev) |
| **Source** | [github.com/amberdeneal-builds/weather-ai-app](https://github.com/amberdeneal-builds/weather-ai-app) |

## Pages

- **[Architecture](Architecture.md)** — the whole system in one diagram, the request path, where the data lives, and what is deliberately absent
- **[Cross-Cloud Failover](Cross-Cloud-Failover.md)** — how a Lambda authenticates to Google Cloud with no key, and how it was proven
- **[Deployment](Deployment.md)** — remote state, CI, OIDC, and who owns which objects
- **[Operations](Operations.md)** — the alarms, what each one means, and what to do first
- **[Decisions](Decisions.md)** — the non-obvious choices and their reasoning, including the mistakes

## The short version

```
browser → Cloudflare DNS → CloudFront → private S3          (the site)
browser → Cloudflare DNS → API Gateway → Lambda             (the API)
                                           ├→ DynamoDB cache (TTL)
                                           ├→ api.weather.gov
                                           ├→ Bedrock        (primary)
                                           └→ Vertex AI      (failover, via WIF)
```

## What is unusual about it

**No long-lived credential exists anywhere in this project.** Not one access key, not one service-account key, not one secret in a vault. The Lambda reaches Google Cloud by signing an AWS STS request with its own execution role, which GCP verifies against a workload identity pool pinned to that single account and role. GitHub Actions reaches AWS the same way, with an OIDC token trusted by a role pinned to one repository and one branch. Every token in the system expires on its own.

**The failover is visible.** The API returns which cloud answered, and the page shows it as a badge. Most cross-cloud resilience work is invisible until the day it matters; this one you can watch.

**It is monitored, not just deployed.** Seven CloudWatch alarms reaching a *confirmed* email subscription, plus two log metric filters that turn specific log lines into metrics — one counting Bedrock failovers, one catching the case where both clouds fail. That second one found a real bug: a total AI outage used to return a 502 and log nothing at all.

**Everything is Terraform**, including the parts that were originally created by hand in the console and later imported.

## Numbers

| | |
|---|---|
| Tests | 52, at 92% coverage |
| CloudWatch alarms | 7 |
| Managed policies on the deploy user | 6 of AWS's limit of 10 |
| Long-lived credentials | 0 |
| Monthly cost | A few dollars, most of it unrelated to this app |

## Status

The Cloud Resume Challenge's steps 1 through 10 are complete. Step 11, the write-up, is outstanding.

Known open items are listed at the end of [Decisions](Decisions.md) and in [Operations](Operations.md) under "Things that would be nice and are not here" — including an orphaned KMS key that encrypts nothing, a dead Secrets Manager grant on the deploy user, and the absence of any synthetic check from outside the system.
