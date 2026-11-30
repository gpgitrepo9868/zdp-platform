output "runtime_secret" { value = aws_secretsmanager_secret.runtime.name }
output "db_identifier" { value = aws_db_instance.pg.identifier }
output "db_address" { value = aws_db_instance.pg.address }
output "redis_endpoint" { value = aws_elasticache_replication_group.redis.primary_endpoint_address }
