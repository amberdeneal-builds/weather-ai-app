# Observability. Added Dec 5, 2026, and the honest reason it was missing until
# then is that nothing had broken yet.
#
# Until this file existed, Weather AI could fail silently in every way that
# matters. The Lambda could throw on every request, Bedrock AND Vertex could
# both be down, API Gateway could return 502 to every caller, and the only way
# to find out was to visit the site. pacer-ai-core had a CloudWatch error alarm
# from the day it shipped; this project did not, which is the gap this closes.
#
# The design principle: alarm on what a human would act on, and nothing else.
# An alarm nobody responds to trains you to ignore the ones that matter - the
# same reasoning as the budget alert that has to email a real address, and the
# DLQ that was deliberately filled once to prove it worked.

# ---------------------------------------------------------------------------
# Where alerts go
# ---------------------------------------------------------------------------

resource "aws_sns_topic" "alerts" {
  name = "${local.name_prefix}-alerts"

  tags = {
    Name = "${local.name_prefix}-alerts"
  }
}

# Email requires a confirmation click before anything is delivered. Terraform
# cannot do that for you, and the subscription sits in "PendingConfirmation"
# until you do - at which point every alarm below is silently useless. Check
# for the confirmation mail after the first apply.
resource "aws_sns_topic_subscription" "alerts_email" {
  topic_arn = aws_sns_topic.alerts.arn
  protocol  = "email"
  endpoint  = var.budget_alert_email
}

# ---------------------------------------------------------------------------
# Turning log lines into metrics
# ---------------------------------------------------------------------------

# How often Bedrock is failing over to Vertex AI. Not an alarm on its own - a
# single failover is the system working exactly as designed, which is the whole
# point of building it. But the RATE is a real signal: if this climbs from
# "occasionally" to "constantly", Bedrock is degraded and the cross-cloud
# fallback is quietly carrying production traffic. Without this filter that
# fact lives only in log lines nobody reads.
resource "aws_cloudwatch_log_metric_filter" "bedrock_failover" {
  name           = "${local.name_prefix}-bedrock-failover"
  log_group_name = aws_cloudwatch_log_group.lambda.name
  pattern        = "\"ai_insight served by: vertex (bedrock failover)\""

  metric_transformation {
    name      = "BedrockFailoverCount"
    namespace = "WeatherAI"
    value     = "1"
    # Without default_value the metric has gaps instead of zeros, and an alarm
    # on a gappy metric sits in INSUFFICIENT_DATA rather than OK.
    default_value = 0
  }
}

# Both clouds failed. This is the one that should wake someone: the entire AI
# layer is down, every request is returning 502, and the failover that exists
# precisely for this did not help.
resource "aws_cloudwatch_log_metric_filter" "all_providers_failed" {
  name           = "${local.name_prefix}-all-providers-failed"
  log_group_name = aws_cloudwatch_log_group.lambda.name
  pattern        = "\"ai_insight: ALL PROVIDERS FAILED\""

  metric_transformation {
    name          = "AllProvidersFailedCount"
    namespace     = "WeatherAI"
    value         = "1"
    default_value = 0
  }
}

# ---------------------------------------------------------------------------
# Alarms
# ---------------------------------------------------------------------------

# The headline alarm. One occurrence in five minutes is enough: at this traffic
# level a total AI outage will not produce a comfortable statistical sample, and
# waiting for one means waiting through the outage.
resource "aws_cloudwatch_metric_alarm" "all_providers_failed" {
  alarm_name        = "${local.name_prefix}-all-providers-failed"
  alarm_description = "Bedrock AND Vertex AI both failed - the cross-cloud failover did not save the request. Every /weather call is returning 502."

  namespace           = "WeatherAI"
  metric_name         = "AllProvidersFailedCount"
  statistic           = "Sum"
  period              = 300
  evaluation_periods  = 1
  threshold           = 0
  comparison_operator = "GreaterThanThreshold"
  treat_missing_data  = "notBreaching"

  alarm_actions = [aws_sns_topic.alerts.arn]
  ok_actions    = [aws_sns_topic.alerts.arn]
}

# Bedrock leaning on the failover repeatedly. Threshold of 5 in fifteen minutes
# rather than 1, because a single failover is success, not failure.
resource "aws_cloudwatch_metric_alarm" "sustained_failover" {
  alarm_name        = "${local.name_prefix}-sustained-bedrock-failover"
  alarm_description = "Bedrock has failed over to Vertex AI repeatedly. The app is still serving, but the primary provider is degraded and the cross-cloud path is carrying production."

  namespace           = "WeatherAI"
  metric_name         = "BedrockFailoverCount"
  statistic           = "Sum"
  period              = 900
  evaluation_periods  = 1
  threshold           = 5
  comparison_operator = "GreaterThanThreshold"
  treat_missing_data  = "notBreaching"

  alarm_actions = [aws_sns_topic.alerts.arn]
}

resource "aws_cloudwatch_metric_alarm" "lambda_errors" {
  alarm_name        = "${local.name_prefix}-api-lambda-errors"
  alarm_description = "The weather handler is throwing. Unhandled exceptions, import failures, or a bad deploy."

  namespace   = "AWS/Lambda"
  metric_name = "Errors"
  dimensions  = { FunctionName = aws_lambda_function.api.function_name }

  statistic           = "Sum"
  period              = 300
  evaluation_periods  = 1
  threshold           = 0
  comparison_operator = "GreaterThanThreshold"
  treat_missing_data  = "notBreaching"

  alarm_actions = [aws_sns_topic.alerts.arn]
  ok_actions    = [aws_sns_topic.alerts.arn]
}

# The function's timeout is short and NWS plus Bedrock are both network calls.
# Catching a creep toward the ceiling before it becomes a timeout is cheaper
# than reading timeout errors afterwards.
resource "aws_cloudwatch_metric_alarm" "lambda_duration" {
  alarm_name        = "${local.name_prefix}-api-lambda-duration"
  alarm_description = "The weather handler is running close to its timeout. Usually NWS or Bedrock being slow rather than the code."

  namespace   = "AWS/Lambda"
  metric_name = "Duration"
  dimensions  = { FunctionName = aws_lambda_function.api.function_name }

  extended_statistic  = "p95"
  period              = 300
  evaluation_periods  = 2
  threshold           = 8000
  comparison_operator = "GreaterThanThreshold"
  treat_missing_data  = "notBreaching"

  alarm_actions = [aws_sns_topic.alerts.arn]
}

resource "aws_cloudwatch_metric_alarm" "lambda_throttles" {
  alarm_name        = "${local.name_prefix}-api-lambda-throttles"
  alarm_description = "Lambda is throttling the weather handler - concurrency limit reached. At this traffic level that means a runaway loop or an attack, not organic growth."

  namespace   = "AWS/Lambda"
  metric_name = "Throttles"
  dimensions  = { FunctionName = aws_lambda_function.api.function_name }

  statistic           = "Sum"
  period              = 300
  evaluation_periods  = 1
  threshold           = 0
  comparison_operator = "GreaterThanThreshold"
  treat_missing_data  = "notBreaching"

  alarm_actions = [aws_sns_topic.alerts.arn]
}

# The resume counter gets its own alarm rather than sharing the weather one.
# Same reasoning as giving it its own Lambda and table: a counter outage and an
# API outage are different incidents with different urgency, and one should
# never be mistaken for the other.
resource "aws_cloudwatch_metric_alarm" "counter_errors" {
  alarm_name        = "${local.name_prefix}-resume-counter-errors"
  alarm_description = "The resume visitor counter is failing. Low urgency - the page renders fine without it by design - but it should not stay broken."

  namespace   = "AWS/Lambda"
  metric_name = "Errors"
  dimensions  = { FunctionName = aws_lambda_function.counter.function_name }

  statistic           = "Sum"
  period              = 900
  evaluation_periods  = 1
  threshold           = 2
  comparison_operator = "GreaterThanThreshold"
  treat_missing_data  = "notBreaching"

  alarm_actions = [aws_sns_topic.alerts.arn]
}

resource "aws_cloudwatch_metric_alarm" "api_5xx" {
  alarm_name        = "${local.name_prefix}-api-5xx"
  alarm_description = "API Gateway is returning 5xx. Catches failures that never reach the Lambda's own error metric - integration problems, permission errors, timeouts at the gateway."

  namespace   = "AWS/ApiGateway"
  metric_name = "5xx"
  dimensions  = { ApiId = aws_apigatewayv2_api.this.id }

  statistic           = "Sum"
  period              = 300
  evaluation_periods  = 1
  threshold           = 0
  comparison_operator = "GreaterThanThreshold"
  treat_missing_data  = "notBreaching"

  alarm_actions = [aws_sns_topic.alerts.arn]
}

# ---------------------------------------------------------------------------
# Dashboard
# ---------------------------------------------------------------------------

# One screen, answering one question: is it working, and if not, where. The
# cross-cloud panel is first because it is the thing this project exists to
# demonstrate, and the only panel that would be missing from a generic
# serverless dashboard.
resource "aws_cloudwatch_dashboard" "weather_ai" {
  dashboard_name = "${local.name_prefix}-overview"

  dashboard_body = jsonencode({
    widgets = [
      {
        type   = "text"
        x      = 0
        y      = 0
        width  = 24
        height = 2
        properties = {
          markdown = join("\n", [
            "# Weather AI - ${local.name_prefix}",
            "Cross-cloud AI inference: Bedrock primary, Vertex AI failover via Workload Identity Federation (no stored key).",
            "Site: https://${var.resume_site_domain} | API: https://${var.api_custom_domain_name}/weather?lat=39.0&lon=-76.9"
          ])
        }
      },
      {
        type   = "metric"
        x      = 0
        y      = 2
        width  = 12
        height = 6
        properties = {
          title  = "Cross-cloud AI: failovers and total outages"
          region = var.aws_region
          view   = "timeSeries"
          metrics = [
            ["WeatherAI", "BedrockFailoverCount", { label = "Bedrock -> Vertex failover", stat = "Sum", color = "#ff7f0e" }],
            ["WeatherAI", "AllProvidersFailedCount", { label = "Both providers failed", stat = "Sum", color = "#d62728" }]
          ]
          period = 300
          yAxis  = { left = { min = 0 } }
        }
      },
      {
        type   = "metric"
        x      = 12
        y      = 2
        width  = 12
        height = 6
        properties = {
          title  = "Weather API: invocations and errors"
          region = var.aws_region
          view   = "timeSeries"
          metrics = [
            ["AWS/Lambda", "Invocations", "FunctionName", aws_lambda_function.api.function_name, { stat = "Sum", label = "Invocations" }],
            ["AWS/Lambda", "Errors", "FunctionName", aws_lambda_function.api.function_name, { stat = "Sum", label = "Errors", color = "#d62728" }],
            ["AWS/Lambda", "Throttles", "FunctionName", aws_lambda_function.api.function_name, { stat = "Sum", label = "Throttles", color = "#ff7f0e" }]
          ]
          period = 300
          yAxis  = { left = { min = 0 } }
        }
      },
      {
        type   = "metric"
        x      = 0
        y      = 8
        width  = 12
        height = 6
        properties = {
          title  = "Weather API latency (p50 / p95 / max)"
          region = var.aws_region
          view   = "timeSeries"
          metrics = [
            ["AWS/Lambda", "Duration", "FunctionName", aws_lambda_function.api.function_name, { stat = "p50", label = "p50" }],
            ["AWS/Lambda", "Duration", "FunctionName", aws_lambda_function.api.function_name, { stat = "p95", label = "p95" }],
            ["AWS/Lambda", "Duration", "FunctionName", aws_lambda_function.api.function_name, { stat = "Maximum", label = "max", color = "#d62728" }]
          ]
          period = 300
          annotations = {
            horizontal = [{ label = "duration alarm at 8s", value = 8000, color = "#d62728" }]
          }
        }
      },
      {
        type   = "metric"
        x      = 12
        y      = 8
        width  = 12
        height = 6
        properties = {
          title  = "API Gateway status codes"
          region = var.aws_region
          view   = "timeSeries"
          metrics = [
            ["AWS/ApiGateway", "Count", "ApiId", aws_apigatewayv2_api.this.id, { stat = "Sum", label = "requests" }],
            ["AWS/ApiGateway", "4xx", "ApiId", aws_apigatewayv2_api.this.id, { stat = "Sum", label = "4xx", color = "#ff7f0e" }],
            ["AWS/ApiGateway", "5xx", "ApiId", aws_apigatewayv2_api.this.id, { stat = "Sum", label = "5xx", color = "#d62728" }]
          ]
          period = 300
          yAxis  = { left = { min = 0 } }
        }
      },
      {
        type   = "metric"
        x      = 0
        y      = 14
        width  = 12
        height = 6
        properties = {
          title  = "DynamoDB: cache table and visit counter"
          region = var.aws_region
          view   = "timeSeries"
          metrics = [
            ["AWS/DynamoDB", "ConsumedReadCapacityUnits", "TableName", aws_dynamodb_table.cache.name, { stat = "Sum", label = "cache reads" }],
            ["AWS/DynamoDB", "ConsumedWriteCapacityUnits", "TableName", aws_dynamodb_table.cache.name, { stat = "Sum", label = "cache writes" }],
            ["AWS/DynamoDB", "ConsumedWriteCapacityUnits", "TableName", aws_dynamodb_table.visits.name, { stat = "Sum", label = "visit increments" }]
          ]
          period = 300
          yAxis  = { left = { min = 0 } }
        }
      },
      {
        type   = "metric"
        x      = 12
        y      = 14
        width  = 12
        height = 6
        properties = {
          title  = "Resume visitor counter"
          region = var.aws_region
          view   = "timeSeries"
          metrics = [
            ["AWS/Lambda", "Invocations", "FunctionName", aws_lambda_function.counter.function_name, { stat = "Sum", label = "page views" }],
            ["AWS/Lambda", "Errors", "FunctionName", aws_lambda_function.counter.function_name, { stat = "Sum", label = "errors", color = "#d62728" }]
          ]
          period = 3600
          yAxis  = { left = { min = 0 } }
        }
      }
    ]
  })
}

output "alerts_topic_arn" {
  value = aws_sns_topic.alerts.arn
}

output "dashboard_url" {
  description = "One screen for whether Weather AI is healthy."
  value       = "https://${var.aws_region}.console.aws.amazon.com/cloudwatch/home?region=${var.aws_region}#dashboards:name=${aws_cloudwatch_dashboard.weather_ai.dashboard_name}"
}
