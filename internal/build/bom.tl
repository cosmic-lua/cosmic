--- The bill of materials: every third-party component a cosmic binary
--- carries, with its version, where it came from, its license and the
--- notices that license asks a copy to travel with.
---
--- The facts live beside the pin they describe. A vendored tree's
--- `vendor/<name>/PIN` adds three keys to the ones [`bin/vendor`] reads:
---
---     kind data                        "library" when absent; `test` for data
---                                      only tests read, which no record lists
---     license MIT AND APSL-2.0         an SPDX expression, the rest of the line
---     notice LICENSE.md                a file under the tree, the whole of it
---     notice src/lua.h:524-543         or those lines of it, 1-based
---
--- `notice` may repeat. Every other key is read once, with the first line winning, matching [`bin/vendor`]. A PIN is
--- part of what the core is built from ([`internal.build.identity.record_fingerprint`]'s image hash), so correcting
--- one of these lines reboots the core as a version bump does. Components that cosmic's build links in without
--- vendoring have a record of the same grammar at `internal/build/bom/<name>.pin`, with their notices beside it.
--- These are zig's own runtime, the musl libc that the Linux cores link statically against, and the system call
--- tables ported from Cosmopolitan libc's pledge-linux.c into core/promises.c. A tree's patches under `patch/<name>/`
--- are listed with the component, along with any files in the tree that descend from it whole (`descendants`). That
--- shows the code is not upstream's as published.
---
--- The tool's database carries two tables built from these records (see [`internal.build.schema`]): `components` has
--- one row per component, and `notices` holds each notice's text under the component that names it. [`bom.fill`]
--- writes both tables when the tool is built (in [`internal.build.writer`]'s `carried`) and refuses a pin that names
--- no license, so a newly vendored tree cannot ship without one. `cosmic bom` prints them.
---
--- TODO: check each `license` as an SPDX expression of known ids rather than taking the line as written, once the
--- tree vendors SPDX's license list to check against. [`internal/build/bom_test.tl`] only checks it against the
--- `SPDX-License-Identifier` tags in the tree's own files.

local Fs = require("cosmic.fs")
local Hash = require("cosmic.hash")
local Json = require("cosmic.json")
local Sqlite = require("cosmic.sqlite")
local build_schema = require("internal.build.schema")
local type Build = build_schema.Build
local String = require("cosmic.string")
local Url = require("cosmic.url")
local bind = require("internal.build.bind")
local plural = require("lang.plural")

local text = bind.text

local record bom
  --- One `notice` line: a file under the component's directory and the lines to keep. `first` is nil for the whole
  --- file.
  record Notice
    file: string
    first?: integer
    last?: integer
  end

  --- One record, as [`bom.parse`] reads it.
  record Component
    name: string
    mut kind: string
    mut version: string
    mut url: string
    --- The digest of the upstream archive as fetched, or "" if the record omits this digest (a component cosmic does
    --- not fetch itself, or a component whose upstream publishes another digest).
    mut sha256: string
    --- As `sha256`, for the upstream that publishes SHA3-256.
    mut sha3_256: string
    mut license: string
    notices: mut {bom.Notice}
  end

  --- One component as the database holds it.
  record Row
    name: string
    kind: string
    version: string
    license: string
    url: string
    sha256: string
    sha3_256: string
    --- `<file> <sha256>`, one per line: first the tree's files that descend from the component whole, then
    --- `patch/<name>/<file>` in name order. It is "" for a component shipped as published.
    patches: string
  end
end

--- The kinds a component may be: CycloneDX's own words for them.
local kinds: {string:boolean} = { library = true, data = true, test = true }

--- Parses a `notice` line's value (`path` or `path:first-last`), or returns nil and an error message if it is
--- invalid.
local function notice_of(value: string): bom.Notice?, string
  local file, first, last = value:match("^(.-):(%d+)%-(%d+)$")
  if file == nil then
    if value:find(":", 1, true) ~= nil then
      return nil, "notice " .. value .. ": a range is written file:first-last"
    end
    return { file = value }, ""
  end
  local from, to = math.tointeger(tonumber(first)), math.tointeger(tonumber(last))
  if from == nil or to == nil or from < 1 or to < from then
    return nil, "notice " .. value .. ": the range is empty"
  end
  return { file = file, first = from, last = to }, ""
end

--- Parses `source` into a component named `name`. `version`, `url` and `license` must be present. `sha256`,
--- `sha3-256` and `kind` are optional. Unknown keys, such as `strip`, `keep` and the rest that [`bin/vendor`] reads,
--- are skipped. Returns nil and an error message if parsing fails.
function bom.parse(name: string, source: string): bom.Component?, string
  local component: bom.Component = { name = name, kind = "library", version = "",
    url = "", sha256 = "", sha3_256 = "", license = "", notices = {} }
  local seen: mut {string:boolean} = {}
  for line in String.lines(source) do
    local key, value = line:match("^([%w_%-]+)%s+(.-)%s*$")
    if key == nil then
      -- A bare key (`sha256`, no space after it) names no value, which is refused like `sha256 `.
      key, value = line:match("^([%w_%-]+)$"), ""
    end
    -- A key given twice counts the first time only.
    local repeated = key ~= nil and key ~= "notice" and seen[key] == true
    if key ~= nil and not repeated then
      seen[key] = true
    end
    if key ~= nil and value ~= nil and not repeated then
      if key == "notice" then
        local notice, trouble = notice_of(value)
        if notice == nil then
          return nil, name .. ": " .. trouble
        end
        component.notices[#component.notices + 1] = notice
      elseif key == "license" then
        component.license = value
      elseif key == "version" or key == "url" or key == "sha256" or key == "sha3-256" then
        -- The first word, as [`bin/vendor`] reads these.
        local word = value:match("^%S+")
        if word == nil then
          return nil, name .. ": " .. key .. " has no value"
        end
        if key == "version" then
          component.version = word
        elseif key == "url" then
          component.url = word
        elseif key == "sha256" then
          component.sha256 = word:lower()
        else
          component.sha3_256 = word:lower()
        end
      elseif key == "kind" then
        if kinds[value] ~= true then
          return nil, name .. ": kind " .. value .. " must be library, data or test"
        end
        component.kind = value
      end
    end
  end
  local missing = if component.version == "" then "version" elseif
    component.url == "" then "url" elseif component.license == "" then "license" else nil end
  if missing ~= nil then
    return nil, name .. ": its record names no " .. missing
  end
  return component, ""
end

--- Reads `notice` from under `directory` and returns its text, or nil and an error message if reading fails.
local function notice_text(directory: string, notice: bom.Notice): string?, string
  local path = directory .. "/" .. notice.file
  local data, trouble = Fs.read(path)
  if data == nil then
    return nil, tostring(trouble)
  end
  data = data:gsub("\r\n", "\n")
  local first, last = notice.first, notice.last
  if first == nil or last == nil then
    if data:sub(-1) ~= "\n" then
      return data .. "\n", ""
    end
    return data, ""
  end
  local kept: mut {string} = {}
  local number = 0
  local ended = if data:sub(-1) == "\n" then data else data .. "\n" end
  for line in ended:gmatch("([^\n]*)\n") do
    number = number + 1
    if number >= first and number <= last then
      kept[#kept + 1] = line
    end
  end
  if number < last then
    return nil, path .. ": has " .. plural.count(number, "line") .. ", not " .. tostring(last)
  end
  return table.concat(kept, "\n") .. "\n", ""
end

--- Files in the tree that descend whole from a vendored tree, keyed by the component name. The standard library
--- declarations that the checker types programs against ([`lang/stdlib.d.tl`]) were written from tl's declarations,
--- not tl's own source. These files are listed with the tree's patches as modified rather than patched. The binary
--- carries their text, along with [`lang/prelude.d.tl`], as rows of `decls` ([`lang.checker_declarations`]) for
--- projects the checker types.
local descendants: {string:{string}} = {
  tl = { "lang/stdlib.d.tl" },
}

--- Returns the tree's `descendants` for `name`, followed by the files under `patch/<name>/`, each with its sha256,
--- one per line. Returns nil and an error message on failure.
local function patches_of(root: string, name: string): string?, string
  local lines: mut {string} = {}
  for _, file in ipairs(descendants[name] or {}) do
    local path = root .. "/" .. file
    local there, there_trouble = Fs.status(path)
    if there == nil then
      return nil, tostring(there_trouble)
    end
    -- A tree shaped like cosmic's own need not have this file, but a file that exists and cannot be read fails
    -- instead of being skipped.
    if there.exists then
      local data, read_trouble = Fs.read(path)
      if data == nil then
        return nil, tostring(read_trouble)
      end
      lines[#lines + 1] = file .. " " .. Hash.hex_sha256(data)
    end
  end
  local directory = root .. "/patch/" .. name
  local exists_status, trouble = Fs.status(directory)
  if exists_status == nil then
    return nil, tostring(trouble)
  end
  local exists = exists_status.exists
  if not exists then
    return table.concat(lines, "\n"), ""
  end
  local names, list_trouble = Fs.list(directory)
  if names == nil then
    return nil, tostring(list_trouble)
  end
  for _, file in ipairs(names) do
    -- Only what [`internal/build/patch.tl`] applies: a patch record is a `.txt`.
    if String.ends_with(file, ".txt") and #file > 4 then
      local data, read_trouble = Fs.read(directory .. "/" .. file)
      if data == nil then
        return nil, tostring(read_trouble)
      end
      lines[#lines + 1] = "patch/" .. name .. "/" .. file .. " " .. Hash.hex_sha256(data)
    end
  end
  return table.concat(lines, "\n"), ""
end

--- Returns the entries of `directory`, or an empty list if `directory` does not exist (a tree shaped like cosmic's
--- own need not vendor anything). Returns nil and an error message on failure.
local function entries(directory: string): {string}?, string
  local exists_status, trouble = Fs.status(directory)
  if exists_status == nil then
    return nil, tostring(trouble)
  end
  local exists = exists_status.exists
  if not exists then
    return {}, ""
  end
  local names, why = Fs.list(directory)
  if names == nil then return nil, tostring(why) end
  return names, ""
end

--- Where one record sits: the component's `name`, the `path` of its
--- record, and the `directory` its notice files are named relative to.
local record Record
  name: string
  path: string
  directory: string
end

--- Returns all component records under `root`, sorted by name: every `vendor/*/PIN`, then every
--- `internal/build/bom/*.pin`. Returns nil and an error message on failure.
local function records(root: string): {Record}?, string
  local found: mut {Record} = {}
  local vendored, trouble = entries(root .. "/vendor")
  if vendored == nil then
    return nil, trouble
  end
  for _, name in ipairs(vendored) do
    local directory = root .. "/vendor/" .. name
    local pinned_status, pin_trouble = Fs.status(directory .. "/PIN")
    if pinned_status == nil then
      return nil, tostring(pin_trouble)
    end
    local pinned = pinned_status.exists
    if pinned then
      found[#found + 1] = { name = name, path = directory .. "/PIN", directory = directory }
    end
  end
  local linked, linked_trouble = entries(root .. "/internal/build/bom")
  if linked == nil then
    return nil, linked_trouble
  end
  for _, file in ipairs(linked) do
    local name = file:match("^(.+)%.pin$")
    if name ~= nil then
      found[#found + 1] = { name = name, path = root .. "/internal/build/bom/" .. file, directory = root .. "/internal/build/bom" }
    end
  end
  table.sort(found, function(a: Record, b: Record): boolean
    return a.name < b.name
  end)
  local previous: string? = nil
  for _, record in ipairs(found) do
    if record.name == previous then
      return nil, "two records name " .. record.name
    end
    previous = record.name
  end
  return found, ""
end

--- Writes the components and notices from the tree at `root` into the `components` and `notices` tables of `db` under
--- `qualifier` (such as `"main."`). Those tables must be empty. Returns false and an error message if a record does
--- not parse or a notice cannot be read, stopping without writing further rows.
function bom.fill(db: Sqlite.Handle, root: string, qualifier: string): boolean, string
  local found, trouble = records(root)
  if found == nil then
    return false, trouble
  end
  for _, entry in ipairs(found) do
    local name, path, directory = entry.name, entry.path, entry.directory
    local source, read_trouble = Fs.read(path)
    if source == nil then
      return false, tostring(read_trouble)
    end
    local component, parse_trouble = bom.parse(name, source)
    if component == nil then
      return false, path .. ": " .. parse_trouble
    end
    -- Test data is fetched like a vendored tree but no binary carries it.
    if component.kind ~= "test" then
      local patches, patch_trouble = patches_of(root, name)
      if patches == nil then
        return false, patch_trouble
      end
      local inserted, insert_trouble = db:run(
        "INSERT INTO " .. qualifier .. "components (name, kind, version, license, url, " ..
          "sha256, sha3_256, patches) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8)",
        { text(name), text(component.kind), text(component.version),
          text(component.license), text(component.url), text(component.sha256),
          text(component.sha3_256), text(patches) })
      if not inserted then
        return false, tostring(insert_trouble)
      end
      for ordinal, notice in ipairs(component.notices) do
        local body, notice_trouble = notice_text(directory, notice)
        if body == nil then
          return false, path .. ": " .. notice_trouble
        end
        local put, put_trouble = db:run(
          "INSERT INTO " .. qualifier .. "notices (component, ordinal, file, text) " ..
            "VALUES (?1, ?2, ?3, ?4)",
          { text(name), bind.integer(ordinal), text(notice.file), text(body) })
        if not put then
          return false, tostring(put_trouble)
        end
      end
    end
  end
  return true, ""
end

--- Returns every component in `db`, ordered by name. Returns nil and an error message if the query fails.
function bom.rows(db: Build): {bom.Row}?, string
  local rows, trouble = db:rows(
    "SELECT name, kind, version, license, url, sha256, sha3_256, patches " ..
      "FROM components ORDER BY name")
  if rows == nil then
    return nil, tostring(trouble)
  end
  local out: mut {bom.Row} = {}
  for _, row in ipairs(rows) do
    out[#out + 1] = { name = row:text(1), kind = row:text(2), version = row:text(3),
      license = row:text(4), url = row:text(5), sha256 = row:text(6), sha3_256 = row:text(7), patches = row:text(8) }
  end
  return out, ""
end

--- What a component's `patches` text lists: the `patched` records under `patch/`, and the files cosmic `modified` (a
--- descendant of the component), each line as written.
local record Patches
  patched: {string}
  modified: {string}
end

--- Reads `row`'s patches text into its two lists. Returns nil and an error message if a line names no path.
local function patches_in(row: bom.Row): Patches?, string
  local patched: mut {string} = {}
  local modified: mut {string} = {}
  for entry in String.lines(row.patches) do
    if entry:sub(1, 6) == "patch/" then
      patched[#patched + 1] = entry
    elseif entry:match("^%S") == nil then
      return nil, row.name .. ": a line of its patches names no path: " .. ("%q"):format(entry)
    else
      modified[#modified + 1] = entry
    end
  end
  return { patched = patched, modified = modified }, ""
end

--- Returns one JSON object per component in `rows`, for `cosmic bom --json`. Each object includes the component's
--- name, kind, version, license, url, fetched digests, patch paths (`patched`) and modified descendant file paths
--- (`modified`). Returns nil and an error message if a component's patches text is invalid.
function bom.objects(rows: {bom.Row}): {{string: Json.Value}}?, string
  local objects: mut {{string: Json.Value}} = {}
  for _, row in ipairs(rows) do
    local listed: Patches? = { patched = {}, modified = {} }
    local trouble = ""
    if row.patches ~= "" then listed, trouble = patches_in(row) end
    if listed == nil then return nil, trouble end
    local function paths_of(written: {string}): Json.Value
      local found: mut {Json.Value} = {}
      for _, entry in ipairs(written) do
        local path = assert(entry:match("^(%S+)"), "patches_in refused a line naming no path")
        found[#found + 1] = String.as_utf8(path)
      end
      return Json.array(found)
    end
    objects[#objects + 1] = { name = String.as_utf8(row.name), kind = String.as_utf8(row.kind),
      version = String.as_utf8(row.version), license = String.as_utf8(row.license), url = String.as_utf8(row.url),
      sha256 = String.as_utf8(row.sha256), sha3_256 = String.as_utf8(row.sha3_256),
      patched = paths_of(listed.patched), modified = paths_of(listed.modified) }
  end
  return objects, ""
end

--- Returns one summary line per component in `rows`: name, version, license, and whether cosmic patches it or carries
--- a modified descendant. For data that upstream releases on its own schedule (the CA roots, the time zones), the
--- line notes that `cosmic pack --refresh` updates it. Returns nil and an error message if a component's patches text
--- is invalid.
function bom.lines(rows: {bom.Row}): {string}?, string
  local lines: mut {string} = {}
  for _, row in ipairs(rows) do
    local line = row.name .. " " .. row.version .. "  " .. row.license
    if row.patches ~= "" then
      local listed, listed_trouble = patches_in(row)
      if listed == nil then
        return nil, listed_trouble
      end
      local patched = listed.patched
      local modified: mut {string} = {}
      for _, entry in ipairs(listed.modified) do
        modified[#modified + 1] = assert(entry:match("^(%S+)"), "patches_in refused a line naming no path")
      end
      if #patched > 0 then
        line = line .. "  (" .. plural.count(#patched, "patch", "patches") .. ")"
      end
      if #modified > 0 then
        line = line .. "  (modified: " .. table.concat(modified, ", ") .. ")"
      end
    elseif row.kind == "data" then
      line = line .. "  (data: `cosmic pack --refresh` updates it)"
    end
    lines[#lines + 1] = line
  end
  return lines, ""
end

--- Returns every notice in `db`, ordered by component, each under a heading naming its component and file. A
--- component that ships no notice (for example, public domain, or a license such as MPL-2.0 that instead requires
--- telling recipients where the source is) gets its heading and that source. Returns nil and an error message if the
--- query fails.
function bom.notices(db: Build): string?, string
  local rows, trouble = db:rows(
    "SELECT c.name, c.version, c.license, c.url, n.file IS NULL, " ..
      "coalesce(n.file, ''), coalesce(n.text, '') FROM components c " ..
      "LEFT JOIN notices n ON n.component = c.name ORDER BY c.name, n.ordinal")
  if rows == nil then
    return nil, tostring(trouble)
  end
  local parts: mut {string} = {}
  for _, row in ipairs(rows) do
    local head = "== " .. row:text(1) .. " " .. row:text(2) .. " (" .. row:text(3) .. ")"
    if row:integer(5) == 1 then
      parts[#parts + 1] = head .. "\n\nno notice; its source: " .. row:text(4) .. "\n"
    else
      parts[#parts + 1] = head .. ": " .. row:text(6) .. "\n\n" .. row:text(7)
    end
  end
  return table.concat(parts, "\n"), ""
end

--- Formats `rows` as a CycloneDX 1.6 document for `subject` at `version`. Each component's archive hash is attached
--- to its distribution reference because it is the hash of upstream's published archive, not of a patched or modified
--- component's code. Returns nil and an error message if formatting fails.
function bom.cyclonedx(rows: {bom.Row}, subject: string, version: string): string?, string
  local components: mut {Json.Value} = {}
  for _, row in ipairs(rows) do
    local reference: mut {string: Json.Value} = { type = "distribution", url = row.url }
    local hashes: mut {Json.Value} = {}
    if row.sha256 ~= "" then
      hashes[#hashes + 1] = { alg = "SHA-256", content = row.sha256 }
    end
    if row.sha3_256 ~= "" then
      hashes[#hashes + 1] = { alg = "SHA3-256", content = row.sha3_256 }
    end
    if #hashes > 0 then
      reference["hashes"] = Json.array(hashes)
    end
    local component: mut {string: Json.Value} = {
      type = row.kind,
      ["bom-ref"] = row.name,
      name = row.name,
      version = row.version,
      purl = "pkg:generic/" .. Url.escape(row.name) .. "@" .. Url.escape(row.version) ..
        "?download_url=" .. Url.escape(row.url),
      licenses = { { expression = row.license } },
      externalReferences = { reference },
    }
    if row.patches ~= "" then
      local listed, listed_trouble = patches_in(row)
      if listed == nil then
        return nil, listed_trouble
      end
      local patched, modified = listed.patched, listed.modified
      local notes: mut {string} = {}
      if #modified > 0 then
        notes[#notes + 1] = "modified by cosmic, a descendant of this component:\n" ..
          table.concat(modified, "\n")
      end
      if #patched > 0 then
        notes[#notes + 1] = "patched by cosmic:\n" .. table.concat(patched, "\n")
      end
      component["pedigree"] = { notes = table.concat(notes, "\n") }
    end
    components[#components + 1] = component
  end
  local written, why = Json.encode({
    bomFormat = "CycloneDX",
    specVersion = "1.6",
    version = 1,
    metadata = { component = { type = "application", ["bom-ref"] = subject,
      name = subject, version = version } },
    components = Json.array(components),
  }, { layout = "expanded" })
  if written == nil then return nil, tostring(why) end
  return written, ""
end

return bom
