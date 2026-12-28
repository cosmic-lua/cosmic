--- Every call of a module that the build completes from a record's declaration, resolved together:
--- [`Shape.record_of`] by [`internal.build.syntax_shape_specs`], and [`Schema.message_of`] and [`Schema.enum_of`] by
--- [`internal.build.syntax_protobuf_specs`], and [`Load.file_of`], which names any type, by [`internal.build.syntax_load_types`]. A compile and the language server ask here, so that a resolver added is one both
--- run.
local Driver = require("internal.build.driver")
local LoadTypes = require("internal.build.syntax_load_types")
local ProtobufSpecs = require("internal.build.syntax_protobuf_specs")
local RecordCalls = require("internal.build.syntax_record_calls")
local ShapeSpecs = require("internal.build.syntax_shape_specs")

local record RecordSplices
  --- Whether `source` may hold a call a resolver completes: a test of its text, before any of it is parsed.
  mentions: function(source: string): boolean

  --- What the resolvers splice into `source`, the text `module` of `build` was read from, the last in the source
  --- first. Where a call cannot be resolved, none, and the first refusal. None in a text that does not parse. With
  --- `recovered`, for a reader of a text being typed: the calls in what the parser recovers of it, less those that cannot
  --- be resolved, and no refusal.
  splices: function(build: Driver.Build, module: string, file: string, source: string, recovered?: boolean): RecordCalls.Found
end

function RecordSplices.mentions(source: string): boolean
  return source:find("record_of", 1, true) ~= nil or ProtobufSpecs.mentions(source) or LoadTypes.mentions(source)
end

function RecordSplices.splices(build: Driver.Build, module: string, file: string, source: string,
                               recovered?: boolean): RecordCalls.Found
  local shapes = ShapeSpecs.splices(build, module, file, source, recovered)
  if shapes.refusal ~= nil then return shapes end
  local messages = ProtobufSpecs.splices(build, module, file, source, recovered)
  if messages.refusal ~= nil then return messages end
  local loads = LoadTypes.splices(build, module, source, recovered)
  if loads.refusal ~= nil then return loads end
  local all: mut {RecordCalls.Splice} = {}
  for _, found in ipairs({ shapes, messages, loads }) do
    for _, splice in ipairs(found.splices) do
      all[#all + 1] = splice
    end
  end
  table.sort(all, function(a: RecordCalls.Splice, b: RecordCalls.Splice): boolean
    return a.at > b.at
  end)
  return { splices = all }
end

return RecordSplices
