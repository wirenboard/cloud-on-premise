# Рендер user-data для CloudFormation: тот же модуль, что у Terraform, значения приходят из -var.
# build.sh подаёт метки ${Domain} и т. п.; тест подаёт настоящие значения и сравнивает.
variable "domain" { type = string }
variable "admin_email" { type = string }
variable "stack_name" { type = string }
variable "zone_id" { type = string }
variable "region" { type = string }
variable "tls_mode" {
  type    = string
  default = "letsencrypt-dns" # build.sh заменяет строку TLS_MODE на метку ${TlsMode}
}

module "ud" {
  source            = "../../terraform/modules/user-data"
  absolute_server   = var.domain
  admin_email       = var.admin_email
  # пароль генерирует сама ВМ (правило AWS Marketplace) и кладёт в SSM Parameter Store по пути стека
  admin_password_mode     = "generate"
  admin_password_ssm_path = "/onprem/${var.stack_name}/admin-password"
  status_ssm_path         = "/onprem/${var.stack_name}/status"
  tls_mode          = var.tls_mode
  acme_email        = var.admin_email
  acme_dns_provider = "route53"
  acme_env          = { AWS_REGION = var.region, AWS_HOSTED_ZONE_ID = var.zone_id }
}
output "user_data" {
  value     = module.ud.user_data
  sensitive = true
}
