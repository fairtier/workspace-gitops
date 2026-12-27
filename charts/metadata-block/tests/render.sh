#!/usr/bin/env bash
# Checks for charts/metadata-block: the render, the root Application, and the
# node script against a stand-in iptables that keeps its rules in a file. Run
# from anywhere with helm 3 on PATH. Prints what failed and exits non-zero.
set -uo pipefail
chart=$(cd "$(dirname "$0")/.." && pwd)
root=$(cd "$chart/../root" && pwd)
failed=0
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

render() { helm template metadata-block "$chart" -n kube-system "$@" 2>&1; }
ok() { echo "ok   $1"; }
bad() { echo "FAIL $1"; failed=1; }
has() { [[ "$1" == *"$2"* ]]; }
expect() { if has "$2" "$3"; then ok "$1"; else bad "$1: missing $3"; fi; }
refuse() { if has "$2" "$3"; then bad "$1: found $3"; else ok "$1"; fi; }
fails() { local out; if out=$(helm template metadata-block "$chart" -n kube-system "${@:3}" 2>&1); then bad "$1: rendered"; elif has "$out" "$2"; then ok "$1"; else bad "$1: other error: $out"; fi; }

# --- Render ------------------------------------------------------------------
out=$(render)
expect "DaemonSet" "$out" "kind: DaemonSet"
expect "on the node's network" "$out" "hostNetwork: true"
expect "in the node's PID namespace (nsenter)" "$out" "hostPID: true"
expect "every node" "$out" $'tolerations:\n        - operator: Exists'
expect "not evicted first" "$out" "priorityClassName: system-node-critical"
expect "no API token" "$out" "automountServiceAccountToken: false"
expect "image pinned by digest" "$out" "image: alpine/k8s:1.36.4@sha256:"
expect "enforce by default" "$out" $'name: MODE\n              value: "enforce"'
refuse "no source match" "$out" "pod_cidrs"
expect "boot unit runs again after an nftables restart" "$out" "PartOf=nftables.service"
expect "metadata destinations" "$out" "destinations=169.254.0.0/16 100.100.100.200/32 fd00:ec2::254/128"
expect "boot unit before k3s" "$out" "Before=k3s.service k3s-agent.service"
expect "boot unit after firewall loaders" "$out" "After=nftables.service"
expect "config checksum on the pod" "$out" "checksum/config:"
expect "remove mode" "$(render --set mode=remove)" $'name: MODE\n              value: "remove"'
fails "unknown mode" "mode must be enforce or remove" --set mode=audit
for d in '$(reboot)/32' 0.0.0.0/0 10.42.0.0/16 169.254.0.0/8 169.254.0.0 fd00::/8 ::/0 100.100.100.0/24; do
  fails "destination $d refused" "must lie inside 169.254.0.0/16" --set "destinations={$d}"
done
expect "one metadata address" "$(render --set 'destinations={169.254.169.254/32}')" "destinations=169.254.169.254/32"
fails "empty destinations" "destinations is empty" --set 'destinations=null'

# --- Root Application ----------------------------------------------------------
rroot() { helm template root "$root" --set targetRevision=abc --set slug=t "$@" 2>&1; }
out=$(rroot)
expect "root: Application by default" "$out" "path: charts/metadata-block"
expect "root: wave -1" "$out" $'name: metadata-block\n  namespace: argocd\n  annotations:\n    argocd.argoproj.io/sync-wave: "-1"'
expect "root: into kube-system" "$out" $'path: charts/metadata-block\n    helm:\n      releaseName: metadata-block\n      parameters:\n        - name: mode\n          value: "enforce"\n  destination:\n    server: https://kubernetes.default.svc\n    namespace: kube-system'
expect "root: remove passed on" "$(rroot --set metadataBlock=remove)" $'- name: mode\n          value: "remove"'
refuse "root: off, no Application" "$(rroot --set metadataBlock=off)" "path: charts/metadata-block"
if out=$(rroot --set metadataBlock=false); then bad "root: false refused: rendered"; elif has "$out" "metadataBlock must be enforce, remove or off"; then ok "root: false refused"; else bad "root: false refused: $out"; fi

# --- The node script, against a stand-in iptables ------------------------------
# Keeps "table chain rule..." lines in $STATE; supports what the script uses.
mkdir -p "$work/bin"
cat >"$work/bin/iptables" <<'EOF'
#!/usr/bin/env bash
state=${STATE:?}.$(basename "$0")
touch "$state"
[ "$1" = -w ] && shift 2
[ "$1" = -t ] && { table=$2; shift 2; }
op=$1; shift
chain=${1:-}; shift || true
rule="$*"
case $op in
-S)
  if [ -n "$chain" ]; then grep -q "^$table N $chain\$" "$state" || exit 1; fi
  grep "^$table N " "$state" | sed "s/^$table N /-N /"
  grep "^$table A " "$state" | sed "s/^$table A /-A /" ;;
-N) grep -q "^$table N $chain\$" "$state" && exit 1; echo "$table N $chain" >>"$state" ;;
-C) grep -qxF "$table A $chain $rule" "$state" ;;
-A) echo "$table A $chain $rule" >>"$state" ;;
-I) n=$1; shift; rule="$*"; { echo "$table A $chain $rule"; cat "$state"; } >"$state.t"; mv "$state.t" "$state" ;;
-D) grep -qxF "$table A $chain $rule" "$state" || exit 1
    awk -v l="$table A $chain $rule" '!d && $0==l {d=1; next} {print}' "$state" >"$state.t"; mv "$state.t" "$state" ;;
-F) grep -vF "$table A $chain " "$state" >"$state.t"; mv "$state.t" "$state" ;;
-X) grep -q "^$table A .* -j $chain\$" "$state" && exit 1
    grep -vxF "$table N $chain" "$state" >"$state.t"; mv "$state.t" "$state" ;;
*) echo "stand-in iptables: $op not supported" >&2; exit 2 ;;
esac
EOF
chmod +x "$work/bin/iptables"
ln -s iptables "$work/bin/ip6tables"
script="$chart/files/pod-metadata-block.sh"
conf="$work/conf"
export STATE="$work/state" POD_METADATA_BLOCK_CONF="$conf"
node() { PATH="$work/bin:/usr/bin:/bin" sh "$script" "$@" 2>"$work/err"; }
v4() { cat "$STATE.iptables" 2>/dev/null; }
v6() { cat "$STATE.ip6tables" 2>/dev/null; }

printf 'destinations=169.254.0.0/16\n' >"$conf"
if node check; then bad "script: check before apply"; else ok "script: check fails before apply"; fi
if node apply; then ok "script: apply"; else bad "script: apply: $(cat "$work/err")"; fi
expect "script: drop TCP to link-local but DNS" "$(v4)" "-d 169.254.0.0/16 -p tcp ! --dport 53 -j DROP"
expect "script: drop UDP to link-local but DNS" "$(v4)" "-d 169.254.0.0/16 -p udp ! --dport 53 -j DROP"
refuse "script: no source match" "$(v4)" " -s "
expect "script: jump from FORWARD" "$(v4)" "mangle A FORWARD -j FAIRTIER-MD-"
refuse "script: no IPv6 rules without an IPv6 destination" "$(v6)" "FAIRTIER-MD-"
if node check; then ok "script: check after apply"; else bad "script: check after apply"; fi
before=$(v4)
node apply
if [ "$(v4)" = "$before" ]; then ok "script: apply is idempotent"; else bad "script: apply changed the rules again"; fi

chain=$(sed -n 's/^mangle N //p' "$STATE.iptables")
grep -v "FORWARD -j $chain" "$STATE.iptables" >"$work/t"; mv "$work/t" "$STATE.iptables"
if node check; then bad "script: check without the jump"; else ok "script: check notices a missing jump"; fi
node apply
expect "script: apply puts the jump back" "$(v4)" "mangle A FORWARD -j $chain"

printf 'destinations=169.254.169.254/32 fd00:ec2::254/128\n' >"$conf"
node apply
refuse "script: a new configuration drops the old chain" "$(v4)" "$chain"
expect "script: a new configuration fills a new chain" "$(v4)" "-d 169.254.169.254/32 -p tcp ! --dport 53 -j DROP"
expect "script: IPv6 destination in ip6tables" "$(v6)" "-d fd00:ec2::254/128 -p tcp ! --dport 53 -j DROP"
refuse "script: no mixed families" "$(v4)" "fd00"
if [ "$(grep -c 'A FORWARD' "$STATE.iptables")" = 1 ]; then ok "script: one jump"; else bad "script: jumps: $(grep 'A FORWARD' "$STATE.iptables")"; fi

printf 'destinations=$(reboot)\n' >"$conf"
if node apply; then bad "script: refuses a bad configuration"; else ok "script: refuses a bad configuration"; fi
expect "script: says why" "$(cat "$work/err")" "not a CIDR"
printf 'destinations=169.254.0.0/16\nrun=reboot\n' >"$conf"
if node apply; then bad "script: refuses an unknown line"; else ok "script: refuses an unknown line"; fi

node remove
refuse "script: remove takes IPv4 off" "$(v4)" "FAIRTIER-MD-"
refuse "script: remove takes IPv6 off" "$(v6)" "FAIRTIER-MD-"

printf 'destinations=169.254.0.0/16\n' >"$conf"
if PATH="/nonexistent" /bin/sh "$script" apply 2>"$work/err"; then bad "script: no iptables"; else expect "script: no iptables says so" "$(cat "$work/err")" "no iptables on this machine"; fi

# IPv6 off in the kernel: the IPv4 rules alone, and apply succeeds.
printf 'destinations=169.254.0.0/16 fd00:ec2::254/128\n' >"$conf"
node remove
if POD_METADATA_BLOCK_IPV6_PROC="$work/no-ipv6" node apply; then ok "script: IPv6 off, apply succeeds"; else bad "script: IPv6 off: $(cat "$work/err")"; fi
expect "script: IPv6 off, IPv4 rules" "$(v4)" "-d 169.254.0.0/16 -p tcp ! --dport 53 -j DROP"
refuse "script: IPv6 off, no IPv6 rules" "$(v6)" "FAIRTIER-MD-"
if POD_METADATA_BLOCK_IPV6_PROC="$work/no-ipv6" node check; then ok "script: IPv6 off, check passes"; else bad "script: IPv6 off, check"; fi
node remove

# No ip6tables: the IPv4 rules still go in, and apply says what's missing.
# Only the tools the script uses, so that no real ip6tables is found.
mkdir -p "$work/bin4"
ln -s "$work/bin/iptables" "$work/bin4/iptables"
for t in sed cksum cut tr cat grep awk mv touch basename bash; do ln -s "$(command -v "$t")" "$work/bin4/$t"; done
if PATH="$work/bin4" "$(command -v sh)" "$script" apply 2>"$work/err"; then bad "script: no ip6tables fails"; else expect "script: no ip6tables says so" "$(cat "$work/err")" "no ip6tables on this machine"; fi
expect "script: no ip6tables, IPv4 rules all the same" "$(v4)" "-d 169.254.0.0/16 -p udp ! --dport 53 -j DROP"
node remove

if command -v shellcheck >/dev/null; then
  if shellcheck -s sh "$script" && shellcheck -s bash "$chart/files/guard.sh"; then ok "shellcheck"; else bad "shellcheck"; fi
fi

exit "$failed"
