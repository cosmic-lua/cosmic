--- Service discovery on the local network using DNS-SD (RFC 6763) over multicast DNS (RFC 6762). [`Mdns.browse`]
--- finds instances of one or more service types on the network and reports where each is. [`Mdns.resolve`] looks up
--- the addresses of a host in the `local` domain. [`Mdns.responder`] responds to questions about the instances you
--- give it.
---
---     local printers = assert(Mdns.browse("_ipp._tcp", { timeout_ns = Clock.seconds(2) }))
---     for _, printer in ipairs(printers) do
---       print(printer.name, printer.host, printer.port, printer.ipv4[1])
---     end
---
--- A device often advertises more than one service type. One search asks for several types from one socket, in as few
--- messages as their names fit, and reports which service type each instance belongs to. With `settle_ns`, the search
--- ends that long after the first instance is whole. That is useful when querying one machine, because the search
--- does not wait its full time for types the machine lacks.
---
---     local types = { "_ipp._tcp", "_http._tcp" }
---     local found = assert(Mdns.browse(types, { settle_ns = Clock.ms(500) }))
---     for _, instance in ipairs(found) do print(instance.service, instance.name) end
---
--- A search sends its questions to the multicast group, repeats them after `retry_ns` and then after doubling gaps,
--- and listens until `timeout_ns` passes. A response may omit records, such as an instance without an SRV or TXT
--- record, or a host without an address. The search asks for missing records a tenth of a second after learning the
--- name, and then after the same doubling gaps, at most three times per held name. It asks for an instance's SRV
--- record, then its TXT record, and for its host's addresses. [`Mdns.resolve`] asks only for its host's addresses, at
--- most three times.
---
--- There are two ways to listen ([`Mdns.Listen`]).
---
--- "unicast", the default, asks from a port of its own. When a question comes from a port other than 5353, a
--- responder replies only to that port and repeats the question's id (RFC 6762 section 6.7). The search draws a new
--- id each time and checks every response against it. "unicast" needs no group membership and no share of port 5353,
--- so it works beside the system's responder and where a group cannot be joined. It suits a one-time search. A
--- responder that does not repeat the id, or does not reply to such a question, gives no instances. cosmic's own
--- responder does not reply to a question from an address that is not loopback, link-local or private (including a
--- tailnet's 100.64.0.0/10), where "group" still works.
---
--- "group" binds port 5353 as shared and joins the multicast group, acting as a full member of the protocol. It hears
--- every response sent to the group, including responses to another program's questions. Use "group" for a responder
--- that "unicast" hears nothing from. It fails if another program holds port 5353 without sharing it.
---
--- A question goes out on every interface from [`Net.interfaces`] that is up, supports multicast, is not loopback and
--- has an IPv4 address, or on the interfaces `via` lists. If interfaces cannot be listed (such as in a sandbox with
--- no network) or none matches, the question goes out on the interface the system chooses. If an interface refuses
--- the question, the search skips it and uses the others. Questions go over IPv4 only. A host's IPv6 addresses come
--- from its responses over IPv4.
---
--- The search treats every datagram as hostile and ignores:
---
--- - any datagram over 9000 bytes
--- - any datagram that is not a DNS message
--- - any query
--- - any response with an error or for another kind of query
--- - any datagram from a port other than the one asked at
--- - under "unicast", any response that does not repeat the question's id
---
--- In a response, the search reads only records for names it asked about. A PTR record for a queried service whose
--- target is one label before that service's name creates an instance of it. A PTR record for one queried service
--- that points to the name of another queried service creates no instance. If two queried services point to the same
--- instance, such as a sub-type and its service, the instance is listed once under the service whose PTR came first.
--- The search reads SRV and TXT records for those instances, and address records for hosts named by their SRV
--- records. It ignores all other records and any record outside the internet class, whose data [`Dns.decode`] leaves
--- unread. A record with a time to live of 0 means the record is going away and is ignored. If an instance has two
--- SRV or two TXT records, the first stands. A TXT record with more than 128 strings, or more than 1300 bytes
--- including one length byte per string, is ignored whole: RFC 6763 section 6.2 limits a service to 1300 bytes, and
--- part of a record would read as the whole of another. If that instance sends no other TXT record, it is listed with
--- no TXT strings and is never counted as whole by `limit` and `found`.
---
--- Those are the only checks on who responds. Under "unicast", the id blocks blind responses. Under "group", a
--- response arriving with fewer than 255 hops passed a router from outside the local link and is dropped (RFC 6762
--- section 11), but any machine on the link that can send to the port can still respond. Either way, any machine on
--- the link that hears the question can reply with anything: an instance that does not exist, or addresses of its own
--- choosing for a host named by an instance's SRV record. The search accepts those addresses from whoever sends them.
--- What a search returns says where to try, not whom to trust.
---
--- A search uses bounded memory regardless of how many service types it asks for (at most 32). `limit` and every
--- figure below apply to all of them together. It holds up to `limit` instances with an SRV record (256 by default,
--- 4096 at most) and, until it reaches `limit`, up to 64 more that were named and still wait for an SRV record. When
--- 64 are waiting, the search takes a new name only if its SRV record arrives in the same message, so names that lead
--- nowhere do not crowd out instances that say where they are. A waiting name is forgotten once the last of its three
--- questions expires, which is a tenth of a second plus seven times `retry_ns` after it was named. That is longer
--- than the default 3-second search with a 1-second `retry_ns`, so room opens up only in a longer search or one that
--- retries sooner.
---
--- For each instance, a search holds its names, the TXT record above with the keys and values read from it, and up to
--- 16 addresses of each family: 12 KiB at most. That is at most 4 MiB for the 320 instances of the default limit and
--- 49 MiB for the largest. Beyond repeating its initial questions (one for each service type), a search asks at most
--- 4 * (`limit` + 64) questions in all, 1280 by default. That is a shared total, not a share for each name. An
--- instance may spend three questions on its TXT record and six on its addresses, and names that arrive, are
--- forgotten and arrive again can spend the whole total. Once it is spent, the search stops asking for missing
--- records.
---
--- With `txt_only`, a search also lists instances whose TXT record arrived without an SRV record. Each occupies one
--- of the 64 waiting slots and holds it until the search ends, unlike other waiting names that expire. The memory
--- bound is unchanged: `limit` instances with an SRV record and 64 without, so at most `limit` + 64 listed instances
--- at 12 KiB each. Only instances named before the search holds `limit` instances with an SRV record are taken, since
--- it takes no new names after that. Once 64 such names are held, a new name is taken only if its SRV record arrives
--- in the same message for the rest of the search. A machine that names 64 instances with a TXT record keeps out
--- every other TXT-only instance. A name with neither record draws up to three questions for each record out of the
--- same total.
---
--- In a [`Poll.run`] task, a search yields while waiting so other tasks keep running. It also yields after every 16
--- datagrams, however fast they arrive. If the task is cancelled, the search returns nil and a Failure of kind
--- "cancelled", with no list, because a failure carries no value. Before a cancelled browse returns, it calls `found`
--- with each instance it would have listed and had not yet given. If you may cancel a search and want what it found,
--- pass `found`. Outside [`Poll.run`], a search blocks the thread until it ends, and returns nil and "interrupted"
--- when a [`cosmic.signal`] guard catches a signal.
---
--- A responder ([`Mdns.responder`]) publishes instances by responding to questions about them:
---
---     local responder <close> = assert(Mdns.responder({
---       { service = "_http._tcp", name = "Front Desk", host = "desk.local", port = 8080,
---         ipv4 = { "192.0.2.7" }, txt = { "path=/" } },
---     }))
---     assert(responder:serve())
---
--- It binds port 5353 (shared) and joins the group. It responds to PTR questions for an instance's service type, SRV
--- and TXT questions for the instance's name, A and AAAA questions for its host's name, and questions for any type at
--- each of those names. Each response includes the instance's other records alongside those asked for. For a question
--- from port 5353, it sends the response to the group with id 0 and no questions, as one member replies to another. A
--- question from any other port comes from a non-member, such as a "unicast" search. It gets a response at that port
--- alone, with its id and questions repeated and no time to live over 10 seconds (RFC 6762 section 6.7). A non-member
--- question gets a response only from a loopback, link-local, or private IPv4 address. The responder ignores queries
--- from any other address, so a query naming another host's address draws no response to that host. A member's
--- question that asks for a unicast response still gets a response sent to the group. Responses go by IPv4 only, and
--- group responses go out on every interface the responder joined. The responder holds at most 64 instances, each
--- with what a search keeps. It sends one response message per matching instance, each at most 9000 bytes, though a
--- message may exceed one Ethernet frame. It does not send a record to the group if it sent that record there for an
--- earlier query within the last second, or within the last quarter of a second when the query probes for the
--- record's name (section 6). Because of this, a "group" search started right after another may have to ask again,
--- and finds nothing if it ends within that second. It reads a query as a search reads a response: it ignores
--- messages over 9000 bytes, non-DNS messages, responses, queries of another kind, and queries with more than 128
--- questions. It ignores a member's query (from the group's port) with fewer than 255 hops, because it came from
--- beyond the local link. A query from another port uses its system's hop count, so it is not held to 255, and gets a
--- response only to a nearby address.
---
--- The responder only answers queries. It does not probe for its names before using them, announce its records, say
--- goodbye when it stops, or settle conflicts with another responder using the same name (RFC 6762 sections 8 to 10).
--- The caller must own the names it gives the responder. It also does not omit answers the question lists as known
--- (section 7.1), wait before responding to a question others may also answer (section 6), or say that a record it
--- could have does not exist (section 6.1). It publishes no sub-types.

local Clock = require("cosmic.clock")
local Dns = require("cosmic.dns")
local Failure = require("cosmic.failure")
local Nearby = require("internal.cosmic.nearby")
local Net = require("cosmic.net")
local Poll = require("cosmic.poll")
local Rand = require("cosmic.rand")

--- A responder returned by [`Mdns.responder`]. Its socket is bound and joined to the group when created, and it
--- responds to questions while `serve` runs. It is a class, so a `<close>` local can hold it.
local class MdnsResponder
  --- The bound address: all addresses of the machine at the requested port, or the system-chosen port when port 0 was
  --- requested.
  address: Net.Address
  --- Internal: the socket. No caller reads it.
  socket: Net.Datagram
  --- Internal: responds to the queries that reach the socket until a wait fails.
  answering: function(): Failure
  --- Internal: set by `close`.
  mut closed: boolean

  --- Responds to questions about the responder's instances until `close` is called. Returns true once closed, whether
  --- from another task or before the call. If a wait fails first, returns nil and the failure: kind "cancelled" in a
  --- cancelled task, or when a [`cosmic.signal`] guard catches a signal. Inside a [`Poll.run`] task, other tasks
  --- continue running and get a turn after every 16 datagrams, however fast they arrive. Elsewhere, `serve` blocks
  --- the thread. Any response the system rejects is dropped, as the network would drop it.
  function serve(self): (true) | (nil, Failure)
    local why = self.answering()
    if self.closed then return true end
    return nil, why
  end

  --- Closes the socket, which leaves the group and ends `serve`. Safe to call more than once.
  function close(self): (true) | (nil, Failure)
    self.closed = true
    local ok, why = self.socket:close()
    if ok then return true end
    return nil, why
  end

  function __close(self)
    local _, _ = self:close()
  end
end

local record Mdns
  --- How a search listens for its responses.
  enum Listen
    --- Listens on a system-chosen port where every response returns with its question's id. Does not join a group or
    --- bind port 5353.
    "unicast"
    --- Listens on the requested port as a group member, shared with other programs bound to it. Receives all
    --- responses sent to the group, regardless of who asked.
    "group"
  end

  --- One service instance returned by [`Mdns.browse`].
  record Instance
    --- The name of the instance, as a person reads it: any UTF-8, with dots and spaces as they
    --- are.
    name: string
    --- The full DNS name of the instance, formatted by [`Dns.name`] with dots inside labels escaped (for example,
    --- `Front Desk\. Printer._ipp._tcp.local`). [`Dns.labels`] parses it back.
    fullname: string
    --- The instance's service type, in the form passed to [`Mdns.browse`]: `_ipp._tcp` or `_ipp._tcp.local`. When
    --- browsing for a sub-type, this field holds the sub-type while `fullname` ends with the service name.
    service: string
    --- The instance's host name (for example, `printer.local`), or "" for an instance with no SRV record (listed only
    --- when `txt_only` is true).
    host: string
    --- The port of the service at that host; 0 for an instance with no SRV record.
    port: integer
    --- The host's IPv4 addresses in arrival order; empty if no response gave one.
    ipv4: {string}
    --- The host's IPv6 addresses in arrival order. A link-local address (`fe80::`) omits its zone, which is the
    --- interface the response arrived on.
    ipv6: {string}
    --- The strings of the instance's TXT record, as received; empty if no response gave a TXT record the search
    --- keeps.
    txt: {string}
    --- The strings of `txt` read as keys and values by [`Dns.attributes`].
    attributes: {string: string}
    --- The source address of the datagram carrying the instance's SRV record, or its TXT record if it has no SRV
    --- record. This is the responder publishing the instance, which is its host unless another machine publishes on
    --- its behalf. The receiving interface is not known.
    from: string
  end

  --- Options for a search. A field out of range raises, naming the field.
  record Options
    --- How long the search lasts at most, in nanoseconds, from 0; 3 seconds when nil.
    timeout_ns?: integer
    --- How long after the first question the second is sent, in nanoseconds, from 1
    --- millisecond; 1 second when nil. Each gap after is twice the one before.
    retry_ns?: integer
    --- How the search listens; "unicast" when nil.
    listen?: Listen
    --- Interfaces to send questions on, and to join the group on when `listen` is "group", given as one IPv4 address
    --- per interface. When nil, uses every suitable interface or the system's choice (see [`cosmic.mdns`]). An empty
    --- list also uses the system's choice.
    via?: {string}
    --- The numeric IPv4 address to query, or 224.0.0.251 (the multicast DNS group) when nil. When listening by
    --- "unicast", one machine's address queries that machine alone, and `via` is not read.
    address?: string
    --- The port to query, from 1 to 65535; defaults to 5353 when nil. All responses come from this port, and "group"
    --- mode also binds it.
    port?: integer
    --- For [`Mdns.browse`]: the maximum number of instances returned across all queried service types, from 1 to
    --- 4096; defaults to 256 when nil. Any SRV record beyond this limit is ignored, and the search ends early once
    --- that many instances are whole (see `found`). [`Mdns.resolve`] checks the same range and otherwise ignores this
    --- field.
    limit?: integer
    --- For [`Mdns.browse`]: how long the search continues after the first instance is whole (see `found`), in
    --- nanoseconds, from 0. When nil, the search runs until `timeout_ns` or `limit`. This window starts once, at the
    --- first whole instance, to collect remaining records from responders; 0 ends the search after the datagram that
    --- completes that instance. [`Mdns.resolve`] checks the same range and otherwise ignores this field.
    settle_ns?: integer
    --- For [`Mdns.browse`]: when true, also lists instances that have a TXT record and no SRV record (omitted when
    --- nil or false). Some service types only publish TXT records, such as `_device-info._tcp` for a machine's model.
    --- These instances have "" for their host, 0 for their port, and no addresses; they are never whole and are
    --- passed to `found` when the search ends. They do not count toward `limit`: they share the 64 slots for names
    --- waiting on an SRV record, so a search lists at most 64 of them beyond `limit` (see [`cosmic.mdns`]). Once the
    --- search holds `limit` instances with SRV records, it accepts no new names, so it lists only the TXT-only names
    --- seen before then.
    txt_only?: boolean
    --- For [`Mdns.browse`]: called once for each returned instance, in the search's task. It runs as soon as an
    --- instance is whole (its SRV record, TXT record, and a host address are known). For an instance that only
    --- received an SRV record, or whose only TXT record is one the search does not keep, it runs when the search
    --- ends. A cancelled search also calls it at the end, in the cancelled task, where any wait returns
    --- [`Poll.CANCELLED`] immediately. Any address that arrives later appears in the returned list, not in the
    --- instance passed here. If `found` raises, the search raises that error.
    found?: function(Instance)
  end

  --- One instance of a service, as [`Mdns.responder`] publishes it.
  record Published
    --- The service type, as [`Mdns.browse`] takes it: `_http._tcp`, with or without `.local`. A sub-type is refused.
    service: string
    --- The name of the instance, as a person reads it: one label of 1 to 63 bytes, any UTF-8.
    name: string
    --- The host name of the instance, in the `local` domain: `printer.local`.
    host: string
    --- The port of the service at that host, from 0 to 65535.
    port: integer
    --- The IPv4 addresses of the host, numeric, 16 at most; none when nil.
    ipv4?: {string}
    --- The IPv6 addresses of the host, numeric, 16 at most; none when nil.
    ipv6?: {string}
    --- The TXT record strings, conventionally `key=value` in DNS-SD: at most 128 strings and 1300 bytes, counting one
    --- length byte per string. When nil, the record holds one empty string.
    txt?: {string}
  end

  --- What [`Mdns.responder`] takes. A field out of range raises, naming the field.
  record ResponderOptions
    --- The IPv4 multicast group to join and send responses to. Defaults to 224.0.0.251 (multicast DNS) when nil.
    address?: string
    --- The shared port to bind, from 0 to 65535 (5353 when nil). A question from this port is a group member's; any
    --- other gets a unicast response. With 0, the system chooses a port, reported in the responder's `address`. No
    --- searcher asks there unless told to, so 0 is for tests.
    port?: integer
    --- The interfaces to join the group on and send responses from, given as one IPv4 address each. When nil, uses
    --- every eligible interface or the system's choice, as for a search (see [`cosmic.mdns`]). An empty list also
    --- uses the system's choice.
    via?: {string}
  end

  --- A responder that publishes the instances it was given.
  type Responder = MdnsResponder
end

--- The group of multicast DNS over IPv4 and its port.
local GROUP <const> = "224.0.0.251"
local PORT <const> = 5353

--- The maximum size in bytes of a multicast DNS message (RFC 6762 section 17). A longer datagram is not read.
local MAX_MESSAGE <const> = 9000

--- The default and maximum number of instances with an SRV record a search holds. What a search holds and how many
--- questions it may ask both grow with this limit.
local DEFAULT_LIMIT <const> = 256
local MAX_LIMIT <const> = 4096

--- The maximum number of named instances without an SRV record that a search holds.
local MAX_WAITING <const> = 64

--- The maximum number of service types one browse asks for. Each type adds a question to every repeat, so this cap
--- bounds what a search sends regardless of list length.
local MAX_SERVICES <const> = 32

--- The maximum number of TXT record strings a search keeps, and their maximum bytes including one length byte per
--- string. Without the string limit, a message of empty strings would make an instance hold an array of thousands.
local MAX_TXT_STRINGS <const> = 128
local MAX_TXT_BYTES <const> = 1300

--- The addresses of one family kept for a host.
local MAX_ADDRESSES <const> = 16

--- The instances a responder publishes: a query that asks about them all draws a message for
--- each.
local MAX_PUBLISHED <const> = 64

--- Record lifetimes in seconds for a responder (RFC 6762 section 10): the first is for records that name a host or
--- hold its address, which change when the host does, and the second is for other records. A record sent to a
--- non-member of the group lives no longer than the third (section 6.7).
local HOST_TTL <const> = 120
local OTHER_TTL <const> = 4500
local LEGACY_TTL <const> = 10

--- The class of a question that asks for the records of any class.
local ANY_CLASS <const> = 255

--- How many times a search asks for the records one name lacks, and how many such questions it
--- asks in all for each instance it may hold: an SRV, a TXT and two address questions.
local FOLLOW_UPS <const> = 3
local QUESTIONS_EACH <const> = 4

--- How long a search waits for the records of a name to come by themselves before it asks for
--- them, since a responder often sends them in the next datagram. It is also how long
--- [`Mdns.resolve`] waits for more addresses after the first.
local SETTLE_NS <const> = Clock.ms(100)

--- The maximum bytes of questions in one message, keeping it within one Ethernet frame.
local QUESTION_BYTES <const> = 1200

--- The hops a multicast DNS datagram is sent with: a receiver may drop one that arrives with
--- fewer, as proof it came from another network (RFC 6762 section 11).
local HOPS <const> = 255

--- The number of datagrams a search reads in a task before yielding to other tasks: a wait that always finds a
--- datagram ready would never yield otherwise.
local YIELD_AFTER <const> = 16

--- The maximum questions a query may hold and still be answered: a reply to a non-member repeats them all, once per
--- instance. A search fits fewer in QUESTION_BYTES unless the names are only a few letters long, which no service or
--- host name is.
local MAX_QUESTIONS <const> = 128

--- How long a record sent to the group is not sent there again (RFC 6762 section 6), so a stream of small queries
--- does not trigger repeated full responses to every machine on the link.
local AGAIN_NS <const> = Clock.seconds(1)

--- The same interval for a probing query, whose authority section holds the records its sender means to publish. The
--- sender claims the names after three unanswered probes a quarter of a second apart (section 8.1), so a responder
--- silent for a full second would lose its names.
local AGAIN_PROBED_NS <const> = Clock.ms(250)

--- An instance as a search assembles it.
local record Entry
  name: string
  fullname: string
  --- The service type it is one of, as the caller wrote it.
  service: string
  --- The sender of the record that named this instance, updated by its TXT record while it has no SRV record, and
  --- then by its SRV record.
  mut from: string
  mut host?: string
  mut port: integer
  mut txt?: {string}
  --- Whether `found` was called with it.
  mut told: boolean
  --- How many times its missing records were asked for, and when to ask next.
  mut asks: integer
  mut ask_at: integer
end

--- A host an SRV record named, or the one [`Mdns.resolve`] asks about.
local record Host
  name: string
  ipv4: mut {string}
  ipv6: mut {string}
  mut asks: integer
  mut ask_at: integer
end

--- A service type a browse asks about.
local record Service
  --- The type as the caller wrote it.
  written: string
  --- The name its pointers are asked at.
  name: string
  --- The labels its instances' names end in, in lower case.
  suffix: {string}
end

--- One search: its socket, what it asks and what it has learned.
local record Hunt
  socket: Net.Datagram
  to: Net.Address
  --- The port asked at, which a response comes from.
  port: integer
  --- The interfaces a question leaves by; none for the system's choice.
  vias: {string}
  --- The id of every question, and whether a response must repeat it.
  id: integer
  unicast: boolean
  timeout_ns: integer
  retry_ns: integer
  limit: integer
  found?: function(Mdns.Instance)
  --- Whether an instance with a TXT record and no SRV record is kept and listed.
  txt_only: boolean
  --- The services a browse asks about, keyed by their lower-case pointer names, and those pointer names in the order
  --- given. Empty for a resolve.
  services: {string: Service}
  pointers: {string}
  --- Instances by their whole name in lower case, and those names in the order they came.
  instances: mut {string: Entry}
  order: mut {string}
  --- How many instances have their SRV record, and how many wait for it.
  mut placed: integer
  mut waiting: integer
  --- Hosts by name in lower case, and those names in the order they came.
  hosts: mut {string: Host}
  host_order: mut {string}
  --- The questions the search may still ask for missing records.
  mut questions_left: integer
end

--- Whether the IPv4 `address` is a multicast group.
local function is_group(address: string): boolean
  local first = tonumber(address:match("^(%d+)%.") or "", 10)
  return first ~= nil and first >= 224 and first <= 239
end

--- One IPv4 address of each interface a question is to leave by; none where the system does not
--- list them.
local function default_vias(): {string}
  local vias: mut {string} = {}
  local listed, _ = Net.interfaces()
  for _, interface in ipairs(listed or {}) do
    if interface.up and interface.multicast and not interface.loopback then
      for _, address in ipairs(interface.addresses) do
        if address.family == "ipv4" then
          vias[#vias + 1] = address.address
          break
        end
      end
    end
  end
  return vias
end

--- Joins `group` on each interface in `vias`, or on the system's choice when `vias` is empty. Returns true if at
--- least one joined, or nil and the last failure.
local function join(socket: Net.Datagram, group: string, vias: {string}): (true) | (nil, Failure)
  if #vias == 0 then return socket:join(group) end
  local joined = false
  local trouble: Failure? = nil
  for _, via in ipairs(vias) do
    local ok, refused = socket:join(group, via)
    if ok then joined = true else trouble = refused end
  end
  if not joined and trouble ~= nil then return nil, trouble end
  return true
end

--- Sends `bytes` to `to` on each interface in `vias`, or on the system's choice when `vias` is empty. Returns true if
--- at least one succeeded, or nil and the last failure.
local function send_by(socket: Net.Datagram, vias: {string}, bytes: string, to: Net.Address): (true) | (nil, Failure)
  if #vias == 0 then return socket:send(bytes, to) end
  local sent = false
  local trouble: Failure? = nil
  for _, via in ipairs(vias) do
    local ok, refused = socket:set_multicast({ via = via })
    if ok then ok, refused = socket:send(bytes, to) end
    if ok then sent = true else trouble = refused end
  end
  if not sent and trouble ~= nil then return nil, trouble end
  return true
end

--- Opens the search described by `opts`, binding its socket and joining the multicast group for "group" mode. Returns
--- nil and a failure if the socket setup fails. Raises at the caller of the public function if a field is out of
--- range.
local function open(opts: Mdns.Options): (Hunt) | (nil, Failure)
  Poll.checked_ns(opts.timeout_ns, "mdns", "timeout_ns", 3)
  Poll.checked_ns(opts.retry_ns, "mdns", "retry_ns", 3)
  Poll.checked_ns(opts.settle_ns, "mdns", "settle_ns", 3)
  local retry_ns = opts.retry_ns or Clock.seconds(1)
  if retry_ns < Clock.ms(1) then error("mdns: retry_ns must be 1 millisecond or more", 3) end
  local port = opts.port or PORT
  if math.type(port) ~= "integer" or port < 1 or port > 65535 then
    error("mdns: port must be an integer from 1 to 65535", 3)
  end
  local limit = opts.limit or DEFAULT_LIMIT
  if math.type(limit) ~= "integer" or limit < 1 or limit > MAX_LIMIT then
    error("mdns: limit must be an integer from 1 to " .. tostring(MAX_LIMIT), 3)
  end
  local address = opts.address or GROUP
  local grouped = opts.listen == "group"
  local id = 0
  if not grouped then
    -- An unguessable ID distinguishes a response from a datagram sent blind to the port.
    local drawn, why = Rand.entropy(2)
    if drawn == nil then return nil, why end
    id = string.unpack(">I2", drawn)
  end
  local bound = Net.udp("0.0.0.0", if grouped then port else 0 end)
  local socket, why = Net.datagram(bound, { shared = grouped })
  if socket == nil then return nil, why end
  local vias: {string} = {}
  if is_group(address) then vias = opts.via or default_vias() end
  local set, failed = socket:set_multicast({ hops = HOPS })
  if set and grouped then set, failed = join(socket, address, vias) end
  if not set then
    local _, _ = socket:close()
    return nil, failed
  end
  return {
    socket = socket,
    to = Net.udp(address, port),
    port = port,
    vias = vias,
    id = id,
    unicast = not grouped,
    timeout_ns = opts.timeout_ns or Clock.seconds(3),
    retry_ns = retry_ns,
    limit = limit,
    found = opts.found,
    txt_only = opts.txt_only == true,
    services = {},
    pointers = {},
    instances = {},
    order = {},
    placed = 0,
    waiting = 0,
    hosts = {},
    host_order = {},
    -- Cannot overflow an integer, since limit is at most MAX_LIMIT.
    questions_left = QUESTIONS_EACH * (limit + MAX_WAITING),
  }
end

--- Sends one message with `questions` on each interface of the search. Returns true if at least one succeeded, or nil
--- and the last failure.
local function send(hunt: Hunt, questions: {Dns.Question}): (true) | (nil, Failure)
  local message: Dns.Message = { ...Dns.query(".", Dns.PTR, hunt.id), recursion_desired = false,
    questions = questions }
  local bytes, why = Dns.encode(message)
  if bytes == nil then return nil, why end
  return send_by(hunt.socket, hunt.vias, bytes, hunt.to)
end

--- Sends `questions` one message at a time. Returns true if every message was sent on at least one interface, or nil
--- and a failure.
local function ask(hunt: Hunt, questions: {Dns.Question}): (true) | (nil, Failure)
  local batch: mut {Dns.Question} = {}
  local size = 0
  local trouble: Failure? = nil
  for i, question in ipairs(questions) do
    batch[#batch + 1] = question
    size = size + #question.name + 6
    if size >= QUESTION_BYTES or i == #questions then
      local sent, why = send(hunt, batch)
      if not sent then trouble = why end
      batch, size = {}, 0
    end
  end
  if trouble ~= nil then return nil, trouble end
  return true
end

--- Returns a question for records of type `rtype` at `name`. It never sets the unicast-response bit, because a
--- question from the search's own port already gets its response there. With the bit set, a responder may reply as it
--- does to a group member, with no ID to match the response by.
local function question(name: string, rtype: integer): Dns.Question
  return { name = name, type = rtype, class = Dns.IN, unicast_response = false }
end

--- Returns the first label of `name` when `name` is one label before `service`'s name, or nil otherwise.
local function instance_name(service: Service, name: string): string?
  local labels, _ = Dns.labels(name)
  if labels == nil or #labels ~= #service.suffix + 1 then return nil end
  for i, want in ipairs(service.suffix) do
    local label = labels[i + 1]
    if label == nil or label:lower() ~= want then return nil end
  end
  return labels[1]
end

--- Registers `name` as a host whose addresses the search collects.
local function host_for(hunt: Hunt, name: string, ask_at: integer)
  local key = name:lower()
  if hunt.hosts[key] ~= nil then return end
  hunt.hosts[key] = { name = name, ipv4 = {}, ipv6 = {}, asks = 0, ask_at = ask_at }
  hunt.host_order[#hunt.host_order + 1] = key
end

--- Sets `entry`'s host and port from `srv` (sent by `from`). Returns true, or false if the search already holds its
--- limit of instances with a host.
local function place(hunt: Hunt, entry: Entry, srv: Dns.Srv, from: string, now: integer): boolean
  if hunt.placed >= hunt.limit then return false end
  entry.host, entry.port, entry.from = srv.target, srv.port, from
  -- Its TXT record is asked for as its SRV record was, from the start.
  entry.asks, entry.ask_at = 0, now + SETTLE_NS
  hunt.placed = hunt.placed + 1
  host_for(hunt, srv.target, now + SETTLE_NS)
  return true
end

--- Adds `address` to `list` unless it is there or the list is full.
local function add_address(list: mut {string}, address: string)
  if #list >= MAX_ADDRESSES then return end
  for _, held in ipairs(list) do
    if held == address then return end
  end
  list[#list + 1] = address
end

--- Whether a search keeps the TXT record of the strings `txt`.
local function txt_fits(txt: {string}): boolean
  if #txt > MAX_TXT_STRINGS then return false end
  local bytes = #txt
  for _, text in ipairs(txt) do
    bytes = bytes + #text
  end
  return bytes <= MAX_TXT_BYTES
end

--- Whether `packet` arrived with 255 hops, as required for a local-link datagram because routers decrement the hop
--- count (RFC 6762 section 11). A packet whose hop count the system did not report is not treated as local.
local function local_link(packet: Net.Packet): boolean
  return packet.hops == HOPS
end

--- Reads one datagram into the search. Only a pointer for a requested service creates an instance, so browsing for a
--- sub-type excludes instances that lack it. Only an SRV record for an instance creates a host. Pointers are read
--- before SRV and TXT records, and those before addresses, so records are associated regardless of their order in the
--- message.
local function hear(hunt: Hunt, packet: Net.Packet, now: integer)
  if #packet.data > MAX_MESSAGE or packet.address.port ~= hunt.port then return end
  -- When listening by group, a response comes from a member with 255 hops; fewer hops mean it crossed a router from
  -- outside the link (RFC 6762 section 11). When listening by "unicast", the unguessable ID replaces that check,
  -- because replies to another port use the system's unicast hop count.
  if not hunt.unicast and not local_link(packet) then return end
  local message, _ = Dns.decode(packet.data)
  if message == nil or not message.response or message.opcode ~= 0 or message.rcode ~= 0 then
    return
  end
  if hunt.unicast and message.id ~= hunt.id then return end
  local from = packet.address.host or ""
  local records: mut {Dns.Record} = {}
  -- The first SRV record in the message for each name, showing that an instance named in the same message has a
  -- target.
  local placing: mut {string: Dns.Srv} = {}
  for _, section in ipairs({ message.answers, message.additionals }) do
    for _, record in ipairs(section) do
      local srv = record.srv
      if record.ttl_seconds > 0 then
        records[#records + 1] = record
        local key = record.name:lower()
        if srv ~= nil and srv.target ~= "." and placing[key] == nil then placing[key] = srv end
      end
    end
  end
  for _, record in ipairs(records) do
    local target = record.target
    local service = if record.type == Dns.PTR then hunt.services[record.name:lower()] else nil end
    if service ~= nil and target ~= nil then
      local key = target:lower()
      local name = if hunt.instances[key] == nil then instance_name(service, target) else nil end
      local srv = placing[key]
      -- Once the search has all the instances it can return, ignore new names: none can be given a host, and each
      -- would trigger useless questions.
      if name ~= nil and hunt.placed < hunt.limit then
        local entry: Entry = { name = name, fullname = target, service = service.written, from = from,
          port = 0, told = false, asks = 0, ask_at = now + SETTLE_NS }
        local held = srv ~= nil and place(hunt, entry, srv, from, now)
        if not held and hunt.waiting < MAX_WAITING then
          hunt.waiting = hunt.waiting + 1
          held = true
        end
        if held then
          hunt.instances[key] = entry
          hunt.order[#hunt.order + 1] = key
        end
      end
    end
  end
  for _, record in ipairs(records) do
    local srv, txt = record.srv, record.txt
    local entry = hunt.instances[record.name:lower()]
    if entry ~= nil and srv ~= nil and srv.target ~= "." and entry.host == nil then
      if place(hunt, entry, srv, from, now) then hunt.waiting = hunt.waiting - 1 end
    elseif entry ~= nil and txt ~= nil and entry.txt == nil and txt_fits(txt) then
      entry.txt = txt
      if entry.host == nil then entry.from = from end
    end
  end
  for _, record in ipairs(records) do
    local address = record.address
    if address ~= nil and (record.type == Dns.A or record.type == Dns.AAAA) then
      local host = hunt.hosts[record.name:lower()]
      if host ~= nil then
        add_address(if record.type == Dns.A then host.ipv4 else host.ipv6 end, address)
      end
    end
  end
end

--- Returns the host of `entry` held by the search, or nil if its SRV record has not arrived.
local function host_of(hunt: Hunt, entry: Entry): Host?
  local name = entry.host
  if name == nil then return nil end
  return hunt.hosts[name:lower()]
end

--- Returns whether the search keeps and lists `entry` without an SRV record: it has a TXT record and the search was
--- asked to include such instances.
local function kept_without_srv(hunt: Hunt, entry: Entry): boolean
  return hunt.txt_only and entry.host == nil and entry.txt ~= nil
end

--- Returns `entry` as a caller receives it, with its own lists. Returns nil if the search does not list `entry`
--- because it has no SRV record and is not kept without one.
local function instance_of(hunt: Hunt, entry: Entry): Mdns.Instance?
  local host = host_of(hunt, entry)
  if host == nil and not kept_without_srv(hunt, entry) then return nil end
  local txt = entry.txt or {}
  local ipv4: {string} = if host ~= nil then host.ipv4 else {} end
  local ipv6: {string} = if host ~= nil then host.ipv6 else {} end
  return {
    name = entry.name,
    fullname = entry.fullname,
    service = entry.service,
    host = if host ~= nil then host.name else "" end,
    port = entry.port,
    ipv4 = table.move(ipv4, 1, #ipv4, 1, {}),
    ipv6 = table.move(ipv6, 1, #ipv6, 1, {}),
    txt = txt,
    attributes = Dns.attributes(txt),
    from = entry.from,
  }
end

--- Calls `found` for each unreported instance and returns the count of whole instances. Reports only whole instances
--- unless `all` is true, in which case it reports all instances the search lists.
local function tell(hunt: Hunt, all: boolean): integer
  local whole = 0
  for _, key in ipairs(hunt.order) do
    local entry = hunt.instances[key]
    if entry ~= nil then
      local host = host_of(hunt, entry)
      local is_whole = host ~= nil and entry.txt ~= nil and #host.ipv4 + #host.ipv6 > 0
      if is_whole then whole = whole + 1 end
      local found = hunt.found
      if found ~= nil and not entry.told and (is_whole or all) then
        local instance = instance_of(hunt, entry)
        if instance ~= nil then
          entry.told = true
          found(instance)
        end
      end
    end
  end
  return whole
end

--- Returns the time to ask again after `asks` unanswered questions, doubling the search's retry interval each time.
local function next_ask(hunt: Hunt, now: integer, asks: integer): integer
  return now + hunt.retry_ns * (1 << (asks - 1))
end

--- Forgets each instance without an SRV record once its final question expires, making room for another name. Also
--- forgets all such instances once the search reaches its instance limit. Never forgets an instance kept without an
--- SRV record.
local function forget_unanswered(hunt: Hunt, now: integer)
  for at = #hunt.order, 1, -1 do
    local key = hunt.order[at]
    local entry = if key ~= nil then hunt.instances[key] else nil end
    if key ~= nil and entry ~= nil and entry.host == nil and not kept_without_srv(hunt, entry) and
        (hunt.placed >= hunt.limit or (entry.asks >= FOLLOW_UPS and entry.ask_at <= now)) then
      hunt.instances[key] = nil
      table.remove(hunt.order, at)
      hunt.waiting = hunt.waiting - 1
    end
  end
end

--- Adds `asked` to `due` while the search may still ask for missing records.
local function follow_up(hunt: Hunt, due: mut {Dns.Question}, asked: Dns.Question)
  if hunt.questions_left <= 0 then return end
  hunt.questions_left = hunt.questions_left - 1
  due[#due + 1] = asked
end

--- Adds to `due` the questions for missing records that are due at `now`. Returns the time of the next due question,
--- or `wake` if `wake` is sooner.
local function follow_ups(hunt: Hunt, now: integer, due: mut {Dns.Question}, wake: integer): integer
  forget_unanswered(hunt, now)
  for _, key in ipairs(hunt.order) do
    local entry = hunt.instances[key]
    if entry ~= nil and (entry.host == nil or entry.txt == nil) then
      if entry.asks < FOLLOW_UPS and entry.ask_at <= now then
        -- A TXT record without an SRV record is useless unless the search lists TXT-only instances, and asking for it
        -- would send two questions for an unanswered name.
        if entry.host == nil then follow_up(hunt, due, question(entry.fullname, Dns.SRV)) end
        if entry.txt == nil and (entry.host ~= nil or hunt.txt_only) then
          follow_up(hunt, due, question(entry.fullname, Dns.TXT))
        end
        entry.asks = entry.asks + 1
        entry.ask_at = next_ask(hunt, now, entry.asks)
      end
      -- Also wake after the last question so an instance without an SRV record can be forgotten.
      if entry.asks < FOLLOW_UPS or (entry.host == nil and not kept_without_srv(hunt, entry)) then
        wake = math.min(wake, entry.ask_at)
      end
    end
  end
  for _, key in ipairs(hunt.host_order) do
    local host = hunt.hosts[key]
    if host ~= nil and #host.ipv4 + #host.ipv6 == 0 and host.asks < FOLLOW_UPS then
      if host.ask_at <= now then
        follow_up(hunt, due, question(host.name, Dns.A))
        follow_up(hunt, due, question(host.name, Dns.AAAA))
        host.asks = host.asks + 1
        host.ask_at = next_ask(hunt, now, host.asks)
      end
      if host.asks < FOLLOW_UPS then wake = math.min(wake, host.ask_at) end
    end
  end
  return wake
end

--- Sends questions and listens until the search times out. `done` is called after each datagram; when it returns a
--- number of nanoseconds, the search ends that long from then at the latest. Returns true, or nil and a Failure if
--- the first questions cannot be sent or a wait fails.
local function run(hunt: Hunt, done: function(): integer?): (true) | (nil, Failure)
  local now = Clock.monotonic_ns()
  local deadline = now + hunt.timeout_ns
  local next_query, gap = now, hunt.retry_ns
  local asked = false
  local heard = 0
  while now < deadline do
    local due: mut {Dns.Question} = {}
    local wake = deadline
    if #hunt.pointers > 0 then
      if now >= next_query then
        for _, name in ipairs(hunt.pointers) do
          local pointers = question(name, Dns.PTR)
          due[#due + 1] = pointers
        end
        next_query, gap = now + gap, gap * 2
      end
      wake = math.min(wake, next_query)
    end
    wake = follow_ups(hunt, now, due, wake)
    if #due > 0 then
      local sent, why = ask(hunt, due)
      if not sent and not asked then return nil, why end
      asked = true
    end
    local packet, why = hunt.socket:receive(math.max(0, wake - now))
    now = Clock.monotonic_ns()
    if packet ~= nil then
      hear(hunt, packet, now)
      local rest = done()
      if rest ~= nil then deadline = math.min(deadline, now + rest) end
      heard = heard + 1
      if heard >= YIELD_AFTER and Poll.in_task() then
        heard = 0
        local went_on, cancelled = Clock.sleep(0)
        if not went_on then return nil, cancelled end
        now = Clock.monotonic_ns()
      end
    elseif why.kind ~= "timeout" then
      return nil, why
    end
  end
  return true
end

--- Returns the parsed service for `service`, or nil and a Failure if `service` is not a valid service type.
local function service_of(service: string): (Service) | (nil, Failure)
  local given, why = Dns.labels(service)
  if given == nil then return nil, why end
  local labels: mut {string} = {}
  for i, label in ipairs(given) do
    if i < #given or label:lower() ~= "local" then labels[#labels + 1] = label end
  end
  local count = #labels
  local kind, application, sub = labels[count], labels[count - 1], labels[2]
  if kind == nil or application == nil or (count ~= 2 and count ~= 4) or
      application:sub(1, 1) ~= "_" or (kind:lower() ~= "_tcp" and kind:lower() ~= "_udp") or
      (count == 4 and (sub == nil or sub:lower() ~= "_sub")) then
    return nil, Failure.new(("mdns: '%s' is not a service type: write _http._tcp or, for a " ..
      "sub-type, _printer._sub._http._tcp, with or without .local"):format(service))
  end
  labels[#labels + 1] = "local"
  local name, trouble = Dns.name(labels)
  if name == nil then return nil, trouble end
  return { written = service, name = name, suffix = { application:lower(), kind:lower(), "local" } }
end

--- Returns the instances of `service` on the local network that respond within `opts.timeout_ns`, in the order they
--- are first named. Returns an empty list if nothing responds. `service` is a DNS-SD service type such as
--- `_http._tcp` or `_ipp._tcp.local`: the application protocol name, then `_tcp` or `_udp` (`_udp` for anything other
--- than TCP), and an optional `.local` suffix since the domain is always `local`. A sub-type such as
--- `_printer._sub._http._tcp` finds instances of `_http._tcp` that declare it. ASCII letter case is ignored.
---
--- `service` may also be a list of 1 to 32 service types. One search queries every type on each repeat, from one
--- socket, in as few messages as hold them. The returned list contains the instances of all types in the order they
--- are first named, with each instance's `service` field set to its type. A type listed twice is queried once and
--- keeps the spelling of its first occurrence.
---
--- The returned list includes each instance whose SRV record arrives, so each has a host and port. An instance that
--- is only named is omitted, and one with a TXT record but no SRV record is omitted unless `opts.txt_only` is set.
--- TXT strings and host addresses are included when they arrive, and the search asks for them if a response leaves
--- them out. The search ends early once `opts.limit` instances have all three: with a limit of 1, it returns the
--- first instance found. If `opts.settle_ns` is given, the search ends `opts.settle_ns` after the first instance has
--- all three. The search calls `opts.found` with each listed instance as it becomes known.
---
--- Returns nil and a Failure if the search cannot run:
---
--- - `service` is not a valid service type, or is an empty list, a list of more than 32 types, or a list containing
---   an invalid type.
--- - The socket cannot be bound (the message starts with the address and port).
--- - The group cannot be joined on any interface (the message starts with the group).
--- - No interface accepts a question.
--- - A wait fails; for a cancelled task, the failure has kind "cancelled" and `opts.found` is called with each
---   instance the search would have listed.
---
--- The socket is closed however the search ends. Raises if an option is out of range.
function Mdns.browse(service: string | {string}, opts?: Mdns.Options): ({Mdns.Instance}) | (nil, Failure)
  local written: {string}
  if service is string then written = { service } else written = service end
  if #written == 0 then return nil, Failure.new("mdns: no service type was given") end
  if #written > MAX_SERVICES then
    return nil, Failure.new(("mdns: %d service types given, at most %d allowed per search"):format(
      #written, MAX_SERVICES))
  end
  local services: mut {string: Service} = {}
  local pointers: mut {string} = {}
  for _, one in ipairs(written) do
    local asked, unnamed = service_of(one)
    if asked == nil then return nil, unnamed end
    local key = asked.name:lower()
    if services[key] == nil then
      services[key] = asked
      pointers[#pointers + 1] = asked.name
    end
  end
  local options = opts or {}
  local opened, why = open(options)
  if opened == nil then return nil, why end
  local hunt: Hunt = { ...opened, services = services, pointers = pointers }
  local _socket <close> = hunt.socket
  local settle_ns = options.settle_ns
  local ran, trouble = run(hunt, function(): integer?
    local whole = tell(hunt, false)
    if whole >= hunt.limit then return 0 end
    -- Returned after each later datagram too; `run` keeps the earliest deadline, so this does not push it back.
    if settle_ns == nil or whole == 0 then return nil end
    return settle_ns
  end)
  if not ran then
    -- A failed search returns no list, so `found` is the only way to deliver what a cancelled search collected.
    if trouble.message == Poll.CANCELLED then tell(hunt, true) end
    return nil, trouble
  end
  tell(hunt, true)
  local instances: mut {Mdns.Instance} = {}
  for _, key in ipairs(hunt.order) do
    local entry = hunt.instances[key]
    local instance = if entry ~= nil then instance_of(hunt, entry) else nil end
    if instance ~= nil then instances[#instances + 1] = instance end
  end
  return instances
end

--- Returns `name` formatted by [`Dns.name`], or nil and a Failure if `name` is not a host in the `local` domain.
local function local_host(name: string): (string) | (nil, Failure)
  local labels, why = Dns.labels(name)
  if labels == nil then return nil, why end
  local last = labels[#labels]
  if #labels < 2 or last == nil or last:lower() ~= "local" then
    return nil, Failure.new(("mdns: '%s' is not a host in the .local domain, such as printer.local"):format(name))
  end
  return Dns.name(labels)
end

--- Returns the addresses of host `name` in the `local` domain (such as `printer.local`) that respond within
--- `opts.timeout_ns`: IPv4 addresses first, then IPv6 addresses, each in arrival order, or an empty list if nothing
--- responds. The search ends a tenth of a second after the first address arrives, giving time for other addresses to
--- arrive. The question is sent at most three times: immediately, after `opts.retry_ns`, and after twice
--- `opts.retry_ns` more. `opts.found` is ignored, and `opts.limit` is only checked for range.
---
--- Returns nil and a Failure if `name` is not in the `local` domain or if the search cannot run, as [`Mdns.browse`]
--- describes. Raises if an option is out of range.
function Mdns.resolve(name: string, opts?: Mdns.Options): ({Net.Resolved}) | (nil, Failure)
  local asked, unnamed = local_host(name)
  if asked == nil then return nil, unnamed end
  local hunt, unopened = open(opts or {})
  if hunt == nil then return nil, unopened end
  local _socket <close> = hunt.socket
  local ipv4: mut {string} = {}
  local ipv6: mut {string} = {}
  local key = asked:lower()
  local asked_now = Clock.monotonic_ns()
  hunt.hosts[key] = { name = asked, ipv4 = ipv4, ipv6 = ipv6, asks = 0, ask_at = asked_now }
  hunt.host_order[1] = key
  local settling = false
  local ran, trouble = run(hunt, function(): integer?
    if settling or #ipv4 + #ipv6 == 0 then return nil end
    settling = true
    return SETTLE_NS
  end)
  if not ran then return nil, trouble end
  local addresses: mut {Net.Resolved} = {}
  for _, address in ipairs(ipv4) do
    addresses[#addresses + 1] = { address = address, family = "ipv4" }
  end
  for _, address in ipairs(ipv6) do
    addresses[#addresses + 1] = { address = address, family = "ipv6" }
  end
  return addresses
end

--- An instance held by a responder, with lowercase names for matching questions and records ready to send to group
--- members. `addresses` is the host's address list, shared by all instances on that host.
local record Publication
  --- The pointer's service name, the instance's full name, and its host's name.
  service: string
  instance: string
  host: string
  pointer: Dns.Record
  srv: Dns.Record
  txt: Dns.Record
  addresses: {Dns.Record}
end

--- Returns a responder record at `name` with a TTL of `ttl` seconds. Every record except a pointer sets the
--- cache-flush bit because it is the only record of its name and type (RFC 6762 section 10.2).
local function published_at(name: string, rtype: integer, ttl: integer): Dns.Record
  return { name = name, type = rtype, class = Dns.IN, cache_flush = rtype ~= Dns.PTR, ttl_seconds = ttl }
end

--- Returns the responder publication for `given`, or nil and a Failure if `given` cannot be published. `hosts` maps
--- each lowercase host name to its address records and receives this instance's addresses. Every instance on a host
--- publishes all of that host's addresses, because an address record claims to be the only one of its name and type
--- aside from those sent with it.
local function publication(given: Mdns.Published, hosts: mut {string: mut {Dns.Record}}): (Publication) | (nil, Failure)
  local service, unnamed = service_of(given.service)
  if service == nil then return nil, unnamed end
  local labels, unread = Dns.labels(service.name)
  if labels == nil then return nil, unread end
  if #labels ~= #service.suffix then
    return nil, Failure.new(("mdns: '%s' is a sub-type, which a responder does not publish"):format(given.service))
  end
  local whole: mut {string} = { given.name }
  for _, label in ipairs(labels) do
    whole[#whole + 1] = label
  end
  local instance, misnamed = Dns.name(whole)
  if instance == nil then
    return nil, Failure.within(misnamed, ("mdns: the instance name '%s'"):format(given.name))
  end
  local host, elsewhere = local_host(given.host)
  if host == nil then return nil, elsewhere end
  if math.type(given.port) ~= "integer" or given.port < 0 or given.port > 65535 then
    return nil, Failure.new(("mdns: the port of '%s' must be an integer from 0 to 65535"):format(given.name))
  end
  local strings = given.txt or {}
  if not txt_fits(strings) then
    return nil, Failure.new(("mdns: the TXT record of '%s' is larger than a search keeps"):format(given.name))
  end
  local addresses: mut {Dns.Record} = hosts[host:lower()] or {}
  hosts[host:lower()] = addresses
  -- Adds any addresses from `list` that the host does not already have for record type `rtype`. Returns false if that
  -- would exceed the responder's limit.
  local function add(rtype: integer, list: {string}): boolean
    for _, address in ipairs(list) do
      local known, of_family = false, 0
      for _, record in ipairs(addresses) do
        if record.type == rtype then
          of_family = of_family + 1
          known = known or record.address == address
        end
      end
      if not known and of_family >= MAX_ADDRESSES then return false end
      if not known then
        local record: Dns.Record = { ...published_at(host, rtype, HOST_TTL), address = address }
        addresses[#addresses + 1] = record
      end
    end
    return true
  end
  if not add(Dns.A, given.ipv4 or {}) or not add(Dns.AAAA, given.ipv6 or {}) then
    return nil, Failure.new(("mdns: '%s' has more addresses of a family than the %d a responder publishes"):format(
      given.host, MAX_ADDRESSES))
  end
  return {
    service = service.name:lower(),
    instance = instance:lower(),
    host = host:lower(),
    pointer = { ...published_at(service.name, Dns.PTR, OTHER_TTL), target = instance },
    srv = { ...published_at(instance, Dns.SRV, HOST_TTL),
      srv = { priority = 0, weight = 0, port = given.port, target = host } },
    txt = { ...published_at(instance, Dns.TXT, OTHER_TTL), txt = strings },
    addresses = addresses,
  }
end

--- Returns an error message if a responder cannot publish `held` as `name`, or "" if it can. Encodes the records once
--- here so invalid addresses are rejected when the responder is created rather than per response, and to verify the
--- response leaves room for repeated questions.
local function unanswerable(held: Publication, name: string): string
  local records: mut {Dns.Record} = { held.pointer, held.srv, held.txt }
  for _, record in ipairs(held.addresses) do
    records[#records + 1] = record
  end
  local bytes, unwritten = Dns.encode({ ...Dns.query(".", Dns.PTR, 0), questions = {}, answers = records })
  if bytes == nil then return ("mdns: the instance '%s': %s"):format(name, unwritten) end
  if #bytes > MAX_MESSAGE - QUESTION_BYTES then
    return ("mdns: the records of '%s' are too large for one responder reply"):format(name)
  end
  return ""
end

--- Returns `record` formatted for sending: unchanged for group members, or with cache-flush cleared and a capped TTL
--- for non-members (`legacy` is true).
local function sent_as(record: Dns.Record, legacy: boolean): Dns.Record
  if not legacy then return record end
  return { ...record, cache_flush = false, ttl_seconds = math.min(record.ttl_seconds, LEGACY_TTL) }
end

--- A response as bytes, and the sections of records it holds.
local record Response
  bytes: string
  sections: {{Dns.Record}}
end

--- Returns the responses to `query` for `published`: one per matching instance, with requested records in answers and
--- follow-up records for a pointer or SRV record in additionals. An address shared by two instances is answered once.
--- `legacy` is true if the query came from a non-member of the group. Group members are not sent records that were
--- recently sent to the group, tracked in `sent` against `now`.
local function replies(published: {Publication}, query: Dns.Message, legacy: boolean,
                       sent: {Dns.Record: integer}, now: integer): {Response}
  local out: mut {Response} = {}
  if #query.questions > MAX_QUESTIONS then return out end
  -- The types asked for at each name, read once for all the instances.
  local wanted: mut {string: mut {integer: boolean}} = {}
  for _, asked in ipairs(query.questions) do
    if asked.class == Dns.IN or asked.class == ANY_CLASS then
      local name = asked.name:lower()
      local types = wanted[name] or {}
      types[asked.type] = true
      wanted[name] = types
    end
  end
  local function asks_for(name: string, rtype: integer): boolean
    local types = wanted[name]
    return types ~= nil and (types[rtype] == true or types[Dns.ANY] == true)
  end
  local again = if #query.authorities > 0 then AGAIN_PROBED_NS else AGAIN_NS end
  -- Returns false if the group was already sent `record` too recently.
  local function due(record: Dns.Record): boolean
    local last = sent[record]
    if legacy or last == nil then return true end
    -- A pointer is a name many share, which no one probes for.
    return now - last >= if record.type == Dns.PTR then AGAIN_NS else again end
  end
  local told: mut {string: boolean} = {}
  for _, held in ipairs(published) do
    local ptr = asks_for(held.service, Dns.PTR) and due(held.pointer)
    local srv = asks_for(held.instance, Dns.SRV) and due(held.srv)
    local txt = asks_for(held.instance, Dns.TXT) and due(held.txt)
    local a, aaaa = asks_for(held.host, Dns.A), asks_for(held.host, Dns.AAAA)
    local answers: mut {Dns.Record} = {}
    local additionals: mut {Dns.Record} = {}
    local function put(record: Dns.Record, asked: boolean, beside: boolean)
      if not due(record) then return end
      local shaped = sent_as(record, legacy)
      if asked then
        answers[#answers + 1] = shaped
      elseif beside then
        additionals[#additionals + 1] = shaped
      end
    end
    put(held.pointer, ptr, false)
    put(held.srv, srv, ptr)
    put(held.txt, txt, ptr)
    for _, record in ipairs(held.addresses) do
      local asked = if record.type == Dns.A then a else aaaa end
      local key = ("%s %d %s"):format(held.host, record.type, record.address or "")
      if asked and told[key] == true then
        asked = false
      elseif asked then
        told[key] = true
      end
      put(record, asked, ptr or srv)
    end
    if #answers > 0 then
      local message: Dns.Message = { ...Dns.reply(query), authoritative = true, answers = answers,
        additionals = additionals }
      if not legacy then
        message = { ...message, id = 0, recursion_desired = false, questions = {} }
      end
      local bytes, _ = Dns.encode(message)
      -- A response exceeds the size limit only when repeating questions from a non-member query; drop it.
      if bytes ~= nil and #bytes <= MAX_MESSAGE then
        out[#out + 1] = { bytes = bytes, sections = { answers, additionals } }
      end
    end
  end
  return out
end

--- Responds to queries arriving on `socket` (bound to `port`) for `published`, sending replies to `group` via `vias`
--- or directly to the sender. Runs until a wait fails and returns the Failure.
local function respond(socket: Net.Datagram, port: integer, group: Net.Address, vias: {string},
                       published: {Publication}): Failure
  local heard = 0
  local sent: mut {Dns.Record: integer} = {}
  while true do
    local packet, why = socket:receive()
    if packet == nil then return why end
    -- A member's query (from the group port) is sent with a hop limit of 255. One that arrives with fewer hops came
    -- from off-link and gets no group response (RFC 6762 section 11). A query from another port comes from a
    -- non-member with the system's default hop limit, so it cannot require 255; its reply goes only to a private
    -- address.
    local member = packet.address.port == port
    local query: Dns.Message? = nil
    if #packet.data <= MAX_MESSAGE then query = Dns.decode(packet.data) end
    if query ~= nil and not query.response and query.opcode == 0 and
        (not member or local_link(packet)) then
      -- A query from another port comes from a non-member, so its reply goes by unicast to the query's source
      -- address. Allow only private addresses, because a query naming a remote address would send replies many times
      -- its size to that target.
      local to = Nearby.reply(packet.address.host, packet.address.port, port)
      local legacy = to == "source"
      local now = Clock.monotonic_ns()
      local answers: {Response} = if to ~= "none" then replies(published, query, legacy, sent, now) else {} end
      for _, response in ipairs(answers) do
        if legacy then
          local _, _ = socket:send(response.bytes, packet.address)
        elseif send_by(socket, vias, response.bytes, group) then
          for _, section in ipairs(response.sections) do
            for _, record in ipairs(section) do
              sent[record] = now
            end
          end
        end
      end
    end
    heard = heard + 1
    if heard >= YIELD_AFTER and Poll.in_task() then
      heard = 0
      local went_on, cancelled = Clock.sleep(0)
      if not went_on then return cancelled end
    end
  end
end

--- Returns a responder that publishes 1 to 64 `instances`. Its socket binds `opts.port` as shared and joins the group
--- on the interfaces `opts.via` lists, ready for `serve` to respond to questions about them ([`cosmic.mdns`] says
--- which, and what a responder leaves undone). Two instances may share a host. If they give it different addresses,
--- the host has all of them and each of its instances is published with all of them. The caller owns the names: no
--- other responder is asked whether it publishes them.
---
--- Returns nil and a Failure if the responder cannot be made:
---
--- - `instances` is empty or has more than 64 entries.
--- - An instance has an invalid service type or a sub-type, an invalid label for its name, a host outside the `local`
---   domain, a port out of range, an invalid address, a TXT record past what a search keeps, the same name and
---   service as another instance, or records longer than one response holds.
--- - A host gets more than 16 addresses of one family across its instances.
--- - The socket cannot be bound (for example, another program holds the port without sharing it); the failure gives
---   the address and port first.
--- - The group cannot be joined on any interface; the failure gives the group first.
---
--- Raises if an option is out of range.
function Mdns.responder(instances: {Mdns.Published}, opts?: Mdns.ResponderOptions): (Mdns.Responder) | (nil, Failure)
  local options = opts or {}
  local port = options.port or PORT
  if math.type(port) ~= "integer" or port < 0 or port > 65535 then
    error("mdns: port must be an integer from 0 to 65535", 2)
  end
  local address = options.address or GROUP
  if not is_group(address) then error("mdns: address must be an IPv4 multicast group", 2) end
  if #instances == 0 then
    return nil, Failure.new("mdns: a responder must publish at least one instance")
  end
  if #instances > MAX_PUBLISHED then
    return nil, Failure.new(("mdns: %d instances given, more than the %d a responder publishes"):format(
      #instances, MAX_PUBLISHED))
  end
  local published: mut {Publication} = {}
  local names: mut {string: boolean} = {}
  local hosts: mut {string: mut {Dns.Record}} = {}
  for _, given in ipairs(instances) do
    local held, why = publication(given, hosts)
    if held == nil then return nil, why end
    if names[held.instance] == true then
      return nil, Failure.new(("mdns: the instance '%s' of %s is given twice"):format(given.name, given.service))
    end
    names[held.instance] = true
    published[#published + 1] = held
  end
  -- Check after reading every instance, because a host collects addresses from all of them.
  for at, held in ipairs(published) do
    local given = instances[at]
    local why = unanswerable(held, if given ~= nil then given.name else "" end)
    if why ~= "" then return nil, Failure.new(why) end
  end
  local socket, why = Net.datagram(Net.udp("0.0.0.0", port), { shared = true })
  if socket == nil then return nil, why end
  local vias = options.via or default_vias()
  local set, failed = socket:set_multicast({ hops = HOPS })
  if set then set, failed = join(socket, address, vias) end
  if not set then
    local _, _ = socket:close()
    return nil, failed
  end
  local bound = socket.address.port or port
  local group = Net.udp(address, bound)
  local made: MdnsResponder = {
    address = socket.address,
    socket = socket,
    closed = false,
    answering = function(): Failure
      return respond(socket, bound, group, vias, published)
    end,
  }
  return made
end

return Mdns
