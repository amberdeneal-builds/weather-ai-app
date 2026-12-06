# Architecture

Weather AI is a serverless API that pairs live National Weather Service data with an AI-written summary, and fails over to a **different cloud provider** if the primary model is unavailable. Everything below is defined in Terraform in this repository.

## The whole system

```mermaid
flowchart TB
    subgraph browser["Visitor's browser"]
        page["/weather.html<br/>plain HTML + JS"]
        resume["/ — résumé<br/>+ visit counter"]
    end

    subgraph cloudflare["Cloudflare"]
        dns["DNS only, grey cloud<br/>amberdeneal.dev<br/>api.amberdeneal.dev"]
    end

    subgraph aws["AWS · us-east-1"]
        cf["CloudFront<br/>PriceClass_100"]
        s3[("S3 — private<br/>site bucket")]
        oac["Origin Access<br/>Control (SigV4)"]
        apigw["API Gateway<br/>HTTP API"]
        lambda["Lambda<br/>weather-ai-api<br/>Python 3.13"]
        counter["Lambda<br/>resume-counter"]
        cache[("DynamoDB<br/>weather-ai-cache<br/>TTL")]
        visits[("DynamoDB<br/>resume-visits")]
        bedrock["Bedrock<br/>Claude Haiku 4.5"]
    end

    subgraph nws["National Weather Service"]
        api["api.weather.gov<br/>no API key"]
    end

    subgraph gcp["Google Cloud"]
        pool["Workload Identity<br/>Pool + AWS provider"]
        vertex["Vertex AI<br/>Gemini 2.5 Flash"]
    end

    page -->|"GET /?lat=&lon="| dns
    resume -->|"GET /visits"| dns
    dns --> cf
    dns --> apigw
    cf -->|"signed request"| oac
    oac --> s3
    apigw --> lambda
    apigw --> counter
    counter --> visits
    lambda <-->|"read / write"| cache
    lambda -->|"4 calls:<br/>point → stations →<br/>observation → forecast"| api
    lambda -->|"primary"| bedrock
    lambda -.->|"failover only"| pool
    pool -->|"short-lived token"| vertex

    classDef awsFill fill:#fff4e6,stroke:#d9822b,color:#1b1d1f
    classDef gcpFill fill:#e8f0fe,stroke:#4285f4,color:#1b1d1f
    classDef extFill fill:#f1f3f4,stroke:#80868b,color:#1b1d1f
    class cf,s3,oac,apigw,lambda,counter,cache,visits,bedrock awsFill
    class pool,vertex gcpFill
    class api,dns extFill
```

## Request path, step by step

A request for `GET /?lat=38.99&lon=-77.03`:

1. **Cache check.** The Lambda builds a cache key rounded to two decimal places — `weather#38.99,-77.03` — and reads DynamoDB. Rounding matters: without it, every pixel of a map drag would be a separate cache entry and a separate model invocation. A fresh entry returns immediately, with no NWS call and no model cost.

2. **Four NWS calls.** The National Weather Service API is deliberately multi-step: coordinates resolve to a grid point, the grid point yields a list of observation stations ordered by distance, a station yields its latest observation, and a separate call fetches today's forecast.

   The station list is walked rather than trusted. Plenty of stations do not measure temperature, and any station can miss a reporting cycle, so the handler tries up to three and keeps the first observation with an actual temperature. Each retry uses a 3-second timeout, because **API Gateway abandons an integration after 30 seconds** no matter what the Lambda's own timeout says.

3. **Bedrock.** Claude Haiku 4.5, through its `us.` cross-Region inference profile — the bare foundation model is not offered for direct in-Region invocation in us-east-1.

4. **Vertex AI, only if Bedrock fails.** See [Cross-Cloud Failover](Cross-Cloud-Failover.md). The response carries `ai_provider`, so the page can say which cloud answered.

5. **Cache write and response.** The combined result is written with a TTL and returned as JSON with a CORS header scoped to the site's single origin.

## Where the data lives

| Store | Holds | Notes |
|---|---|---|
| `weather-ai-cache` | Weather + insight by rounded coordinate | On-demand billing, TTL-expired |
| `weather-ai-dev-resume-visits` | One counter row | Incremented server-side by DynamoDB, not read-then-written |
| `weather-ai-dev-resume-site` | The site's files | Private; only CloudFront can read it |
| `weather-ai-tfstate-<account>` | Terraform state | Versioned, SSE-S3, native S3 locking |

## Two type conversions that matter

DynamoDB's boto3 resource layer **rejects native Python floats outright** — `Float types are not supported. Use Decimal types instead.` NWS parses temperature and pressure into exactly that. So everything written to the table is walked and converted, and `Decimal(str(value))` is used rather than `Decimal(value)`, because the latter inherits the float's binary imprecision: `Decimal(0.1)` is `0.1000000000000000055511151231257827`.

The inverse runs on the way out, so a cache hit returns real JSON numbers instead of quoted strings.

## What is deliberately absent

- **No VPC for the Lambda.** It was built with one and taken out. An off-VPC Lambda reaches CloudWatch Logs and every AWS API directly and for free; in a VPC it needs either interface endpoints (about $7/month each) or a NAT gateway. The VPC is still defined, unused, as the Domain-1 study artifact it was built to be.
- **No NAT gateway**, for the same reason. The cost of one would exceed the entire rest of the bill many times over.
- **No Route 53.** DNS is at Cloudflare, which also avoids Route 53's fixed $0.50/month per hosted zone — the only guaranteed monthly charge this architecture would otherwise carry.
- **No API key on NWS.** It asks for a descriptive `User-Agent` instead, and rate-limits anonymous traffic harder. The header is a functional requirement, not politeness.

## Cost

Measured run-rate is a few dollars a month, most of it historically an unrelated EC2 instance. CloudFront sits inside a permanent free tier of 1 TB egress and 10 million requests; ACM certificates are free including renewal; S3-to-CloudFront transfer is not billed; DynamoDB on-demand at this volume rounds to nothing.

The one item paying for nothing is the KMS CMK — about a dollar a month, encrypting no ciphertext since the Secrets Manager secret it guarded was retired. It is a deletion candidate, not a cost of doing business.
