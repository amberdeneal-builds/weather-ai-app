"""Shared fixtures for the Weather AI test suite.

Both modules under test do real work at import time: they read required
environment variables and construct boto3 clients at module scope. That is the
right choice for a Lambda - a warm container reuses the clients instead of
rebuilding them per invocation - but it means the environment has to be in
place before the import, not before the test.

So this file sets the variables at collection time, before pytest imports
anything. Nothing here talks to AWS: constructing a boto3 resource or client
is purely local, and every test that would otherwise make a call replaces the
client with a double.
"""

import os
import sys
from pathlib import Path

import pytest

SRC = Path(__file__).resolve().parent.parent / "src"
sys.path.insert(0, str(SRC))

# Must be set before `import handler` / `import counter`. A region is required
# because boto3 refuses to build a client without one, even offline.
os.environ.setdefault("AWS_DEFAULT_REGION", "us-east-1")
os.environ.setdefault("AWS_ACCESS_KEY_ID", "testing")
os.environ.setdefault("AWS_SECRET_ACCESS_KEY", "testing")
os.environ.setdefault("AWS_SESSION_TOKEN", "testing")

os.environ.setdefault("TABLE_NAME", "weather-ai-cache-test")
os.environ.setdefault("BEDROCK_MODEL_ID", "us.anthropic.claude-haiku-4-5-20251001-v1:0")
os.environ.setdefault("CACHE_TTL_SECONDS", "600")

os.environ.setdefault("VISITS_TABLE_NAME", "weather-ai-dev-resume-visits-test")
os.environ.setdefault("VISITS_COUNTER_ID", "resume")
os.environ.setdefault("VISITS_ALLOWED_ORIGIN", "https://amberdeneal.dev")


@pytest.fixture
def nws_pages():
    """The four NWS responses get_current_conditions walks through, in order.

    NWS is a multi-step API - lat/lon to grid point, grid point to station
    list, station to latest observation, plus a separate forecast fetch - so a
    useful double has to model the whole chain rather than one call.
    """
    return {
        "https://api.weather.gov/points/39.0,-76.9": {
            "properties": {
                "observationStations": "https://api.weather.gov/gridpoints/LWX/96,72/stations",
                "forecast": "https://api.weather.gov/gridpoints/LWX/96,72/forecast",
            }
        },
        "https://api.weather.gov/gridpoints/LWX/96,72/stations": {
            "features": [
                {"properties": {"stationIdentifier": "KDCA"}},
                {"properties": {"stationIdentifier": "KBWI"}},
            ]
        },
        # KBWI is the second station in the list above, and reports no
        # temperature - which is what makes the multi-station fallback
        # testable.
        "https://api.weather.gov/stations/KBWI/observations/latest": {
            "properties": {
                "temperature": {"value": None},
                "textDescription": "Mostly Cloudy",
            }
        },
        "https://api.weather.gov/stations/KDCA/observations/latest": {
            "properties": {
                "temperature": {"value": 7.2},
                "relativeHumidity": {"value": 61.5},
                "windSpeed": {"value": 14.8},
                "barometricPressure": {"value": 101320},
                "textDescription": "Partly Cloudy",
            }
        },
        "https://api.weather.gov/gridpoints/LWX/96,72/forecast": {
            "properties": {
                "periods": [
                    {
                        "shortForecast": "Partly Sunny",
                        "detailedForecast": "Partly sunny with a high near 48.",
                    }
                ]
            }
        },
    }


@pytest.fixture
def fake_nws(monkeypatch, nws_pages):
    """Replace handler._nws_get with a lookup against nws_pages.

    Patching the single network seam rather than urllib keeps the test honest
    about which URLs the code actually builds - an unexpected URL raises
    instead of silently returning a default.
    """
    import handler

    calls = []

    def _get(url, timeout=None):
        calls.append(url)
        if url not in nws_pages:
            raise AssertionError(f"unexpected NWS URL: {url}")
        return nws_pages[url]

    monkeypatch.setattr(handler, "_nws_get", _get)
    return calls
