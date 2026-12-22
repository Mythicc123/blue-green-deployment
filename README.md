# Blue-Green Deployment System

Blue-green deployment for a Node.js Todo API on AWS EC2. Pushes to `master` build and deploy to the inactive slot, check its health, switch traffic, and smoke-test the public API. A failed smoke test triggers a switch back to the previous slot if it passes its health check.

**Pipeline:** [`deploy.yml`](.github/workflows/deploy.yml). The EC2 host is currently shut down, so there is no live deployment to link to. The deploy lock, the rollback and switching under load each have a [Docker test](tests).

---

## Architecture

```
Internet
   │
   ▼
Nginx (port 80) ─── switches between ───► /opt/blue/  (blue-api container :3001)
   │                                        │
   │                                        └► MongoDB (shared)
   │
   │                                        /opt/green/ (green-api container :3002)
   │                                        │
   └────────────────────────────────────────┘
```

Two Docker Compose environments (`/opt/blue`, `/opt/green`) run simultaneously. Nginx routes traffic to one at a time. The pipeline deploys and health-checks the inactive slot before switching Nginx. The previous slot keeps running for rollback.

**State:** `/var/run/blue-green-state` contains `blue` or `green` (the currently active slot).

---

## Repository Structure

```
blue-green-deployment/
├── .github/
│   ├── workflows/deploy.yml      # GitHub Actions pipeline
│   └── README-secrets.md         # GitHub Actions secrets setup guide
├── compose/
│   ├── blue/
│   │   ├── docker-compose.yml    # Blue environment (port 3001)
│   │   └── .env                 # Blue env vars
│   └── green/
│       ├── docker-compose.yml    # Green environment (port 3002)
│       └── .env                 # Green env vars
├── nginx/
│   ├── blue-green-blue.conf      # Nginx config pointing to blue (port 3001)
│   └── blue-green-green.conf     # Nginx config pointing to green (port 3002)
├── scripts/
│   ├── deploy-lock.sh           # Host lock library for CI deploys
│   ├── deploy-remote.sh         # Run the CI deploy on EC2
│   ├── deploy.sh                # Pull + start on inactive slot
│   ├── health-check.sh          # Poll health endpoint until healthy
│   ├── switch-nginx.sh          # Switch Nginx symlink + reload
│   ├── run-deploy.sh            # Orchestrator: deploy → health check → switch
│   ├── get-active-slot.sh       # Read /var/run/blue-green-state
│   ├── rollback.sh              # Run the rollback script on EC2 via SSH
│   ├── rollback-remote.sh       # Check fallback health, switch Nginx and record the active slot
│   ├── ec2-lock.sh              # Inspect or clean up a stale host lock
│   ├── logs.sh                 # Tail container logs
│   ├── setup-envs.sh           # Create /opt directories on EC2
│   └── setup-nginx.sh          # Install Nginx configs on EC2
├── tests/
│   ├── deploy-lock.test.sh      # Lock and streamed deploy failure tests
│   ├── rollback-remote.test.sh  # Rollback integration test
│   └── switch-under-load.test.sh # Concurrent HTTP requests during deploys
├── src/                         # Todo API source (Docker build context)
├── Dockerfile                   # Multi-stage Node.js 20 Alpine build
├── package.json
└── package-lock.json
```

---

## How It Works

### CI/CD Pipeline (automated)

The `.github/workflows/deploy.yml` pipeline runs on pushes to `master` and manual dispatches.

1. Build and push the Docker image with the commit SHA tag `mythicc123/multi-container-service:sha-<github-sha>`.
2. Stream the deploy script and lock library to EC2 over SSH. The script acquires the host lock before pulling and starting the image in the inactive slot.
3. Poll the inactive slot’s localhost `/health` endpoint for `"status":"ok"`. If the health check fails, the pipeline exits before switching traffic.
4. Switch the Nginx symlink, validate the config, reload Nginx, record the new active slot, and release the lock.
5. Smoke-test the public IP with `GET /health` and Todo API requests. If the smoke step fails, the pipeline checks the still-running previous slot and switches Nginx back if it is healthy. After a successful rollback, the workflow requests public `/health` and prints the response. The run stays failed even when rollback succeeds.

A failure in an earlier step skips the smoke test and automatic rollback. The smoke test is a one-time check for that run. Each smoke `curl` has a 5 second connect timeout and a 15 second total timeout, so a stalled request fails the step and reaches rollback. The automatic rollback passes `EXPECTED_IMAGE_TAG=sha-<commit>` to the remote script, which reads `DOCKER_IMAGE` from the active slot's `/opt/<slot>/.env` and refuses to switch (non-zero exit, nothing changed) unless it ends with that tag. This stops a run from rolling back a release it did not deploy, for example after someone already rolled back or redeployed.

### Manual Deployment

```bash
# Run from your local checkout with the desired commit SHA
cd scripts
chmod +x get-active-slot.sh deploy.sh health-check.sh switch-nginx.sh
IMAGE_TAG=sha-YOUR_COMMIT_SHA bash run-deploy.sh
```

`run-deploy.sh` passes `IMAGE_TAG` to `deploy.sh`, which rewrites the tag of `DOCKER_IMAGE` in the inactive slot's `/opt/<slot>/.env` before pulling. If `IMAGE_TAG` is not set, the image is whatever `DOCKER_IMAGE` already says in that `.env`. Running `deploy.sh` directly behaves the same way.

The manual deploy helper checks public health after switching. A failed public health check exits and leaves rollback to the operator.

### Manual Rollback

From the repo root, run `bash scripts/rollback.sh`. Set `HOST` or `SSH_KEY` to override the default EC2 host or key path. The wrapper runs the same remote script as CI. It does not set `EXPECTED_IMAGE_TAG`, so it does not check which release is active. It reads `/var/run/blue-green-state` (default `blue`), checks the other slot’s localhost health with retries, and exits before changing Nginx if that slot is unhealthy. With a healthy target, it switches the Nginx symlink, validates and reloads Nginx, then records the active slot. Failed validation or reload restores the original symlink.

### Demonstrate Automatic Rollback

Use a deployment where both slots can pass health checks. In GitHub Actions, open **Deploy to EC2 (Blue-Green)**, select **Run workflow**, and enable `simulate_smoke_failure`. This performs a real deployment and switches traffic before deliberately failing the smoke step. Check the rollback step for the restored slot and public health response. The run should end red. Push-triggered runs always use normal smoke tests.

### Test Locally

Run these commands from the repo root with Docker running. Each test uses Ubuntu 24.04 and mounts the checkout read-only.

```bash
bash tests/rollback-remote.test.sh
bash tests/deploy-lock.test.sh
bash tests/switch-under-load.test.sh
```

The rollback test checks traffic, the symlink, and the state file with real Nginx. The lock test covers concurrent acquisition, stale takeover, release on failures and signals, and streamed deploy failures. The load test runs the CI deploy script for 20 observed switches with real Nginx, two local Python backends, stubbed Docker Compose, and four parallel clients opening new HTTP connections. It reports total requests, failures, and observed switches. Non-200 responses and transport errors both count as failures. The result applies to this Docker setup and request load.

---

## Requirements

### EC2 Prerequisites

The EC2 instance must have:

- Docker & Docker Compose v2 installed
- Nginx installed and running (not disabled)
- SSH access via `ec2-static-site-key.pem`
- Port 80 (HTTP) open in the security group
- `/opt/blue/` and `/opt/green/` directories created with `docker-compose.yml` + `.env` files

### GitHub Actions Secrets

Configure at **Settings → Secrets and Variables → Actions**:

| Secret | Value |
|--------|-------|
| `EC2_HOST` | `13.236.205.122` |
| `EC2_SSH_KEY` | Full content of `~/.ssh/ec2-static-site-key.pem` (multi-line, unencrypted) |
| `DOCKER_USERNAME` | `mythicc123` |
| `DOCKER_PASSWORD` | Docker Hub password or access token |

See [.github/README-secrets.md](.github/README-secrets.md) for step-by-step setup.

---

## Configuration

### Ports

| Slot | Container Port | Host Port | Direct health URL |
|------|---------------|-----------|--------------------|
| blue | 3000 | 3001 | `http://localhost:3001/health` |
| green | 3000 | 3002 | `http://localhost:3002/health` |

### Nginx Configs

- `/etc/nginx/sites-available/blue-green-blue.conf` — proxies to `localhost:3001`
- `/etc/nginx/sites-available/blue-green-green.conf` — proxies to `localhost:3002`
- Active config symlinked at `/etc/nginx/sites-enabled/blue-green`
- Switched via `ln -sf`, `nginx -t`, and `nginx -s reload`

### Health Endpoint

`GET /health` returns `{"status":"ok","mongo":"connected"}` when both the app and MongoDB are reachable.

### Todo API Endpoints

| Method | Path | Description |
|--------|------|-------------|
| GET | `/health` | Health check |
| GET | `/todos` | List all todos |
| POST | `/todos` | Create todo (`{"title":"...","completed":false}`) |
| PUT | `/todos/:id` | Update todo |
| DELETE | `/todos/:id` | Delete todo |

---

## Concurrency Control

GitHub Actions uses a repository-wide concurrency group with `cancel-in-progress: false`, so a newer push does not interrupt the current run. On EC2, the CI deploy script also takes an atomic directory lock at `/tmp/blue-green-deploy.lock` and releases it after writing the active slot, before the public smoke test. It releases its own lock on script exit, including failures and handled signals. Automatic rollback, manual rollback, and manual `run-deploy.sh` do not take this lock.

The lock records the holder PID, hostname, acquisition time, GitHub run ID and URL, a unique token, and its expiry as epoch seconds. A contender waits up to five minutes by default. A published lock is stale only after its lease expires. PID and hostname are recorded for diagnostics because Compose workers can survive the deploy shell. A directory whose metadata has yet to be published stays held until it ages past the TTL. The default 30-minute lease exceeds the enforced host deploy budget and the workflow’s 25-minute deploy step timeout. On EC2, Compose pull and up default to 600 and 300 seconds respectively, with 30 seconds of kill grace each. Use `DEPLOY_PULL_TIMEOUT` and `DEPLOY_UP_TIMEOUT` to change those limits within the lock lease. Acquisition, stale cleanup, and release use a shared `flock` sidecar during filesystem changes.

---

## IMAGES

### What does NOT change

- **MongoDB** runs in the existing `multi-container-service` deployment (shared between blue and green)
- **EC2 instance** — blue-green runs on the same instance as multi-container-service
- **`latest` tag** is never pushed by CI/CD — only SHA-tagged images

### What DOES change

- **Active slot** (`/var/run/blue-green-state`) — updated after each switch
- **Nginx symlink** — points to blue or green config
- **Inactive slot's image** — updated to the new SHA-tagged image on each deploy

---

## Getting Started

### First-time EC2 setup

```bash
# SSH to EC2
ssh -o StrictHostKeyChecking=no -i ~/.ssh/ec2-static-site-key.pem ubuntu@13.236.205.122

# Create directories
sudo mkdir -p /opt/blue /opt/green

# Copy compose files and .env files to /opt/blue and /opt/green
# (these should be cloned from this repo)

# Install Nginx configs
bash scripts/setup-nginx.sh

# Reload Nginx
sudo nginx -s reload
```

### Trigger a deployment

```bash
# Push to master — pipeline runs automatically
git commit -m "feat: new feature" && git push origin master

# Or trigger manually from GitHub Actions UI
# Actions → "Deploy to EC2 (Blue-Green)" → Run workflow
```

---

## Troubleshooting

### Pipeline fails at lock acquisition

From the repo root, set `EC2_HOST` to the host and stream the diagnostics to it over SSH.

```bash
cat scripts/deploy-lock.sh scripts/ec2-lock.sh | ssh "ubuntu@$EC2_HOST" bash -s -- status
cat scripts/deploy-lock.sh scripts/ec2-lock.sh | ssh "ubuntu@$EC2_HOST" bash -s -- cleanup
```

`status` exits 0 for free, 1 for held, and 2 for stale. For a held lock, use the run URL in the output to check the holder. `cleanup` only removes stale locks. If `status` reports an unexpected object, inspect it on EC2 as it may be a legacy lock file.

### Smoke test fails after deploy

Check the automatic rollback step in the failed run for the result before deciding whether to run manual rollback. The manual command targets the slot opposite the recorded active slot.

```bash
# Check which slot is active
ssh ubuntu@13.236.205.122 "cat /var/run/blue-green-state"

# Check container logs
ssh ubuntu@13.236.205.122 "docker compose -f /opt/blue/docker-compose.yml logs"

# Check Nginx config
ssh ubuntu@13.236.205.122 "sudo nginx -t && readlink /etc/nginx/sites-enabled/blue-green"
```

### Health check times out

```bash
# Check if container is running
ssh ubuntu@13.236.205.122 "docker ps | grep -E 'blue|green'"

# Check MongoDB connectivity
ssh ubuntu@13.236.205.122 "curl http://localhost:3001/health"
```

---

## Reference

Files under `.planning/done/` are archived plans, research, and milestone records. This README describes the current workflow.

This project follows the blue-green deployment pattern described in [Martin Fowler's Bliki](https://martinfowler.com/bliki/BlueGreenDeployment.html).

Inspired by the [Blue-Green Deployment project on roadmap.sh](https://roadmap.sh/projects/blue-green-deployment). [^1]

[^1]: https://roadmap.sh/projects/blue-green-deployment
