# Один сервис ECS Fargate. Вынесен в модуль, чтобы порядок запуска задавался depends_on на вызовах (три яруса в ecs.tf).
terraform {
  required_version = ">= 1.5"
  required_providers {
    aws = { source = "hashicorp/aws", version = ">= 5.0" }
  }
}

variable "services" {
  type = map(object({
    task_definition  = string
    registry_arn     = string
    min_healthy      = number
    max_percent      = number
    wait_for_healthy = bool
    # цели балансировщиков: пусто — сервис наружу не смотрит
    lb = list(object({ target_group_arn = string, container_name = string, container_port = number }))
  }))
}
variable "cluster" { type = string }
variable "subnets" { type = list(string) }
variable "security_groups" { type = list(string) }

resource "aws_ecs_service" "this" {
  for_each                           = var.services
  name                               = each.key
  cluster                            = var.cluster
  task_definition                    = each.value.task_definition
  desired_count                      = 1
  launch_type                        = "FARGATE"
  deployment_minimum_healthy_percent = each.value.min_healthy
  deployment_maximum_percent         = each.value.max_percent
  wait_for_steady_state              = each.value.wait_for_healthy
  # пока задача разогревается (миграции backend), ALB не должен её убивать по healthcheck
  health_check_grace_period_seconds = length(each.value.lb) == 0 ? null : 120

  network_configuration {
    subnets          = var.subnets
    security_groups  = var.security_groups
    assign_public_ip = true
  }

  dynamic "load_balancer" {
    for_each = each.value.lb
    content {
      target_group_arn = load_balancer.value.target_group_arn
      container_name   = load_balancer.value.container_name
      container_port   = load_balancer.value.container_port
    }
  }

  dynamic "service_registries" {
    for_each = each.value.registry_arn == "" ? [] : [each.value.registry_arn]
    content {
      registry_arn = service_registries.value
    }
  }
}

output "arns" { value = { for k, s in aws_ecs_service.this : k => s.id } }
