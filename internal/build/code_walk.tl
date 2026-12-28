--- Defines which modules the build's code identities hash.
---
--- Three identities cover the code that decides what a compile or parse stores: the compiler
--- ([`code_identity.coded`]), the analyzer ([`internal.build.importer`]'s `analyzer_identity`), and the link finder
--- ([`internal.build.work`]'s `links_finder`). Each walk starts from roots and follows `require`. Defining them once
--- here ensures that the identities and a test's pure store writer ([`internal.build.closure_store`]) reach the same
--- modules: the pure store keeps the source for exactly the walks a test's closure declares it reads by requiring
--- [`internal.build.reads.pipeline`], `analyzer`, or `links`. Each identity hashes its walk's modules the same way
--- via [`internal.build.code_hash`]'s `identity`, by name and code text, so changing a comment or layout in any
--- module does not change any key.

local type Failure = require("cosmic.failure")

local record Walks
  --- Returns the sorted names of the modules a given module requires, as [`Store.requires`] does, or nil and a
  --- failure.
  type Requires = function(string): ({string}) | (nil, Failure)

  --- The walk of the code that compiles, from [`compile_roots`].
  pipeline: string
  --- The walk of the analyzer ([`internal.build.importer`]'s `analyzer_modules`).
  analyzer: string
  --- The walk of the code that finds the links of the files ([`internal.build.work`]'s `links_finder`).
  links: string
  --- Every walk, in a fixed order.
  walks: {string}

  --- The modules the analyzer walks from: the derivation, the parse ([`internal.build.parse_derive`], which reads a
  --- source and writes its rows), and the extractors, generators and parser they call. Each is also in the walk of
  --- the code that compiles ([`compile_roots`]), so re-parsing also recompiles. The schema of the rows a parse stores
  --- ([`lang.analysis_schema`]) is among them. What a source parses to is recorded in its columns. The walk reaches
  --- no module of the checker ([`lang.check`] and what only it runs), which a parse does not run. If a root or a
  --- module it reaches required a checker module, even for a type alone, every edit to the checker would re-parse the
  --- tree. internal/build/importer_test.tl enforces that the walk reaches no checker module.
  analyzer_roots: {string}

  --- The modules the code that compiles walks from: the checker and its readers ([`internal.build.pipeline`]), plus
  --- everything else [`internal.build.importer`] calls that can change a row stored by a compile or parse. Those
  --- include:
  ---
  --- - the analyzer's roots ([`analyzer_roots`]), whose `tests` rows a compile uses to append a test module's tail
  --- - the plans
  --- - the tree the rules hold in and the globals stripped from the checker ([`lang.withheld`])
  --- - [`internal.build.stamp`], because a stamp read wrongly would store a row under another code's key
  ---
  --- The walk follows requires of the build's own code (`internal.build.*`, `lang.*`) and of the template compiler
  --- ([`cosmic.template`] and its submodules), whose output [`internal.build.derivation`] stores. It leaves out the
  --- rest of the standard library, which is plumbing (a bug there breaks the build loudly rather than changing
  --- bytecode quietly). It also leaves out code that only stages, fingerprints, reports or finds the host's caches.
  --- Edits to those modules do not trigger a recompile. `test_the_compile_walk_is_closed_under_require` in
  --- internal/build/importer_test.tl classifies the importer's requires outside the walk.
  compile_roots: {string}

  --- Maps each marker module to the word it declares ([`internal.build.reads.all`] and its siblings). A module
  --- declares what text it reads by requiring one of these modules with a value `require`, which a test's closure
  --- follows:
  ---
  --- - `pipeline`, `analyzer` and `links`: the walks of this module, whose sources a pure store keeps
  --- - `stubs`: the stubs of the standard-library modules a test names ([`lang.standard_text`])
  --- - `declarations`: a reader of declarations alone, which every store keeps
  --- - `all`: a reader of any text, which gives a test the full store
  markers: {string:string}

  --- Returns the sorted list of modules that walk `which` ([`pipeline`], [`analyzer`] or [`links`]) reaches over
  --- `requires`. Returns nil and a failure if `requires` fails.
  reach: function(which: string, requires: Walks.Requires): ({string}) | (nil, Failure)

  --- Returns the sorted list of modules reached by `require` from `roots`, including `roots`, using `requires` to get
  --- what each module requires. If `skip` is given and returns true for an edge from `name` to `next_name`, the walk
  --- does not follow that edge. This is the single walk over `require` used by [`reach`], identities
  --- ([`internal.build.identity`]'s `writer_modules` and `modules`), check memo salts
  --- ([`internal.build.check_memo`]), and closure store declarations ([`internal.build.closure_store`]). Returns nil
  --- and a failure if `requires` fails.
  walk: function(roots: {string}, requires: Walks.Requires,
                 skip?: function(name: string, next_name: string): boolean): ({string}) | (nil, Failure)

  --- Returns the modules that start the walk `which`. The identity is named only if one of those modules is in the
  --- store.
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
  -- The analyzer's roots ([`analyzer_roots`]) except the parse, which the pipeline requires.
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

--- Returns true if the walk of the code that compiles ([`pipeline`]) follows a require of `name`
--- ([`Walks.compile_roots`]).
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
