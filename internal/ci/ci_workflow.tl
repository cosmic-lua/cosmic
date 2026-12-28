--- Record types for the parts of ci.yml (JSON5 with comments) that tests read. A test checks a field's type by
--- reading it instead of casting.
local Shape = require("cosmic.shape")

local record CiWorkflow
  --- One step of a job. Its `with` and a matrix entry may hold a value that is not a string, so each test reads them
  --- as needed.
  record Step
    id?: string
    run?: string
    ["if"]?: string
    env?: {string:string}
    with?: {string:any}
  end
  --- A matrix's `include`: a list of entries, or, for the platform
  --- job, the expression that chooses one for the kind of run.
  record Matrix
    include?: any
  end
  record Strategy
    matrix?: CiWorkflow.Matrix
  end
  record Job
    env?: {string:string}
    steps?: {CiWorkflow.Step}
    strategy?: CiWorkflow.Strategy
  end
  record Document
    jobs: {string:CiWorkflow.Job}
  end
end

local DOCUMENT <const> = Shape.record_of("CiWorkflow.Document")

--- Parses `text` and returns the workflow document. Raises if `text` does not match the workflow shape the tests
--- read.
function CiWorkflow.parse(text: string): CiWorkflow.Document
  local document, trouble = DOCUMENT:decode_into(text, { json5 = true, hash_comments = true })
  assert(document ~= nil, trouble)
  return document
end

return CiWorkflow
