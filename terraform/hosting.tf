# Cloud Resume Challenge, Steps 4-5 - public hosting for the resume site.
#
# A private S3 bucket, a CloudFront distribution in front of it, and an ACM
# certificate so it serves over HTTPS at amberdeneal.dev. Nothing here is
# public except the distribution: the bucket blocks all public access and its
# policy names exactly one distribution ARN, so the only anonymous way to read
# an object is through CloudFront. (An IAM principal in this account holding
# s3:GetObject can still read the bucket directly - the policy adds a grant,
# it does not deny anyone.)
#
# Two things about this file are worth knowing before reading it.
#
# 1. DNS is NOT managed here. amberdeneal.dev lives at Cloudflare, which is
#    both registrar and DNS host, and this repo has no Cloudflare provider -
#    the same reason api.amberdeneal.dev's record was created by hand. So two
#    records get added in the Cloudflare dashboard: the ACM validation CNAME,
#    and the apex CNAME to the distribution. Both DNS-only (grey cloud), never
#    proxied. The outputs at the bottom print exactly what to paste.
#
# 2. CloudFront requires its certificate in us-east-1. var.aws_region is
#    already us-east-1, so the default provider is correct and no aliased
#    provider is needed. If aws_region is ever changed, this file breaks and
#    the fix is a us-east-1 provider alias on the two ACM resources only -
#    CloudFront itself is a global service and takes no region.

variable "resume_site_domain" {
  description = "Public hostname the resume site is served at. It has to be both listed in the distribution's aliases and covered by the ACM certificate - CloudFront refuses the CreateDistribution call outright when an alias is not covered by the attached certificate, so a mismatch fails at apply time rather than quietly serving the wrong thing at request time. Apex only for now: www is deliberately left out, because resume_site_origin pins the counter's CORS header to a single origin and a visitor arriving on www would silently get no visit count. Adding www later means adding it to subject_alternative_names, which replaces the certificate and produces one more validation CNAME to paste into Cloudflare, and widening resume_site_origin to match."
  type        = string
  default     = "amberdeneal.dev"
}

variable "resume_site_bucket_name" {
  description = "Name for the private origin bucket. S3 bucket names are globally unique across all AWS accounts, so this is a variable rather than a hardcoded local - if the default is already taken by someone else, the apply fails immediately and this is the one value to change."
  type        = string
  default     = "weather-ai-dev-resume-site"
}

# ---------------------------------------------------------------------------
# Origin bucket
# ---------------------------------------------------------------------------

resource "aws_s3_bucket" "site" {
  bucket = var.resume_site_bucket_name

  tags = {
    Name = "${local.name_prefix}-resume-site"
  }
}

# Every one of these four defaults to FALSE in the AWS provider, even though
# AWS itself enables Block Public Access on new buckets. Declaring this
# resource without all four set explicitly would actively turn the protection
# off - the opposite of what the resource's name suggests.
resource "aws_s3_bucket_public_access_block" "site" {
  bucket = aws_s3_bucket.site.id

  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

# AWS already creates new buckets with Object Ownership set to
# BucketOwnerEnforced, which disables ACLs entirely - OAC authenticates with
# SigV4 against the bucket policy, so no ACL is ever consulted, and an
# aws_s3_bucket_acl resource here would fail outright with
# AccessControlListNotSupported. This resource pins that behaviour instead of
# relying on an AWS-side default staying the way it is today.
resource "aws_s3_bucket_ownership_controls" "site" {
  bucket = aws_s3_bucket.site.id

  rule {
    object_ownership = "BucketOwnerEnforced"
  }
}

# The site's three files, uploaded by Terraform rather than by an out-of-band
# "aws s3 sync" - one apply puts the infrastructure and the content in the
# same place, and the etag means editing a file is a real diff in the plan.
#
# content_type is the detail that quietly breaks this if omitted: S3 would
# serve every object as binary/octet-stream, and the browser then refuses to
# apply the stylesheet, because MIME checking for CSS is strict in standards
# mode. counter.js would in fact still run - a classic script tag executes
# whatever the MIME type unless the response carries X-Content-Type-Options:
# nosniff - but it would be blocked outright if it were ever loaded as a
# module. Setting the type means neither question comes up.
#
# cache_control is set per file type so a content edit actually shows up.
# CloudFront's CachingOptimized policy honours the origin's Cache-Control, so
# a 60-second TTL on the HTML means a fixed typo is live in a minute with no
# invalidation to remember. Invalidations would be free at this volume - a
# thousand paths a month are included - so what this saves is the step, not
# the cost.
resource "aws_s3_object" "site" {
  for_each = {
    "index.html" = { type = "text/html", cache = "public, max-age=60" }
    "styles.css" = { type = "text/css", cache = "public, max-age=300" }
    "counter.js" = { type = "application/javascript", cache = "public, max-age=300" }
  }

  bucket        = aws_s3_bucket.site.id
  key           = each.key
  source        = "${path.module}/../site/${each.key}"
  etag          = filemd5("${path.module}/../site/${each.key}")
  content_type  = each.value.type
  cache_control = each.value.cache
}

# ---------------------------------------------------------------------------
# Certificate
# ---------------------------------------------------------------------------

resource "aws_acm_certificate" "site" {
  domain_name       = var.resume_site_domain
  validation_method = "DNS"

  # Load-bearing, not decorative. Without it, a future change to domain_name
  # makes Terraform try to delete this certificate before updating the
  # distribution that still holds it. ACM answers ResourceInUseException and
  # the provider retries for twenty minutes before giving up. With it, the
  # replacement is created first. Even then the old certificate's delete can
  # take a few minutes while CloudFront's disassociation propagates.
  lifecycle {
    create_before_destroy = true
  }

  tags = {
    Name = "${local.name_prefix}-resume-site-cert"
  }
}

# No validation_record_fqdns argument, because the validation record is
# created by hand in Cloudflare rather than by Terraform. Without it this
# resource simply polls DescribeCertificate until the certificate reaches
# ISSUED, which is exactly the behaviour wanted here: the apply blocks while
# the record is added, then continues on its own.
#
# The default create timeout is 75 minutes. 30 is plenty for Cloudflare and
# means a mistake in the record surfaces in half an hour instead of over an
# hour.
resource "aws_acm_certificate_validation" "site" {
  certificate_arn = aws_acm_certificate.site.arn

  timeouts {
    create = "30m"
  }
}

# ---------------------------------------------------------------------------
# CloudFront
# ---------------------------------------------------------------------------

resource "aws_cloudfront_origin_access_control" "site" {
  name                              = "${local.name_prefix}-resume-site-oac"
  description                       = "Signs CloudFront's requests to the private resume-site bucket"
  origin_access_control_origin_type = "s3"
  signing_behavior                  = "always"
  signing_protocol                  = "sigv4"
}

# The managed CachingOptimized policy, by name rather than by its literal
# UUID. Same thing, but a reader can tell what it is.
data "aws_cloudfront_cache_policy" "caching_optimized" {
  name = "Managed-CachingOptimized"
}

resource "aws_cloudfront_distribution" "site" {
  enabled             = true
  is_ipv6_enabled     = true
  comment             = "${local.name_prefix} resume site"
  default_root_object = "index.html"
  aliases             = [var.resume_site_domain]

  # US, Canada and Europe. The cheapest class, and this is a resume read by
  # people in those places.
  #
  # Cost, since this account's whole bill is a few dollars a month: Terraform
  # creates a pay-as-you-go distribution, which sits inside CloudFront's
  # permanent free tier (1 TB out and 10 million requests a month), so this
  # file adds approximately nothing. CloudFront also sells flat-rate
  # per-distribution plans in the console, the cheapest being $15/month. Do
  # not switch this distribution onto one - that is several times the
  # account's current total spend, and Terraform can neither see nor manage
  # the setting.
  price_class = "PriceClass_100"

  origin {
    origin_id = "s3-resume-site"

    # bucket_regional_domain_name, not bucket_domain_name, and emphatically
    # not the S3 website endpoint - that endpoint is HTTP-only and public,
    # which would defeat the entire point of keeping the bucket private.
    domain_name              = aws_s3_bucket.site.bucket_regional_domain_name
    origin_access_control_id = aws_cloudfront_origin_access_control.site.id

    # Deliberately no s3_origin_config block. It exists to carry an
    # origin_access_identity, the legacy mechanism OAC replaces. An empty
    # string there is actually how the API spells "S3 origin, no OAI", so the
    # block is not a trapdoor by itself - but put a real OAI id in it and
    # requests reach S3 authenticated as that identity's canonical user,
    # carrying no aws:SourceArn at all, and the bucket policy below then
    # denies every single one of them.
  }

  default_cache_behavior {
    target_origin_id       = "s3-resume-site"
    viewer_protocol_policy = "redirect-to-https"
    allowed_methods        = ["GET", "HEAD"]
    cached_methods         = ["GET", "HEAD"]
    cache_policy_id        = data.aws_cloudfront_cache_policy.caching_optimized.id
    compress               = true
  }

  viewer_certificate {
    # Points at the validation resource, not at the certificate itself. That
    # is what forces Terraform to wait for the certificate to be ISSUED
    # before CloudFront tries to attach it - attaching an unvalidated
    # certificate is an error.
    acm_certificate_arn = aws_acm_certificate_validation.site.certificate_arn

    # sni-only, emphatically not "vip". The vip option provisions dedicated IP
    # addresses and bills around $600 a month per certificate - the most
    # expensive one-word mistake available anywhere in this repo. Every
    # browser worth supporting has sent SNI for well over a decade.
    ssl_support_method = "sni-only"

    # Defaults to TLSv1, which is far too low to leave alone.
    minimum_protocol_version = "TLSv1.2_2021"
  }

  # A request for a key that does not exist returns 403, not 404, because the
  # bucket policy grants s3:GetObject and nothing else - with no
  # s3:ListBucket, S3 will not confirm or deny that the key is missing. So
  # both codes have to be handled or a mistyped URL shows an AWS XML error
  # page on a resume.
  #
  # The tradeoff, stated plainly: a genuinely missing asset now returns the
  # resume with a 200 instead of a 404, which can mask a typo in a filename.
  # For a single-page site that is the better trade; for anything with real
  # routes it would not be.
  custom_error_response {
    error_code            = 403
    response_code         = 200
    response_page_path    = "/index.html"
    error_caching_min_ttl = 10
  }

  custom_error_response {
    error_code            = 404
    response_code         = 200
    response_page_path    = "/index.html"
    error_caching_min_ttl = 10
  }

  # Required block. Omitting it is a plan-time error.
  restrictions {
    geo_restriction {
      restriction_type = "none"
    }
  }

  tags = {
    Name = "${local.name_prefix}-resume-site"
  }
}

# ---------------------------------------------------------------------------
# Bucket policy
# ---------------------------------------------------------------------------

# Read access for the CloudFront service principal, conditioned on this one
# distribution's ARN. Another distribution in another account pointed at this
# bucket would still be refused.
#
# s3:GetObject only. No PutObject (Terraform writes the objects as the
# deploying principal, not as CloudFront), and never s3:ListBucket - that
# would let anyone enumerate the bucket's contents through the distribution.
data "aws_iam_policy_document" "site_bucket" {
  statement {
    sid    = "AllowCloudFrontServicePrincipalReadOnly"
    effect = "Allow"

    principals {
      type        = "Service"
      identifiers = ["cloudfront.amazonaws.com"]
    }

    actions   = ["s3:GetObject"]
    resources = ["${aws_s3_bucket.site.arn}/*"]

    condition {
      test     = "StringEquals"
      variable = "AWS:SourceArn"
      values   = [aws_cloudfront_distribution.site.arn]
    }
  }
}

# Ordering note, because it looks backwards at first glance: this policy
# references the distribution's ARN, so Terraform necessarily creates the
# distribution BEFORE granting it any access. There is a brief window in
# between where CloudFront can't read the bucket. A request arriving then gets
# CloudFront's own generic error page - S3 returns 403, the 403 custom error
# response tries to fetch /index.html, that 403s too, and CloudFront falls
# back to its default. The window is seconds rather than minutes, because
# wait_for_deployment defaults to true so the distribution is fully deployed
# before this policy is even attempted, and in practice nobody can reach the
# hostname yet anyway - the apex CNAME gets added by hand afterwards.
#
# No depends_on is needed here. Block Public Access rejects a bucket policy
# only when it judges the policy public, and a fixed service principal plus a
# fixed aws:SourceArn is non-public by S3's own test. Worth knowing the edge:
# loosening that condition to StringLike against a distribution wildcard would
# make it public, and PutBucketPolicy would start being refused.
resource "aws_s3_bucket_policy" "site" {
  bucket = aws_s3_bucket.site.id
  policy = data.aws_iam_policy_document.site_bucket.json
}

# ---------------------------------------------------------------------------
# Outputs
# ---------------------------------------------------------------------------

output "resume_acm_validation_record" {
  description = "The CNAME to add in Cloudflare to validate the certificate. DNS-only, never proxied: acm-validations.aws cannot be proxied, and a proxied record returns Cloudflare's IPs instead of the target, so validation would never complete. Leave this record in place permanently once the certificate is issued - ACM reuses the same record for automatic renewal, so deleting it makes renewal fail silently roughly eleven months later and the site starts serving an expired certificate."
  value = {
    for dvo in aws_acm_certificate.site.domain_validation_options :
    dvo.domain_name => {
      name  = trimsuffix(dvo.resource_record_name, ".")
      type  = dvo.resource_record_type
      value = trimsuffix(dvo.resource_record_value, ".")
    }
  }
}

output "resume_site_cloudfront_domain" {
  description = "Target for the apex CNAME in Cloudflare. DNS-only (grey cloud): proxying in front of CloudFront makes both services terminate TLS, which with redirect-to-https produces a redirect loop whenever Cloudflare's SSL mode is Flexible, and adds a second cache layer that has to be purged separately."
  value       = aws_cloudfront_distribution.site.domain_name
}

output "resume_site_url" {
  description = "Where the resume will be once the apex CNAME is in place."
  value       = "https://${var.resume_site_domain}"
}

output "resume_site_bucket" {
  value = aws_s3_bucket.site.id
}

output "resume_site_certificate_arn" {
  description = "Useful while the second apply is blocked waiting on validation: aws acm describe-certificate --region us-east-1 --certificate-arn <this> --query 'Certificate.DomainValidationOptions[].[DomainName,ValidationStatus]' says whether ACM has seen the Cloudflare record yet."
  value       = aws_acm_certificate.site.arn
}

output "resume_site_distribution_id" {
  description = "Needed for 'aws cloudfront create-invalidation' if an edit ever has to go live faster than the Cache-Control TTLs allow."
  value       = aws_cloudfront_distribution.site.id
}
