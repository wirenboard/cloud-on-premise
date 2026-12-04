output "vpc_id" { value = aws_vpc.this.id }
output "subnet_ids" { value = aws_subnet.public[*].id }
output "sg_alb" { value = aws_security_group.alb.id }
output "sg_app" { value = aws_security_group.app.id }
output "db_address" { value = aws_db_instance.this.address }
output "db_master_secret_arn" { value = aws_db_instance.this.master_user_secret[0].secret_arn }
output "redis_address" { value = aws_elasticache_cluster.this.cache_nodes[0].address }
output "media_bucket" { value = aws_s3_bucket.media.id }
output "media_policy_arn" { value = aws_iam_policy.media_rw.arn }
output "app_secret_arn" { value = aws_secretsmanager_secret.app.arn }

# Параметры, которые читает слой 3 (вычисления); выведены, чтобы они были видны в `output`.
output "enable_metrics" { value = var.enable_metrics }
output "onprem_version" { value = var.onprem_version }
output "app_host" { value = var.domain }
