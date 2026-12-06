# Operations

What to do when something breaks, and where to look first.

**Dashboard:** CloudWatch → Dashboards → `weather-ai-dev-overview`
**Alerts go to:** the email in `budget_alert_email`, via the `weather-ai-dev-alerts` SNS topic

## Is it working?

Three checks, in increasing depth:

```bash
# 1. The API answers, with the CORS header the page needs
curl -s -D - -o /dev/null -H "Origin: https://amberdeneal.dev" \
  "https://api.amberdeneal.dev/?lat=38.9907&lon=-77.0261"

# 2. The site answers
curl -sI https://amberdeneal.dev/ | head -3

# 3. The counter answers
curl -s https://api.amberdeneal.dev/visits
```

For the weather page specifically, **curl is not sufficient** — it never executes `weather.js`. A CORS failure, a wrong endpoint and a dead network all look identical from inside the browser ("Failed to fetch"), so if the page misbehaves, open it and check the browser console, then compare against check 1 above. If curl gets a 200 with the header and the page does not work, the problem is in the JavaScript, not the infrastructure.

## The alarms, and what each one means

| Alarm | Threshold | What it means | First thing to do |
|---|---|---|---|
| `all-providers-failed` | any, 5 min | Bedrock **and** Vertex both failed. Every request is 502ing. | Check both providers' status. Look for `ALL PROVIDERS FAILED` in the Lambda log |
| `sustained-bedrock-failover` | >5 in 15 min | Bedrock is degraded; Vertex is carrying production | Nothing is broken for users. Check Bedrock's health and whether the model ID is still current |
| `api-lambda-errors` | any, 5 min | Unhandled exception, import failure, or a bad deploy | Read the most recent log stream. If it followed a deploy, the deploy is the suspect |
| `api-lambda-duration` | p95 > 8s, 2 periods | Running close to the timeout. Usually NWS or Bedrock being slow | Check which. The duration panel on the dashboard shows the trend |
| `api-lambda-throttles` | any, 5 min | Concurrency limit hit. At this traffic level that means a loop or an attack, not growth | Check invocation count on the dashboard. Consider a reserved-concurrency cap |
| `api-5xx` | any, 5 min | API Gateway itself is failing — integration, permissions, or gateway timeout | Catches things the Lambda's own error metric never sees |
| `resume-counter-errors` | >2 in 15 min | The visit counter is failing | Low urgency. The page renders correctly without it, by design |

## Reading the logs

```bash
# Live tail
aws logs tail /aws/lambda/weather-ai-api --follow

# Which cloud has been serving the summaries?
aws logs filter-log-events --log-group-name /aws/lambda/weather-ai-api \
  --filter-pattern '"ai_insight served by"' \
  --query 'events[].message' --output text | sort | uniq -c

# Total outages in the last day
aws logs filter-log-events --log-group-name /aws/lambda/weather-ai-api \
  --filter-pattern '"ALL PROVIDERS FAILED"' --start-time $(( ($(date +%s) - 86400) * 1000 ))
```

Log retention is **14 days**, set explicitly. An implicitly-created Lambda log group never expires, which is a slow and invisible cost leak — both log groups here are declared in Terraform for that reason.

## Common situations

**A city shows no temperature.** Expected, occasionally. NWS stations do not all measure temperature, and any station can miss a reporting cycle. The handler walks up to three stations and takes the first with a reading, but if none of the three have one the page shows a dash and says "not reported" — which is honest. Note that a cached entry keeps its nulls for the full TTL, so a city can look wrong for a few minutes after the underlying data recovers.

**The page shows stale content after a deploy.** CloudFront is asked to invalidate `/*` on every deploy, but propagation takes 1–5 minutes and the browser has its own cache on top. Hard-reload first. The HTML carries a 60-second cache and the CSS/JS 300 seconds.

**`from_cache` is always true.** That is the cache working. The TTL is `cache_ttl_seconds`, default 600. To see a fresh fetch, move a couple of decimal places — the cache key is rounded to two.

**An alarm fires and no email arrives.** Check the SNS subscription is confirmed, not pending:

```bash
aws sns list-subscriptions-by-topic \
  --topic-arn arn:aws:sns:us-east-1:354280290965:weather-ai-dev-alerts \
  --query 'Subscriptions[].[Protocol,SubscriptionArn]' --output text
```

`PendingConfirmation` instead of an ARN means the confirmation link was never clicked, and **every alarm here is decorative until it is**. This has happened before on the sibling project; it is the easiest possible way to have monitoring that does nothing.

## Cost

```bash
aws ce get-cost-and-usage \
  --time-period Start=$(date -v-30d +%Y-%m-%d),End=$(date +%Y-%m-%d) \
  --granularity MONTHLY --metrics UnblendedCost \
  --filter '{"Dimensions":{"Key":"RECORD_TYPE","Values":["Usage"]}}'
```

The `RECORD_TYPE=Usage` filter is not optional. Without it the query returns credits and refunds alongside usage and can cheerfully report **$0.00** for an account that is spending money — a trap this project walked into once already.

Budget alerts are in `terraform/budgets.tf` at 50/80/100% of `monthly_budget_usd`, on both actual and forecasted spend.

## Things that would be nice and are not here

- **No synthetic canary.** Nothing checks the site from outside on a schedule, so a total DNS or CloudFront failure would be noticed by a human first. CloudWatch Synthetics would cost a few dollars a month.
- **No alarm on the cache hit rate.** A collapse in hit rate would mean every request invoking a model — a cost problem rather than an availability one, and currently invisible.
- **No `terraform plan` in CI.** It needs GCP credentials too, since this configuration carries the `google` provider for the federation pool. See [Deployment](Deployment.md).
