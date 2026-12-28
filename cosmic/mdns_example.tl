--- Worked examples for [`cosmic.mdns`], shown by `cosmic docs` under the symbol each one demonstrates and run by
--- `cosmic test` like any other test. See the `examples` table in doc/design.md.

local Clock = require("cosmic.clock")
local Mdns = require("cosmic.mdns")
local Poll = require("cosmic.poll")
local Test = require("cosmic.test")

--- Each example queries a stand-in printer on the worker's loopback, not the network.
Test.policy{ loopback = { "127.0.0.1" } }

local record Example end

--- The site-local multicast group the stand-in joins on the loopback interface.
local GROUP <const> = "239.255.53.99"

--- Returns a stand-in printer responder on loopback, named with a dot and a space. The system chooses its port, which
--- `address` reports. It responds once `serve` runs.
local function stand_in(): Mdns.Responder
  return (assert(Mdns.responder({
    { service = "_ipp._tcp", name = "Front Desk. Printer", host = "printer.local", port = 631,
      ipv4 = { "192.0.2.7" }, ipv6 = { "2001:db8::7" }, txt = { "txtvers=1", "rp=printers/front", "Color=T" } },
  }, { address = GROUP, port = 0, via = { "127.0.0.1" } })))
end

--- Browse for printers on the network: [`Mdns.browse`] returns each instance of the service type and where to reach
--- it. On a real network, `Mdns.browse("_ipp._tcp")` searches for three seconds. Here `address` and `port` send the
--- query to the stand-in instead, and `limit` ends the search after the first printer.
function Example.browse()
  Poll.run(function()
    local device <close> = stand_in()
    Poll.spawn(function() assert(device:serve()) end)
    local printers = assert(Mdns.browse("_ipp._tcp", { address = "127.0.0.1", port = assert(device.address.port),
      limit = 1, timeout_ns = Clock.seconds(5) }))
    for _, printer in ipairs(printers) do
      print(printer.name, printer.host, printer.port, printer.ipv4[1], printer.ipv6[1])
      print(printer.fullname, printer.attributes["rp"], printer.from)
    end
    local printer = assert(printers[1])
    assert(printer.name == "Front Desk. Printer" and printer.host == "printer.local" and printer.port == 631)
    assert(printer.ipv4[1] == "192.0.2.7" and printer.ipv6[1] == "2001:db8::7")
    assert(printer.attributes["rp"] == "printers/front" and printer.attributes["color"] == "T")
    assert(printer.txt[3] == "Color=T" and printer.from == "127.0.0.1")
  end)
end

--- Browse several service types in one search. A device often advertises more than one type, and each instance's
--- `service` field says which type it matched. The stand-in is a printer, not a web server, so nothing publishes
--- `_http._tcp`. `settle_ns` ends the search a tenth of a second after the printer responds, instead of waiting five
--- seconds for the other type.
function Example.several()
  Poll.run(function()
    local device <close> = stand_in()
    Poll.spawn(function() assert(device:serve()) end)
    local found = assert(Mdns.browse({ "_ipp._tcp", "_http._tcp" }, { address = "127.0.0.1",
      port = assert(device.address.port), settle_ns = Clock.ms(100), timeout_ns = Clock.seconds(5) }))
    for _, instance in ipairs(found) do
      print(instance.service, instance.name, instance.port)
    end
    local printer = assert(found[1])
    assert(#found == 1 and printer.service == "_ipp._tcp" and printer.name == "Front Desk. Printer")
  end)
end

--- Handle instances as they arrive: `found` runs for each instance during the search, so a program can show the first
--- one before the time limit passes.
function Example.found()
  Poll.run(function()
    local device <close> = stand_in()
    Poll.spawn(function() assert(device:serve()) end)
    local names: mut {string} = {}
    local printers = assert(Mdns.browse("_ipp._tcp.local", {
      address = "127.0.0.1",
      port = assert(device.address.port),
      limit = 1,
      found = function(printer: Mdns.Instance)
        print("found " .. printer.name)
        names[#names + 1] = printer.name
      end,
    }))
    assert(#printers == 1 and #names == 1 and names[1] == "Front Desk. Printer")
  end)
end

--- Resolve a host in the `local` domain, with IPv4 addresses first. [`Mdns.resolve`] ends soon after the first
--- response instead of waiting for the time limit.
function Example.resolve()
  Poll.run(function()
    local device <close> = stand_in()
    Poll.spawn(function() assert(device:serve()) end)
    local addresses = assert(Mdns.resolve("printer.local", { address = "127.0.0.1",
      port = assert(device.address.port) }))
    for _, address in ipairs(addresses) do
      print(address.family, address.address)
    end
    assert(#addresses == 2 and assert(addresses[1]).address == "192.0.2.7")
    assert(assert(addresses[2]).family == "ipv6")
  end)
end

--- Listen as a member of the multicast group ("group" in [`Mdns.Listen`]). The search binds the port as shared, joins
--- the group on the interfaces `via` lists, and receives traffic sent to the group. Here the group is a site-local
--- group on loopback, where the stand-in is also a member and responds to the group. On a real network,
--- `{ listen = "group" }` is enough: the multicast DNS group, port 5353, and the machine's interfaces are the
--- defaults.
function Example.group()
  Poll.run(function()
    local device <close> = stand_in()
    Poll.spawn(function() assert(device:serve()) end)
    local printers = assert(Mdns.browse("_ipp._tcp", { listen = "group", address = GROUP,
      port = assert(device.address.port), via = { "127.0.0.1" }, limit = 1, timeout_ns = Clock.seconds(5) }))
    local found = assert(printers[1])
    print(found.name, found.from)
    assert(found.name == "Front Desk. Printer" and found.port == 631)
  end)
end

--- Publish a service: [`Mdns.responder`] binds the port and joins the group, and `serve` responds to questions about
--- the instances until the responder closes (here via `<close>` when the function returns). On a real network, omit
--- the options to use the multicast DNS group and port 5353. Here the responder uses a site-local group on loopback
--- and lets the system choose a port, which the search passes in.
function Example.responder()
  Poll.run(function()
    local responder <close> = assert(Mdns.responder({
      { service = "_http._tcp", name = "Notes", host = "notes.local", port = 8080, ipv4 = { "192.0.2.9" },
        txt = { "path=/notes" } },
    }, { address = GROUP, port = 0, via = { "127.0.0.1" } }))
    local serving = Poll.spawn(function() assert(responder:serve()) end)
    local found = assert(Mdns.browse("_http._tcp", { address = "127.0.0.1", port = assert(responder.address.port),
      limit = 1, timeout_ns = Clock.seconds(5) }))
    local notes = assert(found[1])
    print(notes.name, notes.host, notes.port, notes.ipv4[1], notes.attributes["path"])
    assert(notes.name == "Notes" and notes.host == "notes.local" and notes.port == 8080)
    assert(responder:close())
    assert(serving:join())
  end)
end

return Example
