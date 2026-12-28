--- The engine's default URL policy, by which the HTML output blanks a link target.

local luautf8 = require("lua-utf8")

local urlpolicy = {}

-- The `default` of `urlPolicy` in the engine's data/options.json (C2-H-128).
local DENIED_SCHEMES = {
  javascript = true, vbscript = true, data = true, file = true, shell = true, jar = true,
  vscode = true, ["vscode-insiders"] = true, ["search-ms"] = true,
  ["ms-msdt"] = true, ["ms-office"] = true, ["ms-word"] = true, ["ms-excel"] = true,
  ["ms-powerpoint"] = true, ["ms-access"] = true, ["ms-visio"] = true, ["ms-project"] = true,
  ["ms-publisher"] = true, ["ms-infopath"] = true, ["ms-spd"] = true, ["ms-search"] = true,
  ["ms-cxh"] = true, ["ms-cxh-full"] = true,
}

-- `probe_removes` of data/url-policy.json: the characters a scheme is read
-- without, so that `java` U+0001 `script:` counts as `javascript:`.
local REMOVED = {}
for _, range in ipairs({
  { 0x0000, 0x0020 }, { 0x007F, 0x00A0 }, { 0x1680, 0x1680 }, { 0x2000, 0x200A }, { 0x2028, 0x202F },
  { 0x205F, 0x205F }, { 0x2066, 0x2069 }, { 0x3000, 0x3000 }, { 0xFEFF, 0xFEFF }, { 0xFFFD, 0xFFFD },
}) do
  for code = range[1], range[2] do REMOVED[luautf8.char(code)] = true end
end

--- The scheme of a URL in lower case, or nil when it has none (C2-H-159).
local function scheme (url)
  local out = {}
  for char in url:gmatch(".[\128-\191]*") do
    if not REMOVED[char] then
      if char == ":" then return #out > 0 and table.concat(out):lower() or nil end
      if not char:find(#out == 0 and "^[A-Za-z]$" or "^[A-Za-z0-9+.-]$") then return nil end
      out[#out + 1] = char
    end
  end
  return nil
end

--- The scheme for which the policy denies a URL, or nil when the URL passes.
function urlpolicy.deniedScheme (url)
  local name = scheme(url)
  return name and DENIED_SCHEMES[name] and name or nil
end

return urlpolicy
