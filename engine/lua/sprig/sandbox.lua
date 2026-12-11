-- Lockdown of the Lua that document code can reach (part of sprig.lua, loaded by it).
--
-- Loaded with a context table:
--   LIVE          the live directory (writable)
--   normalize     absolute path, "." and ".." resolved
--   texlive_path  is a path inside a TeX Live tree?
--   on_denied     called with (what, first argument) when document code asks for a process
--
-- Returns lockdown(), which the main script applies at the first read of the main file and
-- again after \begin{document} (packages such as lualibs replace load() while the preamble
-- loads). Idempotent.

local ctx = ...
local LIVE, normalize, texlive_path, on_denied = ctx.LIVE, ctx.normalize, ctx.texlive_path, ctx.on_denied
local dbg_getinfo = debug.getinfo
local ssub = string.sub

local function writable_path(p)
  if type(p) ~= "string" then return false end
  p = normalize(p)
  if ssub(p, 1, #LIVE + 1) == LIVE .. "/" then return true end
  for _, v in ipairs({ "TEXMFVAR", "TEXMFSYSVAR" }) do
    local ok, val = pcall(kpse.var_value, v)
    if ok and val and val ~= "" then
      local pre = normalize(val) .. "/"
      if ssub(p, 1, #pre) == pre then return true end
    end
  end
  return false
end

-- Is the Lua function `level` frames up the stack TeX Live's own code (from a file there)?
local function texlive_caller(level)
  local info = dbg_getinfo(level + 1, "S")
  local src = info and info.source or ""
  return ssub(src, 1, 1) == "@" and texlive_path(normalize(ssub(src, 2)))
end

local function denied(what)
  return function(...)
    if what == "os.execute" and select("#", ...) == 0 then return false end -- "is a shell available?"
    -- TeX Live's own probes (luaotfload asks `tput cols`) are refused silently; anything
    -- the document asks for is reported so the host can fall back to latexmk.
    if texlive_caller(2) then return nil, "disabled by Sprig, the engine of Leaf's live preview" end
    on_denied(what, (select(1, ...)))
    return nil, "disabled by Sprig, the engine of Leaf's live preview"
  end
end

local ours = setmetatable({}, { __mode = "k" }) -- our wrapper functions
local function wrap(tbl, key, make)
  if not tbl then return end
  local cur = tbl[key]
  if cur ~= nil and ours[cur] then return end
  local w = make(cur)
  ours[w] = true
  tbl[key] = w
end

local function lockdown()
  for _, k in ipairs({ "execute", "exec", "spawn", "kpsepopen" }) do
    wrap(os, k, function() return denied("os." .. k) end)
  end
  wrap(io, "popen", function() return denied("io.popen") end)
  wrap(package, "loadlib", function() return denied("package.loadlib") end)
  package.cpath = ""
  package.loaded.ffi = nil
  if package.preload then package.preload.ffi = nil end
  _G.ffi = nil
  if debug then
    for _, k in ipairs({ "getupvalue", "setupvalue", "upvalueid", "upvaluejoin", "getlocal",
                         "setlocal", "getregistry", "sethook", "gethook", "getuservalue",
                         "setuservalue", "setcstacklimit" }) do
      debug[k] = nil
    end
  end
  -- Binary chunks can corrupt the Lua VM: refuse them unless the direct caller is TeX Live's
  -- own code (luaotfload loads its compiled font caches this way). Best effort: document
  -- code can still reach load() through a TeX Live library function that calls it.
  -- (Arguments are forwarded with their exact count: an explicit nil `env` would become
  -- the chunk's _ENV.)
  local function loader(raw)
    return function(chunk, name, mode, ...)
      if (mode == nil or mode == "bt" or mode == "b") and not texlive_caller(2) then
        if type(chunk) == "string" and ssub(chunk, 1, 1) == "\27" then
          return nil, "binary chunks are disabled by Sprig, the engine of Leaf's live preview"
        end
        if type(chunk) ~= "string" then mode = "t" end
      end
      return raw(chunk, name, mode, ...)
    end
  end
  wrap(_G, "load", loader)
  if loadstring then wrap(_G, "loadstring", loader) end
  local function filemode(p, mode)
    if type(p) == "string" and texlive_path(normalize(p)) then return mode end
    return "t"
  end
  wrap(_G, "loadfile", function(raw) return function(p, mode, ...) return raw(p, filemode(p, mode or "bt"), ...) end end)
  wrap(_G, "dofile", function(raw)
    return function(p)
      if type(p) == "string" and filemode(p, "bt") == "t" then
        local f, err = raw and loadfile(p, "t")
        if not f then error(err, 2) end
        return f()
      end
      return raw(p)
    end
  end)
  wrap(io, "open", function(raw)
    return function(p, mode)
      if mode and mode:find("[wa+]") and not writable_path(p) then
        return nil, tostring(p) .. ": writing is limited to the live directory by Sprig, the engine of Leaf's live preview"
      end
      return raw(p, mode)
    end
  end)
  wrap(os, "remove", function(raw)
    return function(p)
      if not writable_path(p) then return nil, "os.remove disabled outside the live directory" end
      return raw(p)
    end
  end)
  wrap(os, "rename", function(raw)
    return function(a, b)
      if not (writable_path(a) and writable_path(b)) then return nil, "os.rename disabled outside the live directory" end
      return raw(a, b)
    end
  end)
  for _, k in ipairs({ "mkdir", "rmdir", "touch", "link", "setmode", "lock_dir" }) do
    if lfs and lfs[k] then
      wrap(lfs, k, function(raw)
        return function(p, ...)
          if not writable_path(p) then return nil, "lfs." .. k .. " disabled outside the live directory" end
          return raw(p, ...)
        end
      end)
    end
  end
end

return lockdown
