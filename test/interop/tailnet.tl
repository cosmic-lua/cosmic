--- Starts what cosmic/tailnet/interop_test.tl meets: headscale (control and its embedded DERP, over plain HTTP at
--- 127.0.0.1:8080) and two tailscaled nodes in userspace mode, `gopeer` and `derppeer`, all in the network namespace of
--- the leg's container (`cosmic-leg`), so the test, run in that container, finds them on its own loopback. gopeer is a
--- user's, derppeer a tagged node. gopeer's /tmp is a directory the leg's container sees too: its LocalAPI socket,
--- `tailscaled.sock`, is there, and it is an exit node, whose routes headscale approves, and its `tailscale serve` passes
--- port 81 to `web.sock` there, which the test listens at.
---
---     bin/cosmic test/interop/tailnet.tl start
---     bin/cosmic test/interop/tailnet.tl logs
---     bin/cosmic test/interop/tailnet.tl stop
---
--- `start`, on the host, gives the job's later steps COSMIC_TAILNET_INTEROP: the control URL, a reusable auth key, the
--- SOCKS5 ports of gopeer and derppeer, and gopeer's /tmp. leg-shell passes it to the container, as every COSMIC_* name.
--- `logs` prints each container's log; `stop` removes them.
---
--- The images are pinned by digest: a new headscale or tailscale is a change of this file, tested by a manual run of
--- tailnet-interop.yml on its branch (`gh workflow run tailnet-interop.yml --ref <branch>`).
local Env = require("cosmic.env")
local Fs = require("cosmic.fs")
local Host = require("test.interop.host")

local HEADSCALE <const> = "headscale/headscale@sha256:f549a444481d7ab0ad8b506a7ee43cadb00001a20fbaec34b56f8ccb136735e0" -- v0.29.8
local TAILSCALE <const> = "tailscale/tailscale@sha256:b6f00ab1c0a8423591e587847c58ac21f64c043fc644a161a7f85791dbd94f45" -- v1.106.6
local NET <const> = "container:cosmic-leg"
local URL <const> = "http://127.0.0.1:8080"
local SOCKS <const> = "1055"
local TAGGED_SOCKS <const> = "1056"
local NAMES <const>: {string} = { "interop-headscale", "interop-gopeer", "interop-derppeer" }

--- Headscale's config file.
local CONFIG <const> = [[
server_url: http://127.0.0.1:8080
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
]]

--- The command that runs `words` in the container `interop-NAME`.
local function within(name: string, words: {string}): {string}
  return { "docker", "exec", "interop-" .. name, table.unpack(words) }
end

--- As [`within`], of `tailscale` on the node `name`.
local function tailscale(name: string, words: {string}): {string}
  return within(name, { "tailscale", "--socket", "/tmp/tailscaled.sock", table.unpack(words) })
end

--- Nil where `argv` succeeds and `pattern` is in what it writes, else what it said.
local function lacks(pattern: string, argv: {string}): string?
  local output, why = Host.ask(argv)
  if output == nil then return why end
  return if output:find(pattern) ~= nil then nil else output end
end

--- Makes an auth key with the extra options `words`, kept out of the log.
local function auth_key(words: {string}): string
  local made = Host.run(within("headscale", { "headscale", "preauthkeys", "create", "--reusable", "--expiration", "1h",
    "-o", "json", table.unpack(words) }))
  local key = assert(made:match('"key":%s*"([^"]+)"'), "headscale made no auth key")
  Host.mask(key)
  return key
end

--- Starts a tailscaled node named `name` on the UDP port `port`, with the auth key `auth` and the docker options
--- `more`, and waits until it runs.
local function peer(name: string, port: string, auth: string, more: {string})
  local argv: mut {string} = { "docker", "run", "-d", "--name", "interop-" .. name, "--network", NET,
    "-e", "TS_USERSPACE=true", "-e", "TS_STATE_DIR=/var/lib/tailscale", "-e", "TS_SOCKET=/tmp/tailscaled.sock",
    "-e", "TS_AUTHKEY=" .. auth, "-e", "TS_HOSTNAME=" .. name, "-e", "TS_EXTRA_ARGS=--login-server=" .. URL,
    "-e", "TS_TAILSCALED_EXTRA_ARGS=--port=" .. port, "-e", "TS_DEBUG_USE_DERP_HTTP=1" }
  for _, word in ipairs(more) do
    argv[#argv + 1] = word
  end
  argv[#argv + 1] = TAILSCALE
  local _ = Host.run(argv)
  Host.await(name, function(): string?
    return lacks('"BackendState": "Running"', tailscale(name, { "status", "--json" }))
  end)
  local _ = Host.run(tailscale(name, { "serve", "--bg", "--http", "80", "text:hello from " .. name }))
end

local function start()
  local dir = assert(Env.get("RUNNER_TEMP"), "RUNNER_TEMP is not set: run under GitHub Actions") .. "/tailnet-interop"
  Fs.mkdirs(dir .. "/gopeer")!
  Fs.write(dir .. "/config.yaml", CONFIG)!
  local _ = Host.run({ "docker", "run", "-d", "--name", "interop-headscale", "--network", NET,
    "-v", dir .. "/config.yaml:/etc/headscale/config.yaml:ro", HEADSCALE, "serve" })
  Host.await("headscale", function(): string?
    return lacks("", within("headscale", { "headscale", "health" }))
  end)
  local _ = Host.run(within("headscale", { "headscale", "users", "create", "ci" }))
  local key = auth_key({ "--user", "1" })
  local tagged = auth_key({ "--tags", "tag:ci" })
  peer("gopeer", "41641", key, { "-e", "TS_SOCKS5_SERVER=127.0.0.1:" .. SOCKS, "-v", dir .. "/gopeer:/tmp" })
  local _ = Host.run(tailscale("gopeer", { "set", "--advertise-exit-node" }))
  -- Refused until control has heard of the routes. Approved, one is listed twice.
  Host.await("gopeer's routes", function(): string?
    return lacks("", within("headscale", { "headscale", "nodes", "approve-routes", "-i", "1", "-r", "0.0.0.0/0,::/0" })) or
      lacks("0%.0%.0%.0/0[^\n]*0%.0%.0%.0/0", within("headscale", { "headscale", "nodes", "list-routes" }))
  end)
  local _ = Host.run(tailscale("gopeer", { "serve", "--bg", "--http", "81", "unix:/tmp/web.sock" }))
  -- Sends only over DERP, so a path through headscale's DERP is tested.
  peer("derppeer", "41642", tagged,
    { "-e", "TS_DEBUG_ALWAYS_USE_DERP=1", "-e", "TS_SOCKS5_SERVER=127.0.0.1:" .. TAGGED_SOCKS })
  Host.export("COSMIC_TAILNET_INTEROP", table.concat({ URL, key, SOCKS, TAGGED_SOCKS, dir .. "/gopeer" }, " "))
end

local function logs()
  for _, name in ipairs(NAMES) do
    print("::group::" .. name)
    local _ = Host.try({ "docker", "logs", name })
    print("::endgroup::")
  end
end

local function stop()
  local _ = Host.try({ "docker", "rm", "-f", table.unpack(NAMES) })
end

return function(argv: {string}): integer
  return Host.main(argv, "test/interop/tailnet.tl", { start = start, logs = logs, stop = stop })
end
