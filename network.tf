data "aws_availability_zones" "available" {
  count = var.network.create ? 1 : 0

  state = "available"
  filter {
    name   = "opt-in-status"
    values = ["opt-in-not-required"]
  }
}

locals {
  # Counted from the variable, not the zones' names: those may be read only at apply (a
  # depends_on on the module), and a count must be known when planning.
  zone_count = var.network.create ? var.network.availability_zones : 0
  zones      = var.network.create ? slice(data.aws_availability_zones.available[0].names, 0, var.network.availability_zones) : []

  # A quarter of the VPC per zone for nodes and pods (the VPC CNI gives every pod an address
  # of its subnet), and the last quarter split into small public subnets.
  private_cidrs = [for i in range(local.zone_count) : cidrsubnet(var.network.cidr, 2, i)]
  public_cidrs  = [for i in range(local.zone_count) : cidrsubnet(cidrsubnet(var.network.cidr, 2, 3), 4, i)]

  vpc_id             = var.network.create ? aws_vpc.this[0].id : var.network.vpc_id
  private_subnet_ids = var.network.create ? aws_subnet.private[*].id : var.network.private_subnet_ids
}

resource "aws_vpc" "this" {
  count = var.network.create ? 1 : 0

  cidr_block           = var.network.cidr
  enable_dns_support   = true
  enable_dns_hostnames = true
  tags                 = merge(local.tags, { Name = var.name })
}

resource "aws_subnet" "public" {
  count = local.zone_count

  vpc_id            = aws_vpc.this[0].id
  availability_zone = local.zones[count.index]
  cidr_block        = local.public_cidrs[count.index]
  # Internet-facing load balancers only; nodes never get a public address.
  map_public_ip_on_launch = false
  tags = merge(local.tags, {
    Name                     = "${var.name}-public-${local.zones[count.index]}"
    "kubernetes.io/role/elb" = "1"
  })
}

resource "aws_subnet" "private" {
  count = local.zone_count

  vpc_id            = aws_vpc.this[0].id
  availability_zone = local.zones[count.index]
  cidr_block        = local.private_cidrs[count.index]
  tags = merge(local.tags, {
    Name                              = "${var.name}-private-${local.zones[count.index]}"
    "kubernetes.io/role/internal-elb" = "1"
  })
}

resource "aws_internet_gateway" "this" {
  count = var.network.create ? 1 : 0

  vpc_id = aws_vpc.this[0].id
  tags   = merge(local.tags, { Name = var.name })
}

resource "aws_route_table" "public" {
  count = var.network.create ? 1 : 0

  vpc_id = aws_vpc.this[0].id
  tags   = merge(local.tags, { Name = "${var.name}-public" })
}

resource "aws_route" "public_internet" {
  count = var.network.create ? 1 : 0

  route_table_id         = aws_route_table.public[0].id
  destination_cidr_block = "0.0.0.0/0"
  gateway_id             = aws_internet_gateway.this[0].id
}

resource "aws_route_table_association" "public" {
  count = local.zone_count

  subnet_id      = aws_subnet.public[count.index].id
  route_table_id = aws_route_table.public[0].id
}

# Outbound traffic from the private subnets (Bedrock, the images, Levelplane's control plane
# and relay) leaves through NAT: one per zone, so a zone's outage leaves the others theirs.
resource "aws_eip" "nat" {
  count = var.network.create ? (var.network.nat_gateway_per_zone ? local.zone_count : 1) : 0

  domain = "vpc"
  tags   = merge(local.tags, { Name = "${var.name}-nat-${local.zones[count.index]}" })
}

resource "aws_nat_gateway" "this" {
  count = length(aws_eip.nat)

  allocation_id = aws_eip.nat[count.index].id
  subnet_id     = aws_subnet.public[count.index].id
  tags          = merge(local.tags, { Name = "${var.name}-${local.zones[count.index]}" })

  depends_on = [aws_internet_gateway.this]
}

resource "aws_route_table" "private" {
  count = local.zone_count

  vpc_id = aws_vpc.this[0].id
  tags   = merge(local.tags, { Name = "${var.name}-private-${local.zones[count.index]}" })
}

resource "aws_route" "private_nat" {
  count = local.zone_count

  route_table_id         = aws_route_table.private[count.index].id
  destination_cidr_block = "0.0.0.0/0"
  nat_gateway_id         = aws_nat_gateway.this[var.network.nat_gateway_per_zone ? count.index : 0].id
}

resource "aws_route_table_association" "private" {
  count = local.zone_count

  subnet_id      = aws_subnet.private[count.index].id
  route_table_id = aws_route_table.private[count.index].id
}

# The files reach S3 without NAT: no NAT charge per gigabyte, and they never leave AWS's
# network.
resource "aws_vpc_endpoint" "s3" {
  count = var.network.create ? 1 : 0

  vpc_id            = aws_vpc.this[0].id
  service_name      = "com.amazonaws.${local.region}.s3"
  vpc_endpoint_type = "Gateway"
  route_table_ids   = aws_route_table.private[*].id
  tags              = merge(local.tags, { Name = "${var.name}-s3" })
}
