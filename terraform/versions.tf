terraform {
  required_version = ">= 1.5.0"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 5.0"
    }
    # Zips the Lambda source in src/ at plan/apply time - see lambda.tf.
    archive = {
      source  = "hashicorp/archive"
      version = "~> 2.4"
    }
    # Manages the Workload Identity Federation pool/provider on the GCP side
    # (see wif.tf). Authenticates with your own user credentials via
    # `gcloud auth application-default login` - deliberately not a service
    # account key, which is the thing this whole change exists to remove.
    google = {
      source  = "hashicorp/google"
      version = "~> 6.0"
    }
  }

  # Remote state, live since Dec 5, 2026. The bucket and lock table are
  # provisioned OUT-OF-BAND by scripts/bootstrap-backend.sh, not by this
  # module - state cannot sensibly manage the storage it lives in, since a
  # destroy would delete the bucket holding the state file describing the
  # destroy.
  #
  # The bucket is versioned (a truncated state file is only recoverable if the
  # previous version survives) and encrypted with SSE-S3. Deliberately NOT the
  # project's own CMK: pointing state at a key this module manages would mean
  # a wrong key policy or a key pending deletion could lock Terraform out of
  # its own state.
  #
  # The DynamoDB table holds the state lock, which is what stops a CI run and
  # a laptop from applying at the same time and interleaving writes.
  #
  # Values are literal, not variables - a backend block is read before
  # variables are evaluated and cannot reference them.
  backend "s3" {
    bucket         = "weather-ai-tfstate-354280290965"
    key            = "weather-ai/account-structure.tfstate"
    region         = "us-east-1"
    dynamodb_table = "weather-ai-tflock"
    encrypt        = true
  }
}

provider "aws" {
  region = var.aws_region

  default_tags {
    tags = local.common_tags
  }
}

provider "google" {
  project = var.gcp_project_id
  region  = var.gcp_vertex_location
}

data "aws_caller_identity" "current" {}
data "aws_region" "current" {}
data "aws_partition" "current" {}
