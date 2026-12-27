#!/bin/sh
# Keeps pods off the machine's metadata address. Installed on the node by
# workspace-gitops charts/metadata-block, which also runs it every few seconds;
# systemd runs it at boot, before k3s (fairtier-pod-metadata-block.service).
#
#   pod-metadata-block apply    install the rules, remove stale ones
#   pod-metadata-block check    exit 0 only if every rule is in place
#   pod-metadata-block remove   remove every rule this script installed
#
# The rules drop forwarded TCP and UDP to the listed destinations in the mangle
# table's FORWARD chain, so they hold for every pod from its first packet,
# whatever NetworkPolicy says and whenever it is applied: mangle comes before
# the filter table, where k3s's NetworkPolicy rules (and their ACCEPT) are. On
# a node, FORWARD carries what containers send; the node's own traffic and
# hostNetwork pods' go through OUTPUT and keep reaching the address, and so
# does a pod reaching an address the node holds itself (that is INPUT).
#
# Port 53 stays open: on some clouds (GCP, Oracle) the node's resolver is the
# metadata address, and CoreDNS, a pod, forwards to it. A metadata service's
# HTTP isn't on 53.
#
# Configuration, one key=value per line (no shell is evaluated):
#   destinations=169.254.0.0/16 fd00:ec2::254/128
set -u

CONF=${POD_METADATA_BLOCK_CONF:-/etc/fairtier/pod-metadata-block.conf}
# Chain names: this prefix and a checksum of the rules, so that a changed
# configuration fills a new chain before the old one goes.
PREFIX=FAIRTIER-MD-
# k3s ships iptables of its own and uses the host's when there is one; so does
# this. The second is where the k3s container image (k3d) has it.
K3S_AUX="/var/lib/rancher/k3s/data/current/bin/aux /bin/aux"
IPV6_PROC=${POD_METADATA_BLOCK_IPV6_PROC:-/proc/net/if_inet6}

log() { echo "pod-metadata-block: $*" >&2; }

tool() {
	if command -v "$1" >/dev/null 2>&1; then
		command -v "$1"
		return
	fi
	for dir in $K3S_AUX; do
		if [ -x "$dir/$1" ]; then
			echo "$dir/$1"
			return
		fi
	done
}

valid_cidr() {
	case $1 in
	'' | *[!0-9a-fA-F:./]* | */*/*) return 1 ;;
	*/*) return 0 ;;
	*) return 1 ;;
	esac
}

destinations=
read_conf() {
	if [ ! -r "$CONF" ]; then
		log "no configuration at $CONF"
		return 1
	fi
	while IFS= read -r line || [ -n "$line" ]; do
		case $line in
		destinations=*) destinations=${line#destinations=} ;;
		'' | '#'*) ;;
		*)
			log "unknown line in $CONF: $line"
			return 1
			;;
		esac
	done <"$CONF"
	for cidr in $destinations; do
		if ! valid_cidr "$cidr"; then
			log "not a CIDR in $CONF: $cidr"
			return 1
		fi
	done
	if [ -z "$destinations" ]; then
		log "$CONF needs destinations"
		return 1
	fi
}

# The CIDRs of one family (4 or 6) out of a list.
family() {
	for cidr in $2; do
		case $cidr in
		*:*) [ "$1" = 6 ] && echo "$cidr" ;;
		*) [ "$1" = 4 ] && echo "$cidr" ;;
		esac
	done
}

# Our chains in a family's mangle table.
chains() {
	"$1" -w 5 -t mangle -S 2>/dev/null | sed -n "s/^-N \(${PREFIX}[0-9]*\)\$/\1/p"
}

drop_chain() { # ipt chain
	while "$1" -w 5 -t mangle -D FORWARD -j "$2" 2>/dev/null; do :; done
	"$1" -w 5 -t mangle -F "$2" && "$1" -w 5 -t mangle -X "$2"
}

# The rules for a family, one "protocol destination" per line: each drops
# that protocol to that destination on every port but 53.
rules() {
	for dst in $(family "$1" "$destinations"); do
		echo "tcp $dst"
		echo "udp $dst"
	done
}

chain_for() { # rules
	echo "$PREFIX$(printf '%s\n' "$1" | cksum | cut -d' ' -f1)"
}

apply_family() { # fam ipt
	want=$(rules "$1")
	if [ -z "$want" ]; then
		for c in $(chains "$2"); do drop_chain "$2" "$c"; done
		return 0
	fi
	chain=$(chain_for "$want")
	"$2" -w 5 -t mangle -S "$chain" >/dev/null 2>&1 || "$2" -w 5 -t mangle -N "$chain" || return 1
	echo "$want" | while read -r proto dst; do
		"$2" -w 5 -t mangle -C "$chain" -d "$dst" -p "$proto" ! --dport 53 -j DROP 2>/dev/null ||
			"$2" -w 5 -t mangle -A "$chain" -d "$dst" -p "$proto" ! --dport 53 -j DROP || exit 1
	done || return 1
	if ! "$2" -w 5 -t mangle -C FORWARD -j "$chain" 2>/dev/null; then
		"$2" -w 5 -t mangle -I FORWARD 1 -j "$chain" || return 1
		log "IPv$1: pods may not reach $(family "$1" "$destinations" | tr '\n' ' ')(chain $chain)"
	fi
	for c in $(chains "$2"); do
		[ "$c" = "$chain" ] || drop_chain "$2" "$c" || return 1
	done
}

check_family() { # fam ipt
	want=$(rules "$1")
	[ -n "$want" ] || return 0
	chain=$(chain_for "$want")
	"$2" -w 5 -t mangle -C FORWARD -j "$chain" 2>/dev/null || return 1
	echo "$want" | while read -r proto dst; do
		"$2" -w 5 -t mangle -C "$chain" -d "$dst" -p "$proto" ! --dport 53 -j DROP 2>/dev/null || exit 1
	done
}

run() { # action
	status=0
	if [ "$1" != remove ]; then
		read_conf || return 1
	fi
	for fam in 4 6; do
		if [ "$fam" = 4 ]; then name=iptables; else name=ip6tables; fi
		ipt=$(tool "$name")
		if [ "$1" = remove ]; then
			[ -n "$ipt" ] || continue
			for c in $(chains "$ipt"); do drop_chain "$ipt" "$c" || status=1; done
			continue
		fi
		# No IPv6 in this kernel (ipv6.disable=1): nothing reaches an IPv6
		# address, and ip6tables would fail.
		if [ "$fam" = 6 ] && [ ! -e "$IPV6_PROC" ]; then continue; fi
		if [ -z "$ipt" ]; then
			if [ -n "$(rules "$fam")" ]; then
				log "no $name on this machine"
				status=1
			fi
			continue
		fi
		case $1 in
		apply) apply_family "$fam" "$ipt" || status=1 ;;
		check) check_family "$fam" "$ipt" || status=1 ;;
		esac
	done
	return $status
}

case ${1:-} in
apply | check | remove) run "$1" ;;
*)
	echo "usage: $0 apply|check|remove" >&2
	exit 2
	;;
esac
