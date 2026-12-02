output "url" {
  value = module.service.url
}

output "table_name" {
  value = module.table.name
}

output "cluster_name" {
  value = module.service.cluster_name
}

output "service_name" {
  value = module.service.service_name
}

output "alarm_topic_arn" {
  value = module.monitoring.sns_topic_arn
}

output "alarm_names" {
  value = module.monitoring.alarm_names
}
