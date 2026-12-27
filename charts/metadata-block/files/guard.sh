#!/bin/bash
# The DaemonSet's container: installs pod-metadata-block on the node with a
# systemd unit that runs it at boot, then runs it every INTERVAL seconds, so
# that whatever flushes the rules (a firewall reload, a k3s-killall) is undone
# within that. With MODE=remove it takes all of it off the node instead.
#
# Everything runs in the node's mount namespace (nsenter -t 1 -m), with the
# node's own iptables and systemctl; the pod shares the node's network.
set -uo pipefail

MODE=${MODE:?}
INTERVAL=${INTERVAL:-10}
SRC=/config
SCRIPT=/usr/local/sbin/fairtier-pod-metadata-block
CONF=/etc/fairtier/pod-metadata-block.conf
UNIT=fairtier-pod-metadata-block.service
UNIT_FILE=/etc/systemd/system/$UNIT
READY=/tmp/ready

host() { nsenter -t 1 -m -- "$@"; }
log() { echo "$(date -u +%FT%TZ) $*"; }

has_systemd() { host sh -c 'command -v systemctl >/dev/null && [ -d /run/systemd/system ]'; }

# install src path mode: write path on the node if it differs; 0 if it did.
install_file() {
	if host cat "$2" 2>/dev/null | cmp -s - "$1"; then
		return 1
	fi
	# shellcheck disable=SC2016 # expanded by the node's sh, from its arguments
	host sh -c 'mkdir -p "${1%/*}" && cat >"$1.new" && chmod "$2" "$1.new" && mv -f "$1.new" "$1"' \
		sh "$2" "$3" <"$1" || { log "can't write $2 on the node"; exit 1; }
	log "wrote $2"
	return 0
}

remove() {
	rm -f "$READY"
	if has_systemd; then
		host systemctl disable "$UNIT" >/dev/null 2>&1
	fi
	# The chart's copy, not the node's: the node's may be gone already.
	host sh -s remove <"$SRC/pod-metadata-block.sh" || { log "removing the rules failed"; return 1; }
	host rm -f "$UNIT_FILE" "$SCRIPT" "$CONF" || return 1
	host rmdir /etc/fairtier 2>/dev/null
	if has_systemd; then
		host systemctl daemon-reload
	fi
	log "removed: pods are no longer kept off the metadata address on this node"
	touch "$READY"
}

trap 'exit 0' TERM INT

if [ "$MODE" = remove ]; then
	until remove; do sleep "$INTERVAL"; done
	while :; do sleep 3600 & wait $!; done
fi

install_file "$SRC/pod-metadata-block.sh" "$SCRIPT" 0755
install_file "$SRC/pod-metadata-block.conf" "$CONF" 0644
if has_systemd; then
	if install_file "$SRC/$UNIT" "$UNIT_FILE" 0644; then
		host systemctl daemon-reload
	fi
	if [ "$(host systemctl is-enabled "$UNIT" 2>/dev/null)" != enabled ]; then
		host systemctl enable "$UNIT" || { log "can't enable $UNIT"; exit 1; }
		log "enabled $UNIT: the rules are in place at boot, before k3s"
	fi
else
	# Without systemd nothing restores the rules at boot before the first pod.
	log "WARNING: no systemd on the node; after a reboot pods are kept off only once this pod runs"
fi

failing=0
while :; do
	if host "$SCRIPT" apply; then
		touch "$READY"
		[ "$failing" = 0 ] || log "rules in place again"
		failing=0
	else
		rm -f "$READY"
		[ "$failing" = 1 ] || log "ERROR: can't put the rules in place"
		failing=1
	fi
	sleep "$INTERVAL" &
	wait $!
done
