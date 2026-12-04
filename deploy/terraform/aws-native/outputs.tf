output "vpc_id" { value = aws_vpc.this.id }
output "subnet_ids" { value = aws_subnet.public[*].id }
output "sg_alb" { value = aws_security_group.alb.id }
output "sg_app" { value = aws_security_group.app.id }
output "db_address" { value = aws_db_instance.this.address }
output "redis_address" { value = aws_elasticache_cluster.this.cache_nodes[0].address }
output "media_bucket" { value = aws_s3_bucket.media.id }
output "media_policy_arn" { value = aws_iam_policy.media_rw.arn }
output "app_secret_arn" { value = aws_secretsmanager_secret.app.arn }

# Параметры, которые читает слой 3 (вычисления); выведены, чтобы они были видны в `output`.
output "enable_metrics" { value = var.enable_metrics }
output "onprem_version" { value = var.onprem_version }
output "app_host" { value = var.domain }

output "alb_dns_name" { value = aws_lb.alb.dns_name }
output "nlb_dns_name" { value = aws_lb.nlb.dns_name }

# Без Route 53: что создать вручную (CNAME на ALB / NLB). Проверка ACM — записи из консоли ACM или `aws acm describe-certificate`.
output "dns_records_manual" {
  value = {
    note         = var.route53_zone_id != "" ? "записи создаёт модуль" : "apex-домен как CNAME нельзя в большинстве DNS — используйте ALIAS/ANAME или поддомен"
    CNAME_to_alb = var.route53_zone_id != "" ? [] : [var.domain, "app.${var.domain}", "ssh.${var.domain}", "*.ssh.${var.domain}", "http.${var.domain}", "*.http.${var.domain}", "apps.${var.domain}", "*.apps.${var.domain}"]
    CNAME_to_nlb = var.route53_zone_id != "" ? [] : ["agent.${var.domain}", "tunnel.${var.domain}"]
    alb          = aws_lb.alb.dns_name
    nlb          = aws_lb.nlb.dns_name
  }
}
