# Cloud Resume Challenge, Step 10 (part two) - let GitHub Actions deploy the
# site without any stored AWS credential.
#
# Brazeal's Step 10 is specifically about not updating the site by making
# calls from your laptop. CI running tests is necessary but not sufficient;
# this file is the part that actually moves the deploy off the laptop.
#
# The mechanism is the same shape as the Vertex AI failover's Workload
# Identity Federation, and deliberately so: a short-lived token minted from an
# identity the provider already trusts, instead of a long-lived key sitting in
# a secret store. There GCP trusts this Lambda's AWS role; here AWS trusts a
# GitHub Actions workflow's OIDC token. No access key is ever created, so
# none can be leaked, and nothing has to be rotated.

variable "github_repository_with_ids" {
  description = "The same repository, in the ID-suffixed form GitHub actually puts in the OIDC subject claim: owner@ownerID/repo@repoID. Read off a real token rather than guessed - see the debug step in .github/workflows/deploy.yml. Pinned by ID, so renaming the repo or the account does not break the trust, and an abandoned name cannot be re-registered to impersonate it."
  type        = string
  default     = "amberdeneal-builds@320317254/weather-ai-app@1352871433"
}

variable "github_repository" {
  description = "The owner/name of the GitHub repository allowed to assume the deploy role. Baked into the role's trust policy condition, so only workflows in this exact repository can assume it - a fork, or any other repository, is refused by STS."
  type        = string
  default     = "amberdeneal-builds/weather-ai-app"
}

# One OIDC provider per account per issuer. If this ever errors with
# EntityAlreadyExists, something else in the account already created it -
# import it rather than making a second.
resource "aws_iam_openid_connect_provider" "github" {
  url            = "https://token.actions.githubusercontent.com"
  client_id_list = ["sts.amazonaws.com"]

  # AWS stopped validating thumbprints for this specific issuer once GitHub's
  # certificate chain was added to AWS's own trust store, so these are
  # effectively vestigial - the argument is still required by the API. Both of
  # GitHub's published values are listed so a chain rotation can't matter.
  thumbprint_list = [
    "6938fd4d98bab03faadb97b34396831e3780aea1",
    "1c58a3a8518e8759bf075b76b750d4f2df264fcd",
  ]

  tags = {
    Name = "${local.name_prefix}-github-actions"
  }
}

data "aws_iam_policy_document" "github_deploy_assume" {
  statement {
    effect  = "Allow"
    actions = ["sts:AssumeRoleWithWebIdentity"]

    principals {
      type        = "Federated"
      identifiers = [aws_iam_openid_connect_provider.github.arn]
    }

    # Both conditions matter, and the second is the one people get wrong.
    #
    # Checking only `aud` would let ANY repository on GitHub assume this role,
    # because every Actions token in existence carries aud=sts.amazonaws.com.
    # The `sub` claim is what identifies the specific repository and ref.
    condition {
      test     = "StringEquals"
      variable = "token.actions.githubusercontent.com:aud"
      values   = ["sts.amazonaws.com"]
    }

    # Pinned to refs/heads/main, and with NO wildcards. A wildcard on the
    # repository would also match `pull_request` tokens from forked branches,
    # which would let anyone who opens a PR run a workflow that assumes this
    # role and writes to the live site. Pinning the ref to main means only
    # code that has already been merged can deploy.
    #
    # Two values, because GitHub sends an ID-suffixed subject claim that the
    # published examples do not show. The real claim observed on Dec 5, 2026:
    #
    #   repo:amberdeneal-builds@320317254/weather-ai-app@1352871433:ref:refs/heads/main
    #
    # The numbers are the account ID and the repository ID. GitHub appends
    # them so the claim survives a rename and cannot be hijacked by anyone
    # re-registering an abandoned repository name - genuinely better security
    # than the name-only form, but undocumented in the AWS integration guides,
    # and the resulting error ("Not authorized to perform
    # sts:AssumeRoleWithWebIdentity") gives no hint which claim failed.
    #
    # Both forms are listed rather than wildcarded: StringEquals against a
    # list matches if ANY entry matches, so this accepts whichever format
    # GitHub sends without ever loosening to a pattern. If this breaks in
    # future it will be because the repository was recreated and has a new
    # ID - re-read the claim with the debug step in deploy.yml rather than
    # reaching for a wildcard.
    condition {
      test     = "StringEquals"
      variable = "token.actions.githubusercontent.com:sub"
      values = [
        "repo:${var.github_repository}:ref:refs/heads/main",
        "repo:${var.github_repository_with_ids}:ref:refs/heads/main",
      ]
    }
  }
}

resource "aws_iam_role" "github_deploy" {
  name               = "${local.name_prefix}-github-actions-deploy"
  description        = "Assumed by GitHub Actions on pushes to main to publish the resume site. No access keys exist for this identity."
  assume_role_policy = data.aws_iam_policy_document.github_deploy_assume.json

  # An hour is far more than a sync of three files needs, and it is the
  # shortest window that comfortably covers a slow runner.
  max_session_duration = 3600

  tags = {
    Name = "${local.name_prefix}-github-actions-deploy"
  }
}

data "aws_iam_policy_document" "github_deploy_policy" {
  # Write the site's objects, and list the bucket so `aws s3 sync` can work
  # out what actually changed instead of re-uploading everything.
  statement {
    sid    = "PublishSiteObjects"
    effect = "Allow"
    actions = [
      "s3:PutObject",
      "s3:DeleteObject",
      "s3:GetObject",
    ]
    resources = ["${aws_s3_bucket.site.arn}/*"]
  }

  statement {
    sid       = "ListSiteBucketForSync"
    effect    = "Allow"
    actions   = ["s3:ListBucket"]
    resources = [aws_s3_bucket.site.arn]
  }

  # Without an invalidation, a changed index.html sits behind CloudFront's
  # cache until its Cache-Control TTL expires. Scoped to this one
  # distribution: the role cannot invalidate anything else in the account.
  statement {
    sid    = "InvalidateTheSiteDistribution"
    effect = "Allow"
    actions = [
      "cloudfront:CreateInvalidation",
      "cloudfront:GetInvalidation",
    ]
    resources = [aws_cloudfront_distribution.site.arn]
  }
}

resource "aws_iam_role_policy" "github_deploy" {
  name   = "${local.name_prefix}-github-actions-deploy-policy"
  role   = aws_iam_role.github_deploy.id
  policy = data.aws_iam_policy_document.github_deploy_policy.json
}

output "github_actions_role_arn" {
  description = "Set this as the GH_DEPLOY_ROLE_ARN repository variable (Settings - Secrets and variables - Actions - Variables). It is an ARN, not a credential: it is useless without a token from the one repository and ref named in the trust policy, so it is safe in a public repo."
  value       = aws_iam_role.github_deploy.arn
}
