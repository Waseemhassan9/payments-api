resource "aws_cloudwatch_log_group" "app" {
  name              = "/ecs/${var.name}"
  retention_in_days = var.log_retention_days
}

resource "aws_ecs_cluster" "this" {
  name = var.name

  setting {
    name  = "containerInsights"
    value = var.container_insights ? "enabled" : "disabled"
  }
}

resource "aws_ecs_task_definition" "app" {
  family                   = var.name
  requires_compatibilities = ["FARGATE"]
  network_mode             = "awsvpc"
  cpu                      = var.cpu
  memory                   = var.memory
  execution_role_arn       = aws_iam_role.execution.arn
  task_role_arn            = aws_iam_role.task.arn

  runtime_platform {
    operating_system_family = "LINUX"
    cpu_architecture        = "X86_64"
  }

  container_definitions = jsonencode([
    {
      name      = "api"
      image     = var.image # always repo@sha256:digest from the pipeline
      essential = true

      portMappings = [{ containerPort = var.container_port, protocol = "tcp" }]

      environment = [
        { name = "PORT", value = tostring(var.container_port) },
        { name = "PAYMENTS_TABLE", value = var.table_name },
        { name = "AWS_REGION", value = var.aws_region },
        { name = "APP_VERSION", value = var.app_version },
        { name = "LOG_LEVEL", value = "info" },
      ]

      # Resolved by ECS at task start-up from Secrets Manager and exposed to
      # the process as an env var. The value never appears in the task
      # definition, in Terraform state, or in the pipeline.
      secrets = [
        { name = "API_KEY", valueFrom = var.api_key_secret_arn },
      ]

      readonlyRootFilesystem = true
      user                   = "65532:65532"
      stopTimeout            = 30

      logConfiguration = {
        logDriver = "awslogs"

        options = {
          awslogs-group         = aws_cloudwatch_log_group.app.name
          awslogs-region        = var.aws_region
          awslogs-stream-prefix = "api"
        }
      }
    }
  ])
}

resource "aws_ecs_service" "app" {
  name                              = var.name
  cluster                           = aws_ecs_cluster.this.id
  task_definition                   = aws_ecs_task_definition.app.arn
  desired_count                     = var.desired_count
  launch_type                       = "FARGATE"
  platform_version                  = "LATEST"
  health_check_grace_period_seconds = 30
  propagate_tags                    = "SERVICE"
  enable_execute_command            = false

  # Rolling deploy: start new tasks first, keep all old ones until the new
  # ones are healthy behind the ALB.
  deployment_minimum_healthy_percent = 100
  deployment_maximum_percent         = 200

  # If new tasks keep failing (crash, failing health check), ECS stops the
  # deployment and goes back to the last working task definition by itself.
  deployment_circuit_breaker {
    enable   = true
    rollback = true
  }

  network_configuration {
    subnets          = var.private_subnet_ids
    security_groups  = [aws_security_group.app.id]
    assign_public_ip = false
  }

  load_balancer {
    target_group_arn = aws_lb_target_group.app.arn
    container_name   = "api"
    container_port   = var.container_port
  }

  # terraform apply only returns success once the new tasks are healthy, so a
  # bad deploy fails the pipeline before the smoke test / production.
  wait_for_steady_state = true

  depends_on = [aws_lb_listener.https]
}
