# Рендер user-data для CloudFormation: тот же модуль, что у Terraform, значения приходят из -var.
# build.sh подаёт метки ${Domain} и т. п.; тест подаёт настоящие значения и сравнивает.
variable "domain" { type = string }
variable "admin_email" { type = string }
variable "admin_password" {
  type      = string
  sensitive = true
}
variable "zone_id" { type = string }
variable "region" { type = string }

module "ud" {
  source            = "../../terraform/modules/user-data"
  absolute_server   = var.domain
  admin_email       = var.admin_email
  admin_password    = var.admin_password
  acme_email        = var.admin_email
  acme_dns_provider = "route53"
  acme_env          = { AWS_REGION = var.region, AWS_HOSTED_ZONE_ID = var.zone_id }
}
output "user_data" {
  value     = module.ud.user_data
  sensitive = true
}
