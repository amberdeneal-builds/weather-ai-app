"""Tests for src/counter.py - the Cloud Resume Challenge visitor counter.

Small module, but two of its three behaviours are easy to break silently:
the atomic update expression (a read-then-write would lose concurrent
visits) and the CORS header (wrong origin means the browser drops the
response and the count simply never appears, on a page that otherwise looks
perfect).
"""

import json

import pytest
from botocore.exceptions import ClientError

import counter


class _FakeTable:
    """Records the update_item call so the expression itself can be asserted."""

    def __init__(self, new_value=42, error=None):
        self._new_value = new_value
        self._error = error
        self.calls = []

    def update_item(self, **kwargs):
        self.calls.append(kwargs)
        if self._error:
            raise self._error
        from decimal import Decimal

        return {"Attributes": {"visits": Decimal(self._new_value)}}


@pytest.fixture
def fake_table(monkeypatch):
    table = _FakeTable()
    monkeypatch.setattr(counter, "_table", table)
    return table


class TestAtomicIncrement:
    def test_returns_the_new_count_as_a_json_number(self, fake_table):
        result = counter.lambda_handler({}, None)

        assert result["statusCode"] == 200
        body = json.loads(result["body"])
        assert body == {"visits": 42}
        assert isinstance(body["visits"], int), "Decimal would serialize as a quoted string"

    def test_the_update_expression_does_the_arithmetic_server_side(self, fake_table):
        """This is the correctness property of the whole module. DynamoDB adds
        server-side, so two simultaneous visits cannot both read 41 and both
        write 42. A read-then-write in Python would lose one.

        if_not_exists seeds the very first visit, so the item does not have to
        be created by hand before the counter works.
        """
        counter.lambda_handler({}, None)
        call = fake_table.calls[0]

        assert call["UpdateExpression"] == "SET visits = if_not_exists(visits, :zero) + :one"
        assert call["ExpressionAttributeValues"] == {":zero": 0, ":one": 1}
        assert call["ReturnValues"] == "UPDATED_NEW"

    def test_writes_to_the_configured_counter_id(self, fake_table):
        counter.lambda_handler({}, None)
        assert fake_table.calls[0]["Key"] == {"counter_id": counter.COUNTER_ID}


class TestCors:
    def test_the_allowed_origin_is_echoed_on_success(self, fake_table):
        """The site and the API are on different hosts, so without this header
        the browser discards a perfectly good 200 and the page shows no count.
        """
        headers = counter.lambda_handler({}, None)["headers"]
        assert headers["Access-Control-Allow-Origin"] == counter.ALLOWED_ORIGIN
        assert headers["Access-Control-Allow-Origin"] == "https://amberdeneal.dev"

    def test_the_header_is_present_on_failure_too(self, monkeypatch):
        """An error response the browser cannot read is an error nobody can
        debug from the console.
        """
        monkeypatch.setattr(
            counter,
            "_table",
            _FakeTable(error=ClientError({"Error": {"Code": "ThrottlingException"}}, "UpdateItem")),
        )
        headers = counter.lambda_handler({}, None)["headers"]
        assert headers["Access-Control-Allow-Origin"] == counter.ALLOWED_ORIGIN

    def test_responses_are_not_cached(self, fake_table):
        """A cached counter response is a counter that stops counting."""
        assert counter.lambda_handler({}, None)["headers"]["Cache-Control"] == "no-store"


class TestFailureHandling:
    def test_dynamodb_failure_is_a_503_with_no_internal_detail(self, monkeypatch):
        """The real reason goes to CloudWatch; the caller gets a generic
        message. Leaking a table name or an ARN to a public endpoint is free
        reconnaissance.
        """
        error = ClientError(
            {"Error": {"Code": "ResourceNotFoundException", "Message": "weather-ai-dev-resume-visits"}},
            "UpdateItem",
        )
        monkeypatch.setattr(counter, "_table", _FakeTable(error=error))

        result = counter.lambda_handler({}, None)
        body = json.loads(result["body"])

        assert result["statusCode"] == 503
        assert body == {"error": "counter unavailable"}
        assert "weather-ai-dev-resume-visits" not in result["body"]

    def test_the_real_reason_is_logged(self, monkeypatch, capsys):
        monkeypatch.setattr(
            counter,
            "_table",
            _FakeTable(error=ClientError({"Error": {"Code": "ThrottlingException"}}, "UpdateItem")),
        )

        counter.lambda_handler({}, None)
        assert "update_item failed" in capsys.readouterr().out

    def test_the_served_count_is_logged(self, fake_table, capsys):
        counter.lambda_handler({}, None)
        assert "visits served: 42" in capsys.readouterr().out
