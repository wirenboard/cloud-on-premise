# Слой 3. Вычисления: ECS Fargate, роли, Cloud Map, логи, определения задач по docker-compose.yml.
# Порядок запуска (compose depends_on) — через depends_on Terraform + wait_for_steady_state у backend:
# образ backend сам мигрирует базу при старте, остальные сервисы ждут, пока он станет здоровым (ECS-healthcheck).

locals {
  ns    = "${var.name}.local"
  image = "ghcr.io/wirenboard/on-premise"
  admin = coalesce(var.admin_email, "admin@${var.domain}")
  fqdn  = { for s in ["backend", "tunnel", "tunnel-webhooks-backend", "webssh", "tunnel-auth", "agent-backend"] : s => "${s}.${local.ns}" }
  redis = "redis://${aws_elasticache_cluster.this.cache_nodes[0].address}:6379"

  # Общий блок окружения compose (x-backend-common-env) без TIMESCALE_PRIMARY_DB_URL: метрики выключены,
  # переменная необязательна (Q7.5a). Секреты — отдельно, ниже.
  backend_env = merge({
    EMAIL_ENABLED                                              = "False"
    EMAIL_PORT                                                 = "587"
    EMAIL_USE_TLS                                              = "True"
    EMAIL_USE_SSL                                              = "False"
    EMAIL_TIMEOUT                                              = "10"
    CACHALOT_ENABLED                                           = "false"
    CELERY_BROKER_URL                                          = "${local.redis}/0"
    CELERY_RESULT_BACKEND                                      = "${local.redis}/0"
    CACHE_URL                                                  = "${local.redis}/1"
    TIMESCALE_MQTT_METRICS_MEASUREMENT_NAME                    = "mqtt_metrics"
    TIMESCALE_MQTT_METRICS_READABLE_VIEW_NAME                  = "mqtt_metrics_readable"
    TIMESCALE_DEFAULT_RETENTION_DAYS                           = "30"
    TIMESCALE_MAX_HOST_RETENTION_DAYS                          = "30"
    TIMESCALE_VIEWS_READER_STATEMENT_TIMEOUT                   = "15s"
    TIMESCALE_VIEWS_READER_IDLE_IN_TRANSACTION_SESSION_TIMEOUT = "30s"
    TIMESCALE_VIEWS_READER_LOCK_TIMEOUT                        = "5s"
    TIMESCALE_VIEWS_READER_WORK_MEM_MB                         = "32"
    METRICS_AGENT_URL                                          = "https://metrics-ingest.${var.domain}/metrics"
    METRICS_COLLECTOR_RATELIMIT_AVERAGE                        = "6"
    METRICS_COLLECTOR_RATELIMIT_PERIOD_S                       = "60"
    METRICS_COLLECTOR_MAX_REQUEST_BYTES                        = "204800"
    GRAFANA_USER_URL                                           = "https://metrics.${var.domain}"
    GRAFANA_URL                                                = "https://metrics.${var.domain}"
    GRAFANA_ADMIN_MANAGEMENT_URL                               = "http://grafana_admin:unused@clients-grafana.${local.ns}:3000"
    GRAFANA_UPSTREAM_URL                                       = "http://clients-grafana.${local.ns}:3000"
    MAX_NEW_CONTROLLER_CONNECTIONS_PER_DAY                     = "160"
    TUNNEL_AGENT_PORT                                          = tostring(var.tunnel_port)
    ABSOLUTE_URL                                               = "https://${var.domain}"
    BACKEND_APP_URL                                            = "https://app.${var.domain}"
    BACKEND_AGENT_URL                                          = "https://agent.${var.domain}"
    TUNNEL_AGENT_URL                                           = "https://tunnel.${var.domain}"
    TUNNEL_REDIRECT_SSH_MAIN_URL                               = "https://ssh.${var.domain}"
    TUNNEL_REDIRECT_HTTP_MAIN_URL                              = "https://http.${var.domain}"
    TUNNEL_UPSTREAM                                            = local.fqdn["tunnel"]
    GEOIP_CITY_DB_PATH                                         = "/data/geoip/dbip-city-lite.mmdb"
    ADMIN_EMAIL                                                = local.admin
    ADMIN_USERNAME                                             = local.admin
    # S3 по роли задачи: ключи пустые, endpoint явный (Q7.5a, п. 2)
    AWS_ACCESS_KEY_ID       = ""
    AWS_SECRET_ACCESS_KEY   = ""
    AWS_S3_ENDPOINT_URL     = "https://s3.${var.region}.amazonaws.com"
    AWS_STORAGE_BUCKET_NAME = aws_s3_bucket.media.id
    AWS_S3_REGION_NAME      = var.region
  }, var.extra_env)

  backend_secrets = {
    SECRET_KEY                = "SECRET_KEY"
    JWT_PRIVATE_KEY           = "JWT_PRIVATE_KEY"
    JWT_PUBLIC_KEY            = "JWT_PUBLIC_KEY"
    DATABASE_URL              = "DATABASE_URL"
    ADMIN_PASSWORD            = "ADMIN_PASSWORD"
    TUNNEL_AGENT_GLOBAL_TOKEN = "TUNNEL_AUTH_TOKEN"
    TUNNEL_DASHBOARD_URL      = "TUNNEL_DASHBOARD_URL"
  }

  backend_health = {
    command     = ["CMD-SHELL", "curl -f http://localhost:8000/api/v1/healthchecks/db/ || exit 1"]
    interval    = 10
    timeout     = 3
    retries     = 3
    startPeriod = 90
  }

  # Сервисы. cpu/memory — Fargate-сочетания; port — порт контейнера (и запись Cloud Map);
  # count: у scheduler ровно 1 (celery beat не должен дублироваться).
  services = merge({
    backend = {
      image   = "wbc-backend", cpu = 512, memory = 1024, port = 8000, env = local.backend_env,
      secrets = local.backend_secrets, health = local.backend_health
    }
    "tunnel-webhooks-backend" = {
      image   = "wbc-backend", cpu = 256, memory = 1024, port = 8000, env = local.backend_env,
      secrets = local.backend_secrets, health = local.backend_health
    }
    # Q7.7c-2: 256/512 не хватило — на живом стенде память 99 %, CPU 100 %, воркеры убивались, запрос агента шёл >1 мин
    "agent-backend" = {
      image   = "wbc-agent-backend", cpu = 512, memory = 1024, port = 8000, env = local.backend_env,
      secrets = local.backend_secrets, health = null
    }
    worker = {
      image   = "wbc-worker", cpu = 512, memory = 1024, port = null,
      env     = merge(local.backend_env, { QUEUE = "default_queue", CONCURRENCY = "4", SOFT_TIME_LIMIT = "120" }),
      secrets = local.backend_secrets, health = null
    }
    "worker-email" = {
      image   = "wbc-worker", cpu = 256, memory = 512, port = null,
      env     = merge(local.backend_env, { QUEUE = "email_queue", CONCURRENCY = "2", SOFT_TIME_LIMIT = "120" }),
      secrets = local.backend_secrets, health = null
    }
    scheduler = {
      image   = "wbc-scheduler", cpu = 256, memory = 512, port = null,
      env     = merge(local.backend_env, { GRAFANA_DEFAULT_DASHBOARD_UPDATE_PARALLELISM = "12" }),
      secrets = local.backend_secrets, health = null
    }
    frontend = {
      image = "wbc-frontend", cpu = 256, memory = 512, port = 3000,
      env = {
        BACKEND_APP_URL        = "http://${local.fqdn["backend"]}:8000/"
        FOOTER_LINKS           = "[{\"url\": \"https://wirenboard.com/\", \"caption\": \"mainSiteLink\"}]"
        FOOTER_TRANSLATIONS_RU = "{\"mainSiteLink\":\"Сайт компании Wiren Board\"}"
        FOOTER_TRANSLATIONS_EN = "{\"mainSiteLink\":\"Wiren Board website\"}"
        SERVICE_NAME           = "Wiren Board Cloud"
        SERVICE_DOCS_URL       = "https://wirenboard.com/wiki/Wiren_Board_Cloud"
        SERVICE_DOCS_URL_EN    = "https://wirenboard.com/wiki/Wiren_Board_Cloud/en"
      }
      secrets = {}
      health = {
        command  = ["CMD-SHELL", "wget -qO- http://127.0.0.1:3000/__health >/dev/null || exit 1"]
        interval = 10, timeout = 3, retries = 6, startPeriod = 45
      }
    }
    webssh = {
      image = "wbc-webssh", cpu = 256, memory = 512, port = 8888,
      env = {
        REDIS_URL    = "${local.redis}/1"
        SERVICE_NAME = "Wiren Board Cloud"
        ABSOLUTE_URL = "https://${var.domain}"
      }
      secrets = {}, health = null
    }
    tunnel = {
      image = "wbc-tunnel", cpu = 256, memory = 512, port = var.tunnel_port,
      env = {
        FRP_WEBHOOK_ADDRESS = "${local.fqdn["tunnel-webhooks-backend"]}:8000"
        FRP_TUNNELING_PORT  = tostring(var.tunnel_port)
        FRP_DASHBOARD_PORT  = "7501"
        FRP_DASHBOARD_USER  = "admin"
      }
      secrets = { FRP_AUTH_TOKEN = "TUNNEL_AUTH_TOKEN", FRP_DASHBOARD_PASSWORD = "TUNNEL_DASHBOARD_PASSWORD" }
      health  = null
    }
    # Traefik только для agent.*: NLB отдаёт TCP 443 насквозь, mTLS (check-ca) проверяет он, как в compose (Q7.5d).
    "agent-proxy" = {
      image_full = "traefik:3.6.2", image = null, cpu = 256, memory = 512, port = 443,
      env = {
        DYN_CONF = local.agent_traefik_conf
        CA_PEM   = join("\n", compact([trimspace(var.agent_client_ca_pem != "" ? var.agent_client_ca_pem : file("${path.module}/../../../traefik/WirenBoard_Root_CA.crt")), trimspace(var.agent_extra_client_ca_pem)]))
      }
      secrets = { AGENT_TLS_CERT = "AGENT_TLS_CERT", AGENT_TLS_KEY = "AGENT_TLS_KEY" }
      health  = null
      entry   = ["/bin/sh", "-c"]
      cmd = [join(" ", [
        "mkdir -p /dyn /certs",
        "&& printf '%s\\n' \"$DYN_CONF\" > /dyn/dyn.toml",
        "&& printf '%s\\n' \"$CA_PEM\" > /certs/ca.crt",
        "&& printf '%s\\n' \"$AGENT_TLS_CERT\" > /certs/fullchain.pem",
        "&& printf '%s\\n' \"$AGENT_TLS_KEY\" > /certs/privkey.pem",
        "&& exec traefik --entrypoints.websecure.address=:443",
        "--entrypoints.websecure.transport.respondingTimeouts.readTimeout=3600s",
        "--providers.file.directory=/dyn --log.level=INFO --accesslog=false",
      ])]
    }
    "tunnel-auth" = {
      image = "wbc-tunnel-auth", cpu = 256, memory = 512, port = 8000,
      env = {
        TUNNEL_UPSTREAM             = local.fqdn["tunnel"]
        WEBSSH_UPSTREAM             = "${local.fqdn["webssh"]}:8888"
        BACKEND_APP_UPSTREAM        = "${local.fqdn["backend"]}:8000"
        CLOUD_ABSOLUTE_URL          = "https://${var.domain}"
        BACKEND_APP_PUBLIC_KEY_PATH = "/backend_app_public_key.pem"
        SERVICE_PROTOCOLS_REGEX     = "ssh|http"
        TUNNEL_APPS_DOMAIN          = "apps.${var.domain}"
      }
      secrets = { CLOUD_ABSOLUTE_SERVER_NAME_REGEX = "ABSOLUTE_SERVER_REGEX", JWT_PUBLIC_KEY = "JWT_PUBLIC_KEY" }
      health  = null
      # файл ключа (в compose — том ./jwt/public.pem) пишется из секрета перед запуском nginx
      entry = ["/bin/sh", "-c"]
      # + шаблон nginx жёстко содержит resolver 127.0.0.11 (docker-DNS compose; в Fargate его нет — 7c-9: `could not be
      # resolved`, туннель-прокси отвечал 302 на _proxy_error). Подставляем DNS VPC из resolv.conf.
      cmd = [join(" ", [
        "printf '%s\\n' \"$JWT_PUBLIC_KEY\" > /backend_app_public_key.pem",
        "&& sed -i \"s/resolver 127.0.0.11;/resolver $(awk '/^nameserver/{print $2; exit}' /etc/resolv.conf);/\" /etc/nginx/templates/default.conf.template",
        "&& exec /docker-entrypoint.sh nginx -g 'daemon off;'",
      ])]
    }
  })

  registered = toset([for k, v in local.services : k if v.port != null])
}

check "metrics_not_in_layer3" {
  assert {
    condition     = !var.enable_metrics
    error_message = "enable_metrics=true: timescale/telegraf/worker-metrics/clients-grafana в модуле не реализованы (Q7.3(б,в))."
  }
}

# --- Логи: короткое хранение ---
resource "aws_cloudwatch_log_group" "this" {
  name              = "/${var.name}"
  retention_in_days = var.log_retention_days
}

# --- Cloud Map: внутренние имена вместо сети compose ---
resource "aws_service_discovery_private_dns_namespace" "this" {
  name = local.ns
  vpc  = aws_vpc.this.id
}

resource "aws_service_discovery_service" "this" {
  for_each = local.registered
  name     = each.key
  dns_config {
    namespace_id   = aws_service_discovery_private_dns_namespace.this.id
    routing_policy = "MULTIVALUE"
    dns_records {
      type = "A"
      ttl  = 10
    }
  }
}

# --- Роли ---
data "aws_iam_policy_document" "ecs_assume" {
  statement {
    actions = ["sts:AssumeRole"]
    principals {
      type        = "Service"
      identifiers = ["ecs-tasks.amazonaws.com"]
    }
  }
}

resource "aws_iam_role" "execution" {
  name_prefix        = "${var.name}-exec-"
  assume_role_policy = data.aws_iam_policy_document.ecs_assume.json
}

resource "aws_iam_role_policy_attachment" "execution" {
  role       = aws_iam_role.execution.name
  policy_arn = "arn:aws:iam::aws:policy/service-role/AmazonECSTaskExecutionRolePolicy"
}

data "aws_iam_policy_document" "execution_secrets" {
  statement {
    actions   = ["secretsmanager:GetSecretValue"]
    resources = [aws_secretsmanager_secret.app.arn]
  }
}

resource "aws_iam_role_policy" "execution_secrets" {
  name   = "app-secret"
  role   = aws_iam_role.execution.id
  policy = data.aws_iam_policy_document.execution_secrets.json
}

# Роль самих задач: только доступ к бакету media (вместо ключей minio).
resource "aws_iam_role" "task" {
  name_prefix        = "${var.name}-task-"
  assume_role_policy = data.aws_iam_policy_document.ecs_assume.json
}

resource "aws_iam_role_policy_attachment" "task_media" {
  role       = aws_iam_role.task.name
  policy_arn = aws_iam_policy.media_rw.arn
}

# --- Кластер, определения задач, сервисы ---
resource "aws_ecs_cluster" "this" {
  name = var.name
}

resource "aws_ecs_task_definition" "this" {
  for_each                 = local.services
  family                   = "${var.name}-${each.key}"
  requires_compatibilities = ["FARGATE"]
  network_mode             = "awsvpc"
  cpu                      = each.value.cpu
  memory                   = each.value.memory
  execution_role_arn       = aws_iam_role.execution.arn
  task_role_arn            = aws_iam_role.task.arn
  runtime_platform {
    operating_system_family = "LINUX"
    cpu_architecture        = "X86_64" # образы ghcr — только amd64 (Q7.5a)
  }
  container_definitions = jsonencode([merge({
    name         = each.key
    image        = try(each.value.image_full, null) != null ? each.value.image_full : "${local.image}/${each.value.image}:${var.onprem_version}"
    essential    = true
    environment  = [for k, v in each.value.env : { name = k, value = v }]
    secrets      = [for k, v in each.value.secrets : { name = k, valueFrom = "${aws_secretsmanager_secret.app.arn}:${v}::" }]
    portMappings = each.value.port == null ? [] : [{ containerPort = each.value.port, protocol = "tcp" }]
    logConfiguration = {
      logDriver = "awslogs"
      options = {
        awslogs-group         = aws_cloudwatch_log_group.this.name
        awslogs-region        = var.region
        awslogs-stream-prefix = each.key
      }
    }
    },
    each.value.health == null ? {} : { healthCheck = each.value.health },
    try(each.value.entry, null) == null ? {} : { entryPoint = each.value.entry, command = each.value.cmd },
  )])
}

# Три яруса запуска (compose depends_on): backend (мигрирует базу) → остальные → tunnel-зависимые.
# wait_for_healthy: ECS-healthcheck backend и webhooks-backend проходит до запуска следующего яруса.
locals {
  tier = {
    backend   = 0, "tunnel-webhooks-backend" = 1, "agent-backend" = 1, worker = 1, "worker-email" = 1,
    scheduler = 1, frontend = 1, "agent-proxy" = 1, tunnel = 2, webssh = 2, "tunnel-auth" = 2,
  }
  svc = { for k, v in local.services : k => {
    task_definition  = aws_ecs_task_definition.this[k].arn
    registry_arn     = contains(local.registered, k) ? aws_service_discovery_service.this[k].arn : ""
    min_healthy      = k == "scheduler" ? 0 : 100 # celery beat — ровно один: старый останавливается до нового
    max_percent      = k == "scheduler" ? 100 : 200
    wait_for_healthy = contains(["backend", "tunnel-webhooks-backend"], k)
    lb               = lookup(local.lb_targets, k, [])
  } }
}

module "tier0" {
  source          = "./service"
  services        = { for k, v in local.svc : k => v if local.tier[k] == 0 }
  cluster         = aws_ecs_cluster.this.id
  subnets         = aws_subnet.public[*].id
  security_groups = [aws_security_group.app.id]
  depends_on      = [aws_db_instance.this, aws_elasticache_cluster.this, aws_secretsmanager_secret_version.app, aws_iam_role_policy.execution_secrets, aws_iam_role_policy_attachment.execution, aws_iam_role_policy_attachment.task_media, aws_lb_listener.alb, aws_lb_listener.nlb]
}

module "tier1" {
  source          = "./service"
  services        = { for k, v in local.svc : k => v if local.tier[k] == 1 }
  cluster         = aws_ecs_cluster.this.id
  subnets         = aws_subnet.public[*].id
  security_groups = [aws_security_group.app.id]
  depends_on      = [module.tier0, aws_lb_listener.alb, aws_lb_listener.nlb]
}

module "tier2" {
  source          = "./service"
  services        = { for k, v in local.svc : k => v if local.tier[k] == 2 }
  cluster         = aws_ecs_cluster.this.id
  subnets         = aws_subnet.public[*].id
  security_groups = [aws_security_group.app.id]
  depends_on      = [module.tier1, aws_lb_listener.alb, aws_lb_listener.nlb]
}
