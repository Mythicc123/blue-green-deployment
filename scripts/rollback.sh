#!/usr/bin/env bash
set -euo pipefail

# Defaults - can be overridden via environment variables
SSH_KEY="${SSH_KEY:-$HOME/.ssh/ec2-static-site-key.pem}"
HOST="${HOST:-13.236.205.122}"

if ssh -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null \
    -i "$SSH_KEY" "ubuntu@$HOST" 'bash -s' < "$(dirname "$0")/rollback-remote.sh"; then
    echo ""
    echo "SUCCESS: Rollback complete"
else
    status=$?
    echo "ERROR: Rollback failed on $HOST" >&2
    exit "$status"
fi
