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

work=$(mktemp -d)
state_file=/var/run/blue-green-state
site_link=/etc/nginx/sites-enabled/blue-green
cp nginx/blue-green-{blue,green}.conf /etc/nginx/sites-available/
rm -f /etc/nginx/sites-enabled/default
ln -s /etc/nginx/sites-available/blue-green-blue.conf "$site_link"
echo blue > "$state_file"
# Keep worker count independent of the Docker host's CPU count.
sed -i 's/^worker_processes auto;/worker_processes 2;/' /etc/nginx/nginx.conf

export BG_OPT_DIR="$work/opt" DEPLOY_LOCK_DIR="$work/lock"
mkdir -p "$BG_OPT_DIR/blue" "$BG_OPT_DIR/green" "$work/bin"
for slot in blue green; do
    echo DOCKER_IMAGE=mythicc123/multi-container-service:sha-old > "$BG_OPT_DIR/$slot/.env"
done
cat > "$work/bin/docker" <<'STUB'
#!/usr/bin/env bash
# Check the streamed deploy leaves Docker's stdin at EOF.
if read -r unexpected; then
    echo 'Docker received deploy script input' >&2
    exit 1
fi
case "$*" in
    'compose pull' | 'compose up -d') exit 0 ;;
    *) echo "Unexpected Docker command: $*" >&2; exit 1 ;;
esac
STUB
chmod +x "$work/bin/docker"
export PATH="$work/bin:$PATH"

cat > "$work/health.py" <<'PYTHON'
import json
import sys
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer


class Handler(BaseHTTPRequestHandler):
    def do_GET(self):
        if self.path not in ("/", "/health"):
            self.send_error(404)
            return
        body = json.dumps(
            {"status": "ok", "slot": sys.argv[2]}, separators=(",", ":")
        ).encode()
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, *_):
        pass


ThreadingHTTPServer(("127.0.0.1", int(sys.argv[1])), Handler).serve_forever()
PYTHON

fail() {
    echo "FAIL: $*" >&2
    exit 1
}

wait_for_slot() {
    local url=$1 slot=$2 attempt
    for ((attempt = 0; attempt < 100; attempt++)); do
        if [[ $(curl -fs --max-time 1 "$url") == "{\"status\":\"ok\",\"slot\":\"$slot\"}" ]]; then
            return 0
        fi
        sleep 0.05
    done
    echo "FAIL: $url did not serve $slot" >&2
    return 1
}

python3 "$work/health.py" 3001 blue &
python3 "$work/health.py" 3002 green &
wait_for_slot http://localhost:3001/health blue
wait_for_slot http://localhost:3002/health green
if [[ -s /run/nginx.pid ]]; then
    nginx -s reload
else
    nginx
fi
url=http://localhost/health
wait_for_slot "$url" blue

client_loop() {
    local code
    while [[ ! -f "$work/stop" ]]; do
        # Each curl uses a new connection. Count every attempt, including
        # transport errors, with no retries.
        if ! code=$(curl -s --max-time 3 -o /dev/null -w '%{http_code}' "$url"); then
            echo transport_error
        elif [[ "$code" != 200 ]]; then
            echo http_error
        else
            echo ok
        fi
        sleep 0.02
    done
}

clients=4
switches=20
declare -a client_pids=()
for ((client = 1; client <= clients; client++)); do
    client_loop > "$work/client-$client" &
    client_pids+=("$!")
done
for ((client = 1; client <= clients; client++)); do
    for ((attempt = 0; attempt < 100; attempt++)); do
        [[ ! -s "$work/client-$client" ]] || break
        sleep 0.05
    done
    [[ -s "$work/client-$client" ]] || fail "Client $client did not start"
done

completed=0
expected=blue
for ((switch = 1; switch <= switches; switch++)); do
    if [[ "$expected" == blue ]]; then expected=green; else expected=blue; fi
    if ! cat scripts/deploy-lock.sh scripts/deploy-remote.sh |
        IMAGE_TAG="sha-load-$switch" GITHUB_RUN_ID="$switch" bash -s; then
        echo "FAIL: deploy $switch failed" >&2
        break
    fi
    # A reload is asynchronous. Confirm real traffic sees each slot before
    # sending another reload, so signals cannot stand in for actual switches.
    wait_for_slot "$url" "$expected" || break
    completed=$switch
done

touch "$work/stop"
for pid in "${client_pids[@]}"; do
    wait "$pid" || fail "Load client $pid exited unexpectedly"
done

read -r total http_errors transport_errors < <(awk '
    $0 == "http_error" { http++ }
    $0 == "transport_error" { transport++ }
    END { print NR, http+0, transport+0 }
' "$work"/client-*)
failed=$((http_errors + transport_errors))
[[ $(cat "$state_file") == "$expected" ]] || fail "Final state did not match $expected"
[[ $(readlink "$site_link") == "/etc/nginx/sites-available/blue-green-$expected.conf" ]] ||
    fail "Final symlink did not match $expected"
[[ ! -e "$DEPLOY_LOCK_DIR" ]] || fail 'Deploy leaked a lock'
printf 'Non-200 responses: %s. Transport errors: %s.\n' "$http_errors" "$transport_errors"
printf 'RESULT: %s requests, %s failed, %s switches, %s parallel clients\n' \
    "$total" "$failed" "$completed" "$clients"
(( completed == switches && total >= clients && failed == 0 ))
CONTAINER
