-- Git's deltas (gitformat-pack, "Deltified representation"), as the core applies them for [`cosmic.git`].
--- @kind binding

local record delta
  -- `base` with the delta `text` applied; or nil and why: git refuses the delta, or its result has more than `most`
  -- bytes.
  apply: function(base: string, text: string, most: integer): string?, string
end

return delta
