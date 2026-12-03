# The data plane's Postgres, Temporal's beside it (the chart's bundled Temporal creates its
# two databases as its own user), and the control plane's where it runs here. Private,
# reached from the cluster's nodes only, TLS required (RDS's default from Postgres 15).

locals {
  database_host = var.database.create ? aws_db_instance.this[0].address : var.database.host
}

resource "aws_db_subnet_group" "this" {
  count = var.database.create ? 1 : 0

  name       = var.name
  subnet_ids = local.private_subnet_ids
  tags       = local.tags
}

resource "aws_security_group" "database" {
  count = var.database.create ? 1 : 0

  name        = "${var.name}-database"
  description = "Postgres, from the EKS cluster nodes and pods"
  vpc_id      = local.vpc_id
  tags        = merge(local.tags, { Name = "${var.name}-database" })
}

# Managed node groups' nodes, and so every pod (the VPC CNI gives pods their node's groups),
# carry the cluster's security group.
resource "aws_vpc_security_group_ingress_rule" "database_from_cluster" {
  count = var.database.create ? 1 : 0

  security_group_id            = aws_security_group.database[0].id
  referenced_security_group_id = local.cluster.security_group_id
  ip_protocol                  = "tcp"
  from_port                    = 5432
  to_port                      = 5432
  description                  = "The EKS cluster"
}

resource "aws_db_instance" "this" {
  count = var.database.create ? 1 : 0

  identifier                 = var.name
  engine                     = "postgres"
  engine_version             = var.database.engine_version
  auto_minor_version_upgrade = true
  instance_class             = var.database.instance_class
  allocated_storage          = var.database.allocated_storage_gb
  max_allocated_storage      = var.database.max_allocated_storage_gb
  storage_type               = "gp3"
  storage_encrypted          = true
  multi_az                   = var.database.multi_az

  db_subnet_group_name   = aws_db_subnet_group.this[0].name
  vpc_security_group_ids = [aws_security_group.database[0].id]
  publicly_accessible    = false

  # RDS keeps the master password in Secrets Manager and rotates it; Terraform never sees
  # it. Only the database_setup Job uses it, to create the apps' users.
  username                    = "levelplane"
  manage_master_user_password = true

  backup_retention_period   = var.database.backup_retention_days
  backup_window             = "07:00-08:00" # UTC: night in the US
  maintenance_window        = "sun:08:00-sun:09:00"
  copy_tags_to_snapshot     = true
  deletion_protection       = var.database.deletion_protection
  skip_final_snapshot       = var.database.skip_final_snapshot
  final_snapshot_identifier = "${var.name}-final"

  tags = local.tags
}

# The apps' passwords never reach Terraform's state or plans: generated on every run, sent
# only through write-only arguments, and only when password_version changes. The
# database_setup Job sets them on the users from these secrets.
ephemeral "random_password" "data_plane" {
  length  = 32
  special = false # it goes into a URL unescaped
}

ephemeral "random_password" "temporal" {
  length  = 32
  special = false
}

ephemeral "random_password" "control_plane" {
  length  = 32
  special = false
}

resource "aws_secretsmanager_secret_version" "data_plane_db" {
  count = var.database.create ? 1 : 0

  secret_id = aws_secretsmanager_secret.this["dp-db"].id
  secret_string_wo = jsonencode({
    database-url = "postgresql+asyncpg://data_plane:${ephemeral.random_password.data_plane.result}@${aws_db_instance.this[0].address}:5432/data_plane?ssl=require"
    password     = ephemeral.random_password.data_plane.result
  })
  secret_string_wo_version = var.database.password_version

  # A new instance (new address, no users yet) gets a new URL in the same apply.
  lifecycle {
    replace_triggered_by = [aws_db_instance.this[0].id]
  }
}

resource "aws_secretsmanager_secret_version" "temporal_db" {
  count = var.database.create ? 1 : 0

  secret_id                = aws_secretsmanager_secret.this["temporal-db"].id
  secret_string_wo         = jsonencode({ password = ephemeral.random_password.temporal.result })
  secret_string_wo_version = var.database.password_version

  lifecycle {
    replace_triggered_by = [aws_db_instance.this[0].id]
  }
}

resource "aws_secretsmanager_secret_version" "control_plane_db" {
  count = var.database.create && local.own_control_plane ? 1 : 0

  secret_id = aws_secretsmanager_secret.this["cp-db"].id
  secret_string_wo = jsonencode({
    database-url = "postgresql+asyncpg://control_plane:${ephemeral.random_password.control_plane.result}@${aws_db_instance.this[0].address}:5432/control_plane?ssl=require"
    password     = ephemeral.random_password.control_plane.result
  })
  secret_string_wo_version = var.database.password_version

  lifecycle {
    replace_triggered_by = [aws_db_instance.this[0].id]
  }
}
