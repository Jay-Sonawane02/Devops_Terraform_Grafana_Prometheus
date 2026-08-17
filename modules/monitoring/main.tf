# Security group for monitoring instance - locked to your IP only
resource "aws_security_group" "monitoring_sg" {
  name   = "jsw-infra-monitoring-sg"
  vpc_id = var.vpc_id

  ingress {
    description = "SSH from my IP"
    from_port   = 22
    to_port     = 22
    protocol    = "tcp"
    cidr_blocks = [var.my_ip]
  }

  ingress {
    description = "Grafana UI from my IP"
    from_port   = 3000
    to_port     = 3000
    protocol    = "tcp"
    cidr_blocks = [var.my_ip]
  }

  ingress {
    description = "Prometheus UI from my IP"
    from_port   = 9090
    to_port     = 9090
    protocol    = "tcp"
    cidr_blocks = [var.my_ip]
  }

  egress {
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = ["0.0.0.0/0"]
  }
}

# IAM role for monitoring instance
resource "aws_iam_role" "monitoring_role" {
  name = "jsw-infra-monitoring-role"

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Action = "sts:AssumeRole"
        Effect = "Allow"
        Principal = {
          Service = "ec2.amazonaws.com"
        }
      }
    ]
  })
}

resource "aws_iam_role_policy_attachment" "monitoring_ssm_policy" {
  role       = aws_iam_role.monitoring_role.name
  policy_arn = "arn:aws:iam::aws:policy/AmazonSSMManagedInstanceCore"
}

# Custom policy allowing Prometheus to discover EC2 instances
resource "aws_iam_role_policy" "ec2_describe_policy" {
  name = "jsw-infra-ec2-describe-policy"
  role = aws_iam_role.monitoring_role.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect   = "Allow"
        Action   = ["ec2:DescribeInstances"]
        Resource = "*"
      }
    ]
  })
}

resource "aws_iam_instance_profile" "monitoring_profile" {
  name = "jsw-infra-monitoring-profile"
  role = aws_iam_role.monitoring_role.name
}

# Monitoring EC2 instance - Prometheus + Grafana via Docker Compose
resource "aws_instance" "monitoring" {
  ami                          = "ami-0aa761682283b4cc8"
  instance_type                = var.instance_type
  subnet_id                    = var.public_subnets[0]
  vpc_security_group_ids       = [aws_security_group.monitoring_sg.id]
  iam_instance_profile         = aws_iam_instance_profile.monitoring_profile.name
  associate_public_ip_address  = true
  user_data_replace_on_change  = true

  user_data = base64encode(<<EOT
#!/bin/bash
apt-get update -y
apt-get install -y docker.io docker-compose
systemctl enable docker
systemctl start docker

snap start amazon-ssm-agent
snap services amazon-ssm-agent

mkdir -p /opt/monitoring
cat <<'PROMCONFIG' > /opt/monitoring/prometheus.yml
global:
  scrape_interval: 15s

scrape_configs:
  - job_name: 'prometheus'
    static_configs:
      - targets: ['localhost:9090']

  - job_name: 'ec2-node-exporters'
    ec2_sd_configs:
      - region: ap-south-1
        port: 9100
        filters:
          - name: tag:role
            values: ['app-server']
    relabel_configs:
      - source_labels: [__meta_ec2_private_ip]
        target_label: __address__
        replacement: '${1}:9100'
PROMCONFIG

cat <<'COMPOSE' > /opt/monitoring/docker-compose.yml
version: '3'
services:
  prometheus:
    image: prom/prometheus
    container_name: prometheus
    ports:
      - "9090:9090"
    volumes:
      - /opt/monitoring/prometheus.yml:/etc/prometheus/prometheus.yml
    restart: unless-stopped

  grafana:
    image: grafana/grafana
    container_name: grafana
    ports:
      - "3000:3000"
    restart: unless-stopped
COMPOSE

cd /opt/monitoring
docker-compose up -d
EOT
  )

  tags = {
    Name    = "jsw-infra-monitoring"
    Project = "jsw-infra"
  }
}
