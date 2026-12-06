#!/usr/bin/env bash
# Run on EC2: cat scripts/deploy-lock.sh scripts/ec2-lock.sh | ssh host bash -s -- status

main() {
    set -euo pipefail
    if ! declare -F deploy_lock_status >/dev/null; then
        # shellcheck source=scripts/deploy-lock.sh
        source "$(dirname "${BASH_SOURCE[0]}")/deploy-lock.sh"
    fi
    case "${1:-}" in
        status) deploy_lock_status ;;
        cleanup) deploy_lock_cleanup ;;
        *) echo 'Usage: ec2-lock.sh status|cleanup' >&2; return 1 ;;
    esac
}

main "$@" </dev/null
