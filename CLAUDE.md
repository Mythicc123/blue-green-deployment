# blue-green-deployment

Blue-green deployment on EC2 using Docker Compose, Nginx, and GitHub Actions. Maintained by Mythicc123. Default branch is `master`.

## Deployment flow

1. Build and push a Docker image tagged `sha-<github-sha>`.
2. Acquire the EC2 deployment lock and start the image in the inactive slot.
3. Gate the traffic switch on the inactive slot’s localhost health response.
4. Update the Nginx site symlink, run `nginx -t`, reload Nginx, record the active slot, and release the lock.
5. Smoke-test the public API. If that step fails, run the remote rollback script. It restores traffic to the previous slot if it is healthy. After successful rollback the workflow requests public `/health`. The run stays failed.

The previous slot keeps running after the switch. Automatic rollback is tied to failure of the smoke step. Build, lock, deploy, and pre-switch health failures skip the smoke and rollback steps.

## Architecture

- EC2 in `ap-southeast-2` hosts separate Compose projects at `/opt/blue` and `/opt/green` with host ports 3001 and 3002.
- Nginx serves the slot selected by `/etc/nginx/sites-enabled/blue-green`. The site configs live in `/etc/nginx/sites-available/`.
- GitHub Actions queues runs in the repository concurrency group (`cancel-in-progress: false`), so a newer push waits for the in-progress run. The inline deploy step uses an EC2 lock directory at `/tmp/blue-green-deploy.lock`.

## Key files

- `.github/workflows/deploy.yml` contains the inline CI deploy, public smoke test, and automatic rollback step.
- `scripts/run-deploy.sh` runs the manual deployment helpers.
- `scripts/rollback.sh` sends `scripts/rollback-remote.sh` to EC2 over SSH.
- `nginx/blue-green-{blue,green}.conf` are the configs for the two slots.

## Commands

```bash
# On EC2, inspect the recorded slot and enabled site
cat /var/run/blue-green-state
readlink /etc/nginx/sites-enabled/blue-green

# From the repo root, roll back on EC2 or run the local Docker test
bash scripts/rollback.sh
bash tests/rollback-remote.test.sh
```

## Deployment changes

- Keep the localhost health check before the Nginx switch and the public smoke test after it.
- Use the commit SHA tag for CI deploys. Rollback selects the other running slot from `/var/run/blue-green-state`.
- Keep the Nginx validation and reload in order. The rollback script restores the original symlink if validation or reload fails and records the new active slot after a successful reload.
- Use the manual workflow input `simulate_smoke_failure` to exercise rollback after a real switch.
