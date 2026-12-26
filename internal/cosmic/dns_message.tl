--- What a DNS message is made of: the records that [`cosmic.dns`] gives its callers, and that the core's reader of
--- messages ([`internal.cosmic.dns`]) makes. They are apart from both, as each requires them.
--- @computes

local type Codec = require("cosmic.codec")

local record DnsMessage
  --- The data of an MX record.
  record Mx
    --- The preference of the exchange; the lowest is tried first.
    preference: integer
    --- The name of the host that takes the mail.
    exchange: string
  end

  --- The data of an SRV record (RFC 2782).
  record Srv
    --- The priority of the target; the lowest is tried first.
    priority: integer
    --- The weight among targets of one priority.
    weight: integer
    --- The port of the service.
    port: integer
    --- The name of the host of the service.
    target: string
  end

  --- The data of an SOA record. Each time is in seconds, from 0 to 4294967295.
  record Soa
    --- The name of the zone's primary server.
    mname: string
    --- The mailbox of the zone's administrator, as a name: its first label is the part before the `@`.
    rname: string
    --- The version of the zone, from 0 to 4294967295.
    serial: integer
    --- How long a secondary waits before it asks for the zone again.
    refresh: integer
    --- How long a secondary waits after a refresh that failed.
    retry: integer
    --- How long a secondary stays authoritative for the zone without a refresh.
    expire: integer
    --- How long a response that a name does not exist may be kept.
    minimum: integer
  end

  --- The data of a CAA record (RFC 8659): one property of the certificate authorities that may issue for a
  --- name.
  record Caa
    --- The flags, from 0 to 255. Bit 128 is the issuer critical flag: an authority that does not know the tag
    --- must not issue.
    flags: integer
    --- The property's tag, 1 to 255 bytes, such as `issue`, `issuewild` or `iodef`.
    tag: string
    --- The property's value: the bytes after the tag, to the end of the data.
    value: Codec.Bytes
  end

  --- The data of an SVCB or HTTPS record (RFC 9460): where a service is reached, and the params of a connection to
  --- it. A param the record does not have is nil. [`cosmic.dns.decode`] holds each param to its shape and no two of them
  --- to each other: a client must itself leave out a record that has `no_default_alpn` with no `alpn`, or that lists
  --- in `mandatory` a param it does not have or the client does not know.
  record Svcb
    --- The priority of the endpoint, from 0 to 65535; the lowest is tried first. 0 makes the record an alias: the
    --- service is found at `target`, and the params mean nothing. [`cosmic.dns.decode`] holds them to their shape all the
    --- same.
    priority: integer
    --- The name of the endpoint's host. `.` is the name the record is about, or in an alias says that there is no
    --- such service.
    target: string
    --- The keys of the params a client must know to use the record, each from 1 to 65535 and over the one before.
    mandatory?: {integer}
    --- The protocols the endpoint speaks beside the service's default ones, as the names TLS negotiates them by, such
    --- as `h2` and `h3`: one or more, each of 1 to 255 bytes.
    alpn?: {string}
    --- Whether the endpoint does not speak the default protocols (HTTP/1.1, for HTTPS): it speaks those of `alpn`
    --- alone. [`cosmic.dns.decode`] sets it, and nil is written as false is.
    no_default_alpn?: boolean
    --- The port of the endpoint, from 0 to 65535, where it is not the service's own.
    port?: integer
    --- One or more IPv4 addresses of the endpoint, to use until its A records are known.
    ipv4hint?: {string}
    --- The configurations of Encrypted ClientHello: the bytes of a TLS ECHConfigList, one or more, which are not read
    --- here.
    ech?: Codec.Bytes
    --- One or more IPv6 addresses of the endpoint, to use until its AAAA records are known.
    ipv6hint?: {string}
    --- The bytes of each other param by its key, from 7 to 65535; nil where there is none.
    others?: {integer: Codec.Bytes}
  end

  --- One question of a message.
  record Question
    --- The name asked about.
    name: string
    --- The type asked for, as [`cosmic.dns.A`], from 0 to 65535.
    type: integer
    --- The class, [`cosmic.dns.IN`] for the internet, from 0 to 32767: the low 15 bits of the class on the wire, so a
    --- class of 0xFFFF there reads as 32767 with `unicast_response` true.
    class: integer
    --- Whether the response is wanted by unicast. It is the top bit of the class on the wire, which multicast DNS
    --- alone gives a meaning (RFC 6762 section 5.4): any other query leaves it false.
    unicast_response: boolean
  end

  --- One resource record of a message.
  record Record
    --- The name the record is about.
    name: string
    --- The type of the record, as [`cosmic.dns.TXT`], from 0 to 65535.
    type: integer
    --- The class, [`cosmic.dns.IN`] for the internet, from 0 to 32767: the low 15 bits of the class on the wire, so a
    --- class of 0xFFFF there reads as 32767 with `cache_flush` true.
    class: integer
    --- Whether the record replaces what a cache holds for its name and type. It is the top bit of the class on
    --- the wire, which multicast DNS alone gives a meaning (RFC 6762 section 10.2): any other record leaves it
    --- false.
    cache_flush: boolean
    --- The seconds the record may be kept, from 0 to 4294967295.
    ttl_seconds: integer
    --- The data of the record as it is on the wire. [`cosmic.dns.decode`] sets it on every record; there, a name
    --- inside it may be a pointer into the message it came from. [`cosmic.dns.encode`] writes it for a record that has
    --- no field of its type, and refuses one over 65535 bytes.
    rdata?: Codec.Bytes
    --- The address of an A record as four decimal numbers (`192.0.2.1`), or of an AAAA record in the text of
    --- RFC 5952 (`2001:db8::1`), with an IPv4-mapped address as `::ffff:192.0.2.1`. [`cosmic.dns.encode`] also reads
    --- an AAAA address in any other spelling of RFC 4291.
    address?: string
    --- The name an NS, CNAME or PTR record gives.
    target?: string
    --- The data of an MX record.
    mx?: DnsMessage.Mx
    --- The character strings of a TXT record, in order, each of 0 to 255 bytes. [`cosmic.dns.decode`] reads data of
    --- no bytes as one empty string, and [`cosmic.dns.encode`] writes an empty list as one. [`cosmic.dns.attributes`] reads
    --- the strings as keys and values.
    txt?: {Codec.Bytes}
    --- The data of an SRV record.
    srv?: DnsMessage.Srv
    --- The data of an SOA record.
    soa?: DnsMessage.Soa
    --- The data of a CAA record.
    caa?: DnsMessage.Caa
    --- The data of an SVCB or HTTPS record.
    svcb?: DnsMessage.Svcb
  end

  --- A whole message. The header's reserved bit is read as nothing and written as 0.
  record Message
    --- The identifier a reply repeats, from 0 to 65535.
    id: integer
    --- Whether the message is a response, not a query.
    response: boolean
    --- The kind of query, from 0 to 15: 0 is a standard query, 2 a server's status, 4 a notify, 5 an update.
    opcode: integer
    --- Whether the responding server is an authority for the name.
    authoritative: boolean
    --- Whether the message was cut to fit its transport.
    truncated: boolean
    --- Whether the server is asked to resolve the question in full.
    recursion_desired: boolean
    --- Whether the responding server offers recursion.
    recursion_available: boolean
    --- Whether the server holds every record of the response to be authentic (RFC 4035).
    authentic_data: boolean
    --- Whether the server is asked not to check signatures (RFC 4035).
    checking_disabled: boolean
    --- The response code, from 0 to 15: 0 is no error, 1 a query the server could not read, 2 a failure of the
    --- server, 3 a name that does not exist, 4 a kind of query it does not have, 5 a refusal.
    rcode: integer
    --- The questions.
    questions: {DnsMessage.Question}
    --- The answer section's records.
    answers: {DnsMessage.Record}
    --- The records that name the authorities.
    authorities: {DnsMessage.Record}
    --- The additional records.
    additionals: {DnsMessage.Record}
  end
end

return DnsMessage
