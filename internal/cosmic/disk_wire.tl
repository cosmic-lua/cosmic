--- Internal: the messages of a disk that a program serves at a socket (doc/guides/disk.md), for
--- [`./internal/cosmic/disk_server.tl`] and [`./internal/cosmic/remote_files.tl`].
---
--- Each message is a length of 8 bytes, little-endian, and as many bytes that [`Packed.pack`] made. A request is a tag, a
--- verb and what the verb takes. Its reply is the same tag, then "ok" and what was asked for, or "no", why and the name
--- of an errno, such as "ENOENT". Errnos go by name, as their numbers differ between systems.

local Failure = require("cosmic.failure")
local MountedFiles = require("internal.cosmic.mounted_files")
local type Net = require("cosmic.net")
local Packed = require("internal.cosmic.packed")
local Stream = require("cosmic.stream")
local sys = require("cosmic.sys")

local type Node = MountedFiles.Node

--- The version that both ends say in `hello`.
local VERSION <const> = "disk/1"
--- The most bytes in one message, so that a peer cannot make the other hold more.
local MOST <const> = 1 << 30
--- The most bytes that one read or write carries; a larger one goes in pieces.
local PIECE <const> = 1 << 20

local EIO <const> = 5

local record disk_wire
  VERSION: string
  MOST: integer
  PIECE: integer
  integer: function(text?: string): integer
end

disk_wire.VERSION = VERSION
disk_wire.MOST = MOST
disk_wire.PIECE = PIECE

--- `fields` as one message.
function disk_wire.frame(fields: {string}): string
  local body = Packed.pack(fields)
  return string.pack("<I8", #body) .. body
end

--- The size of the body after the head `head`, or nil if it is more than [`disk_wire.MOST`].
function disk_wire.size(head: string): integer?
  local size = string.unpack("<I8", head)
  if size is integer and size >= 0 and size <= MOST then return size end
  return nil
end

--- Writes one message to `conn`.
function disk_wire.send(conn: Net.Conn, fields: {string}): (true) | (nil, Failure)
  return conn:write(disk_wire.frame(fields))
end

--- Reads one message from `conn`; nil at its end, or if a message is too large.
function disk_wire.receive(conn: Net.Conn): ({string}) | (nil, Failure)
  local head, why = Stream.read_exact(conn, 8)
  if head == nil then return nil, why end
  local size = disk_wire.size(head)
  if size == nil then return nil, Failure.new("a message of the disk is too large") end
  if size == 0 then return {} end
  local body, body_why = Stream.read_exact(conn, size)
  if body == nil then return nil, body_why end
  return Packed.unpack(body)
end

--- The name of `errno`, or its number if it has none.
function disk_wire.errno_name(errno: integer): string
  return sys.errno_name(errno) or tostring(errno)
end

--- The number of each errno by its name, made once.
local by_name: {string: integer}? = nil

local function numbers(): {string: integer}
  local known = by_name
  if known ~= nil then return known end
  local made: mut {string: integer} = {}
  for number = 1, 255 do
    local name = sys.errno_name(number)
    if name ~= nil and made[name] == nil then made[name] = number end
  end
  by_name = made
  return made
end

--- The errno that `name` names here; EIO for one that is not known.
function disk_wire.errno_of(name?: string): integer
  if name == nil then return EIO end
  local number = math.tointeger(tonumber(name))
  if number ~= nil then return number end
  return numbers()[name] or EIO
end

--- The fields of `node`, after those in `into`.
function disk_wire.put_node(into: mut {string}, node: Node)
  local path = node.path
  into[#into + 1] = tostring(node.id)
  into[#into + 1] = node.kind
  into[#into + 1] = tostring(node.mode)
  into[#into + 1] = tostring(node.size)
  into[#into + 1] = tostring(node.modified)
  into[#into + 1] = tostring(node.changed)
  into[#into + 1] = node.target
  into[#into + 1] = if node.live == true then "live" else "" end
  into[#into + 1] = if path ~= nil then "named" else "" end
  into[#into + 1] = path or ""
end

local KINDS <const>: {string: sys.Kind} = { file = "file", dir = "dir", link = "link", fifo = "fifo" }

local function integer_of(text?: string): integer
  return math.tointeger(tonumber(text or "")) or 0
end

--- The node in `fields` from `at` on, as [`disk_wire.put_node`] put it.
function disk_wire.node(fields: {string}, at: integer): Node
  return {
    id = integer_of(fields[at]),
    kind = KINDS[fields[at + 1] or ""] or "file",
    mode = integer_of(fields[at + 2]),
    size = integer_of(fields[at + 3]),
    modified = integer_of(fields[at + 4]),
    changed = integer_of(fields[at + 5]),
    target = fields[at + 6] or "",
    live = fields[at + 7] == "live",
    path = if fields[at + 8] == "named" then fields[at + 9] or "" else nil end,
  }
end

--- The kind that `name` names; "file" for one that is not known.
function disk_wire.kind(name?: string): sys.Kind
  return KINDS[name or ""] or "file"
end

--- `how` as letters: r reads, w writes, a appends, t empties, b waits.
function disk_wire.opening(how: MountedFiles.Opening): string
  return (if how.reads then "r" else "" end) .. (if how.writes then "w" else "" end) ..
    (if how.appends then "a" else "" end) .. (if how.empties then "t" else "" end) ..
    (if how.waits then "b" else "" end)
end

--- What the letters `text` say, as [`disk_wire.opening`] made them.
function disk_wire.how(text: string): MountedFiles.Opening
  return {
    reads = text:find("r", 1, true) ~= nil,
    writes = text:find("w", 1, true) ~= nil,
    appends = text:find("a", 1, true) ~= nil,
    empties = text:find("t", 1, true) ~= nil,
    waits = text:find("b", 1, true) ~= nil,
  }
end

--- An integer, or nil for "".
function disk_wire.maybe(text?: string): integer?
  if text == nil or text == "" then return nil end
  return math.tointeger(tonumber(text))
end

disk_wire.integer = integer_of

return disk_wire
