--- [`cosmic.markdown`] against the 652 examples of the CommonMark specification.
local Fs = require("cosmic.fs")
local Html = require("cosmic.html")
local Markdown = require("cosmic.markdown")
local Test = require("cosmic.test")

Test.policy{ grants = { { path = "vendor/commonmark-tests/spec.txt", letters = "r" } } }

--- The examples that cosmic shows in another way on purpose, by the reason. An example that comes to agree leaves the list.
local DIFFERS <const>: {string: {integer}} = {
  ["raw HTML is text"] = {
    21, 148, 149, 150, 151, 152, 153, 154, 155, 156, 157, 158, 159, 160, 161, 162, 163, 164, 165, 166, 167, 168, 169, 170,
    171, 172, 173, 174, 175, 176, 177, 178, 179, 180, 181, 182, 183, 184, 185, 186, 187, 188, 189, 190, 191, 308, 309, 344,
    475, 476, 477, 491, 494, 524, 613, 614, 615, 616, 617, 623, 625, 626, 627, 628, 629, 630, 631, 642, 643,
  },
  ["an entity is text"] = { 25, 26, 27, 31, 32, 33, 34, 37, 38, 39, 40, 41, 503, 506 },
  ["there are no link reference definitions"] = {
    23, 192, 193, 194, 195, 196, 198, 200, 201, 202, 203, 204, 205, 206, 207, 208, 210, 214, 215, 216, 217, 218, 317, 527,
    528, 529, 530, 531, 532, 533, 534, 535, 536, 537, 538, 539, 540, 541, 542, 543, 544, 545, 549, 550, 553, 554, 555, 556,
    557, 558, 559, 560, 561, 562, 563, 564, 565, 566, 567, 568, 569, 570, 571, 573, 576, 577, 582, 583, 584, 585, 586, 587,
    588, 589, 591, 592, 593,
  },
  ["a line of a quote or an item needs its `>` or its indent"] = {
    93, 232, 233, 238, 247, 250, 251, 290, 291, 292, 293, 312,
  },
  ["a URL is written as it stands, and a browser encodes it"] = { 346, 489, 504, 507, 526 },
  ["a backslash in a URL stands, and is not written as %5C"] = { 20, 502, 603 },
  ["a URL's scheme is http, https or mailto"] = { 500, 596, 598, 599, 601 },
  ["an e-mail address in angle brackets is text"] = { 604, 605 },
  ["a link with no text shows its URL"] = { 484, 581 },
  ["an image in a link is its text, and the outer of two links is the link"] = { 517, 518, 519, 520, 575 },
  ["next to emphasis, only an ASCII character is a space or punctuation"] = { 353, 354 },
  ["a code block's language is made of letters, digits and _+#.-"] = { 144 },
}

--- `html` without what HTML gives no meaning: how an empty element ends, and a line break beside a block's tag. An image
--- becomes the link that cosmic writes for it.
local function plain(html: string): string
  local out = html:gsub(' rel="noopener noreferrer"', ""):gsub("&#39;", "'"):gsub("&#96;", "`"):gsub("<([bh]r) />", "<%1>")
  out = out:gsub('<img src="([^"]*)" alt="([^"]*)"(.-) />', '<a href="%1"%3>%2</a>')
  for _, tag in ipairs({ "li", "p", "ul", "ol", "blockquote", "h%d", "pre", "hr" }) do
    out = out:gsub("\n(</?" .. tag .. "[ >])", "%1"):gsub("(</" .. tag .. ">)\n", "%1")
  end
  return (out:gsub("(<[lubo][^r>]*>)\n", "%1"):gsub("<hr>\n", "<hr>"):gsub("\n$", ""))
end

local function test_the_examples_of_the_specification()
  local reasons: mut {integer: string} = {}
  for reason, numbers in pairs(DIFFERS) do
    for _, number in ipairs(numbers) do
      reasons[number] = reason
    end
  end
  local fence = ("`"):rep(32)
  local text = assert(Fs.read("vendor/commonmark-tests/spec.txt")):gsub("→", "\t")
  local count = 0
  local wrong: mut {string} = {}
  for example in text:gmatch("\n" .. fence .. " example\n(.-\n)" .. fence .. "\n") do
    count = count + 1
    local source, want = ("\n" .. example):match("^\n(.-)%f[^\n]%.\n(.*)$")
    local got = Html.raw(Markdown.html(assert(source)))
    local same = plain(got) == plain(assert(want))
    local reason = reasons[count]
    if same and reason ~= nil then
      wrong[#wrong + 1] = ("example %d agrees now, and is listed: %s"):format(count, reason)
    elseif not same and reason == nil then
      wrong[#wrong + 1] = ("example %d: %q\nwant %s\ngot %s"):format(count, source, want, got)
    end
  end
  assert(#wrong == 0, table.concat(wrong, "\n"))
  assert(count == 652, "the specification holds " .. tostring(count) .. " examples")
end
