#!/usr/bin/env bash
set -euo pipefail

repo_root=$(cd "$(dirname "$0")/.." && pwd)
docker run --rm -i --mount "type=bind,source=$repo_root,target=/repo,readonly" \
    ubuntu:24.04 bash -s <<'CONTAINER'
set -euo pipefail
cd /repo

export DEBIAN_FRONTEND=noninteractive
apt-get -qq update
apt-get -qq install -y --no-install-recommends nginx curl sudo python3

state_file=/var/run/blue-green-state
site_link=/etc/nginx/sites-enabled/blue-green
cp nginx/blue-green-{blue,green}.conf /etc/nginx/sites-available/
rm -f /etc/nginx/sites-enabled/default
ln -s /etc/nginx/sites-available/blue-green-blue.conf "$site_link"
echo blue > "$state_file"

export BG_OPT_DIR=/tmp/opt
mkdir -p "$BG_OPT_DIR/blue" "$BG_OPT_DIR/green"
echo DOCKER_IMAGE=mythicc123/multi-container-service:sha-old > "$BG_OPT_DIR/green/.env"
echo DOCKER_IMAGE=mythicc123/multi-container-service:sha-abc123 > "$BG_OPT_DIR/blue/.env"

cat > /tmp/health.py <<'PYTHON'
import json
import sys
from http.server import BaseHTTPRequestHandler, HTTPServer


class Handler(BaseHTTPRequestHandler):
    def do_GET(self):
        if self.path != "/health":
            self.send_error(404)
            return
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.end_headers()
        self.wfile.write(json.dumps(
            {"status": "ok", "slot": sys.argv[2]}, separators=(",", ":")
        ).encode())

    def log_message(self, *_):
        pass


HTTPServer(("127.0.0.1", int(sys.argv[1])), Handler).serve_forever()
PYTHON

assert_equal() {
    if [[ "$1" != "$2" ]]; then
        echo "FAIL: $3 expected '$2', got '$1'" >&2
        exit 1
    fi
}

wait_for_health() {
    local url=$1 slot=$2
    for ((attempt = 1; attempt <= 20; attempt++)); do
        if [[ $(curl -fs --max-time 1 "$url") == "{\"status\":\"ok\",\"slot\":\"$slot\"}" ]]; then
            return 0
        fi
        sleep 0.25
    done
    echo "FAIL: $url did not return health from $slot" >&2
    return 1
}

assert_active() {
    local slot=$1
    assert_equal "$(cat "$state_file")" "$slot" "State file"
    assert_equal "$(readlink "$site_link")" "/etc/nginx/sites-available/blue-green-$slot.conf" "Nginx symlink"
    wait_for_health http://localhost/health "$slot"
}

python3 /tmp/health.py 3001 blue &
blue_pid=$!
python3 /tmp/health.py 3002 green &
wait_for_health http://localhost:3001/health blue
wait_for_health http://localhost:3002/health green

# Ubuntu packages may already have started Nginx.
if [[ -s /run/nginx.pid ]]; then
    nginx -s reload
else
    nginx
fi
assert_active blue

if EXPECTED_IMAGE_TAG=sha-other bash scripts/rollback-remote.sh; then
    echo "FAIL: rollback accepted a mismatched EXPECTED_IMAGE_TAG" >&2
    exit 1
fi
assert_active blue
echo "PASS: mismatched EXPECTED_IMAGE_TAG refused and left state, symlink and traffic on blue"

EXPECTED_IMAGE_TAG=sha-abc123 bash scripts/rollback-remote.sh
assert_active green
echo "PASS: matching EXPECTED_IMAGE_TAG rolled back to green"
echo "PASS: rollback switched state, symlink and Nginx traffic to green"

kill "$blue_pid"
wait "$blue_pid" 2>/dev/null || true
if bash scripts/rollback-remote.sh; then
    echo "FAIL: rollback accepted an unhealthy target" >&2
    exit 1
fi
assert_active green
echo "PASS: unhealthy target left state, symlink and Nginx traffic on green"

python3 /tmp/health.py 3001 blue &
wait_for_health http://localhost:3001/health blue

blue_conf=/etc/nginx/sites-available/blue-green-blue.conf
echo 'invalid_nginx_directive;' >> "$blue_conf"
if bash scripts/rollback-remote.sh; then
    echo "FAIL: rollback accepted an invalid Nginx config" >&2
    exit 1
fi
assert_active green
cp nginx/blue-green-blue.conf "$blue_conf"
echo "PASS: failed Nginx validation restored the original symlink"

mkdir /tmp/fake-ssh
cat > /tmp/fake-ssh/ssh <<'SSH'
#!/usr/bin/env bash
case "${@: -1}" in
    'cat /var/run/blue-green-state 2>/dev/null || echo blue' | 'bash -s')
        exec bash -c "${@: -1}"
        ;;
    *)
        echo "Unexpected SSH command: ${@: -1}" >&2
        exit 1
        ;;
esac
SSH
chmod +x /tmp/fake-ssh/ssh
PATH="/tmp/fake-ssh:$PATH" SSH_KEY=/unused HOST=test-host bash scripts/rollback.sh
assert_active blue
echo "PASS: manual rollback executed the remote script and switched traffic to blue"
CONTAINER
