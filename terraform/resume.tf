# Cloud Resume Challenge, Step 3 — the visitor counter's backend.
#
# A table, a role, a function, and one route on the HTTP API that already
# exists. The weather handler and its role are deliberately untouched: this is
# the cheapest possible demonstration of per-function least privilege, and it
# keeps a counter outage from being able to affect the weather API.
#
# Everything here is new — nothing in this file modifies an existing resource,
# so `terraform plan` should show adds only, with the API itself unchanged.

resource "aws_dynamodb_table" "visits" {
  name         = "${local.name_prefix}-resume-visits"
  billing_mode = "PAY_PER_REQUEST"
  hash_key     = "counter_id"

  attribute {
    name = "counter_id"
    type = "S"
  }

  tags = {
    Name = "${local.name_prefix}-resume-visits"
  }
}

# Reuses the assume-role document already defined in iam.tf — it's the same
# lambda.amazonaws.com trust policy, and duplicating it would just be a second
# place to keep correct.
resource "aws_iam_role" "counter_exec" {
  name               = "${local.name_prefix}-resume-counter-exec"
  assume_role_policy = data.aws_iam_policy_document.lambda_assume_role.json
}

data "aws_iam_policy_document" "counter_exec_policy" {
  statement {
    sid    = "WriteOwnLogGroupOnly"
    effect = "Allow"
    actions = [
      "logs:CreateLogStream",
      "logs:PutLogEvents",
    ]
    resources = ["${aws_cloudwatch_log_group.counter.arn}:*"]
  }

  # UpdateItem on one table, and nothing else. No GetItem, no PutItem, no
  # Scan, no DeleteItem — the function does exactly one operation, so the
  # policy grants exactly one.
  statement {
    sid    = "BumpVisitCounterOnly"
    effect = "Allow"
    actions = [
      "dynamodb:UpdateItem",
    ]
    resources = [aws_dynamodb_table.visits.arn]
  }
}

resource "aws_iam_role_policy" "counter_exec" {
  name   = "${local.name_prefix}-resume-counter-policy"
  role   = aws_iam_role.counter_exec.id
  policy = data.aws_iam_policy_document.counter_exec_policy.json
}

# Declared explicitly rather than letting Lambda create it implicitly, so the
# retention cap actually applies. An implicitly-created log group never
# expires, which is a slow cost leak. 14 days, hardcoded, to match
# lambda.tf — this module has no retention variable to share.
resource "aws_cloudwatch_log_group" "counter" {
  name              = "/aws/lambda/${local.name_prefix}-resume-counter"
  retention_in_days = 14

  tags = {
    Name = "${local.name_prefix}-resume-counter-logs"
  }
}

# Single file, no dependencies to vendor, so a plain archive_file is enough —
# unlike the weather handler, which needs the terraform_data build step to pip
# install google-auth and requests.
data "archive_file" "counter_zip" {
  type        = "zip"
  source_file = "${path.module}/../src/counter.py"
  output_path = "${path.module}/.build/counter.zip"
}

resource "aws_lambda_function" "counter" {
  function_name = "${local.name_prefix}-resume-counter"
  role          = aws_iam_role.counter_exec.arn
  handler       = "counter.lambda_handler"
  runtime       = "python3.13"

  filename         = data.archive_file.counter_zip.output_path
  source_code_hash = data.archive_file.counter_zip.output_base64sha256

  timeout     = 5
  memory_size = 128

  environment {
    variables = {
      VISITS_TABLE_NAME     = aws_dynamodb_table.visits.name
      VISITS_COUNTER_ID     = "resume"
      VISITS_ALLOWED_ORIGIN = var.resume_site_origin
    }
  }

  # Without this, Lambda can race ahead and create the log group itself, which
  # would then be outside Terraform's control and never expire.
  depends_on = [aws_cloudwatch_log_group.counter]
}

resource "aws_apigatewayv2_integration" "counter" {
  api_id                 = aws_apigatewayv2_api.this.id
  integration_type       = "AWS_PROXY"
  integration_uri        = aws_lambda_function.counter.invoke_arn
  payload_format_version = "2.0"
}

# "GET /visits" is a distinct route from the existing "ANY /", so the two don't
# collide. Confirm with `terraform plan` that aws_apigatewayv2_route.any shows
# no change — if the existing route turns out to be "$default" rather than
# "ANY /", it would swallow this one and the route key needs rethinking.
resource "aws_apigatewayv2_route" "visits" {
  api_id    = aws_apigatewayv2_api.this.id
  route_key = "GET /visits"
  target    = "integrations/${aws_apigatewayv2_integration.counter.id}"
}

resource "aws_lambda_permission" "counter_apigw" {
  statement_id  = "AllowAPIGatewayInvokeResumeCounter"
  action        = "lambda:InvokeFunction"
  function_name = aws_lambda_function.counter.function_name
  principal     = "apigateway.amazonaws.com"

  # Scoped to this one route rather than the whole API, so the permission
  # can't be reused to invoke this function from somewhere else.
  source_arn = "${aws_apigatewayv2_api.this.execution_arn}/*/GET/visits"
}

output "resume_counter_url" {
  description = "The endpoint counter.js calls. Paste this into site/counter.js."
  value       = "https://${aws_apigatewayv2_domain_name.api.domain_name}/visits"
}

output "resume_visits_table_name" {
  value = aws_dynamodb_table.visits.name
}
