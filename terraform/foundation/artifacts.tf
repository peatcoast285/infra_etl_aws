# ECR registry for immutable release artifacts (Airflow images, Glue
# scripts). Contract: immutable tags, scan-on-push, KMS encryption,
# untagged images expire after 7 days, tagged release images are retained
# (no expiry rule matches them).
#
# This root does NOT build or publish any image; it only provisions the
# registry. Publishing belongs to the release pipeline (future phase).

resource "aws_ecr_repository" "airflow" {
  name                 = "${local.name_prefix}-airflow"
  image_tag_mutability = "IMMUTABLE"

  image_scanning_configuration {
    scan_on_push = true
  }

  encryption_configuration {
    encryption_type = "KMS"
    kms_key         = aws_kms_key.foundation.arn
  }

  tags = merge(local.tags, { Name = "${local.name_prefix}-airflow" })
}

resource "aws_ecr_lifecycle_policy" "airflow" {
  repository = aws_ecr_repository.airflow.name

  # Single rule: expire untagged images after 7 days. Tagged images match
  # no rule and are therefore retained indefinitely, as required for
  # immutable release tags.
  policy = jsonencode({
    rules = [
      {
        rulePriority = 1
        description  = "Expire untagged images after 7 days; tagged release images are retained."
        selection = {
          tagStatus   = "untagged"
          countType   = "sinceImagePushed"
          countUnit   = "days"
          countNumber = 7
        }
        action = { type = "expire" }
      }
    ]
  })
}
