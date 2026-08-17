output "monitoring_public_ip" {
  value = aws_instance.monitoring.public_ip
}

output "monitoring_sg_id" {
  value = aws_security_group.monitoring_sg.id
}
