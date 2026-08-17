# Issues and Fixes

Real problems hit while building this project, with root causes, fixes, and how confident I am in each diagnosis. Included deliberately — the debugging is a meaningful part of the work, not something to hide.

**Confidence key**
- **High** — root cause directly confirmed by a command output or log
- **Medium** — strongly implied by evidence, alternative explanations ruled out by elimination
- **Low** — fix worked, but the underlying cause wasn't conclusively proven

---

## Issue 1 — ASG failed to launch: instance type not free-tier eligible

**Symptom**
```
Error: waiting for Auto Scaling Group (lab21-asg) capacity satisfied:
scaling activity: Failed: The specified instance type is not eligible for Free Tier.
Launching EC2 instance failed.
```
VPC, subnets, NAT, ALB, and security groups all created successfully. Only the ASG failed.

**Root cause**
The instructor lab hardcoded `t2.micro`. On newer AWS accounts under the current Free Plan, only a specific set of instance types can launch, and AWS **blocks the launch** rather than allowing it and charging.

**Diagnosis**
```bash
aws ec2 describe-instance-types \
  --filters "Name=free-tier-eligible,Values=true" \
  --region ap-south-1 --query "InstanceTypes[].InstanceType" --output table
```
Returned `t3.micro`, `t3.small`, `t4g.micro`, `t4g.small`, `c7i-flex.large`, `m7i-flex.large` — no `t2.micro`.

**Fix**
Changed the `instance_type` default in `modules/app/variables.tf` from `t2.micro` to `t3.micro`. Same x86_64 architecture, so the AMI stayed compatible.

**Confidence: High.** The error named the exact cause and the API call confirmed the eligible list.

**Takeaway**
Hardcoded values in tutorials silently expire. Query the API for what's currently valid instead of trusting a literal from a PDF.

---

## Issue 2 — SSM reported no managed instances

**Symptom**
```bash
aws ssm describe-instance-information --region ap-south-1 \
  --query "InstanceInformationList[].[InstanceId,PingStatus]" --output table
# (empty)
```
Instances were `InService` / `Healthy` in the ASG and serving traffic through the ALB, but Session Manager couldn't see them.

**Root cause**
No IAM instance profile was attached. The SSM agent authenticates to the SSM service using the instance's IAM role; with no role, it can't register, so the instance never appears as a managed node.

**Fix**
Added to `modules/app/main.tf`:
- `aws_iam_role` with an `ec2.amazonaws.com` trust policy
- `aws_iam_role_policy_attachment` for `AmazonSSMManagedInstanceCore`
- `aws_iam_instance_profile`
- `iam_instance_profile { ... }` block on the launch template

**Confidence: High.** SSM's documented requirement, and instances registered once the role was in place (after Issue 4 was also resolved).

**Takeaway**
This is the same instance-role pattern later needed for `ec2:DescribeInstances` in Phase 3. Doing it here on a simpler case made the Phase 3 version straightforward.

---

## Issue 3 — Launch template updated, but running instances unchanged

**Symptom**
`terraform apply` reported the launch template updated in place. The IAM profile and updated `user_data` were correct in the new version, but the two running instances still behaved as before.

**Root cause**
Updating a launch template creates a **new version**. Instances already running keep whichever version they launched with. Terraform's job ends at the template; it does not recycle instances.

**Fix**
```bash
aws autoscaling start-instance-refresh \
  --auto-scaling-group-name jsw-infra-asg --region ap-south-1

aws autoscaling describe-instance-refreshes \
  --auto-scaling-group-name jsw-infra-asg --region ap-south-1 \
  --query "InstanceRefreshes[0].[Status,PercentageComplete]" --output table
```
Chose instance refresh over manually terminating instances because it replaces them gradually and waits for health checks between replacements — the same mechanism used for real rollouts.

**Confidence: High.** Documented ASG behaviour; new instance IDs appeared with the new configuration after the refresh.

**Side observation**
Status stayed at `InProgress` / `100%` for a while before flipping to `Successful`. That's the post-rollout bake period, not a stall. Worth knowing so it isn't mistaken for a hang.

---

## Issue 4 — SSM still not registering after the IAM role was added

**Symptom**
Instance refresh completed successfully, new instances were `InService` / `Healthy`, IAM profile confirmed attached — and `describe-instance-information` was still empty several minutes later.

**Investigation path**
1. `aws ec2 get-console-output` returned only a timestamp with no log body, repeatedly. Unusable as a diagnostic on this AMI.
2. ALB target health showed `healthy`, which proved `user_data` *was* executing successfully at least through the httpd lines. So the failure was isolated to the SSM step, not the whole script.
3. Checked what the AMI actually was:
```bash
aws ec2 describe-images --image-ids ami-052c08d70def0ac62 --region ap-south-1 \
  --query "Images[0].[Name,Description]" --output table
# -> RHEL-8.2.0_HVM-20200423-x86_64-0-Hourly2-GP2 / Provided by Red Hat, Inc.
```

**Root cause**
The lab's hardcoded AMI is **RHEL 8.2**, not Amazon Linux. `yum install httpd` works there, which is why the web tier was fine. But `amazon-ssm-agent` isn't in RHEL's default repositories the way it is on Amazon Linux, so `yum install -y amazon-ssm-agent` did not install a working agent.

**Fix**
Switched to Ubuntu 22.04 LTS rather than patching RHEL-specific SSM installation. Ubuntu's official AMIs ship the SSM agent pre-installed as a snap.

Looked the AMI up rather than hardcoding one:
```bash
aws ec2 describe-images \
  --owners 099720109477 \
  --filters "Name=name,Values=ubuntu/images/hvm-ssd/ubuntu-jammy-22.04-amd64-server-*" \
            "Name=state,Values=available" \
  --query "sort_by(Images, &CreationDate)[-1].[ImageId,Name]" \
  --region ap-south-1 --output table
# -> ami-0aa761682283b4cc8
```
`099720109477` is Canonical's official publisher account, which avoids unofficial community images.

Required `user_data` conversions:

| RHEL | Ubuntu |
|---|---|
| `yum install -y httpd` | `apt-get update -y && apt-get install -y apache2` |
| `systemctl start httpd` | `systemctl start apache2` |
| `yum install -y amazon-ssm-agent` | `snap start amazon-ssm-agent` |

Node Exporter installation was unaffected — it's a standalone binary download, not a package.

**Confidence: High** on the AMI being RHEL (directly confirmed). **Medium** on `yum install amazon-ssm-agent` being the precise failure point, since the console output was unavailable to prove it directly — but ALB health proved the script ran, and SSM registered immediately on Ubuntu, which rules out the alternatives.

**Takeaway**
Assumptions about the base image propagate into every command in `user_data`. Verifying the AMI early would have saved a full debugging cycle.

---

## Issue 5 — Grafana and Prometheus unreachable from the browser

**Symptom**
```
ERROR: The requested URL could not be retrieved
Connection to [unknown] failed.
The system returned: (110) Connection timed out
Generated Mon, 17 Aug 2026 09:34:44 GMT by tp14.iitb.ac.in (squid/4.13)
```

**Root cause**
The error page is generated by **IITB's Squid proxy**, not by AWS. Squid deployments typically only allow `CONNECT` to ports 80 and 443, so outbound requests to 3000 and 9090 are blocked at the campus network level. Nothing was wrong with the security group, the instance, or the containers.

**Confirmation that the AWS side was fine**
Reached the instance over SSM instead and tested locally:
```bash
sudo docker ps
# prometheus  Up  0.0.0.0:9090->9090/tcp
# grafana     Up  0.0.0.0:3000->3000/tcp
curl -I localhost:3000   # HTTP/1.1 302 Found, Location: /login   (healthy Grafana)
curl -I localhost:9090   # HTTP/1.1 405 Method Not Allowed        (normal for HEAD on /)
```

**Fix**
SSM port forwarding, which tunnels over SSM's HTTPS transport and therefore passes through the proxy:
```bash
aws ssm start-session --target <instance-id> --region ap-south-1 \
  --document-name AWS-StartPortForwardingSession \
  --parameters "portNumber=3000,localPortNumber=3000"
```
Then `http://localhost:3000` in the browser.

**Confidence: High.** The Squid banner named the proxy, and the same services responded correctly when tested from inside the instance.

**Takeaway**
"Can't reach it" has to be split into *is the service down* versus *is the path blocked*. Testing from inside the host separated the two immediately.

---

## Issue 6 — Monitoring instance not registering with SSM

**Symptom**
```
An error occurred (TargetNotConnected) when calling the StartSession operation:
i-03652aeeb11df80e7 is not connected.
```
The two app instances showed `Online`. Only the monitoring instance was missing.

**Root cause**
When switching to Ubuntu, `snap start amazon-ssm-agent` was added to the **app** module's `user_data` but not to the **monitoring** module's. The same class of bug as Issue 4, in a different file, because the two modules were edited at different times.

**Fix**
```bash
sed -i '/systemctl start docker/a\
\
snap start amazon-ssm-agent\
snap services amazon-ssm-agent' modules/monitoring/main.tf
```

**Confidence: High.** The line was verifiably absent, and the instance registered once it was added (together with Issue 7's fix).

**Takeaway**
A fix applied to one module isn't automatically applied everywhere it's needed. When a change addresses an OS-level assumption, every module that boots that OS needs auditing.

---

## Issue 7 — `user_data` change on a standalone instance would not have re-run

**Symptom**
After adding the SSM lines, `terraform plan` showed:
```
# module.monitoring.aws_instance.monitoring will be updated in-place
~ user_data = "a8b04e..." -> "8f45d7..."
```

**Root cause**
Misleading plan output. Cloud-init records whether it has already processed user-data for a given instance and skips it on subsequent boots. An in-place update would change the stored attribute and (because no Elastic IP was attached) hand out a new public IP, but **would not re-execute the script**. The SSM fix would silently not apply.

This differs from the launch-template case in Issue 3: launch templates get new versions and need an instance refresh; standalone `aws_instance` resources need to be told to replace.

**Fix**
```bash
sed -i '/associate_public_ip_address = true/a\  user_data_replace_on_change = true' modules/monitoring/main.tf
```
`terraform plan` then correctly showed:
```
# module.monitoring.aws_instance.monitoring must be replaced
~ user_data = "..." -> "..." # forces replacement
Plan: 1 to add, 0 to change, 1 to destroy
```

**Confidence: High** that `user_data_replace_on_change` produces a genuine replacement (the plan and apply both confirm it). **Medium** that the in-place path would definitively have failed — cloud-init's caching behaviour is documented, but I chose the correct approach rather than deliberately proving the broken one.

**Takeaway**
`~ update in-place` isn't automatically the safe or sufficient option. For anything driven by a boot script, "the attribute changed" and "the change took effect" are different claims.

---

## Issue 8 — Circular module reference

**Symptom**
`modules/app/main.tf` contained:
```hcl
security_groups = [module.monitoring.monitoring_sg_id]
```
Invalid Terraform inside a child module.

**Root cause**
`module.*` references only resolve in the **root** module, where all modules are in scope. A child module has no visibility of its siblings; it can only use values passed to it via `var.*`.

**Fix**
Passed the value in as an input instead:
```bash
# 1. declare the variable in the app module
cat >> modules/app/variables.tf   # variable "monitoring_sg_id" { type = string }

# 2. use the variable, not a module reference
sed -i 's/security_groups = \[module.monitoring.monitoring_sg_id\]/security_groups = [var.monitoring_sg_id]/' modules/app/main.tf

# 3. wire it through the root module
sed -i '/private_subnets  = module.network.private_subnets/a\  monitoring_sg_id = module.monitoring.monitoring_sg_id' main.tf
```
Data flow is now `monitoring` outputs → root → `app` inputs. Terraform derives ordering from the dependency graph, so the order the modules appear in the file doesn't matter.

**Confidence: High.** Terraform's module scoping rules are explicit, and `plan` succeeded cleanly after the change.

**Takeaway**
Module boundaries are real interfaces. Anything crossing them has to go through declared inputs and outputs, which also makes the dependency direction visible instead of implicit.

---

## Non-issues worth recording

These looked like failures during the build and were not. Recording them because misdiagnosing them would have caused unnecessary changes.

### 502 Bad Gateway immediately after an ASG replacement
The ALB returns 502 while no target is passing health checks yet. With `healthy_threshold = 3` at `interval = 30`, a new instance needs ~90 seconds of consecutive passing checks *after* `user_data` finishes installing the web server. Confirmed by checking `LaunchTime` and watching the target flip to `healthy`. No fix needed.

### ASG destroy taking ~5-6 minutes while everything else finished in ~1
Caused by `deregistration_delay = "300"` on the target group. AWS waits the full 300 seconds for connection draining before removing instances. Expected behaviour, and interrupting `terraform destroy` here would risk desynchronising state.

### New target appearing as `DOWN` during scale-up
Scaling from 2 to 3 instances produced `2 / 3 up`, with the new target reporting `connect: connection refused`. Prometheus's EC2 service discovery found the instance as soon as AWS reported it, which was before `user_data` had finished installing Node Exporter. It flipped to `3 / 3 up` shortly after. This is correct behaviour — discovery and scraping are independent, and Prometheus surfaces transient failures rather than hiding them.

### `docker ps` showing no containers
Ran before Docker had finished starting and pulling images. `dockerd` logs showed `"image pulled"` entries timestamped after that check, and `docker-proxy` processes were already bound to 3000 and 9090. A later check showed both containers `Up`.

### `curl: (23) Failed writing body`
Appeared on `curl localhost:9100/metrics | head -20`. `head` closes the pipe after 20 lines, so curl can't finish writing. The metrics themselves were served correctly.

### `PermissionError(13)` from `docker-compose`
Run without `sudo`. Docker's Unix socket isn't world-accessible. Consistent `sudo` resolved it.
