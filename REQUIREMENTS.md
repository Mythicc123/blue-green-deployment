# Requirements: Blue-Green Deployment System

**Project:** blue-green-deployment
**Status:** Active

---

## Validated

(None yet — ship to validate)

## Active

### Infrastructure

- [ ] **BG-01**: Dual environment setup — `/opt/blue/` and `/opt/green/` directories each contain a Docker Compose project with the Node.js API container. Blue on port 3001, green on port 3002.
- [ ] **BG-02**: Nginx symlink-based switching — two pre-written Nginx config files (`blue-green-blue.conf`, `blue-green-green.conf`) in `/etc/nginx/sites-available/`, activated via `ln -sf` symlink to `/etc/nginx/sites-enabled/blue-green`, followed by `nginx -s reload`.
- [ ] **BG-03**: Health check polling before switch — CI/CD or manual script polls `http://localhost:<inactive_port>/health` until healthy (up to 60s), before Nginx switch is triggered.
- [ ] **BG-04**: Active slot state tracking — `/var/run/blue-green-state` contains `blue` or `green` text, updated after each switch. Readable by CI/CD and humans.
- [ ] **BG-05**: Shared MongoDB connection — both environments connect to the existing multi-container-service MongoDB via `MONGO_URL` environment variable, not a baked-in connection string.

### CI/CD Pipeline

- [ ] **BG-06**: Automated CI/CD pipeline on push — GitHub Actions `deploy.yml` triggers on push to `master` and manual dispatch. Steps: determine active slot, deploy to inactive slot, health check, Nginx switch, smoke test.
- [ ] **BG-07**: Immutable Docker image tags — the workflow pushes images tagged `sha-<github-sha>` and deploys that tag.
- [ ] **BG-08**: Concurrency lock — GitHub Actions queues runs in the repository concurrency group (`cancel-in-progress: false`), so a newer push waits for the in-progress run. The CI deploy script acquires `/tmp/blue-green-deploy.lock` before pulling and releases its token-owned lock on exit, before smoke testing. Stale takeover is serialized and requires an expired lease. The lease exceeds the enforced host deploy budget. PID and hostname are diagnostic fields. A directory without metadata becomes stale after the TTL. Rollback and manual `run-deploy.sh` do not acquire the lock.
- [ ] **BG-09**: Smoke test after switch — CI/CD calls Todo API endpoints (GET/POST/PUT/DELETE) through the public IP after Nginx switch to confirm full path works.

### Rollback

- [ ] **BG-10**: Manual rollback — SSH script that runs the remote rollback script, which reads `/var/run/blue-green-state`, checks the other slot’s health, updates the Nginx symlink, validates and reloads Nginx, and records the switch.
- [ ] **BG-11**: Old slot stays alive — after switch, the previously active environment keeps running. Rollback reuses the running slot.
- [x] **BG-15**: Automatic rollback on post-switch smoke test failure — the workflow switches Nginx back to the previous slot if it passes its health check, then requests public `/health`. The workflow run stays failed. Earlier failures skip rollback.

### Monitoring (Bonus)

- [ ] **BG-12**: Health check endpoints — `/health` endpoint on the API verifies MongoDB connectivity, not just container liveness.
- [ ] **BG-13**: Container log access — `docker compose logs` readable via SSH or CI/CD.
- [ ] **BG-14**: Nginx access log monitoring — logs in `/var/log/nginx/access.log`, readable and queryable.

## Out of Scope

- **Separate MongoDB per environment** — each blue/green having its own MongoDB adds resource overhead and is deferred to future phases.
- **Canary traffic splitting** — gradual 5%/10%/50% routing before full switch is complex and deferred.
- **Continuous post-switch monitoring** — automatic rollback is triggered by the workflow’s one-time post-switch smoke test.
- **Kubernetes / EKS** — Docker Compose on EC2 is the right abstraction for this project's scope.
- **Prometheus/Grafana** — basic monitoring (health checks, logs) is sufficient for v1.
- **Domain / Route53** — IP address access only, domain can be added in v1.x.
- **Separate EC2 instance** — blue-green runs on the same instance as multi-container-service.
- **GitOps** — manual `helm install/upgrade` is v1. GitOps deferred.
- **Database migrations as separate pipeline step** — migrations must be backward-compatible and run as part of the app startup, not a separate pipeline stage.

---

## Traceability

| Requirement | Phase | Notes |
|-------------|-------|-------|
| BG-01 | 1 | Foundation: Docker Compose dirs |
| BG-02 | 1 | Foundation: Nginx config files |
| BG-05 | 1 | Foundation: env var strategy |
| BG-03 | 2 | Deployment automation |
| BG-04 | 2 | State tracking |
| BG-06 | 3 | CI/CD pipeline |
| BG-07 | 3 | CI/CD: immutable tagging |
| BG-08 | 3 | CI/CD: concurrency lock |
| BG-09 | 3 | CI/CD: smoke test |
| BG-15 | 3 | CI/CD: automatic rollback on smoke test failure |
| BG-10 | 2 | Rollback script |
| BG-11 | 1 | Architecture decision |
| BG-12 | 1 | Health endpoint verification |
| BG-13 | 2 | Log access |
| BG-14 | 2 | Nginx log access |
