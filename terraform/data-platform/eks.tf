# EKS data cluster (task #14). LocalStack Pro emulates EKS (CreateCluster
# starts a k3s cluster; node groups, access entries, pod identity
# associations and add-ons are supported), so this file IS applied locally.
# Emulator limitation: node-group launch templates are not supported, hence
# the enable_node_launch_template flag (false only in local.tfvars.example;
# the mocked tests prove the dev and prod IMDS contract with it true).
#
# Karpenter itself is NOT installed here: only its controller role and Pod
# Identity association exist. Capacity is On-Demand only, so there is no SQS
# interruption queue.

resource "aws_iam_role" "eks_cluster" {
  name = "${local.name_prefix}-eks-cluster"
  tags = local.tags

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Service = "eks.amazonaws.com" }
      Action    = "sts:AssumeRole"
    }]
  })
}

resource "aws_iam_role_policy_attachment" "eks_cluster" {
  role       = aws_iam_role.eks_cluster.name
  policy_arn = "arn:aws:iam::aws:policy/AmazonEKSClusterPolicy"
}

# Managed node role: only the three minimal managed policies.
resource "aws_iam_role" "eks_node" {
  name = "${local.name_prefix}-eks-node"
  tags = local.tags

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Service = "ec2.amazonaws.com" }
      Action    = "sts:AssumeRole"
    }]
  })
}

resource "aws_iam_role_policy_attachment" "eks_node" {
  for_each = toset([
    "AmazonEKSWorkerNodePolicy",
    "AmazonEKS_CNI_Policy",
    "AmazonEC2ContainerRegistryReadOnly",
  ])

  role       = aws_iam_role.eks_node.name
  policy_arn = "arn:aws:iam::aws:policy/${each.key}"
}

resource "aws_eks_cluster" "main" {
  name     = "${local.name_prefix}-data"
  version  = local.eks_version
  role_arn = aws_iam_role.eks_cluster.arn

  enabled_cluster_log_types = ["api", "audit", "authenticator"]

  # Access Entries only: no aws-auth ConfigMap and no implicit creator
  # admin; the admin access entry below is the explicit one.
  access_config {
    authentication_mode                         = "API"
    bootstrap_cluster_creator_admin_permissions = false
  }

  vpc_config {
    subnet_ids              = local.private_subnet_ids
    endpoint_private_access = true
    endpoint_public_access  = true
    public_access_cidrs     = var.admin_cidrs
  }

  encryption_config {
    provider {
      key_arn = local.foundation_key_arn
    }
    resources = ["secrets"]
  }

  tags = local.tags

  depends_on = [aws_iam_role_policy_attachment.eks_cluster]

  lifecycle {
    # Environment/account guard: dev must never run in the prod account and
    # prod must run exactly in it. LocalStack uses 000000000000 for dev with
    # a different dummy prod_account_id (local.tfvars.example).
    precondition {
      condition = (
        var.environment == "prod"
        ? var.account_id == var.prod_account_id
        : var.account_id != var.prod_account_id
      )
      error_message = "environment/account guard: dev requires account_id != prod_account_id, prod requires account_id == prod_account_id."
    }
  }
}

# IMDSv2 with hop limit 1 on every system node.
resource "aws_launch_template" "eks_node" {
  count = var.enable_node_launch_template ? 1 : 0

  name_prefix = "${local.name_prefix}-eks-node-"
  tags        = local.tags

  metadata_options {
    http_endpoint               = "enabled"
    http_tokens                 = "required"
    http_put_response_hop_limit = 1
  }
}

resource "aws_eks_node_group" "system" {
  cluster_name    = aws_eks_cluster.main.name
  node_group_name = "system"
  node_role_arn   = aws_iam_role.eks_node.arn
  subnet_ids      = local.private_subnet_ids
  instance_types  = ["m7i.large"]
  ami_type        = "AL2023_x86_64_STANDARD"
  labels          = { workload = "system" }
  tags            = local.tags

  taint {
    key    = "workload"
    value  = "system"
    effect = "NO_SCHEDULE"
  }

  scaling_config {
    min_size     = local.eks_system_nodes.min
    desired_size = local.eks_system_nodes.desired
    max_size     = local.eks_system_nodes.max
  }

  dynamic "launch_template" {
    for_each = var.enable_node_launch_template ? [1] : []
    content {
      id      = aws_launch_template.eks_node[0].id
      version = aws_launch_template.eks_node[0].latest_version
    }
  }

  depends_on = [aws_iam_role_policy_attachment.eks_node]
}

resource "aws_eks_addon" "pod_identity_agent" {
  cluster_name = aws_eks_cluster.main.name
  addon_name   = "eks-pod-identity-agent"
  tags         = local.tags

  depends_on = [aws_eks_node_group.system]
}

# Cluster-scope admin for the required admin role.
resource "aws_eks_access_entry" "admin" {
  cluster_name  = aws_eks_cluster.main.name
  principal_arn = var.admin_role_arn
  tags          = local.tags
}

resource "aws_eks_access_policy_association" "admin" {
  cluster_name  = aws_eks_cluster.main.name
  principal_arn = aws_eks_access_entry.admin.principal_arn
  policy_arn    = "arn:aws:eks::aws:cluster-access-policy/AmazonEKSClusterAdminPolicy"

  access_scope {
    type = "cluster"
  }
}

# Karpenter controller identity (EKS Pod Identity). Permissions follow the
# Karpenter v1 controller policy minus spot, the interruption queue and
# every EC2 launch-template/instance action that is not scoped to this
# cluster's tag. Not exercised until Karpenter is installed (a later task).
resource "aws_iam_role" "karpenter_controller" {
  name = "${local.name_prefix}-karpenter-controller"
  tags = local.tags

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Service = "pods.eks.amazonaws.com" }
      Action    = ["sts:AssumeRole", "sts:TagSession"]
    }]
  })
}

resource "aws_iam_role_policy" "karpenter_controller" {
  name = "karpenter-controller"
  role = aws_iam_role.karpenter_controller.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid    = "Read"
        Effect = "Allow"
        Action = [
          "ec2:DescribeAvailabilityZones",
          "ec2:DescribeImages",
          "ec2:DescribeInstances",
          "ec2:DescribeInstanceTypeOfferings",
          "ec2:DescribeInstanceTypes",
          "ec2:DescribeLaunchTemplates",
          "ec2:DescribeSecurityGroups",
          "ec2:DescribeSubnets",
          "pricing:GetProducts",
          "iam:GetInstanceProfile",
        ]
        Resource = "*"
      },
      {
        Sid      = "AmiAliasParameters"
        Effect   = "Allow"
        Action   = "ssm:GetParameter"
        Resource = "arn:aws:ssm:${var.aws_region}::parameter/aws/service/eks/optimized-ami/*"
      },
      {
        Sid      = "ClusterEndpoint"
        Effect   = "Allow"
        Action   = "eks:DescribeCluster"
        Resource = aws_eks_cluster.main.arn
      },
      {
        # Referenced, never tagged: image, snapshot, security group, subnet.
        Sid    = "LaunchReferencedResources"
        Effect = "Allow"
        Action = ["ec2:RunInstances", "ec2:CreateFleet"]
        Resource = [
          "arn:aws:ec2:${var.aws_region}::image/*",
          "arn:aws:ec2:${var.aws_region}::snapshot/*",
          "arn:aws:ec2:${var.aws_region}:${var.account_id}:security-group/*",
          "arn:aws:ec2:${var.aws_region}:${var.account_id}:subnet/*",
        ]
      },
      {
        Sid    = "CreateTaggedResources"
        Effect = "Allow"
        Action = ["ec2:RunInstances", "ec2:CreateFleet", "ec2:CreateLaunchTemplate"]
        Resource = [
          "arn:aws:ec2:${var.aws_region}:${var.account_id}:fleet/*",
          "arn:aws:ec2:${var.aws_region}:${var.account_id}:instance/*",
          "arn:aws:ec2:${var.aws_region}:${var.account_id}:launch-template/*",
          "arn:aws:ec2:${var.aws_region}:${var.account_id}:network-interface/*",
          "arn:aws:ec2:${var.aws_region}:${var.account_id}:volume/*",
        ]
        Condition = {
          StringEquals = { "aws:RequestTag/kubernetes.io/cluster/${aws_eks_cluster.main.name}" = "owned" }
          StringLike   = { "aws:RequestTag/karpenter.sh/nodepool" = "*" }
        }
      },
      {
        Sid      = "UseClusterLaunchTemplates"
        Effect   = "Allow"
        Action   = ["ec2:RunInstances", "ec2:CreateFleet"]
        Resource = "arn:aws:ec2:${var.aws_region}:${var.account_id}:launch-template/*"
        Condition = {
          StringEquals = { "aws:ResourceTag/kubernetes.io/cluster/${aws_eks_cluster.main.name}" = "owned" }
          StringLike   = { "aws:ResourceTag/karpenter.sh/nodepool" = "*" }
        }
      },
      {
        Sid    = "TagOnCreate"
        Effect = "Allow"
        Action = "ec2:CreateTags"
        Resource = [
          "arn:aws:ec2:${var.aws_region}:${var.account_id}:fleet/*",
          "arn:aws:ec2:${var.aws_region}:${var.account_id}:instance/*",
          "arn:aws:ec2:${var.aws_region}:${var.account_id}:launch-template/*",
          "arn:aws:ec2:${var.aws_region}:${var.account_id}:network-interface/*",
          "arn:aws:ec2:${var.aws_region}:${var.account_id}:volume/*",
        ]
        Condition = {
          StringEquals = {
            "aws:RequestTag/kubernetes.io/cluster/${aws_eks_cluster.main.name}" = "owned"
            "ec2:CreateAction"                                                  = ["RunInstances", "CreateFleet", "CreateLaunchTemplate"]
          }
          StringLike = { "aws:RequestTag/karpenter.sh/nodepool" = "*" }
        }
      },
      {
        Sid    = "TagAndDeleteOwnedResources"
        Effect = "Allow"
        Action = ["ec2:CreateTags", "ec2:TerminateInstances", "ec2:DeleteLaunchTemplate"]
        Resource = [
          "arn:aws:ec2:${var.aws_region}:${var.account_id}:instance/*",
          "arn:aws:ec2:${var.aws_region}:${var.account_id}:launch-template/*",
        ]
        Condition = {
          StringEquals = { "aws:ResourceTag/kubernetes.io/cluster/${aws_eks_cluster.main.name}" = "owned" }
          StringLike   = { "aws:ResourceTag/karpenter.sh/nodepool" = "*" }
        }
      },
      {
        Sid      = "PassNodeRole"
        Effect   = "Allow"
        Action   = "iam:PassRole"
        Resource = aws_iam_role.eks_node.arn
        Condition = {
          StringEquals = { "iam:PassedToService" = "ec2.amazonaws.com" }
        }
      },
      {
        # Karpenter v1 manages the instance profile for the EC2NodeClass role.
        Sid      = "CreateInstanceProfiles"
        Effect   = "Allow"
        Action   = ["iam:CreateInstanceProfile", "iam:TagInstanceProfile"]
        Resource = "arn:aws:iam::${var.account_id}:instance-profile/*"
        Condition = {
          StringEquals = { "aws:RequestTag/kubernetes.io/cluster/${aws_eks_cluster.main.name}" = "owned" }
        }
      },
      {
        Sid      = "ManageOwnedInstanceProfiles"
        Effect   = "Allow"
        Action   = ["iam:AddRoleToInstanceProfile", "iam:RemoveRoleFromInstanceProfile", "iam:DeleteInstanceProfile"]
        Resource = "arn:aws:iam::${var.account_id}:instance-profile/*"
        Condition = {
          StringEquals = { "aws:ResourceTag/kubernetes.io/cluster/${aws_eks_cluster.main.name}" = "owned" }
        }
      },
    ]
  })
}

resource "aws_eks_pod_identity_association" "karpenter" {
  cluster_name    = aws_eks_cluster.main.name
  namespace       = "kube-system"
  service_account = "karpenter"
  role_arn        = aws_iam_role.karpenter_controller.arn
}
