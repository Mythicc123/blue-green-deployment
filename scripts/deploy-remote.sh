#!/usr/bin/env bash
# Stream after deploy-lock.sh via bash -s.

main() {
    set -euo pipefail
    : "${IMAGE_TAG:?IMAGE_TAG is required}"
    local state_file=/var/run/blue-green-state
    local opt_dir="${BG_OPT_DIR:-/opt}"
    local pull_timeout="${DEPLOY_PULL_TIMEOUT:-600}" up_timeout="${DEPLOY_UP_TIMEOUT:-300}"
    local ttl="${LOCK_TTL:-1800}"
    local -a nginx_command=(timeout --kill-after=5s 10s sudo)
    local active_slot inactive_slot inactive_port started remaining health
    local image_assignment="DOCKER_IMAGE=mythicc123/multi-container-service:$IMAGE_TAG"

    if [[ ! "$IMAGE_TAG" =~ ^[a-zA-Z0-9_][a-zA-Z0-9_.-]{0,127}$ ]]; then
        echo 'ERROR: IMAGE_TAG is not a valid Docker tag.' >&2
        return 1
    fi
    if [[ ! "$pull_timeout" =~ ^[1-9][0-9]{0,8}$ || ! "$up_timeout" =~ ^[1-9][0-9]{0,8}$ ||
          ! "$ttl" =~ ^[1-9][0-9]{0,8}$ ]]; then
        echo 'ERROR: deploy timeouts and LOCK_TTL must be positive integer seconds.' >&2
        return 1
    fi
    # Default work budget: 600s pull + 300s up + 2*30s kill grace + 60s health
    # + 4*(10s + 5s) for the switch and state write = 1080s, below the 1800s TTL.
    # Reserve another 60s for metadata, the env edit and release.
    if (( pull_timeout + up_timeout + 2*30 + 60 + 4*(10 + 5) + 60 >= ttl )); then
        echo 'ERROR: deploy timeouts leave insufficient time to release before LOCK_TTL.' >&2
        return 1
    fi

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
    sed -i "s|^[[:blank:]]*DOCKER_IMAGE=.*|$image_assignment|" .env
    if [[ $(sed -n 's/^[[:blank:]]*\(DOCKER_IMAGE=.*\)$/\1/p' .env) != "$image_assignment" ]]; then
        echo 'ERROR: .env must contain exactly one DOCKER_IMAGE assignment set to the requested image.' >&2
        return 1
    fi
    timeout --kill-after=30s "${pull_timeout}s" docker compose pull </dev/null
    timeout --kill-after=30s "${up_timeout}s" docker compose up -d </dev/null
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
    "${nginx_command[@]}" ln -sf "/etc/nginx/sites-available/blue-green-$inactive_slot.conf" \
        /etc/nginx/sites-enabled/blue-green </dev/null
    "${nginx_command[@]}" nginx -t </dev/null
    "${nginx_command[@]}" nginx -s reload </dev/null
    # No timeout here: killing this local write after the reload would leave the
    # state file naming the old slot while Nginx serves the new one.
    printf '%s\n' "$inactive_slot" | sudo tee "$state_file" > /dev/null
    echo "[Nginx] Switched to $inactive_slot"

    deploy_lock_release
}

main </dev/null
