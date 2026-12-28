--- Convert the Carve 0.2 tree (AST contract 3.0) directly to SILE commands.

local luautf8 = require("lua-utf8")
local urlpolicy = require("carve.urlpolicy")
local createCommand, createStructuredCommand = SU.ast.createCommand, SU.ast.createStructuredCommand

local Renderer = pl.class()

local function pos (node)
  if not node.pos then return nil end
  return {
    lno = node.pos.startLine,
    col = node.pos.startColumn,
    pos = node.pos.startOffset,
  }
end

local function attrs (node, extraClass)
  local source = node.attrs or {}
  local out = {}
  if source.id then out.id = source.id end
  if source.classes and #source.classes > 0 then
    out.class = table.concat(source.classes, " ")
  end
  if extraClass then
    out.class = out.class and (out.class .. " " .. extraClass) or extraClass
  end
  -- C2-A-032: the pairs in written order; the first of a repeated key wins.
  for _, pair in ipairs(source.keyValues or {}) do
    if out[pair[1]] == nil then out[pair[1]] = pair[2] end
  end
  return out
end

--- The attribute block as source text, which is what an unresolved reference prints.
local function attributeSource (node)
  local source, parts = node.attrs or {}, {}
  if source.id then parts[#parts + 1] = "#" .. source.id end
  for _, class in ipairs(source.classes or {}) do parts[#parts + 1] = "." .. class end
  if node.lang then parts[#parts + 1] = ":" .. node.lang end
  for _, pair in ipairs(source.keyValues or {}) do
    local key, value = pair[1], pair[2]
    if value == "" then
      parts[#parts + 1] = key
    elseif value:find("[%s\"'\\|}]") or value:find("\194\160", 1, true) then
      parts[#parts + 1] = key .. '="' .. value:gsub('[\\"]', "\\%0") .. '"'
    else
      parts[#parts + 1] = key .. "=" .. value
    end
  end
  return #parts > 0 and "{" .. table.concat(parts, " ") .. "}" or ""
end

--- What follows the first bracket of a link or image whose key resolved to nothing.
local function referenceSource (node)
  local label = "[" .. node.key .. "]"
  if node.refForm == "shortcut" then label = "" elseif node.refForm == "collapsed" then label = "[]" end
  return label .. attributeSource(node)
end

local function asList (value)
  if value == nil then return {} end
  if type(value) ~= "table" or value.command then return { value } end
  return value
end

-- The parser carries a no-break space as U+E000, a private-use codepoint: an
-- escaped `\ `, and the indentation a line block preserves, both arrive as
-- that character rather than as U+00A0, which is published as itself. The
-- exchange format requires the resolution rather than suggesting it - a
-- consumer "MUST map U+E000 to its target's no-break space, or to an ordinary
-- space where the target has none, and MUST NOT emit it" (the AST schema, on
-- a text node's value).
--
-- SILE has a no-break space, so the first branch applies: it honors U+00A0,
-- hyphenating a word rather than breaking the line at one. Left alone the
-- sentinel is not dropped either - SILE draws the font's .notdef box for it,
-- so `Escaped\ space` typesets as "Escaped[]space". That puts this target
-- alongside the engine's HTML and Markdown output rather than alongside its
-- terminal targets, which flatten the sentinel to an ordinary space because a
-- terminal has nowhere to put the no-break property.
local NBSP_SENTINEL = "\238\128\128" -- U+E000
local NBSP = "\194\160" -- U+00A0

--- Resolve the sentinel in a string the renderer is about to typeset.
-- Applied where the engine's own HTML target escapes the value - text, code
-- spans, code blocks, literal inlines - and deliberately not to raw blocks and
-- raw inlines, which that target passes through byte for byte.
local function resolveNbsp (value)
  if type(value) ~= "string" then return value end
  return (value:gsub(NBSP_SENTINEL, NBSP))
end

-- data/limits.json `snippet_depth` and `snippet_nodes` (C2-N-093).
local SNIPPET_DEPTH, SNIPPET_NODES = 16, 100000

-- C2-H-201: the bytes that snippet copies may add to one document, a fixed
-- number or a multiple of its source, whichever is more. Cross-reference texts
-- get as much again: the tree does not tell what the engine left them.
local DERIVED_TEXT_BYTES, DERIVED_TEXT_FACTOR = 1000000, 8

-- How many documents this SILE run rendered. SILE keeps one list of labels for
-- a master document and all the files it includes.
local documentCount = 0

function Renderer:_init (options)
  self.shiftHeadings = SU.cast("integer", options.shift_headings or 0)
  self.scopes = {}
  self.notes = {}
  self.noteIds = {}
  self.snippets = {}
  self.snippetStack = {}
  self.snippetCopies = {}
  -- What the copies in the document may add, and those in the text of targets.
  self.copyBudget = { nodes = SNIPPET_NODES, bytes = DERIVED_TEXT_BYTES }
  self.targetBudget = { nodes = SNIPPET_NODES, bytes = DERIVED_TEXT_BYTES }
  self.referenceBudget = DERIVED_TEXT_BYTES
end

-- Blocks no include stands inside, which the registry does not enter.
local HOLDS_NO_INCLUDE = {
  paragraph = true, heading = true, code_block = true, comment = true, raw_block = true,
  thematic_break = true, line_block = true, snippet_use = true, cell_paragraph = true,
  link_reference_definition = true, abbreviation_def = true, citation_definition = true,
  frontmatter = true,
}

-- C2-N-090: the first definition of a name wins, in document order, those of
-- an expanded include too, wherever the include stands (`- {{ a.crv }}`).
function Renderer:collectSnippets (nodes, scope)
  for _, node in ipairs(nodes or {}) do
    if node.type == "snippet_definition" then
      if self.snippets[node.name] == nil then
        self.snippets[node.name] = node
        self.scopes[node] = scope
      end
    elseif not HOLDS_NO_INCLUDE[node.type] then
      local inner = node.type == "include" and node.children and self:fileScope(node, scope) or scope
      self:collectSnippets(node.children, inner)
    end
  end
end

--- The scope of the document or of an expanded include: the footnotes that file
-- defines, the first of a repeated label, and the scope of the including file.
function Renderer:fileScope (file, outer)
  local scope = self.scopes[file]
  if scope then return scope end
  scope = { outer = outer, footnotes = {} }
  self.scopes[file] = scope
  for _, node in ipairs(file.children or {}) do
    if node.type == "footnote" then
      self.scopes[node] = scope
      if scope.footnotes[node.key] == nil then scope.footnotes[node.key] = node end
    end
  end
  return scope
end

function Renderer:childrenInScope (node, scope)
  local outer = self.scope
  self.scope = scope or outer
  local content = self:children(node)
  self.scope = outer
  return content
end

function Renderer:render (document)
  if type(document) ~= "table" or document.type ~= "document" then
    SU.error("Carve parser output is not a Carve document tree")
  end
  self.document = document
  documentCount = documentCount + 1
  self.notePrefix = "footnote:" .. documentCount .. ":"
  self.referenceBudget = math.max(DERIVED_TEXT_BYTES, DERIVED_TEXT_FACTOR * (document.srcByteLength or 0))
  self.copyBudget.bytes = self.referenceBudget
  self.targetBudget.bytes = self.referenceBudget
  local scope = self:fileScope(document)
  self:collectSnippets(document.children, scope)
  return self:childrenInScope(document, scope)
end

function Renderer:children (node, field)
  -- Adjacent strings are joined once, when the run ends.
  local output, run = {}, {}
  for _, child in ipairs(node[field or "children"] or {}) do
    local rendered = self:node(child)
    if type(rendered) == "string" then
      run[#run + 1] = rendered
    elseif rendered ~= nil then
      if #run > 0 then output[#output + 1], run = table.concat(run), {} end
      output[#output + 1] = rendered
    end
  end
  if #run > 0 then output[#output + 1] = table.concat(run) end
  if #output == 1 then return output[1] end
  return output
end

-- An unknown type degrades to its content with a warning rather than aborting
-- the document: a newer engine or an extension can add types at any time.
function Renderer:unsupported (node)
  SU.warn("Carve AST node type '" .. tostring(node.type) .. "' is not supported; rendering its content as plain text")
  if type(node.fallback) == "table" and #node.fallback > 0 then return self:children(node, "fallback") end
  for _, field in ipairs({ "children" }) do
    if type(node[field]) == "table" then return self:children(node, field) end
  end
  if type(node.pairs) == "table" then
    local output = {}
    for _, pair in ipairs(node.pairs) do output[#output + 1] = self:children(pair, "base") end
    return output
  end
  if type(node.value) == "string" then return resolveNbsp(node.value) end
  return nil
end

-- 0.2 has no figure node: a caption belongs to the block it describes. That of
-- an expanded include stands on its child already (C2-N-073).
local function isCaptioned (node)
  return node.caption ~= nil and not (node.type == "include" and node.children)
end

function Renderer:node (node)
  if isCaptioned(node) and node.type ~= "table" and node.type ~= "figure_group" then return self:captioned(node) end
  local handler = self[node.type]
  if not handler then return self:unsupported(node) end
  return handler(self, node)
end

function Renderer:document (node) return self:children(node) end
function Renderer:text (node) return resolveNbsp(node.value) end
function Renderer:soft_break (_) return " " end
function Renderer:hard_break (_) return createCommand("markdown:internal:hardbreak") end

-- Its own node since carve 0.1.8; before that an escaped space arrived as the
-- U+E000 sentinel inside a text node, which resolveNbsp still handles. The
-- command is resilient's own, so the space honors its fixednbsp setting rather
-- than being a bare U+00A0 in the text run.
function Renderer:non_breaking_space (node)
  return createCommand("markdown:internal:nbsp", attrs(node), nil, pos(node))
end
function Renderer:comment (_) return nil end
function Renderer:frontmatter (_) return nil end
function Renderer:link_reference_definition (_) return nil end
function Renderer:snippet_definition (_) return nil end
function Renderer:abbreviation_def (_) return nil end

function Renderer:paragraph (node)
  local content = self:children(node)
  local options = attrs(node)
  if next(options) then
    return createCommand("markdown:internal:div", options, content, pos(node))
  end
  return createCommand("markdown:internal:paragraph", {}, content, pos(node))
end

function Renderer:heading (node)
  local options = attrs(node)
  if not options.id and node.generatedId then options.id = node.generatedId end
  options.level = node.level + self.shiftHeadings
  return createCommand("markdown:internal:header", options, self:children(node), pos(node))
end

-- `{.page-break}` on `***` is the page-break convention (carve#6793).
function Renderer:thematic_break (node)
  for _, class in ipairs((node.attrs or {}).classes or {}) do
    if class == "page-break" then return createCommand("eject", {}, nil, pos(node)) end
  end
  return createCommand("markdown:internal:thematicbreak", attrs(node), nil, pos(node))
end

function Renderer:block_quote (node)
  return createCommand("blockquote", attrs(node), self:children(node), pos(node))
end

--- The blocks of a container below its title and its bracket label.
function Renderer:titledContent (node)
  local content = {}
  local function heading (class, text)
    content[#content + 1] = createCommand("markdown:internal:paragraph", { class = class }, text, pos(node))
  end
  if node.title and #node.title > 0 then heading("admonition-title", self:children(node, "title")) end
  if node.groupLabel and node.groupLabel ~= "" then heading("div-label", node.groupLabel) end
  if #content == 0 then return self:children(node) end
  for _, block in ipairs(asList(self:children(node))) do content[#content + 1] = block end
  return content
end

function Renderer:div (node)
  return createCommand("markdown:internal:div", attrs(node), self:titledContent(node), pos(node))
end

function Renderer:admonition (node)
  return createCommand("markdown:internal:div", attrs(node, "admonition " .. node.kind), self:titledContent(node), pos(node))
end

-- A generated-content opener (`::: toc`, `::: footnotes`, `::: index` and the
-- rest). Its own node since carve 0.1.8, where it split off from `admonition`.
-- Nothing here generates the region: this target has no toc builder to hand it
-- to, so it degrades the way the engine's own HTML target degrades a container
-- whose kind it does not draw a callout for, to a div carrying the kind. The
-- blocks written inside the opener are usually none, and are kept where they
-- stand rather than dropped.
function Renderer:directive (node)
  return createCommand("markdown:internal:div", attrs(node, node.kind), self:titledContent(node), pos(node))
end

function Renderer:code_block (node)
  local options = attrs(node, node.syntax)
  return createCommand("markdown:internal:codeblock", options, resolveNbsp(node.value), pos(node))
end

function Renderer:raw_block (node)
  return createCommand("markdown:internal:rawblock", { format = node.format }, node.value, pos(node))
end

function Renderer:list (node)
  local content = asList(self:children(node))
  local marker = node.marker or {}
  local list
  if marker.kind == "ordered" then
    list = createStructuredCommand("enumerate", { start = marker.start or 1 }, content, pos(node))
  else
    list = createStructuredCommand("itemize", {}, content, pos(node))
  end
  -- The list commands read no attributes.
  local options = attrs(node)
  return next(options) and createCommand("markdown:internal:div", options, list, pos(node)) or list
end

function Renderer:list_item (node)
  local bullet
  if node.task then bullet = node.task.mark == "x" and "☑" or "☐" end
  return createCommand("item", { bullet = bullet }, self:children(node), pos(node))
end

--- The rows of a table, in order: the head, body and foot groups hold them.
local function tableRows (node)
  local rows, headRows = {}, 0
  for _, group in ipairs(node.children or {}) do
    for _, row in ipairs(group.children or {}) do
      if row.type == "table_row" then
        rows[#rows + 1] = row
        if group.type == "table_head" then headRows = headRows + 1 end
      end
    end
  end
  return rows, headRows
end

--- The share of the line each column takes. A column without a width of its own
-- gets an equal part of what the others leave; widths beyond the line shrink to it.
local function columnShares (columns, count)
  local shares, declared, open = {}, 0, count
  for i = 1, count do
    shares[i] = columns[i] and columns[i].width
    if shares[i] then declared, open = declared + shares[i], open - 1 end
  end
  -- 0.7 + 0.2 + 0.1 is just under 1, which leaves no room either.
  local rest = declared < 1 - 1e-6 and (1 - declared) / open or 1 / count
  local total = 0
  for i = 1, count do
    shares[i] = shares[i] or rest
    total = total + shares[i]
  end
  for i = 1, count do shares[i] = shares[i] / math.max(total, 1) end
  return shares
end

--- A caption node holds blocks; SILE's caption takes the inline content.
function Renderer:captionContent (caption)
  local content = {}
  for index, block in ipairs(caption.children or {}) do
    if index > 1 then content[#content + 1] = " " end
    local rendered = (block.type == "paragraph") and self:children(block) or self:node(block)
    for _, item in ipairs(asList(rendered)) do content[#content + 1] = item end
  end
  return content
end

function Renderer:table (node, extraClass)
  local rows, headRows = tableRows(node)
  local columns = node.columns or {}
  local count = #columns
  for _, row in ipairs(rows) do count = math.max(count, #(row.children or {})) end
  local widths = columnShares(columns, math.max(count, 1))
  for i, share in ipairs(widths) do widths[i] = string.format("%.5f%%lw", 99.9 * share) end
  -- The engine publishes each origin's resolved colspan/rowspan; a marker no
  -- origin covers is blocked and stays an ordinary cell. ptable spans columns
  -- only, so a position covered from above keeps an empty cell per strip.
  local covered = {}
  for r, row in ipairs(rows) do
    for c, cell in ipairs(row.children or {}) do
      if cell.span == nil then
        local cols, rowsDown = cell.colspan or 1, cell.rowspan or 1
        for dr = 0, rowsDown - 1 do
          for dc = 0, cols - 1 do
            if dr > 0 or dc > 0 then
              covered[(r + dr) .. ":" .. (c + dc)] = { above = dr > 0, first = dc == 0, cols = cols }
            end
          end
        end
      end
    end
  end
  local content = {}
  for r, row in ipairs(rows) do
    local cells = {}
    for c, cell in ipairs(row.children or {}) do
      local cover = cell.span ~= nil and covered[r .. ":" .. c] or nil
      if not cover then
        cells[#cells + 1] = self:table_cell(cell, columns[c])
      elseif cover.above and cover.first then
        cells[#cells + 1] = createStructuredCommand("cell", { span = cover.cols > 1 and cover.cols or nil }, {}, pos(cell))
      end
    end
    content[#content + 1] = createStructuredCommand("row", {}, cells, pos(row))
  end
  local tableNode = createStructuredCommand("ptable", {
    cols = table.concat(widths, " "),
    header = headRows > 0,
  }, content, pos(node))
  local wrapped = { tableNode }
  if node.caption then
    wrapped[#wrapped + 1] = createCommand("caption", {}, self:captionContent(node.caption), pos(node))
  end
  return createStructuredCommand("markdown:internal:captioned-table", attrs(node, extraClass), wrapped, pos(node))
end

function Renderer:table_row (node)
  local content = {}
  for _, cell in ipairs(node.children or {}) do content[#content + 1] = self:node(cell) end
  return createStructuredCommand("row", {}, content, pos(node))
end

function Renderer:cell_paragraph (node) return self:children(node) end

-- A cell's own alignment wins over that of its column (C2-B-213).
function Renderer:table_cell (node, column)
  local options = { halign = node.align or (column and (column.resolvedAlign or column.align)) }
  if node.span == nil and (node.colspan or 1) > 1 then options.span = node.colspan end
  return createStructuredCommand("cell", options, self:children(node), pos(node))
end

local function inlineCommand (command, class)
  return function (self, node)
    local content = self:children(node)
    if class then return createCommand("markdown:internal:span", attrs(node, class), content, pos(node)) end
    local options = attrs(node)
    if next(options) then content = createCommand("markdown:internal:span", options, content, pos(node)) end
    return createCommand(command, {}, content, pos(node))
  end
end

Renderer.emphasis = inlineCommand("em")
Renderer.strong = inlineCommand("strong")
Renderer.underline = inlineCommand(nil, "underline")
Renderer.strike = inlineCommand(nil, "strike")
Renderer.highlight = inlineCommand(nil, "mark")
Renderer.insert = inlineCommand(nil, "inserted")
Renderer.delete = inlineCommand(nil, "deleted")

function Renderer:span (node)
  return createCommand("markdown:internal:span", attrs(node), self:children(node), pos(node))
end

function Renderer:subscript (node) return createCommand("textsubscript", {}, self:children(node), pos(node)) end
function Renderer:superscript (node) return createCommand("textsuperscript", {}, self:children(node), pos(node)) end
function Renderer:code (node) return createCommand("code", attrs(node), resolveNbsp(node.value), pos(node)) end
function Renderer:literal_inline (node) return createCommand("code", attrs(node), resolveNbsp(node.value), pos(node)) end

--- The children of a link, whose note marks go to the list `linkNotes`, or of a
-- note, which stands outside any link and has no such list.
function Renderer:childrenWithin (node, linkNotes, scope)
  local outer = self.linkNotes
  self.linkNotes = linkNotes
  local content = self:childrenInScope(node, scope or self.scope)
  self.linkNotes = outer
  return content
end

--- A note mark at its place, or held back until the link around it ends (C2-H-088).
function Renderer:noteMark (mark)
  if not self.linkNotes then return mark end
  self.linkNotes[#self.linkNotes + 1] = mark
  return nil
end

--- The target of a link, empty where the URL policy denies it (C2-H-160).
local function linkTarget (href)
  local denied = urlpolicy.deniedScheme(href)
  if not denied then return href end
  SU.warn("Carve link target with the scheme '" .. denied .. "' was blanked")
  return ""
end

local SHOWN_WITHOUT_TEXT = {
  ["markdown:internal:image"] = true, ["markdown:internal:symbol"] = true, ["markdown:internal:nbsp"] = true,
}

--- Whether rendered content holds anything that a link could show.
local function showsContent (content)
  if type(content) ~= "table" then return content ~= nil and content ~= "" end
  if SHOWN_WITHOUT_TEXT[content.command] then return true end
  for _, item in ipairs(content) do
    if showsContent(item) then return true end
  end
  return false
end

-- A reference that resolved to nothing keeps its source spelling (C2-I-085).
function Renderer:link (node)
  if node.key and not node.href then
    local content = { "[" }
    for _, item in ipairs(asList(self:children(node))) do content[#content + 1] = item end
    content[#content + 1] = "]" .. referenceSource(node)
    return content
  end
  -- The text of a link holds no link of its own, as in the HTML.
  if self.linkNotes then return self:children(node) end
  local options = attrs(node)
  options.src = linkTarget(node.href or "")
  if node.tooltip then options.title = node.tooltip end
  local notes = {}
  local content = self:childrenWithin(node, notes)
  if #notes == 0 then return createCommand("markdown:internal:link", options, content, pos(node)) end
  local command = "markdown:internal:link"
  if showsContent(content) then
    -- Resilient takes a lone command without text, such as an image, for an
    -- empty link and drops it. Two items always count as content.
    content = { content, "" }
  else
    -- An empty link to an id would print the number of its target.
    if options.src ~= "" then SU.warn("Carve link to '" .. options.src .. "' holds only a note and is not clickable") end
    command, options.src = "markdown:internal:span", nil
  end
  table.insert(notes, 1, createCommand(command, options, content, pos(node)))
  return notes
end

function Renderer:autolink (node)
  if self.linkNotes then return node.text or node.href end
  local options = attrs(node)
  options.src = linkTarget(node.href)
  return createCommand("markdown:internal:link", options, { node.text or node.href }, pos(node))
end

-- Inline types that add nothing to the text a cross-reference takes over.
local SILENT = {
  footnote_ref = true, inline_footnote = true, xref = true, symbol = true, raw_inline = true,
  critic_comment = true, comment = true, citation_group = true,
}

local function snippetSource (node)
  return "{{ $" .. tostring(node.name) .. " }}"
end

--- Inline nodes as plain text; `symbols` also spells symbols, as a caption label does.
function Renderer:plainText (nodes, symbols)
  local out = {}
  for _, node in ipairs(nodes or {}) do
    local kind, text = node.type, nil
    if kind == "text" or kind == "code" or kind == "math" or kind == "literal_inline" then text = node.value
    elseif kind == "non_breaking_space" then text = NBSP
    elseif kind == "soft_break" or kind == "hard_break" then text = " "
    elseif kind == "smart_punctuation" then text = node.glyph or node.value
    elseif kind == "abbreviation" then text = node.key
    elseif kind == "mention" then text = "@" .. node.target
    elseif kind == "tag" then text = "#" .. node.name
    elseif kind == "autolink" then text = node.text or node.href
    elseif kind == "image" then text = node.alt
    elseif kind == "caption_number" then text = node.n and tostring(node.n)
    elseif kind == "symbol" and symbols then text = ":" .. node.name .. ":"
    elseif kind == "snippet_use" then
      text = self:withSnippetCopy(node, self.targetBudget, function (copy) return self:plainText(copy.children, symbols) end)
        or snippetSource(node)
    elseif not SILENT[kind] and not (kind == "inline_extension" and node.name == "index") then
      text = self:plainText(node.children, symbols)
    end
    out[#out + 1] = text
  end
  return resolveNbsp(table.concat(out))
end

--- What opens a caption (`Figure 1`) as nodes and a number, or nil without a number.
local function captionLabel (caption)
  for _, block in ipairs(caption.children or {}) do
    local before = {}
    for _, child in ipairs(block.type == "paragraph" and block.children or {}) do
      if child.type == "caption_number" then return child.n and before, child.n end
      before[#before + 1] = child
    end
  end
  return nil
end

--- The letter of a panel: a to z, then aa.
local function panelLetter (index)
  local letters = ""
  while index > 0 do
    letters = string.char(97 + (index - 1) % 26) .. letters
    index = math.floor((index - 1) / 26)
  end
  return letters
end

--- An id in the form that references are compared in (NFC).
local function normalized (id)
  return id:find("[\128-\255]") and luautf8.normalize_nfc(id) or id
end

--- Collect what a cross-reference to each heading and numbered caption shows
-- (C2-H-096). `notes` gets the footnotes, which come after the text.
local function collectTargets (nodes, headings, captions, notes, inNote)
  local function add (targets, id, shown, panel)
    if not id then return end
    local key = normalized(id)
    if targets[key] == nil then targets[key] = { id = id, shown = shown, panel = panel, inNote = inNote } end
  end
  for _, node in ipairs(nodes or {}) do
    local id = node.attrs and node.attrs.id
    local label, number
    if node.caption then label, number = captionLabel(node.caption) end
    if node.type == "heading" then
      add(headings, id or node.generatedId, { label = node.children })
    elseif label then
      -- The panels of a figure share the label of its caption.
      local shown = { label = label, number = number }
      add(captions, id, shown)
      local panels = 0
      for _, child in ipairs(node.type == "figure_group" and node.children or {}) do
        if child.type == "table" or (child.caption and child.type ~= "figure_group") then
          panels = panels + 1
          add(captions, child.attrs and child.attrs.id, shown, panels)
        end
      end
    end
    if node.type == "footnote" then
      notes[#notes + 1] = node
    elseif not HOLDS_NO_INCLUDE[node.type] then
      collectTargets(node.children, headings, captions, notes, inNote)
    end
  end
end

--- The heading or numbered caption with an id.
function Renderer:target (id)
  if not self.headings then
    self.headings, self.captions = {}, {}
    local notes = {}
    collectTargets(self.document and self.document.children, self.headings, self.captions, notes, false)
    for _, note in ipairs(notes) do collectTargets(note.children, self.headings, self.captions, {}, true) end
  end
  local key = normalized(id)
  return self.headings[key] or self.captions[key]
end

function Renderer:targetText (id)
  local target = self:target(id)
  if not target then return nil end
  local shown = target.shown
  if not shown.text then
    -- The target may use the very snippet that holds the reference.
    local stack = self.snippetStack
    self.snippetStack = {}
    shown.text = self:plainText(shown.label, shown.number ~= nil)
    self.snippetStack = stack
    if shown.number then
      local label = shown.text:gsub("%s+$", "")
      shown.text = (label == "" and "" or label .. " ") .. shown.number
    end
  end
  local letter = target.panel and panelLetter(target.panel) or ""
  local bytes = #shown.text + #letter
  if bytes > self.referenceBudget then return nil end
  self.referenceBudget = self.referenceBudget - bytes
  return shown.text .. letter
end

-- A cross-reference (`</#id>`); without `href` the name resolved to nothing,
-- and it is written as its source text, as the HTML writer does. The parser
-- resolves none inside a snippet. The tree does not tell whether a note is
-- typeset, so a target in one stays unresolved there.
function Renderer:xref (node)
  if node.namespace == "footnote" then return self:footnote_ref(node) end
  local href = node.href
  if not href and #self.snippetStack > 0 then
    local target = self:target(node.key)
    href = target and not target.inNote and "#" .. target.id
  end
  if not href then return "</#" .. node.key .. ">" end
  local text = self:targetText(href:sub(2)) or node.key
  if self.linkNotes then return text end
  local options = attrs(node)
  options.src = href
  return createCommand("markdown:internal:link", options, { text }, pos(node))
end

function Renderer:image (node)
  if node.key and not node.src then return "![" .. (node.alt or "") .. "]" .. referenceSource(node) end
  local options = attrs(node)
  options.src = node.src
  if node.tooltip then options.title = node.tooltip end
  return createCommand("markdown:internal:image", options, { node.alt }, pos(node))
end

function Renderer:raw_inline (node)
  return createCommand("markdown:internal:rawinline", { format = node.format }, node.value, pos(node))
end

function Renderer:math (node)
  return createCommand("markdown:internal:math", { mode = node.display and "display" or "text" }, { node.value }, pos(node))
end

--- The definition a label names: in the file of the reference, then outward (C2-N-055).
function Renderer:footnoteDefinition (label)
  local scope = self.scope
  while scope do
    if scope.footnotes[label] then return scope.footnotes[label] end
    scope = scope.outer
  end
  return nil
end

-- The first reference typesets the note; each later one repeats its number as
-- a link (C2-H-087), also a reference inside the note itself. The class numbers
-- the notes, so the number comes from the label Resilient sets in the note: a
-- link without content prints what its label stands for.
function Renderer:footnote_ref (node)
  local label = node.key
  local definition = self:footnoteDefinition(label)
  -- An undefined reference keeps its source spelling, as the HTML writer does.
  if not definition then
    SU.warn("Carve footnote '" .. tostring(label) .. "' has no definition")
    return "[^" .. tostring(label) .. "]" .. attributeSource(node)
  end
  local id = self.notes[definition]
  if id then
    local link = createCommand("markdown:internal:link", { src = "#" .. id }, nil, pos(node))
    return self:noteMark(createCommand("textsuperscript", {}, link, pos(node)))
  end
  -- No id that an author writes, in any file of a master document, holds a line break.
  id = (self.notePrefix or "footnote:") .. label .. "\n"
  -- Two included files may use the same label for two notes.
  while self.noteIds[id] do id = id .. "+" end
  self.noteIds[id] = true
  self.notes[definition] = id
  local content = self:childrenWithin(definition, nil, self.scopes[definition])
  return self:noteMark(createCommand("markdown:internal:footnote", { id = id }, content, pos(node)))
end

function Renderer:inline_footnote (node)
  local content = self:childrenWithin(node, nil)
  return self:noteMark(createCommand("markdown:internal:footnote", {}, content, pos(node)))
end

function Renderer:footnote (_) return nil end
function Renderer:line_block (node) return createStructuredCommand("markdown:internal:lineblock", attrs(node), asList(self:children(node)), pos(node)) end
function Renderer:line (node) return createCommand("markdown:internal:paragraph", {}, self:children(node), pos(node)) end
function Renderer:definition_list (node) return createCommand("markdown:internal:paragraph", attrs(node), self:children(node), pos(node)) end
function Renderer:section (node) return self:children(node) end

local INCLUDE_OPTIONS = { "code", "lines", "region", "rows", "cols", "shift" }

local function quoted (value)
  return '"' .. value:gsub('[\\"]', "\\%0") .. '"'
end

--- An include directive in its canonical spelling (C2-W-058).
local function includeSource (node)
  local bare = node.path ~= "" and not node.path:find('[ #@}"]') and not node.path:find("“", 1, true)
  local parts = { "{{", bare and node.path or quoted(node.path) }
  if node.section then parts[#parts + 1] = "#" .. node.section end
  for _, name in ipairs(INCLUDE_OPTIONS) do
    local value = (node.options or {})[name]
    if type(value) == "table" then
      local names = {}
      for i, item in ipairs(value) do names[i] = item:gsub('[\\",]', "\\%0") end
      parts[#parts + 1] = "@" .. name .. ':"' .. table.concat(names, ",") .. '"'
    elseif value == true or value == "" then
      parts[#parts + 1] = "@" .. name
    elseif value ~= nil then
      value = tostring(value)
      parts[#parts + 1] = "@" .. name .. ":" .. ((value:find("^[\"']") or value:find("[@} \t]")) and quoted(value) or value)
    end
  end
  for _, entry in ipairs(node.invalid or {}) do parts[#parts + 1] = entry end
  parts[#parts + 1] = "}}"
  return table.concat(parts, " ")
end

-- An expanded include stands for its blocks; an unexpanded one is the
-- directive as text, as the HTML writer renders it (C2-N-070).
function Renderer:include (node)
  if node.children then return self:childrenInScope(node, self:fileScope(node, self.scope)) end
  return createCommand("markdown:internal:paragraph", {}, includeSource(node), pos(node))
end
function Renderer:definition_term (node) return createCommand("term", attrs(node), self:children(node), pos(node)) end
function Renderer:definition_description (node) return createCommand("definition", attrs(node), self:children(node), pos(node)) end

--- A captioned block (0.2 has no figure node): an image paragraph is the
-- figure's image, any other block is rendered and captioned as it stands.
function Renderer:captioned (node, extraClass)
  local target
  if node.type == "paragraph" and node.role == "image" then
    target = self:children(node)
  else
    local copy = {}
    for key, value in pairs(node) do copy[key] = value end
    copy.caption = nil
    target = self:node(copy)
  end
  local content = asList(target)
  content[#content + 1] = createCommand("caption", {}, self:captionContent(node.caption), pos(node))
  return createStructuredCommand("markdown:internal:captioned-figure", attrs(node, extraClass), content, pos(node))
end

-- A composite figure (PART 9 section 4c): one figure of ordered panels under
-- a single caption. The panels are the captioned children (an image
-- paragraph or a table with a caption); every other child is stray group
-- content preserved in place between the panels.
--
-- The group is ONE numbering unit. Resilient numbers every captioned figure
-- and table it typesets and files each into the list of figures or tables, so
-- left alone a two-panel group would consume three numbers and three list
-- entries. The panels therefore carry `unnumbered` and `notoc`, the two
-- classes `markdown:internal:captioned-figure` and `-table` already read: the
-- group takes the only number, the list of figures gains one entry per group,
-- and each panel still keeps its own caption. A figure nested DEEPER than a
-- direct child - inside a note, a div, or stray paragraph content - is not a
-- panel and keeps its own number, which is also the engine's rule.
--
-- Resilient's captioned elements are not floats (its book class says so of
-- itself), and no layer below acts on a `columns-N` class, so the group
-- typesets as the contract's degradation floor: a vertical stack of panels
-- with their captions in source order, group caption last. The class stays on
-- the emitted options untouched - a hint decides arrangement, never content,
-- and the day Resilient grows a float or column mechanism it is still there.
local PANEL_CLASS = "unnumbered notoc"

function Renderer:figure_group (node)
  local content = {}
  for _, child in ipairs(node.children or {}) do
    local rendered
    if child.type == "table" then
      rendered = self:table(child, PANEL_CLASS)
    elseif isCaptioned(child) then
      rendered = self:captioned(child, PANEL_CLASS)
    else
      rendered = self:node(child)
    end
    if rendered ~= nil then content[#content + 1] = rendered end
  end
  -- Absent means uncaptioned, not empty: without a caption child, Resilient's
  -- captioned-figure numbers nothing and files nothing, which matches the
  -- engine - a group with no caption draws no number for itself or its panels.
  if node.caption then
    content[#content + 1] = createCommand("caption", {}, self:captionContent(node.caption), pos(node))
  end
  return createStructuredCommand("markdown:internal:captioned-figure", attrs(node), content, pos(node))
end

function Renderer:citation_group (node)
  SU.warn("Carve citation group rendered as literal citation text")
  return createCommand("markdown:internal:span", attrs(node, "citation"), node.raw, pos(node))
end
function Renderer:smart_punctuation (node) return node.glyph or node.value end
function Renderer:caption_number (node) return tostring(node.n or "#") end
function Renderer:critic_comment (node) return createCommand("markdown:internal:span", { class = "critic-comment" }, node.value, pos(node)) end
function Renderer:mention (node) return createCommand("markdown:internal:span", attrs(node, "mention"), "@" .. node.target, pos(node)) end
function Renderer:tag (node) return createCommand("markdown:internal:span", attrs(node, "tag"), "#" .. node.name, pos(node)) end
function Renderer:symbol (node) return createCommand("markdown:internal:symbol", { _symbol_ = node.name }, nil, pos(node)) end
function Renderer:abbreviation (node) return createCommand("markdown:internal:span", { title = node.expansion }, node.key, pos(node)) end
-- An inline extension carries its content as an array of nodes, so it needs
-- converting like any other children list. Handed to createCommand as-is, the
-- records reach SILE.process, which drops the content on the floor. One with
-- no children prints the fallback it promised (C2-X-023).
function Renderer:inline_extension (node)
  local field = (node.children and #node.children > 0 or not node.fallback) and "children" or "fallback"
  return createCommand("markdown:internal:span", attrs(node, "extension " .. node.name), self:children(node, field), pos(node))
end

-- C2-N-094: a node of a copy costs this much and the bytes of its strings.
local NODE_COST = 32

-- What the parser resolved rather than read; it is no part of the cost.
local RESOLVED_FIELDS = { pos = true, segments = true, number = true, n = true, expansion = true }

local function textBytes (value)
  if type(value) == "string" then return #value end
  local bytes = 0
  for _, item in pairs(type(value) == "table" and value or {}) do bytes = bytes + textBytes(item) end
  return bytes
end

--- Copy nodes without their ids, which would repeat with every use (C2-N-092).
-- Returns the copy, its number of nodes and the bytes of its strings.
local function copyNodes (nodes)
  local copies, count, bytes = {}, 0, 0
  for i, node in ipairs(nodes or {}) do
    local copy = {}
    count = count + 1
    for field, value in pairs(node) do
      if field == "attrs" then
        copy.attrs = { classes = value.classes, keyValues = value.keyValues }
        bytes = bytes + textBytes(copy.attrs)
      elseif type(value) == "table" and type(value[1]) == "table" and value[1].type then
        local innerCount, innerBytes
        copy[field], innerCount, innerBytes = copyNodes(value)
        count, bytes = count + innerCount, bytes + innerBytes
      else
        copy[field] = value
        local resolved = RESOLVED_FIELDS[field] or ((field == "href" or field == "src" or field == "tooltip") and node.key)
        if not resolved then bytes = bytes + textBytes(value) end
      end
    end
    copies[i] = copy
  end
  return copies, count, bytes
end

--- The copy of a definition that every use of it renders.
function Renderer:snippetCopy (definition)
  local copy = self.snippetCopies[definition]
  if not copy then
    copy = {}
    copy.children, copy.count, copy.bytes = copyNodes(definition.children)
    self.snippetCopies[definition] = copy
  end
  return copy
end

--- Whether the document's limits leave room for one more copy (C2-N-093, C2-N-094).
local function admitCopy (use, definition, copy, budget)
  local count, bytes = copy.count, copy.bytes
  if use.mode == "block" or definition.attrs then
    count = count + 1
    bytes = bytes + #(use.mode == "block" and "paragraph" or "span") + textBytes(definition.attrs)
  end
  local cost = NODE_COST * count + bytes
  if count > budget.nodes or cost > budget.bytes then return false end
  budget.nodes = budget.nodes - count
  budget.bytes = budget.bytes - cost
  return true
end

--- What `read` makes of the copy and its definition, or nil where the use
-- cannot be expanded.
function Renderer:withSnippetCopy (use, budget, read)
  local definition = self.snippets[use.name]
  if not definition or #self.snippetStack >= SNIPPET_DEPTH then return nil end
  for _, open in ipairs(self.snippetStack) do
    if open == definition then return nil end
  end
  local copy = self:snippetCopy(definition)
  if not admitCopy(use, definition, copy, budget) then return nil end
  table.insert(self.snippetStack, definition)
  local result = read(copy, definition)
  table.remove(self.snippetStack)
  return result
end

-- The tree keeps the use; its copy exists only in the render view, which
-- `carve ast` does not print, so the copy is made here (C2-N-091, C2-N-093).
-- A use that cannot be expanded is its source spelling, a block use a
-- paragraph of it. The definition's attributes go on the span or paragraph.
function Renderer:snippet_use (node)
  local options = {}
  local content = self:withSnippetCopy(node, self.copyBudget, function (copy, definition)
    options = attrs(definition)
    return self:childrenInScope(copy, self.scopes[definition])
  end)
  if not content then
    content = snippetSource(node)
    SU.warn("Carve snippet use " .. content .. " was not expanded")
  end
  if node.mode == "block" then
    local command = next(options) and "markdown:internal:div" or "markdown:internal:paragraph"
    return createCommand(command, options, content, pos(node))
  end
  if next(options) then return createCommand("markdown:internal:span", options, content, pos(node)) end
  return content
end

-- A leaf extension line with no renderer is its label as a block (C2-H-218).
function Renderer:leaf_extension (node)
  return createCommand("markdown:internal:div", attrs(node, "ext-" .. node.name), self:children(node), pos(node))
end

return Renderer
