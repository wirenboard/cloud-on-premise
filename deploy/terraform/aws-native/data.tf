# Слой 2. Данные: RDS PostgreSQL 17, ElastiCache, S3, секреты.
data "aws_caller_identity" "me" {}

# --- PostgreSQL ---
resource "aws_db_subnet_group" "this" {
  name       = var.name
  subnet_ids = aws_subnet.public[*].id
}

resource "aws_db_parameter_group" "pg17" {
  name_prefix = "${var.name}-pg17-"
  family      = "postgres17"
  # как в docker-compose: max_connections=300, work_mem=5MB
  parameter {
    name         = "max_connections"
    value        = "300"
    apply_method = "pending-reboot"
  }
  parameter {
    name  = "work_mem"
    value = "5120"
  }
  lifecycle { create_before_destroy = true }
}

resource "aws_db_instance" "this" {
  identifier              = var.name
  engine                  = "postgres"
  engine_version          = "17"
  instance_class          = var.db_instance_class
  allocated_storage       = var.db_allocated_storage
  storage_type            = "gp3"
  storage_encrypted       = true
  db_name                 = var.db_name
  username                = var.db_username
  password                = random_password.db.result # только буквы/цифры: идёт в URL; автосмену RDS не включаем
  db_subnet_group_name    = aws_db_subnet_group.this.name
  vpc_security_group_ids  = [aws_security_group.db.id]
  parameter_group_name    = aws_db_parameter_group.pg17.name
  publicly_accessible     = false
  multi_az                = false
  backup_retention_period = 1 # минимум для стенда; ограничение плана не проверялось
  skip_final_snapshot     = true
  deletion_protection     = false
  apply_immediately       = true
}

# --- Redis (брокер celery и кэш; постоянство не нужно, как `--save ""` в compose) ---
resource "aws_elasticache_subnet_group" "this" {
  name       = var.name
  subnet_ids = aws_subnet.public[*].id
}

resource "aws_elasticache_cluster" "this" {
  cluster_id           = var.name
  engine               = "redis"
  engine_version       = "7.1"
  node_type            = var.cache_node_type
  num_cache_nodes      = 1
  parameter_group_name = "default.redis7"
  port                 = 6379
  subnet_group_name    = aws_elasticache_subnet_group.this.name
  security_group_ids   = [aws_security_group.cache.id]
}

# --- S3 вместо minio: доступ по роли задач, без ключей ---
resource "aws_s3_bucket" "media" {
  bucket        = "${var.name}-media-${data.aws_caller_identity.me.account_id}-${var.region}"
  force_destroy = false
}

resource "aws_s3_bucket_public_access_block" "media" {
  bucket                  = aws_s3_bucket.media.id
  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

resource "aws_s3_bucket_server_side_encryption_configuration" "media" {
  bucket = aws_s3_bucket.media.id
  rule {
    apply_server_side_encryption_by_default { sse_algorithm = "AES256" }
  }
}

data "aws_iam_policy_document" "media_rw" {
  statement {
    actions   = ["s3:GetObject", "s3:PutObject", "s3:DeleteObject"]
    resources = ["${aws_s3_bucket.media.arn}/*"]
  }
  statement {
    actions   = ["s3:ListBucket", "s3:GetBucketLocation"]
    resources = [aws_s3_bucket.media.arn]
  }
}

resource "aws_iam_policy" "media_rw" {
  name_prefix = "${var.name}-media-rw-"
  policy      = data.aws_iam_policy_document.media_rw.json
}

# --- Секреты приложения (то, что `make generate-env` кладёт в .env) ---
resource "random_password" "db" {
  length  = 32
  special = false
}

resource "random_password" "tunnel_auth" {
  length  = 64
  special = false
}

resource "random_password" "secret_key" {
  length  = 50
  special = false
}

resource "random_password" "admin" {
  length  = 20
  special = false
}

resource "random_password" "tunnel_dashboard" {
  length  = 20
  special = false
}

resource "tls_private_key" "jwt" {
  algorithm = "RSA"
  rsa_bits  = 2048
}

resource "aws_secretsmanager_secret" "app" {
  name_prefix             = "${var.name}/app-"
  recovery_window_in_days = 0
}

resource "aws_secretsmanager_secret_version" "app" {
  secret_id = aws_secretsmanager_secret.app.id
  secret_string = jsonencode({
    SECRET_KEY                = random_password.secret_key.result
    JWT_PRIVATE_KEY           = tls_private_key.jwt.private_key_pem
    JWT_PUBLIC_KEY            = tls_private_key.jwt.public_key_pem
    ADMIN_PASSWORD            = random_password.admin.result
    TUNNEL_DASHBOARD_PASSWORD = random_password.tunnel_dashboard.result
    TUNNEL_AUTH_TOKEN         = random_password.tunnel_auth.result
    # как Makefile: точки домена экранированы для HostRegexp
    TUNNEL_DASHBOARD_URL  = "http://admin:${random_password.tunnel_dashboard.result}@tunnel.${local.ns}:7501"
    ABSOLUTE_SERVER_REGEX = replace(var.domain, ".", "\\.")
    # серверный сертификат Traefik для agent.* (NLB пропускает TLS насквозь, ACM-сертификат туда не выдать)
    AGENT_TLS_CERT = local.agent_tls_cert
    AGENT_TLS_KEY  = local.agent_tls_key
    DATABASE_URL   = "postgres://${var.db_username}:${random_password.db.result}@${aws_db_instance.this.address}:${aws_db_instance.this.port}/${var.db_name}"
  })
}
