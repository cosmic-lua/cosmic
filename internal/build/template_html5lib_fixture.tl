--- What the html5lib tests of [`cosmic.template`] read off a template and its attributes. Test support.

local record template_html5lib_fixture
end

--- What a slot is, from the Teal the template compiles to.
function template_html5lib_fixture.kind_of(out: string): string
  for _, kind in ipairs({ "text", "rtext", "ftext", "attr", "url", "part" }) do
    if out:find(" = _" .. kind .. "(v)", 1, true) then
      return kind
    end
  end
  error("no slot in " .. out)
end

--- Whether a slot may never be in the value of the attribute `attr`: a handler, or one that holds code or a list of
--- URLs.
function template_html5lib_fixture.is_code(attr: string): boolean
  return attr:sub(1, 2) == "on" or attr == "style" or attr == "srcdoc" or attr == "srcset" or
    attr == "imagesrcset" or attr == "ping"
end

return template_html5lib_fixture
