variable "absolute_server" { type = string }
variable "admin_email" { type = string }
variable "admin_password" {
  description = "Пароль администратора; в режиме generate пустой (пароль придумывает ВМ)"
  type        = string
  default     = ""
  sensitive   = true
}
variable "admin_password_mode" {
  description = "given — пароль из admin_password (Terraform); generate — ВМ генерирует (CloudFormation / AWS Marketplace)"
  type        = string
  default     = "given"
  validation {
    condition     = contains(["given", "generate"], var.admin_password_mode)
    error_message = "admin_password_mode: given | generate."
  }
}
variable "admin_password_ssm_path" {
  description = "Путь параметра SSM Parameter Store (SecureString) для сгенерированного пароля; пусто — только файл на ВМ"
  type        = string
  default     = ""
}
variable "status_ssm_path" {
  description = "Путь параметра SSM (String) для состояния установки (waiting-dns-delegation / installing / running / failed); пусто — только файл на ВМ"
  type        = string
  default     = ""
}
variable "dns_wait_hours" {
  description = "Сколько часов ждать делегирования домена перед выпуском сертификата (0 — не ждать)"
  type        = number
  default     = 72
  validation {
    condition     = var.dns_wait_hours >= 0 && var.dns_wait_hours <= 720 && floor(var.dns_wait_hours) == var.dns_wait_hours
    error_message = "dns_wait_hours: целое от 0 до 720."
  }
}
variable "onprem_version" {
  type    = string
  default = "v2.0.1"
}
variable "onprem_repo_url" {
  type    = string
  default = "https://github.com/wirenboard/cloud-on-premise.git"
}
variable "tls_mode" {
  type    = string
  default = "letsencrypt-dns"
  validation {
    condition     = contains(["letsencrypt-dns", "self-signed", "provided", "none"], var.tls_mode)
    error_message = "tls_mode: letsencrypt-dns | self-signed | provided | none."
  }
}
variable "acme_email" {
  type    = string
  default = ""
}
variable "acme_dns_provider" {
  type    = string
  default = ""
}
variable "acme_env" {
  type      = map(string)
  default   = {}
  sensitive = true
}
variable "tls_fullchain_pem" {
  type    = string
  default = ""
}
variable "tls_privkey_pem" {
  type      = string
  default   = ""
  sensitive = true
}
variable "data_device" {
  type    = string
  default = "auto"
}
variable "email_enabled" {
  type    = bool
  default = false
}
variable "email_settings" {
  description = "EMAIL_HOST, EMAIL_PORT, EMAIL_HOST_USER, EMAIL_HOST_PASSWORD, EMAIL_NOTIFICATIONS_FROM, EMAIL_USE_TLS"
  type        = map(string)
  default     = {}
  sensitive   = true
}
variable "extra_env" {
  description = "Дополнительные переменные .env (например WORKER_CONCURRENCY)"
  type        = map(string)
  default     = {}
}
