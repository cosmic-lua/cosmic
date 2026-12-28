--- Test helpers for the html5lib tests of [`cosmic.template`] to inspect a template and its attributes.

local record template_html5lib_fixture
end

--- Returns the slot kind from the compiled Teal output `out`. Raises if `out` contains no slot.
function template_html5lib_fixture.kind_of(out: string): string
  for _, kind in ipairs({ "text", "rtext", "ftext", "attr", "url", "part" }) do
    if out:find(" = _" .. kind .. "(v)", 1, true) then
      return kind
    end
  end
  error("no slot in " .. out)
end

--- Returns true if attribute `attr` may never contain a slot: a handler, or an attribute that holds code or a list of
--- URLs.
function template_html5lib_fixture.is_code(attr: string): boolean
  return attr:sub(1, 2) == "on" or attr == "style" or attr == "srcdoc" or attr == "srcset" or
    attr == "imagesrcset" or attr == "ping"
end

return template_html5lib_fixture
