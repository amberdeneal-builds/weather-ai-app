"""Tests for src/handler.py.

Grouped by what they protect rather than by function, because the point of
each one is a specific way this code has broken or could break:

  * the Decimal conversions, which are the single most fragile part of the
    handler - DynamoDB's resource layer rejects native floats outright, and
    this bit the real build during development;
  * the Bedrock-to-Vertex failover, which is the project's headline feature
    and is otherwise only ever exercised by a real outage;
  * the cache read/write path, where a stale-vs-fresh mistake is invisible;
  * input validation, the only thing standing between a malformed request
    and a 500.

Nothing here reaches AWS, GCP or NWS. Every boundary is replaced with a
double, so the suite runs offline and in CI with no credentials.
"""

import json
import time
from decimal import Decimal

import pytest
from botocore.exceptions import ClientError

import handler

# ---------------------------------------------------------------------------
# DynamoDB type conversion
# ---------------------------------------------------------------------------


class TestDynamoDBSafeConversion:
    """_to_dynamodb_safe / _from_dynamodb_safe.

    DynamoDB's boto3 resource layer raises "Float types are not supported.
    Use Decimal types instead." on any native float, and NWS parses
    temperature and pressure into exactly that. These two functions are the
    only thing preventing every cache write from failing.
    """

    def test_float_becomes_decimal(self):
        assert handler._to_dynamodb_safe(7.2) == Decimal("7.2")
        assert isinstance(handler._to_dynamodb_safe(7.2), Decimal)

    def test_float_conversion_goes_through_str_not_binary(self):
        """Decimal(0.1) is 0.1000000000000000055511151231257827, because it
        inherits the float's binary imprecision. Decimal("0.1") is exactly
        0.1. The implementation uses str(value) for this reason, and this test
        is what stops someone "simplifying" it to Decimal(value).
        """
        assert handler._to_dynamodb_safe(0.1) == Decimal("0.1")
        assert handler._to_dynamodb_safe(0.1) != Decimal(0.1)

    def test_ints_bools_strings_and_none_pass_through(self):
        for value in (42, True, "KDCA", None):
            assert handler._to_dynamodb_safe(value) is value

    def test_nested_dicts_and_lists_are_walked(self):
        source = {
            "conditions": {"temperature_c": 7.2, "station": "KDCA"},
            "readings": [1.5, {"pressure": 101320.0}, "text"],
        }
        result = handler._to_dynamodb_safe(source)
        assert result["conditions"]["temperature_c"] == Decimal("7.2")
        assert result["conditions"]["station"] == "KDCA"
        assert result["readings"][0] == Decimal("1.5")
        assert result["readings"][1]["pressure"] == Decimal("101320.0")
        assert result["readings"][2] == "text"

    def test_whole_decimals_come_back_as_int_not_float(self):
        """A cache hit must not turn checked_at into 1764974000.0 - it is a
        unix timestamp and belongs in JSON as an integer.
        """
        result = handler._from_dynamodb_safe(Decimal("1764974000"))
        assert result == 1764974000
        assert isinstance(result, int)

    def test_fractional_decimals_come_back_as_float(self):
        result = handler._from_dynamodb_safe(Decimal("7.2"))
        assert result == 7.2
        assert isinstance(result, float)

    def test_round_trip_preserves_the_payload(self):
        """The real invariant: what goes into the table is what comes back
        out. A cache hit and a cache miss must describe the same weather.
        """
        original = {
            "cache_key": "weather#39.00,-76.90",
            "conditions": {"temperature_c": 7.2, "relative_humidity_pct": 61.5},
            "checked_at": 1764974000,
        }
        assert handler._from_dynamodb_safe(handler._to_dynamodb_safe(original)) == original


# ---------------------------------------------------------------------------
# NWS
# ---------------------------------------------------------------------------


class TestGetCurrentConditions:
    def test_walks_the_full_four_step_chain(self, fake_nws):
        result = handler.get_current_conditions(39.0, -76.9)

        assert fake_nws == [
            "https://api.weather.gov/points/39.0,-76.9",
            "https://api.weather.gov/gridpoints/LWX/96,72/stations",
            "https://api.weather.gov/stations/KDCA/observations/latest",
            "https://api.weather.gov/gridpoints/LWX/96,72/forecast",
        ]
        assert result["station"] == "KDCA"
        assert result["temperature_c"] == 7.2
        assert result["barometric_pressure_pa"] == 101320
        assert result["text_description"] == "Partly Cloudy"
        assert result["forecast_short"] == "Partly Sunny"

    def test_uses_the_first_station_returned(self, fake_nws):
        """NWS orders observationStations by proximity, so the first entry is
        the nearest one. Picking any other would silently report weather from
        the wrong place.
        """
        assert handler.get_current_conditions(39.0, -76.9)["station"] == "KDCA"

    def test_falls_through_to_a_station_that_reports_a_temperature(self, monkeypatch, nws_pages):
        """The bug this exists to prevent: NWS orders stations by proximity,
        the nearest one reports a null temperature, and the page shows a dash
        for that city while working fine for others - apparently at random.

        Here the nearest station (KDCA) has no temperature and the second
        (KBWI) does, so the second must win.
        """
        nws_pages["https://api.weather.gov/stations/KDCA/observations/latest"] = {
            "properties": {"temperature": {"value": None}, "textDescription": "Fog"}
        }
        nws_pages["https://api.weather.gov/stations/KBWI/observations/latest"] = {
            "properties": {"temperature": {"value": 3.9}, "textDescription": "Clear"}
        }
        monkeypatch.setattr(handler, "_nws_get", lambda url, timeout=None: nws_pages[url])

        result = handler.get_current_conditions(39.0, -76.9)
        assert result["station"] == "KBWI"
        assert result["temperature_c"] == 3.9

    def test_a_dead_station_does_not_fail_the_request(self, monkeypatch, nws_pages):
        """A single station 500ing or timing out is not a failed lookup. The
        loop swallows UpstreamError per station and moves on; only running out
        of stations is fatal.
        """
        def _get(url, timeout=None):
            if "KDCA" in url:
                raise handler.UpstreamError("station exploded")
            return nws_pages[url]

        monkeypatch.setattr(handler, "_nws_get", _get)

        result = handler.get_current_conditions(39.0, -76.9)
        # KBWI reports no temperature, but it is still a usable observation.
        assert result["station"] == "KBWI"
        assert result["temperature_c"] is None
        assert result["text_description"] == "Mostly Cloudy"

    def test_every_station_failing_raises_upstream_error(self, monkeypatch, nws_pages):
        def _get(url, timeout=None):
            if "/observations/latest" in url:
                raise handler.UpstreamError("all stations down")
            return nws_pages[url]

        monkeypatch.setattr(handler, "_nws_get", _get)

        with pytest.raises(handler.UpstreamError, match="no usable observation"):
            handler.get_current_conditions(39.0, -76.9)

    def test_no_stations_raises_upstream_error(self, monkeypatch, nws_pages):
        nws_pages["https://api.weather.gov/gridpoints/LWX/96,72/stations"] = {"features": []}
        monkeypatch.setattr(handler, "_nws_get", lambda url, timeout=None: nws_pages[url])

        with pytest.raises(handler.UpstreamError, match="no observation stations"):
            handler.get_current_conditions(39.0, -76.9)

    def test_missing_observation_fields_become_none_not_keyerror(self, monkeypatch, nws_pages):
        """Real NWS stations routinely report a null for a sensor they don't
        have. That must produce None, not a 500.
        """
        nws_pages["https://api.weather.gov/stations/KDCA/observations/latest"] = {
            "properties": {"temperature": None, "textDescription": "Clear"}
        }
        monkeypatch.setattr(handler, "_nws_get", lambda url, timeout=None: nws_pages[url])

        result = handler.get_current_conditions(39.0, -76.9)
        assert result["temperature_c"] is None
        assert result["relative_humidity_pct"] is None
        assert result["text_description"] == "Clear"

    def test_empty_forecast_periods_degrade_gracefully(self, monkeypatch, nws_pages):
        nws_pages["https://api.weather.gov/gridpoints/LWX/96,72/forecast"] = {
            "properties": {"periods": []}
        }
        monkeypatch.setattr(handler, "_nws_get", lambda url, timeout=None: nws_pages[url])

        result = handler.get_current_conditions(39.0, -76.9)
        assert result["forecast_short"] is None
        assert result["station"] == "KDCA"


class TestNWSErrorTranslation:
    """_nws_get is the only place in the module that touches the network
    directly, and its whole job is translating urllib's exceptions into
    UpstreamError so lambda_handler can answer 502 instead of 500. Tested
    against a stubbed urlopen rather than left uncovered.
    """

    def test_http_error_becomes_upstream_error_carrying_the_status(self, monkeypatch):
        import urllib.error

        def _raise(*args, **kwargs):
            raise urllib.error.HTTPError("https://api.weather.gov/x", 503, "unavailable", {}, None)

        monkeypatch.setattr(handler.urllib.request, "urlopen", _raise)

        with pytest.raises(handler.UpstreamError, match="503"):
            handler._nws_get("https://api.weather.gov/x")

    def test_url_error_becomes_upstream_error_carrying_the_reason(self, monkeypatch):
        import urllib.error

        def _raise(*args, **kwargs):
            raise urllib.error.URLError("timed out")

        monkeypatch.setattr(handler.urllib.request, "urlopen", _raise)

        with pytest.raises(handler.UpstreamError, match="timed out"):
            handler._nws_get("https://api.weather.gov/x")

    def test_a_good_response_is_parsed_and_sends_the_required_user_agent(self, monkeypatch):
        """NWS asks for a descriptive User-Agent and rate-limits anonymous
        traffic more aggressively, so the header is a functional requirement
        rather than politeness.
        """
        seen = {}

        class _Resp:
            def __enter__(self):
                return self

            def __exit__(self, *args):
                return False

            @staticmethod
            def read():
                return b'{"properties": {"ok": true}}'

        def _urlopen(req, timeout=None):
            seen["headers"] = req.headers
            seen["timeout"] = timeout
            return _Resp()

        monkeypatch.setattr(handler.urllib.request, "urlopen", _urlopen)

        assert handler._nws_get("https://api.weather.gov/x") == {"properties": {"ok": True}}
        assert "weather-ai-app" in seen["headers"]["User-agent"]
        assert seen["headers"]["Accept"] == "application/geo+json"
        assert seen["timeout"] == 5, "an unbounded NWS call would hang the Lambda to its timeout"


# ---------------------------------------------------------------------------
# The failover - the headline feature
# ---------------------------------------------------------------------------


def _bedrock_response(text):
    class _Body:
        @staticmethod
        def read():
            return json.dumps({"content": [{"text": text}]}).encode()

    return {"body": _Body()}


def _client_error(code="ThrottlingException"):
    return ClientError({"Error": {"Code": code, "Message": "simulated"}}, "InvokeModel")


class TestGetAIInsight:
    def test_bedrock_succeeds_and_vertex_is_never_called(self, monkeypatch):
        called = []

        monkeypatch.setattr(
            handler.bedrock,
            "invoke_model",
            lambda **kw: _bedrock_response("  Cool and clear today.  "),
        )
        monkeypatch.setattr(
            handler, "_invoke_vertex", lambda prompt: called.append(prompt) or "unused"
        )

        text, provider = handler.get_ai_insight({"temperature_c": 7.2}, "Silver Spring")

        assert text == "Cool and clear today."
        assert provider == "bedrock"
        assert called == [], "Vertex must not be touched while Bedrock is healthy"

    def test_bedrock_failure_fails_over_to_vertex(self, monkeypatch):
        """The project's headline behaviour. Without this test the failover is
        only ever exercised by a real Bedrock outage.
        """

        def _boom(**kwargs):
            raise _client_error()

        monkeypatch.setattr(handler.bedrock, "invoke_model", _boom)
        monkeypatch.setattr(handler, "_invoke_vertex", lambda prompt: "Gemini says: bring a coat.")  # noqa: E501

        text, provider = handler.get_ai_insight({"temperature_c": 7.2}, "Silver Spring")
        assert text == "Gemini says: bring a coat."
        assert provider == "vertex", (
            "the provider has to come back in the response, not just the log - "
            "the weather page shows a badge saying which cloud answered"
        )

    def test_failover_logs_the_marker_line_that_proves_it_happened(self, monkeypatch, capsys):
        """`ai_insight served by: vertex (bedrock failover)` is the exact
        CloudWatch line used to verify the WIF migration in production on
        Nov 18, 2026. It is load-bearing evidence, so it is asserted.
        """

        def _boom(**kwargs):
            raise _client_error()

        monkeypatch.setattr(handler.bedrock, "invoke_model", _boom)
        monkeypatch.setattr(handler, "_invoke_vertex", lambda prompt: "ok")

        handler.get_ai_insight({}, "Silver Spring")

        assert "ai_insight served by: vertex (bedrock failover)" in capsys.readouterr().out

    def test_both_providers_failing_raises_with_both_reasons(self, monkeypatch):
        def _boom(**kwargs):
            raise _client_error("ServiceUnavailable")

        def _vertex_boom(prompt):
            raise handler.UpstreamError("vertex exploded")

        monkeypatch.setattr(handler.bedrock, "invoke_model", _boom)
        monkeypatch.setattr(handler, "_invoke_vertex", _vertex_boom)

        with pytest.raises(handler.UpstreamError) as exc:
            handler.get_ai_insight({}, "Silver Spring")

        message = str(exc.value)
        assert "Bedrock invoke failed" in message
        assert "vertex exploded" in message

    def test_the_prompt_carries_the_city_and_the_conditions(self, monkeypatch):
        """If the prompt loses the conditions, the model invents weather. That
        failure reads as a model problem and is actually a plumbing problem.
        """
        seen = {}

        def _capture(**kwargs):
            seen.update(json.loads(kwargs["body"]))
            return _bedrock_response("fine")

        monkeypatch.setattr(handler.bedrock, "invoke_model", _capture)
        handler.get_ai_insight({"temperature_c": 7.2}, "Silver Spring")

        prompt = seen["messages"][0]["content"]
        assert "Silver Spring" in prompt
        assert "7.2" in prompt
        assert seen["anthropic_version"] == "bedrock-2023-05-31"


class TestVertexConfiguration:
    def test_missing_wif_config_names_every_absent_variable(self, monkeypatch):
        """A half-configured failover should say which variables are missing,
        not fail with an opaque auth error at the token exchange.
        """
        monkeypatch.setattr(handler, "_gcp_credentials", None)
        monkeypatch.setattr(handler, "GCP_PROJECT_NUMBER", None)
        monkeypatch.setattr(handler, "GCP_WIF_POOL_ID", None)
        monkeypatch.setattr(handler, "GCP_WIF_PROVIDER_ID", "aws-lambda")

        with pytest.raises(handler.UpstreamError) as exc:
            handler._get_gcp_access_token()

        message = str(exc.value)
        assert "GCP_PROJECT_NUMBER" in message
        assert "GCP_WIF_POOL_ID" in message
        assert "GCP_WIF_PROVIDER_ID" not in message

    def test_invoke_vertex_wraps_any_failure_as_upstream_error(self, monkeypatch):
        """_invoke_vertex catches bare Exception on purpose, so an unexpected
        response shape surfaces as "both providers failed" rather than a
        traceback. That breadth is deliberate and worth pinning.
        """
        monkeypatch.setattr(
            handler, "_get_gcp_access_token", lambda: (_ for _ in ()).throw(RuntimeError("nope"))
        )

        with pytest.raises(handler.UpstreamError, match="Vertex AI invoke failed"):
            handler._invoke_vertex("prompt")


# ---------------------------------------------------------------------------
# Response shaping
# ---------------------------------------------------------------------------


class TestResponseShaping:
    def test_response_is_api_gateway_proxy_shaped(self):
        result = handler._response(200, {"ok": True})
        assert result["statusCode"] == 200
        assert result["headers"]["Content-Type"] == "application/json"
        assert json.loads(result["body"]) == {"ok": True}

    def test_response_carries_the_cors_origin(self):
        """Without this header the browser discards a perfectly good 200 before
        any JavaScript sees it, and /weather.html shows a network error that
        looks nothing like a CORS problem. curl never exercises this, which is
        exactly why it needs a test.
        """
        headers = handler._response(200, {"ok": True})["headers"]
        assert headers["Access-Control-Allow-Origin"] == handler.ALLOWED_ORIGIN

    def test_response_is_not_browser_cached(self):
        """A browser cache would hide from_cache and make the DynamoDB caching
        behaviour impossible to demonstrate on the page.
        """
        assert handler._response(200, {"ok": True})["headers"]["Cache-Control"] == "no-store"

    def test_response_body_is_a_json_string_not_a_dict(self):
        """API Gateway's proxy integration requires a serialized string. A
        dict here returns a 502 from the gateway, not from this code.
        """
        assert isinstance(handler._response(200, {"ok": True})["body"], str)

    def test_decimal_in_payload_does_not_crash_serialization(self):
        """default=str is the safety net for any Decimal that escapes the
        _from_dynamodb_safe conversion.
        """
        body = handler._response(200, {"temp": Decimal("7.2")})["body"]
        assert json.loads(body)["temp"] == "7.2"

    def test_to_body_selects_the_public_fields_and_flags_the_cache(self):
        item = {
            "cache_key": "weather#39.00,-76.90",
            "city": "Silver Spring",
            "conditions": {"temperature_c": 7.2},
            "ai_insight": "Cool and clear.",
            "checked_at": 1764974000,
            "expires_at": 1764974600,
        }


        fresh = handler._to_body(item, from_cache=False)
        assert fresh["from_cache"] is False
        assert fresh["city"] == "Silver Spring"
        # Cache entries written before Dec 6, 2026 have no ai_provider field.
        # A KeyError here would turn every cache hit from the preceding ten
        # minutes into a 500, so the fallback is load-bearing.
        assert fresh["ai_provider"] == "unknown"

        # Internal bookkeeping stays internal.
        assert "cache_key" not in fresh
        assert "expires_at" not in fresh

        assert handler._to_body(item, from_cache=True)["from_cache"] is True


# ---------------------------------------------------------------------------
# lambda_handler
# ---------------------------------------------------------------------------


class _FakeTable:
    def __init__(self, item=None):
        self._item = item
        self.put_items = []

    def get_item(self, Key):
        return {"Item": self._item} if self._item else {}

    def put_item(self, Item):
        self.put_items.append(Item)


class TestLambdaHandler:
    @pytest.mark.parametrize(
        "event",
        [
            pytest.param({}, id="no-query-string"),
            pytest.param({"queryStringParameters": None}, id="null-query-string"),
            pytest.param({"queryStringParameters": {}}, id="empty"),
            pytest.param({"queryStringParameters": {"lat": "39.0"}}, id="lon-missing"),
            pytest.param({"queryStringParameters": {"lat": "abc", "lon": "-76.9"}}, id="lat-not-a-number"),
            pytest.param(None, id="null-event"),
        ],
    )
    def test_bad_input_is_a_400_not_a_500(self, event):
        result = handler.lambda_handler(event, None)
        assert result["statusCode"] == 400
        assert "lat and lon" in json.loads(result["body"])["error"]

    def test_fresh_cache_entry_is_served_without_calling_nws_or_bedrock(self, monkeypatch):
        now = int(time.time())
        cached = handler._to_dynamodb_safe(
            {
                "cache_key": "weather#39.00,-76.90",
                "city": "Silver Spring",
                "conditions": {"temperature_c": 7.2},
                "ai_insight": "From the cache.",
                "checked_at": now - 60,
                "expires_at": now + 540,
            }
        )
        monkeypatch.setattr(handler, "table", _FakeTable(cached))

        def _must_not_run(*a, **k):
            raise AssertionError("a cache hit must not reach NWS or Bedrock")

        monkeypatch.setattr(handler, "get_current_conditions", _must_not_run)
        monkeypatch.setattr(handler, "get_ai_insight", _must_not_run)

        result = handler.lambda_handler(
            {"queryStringParameters": {"lat": "39.0", "lon": "-76.9", "city": "Silver Spring"}},
            None,
        )
        body = json.loads(result["body"])

        assert result["statusCode"] == 200
        assert body["from_cache"] is True
        assert body["ai_insight"] == "From the cache."
        # Decimal must not leak into the response as a quoted string.
        assert body["conditions"]["temperature_c"] == 7.2
        assert body["checked_at"] == now - 60

    def test_expired_cache_entry_is_refetched(self, monkeypatch, fake_nws):
        now = int(time.time())
        stale = handler._to_dynamodb_safe(
            {
                "cache_key": "weather#39.00,-76.90",
                "city": "Silver Spring",
                "conditions": {"temperature_c": 1.0},
                "ai_insight": "Stale.",
                "checked_at": now - 7200,
                "expires_at": now - 3600,
            }
        )
        fake_table = _FakeTable(stale)
        monkeypatch.setattr(handler, "table", fake_table)
        monkeypatch.setattr(handler, "get_ai_insight", lambda c, city: ("Fresh insight.", "bedrock"))

        result = handler.lambda_handler(
            {"queryStringParameters": {"lat": "39.0", "lon": "-76.9"}}, None
        )
        body = json.loads(result["body"])

        assert body["from_cache"] is False
        assert body["ai_insight"] == "Fresh insight."
        assert len(fake_table.put_items) == 1

    def test_cache_miss_writes_decimals_and_a_future_expiry(self, monkeypatch, fake_nws):
        fake_table = _FakeTable()
        monkeypatch.setattr(handler, "table", fake_table)
        monkeypatch.setattr(handler, "get_ai_insight", lambda c, city: ("Fresh insight.", "bedrock"))

        before = int(time.time())
        handler.lambda_handler({"queryStringParameters": {"lat": "39.0", "lon": "-76.9"}}, None)

        written = fake_table.put_items[0]
        assert isinstance(written["conditions"]["temperature_c"], Decimal)
        assert written["expires_at"] >= before + handler.CACHE_TTL_SECONDS
        assert written["cache_key"] == "weather#39.00,-76.90"

    def test_cache_key_rounds_to_two_decimals_so_nearby_points_share_an_entry(
        self, monkeypatch, nws_pages
    ):
        """weather#39.00,-76.90 for anything that rounds there. Without this
        every pixel of a map drag is a separate cache entry and a separate
        Bedrock call.
        """
        fake_table = _FakeTable()
        monkeypatch.setattr(handler, "table", fake_table)
        monkeypatch.setattr(handler, "get_ai_insight", lambda c, city: ("x", "bedrock"))

        # The points URL carries the unrounded coordinates, so serve the same
        # grid point for whatever /points/ lookup the handler builds.
        points = nws_pages["https://api.weather.gov/points/39.0,-76.9"]
        monkeypatch.setattr(
            handler,
            "_nws_get",
            lambda url, timeout=None: points if "/points/" in url else nws_pages[url],
        )

        handler.lambda_handler({"queryStringParameters": {"lat": "39.001", "lon": "-76.9004"}}, None)
        assert fake_table.put_items[0]["cache_key"] == "weather#39.00,-76.90"

    def test_city_label_defaults_to_the_coordinates(self, monkeypatch, fake_nws):
        seen = {}
        monkeypatch.setattr(handler, "table", _FakeTable())
        monkeypatch.setattr(
            handler,
            "get_ai_insight",
            lambda c, city: (seen.setdefault("city", city) or "x", "bedrock"),
        )

        handler.lambda_handler({"queryStringParameters": {"lat": "39.0", "lon": "-76.9"}}, None)
        assert seen["city"] == "39.0,-76.9"

    def test_upstream_failure_is_a_502_and_nothing_is_cached(self, monkeypatch):
        fake_table = _FakeTable()
        monkeypatch.setattr(handler, "table", fake_table)
        monkeypatch.setattr(
            handler,
            "get_current_conditions",
            lambda lat, lon: (_ for _ in ()).throw(handler.UpstreamError("NWS down")),
        )

        result = handler.lambda_handler(
            {"queryStringParameters": {"lat": "39.0", "lon": "-76.9"}}, None
        )

        assert result["statusCode"] == 502
        assert "NWS down" in json.loads(result["body"])["error"]
        assert fake_table.put_items == [], "a failed lookup must not poison the cache"
