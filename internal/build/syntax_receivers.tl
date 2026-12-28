--- Finds uses of a record's own fields through the type the checker gave the value they are read from. If `w` is a
--- [`Zip.Writer`], `w:add_file(...)` or `w.add_file` is a use of `Writer.add_file` in [`cosmic.zip`], regardless of
--- `w`'s name or how it was made. This module ports build.receivers's `references`, which asked the fork's reporter
--- for types. Instead, it reads the driver's type report ([`lang.driver`]) by node id.
---
--- A receiver resolves to a symbol if its record is nested under a module's own record ([`Zip.Writer`],
--- [`Stream.Reader`]), as `owner_of` in [`lang.syntax_report`] finds. It also resolves if the record is declared at
--- the top of its module's file or nested under a record there, as [`Report.home_of`] finds. That record may be the
--- module's own or another. So `Own.size` and `o.size` are uses, and so are `b.width` and `b.i.w` if `b` is a
--- `local record Box` in the file. The syntactic analyzer ([`internal.build.syntax_analyzer`]'s references) also
--- finds uses through a require alias, and a use that both find counts as one.
---
--- A record declared inside a function has no row in `docs` to be a use of. Neither does a global record in a
--- declaration file that returns nothing, such as `table` in lang/stdlib.d.tl.
---
--- An inherited field is a use of the interface that declares it, if a module declares that interface. A field the
--- record redeclares is a use of both: if `Writer is Collector` and both declare `write`, `w:write(...)` is a use of
--- [`Writer.write`] and of `Collector.write`. A method that a class defines itself is a use of the class alone.
local Ast = require("lang.ast")
local type Declarations = require("lang.declarations")
local Node = require("lang.syntax_node")
local Report = require("lang.syntax_report")
local Types = require("lang.types")

local record Receivers
  --- One use of a record's field: `member` is the field's canonical path within `module` (`"Writer.add_file"`), the same
  --- shape [`internal.build.syntax_analyzer`]'s uses give a module member.
  record Reference
    module: string
    member: string
    line: integer
    --- True if the fork cannot find this use: the receiver is a record or class declared at the top of its module's
    --- file and not the module's returned record ([`Report.home_of`]), or a class, or the method comes from such an
    --- interface. The fork has no classes and names no module for non-returned top-level records or interfaces.
    top?: boolean
  end

  --- Returns every `x.f` read and `x:f(...)` call in `subject` where the checker typed `x` as a record declared by a
  --- module, recorded as a use of that record's field. An assignment's own target is a definition, not a use. Results
  --- are unique and ordered by line, module, and member.
  references: function(subject: Report.Subject): {Reference}

  --- Returns the unique line numbers, in order, where a field is read or a method is called on a value the checker
  --- typed as `invalid` (a type that failed to lower, a value reached through a reported error, or a C binding). Uses
  --- on these lines are not seen, whatever record the value is.
  blind: function(subject: Report.Subject): {integer}

  --- Returns, in order, the entries from `wanted` (`<line> <name>`) where a field or method of that name is read on a
  --- value with a known type (not `invalid`), whether or not it is a record declared by a module. These are the
  --- places the type report speaks for.
  known: function(subject: Report.Subject, wanted: {string: boolean}): {string}
end

--- Returns true if `module` is a declaration file of globals that returns nothing (such as lang/stdlib.d.tl, which
--- declares `table` and `math`). No `require` names it, and `docs` has no rows for its records.
local function unnamed(program: Declarations.Program, module: string): boolean
  local known = program.modules[module]
  return known ~= nil and known.globals and Report.root_of(program, module) == nil
end

function Receivers.references(subject: Report.Subject): {Receivers.Reference}
  local out: mut {Receivers.Reference} = {}
  local seen: mut {string: boolean} = {}
  local targets: mut {integer: boolean} = {}
  local program = subject.program
  --- Records a use of field `name` on `object` at `line`, whether read or called as a method.
  local function use(object: Ast.Exp, name: string, line: integer)
    local decl = Report.decl_of(subject.types[Node.base(object).id])
    if decl == nil then
      return
    end
    -- An enum or an alias to an enum is a string, and `kind:sub()` is a string method. Only a record, class,
    -- interface, or userdata record has fields, and only a type that declares, lists, or holds the name as a value is
    -- read.
    local kind = decl.kind
    -- A record inferred for a table literal, or written in braces, is not declared anywhere in the program and has no
    -- member to use.
    if kind == "enum" or Types.inferred_record(decl) or Types.shape_record(decl) then
      return
    end
    local statics = program.statics[decl]
    if not Report.has_member(decl, name) and Report.declaring(decl, name) == nil and
        not (statics ~= nil and statics[name] ~= nil) then
      return
    end
    -- The owner is where the record is nested under its module's record. Otherwise, it is where the record is
    -- declared in its module: at the top of the file, under a record there, or as the record the module returns. A
    -- field read through the record itself is a use, like a read through a value of the record, regardless of what
    -- names the record. So `Own.size`, `local O = Own; O.size` and `require("own").size` are all uses. The syntactic
    -- half finds `alias.f` through a require alias as well. The two rows for one place are one, because `uses` is
    -- keyed by the place ([`internal.build.schema`]).
    --
    -- `top` means the fork finds nothing there. The fork names no module for the record of a value, or for the
    -- interface a method comes from, unless the module's own record nests it.
    local top = false
    local homed = false
    local owner = Report.owner_of(program, decl)
    if owner == nil then
      if unnamed(program, decl.module) then
        return
      end
      owner = Report.home_of(program, decl)
      homed = true
      top = owner ~= nil and owner.path ~= ""
    end
    if owner == nil then
      return
    end
    -- A class that defines the method itself is used under its own name, whatever interface also declares it.
    local from = Report.declaring(decl, name)
    if kind == "class" and Report.has_member(decl, name) then
      from = nil
    end
    -- The fork has no classes.
    if kind == "class" then
      top = true
    end
    local owners: mut {Report.Owner} = { owner }
    local tops: mut {boolean} = { top }
    if from ~= nil then
      local inherited = Report.owner_of(program, from)
      local beyond = top
      if inherited == nil and homed and not unnamed(program, from.module) then
        inherited = Report.home_of(program, from)
        beyond = top or (inherited ~= nil and inherited.path ~= "")
      end
      -- A member the record declares again is a use of both the record and the interface. A member the record only
      -- inherits is a use of the interface alone, because the record has no row for it in `docs`.
      if inherited ~= nil then
        if Report.has_member(decl, name) then
          owners[#owners + 1] = inherited
          tops[#tops + 1] = beyond
        else
          owners[1] = inherited
          tops[1] = beyond
        end
      end
    end
    for slot, each in ipairs(owners) do
      local member = name
      if each.path ~= "" then
        member = each.path .. "." .. name
      end
      local id = each.module .. "\n" .. member .. "\n" .. tostring(line)
      if seen[id] ~= true then
        seen[id] = true
        local beyond: boolean? = nil
        if tops[slot] == true then
          beyond = true
        end
        out[#out + 1] = { module = each.module, member = member, line = line, top = beyond }
      end
    end
  end
  Node.walk(subject.chunk, function(node: Ast.Node)
    if (node.kind == "Assign") then
      for _, target in ipairs(node.targets) do
        targets[Node.base(target).id] = true
      end
    elseif targets[Node.base(node).id] == true then
      return
    elseif (node.kind == "Field") then
      -- The name is the last token of `x.f`.
      use(node.object, node.name, Report.line(subject, Node.base(node).last))
    elseif (node.kind == "MethodCall") then
      -- The name follows the colon, which follows the object.
      use(node.object, node.name, Report.line(subject, Node.base(node.object).last + 2))
    end
  end)
  table.sort(out, function(p: Receivers.Reference, q: Receivers.Reference): boolean
    if p.line ~= q.line then
      return p.line < q.line
    end
    if p.module ~= q.module then
      return p.module < q.module
    end
    return p.member < q.member
  end)
  return out
end

function Receivers.blind(subject: Report.Subject): {integer}
  local lines: mut {integer: boolean} = {}
  Node.walk(subject.chunk, function(node: Ast.Node)
    if (node.kind == "Field") then
      local t = subject.types[Node.base(node.object).id]
      if t ~= nil and t.tag == "invalid" then
        lines[Report.line(subject, Node.base(node).last)] = true
      end
    elseif (node.kind == "MethodCall") then
      local t = subject.types[Node.base(node.object).id]
      if t ~= nil and t.tag == "invalid" then
        lines[Report.line(subject, Node.base(node.object).last + 2)] = true
      end
    end
  end)
  local out: mut {integer} = {}
  for line in pairs(lines) do
    out[#out + 1] = line
  end
  table.sort(out)
  return out
end

function Receivers.known(subject: Report.Subject, wanted: {string: boolean}): {string}
  local found: mut {string: boolean} = {}
  local function note(object: Ast.Exp, name: string, line: integer)
    local at = tostring(line) .. " " .. name
    local t = subject.types[Node.base(object).id]
    if wanted[at] == true and t ~= nil and t.tag ~= "invalid" then
      found[at] = true
    end
  end
  Node.walk(subject.chunk, function(node: Ast.Node)
    if (node.kind == "Field") then
      note(node.object, node.name, Report.line(subject, Node.base(node).last))
    elseif (node.kind == "MethodCall") then
      note(node.object, node.name, Report.line(subject, Node.base(node.object).last + 2))
    end
  end)
  local out: mut {string} = {}
  for at in pairs(found) do
    out[#out + 1] = at
  end
  table.sort(out)
  return out
end

return Receivers
