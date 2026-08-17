# Implementation Log

Chronological record of what was built, in what order, what commands were run, what each change did, and why each decision was made. Written as the work happened, not reconstructed afterwards.

**Project:** Self-Healing, Auto-Scaled AWS Infrastructure with Terraform + Observability
**Region:** ap-south-1 (Mumbai)
**Naming prefix:** `jsw-infra-`

---

## Phase 0 — Baseline (rebuild instructor lab as own project)

### Goal
Get the instructor-provided Lab 21 architecture (VPC + ALB + ASG + EC2) running end-to-end as a verified baseline, before adding anything of my own on top.

### Local environment setup

```bash
# AWS CLI v2 install (WSL / Ubuntu)
curl "https://awscli.amazonaws.com/awscli-exe-linux-x86_64.zip" -o "awscliv2.zip"
sudo apt update && sudo apt install -y unzip
unzip awscliv2.zip
sudo ./aws/install
aws --version          # -> aws-cli/2.36.24

aws configure          # access key, secret key, region ap-south-1

aws sts get-caller-identity    # verified CLI can actually reach AWS
```

**Why `get-caller-identity` and not just trusting `aws configure`:** typing credentials in doesn't prove they work. This call actually hits AWS STS and returns the account ID, so it's a real end-to-end check of authentication.

```bash
# Terraform install
wget -O- https://apt.releases.hashicorp.com/gpg | gpg --dearmor | sudo tee /usr/share/keyrings/hashicorp-archive-keyring.gpg
echo "deb [signed-by=/usr/share/keyrings/hashicorp-archive-keyring.gpg] https://apt.releases.hashicorp.com $(lsb_release -cs) main" | sudo tee /etc/apt/sources.list.d/hashicorp.list
sudo apt update && sudo apt install terraform
terraform -version     # -> Terraform v1.15.8
```

### Project structure

```bash
mkdir -p terraform-monitoring-project/{modules/network,modules/app,modules/monitoring}
cd terraform-monitoring-project
```

Files created: root `main.tf` / `variables.tf` / `outputs.tf`, plus `main.tf` / `variables.tf` / `outputs.tf` inside `modules/network` and `modules/app`.

**Deviation from the lab PDF (deliberate):** the lab has a `provider "aws"` block inside *every* module file. Modern Terraform only wants the provider declared once in the root module — child modules inherit it. Duplicating it can cause a `Duplicate provider configuration` error. So the provider block exists only in root `main.tf`.

**Addition beyond the lab:** added an `ec2_sg_id` output to `modules/app/outputs.tf`. Not needed for Phase 0, but Phase 2/3 needs the app security group ID to allow Node Exporter traffic from the monitoring instance. Easier to add now than retrofit later.

### First init / plan / apply

```bash
terraform init     # downloaded hashicorp/aws v5.100.0 + terraform-aws-modules/vpc 5.1.2
terraform plan     # -> Plan: 30 to add, 0 to change, 0 to destroy
terraform apply    # -> FAILED
```

### Issue 1 — Free-tier instance type restriction

`terraform apply` failed at the ASG stage:

```
Error: waiting for Auto Scaling Group (lab21-asg) capacity satisfied:
Failed: The specified instance type is not eligible for Free Tier.
```

The lab hardcoded `t2.micro`. AWS's newer Free Plan restricts which instance types can launch and **blocks the launch outright** rather than silently charging.

Diagnosis command:

```bash
aws ec2 describe-instance-types \
  --filters "Name=free-tier-eligible,Values=true" \
  --region ap-south-1 \
  --query "InstanceTypes[].InstanceType" --output table
```

Returned: `c7i-flex.large`, **`t3.micro`**, `t4g.small`, `t4g.micro`, `t3.small`, `m7i-flex.large`.

**Fix:** changed `instance_type` default in `modules/app/variables.tf` from `t2.micro` → `t3.micro`.

**Why this matters:** it's a real lesson that hardcoded values in tutorials go stale. The lab was written when `t2.micro` was the free-tier default; that's no longer universally true.

```bash
terraform apply    # -> Apply complete! Resources: 1 added, 1 changed, 1 destroyed
```

### Verification

```
alb_dns_name = "lab21-alb-1981696456.ap-south-1.elb.amazonaws.com"
```

Browser initially returned **502 Bad Gateway**. Investigated rather than assuming failure:

```bash
aws autoscaling describe-auto-scaling-groups \
  --auto-scaling-group-names lab21-asg --region ap-south-1 \
  --query "AutoScalingGroups[0].Instances[].[InstanceId,LifecycleState,HealthStatus]" --output table
# -> both InService / Healthy

aws elbv2 describe-target-health \
  --target-group-arn $(aws elbv2 describe-target-groups --names lab21-tg \
  --region ap-south-1 --query "TargetGroups[0].TargetGroupArn" --output text) \
  --region ap-south-1
# -> one healthy, one unhealthy (Target.FailedHealthChecks)
```

**Key distinction learned:** the ASG's own EC2 health check and the ALB target group's HTTP health check are two different things. The ASG can report `Healthy` (instance is running) while the ALB still reports `unhealthy` (httpd hasn't started responding on port 80 yet).

Checked launch time to rule out a real fault:

```bash
aws ec2 describe-instances --instance-ids i-0b3ea8d6175e3229a --region ap-south-1 \
  --query "Reservations[0].Instances[0].[LaunchTime,State.Name]" --output table
# -> launched ~2 min prior
```

Waited, re-checked → both `healthy`. Browser then served the page correctly.

**Root cause:** normal boot timing. Target group config is `healthy_threshold = 3` at `interval = 30`, so an instance needs ~90s of consecutive passing checks minimum, on top of `user_data` install time. Not a bug.

### Renaming from lab defaults to own project identity

All `lab21-*` names replaced with `jsw-infra-*`. Only two files contained hardcoded names:
- `modules/network/main.tf` — VPC name + `Project` tag
- `modules/app/main.tf` — 2 security groups, launch template prefix, target group, ALB, ASG

Root `main.tf` / `variables.tf` / `outputs.tf` needed no changes — they only reference variables and module outputs, never literal AWS resource names.

Also changed the served page text to identify the project as mine rather than the lab's.

**Shell gotcha hit here:** overwriting `modules/app/main.tf` with `cat > file << 'EOF'` collided with the `EOF` delimiter already inside the file's `user_data` heredoc. Renamed the inner delimiter to `EOT` (and later used `ENDOFFILE` for the outer one) so the three nesting levels never collide.

```bash
terraform plan     # -> 30 to add, all with jsw-infra-* names
terraform apply    # -> Apply complete! Resources: 30 added
```

Verified in browser: page served correctly with new heading. Then:

```bash
terraform destroy  # -> all 30 destroyed
```

**Note on destroy timing:** the ASG took ~5-6 minutes to destroy while everything else finished in about a minute. Cause: `deregistration_delay = "300"` on the target group — AWS waits the full 5 minutes for connection draining before removing instances. Expected behaviour, not a hung resource.

---

## Phase 1 — Node Exporter on ASG instances

### Goal
Install Node Exporter (Prometheus's system-metrics agent) on every ASG instance, so there's something for Prometheus to scrape later.

### Why not `apt`/`yum install node_exporter`
Node Exporter isn't in the default OS package repos. It ships as a standalone Go binary from GitHub releases, so it has to be downloaded and wired into systemd manually.

### Changes to `modules/app/main.tf` user_data

Added after the existing httpd setup:

```bash
useradd --no-create-home --shell /usr/sbin/nologin node_exporter
cd /tmp
curl -LO https://github.com/prometheus/node_exporter/releases/download/v1.8.2/node_exporter-1.8.2.linux-amd64.tar.gz
tar xvf node_exporter-1.8.2.linux-amd64.tar.gz
cp node_exporter-1.8.2.linux-amd64/node_exporter /usr/local/bin/
chown node_exporter:node_exporter /usr/local/bin/node_exporter

cat <<'SERVICE' > /etc/systemd/system/node_exporter.service
[Unit]
Description=Node Exporter
After=network.target

[Service]
User=node_exporter
Group=node_exporter
Type=simple
ExecStart=/usr/local/bin/node_exporter

[Install]
WantedBy=multi-user.target
SERVICE

systemctl daemon-reload
systemctl enable node_exporter
systemctl start node_exporter
```

**Design decisions:**
- `useradd --no-create-home --shell /usr/sbin/nologin` — dedicated system user that cannot log in. Node Exporter doesn't need a real account, just enough to run. Least privilege.
- `systemctl enable` **and** `start` — `enable` makes it survive reboots, `start` runs it now.
- Nested heredoc `SERVICE` — distinct from the outer `EOT`, so the shell doesn't terminate the wrong block.
- Port 9100 SG rule deliberately **not** added yet — it should be scoped to `monitoring_sg`, which doesn't exist until Phase 2. Opening it to `0.0.0.0/0` temporarily and locking it down later would have been sloppy.

### Verification problem: instances are in private subnets

Node Exporter listens on port 9100, but the ASG instances sit in private subnets with no inbound path from my laptop. Chose AWS Systems Manager Session Manager for shell access — no bastion host, no SSH key pair, no inbound ports opened.

```bash
aws ssm describe-instance-information --region ap-south-1 \
  --query "InstanceInformationList[].[InstanceId,PingStatus]" --output table
# -> EMPTY
```

### Issue 2 — SSM needs an IAM role (the lab never had one)

Empty result meant the instances had no permission to register with SSM. Added to `modules/app/main.tf`:

```hcl
resource "aws_iam_role" "ec2_ssm_role" { ... }                    # trust policy: ec2.amazonaws.com
resource "aws_iam_role_policy_attachment" "ssm_policy" {
  policy_arn = "arn:aws:iam::aws:policy/AmazonSSMManagedInstanceCore"
}
resource "aws_iam_instance_profile" "ec2_profile" { ... }
```

And attached it to the launch template:

```hcl
iam_instance_profile {
  name = aws_iam_instance_profile.ec2_profile.name
}
```

**Why this pattern matters:** the instance gets AWS permissions via an attached role — no access keys stored on disk or baked into the image. This is exactly the same pattern reused in Phase 3 for Prometheus's `ec2:DescribeInstances`, so it was worth getting right here on a simpler case first.

```bash
terraform plan   # -> 3 to add, 1 to change (LT updated in place). VPC/NAT/ALB untouched.
terraform apply
```

### Issue 3 — launch template changes don't affect running instances

Updating a launch template creates a **new version**; instances already running keep the old one. The fix isn't to destroy everything:

```bash
aws autoscaling start-instance-refresh \
  --auto-scaling-group-name jsw-infra-asg --region ap-south-1

aws autoscaling describe-instance-refreshes \
  --auto-scaling-group-name jsw-infra-asg --region ap-south-1 \
  --query "InstanceRefreshes[0].[Status,PercentageComplete]" --output table
```

**Why instance refresh over terminating instances by hand:** it's how ASG rollouts actually work in production — replaces instances gradually, waits for each to be healthy before proceeding, no full outage.

**Observed quirk:** status sat at `InProgress` / `100%` for a while before flipping to `Successful`. That's AWS's post-rollout bake/checkpoint period, not a stall.

Re-checked SSM after refresh → still empty.

### Issue 4 — the AMI was RHEL, not Amazon Linux

```bash
aws ec2 describe-images --image-ids ami-052c08d70def0ac62 --region ap-south-1 \
  --query "Images[0].[Name,Description]" --output table
# -> RHEL-8.2.0_HVM-20200423-x86_64-0-Hourly2-GP2  /  Provided by Red Hat, Inc.
```

The lab's hardcoded AMI was **RHEL 8.2**. `yum install httpd` worked (hence a healthy ALB target), but `yum install amazon-ssm-agent` does nothing useful on RHEL — that package isn't in RHEL's default repos the way it is on genuine Amazon Linux.

Useful intermediate signal: ALB target health was `healthy`, which proved the `user_data` script was executing successfully at least as far as the httpd lines. So the failure was isolated to the SSM step, not the whole script.

`aws ec2 get-console-output` returned empty repeatedly on this AMI, so it wasn't a usable diagnostic here — had to reason from what *did* work instead.

### Decision: switch to Ubuntu

Rather than patch RHEL-specific SSM installation, switched the AMI to Ubuntu 22.04 LTS. Reasoning: Ubuntu's official AMIs ship SSM agent pre-installed as a snap, it's the more common distro in tutorials and job environments, and the rest of the stack (Docker, Node Exporter binary) is distro-agnostic anyway.

Looked up the current AMI rather than hardcoding a stale ID:

```bash
aws ec2 describe-images \
  --owners 099720109477 \
  --filters "Name=name,Values=ubuntu/images/hvm-ssd/ubuntu-jammy-22.04-amd64-server-*" \
            "Name=state,Values=available" \
  --query "sort_by(Images, &CreationDate)[-1].[ImageId,Name]" \
  --region ap-south-1 --output table
# -> ami-0aa761682283b4cc8  (ubuntu-jammy-22.04-amd64-server-20260731)
```

`099720109477` is Canonical's official publisher account — using it avoids picking up unofficial community images.

Conversions required in `user_data`:

| RHEL | Ubuntu |
|---|---|
| `yum install -y httpd` | `apt-get update -y && apt-get install -y apache2` |
| `systemctl start httpd` | `systemctl start apache2` |
| `yum install -y amazon-ssm-agent` | `snap start amazon-ssm-agent` (already installed) |

Node Exporter steps unchanged — a raw binary download doesn't care about the distro.

```bash
terraform plan    # -> 0 to add, 1 to change (LT: new AMI + new user_data)
terraform apply
aws autoscaling start-instance-refresh --auto-scaling-group-name jsw-infra-asg --region ap-south-1
```

### Phase 1 verification (finally clean)

```bash
aws ssm describe-instance-information --region ap-south-1 \
  --query "InstanceInformationList[].[InstanceId,PingStatus]" --output table
# -> both instances Online
```

Session Manager plugin was missing locally, so:

```bash
curl "https://s3.amazonaws.com/session-manager-downloads/plugin/latest/ubuntu_64bit/session-manager-plugin.deb" -o "session-manager-plugin.deb"
sudo dpkg -i session-manager-plugin.deb
```

**Why:** `aws ssm start-session` needs a separate local binary to establish the interactive tunnel; the AWS CLI alone only talks to the SSM API.

```bash
aws ssm start-session --target i-057c94feed500cc9f --region ap-south-1
```

Inside the instance:

```bash
sudo systemctl status node_exporter
# -> Active: active (running) since ... 19min ago
curl localhost:9100/metrics | head -20
# -> go_gc_duration_seconds, go_goroutines, go_info{version="go1.22.5"}, node_memory_* ...
```

`curl: (23) Failed writing body` at the end is just `head -20` closing the pipe early — not an error.

**Phase 1 complete:** Node Exporter running as a systemd service on every ASG instance and serving real metrics.

---

## Phase 2 — Monitoring module (Prometheus + Grafana)

### Goal
A dedicated EC2 instance running Prometheus and Grafana in containers, reachable by me but not the world.

### Design decisions locked in
1. **Public subnet** for the monitoring instance, with the SG restricted to my IP — simplest browser access without a bastion.
2. **`t3.micro`** — same free-tier-eligible type as the app instances.
3. **Docker Compose over EKS/ECS** — two containers don't justify learning an orchestrator; Compose is debuggable and reuses Docker knowledge I already have.
4. **Dashboards built in the UI first, exported to JSON afterwards** — learn the tool, then capture the result as code.

My public IP for the SG rule:

```bash
curl ifconfig.me     # -> 103.21.125.85
```

Noted at the time: this is IITB's shared campus NAT address, so `/32` is tighter than `0.0.0.0/0` but not exclusively mine, and it can change between sessions.

### Files created

**`modules/monitoring/variables.tf`** — `vpc_id`, `public_subnets`, `my_ip`, `instance_type`.

**`modules/monitoring/main.tf`**
- `monitoring_sg` — inbound 22 / 3000 / 9090, each restricted to `var.my_ip`; open egress.
- `monitoring_role` + `AmazonSSMManagedInstanceCore` attachment + instance profile.
- `aws_instance.monitoring` in `public_subnets[0]`, `associate_public_ip_address = true`.
- `user_data`: install Docker + Docker Compose, write `prometheus.yml`, write `docker-compose.yml`, `docker-compose up -d`.

**`modules/monitoring/outputs.tf`** — `monitoring_public_ip`, `monitoring_sg_id`.

**Initial `prometheus.yml` was deliberately minimal** (self-scrape only). EC2 service discovery was left for Phase 3 so that a broken discovery config couldn't mask a broken base install.

### Root module wiring

```bash
cat >> variables.tf   # added my_ip variable, default 103.21.125.85/32
cat >> main.tf        # added module "monitoring" { vpc_id, public_subnets, my_ip }
cat >> outputs.tf     # added grafana_url and prometheus_url (interpolated from monitoring IP)
```

```bash
terraform plan
# Error: Module not installed
```

**Why:** Terraform tracks module sources in `.terraform/`. A newly added local module has to be registered.

```bash
terraform init     # fast — just registers ./modules/monitoring
terraform plan     # -> 5 to add, 0 to change, 0 to destroy
terraform apply
```

Outputs:
```
grafana_url    = "http://65.2.34.213:3000"
prometheus_url = "http://65.2.34.213:9090"
```

### Issue 5 — IITB proxy blocks non-standard ports

Browser returned:

```
ERROR: The requested URL could not be retrieved
(110) Connection timed out
Generated ... by tp14.iitb.ac.in (squid/4.13)
```

The footer identifies IITB's **Squid proxy**. Squid typically only permits `CONNECT` to 80/443, so 3000 and 9090 are blocked at the network level — nothing wrong with the AWS side.

### Issue 6 — monitoring instance also missing SSM enablement

Tried to verify via SSM instead, but:

```
An error occurred (TargetNotConnected) ... is not connected.
```

Cause: I had added `snap start amazon-ssm-agent` to the **app** module's user_data during the Ubuntu switch, but not to the **monitoring** module's. Same class of bug, different file.

```bash
sed -i '/systemctl start docker/a\
\
snap start amazon-ssm-agent\
snap services amazon-ssm-agent' modules/monitoring/main.tf
```

### Issue 7 — user_data changes on a plain EC2 instance don't re-run

`terraform plan` showed `~ update in-place` for the instance. That's misleading: cloud-init caches whether it has already run user-data for a given instance, so a restart would **not** re-execute the script.

Fix — force a genuine replacement whenever user_data changes:

```bash
sed -i '/associate_public_ip_address = true/a\  user_data_replace_on_change = true' modules/monitoring/main.tf
```

```bash
terraform plan     # -> now correctly shows "must be replaced": 1 to add, 1 to destroy
terraform apply
```

**Difference worth remembering:** launch templates get versioned and need an *instance refresh*; standalone `aws_instance` resources need `user_data_replace_on_change` to force replacement. Two different mechanisms for the same underlying problem.

### Verification via SSM port forwarding

```bash
aws ssm describe-instance-information --region ap-south-1 \
  --query "InstanceInformationList[].[InstanceId,PingStatus]" --output table
# -> all 3 instances Online (2 app + 1 monitoring)

aws ssm start-session --target i-0a2c67a0d326a57df --region ap-south-1
sudo docker ps
# -> prometheus Up, grafana Up
curl -I localhost:3000    # -> HTTP/1.1 302 Found, Location: /login   (healthy Grafana)
curl -I localhost:9090    # -> HTTP/1.1 405 Method Not Allowed        (normal for HEAD on Prometheus /)
```

An earlier `docker ps` had shown an empty list — that check simply ran before Docker had finished starting and pulling images. The dockerd logs showed `"image pulled"` entries timestamped after that check.

Also hit `PermissionError(13)` running `docker-compose` without `sudo` — Docker's unix socket isn't world-accessible. Consistent `sudo` fixed it.

**Working around the proxy block:**

```bash
aws ssm start-session --target i-0a2c67a0d326a57df --region ap-south-1 \
  --document-name AWS-StartPortForwardingSession \
  --parameters "portNumber=3000,localPortNumber=3000"
```

Then `http://localhost:3000` in the browser. This tunnels over SSM (HTTPS/443), which the campus proxy permits, so blocked ports become reachable. Grafana login page loaded; default `admin`/`admin`, then set a new password.

**Phase 2 complete.**

---

## Phase 3 — EC2 service discovery (the core of the project)

### The actual problem being solved
The ASG creates and destroys instances on its own. A monitoring config with hardcoded IPs is wrong the moment that happens. Prometheus has to ask AWS what exists right now.

Four pieces required:
1. IAM permission — `ec2:DescribeInstances`
2. A tag to filter on — so it scrapes only app servers, not every instance in the account
3. A security group rule — port 9100 reachable from the monitoring instance
4. Prometheus config — `ec2_sd_configs` + relabeling

### 1. IAM permission

```bash
cat >> modules/monitoring/main.tf   # aws_iam_role_policy "ec2_describe_policy"
```

```hcl
policy = jsonencode({
  Version = "2012-10-17"
  Statement = [{
    Effect   = "Allow"
    Action   = ["ec2:DescribeInstances"]
    Resource = "*"
  }]
})
```

Read-only, single action. The monitoring instance can enumerate instances and nothing else.

### 2. ASG tag

```bash
sed -i '/health_check_grace_period = 60/a\
\
  tag {\
    key                 = "role"\
    value               = "app-server"\
    propagate_at_launch = true\
  }' modules/app/main.tf
```

`propagate_at_launch = true` is the important part — it puts the tag on every instance the ASG launches, which is what Prometheus's filter matches on.

### 3. Security group rule for port 9100

Added an ingress block to `ec2_sg` allowing 9100 **from `monitoring_sg` only** — not from a CIDR, and definitely not from `0.0.0.0/0`. Node Exporter exposes real system information; only the monitoring host needs it.

### Issue 8 — circular module reference

First attempt referenced `module.monitoring.monitoring_sg_id` directly inside `modules/app/main.tf`. That's invalid: `module.*` references only resolve in the **root** module, where all modules are visible to each other. Inside a child module you can only use `var.*`.

Fix — pass it in as a variable:

```bash
cat >> modules/app/variables.tf    # variable "monitoring_sg_id" { type = string }
sed -i 's/security_groups = \[module.monitoring.monitoring_sg_id\]/security_groups = [var.monitoring_sg_id]/' modules/app/main.tf
sed -i '/private_subnets  = module.network.private_subnets/a\  monitoring_sg_id = module.monitoring.monitoring_sg_id' main.tf
```

The wiring now goes `monitoring` outputs → root → `app` inputs. Terraform builds the dependency graph from that automatically; declaration order in the file doesn't matter.

```bash
terraform plan     # -> 1 to add, 2 to change, 0 to destroy
terraform apply
aws autoscaling start-instance-refresh --auto-scaling-group-name jsw-infra-asg --region ap-south-1
```

Tag confirmed on the new instances:

```bash
aws ec2 describe-tags --filters "Name=resource-id,Values=i-050a930b4da3f4277" \
  --region ap-south-1 --output table
# -> role | app-server   (alongside aws:autoscaling:groupName etc.)
```

### 4. Prometheus configuration

Edited live on the instance first (faster iteration than replacing the instance for every attempt), then synced into Terraform afterwards.

```bash
aws ssm start-session --target i-0a2c67a0d326a57df --region ap-south-1
```

```yaml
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
```

**What each part does:**
- `ec2_sd_configs` — Prometheus queries the EC2 API using the instance's IAM role. No credentials in the file.
- `filters: tag:role = app-server` — scopes discovery to app servers only.
- `relabel_configs` — the non-obvious piece. Service discovery returns metadata labels like `__meta_ec2_private_ip`, but Prometheus still needs to be told what address to actually scrape. This rule constructs `__address__` as `<private_ip>:9100`.

```bash
cd /opt/monitoring
sudo docker-compose restart prometheus
sudo docker logs prometheus --tail 30
# -> "Completed loading of configuration file" / "Server is ready to receive web requests."
# no YAML errors, no IAM denials
```

### Verification — static

Port-forwarded 9090 and opened `http://localhost:9090/targets`:

- `ec2-node-exporters` — **2 / 2 up**, endpoints `10.2.12.60:9100` and `10.2.11.168:9100`
- `prometheus` — 1 / 1 up

### Verification — dynamic (the real test)

Discovery working once isn't proof. Scaled the ASG and watched:

```bash
aws autoscaling set-desired-capacity \
  --auto-scaling-group-name jsw-infra-asg --desired-capacity 3 --region ap-south-1
```

Observed sequence on the targets page:
1. **2 / 3 up** — the new instance `10.2.13.13:9100` appeared automatically, marked `DOWN` with `connect: connection refused`. Discovery had found it before its `user_data` finished installing Node Exporter.
2. **3 / 3 up** — flipped to healthy once Node Exporter started.

That intermediate state is more informative than a clean screenshot: it shows discovery and scraping are independent, and that Prometheus reports transient failures rather than hiding them.

```bash
aws autoscaling set-desired-capacity \
  --auto-scaling-group-name jsw-infra-asg --desired-capacity 2 --region ap-south-1
```

3. **2 / 2 up** — the terminated instance's target was removed entirely on the next discovery cycle. No stale target left behind.

Zero Prometheus config changes and zero restarts across all of that. **Phase 3 complete, verified in both directions.**

---

## Phase 5 — Grafana dashboard

(Phase 4's dynamic-scaling verification was completed inline above.)

### Data source

Grafana → Connections → Data sources → Prometheus, URL:

```
http://prometheus:9090
```

**Not `localhost:9090`** — from inside the Grafana container, `localhost` is the Grafana container itself. Docker Compose puts both services on a shared network and resolves them by service name, so `prometheus` is the correct host.

### Panels

**CPU Usage %**
```promql
100 - (avg by (instance) (rate(node_cpu_seconds_total{mode="idle"}[5m])) * 100)
```
Node Exporter reports cumulative CPU seconds per mode, not a percentage. `rate(...)` converts the idle counter to a per-second rate; subtracting from 100 gives usage.

**Memory Usage %**
```promql
(1 - (node_memory_MemAvailable_bytes / node_memory_MemTotal_bytes)) * 100
```
Uses `MemAvailable` rather than `MemFree` — `MemFree` excludes reclaimable cache and overstates memory pressure on Linux.

**Node Exporter Targets Up** — rendered as a **Stat** panel rather than a time series, since a 1/0 health value reads better as a number than a line.
```promql
up{job="ec2-node-exporters"}
```

Dashboard saved as **Infrastructure Monitoring - jsw-infra**.

### Export as code

Dashboard → Settings → JSON Model → copied into `docs/grafana_dashboard.json`.

```bash
python3 -m json.tool docs/grafana_dashboard.json > /dev/null && echo "Valid JSON"
# -> Valid JSON
```

Deliberately did **not** click "Save changes" in the JSON Model editor — that writes back to the live dashboard, and the goal was only to read it out.

**Why this matters:** the EC2 instance is torn down after each session, so anything living only in Grafana's UI is lost. The JSON is the durable artifact and can be re-imported into a fresh Grafana.

The final dashboard screenshot honestly shows the third instance at `0` — it had been terminated during the scale-down test. Left as-is rather than staged to look uniform.

### Syncing the live config back into Terraform

The working `prometheus.yml` existed only on the instance (edited via SSM). Rewrote `modules/monitoring/main.tf` so its `user_data` contains the proven config, plus the `snap start amazon-ssm-agent` lines and `user_data_replace_on_change = true`.

```bash
terraform plan     # -> "must be replaced": 1 to add, 1 to destroy
terraform apply    # -> Apply complete! Resources: 1 added, 0 changed, 1 destroyed
```

**Why bother:** without this, a fresh `terraform apply` would deploy the old self-scrape-only config. The code has to reflect what actually works, not a hand-patched instance.

---

## Cross-cutting lessons

**Not every change needs a full teardown.** Early on I was destroying and recreating all 30 resources for small edits. NAT gateway (~2 min) and ALB (~3 min) dominate that time. Once the VPC layer is up, module-scoped changes plan and apply in seconds — the plan output confirms it by listing VPC/NAT/ALB as *Refreshing state* rather than changing.

**Three different mechanisms for "make my change take effect":**
| Change type | What's needed |
|---|---|
| Launch template (AMI, user_data, IAM profile) | `terraform apply` + `start-instance-refresh` |
| Standalone `aws_instance` user_data | `user_data_replace_on_change = true` |
| ASG tags / SG rules | apply + instance refresh (existing instances don't retro-fit) |

**"Healthy" is layer-specific.** ASG EC2 health ≠ ALB target group health ≠ Prometheus target `up`. Each measures something different, and they legitimately disagree during boot.

**Cost awareness.** NAT gateway is never free-tier (~$0.045/hr plus data processing) and bills even when idle. Everything else here stays inside free tier. Practice adopted: verify, capture evidence, destroy.

**Security decisions made deliberately, not by default:**
- Node Exporter's 9100 scoped to `monitoring_sg`, never a CIDR
- Grafana/Prometheus UIs scoped to a single `/32`
- IAM roles on instances instead of stored credentials
- `ec2:DescribeInstances` only — nothing broader
- Dedicated non-login system user for Node Exporter
