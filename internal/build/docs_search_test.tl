--- What the tool's own database records as the public standard library, which a search or a lookup of a project outside
--- cosmic's tree is held to. That a search in words finds the symbol a person means is a check of the tree
--- ([`docs_checks.searches`]), so an edit of a doc comment that breaks one is told by `cosmic check`.

local Sqlite = require("cosmic.sqlite")
local Store = require("cosmic.store")
local Test = require("cosmic.test")

Test.policy{
  grants = { { path = "core", letters = "r" }, { path = "o/cosmic.db", letters = "r" } },
}

--- The tool records the public standard library as public and nothing
--- else: a module of the library any module may require, a declaration of
--- it that is no module ([`cosmic.sys`]), and no internal module, no test,
--- and no module a closed directory keeps to itself (`cosmic.web.router`,
--- where `cosmic.web.input` says `--- @public`). Beside the library, the
--- `cosmic` verbs' help pages under cmd/cosmic/help/ are public, so
--- `cosmic help <verb>` reads one outside the tree. A public source covers
--- exactly these.
local function test_the_tool_records_the_public_library()
  local databases: {Sqlite.Handle} = Store.databases()
  local binary = assert(databases[#databases], "the tool has a database")
  local rows = assert(binary:rows(
    "SELECT (SELECT count(*) FROM public_modules WHERE path IN ('cosmic.fs', 'cosmic.sys', 'cosmic.web', " ..
      "'cosmic.web.input', 'cosmic.http.server')), " ..
      "(SELECT count(*) FROM public_modules WHERE path LIKE 'internal.cosmic.%' OR path LIKE '%\\_test' ESCAPE '\\' " ..
      "OR (path NOT LIKE 'cosmic.%' AND path NOT LIKE 'cmd.cosmic.help.%')), " ..
      "(SELECT count(*) FROM public_modules WHERE path IN ('cosmic.web.router', 'cosmic.template.lex')), " ..
      "(SELECT count(*) FROM modules WHERE path LIKE 'cosmic.%' " ..
      "AND file NOT GLOB 'cosmic/*/*' AND path NOT IN (SELECT path FROM public_modules)), " ..
      "(SELECT group_concat(path, ' ' ORDER BY path) FROM modules WHERE kind = 'module' AND path LIKE 'cosmic.%' " ..
      "AND path NOT IN (SELECT path FROM public_modules)), " ..
      "(SELECT count(*) FROM public_modules WHERE path IN ('cmd.cosmic.help.json', 'cmd.cosmic.help.test'))"))
  local row = assert(rows[1])
  assert(row:integer(1) == 5, "a module any module may require is public, a declaration among them: " .. tostring(row:integer(1)))
  assert(row:integer(2) == 0, "an internal module, a test or a module outside the library is recorded: " .. tostring(row:integer(2)))
  assert(row:integer(3) == 0, "a module a closed directory keeps to itself is recorded: " .. tostring(row:integer(3)))
  assert(row:integer(4) == 0, "a module directly under cosmic/ is not recorded: " .. tostring(row:integer(4)))
  assert(row:integer(6) == 2, "a verb's help page is public: " .. tostring(row:integer(6)))
  -- Every module of the library a closed directory keeps, one for the tree alone (`--- @tree`) among them. One more here is
  -- a module whose docs a project has lost:
  -- say `--- @public` in it, or name it here on purpose.
  local kept = "cosmic.agent.api_answers cosmic.agent.confirms cosmic.agent.linked cosmic.agent.log_line cosmic.agent.prompt_data cosmic.agent.prompt_text cosmic.agent.readmes cosmic.agent.retold cosmic.agent.run_text cosmic.agent.run_text_data " ..
    "cosmic.agent.tools_client cosmic.agent.tools_server cosmic.agent.where_text cosmic.child.cgroup cosmic.child.handle cosmic.child.hint cosmic.child.hold cosmic.child.options cosmic.child.plan cosmic.child.relay cosmic.child.sink cosmic.child.wiring cosmic.cloudflare.definition cosmic.cloudflare.deploy cosmic.cloudflare.files cosmic.cloudflare.plan " ..
    "cosmic.cloudflare.remote cosmic.cloudflare.store cosmic.doc.declared cosmic.doc.examples cosmic.doc.members cosmic.doc.pages " ..
    "cosmic.doc.resolve cosmic.doc.search cosmic.doc.types cosmic.doc.usage cosmic.html.shown cosmic.http.fetch " ..
    "cosmic.http.h1 cosmic.http.h2_connection cosmic.http.h2_rules cosmic.http.h2_server " ..
    "cosmic.http.meter cosmic.http.proxy cosmic.http.script cosmic.http.upload cosmic.http.wire " ..
    "cosmic.mcp.wire cosmic.netstack.rack cosmic.netstack.rate cosmic.netstack.tcp cosmic.relay.address " ..
    "cosmic.relay.grant cosmic.sandbox.cap_aliases cosmic.sandbox.cap_links cosmic.sandbox.caps cosmic.sandbox.mount_table cosmic.sandbox.page cosmic.sandbox.policy cosmic.sandbox.seatbelt " ..
    "cosmic.sandbox.tailnet cosmic.sandbox.term_filter cosmic.sandbox.term_relay cosmic.sandbox.xcrun cosmic.tailnet.exchange cosmic.tailnet.exit " ..
    "cosmic.tailnet.ingress cosmic.tailnet.tsmp " ..
    "cosmic.template.codegen cosmic.template.context cosmic.template.dialect.html cosmic.template.lex " ..
    "cosmic.template.markup cosmic.template.parse cosmic.template.types cosmic.web.app cosmic.web.builtin " ..
    "cosmic.web.client_cert cosmic.web.csrf_field cosmic.web.csrf_meta cosmic.web.dev_tag cosmic.web.error_page " ..
    "cosmic.web.errors cosmic.web.htmx_head cosmic.web.login cosmic.web.markup_data cosmic.web.middleware cosmic.web.negotiate " ..
    "cosmic.web.request cosmic.web.response cosmic.web.route cosmic.web.router cosmic.web.testing cosmic.web.typed cosmic.wireguard.config " ..
    "cosmic.wireguard.device.allowedips cosmic.wireguard.device.noise cosmic.wireguard.device.replay cosmic.wireguard.relay cosmic.wireguard.relay_links"
  assert(row:text(5) == kept, "the modules the library keeps to itself: " .. row:text(5))
end
