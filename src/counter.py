"""Cloud Resume Challenge, Step 3 — the visitor counter.

Its own function and its own table rather than another route on the weather
handler. Two reasons, both worth being able to say out loud:

1. Least privilege per function. The weather handler has no business holding
   write access to a counter, and this way it doesn't.
2. Blast radius. A counter that falls over should not be able to take the
   weather API down with it. They share an API Gateway and nothing else.

No vendored dependencies — boto3 ships in the Lambda runtime — so this packages
as a single file rather than going through the build step src/handler.py needs.
"""

import json
import os

import boto3
from botocore.exceptions import ClientError

TABLE_NAME = os.environ["VISITS_TABLE_NAME"]
COUNTER_ID = os.environ.get("VISITS_COUNTER_ID", "resume")
ALLOWED_ORIGIN = os.environ.get("VISITS_ALLOWED_ORIGIN", "*")

# Module scope: a warm container reuses the client instead of rebuilding it.
_table = boto3.resource("dynamodb").Table(TABLE_NAME)


def _response(status, body):
    return {
        "statusCode": status,
        "headers": {
            "Content-Type": "application/json",
            # The site is served from a different host than the API, so the
            # browser needs this explicitly. Scoped to one origin rather than
            # "*" wherever the environment variable is set.
            "Access-Control-Allow-Origin": ALLOWED_ORIGIN,
            "Cache-Control": "no-store",
        },
        "body": json.dumps(body),
    }


def lambda_handler(event, context):
    """Increment the counter atomically and return the new value.

    The ADD-style update expression is what makes this correct under
    concurrency: DynamoDB does the arithmetic server-side, so two simultaneous
    visits can't both read 41 and both write 42. A read-then-write in Python
    would lose one of them.
    """
    try:
        result = _table.update_item(
            Key={"counter_id": COUNTER_ID},
            UpdateExpression="SET visits = if_not_exists(visits, :zero) + :one",
            ExpressionAttributeValues={":zero": 0, ":one": 1},
            ReturnValues="UPDATED_NEW",
        )
    except ClientError as exc:
        # Log the real reason and tell the caller nothing useful about it.
        print("visits: update_item failed ({})".format(exc))
        return _response(503, {"error": "counter unavailable"})

    # DynamoDB hands numbers back as Decimal, and json.dumps refuses it. int()
    # keeps the response a real JSON number instead of a quoted string — the
    # same gotcha the weather cache hit from the other direction, where floats
    # going in had to become Decimal first.
    visits = int(result["Attributes"]["visits"])
    print("visits served: {}".format(visits))

    return _response(200, {"visits": visits})
