#!/usr/bin/env bash
# Linux/Bash library. Acquisition installs an EXIT trap and handles INT, TERM
# and HUP unless already ignored. Existing non-empty handlers are rejected.

_deploy_lock_snapshot() {
    local dir=$1
    if [[ -f "$dir/data" ]]; then
        printf 'DATA\n'
        cat -- "$dir/data"
    elif [[ -d "$dir" ]]; then
        # Include directory identity so cleanup can detect replacement.
        stat -c 'DIR %Y %d %i' -- "$dir"
    elif [[ -e "$dir" || -L "$dir" ]]; then
        printf 'OTHER\n'
    fi
}

# Return 0 for free, 1 for held, 2 for stale.
_deploy_lock_state() {
    local snapshot=$1 now key value pid='' host='' expires='' created
    [[ -n "$snapshot" ]] || return 0
    now=$(date +%s)
    case "$snapshot" in
        DATA$'\n'*)
            while IFS='=' read -r key value; do
                case "$key" in
                    PID) pid=$value ;;
                    HOSTNAME) host=$value ;;
                    TTL_EPOCH) expires=$value ;;
                esac
            done <<< "${snapshot#*$'\n'}"
            if [[ "$expires" =~ ^[0-9]{1,12}$ ]] && (( 10#$expires < now )); then
                return 2
            fi
            if [[ "$host" == "$(hostname)" && "$pid" =~ ^[1-9][0-9]*$ && ! -e "/proc/$pid" ]]; then
                return 2
            fi
            ;;
        'DIR '*)
            read -r _ created _ <<< "$snapshot"
            if (( created + ${LOCK_TTL:-1800} < now )); then
                return 2
            fi
            ;;
    esac
    return 1
}

_deploy_lock_describe() {
    case "$1" in
        DATA$'\n'*) printf '%s\n' "${1#*$'\n'}" ;;
        'DIR '*) echo 'Lock metadata has not been published.' ;;
        OTHER) echo 'Unexpected object at lock path. Inspect it on the host.' ;;
    esac
}

deploy_lock_status() {
    local dir="${DEPLOY_LOCK_DIR:-/tmp/blue-green-deploy.lock}" snapshot state=0
    snapshot=$(_deploy_lock_snapshot "$dir") || return 3
    _deploy_lock_state "$snapshot" || state=$?
    case "$state" in
        0) echo 'LOCK STATUS: FREE' ;;
        1) echo 'LOCK STATUS: HELD' ;;
        2) echo 'LOCK STATUS: STALE' ;;
    esac
    _deploy_lock_describe "$snapshot"
    return "$state"
}

# All changes to the directory share the sidecar, which must stay at a stable
# path. Waiters never hold it while sleeping or while running a deployment.
_deploy_lock_reclaim() (
    local dir=$1 expected=$2 current state=0
    flock -n 9 || return 1
    current=$(_deploy_lock_snapshot "$dir") || return 1
    # Compare the entire snapshot, including TOKEN when metadata exists.
    [[ "$current" == "$expected" ]] || return 1
    _deploy_lock_state "$current" || state=$?
    [[ "$state" == 2 ]] || return 1
    rm -rf -- "$dir" || return 1
    echo 'STALE LOCK REMOVED'
) 9>>"$1.reclaim"

deploy_lock_cleanup() {
    local dir="${DEPLOY_LOCK_DIR:-/tmp/blue-green-deploy.lock}" snapshot state=0
    snapshot=$(_deploy_lock_snapshot "$dir") || return 1
    _deploy_lock_state "$snapshot" || state=$?
    if [[ "$state" == 2 ]]; then
        _deploy_lock_reclaim "$dir" "$snapshot" || {
            echo 'CLEANUP: lock changed, is busy, or could not be removed.' >&2
            return 1
        }
    else
        echo 'CLEANUP: no stale lock found.'
    fi
}

_deploy_lock_create() (
    local dir=$1 token=$2 pid=$3 ttl=$4 now
    flock -n 9 || return 1
    mkdir -m 700 -- "$dir" 2>/dev/null || return 1
    if now=$(date +%s) &&
        printf '%s\n' "TOKEN=$token" "PID=$pid" "HOSTNAME=$(hostname)" \
            "ACQUIRED_AT=$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
            "GITHUB_RUN_ID=${GITHUB_RUN_ID:-local}" "GITHUB_RUN_URL=${GITHUB_RUN_URL:--}" \
            "TTL_EPOCH=$((now + ttl))" > "$dir/data.tmp" &&
        mv -- "$dir/data.tmp" "$dir/data"; then
        return 0
    fi
    rm -rf -- "$dir"
    return 2
) 9>>"$1.reclaim"

_deploy_lock_remove_owned() (
    local dir=$1 token=$2
    flock 9 || return 1
    if ! grep -Fxq -- "TOKEN=$token" "$dir/data" 2>/dev/null; then
        echo 'WARNING: lock token does not match. Leaving the lock in place.' >&2
        return 1
    fi
    rm -rf -- "$dir" || return 1
    echo 'LOCK RELEASED'
) 9>>"$1.reclaim"

deploy_lock_release() {
    [[ -n "${_deploy_lock_token:-}" ]] || return 0
    if ! _deploy_lock_remove_owned "$_deploy_lock_dir" "$_deploy_lock_token"; then
        return 1
    fi
    trap - "${_deploy_lock_traps[@]}"
    unset _deploy_lock_token _deploy_lock_dir _deploy_lock_traps
}

deploy_lock_acquire() {
    # Keep the default TTL above the deploy workflow step's timeout-minutes.
    local ttl="${LOCK_TTL:-1800}" timeout="${LOCK_TIMEOUT:-300}" poll="${LOCK_POLL_INTERVAL:-2}"
    local dir="${DEPLOY_LOCK_DIR:-/tmp/blue-green-deploy.lock}" pid=${BASHPID:-$$}
    local snapshot state result deadline previous='unobserved' remaining signal
    local -a hooks=(EXIT)
    for signal in EXIT INT TERM HUP; do
        case "$(trap -p "$signal")" in
            '') [[ "$signal" == EXIT ]] || hooks+=("$signal") ;;
            "trap -- '' "*) ;; # Background shells and nohup can inherit ignored signals.
            *)
                echo "ERROR: deploy_lock_acquire cannot replace an existing $signal handler." >&2
                return 1
                ;;
        esac
    done
    if [[ ! "$ttl" =~ ^[1-9][0-9]{0,8}$ || ! "$timeout" =~ ^(0|[1-9][0-9]{0,8})$ ||
          ! "$poll" =~ ^[0-9]{1,8}(\.[0-9]+)?$ ]]; then
        echo 'ERROR: invalid deployment lock timing settings.' >&2
        return 1
    fi
    if ! (umask 077; : >> "$dir.reclaim"); then
        return 1
    fi
    read -r _deploy_lock_token < /proc/sys/kernel/random/uuid || return 1
    _deploy_lock_dir=$dir
    _deploy_lock_traps=("${hooks[@]}")
    # Install traps before mkdir so a signal around publication can release it.
    for signal in "${hooks[@]}"; do
        case "$signal" in
            EXIT) trap 'deploy_lock_release || true' EXIT ;;
            INT) trap 'exit 130' INT ;;
            TERM) trap 'exit 143' TERM ;;
            HUP) trap 'exit 129' HUP ;;
        esac
    done

    deadline=$((SECONDS + timeout))
    while :; do
        result=0
        _deploy_lock_create "$dir" "$_deploy_lock_token" "$pid" "$ttl" || result=$?
        if [[ "$result" == 0 ]]; then
            echo "LOCK ACQUIRED: PID=$pid RUN=${GITHUB_RUN_ID:-local}"
            return 0
        fi
        if [[ "$result" == 2 ]]; then
            echo 'ERROR: could not publish deployment lock metadata.' >&2
            break
        fi

        snapshot=$(_deploy_lock_snapshot "$dir" 2>/dev/null) || snapshot=
        state=0
        _deploy_lock_state "$snapshot" || state=$?
        if [[ "$state" == 2 ]] && (( SECONDS < deadline )) &&
            _deploy_lock_reclaim "$dir" "$snapshot"; then
            continue
        fi
        remaining=$((deadline - SECONDS))
        if (( remaining <= 0 )); then
            echo "ERROR: could not acquire deployment lock within ${timeout}s." >&2
            _deploy_lock_describe "$snapshot" >&2
            break
        fi
        if [[ "$snapshot" != "$previous" ]]; then
            echo "Waiting for deployment lock at $dir" >&2
            _deploy_lock_describe "$snapshot" >&2
            previous=$snapshot
        fi
        if (( 10#${poll%%.*} >= remaining )); then
            sleep "$remaining"
        else
            sleep "$poll"
        fi
    done

    trap - "${_deploy_lock_traps[@]}"
    unset _deploy_lock_token _deploy_lock_dir _deploy_lock_traps
    return 1
}
