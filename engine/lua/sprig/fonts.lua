-- Fonts of display lists (part of sprig.lua, loaded by it): which font file and glyph each
-- TeX font character is, and its text. OpenType/TrueType fonts by file and glyph id; Type 1
-- fonts by .pfb and the glyph names of their encoding (from pdftex.map); TFM fonts with a VF
-- through the base fonts the VF uses.
--
-- Loaded with a context table: { find_file = kpathsea's own kpse.find_file }.

local ctx = ...
local raw_find_file = ctx.find_file
local sfind, ssub, smatch, sgsub = string.find, string.sub, string.match, string.gsub
local tconcat = table.concat
local utf8char = utf8.char
local SP = 65781.76            -- scaled points per bp

local fontrec = {}             -- font id -> record, or false when it can't be described
local mapfile = nil            -- tfm name -> { pfb, enc, effect } or false
local map_text = nil           -- pdftex.map, with a leading newline

local function slurp(p, limit)
  local f = p and io.open(p, "rb")
  if not f then return nil end
  local s = f:read(limit or "a")
  f:close()
  return s
end

-- pdftex.map is large (5 MB, 46,000 lines): parsing it all takes ~60 ms. The runner reads the text once
-- (one string, shared by every fork) and each font looks up its own line.
local function load_map()
  mapfile = {}
  map_text = "\n" .. (slurp(raw_find_file("pdftex.map", "map")) or "")
end

local function map_entry(name)
  if not mapfile then load_map() end
  local m = mapfile[name]
  if m ~= nil then return m end
  m = false
  local at = sfind(map_text, "\n" .. name, 1, true)
  while at do
    local stop = sfind(map_text, "\n", at + 1, true) or #map_text + 1
    local line = ssub(map_text, at + 1, stop - 1)
    if smatch(line, "^(%S+)") == name then
      local enc, pfb
      for file in string.gmatch(line, "<[<%[]?([^%s<]+)") do
        if smatch(file, "%.enc$") then enc = file elseif smatch(file, "%.pf[ab]$") then pfb = file end
      end
      if pfb then
        m = { pfb = pfb, enc = enc, effect = sfind(line, "SlantFont", 1, true) or sfind(line, "ExtendFont", 1, true) }
      end
      break
    end
    at = sfind(map_text, "\n" .. name, stop, true)
  end
  mapfile[name] = m
  return m
end

local function enc_names(s)
  if not s then return nil end
  s = sgsub(s, "%%[^\n]*", "")
  local body = smatch(s, "%[(.-)%]")
  if not body then return nil end
  local names = {}
  for n in string.gmatch(body, "/([^%s/%[%]{}()<>]+)") do names[#names + 1] = n end
  return names
end

-- A Type 1 font's built-in encoding ("dup <code> /<name> put" before eexec).
local function pfb_names(p)
  local s = slurp(p, 131072)
  if not s then return nil end
  local e = sfind(s, "eexec", 1, true)
  if e then s = ssub(s, 1, e) end
  local names = {}
  for code, n in string.gmatch(s, "dup%s+(%d+)%s*/([^%s/]+)%s+put") do names[tonumber(code) + 1] = n end
  for i = 1, 256 do names[i] = names[i] or "" end
  return names
end

-- Glyph names to Unicode for Type 1 text (Adobe glyph list, the part TeX fonts use).
local AGL = {
  space = " ", exclam = "!", quotedbl = '"', numbersign = "#", dollar = "$", percent = "%",
  ampersand = "&", quoteright = "’", quotesingle = "'", parenleft = "(", parenright = ")",
  asterisk = "*", plus = "+", comma = ",", hyphen = "-", period = ".", slash = "/", zero = "0",
  one = "1", two = "2", three = "3", four = "4", five = "5", six = "6", seven = "7", eight = "8",
  nine = "9", colon = ":", semicolon = ";", less = "<", equal = "=", greater = ">", question = "?",
  at = "@", bracketleft = "[", backslash = "\\", bracketright = "]", asciicircum = "^",
  underscore = "_", quoteleft = "‘", grave = "`", braceleft = "{", bar = "|", braceright = "}",
  asciitilde = "~", endash = "–", emdash = "—", quotedblleft = "“", quotedblright = "”",
  ff = "ff", fi = "fi", fl = "fl", ffi = "ffi", ffl = "ffl", dotlessi = "ı", dotlessj = "ȷ",
  germandbls = "ß", ae = "æ", oe = "œ", oslash = "ø", AE = "Æ", OE = "Œ", Oslash = "Ø",
  exclamdown = "¡", questiondown = "¿", dagger = "†", daggerdbl = "‡", bullet = "•",
  section = "§", paragraph = "¶", ellipsis = "…", minus = "−", multiply = "×", divide = "÷",
  periodcentered = "·", degree = "°", prime = "′", infinity = "∞", lessequal = "≤",
  greaterequal = "≥", notequal = "≠", plusminus = "±", arrowright = "→", arrowleft = "←",
  element = "∈", summation = "∑", product = "∏", integral = "∫", radical = "√",
  partialdiff = "∂", nabla = "∇", universal = "∀", existential = "∃", emptyset = "∅",
  logicaland = "∧", logicalor = "∨", intersection = "∩", union = "∪", similar = "∼",
  approxequal = "≈", equivalence = "≡", propersubset = "⊂", propersuperset = "⊃",
  reflexsubset = "⊆", reflexsuperset = "⊇", circleplus = "⊕", circlemultiply = "⊗",
  angleleft = "⟨", angleright = "⟩", ceilingleft = "⌈", ceilingright = "⌉", floorleft = "⌊",
  floorright = "⌋", backslashBig = "\\", visiblespace = "␣", guillemotleft = "«",
  guillemotright = "»", quotesinglbase = "‚", quotedblbase = "„", sterling = "£", Euro = "€",
  alpha = "α", beta = "β", gamma = "γ", delta = "δ", epsilon = "ϵ", epsilon1 = "ε", zeta = "ζ",
  eta = "η", theta = "θ", theta1 = "ϑ", iota = "ι", kappa = "κ", lambda = "λ", mu = "μ", nu = "ν",
  xi = "ξ", pi = "π", pi1 = "ϖ", rho = "ρ", rho1 = "ϱ", sigma = "σ", sigma1 = "ς", tau = "τ",
  upsilon = "υ", phi = "ϕ", phi1 = "φ", chi = "χ", psi = "ψ", omega = "ω", Gamma = "Γ",
  Delta = "Δ", Theta = "Θ", Lambda = "Λ", Xi = "Ξ", Pi = "Π", Sigma = "Σ", Upsilon = "Υ",
  Phi = "Φ", Psi = "Ψ", Omega = "Ω", lscript = "ℓ", weierstrass = "℘", aleph = "ℵ",
  -- Computer Modern math names
  summationtext = "∑", summationdisplay = "∑", producttext = "∏", productdisplay = "∏",
  integraltext = "∫", integraldisplay = "∫", asteriskmath = "∗", checkmark = "✓",
  negationslash = "̸", arrowdblright = "⇒", arrowdblleft = "⇐", arrowdblboth = "⇔",
  arrowboth = "↔", arrowup = "↑", arrowdown = "↓", mapsto = "↦", lessmuch = "≪",
  greatermuch = "≫", circledot = "⊙", openbullet = "◦", periodcentered1 = "·", cdot = "⋅",
  latticetop = "⊤", perpendicular = "⊥", turnstileleft = "⊢", bardbl = "∥", owner = "∋",
  proportional = "∝", follows = "≻", precedes = "≺", angbracketleft = "⟨",
  angbracketright = "⟩", parenleftbig = "(", parenrightbig = ")", bracketleftbig = "[",
  bracketrightbig = "]", braceleftbig = "{", bracerightbig = "}", radicalbig = "√",
  hatwide = "̂", tildewide = "̃", minusplus = "∓", diamond = "⋄", star = "⋆", triangle = "△",
}

local function name_unicode(n)
  if not n or n == "" then return "" end
  local a = AGL[n]
  if a then return a end
  if #n == 1 then return n end
  local h = smatch(n, "^uni(%x%x%x%x)$") or smatch(n, "^u(%x%x%x%x%x?%x?)$")
  if h then return utf8char(tonumber(h, 16)) end
  local base = smatch(n, "^([%w_]+)%.") -- "a.sc", "zero.lf" and the like
  if base then return name_unicode(base) end
  if sfind(n, "_", 1, true) then -- ligatures: "f_f_i"
    local t = {}
    for part in string.gmatch(n, "[^_]+") do t[#t + 1] = name_unicode(part) end
    return tconcat(t)
  end
  local big = smatch(n, "^(%a-)big+$") or smatch(n, "^(%a-)Big+$") -- "parenleftBig"
  if big and AGL[big] then return AGL[big] end
  return ""
end

local function hex_unicode(h)
  local out, i = {}, 1
  while i + 3 <= #h do
    local u = tonumber(ssub(h, i, i + 3), 16)
    i = i + 4
    if u and u >= 0xD800 and u <= 0xDBFF and i + 3 <= #h then
      local lo = tonumber(ssub(h, i, i + 3), 16)
      i = i + 4
      u = 0x10000 + (u - 0xD800) * 0x400 + ((lo or 0xDC00) - 0xDC00)
    end
    if u then out[#out + 1] = utf8char(u) end
  end
  return tconcat(out)
end

local synth_id = 0xF000        -- ids for the base fonts of virtual fonts (not TeX fonts)
local synth = {}               -- "name@size" -> record of such a base font

-- A Type 1 font through the map file (pdftex.map), or false.
local function type1_record(id, name, size_sp, chars)
  local m = map_entry(name)
  local pfb = m and not m.effect and raw_find_file(m.pfb, "type1 fonts")
  if not pfb then return false end
  local names = m.enc and enc_names(slurp(raw_find_file(m.enc, "enc files"))) or pfb_names(pfb)
  if not names then return false end
  return { id = id, format = 2, face = 0, size = size_sp / SP, path = pfb, names = names, chars = chars, uni = {} }
end

local function font_record(id)
  local r = fontrec[id]
  if r ~= nil then return r end
  r = false
  local fd = font.getfont(id)
  if fd then
    if type(fd.filename) == "string" and (fd.format == "opentype" or fd.format == "truetype") then
      local lower = string.lower(fd.filename)
      local ttf = sfind(lower, "%.tt[fc]$") ~= nil
      r = { id = id, format = ttf and 1 or 0, face = math.max((fd.subfont or 1) - 1, 0), size = (fd.size or 0) / SP,
            path = fd.filename, chars = fd.characters, otf = true, uni = {} }
    elseif fd.name then
      r = type1_record(id, fd.name, fd.size or 0, fd.characters)
      if not r and font.read_vf and raw_find_file(fd.name, "vf") then
        -- A TFM font with a VF (LuaTeX expands it only when writing the PDF): read the VF and
        -- describe its characters with the base fonts it uses.
        local ok, vf = pcall(font.read_vf, fd.name, fd.size)
        if ok and type(vf) == "table" and vf.characters and vf.fonts then
          local subs = {}
          for i, b in ipairs(vf.fonts) do
            local key = tostring(b.name) .. "@" .. tostring(b.size)
            local sub = synth[key]
            if sub == nil then
              local okt, tfm = pcall(font.read_tfm, b.name, b.size)
              synth_id = synth_id + 1
              sub = okt and type(tfm) == "table" and type1_record(synth_id, b.name, b.size, tfm.characters) or false
              synth[key] = sub
            end
            subs[i] = sub
          end
          r = { virtual = true, vchars = vf.characters, subs = subs }
        end
      end
    end
  end
  fontrec[id] = r
  return r
end

local function glyph_text(r, c)
  local u = r.uni[c]
  if u then return u end
  if r.otf then
    local ch = r.chars and r.chars[c]
    if ch and type(ch.tounicode) == "string" then u = hex_unicode(ch.tounicode)
    elseif ch and type(ch.unicode) == "number" then u = utf8char(ch.unicode)
    elseif ch and type(ch.unicode) == "table" then
      local t = {}
      for i, v in ipairs(ch.unicode) do t[i] = utf8char(v) end
      u = tconcat(t)
    elseif c < 0xE000 or c > 0xF8FF then u = utf8char(c) else u = "" end
  else
    u = name_unicode(r.names[c + 1])
  end
  r.uni[c] = u
  return u
end

return {
  records = fontrec,           -- font id -> record (false: can't be described); nil: not looked up
  record = font_record,
  text = glyph_text,
  preload = function() if not mapfile then load_map() end end,
}
