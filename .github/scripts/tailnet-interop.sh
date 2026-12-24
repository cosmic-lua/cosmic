#!/bin/sh
# Starts what cosmic/tailnet/interop_test.tl meets: headscale (control
# and its embedded DERP, over plain HTTP at 127.0.0.1:8080) and two
# tailscaled nodes in userspace mode, `gopeer` and `derppeer`, all in
# the network namespace of the leg's container (`cosmic-leg`), so the
# test, run in that container, finds them on its own loopback. gopeer is
# a user's, derppeer a tagged node. gopeer's /tmp is a directory the leg's
# container sees too: its LocalAPI socket, `tailscaled.sock`, is there, and
# it is an exit node, whose routes headscale approves, and
# its `tailscale serve` passes port 81 to `web.sock` there, which the test
# listens at.
#
#     sh .github/scripts/tailnet-interop.sh start
#     sh .github/scripts/tailnet-interop.sh logs
#     sh .github/scripts/tailnet-interop.sh stop
#
# `start`, on the host, writes COSMIC_TAILNET_INTEROP (the control URL,
# a reusable auth key, the SOCKS5 ports of gopeer and derppeer, and
# gopeer's /tmp) to $GITHUB_ENV, which leg-shell passes to the container
# as it passes every COSMIC_* name.
# `logs` prints each container's log; `stop` removes them.
#
# The images are pinned by digest: a new headscale or tailscale is a
# change of this file, tested by a manual run of tailnet-interop.yml on its
# branch (`gh workflow run tailnet-interop.yml --ref <branch>`).
set -eu

HEADSCALE=headscale/headscale@sha256:f549a444481d7ab0ad8b506a7ee43cadb00001a20fbaec34b56f8ccb136735e0 # v0.29.8
TAILSCALE=tailscale/tailscale@sha256:b6f00ab1c0a8423591e587847c58ac21f64c043fc644a161a7f85791dbd94f45 # v1.106.6
NET=container:cosmic-leg
URL=http://127.0.0.1:8080
SOCKS=1055
TAGGED_SOCKS=1056
NAMES="interop-headscale interop-gopeer interop-derppeer"

# Runs `$@` until it succeeds, at most `tries` times a second apart; once
# it gives up, runs it once more to show its error.
retry() {
  tries=$1
  shift
  n=0
  until "$@" >/dev/null 2>&1; do
    n=$((n + 1))
    if [ "$n" -ge "$tries" ]; then
      echo "tailnet-interop: gave up after $tries tries: $*" >&2
      "$@" || :
      return 1
    fi
    sleep 1
  done
}

# Makes an auth key with the extra options `$@`.
auth_key() {
  made=$(docker exec interop-headscale headscale preauthkeys create --reusable --expiration 1h -o json "$@" |
    sed -n 's/.*"key": *"\([^"]*\)".*/\1/p')
  if [ -z "$made" ]; then
    echo "tailnet-interop: headscale made no auth key ($*)" >&2
    return 1
  fi
  echo "$made"
}

# Starts a tailscaled node named `$1` on UDP port `$2` with the auth key
# `$3` and the extra docker options after them, and waits until it runs.
peer() {
  name=$1
  port=$2
  auth=$3
  shift 3
  docker run -d --name "interop-$name" --network "$NET" \
    -e TS_USERSPACE=true -e TS_STATE_DIR=/var/lib/tailscale -e TS_SOCKET=/tmp/tailscaled.sock \
    -e TS_AUTHKEY="$auth" -e TS_HOSTNAME="$name" -e TS_EXTRA_ARGS="--login-server=$URL" \
    -e TS_TAILSCALED_EXTRA_ARGS="--port=$port" -e TS_DEBUG_USE_DERP_HTTP=1 "$@" "$TAILSCALE" >/dev/null
  retry 60 sh -c "docker exec interop-$name tailscale --socket /tmp/tailscaled.sock status --json | grep -q '\"BackendState\": \"Running\"'"
  docker exec "interop-$name" tailscale --socket /tmp/tailscaled.sock serve --bg --http 80 "text:hello from $name" >/dev/null
}

case ${1:-} in
start)
  dir=${RUNNER_TEMP:?run under GitHub Actions}/tailnet-interop
  mkdir -p "$dir"
  cat >"$dir/config.yaml" <<EOF
server_url: $URL
listen_addr: 127.0.0.1:8080
metrics_listen_addr: 127.0.0.1:9090
grpc_listen_addr: 127.0.0.1:50443
noise:
  private_key_path: /var/lib/headscale/noise_private.key
prefixes:
  v4: 100.64.0.0/10
  v6: fd7a:115c:a1e0::/48
derp:
  server:
    enabled: true
    region_id: 999
    region_code: headscale
    region_name: Headscale Embedded DERP
    stun_listen_addr: 127.0.0.1:3478
    private_key_path: /var/lib/headscale/derp_server_private.key
    automatically_add_embedded_derp_region: true
    ipv4: 127.0.0.1
  urls: []
  paths: []
  auto_update_enabled: false
disable_check_updates: true
database:
  type: sqlite
  sqlite:
    path: /var/lib/headscale/db.sqlite
log:
  level: debug
policy:
  mode: database
dns:
  magic_dns: true
  base_domain: tailnet.test
  override_local_dns: false
  nameservers:
    global: []
unix_socket: /var/run/headscale/headscale.sock
unix_socket_permission: "0770"
EOF
  docker run -d --name interop-headscale --network "$NET" \
    -v "$dir/config.yaml:/etc/headscale/config.yaml:ro" "$HEADSCALE" serve >/dev/null
  retry 60 docker exec interop-headscale headscale health
  docker exec interop-headscale headscale users create ci >/dev/null
  key=$(auth_key --user 1)
  echo "::add-mask::$key"
  tagged=$(auth_key --tags tag:ci)
  echo "::add-mask::$tagged"
  mkdir -p "$dir/gopeer"
  peer gopeer 41641 "$key" -e TS_SOCKS5_SERVER="127.0.0.1:$SOCKS" -v "$dir/gopeer:/tmp"
  docker exec interop-gopeer tailscale --socket /tmp/tailscaled.sock set --advertise-exit-node >/dev/null
  # Refused until control has heard of the routes.
  retry 60 sh -c "docker exec interop-headscale headscale nodes approve-routes -i 1 -r 0.0.0.0/0,::/0 &&
    docker exec interop-headscale headscale nodes list-routes | grep -q '0.0.0.0/0.*0.0.0.0/0'"
  docker exec interop-gopeer tailscale --socket /tmp/tailscaled.sock serve --bg --http 81 unix:/tmp/web.sock >/dev/null
  # Sends only over DERP, so a path through headscale's DERP is tested.
  peer derppeer 41642 "$tagged" -e TS_DEBUG_ALWAYS_USE_DERP=1 -e TS_SOCKS5_SERVER="127.0.0.1:$TAGGED_SOCKS"
  echo "COSMIC_TAILNET_INTEROP=$URL $key $SOCKS $TAGGED_SOCKS $dir/gopeer" >>"$GITHUB_ENV"
  ;;
logs)
  for name in $NAMES; do
    echo "::group::$name"
    docker logs "$name" 2>&1 || :
    echo "::endgroup::"
  done
  ;;
stop)
  # shellcheck disable=SC2086 # NAMES is a list of words.
  docker rm -f $NAMES >/dev/null 2>&1 || :
  ;;
*)
  echo "usage: tailnet-interop.sh start|logs|stop" >&2
  exit 2
  ;;
esac
