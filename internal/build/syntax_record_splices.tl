--- Every call of a module that the build completes from a record's declaration, resolved together:
--- [`Shape.record_of`] by [`internal.build.syntax_shape_specs`], and [`Schema.message_of`] and [`Schema.enum_of`] by
--- [`internal.build.syntax_protobuf_specs`]. A compile and the language server ask here, so that a resolver added is one both
--- run.
local Driver = require("internal.build.driver")
local ProtobufSpecs = require("internal.build.syntax_protobuf_specs")
local RecordCalls = require("internal.build.syntax_record_calls")
local ShapeSpecs = require("internal.build.syntax_shape_specs")

local record RecordSplices
  --- Whether `source` may hold a call a resolver completes: a test of its text, before any of it is parsed.
  mentions: function(source: string): boolean

  --- What the resolvers splice into `source`, the text `module` of `build` was read from, the last in the source
  --- first. Where a call cannot be resolved, none, and the first refusal and its line. None in a text that does not parse,
  --- but with `recovered`, for the calls in what the parser recovers of it.
  splices: function(build: Driver.Build, module: string, file: string, source: string, recovered?: boolean): ShapeSpecs.Found

  --- Whether [`RecordSplices.splices`] lowers `read`, a module parsed: one that requires cosmic.shape or the
  --- protobuf schema module at its top level, or that did not parse. A module that only names the calls has nothing to
  --- splice, and the resolvers return before lowering it and all it requires. A caller that lowers what it requires
  --- first reads this, so a module with nothing to splice costs no lowering.
  lowers: function(read: Driver.Outcome): boolean
end

function RecordSplices.mentions(source: string): boolean
  return source:find("record_of", 1, true) ~= nil or ProtobufSpecs.mentions(source)
end

function RecordSplices.lowers(read: Driver.Outcome): boolean
  if read.broken then return true end
  local required = RecordCalls.required(read.chunk)
  return required["cosmic.shape"] ~= nil or required["cosmic.protobuf.schema"] ~= nil
end

function RecordSplices.splices(build: Driver.Build, module: string, file: string, source: string,
                               recovered?: boolean): ShapeSpecs.Found
  local shapes = ShapeSpecs.splices(build, module, file, source, recovered)
  if shapes.refusal ~= "" then return shapes end
  local messages = ProtobufSpecs.splices(build, module, file, source, recovered)
  if messages.refusal ~= "" then
    return { splices = {}, refusal = messages.refusal, line = messages.line }
  end
  if #messages.splices == 0 then return shapes end
  local all: mut {RecordCalls.Splice} = {}
  for _, splice in ipairs(shapes.splices) do
    all[#all + 1] = splice
  end
  for _, splice in ipairs(messages.splices) do
    all[#all + 1] = splice
  end
  table.sort(all, function(a: RecordCalls.Splice, b: RecordCalls.Splice): boolean
    return a.at > b.at
  end)
  return { splices = all, refusal = "", line = 0 }
end

return RecordSplices
