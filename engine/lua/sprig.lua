-- sprig.lua: LuaTeX init script (lualatex --lua=sprig.lua) for Sprig, the engine of Leaf's
-- live preview. The host (engine/src) starts it and reads its events; see docs/sprig.md.
--
-- What it does, in one process tree started by the host:
--   * serves every \input/\openin read from memory, with the editor's unsaved buffers
--     (overlay) taking precedence over the disk, and records how many lines of each user
--     file TeX has consumed;
--   * at the start of the main file, after \begin{document} and after the pages the host
--     plans, it forks a frozen snapshot that waits on a FIFO; the host resumes the best
--     snapshot that has not yet read an edited line, and the snapshot forks a fresh "head"
--     that re-typesets from there;
--   * for the pages Leaf wants it either writes a display list at shipout
--     (sprig/displaylist.lua), or forks a short-lived "finisher" that ends TeX right after
--     the page (tex.finish) into a private copy of the PDF, giving a complete PDF whose last
--     page is the new page, then _exit()s.
--
-- Fork discipline (a runaway fork once took a machine down, so this is strict):
--   * only a process whose role is "runner" (the root engine or a resumed head) forks
--     snapshots and finishers; it keeps at most MAXSNAP snapshots alive and MAXFIN finishers
--     running;
--   * only a "snapshot" forks heads, one at a time (the previous head is killed first);
--   * every child sets its role before doing anything else; a finisher unregisters the page
--     callback, arms alarm(), ends with _exit() and never relies on tex.finish() returning;
--   * every process exits when the host's lifeline pipe closes; the host also caps the
--     process count and memory of the whole process group and kills it on exit.
--
-- Security: ffi is captured here, before LuaTeX hides it, and kept in locals only. Document
-- code runs with shell escape disabled (--no-shell-escape) and, after lockdown()
-- (sprig/sandbox.lua), without io.popen/os.execute/os.spawn/os.exec/os.kpsepopen/
-- package.loadlib, without the debug functions that could reach our upvalues, without
-- binary chunks in load(), and with file mutations limited to the live directory and the
-- TeX font cache.
--
-- The parts in sprig/ are loaded with loadfile at init, before any document code runs, and
-- kept in locals (never in package.loaded or _G), like everything else here.

local LIVE    = os.getenv("SPRIG_DIR")
local EVFD    = tonumber(os.getenv("SPRIG_EVENT_FD") or "")
local LIFEFD  = tonumber(os.getenv("SPRIG_LIFE_FD") or "")
if not (LIVE and EVFD and LIFEFD) then
  -- Not started by the host: behave as plain lualatex, never fork.
  return
end

-- A part of this script: sprig/<name>.lua next to it, as a function taking a context table.
local PARTS = (string.match(debug.getinfo(1, "S").source, "^@(.*)/[^/]*$") or ".") .. "/sprig/"
local function part(name)
  local f, err = loadfile(PARTS .. name .. ".lua", "t")
  if not f then error("Sprig: " .. tostring(err), 0) end
  return f
end

local AUX      = os.getenv("SPRIG_AUX_DIR")
-- At most this many snapshots of this runner alive at once (the host kills the ones it does
-- not keep; reap() notices). MAXCREATE bounds how many a runner forks in total.
local MAXSNAP  = tonumber(os.getenv("SPRIG_MAX_SNAPSHOTS") or "40")
local MAXCREATE = 1000
local MAXFIN   = tonumber(os.getenv("SPRIG_MAX_FINISHERS") or "3")
local UNTIL    = tonumber(os.getenv("SPRIG_UNTIL") or "0")        -- park after this page (0: never)
local EMIT     = tonumber(os.getenv("SPRIG_EMIT_UNTIL") or "0")   -- emit page PDFs up to this page
local HEAD_TIMEOUT = tonumber(os.getenv("SPRIG_HEAD_TIMEOUT") or "300")
local FIN_TIMEOUT  = 30
-- "pdftex": the project's final engine is pdfLaTeX. Load luatex85 (pdfTeX primitive names such
-- as \pdfminorversion) in front of the main file's first line, keeping line numbers unchanged.
local COMPAT = os.getenv("SPRIG_COMPAT")
-- Lua's mark phase writes to every live object, so a collection in the runner un-shares
-- (copy-on-write) the whole Lua heap from every snapshot forked before it. The runner
-- therefore stops the collector after the preamble and only collects (once) when the heap
-- has grown by GC_LIMIT_KB since the last collection. SPRIG_GC=normal keeps Lua's default.
local GC_MODE = os.getenv("SPRIG_GC") or "stop"
local GC_LIMIT_KB = (tonumber(os.getenv("SPRIG_GC_LIMIT_MB") or "512") or 512) * 1024
local gc_base = 0

local ffi = require("ffi")
local ffi_cdef, ffi_new, ffi_cast, ffi_string = ffi.cdef, ffi.new, ffi.cast, ffi.string
local C = ffi.C
ffi_cdef[[
typedef struct { int fd; short events; short revents; } leaf_pollfd;
int fork(void);
int getpid(void);
void _exit(int);
int fcntl(int, int, ...);
long lseek(int, long, int);
int open(const char *, int, ...);
int close(int);
int dup2(int, int);
long write(int, const char *, unsigned long);
long read(int, char *, unsigned long);
int clonefile(const char *, const char *, unsigned int);
int truncate(const char *, long);
int unlink(const char *);
int rename(const char *, const char *);
unsigned int alarm(unsigned int);
int waitpid(int, int *, int);
int kill(int, int);
int mkfifo(const char *, unsigned short);
int poll(leaf_pollfd *, unsigned int, int);
int fstat(int, void *);
int creat(const char *, unsigned short);
typedef struct { int faults, pageins, cow_faults, msgs_sent, msgs_recv, sc_mach, sc_unix, csw; } leaf_tei;
int task_info(unsigned int, int, leaf_tei *, unsigned int *);
unsigned int mach_task_self_;
]]
ffi = nil -- only the captured locals above remain

-- Copy-on-write faults taken by this process (Mach TASK_EVENTS_INFO). Every COW fault in the
-- runner leaves the original page held by older snapshots only, so the runner's count since
-- the first fork bounds the snapshots' private memory (16 KiB pages). -1 when unavailable.
local tei, tei_n = ffi_new("leaf_tei[1]"), ffi_new("unsigned int[1]")
local function cow_faults()
  tei_n[0] = 8
  local ok, r = pcall(function() return C.task_info(C.mach_task_self_, 2, tei, tei_n) end)
  if ok and r == 0 then return tei[0].cow_faults end
  return -1
end
local cow_at_fork = -1

local O_RDONLY, O_WRONLY, O_RDWR, O_NONBLOCK = 0, 1, 2, 4
local F_GETFL, F_GETPATH = 3, 50
local SEEK_SET, SEEK_CUR = 0, 1
local POLLIN = 1
local WNOHANG = 1
local SIGKILL = 9
local MAXFD = 256

-- LIVE must be the canonical path: privatize() compares it with F_GETPATH results, which are
-- always canonical (/private/var/..., not /var/...). The host canonicalizes it too.
do
  local dfd = C.open(LIVE, O_RDONLY)
  if dfd >= 0 then
    local buf = ffi_new("char[1024]")
    if C.fcntl(dfd, F_GETPATH, ffi_cast("char *", buf)) == 0 then LIVE = ffi_string(buf) end
    C.close(dfd)
  end
end
local HUGE = 2^40

local rawregister = callback.register
local now = os.gettimeofday
local getenv = os.getenv
local sfmt, sfind, ssub, sgsub, smatch = string.format, string.find, string.sub, string.gsub, string.match
local tconcat = table.concat

-- ---------------------------------------------------------------------------
-- State (copied into every fork)

local role = "runner"      -- runner | snapshot | finisher
local gen = tonumber(getenv("SPRIG_GEN") or "0") or 0 -- generation: bumped by the host at each resume
local page = 0             -- pages shipped in this lineage
local t_start = now()      -- start of this run (root) or of this resume (head)
local nsnap = 0            -- snapshots forked by this runner
local snapkids = {}        -- pids of this runner's snapshots still alive
local nalive = 0
local finishers = {}       -- outstanding finisher pids of this runner
local nfin = 0
local pending = nil        -- checkpoint to take at the next read: "start" | "begindoc" | "page" | "park"
local pending_file = nil   -- only at a read of this file (nil: any read)
local mainfile = nil
local files = {}           -- tracked path -> { lines = {...} }
local overlay = {}         -- tracked path -> text from the editor
local consumed = {}        -- tracked path -> lines handed to TeX (HUGE once closed or at EOF)
local wmap = {}            -- name written with \openout -> actual private path
local nwrites = 0
local syncfile = nil       -- private SyncTeX stream, including its inherited prefix
local outpdf = nil         -- actual path of this process's PDF
local CWD = lfs.currentdir()
local untracked = nil      -- path prefixes that are never edited (TeX Live trees, live dir)
-- From the host's plan file (one per generation):
local snap_pages = nil     -- page -> true: take a page snapshot only there (nil: every page)
local want_pages = nil     -- page -> true: emit PDFs only for these pages (nil: all up to EMIT)
local dirty = nil          -- path -> first line that differs from what Leaf shows (nil: unknown)
local changed = true       -- has this lineage read a dirty line? (pages before it are unchanged)
local planned_upto = 0     -- pages up to here were considered for a planned page snapshot
local DLMODE = getenv("SPRIG_PAGE_FORMAT") == "dl" -- display lists instead of page PDFs
local DLCHECK = getenv("SPRIG_DL_CHECK") == "1"    -- and a PDF of every page too (validation)
local inputs = {}          -- SyncTeX tag -> path: files opened by \input, in order
local images = {}          -- image index -> path: images found, in order
local displaylist = nil    -- the display-list module (sprig/displaylist.lua), in DLMODE
local dl_pending = nil     -- { page, path, why, delivered }: the display list pre_shipout wrote
local register_display_lists -- after the preamble: the shipout filter and the PGF hook (below)
local VECTORS = getenv("SPRIG_VECTORS") ~= "0" -- pages with PGF/TikZ literals as vector display lists
-- Edit-local checkpoint (plan line "hot <line> <path>"): one snapshot taken when the reader is
-- about to hand line <line> of <path> to TeX, i.e. right before the paragraph being edited.
local hot_file, hot_line, hot_taken = nil, nil, false
local reads = 0            -- lines handed to TeX in this lineage (orders snapshots after one page)
-- Reference refresh (plan line "aux <dir>"): the auxiliary files the last complete run wrote,
-- read before the build directory's. Kept by the lineage (its snapshots read them).
local refresh_aux = nil

-- ---------------------------------------------------------------------------
-- Events to the host: one JSON object per line on EVFD (atomic below PIPE_BUF = 512 bytes;
-- larger events go through a side file and a short {"ev":"ref"} line).

local function jstr(s)
  return '"' .. sgsub(s, '[%c"\\]', function(c)
    if c == '"' then return '\\"' elseif c == '\\' then return '\\\\'
    elseif c == '\n' then return '\\n' elseif c == '\t' then return '\\t'
    else return sfmt('\\u%04x', c:byte()) end
  end) .. '"'
end

local function json(v)
  local t = type(v)
  if t == "string" then return jstr(v)
  elseif t == "number" then
    if v ~= v or v == HUGE or v == -HUGE then return "-1" end
    if v == math.floor(v) and math.abs(v) < 2^53 then return sfmt("%d", v) end
    return sfmt("%.3f", v)
  elseif t == "boolean" then return tostring(v)
  elseif t == "table" then
    local parts = {}
    if #v > 0 then
      for i = 1, #v do parts[i] = json(v[i]) end
      return "[" .. tconcat(parts, ",") .. "]"
    end
    local keys = {}
    for k in pairs(v) do keys[#keys + 1] = tostring(k) end
    table.sort(keys)
    for i, k in ipairs(keys) do parts[i] = jstr(k) .. ":" .. json(v[k]) end
    return "{" .. tconcat(parts, ",") .. "}"
  end
  return "null"
end

local nref = 0
local function emit(tbl)
  local s = json(tbl) .. "\n"
  if #s > 500 then
    nref = nref + 1
    local p = sfmt("%s/ev/%d-%d.json", LIVE, C.getpid(), nref)
    local f = io.open(p, "wb")
    if f then f:write(s) f:close() end
    s = json({ ev = "ref", path = p }) .. "\n"
  end
  local off = 0
  while off < #s do
    local n = C.write(EVFD, ssub(s, off + 1), #s - off)
    if n <= 0 then C._exit(0) end -- host gone
    off = off + n
  end
end

local function ms() return math.floor((now() - t_start) * 10000 + 0.5) / 10 end

-- ---------------------------------------------------------------------------
-- Paths

local function normalize(p)
  if ssub(p, 1, 1) ~= "/" then p = CWD .. "/" .. p end
  local out = {}
  for part in p:gmatch("[^/]+") do
    if part == ".." then out[#out] = nil
    elseif part ~= "." then out[#out + 1] = part end
  end
  return "/" .. tconcat(out, "/")
end

local function exists(p)
  if overlay[p] then return true end
  return lfs.attributes(p, "mode") == "file"
end

local function prefix_list()
  if untracked then return untracked end
  untracked = { LIVE .. "/" }
  if AUX then untracked[#untracked + 1] = AUX .. "/" end
  for _, v in ipairs({ "TEXMFROOT", "TEXMFDIST", "TEXMFSYSVAR", "TEXMFSYSCONFIG", "TEXMFVAR",
                       "TEXMFCONFIG", "TEXMFHOME", "TEXMFLOCAL" }) do
    local ok, val = pcall(kpse.var_value, v)
    if ok and val and val ~= "" then untracked[#untracked + 1] = normalize(val) .. "/" end
  end
  return untracked
end

local function tracked(p)
  for _, pre in ipairs(prefix_list()) do
    if ssub(p, 1, #pre) == pre then return false end
  end
  return true
end

-- Inside a TeX Live tree (not the project, not the live or build directories).
local function texlive_path(p)
  local list = prefix_list()
  for i = AUX and 3 or 2, #list do
    local pre = list[i]
    if ssub(p, 1, #pre) == pre then return true end
  end
  return false
end

local function readfile(p)
  local f = io.open(p, "rb")
  if not f then return nil end
  local s = f:read("a")
  f:close()
  return s
end

-- TeX input lines: split on \n, drop trailing \r, spaces and tabs (as TeX's input_ln does).
local function split(s)
  local lines, n, pos, len = {}, 0, 1, #s
  while pos <= len do
    local e = sfind(s, "\n", pos, true)
    local line
    if e then line = ssub(s, pos, e - 1) pos = e + 1 else line = ssub(s, pos) pos = len + 1 end
    n = n + 1
    lines[n] = smatch(line, "^(.-)[ \t\r]*$")
  end
  return lines
end

local function filerec(p)
  local rec = files[p]
  if not rec then
    rec = { lines = split(overlay[p] or readfile(p) or "") }
    files[p] = rec
  end
  return rec
end

-- The FIFO carries numbers only. LIVE can contain whitespace, including
-- when the project name forms part of the cache directory.
local function generation_file(ext)
  local s = readfile(LIVE .. "/ov/" .. gen .. ext)
  if not s then
    emit({ ev = "error", msg = "Missing Sprig input " .. ext, gen = gen })
    C._exit(1)
  end
  return s
end

local function apply_overlay()
  local s = generation_file(".txt")
  local pos = 1
  while pos <= #s do
    local nl = sfind(s, "\n", pos, true); if not nl then break end
    local p = ssub(s, pos, nl - 1)
    local nl2 = sfind(s, "\n", nl + 1, true); if not nl2 then break end
    local len = tonumber(ssub(s, nl + 1, nl2 - 1)) or 0
    local text = ssub(s, nl2 + 1, nl2 + len)
    pos = nl2 + len + 2
    overlay[p] = text
    if files[p] then files[p].lines = split(text) end
  end
end

-- The host's plan for a run. Lines:
--   snap * | snap <page> <page> ...     where to take page snapshots
--   want * | want <page> <page> ...     pages whose PDFs Leaf wants (visible pages)
--   dirty * | dirty                     * : unknown, every page counts as changed; otherwise
--   d <line> <path>                     the first line of <path> that differs from the text of
--                                       the pages Leaf shows (pages shipped before reading it
--                                       are unchanged and need no PDF)
--   hot <line> <path>                   take an edit-local snapshot before that line
--   aux <dir>                           reference refresh: read auxiliary files from <dir> first
local function page_set(rest)
  if rest == "*" then return nil end
  local t = {}
  for n in rest:gmatch("%d+") do t[tonumber(n)] = true end
  return t
end

local function read_plan()
  snap_pages, want_pages, dirty, changed = nil, nil, nil, true
  hot_file, hot_line, hot_taken = nil, nil, false
  planned_upto = page
  local s = generation_file(".plan")
  for line in s:gmatch("[^\n]+") do
    local key, rest = smatch(line, "^(%S+)%s*(.-)$")
    if key == "snap" then snap_pages = page_set(rest)
    elseif key == "want" then want_pages = page_set(rest)
    elseif key == "dirty" then dirty = rest ~= "*" and {} or nil
    elseif key == "aux" then
      -- A reference refresh: the auxiliary files the last complete run wrote (read first).
      refresh_aux = rest ~= "" and rest or nil
    elseif key == "hot" then
      local n, f = smatch(rest, "^(%d+) (.+)$")
      if n then hot_file, hot_line = f, tonumber(n) end
    elseif key == "d" and dirty then
      local n, f = smatch(rest, "^(%d+) (.+)$")
      if n then dirty[f] = tonumber(n) end
    end
  end
  changed = dirty == nil
  if dirty then
    for f, n in pairs(dirty) do
      if (consumed[f] or 0) >= n then changed = true end
    end
  end
end

-- ---------------------------------------------------------------------------
-- Lockdown of document-reachable Lua (sprig/sandbox.lua)

local shell_attempts = 0
local lockdown = part("sandbox")({
  LIVE = LIVE, normalize = normalize, texlive_path = texlive_path,
  on_denied = function(what, arg)
    -- Reported so the host can fall back to latexmk (the first few times, by the runner).
    shell_attempts = shell_attempts + 1
    if role == "runner" and shell_attempts <= 3 then
      emit({ ev = "shell", what = what, cmd = type(arg) == "string" and ssub(arg, 1, 200) or "", gen = gen })
    end
  end,
})

-- ---------------------------------------------------------------------------
-- File descriptors: after a fork, give the child private copies of every file it writes
-- (PDF, \openout files) and private offsets for every file it reads (included images).

local statbuf = ffi_new("uint8_t[256]")
local pathbuf = ffi_new("char[1024]")
local pathptr = ffi_cast("char *", pathbuf)

local function open_files()
  local list = {}
  for fd = 3, MAXFD - 1 do
    if fd ~= EVFD and fd ~= LIFEFD and C.fstat(fd, statbuf) == 0 then
      local mode = statbuf[4] + statbuf[5] * 256
      if mode - mode % 4096 == 32768 and C.fcntl(fd, F_GETPATH, pathptr) == 0 then -- S_IFREG
        local fl = C.fcntl(fd, F_GETFL)
        list[#list + 1] = { fd = fd, path = ffi_string(pathbuf), off = tonumber(C.lseek(fd, 0, SEEK_CUR)),
                            w = (fl % 4) ~= O_RDONLY }
      end
    end
  end
  return list
end

local function basename(p) return smatch(p, "([^/]*)$") end

local function to_devnull(fd)
  local z = C.open("/dev/null", O_WRONLY)
  if z >= 0 then C.dup2(z, fd) C.close(z) end
end

-- Copy the first `off` bytes of `src` into `dst` (an APFS clone when possible).
local function copy_prefix(entry, dst)
  local src, off = entry.path, entry.off
  C.unlink(dst)
  if off == 0 then
    -- Before the first page, TeX often still holds the entire prefix in
    -- stdio. The child already inherited it, so there is nothing to clone.
    return C.creat(dst, 384)
  end
  if C.clonefile(src, dst, 0) ~= 0 then
    -- A runner can publish its completed sidecar between fork and clone.
    -- The inherited descriptor still identifies the original inode.
    if C.fcntl(entry.fd, F_GETPATH, pathptr) == 0 then src = ffi_string(pathbuf) end
    local s = readfile(src)
    if not s or #s < off then return -1 end
    local f = io.open(dst, "wb")
    if not f then return -1 end
    local ok = f:write(ssub(s, 1, off))
    if not f:close() or not ok then return -1 end
  end
  if C.truncate(dst, off) ~= 0 then return -1 end
  return C.open(dst, O_WRONLY)
end

local basenames = {}       -- private path -> original file name
local function origname(p) return basenames[p] or basename(p) end

local function remap(old, new)
  basenames[new] = origname(old)
  if outpdf == old then outpdf = new end
  if syncfile == old or smatch(old, "%.synctex%(busy%)$") then syncfile = new end
  for k, v in pairs(wmap) do if v == old then wmap[k] = new end end
end

-- kind: "snap" | "head" | "fin"; pdfdst: where a finisher puts the PDF.
local function privatize(list, kind, pdfdst)
  local me = C.getpid()
  for i, e in ipairs(list) do
    if e.w then
      local inlive = ssub(e.path, 1, #LIVE + 1) == LIVE .. "/"
      local islog = ssub(e.path, -4) == ".log"
      local dst
      if kind == "fin" then
        if e.path == outpdf then dst = pdfdst end
        if e.path == syncfile then dst = pdfdst .. ".synctex" end
      elseif inlive and not islog then
        dst = sfmt("%s/w/%d-%d-%s", LIVE, me, i, origname(e.path))
      end
      local nfd = dst and copy_prefix(e, dst) or -1
      if nfd >= 0 and C.lseek(nfd, e.off, SEEK_SET) == e.off and C.dup2(nfd, e.fd) >= 0 then
        remap(e.path, dst)
      else
        if e.path == syncfile then syncfile = nil end
        to_devnull(e.fd)
      end
      if nfd >= 0 then C.close(nfd) end
    else
      local nfd = C.open(e.path, O_RDONLY)
      if nfd >= 0 then C.lseek(nfd, e.off, SEEK_SET) C.dup2(nfd, e.fd) C.close(nfd) end
    end
  end
end

-- ---------------------------------------------------------------------------
-- Children bookkeeping

local wstatus = ffi_new("int[1]")
local function reap()
  while true do
    local pid = C.waitpid(-1, wstatus, WNOHANG)
    if pid <= 0 then break end
    if finishers[pid] then finishers[pid] = nil nfin = nfin - 1 end
    if snapkids[pid] then snapkids[pid] = nil nalive = nalive - 1 end
  end
end

local pfd = ffi_new("leaf_pollfd[2]")
local function host_alive()
  pfd[0].fd = LIFEFD pfd[0].events = POLLIN pfd[0].revents = 0
  return C.poll(pfd, 1, 0) == 0
end

local function cons_copy()
  local t = {}
  for p, n in pairs(consumed) do t[p] = n end
  return t
end

-- ---------------------------------------------------------------------------
-- Snapshots

-- Turn the current process into a frozen snapshot. Returns only in a resumed head.
local function park(kind)
  role = "snapshot"
  C.alarm(0)
  local me = C.getpid()
  local fifo = sfmt("%s/ctl/%d", LIVE, me)
  C.unlink(fifo)
  if C.mkfifo(fifo, 384) ~= 0 then C._exit(0) end
  local cfd = C.open(fifo, O_RDWR + O_NONBLOCK)
  if cfd < 0 then C._exit(0) end
  emit({ ev = "snap", pid = me, kind = kind, page = page, gen = gen, ms = ms(), cons = cons_copy(),
         lua_kb = math.floor(collectgarbage("count")), cow = cow_at_fork, reads = reads,
         hot = kind == "hot" and sfmt("%d %s", hot_line or 0, hot_file or "") or nil })
  local head = nil
  local buf = ffi_new("char[4096]")
  local pending_cmd = ""
  while true do
    pfd[0].fd = cfd pfd[0].events = POLLIN pfd[0].revents = 0
    pfd[1].fd = LIFEFD pfd[1].events = POLLIN pfd[1].revents = 0
    local r = C.poll(pfd, 2, 2000)
    while C.waitpid(-1, wstatus, WNOHANG) > 0 do end
    if r > 0 and pfd[1].revents ~= 0 then C.unlink(fifo) C._exit(0) end -- host gone
    if r > 0 and pfd[0].revents ~= 0 then
      local n = tonumber(C.read(cfd, buf, 4096))
      if n > 0 then pending_cmd = pending_cmd .. ffi_string(buf, n) end
      while true do
        local nl = sfind(pending_cmd, "\n", 1, true)
        if not nl then break end
        local line = ssub(pending_cmd, 1, nl - 1)
        pending_cmd = ssub(pending_cmd, nl + 1)
        local cmd, a, b, c = smatch(line, "^(%S+)%s*(%d*)%s*(%d*)%s*(%d*)$")
        if cmd == "quit" then
          if head then C.kill(head, SIGKILL) end
          C.unlink(fifo)
          C._exit(0)
        elseif cmd == "resume" then
          if head then C.kill(head, SIGKILL) C.waitpid(head, wstatus, 0) head = nil end
          local list = open_files()
          local t0 = now()
          local pid = C.fork()
          if pid == 0 then
            -- The new head: continue typesetting from this snapshot.
            role = "runner"
            C.close(cfd)
            gen = tonumber(a) or gen
            UNTIL = tonumber(b) or 0
            EMIT = tonumber(c) or 0
            t_start = t0
            nsnap, finishers, nfin = 0, {}, 0
            snapkids, nalive = {}, 0
            pending, pending_file = nil, nil
            C.alarm(HEAD_TIMEOUT)
            privatize(list, "head")
            apply_overlay()
            read_plan()
            emit({ ev = "head", pid = C.getpid(), from = me, page = page, gen = gen, ms = ms() })
            return
          elseif pid > 0 then
            head = pid
          end
        end
      end
    end
  end
end

local function checkpoint()
  local kind = pending
  pending, pending_file = nil, nil
  if role ~= "runner" then return end
  if kind == "start" or kind == "begindoc" then
    -- No object streams: the host cuts single pages out of the finished PDFs and reads only
    -- classic cross-reference tables (again after the preamble, which may have changed it).
    if pdf and pdf.setobjcompresslevel then pcall(pdf.setobjcompresslevel, 0) end
  end
  if kind == "begindoc" then
    lockdown()
    if DLMODE then register_display_lists() end
    if GC_MODE == "stop" then
      collectgarbage("collect")
      collectgarbage("stop")
      gc_base = collectgarbage("count")
    end
  elseif GC_MODE == "stop" and gc_base > 0 and collectgarbage("count") - gc_base > GC_LIMIT_KB then
    collectgarbage("collect")
    collectgarbage("stop")
    gc_base = collectgarbage("count")
  end
  reap()
  if not host_alive() then C._exit(0) end
  if kind == "park" then
    park("page")
    return
  end
  if kind == "page" and snap_pages then
    -- Pages shipped without a read in between share one snapshot: take it if any of them
    -- was planned.
    local planned = false
    for p = planned_upto + 1, page do
      if snap_pages[p] then planned = true break end
    end
    planned_upto = page
    if not planned then return end
  end
  if nalive >= MAXSNAP or nsnap >= MAXCREATE then return end
  local list = open_files()
  cow_at_fork = cow_faults()
  local pid = C.fork()
  if pid < 0 then
    emit({ ev = "warning", msg = "fork failed", gen = gen })
  elseif pid == 0 then
    role = "snapshot" -- before anything else
    privatize(list, "snap")
    park(kind)       -- returns only in a resumed head
  else
    nsnap = nsnap + 1
    snapkids[pid] = true
    nalive = nalive + 1
  end
end

-- ---------------------------------------------------------------------------
-- Finishers: one complete PDF ending with the page just shipped.

-- PGF keeps its transparency (ExtGState), pattern and colour-space dictionaries in macros and
-- writes them to reserved objects only at \end{document}. A finisher ends TeX early, so it
-- writes them itself: otherwise the page's /ExtGState points at nothing and opacity is lost.
-- A finisher ends TeX from inside the shipout's \latelua, where LuaTeX refuses to write
-- objects, so it hands the dictionaries to the host, which puts them in the page it cuts.
local function pgf_resources()
  local out = {}
  if not token or not token.get_macro then return out end
  for _, kind in ipairs({ "extgs", "pattern", "colrospaces" }) do
    local num = tonumber(token.get_macro("pgf@sys@pdf@" .. kind .. "@objnum") or "")
    local list = kind == "pattern" and "patterns" or (kind == "colrospaces" and "colorspaces" or kind)
    local body = token.get_macro("pgf@sys@pgf@resource@list@" .. list)
    if num and num > 0 and type(body) == "string" then
      out[#out + 1] = { n = num, d = "<<" .. body .. ">>" }
    end
  end
  return out
end

local function spawn_finisher(files)
  reap()
  while nfin >= MAXFIN do
    local pid = C.waitpid(-1, wstatus, 0)
    if pid <= 0 then break end
    if finishers[pid] then finishers[pid] = nil nfin = nfin - 1 end
    if snapkids[pid] then snapkids[pid] = nil nalive = nalive - 1 end
  end
  if not outpdf then return end
  local list = files or open_files()
  local pg, g = page, gen
  local pid = C.fork()
  if pid == 0 then
    role = "finisher" -- before anything else
    C.alarm(FIN_TIMEOUT)
    rawregister("stop_page_number", nil)
    local dst = sfmt("%s/pages/g%d-p%d-%d.pdf", LIVE, g, pg, C.getpid())
    privatize(list, "fin", dst)
    local okr, res = pcall(pgf_resources)
    if not okr then res = {} end
    rawregister("wrapup_run", function()
      emit({ ev = "page", page = pg, gen = g, pdf = dst, synctex = syncfile, ms = ms(), res = #res > 0 and res or nil })
      C._exit(0)
    end)
    rawregister("stop_run", function() end)
    pcall(tex.finish)
    C._exit(0) -- never rely on tex.finish() returning
  elseif pid > 0 then
    finishers[pid] = true
    nfin = nfin + 1
  end
end

-- ---------------------------------------------------------------------------
-- Callbacks

local function guarded(name, f)
  return function(...)
    local ok, a, b = pcall(f, ...)
    if not ok then
      if role == "finisher" then C._exit(3) end
      if role == "runner" then emit({ ev = "warning", msg = name .. ": " .. tostring(a), gen = gen }) end
      return nil
    end
    return a, b
  end
end

local raw_find_file = kpse.find_file

-- Names TeX asks for, resolved like TeX with --output-directory would: files this run wrote
-- (\openout), the last full build's output directory (.aux, .bbl, .toc, ...), then the
-- main file's directory (editor buffers first). nil: let kpathsea search.
local function resolve_local(name)
  if type(name) ~= "string" or ssub(name, 1, 1) == "|" then return nil end
  local key = sgsub(name, "^%./", "")
  if wmap[key] then return wmap[key] end
  local hasext = smatch(basename(key), "%.[^.]+$") ~= nil
  local bases = {}
  if ssub(key, 1, 1) == "/" then bases[1] = "" else
    if refresh_aux then bases[#bases + 1] = refresh_aux .. "/" end
    if AUX then bases[#bases + 1] = AUX .. "/" end
    bases[#bases + 1] = CWD .. "/"
  end
  for _, base in ipairs(bases) do
    local p = normalize(base .. key)
    if not hasext and exists(p .. ".tex") then return p .. ".tex" end
    if exists(p) then return p end
  end
  return nil
end

local function find_read(id, name)
  if role == "finisher" then return nil end
  if type(name) ~= "string" or ssub(name, 1, 1) == "|" then return nil end -- no pipes
  local p = resolve_local(name)
  if not p then
    local found = raw_find_file(name, "tex")
    if found then p = normalize(found) end
  end
  -- Display lists number \input files in opening order (the main file is 1) and tag their
  -- lines with it (open_read); inputs[path] is the file's number.
  if p and id == 0 and DLMODE then
    inputs[#inputs + 1] = p
    inputs[p] = #inputs
  end
  return p
end

local function find_image(name)
  if role == "finisher" or type(name) ~= "string" then return name end
  local p = resolve_local(name)
  if not p then
    if exists(name) then p = name else p = raw_find_file(name, "graphic/figure") or name end
    if ssub(p, 1, 1) ~= "/" then p = CWD .. "/" .. p end
  end
  -- (img.scan from the display-list code is not an image of the document)
  if not displaylist.scanning_image() then images[#images + 1] = p end
  return p
end

-- LaTeX's \IfFileExists (expl3) asks kpathsea directly, not find_read_file: route TeX-file
-- lookups through the same resolution so it sees the build directory and editor buffers.
kpse.find_file = function(name, fmt, ...)
  if (fmt == nil or fmt == "tex") and role ~= "finisher" then
    local p = resolve_local(name)
    if p then return p end
  end
  return raw_find_file(name, fmt, ...)
end

local function open_read(path)
  local p = normalize(path)
  local is_tracked = tracked(p)
  local rec
  if is_tracked then rec = filerec(p) else rec = { lines = split(readfile(p) or "") } end
  if not mainfile and is_tracked then
    mainfile = p
    lockdown()
    pending, pending_file = "start", p
  end
  local i = 0
  local env = {}
  -- Files read through this callback get SyncTeX tag 0: set the file's number ourselves.
  local tag = DLMODE and tex.set_synctex_tag and inputs[p]
  env.reader = function()
    if hot_line and i + 1 == hot_line and p == hot_file and not hot_taken and role == "runner" then
      -- The edit-local checkpoint: here, before this line is read. A page checkpoint due at
      -- this read becomes it; a park is a snapshot here too; start and begindoc (lockdown,
      -- display-list filter) are never replaced.
      hot_taken = true
      if pending == nil or pending == "page" then pending, pending_file = "hot", nil end
    end
    if pending and (pending_file == nil or pending_file == p) then checkpoint() end
    if role == "finisher" then return nil end
    if tag then tex.set_synctex_tag(tag) end
    i = i + 1
    reads = reads + 1
    local l = rec.lines[i]
    if not changed and dirty then
      local d = dirty[p]
      if d and i >= d then changed = true end
    end
    if is_tracked then
      if l == nil then consumed[p] = HUGE
      elseif i > (consumed[p] or 0) then consumed[p] = i end
      if p == mainfile and l and not pending and smatch(l, "^[^%%]*\\begin%s*{document}") then
        pending, pending_file = "begindoc", p
      end
      if i == 1 and p == mainfile and l and COMPAT == "pdftex" then
        l = "\\RequirePackage{luatex85}" .. l
      end
    end
    return l
  end
  env.close = function()
    if is_tracked then consumed[p] = HUGE end
  end
  return env
end

local function find_write(id, name)
  if role == "finisher" then return "/dev/null" end
  if type(name) ~= "string" or ssub(name, 1, 1) == "|" then return "/dev/null" end
  local key = sgsub(name, "^%./", "")
  nwrites = nwrites + 1
  local p = sfmt("%s/w/%d-o%d-%s", LIVE, C.getpid(), nwrites, sgsub(key, "/", "_"))
  wmap[key] = p
  basenames[p] = basename(key)
  return p
end

local function find_output(name)
  local p = sfmt("%s/w/%d-%s", LIVE, C.getpid(), basename(name))
  outpdf = p
  basenames[p] = basename(name)
  return p
end

-- ---------------------------------------------------------------------------
-- Display lists (SPRIG_PAGE_FORMAT=dl; sprig/displaylist.lua and sprig/fonts.lua). With them, a
-- page Leaf wants is described at shipout by the pre_shipout_filter below instead of a PDF; a
-- page the display list can't express gets a finisher as without display lists.

if DLMODE then
  displaylist = part("displaylist")({
    LIVE = LIVE, getpid = function() return C.getpid() end, inputs = inputs, images = images,
    DLCHECK = DLCHECK, VECTORS = VECTORS, fonts = part("fonts")({ find_file = raw_find_file }),
  })
end

-- Early publication: a display list that describes the page completely (no fallback reason) is
-- final once this filter has written it, as long as no other pre_shipout_filter runs after ours
-- and could still change or discard the box. Nothing executed later during the shipout can
-- change what such a page draws: the pages that have literals, specials, late_lua or
-- annotations fall back to a PDF. So the event goes out now, without waiting for the PDF
-- backend to write the page into the (authoritative) PDF, and stop_page doesn't send it again.
local function filter_is_last()
  if not (luatexbase and luatexbase.callback_descriptions) then return false end
  local ok, list = pcall(luatexbase.callback_descriptions, "pre_shipout_filter")
  return ok and type(list) == "table" and list[#list] == "sprig.dl"
end

local function pre_shipout(head)
  if role ~= "runner" then return true end
  local pg = page + 1
  dl_pending = nil
  if not (pg <= EMIT and changed) then
    pcall(displaylist.warm_fonts, node.direct.todirect(head))
  elseif want_pages == nil or want_pages[pg] == true then
    local ok, p, why = pcall(displaylist.write, head, pg, gen)
    if ok and (p or why) then
      dl_pending = { page = pg, path = p, why = why }
      if p and not why and not DLCHECK and filter_is_last() then
        emit({ ev = "dl", page = pg, gen = gen, dl = p, fonts = displaylist.tablepath() or "", ms = ms(), early = true })
        dl_pending.delivered = true
      end
    else
      emit({ ev = "warning", msg = "display list: " .. ssub(tostring(p), 1, 200), gen = gen })
    end
  end
  pcall(displaylist.colorstack_after, head)
  return true
end

-- Added after the preamble, so that the filter runs after the packages' own shipout filters.
function register_display_lists()
  if luatexbase and luatexbase.add_to_callback then
    displaylist.preload()
    pcall(luatexbase.add_to_callback, "pre_shipout_filter", guarded("pre_shipout_filter", pre_shipout), "sprig.dl")
  end
  local ok, err = pcall(displaylist.pgf_hook)
  if not ok then texio.write_nl("log", "Sprig: PGF pages stay PDFs: " .. tostring(err)) end
end

local function stop_page()
  if role ~= "runner" then return end
  page = page + 1
  -- LuaTeX closes by renaming a process-global jobname.synctex(busy). A
  -- finisher must never rename another runner's stream. Move the open inode
  -- before the first fork at shipout. Subsequent forks clone it in privatize.
  local files
  if page == 1 and not syncfile then
    files = open_files()
    for _, e in ipairs(files) do
      if e.w and ssub(e.path, 1, #LIVE + 1) == LIVE .. "/" and smatch(e.path, "%.synctex%(busy%)$") then
        local dst = sfmt("%s/w/%d-run.synctex", LIVE, C.getpid())
        if C.rename(e.path, dst) == 0 then remap(e.path, dst) e.path = dst end
        break
      end
    end
  end
  local fin = page <= EMIT and changed and (want_pages == nil or want_pages[page] == true)
  local dl = dl_pending
  dl_pending = nil
  if dl and dl.page ~= page then dl = nil end
  emit({ ev = "shipped", page = page, gen = gen, ms = ms(), changed = changed, fin = fin })
  if not host_alive() then C._exit(0) end
  if fin and dl and not dl.path then
    spawn_finisher(files) -- a page the display list can't express: its PDF, as without display lists
  elseif fin and dl and dl.delivered then
    -- published by the shipout filter already (early publication)
  elseif fin and dl then
    emit({ ev = "dl", page = page, gen = gen, dl = dl.path, fonts = displaylist.tablepath() or "", ms = ms(),
           fallback = dl.why, pdf = (dl.why or DLCHECK) and true or nil })
    if dl.why or DLCHECK then spawn_finisher(files) end
  elseif fin then
    spawn_finisher(files)
  end
  if UNTIL > 0 and page >= UNTIL then pending = "park" else pending = "page" end
  pending_file = nil
end

local function show_error()
  local msg = status.lasterrorstring or "error"
  texio.write_nl("term and log", "! " .. msg)
  if role == "runner" then
    emit({ ev = "error", msg = ssub(msg, 1, 300), file = status.filename or "", line = tex.inputlineno or 0,
           page = page + 1, gen = gen })
  end
end

-- End of a runner's run: report the complete PDF. luatexbase owns wrapup_run once the format
-- is loaded, so our handler is added through its API, at the first file read.
local wrapup_added = false
local function open_read_first(path)
  if not wrapup_added and luatexbase and luatexbase.add_to_callback then
    wrapup_added = true
    pcall(luatexbase.add_to_callback, "wrapup_run", function()
      if role == "runner" then
        -- The files this run wrote with \openout (name -> private path), for the host to
        -- compare with what it read (.aux, .toc, ...: reference refresh).
        local writes = {}
        for k, v in pairs(wmap) do writes[k] = v end
        local sidecar = sfmt("%s/pages/g%d-%d.synctex", LIVE, gen, C.getpid())
        if not syncfile or C.rename(syncfile, sidecar) ~= 0 then sidecar = nil end
        emit({ ev = "done", pdf = outpdf or "", synctex = sidecar, pages = page, gen = gen, ms = ms(), cow = cow_faults(), writes = writes })
      end
    end, "sprig")
  end
  return open_read(path)
end

rawregister("find_read_file", guarded("find_read_file", find_read))
rawregister("open_read_file", guarded("open_read_file", open_read_first))
rawregister("find_write_file", guarded("find_write_file", find_write))
rawregister("find_output_file", guarded("find_output_file", find_output))
rawregister("stop_page_number", guarded("stop_page_number", stop_page))
if DLMODE then rawregister("find_image_file", guarded("find_image_file", find_image)) end
rawregister("show_error_message", guarded("show_error_message", show_error))

apply_overlay()
read_plan()
-- lockdown happens at the first read of the main file: locking earlier breaks LuaTeX's own
-- start-up code (luatex-core.lua), and no document code runs before that read.
emit({ ev = "started", pid = C.getpid(), gen = gen })
