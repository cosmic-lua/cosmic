--- Which modules only compute: those that say `--- @computes`, and the raw bindings listed here. It is apart from
--- [`internal.build.computes`], which refuses what does more, so that the key of a compile ([`internal.build.plans`]) stands
--- on this and not on the words of a refusal.
local AnalysisSchema = require("internal.build.analysis_schema")

local record ComputesList
  --- The raw bindings of C that only compute, each read for it by who added it: none of its functions opens, reads or
  --- writes a file or a descriptor, starts a process, builds code, or gives its caller the time or the environment. A
  --- binding is added when a module that only computes needs it. [`internal.cosmic.hash`] is not one: `feed_fd` reads a
  --- descriptor. What the C below them does ask of the system is no caller's to choose: expat ([`internal.cosmic.xml`])
  --- salts its hash tables with random bytes of the kernel, or the time and the pid where there are none, and bzip2
  --- ([`internal.cosmic.compress`]) ends the process with a line on stderr where it finds a fault of its own.
  mut raw: {string: boolean}

  --- Whether the module `name` only computes, by what it says: `source` is its text, nil for a module that has none
  --- here (a binding, whose declaration says nothing of it, or one nothing holds).
  says: function(name: string, source: string?): boolean
end

local raw <const>: {string: boolean} = {
  ["internal.cosmic.bigint"] = true,
  ["internal.cosmic.chunks"] = true,
  ["internal.cosmic.compress"] = true,
  ["internal.cosmic.csv"] = true,
  ["internal.cosmic.errnos"] = true,
  ["internal.cosmic.hpack"] = true,
  ["internal.cosmic.html"] = true,
  ["internal.cosmic.json"] = true,
  ["internal.cosmic.protobuf"] = true,
  ["internal.cosmic.regex"] = true,
  ["internal.cosmic.text"] = true,
  ["internal.cosmic.xml"] = true,
}

ComputesList.raw = raw

function ComputesList.says(name: string, source: string?): boolean
  return raw[name] == true or (source ~= nil and AnalysisSchema.declares_computes(source))
end

return ComputesList
