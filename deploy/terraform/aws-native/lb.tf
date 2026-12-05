# Слой 4. Вход: ALB (HTTPS, ACM) для браузерных хостов и NLB (TCP) для туннеля frp и для agent.* (mTLS ведёт Traefik).
# Что куда — как в traefik-метках docker-compose.yml. Подробности и причины — ONPREM_TERRAFORM.md, Q7.5d.

locals {
  zone           = var.route53_zone_id != ""
  own_cert       = var.certificate_arn == ""
  cert_arn       = local.own_cert ? aws_acm_certificate_validation.alb[0].certificate_arn : var.certificate_arn
  own_agent      = var.agent_tls_cert_pem == ""
  agent_host     = "agent.${var.domain}"
  agent_tls_cert = local.own_agent ? tls_self_signed_cert.agent[0].cert_pem : var.agent_tls_cert_pem
  agent_tls_key  = local.own_agent ? tls_private_key.agent[0].private_key_pem : var.agent_tls_key_pem

  # динамическая конфигурация Traefik = traefik-check-ca.toml + метки agent_backend из compose
  agent_traefik_conf = <<-EOT
    [tls.options.check-ca.clientAuth]
      caFiles = ["/certs/ca.crt"]
      clientAuthType = "RequireAndVerifyClientCert"
    [[tls.certificates]]
      certFile = "/certs/fullchain.pem"
      keyFile = "/certs/privkey.pem"
    [http.routers.agent_backend]
      rule = "Host(`${local.agent_host}`) && PathPrefix(`/api-agent/`)"
      entryPoints = ["websecure"]
      service = "agent_backend"
      middlewares = ["agent_backend_check_ca"]
      [http.routers.agent_backend.tls]
        options = "check-ca"
    [http.middlewares.agent_backend_check_ca.passTLSClientCert]
      pem = false
      [http.middlewares.agent_backend_check_ca.passTLSClientCert.info.subject]
        commonName = true
    [[http.services.agent_backend.loadBalancer.servers]]
      url = "http://${local.fqdn["agent-backend"]}:8000"
  EOT

  # цели (target group) на сервис ECS
  lb_targets = {
    backend       = [{ target_group_arn = aws_lb_target_group.alb["backend"].arn, container_name = "backend", container_port = 8000 }]
    frontend      = [{ target_group_arn = aws_lb_target_group.alb["frontend"].arn, container_name = "frontend", container_port = 3000 }]
    "tunnel-auth" = [{ target_group_arn = aws_lb_target_group.alb["tunnel-auth"].arn, container_name = "tunnel-auth", container_port = 8000 }]
    tunnel        = [{ target_group_arn = aws_lb_target_group.nlb["tunnel"].arn, container_name = "tunnel", container_port = var.tunnel_port }]
    "agent-proxy" = [{ target_group_arn = aws_lb_target_group.nlb["agent"].arn, container_name = "agent-proxy", container_port = 443 }]
  }

  alb_groups = {
    backend     = { port = 8000, path = "/api/v1/healthchecks/db/", ok = "200-499" } # Host=IP цели может не пройти ALLOWED_HOSTS
    frontend    = { port = 3000, path = "/__health", ok = "200" }
    tunnel-auth = { port = 8000, path = "/", ok = "200-499" }
  }
  tunnel_hosts = {
    ssh  = ["ssh.${var.domain}", "*.ssh.${var.domain}"]
    http = ["http.${var.domain}", "*.http.${var.domain}"]
    apps = ["apps.${var.domain}", "*.apps.${var.domain}"]
  }
}

# --- Сертификат agent.* для Traefik (если свой не передан): самоподписанный, только чтобы стенд поднялся ---
resource "tls_private_key" "agent" {
  count     = local.own_agent ? 1 : 0
  algorithm = "RSA"
  rsa_bits  = 2048
}

resource "tls_self_signed_cert" "agent" {
  count                 = local.own_agent ? 1 : 0
  private_key_pem       = tls_private_key.agent[0].private_key_pem
  dns_names             = [local.agent_host]
  validity_period_hours = 24 * 365
  allowed_uses          = ["key_encipherment", "digital_signature", "server_auth"]
  subject { common_name = local.agent_host }
}

# --- ACM для ALB ---
resource "aws_acm_certificate" "alb" {
  count                     = local.own_cert ? 1 : 0
  domain_name               = var.domain
  subject_alternative_names = ["*.${var.domain}", "*.ssh.${var.domain}", "*.http.${var.domain}", "*.apps.${var.domain}"]
  validation_method         = "DNS"
  lifecycle { create_before_destroy = true }
}

resource "aws_route53_record" "acm" {
  # ключ — домен проверки; у *.d и d запись проверки одна и та же, allow_overwrite это допускает
  for_each        = local.own_cert && local.zone ? { for o in aws_acm_certificate.alb[0].domain_validation_options : o.domain_name => o } : {}
  zone_id         = var.route53_zone_id
  name            = each.value.resource_record_name
  type            = each.value.resource_record_type
  records         = [each.value.resource_record_value]
  ttl             = 60
  allow_overwrite = true
}

# Без зоны Route 53 это ожидание длится, пока вы вручную не добавите записи из output dns_records_manual.
resource "aws_acm_certificate_validation" "alb" {
  count                   = local.own_cert ? 1 : 0
  certificate_arn         = aws_acm_certificate.alb[0].arn
  validation_record_fqdns = local.zone ? [for r in aws_route53_record.acm : r.fqdn] : null
  timeouts { create = "45m" }
}

# --- ALB ---
resource "aws_lb" "alb" {
  name_prefix        = "wbo-"
  load_balancer_type = "application"
  subnets            = aws_subnet.public[*].id
  security_groups    = [aws_security_group.alb.id]
  idle_timeout       = 3600 # туннели и веб-сокеты (в Traefik compose readTimeout 3600s)
}

resource "aws_lb_target_group" "alb" {
  for_each             = local.alb_groups
  name_prefix          = "wbo-"
  vpc_id               = aws_vpc.this.id
  port                 = each.value.port
  protocol             = "HTTP"
  target_type          = "ip"
  deregistration_delay = 30
  health_check {
    path     = each.value.path
    matcher  = each.value.ok
    interval = 15
  }
  lifecycle { create_before_destroy = true }
}

resource "aws_lb_listener" "alb" {
  load_balancer_arn = aws_lb.alb.arn
  port              = 443
  protocol          = "HTTPS"
  ssl_policy        = "ELBSecurityPolicy-TLS13-1-2-2021-06"
  certificate_arn   = local.cert_arn
  default_action {
    type = "fixed-response"
    fixed_response {
      content_type = "text/plain"
      message_body = "not found"
      status_code  = "404"
    }
  }
}

# backend: /static/ на основном хосте, /admin/ /static/ /silk/ на app.*
resource "aws_lb_listener_rule" "backend_app" {
  listener_arn = aws_lb_listener.alb.arn
  priority     = 10
  action {
    type             = "forward"
    target_group_arn = aws_lb_target_group.alb["backend"].arn
  }
  condition {
    host_header { values = ["app.${var.domain}"] }
  }
  condition {
    path_pattern { values = ["/admin/*", "/static/*", "/silk/*"] }
  }
}

resource "aws_lb_listener_rule" "backend_static" {
  listener_arn = aws_lb_listener.alb.arn
  priority     = 11
  action {
    type             = "forward"
    target_group_arn = aws_lb_target_group.alb["backend"].arn
  }
  condition {
    host_header { values = [var.domain] }
  }
  condition {
    path_pattern { values = ["/static/*"] }
  }
}

# туннельные хосты: три правила — у ALB лимит значений на правило
resource "aws_lb_listener_rule" "tunnel_auth" {
  for_each     = local.tunnel_hosts
  listener_arn = aws_lb_listener.alb.arn
  priority     = 20 + index(keys(local.tunnel_hosts), each.key)
  action {
    type             = "forward"
    target_group_arn = aws_lb_target_group.alb["tunnel-auth"].arn
  }
  condition {
    host_header { values = each.value }
  }
}

resource "aws_lb_listener_rule" "frontend" {
  listener_arn = aws_lb_listener.alb.arn
  priority     = 40
  action {
    type             = "forward"
    target_group_arn = aws_lb_target_group.alb["frontend"].arn
  }
  condition {
    host_header { values = [var.domain] }
  }
}

# --- NLB: 7107 → tunnel (frp сам шифрует), 443 → Traefik агентского mTLS ---
resource "aws_lb" "nlb" {
  name_prefix        = "wbo-"
  load_balancer_type = "network"
  subnets            = aws_subnet.public[*].id
  # Без этого каждый адрес NLB (по одному на зону) ходит только к целям своей зоны: при одной задаче на порт
  # половина адресов мертва для каждого порта (найдено на apply, Q7.7c).
  enable_cross_zone_load_balancing = true
}

resource "aws_lb_target_group" "nlb" {
  for_each             = { tunnel = var.tunnel_port, agent = 443 }
  name_prefix          = "wbo-"
  vpc_id               = aws_vpc.this.id
  port                 = each.value
  protocol             = "TCP"
  target_type          = "ip"
  preserve_client_ip   = "true" # адрес контроллера нужен и tunnel (вебхуки/журнал); обрыв 7c-4 был от docker-NAT ВМ, не от NLB
  deregistration_delay = 30
  health_check { protocol = "TCP" }
  lifecycle { create_before_destroy = true }
}

resource "aws_lb_listener" "nlb" {
  for_each          = { tunnel = var.tunnel_port, agent = 443 }
  load_balancer_arn = aws_lb.nlb.arn
  port              = each.value
  protocol          = "TCP"
  default_action {
    type             = "forward"
    target_group_arn = aws_lb_target_group.nlb[each.key].arn
  }
}

# --- DNS (необязательно) ---
resource "aws_route53_record" "alb" {
  for_each = local.zone ? toset([var.domain, "app.${var.domain}", "*.ssh.${var.domain}", "ssh.${var.domain}", "*.http.${var.domain}", "http.${var.domain}", "*.apps.${var.domain}", "apps.${var.domain}"]) : toset([])
  zone_id  = var.route53_zone_id
  name     = each.value
  type     = "A"
  alias {
    name                   = aws_lb.alb.dns_name
    zone_id                = aws_lb.alb.zone_id
    evaluate_target_health = false
  }
}

resource "aws_route53_record" "nlb" {
  for_each = local.zone ? toset(["agent.${var.domain}", "tunnel.${var.domain}"]) : toset([])
  zone_id  = var.route53_zone_id
  name     = each.value
  type     = "A"
  alias {
    name                   = aws_lb.nlb.dns_name
    zone_id                = aws_lb.nlb.zone_id
    evaluate_target_health = false
  }
}
