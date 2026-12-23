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
end

function RecordSplices.mentions(source: string): boolean
  return source:find("record_of", 1, true) ~= nil or ProtobufSpecs.mentions(source)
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
