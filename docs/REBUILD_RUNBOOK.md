# Rebuild Runbook

Exact steps to deploy this infrastructure from zero and verify it end-to-end. Written because the stack is destroyed between sessions — the NAT gateway bills continuously, so nothing is left running.

**Estimated time:** ~10 minutes to deploy, ~10 minutes to verify, ~10 minutes to destroy.

---

## 0. Prerequisites check

```bash
aws --version                    # expect aws-cli/2.x
terraform -version               # expect >= 1.5
aws sts get-caller-identity      # must return your account ID
```

If `get-caller-identity` fails, credentials aren't configured — run `aws configure` (region: `ap-south-1`).

Optional, only needed to shell into instances or port-forward:
```bash
session-manager-plugin           # should print a version banner
```
If missing:
```bash
curl "https://s3.amazonaws.com/session-manager-downloads/plugin/latest/ubuntu_64bit/session-manager-plugin.deb" -o "session-manager-plugin.deb"
sudo dpkg -i session-manager-plugin.deb
```

---

## 1. Update your IP in the security group

The monitoring security group is locked to a single `/32`. If your network changed since last time, Grafana and Prometheus will time out.

```bash
curl ifconfig.me
```

Compare against the `my_ip` default in `variables.tf`. If it differs, update it:

```bash
nano variables.tf
# variable "my_ip" { default = "<YOUR_IP>/32" }
```

> On a shared/campus network, this address is the institutional NAT gateway and can change between sessions or access points. Expect to update it.

---

## 2. Verify the Ubuntu AMI is still current

AMI IDs are region-specific and Canonical publishes new builds regularly. The hardcoded ID still works after a new release, but checking avoids running an outdated image.

```bash
aws ec2 describe-images \
  --owners 099720109477 \
  --filters "Name=name,Values=ubuntu/images/hvm-ssd/ubuntu-jammy-22.04-amd64-server-*" \
            "Name=state,Values=available" \
  --query "sort_by(Images, &CreationDate)[-1].[ImageId,Name]" \
  --region ap-south-1 --output table
```

If it differs from the `image_id` / `ami` values in `modules/app/main.tf` and `modules/monitoring/main.tf`, update both.

`099720109477` is Canonical's official publisher account — always use it rather than searching by name alone.

---

## 3. Confirm free-tier eligible instance types

Only relevant if the deploy fails at the ASG stage with a free-tier error:

```bash
aws ec2 describe-instance-types \
  --filters "Name=free-tier-eligible,Values=true" \
  --region ap-south-1 --query "InstanceTypes[].InstanceType" --output table
```

`t3.micro` is the current default in both modules. If it's no longer listed, pick another from the output.

---

## 4. Deploy

```bash
terraform init      # only strictly needed on a fresh clone or after adding a module
terraform plan      # expect ~35 to add, 0 to change, 0 to destroy
terraform apply     # type: yes
```

Expected duration: **~4 minutes.** The NAT gateway (~2 min) and ALB (~3 min) run in parallel and dominate the time.

Outputs on success:
```
alb_dns_name   = "jsw-infra-alb-<id>.ap-south-1.elb.amazonaws.com"
grafana_url    = "http://<monitoring-ip>:3000"
prometheus_url = "http://<monitoring-ip>:9090"
```

---

## 5. Verify the application tier

**Wait 2–3 minutes after apply** before testing. Instances need to boot, run `user_data` (apt update, install apache2, install Node Exporter), and then pass 3 consecutive ALB health checks at 30-second intervals.

```bash
# ASG instances present and healthy
aws autoscaling describe-auto-scaling-groups \
  --auto-scaling-group-names jsw-infra-asg --region ap-south-1 \
  --query "AutoScalingGroups[0].Instances[].[InstanceId,LifecycleState,HealthStatus]" \
  --output table
# expect: 2 instances, InService / Healthy

# ALB target group health (this is the one that gates traffic)
aws elbv2 describe-target-health \
  --target-group-arn $(aws elbv2 describe-target-groups --names jsw-infra-tg \
    --region ap-south-1 --query "TargetGroups[0].TargetGroupArn" --output text) \
  --region ap-south-1 \
  --query "TargetHealthDescriptions[].[Target.Id,TargetHealth.State]" --output table
# expect: both healthy
```

Then open `alb_dns_name` in a browser.

> **A 502 Bad Gateway here is normal if you tested too early.** It means no target is passing health checks yet. Check `LaunchTime` before assuming something is broken — see `ISSUES_AND_FIXES.md`, "Non-issues".

---

## 6. Verify SSM registration

Required before you can port-forward to the monitoring UIs.

```bash
aws ssm describe-instance-information --region ap-south-1 \
  --query "InstanceInformationList[].[InstanceId,PingStatus]" --output table
# expect: 3 instances Online (2 app + 1 monitoring)
```

If the monitoring instance is missing after ~4 minutes, confirm `snap start amazon-ssm-agent` is present in `modules/monitoring/main.tf`'s `user_data`.

---

## 7. Verify the monitoring stack

Get the monitoring instance ID:

```bash
aws ec2 describe-instances --region ap-south-1 \
  --filters "Name=tag:Name,Values=jsw-infra-monitoring" \
            "Name=instance-state-name,Values=running" \
  --query "Reservations[].Instances[].InstanceId" --output text
```

Check the containers are up:

```bash
aws ssm start-session --target <monitoring-instance-id> --region ap-south-1
```
```bash
sudo docker ps
# expect: prometheus Up, grafana Up
curl -I localhost:3000    # HTTP/1.1 302 Found -> /login   (healthy Grafana)
curl -I localhost:9090    # HTTP/1.1 405 Method Not Allowed (normal for HEAD)
exit
```

If `docker ps` is empty, the images are probably still pulling — wait a minute and retry.

---

## 8. Access the UIs

Direct browser access to `grafana_url` / `prometheus_url` will fail on any network that blocks non-standard outbound ports (e.g. a campus Squid proxy). Use SSM port forwarding instead — it tunnels over HTTPS.

**Terminal A** — Prometheus:
```bash
aws ssm start-session --target <monitoring-instance-id> --region ap-south-1 \
  --document-name AWS-StartPortForwardingSession \
  --parameters "portNumber=9090,localPortNumber=9090"
```

**Terminal B** — Grafana:
```bash
aws ssm start-session --target <monitoring-instance-id> --region ap-south-1 \
  --document-name AWS-StartPortForwardingSession \
  --parameters "portNumber=3000,localPortNumber=3000"
```

Leave both running. Then in the browser:
- `http://localhost:9090/targets` — expect `ec2-node-exporters` **2 / 2 up** and `prometheus` 1 / 1 up
- `http://localhost:3000` — Grafana login, `admin` / `admin` on a fresh instance

---

## 9. Restore the Grafana dashboard

The instance is new every deploy, so Grafana starts empty.

**Add the data source:**
Connections → Data sources → Add data source → Prometheus

URL:
```
http://prometheus:9090
```
Then **Save & test** — expect "Successfully queried the Prometheus API".

> Use `prometheus`, not `localhost`. Inside the Grafana container, `localhost` is the Grafana container itself. Docker Compose resolves sibling services by service name.

**Import the dashboard:**
Dashboards → New → Import → paste the contents of `docs/grafana_dashboard.json` → Load → select the Prometheus data source → Import.

Three panels should render: CPU Usage %, Memory Usage %, Node Exporter Targets Up.

---

## 10. Optional: re-verify dynamic service discovery

The core claim of the project. Worth re-running if you're demoing it.

```bash
# scale up
aws autoscaling set-desired-capacity \
  --auto-scaling-group-name jsw-infra-asg --desired-capacity 3 --region ap-south-1
```

Watch `http://localhost:9090/targets`:
1. New target appears within ~30s, initially **DOWN** (`connection refused`) — discovery found it before Node Exporter finished installing
2. Flips to **3 / 3 up** after ~1–2 minutes

```bash
# scale back down
aws autoscaling set-desired-capacity \
  --auto-scaling-group-name jsw-infra-asg --desired-capacity 2 --region ap-south-1
```

3. Returns to **2 / 2 up** with the terminated instance's target removed entirely

No Prometheus config changes or restarts at any point.

---

## 11. Teardown

```bash
terraform destroy   # type: yes
```

Expected duration: **~8–10 minutes.** The ASG accounts for most of it — `deregistration_delay = "300"` on the target group means AWS waits the full 5 minutes for connection draining. **Don't interrupt it**; killing Terraform mid-destroy can desynchronise state from reality.

Confirm nothing is left:

```bash
terraform state list     # expect empty

aws ec2 describe-instances --region ap-south-1 \
  --filters "Name=instance-state-name,Values=running,pending" \
  --query "Reservations[].Instances[].[InstanceId,State.Name]" --output table
# expect empty
```

---

## Common problems

| Symptom | Cause | Action |
|---|---|---|
| ASG fails: "not eligible for Free Tier" | Instance type no longer free-tier eligible | Step 3, update `instance_type` |
| 502 from the ALB | No target passing health checks yet | Wait ~2 min, check target health |
| Grafana/Prometheus time out in browser | Network blocking ports 3000/9090 | Use SSM port forwarding (step 8) |
| `TargetNotConnected` on `start-session` | SSM agent not registered yet | Wait, then verify step 6 |
| `Module not installed` on plan | New local module added | `terraform init` |
| `PermissionError(13)` from docker-compose | Missing `sudo` | Prefix with `sudo` |
| Empty `docker ps` on a fresh instance | Images still pulling | Wait ~1 min, retry |
| Targets page empty under `ec2-node-exporters` | Instances missing the `role=app-server` tag | Check `propagate_at_launch = true`, then `start-instance-refresh` |

---

## If a change doesn't seem to take effect

Three separate mechanisms, depending on what changed:

| Changed | Required action |
|---|---|
| Launch template (AMI, `user_data`, IAM profile) | `terraform apply`, then `aws autoscaling start-instance-refresh` |
| Standalone `aws_instance` `user_data` | Needs `user_data_replace_on_change = true` to force replacement |
| ASG tags or security group rules | `terraform apply`, then instance refresh — existing instances aren't retrofitted |
