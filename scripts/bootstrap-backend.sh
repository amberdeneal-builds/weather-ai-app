#!/usr/bin/env bash
# Bootstrap the Terraform remote backend: a versioned S3 bucket for state and
# a DynamoDB table for the state lock.
#
# This runs OUTSIDE Terraform, on purpose. State cannot sensibly manage the
# storage it lives in: a `terraform destroy` would try to delete the bucket
# holding the state file describing the destroy, and a recreate would need
# state that no longer has anywhere to live. Every serious setup bootstraps
# this layer out-of-band once and then leaves it alone.
#
# Idempotent - safe to re-run. Each step checks before it creates.
#
# Encryption is SSE-S3 (AES256), deliberately NOT the project's own KMS CMK.
# Pointing the state bucket at a key that Terraform itself manages recreates
# exactly the circular dependency this script exists to avoid: a wrong key
# policy, or a key scheduled for deletion, would lock Terraform out of its own
# state. SSE-S3 is free, always on, and has no such failure mode.

set -euo pipefail

REGION="us-east-1"
ACCOUNT_ID="$(aws sts get-caller-identity --query Account --output text)"
BUCKET="weather-ai-tfstate-${ACCOUNT_ID}"
TABLE="weather-ai-tflock"

echo "Account: ${ACCOUNT_ID}"
echo "Bucket:  ${BUCKET}"
echo "Table:   ${TABLE}"
echo

if aws s3api head-bucket --bucket "${BUCKET}" 2>/dev/null; then
  echo "[skip] bucket ${BUCKET} already exists"
else
  echo "[create] bucket ${BUCKET}"
  # us-east-1 is the one region where create-bucket must NOT be given a
  # LocationConstraint - passing it there fails with InvalidLocationConstraint.
  aws s3api create-bucket --bucket "${BUCKET}" --region "${REGION}"
fi

echo "[set] versioning"
# Versioning is the actual disaster-recovery story for state. A corrupt or
# truncated state file is recoverable only if the previous version survives.
aws s3api put-bucket-versioning \
  --bucket "${BUCKET}" \
  --versioning-configuration Status=Enabled

echo "[set] encryption (SSE-S3)"
aws s3api put-bucket-encryption \
  --bucket "${BUCKET}" \
  --server-side-encryption-configuration \
  '{"Rules":[{"ApplyServerSideEncryptionByDefault":{"SSEAlgorithm":"AES256"},"BucketKeyEnabled":true}]}'

echo "[set] block all public access"
aws s3api put-public-access-block \
  --bucket "${BUCKET}" \
  --public-access-block-configuration \
  'BlockPublicAcls=true,IgnorePublicAcls=true,BlockPublicPolicy=true,RestrictPublicBuckets=true'

echo "[set] lifecycle: expire noncurrent state versions after 90 days"
# Versioning without expiry grows forever. 90 days is far longer than any
# realistic recovery window and keeps the bill at zero.
aws s3api put-bucket-lifecycle-configuration \
  --bucket "${BUCKET}" \
  --lifecycle-configuration \
  '{"Rules":[{"ID":"expire-old-state-versions","Status":"Enabled","Filter":{"Prefix":""},"NoncurrentVersionExpiration":{"NoncurrentDays":90}}]}'

if aws dynamodb describe-table --table-name "${TABLE}" --region "${REGION}" >/dev/null 2>&1; then
  echo "[skip] table ${TABLE} already exists"
else
  echo "[create] table ${TABLE}"
  # LockID is the hash key Terraform's S3 backend requires, by that exact
  # name. PAY_PER_REQUEST because the access pattern is a handful of writes
  # per apply - provisioned capacity here would be billing for nothing.
  aws dynamodb create-table \
    --table-name "${TABLE}" \
    --attribute-definitions AttributeName=LockID,AttributeType=S \
    --key-schema AttributeName=LockID,KeyType=HASH \
    --billing-mode PAY_PER_REQUEST \
    --region "${REGION}"
  echo "[wait] for table to become ACTIVE"
  aws dynamodb wait table-exists --table-name "${TABLE}" --region "${REGION}"
fi

echo
echo "Backend storage ready."
echo "Next: uncomment the backend block in terraform/versions.tf, then run"
echo "  cd terraform && terraform init -migrate-state"
