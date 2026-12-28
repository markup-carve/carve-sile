--- Assertions on what carve/renderer.lua puts into the SILE AST.
--
-- Run it through test/renderer.sh, which executes this file inside SILE, so
-- SU.ast and pl.class are the real ones rather than a stand-in that could
-- agree with a broken renderer.
--
-- Every fixture is parsed by the carve CLI (`carve ast`, Carve 0.2), so the
-- tree under assertion is the engine's own output rather than a hand-written record that could drift from
-- it.

local repo = os.getenv("CARVE_SILE_REPO") or "."
package.path = repo .. "/?.lua;" .. package.path

local bridge = require("carve.bridge")
local Renderer = require("carve.renderer")

-- Same decoder choice as inputters/carve.lua, so an installation with only one
-- of the two rocks runs the assertions rather than dying on the require.
local hasJson, decoder = pcall(require, "json.decode")
if not hasJson then hasJson, decoder = pcall(require, "lunajson") end
if not hasJson then error("the renderer assertions require luajson or lunajson") end

local NBSP_SENTINEL = "\238\128\128" -- U+E000
local NBSP = "\194\160" -- U+00A0

local failed = {}
local run = 0

local function check (name, ok, detail)
  run = run + 1
  if ok then
    print("ok   - " .. name)
  else
    failed[#failed + 1] = name
    print("FAIL - " .. name)
    if detail then print("       " .. tostring(detail)) end
  end
end

local function render (source)
  local json, err = bridge.convert(source, {})
  if not json then error("carve CLI: " .. tostring(err)) end
  return Renderer({}):render(decoder.decode(json))
end

--- Every table in a rendered tree, depth first, the root included.
local function tables (node, acc)
  acc = acc or {}
  if type(node) == "table" then
    acc[#acc + 1] = node
    for i = 1, #node do tables(node[i], acc) end
  end
  return acc
end

--- Every string in a rendered tree, concatenated in document order.
local function flatten (node)
  local out = {}
  local function walk (n)
    if type(n) == "string" then
      out[#out + 1] = n
    elseif type(n) == "table" then
      for i = 1, #n do walk(n[i]) end
    end
  end
  walk(node)
  return table.concat(out)
end

local function firstCommand (tree, command)
  for _, node in ipairs(tables(tree)) do
    if node.command == command then return node end
  end
  return nil
end

--- Show a string with its non-ASCII bytes spelled out, so a U+E000 in a
-- failure report is not an invisible box in the terminal too.
local function visible (s)
  return (s:gsub("[^\032-\126]", function (c) return string.format("<%02X>", string.byte(c)) end))
end

-- A document that reaches every handler the assertions below care about, so
-- the tree-wide invariants are measured over more than one construct.
local BROAD = table.concat({
  "# A heading",
  "",
  "Escaped\\ space here, a code span `x" .. NBSP_SENTINEL .. "y`, and !`lit"
    .. NBSP_SENTINEL .. "eral`.",
  "",
  "```",
  "code block a" .. NBSP_SENTINEL .. "b",
  "```",
  "",
  ":term[widget] inline ext.",
  "",
  -- A line block is the sentinel's other source: the parser rewrites the
  -- indentation it preserves to a run of U+E000, which the engine's HTML
  -- target emits as a run of `&nbsp;`.
  "::: |",
  "line one",
  "    indented line",
  ":::",
  "",
  "{#pid .note}",
  "Attributed paragraph text.",
  "",
  "- One item",
  "- Another item",
  "",
  "{#bfig}",
  "::: figure",
  "![p](p.png)",
  "^ (a) Panel",
  ":::",
  "^ Figure #: Broad group",
  "",
}, "\n")

local broad = render(BROAD)

-- 1. inline_extension carries its content as an ARRAY OF NODES. Handing that
-- array to createCommand as content puts unconverted AST records into the SILE
-- tree, where SILE.process drops them: the word disappears from the PDF.
do
  local tree = render(":term[widget] inline ext.\n")
  local span = firstCommand(tree, "markdown:internal:span")
  check("inline extension renders a span", span ~= nil)
  if span then
    check(
      "inline extension content is rendered, not passed through as AST records",
      flatten(span) == "widget",
      "got " .. string.format("%q", visible(flatten(span)))
    )
  end
end

-- 2. A substitution is a deletion followed by an insertion in 0.2 (T-043, and
-- U-069 respells the 0.1 arrow form). Both halves pass through the renderer so
-- nested markup survives in the SILE tree.
do
  local tree = render("{-/old/-}{+/new/+}\n")
  local deleted, inserted
  for _, node in ipairs(tables(tree)) do
    if node.command == "markdown:internal:span" and node.options then
      if node.options.class == "deleted" then deleted = node end
      if node.options.class == "inserted" then inserted = node end
    end
  end
  check("a substitution renders its old and new text", flatten(tree) == "oldnew", flatten(tree))
  check(
    "a substitution keeps the old half first and marked deleted",
    deleted and flatten(deleted) == "old"
  )
  check(
    "a substitution keeps the new half second and marked inserted",
    inserted and flatten(inserted) == "new"
  )
  local emphasized = 0
  for _, node in ipairs(tables(tree)) do
    if node.command == "em" then emphasized = emphasized + 1 end
  end
  check("both substitution halves retain inline markup", emphasized == 2, "got " .. emphasized .. " emphasized halves")
end

-- 3. The same defect, stated as an invariant: nothing in a rendered tree may
-- still be an exchange-AST record. Those carry `type`; SILE commands carry
-- `command`.
do
  local leaked = {}
  for _, node in ipairs(tables(broad)) do
    if node.type ~= nil and node.command == nil then
      leaked[#leaked + 1] = tostring(node.type)
    end
  end
  check(
    "no unconverted exchange-AST record reaches the SILE tree",
    #leaked == 0,
    "leaked: " .. table.concat(leaked, ", ")
  )
end

-- 4. An escaped space must reach the typesetter as a no-break space. Up to
-- carve 0.1.7 the parser carried it as U+E000 inside the text run, and left
-- alone that is an unmapped private-use codepoint SILE draws as the font's
-- .notdef box. From 0.1.8 it is its own node, so the space leaves the text run
-- and becomes resilient's nbsp command. Either spelling satisfies the rule and
-- the installed CLI picks which one, so both are accepted here; block 5 is what
-- holds the older path to resolving the sentinel.
do
  local tree = render("Escaped\\ space here.\n")
  local got = flatten(tree)
  local resolvedInText = got == "Escaped" .. NBSP .. "space here."
  local ownNode = got == "Escapedspace here." and firstCommand(tree, "markdown:internal:nbsp") ~= nil
  check(
    "an escaped space becomes a real non-breaking space",
    resolvedInText or ownNode,
    "got " .. string.format("%q", visible(got))
  )
end

-- 5. The same defect as an invariant, over text, a code span, a code block and
-- a literal inline - every place the engine's own HTML target resolves the
-- sentinel.
do
  local carriers = {}
  for _, node in ipairs(tables(broad)) do
    for i = 1, #node do
      if type(node[i]) == "string" and node[i]:find(NBSP_SENTINEL, 1, true) then
        carriers[#carriers + 1] = string.format("%q", visible(node[i]))
      end
    end
  end
  check(
    "no U+E000 sentinel reaches the SILE tree",
    #carriers == 0,
    "carried by: " .. table.concat(carriers, ", ")
  )
end

-- 6. An id on a block has to land on a command that reads options.
-- `markdown:internal:paragraph` is declared `function (_, content)` in
-- resilient.sile: it ignores options outright, so an id routed there is
-- dropped and the `\label` that a `[text](#id)` link resolves against is never
-- emitted. `markdown:internal:div` does emit it, and cascades the paragraph
-- itself, which is also what resilient's own djot inputter does with an
-- attributed paragraph.
do
  local tree = render("{#pid .note}\nAttributed paragraph text.\n")
  check(
    "an attributed paragraph keeps its id on a command that consumes options",
    tree.command == "markdown:internal:div" and tree.options and tree.options.id == "pid",
    "got command " .. tostring(tree.command)
  )

  local dropped = {}
  for _, node in ipairs(tables(broad)) do
    if node.command == "markdown:internal:paragraph" and node.options then
      for key in pairs(node.options) do dropped[#dropped + 1] = key end
    end
  end
  check(
    "no options are handed to markdown:internal:paragraph, which discards them",
    #dropped == 0,
    "would be dropped: " .. table.concat(dropped, ", ")
  )
end

-- 7. Control. Nothing above touches heading rendering; if this one ever passes
-- while the file is broken on purpose, the suite is not running.
do
  local tree = render("# A heading\n")
  check(
    "a heading renders as a header command at its own level",
    tree.command == "markdown:internal:header" and tree.options.level == 1,
    "got command " .. tostring(tree.command) .. " level " .. tostring(tree.options and tree.options.level)
  )
end

--- Does a command node carry `name` in its space-joined class option?
local function hasClass (node, name)
  local class = node.options and node.options.class
  if type(class) ~= "string" then return false end
  for word in class:gmatch("%S+") do
    if word == name then return true end
  end
  return false
end

local GROUP = table.concat({
  "{#fig-x .columns-2}",
  "::: figure",
  "{#fig-x-a}",
  "![one](a.png)",
  "^ (a) One",
  "",
  -- C2-B-166: a Markdown separator row is a body row in 0.2; the head is `|=`.
  "|= Kind |= N |",
  "| a | 1 |",
  "^ (b) A table panel",
  "",
  "Stray text between the panels.",
  ":::",
  "^ Figure #: Group caption",
  "",
}, "\n")

-- 8. A composite figure (PART 9 section 4c) is ONE numbering unit. Resilient
-- numbers every captioned figure and table it typesets, so unmarked panels
-- would take a number and a list entry each: a two-panel group would consume
-- three figure-sequence draws and file three list entries. The panels must
-- carry `unnumbered` and `notoc` - the classes Resilient's captioned commands
-- read - while the group itself carries neither.
do
  local tree = render(GROUP)
  check(
    "a figure group renders as one captioned figure carrying its attributes",
    tree.command == "markdown:internal:captioned-figure"
      and tree.options and tree.options.id == "fig-x" and hasClass(tree, "columns-2"),
    "got command " .. tostring(tree.command) .. " id " .. tostring(tree.options and tree.options.id)
  )
  check(
    "the group is the numbered element and the list entry",
    not hasClass(tree, "unnumbered") and not hasClass(tree, "notoc"),
    "group class: " .. tostring(tree.options and tree.options.class)
  )

  local figurePanel, tablePanel, stray, groupCaption
  for i = 1, #tree do
    local child = tree[i]
    if child.command == "markdown:internal:captioned-figure" then figurePanel = child end
    if child.command == "markdown:internal:captioned-table" then tablePanel = child end
    if child.command == "markdown:internal:paragraph" then stray = child end
    if child.command == "caption" then groupCaption = child end
  end
  check(
    "a figure panel keeps its caption but takes neither number nor list entry",
    figurePanel ~= nil and hasClass(figurePanel, "unnumbered") and hasClass(figurePanel, "notoc")
      and flatten(firstCommand(figurePanel, "caption")) == "(a) One",
    figurePanel and ("class " .. tostring(figurePanel.options.class) .. ", caption "
      .. string.format("%q", flatten(firstCommand(figurePanel, "caption")))) or "no figure panel"
  )
  check(
    "a table panel is marked the same way through the captioned-table path",
    tablePanel ~= nil and hasClass(tablePanel, "unnumbered") and hasClass(tablePanel, "notoc"),
    tablePanel and ("class " .. tostring(tablePanel.options.class)) or "no table panel"
  )
  check(
    "stray group content is preserved in place, not suppressed by the hint",
    stray ~= nil and flatten(stray) == "Stray text between the panels.",
    stray and string.format("%q", flatten(stray)) or "no stray paragraph"
  )
  check(
    "the group caption sits last, with the engine's number resolved",
    groupCaption ~= nil and tree[#tree] == groupCaption
      and flatten(groupCaption) == "Figure 1: Group caption",
    groupCaption and string.format("%q", flatten(groupCaption)) or "no group caption"
  )
end

-- 9. Absent means uncaptioned: a group without the `^ ` line after the closing
-- fence must not grow an empty caption command, because Resilient's
-- captioned-figure would number it and file a blank list entry.
do
  local tree = render(table.concat({
    "::: figure",
    "![one](a.png)",
    "^ (a) One",
    "",
    "![two](b.png)",
    "^ (b) Two",
    ":::",
    "",
  }, "\n"))
  local direct = false
  for i = 1, #tree do
    if tree[i].command == "caption" then direct = true end
  end
  check("an uncaptioned group emits no group caption command", not direct)
end

-- 10. Only DIRECT children are panels, which is the engine's rule too: a
-- captioned figure nested inside stray group content keeps its own number.
-- Marking every captioned DESCENDANT instead would leave test 7 green, so
-- this is the check that pins the depth.
do
  local tree = render(table.concat({
    "::: figure",
    "![one](a.png)",
    "^ (a) One",
    "",
    "::: note",
    "![deep](d.png)",
    "^ Figure #: Not a panel",
    ":::",
    ":::",
    "^ Figure #: Group caption",
    "",
  }, "\n"))
  local nested
  for _, node in ipairs(tables(tree)) do
    if node.command == "markdown:internal:captioned-figure"
      and flatten(firstCommand(node, "caption")):find("Not a panel", 1, true) then
      nested = node
    end
  end
  check(
    "a captioned figure nested below a direct child keeps its own number",
    nested ~= nil and not hasClass(nested, "unnumbered") and not hasClass(nested, "notoc"),
    nested and ("class " .. tostring(nested.options.class)) or "nested figure not found"
  )
end

-- 11. Control. The panel marking must come from the group, not from the figure
-- or table handlers: a captioned figure outside any group keeps its number,
-- and if this ever fails the classes were fixed at the wrong layer.
do
  local tree = render("![one](a.png)\n^ Figure #: Alone\n")
  check(
    "a standalone captioned figure is still a numbered element",
    tree.command == "markdown:internal:captioned-figure"
      and not hasClass(tree, "unnumbered") and not hasClass(tree, "notoc"),
    "got command " .. tostring(tree.command) .. " class " .. tostring(tree.options and tree.options.class)
  )
end

-- 12. A code block's `value` is the payload's literal text, the final line
-- break included, and a raw block's `value` keeps its last break implied. Either way the renderer hands the value over
-- byte for byte. A strip here costs the payload's last blank line: the host
-- renders one line per payload line, so "a\n\n" is a line and a blank one while
-- "a\n" is the line alone, and the four payloads below are four documents.
--
-- These nodes are built rather than parsed because the installed CLI decides
-- which encoding a parse produces, so a fixture alone would say nothing under a
-- pin from before the clause. The clause admits a built node: content may be
-- "a" with no final break, distinct from "a\n".
do
  local function payloadOf (node)
    local rendered = Renderer({}):node(node)
    return rendered and rendered[1]
  end

  for _, payload in ipairs({ "", "\n", "a", "a\n", "a\n\n" }) do
    local shown = "\"" .. visible(payload) .. "\""
    for _, node in ipairs({
      { type = "code_block", value = payload },
      { type = "raw_block", format = "html", value = payload },
    }) do
      local got = payloadOf(node)
      check(
        "a " .. node.type .. " payload reaches SILE unchanged: " .. shown,
        got == payload,
        "got \"" .. visible(tostring(got)) .. "\""
      )
    end
  end

  -- And the installed engine's own payload, in whichever encoding it produces.
  local fence = "```text\nx = 1\n\n```\n"
  local json, err = bridge.convert(fence, {})
  if not json then error("carve CLI: " .. tostring(err)) end
  local parsed
  local function findCodeBlock (node)
    if type(node) ~= "table" then return end
    if node.type == "code_block" then parsed = parsed or node end
    for _, child in ipairs(node.children or {}) do findCodeBlock(child) end
  end
  findCodeBlock(decoder.decode(json))
  check("the payload fixture parses to a code block", parsed ~= nil)
  if parsed then
    local rendered = firstCommand(render(fence), "markdown:internal:codeblock")
    check(
      "the parsed payload reaches SILE unchanged",
      rendered ~= nil and rendered[1] == parsed.value,
      string.format(
        "AST %q, rendered %q",
        visible(tostring(parsed.value)),
        visible(tostring(rendered and rendered[1]))
      )
    )
  end
end

-- 13. carve 0.1.8 moved three things the renderer reads. Each one below made a
-- document that 0.1.7 typesets fail outright, so the assertions are on the
-- renderer rather than on a rendered page: an unhandled node type is an
-- SU.error, and a nil footnote label is another. Each fixture is a built tree,
-- which is what lets the check fire under an older CLI too - that CLI cannot
-- emit the shapes, and the repo pins no CLI for a reader.
do
  local function renderTree (children)
    return Renderer({}):render({ type = "document", children = children })
  end

  -- An escaped space. Until 0.1.8 it arrived as the U+E000 sentinel in a text
  -- node; from 0.1.8 it is its own node and there was no handler for it.
  local ok, tree = pcall(renderTree, {
    { type = "paragraph", children = {
      { type = "text", value = "a" },
      { type = "non_breaking_space" },
      { type = "text", value = "b" },
    } },
  })
  check("an escaped space renders", ok, tostring(tree))
  if ok then
    check(
      "an escaped space becomes resilient's own no-break space",
      firstCommand(tree, "markdown:internal:nbsp") ~= nil,
      "commands: " .. tostring(tree.command)
    )
  end

  -- A generated-content opener. Until 0.1.8 it parsed as an admonition, so the
  -- admonition handler covered it; from 0.1.8 it is a `directive`.
  ok, tree = pcall(renderTree, {
    { type = "directive", kind = "toc", children = {} },
  })
  check("a generated-content directive renders", ok, tostring(tree))
  if ok then
    local div = firstCommand(tree, "markdown:internal:div")
    check(
      "a directive degrades to a div carrying its kind",
      div ~= nil and div.options and hasClass(div, "toc"),
      "got command " .. tostring(div and div.command) .. " class " .. tostring(div and div.options and div.options.class)
    )
  end

  -- A footnote reference names its definition by `key` (C2-A footnote_ref).
  local ref = { type = "footnote_ref", key = "n", namespace = "footnote" }
  local rendered
  ok, rendered = pcall(renderTree, {
    { type = "footnote", key = "n", namespace = "footnote", children = {
      { type = "paragraph", children = { { type = "text", value = "body" } } },
    } },
    { type = "paragraph", children = { { type = "text", value = "see" }, ref } },
  })
  check("a footnote reference resolves through its key", ok, tostring(rendered))
  if ok then
    local note = firstCommand(rendered, "markdown:internal:footnote")
    check(
      "the footnote reached by its key carries its body",
      note ~= nil and flatten(note) == "body",
      "got \"" .. visible(flatten(note or {})) .. "\""
    )
  end
end

-- 13a. A failed write of the temporary input stops the conversion and leaves no file.
do
  local realOpen, realTmpname = io.open, os.tmpname
  local function replace (library, name, value) library[name] = value end
  for _, failure in ipairs({ "write", "close" }) do
    local names = {}
    replace(os, "tmpname", function ()
      names[#names + 1] = realTmpname()
      return names[#names]
    end)
    replace(io, "open", function ()
      return {
        write = function (self) if failure == "write" then return nil, "disk full" end return self end,
        close = function () if failure == "close" then return nil, "disk full" end return true end,
      }
    end)
    local ok, json, err = pcall(bridge.convert, "{{ a }}", { include_root = "/book" })
    replace(io, "open", realOpen)
    replace(os, "tmpname", realTmpname)
    check("a failed " .. failure .. " of the input stops the conversion",
      ok and json == nil and err == "cannot create temporary Carve input: disk full", tostring(err or json))
    local left = 0
    for _, name in ipairs(names) do if os.remove(name) then left = left + 1 end end
    check("a failed " .. failure .. " of the input leaves no temporary file", #names == 2 and left == 0, left .. " left")
  end
end

-- 13b. An include report with an entry of the wrong type is a warning, and no file stays.
do
  local realTmpname, names = os.tmpname, {}
  local converter = realTmpname()
  local handle = assert(io.open(converter, "wb"))
  handle:write([[#!/bin/sh
for argument; do
  if [ "$previous" = --report-includes ]; then printf '{"files":[false]}' > "$argument"; fi
  previous=$argument
done
echo '{}'
]])
  handle:close()
  os.execute("chmod +x " .. converter)
  local function replace (value) os["tmpname"] = value end
  replace(function ()
    names[#names + 1] = realTmpname()
    return names[#names]
  end)
  local ok, json, _, warnings = pcall(bridge.convert, "{{ a }}", { converter = converter, include_root = "/book" })
  replace(realTmpname)
  check("an include report with a wrong entry is a warning", ok and json ~= nil
    and tostring(warnings):find("invalid include dependency report", 1, true) ~= nil, tostring(json))
  local left = 0
  for _, name in ipairs(names) do if os.remove(name) then left = left + 1 end end
  check("an include report with a wrong entry leaves no temporary file", #names >= 2 and left == 0, left .. " left")
  os.remove(converter)
end

-- 14. Includes. Each target below WOULD resolve if the guard under test were
-- missing, so a directive left standing is evidence rather than a default.
do
  local function write (filename, content)
    local handle = assert(io.open(filename, "wb"))
    handle:write(content)
    handle:close()
  end
  local function has (text, needle) return text:find(needle, 1, true) ~= nil end

  local base = os.tmpname()
  os.remove(base)
  local book = base .. "/book"
  pl.dir.makepath(book .. "/parts/nested")
  write(base .. "/outside.crv", "OUTSIDE-ROOT\n")
  write(book .. "/parts/one.crv", "One.\n\n{{ nested/two.crv }}\n\n{{ nested/gone.crv }}\n")
  write(book .. "/parts/nested/two.crv", "Two.\n")
  local mainSource = "Before.\n\n{{ parts/one.crv }}\n"
  write(book .. "/main.crv", mainSource)
  local escapeSource = "{{ ../outside.crv }}\n"
  write(book .. "/escape.crv", escapeSource)

  local function convert (source, options)
    local json, err, warnings, dependencies = bridge.convert(source, options)
    local text = json and flatten(Renderer({}):render(decoder.decode(json))) or ""
    return text, err or "", warnings or "", dependencies or {}
  end

  local text, err, warnings, dependencies = convert(mainSource, { source_path = book .. "/main.crv" })
  check("a named file expands nested includes against their parent", has(text, "Two."), err)
  -- C2-N-013: 0.2 names the cause, so a missing target is include-not-found.
  check("an include that does not resolve reports itself", has(warnings, "include-not-found"), warnings)
  check("include warnings name no host path", not has(warnings, base), warnings)
  check("include warnings name the file below the root", has("\n" .. warnings, "\nparts/one.crv:"), warnings)
  local dependencyById = {}
  for _, dependency in ipairs(dependencies) do dependencyById[dependency.id] = dependency end
  check(
    "the bridge returns a resolved nested dependency",
    dependencyById[book .. "/parts/nested/two.crv"]
      and dependencyById[book .. "/parts/nested/two.crv"].resolved == true
  )
  check(
    "the bridge returns an attempted missing dependency",
    dependencyById[book .. "/parts/nested/gone.crv"]
      and dependencyById[book .. "/parts/nested/gone.crv"].resolved == false
  )

  text, err = convert(escapeSource, { source_path = book .. "/escape.crv" })
  check("a directive cannot leave the file's directory", not has(text, "OUTSIDE-ROOT"), err)

  text, err = convert(escapeSource, { source_path = book .. "/escape.crv", include_root = base })
  check("include_root widens containment", has(text, "OUTSIDE-ROOT"), err)

  text, err = convert("text\n", { include_root = "book", converter = "/nonexistent/carve" })
  check("a relative include_root is refused before the converter runs", has(err, "must be an absolute path"), err)

  text, err = convert("text\n", { include_root = "C:\\book", converter = "/nonexistent/carve" })
  check("a drive-letter include_root is relative on POSIX", has(err, "must be an absolute path"), err)

  -- A temporary file would give the source the temporary directory as its root.
  local stray = os.tmpname()
  os.remove(stray)
  write(stray .. ".crv", "STRAY-TEMP\n")
  text, err = convert("{{ " .. pl.path.basename(stray) .. ".crv }}\n", {})
  check("source without a file does not resolve against the temporary directory", not has(text, "STRAY-TEMP"), err)
  os.remove(stray .. ".crv")

  text, err = convert("{{ parts/one.crv }}\n", { include_root = book })
  check("source without a file resolves against include_root", has(text, "One."), err)

  text, err = convert(mainSource, { source_path = book .. "/main.crv", includes = false })
  check("includes = false leaves a named file's directives literal", not has(text, "One."), err)

  local Inputter = require("inputters.carve")
  local function parseAs (file, doc, options)
    local saved = SILE.currentlyProcessingFile
    SILE.currentlyProcessingFile = file
    local ok, result = pcall(function () return Inputter(options or {}):parse(doc) end)
    SILE.currentlyProcessingFile = saved
    return ok and flatten(result) or ("ERROR: " .. tostring(result))
  end

  text = parseAs(book .. "/main.crv", mainSource)
  check("the inputter gives the bridge the file SILE is processing", has(text, "Two."), text)

  local savedMakeDeps = SILE.makeDeps
  local registered = {}
  SILE.makeDeps = { add = function (_, path) registered[path] = true end }
  text = parseAs(book .. "/main.crv", mainSource)
  SILE.makeDeps = savedMakeDeps
  check("the inputter registers a resolved direct include", registered[book .. "/parts/one.crv"] == true)
  check("the inputter registers a resolved nested include", registered[book .. "/parts/nested/two.crv"] == true)
  check("the inputter does not register a missing include", registered[book .. "/parts/nested/gone.crv"] == nil)

  text = parseAs(book .. "/main.crv", "Rewritten.\n\n{{ parts/one.crv }}\n")
  check("source that differs from its file is not read from the file", not has(text, "One."), text)
  check("source that differs from its file still renders", has(text, "Rewritten."), text)

  text = parseAs(book .. "/escape.crv", escapeSource, { include_root = base })
  check("the inputter passes include_root", has(text, "OUTSIDE-ROOT"), text)

  text = parseAs(book .. "/main.crv", mainSource, { includes = "false" })
  check("the inputter honors includes=false from an option string", not has(text, "One."), text)

  pl.dir.rmtree(base)
end

-- 14a. Column count, widths and alignment come from the table's column records.
do
  local function layout (source)
    local tree = render(source)
    local aligns = {}
    for _, node in ipairs(tables(tree)) do
      if node.command == "cell" then aligns[#aligns + 1] = tostring(node.options.halign) end
    end
    return firstCommand(tree, "ptable").options.cols, table.concat(aligns, " ")
  end
  local cols, aligns = layout("| a | b |\n| x | y | z |\n")
  check("a table has as many columns as its widest row", cols == "33.30000%lw 33.30000%lw 33.30000%lw", cols)
  check("a cell without an alignment has none", aligns == "nil nil nil nil nil", aligns)
  cols, aligns = layout('{aligns="right,center" widths="25,75"}\n| a | b |\n| x |{<} y |\n')
  check("a table keeps its column widths", cols == "24.97500%lw 74.92500%lw", cols)
  check("a cell takes the alignment of its column unless it has its own", aligns == "right center right left", aligns)
  cols = layout('{widths="40"}\n| a | b | c |\n')
  check("columns without a width share what the others leave", cols == "39.96000%lw 29.97000%lw 29.97000%lw", cols)
  cols = layout('{widths="60,90"}\n| a | b |\n')
  check("column widths beyond the line shrink to it", cols == "39.96000%lw 59.94000%lw", cols)
  cols = layout('{widths="70,20,10"}\n| a | b | c | d |\n')
  check("widths that fill the line leave no column empty", cols:match("lw 19%.98000%%lw$") ~= nil, cols)
  cols = layout('{widths="60,60"}\n| a | b | c |\n')
  check("a column that the others leave no room for keeps some", cols:match("^39%.%d+%%lw 39%.%d+%%lw 21%.%d+%%lw$") ~= nil, cols)
  aligns = select(2, layout("|= Name |={>} Price |\n| tea | 2 |\n"))
  check("an alignment in the head applies to its column", aligns == "nil right nil right", aligns)
end

-- 15. A `+` continuation row joins onto the cell above with one space.
do
  local text = flatten(render("|= a |= b |\n| 1 | 2 |\n+ x | y |\n"))
  check("a continuation row joins its cell with one space", text:find("1 x", 1, true) ~= nil, text)
end

-- 15a. A note is typeset once, at its first reference (C2-H-087), and an
-- included file reads its own definitions before those outside it (C2-N-055).
do
  local function notesIn (tree)
    local notes, marks = {}, {}
    for _, node in ipairs(tables(tree)) do
      if node.command == "markdown:internal:footnote" then notes[#notes + 1] = node end
      if node.command == "textsuperscript" then marks[#marks + 1] = node end
    end
    return notes, marks
  end
  local function rendersNotes (source)
    local ok, tree = pcall(render, source)
    if not ok then return {}, {}, tostring(tree):sub(1, 200) end
    return notesIn(tree)
  end

  local notes, marks, err = rendersNotes("A[^a]\n\n[^a]: B[^a]\n")
  check("a note that refers to itself is one note", #notes == 1 and #marks == 1, err or #notes .. " notes")

  notes, marks = rendersNotes("A[^z] B^[in] C[^y] D[^y]\n\n[^z]: Zed.\n\n[^y]: Why.\n")
  check("a repeated reference typesets no second note", #notes == 3 and #marks == 1, #notes .. " notes")
  local link = marks[1] and firstCommand(marks[1], "markdown:internal:link")
  check("a repeated reference takes its number from the label of its note", link ~= nil and flatten(link) == ""
    and link.options.src == "#" .. notes[3].options.id and flatten(notes[3]) == "Why.", link and link.options.src)

  local first = notes[1].options.id
  local run = tonumber(first:match("^footnote:(%d+):"))
  notes = rendersNotes("A[^z]\n\n[^z]: Zed.\n")
  check("two documents of one SILE run share no note id", notes[1].options.id ~= first, first)
  notes = rendersNotes(string.format('A[^z]\n\n[^z]: Zed.\n\n::: box "[title]{id=footnote:%d:z}"\nText\n:::\n', run + 2))
  check("a note id differs from the ids of the document",
    notes[1].options.id == string.format("footnote:%d:z\n", run + 2), notes[1].options.id)
  local authored = string.format("footnote:%d:z", run + 4)
  local other = render("{id=" .. authored .. "}\n= Other file\n")
  notes = rendersNotes("A[^z]\n\n[^z]: Zed.\n")
  check("a note id differs from the ids of the other files of a master document",
    other.options.id == authored and notes[1].options.id == authored .. "\n", notes[1].options.id)

  local chain = { "Start[^1]\n" }
  for i = 1, 10 do chain[#chain + 1] = string.format("[^%d]: Next[^%d][^%d]\n", i, i + 1, i + 1) end
  chain[#chain + 1] = "[^11]: End.\n"
  notes = rendersNotes(table.concat(chain, "\n"))
  check("notes that refer to notes do not multiply", #notes == 11, #notes .. " notes")

  local base = os.tmpname()
  os.remove(base)
  pl.dir.makepath(base)
  local function write (filename, content)
    local handle = assert(io.open(base .. "/" .. filename, "wb"))
    handle:write(content)
    handle:close()
  end
  write("child.crv", "Child[^n] outer[^p] {{ $s }}\n\n{$s}: snippet[^n]\n\n[^n]: Of the child.\n")
  local source = "Root[^n]\n\n{{ child.crv }}\n\n{{ $s }}\n\n[^n]: Of the parent.\n\n[^p]: Outer.\n"
  write("main.crv", source)
  local json = bridge.convert(source, { source_path = base .. "/main.crv" })
  notes, marks = notesIn(Renderer({}):render(decoder.decode(json)))
  local texts, ids = {}, {}
  for i, note in ipairs(notes) do texts[i], ids[i] = flatten(note), note.options.id end
  check("an included file's references read its own notes first",
    table.concat(texts, "|") == "Of the parent.|Of the child.|Outer.", table.concat(texts, "|"))
  check("two notes with one label keep distinct ids", ids[1]:match("^footnote:%d+:n\n$") ~= nil and ids[2] == ids[1] .. "+", ids[2])
  check("a snippet reads the notes of the file that defines it",
    #marks == 2 and firstCommand(marks[1], "markdown:internal:link").options.src == "#" .. ids[2]
      and firstCommand(marks[2], "markdown:internal:link").options.src == "#" .. ids[2], #marks .. " marks")
  pl.dir.rmtree(base)
end

-- 16. Spans come from the counts the engine publishes on the origin cell. A
-- resolved `<` is no cell of its own, a blocked one stays a cell, and ptable
-- has no row spanning, so a position covered from above stays an empty cell.
do
  local function rowsOf (source)
    local out = {}
    for _, node in ipairs(tables(render(source))) do
      if node.command == "row" then
        local row = {}
        for i = 1, #node do
          local cell = node[i]
          row[#row + 1] = (cell.options and cell.options.span and ("span" .. cell.options.span .. ":") or "") .. flatten(cell)
        end
        out[#out + 1] = table.concat(row, "|")
      end
    end
    return table.concat(out, "/")
  end
  local got = rowsOf("| a | < | c |\n| x | y | z |\n")
  check("a resolved colspan widens its origin", got == "span2:a|c/x|y|z", got)
  -- U-147 (C2-B-175, C2-B-184): the continuation fragment joins the blocked
  -- marker's text, so the `<` stays in front of `d`.
  got = rowsOf("| a | b |\n| < | c |\n+ d | e |\n")
  check("a blocked marker stays a cell with its text", got == "a|b/< d|c e", got)
  got = rowsOf("| a | b |\n| ^ | c |\n")
  check("a rowspan keeps an empty cell below its origin", got == "a|b/|c", got)
end

-- 16a. Only `x` checks a task box (C2-A-061); every other mark is a state of its own.
do
  local bullets = {}
  for _, node in ipairs(tables(render("- [!] a\n- [/] b\n- [-] c\n- [?] d\n- [ ] e\n- [x] f\n"))) do
    if node.command == "item" then bullets[#bullets + 1] = node.options.bullet end
  end
  check("a task with another mark than x is not checked", table.concat(bullets) == "☐☐☐☐☐☑", table.concat(bullets))
end

-- 16b. The title and the bracket label of a container open its content (C2-H-154, C2-H-157).
do
  for source, expected in pairs({
    ['::: box "Essential /title/" [Part /A/]\nBody\n:::\n'] = "Essential title|Part /A/|Body",
    ['::: note "Keep" [Part B]\nBody\n:::\n'] = "Keep|Part B|Body",
    ["::: toc [Part C]\n:::\n"] = "Part C",
    ["::: box\nBody\n:::\n"] = "Body",
  }) do
    local texts = {}
    for _, node in ipairs(tables(render(source))) do
      if node.command == "markdown:internal:paragraph" then texts[#texts + 1] = flatten(node) end
    end
    local got = table.concat(texts, "|")
    check("a container opens with its title and label: " .. expected, got == expected, got)
  end
end

-- 16c. A reference or an include that resolved to nothing prints its source spelling.
do
  local restrict = require("carve.restrict")
  local function restricted (source)
    local tree = restrict.tree(decoder.decode((bridge.convert(source, {}))), { directory = "/", base = "/", roots = {} })
    return Renderer({}):render(tree)
  end
  local source = 'See [bogus][xyz] ![lost][xyz] [huh][] [^bad]{#i} [q][zz]{#a .b :de k="c \\"d" e custom-style=lua}.'
  for name, convert in pairs({ trusted = render, restricted = restricted }) do
    local tree = convert(source .. "\n")
    check("an unresolved reference keeps its source spelling, " .. name, flatten(tree) == source, flatten(tree))
    check("an unresolved reference makes no link, " .. name, firstCommand(tree, "markdown:internal:link") == nil)
  end
  local marked = render("[a *b*][gone]\n")
  check("an unresolved reference keeps the markup of its text",
    flatten(firstCommand(marked, "strong") or {}) == "b" and flatten(marked) == "[a b][gone]", flatten(marked))
  for _, include in ipairs({
    "{{ missing.crv #part @shift:1 }}",
    '{{ "a b.crv" @code @region:x @lines:"1,3" @bogus:3 }}',
    '{{ x.csv @code @rows:2-4 @cols:"a b,c" }}',
  }) do
    local text = flatten(render(include .. "\n"))
    check("an unexpanded include keeps its selectors and options: " .. include, text == include, text)
  end
end

-- 16d. The caption of an expanded include stands on its child already (C2-N-073).
do
  local base = os.tmpname()
  os.remove(base)
  pl.dir.makepath(base)
  local handle = assert(io.open(base .. "/code.txt", "wb"))
  handle:write("x = 1\n")
  handle:close()
  local function captions (source)
    local json = bridge.convert(source, { include_root = base })
    local texts = {}
    for _, node in ipairs(tables(Renderer({}):render(decoder.decode(json)))) do
      if node.command == "caption" then texts[#texts + 1] = flatten(node) end
    end
    return table.concat(texts, "|")
  end
  local got = captions("{{ code.txt @code }}\n^ Listing #: A\n")
  check("a captioned include has one caption", got == "Listing 1: A", got)
  got = captions("::: figure\n{{ code.txt @code }}\n^ (a) A\n:::\n^ Figure #: B\n")
  check("a captioned include in a figure group has one caption", got == "(a) A|Figure 1: B", got)
  pl.dir.rmtree(base)
end

-- 17. A node type without a handler degrades to its content instead of aborting.
do
  local doc = { type = "document", children = {
    { type = "paragraph", children = {
      { type = "text", value = "a " },
      { type = "small_caps", children = { { type = "text", value = "Caps" } } },
      { type = "text", value = " b " },
      { type = "ruby", pairs = { { type = "ruby_pair", base = { { type = "text", value = "Base" } }, annotation = { { type = "text", value = "x" } } } } },
    } },
    { type = "block_extension", name = "org.example", version = "1", children = {}, fallback = { { type = "paragraph", children = { { type = "text", value = "Fallback" } } } } },
    { type = "future_node" },
  } }
  local ok, tree = pcall(function () return Renderer({}):render(doc) end)
  local text = ok and flatten(tree) or tostring(tree)
  check("an unknown inline renders its children", ok and text:find("a Caps b Base", 1, true) ~= nil, text)
  check("an unknown block renders its fallback", ok and text:find("Fallback", 1, true) ~= nil, text)
end

-- 18. The 0.2 fields the renderer maps: the list marker and task, the
-- cross-reference, attribute pairs, and an include left unexpanded.
do
  local list = firstCommand(render("3. three\n4. four\n"), "enumerate")
  check("an ordered list starts at its marker's number", list ~= nil and list.options.start == 3,
    "got " .. tostring(list and list.options.start))
  local item = firstCommand(render("- [x] done\n- [ ] open\n"), "item")
  check("a checked task item gets the checked bullet", item ~= nil and item.options.bullet == "☑",
    "got " .. tostring(item and item.options.bullet))
  local resolved = render("{#plan}\n# Plan\n\nSee </#plan>.\n")
  local link = firstCommand(resolved, "markdown:internal:link")
  check("a resolved cross-reference is a link to its target", link ~= nil and link.options.src == "#plan",
    "got " .. tostring(link and link.options.src))
  local unresolved = flatten(render("See </#nowhere>.\n"))
  check("an unresolved cross-reference keeps its source text", unresolved:find("</#nowhere>", 1, true) ~= nil, unresolved)
  local span = firstCommand(render("[word]{lang=de}\n"), "markdown:internal:span")
  check("an attribute pair reaches the command options", span ~= nil and span.options.lang == "de",
    "got " .. tostring(span and span.options.lang))
  local literal = flatten(render("{{ chapter.crv }}\n"))
  check("an include left unexpanded is its directive as text", literal == "{{ chapter.crv }}", literal)
end

-- 18a. A cross-reference shows what it points at: the text of a heading, or the
-- label and number of a caption (C2-H-096).
do
  local function linkTexts (source)
    local texts = {}
    for _, node in ipairs(tables(render(source))) do
      if node.command == "markdown:internal:link" then texts[#texts + 1] = node.options.src .. "=" .. flatten(node) end
    end
    return table.concat(texts, " ")
  end
  local got = linkTexts("See </#plan>.\n\n{#plan}\n= Our /big/ `Plan`[^1]\n\n[^1]: x\n")
  check("a cross-reference shows the text of its heading", got == "#plan=Our big Plan", got)
  got = linkTexts("</#g> </#b> </#t>\n\n{#g}\n::: figure\n![a](a.png)\n^ (a) A\n\n{#b}\n![b](b.png)\n^ (b) B\n:::\n"
    .. "^ Figure #: G\n\n{#t}\n| a |\n^ Table #: T\n")
  check("a cross-reference shows the number of its caption", got == "#g=Figure 1 #b=Figure 1b #t=Table 1", got)
  got = linkTexts("{$s}: Blue\n\n</#plan>\n\n{#plan}\n= My {{ $s }} plan\n")
  check("a cross-reference to a heading with a snippet shows its text", got == "#plan=My Blue plan", got)
  got = linkTexts("{$s}: Blue {{ $t }} {{ $s }}\n\n{$t}: /deep/\n\n</#plan>\n\n{#plan}\n= My {{ $s }} {{ $gone }}\n")
  check("the text of a heading spells what cannot be expanded", got == "#plan=My Blue deep {{ $s }} {{ $gone }}", got)
  got = linkTexts("{$s}: Plan\n\n</#t>\n\n{#t}\n| a |\n^ {{ $s }} #: T\n")
  check("a cross-reference to a caption with a snippet shows its label", got == "#t=Plan 1", got)
  local inside = "{$s}: Blue </#plan> </#t> </#gone> </#deep>\n\n{{ $s }}\n\nA[^n]\n\n{#plan}\n= My plan\n\n"
    .. "{#t}\n| a |\n^ Table #: T\n\n[^n]: N\n\n  {#deep}\n  = Deep\n"
  got = linkTexts(inside)
  check("a cross-reference inside a snippet resolves", got == "#plan=My plan #t=Table 1", got)
  got = flatten(render(inside))
  check("a cross-reference inside a snippet without a target keeps its source",
    got:find("Blue My plan Table 1 </#gone> </#deep>", 1, true) ~= nil, got)
  got = linkTexts("{$s}: Blue </#plan>\n\n{{ $s }}\n\n{#plan}\n= My {{ $s }} plan\n")
  check("a snippet may refer to a heading that uses it", got == "#plan=My Blue  plan #plan=My Blue  plan", got)
  got = linkTexts("{$s}: </#plan>\n\n[a {{ $s }} b </#plan>^[note </#plan>]](x.crv)\n\n{#plan}\n= Plan\n")
  check("a cross-reference in a link shows its text only", got == "x.crv=a Plan b Plan #plan=Plan", got)
  got = linkTexts("[see <https://x.org> and [in](b.crv)](a.crv)\n")
  check("a link in a link shows its text only", got == "a.crv=see https://x.org and in", got)
  got = linkTexts("{$s}: </#cafe\204\129>\n\n{{ $s }}\n\n= caf\195\169\n")
  check("a cross-reference inside a snippet compares names in NFC", got == "#caf\195\169=caf\195\169", got)
  got = linkTexts("{$s}: Plan\n\n{$r}: </#a> </#b>\n\n{{ $r }}\n\n::: figure\n{#a}\n![a](a.png)\n^ (a) A\n\n{#b}\n![b](b.png)\n^ (b) B\n:::\n"
    .. "^ {{ $s }} #: G\n")
  check("the panels of a figure share the label of its caption", got == "#a=Plan 1a #b=Plan 1b", got)
  got = linkTexts("{$s}: Blue\n\n</#plan>\n\n{#plan}\n= My plan^[I like {{ $s }}]\n")
  check("a snippet in a note of the heading changes nothing", got == "#plan=My plan", got)
  got = linkTexts("</#hidden>\n\n[^unused]: Note.\n\n  {#hidden}\n  = Hidden\n")
  check("a cross-reference to a heading that is not typeset is no link", got == "", got)
  got = linkTexts("{#x}\n[y](/u)\n\n</#x>\n")
  check("a cross-reference to a paragraph stays unresolved", got == "/u=y", got)
end

-- 18aa. A link target follows the default URL policy of the HTML output
-- (C2-H-159, C2-H-160): a denied one is empty, and the link and its text stay.
do
  local function targets (tree)
    local out = {}
    for _, node in ipairs(tables(tree)) do
      if node.command == "markdown:internal:link" then out[#out + 1] = node.options.src == "" and "blank" or "kept" end
    end
    return table.concat(out, " ")
  end
  local source = {}
  for scheme in ("javascript JaVaScRiPt vbscript data file ms-msdt ms-office ms-word ms-excel ms-powerpoint "
    .. "ms-access ms-visio ms-project ms-publisher ms-infopath ms-spd ms-search search-ms ms-cxh ms-cxh-full shell "
    .. "vscode vscode-insiders jar https http mailto tel ftp foo ms-x javascripts"):gmatch("%S+") do
    source[#source + 1] = "[a](" .. scheme .. ":x)"
  end
  for _, target in ipairs({ "x.crv", "#a", "//x.org/p", "a/javascript:x", "?q=data:x", "1data:x", ":x",
    "java\1script:x", "java\226\128\139script:x", "\194\160data:x", "java\239\187\191script:x" }) do
    source[#source + 1] = "[a](" .. target .. ")"
  end
  source[#source + 1] = "<javascript:x> <https://x.org> <a@b.org> [a][k] [k][]\n\n[k]: vbscript:x\n"
  source = table.concat(source, "\n\n")

  local filename = os.tmpname()
  local handle = assert(io.open(filename, "wb"))
  handle:write(source)
  handle:close()
  local html = assert(io.popen("carve render " .. filename .. " 2>/dev/null"))
  local expected = {}
  for href in html:read("*a"):gmatch('<a href="([^"]*)"') do expected[#expected + 1] = href == "" and "blank" or "kept" end
  html:close()
  os.remove(filename)
  expected = table.concat(expected, " ")
  local got = targets(render(source))
  check("link targets are blanked where the HTML output blanks them",
    got == expected and select(2, got:gsub("blank", "")) > 25 and select(2, got:gsub("kept", "")) > 10, got .. "\n" .. expected)

  -- The engine reads some of these characters otherwise, or as no link at all.
  local function target (href)
    local link = Renderer({}):link({ href = href, children = { { type = "text", value = "a" } } })
    return link.options.src
  end
  for _, code in ipairs({ 0x00, 0x09, 0x0A, 0x20, 0x7F, 0x85, 0xA0, 0x1680, 0x2000, 0x200A, 0x2028, 0x202E, 0x202F,
    0x205F, 0x2066, 0x2069, 0x3000, 0xFEFF, 0xFFFD }) do
    local char = utf8.char(code)
    check(string.format("a scheme is read without U+%04X", code), target(char .. "java" .. char .. "script" .. char .. ":x") == "")
  end
  for _, code in ipairs({ 0x21, 0xA1, 0x200B, 0x2027, 0x2065, 0x3001, 0xFFFC }) do
    local href = "java" .. utf8.char(code) .. "script:x"
    check(string.format("U+%04X is no part of a scheme", code), target(href) == href)
  end
  local link = firstCommand(render('[*text*](javascript:x "Title"){#i .c src=y}\n'), "markdown:internal:link")
  check("a link with a denied target keeps its text and attributes", link ~= nil and link.options.src == ""
    and flatten(link) == "text" and link.options.id == "i" and link.options.class == "c" and link.options.title == "Title")
end

-- 18ab. A note in the text of a link stands directly after the link (C2-H-088).
do
  -- Links and spans as `[target|text]`, notes as `(text)`, a repeated note as `^`.
  local function shape (source)
    local out = {}
    local function walk (node)
      if type(node) == "string" then out[#out + 1] = node return end
      local open, close = "", ""
      if node.command == "markdown:internal:link" then open, close = "[" .. node.options.src .. "|", "]"
      elseif node.command == "markdown:internal:span" then open, close = "[" .. (node.options.id or "") .. ":", "]"
      elseif node.command == "markdown:internal:footnote" then open, close = "(", ")"
      elseif node.command == "textsuperscript" then out[#out + 1] = "^" return end
      out[#out + 1] = open
      for i = 1, #node do walk(node[i]) end
      out[#out + 1] = close
    end
    walk(render(source))
    return table.concat(out)
  end
  local function same (name, source, expected)
    local got = shape(source)
    check(name, got == expected, got)
  end
  same("notes in a link follow it in source order", "[a[^n] *b^[in]* c[^n]](/u) d[^n]\n\n[^n]: Note.\n", "[/u|a b c](Note.)(in)^ d^")
  same("a note in a link in a link follows the outer one", "[a [b^[x]](/v) c](/u)\n", "[/u|a b c](x)")
  same("a link in a note in a link keeps its own notes",
    "[a[^n]](/u)\n\n[^n]: [b[^m]](/v) c\n\n[^m]: M\n", "[/u|a]([/v|b](M) c)")
  same("a note in a snippet in a link follows the link", "{$s}: s^[x]\n\n[a {{ $s }} b](/u)\n", "[/u|a s b](x)")
  same("a note in a link with a denied target follows it", "[a^[x]](javascript:x)\n", "[|a](x)")
  same("an undefined note in a link stays as its source", "[a[^gone]](/u)\n", "[/u|a[^gone]]")
  same("a note in an unresolved link stays in place", "[a^[x] b][gone]\n", "[a(x) b][gone]")
  -- An empty link to an id would print the number of its target.
  same("a link that holds only a note leaves its id", "[[^n]](#h){#i}\n\n[^n]: N\n", "[i:](N)")
  same("so does one that holds only a note in markup", "[*/^[x]/*](#h){#i}\n", "[i:](x)")
  same("and one with a text that is empty", "[</#e>^[x]](#h){#i}\n\n{#e}\n= ![](a.png)\n", "[i:](x)")
  -- Resilient drops a link whose content is one command without text.
  local function countsAsContent (tree)
    if type(tree) == "table" then return #tree > 1 or countsAsContent(tree[1]) end
    return type(tree) == "string" and tree ~= ""
  end
  for name, text in pairs({ image = "![](a.png)", symbol = ":smile:", nbsp = "\\ " }) do
    local link = firstCommand(render("[" .. text .. "^[x]](/u)\n"), "markdown:internal:link")
    check("a link of one " .. name .. " and a note keeps its content", link ~= nil and countsAsContent(link)
      and firstCommand(link, "markdown:internal:" .. name) ~= nil)
  end
end

-- 18b. An authored id lands once, on a command that reads it.
do
  local function count (tree, id)
    local commands = {}
    for _, node in ipairs(tables(tree)) do
      if node.options and node.options.id == id then commands[#commands + 1] = node.command end
    end
    return table.concat(commands, " ")
  end
  local tree = render("{#a .c}\n- First\n\n{#b}\n3. Third\n\n<hi@example.com>{#mail}\n\n- Plain\n")
  check("a bullet list keeps its id", count(tree, "a") == "markdown:internal:div", count(tree, "a"))
  check("an ordered list keeps its id", count(tree, "b") == "markdown:internal:div", count(tree, "b"))
  check("an autolink keeps its id", count(tree, "mail") == "markdown:internal:link", count(tree, "mail"))
  check("a list without attributes gets no wrapper", tree[#tree].command == "itemize", tree[#tree].command)
  tree = render("{$p}: [abc]{#v .k} /[d]{#w}/\n\nTwice {{ $p }} {{ $p }}.\n")
  local span = firstCommand(tree, "markdown:internal:span")
  check("a snippet copy drops ids and keeps classes", count(tree, "v") == "" and count(tree, "w") == ""
    and flatten(tree) == "Twice abc d abc d." and span.options.class == "k", flatten(tree))
end

-- 18c. The text that snippets and cross-references add has a limit (C2-N-094, C2-H-201).
do
  local source = "{$p}: " .. string.rep("Z", 20000) .. "\n\n" .. string.rep("{{ $p }}\n\n", 60)
  local text = flatten(render(source))
  local _, literal = text:gsub("{{ %$p }}", "")
  check("snippet copies stop at the derived text budget", #text:gsub("[^Z]", "") == 49 * 20000 and literal == 11,
    #text:gsub("[^Z]", "") / 20000 .. " copies, " .. literal .. " literal")
  text = flatten(render("{#h}\n= " .. string.rep("Z", 20000) .. "\n\n" .. string.rep("</#h>\n\n", 60)))
  check("cross-reference texts stop at the derived text budget", #text:gsub("[^Z]", "") == 51 * 20000
    and #text:gsub("[^h]", "") == 10, #text:gsub("[^Z]", "") / 20000 .. " copies")
  local parts = { "{$s0}: " .. string.rep("Z", 1000) .. "\n" }
  for i = 1, 15 do parts[#parts + 1] = string.format("{$s%d}: {{ $s%d }}{{ $s%d }}\n", i, i - 1, i - 1) end
  parts[#parts + 1] = "{$r}: </#h>\n\n{#h}\n= {{ $s15 }}\n\n</#h>\n\n{{ $r }}\n"
  text = flatten(render(table.concat(parts, "\n")))
  check("a heading of nested snippets keeps to the budget", #text < 4e6, #text .. " bytes")
end

-- 18d. A run of text and soft breaks is one string.
do
  local tree = render(string.rep("abc\n", 200) .. "*d*\n")
  local strings = 0
  for _, node in ipairs(tables(tree)) do
    for i = 1, #node do if type(node[i]) == "string" then strings = strings + 1 end end
  end
  check("adjacent text is joined", strings == 2 and flatten(tree) == string.rep("abc ", 200) .. "d", strings .. " strings")
end

-- 19. A thematic break with the class page-break is a page break (carve#6793).
do
  local broken = render("One\n\n{.page-break}\n***\n\nTwo\n")
  check("a page-break thematic break is a page break", firstCommand(broken, "eject") ~= nil)
  check("a page-break thematic break draws no rule", firstCommand(broken, "markdown:internal:thematicbreak") == nil)
  local plain = render("One\n\n***\n\nTwo\n")
  check("a plain thematic break stays a rule", firstCommand(plain, "markdown:internal:thematicbreak") ~= nil
    and firstCommand(plain, "eject") == nil)
end

-- 20. Named snippets and the leaf extension line. The pinned engine predates
-- both, so these trees are written as `carve ast` prints them on carve-js main.
do
  local function text (value) return { type = "text", value = value } end
  local function use (name, mode) return { type = "snippet_use", name = name, mode = mode } end
  local function definition (name, children, attributes)
    return { type = "snippet_definition", name = name, children = children, attrs = attributes }
  end
  local function document (children) return Renderer({}):render({ type = "document", children = children }) end
  local snippet = document({
    definition("product", { text("Carve") }),
    { type = "paragraph", children = { text("Before.") } },
    { type = "paragraph", children = { text("Use "), use("product", "inline"), text(" here.") } },
    use("product", "block"),
    { type = "paragraph", children = { text("Gone "), use("missing", "inline"), text(".") } },
  })
  local flat = flatten(snippet)
  check("a snippet definition renders nothing", flat:find("Carve", 1, true) > flat:find("Before.", 1, true), flat)
  check("an inline snippet use renders its copy", flat:find("Use Carve here.", 1, true) ~= nil, flat)
  check("a block snippet use is a paragraph of its copy", flat:find("here.Carve", 1, true) ~= nil, flat)
  check("an unresolved snippet use keeps its spelling", flat:find("Gone {{ $missing }}.", 1, true) ~= nil, flat)
  local cycle = flatten(document({
    definition("a", { text("A"), use("a", "inline") }),
    { type = "paragraph", children = { use("a", "inline") } },
  }))
  check("a snippet that uses itself stops at the cycle", cycle == "A{{ $a }}", cycle)
  local classed = firstCommand(document({
    definition("tag", { text("x") }, { classes = { "badge" } }),
    { type = "paragraph", children = { use("tag", "inline") } },
  }), "markdown:internal:span")
  check("a definition's class goes on the copy", classed ~= nil and hasClass(classed, "badge"))
  local nested = flatten(document({
    { type = "list", children = { { type = "list_item", children = {
      { type = "include", children = { definition("inc", { text("Included") }) } },
    } } } },
    { type = "paragraph", children = { use("inc", "inline") } },
  }))
  check("a definition from an include in a list item resolves", nested == "Included", nested)
  local leaf = firstCommand(document({
    { type = "leaf_extension", name = "youtube", children = { text("ID") },
      attrs = { keyValues = { { "title", "Demo" } } } },
    { type = "paragraph", children = { text("After.") } },
  }), "markdown:internal:div")
  check("a leaf extension line is a block of its label", leaf ~= nil and hasClass(leaf, "ext-youtube")
    and leaf.options.title == "Demo" and flatten(leaf) == "ID", leaf and flatten(leaf))
end

-- An undefined footnote reference stopped the whole build.
do
  local tree = render("A[^gone] b.\n")
  check("an undefined footnote reference keeps its source spelling",
    firstCommand(tree, "markdown:internal:footnote") == nil and flatten(tree):find("[^gone]", 1, true) ~= nil, flatten(tree))
end

print(string.format("\n%d checks, %d failed", run, #failed))
os.exit(#failed == 0 and 0 or 1)
