--- What a page shows of each element, for the two that write a page's words: [`cosmic.html.tree`]'s text and
--- [`cosmic.html.markdown`].
--- @computes

local record Shown
  --- The elements that show nothing of what they hold.
  HIDDEN: {string: boolean}
  --- The elements that begin and end a line; a `<p>` is one too, with an empty line around it.
  BLOCKS: {string: boolean}
  --- The elements that keep their spaces.
  KEEPS_SPACES: {string: boolean}
end

--- The words of `text` as a set.
function Shown.set(text: string): {string: boolean}
  local out: mut {string: boolean} = {}
  for word in text:gmatch("%S+") do
    out[word] = true
  end
  return out
end

Shown.HIDDEN = Shown.set(
  "head title script style template iframe noembed noframes datalist video audio desc annotation annotation-xml")
Shown.BLOCKS = Shown.set(
  "address article aside blockquote caption center dd details dialog dir div dl dt fieldset figcaption figure footer " ..
    "form h1 h2 h3 h4 h5 h6 header hgroup hr legend li listing main menu nav ol optgroup option plaintext pre search " ..
    "section summary table tbody tfoot thead tr ul xmp")
Shown.KEEPS_SPACES = Shown.set("listing plaintext pre textarea xmp")

return Shown
