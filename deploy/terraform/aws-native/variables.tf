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
