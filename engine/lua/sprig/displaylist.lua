-- Display lists (part of sprig.lua, loaded by it when SPRIG_PAGE_FORMAT=dl; format in
-- docs/page-display-list-v1.md). At shipout the runner walks the page's node list the way
-- LuaTeX's hlist_out/vlist_out do and writes positioned glyph runs, rules, images, links and
-- PGF vector operators, with one record per typeset line (box, content hash, source file and
-- line). Content a display list can't express (other PDF literals, specials, late_lua, fonts
-- that can't be described, ...) sets the page's fallback reason, and the page goes out as a
-- PDF instead.
--
-- Loaded with a context table:
--   LIVE        the live directory          getpid     returns this process's pid
--   fonts       the module sprig/fonts.lua
--   inputs      SyncTeX tag -> path of the files TeX opened (filled by the reader)
--   images      image index -> path of the images TeX opened (filled by find_image_file)
--   DLCHECK     write the list even when the page falls back (validation)
--   VECTORS     turn PGF literals into vector operators (false: such pages fall back)

local ctx = ...
local LIVE, getpid, inputs, images = ctx.LIVE, ctx.getpid, ctx.inputs, ctx.images
local DLCHECK, VECTORS = ctx.DLCHECK, ctx.VECTORS
local font_record, glyph_text, fontrec = ctx.fonts.record, ctx.fonts.text, ctx.fonts.records
local sfmt, sfind, ssub, sgsub, smatch = string.format, string.find, string.sub, string.gsub, string.match
local tconcat = table.concat
local spack, sbyte = string.pack, string.byte
local D = node.direct
local d_getid, d_getsubtype, d_getnext, d_getlist = D.getid, D.getsubtype, D.getnext, D.getlist
local d_getwidth, d_getheight, d_getdepth, d_getshift = D.getwidth, D.getheight, D.getdepth, D.getshift
local d_getkern, d_getchar, d_getfont, d_getfield = D.getkern, D.getchar, D.getfont, D.getfield
local d_getdisc, d_getleader, d_effective_glue = D.getdisc, D.getleader, D.effective_glue
local d_getoffsets, d_synctex = D.getoffsets, D.get_synctex_fields
local d_rangedimensions = D.rangedimensions
local d_getdata = D.getdata
local n_getfield = node.getfield
local ID = {}
for _, k in ipairs({ "glyph", "hlist", "vlist", "rule", "glue", "kern", "disc", "math", "whatsit", "dir",
                     "margin_kern" }) do ID[k] = node.id(k) end
local WHATSIT = node.whatsits()
local SP = 65781.76            -- scaled points per bp
local RUNNING = -1073741824    -- running dimension of a rule
local floor = math.floor

local dl_seq = 0
local dl_tablepath = nil       -- font table this lineage wrote last
local scanning_image = false   -- img.scan below: not an image of the document

local function slurp(p)
  local f = p and io.open(p, "rb")
  if not f then return nil end
  local s = f:read("a")
  f:close()
  return s
end

-- Font table ------------------------------------------------------------------

local tablefonts = {}          -- ids in the font table, in order
local intable = {}             -- id -> record
local filelist, fileidx = {}, {} -- source files (LINE.file indexes this list)
local tablestale = true

local function file_index(tag)
  local p = inputs[tag]
  if not p then return 0xFFFF end
  local i = fileidx[p]
  if not i then
    filelist[#filelist + 1] = p
    i = #filelist - 1
    fileidx[p] = i
    tablestale = true
  end
  return i
end

local function str16(s) return spack("<s2", s) end

local function write_table()
  local parts = { spack("<c4I2I2", "LDF0", 0, #tablefonts) }
  for _, id in ipairs(tablefonts) do
    local r = intable[id]
    parts[#parts + 1] = spack("<I2BI2f", id, r.format, r.face, r.size) .. str16(r.path)
    if r.format == 2 then
      for i = 1, 256 do parts[#parts + 1] = str16(r.names[i] or "") end
    end
  end
  parts[#parts + 1] = spack("<I2", #filelist)
  for _, p in ipairs(filelist) do parts[#parts + 1] = str16(p) end
  dl_seq = dl_seq + 1
  local p = sfmt("%s/dl/fonts-%d-%d.ldf", LIVE, getpid(), dl_seq)
  local f = io.open(p, "wb")
  if not f then return end
  f:write(tconcat(parts))
  f:close()
  dl_tablepath, tablestale = p, false
end

-- Page walker ------------------------------------------------------------------

local W = {}                   -- state of the page being written

local function fallback(why)
  if not W.fallback then W.fallback = why end
end

local function mix(h, v) return ((h ~ v) * 0x100000001b3) end

local function hash_string(h, s)
  for i = 1, #s do h = mix(h, sbyte(s, i)) end
  return h
end

-- Line hashes name fonts by file, face and size, not by id: ids differ between heads.
local function font_key(r)
  local k = r.hkey
  if not k then
    k = hash_string(0xcbf29ce484222325, sfmt("%s\0%d\0%.4f", r.path, r.face, r.size))
    r.hkey = k
  end
  return k
end

local function pool(s)
  local off = W.poollen
  W.pool[#W.pool + 1] = s
  W.pool[#W.pool + 1] = "\0"
  W.poollen = off + #s + 1
  return off
end

-- Page coordinates (bp, origin bottom-left) from TeX's (sp, from the top-left of the box).
local function px(x) return (W.ox + x) / SP end
local function py(y) return W.ph - (W.oy + y) / SP end

local function line_begin(x0, ytop, x1, ybot, implicit)
  W.line = { x0 = px(x0), y0 = py(ybot), x1 = px(x1), y1 = py(ytop), lx = x0, ly = ytop,
             hash = 0xcbf29ce484222325, file = 0xFFFF, line = 0, first = W.nops, implicit = implicit }
end

local function flush_run()
  local run = W.run
  if not run then return end
  W.run = nil
  local m = run.matrix
  if m then
    W.ops[#W.ops + 1] = spack("<BI2I4I2I4ffffff", 6, run.font, run.colour, run.count, pool(tconcat(run.text)),
                              m[1], m[2], m[3], m[4], m[5], m[6])
  else
    W.ops[#W.ops + 1] = spack("<BI2I4I2I4", 1, run.font, run.colour, run.count, pool(tconcat(run.text)))
  end
  W.ops[#W.ops + 1] = tconcat(run.glyphs)
  W.nops = W.nops + 1
end

local function line_end()
  local l = W.line
  if not l then return end
  flush_run()
  W.line = nil
  local n = W.nops - l.first
  if n > 0 then
    W.lines[#W.lines + 1] = spack("<ffffi8I2I4I4I4", l.x0, l.y0, l.x1, l.y1, l.hash, l.file, l.line, l.first, n)
  end
end

local function need_line(x, y)
  if not W.line then line_begin(x, y, x, y, true) end
  local l = W.line
  if l.implicit then
    local X, Y = px(x), py(y)
    if X < l.x0 then l.x0 = X end
    if X > l.x1 then l.x1 = X end
    if Y < l.y0 then l.y0 = Y end
    if Y > l.y1 then l.y1 = Y end
  end
  return l
end

-- A line's source: its first interword space if it has one ("strong": made while its text was
-- read, so in the right \input file and on the right line), else the first node that has one.
-- The line box itself and its margin glue are made when the paragraph ends, which for the last
-- paragraph of an \input file is in the file that \input it. Glyphs carry no SyncTeX fields.
local function note_source(n, strong)
  local l = W.line
  if not l or l.strong or not d_synctex then return end
  if l.file ~= 0xFFFF and not strong then return end
  local tag, ln = d_synctex(n)
  if tag and tag > 0 and ln and ln > 0 then
    l.file, l.line = file_index(tag), ln
    if strong then l.strong = true end
  end
end

-- Matrices are PDF-style [a b c d e f] (row vectors: p' = p * M).
local function mmul(m, n)
  return { m[1] * n[1] + m[2] * n[3], m[1] * n[2] + m[2] * n[4],
           m[3] * n[1] + m[4] * n[3], m[3] * n[2] + m[4] * n[4],
           m[5] * n[1] + m[6] * n[3] + n[5], m[5] * n[2] + m[6] * n[4] + n[6] }
end

local function identity() return W.tm == nil end

-- Vector state (display lists v1) -----------------------------------------------------------
-- A page with PDF literals (PGF/TikZ, read through pgf_hook) or transformed boxes is encoded as
-- LDL1: the literals become VECTOR ops, and glyphs, rules and images are placed through the
-- graphics state the literals set up, the way LuaTeX's PDF backend does:
--   * an origin-mode literal first moves the backend's origin O to the current point (a
--     "1 0 0 1 dx dy cm"), then writes its operators; page-mode literals don't move it;
--   * text and rules are written relative to O, under the actual CTM.
-- With M the map from absolute page coordinates (bp, what px/py give) to the page under the
-- current CTM (CTM = M after a translation by O), an origin move leaves M unchanged, "X cm"
-- gives M = T(-O) X T(O) M, and "Q" restores the CTM saved by "q" while O stays: M = T(Os-O) Ms.
-- Glyphs/rules land at M(p); paths are in the literal's user space, under CTM = T(O) M, which
-- the encoder sends explicitly (VECTOR command "ctm") before each path. Unsupported
-- operators, resources or placements set the page's fallback (PDF), never approximate it.

local function set_M(m)
  W.M = m
  W.Mlinear = not (m[1] == 1 and m[2] == 0 and m[3] == 0 and m[4] == 1)
  W.Mkey = W.Mlinear and hash_string(0xcbf29ce484222325, spack("<dddddd", m[1], m[2], m[3], m[4], m[5], m[6]))
           or mix(mix(0x5bd1e995, floor(m[5] * 1000 + 0.5)), floor(m[6] * 1000 + 0.5))
end

local function translation(x, y) return { 1, 0, 0, 1, x, y } end

local function colour_byte(v) v = floor(v * 255 + 0.5) return v < 0 and 0 or (v > 255 and 255 or v) end

-- The fill colour (with fill alpha) as the RGBA of glyphs and rules.
local function gs_update(gs)
  local f = gs.fill
  gs.colour = colour_byte(f[1]) * 0x1000000 + colour_byte(f[2]) * 0x10000 + colour_byte(f[3]) * 0x100 + colour_byte(gs.fa)
end

local function v1_begin()
  W.v1 = true
  W.O = { 0, 0 }
  W.vstack = {}
  W.path_open = false
  W.vel = nil                  -- the CTM the viewer has (last "ctm" sent)
  W.gs = { fill = { 0, 0, 0 }, stroke = { 0, 0, 0 }, fa = 1, sa = 1 }
  gs_update(W.gs)
  W.cstacks = {}
  set_M({ 1, 0, 0, 1, 0, 0 })
end

local function vector_op(x, y, bytes)
  local l = need_line(x, y)
  flush_run()
  W.ops[#W.ops + 1] = spack("<BI4", 7, #bytes) .. bytes
  W.nops = W.nops + 1
  W.vectors = W.vectors + 1
  l.hash = hash_string(mix(mix(l.hash, 7), W.Mkey), bytes)
end

local function ctm_cmd(c, m)
  local v = W.vel
  if v and v[1] == m[1] and v[2] == m[2] and v[3] == m[3] and v[4] == m[4] and v[5] == m[5] and v[6] == m[6] then return end
  c[#c + 1] = spack("<Bffffff", 3, m[1], m[2], m[3], m[4], m[5], m[6])
  W.vel = m
end

local function move_origin(x, y)
  local X, Y = px(x), py(y)
  local O = W.O
  if X == O[1] and Y == O[2] then return true end
  if W.path_open then fallback("origin moved inside a path") return false end
  W.O = { X, Y }
  return true
end

-- PDF content tokens: numbers, names ({name}), "[" "]" and operators. nil for strings,
-- dictionaries, inline images and anything else outside the supported set.
local function lex(data)
  local toks, n, pos, len = {}, 0, 1, #data
  while pos <= len do
    local c = sbyte(data, pos)
    if c == 32 or c == 10 or c == 13 or c == 9 or c == 12 or c == 0 then
      pos = pos + 1
    elseif c == 37 then -- comment
      local e = sfind(data, "[\r\n]", pos)
      pos = e and e + 1 or len + 1
    elseif c == 91 or c == 93 then
      n = n + 1; toks[n] = c == 91 and "[" or "]"; pos = pos + 1
    elseif c == 47 then
      local name = smatch(data, "^/([^%s%[%]%(%)<>{}/%%]*)", pos)
      n = n + 1; toks[n] = { name = name }; pos = pos + 1 + #name
    elseif (c >= 48 and c <= 57) or c == 45 or c == 43 or c == 46 then
      local num = smatch(data, "^[%+%-]?%d*%.?%d*", pos)
      local v = tonumber(num)
      if not v then return nil end
      n = n + 1; toks[n] = v; pos = pos + #num
    elseif (c >= 65 and c <= 90) or (c >= 97 and c <= 122) then
      local op = smatch(data, "^%a+%*?", pos)
      n = n + 1; toks[n] = op; pos = pos + #op
    else
      return nil
    end
  end
  return toks
end

local function numbers(st, n)
  for i = 1, n do if type(st[i]) ~= "number" then return false end end
  return true
end

local VOPS = {}
local function path_op(name, code, n)
  local fmt = "<B" .. string.rep("f", n)
  VOPS[name] = { n = n, f = function(c, st)
    if not numbers(st, n) then return "operands" end
    if not W.path_open then
      local O = W.O
      ctm_cmd(c, mmul(translation(O[1], O[2]), W.M))
      W.path_open = true
    end
    c[#c + 1] = spack(fmt, code, table.unpack(st, 1, n))
  end }
end
path_op("m", 4, 2); path_op("l", 5, 2); path_op("c", 6, 6); path_op("v", 7, 4); path_op("y", 8, 4)
path_op("h", 9, 0); path_op("re", 10, 4)
local function paint_op(name, code)
  VOPS[name] = { n = 0, f = function(c) c[#c + 1] = spack("<B", code); W.path_open = false end }
end
paint_op("S", 20); paint_op("s", 21); paint_op("f", 22); paint_op("F", 22); paint_op("f*", 23); paint_op("B", 24)
paint_op("B*", 25); paint_op("b", 26); paint_op("b*", 27); paint_op("n", 28)
VOPS["W"] = { n = 0, f = function(c) c[#c + 1] = spack("<B", 29) end }
VOPS["W*"] = { n = 0, f = function(c) c[#c + 1] = spack("<B", 30) end }
VOPS["q"] = { n = 0, f = function(c)
  if W.path_open then return "q inside a path" end
  local g = W.gs
  W.vstack[#W.vstack + 1] = { M = W.M, O = W.O, gs = { fill = g.fill, stroke = g.stroke, fa = g.fa, sa = g.sa, colour = g.colour } }
  c[#c + 1] = spack("<B", 1)
end }
VOPS["Q"] = { n = 0, f = function(c)
  if W.path_open then return "Q inside a path" end
  local saved = W.vstack[#W.vstack]
  if not saved then return "unbalanced Q" end
  W.vstack[#W.vstack] = nil
  local O, so = W.O, saved.O
  set_M(mmul(translation(so[1] - O[1], so[2] - O[2]), saved.M))
  W.gs = saved.gs
  c[#c + 1] = spack("<B", 2)
end }
VOPS["cm"] = { n = 6, f = function(c, st)
  if not numbers(st, 6) then return "operands" end
  if W.path_open then return "cm inside a path" end
  local O = W.O
  set_M(mmul(mmul(mmul(translation(-O[1], -O[2]), { st[1], st[2], st[3], st[4], st[5], st[6] }), translation(O[1], O[2])), W.M))
end }
local function style_op(name, code, fmt)
  VOPS[name] = { n = 1, f = function(c, st)
    if not numbers(st, 1) then return "operands" end
    local v = st[1]
    if fmt == "<BB" then v = floor(v) if v < 0 or v > 2 then return "line style" end end
    c[#c + 1] = spack(fmt, code, v)
  end }
end
style_op("w", 40, "<Bf"); style_op("J", 41, "<BB"); style_op("j", 42, "<BB"); style_op("M", 43, "<Bf")
VOPS["d"] = { n = 2, f = function(c, st)
  local a, phase = st[1], st[2]
  if type(a) ~= "table" or not a.array or type(phase) ~= "number" or #a.array > 64 then return "dash" end
  local parts = { spack("<BI2", 44, #a.array) }
  for _, v in ipairs(a.array) do parts[#parts + 1] = spack("<f", v) end
  parts[#parts + 1] = spack("<f", phase)
  c[#c + 1] = tconcat(parts)
end }
local function colour_op(name, code, n, fill)
  VOPS[name] = { n = n, f = function(c, st)
    if not numbers(st, n) then return "operands" end
    local rgb = n == 1 and { st[1], st[1], st[1] } or { st[1], st[2], st[3] }
    local g = W.gs
    if fill then g.fill = rgb; gs_update(g) else g.stroke = rgb end
    c[#c + 1] = spack("<Bfff", code, rgb[1], rgb[2], rgb[3])
  end }
end
colour_op("rg", 50, 3, true); colour_op("g", 50, 1, true); colour_op("RG", 51, 3, false); colour_op("G", 51, 1, false)
-- Graphics-state resources: PGF's opacity states (/pgf@ca<v> << /ca <v> >>, /pgf@CA<v> << /CA <v> >>).
VOPS["gs"] = { n = 1, f = function(c, st)
  local name = type(st[1]) == "table" and st[1].name or ""
  local fill, v = smatch(name, "^pgf@(ca)([%d.]+)$")
  if not fill then fill, v = smatch(name, "^pgf@(CA)([%d.]+)$") end
  v = tonumber(v)
  if not v or v < 0 or v > 1 then return "graphics state /" .. name end
  local g = W.gs
  if fill == "ca" then g.fa = v; gs_update(g); c[#c + 1] = spack("<Bf", 52, v)
  else g.sa = v; c[#c + 1] = spack("<Bf", 53, v) end
end }
-- Rendering intent and flatness: no visible effect here.
VOPS["ri"] = { n = 1, f = function() end }
VOPS["i"] = { n = 1, f = function() end }

-- Runs the operators of one literal (or colour-stack entry) at TeX position (x, y).
local COLOUR_OPS = { rg = true, g = true, RG = true, G = true, gs = true }

local function v1_ops(data, x, y, move, colour_only)
  if move and not move_origin(x, y) then return end
  local toks = lex(data)
  if not toks then fallback("literal syntax") return end
  local cmds, st, nst, arr = {}, {}, 0, nil
  for k = 1, #toks do
    local t = toks[k]
    local tt = type(t)
    if tt == "number" then
      if arr then arr[#arr + 1] = t else nst = nst + 1; st[nst] = t end
    elseif tt == "table" then
      if arr then fallback("literal array") return end
      nst = nst + 1; st[nst] = t
    elseif t == "[" then
      if arr then fallback("literal array") return end
      arr = {}
    elseif t == "]" then
      if not arr then fallback("literal array") return end
      nst = nst + 1; st[nst] = { array = arr }; arr = nil
    else
      local h = VOPS[t]
      if not h or (colour_only and not COLOUR_OPS[t]) then fallback("pdf operator " .. t) return end
      if nst ~= h.n then fallback("operands of " .. t) return end
      local err = h.f(cmds, st)
      if err then fallback(err) return end
      for i = 1, nst do st[i] = nil end
      nst = 0
    end
  end
  if nst ~= 0 or arr then fallback("literal operands") return end
  if #cmds > 0 then vector_op(x, y, tconcat(cmds)) end
end

local NEED_V1 = {}             -- error value: this page needs the v1 encoder (vectors, transforms)

-- Colour stack 0 (LaTeX's colours) as the backend has it when a page starts: it writes the
-- stack's current colour first thing on every page, and that is what the pages before left
-- pushed (beamer sets its text colour once, for the whole document). Updated after every
-- page this process ships, so snapshots and heads carry it too.
local page_stack0 = { "0 g 0 G" }

local function colorstack_scan(n)
  while n do
    local id = d_getid(n)
    if id == ID.whatsit then
      if WHATSIT[d_getsubtype(n)] == "pdf_colorstack" and (d_getfield(n, "stack") or 0) == 0 then
        local cmd, s = d_getfield(n, "command"), page_stack0
        if cmd == 0 then s[#s] = d_getfield(n, "data") or ""
        elseif cmd == 1 then s[#s + 1] = d_getfield(n, "data") or ""
        elseif cmd == 2 and #s > 1 then s[#s] = nil
        end
      end
    elseif id == ID.hlist or id == ID.vlist then
      colorstack_scan(d_getlist(n))
    end
    n = d_getnext(n)
  end
end

local function glyph_out(r, g, text, x, y)
  local X, Y, matrix, mkey, colour = px(x), py(y), nil, nil, W.colour
  if W.v1 then
    -- Drawn under the current matrix: a translation moves the glyph (positions stay page
    -- coordinates, as selection and search need), anything else goes with the run.
    local m = W.M
    if W.Mlinear then matrix, mkey = m, W.Mkey else X, Y = X + m[5], Y + m[6] end
    colour = W.gs.colour
  elseif not identity() then
    error(NEED_V1)
  end
  local s = W.ex
  if s then
    -- Font expansion: the glyph drawn s times wider about its origin, i.e. the run's matrix
    -- scales x by s (then the current matrix, if any) and its position is X / s.
    matrix = matrix and { s * matrix[1], s * matrix[2], matrix[3], matrix[4], matrix[5], matrix[6] } or { s, 0, 0, 1, 0, 0 }
    mkey = sfmt("%s/%.6f", tostring(mkey or ""), s)
    X = X / s
    W.glyph_matrix = true
  end
  local l = need_line(x, y)
  local run = W.run
  if not run or run.font ~= r.id or run.colour ~= colour or run.count >= 65535 or run.mkey ~= mkey then
    flush_run()
    run = { font = r.id, colour = colour, count = 0, glyphs = {}, text = {}, matrix = matrix, mkey = mkey }
    W.run = run
  end
  if not intable[r.id] then
    intable[r.id] = r
    tablefonts[#tablefonts + 1] = r.id
    tablestale = true
  end
  run.count = run.count + 1
  run.glyphs[run.count] = spack("<I2ff", g, X, Y)
  if W.space and #run.text > 0 then run.text[#run.text + 1] = " " end
  W.space = false
  run.text[#run.text + 1] = text
  local h = l.hash
  h = mix(h, font_key(r)); h = mix(h, g); h = mix(h, floor(x - l.lx + 0.5)); h = mix(h, floor(y - l.ly + 0.5))
  if W.v1 then h = mix(h, W.Mkey) end
  if s then h = mix(h, floor(s * 1000000 + 0.5)) end
  l.hash = mix(h, colour)
end

local function rule_out(x, ytop, w, ht)
  if w <= 0 or ht <= 0 then return end
  local X, Y, colour = px(x), py(ytop + ht), W.colour
  if W.v1 then
    colour = W.gs.colour
    if W.Mlinear then
      -- A rotated or scaled rule: a filled rectangle under the current matrix.
      if W.path_open then fallback("rule inside a path") return end
      local c = {}
      ctm_cmd(c, W.M)
      c[#c + 1] = spack("<Bffff", 10, X, Y, w / SP, ht / SP)
      c[#c + 1] = spack("<B", 22)
      vector_op(x, ytop, tconcat(c))
      need_line(x + w, ytop + ht)
      return
    end
    X, Y = X + W.M[5], Y + W.M[6]
  elseif not identity() then
    error(NEED_V1)
  end
  local l = need_line(x, ytop)
  need_line(x + w, ytop + ht)
  flush_run()
  W.ops[#W.ops + 1] = spack("<BffffI4", 2, X, Y, w / SP, ht / SP, colour)
  W.nops = W.nops + 1
  local h = l.hash
  h = mix(h, 2); h = mix(h, floor(x - l.lx + 0.5)); h = mix(h, floor(ytop - l.ly + 0.5))
  h = mix(h, floor(w + 0.5)); h = mix(h, floor(ht + 0.5))
  if W.v1 then h = mix(h, W.Mkey) end
  l.hash = mix(h, colour)
end


-- A PDF image's box (bp, in its page space) or false for other images.
local image_boxes = {}
local function image_box(path)
  local b = image_boxes[path]
  if b == nil then
    b = false
    if img and img.scan and smatch(string.lower(path), "%.pdf$") then
      scanning_image = true
      local ok, i = pcall(img.scan, { filename = path, pagebox = "crop" })
      scanning_image = false
      if ok and i and i.imagetype == "pdf" and i.bbox then
        local bb = i.bbox
        b = { bb[1] / SP, bb[2] / SP, bb[3] / SP, bb[4] / SP }
      end
    end
    image_boxes[path] = b
  end
  return b
end

local function image_out(n, x, ytop, w, ht)
  local idx = d_getfield(n, "index")
  local path = idx and images[idx]
  if not path then fallback("image") return end
  local l = need_line(x, ytop)
  need_line(x + w, ytop + ht)
  flush_run()
  -- Rasters map the unit square; PDF images their own page space (contract v0.1).
  local m = { w / SP, 0, 0, ht / SP, px(x), py(ytop + ht) }
  local box = image_box(path)
  if box then
    local bw, bh = box[3] - box[1], box[4] - box[2]
    if bw > 0 and bh > 0 then
      local sx, sy = m[1] / bw, m[4] / bh
      m = { sx, 0, 0, sy, m[5] - box[1] * sx, m[6] - box[2] * sy }
    end
  end
  if W.v1 then
    if W.gs.fa ~= 1 then fallback("image under opacity") return end
    m = mmul(m, W.M)
  elseif W.tm then
    m = mmul(m, W.tm)
  end
  W.ops[#W.ops + 1] = spack("<BI4I2ffffff", 3, pool(path), 1, m[1], m[2], m[3], m[4], m[5], m[6])
  W.nops = W.nops + 1
  l.hash = mix(mix(l.hash, 3), idx)
  if W.v1 then l.hash = mix(l.hash, W.Mkey) end
end

local function colour_of(data)
  local c = W.colours[data]
  if c then return c end
  local nums, r, g, b = {}, nil, nil, nil
  for tok in string.gmatch(data, "%S+") do
    local v = tonumber(tok)
    if v then nums[#nums + 1] = v
    else
      local k = #nums
      if tok == "g" and k >= 1 then r, g, b = nums[k], nums[k], nums[k]
      elseif tok == "rg" and k >= 3 then r, g, b = nums[k - 2], nums[k - 1], nums[k]
      elseif tok == "k" and k >= 4 then
        local cy, m, y, kk = nums[k - 3], nums[k - 2], nums[k - 1], nums[k]
        r, g, b = (1 - cy) * (1 - kk), (1 - m) * (1 - kk), (1 - y) * (1 - kk)
      elseif tok == "cs" or tok == "sc" or tok == "scn" then fallback("colour space")
      end
      nums = {}
    end
  end
  if not r then c = W.colour
  else
    local function byte(v) v = floor(v * 255 + 0.5) return v < 0 and 0 or (v > 255 and 255 or v) end
    c = byte(r) * 0x1000000 + byte(g) * 0x10000 + byte(b) * 0x100 + 255
  end
  W.colours[data] = c
  return c
end

local function colorstack(n, x, y)
  local stack = d_getfield(n, "stack") or 0
  local cmd, data = d_getfield(n, "command"), d_getfield(n, "data") or ""
  if W.v1 then
    -- The backend writes the entry (after the change) as a page-mode literal.
    local s = W.cstacks[stack]
    if not s then s = stack == 0 and { "0 g 0 G" } or {} W.cstacks[stack] = s end
    if cmd == 0 then s[math.max(#s, 1)] = data
    elseif cmd == 1 then s[#s + 1] = data
    elseif cmd == 2 then s[#s] = nil
    else return end -- current: writes nothing here
    local top = s[#s]
    if not top then fallback("colour stack " .. stack) return end
    v1_ops(top, x, y, false, true)
    return
  end
  if stack ~= 0 then return end
  local s = W.cstack
  if cmd == 0 then s[#s] = data
  elseif cmd == 1 then s[#s + 1] = data
  elseif cmd == 2 then if #s > 1 then s[#s] = nil end
  end
  W.colour = colour_of(s[#s])
end

local function link_start(n, x, y, box)
  local a = d_getfield(n, "action")
  local kind, target = nil, nil
  if a then
    local at = n_getfield(a, "action_type")
    if at == 1 and n_getfield(a, "named_id") == 1 then kind, target = 2, tostring(n_getfield(a, "action_id"))
    elseif at == 3 then
      local data = n_getfield(a, "data") or ""
      local uri = smatch(data, "/URI%s*(%b())")
      if uri then
        uri = ssub(uri, 2, -2)
        uri = sgsub(uri, "\\(.)", function(c) return c end)
        kind, target = 1, uri
      end
    end
  end
  local h, d = d_getfield(n, "height"), d_getfield(n, "depth")
  if not h or h == RUNNING then h = d_getheight(box) end
  if not d or d == RUNNING then d = d_getdepth(box) end
  -- LuaTeX places annotations at TeX's positions, through the \pdfsetmatrix stack (W.tm) but
  -- not through literal "cm"s (PGF's): the rectangle is the bounding box of the transformed one.
  W.link = { kind = kind, target = target, x = x, y = y, h = h, d = d, box = box, tm = W.tm }
end

-- Named destinations of the last complete PDF (the host writes LIVE/dests.tsv after each one):
-- a head can't know where later destinations land. Re-read when the file changes.
local dests, dests_stamp = {}, nil
local function destination(name)
  local p = LIVE .. "/dests.tsv"
  local a = lfs.attributes(p)
  local stamp = a and (tostring(a.modification) .. ":" .. tostring(a.size)) or ""
  if stamp ~= dests_stamp then
    dests_stamp, dests = stamp, {}
    local text = slurp(p)
    if text then
      for n, pg, y in string.gmatch(text, "([^\t\n]+)\t(%d+)\t([^\n]*)\n") do
        dests[n] = { tonumber(pg), tonumber(y) }
      end
    end
  end
  return dests[name]
end

local function link_end(x)
  local k = W.link
  W.link = nil
  if not k or not k.kind then return end
  local m = k.cont and 0 or W.margin -- LuaTeX adds no margin to a link's later lines
  flush_run()
  local x0, y0, x1, y1 = px(k.x - m), py(k.y + k.d + m), px(x + m), py(k.y - k.h - m)
  if k.tm ~= W.tm then fallback("link across a matrix change") return end
  if k.tm then
    local t = k.tm
    local function at(u, v) return u * t[1] + v * t[3] + t[5], u * t[2] + v * t[4] + t[6] end
    local ax, ay = at(x0, y0)
    local bx, by = at(x1, y0)
    local cx, cy = at(x1, y1)
    local dx, dy = at(x0, y1)
    x0, x1 = math.min(ax, bx, cx, dx), math.max(ax, bx, cx, dx)
    y0, y1 = math.min(ay, by, cy, dy), math.max(ay, by, cy, dy)
  end
  local op
  if k.kind == 2 then
    -- internal: page and top of the destination, when the last complete PDF has it
    local d = destination(k.target)
    if not d or not d[1] or d[1] < 1 or d[1] > 65535 then return end
    local y = d[2]
    if not y or y ~= y then y = W.ph end -- no y: the top of the page
    op = spack("<BffffBI2f", 4, x0, y0, x1, y1, 0, d[1], y)
  else
    op = spack("<BffffBI4", 4, x0, y0, x1, y1, k.kind, pool(k.target))
  end
  W.ops[#W.ops + 1] = op
  W.nops = W.nops + 1
  local th = hash_string(mix(0xcbf29ce484222325, 4), k.target)
  if W.line then W.line.hash = mix(mix(W.line.hash, th), floor(x - k.x)) else
    -- a link outside any line gets a line of its own
    W.lines[#W.lines + 1] = spack("<ffffi8I2I4I4I4", x0, y0, x1, y1, th, 0xFFFF, 0, W.nops - 1, 1)
  end
end

local function whatsit(n, x, y, box)
  local w = WHATSIT[d_getsubtype(n)]
  if w == "pdf_dest" then
    local name = d_getfield(n, "dest_id")
    if type(name) == "string" and #name <= 255 and name:match("^leaf%.[%w%.]+$") then
      local X, Y = px(x), py(y)
      if W.tm then
        local t = W.tm
        X, Y = t[1] * X + t[3] * Y + t[5], t[2] * X + t[4] * Y + t[6]
      end
      W.anchors[#W.anchors + 1] = spack("<s2ff", name, X, Y)
    end
  end
  if W.v1 then
    -- \pdfsave, \pdfrestore and \pdfsetmatrix are origin-mode literals "q", "Q" and
    -- "a b c d 0 0 cm" to LuaTeX's backend.
    -- They also make the matrix stack LuaTeX places annotations with (W.tm, as in v0).
    if w == "pdf_save" then
      W.tstack[#W.tstack + 1] = W.tm or false
      v1_ops("q", x, y, true)
      return
    elseif w == "pdf_restore" then
      local t = W.tstack[#W.tstack]
      W.tstack[#W.tstack] = nil
      W.tm = t or nil
      v1_ops("Q", x, y, true)
      return
    elseif w == "pdf_setmatrix" then
      local a, b, c, d = smatch(d_getfield(n, "data") or "", "^%s*(%S+)%s+(%S+)%s+(%S+)%s+(%S+)%s*$")
      a, b, c, d = tonumber(a), tonumber(b), tonumber(c), tonumber(d)
      if not (a and b and c and d) then fallback("setmatrix") return end
      local X, Y = px(x), py(y)
      local m = { a, b, c, d, X - a * X - c * Y, Y - b * X - d * Y }
      W.tm = W.tm and mmul(m, W.tm) or m
      v1_ops(sfmt("%.6f %.6f %.6f %.6f 0 0 cm", a, b, c, d), x, y, true)
      return
    elseif w == "pdf_literal" then
      local data, mode = d_getdata(n), d_getfield(n, "mode")
      if type(data) ~= "string" then fallback("pdf_literal") return end -- not read through pgf_hook
      if mode == 0 then v1_ops(data, x, y, true)
      elseif mode == 1 then v1_ops(data, x, y, false)
      else fallback("pdf_literal mode " .. tostring(mode)) end
      return
    end
  elseif w == "pdf_literal" and type(d_getdata(n)) == "string" then
    error(NEED_V1)
  end
  if w == "pdf_colorstack" then colorstack(n, x, y)
  elseif w == "pdf_start_link" then link_start(n, x, y, box)
  elseif w == "pdf_end_link" then link_end(x)
  elseif w == "pdf_save" then W.tstack[#W.tstack + 1] = W.tm or false
  elseif w == "pdf_restore" then
    local t = W.tstack[#W.tstack]
    W.tstack[#W.tstack] = nil
    W.tm = t or nil
  elseif w == "pdf_setmatrix" then
    local a, b, c, d = smatch(d_getfield(n, "data") or "", "^%s*(%S+)%s+(%S+)%s+(%S+)%s+(%S+)")
    a, b, c, d = tonumber(a), tonumber(b), tonumber(c), tonumber(d)
    if not (a and b and c and d) then fallback("setmatrix") return end
    local X, Y = px(x), py(y)
    local m = { a, b, c, d, X - a * X - c * Y, Y - b * X - d * Y }
    W.tm = W.tm and mmul(m, W.tm) or m
  elseif w == "pdf_literal" or w == "pdf_late_literal" or w == "special" or w == "pdf_annot"
      or w == "late_lua" then
    fallback(w)
  end
end

local hlist_out, vlist_out

local function vf_char(r, c, x, y, depth)
  if depth > 8 then fallback("virtual font depth") return end
  local ch = r.vchars[c]
  local cmds = ch and ch.commands
  if not cmds then fallback("virtual font char") return end
  local cur = r.subs[1]
  local stack = {}
  for _, cmd in ipairs(cmds) do
    local k = cmd[1]
    if k == "font" then cur = r.subs[cmd[2]]
    elseif k == "char" or k == "slot" then
      local sub, cc = cur, cmd[2]
      if k == "slot" then sub, cc = r.subs[cmd[2]], cmd[3] end
      if not sub then fallback("virtual font base") return end
      local sc = sub.chars and sub.chars[cc]
      glyph_out(sub, cc, glyph_text(sub, cc), x, y)
      x = x + (sc and sc.width or 0)
    elseif k == "right" then x = x + cmd[2]
    elseif k == "down" then y = y + cmd[2]
    elseif k == "push" then stack[#stack + 1] = { x, y }
    elseif k == "pop" then local s = table.remove(stack) if s then x, y = s[1], s[2] end
    elseif k == "rule" then rule_out(x, y - cmd[2], cmd[3], cmd[2]) x = x + cmd[3]
    elseif k ~= "nop" then fallback("virtual font " .. tostring(k)) return
    end
  end
end

local function glyph(n, x, y)
  local f = d_getfont(n)
  local r = font_record(f)
  if not r then
    local fd = font.getfont(f)
    fallback("font " .. tostring(fd and fd.name or f))
    return
  end
  local c = d_getchar(n)
  local xo, yo = 0, 0
  if d_getoffsets then xo, yo = d_getoffsets(n) end
  if r.virtual then vf_char(r, c, x + xo, y - yo, 0) return end
  local g
  if r.otf then
    local ch = r.chars and r.chars[c]
    g = ch and ch.index
    if not g then fallback("glyph index") return end
  else
    g = c
  end
  glyph_out(r, g, glyph_text(r, c), x + xo, y - yo)
end

local function has_vlist_child(box)
  local n = d_getlist(box)
  while n do
    if d_getid(n) == ID.vlist then return true end
    n = d_getnext(n)
  end
  return false
end

local function boxdir_ok(box)
  local d = d_getfield(box, "direction")
  if d ~= nil and d ~= 0 then fallback("direction") end
end

-- Box leaders along a horizontal glue (TeX's hlist_out, leader_ship).
local function hleaders(n, leader, gw, cur, y, left, box)
  local lw = d_getwidth(leader)
  if lw <= 0 or gw <= 0 then return end
  local st = d_getsubtype(n)
  local rw = gw + 10
  local edge = cur + rw
  local lx = 0
  if st == 100 then
    local save = cur
    cur = left + lw * floor((cur - left) / lw)
    if cur < save then cur = cur + lw end
  else
    local lq, lr = floor(rw / lw), rw % lw
    if st == 101 then cur = cur + floor(lr / 2)
    else lx = floor(lr / (lq + 1)); cur = cur + floor((lr - (lq - 1) * lx) / 2) end
  end
  while cur + lw <= edge do
    local id = d_getid(leader)
    local sy = y + (d_getshift(leader) or 0)
    if id == ID.hlist then hlist_out(leader, cur, sy, false) else vlist_out(leader, cur, sy) end
    cur = cur + lw + lx
  end
end

local function hitems(head, box, x, y, left)
  local n = head
  while n do
    local id = d_getid(n)
    if id == ID.glyph then
      local w, ef = d_getwidth(n), d_getfield(n, "expansion_factor") or 0
      -- Font expansion (microtype): the PDF draws the glyph scaled by 1 + ef/10^6 and
      -- advances by that much (a run with a scaling matrix, display lists v1).
      W.ex = ef ~= 0 and (1000000 + ef) / 1000000 or nil
      glyph(n, x, y)
      W.ex = nil
      if ef ~= 0 then
        w = d_rangedimensions and d_rangedimensions(box, n, d_getnext(n)) or floor(w * (1000000 + ef) / 1000000 + 0.5)
      end
      x = x + w
    elseif id == ID.glue then
      local st = d_getsubtype(n)
      note_source(n, st == 0 or st == 13 or st == 14) -- user, \spaceskip, \xspaceskip glue
      local w = d_effective_glue(n, box) or d_getwidth(n)
      local leader = d_getleader(n)
      if leader then
        local lid = d_getid(leader)
        if lid == ID.rule then
          local h, d = d_getheight(leader), d_getdepth(leader)
          if h == RUNNING then h = d_getheight(box) end
          if d == RUNNING then d = d_getdepth(box) end
          rule_out(x, y - h, w, h + d)
        else
          hleaders(n, leader, w, x, y, left, box)
        end
      elseif w > 0 then
        W.space = true
      end
      x = x + w
    elseif id == ID.kern then
      note_source(n)
      local k, ef = d_getkern(n) or 0, d_getfield(n, "expansion_factor") or 0
      if ef ~= 0 then
        k = d_rangedimensions and d_rangedimensions(box, n, d_getnext(n)) or floor(k * (1000000 + ef) / 1000000 + 0.5)
      end
      x = x + k
    elseif id == ID.hlist or id == ID.vlist then
      note_source(n)
      local sy = y + (d_getshift(n) or 0)
      if d_getlist(n) then
        if id == ID.hlist then hlist_out(n, x, sy, false) else vlist_out(n, x, sy) end
      end
      x = x + d_getwidth(n)
    elseif id == ID.rule then
      local w, h, d = d_getwidth(n), d_getheight(n), d_getdepth(n)
      if h == RUNNING then h = d_getheight(box) end
      if d == RUNNING then d = d_getdepth(box) end
      local st = d_getsubtype(n)
      if st == 2 then image_out(n, x, y - h, w, h + d)
      elseif st == 0 or (st >= 5 and st <= 8) then rule_out(x, y - h, w, h + d)
      elseif st == 1 or st == 9 then fallback("rule subtype " .. st)
      end
      x = x + w
    elseif id == ID.disc then
      local _, _, rep = d_getdisc(n)
      if rep then x = hitems(rep, box, x, y, left) end
    elseif id == ID.math then
      x = x + (d_effective_glue(n, box) or d_getwidth(n) or 0)
    elseif id == ID.margin_kern then
      x = x + (d_getwidth(n) or 0)
    elseif id == ID.whatsit then
      whatsit(n, x, y, box)
    elseif id == ID.dir then
      local d = d_getfield(n, "direction")
      if d ~= nil and d ~= 0 then fallback("direction") end
    end
    n = d_getnext(n)
  end
  return x
end

-- An hlist whose reference point is (x, y): x its left edge, y its baseline.
function hlist_out(box, x, y, is_line)
  boxdir_ok(box)
  if is_line then
    line_end()
    line_begin(x, y - d_getheight(box), x + d_getwidth(box), y + d_getdepth(box), false)
    note_source(box)
    if W.carry then
      local k = W.carry
      W.carry = nil
      W.link = { kind = k.kind, target = k.target, x = x, y = y, h = d_getheight(box), d = d_getdepth(box), box = box,
                 cont = true }
    end
  end
  hitems(d_getlist(box), box, x, y, x)
  if is_line then
    if W.link and W.link.box == box then
      -- a link that goes on in the next line: close it at the line's right edge (as LuaTeX
      -- does), reopen it there
      local k = W.link
      link_end(x + d_getwidth(box))
      W.carry = k
    end
    line_end()
  elseif W.line and W.line.implicit then
    line_end()
  end
end

-- A vlist whose baseline is at y (its top edge at y - height).
function vlist_out(box, x, y)
  boxdir_ok(box)
  local cur = y - d_getheight(box)
  local n = d_getlist(box)
  while n do
    local id = d_getid(n)
    if id == ID.hlist or id == ID.vlist then
      cur = cur + d_getheight(n)
      local sx = x + (d_getshift(n) or 0)
      if d_getlist(n) then
        if id == ID.hlist then hlist_out(n, sx, cur, not has_vlist_child(n)) else vlist_out(n, sx, cur) end
      end
      cur = cur + d_getdepth(n)
    elseif id == ID.rule then
      local w, h, d = d_getwidth(n), d_getheight(n), d_getdepth(n)
      if w == RUNNING then w = d_getwidth(box) end
      line_end()
      if d_getsubtype(n) == 2 then image_out(n, x, cur, w, h + d) else rule_out(x, cur, w, h + d) end
      line_end()
      cur = cur + h + d
    elseif id == ID.glue then
      local g = d_effective_glue(n, box) or d_getwidth(n)
      local leader = d_getleader(n)
      if leader then
        if d_getid(leader) == ID.rule then
          local w = d_getwidth(leader)
          if w == RUNNING then w = d_getwidth(box) end
          line_end()
          rule_out(x, cur, w, g)
          line_end()
        else
          fallback("vertical leaders")
        end
      end
      cur = cur + g
    elseif id == ID.kern then
      cur = cur + (d_getkern(n) or 0)
    elseif id == ID.whatsit then
      whatsit(n, x, cur, box)
    end
    n = d_getnext(n)
  end
end

-- Writes the display list of the page about to be shipped; returns its path and the reason
-- it needs the PDF too (nil when the list says everything).
local function write_dl(head, pg, gen)
  local box = D.todirect(head)
  local ph = tex.pageheight
  if not ph or ph <= 0 then ph = d_getheight(box) + d_getdepth(box) + 2 * 4736286 end
  local pw = tex.pagewidth
  if not pw or pw <= 0 then pw = d_getwidth(box) + 2 * 4736286 end
  local ho, vo = 4736286, 4736286
  if pdf.getorigin then ho, vo = pdf.getorigin() end
  local function walk(v1)
    local cstack = {}
    for i = 1, #page_stack0 do cstack[i] = page_stack0[i] end
    W = { anchors = {}, ops = {}, nops = 0, lines = {}, pool = {}, poollen = 0, colour = 0x000000FF, colours = {},
          cstack = cstack, tstack = {}, tm = nil, ph = ph / SP, ox = ho + tex.hoffset,
          oy = vo + tex.voffset, margin = pdf.getlinkmargin and pdf.getlinkmargin() or 0, space = false,
          vectors = 0 }
    W.colour = colour_of(cstack[#cstack])
    if v1 then
      v1_begin()
      W.cstacks[0] = cstack
      -- The page starts with the colour the stack has (see page_stack0).
      if cstack[#cstack] ~= "0 g 0 G" then v1_ops(cstack[#cstack], 0, 0, false, true) end
    end
    if d_getid(box) == ID.vlist then vlist_out(box, 0, d_getheight(box))
    else hlist_out(box, 0, d_getheight(box), true) end
    line_end()
  end
  -- Contract v0.1 first; a page with readable literals or transformed material is walked
  -- again as v1 (vectors and matrices), unless the document disabled it (SPRIG_VECTORS=0).
  local ok, err = pcall(walk, false)
  local v1 = false
  if not ok then
    if err ~= NEED_V1 then error(err, 0) end
    if VECTORS then
      v1 = true
      walk(true)
      if not W.fallback and #W.vstack > 0 then fallback("unbalanced q") end
    else
      W.fallback = "vectors"
    end
  end
  if tablestale then write_table() end
  local flags = (W.fallback and 1 or 0) + (v1 and 2 or 0) + (#W.anchors > 0 and 4 or 0)
  -- Glyph runs with matrices (expansion) need contract v1; without vector commands the page
  -- keeps line-level damage (flag 2 off).
  local v1file = v1 or W.glyph_matrix
  if W.fallback and not DLCHECK then
    -- the page goes as a PDF: no display list
    local why = W.fallback
    W = {}
    return false, why
  end
  dl_seq = dl_seq + 1
  local p = sfmt("%s/dl/g%d-p%d-%d-%d.ldl", LIVE, gen, pg, getpid(), dl_seq)
  local f = io.open(p, "wb")
  if not f then return nil end
  f:write(spack("<c4I2I2ff", v1file and "LDL1" or "LDL0", v1file and 1 or 0, flags, pw / SP, ph / SP),
          spack("<I4", #W.lines), tconcat(W.lines),
          spack("<I4", W.nops), tconcat(W.ops), spack("<I4", W.poollen), tconcat(W.pool))
  if #W.anchors > 0 then f:write(spack("<I4", #W.anchors), tconcat(W.anchors)) end
  f:close()
  local why = W.fallback
  W = {}
  return p, why
end

-- After every page this process ships: what the page left on colour stack 0 (page_stack0).
local function colorstack_after(head) colorstack_scan(D.todirect(head)) end

-- On pages it does not emit, the runner looks up the fonts they use, so that the snapshots after
-- them hold the font records (map line, encoding, file paths) and heads don't redo that work.
local function warm_fonts(n)
  while n do
    local id = d_getid(n)
    if id == ID.glyph then
      local f = d_getfont(n)
      if fontrec[f] == nil then font_record(f) end
    elseif id == ID.hlist or id == ID.vlist then
      local l = d_getlist(n)
      if l then warm_fonts(l) end
    end
    n = d_getnext(n)
  end
end

-- PGF writes its drawing operators with \pgfsys@invoke{<ops>} = \pdfextension literal{<ops>}.
-- Such literal nodes keep their text as a token list that Lua cannot read back at shipout,
-- so the page would fall back to its PDF. With display lists on, \pgfsys@invoke becomes a Lua
-- function making the very same node from the string (same mode, same text: the PDF does not
-- change), which the page walker can then turn into vector operators. Only when the macro has
-- exactly PGF's LuaTeX definition (pgfsys-luatex.def); otherwise PGF's pages fall back.
local PGF_INVOKE = "#1->\\pdfextension literal{#1}"
local PGF_UNSTACKED = "#1->\\pdfextension literal{\\csname \\string \\color@ #1\\endcsname }"
local function pgf_hook()
  if not VECTORS or not token or not token.get_meaning or not token.set_lua then return end
  if token.get_meaning("pgfsys@invoke") ~= PGF_INVOKE then return end
  local nd = node.direct
  local scan_string, new, setfield, setdata, write = token.scan_string, nd.new, nd.setfield, nd.setdata, nd.write
  local WH, LIT = node.id("whatsit"), node.subtype("pdf_literal")
  local functions = lua.get_functions_table()
  local function slot(name)
    if luatexbase and luatexbase.new_luafunction then return luatexbase.new_luafunction(name) end
    return #functions + 1
  end
  -- \pdfextension literal{<text>}: <text> is expanded like an \edef, and so is it by scan_string.
  local function literal()
    local n = new(WH, LIT)
    setfield(n, "mode", 0)
    setdata(n, scan_string())
    write(n)
  end
  local invoke = slot("sprig.pgf_invoke")
  functions[invoke] = literal
  token.set_lua("pgfsys@invoke", invoke, "global")
  -- Colour changes inside pictures: \pdfextension literal{\csname\string\color@#1\endcsname}.
  -- The argument goes back in front of the input, wrapped the same way, for scan_string.
  if token.get_meaning("pgfsys@color@unstacked") == PGF_UNSTACKED and token.put_next and token.scan_toks
      and token.get_next and token.create then
    local get_next, put_next, scan_toks = token.get_next, token.put_next, token.scan_toks
    local pre = { token.create(123, 1), token.create("csname"), token.create("string"), token.create("color@") }
    local post = { token.create("endcsname"), token.create(125, 2) }
    local unstacked = slot("sprig.pgf_color_unstacked")
    functions[unstacked] = function()
      local t = get_next()
      while t.cmdname == "spacer" do t = get_next() end -- an undelimited argument skips spaces
      local arg
      if t.cmdname == "left_brace" then
        put_next(t)
        arg = scan_toks(false, false)
      else
        arg = { t }
      end
      local list = { pre[1], pre[2], pre[3], pre[4] }
      for i = 1, #arg do list[#list + 1] = arg[i] end
      list[#list + 1] = post[1]
      list[#list + 1] = post[2]
      put_next(list)
      literal()
    end
    token.set_lua("pgfsys@color@unstacked", unstacked, "global")
  end
end

return {
  write = write_dl,
  warm_fonts = warm_fonts,
  colorstack_after = colorstack_after,
  preload = ctx.fonts.preload,
  pgf_hook = pgf_hook,
  tablepath = function() return dl_tablepath end,
  scanning_image = function() return scanning_image end,
}
