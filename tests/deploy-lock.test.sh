#!/usr/bin/env bash
set -euo pipefail

repo_root=$(cd "$(dirname "$0")/.." && pwd)
docker run --rm -i --mount "type=bind,source=$repo_root,target=/repo,readonly" \
    ubuntu:24.04 bash -s <<'CONTAINER'
set -euo pipefail
cd /repo

source scripts/deploy-lock.sh
work=$(mktemp -d)
export DEPLOY_LOCK_DIR="$work/lock" LOCK_TIMEOUT=10 LOCK_POLL_INTERVAL=0.05
export GITHUB_RUN_ID=123456 GITHUB_RUN_URL=https://github.com/example/repo/actions/runs/123456
export work

fail() {
    echo "FAIL: $*" >&2
    exit 1
}

wait_for_file() {
    local target=$1
    for ((attempt = 0; attempt < 100; attempt++)); do
        [[ ! -f "$target" ]] || return 0
        sleep 0.05
    done
    fail "Timed out waiting for $target"
}

expect_exit() {
    local expected=$1 actual=0
    shift
    "$@" || actual=$?
    [[ "$actual" == "$expected" ]] || fail "Expected exit $expected, got $actual from $*"
}

start_holder() {
    rm -f "$work/ready" "$work/stop"
    bash -euc '
        source scripts/deploy-lock.sh
        deploy_lock_acquire
        touch "$work/ready"
        while [[ ! -f "$work/stop" ]]; do sleep 0.05; done
    ' </dev/null &
    holder=$!
    wait_for_file "$work/ready"
}

try_acquire() {
    bash -euc 'source scripts/deploy-lock.sh; deploy_lock_acquire; echo entered'
}

plant_lock() {
    mkdir "$DEPLOY_LOCK_DIR"
    printf '%s\n' TOKEN=planted 'PID=2147483647' "HOSTNAME=$1" "TTL_EPOCH=$2" \
        > "$DEPLOY_LOCK_DIR/data"
}

cli() {
    cat scripts/deploy-lock.sh scripts/ec2-lock.sh | bash -s -- "$@"
}

try_acquire </dev/null &
wait "$!" || fail 'Background job could not acquire the lock'
[[ ! -e "$DEPLOY_LOCK_DIR" ]] || fail 'Background job left a lock'
echo 'PASS: background job acquired and released the lock'

nohup bash -euc '
    source scripts/deploy-lock.sh
    deploy_lock_acquire
    kill -HUP "$$"
' </dev/null || fail 'nohup job could not acquire the lock or preserve ignored SIGHUP'
[[ ! -e "$DEPLOY_LOCK_DIR" ]] || fail 'nohup job left a lock'
echo 'PASS: nohup job acquired and released the lock with SIGHUP ignored'

start_holder
[[ $(sed -n 's/^PID=//p' "$DEPLOY_LOCK_DIR/data") == "$holder" ]] || fail 'Incorrect holder PID'
cp "$DEPLOY_LOCK_DIR/data" "$work/original"
expect_exit 1 env LOCK_TIMEOUT=1 bash -euc '
    source scripts/deploy-lock.sh
    deploy_lock_acquire
    touch "$work/unexpected"
' > "$work/held-output" 2>&1
[[ ! -e "$work/unexpected" ]] || fail 'Second acquirer entered'
cmp "$work/original" "$DEPLOY_LOCK_DIR/data" || fail 'Second acquirer replaced lock'
grep -Fx "GITHUB_RUN_ID=$GITHUB_RUN_ID" "$work/held-output" >/dev/null || fail 'Missing holder run ID'
grep -Fx "GITHUB_RUN_URL=$GITHUB_RUN_URL" "$work/held-output" >/dev/null || fail 'Missing holder run URL'
touch "$work/stop"
wait "$holder"
[[ ! -e "$DEPLOY_LOCK_DIR" ]] || fail 'Normal exit left a lock'
echo 'PASS: held lock blocked and identified its holder'

contend() {
    local label=$1 pid
    local -a contenders=()
    : > "$work/events"
    for id in {1..10}; do
        bash -euc '
            source scripts/deploy-lock.sh
            deploy_lock_acquire
            printf "enter %s\n" "$1" >> "$work/events"
            sleep 0.08
            printf "exit %s\n" "$1" >> "$work/events"
            deploy_lock_release
        ' _ "$id" > "$work/contender-$id" 2>&1 &
        contenders+=("$!")
    done
    for pid in "${contenders[@]}"; do
        wait "$pid" || {
            cat "$work"/contender-* >&2
            fail "Contender failed ($label)"
        }
    done
    awk '
        $1 == "enter" && !active && !seen[$2]++ { active = $2; next }
        $1 == "exit" && active == $2 { active = 0; completed++; next }
        { bad = 1 }
        END { exit (bad || active || completed != 10) }
    ' "$work/events" || {
        cat "$work/events" >&2
        fail "Critical sections overlapped or did not complete ($label)"
    }
    [[ ! -e "$DEPLOY_LOCK_DIR" ]] || fail "Contenders leaked a lock ($label)"
    echo "PASS: 10 contenders completed without overlap ($label)"
}

contend 'free start'
plant_lock "$(hostname)" "$(($(date +%s) - 10))"
contend 'stale start'

expect_exit 1 bash -euc 'source scripts/deploy-lock.sh; deploy_lock_acquire; false'
[[ ! -e "$DEPLOY_LOCK_DIR" ]] || fail 'set -e leaked a lock'
echo 'PASS: set -e failure released the lock'

start_holder
kill -TERM "$holder"
expect_exit 143 wait "$holder"
[[ ! -e "$DEPLOY_LOCK_DIR" ]] || fail 'SIGTERM leaked a lock'
echo 'PASS: SIGTERM released the lock'

start_holder
kill -KILL "$holder"
expect_exit 137 wait "$holder"
[[ -f "$DEPLOY_LOCK_DIR/data" ]] || fail 'SIGKILL did not leave a lock for the test'
try_acquire
[[ ! -e "$DEPLOY_LOCK_DIR" ]] || fail 'Dead local holder was not reclaimed'
echo 'PASS: SIGKILL left a lock that the next acquirer reclaimed'

plant_lock another-host "$(($(date +%s) - 10))"
try_acquire
[[ ! -e "$DEPLOY_LOCK_DIR" ]] || fail 'Expired foreign lock was not reclaimed'
plant_lock another-host "$(($(date +%s) + 1800))"
expect_exit 1 env LOCK_TIMEOUT=1 bash -euc 'source scripts/deploy-lock.sh; deploy_lock_acquire'
grep -Fx TOKEN=planted "$DEPLOY_LOCK_DIR/data" >/dev/null || fail 'Unexpired foreign lock was replaced'
echo 'PASS: foreign locks were reclaimed only after TTL expiry'

expect_exit 1 cli status > "$work/status"
grep -Fx 'LOCK STATUS: HELD' "$work/status" >/dev/null || fail 'CLI did not report held'
cli cleanup
[[ -f "$DEPLOY_LOCK_DIR/data" ]] || fail 'CLI cleanup removed a held lock'
sed -i 's/^TTL_EPOCH=.*/TTL_EPOCH=1/' "$DEPLOY_LOCK_DIR/data"
expect_exit 2 cli status > "$work/status"
grep -Fx 'LOCK STATUS: STALE' "$work/status" >/dev/null || fail 'CLI did not report stale'
cli cleanup
[[ ! -e "$DEPLOY_LOCK_DIR" ]] || fail 'CLI cleanup left stale lock'
[[ $(cli status) == 'LOCK STATUS: FREE' ]] || fail 'CLI did not report free'
echo 'PASS: streamed diagnostics reported free, held and stale and cleaned only the stale lock'

mkdir "$DEPLOY_LOCK_DIR"
expect_exit 1 env LOCK_TIMEOUT=1 bash -euc 'source scripts/deploy-lock.sh; deploy_lock_acquire'
[[ -d "$DEPLOY_LOCK_DIR" ]] || fail 'Fresh unpublished lock was removed'
touch -d '1 hour ago' "$DEPLOY_LOCK_DIR"
try_acquire
[[ ! -e "$DEPLOY_LOCK_DIR" ]] || fail 'Old unpublished lock was not reclaimed'
echo 'PASS: fresh unpublished lock was protected and old unpublished lock was reclaimed'

bash -euc '
    source scripts/deploy-lock.sh
    deploy_lock_acquire
    sed -i "s/^TOKEN=.*/TOKEN=foreign/" "$DEPLOY_LOCK_DIR/data"
    if deploy_lock_release; then exit 1; fi
'
grep -Fx TOKEN=foreign "$DEPLOY_LOCK_DIR/data" >/dev/null || fail 'Release removed a foreign lock'
cli cleanup
[[ ! -e "$DEPLOY_LOCK_DIR" ]] || fail 'Dead holder lock remained after cleanup'
echo 'PASS: release refused a foreign token'

bash -euc '
    source scripts/deploy-lock.sh
    trap "touch \"$work/existing-trap\"" EXIT
    if deploy_lock_acquire; then exit 1; fi
' </dev/null 2> "$work/trap-output"
grep -F 'existing EXIT handler' "$work/trap-output" >/dev/null || fail 'Existing EXIT handler was not reported'
[[ -f "$work/existing-trap" && ! -e "$DEPLOY_LOCK_DIR" ]] || fail 'Existing trap was clobbered'
echo 'PASS: existing EXIT trap was preserved'

export BG_OPT_DIR="$work/opt" IMAGE_TAG=sha-test
mkdir -p "$BG_OPT_DIR/green" "$work/bin" /etc/nginx/sites-enabled
printf 'DOCKER_IMAGE=mythicc123/multi-container-service:sha-old\n' > "$BG_OPT_DIR/green/.env"
printf 'blue\n' > /var/run/blue-green-state
ln -s /etc/nginx/sites-available/blue-green-blue.conf /etc/nginx/sites-enabled/blue-green
cat > "$work/bin/docker" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$work/docker-calls"
if [[ "$*" == 'compose pull' ]]; then exit 42; fi
exit 1
STUB
cat > "$work/bin/sudo" <<'STUB'
#!/usr/bin/env bash
touch "$work/switch-attempt"
exit 1
STUB
chmod +x "$work/bin/"*
export PATH="$work/bin:$PATH"

run_deploy() {
    cat scripts/deploy-lock.sh scripts/deploy-remote.sh | bash -s
}

expect_exit 42 run_deploy
[[ $(cat "$work/docker-calls") == 'compose pull' ]] || fail 'Deploy did not reach compose pull'
[[ ! -e "$DEPLOY_LOCK_DIR" ]] || fail 'Failed pull leaked lock'
echo 'PASS: streamed deploy released lock after failed compose pull'

rm "$work/docker-calls"
start_holder
LOCK_TIMEOUT=1 expect_exit 1 run_deploy > "$work/deploy-output" 2>&1
grep -F 'could not acquire deployment lock' "$work/deploy-output" >/dev/null || fail 'Deploy did not time out at the lock'
[[ ! -e "$work/docker-calls" && ! -e "$work/switch-attempt" ]] || fail 'Blocked deploy called Docker or tried to switch'
[[ $(cat /var/run/blue-green-state) == blue ]] || fail 'Blocked deploy changed state'
[[ $(readlink /etc/nginx/sites-enabled/blue-green) == /etc/nginx/sites-available/blue-green-blue.conf ]] ||
    fail 'Blocked deploy changed Nginx symlink'
touch "$work/stop"
wait "$holder"
echo 'PASS: streamed deploy timed out without pulling an image or switching Nginx'
CONTAINER
