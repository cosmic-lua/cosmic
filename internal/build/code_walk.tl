--- Which modules the identities of the code that reads and checks hash.
---
--- Four identities hold the code that decides what a compile or a parse stores: the checker's readers
--- ([`code_identity.coded`]), the analyzer ([`internal.build.importer`]'s `analyzer_identity`), the readers of the
--- record-field uses (`receivers_identity`) and the code that finds the links of the files ([`internal.build.work`]'s
--- `links_finder`). Each is a walk from roots over `require`, defined here once, so that the identities and the writer
--- of a test's pure store ([`internal.build.closure_store`]) reach the same modules: the pure store keeps the source of exactly the
--- walks a test's closure declares it reads (it requires [`internal.build.reads.pipeline`], `analyzer`, `receivers` or `links`).
--- Each identity hashes the modules of its walk one way, [`internal.build.code_hash`]'s `identity`: by name and code text, so
--- that a comment or layout in any of them moves no key.

local type Failure = require("cosmic.failure")

local record Walks
  --- What a module requires, by name, as [`Store.requires`] returns it: the names, sorted, or nil and why.
  type Requires = function(string): ({string}) | (nil, Failure)

  --- The walk of the checker's readers, from [`internal.build.pipeline`].
  pipeline: string
  --- The walk of the analyzer ([`internal.build.importer`]'s `analyzer_modules`).
  analyzer: string
  --- The walk of the readers of the record-field uses.
  receivers: string
  --- The walk of the code that finds the links of the files ([`internal.build.work`]'s `links_finder`).
  links: string
  --- Every walk, in a fixed order.
  walks: {string}

  --- The modules the analyzer walks from: the derivation, the parse ([`internal.build.parse_derive`], which reads a source and
  --- writes its rows) and the extractors, generators and parser they call. Each but the parse is a root of the compiler's identity too
  --- ([`internal.build.identity`]'s `compiler_roots`), and the parse is in the walk of the checker's readers ([`pipeline`]), which
  --- [`internal.build.pipeline`] requires it into and every compile's key holds, so a parse made again is a compile made again. The schema of the rows a
  --- parse stores ([`internal.build.analysis_schema`]) is among them: what a source parses to is recorded in its columns. The
  --- walk reaches no module of the checker ([`lang.check`] and what only it runs), which a parse does not run: a root
  --- or a module it reaches that came to require one, for a type alone even, would parse the tree again on every edit
  --- to the checker, and internal/build/importer_test.tl holds the walk to none.
  analyzer_roots: {string}

  --- The modules a module declares what text it reads by requiring (a value `require`, which the closure of a test follows),
  --- each with the word it declares ([`internal.build.reads.all`] and its siblings): `pipeline`, `analyzer`, `receivers` and `links` for the walks of this
  --- module, whose sources a pure store keeps; `stubs` for the stubs of the standard-library modules a test names
  --- ([`internal.build.standard_text`]); `declarations` for a reader of the declarations alone, which every store keeps; and `all`
  --- for a reader of any text, which gives a test the full store.
  markers: {string:string}

  --- The modules whose text the receivers' identity holds, in the order it holds them.
  receivers_modules: {string}

  --- What [`internal.build.pipeline`] requires for a type alone (`local type`), which `requires` records though none of it runs
  --- there, and why the walk of the checker's readers leaves it out, by name. Only [`internal.build.pipeline`]'s own require is
  --- left out: one that another module of the walk requires is in it. Every key `coded` names holds each of these
  --- through the compiler's identity ([`internal.build.identity`]'s `compiler_roots`); a parse is keyed by the analyzer's modules
  --- ([`analyzer_roots`]) and not by `coded`.
  type_only: {string:string}

  --- The modules the walk `which` ([`pipeline`], [`analyzer`], [`receivers`] or [`links`]) reaches over `requires`,
  --- sorted: a module of the walk of the checker's readers is one of `lang.` or `internal.build.` only, and the walk of the
  --- receivers' readers is its two modules, followed no further. Nil and why where `requires` failed.
  reach: function(which: string, requires: Walks.Requires): ({string}) | (nil, Failure)

  --- Every module `require` reaches from `roots`, the roots included, sorted, as `requires` returns what a module
  --- requires; `skip`, where given, says of an edge from `name` to `next_name` that the walk does not follow it. The
  --- one walk over `require`: [`reach`]'s and the identities' ([`internal.build.identity`]'s `compiler_modules`,
  --- `writer_modules` and `modules`), a check memo's salts' ([`internal.build.check_memo`]) and a closure store's
  --- declarations' ([`internal.build.closure_store`]). Nil and why where `requires` fails.
  walk: function(roots: {string}, requires: Walks.Requires,
                 skip?: function(name: string, next_name: string): boolean): ({string}) | (nil, Failure)

  --- The modules that start the walk `which`: the identity is named only where one of them is in the store.
  roots_of: function(which: string): {string}
end

local pipeline <const> = "pipeline"
local analyzer <const> = "analyzer"
local receivers <const> = "receivers"
local links <const> = "links"
local walks <const>: {string} = { pipeline, analyzer, receivers, links }

local analyzer_roots <const>: {string} = {
  "internal.build.derivation", "internal.build.analysis_schema", "internal.build.bind",
  "internal.build.doctest", "internal.build.gen_syscalls", "internal.cosmic.link_text", "internal.build.parse_derive",
}

local receivers_modules <const>: {string} = { "internal.build.syntax_receivers", "internal.build.syntax_contracts" }

local type_only <const>: {string:string} = {
  ["internal.build.plans"] = "the `Module` and `Generated` types of what a compile plans and keeps; internal.build.importer runs the plan",
}

local markers <const>: {string:string} = {
  ["internal.build.reads.pipeline"] = pipeline, ["internal.build.reads.analyzer"] = analyzer, ["internal.build.reads.receivers"] = receivers, ["internal.build.reads.links"] = links,
  ["internal.build.reads.all"] = "all",
}

local function roots_of(which: string): {string}
  if which == pipeline then return { "internal.build.pipeline" } end
  if which == analyzer then return analyzer_roots end
  if which == links then return { "internal.build.link_files" } end
  return receivers_modules
end

local function walk(roots: {string}, requires: Walks.Requires,
                    skip?: function(name: string, next_name: string): boolean): ({string}) | (nil, Failure)
  local reached: mut {string:boolean} = {}
  local stack: mut {string} = {}
  for _, name in ipairs(roots) do
    stack[#stack + 1] = name
  end
  while #stack > 0 do
    local name = table.remove(stack)
    if name ~= nil and reached[name] ~= true then
      reached[name] = true
      local required, trouble = requires(name)
      if required == nil then return nil, trouble end
      for _, next_name in ipairs(required) do
        if skip == nil or not skip(name, next_name) then
          stack[#stack + 1] = next_name
        end
      end
    end
  end
  local names: mut {string} = {}
  for name in pairs(reached) do
    names[#names + 1] = name
  end
  table.sort(names)
  return names
end

--- Whether `name` is a module of the checker's readers' walk ([`pipeline`]): one of `lang.` or `internal.build.`.
local function of_checker(name: string): boolean
  return name:sub(1, 5) == "lang." or name:sub(1, 15) == "internal.build."
end

local function reach(which: string, requires: Walks.Requires): ({string}) | (nil, Failure)
  if which == receivers then
    local names: mut {string} = {}
    for _, name in ipairs(receivers_modules) do
      names[#names + 1] = name
    end
    table.sort(names)
    return names
  end
  if which ~= pipeline then return walk(roots_of(which), requires) end
  return walk(roots_of(which), requires, function(name: string, next_name: string): boolean
    return not of_checker(next_name) or (name == "internal.build.pipeline" and type_only[next_name] ~= nil)
  end)
end

local CodeWalk: Walks = {
  pipeline = pipeline, analyzer = analyzer, receivers = receivers, links = links, walks = walks, analyzer_roots = analyzer_roots,
  receivers_modules = receivers_modules, markers = markers, type_only = type_only, reach = reach, walk = walk, roots_of = roots_of,
}

return CodeWalk
