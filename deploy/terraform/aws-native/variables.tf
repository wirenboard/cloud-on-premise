variable "region" {
  type    = string
  default = "eu-central-1"
}

variable "name" {
  description = "Префикс имён ресурсов."
  type        = string
  default     = "wb-onprem"
}

variable "domain" {
  description = "Публичный хост облака (ABSOLUTE_SERVER), например cloud.example.com."
  type        = string
}

variable "onprem_version" {
  description = "Тег образов ghcr.io/wirenboard/on-premise (слой 3)."
  type        = string
  default     = "2.0.1"
}

variable "enable_metrics" {
  description = "Метрики (timescale, telegraf, worker-metrics, clients-grafana). Выключены: см. ONPREM_TERRAFORM.md, Q7.3(б)."
  type        = bool
  default     = false
}

variable "vpc_cidr" {
  type    = string
  default = "10.42.0.0/16"
}

variable "tunnel_port" {
  type    = number
  default = 7107
}

variable "tunnel_allowed_cidrs" {
  description = "Кто может подключаться к туннелю контроллеров (NLB, TCP)."
  type        = list(string)
  default     = ["0.0.0.0/0"]
}

variable "db_instance_class" {
  type    = string
  default = "db.t4g.micro"
}

variable "db_allocated_storage" {
  type    = number
  default = 20
}

variable "db_name" {
  type    = string
  default = "onprem"
}

variable "db_username" {
  type    = string
  default = "onprem"
}

variable "cache_node_type" {
  type    = string
  default = "cache.t4g.micro"
}

variable "tags" {
  type    = map(string)
  default = { project = "wb-onprem-tf" }
}

variable "admin_email" {
  description = "Email администратора (он же логин). По умолчанию admin@<domain>."
  type        = string
  default     = null
}

variable "log_retention_days" {
  type    = number
  default = 3
}

variable "extra_env" {
  description = "Доп. переменные общего окружения бэкенда (например SMTP: EMAIL_ENABLED=True, EMAIL_HOST, ...)."
  type        = map(string)
  default     = {}
}

variable "route53_zone_id" {
  description = "Зона Route 53 с доменом. Пусто — записи DNS и проверку ACM делаете вручную (см. output dns_records_manual)."
  type        = string
  default     = ""
}

variable "certificate_arn" {
  description = "Готовый ACM-сертификат для ALB (домен, *.домен, *.ssh/http/apps.домен). Пусто — модуль заказывает свой."
  type        = string
  default     = ""
}

variable "agent_client_ca_pem" {
  description = "CA, которой подписаны сертификаты контроллеров (check-ca в agent-proxy). Пусто — корневой CA Wiren Board из репозитория."
  type        = string
  default     = ""
}

variable "agent_extra_client_ca_pem" {
  description = "Дополнительные корни, которым доверяет check-ca, В ДОПОЛНЕНИЕ к основному (например, CA симулятора для проверки). Склеиваются в один ca.crt."
  type        = string
  default     = ""
}

variable "agent_tls_cert_pem" {
  description = "Цепочка сертификата для agent.<домен> (Traefik за NLB). Пусто — самоподписанный (контроллеры его не примут)."
  type        = string
  default     = ""
  sensitive   = true
}

variable "agent_tls_key_pem" {
  type      = string
  default   = ""
  sensitive = true
}

variable "agent_allowed_cidrs" {
  description = "Кто может подключаться к agent.<домен>:443 (NLB, mTLS проверяет Traefik)."
  type        = list(string)
  default     = ["0.0.0.0/0"]
}
