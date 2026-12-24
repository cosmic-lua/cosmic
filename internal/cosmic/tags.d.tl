-- The tokens of HTML (https://html.spec.whatwg.org/multipage/parsing.html, 13.2.5), as the core provides them.
--- @kind binding

local record tags
  -- How the text is read, which the tree that the tokens go to decides: "data"; "foreign" in `<svg>` and `<math>`, where
  -- a CDATA section is read as text; "rcdata" in `<title>` and `<textarea>`; "rawtext" in `<style>` and the like;
  -- "script"; "plaintext"; and "cdata", inside a CDATA section, where only a test starts.
  enum Mode "data" "foreign" "rcdata" "rawtext" "script" "plaintext" "cdata" end

  enum Kind "text" "start" "end" "comment" "doctype" "instruction" end

  -- The token of `text` at `at` (from 1), read as `mode` says: its kind, where the text goes on after it, and what it
  -- holds, its character references read where HTML has them. In "rcdata", "rawtext" and "script" only the end tag of the
  -- element `tag`, a name in lower case, is a tag. nil alone at the end of the text, or where it ends inside a tag or an
  -- instruction, which is no token then. No text is refused. A NUL is U+FFFD, but it stays in the text of "data",
  -- "foreign" and "cdata", and in the data of an instruction.
  --
  -- - "text": the text, which is empty for `</>` and `<![CDATA[]]>`: those are no token to a tree.
  -- - "comment": the text.
  -- - "start": the name in lower case; whether the tag closes itself; the attributes by name in lower case, the first of
  --   each name.
  -- - "end": the name in lower case.
  -- - "doctype": the name in lower case; whether its form asks for quirks; nil; the public and the system identifier. Each
  --   of the three texts is nil where there is none.
  -- - "instruction": the target; nil; nil; the data.
  next: function(text: string, at: integer, mode: Mode, tag: string):
    (Kind, integer, string?, boolean?, mut {string: string}?, string?, string?) | (nil)
end

return tags
