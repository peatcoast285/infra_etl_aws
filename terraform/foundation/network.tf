# Environment network. Direct provider resources, LocalStack-only phase.
#
# Topology contract:
#   dev  — 10.10.0.0/16, two AZs (us-east-1a/b), ONE shared NAT gateway.
#   prod — 10.20.0.0/16, three AZs (us-east-1a/b/c), one NAT gateway PER AZ.
#
# LocalStack emulates the EC2 API surface only: route-table behavior, NAT
# translation, and AZ failure isolation are NOT provided. A clean local
# apply proves configuration and graph shape, never network behavior.

resource "aws_vpc" "main" {
  cidr_block           = var.vpc_cidr
  enable_dns_support   = true
  enable_dns_hostnames = true

  tags = merge(local.tags, { Name = "${local.name_prefix}-vpc" })
}

resource "aws_internet_gateway" "main" {
  vpc_id = aws_vpc.main.id

  tags = merge(local.tags, { Name = "${local.name_prefix}-igw" })
}

# Public subnets deliberately do NOT auto-assign public IPs
# (map_public_ip_on_launch = false; Trivy AWS0164). "Public" means the IGW
# route in the public route table, not instance addressing: NAT gateways
# get explicit Elastic IPs and no compute instance in this root needs an
# automatic public IP. A future instance requiring direct internet
# exposure must attach an explicit, reviewed EIP instead.
resource "aws_subnet" "public" {
  count = length(var.availability_zones)

  vpc_id                  = aws_vpc.main.id
  cidr_block              = local.public_subnet_cidrs[count.index]
  availability_zone       = var.availability_zones[count.index]
  map_public_ip_on_launch = false

  tags = merge(local.tags, {
    Name = "${local.name_prefix}-public-${var.availability_zones[count.index]}"
    tier = "public"
  })
}

resource "aws_subnet" "private" {
  count = length(var.availability_zones)

  vpc_id                  = aws_vpc.main.id
  cidr_block              = local.private_subnet_cidrs[count.index]
  availability_zone       = var.availability_zones[count.index]
  map_public_ip_on_launch = false

  tags = merge(local.tags, {
    Name = "${local.name_prefix}-private-${var.availability_zones[count.index]}"
    tier = "private"
  })
}

# One Elastic IP per NAT gateway (dev: 1, prod: 1 per AZ).
resource "aws_eip" "nat" {
  count = local.nat_gateway_count

  domain = "vpc"

  tags = merge(local.tags, { Name = "${local.name_prefix}-nat-eip-${count.index}" })

  depends_on = [aws_internet_gateway.main]
}

# NAT topology: dev creates a single NAT gateway in the first public subnet;
# prod creates one per AZ.
resource "aws_nat_gateway" "main" {
  count = local.nat_gateway_count

  allocation_id = aws_eip.nat[count.index].id
  subnet_id     = aws_subnet.public[var.environment == "dev" ? 0 : count.index].id

  tags = merge(local.tags, { Name = "${local.name_prefix}-nat-${count.index}" })

  depends_on = [aws_internet_gateway.main]
}

# Public route table: one per environment, all public subnets associated,
# default route through the internet gateway.
resource "aws_route_table" "public" {
  vpc_id = aws_vpc.main.id

  tags = merge(local.tags, { Name = "${local.name_prefix}-public" })
}

resource "aws_route" "public_internet" {
  route_table_id         = aws_route_table.public.id
  destination_cidr_block = "0.0.0.0/0"
  gateway_id             = aws_internet_gateway.main.id
}

resource "aws_route_table_association" "public" {
  count = length(var.availability_zones)

  subnet_id      = aws_subnet.public[count.index].id
  route_table_id = aws_route_table.public.id
}

# Private route tables: one per AZ. Dev routes every AZ through the single
# shared NAT; prod routes each AZ through its own NAT (index alignment).
resource "aws_route_table" "private" {
  count = length(var.availability_zones)

  vpc_id = aws_vpc.main.id

  tags = merge(local.tags, { Name = "${local.name_prefix}-private-${var.availability_zones[count.index]}" })
}

resource "aws_route" "private_nat" {
  count = length(var.availability_zones)

  route_table_id         = aws_route_table.private[count.index].id
  destination_cidr_block = "0.0.0.0/0"
  nat_gateway_id         = aws_nat_gateway.main[var.environment == "dev" ? 0 : count.index].id
}

resource "aws_route_table_association" "private" {
  count = length(var.availability_zones)

  subnet_id      = aws_subnet.private[count.index].id
  route_table_id = aws_route_table.private[count.index].id
}

# S3 Gateway endpoint: attached to the private route tables so warehouse
# and platform bucket traffic from private subnets never traverses the NAT
# gateway. Public subnets reach S3 through the internet gateway route.
resource "aws_vpc_endpoint" "s3" {
  vpc_id            = aws_vpc.main.id
  service_name      = "com.amazonaws.${var.aws_region}.s3"
  vpc_endpoint_type = "Gateway"
  route_table_ids   = aws_route_table.private[*].id

  tags = merge(local.tags, { Name = "${local.name_prefix}-s3" })
}
