#!/usr/bin/env bash
# Stream after deploy-lock.sh via bash -s.

main() {
    set -euo pipefail
    : "${IMAGE_TAG:?IMAGE_TAG is required}"
    local state_file=/var/run/blue-green-state
    local opt_dir="${BG_OPT_DIR:-/opt}"
    local active_slot inactive_slot inactive_port started remaining health

    echo "=== Starting deployment (run ${GITHUB_RUN_ID:-local}) ==="
    deploy_lock_acquire

    active_slot=$(cat "$state_file" 2>/dev/null || echo blue)
    if [[ "$active_slot" == blue ]]; then
        inactive_slot=green
        inactive_port=3002
    else
        inactive_slot=blue
        inactive_port=3001
    fi
    echo "Active slot: $active_slot"
    echo "Deploying to inactive slot: $inactive_slot (port $inactive_port)"

    echo "[Deploy] Pulling $IMAGE_TAG to $inactive_slot..."
    cd "$opt_dir/$inactive_slot"
    sed -i "s|^DOCKER_IMAGE=.*|DOCKER_IMAGE=mythicc123/multi-container-service:${IMAGE_TAG}|" .env
    docker compose pull </dev/null
    docker compose up -d </dev/null
    echo "[Deploy] Deployed."

    echo "[Health] Checking $inactive_slot health..."
    started=$SECONDS
    while :; do
        remaining=$((60 - (SECONDS - started)))
        if (( remaining <= 0 )); then
            echo '[Health] FAIL: timed out after 60s' >&2
            return 1
        fi
        if health=$(curl -sf --max-time "$((remaining < 3 ? remaining : 3))" \
            "http://localhost:$inactive_port/health") && [[ "$health" == *'"status":"ok"'* ]]; then
            echo "[Health] PASS after $((SECONDS - started))s"
            break
        fi
        remaining=$((60 - (SECONDS - started)))
        if (( remaining > 0 )); then
            sleep "$((remaining < 3 ? remaining : 3))"
        fi
    done

    echo "[Nginx] Switching to $inactive_slot..."
    sudo ln -sf "/etc/nginx/sites-available/blue-green-$inactive_slot.conf" \
        /etc/nginx/sites-enabled/blue-green </dev/null
    sudo nginx -t </dev/null
    sudo nginx -s reload </dev/null
    printf '%s\n' "$inactive_slot" | sudo tee "$state_file" > /dev/null
    echo "[Nginx] Switched to $inactive_slot"

    deploy_lock_release
}

main </dev/null
