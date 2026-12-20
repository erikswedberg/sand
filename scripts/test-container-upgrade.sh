#!/usr/bin/env bash
# Host-side upgrade test for a new apple/container version.
#
# Run on the Mac (not inside a sandbox), from the top of a sand checkout:
#
#   scripts/test-container-upgrade.sh run      # upgrade, then test (restarts all containers)
#   scripts/test-container-upgrade.sh soak     # an hour or more later: test sandboxes still healthy
#   scripts/test-container-upgrade.sh cleanup  # remove the test sandboxes
#
# `run` installs the apple/container version pinned in scripts/install-apple-container.sh
# and installs sand from this checkout. That restarts the container system, so every
# running sandbox stops. Everything is appended to container-upgrade-test.log.
set -uo pipefail

MODE=${1:?usage: $0 run|soak|cleanup}
LOG=container-upgrade-test.log
PLAIN=cupgrade-plain
FILTERED=cupgrade-filtered
HOST_PORT=38455
FAILED=""
FAILED_COUNT=0

[[ $(uname -s) == Darwin ]] || { echo "run this on the macOS host" >&2; exit 2; }
[[ -x scripts/install-apple-container.sh ]] || { echo "run this from the top of a sand checkout" >&2; exit 2; }
WANT=$(sed -n 's/^CONTAINER_PKG_VERSION=//p' scripts/install-apple-container.sh)

exec > >(tee -a "$LOG") 2>&1
echo "=== $MODE $(date -Iseconds) $(git rev-parse --abbrev-ref HEAD)@$(git rev-parse --short HEAD) want container $WANT"

# step NAME COMMAND...: run COMMAND, record the result, keep going.
step() {
	local name=$1
	shift
	echo "--- $name"
	if "$@"; then
		echo "PASS: $name"
	else
		echo "FAIL: $name (exit $?)"
		FAILED="$FAILED  $name"$'\n'
		FAILED_COUNT=$((FAILED_COUNT + 1))
	fi
}

# info COMMAND...: run COMMAND for the log only.
info() {
	echo "--- info: $*"
	"$@" || true
}

finish() {
	echo "=== $MODE done: $FAILED_COUNT failed"
	printf '%s' "$FAILED"
	exit $((FAILED_COUNT > 0))
}

# sand new wants a tty; `script` provides one and "exit" leaves the shell it opens.
new_sandbox() {
	printf 'exit\n' | script -q /dev/null sand new --tmux=false --atch=false "$@"
}

container_version_matches() {
	container --version | grep -F "$WANT"
}

ssh_agent_reachable() {
	# ssh-add -l exits 0 with keys, 1 with an empty agent, 2 when no agent is reachable.
	sand exec "$PLAIN" ssh-add -l
	(($? < 2))
}

host_port_reachable() {
	local dir token got
	dir=$(mktemp -d)
	token="token-$RANDOM-$RANDOM"
	echo "$token" >"$dir/token"
	python3 -m http.server "$HOST_PORT" --bind 127.0.0.1 --directory "$dir" &
	local server=$!
	got=$(sand exec "$PLAIN" curl -fsS --retry 5 --retry-connrefused -m 20 "http://host.sand:$HOST_PORT/token")
	kill "$server"
	wait "$server" 2>/dev/null
	rm -rf "$dir"
	[[ $got == "$token" ]]
}

export_fs_works() {
	local out
	out=$(mktemp -d)/rootfs.tar
	sand export-fs -o "$out" "$PLAIN" && [[ -s $out ]]
	local rc=$?
	rm -rf "$(dirname "$out")"
	return "$rc"
}

blocked_domain_is_blocked() {
	! sand exec "$FILTERED" curl -fsS -m 15 -o /dev/null https://example.com
}

healthy() {
	sand exec "$1" sh -c 'whoami && df -h / && touch ~/.cupgrade-write && rm ~/.cupgrade-write'
}

case $MODE in
run)
	info container --version
	info sand --version
	info sand ls

	step "install apple/container $WANT" ./scripts/install-apple-container.sh
	step "container reports $WANT" container_version_matches
	step "install sand from this checkout" task install
	hash -r
	info sand build-info
	step "sand ls works after upgrade" sand ls

	# Default image, caches (named volumes), ssh-agent and the fork's --host-port.
	step "create sandbox" new_sandbox --caches-mise --caches-apk --ssh-agent --host-port "$HOST_PORT" "$PLAIN"
	step "exec in sandbox" sand exec "$PLAIN" whoami
	step "egress works" sand exec "$PLAIN" curl -fsS -m 15 -o /dev/null https://github.com
	step "ssh-agent reachable" ssh_agent_reachable
	step "--host-port reaches host loopback" host_port_reachable
	step "export-fs" export_fs_works
	step "stats" sand stats "$PLAIN"
	step "stop" sand stop "$PLAIN"
	step "start" sand start --ssh-agent "$PLAIN"
	step "exec after restart" sand exec "$PLAIN" whoami
	step "--host-port after restart" host_port_reachable

	# Custom kernel and custom init image are only used with egress filtering.
	step "install eBPF support" sand install-ebpf-support
	step "create filtered sandbox" new_sandbox --allowed-domains-file vminit/allowed-domains.txt "$FILTERED"
	info sand exec "$FILTERED" uname -r
	step "allowed domain reachable" sand exec "$FILTERED" curl -fsS -m 15 -o /dev/null https://github.com
	step "other domain blocked" blocked_domain_is_blocked

	info sand ls
	info sand log "$PLAIN"
	info sand log "$FILTERED"
	echo "Sandboxes $PLAIN and $FILTERED are left running. In an hour or more: $0 soak"
	;;
soak)
	# container trims each running container's rootfs and read-write volumes hourly.
	info sand ls
	step "$PLAIN healthy" healthy "$PLAIN"
	step "$FILTERED healthy" healthy "$FILTERED"
	step "--host-port still works" host_port_reachable
	;;
cleanup)
	step "remove test sandboxes" sand rm -f "$PLAIN" "$FILTERED"
	;;
*)
	echo "unknown mode $MODE" >&2
	exit 2
	;;
esac
finish
