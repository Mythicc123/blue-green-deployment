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
    printf '%s\n' TOKEN=planted "PID=$$" "HOSTNAME=$1" "TTL_EPOCH=$2" \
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

LOCK_TTL=4 start_holder
expires=$(sed -n 's/^TTL_EPOCH=//p' "$DEPLOY_LOCK_DIR/data")
kill -KILL "$holder"
expect_exit 137 wait "$holder"
[[ -f "$DEPLOY_LOCK_DIR/data" ]] || fail 'SIGKILL did not leave a lock for the test'
acquired_at=$(bash -euc '
    source scripts/deploy-lock.sh
    deploy_lock_acquire >&2
    date +%s
    deploy_lock_release >&2
')
(( acquired_at > expires )) || fail 'Contender acquired the lock before the lease expired'
[[ ! -e "$DEPLOY_LOCK_DIR" ]] || fail 'Expired local lease was not reclaimed and released'
echo 'PASS: lock left after SIGKILL was reclaimed only after the short lease expired'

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
expect_exit 1 cli status
sed -i 's/^TTL_EPOCH=.*/TTL_EPOCH=1/' "$DEPLOY_LOCK_DIR/data"
cli cleanup
[[ ! -e "$DEPLOY_LOCK_DIR" ]] || fail 'Expired lock remained after cleanup'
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
env_file="$BG_OPT_DIR/green/.env"
state_file=/var/run/blue-green-state
site_link=/etc/nginx/sites-enabled/blue-green
mkdir -p "$BG_OPT_DIR/green" "$work/bin" /etc/nginx/sites-enabled
printf 'DOCKER_IMAGE=mythicc123/multi-container-service:sha-old\n' > "$env_file"
printf 'blue\n' > "$state_file"
ln -s /etc/nginx/sites-available/blue-green-blue.conf "$site_link"
cat > "$work/bin/docker" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$work/docker-calls"
case "${DEPLOY_TEST_MODE:-pull-fails}:$*" in
    'pull-fails:compose pull') exit 42 ;;
    'pull-hangs:compose pull') exec sleep 10 ;;
    'orphan-up:compose pull') exit 0 ;;
    'orphan-up:compose up -d')
        printf '%s\n' "$$" > "$work/compose-worker.tmp"
        mv "$work/compose-worker.tmp" "$work/compose-worker"
        exec sleep 60
        ;;
    'success:compose pull' | 'success:compose up -d') exit 0 ;;
    *) exit 1 ;;
esac
STUB
cat > "$work/bin/sudo" <<'STUB'
#!/usr/bin/env bash
touch "$work/switch-attempt"
[[ "${DEPLOY_TEST_MODE:-}" == success ]] || exit 1
case "$1" in
    ln | tee) exec "$@" ;;
    nginx) [[ "$*" == 'nginx -t' || "$*" == 'nginx -s reload' ]] ;;
    *) exit 1 ;;
esac
STUB
cat > "$work/bin/curl" <<'STUB'
#!/usr/bin/env bash
[[ "${DEPLOY_TEST_MODE:-}" == success && "${@: -1}" == http://localhost:3002/health ]] || exit 1
printf '{"status":"ok"}\n'
STUB
chmod +x "$work/bin/"*
export PATH="$work/bin:$PATH"

run_deploy() {
    cat scripts/deploy-lock.sh scripts/deploy-remote.sh | bash -s
}

assert_no_switch() {
    [[ ! -e "$work/switch-attempt" ]] || fail 'Deploy attempted to switch Nginx'
    [[ $(cat "$state_file") == blue ]] || fail 'Deploy changed state'
    [[ $(readlink "$site_link") == /etc/nginx/sites-available/blue-green-blue.conf ]] ||
        fail 'Deploy changed the Nginx symlink'
}

expect_exit 42 run_deploy
[[ $(cat "$work/docker-calls") == 'compose pull' ]] || fail 'Deploy did not reach compose pull'
[[ ! -e "$DEPLOY_LOCK_DIR" ]] || fail 'Failed pull leaked lock'
assert_no_switch
echo 'PASS: streamed deploy released lock after failed compose pull'

rm "$work/docker-calls"
start_holder
LOCK_TIMEOUT=1 expect_exit 1 run_deploy > "$work/deploy-output" 2>&1
grep -F 'could not acquire deployment lock' "$work/deploy-output" >/dev/null || fail 'Deploy did not time out at the lock'
[[ ! -e "$work/docker-calls" ]] || fail 'Blocked deploy called Docker'
assert_no_switch
touch "$work/stop"
wait "$holder"
echo 'PASS: streamed deploy timed out without pulling an image or switching Nginx'

cat scripts/deploy-lock.sh scripts/deploy-remote.sh > "$work/deploy-script"
DEPLOY_TEST_MODE=orphan-up DEPLOY_UP_TIMEOUT=60 bash -s < "$work/deploy-script" > "$work/orphan-deploy" 2>&1 &
holder=$!
wait_for_file "$work/compose-worker"
worker=$(cat "$work/compose-worker")
[[ $(sed -n 's/^PID=//p' "$DEPLOY_LOCK_DIR/data") == "$holder" ]] || fail 'Incorrect deploy holder PID'
cp "$DEPLOY_LOCK_DIR/data" "$work/orphan-lock"
kill -KILL "$holder"
expect_exit 137 wait "$holder"
kill -0 "$worker" || fail 'Compose worker did not survive SIGKILL of the deploy shell'
LOCK_TIMEOUT=1 expect_exit 1 try_acquire > "$work/orphan-contender" 2>&1
grep -F 'could not acquire deployment lock' "$work/orphan-contender" >/dev/null ||
    fail 'Contender did not time out at the orphaned deploy lock'
cmp "$work/orphan-lock" "$DEPLOY_LOCK_DIR/data" || fail 'Contender changed the orphaned deploy lock'
kill -TERM "$worker" || fail 'Compose worker ended before the contender was blocked'
for ((attempt = 0; attempt < 100; attempt++)); do
    kill -0 "$worker" 2>/dev/null || break
    sleep 0.05
done
if kill -0 "$worker" 2>/dev/null; then fail 'Compose worker did not stop'; fi
assert_no_switch
# End the lease in the fixture after stopping the worker, so later tests can deploy.
sed -i 's/^TTL_EPOCH=.*/TTL_EPOCH=1/' "$DEPLOY_LOCK_DIR/data"
cli cleanup
[[ ! -e "$DEPLOY_LOCK_DIR" ]] || fail 'Expired orphaned deploy lock remained after cleanup'
rm "$work/docker-calls"
echo 'PASS: SIGKILL left Compose running and the contender respected the unexpired lease'

DEPLOY_TEST_MODE=pull-hangs DEPLOY_PULL_TIMEOUT=1 expect_exit 124 run_deploy
[[ $(cat "$work/docker-calls") == 'compose pull' ]] || fail 'Timed-out pull was followed by another Compose command'
[[ ! -e "$DEPLOY_LOCK_DIR" ]] || fail 'Timed-out pull leaked lock'
assert_no_switch
echo 'PASS: hung compose pull timed out and released the lock without switching Nginx'

rm "$work/docker-calls"
DEPLOY_PULL_TIMEOUT=1800 expect_exit 1 run_deploy > "$work/budget-output" 2>&1
grep -F 'insufficient time to release before LOCK_TTL' "$work/budget-output" >/dev/null ||
    fail 'Deploy did not reject timeouts that exceed the lease'
[[ ! -e "$work/docker-calls" && ! -e "$DEPLOY_LOCK_DIR" ]] || fail 'Invalid budget started a deploy'
assert_no_switch
echo 'PASS: deploy rejected a timeout budget that exceeds the lock lease'

printf 'PORT=3000\n' > "$env_file"
DEPLOY_TEST_MODE=success expect_exit 1 run_deploy > "$work/image-output" 2>&1
grep -F 'exactly one DOCKER_IMAGE assignment' "$work/image-output" >/dev/null ||
    fail 'Deploy did not report the missing assignment'
[[ ! -e "$work/docker-calls" ]] || fail 'Deploy called Compose with a missing image assignment'
[[ ! -e "$DEPLOY_LOCK_DIR" ]] || fail 'Missing image assignment leaked lock'
assert_no_switch
echo 'PASS: deploy rejected a missing image assignment before Compose or Nginx'

printf 'PORT=3000\n \tDOCKER_IMAGE=mythicc123/multi-container-service:sha-old\n' > "$env_file"
DEPLOY_TEST_MODE=success expect_exit 0 run_deploy
[[ $(cat "$env_file") == $'PORT=3000\nDOCKER_IMAGE=mythicc123/multi-container-service:sha-test' ]] ||
    fail 'Deploy did not rewrite the indented image assignment'
[[ $(cat "$work/docker-calls") == $'compose pull\ncompose up -d' ]] || fail 'Deploy did not run pull and up'
[[ $(cat "$state_file") == green ]] || fail 'Successful deploy did not record green'
[[ $(readlink "$site_link") == /etc/nginx/sites-available/blue-green-green.conf ]] ||
    fail 'Successful deploy did not switch the Nginx symlink to green'
[[ ! -e "$DEPLOY_LOCK_DIR" ]] || fail 'Successful deploy leaked lock'
echo 'PASS: deploy rewrote the indented image assignment and switched to green'
CONTAINER
