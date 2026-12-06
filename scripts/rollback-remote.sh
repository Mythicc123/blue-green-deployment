#!/usr/bin/env bash
set -euo pipefail

state_file=/var/run/blue-green-state
opt_dir="${BG_OPT_DIR:-/opt}"
site_link=/etc/nginx/sites-enabled/blue-green

echo "=== Rolling back: detecting active slot ==="
active_slot=$(cat "$state_file" 2>/dev/null || echo blue)
echo "  Active slot: $active_slot"

case "$active_slot" in
    blue) rollback_slot=green; old_port=3001; new_port=3002 ;;
    green) rollback_slot=blue; old_port=3002; new_port=3001 ;;
    *)
        echo "ERROR: Invalid active slot '$active_slot' in $state_file" >&2
        exit 1
        ;;
esac

# CI passes EXPECTED_IMAGE_TAG so it only rolls back the release it deployed.
if [[ -n "${EXPECTED_IMAGE_TAG:-}" ]]; then
    active_image=$(grep '^DOCKER_IMAGE=' "$opt_dir/$active_slot/.env" 2>/dev/null | tail -n 1 | cut -d= -f2- || true)
    if [[ "$active_image" != *":$EXPECTED_IMAGE_TAG" ]]; then
        echo "ERROR: Active slot $active_slot is not the release this run deployed (expected image tag $EXPECTED_IMAGE_TAG, found '${active_image:-none}')." >&2
        echo "  Someone already rolled back or redeployed. Traffic was not switched." >&2
        exit 1
    fi
fi

echo ""
echo "=== Rolling back: $active_slot -> $rollback_slot ==="
echo "  Active slot ($active_slot) uses port $old_port"
echo "  Checking $rollback_slot on port $new_port"

health_url="http://localhost:$new_port/health"
for attempt in 1 2 3 4; do
    if health=$(curl -sf --max-time 1 "$health_url") && [[ "$health" == *'"status":"ok"'* ]]; then
        break
    fi
    if [[ "$attempt" == 4 ]]; then
        echo "ERROR: Rollback target $rollback_slot is unhealthy at $health_url. Traffic was not switched." >&2
        exit 1
    fi
    sleep 2
done

if ! previous_config=$(readlink "$site_link"); then
    echo "ERROR: Cannot read the active Nginx symlink at $site_link" >&2
    exit 1
fi

sudo ln -sf "/etc/nginx/sites-available/blue-green-$rollback_slot.conf" "$site_link"
if ! sudo nginx -t || ! sudo nginx -s reload; then
    echo "ERROR: Nginx validation or reload failed. Restoring the previous symlink." >&2
    sudo ln -sf "$previous_config" "$site_link"
    exit 1
fi

printf '%s\n' "$rollback_slot" | sudo tee "$state_file" > /dev/null
echo "Active slot: $rollback_slot"
