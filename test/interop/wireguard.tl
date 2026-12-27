--- Starts what cosmic/wireguard/interop_test.tl meets: `wg` and the kernel's own WireGuard, on an interface with the
--- addresses 10.77.0.1 and fd77::1. It has two peers, both the test's own tunnels: one that connects to it with a
--- preshared key, and one that it connects to itself.
---
---     bin/cosmic test/interop/wireguard.tl start
---     bin/cosmic test/interop/wireguard.tl logs
---     bin/cosmic test/interop/wireguard.tl stop
---
--- It works in the network namespace of the leg's container (`cosmic-leg`) where there is one, so that the test, run in
--- that container, finds the interface there, and else in this one, as root. For a run by hand on another machine,
--- `wireguard-go` stands in where the kernel has no WireGuard, and a kernel with no IPv6 leaves fd77::1 out.
---
--- `start` gives the job's later steps COSMIC_WIREGUARD_INTEROP, or prints it where there is no job: the two config
--- files of the test's tunnels, as `wg-quick` takes them, in base64 and apart by a space. `logs` prints how the interface
--- stands; `stop` removes it.
local Codec = require("cosmic.codec")
local Fs = require("cosmic.fs")
local Host = require("test.interop.host")
local Proc = require("cosmic.proc")
local String = require("cosmic.string")

local record Interop
  --- A key pair, in base64.
  record Pair
    secret: string
    public: string
  end
  record Keys
    --- The interface's, and those of the peer that connects to it and of the one it connects to.
    own: Pair
    dialer: Pair
    listener: Pair
    --- What the interface shares with the first peer.
    preshared: string
  end
  --- The interface's config, as `wg setconf` takes it, and the two tunnels', as `wg-quick` does.
  record Files
    own: string
    dialer: string
    listener: string
  end
end

local LINK <const> = "wgcosmic"
local PORT <const> = "51877"
local TEST_PORT <const> = "51878"

--- The config files that `keys` make, with IPv6 where `six`.
function Interop.files(keys: Interop.Keys, six: boolean): Interop.Files
  local function file(lines: {string}): string
    return table.concat(lines, "\n") .. "\n"
  end
  return {
    own = file({
      "[Interface]",
      "PrivateKey = " .. keys.own.secret,
      "ListenPort = " .. PORT,
      "[Peer]",
      "PublicKey = " .. keys.dialer.public,
      "PresharedKey = " .. keys.preshared,
      "AllowedIPs = 10.77.0.2/32, fd77::2/128",
      "[Peer]",
      "PublicKey = " .. keys.listener.public,
      "AllowedIPs = 10.77.0.3/32",
      "Endpoint = 127.0.0.1:" .. TEST_PORT,
    }),
    dialer = file({
      "[Interface]",
      "PrivateKey = " .. keys.dialer.secret,
      "Address = 10.77.0.2/24" .. (if six then ", fd77::2/64" else "" end),
      "[Peer]",
      "PublicKey = " .. keys.own.public,
      "PresharedKey = " .. keys.preshared,
      "AllowedIPs = 10.77.0.0/24, fd77::/64",
      "Endpoint = 127.0.0.1:" .. PORT,
    }),
    listener = file({
      "[Interface]",
      "PrivateKey = " .. keys.listener.secret,
      "Address = 10.77.0.3/24",
      "ListenPort = " .. TEST_PORT,
      "[Peer]",
      "PublicKey = " .. keys.own.public,
      "AllowedIPs = 10.77.0.1/32",
    }),
  }
end

--- `argv`, as root in the namespace of the test.
local function inside(argv: {string}): {string}
  local pid, _ = Host.ask({ "docker", "inspect", "-f", "{{.State.Pid}}", "cosmic-leg" })
  if pid ~= nil then
    return Host.as_root({ "nsenter", "-t", String.trim(pid), "-n", table.unpack(argv) })
  end
  return Host.as_root(argv)
end

local function pair(): Interop.Pair
  local secret = String.trim(Host.run({ "wg", "genkey" }))
  return { secret = secret, public = String.trim(Host.run({ "wg", "pubkey" }, secret .. "\n")) }
end

local function start()
  local six = Fs.status("/proc/sys/net/ipv6")!.exists
  if Proc.find("wg") == nil then
    local _ = Host.run(Host.as_root({ "apt-get", "-o", "Acquire::Retries=5", "update" }))
    local _ = Host.run(Host.as_root({ "apt-get", "-o", "Acquire::Retries=5", "install", "-y",
      "--no-install-recommends", "wireguard-tools" }))
  end
  local files = Interop.files({ own = pair(), dialer = pair(), listener = pair(),
    preshared = String.trim(Host.run({ "wg", "genpsk" })) }, six)
  if not Host.try(inside({ "ip", "link", "add", LINK, "type", "wireguard" })) then
    local _ = Host.run(inside({ "wireguard-go", LINK }))
  end
  local _ = Host.run(inside({ "wg", "setconf", LINK, "/dev/stdin" }), files.own)
  local _ = Host.run(inside({ "ip", "address", "add", "10.77.0.1/24", "dev", LINK }))
  if six then
    -- Docker turns IPv6 off in a container.
    local _ = Host.run(inside({ "sysctl", "-q", "-w", "net.ipv6.conf." .. LINK .. ".disable_ipv6=0" }))
    local _ = Host.run(inside({ "ip", "address", "add", "fd77::1/64", "dev", LINK, "nodad" }))
  end
  local _ = Host.run(inside({ "ip", "link", "set", LINK, "mtu", "1420", "up" }))
  local first, second = Codec.base64(files.dialer), Codec.base64(files.listener)
  -- The log shows a job's environment, and these hold private keys.
  Host.mask(first)
  Host.mask(second)
  Host.export("COSMIC_WIREGUARD_INTEROP", first .. " " .. second)
end

local function logs()
  -- Not `wg showconf`, which prints the private key.
  local _ = Host.try(inside({ "wg", "show", LINK }))
  local _ = Host.try(inside({ "ip", "-s", "address", "show", LINK }))
end

local function stop()
  local _ = Host.try(inside({ "ip", "link", "delete", LINK }))
end

function Interop.main(argv: {string}): integer
  return Host.main(argv, "test/interop/wireguard.tl", { start = start, logs = logs, stop = stop })
end

return Interop
