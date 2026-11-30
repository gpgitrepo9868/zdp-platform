# -----------------------------------------------------------------------------
# Per-stack data services, AWS flavour: RDS PostgreSQL + ElastiCache Redis +
# the runtime secret in Secrets Manager. Same contract as stack-data-kind:
# secret "zdp-<stack>-runtime" = {DATABASE_URL, REDIS_ADDR, REDIS_PASSWORD, REDIS_TLS}.
# -----------------------------------------------------------------------------
data "aws_region" "current" {}

locals {
  name = "zdp-${var.stack}"
  tags = merge(var.tags, { project = "zdp", stack = var.stack, residency = var.residency })
}

resource "terraform_data" "residency_guard" {
  # Hard stop: an EU-resident stack can never be created outside an EU region.
  lifecycle {
    precondition {
      condition     = var.residency != "eu" || startswith(data.aws_region.current.region, "eu-")
      error_message = "Stack ${var.stack} requires EU residency but region is ${data.aws_region.current.region}."
    }
  }
}

resource "random_password" "db" {
  length  = 32
  special = false
}

resource "random_password" "redis" {
  length  = 32
  special = false
}

resource "aws_db_parameter_group" "pg" {
  name   = local.name
  family = "postgres17"
  parameter {
    name  = "rds.force_ssl"
    value = "1"
  }
  parameter {
    name  = "log_min_duration_statement"
    value = "500"
  }
  tags = local.tags
}

resource "aws_db_instance" "pg" {
  identifier     = local.name
  engine         = "postgres"
  engine_version = "17"
  instance_class = var.db_instance_class

  allocated_storage     = 20
  max_allocated_storage = var.dedicated ? 200 : 50
  storage_type          = "gp3"
  storage_encrypted     = true

  db_name  = "app"
  username = "app"
  password = random_password.db.result
  port     = 5432

  multi_az               = var.multi_az
  db_subnet_group_name   = var.database_subnet_group
  vpc_security_group_ids = [var.data_security_group_id]
  parameter_group_name   = aws_db_parameter_group.pg.name
  publicly_accessible    = false

  backup_retention_period = var.backup_retention_days # PITR window
  backup_window           = "02:00-03:00"
  maintenance_window      = "sun:03:30-sun:04:30"
  copy_tags_to_snapshot   = true

  deletion_protection       = var.deletion_protection
  skip_final_snapshot       = !var.deletion_protection
  final_snapshot_identifier = var.deletion_protection ? "${local.name}-final" : null
  apply_immediately         = true

  tags       = local.tags
  depends_on = [terraform_data.residency_guard]
}

resource "aws_elasticache_replication_group" "redis" {
  replication_group_id = local.name
  description          = "ZDP queue for ${var.stack}"
  engine               = "redis"
  engine_version       = "7.1"
  node_type            = var.cache_node_type
  port                 = 6379

  num_cache_clusters         = var.multi_az ? 2 : 1
  automatic_failover_enabled = var.multi_az
  multi_az_enabled           = var.multi_az

  subnet_group_name  = var.elasticache_subnet_group
  security_group_ids = [var.data_security_group_id]

  transit_encryption_enabled = true
  at_rest_encryption_enabled = true
  auth_token                 = random_password.redis.result

  snapshot_retention_limit = var.dedicated ? 3 : 1
  apply_immediately        = true
  tags                     = local.tags
  depends_on               = [terraform_data.residency_guard]
}

resource "aws_secretsmanager_secret" "runtime" {
  name                    = "${local.name}-runtime"
  recovery_window_in_days = var.deletion_protection ? 7 : 0
  tags                    = local.tags
}

resource "aws_secretsmanager_secret_version" "runtime" {
  secret_id = aws_secretsmanager_secret.runtime.id
  secret_string = jsonencode({
    DATABASE_URL   = "postgres://app:${random_password.db.result}@${aws_db_instance.pg.address}:5432/app?sslmode=require"
    REDIS_ADDR     = "${aws_elasticache_replication_group.redis.primary_endpoint_address}:6379"
    REDIS_PASSWORD = random_password.redis.result
    REDIS_TLS      = "true"
  })
}
