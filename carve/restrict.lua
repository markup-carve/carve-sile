--- Takes out of a Carve tree what would run code or read files elsewhere.
--
-- SILE's markdown commands, which the renderer targets, run raw `sile` and
-- `sile-lua` content, hand a code block to any handler named like its language
-- (`markdown` parses it, raw Lua included; `dot` and `lilypond` start a
-- program), and call any SILE command a `custom-style` names, `\lua` too. The
-- inputter applies this to every document unless it was given `trusted=true`.

local restrict = {}

local COMMAND_FORMATS = { sile = true, ["sile-lua"] = true }

-- The commands a `custom-style` may name. Any other name must be a style.
local STYLE_COMMANDS = {
  center = true, raggedleft = true, raggedright = true, em = true, strong = true,
  underline = true, strikethrough = true, textsubscript = true, textsuperscript = true,
}

local BLOCKS = { paragraph = true, div = true, admonition = true, directive = true, leaf_extension = true, list = true }

--- Register the command that applies one custom style, and return its name.
-- It decides when it runs, since styles load after the document is parsed.
local function styleCommand (name, scope)
  local command = "carve:custom-style:" .. scope .. ":" .. name
  SILE.registerCommand(command, function (_, content)
    local styles = SILE.scratch.styles and SILE.scratch.styles.specs
    local apply = scope == "block" and "style:apply:paragraph" or "style:apply"
    if styles and styles[name] and SILE.Commands[apply] then
      SILE.call(apply, { name = name }, content)
    elseif STYLE_COMMANDS[name] and SILE.Commands[name] then
      SILE.call(name, {}, content)
    else
      SU.warn("Carve custom-style '" .. name .. "' is not a style; pass trusted=true to call it as a command")
      SILE.process(content)
    end
  end, "Custom style of a Carve document (internal)")
  return command
end

local function restrictAttributes (node)
  local attrs = node.attrs
  if type(attrs) ~= "table" or type(attrs.keyValues) ~= "table" then return end
  local kept = {}
  for _, pair in ipairs(attrs.keyValues) do
    if pair[1] == "custom-style" then
      kept[#kept + 1] = { pair[1], styleCommand(tostring(pair[2]), BLOCKS[node.type] and "block" or "inline") }
    -- SILE loads the language's module by this name.
    elseif pair[1] ~= "lang" or tostring(pair[2]):match("^%a[%w%-]*$") then
      kept[#kept + 1] = pair
    end
  end
  attrs.keyValues = kept
end

--- The file with every symlink resolved, or nil when there is none.
local function realFile (path)
  local lfs = require("lfs")
  for _ = 1, 40 do
    local directory = pl.path.dirname(path)
    local here = lfs.currentdir()
    if not lfs.chdir(directory == "" and "." or directory) then return nil end
    directory = lfs.currentdir()
    lfs.chdir(here)
    path = pl.path.join(directory, pl.path.basename(path))
    local info = lfs.symlinkattributes(path)
    if not info then return nil end
    if info.mode ~= "link" then return info.mode == "file" and path or nil end
    path = pl.path.join(directory, info.target)
  end
  return nil
end

local function realDirectory (path)
  local lfs = require("lfs")
  local here = lfs.currentdir()
  if not lfs.chdir(path) then return nil end
  local real = lfs.currentdir()
  lfs.chdir(here)
  return real
end

local function imageFile (src, options, file)
  -- An included file names its path below the include base (C2-N-007).
  local directory = file and pl.path.join(options.base, pl.path.dirname(file)) or options.directory
  local found = realFile(pl.path.isabs(src) and src or pl.path.join(directory, src))
  if not found then
    local resolved = SILE.resolveFile(src)
    found = resolved and realFile(resolved)
  end
  if not found then return nil, "was not found" end
  for _, root in ipairs(options.roots) do
    local real = realDirectory(root)
    local prefix = real == "/" and "/" or real and real .. "/"
    if prefix and found:sub(1, #prefix) == prefix then return found end
  end
  return nil, "is outside the document's directory; name another one with image_root"
end

local function restrictImage (node, options, source)
  local src = tostring(node.src)
  local file, problem = imageFile(src, options, source)
  -- SILE picks the embedder from the resolved name, so a symlink counts too.
  if src:lower():match("%.dot$") or (file and file:lower():match("%.dot$")) then
    file, problem = nil, "starts a program; pass trusted=true to draw it"
  end
  if file then
    node.src = file
    return
  end
  SU.warn("Carve image '" .. src .. "' " .. problem)
  node.type = "emphasis"
  node.children = { { type = "text", value = (node.alt and node.alt ~= "") and node.alt or "[image]" } }
end

--- A reference that resolved to nothing prints its attributes as text.
local function printsAsSource (node)
  return (node.type == "link" and node.key and not node.href) or (node.type == "image" and node.key and not node.src)
    or node.type == "footnote_ref"
end

local function restrictNode (node, options, source)
  if printsAsSource(node) then return end
  if node.type == "raw_block" or node.type == "raw_inline" then
    local format = tostring(node.format):lower()
    if COMMAND_FORMATS[format] then
      SU.warn("Carve raw " .. format .. " content is printed, not run; pass trusted=true to run it")
      node.type = node.type == "raw_block" and "code_block" or "code"
      node.attrs = nil
    end
  elseif node.type == "image" then
    restrictImage(node, options, source)
  end
  restrictAttributes(node)
  if node.type == "code_block" then
    node.attrs = node.attrs or {}
    node.attrs.keyValues = node.attrs.keyValues or {}
    -- The first of a repeated key wins.
    table.insert(node.attrs.keyValues, 1, { "render", "false" })
  end
end

--- Restrict a decoded tree in place and return it.
--
-- options.directory  what a relative image path resolves against in the document
-- options.base       what the file of an included node is named below
-- options.roots      the directories images may be read from
function restrict.tree (document, options)
  local stack = { { document } }
  while #stack > 0 do
    local entry = table.remove(stack)
    local item, file = entry[1], entry[2]
    if type(item.pos) == "table" and type(item.pos.file) == "string" then file = item.pos.file end
    if type(item.type) == "string" then restrictNode(item, options, file) end
    for key, value in pairs(item) do
      if type(value) == "table" and key ~= "pos" and key ~= "attrs" then stack[#stack + 1] = { value, file } end
    end
  end
  return document
end

return restrict
