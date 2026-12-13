--- Carve input support for SILE and resilient.sile.

local base = require("inputters.base")
local bridge = require("carve.bridge")
local Renderer = require("carve.renderer")
local restrict = require("carve.restrict")

local inputter = pl.class(base)
inputter._name = "carve"
inputter.order = 2

function inputter.appropriate (round, filename, _)
  return round == 1 and filename:lower():match("%.crv$") ~= nil
end

--- The file SILE is processing, when `doc` is still exactly its content.
-- Source handed over as a string, or rewritten on the way, has no file.
local function sourceFile (doc)
  local path = SILE.currentlyProcessingFile
  -- SILE also reads named pipes, and a pipe cannot be read a second time.
  if type(path) ~= "string" or require("lfs").attributes(path, "mode") ~= "file" then return nil end
  local handle = io.open(path, "rb")
  if not handle then return nil end
  local content = handle:read("*a")
  handle:close()
  return content == doc and path or nil
end

--- Whether the document may run code: raw SILE and Lua, renderers, commands.
function inputter:trusted ()
  return self.options.trusted == true or self.options.trusted == "true"
end

--- Where images may come from: the document's directory, the include root and
-- `image_root`, or the working directory for source without a file.
function inputter:imageOptions (source)
  local directory = source and pl.path.dirname(pl.path.abspath(source)) or require("lfs").currentdir()
  local roots = { directory }
  for _, root in ipairs({ self.options.include_root or false, self.options.image_root or false }) do
    if root then roots[#roots + 1] = root end
  end
  return { directory = directory, base = self.options.include_root or directory, roots = roots }
end

function inputter:parse (doc)
  local includes = self.options.includes
  local source = sourceFile(doc)
  local imageRoot = self.options.image_root
  if imageRoot ~= nil and not pl.path.isabs(tostring(imageRoot)) then
    SU.error("Carve image_root must be an absolute path: " .. tostring(imageRoot))
  end
  local json, err, warnings, dependencies = bridge.convert(doc, {
    converter = self.options.converter,
    source_path = source,
    include_root = self.options.include_root,
    includes = includes ~= false and includes ~= "false",
  })
  if not json then
    SU.error(err)
  end
  if warnings and not warnings:match("^%s*$") then
    SU.warn(warnings:gsub("%s+$", ""))
  end
  if SILE.makeDeps then
    for _, dependency in ipairs(dependencies or {}) do
      if dependency.resolved and type(dependency.id) == "string" then
        SILE.makeDeps:add(dependency.id)
      end
    end
  end

  local hasJson, decoder = pcall(require, "json.decode")
  if not hasJson then hasJson, decoder = pcall(require, "lunajson") end
  if not hasJson then SU.error("The Carve inputter requires luajson or lunajson") end

  local ast = decoder.decode(json)
  if not self:trusted() then restrict.tree(ast, self:imageOptions(source)) end
  local tree = Renderer(self.options):render(ast)
  tree = SU.ast.createCommand("document", { class = "markdown" }, tree)
  return { tree }
end

return inputter
