#!/bin/sh
# Starts what cosmic/wireguard/interop_test.tl meets: `wg` and the
# kernel's own WireGuard, on an interface with the addresses 10.77.0.1 and
# fd77::1. It has two peers, both the test's own tunnels: one that
# connects to it with a preshared key, and one that it connects to itself.
#
#     sh .github/scripts/wireguard-interop.sh start
#     sh .github/scripts/wireguard-interop.sh logs
#     sh .github/scripts/wireguard-interop.sh stop
#
# It works in the network namespace of the leg's container (`cosmic-leg`)
# where there is one, so that the test, run in that container, finds the
# interface there, and else in this one, as root. For a run by hand on
# another machine, `wireguard-go` stands in where the kernel has no
# WireGuard, and a kernel with no IPv6 leaves fd77::1 out.
#
# `start` writes COSMIC_WIREGUARD_INTEROP to $GITHUB_ENV, or to standard
# output where that is not set: the two config files of the test's
# tunnels, as `wg-quick` takes them, in base64 and apart by a space.
# `logs` prints how the interface stands; `stop` removes it.
set -eu

LINK=wgcosmic
PORT=51877
TEST_PORT=51878

root() {
  if [ "$(id -u)" = 0 ]; then "$@"; else sudo "$@"; fi
}

# Runs `$@` as root in the namespace of the test.
inside() {
  pid=$(docker inspect -f '{{.State.Pid}}' cosmic-leg 2>/dev/null || :)
  if [ -n "$pid" ]; then root nsenter -t "$pid" -n "$@"; else root "$@"; fi
}

start() {
  own6=", fd77::2/64"
  [ -e /proc/sys/net/ipv6 ] || own6=
  if ! command -v wg >/dev/null; then
    root apt-get -o Acquire::Retries=5 update
    root apt-get -o Acquire::Retries=5 install -y --no-install-recommends wireguard-tools
  fi
  umask 077
  dir=$(mktemp -d)
  trap 'rm -rf "$dir"' EXIT
  for name in own dialer listener; do
    wg genkey >"$dir/$name.key"
    wg pubkey <"$dir/$name.key" >"$dir/$name.pub"
  done
  wg genpsk >"$dir/psk"
  cat >"$dir/own.conf" <<END
[Interface]
PrivateKey = $(cat "$dir/own.key")
ListenPort = $PORT

[Peer]
PublicKey = $(cat "$dir/dialer.pub")
PresharedKey = $(cat "$dir/psk")
AllowedIPs = 10.77.0.2/32, fd77::2/128

[Peer]
PublicKey = $(cat "$dir/listener.pub")
AllowedIPs = 10.77.0.3/32
Endpoint = 127.0.0.1:$TEST_PORT
END
  cat >"$dir/dialer.conf" <<END
[Interface]
PrivateKey = $(cat "$dir/dialer.key")
Address = 10.77.0.2/24$own6

[Peer]
PublicKey = $(cat "$dir/own.pub")
PresharedKey = $(cat "$dir/psk")
AllowedIPs = 10.77.0.0/24, fd77::/64
Endpoint = 127.0.0.1:$PORT
END
  cat >"$dir/listener.conf" <<END
[Interface]
PrivateKey = $(cat "$dir/listener.key")
Address = 10.77.0.3/24
ListenPort = $TEST_PORT

[Peer]
PublicKey = $(cat "$dir/own.pub")
AllowedIPs = 10.77.0.1/32
END
  inside ip link add "$LINK" type wireguard || inside wireguard-go "$LINK"
  inside wg setconf "$LINK" "$dir/own.conf"
  inside ip address add 10.77.0.1/24 dev "$LINK"
  if [ -n "$own6" ]; then
    # Docker turns IPv6 off in a container.
    inside sysctl -q -w "net.ipv6.conf.$LINK.disable_ipv6=0"
    inside ip address add fd77::1/64 dev "$LINK" nodad
  fi
  inside ip link set "$LINK" mtu 1420 up
  first=$(base64 -w 0 "$dir/dialer.conf")
  second=$(base64 -w 0 "$dir/listener.conf")
  if [ -n "${GITHUB_ENV:-}" ]; then
    # The log shows a job's environment, and these hold private keys.
    echo "::add-mask::$first"
    echo "::add-mask::$second"
  fi
  echo "COSMIC_WIREGUARD_INTEROP=$first $second" >>"${GITHUB_ENV:-/dev/stdout}"
}

case ${1:-} in
  start) start ;;
  logs)
    # Not `wg showconf`, which prints the private key.
    inside wg show "$LINK" || :
    inside ip -s address show "$LINK" || :
    ;;
  stop) inside ip link delete "$LINK" 2>/dev/null || : ;;
  *)
    echo "usage: wireguard-interop.sh start|logs|stop" >&2
    exit 2
    ;;
esac
