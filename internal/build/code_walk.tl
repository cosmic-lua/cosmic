--- Which modules the identities of the build's code hash.
---
--- Three identities hold the code that decides what a compile or a parse stores: the code that compiles
--- ([`code_identity.coded`]), the analyzer ([`internal.build.importer`]'s `analyzer_identity`) and the code that finds the links of the files ([`internal.build.work`]'s
--- `links_finder`). Each is a walk from roots over `require`, defined here once, so that the identities and the writer
--- of a test's pure store ([`internal.build.closure_store`]) reach the same modules: the pure store keeps the source of exactly the
--- walks a test's closure declares it reads (it requires [`internal.build.reads.pipeline`], `analyzer` or `links`).
--- Each identity hashes the modules of its walk one way, [`internal.build.code_hash`]'s `identity`: by name and code text, so
--- that a comment or layout in any of them moves no key.

local type Failure = require("cosmic.failure")

local record Walks
  --- What a module requires, by name, as [`Store.requires`] returns it: the names, sorted, or nil and why.
  type Requires = function(string): ({string}) | (nil, Failure)

  --- The walk of the code that compiles, from [`compile_roots`].
  pipeline: string
  --- The walk of the analyzer ([`internal.build.importer`]'s `analyzer_modules`).
  analyzer: string
  --- The walk of the code that finds the links of the files ([`internal.build.work`]'s `links_finder`).
  links: string
  --- Every walk, in a fixed order.
  walks: {string}

  --- The modules the analyzer walks from: the derivation, the parse ([`internal.build.parse_derive`], which reads a source and
  --- writes its rows) and the extractors, generators and parser they call. Each is in the walk of the code that compiles too
  --- ([`compile_roots`]), so a parse made again is a compile made again. The schema of the rows a
  --- parse stores ([`lang.analysis_schema`]) is among them: what a source parses to is recorded in its columns. The
  --- walk reaches no module of the checker ([`lang.check`] and what only it runs), which a parse does not run: a root
  --- or a module it reaches that came to require one, for a type alone even, would parse the tree again on every edit
  --- to the checker, and internal/build/importer_test.tl holds the walk to none.
  analyzer_roots: {string}

  --- The modules the code that compiles walks from: the checker and its readers ([`internal.build.pipeline`]), and what else
  --- [`internal.build.importer`] calls that can change a row a compile or a parse stores: the analyzer's roots
  --- ([`analyzer_roots`]), whose `tests` rows a compile appends a test module's tail from; the plans; the tree the rules hold in and
  --- the globals the checker is stripped of ([`lang.withheld`]); and [`internal.build.stamp`], since a stamp it read wrongly would store
  --- a row under another code's key. The walk follows a require of the build's own code (`internal.build.*`, `lang.*`) and of
  --- the template compiler ([`cosmic.template`] and its submodules), whose output [`internal.build.derivation`] stores. It leaves out
  --- the rest of the standard library, which is plumbing (a bug there breaks the build loudly rather than changing
  --- bytecode quietly), and what only stages, fingerprints, reports or finds the host's caches, so an edit to either compiles
  --- nothing again. internal/build/importer_test.tl's `test_the_compile_walk_is_closed_under_require` classifies the
  --- importer's requires outside it.
  compile_roots: {string}

  --- The modules a module declares what text it reads by requiring (a value `require`, which the closure of a test follows),
  --- each with the word it declares ([`internal.build.reads.all`] and its siblings): `pipeline`, `analyzer` and `links` for the walks of this
  --- module, whose sources a pure store keeps; `stubs` for the stubs of the standard-library modules a test names
  --- ([`lang.standard_text`]); `declarations` for a reader of the declarations alone, which every store keeps; and `all`
  --- for a reader of any text, which gives a test the full store.
  markers: {string:string}

  --- The modules the walk `which` ([`pipeline`], [`analyzer`] or [`links`]) reaches over `requires`,
  --- sorted. Nil and why where `requires` failed.
  reach: function(which: string, requires: Walks.Requires): ({string}) | (nil, Failure)

  --- Every module `require` reaches from `roots`, the roots included, sorted, as `requires` returns what a module
  --- requires; `skip`, where given, says of an edge from `name` to `next_name` that the walk does not follow it. The
  --- one walk over `require`: [`reach`]'s and the identities' ([`internal.build.identity`]'s `writer_modules` and
  --- `modules`), a check memo's salts' ([`internal.build.check_memo`]) and a closure store's
  --- declarations' ([`internal.build.closure_store`]). Nil and why where `requires` fails.
  walk: function(roots: {string}, requires: Walks.Requires,
                 skip?: function(name: string, next_name: string): boolean): ({string}) | (nil, Failure)

  --- The modules that start the walk `which`: the identity is named only where one of them is in the store.
  roots_of: function(which: string): {string}
end

local pipeline <const> = "pipeline"
local analyzer <const> = "analyzer"
local links <const> = "links"
local walks <const>: {string} = { pipeline, analyzer, links }

local analyzer_roots <const>: {string} = {
  "internal.build.derivation", "lang.analysis_schema", "internal.build.bind",
  "internal.build.doctest", "internal.build.gen_syscalls", "internal.cosmic.link_text", "internal.build.parse_derive",
}

local compile_roots <const>: {string} = {
  "internal.build.pipeline", "internal.build.plans",
  -- The analyzer's roots ([`analyzer_roots`]) but the parse, which the pipeline requires.
  "internal.build.derivation", "lang.analysis_schema", "internal.build.bind", "internal.build.doctest", "internal.build.gen_syscalls", "internal.cosmic.link_text",
  "internal.build.tree", "lang.withheld", "internal.build.stamp",
}

local markers <const>: {string:string} = {
  ["internal.build.reads.pipeline"] = pipeline, ["internal.build.reads.analyzer"] = analyzer, ["internal.build.reads.links"] = links,
  ["internal.build.reads.all"] = "all",
  -- The modules of the library that check Teal: a program outside cosmic's tree requires these, and none of the markers.
  ["cosmic.load"] = "all", ["cosmic.teal"] = "all",
}

local function roots_of(which: string): {string}
  if which == pipeline then return compile_roots end
  if which == analyzer then return analyzer_roots end
  return { "internal.build.link_files" }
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

--- Whether the walk of the code that compiles ([`pipeline`]) follows a require of `name` ([`Walks.compile_roots`]).
local function compiles(name: string): boolean
  return name:sub(1, 5) == "lang." or name:sub(1, 15) == "internal.build." or name == "cosmic.template" or
    name:sub(1, 16) == "cosmic.template."
end

local function reach(which: string, requires: Walks.Requires): ({string}) | (nil, Failure)
  if which ~= pipeline then return walk(roots_of(which), requires) end
  return walk(roots_of(which), requires, function(_name: string, next_name: string): boolean
    return not compiles(next_name)
  end)
end

local CodeWalk: Walks = {
  pipeline = pipeline, analyzer = analyzer, links = links, walks = walks, analyzer_roots = analyzer_roots,
  compile_roots = compile_roots, markers = markers, reach = reach, walk = walk, roots_of = roots_of,
}

return CodeWalk
