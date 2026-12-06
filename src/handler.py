"""Weather AI Lambda - real weather lookup + Bedrock/Vertex AI insight.

Given a latitude/longitude, fetches current conditions and today's forecast
from the National Weather Service (api.weather.gov - free, no API key), asks
Bedrock (Claude Haiku 4.5, via its US inference profile) for a short human-
readable insight, and caches the combined result in DynamoDB for
CACHE_TTL_SECONDS.

If Bedrock is unavailable, get_ai_insight() fails over to GCP Vertex AI
(Gemini), authenticating with this Lambda's own AWS execution role through
Workload Identity Federation - there is no key and no secret anywhere in the
path. See _get_gcp_access_token(). Only if *both* providers fail does a
request surface as a 502.
"""

import json
import os
import time
import urllib.error
import urllib.request
from decimal import Decimal

import boto3
from botocore.exceptions import ClientError
from google.auth import aws as google_auth_aws
from google.auth.transport.requests import Request as GoogleAuthRequest

TABLE_NAME = os.environ["TABLE_NAME"]
BEDROCK_MODEL_ID = os.environ["BEDROCK_MODEL_ID"]
CACHE_TTL_SECONDS = int(os.environ.get("CACHE_TTL_SECONDS", "600"))
NWS_USER_AGENT = os.environ.get(
    "NWS_USER_AGENT", "weather-ai-app (https://github.com/amberdeneal-builds/weather-ai-app)"
)

# The weather page is served from the site's own domain, the API from a
# different host, so the browser needs an explicit Access-Control-Allow-Origin
# or it discards a perfectly good 200 before any JavaScript sees it. Scoped to
# one origin rather than "*" wherever the variable is set. "*" is the default
# only so a curl from a terminal and a local file still work during
# development.
ALLOWED_ORIGIN = os.environ.get("WEATHER_ALLOWED_ORIGIN", "*")

# GCP Vertex AI failover - used by get_ai_insight() only when Bedrock fails.
GCP_PROJECT_ID = os.environ.get("GCP_PROJECT_ID")
GCP_VERTEX_LOCATION = os.environ.get("GCP_VERTEX_LOCATION", "us-central1")
GCP_VERTEX_MODEL_ID = os.environ.get("GCP_VERTEX_MODEL_ID", "gemini-2.5-flash")
# Workload Identity Federation - the Lambda's own AWS execution role is the
# identity GCP trusts. There is no key and no secret to read.
GCP_PROJECT_NUMBER = os.environ.get("GCP_PROJECT_NUMBER")
GCP_WIF_POOL_ID = os.environ.get("GCP_WIF_POOL_ID")
GCP_WIF_PROVIDER_ID = os.environ.get("GCP_WIF_PROVIDER_ID")

dynamodb = boto3.resource("dynamodb")
table = dynamodb.Table(TABLE_NAME)
bedrock = boto3.client("bedrock-runtime")

# Cached across warm Lambda invocations so a GCP service-account credential
# (and its signed access token) isn't re-fetched/re-signed on every request -
# only refreshed once it actually expires. None until the first Vertex call.
_gcp_credentials = None


class UpstreamError(Exception):
    """NWS or Bedrock failed in a way the caller should see as a 502, not a 500."""


def _to_dynamodb_safe(value):
    """DynamoDB's boto3 resource layer rejects native Python floats outright
    ("Float types are not supported. Use Decimal types instead.") - NWS's
    JSON response parses numbers like temperature into plain floats, so
    everything written to the table has to be walked and converted first.
    str(value) avoids binary float imprecision (Decimal(0.1) != Decimal("0.1"))."""
    if isinstance(value, float):
        return Decimal(str(value))
    if isinstance(value, dict):
        return {k: _to_dynamodb_safe(v) for k, v in value.items()}
    if isinstance(value, list):
        return [_to_dynamodb_safe(v) for v in value]
    return value


def _from_dynamodb_safe(value):
    """The inverse conversion for cache hits read back from DynamoDB: Decimal
    -> int or float, so the JSON response has real numbers instead of the
    stringified Decimals json.dumps(..., default=str) would otherwise produce."""
    if isinstance(value, Decimal):
        return int(value) if value % 1 == 0 else float(value)
    if isinstance(value, dict):
        return {k: _from_dynamodb_safe(v) for k, v in value.items()}
    if isinstance(value, list):
        return [_from_dynamodb_safe(v) for v in value]
    return value


def _nws_get(url, timeout=5):
    req = urllib.request.Request(
        url,
        headers={"User-Agent": NWS_USER_AGENT, "Accept": "application/geo+json"},
    )
    try:
        with urllib.request.urlopen(req, timeout=timeout) as resp:
            return json.loads(resp.read())
    except urllib.error.HTTPError as e:
        raise UpstreamError(f"NWS request failed ({e.code}) for {url}") from e
    except urllib.error.URLError as e:
        raise UpstreamError(f"NWS request failed ({e.reason}) for {url}") from e


def get_current_conditions(lat, lon):
    """NWS is a multi-step API: lat/lon -> grid point -> nearest station's
    latest observation, plus a separate forecast lookup for today's outlook."""
    points = _nws_get(f"https://api.weather.gov/points/{lat},{lon}")
    props = points["properties"]

    stations = _nws_get(props["observationStations"])
    features = stations.get("features") or []
    if not features:
        raise UpstreamError(f"NWS returned no observation stations for {lat},{lon}")

    # observationStations comes back ordered by proximity, but the NEAREST
    # station is not reliably the best-reporting one. Plenty of stations do not
    # measure temperature at all, and any station can simply miss a reporting
    # cycle - either way "temperature" comes back null and the page shows a
    # dash. Taking features[0] and hoping was why some cities had no
    # temperature and others did, apparently at random.
    #
    # So: walk the first few and keep the first observation that actually has a
    # temperature, falling back to the nearest station's data if none of them
    # do (humidity, pressure and the text description are still worth having).
    #
    # Capped at three attempts with a shorter per-call timeout, because API
    # Gateway's HTTP API abandons an integration after 30 seconds regardless of
    # what the Lambda's own timeout says. Worst-case budget: points 5s +
    # station list 5s + three observations at 3s + forecast 5s = 24s, leaving
    # room for the Bedrock call that follows.
    obs = None
    station_id = None
    tried = []

    for feature in features[:3]:
        candidate = (feature.get("properties") or {}).get("stationIdentifier")
        if not candidate:
            continue
        tried.append(candidate)
        try:
            latest = _nws_get(
                f"https://api.weather.gov/stations/{candidate}/observations/latest",
                timeout=3,
            )
        except UpstreamError:
            # One dead station is not a failed request. Try the next.
            continue

        candidate_obs = latest.get("properties") or {}
        if (candidate_obs.get("temperature") or {}).get("value") is not None:
            obs, station_id = candidate_obs, candidate
            break
        if obs is None:
            obs, station_id = candidate_obs, candidate

    if obs is None:
        raise UpstreamError(
            "NWS returned no usable observation from " + (", ".join(tried) or "any station")
        )

    if len(tried) > 1:
        print(f"conditions: used station {station_id} after trying {', '.join(tried)}")

    forecast = _nws_get(props["forecast"])
    periods = (forecast.get("properties") or {}).get("periods") or []
    today = periods[0] if periods else {}

    def _value(field):
        return (obs.get(field) or {}).get("value")

    return {
        "station": station_id,
        "temperature_c": _value("temperature"),
        "relative_humidity_pct": _value("relativeHumidity"),
        "wind_speed_kmh": _value("windSpeed"),
        "barometric_pressure_pa": _value("barometricPressure"),
        "text_description": obs.get("textDescription"),
        "forecast_short": today.get("shortForecast"),
        "forecast_detailed": today.get("detailedForecast"),
    }


def _get_gcp_access_token():
    """Mint (once) and refresh (as needed) a short-lived GCP access token via
    Workload Identity Federation. No key material is involved: google-auth
    signs an AWS STS GetCallerIdentity request with this Lambda's own
    execution-role credentials, GCP verifies that signature against the
    workload identity pool, and returns a token that expires on its own.

    google-auth reads the AWS credentials and region from the AWS_* environment
    variables Lambda already sets, before it ever tries the EC2 metadata
    service - which Lambda does not have. See google/auth/aws.py,
    get_aws_security_credentials() and get_aws_region()."""
    global _gcp_credentials
    if _gcp_credentials is None:
        missing = [
            name
            for name, value in (
                ("GCP_PROJECT_NUMBER", GCP_PROJECT_NUMBER),
                ("GCP_WIF_POOL_ID", GCP_WIF_POOL_ID),
                ("GCP_WIF_PROVIDER_ID", GCP_WIF_PROVIDER_ID),
            )
            if not value
        ]
        if missing:
            raise UpstreamError(
                "Vertex AI failover is not configured: missing " + ", ".join(missing)
            )
        audience = (
            "//iam.googleapis.com/projects/{number}/locations/global"
            "/workloadIdentityPools/{pool}/providers/{provider}"
        ).format(
            number=GCP_PROJECT_NUMBER, pool=GCP_WIF_POOL_ID, provider=GCP_WIF_PROVIDER_ID
        )
        _gcp_credentials = google_auth_aws.Credentials.from_info(
            {
                "type": "external_account",
                "audience": audience,
                "subject_token_type": "urn:ietf:params:aws:token-type:aws4_request",
                "token_url": "https://sts.googleapis.com/v1/token",
                "credential_source": {
                    "environment_id": "aws1",
                    "regional_cred_verification_url": (
                        "https://sts.{region}.amazonaws.com"
                        "?Action=GetCallerIdentity&Version=2011-06-15"
                    ),
                },
            },
            scopes=["https://www.googleapis.com/auth/cloud-platform"],
        )
    if not _gcp_credentials.valid:
        _gcp_credentials.refresh(GoogleAuthRequest())
    return _gcp_credentials.token


def _invoke_vertex(prompt):
    """GCP Vertex AI (Gemini) failover for get_ai_insight() - only called when
    Bedrock itself fails. Any failure here (auth, network, an unexpected
    response shape) is surfaced as UpstreamError so the caller can report
    "both providers failed" instead of a raw traceback."""
    try:
        token = _get_gcp_access_token()
        url = (
            f"https://{GCP_VERTEX_LOCATION}-aiplatform.googleapis.com/v1/projects/"
            f"{GCP_PROJECT_ID}/locations/{GCP_VERTEX_LOCATION}/publishers/google/models/"
            f"{GCP_VERTEX_MODEL_ID}:generateContent"
        )
        body = json.dumps({"contents": [{"role": "user", "parts": [{"text": prompt}]}]}).encode()
        req = urllib.request.Request(
            url,
            data=body,
            headers={"Authorization": f"Bearer {token}", "Content-Type": "application/json"},
            method="POST",
        )
        with urllib.request.urlopen(req, timeout=10) as resp:
            payload = json.loads(resp.read())
        return payload["candidates"][0]["content"]["parts"][0]["text"].strip()
    except Exception as e:
        raise UpstreamError(f"Vertex AI invoke failed: {e}") from e


def get_ai_insight(conditions, city_label):
    """Bedrock is the primary AI-insight provider; GCP Vertex AI (Gemini) is
    the cross-cloud failover if Bedrock is unavailable for any reason.

    Returns (insight_text, provider) where provider is "bedrock" or "vertex".
    The provider is returned rather than only logged so the response can say
    which cloud answered - the failover is the whole point of this project, and
    burying the evidence in CloudWatch means nobody ever sees it work."""
    prompt = (
        f"Current weather for {city_label}: {json.dumps(conditions)}. "
        "In 2-3 friendly sentences, tell the user what to expect today and "
        "one practical thing to plan around (clothing, travel, outdoor plans). "
        "No preamble, no markdown."
    )
    bedrock_body = json.dumps(
        {
            "anthropic_version": "bedrock-2023-05-31",
            "max_tokens": 200,
            "messages": [{"role": "user", "content": prompt}],
        }
    )
    try:
        response = bedrock.invoke_model(modelId=BEDROCK_MODEL_ID, body=bedrock_body)
        payload = json.loads(response["body"].read())
        print("ai_insight served by: bedrock")
        return payload["content"][0]["text"].strip(), "bedrock"
    except ClientError as bedrock_error:
        print(f"ai_insight: bedrock failed ({bedrock_error}); trying vertex failover")
        try:
            result = _invoke_vertex(prompt)
            print("ai_insight served by: vertex (bedrock failover)")
            return result, "vertex"
        except UpstreamError as vertex_error:
            # Logged, not just raised. Until Dec 5, 2026 this path produced a
            # 502 and nothing else: lambda_handler catches UpstreamError and
            # returns the status, so a total AI outage - both clouds down -
            # left no trace in CloudWatch beyond an HTTP code nobody was
            # watching. This line is what the ALL_PROVIDERS_FAILED metric
            # filter in monitoring.tf matches on, and what pages a human.
            print("ai_insight: ALL PROVIDERS FAILED")
            raise UpstreamError(
                f"Bedrock invoke failed ({bedrock_error}); Vertex AI failover also failed ({vertex_error})"
            ) from vertex_error


def lambda_handler(event, context):
    params = (event or {}).get("queryStringParameters") or {}
    try:
        lat = float(params["lat"])
        lon = float(params["lon"])
    except (KeyError, TypeError, ValueError):
        return _response(400, {"error": "lat and lon query parameters are required (decimal degrees)"})

    city_label = params.get("city", f"{lat},{lon}")
    cache_key = f"weather#{lat:.2f},{lon:.2f}"
    now = int(time.time())

    cached = table.get_item(Key={"cache_key": cache_key}).get("Item")
    if cached and cached.get("expires_at", 0) > now:
        return _response(200, _to_body(_from_dynamodb_safe(cached), from_cache=True))

    try:
        conditions = get_current_conditions(lat, lon)
        insight, ai_provider = get_ai_insight(conditions, city_label)
    except UpstreamError as e:
        return _response(502, {"error": str(e)})

    item = {
        "cache_key": cache_key,
        "city": city_label,
        "conditions": conditions,
        "ai_insight": insight,
        "ai_provider": ai_provider,
        "checked_at": now,
        "expires_at": now + CACHE_TTL_SECONDS,
    }
    table.put_item(Item=_to_dynamodb_safe(item))

    return _response(200, _to_body(item, from_cache=False))


def _to_body(item, from_cache):
    return {
        "city": item["city"],
        "conditions": item["conditions"],
        "ai_insight": item["ai_insight"],
        # .get with a fallback, because cache entries written before Dec 6,
        # 2026 have no ai_provider field and a KeyError here would turn every
        # cache hit from the previous ten minutes into a 500.
        "ai_provider": item.get("ai_provider", "unknown"),
        "checked_at": item["checked_at"],
        "from_cache": from_cache,
    }


def _response(status_code, payload):
    return {
        "statusCode": status_code,
        "headers": {
            "Content-Type": "application/json",
            "Access-Control-Allow-Origin": ALLOWED_ORIGIN,
            # The cache lives in DynamoDB with its own TTL, deliberately not in
            # the browser. A browser cache would hide from_cache and make the
            # caching behaviour impossible to demonstrate.
            "Cache-Control": "no-store",
        },
        "body": json.dumps(payload, default=str),
    }
