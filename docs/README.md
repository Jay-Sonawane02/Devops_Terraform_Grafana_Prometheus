# Self-Healing, Auto-Scaled AWS Infrastructure with Terraform + Observability

A modular Terraform project that deploys an auto-scaling AWS web architecture, extended with a Prometheus + Grafana monitoring stack that uses **EC2 service discovery** to find and scrape instances dynamically as the Auto Scaling Group grows and shrinks.

Originally scoped from an instructor lab covering VPC + ALB + ASG + EC2 with modular Terraform. The monitoring layer, IAM roles, service discovery, security group hardening, Grafana dashboard, and documentation are my own extension.

> **Infrastructure is torn down between sessions.** This is a portfolio project, not a running service — the NAT gateway alone bills continuously. See [`docs/REBUILD_RUNBOOK.md`](docs/REBUILD_RUNBOOK.md) to redeploy from zero.

---

## Why this project

Most introductory Terraform projects stop at "deploy a VPC and some EC2 instances." Two problems with that:

1. It doesn't reflect how real teams organise Terraform — a single `main.tf` with everything in it doesn't scale.
2. It doesn't address the actual hard part of monitoring cloud infrastructure: **your servers aren't static.** An Auto Scaling Group adds and removes instances on its own, so a monitoring setup with hardcoded IP addresses breaks the moment that happens.

This project solves both: modular Terraform, and a monitoring layer that discovers targets through the AWS API rather than static config.

---

## Architecture

```
                              Internet
                                 │
                        [ Internet Gateway ]
                                 │
        ┌────────────────────────────────────────────┐
        │              Public Subnets (3 AZs)          │
        │                                               │
        │   [ ALB ]                [ Monitoring EC2 ]   │
        │   listens :80            Prometheus :9090      │
        │   → forwards to ASG      Grafana    :3000      │
        │                          (Docker Compose)      │
        └──────────────┬────────────────┬───────────────┘
                        │                │
                        │ forwards to    │ scrapes via
                        ▼                ▼ EC2 service discovery
        ┌────────────────────────────────────────────┐
        │             Private Subnets (3 AZs)          │
        │                                               │
        │   [ ASG: 1–4 EC2 instances ]                  │
        │   each instance runs:                         │
        │     - apache2 (web server)                    │
        │     - node_exporter :9100 (system metrics)     │
        └────────────────────────────────────────────┘
```

### Terraform modules

| Module | Responsibility |
|---|---|
| `modules/network` | VPC (10.2.0.0/16), 3 public + 3 private subnets, IGW, NAT gateway |
| `modules/app` | ALB, target group, launch template, ASG, security groups, EC2 instance role |
| `modules/monitoring` | EC2 instance running Prometheus + Grafana, IAM role for service discovery, security group |
| root (`main.tf`) | Wires the three modules together and passes outputs between them |

### Security groups

| SG | Rules |
|---|---|
| `jsw-infra-alb-sg` | Inbound 80 from the internet |
| `jsw-infra-ec2-sg` | Inbound 80 from `alb_sg` only; inbound 9100 from `monitoring_sg` only |
| `jsw-infra-monitoring-sg` | Inbound 22 / 3000 / 9090, each restricted to a single `/32` |

Node Exporter's port 9100 is scoped to the monitoring security group rather than a CIDR — it exposes real system information and only the monitoring host needs it.

### IAM

Both tiers use **IAM instance roles**, never stored credentials:

| Role | Permissions | Purpose |
|---|---|---|
| `jsw-infra-ec2-ssm-role` | `AmazonSSMManagedInstanceCore` | Session Manager access to private-subnet instances without a bastion or SSH keys |
| `jsw-infra-monitoring-role` | `AmazonSSMManagedInstanceCore` + `ec2:DescribeInstances` | Lets Prometheus enumerate instances tagged `role=app-server` |

`ec2:DescribeInstances` is the only extra permission granted — read-only, single action.

### How service discovery works

```yaml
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
```

The ASG tags every instance it launches with `role=app-server` (`propagate_at_launch = true`). Prometheus queries the EC2 API using its instance role, filters on that tag, and the relabel rule constructs the scrape address from each instance's private IP. No hardcoded targets anywhere.

---

## Verified behaviour

Dynamic discovery was tested in both directions, not just at steady state:

| Action | Prometheus targets | Notes |
|---|---|---|
| Steady state (2 instances) | 2 / 2 up | — |
| Scaled to 3 | 2 / 3 up → 3 / 3 up | New instance discovered *before* Node Exporter finished installing, so it briefly reported `connection refused`, then went healthy |
| Scaled back to 2 | 2 / 2 up | Terminated instance's target removed automatically on the next discovery cycle |

No Prometheus config changes and no restarts across any of it. Screenshots in [`docs/screenshots/`](docs/screenshots/).

---

## Tech stack

- **IaC:** Terraform (modular, AWS provider ~> 5.0)
- **Cloud:** AWS — VPC, ALB, ASG, EC2, IAM, Systems Manager
- **Monitoring:** Prometheus, Grafana, Node Exporter
- **Containers:** Docker, Docker Compose
- **Service discovery:** Prometheus `ec2_sd_configs` with tag filtering and relabeling
- **OS:** Ubuntu 22.04 LTS

---

## Status

- [x] Architecture designed and documented
- [x] **Phase 0** — Baseline (VPC + ALB + ASG), verified end-to-end in browser
- [x] **Phase 1** — Node Exporter installed as a systemd service on ASG instances
- [x] **Phase 2** — Monitoring module: EC2 + Docker Compose + Prometheus + Grafana
- [x] **Phase 3** — EC2 service discovery configured and verified
- [x] **Phase 4** — Dynamic scaling verified (scale-up and scale-down)
- [x] **Phase 5** — Grafana dashboard built and exported as JSON
- [x] **Phase 6** — Teardown verified (`terraform destroy` leaves nothing behind)

### Not implemented

Listed explicitly rather than left ambiguous. These are reasonable next steps, deliberately out of scope for v1:

- Remote state (S3 backend + DynamoDB locking) — currently local state, so this is single-operator only
- CI/CD for the infrastructure itself (`plan` on PR, `apply` on merge)
- Alerting (Alertmanager) — the stack collects and displays metrics but does not notify
- ALB / CloudWatch metrics and uptime probing (Blackbox exporter)
- HTTPS via ACM, and a WAF
- Multi-environment separation (dev/prod workspaces or tfvars)

---

## Repository structure

```
.
├── main.tf                       # Root — wires the three modules
├── variables.tf
├── outputs.tf                    # alb_dns_name, grafana_url, prometheus_url
├── modules/
│   ├── network/                   # VPC, subnets, NAT, IGW
│   ├── app/                       # ALB, ASG, launch template, SGs, EC2 role
│   └── monitoring/                # Prometheus + Grafana instance, IAM, SG
└── docs/
    ├── IMPLEMENTATION_LOG.md      # What was built, in order, with reasoning
    ├── ISSUES_AND_FIXES.md        # 8 real bugs: root cause, fix, confidence
    ├── REBUILD_RUNBOOK.md         # Redeploy from zero
    ├── grafana_dashboard.json     # Dashboard as code
    └── screenshots/               # Verification evidence
```

---

## Prerequisites

- AWS account with programmatic access (`aws configure`)
- Terraform >= 1.5
- AWS CLI v2
- `session-manager-plugin` (only needed to shell into instances or port-forward)

All instances use `t3.micro` to stay within free tier. **The NAT gateway is not free-tier eligible** (~$0.045/hr plus data processing) and bills even when idle — destroy when not actively working.

---

## Quick start

```bash
terraform init
terraform plan
terraform apply
```

Outputs:
- `alb_dns_name` — the application URL
- `grafana_url` / `prometheus_url` — monitoring UIs

Full step-by-step including the security group IP update and monitoring verification: [`docs/REBUILD_RUNBOOK.md`](docs/REBUILD_RUNBOOK.md).

```bash
terraform destroy
```

---

## What I learned

**Assumptions about the base image propagate everywhere.** The lab's AMI turned out to be RHEL 8.2, not Amazon Linux. `httpd` installed fine, so the web tier looked healthy — but `amazon-ssm-agent` isn't in RHEL's default repos, which silently broke instance access. Verifying the AMI early would have saved a full debugging cycle.

**"The attribute changed" and "the change took effect" are different claims.** Launch template updates create a new version but leave running instances alone (needs `start-instance-refresh`). A standalone `aws_instance` will show `~ update in-place` for a `user_data` change, but cloud-init won't re-run it (needs `user_data_replace_on_change = true`). Two different mechanisms for the same underlying trap.

**"Healthy" is layer-specific.** ASG EC2 health, ALB target group health, and Prometheus target `up` measure different things and legitimately disagree during boot. A 502 right after an ASG replacement is expected, not a bug — the target group requires 3 consecutive passing checks at 30-second intervals.

**Separate "service is down" from "path is blocked."** Grafana was unreachable from the browser, but `curl localhost:3000` from inside the instance returned a healthy 302. The blocker was a campus Squid proxy refusing non-standard ports, solved with SSM port forwarding over HTTPS.

**Module boundaries are real interfaces.** Referencing `module.monitoring.*` from inside `modules/app` doesn't work — child modules can't see siblings. Passing the security group ID through the root module as an input made the dependency direction explicit instead of implicit.

Full detail in [`docs/IMPLEMENTATION_LOG.md`](docs/IMPLEMENTATION_LOG.md) and [`docs/ISSUES_AND_FIXES.md`](docs/ISSUES_AND_FIXES.md).
