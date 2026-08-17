output "alb_dns_name" {
  value = module.app.alb_dns
}

output "grafana_url" {
  value = "http://${module.monitoring.monitoring_public_ip}:3000"
}

output "prometheus_url" {
  value = "http://${module.monitoring.monitoring_public_ip}:9090"
}
