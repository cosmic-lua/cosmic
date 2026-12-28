--- Holds the [`Driver.Build`] program that a `cosmic lsp` session ([`internal.build.lsp.check`]) reuses between
--- document checks. In this program, the document being checked uses its module's full source, and every other module
--- uses the stub it serves to its dependents ([`internal.build.lsp.source`]).
---
--- A check replaces the document's text in the program ([`Driver.Build.replace`]), which lowers the modules again
--- from the syntax they already have instead of reading the document's requires from their sources. An edit therefore
--- costs only the standard library's declarations, the stubs the document reaches, and the document itself. Switching
--- to another document restores the previous document as its stub, so the program sees each module as a build sees it
--- for its dependents. A module whose served stub changes (an edited open document or a new stub from the stage) is
--- updated the same way ([`held.put`]).
---
--- A program cannot forget a module. When a module is lost (a module removed from the stage, or a document for an
--- unlisted file that is left), the program is marked `dead` on [`held.Program`] so the session creates a new one.
local Driver = require("lang.driver")
local Pipeline = require("internal.build.pipeline")
local Alone = require("lang.alone")
local StandardMeant = require("lang.standard_meant")
local TreeProgram = require("lang.tree_program")
local type SourceParse = require("lang.source_parse")

local record held
  --- The document being checked: the module it is and the source the program was given for it.
  record Focus
    module: string
    source: Driver.Source
  end

  --- Where the program finds the document being checked, which it reads in place of what serves the module.
  record Slot
    mut focus: Focus?
  end

  --- One session's program.
  record Program
    options: Alone.Options
    build: Driver.Build
    --- What resolves a `require`: the document being checked, then what serves the module.
    standard: Driver.Provider
    slot: Slot
    --- Returns the stub source that `module` serves to its dependents, or nil if none exists.
    serve: function(module: string): Driver.Source?
    --- True when the program holds a module that does not belong in it, so the next check recreates the program.
    mut dead: boolean
  end
end

local type Program = held.Program

--- Nothing of the index is left out.
local function none(_: string): boolean
  return false
end

--- Returns a new program with `options`. `serve` provides every module except the document being checked, and `meant`
--- suggests candidate modules for an unresolved `require`.
function held.new(options: Alone.Options, serve: function(module: string): Driver.Source?,
                  meant: function(name: string, file: string): {string}): Program
  local slot: held.Slot = { focus = nil }
  local index = Driver.index({}, none)
  --- Returns the focused document's source if it matches `module`, otherwise what serves `module`.
  local function provider(module: string): Driver.Source?
    local focus = slot.focus
    if focus ~= nil and focus.module == module then return focus.source end
    return serve(module)
  end
  local build = TreeProgram.build(index, options.globals, true, nil, provider, StandardMeant.wrap(meant), options.project)
  return {
    options = options,
    build = build,
    standard = provider,
    slot = slot,
    serve = serve,
    dead = false,
  }
end

--- Replaces the program's text for `module` with `text`. Marks `self.dead` if the program has not parsed `module`.
local function replaced(self: Program, module: string, text: string)
  local outcome = self.build:parsed(module)
  if outcome == nil then
    self.dead = true
    return
  end
  if outcome.source.text ~= text then self.build:replace(module, text) end
end

--- Updates the program with the changed stub source `served` for `served.module`. Does nothing if `served.module` is
--- the document currently being checked.
function held.put(self: Program, served: Driver.Source)
  local focus = self.slot.focus
  if focus ~= nil and focus.module == served.module then return end
  replaced(self, served.module, served.text)
end

--- Sets `source` as the document being checked and restores the previous document to its served stub. Returns the
--- program's outcome for `source`, or nil if the program lost a module (`dead`). When `dead` is set, the program
--- still holds the previous document as full source, so nothing is checked and the caller creates a new program.
function held.document(self: Program, source: Driver.Source, reading?: SourceParse.Reading): Driver.Outcome?
  local before = self.slot.focus
  if before ~= nil and before.module ~= source.module then
    local served = self.serve(before.module)
    if served == nil then
      -- The previous module is not served (a file the stage does not list, or a template that does not compile).
      self.dead = true
      return nil
    else
      replaced(self, before.module, served.text)
    end
  end
  self.slot.focus = { module = source.module, source = source }
  local outcome = self.build:parsed(source.module)
  if outcome == nil then
    return nil
  end
  -- A module new to the program was read from `source`; a module it already held is read from `source.text` again.
  if outcome.source ~= source then
    return self.build:replace(source.module, source.text, reading)
  end
  return outcome
end

--- Returns the program state that [`Pipeline.review`] reads for `file` (`module`) with content `text`. The index used
--- to judge a standard-library module's stub contains only this document, and `text_of` gives the text of any other
--- module in the tree.
function held.built(self: Program, file: string, text: string, module: string, tests: boolean,
                    text_of: function(name: string): string?): Pipeline.Built
  local index = Driver.index({ { file, text, module } }, none, function(_: string, _: string): Driver.Extra
    return { tests = tests }
  end)
  return { build = self.build, index = index, globals = self.options.globals,
    standard = self.standard, types = true, given = {}, stubs = nil, stubbed = nil, stored = {}, project = self.options.project,
    standing = {}, text_of = text_of }
end

return held
