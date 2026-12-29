-- ============================================================
-- TT-DRUMCLUTCH Import Kit
-- TimTechlor / TT-DRUMCLUTCH Sampler
--
-- Imports a drum kit from Battery (.kt3), SFZ (.sfz) or an Ableton Drum Rack (.adg)
-- into TT-DRUMCLUTCH: the samples go to the pads (sample A), the kit values
-- (tune, gain, pan, envelope, one-shot, reverse, start, filter ...) go into the
-- parameter block of the kit file (v2). Writes
--   tt-drumclutch-kit.bin  machine format (float32 stream, checked by the FX every ~0.5 s)
--   tt-drumclutch-kit.txt  readable reference (32 lines of paths)
-- and shows an import report: what was read and what could not be converted.
--
-- Usage: Actions -> Show action list -> "New action..." -> load this script once -> run it.
-- Target instance: like "TT-DRUMCLUTCH Load Kit" (focused FX window, selected track, only instance).
--
-- Pure Lua (no Python, no os.execute): gzip/inflate, FastLZ, a small XML reader and the
-- format parsers are part of this file. Specification: KITIMPORT_SPEC.md (sections 1-5).
-- Reference implementation (the Lua code is a port of it): _shared/tt_kitimport.py, tt_kitimport_kt3.py, tt_kitbin.py.
-- Test: TT-DRUMCLUTCH/kitimport_test.lua (with TT_KITIMPORT_LIB the file only returns its function table).
-- ============================================================

local M = {}

-- ------------------------------------------------------------
-- Building blocks: reading bytes
-- ------------------------------------------------------------
local sbyte, schar, sunpack, ssub, sfind = string.byte, string.char, string.unpack, string.sub, string.find
local floor, max, min, log, abs = math.floor, math.max, math.min, math.log, math.abs

-- table of byte values (1-based) -> string, in chunks (string.char has an argument limit)
local function bytes_to_string(t, n)
  local parts, k = {}, 0
  local i = 1
  while i <= n do
    local j = min(i + 3999, n)
    k = k + 1
    parts[k] = schar(table.unpack(t, i, j))
    i = j + 1
  end
  return table.concat(parts)
end
M.bytes_to_string = bytes_to_string

-- UTF-16LE (basic plane characters and surrogate pairs only) -> UTF-8
local function utf16le_to_utf8(s)
  local out, n = {}, 0
  local i, len = 1, #s - (#s % 2)
  while i <= len do
    local cu = sunpack("<I2", s, i)
    i = i + 2
    if cu >= 0xD800 and cu <= 0xDBFF and i <= len then
      local lo = sunpack("<I2", s, i)
      if lo >= 0xDC00 and lo <= 0xDFFF then
        cu = 0x10000 + ((cu - 0xD800) << 10) + (lo - 0xDC00)
        i = i + 2
      end
    end
    n = n + 1
    out[n] = utf8.char(cu)
  end
  return table.concat(out)
end
M.utf16le_to_utf8 = utf16le_to_utf8

-- ------------------------------------------------------------
-- CRC-32 (gzip)
-- ------------------------------------------------------------
local crc_tab
local function crc32(s)
  if not crc_tab then
    crc_tab = {}
    for i = 0, 255 do
      local c = i
      for _ = 1, 8 do
        if c & 1 == 1 then c = 0xEDB88320 ~ (c >> 1) else c = c >> 1 end
      end
      crc_tab[i] = c
    end
  end
  local c = 0xFFFFFFFF
  for i = 1, #s do
    c = crc_tab[(c ~ sbyte(s, i)) & 0xFF] ~ (c >> 8)
  end
  return c ~ 0xFFFFFFFF
end
M.crc32 = crc32

-- ------------------------------------------------------------
-- Inflate (RFC 1951), modelled on puff.c; returns: unpacked string, position after the stream
-- ------------------------------------------------------------
local LBASE = { 3, 4, 5, 6, 7, 8, 9, 10, 11, 13, 15, 17, 19, 23, 27, 31, 35, 43, 51, 59, 67, 83, 99, 115, 131, 163, 195, 227, 258 }
local LEXT  = { 0, 0, 0, 0, 0, 0, 0, 0, 1, 1, 1, 1, 2, 2, 2, 2, 3, 3, 3, 3, 4, 4, 4, 4, 5, 5, 5, 5, 0 }
local DBASE = { 1, 2, 3, 4, 5, 7, 9, 13, 17, 25, 33, 49, 65, 97, 129, 193, 257, 385, 513, 769, 1025, 1537, 2049, 3073, 4097, 6145, 8193, 12289, 16385, 24577 }
local DEXT  = { 0, 0, 0, 0, 1, 1, 2, 2, 3, 3, 4, 4, 5, 5, 6, 6, 7, 7, 8, 8, 9, 9, 10, 10, 11, 11, 12, 12, 13, 13 }
local CLORDER = { 16, 17, 18, 0, 8, 7, 9, 6, 10, 5, 11, 4, 12, 3, 13, 2, 14, 1, 15 }

-- canonical Huffman table from code lengths (lens[0..n-1]); symbols are stored starting at 1
local function huff_build(lens, n)
  local count, offs, symbol = {}, {}, {}
  for l = 0, 15 do count[l] = 0 end
  for s = 0, n - 1 do count[lens[s]] = count[lens[s]] + 1 end
  offs[1] = 0
  for l = 1, 14 do offs[l + 1] = offs[l] + count[l] end
  for s = 0, n - 1 do
    local l = lens[s]
    if l ~= 0 then
      symbol[offs[l]] = s
      offs[l] = offs[l] + 1
    end
  end
  return { count = count, symbol = symbol }
end

local fixed_lit, fixed_dist
local function fixed_tables()
  if not fixed_lit then
    local lens = {}
    for s = 0, 143 do lens[s] = 8 end
    for s = 144, 255 do lens[s] = 9 end
    for s = 256, 279 do lens[s] = 7 end
    for s = 280, 287 do lens[s] = 8 end
    fixed_lit = huff_build(lens, 288)
    local dl = {}
    for s = 0, 29 do dl[s] = 5 end
    fixed_dist = huff_build(dl, 30)
  end
  return fixed_lit, fixed_dist
end

local function inflate(s, pos, max_out)
  local ip = pos or 1
  local bitbuf, bitcnt = 0, 0
  local out, n = {}, 0

  local function bits(need)
    local val = bitbuf
    while bitcnt < need do
      local byte = sbyte(s, ip)
      if not byte then error("inflate: unexpected end of data") end
      ip = ip + 1
      val = val | (byte << bitcnt)
      bitcnt = bitcnt + 8
    end
    bitbuf = val >> need
    bitcnt = bitcnt - need
    return val & ((1 << need) - 1)
  end

  local function decode(h)
    local code, first, index = 0, 0, 0
    local count, symbol = h.count, h.symbol
    for len = 1, 15 do
      if bitcnt == 0 then
        local byte = sbyte(s, ip)
        if not byte then error("inflate: unexpected end of data") end
        ip = ip + 1
        bitbuf, bitcnt = byte, 8
      end
      code = code | (bitbuf & 1)
      bitbuf = bitbuf >> 1
      bitcnt = bitcnt - 1
      local c = count[len]
      if code - c < first then return symbol[index + (code - first)] end
      index = index + c
      first = (first + c) << 1
      code = code << 1
    end
    error("inflate: invalid Huffman code")
  end

  local function codes(lit, dist)
    while true do
      if max_out and n >= max_out then return true end            -- output limit reached (the zlib search only reads the beginning)
      local sym = decode(lit)
      if sym < 256 then
        n = n + 1
        out[n] = sym
      elseif sym == 256 then
        return
      else
        sym = sym - 257
        if sym >= 29 then error("inflate: invalid length symbol") end
        local len = LBASE[sym + 1] + bits(LEXT[sym + 1])
        local ds = decode(dist)
        if ds >= 30 then error("inflate: invalid distance symbol") end
        local d = DBASE[ds + 1] + bits(DEXT[ds + 1])
        if d > n then error("inflate: distance too far back") end
        local src = n - d
        for i = 1, len do out[n + i] = out[src + i] end
        n = n + len
      end
    end
  end

  local stop = false
  repeat
    local last = bits(1)
    local typ = bits(2)
    if typ == 0 then
      bitbuf, bitcnt = 0, 0
      if ip + 3 > #s then error("inflate: unexpected end of data") end
      local len, nlen = sunpack("<I2I2", s, ip)
      ip = ip + 4
      if len ~= (~nlen & 0xFFFF) then error("inflate: stored block length mismatch") end
      if ip + len - 1 > #s then error("inflate: unexpected end of data") end
      for i = 0, len - 1 do out[n + 1 + i] = sbyte(s, ip + i) end
      n = n + len
      ip = ip + len
    elseif typ == 1 then
      local lit, dist = fixed_tables()
      if codes(lit, dist) then stop = true end
    elseif typ == 2 then
      local nlen = bits(5) + 257
      local ndist = bits(5) + 1
      local ncode = bits(4) + 4
      if nlen > 286 or ndist > 30 then error("inflate: bad counts") end
      local lens = {}
      for i = 0, 18 do lens[i] = 0 end
      for i = 1, ncode do lens[CLORDER[i]] = bits(3) end
      local lencode = huff_build(lens, 19)
      local idx = 0
      local ll = {}
      while idx < nlen + ndist do
        local sym = decode(lencode)
        if sym < 16 then
          ll[idx] = sym
          idx = idx + 1
        else
          local prev, rep = 0, 0
          if sym == 16 then
            if idx == 0 then error("inflate: no previous length") end
            prev = ll[idx - 1]
            rep = 3 + bits(2)
          elseif sym == 17 then
            rep = 3 + bits(3)
          else
            rep = 11 + bits(7)
          end
          if idx + rep > nlen + ndist then error("inflate: too many lengths") end
          for _ = 1, rep do
            ll[idx] = prev
            idx = idx + 1
          end
        end
      end
      local litl, distl = {}, {}
      for i = 0, nlen - 1 do litl[i] = ll[i] end
      for i = 0, ndist - 1 do distl[i] = ll[nlen + i] end
      if codes(huff_build(litl, nlen), huff_build(distl, ndist)) then stop = true end
    else
      error("inflate: invalid block type")
    end
  until last == 1 or stop
  return bytes_to_string(out, max_out and min(n, max_out) or n), ip
end
M.inflate = inflate

-- gzip (RFC 1952); check ~= false verifies CRC-32 and ISIZE
local function gunzip(data, check)
  if #data < 18 or sbyte(data, 1) ~= 0x1F or sbyte(data, 2) ~= 0x8B then error("gzip: wrong signature") end
  if sbyte(data, 3) ~= 8 then error("gzip: unknown compression method") end
  local flg = sbyte(data, 4)
  local p = 11
  if flg & 4 ~= 0 then
    local xlen = sunpack("<I2", data, p)
    p = p + 2 + xlen
  end
  if flg & 8 ~= 0 then p = sfind(data, "\0", p, true) + 1 end
  if flg & 16 ~= 0 then p = sfind(data, "\0", p, true) + 1 end
  if flg & 2 ~= 0 then p = p + 2 end
  local out, np = inflate(data, p)
  if check ~= false then
    local crc, isize = sunpack("<I4I4", data, np)
    if isize ~= (#out & 0xFFFFFFFF) then error("gzip: wrong length") end
    if crc ~= crc32(out) then error("gzip: CRC mismatch") end
  end
  return out
end
M.gunzip = gunzip

-- ------------------------------------------------------------
-- Small XML reader (elements, attributes, text of leaf elements only; comments, <?...?>, <!...> are skipped)
-- Node: { tag = , attr = {}, kids = {}, text = "" }
-- ------------------------------------------------------------
local ENT = { amp = "&", lt = "<", gt = ">", quot = '"', apos = "'" }
local function xml_unescape(s)
  if not sfind(s, "&", 1, true) then return s end
  return (s:gsub("&(#?[%w]+);", function(e)
    if ENT[e] then return ENT[e] end
    local num = e:match("^#x(%x+)$")
    if num then return utf8.char(tonumber(num, 16)) end
    num = e:match("^#(%d+)$")
    if num then return utf8.char(tonumber(num)) end
    return nil
  end))
end

local function xml_parse(s)
  local root = { tag = "#doc", attr = {}, kids = {}, text = "" }
  local stack, depth = { root }, 1
  local pos, len = 1, #s
  while true do
    local lt = sfind(s, "<", pos, true)
    if not lt then break end
    local nxt = ssub(s, lt + 1, lt + 1)
    local top = stack[depth]
    if lt > pos then
      local tx = ssub(s, pos, lt - 1)
      if sfind(tx, "%S") then top.text = top.text .. xml_unescape(tx) end
    end
    if nxt == "!" then
      if ssub(s, lt, lt + 3) == "<!--" then
        local e = sfind(s, "-->", lt + 4, true)
        if not e then error("xml: comment not closed") end
        pos = e + 3
      elseif ssub(s, lt, lt + 8) == "<![CDATA[" then
        local e = sfind(s, "]]>", lt + 9, true)
        if not e then error("xml: CDATA not closed") end
        top.text = top.text .. ssub(s, lt + 9, e - 1)
        pos = e + 3
      else
        local e = sfind(s, ">", lt, true)
        if not e then error("xml: declaration not closed") end
        pos = e + 1
      end
    elseif nxt == "?" then
      local e = sfind(s, "?>", lt, true)
      if not e then error("xml: processing instruction not closed") end
      pos = e + 2
    elseif nxt == "/" then
      local e = sfind(s, ">", lt, true)
      if not e then error("xml: closing tag not closed") end
      if depth <= 1 then error("xml: unbalanced closing tag") end
      stack[depth] = nil
      depth = depth - 1
      pos = e + 1
    else
      local _, ne, name = sfind(s, "^([^%s/>]+)", lt + 1)
      if not name then error("xml: bad tag at " .. lt) end
      local node = { tag = name, attr = {}, kids = {}, text = "" }
      local p = ne + 1
      local selfclose = false
      while true do
        local _, we = sfind(s, "^%s*", p)
        p = we + 1
        local c = ssub(s, p, p)
        if c == ">" then
          p = p + 1
          break
        elseif c == "/" then
          selfclose = true
          p = (sfind(s, ">", p, true) or len) + 1
          break
        elseif c == "" then
          error("xml: tag not closed")
        else
          local _, ae, an, q = sfind(s, "^([^%s=/>]+)%s*=%s*([\"'])", p)
          if not an then error("xml: bad attribute at " .. p) end
          local ve = sfind(s, q, ae + 1, true)
          if not ve then error("xml: attribute not closed") end
          node.attr[an] = xml_unescape(ssub(s, ae + 1, ve - 1))
          p = ve + 1
        end
      end
      top.kids[#top.kids + 1] = node
      if not selfclose then
        depth = depth + 1
        stack[depth] = node
      end
      pos = p
    end
  end
  if depth ~= 1 then error("xml: element not closed") end
  return root.kids[1], root
end
M.xml_parse = xml_parse

-- Access helpers: first child with a tag, path "A/B/C", Value attribute as number/text
local function xchild(node, tag)
  if not node then return nil end
  local k = node.kids
  for i = 1, #k do
    if k[i].tag == tag then return k[i] end
  end
  return nil
end
local function xpath(node, path)
  for tag in path:gmatch("[^/]+") do
    node = xchild(node, tag)
    if not node then return nil end
  end
  return node
end
local function xvalue(node, path)
  local n = path and xpath(node, path) or node
  return n and n.attr.Value or nil
end
local function xnum(node, path, default)
  local v = xvalue(node, path)
  local x = v and tonumber(v)
  if x == nil then return default end
  return x
end
local function xkids(node, tag)
  local out = {}
  if node then
    for _, k in ipairs(node.kids) do
      if k.tag == tag then out[#out + 1] = k end
    end
  end
  return out
end
M.xchild, M.xpath, M.xvalue, M.xnum, M.xkids = xchild, xpath, xvalue, xnum, xkids

-- ------------------------------------------------------------
-- File system and paths. All file system access goes through the table fs (REAPER calls; the test replaces it).
-- Paths are UTF-8. Output paths in the kit model: Windows notation with backslashes if the input used them.
-- ------------------------------------------------------------
local fs = {}
function fs.exists(p)
  if reaper and reaper.file_exists then return reaper.file_exists(p) end
  local f = io.open(p, "rb")
  if f then f:close(); return true end
  return false
end
function fs.files(dir)
  local out, i = {}, 0
  while true do
    local n = reaper.EnumerateFiles(dir, i)
    if not n then break end
    out[#out + 1] = n
    i = i + 1
  end
  return out
end
function fs.dirs(dir)
  local out, i = {}, 0
  while true do
    local n = reaper.EnumerateSubdirectories(dir, i)
    if not n then break end
    out[#out + 1] = n
    i = i + 1
  end
  return out
end
function fs.read(p)
  local f = io.open(p, "rb")
  if not f then return nil end
  local s = f:read("a")
  f:close()
  return s
end
M.fs = fs

local function is_win_path(p) return p:match("^%a:[/\\]") ~= nil or p:sub(1, 2) == "\\\\" or p:find("\\", 1, true) ~= nil end

-- unify "/" and "\", resolve "." and ".."; returns the path with the separator sep
local function norm_path(p, sep)
  sep = sep or (is_win_path(p) and "\\" or "/")
  local unc = p:sub(1, 2) == "\\\\"
  local q = p:gsub("\\", "/")
  local drive = q:match("^(%a:)/")
  local lead = ""
  if drive then q = q:sub(3); lead = drive .. "/"
  elseif q:sub(1, 1) == "/" then lead = "/" end
  local parts = {}
  for seg in q:gmatch("[^/]+") do
    if seg == ".." then
      if #parts > 0 and parts[#parts] ~= ".." then parts[#parts] = nil
      elseif lead == "" then parts[#parts + 1] = ".." end
    elseif seg ~= "." then
      parts[#parts + 1] = seg
    end
  end
  local r = lead .. table.concat(parts, "/")
  if unc then r = "//" .. r:gsub("^/+", "") end
  if sep == "\\" then r = r:gsub("/", "\\") end
  return r
end
M.norm_path = norm_path

local function dir_of(p)
  local d = p:match("^(.*)[/\\][^/\\]*$")
  return d or ""
end
local function base_of(p) return p:match("([^/\\]*)$") end
local function stem_of(p) return (base_of(p):gsub("%.[^.]*$", "")) end
local function join(dir, rel)
  if dir == "" then return rel end
  return dir .. ((dir:sub(-1) == "\\" or dir:sub(-1) == "/") and "" or ((is_win_path(dir) and "\\") or "/")) .. rel
end
M.dir_of, M.base_of, M.stem_of, M.join = dir_of, base_of, stem_of, join

-- ------------------------------------------------------------
-- Kit model (spec section 1) - port of _shared/tt_kitimport.py (Python = reference, golden files kit_golden/*.json)
-- Kit  { format, file, name, cells[], report[] }
-- Cell { name, sample, lokey, hikey, root, tune_cents, vol_db, pan, amp{a,d,s,r}, oneshot, start, end, reverse,
--        filter{type,hz,res,slope}, choke, vel_amp, loop{on,start,end}|nil, raw{} }
-- nil = Python None ("format default / not given"); the sub-tables amp and filter are always present.
-- Report texts are word for word the same as in the Python reference (so golden and Lua report stay comparable line by line).
-- ------------------------------------------------------------
local SEP = package.config:sub(1, 1)

-- Python round(x, n) for golden values (nil stays nil, -0 becomes 0)
local function rnd(x, n)
  if x == nil then return nil end
  n = n or 6
  local m = 10 ^ n
  local y = x * m
  local f = floor(y)
  local d = y - f
  if d > 0.5 or (d == 0.5 and f % 2 == 1) then f = f + 1 end        -- like Python round(): exact halves go to the even number
  local v = f / m
  if v == 0 then return 0.0 end
  return v
end
M.rnd = rnd

local function clamp(v, lo, hi) return v < lo and lo or (v > hi and hi or v) end
local function db_of_linear(v)
  if v and v > 0 then return 20.0 * log(v, 10) end
  return -120.0
end

local function new_cell()
  return {
    name = "", sample = "", lokey = 0, hikey = 127, root = 60,
    tune_cents = 0.0, vol_db = 0.0, pan = 0.0,
    amp = {}, oneshot = nil, start = 0.0, ["end"] = 1.0, reverse = false,
    filter = {}, choke = 0, vel_amp = nil, loop = nil, raw = {},
  }
end

local function new_kit(format, path)
  path = path and path ~= "" and norm_path(path, SEP) or ""
  return { format = format, file = path, name = stem_of(path), cells = {}, report = {} }
end

local function say(kit, fmt, ...)
  kit.report[#kit.report + 1] = select("#", ...) > 0 and string.format(fmt, ...) or fmt
end

-- Python %g for report lines ("%+g")
local function fmt_g(x)
  local s = string.format("%.6g", x)
  return s
end

-- stable sort by lokey (Python list.sort is stable; table.sort is not)
local function sort_cells(cells)
  for i, c in ipairs(cells) do c._i = i end
  table.sort(cells, function(a, b)
    if a.lokey ~= b.lokey then return a.lokey < b.lokey end
    return a._i < b._i
  end)
  for _, c in ipairs(cells) do c._i = nil end
end

-- ------------------------------------------------------------
-- File helpers
-- ------------------------------------------------------------
local function is_abs(p) return p:match("^%a:[/\\]") ~= nil or p:sub(1, 1) == "/" or p:sub(1, 1) == "\\" end

-- os.path.join: an absolute part discards the previous ones
local function pjoin(...)
  local parts = { ... }
  local r = ""
  for _, p in ipairs(parts) do
    if p ~= "" then
      if r == "" or is_abs(p) then r = p else r = join(r, p) end
    end
  end
  return r
end

-- computer and share of a network or device path ("//computer/share", lower case), "" for local paths
local function net_root(p)
  local q = p:gsub("\\", "/"):lower()
  if q:sub(1, 4) == "/??/" then return "/??/" end                    -- NT notation, leads to the network as well
  if q:sub(1, 2) ~= "//" then return "" end
  local s = {}
  for seg in q:gmatch("[^/]+") do s[#s + 1] = seg end
  local n = (s[1] == "?" or s[1] == ".") and s[2] == "unc" and 4 or 2
  return "//" .. table.concat(s, "/", 1, min(n, #s))
end

-- may a path from a kit file be touched? base = folder of the kit. Even asking whether \\computer\share\file exists makes Windows log on there,
-- so network paths only count on the share the kit itself is on
local function path_ok(p, base)
  local r = net_root(p)
  return r == "" or (r ~= "/??/" and r == net_root(base))
end
M.path_ok = path_ok
-- norm_path for a path from an .sfz: on Windows "//computer/share" is a network path as well (path_ok decides whether it may be touched)
function M.sfz_norm(p)                              -- in M: the main chunk is at Lua's limit of 200 local variables
  if SEP == "\\" and p:match("^//[^/]") then p = "\\\\" .. p:sub(3) end
  return norm_path(p, SEP)
end

local function read_text(path)
  local raw = fs.read(path)
  if not raw then return nil end
  if raw:sub(1, 3) == "\239\187\191" then raw = raw:sub(4) end
  if not utf8.len(raw) then
    raw = raw:gsub("[\128-\255]", function(c) return utf8.char(c:byte()) end)   -- latin-1
  end
  return raw
end

-- resolve a path ignoring upper/lower case (kits from Linux/macOS), "" if not found
local function case_resolve(path)
  path = norm_path(path, SEP)
  if fs.exists(path) then return path end
  local drive, rest = path:match("^(%a:)(.*)$")
  if not drive then drive, rest = "", path end
  local parts = {}
  for seg in rest:gmatch("[^/\\]+") do parts[#parts + 1] = seg end
  local cur
  if drive ~= "" or rest:sub(1, 1) == "/" or rest:sub(1, 1) == "\\" then cur = drive .. SEP else cur = "." end
  for _, p in ipairs(parts) do
    local hit = nil
    local lp = p:lower()
    for _, n in ipairs(fs.files(cur)) do if n:lower() == lp then hit = n; break end end
    if not hit then
      for _, n in ipairs(fs.dirs(cur)) do if n:lower() == lp then hit = n; break end end
    end
    if not hit then return "" end
    cur = join(cur, hit)
  end
  if fs.exists(cur) then return cur end
  return ""
end

-- WAV header: frames, sample rate (nil if not a readable WAV file); like wav_frames() of the reference
local function wav_frames(path)
  local f = io.open(path, "rb")
  if not f then return nil end
  local head = f:read(12)
  if not head or #head < 12 or (head:sub(1, 4) ~= "RIFF" and head:sub(1, 4) ~= "RF64") or head:sub(9, 12) ~= "WAVE" then f:close(); return nil end
  local ch, bits, rate
  while true do
    local h = f:read(8)
    if not h or #h < 8 then f:close(); return nil end
    local cid, size = sunpack("<c4I4", h)
    if cid == "fmt " then
      local d = f:read(size + (size & 1))
      if not d or #d < 16 then f:close(); return nil end
      ch, rate = sunpack("<I2I4", d, 3)
      bits = sunpack("<I2", d, 15)
    elseif cid == "data" then
      if not ch or not bits or ch == 0 or bits == 0 then f:close(); return nil end
      if size == 0xFFFFFFFF then
        local pos = f:seek("cur")
        size = f:seek("end") - pos
      end
      f:close()
      return size // (ch * max(1, bits // 8)), rate
    else
      f:seek("cur", size + (size & 1))
    end
  end
end
M.wav_frames = wav_frames

-- ------------------------------------------------------------
-- SFZ (spec 2.2) - port of parse_sfz
-- ------------------------------------------------------------
local NOTE_SEMI = { c = 0, d = 2, e = 4, f = 5, g = 7, a = 9, b = 11 }
local SFZ_KNOWN = {}
for k in ([[sample lokey hikey key pitch_keycenter pitch_keytrack tune transpose volume pan offset end loop_mode loopmode loop_start loopstart
  loop_end loopend group off_by offby amp_veltrack ampeg_attack ampeg_decay ampeg_sustain ampeg_release filtype fil_type cutoff
  resonance direction lovel hivel trigger lorand hirand default_path]]):gmatch("%S+") do SFZ_KNOWN[k] = true end
local SFZ_NOTE = {
  ampeg_hold = "hold stage", ampeg_delay = "delay", ampeg_start = "envelope start", delay = "start delay",
  pitchlfo_depth = "Pitch-LFO", amplfo_depth = "Amp-LFO", fillfo_depth = "Filter-LFO",
  fileg_depth = "filter envelope", fil_veltrack = "Filter-Velocity", fil_keytrack = "Filter-Keytrack",
  bend_up = "pitch bend range", bend_down = "pitch bend range", bendup = "pitch bend range", benddown = "pitch bend range",
}
local SFZ_NOTE_ZERO = {}
for k in ([[ampeg_hold ampeg_delay ampeg_start delay pitchlfo_depth amplfo_depth fillfo_depth fileg_depth fil_veltrack fil_keytrack]]):gmatch("%S+") do SFZ_NOTE_ZERO[k] = true end
local SFZ_SILENT = {}
for k in ([[pitchlfo_freq pitchlfo_fade amplfo_freq amplfo_fade fillfo_freq fillfo_fade ampeg_depth off_mode]]):gmatch("%S+") do SFZ_SILENT[k] = true end

local function sfz_key(v)
  v = v:gsub("^%s+", ""):gsub("%s+$", ""):lower()
  if v:match("^-?%d+$") then return math.tointeger(tonumber(v)) end
  local l, acc, oct = v:match("^([a-g])([#b]?)(-?%d+)$")
  if not l then return nil end
  return (math.tointeger(tonumber(oct)) + 1) * 12 + NOTE_SEMI[l] + (acc == "#" and 1 or (acc == "b" and -1 or 0))   -- SFZ: c4 = 60
end
M.sfz_key = sfz_key

-- "(?<!\S)([A-Za-z_][A-Za-z0-9_]*)=" -> list {opcode, value}; values may contain spaces (sample=)
local function sfz_ops(body)
  body = " " .. body
  local hits = {}
  for s, name in body:gmatch("%f[%S]()([%a_][%w_]*)=") do hits[#hits + 1] = { s, name } end
  local out = {}
  for i, h in ipairs(hits) do
    local vstart = h[1] + #h[2] + 1
    local vend = hits[i + 1] and hits[i + 1][1] - 1 or #body
    out[#out + 1] = { h[2]:lower(), (ssub(body, vstart, vend):gsub("^%s+", ""):gsub("%s+$", "")) }
  end
  return out
end
local function ops_dict(body)
  local d = {}
  for _, o in ipairs(sfz_ops(body)) do d[o[1]] = o[2] end
  return d
end

local function plain_replace(s, old, new)
  if old == "" then return s end
  local out, pos = {}, 1
  while true do
    local a, b = sfind(s, old, pos, true)
    if not a then break end
    out[#out + 1] = ssub(s, pos, a - 1)
    out[#out + 1] = new
    pos = b + 1
  end
  out[#out + 1] = ssub(s, pos)
  return table.concat(out)
end

local function sfz_load(path, depth, text)
  depth = depth or 0
  text = text or read_text(path) or ""
  text = text:gsub("\r\n?", "\n"):gsub("/%*.-%*/", " ")
  local base = dir_of(norm_path(path, SEP))
  local lines = {}
  local defs, deflist = {}, {}
  for rawline in (text .. "\n"):gmatch("([^\n]*)\n") do
    local line = rawline                             -- loop variables are constant from Lua 5.5 on
    -- comment "//" up to the end of the line (only at line start or after whitespace)
    local from = 1
    while true do
      local p = sfind(line, "//", from, true)
      if not p then break end
      if p == 1 or ssub(line, p - 1, p - 1):match("%s") then line = ssub(line, 1, p - 1); break end
      from = p + 2
    end
    -- #include "file"
    local a, b, inc = sfind(line, '^[ \t]*#include[ \t]+"([^"]+)"')
    if a then
      local f = M.sfz_norm(pjoin(base, (inc:gsub("\\", "/"))))
      local rep = " "
      if depth < 4 and path_ok(f, base) and fs.exists(f) then rep = sfz_load(f, depth + 1) end
      line = rep .. ssub(line, b + 1)
    end
    lines[#lines + 1] = line
  end
  text = table.concat(lines, "\n")
  -- #define $NAME value (value = one word); the lines disappear, the names are replaced
  local kept = {}
  for line in (text .. "\n"):gmatch("([^\n]*)\n") do
    local k, v = line:match("^[ \t]*#define[ \t]+(%$[%w_]+)[ \t]+(%S+)")
    if k then defs[k] = v end
    if not line:match("^[ \t]*#define") then kept[#kept + 1] = line end
  end
  text = table.concat(kept, "\n")
  for k in pairs(defs) do deflist[#deflist + 1] = k end
  table.sort(deflist, function(a, b) if #a ~= #b then return #a > #b end return a < b end)
  for _, k in ipairs(deflist) do text = plain_replace(text, k, defs[k]) end
  return text
end

-- sample relative to the .sfz (with default_path); a leading slash or backslash still means "relative" (Translator writes sample=\Folder\File.wav).
-- Only when that finds nothing, the path counts as written: absolute on macOS/Linux, a full network path on the share the kit is on
local function sfz_find_sample(sfzdir, default_path, sample)
  sample = sample:gsub("\\", "/")
  local dp = (default_path or ""):gsub("\\", "/")
  local cands = {}
  local function add(d, s)
    if d ~= "" then cands[#cands + 1] = pjoin(sfzdir, d, s) end
    cands[#cands + 1] = pjoin(sfzdir, s)
  end
  local rel, rdp = sample:match("^/*(.*)$"), dp:match("^/*(.*)$")
  add(rdp, rel)
  if rel ~= sample or rdp ~= dp then add(dp, sample) end
  for i, c in ipairs(cands) do
    c = M.sfz_norm(c)
    cands[i] = c
    if path_ok(c, sfzdir) and fs.exists(c) then return c end
  end
  for _, c in ipairs(cands) do
    c = path_ok(c, sfzdir) and case_resolve(c) or ""
    if c ~= "" and fs.exists(c) then return c end
  end
  return ""
end

local function sfz_filtype(ft)
  ft = ft:gsub("_sv", "")
  local kind, poles = ft:match("^(%a%a%a)_(%d)p$")
  local typ = kind and ({ lpf = "lp", hpf = "hp", bpf = "bp", brf = "notch" })[kind]
  if not typ then return nil end
  local slope = ({ [1] = 6, [2] = 12, [4] = 24, [6] = 24 })[tonumber(poles)]
  if not slope then return nil end
  return typ, slope
end

-- group/off_by -> one choke number per cell (connected components of the "cuts off" relation)
local function apply_sfz_choke(cells, rep)
  local n = #cells
  local parent = {}
  for i = 1, n do parent[i] = i end
  local function find(i)
    while parent[i] ~= i do
      parent[i] = parent[parent[i]]
      i = parent[i]
    end
    return i
  end
  local linked = {}
  local cuts, order = {}, {}
  for i = 1, n do
    for j = 1, n do
      local a, b = cells[i]._grp, cells[j]._grp
      if i ~= j and a[1] ~= 0 and a[1] == b[2] then
        cuts[i * 1000 + j] = true
        order[#order + 1] = { i, j }
      end
    end
  end
  for _, ij in ipairs(order) do
    local i, j = ij[1], ij[2]
    parent[find(i)] = find(j)
    linked[i], linked[j] = true, true
    if not cuts[j * 1000 + i] then
      rep[#rep + 1] = string.format("Choke: key %d cuts off key %d one way only, mapped as a shared group", cells[i].lokey, cells[j].lokey)
    end
  end
  local ids, nid = {}, 0
  for i, c in ipairs(cells) do
    if linked[i] then
      local r = find(i)
      if not ids[r] then nid = nid + 1; ids[r] = nid end
      c.choke = ids[r]
    end
  end
end

local function itrunc(x) return math.tointeger(x >= 0 and floor(x) or -floor(-x)) end         -- Python int()

-- number from an SFZ value; a decimal comma ("0,5") is accepted, unreadable values count as not given (nil)
local function num(x)
  if x == nil then return nil end
  local n = tonumber(x)
  if n == nil then n = tonumber((tostring(x):gsub(",", "."))) end
  return n
end

function M.parse_sfz(path, data)
  local kit = new_kit("sfz", path)
  local rep = kit.report
  local sfzdir = dir_of(kit.file)
  local text = sfz_load(kit.file, 0, data and (function()
    local raw = data
    if raw:sub(1, 3) == "\239\187\191" then raw = raw:sub(4) end
    if not utf8.len(raw) then raw = raw:gsub("[\128-\255]", function(c) return utf8.char(c:byte()) end) end
    return raw
  end)() or nil)
  local ctrl, glob, master, group = {}, {}, {}, {}
  local regions = {}
  local ignored_tags = {}
  local pos = 1
  local cur_tag = nil
  local tags = {}
  while true do
    local s, e, tag = sfind(text, "<%s*([%w_]+)%s*>", pos)
    if cur_tag then tags[#tags + 1] = { cur_tag, ssub(text, pos, (s or #text + 1) - 1) } end
    if not s then break end
    cur_tag = tag
    pos = e + 1
  end
  for _, tb in ipairs(tags) do
    local tag, ops = tb[1]:lower(), ops_dict(tb[2])
    if tag == "control" then
      for k, v in pairs(ops) do ctrl[k] = v end
    elseif tag == "global" then glob, master, group = ops, {}, {}
    elseif tag == "master" then master, group = ops, {}
    elseif tag == "group" then group = ops
    elseif tag == "region" then
      local eff = {}
      for _, d in ipairs({ glob, master, group, ops }) do for k, v in pairs(d) do eff[k] = v end end
      regions[#regions + 1] = eff
    else
      ignored_tags[tag] = true
    end
  end
  local default_path = ctrl.default_path or ""
  local itl = {}
  for t in pairs(ignored_tags) do itl[#itl + 1] = "<" .. t .. ">" end
  table.sort(itl)
  if #itl > 0 then rep[#rep + 1] = "SFZ: sections not evaluated: " .. table.concat(itl, ", ") end
  rep[#rep + 1] = string.format("SFZ: %d region(s) read", #regions)

  local cells, seen_key, dropped, unknown_all = {}, {}, {}, {}
  for n, v in ipairs(regions) do
    local ref = v.sample or ""
    local bn = base_of(ref:gsub("\\", "/"))
    if ref == "" or ref:sub(1, 1) == "*" then
      rep[#rep + 1] = string.format("Region %d: no sample file (%s), skipped", n, ref ~= "" and ref or "empty")
    elseif not ((v.trigger or "attack"):lower() == "attack" or (v.trigger or "attack"):lower() == "first") then
      rep[#rep + 1] = string.format("Region %d (%s): trigger=%s, skipped", n, bn, v.trigger)
    elseif v["end"] == "-1" then
      rep[#rep + 1] = string.format("Region %d (%s): end=-1 (does not play), skipped", n, bn)
    else
      local c = new_cell()
      c.name = stem_of(ref:gsub("\\", "/"))
      c.sample = sfz_find_sample(sfzdir, default_path, ref)
      if c.sample == "" then
        rep[#rep + 1] = "Sample not found: " .. ref
        c.raw.sample_ref = ref
      end
      -- keys
      local key = v.key and sfz_key(v.key) or nil
      local lo = v.lokey and sfz_key(v.lokey) or key
      local hi = v.hikey and sfz_key(v.hikey) or key
      lo = lo == nil and 0 or lo
      hi = hi == nil and 127 or hi
      c.lokey, c.hikey = lo, max(lo, hi)
      local kc = v.pitch_keycenter and sfz_key(v.pitch_keycenter) or key
      c.root = kc == nil and 60 or kc
      -- pitch: tune + transpose + distance from the trigger key (lokey) to the root key
      local tune = (num(v.tune) or 0) + 100.0 * (num(v.transpose) or 0)
      local track = num(v.pitch_keytrack) or 100
      local key_off = (c.lokey - c.root) * track
      if key_off ~= 0 then
        rep[#rep + 1] = string.format("Key %d (%s): root %d ≠ key, offset of %s cents added to tune_cents",
          c.lokey, c.name, c.root, (key_off >= 0 and "+" or "") .. fmt_g(key_off))
      end
      c.tune_cents = rnd(tune + key_off)
      c.vol_db = rnd(num(v.volume) or 0)
      c.pan = rnd(clamp((num(v.pan) or 0) / 100.0, -1, 1))
      -- envelope (seconds; sustain percent -> 0..1)
      local amp = c.amp
      for _, kv in ipairs({ { "a", "ampeg_attack" }, { "d", "ampeg_decay" }, { "r", "ampeg_release" } }) do
        if num(v[kv[2]]) then amp[kv[1]] = rnd(num(v[kv[2]])) end
      end
      if num(v.ampeg_sustain) then amp.s = rnd(num(v.ampeg_sustain) / 100.0) end
      if num(v.amp_veltrack) then c.vel_amp = rnd(clamp(num(v.amp_veltrack) / 100.0, 0, 1)) end
      -- loop / one-shot
      local lm = (v.loop_mode or v.loopmode or ""):lower()
      if lm == "one_shot" then c.oneshot = true
      elseif lm == "no_loop" then c.oneshot = false
      elseif lm == "loop_continuous" or lm == "loop_sustain" then c.oneshot = false end
      if (v.direction or ""):lower() == "reverse" then c.reverse = true end
      -- start/end (SFZ: frames) -> fractions; needs the WAV length
      local frames = nil
      if c.sample ~= "" then
        local wl = wav_frames(c.sample)
        frames = wl
      end
      local off = num(v.offset) or 0
      local endv = num(v["end"])
      if frames and frames ~= 0 then
        c.start = rnd(clamp(off / frames, 0, 1))
        if endv ~= nil and endv < frames - 1 then c["end"] = rnd(clamp(endv / frames, 0, 1)) end
        if lm == "loop_continuous" or lm == "loop_sustain" then
          local ls = num(v.loop_start or v.loopstart) or 0
          local le = num(v.loop_end or v.loopend) or frames
          c.loop = { on = true, start = rnd(clamp(ls / frames, 0, 1)), ["end"] = rnd(clamp(le / frames, 0, 1)) }
        end
      elseif off ~= 0 or endv ~= nil then
        rep[#rep + 1] = string.format("Key %d (%s): sample length unknown, offset/end not converted", c.lokey, c.name)
        c.raw.offset, c.raw["end"] = off, endv
      end
      -- filter
      if num(v.cutoff) then
        local ft = (v.filtype or v.fil_type or "lpf_2p"):lower()
        local ftype, fslope = sfz_filtype(ft)
        local flt = c.filter
        if not ftype then
          rep[#rep + 1] = string.format("Key %d (%s): filter type %s not supported", c.lokey, c.name, ft)
          c.raw.filtype = ft
        else
          flt.type, flt.slope = ftype, fslope
          flt.hz = rnd(num(v.cutoff), 4)
          flt.res = rnd(clamp((num(v.resonance) or 0) / 40.0, 0, 1))
          if num(v.resonance) then c.raw.resonance_db = num(v.resonance) end
        end
      end
      -- not understood
      for k, val in pairs(v) do
        if not (SFZ_KNOWN[k] or SFZ_SILENT[k]) then
          local skip = false
          if SFZ_NOTE_ZERO[k] then
            local x = num(val)
            if x == 0 then skip = true end
          end
          if not skip then
            c.raw[k] = val
            unknown_all[k] = true
          end
        end
      end
      c._vel = { itrunc(num(v.lovel) or 0), itrunc(num(v.hivel) or 127) }
      c._grp = { itrunc(num(v.group) or 0), itrunc(num(v.off_by or v.offby) or 0) }
      local k2 = c.lokey .. "," .. c.hikey
      if seen_key[k2] then
        dropped[#dropped + 1] = string.format("Key %d: additional region %s (layer/velocity zone %d-%d) not mapped", c.lokey, c.name, c._vel[1], c._vel[2])
      else
        seen_key[k2] = c
        if c._vel[1] ~= 0 or c._vel[2] ~= 127 then
          rep[#rep + 1] = string.format("Key %d (%s): velocity zone %d-%d not mapped", c.lokey, c.name, c._vel[1], c._vel[2])
        end
        if c.hikey ~= c.lokey then
          rep[#rep + 1] = string.format("Key %d (%s): key range up to %d, the pad only responds to %d", c.lokey, c.name, c.hikey, c.lokey)
        end
        cells[#cells + 1] = c
      end
    end
  end
  for _, d in ipairs(dropped) do rep[#rep + 1] = d end
  sort_cells(cells)
  apply_sfz_choke(cells, rep)
  for _, c in ipairs(cells) do c._vel, c._grp = nil, nil end
  local known_note, other = {}, {}
  for k in pairs(unknown_all) do
    if SFZ_NOTE[k] then known_note[#known_note + 1] = k else other[#other + 1] = k end
  end
  table.sort(known_note)
  table.sort(other)
  if #known_note > 0 then
    local t = {}
    for _, k in ipairs(known_note) do t[#t + 1] = string.format("%s (%s)", k, SFZ_NOTE[k]) end
    rep[#rep + 1] = "SFZ not converted: " .. table.concat(t, ", ")
  end
  if #other > 0 then rep[#rep + 1] = "SFZ unknown opcodes (ignored): " .. table.concat(other, ", ") end
  kit.cells = cells
  return kit
end

-- ------------------------------------------------------------
-- Ableton Drum Rack (.adg = gzip XML, spec 2.3) - port of parse_adg
-- ------------------------------------------------------------
local ADG_FILTER_TYPES = { [0] = "lp", [1] = "hp", [2] = "bp", [3] = "notch" }

-- ElementTree style: find(path) = chained path, iter(tag) = all descendants in document order
local function xiter(node, tag, out)
  out = out or {}
  for _, k in ipairs(node.kids) do
    if k.tag == tag then out[#out + 1] = k end
    xiter(k, tag, out)
  end
  return out
end
local function xfindall(node, path)
  local dir, last = path:match("^(.*)/([^/]+)$")
  local base = node
  if dir then base = xpath(node, dir) end
  return xkids(base, last or path)
end

local function ev(el, path, default)
  if not el then return default end
  local e = xpath(el, path)
  if e and e.attr.Value ~= nil then return e.attr.Value end
  return default
end
local function ef(el, path, default)
  if default == nil then default = 0.0 end
  local v = ev(el, path)
  if v == nil then return default end
  local x = tonumber(v)
  if x then return x + 0.0 end
  return (v:lower() == "true") and 1.0 or 0.0
end
local function eb(el, path, default)
  local v = ev(el, path)
  if v == nil then return default or false end
  return v:gsub("^%s+", ""):gsub("%s+$", ""):lower() == "true"
end

local function adg_dirs(el)
  local out = {}
  if el then
    for _, d in ipairs(xkids(el, "RelativePathElement")) do out[#out + 1] = d.attr.Dir or "" end
  end
  return out
end

local function adg_data_path(fileref)
  local d = xchild(fileref, "Data")
  if not d or not d.text:find("%S") then return "" end
  local hex = d.text:gsub("%s+", "")
  if #hex % 2 == 1 or hex:find("%X") then return "" end
  local bytes = hex:gsub("%x%x", function(h) return schar(tonumber(h, 16)) end)
  if #bytes % 2 == 1 then return "" end
  local s = utf16le_to_utf8(bytes):gsub("\0+$", "")
  return s
end

local function now() return (reaper and reaper.time_precise) and reaper.time_precise() or os.clock() end

-- file name index (lower case) below root, without the branch skip; (index, aborted)
local search_cache = {}
local function adg_index(root, skip, deadline, max_files)
  max_files = max_files or 250000
  local key = root:lower() .. "|" .. (skip or ""):lower()
  if search_cache[key] then return search_cache[key][1], search_cache[key][2] end
  local idx, count, trunc = {}, 0, false
  local skipn = skip and norm_path(skip, SEP):lower() or nil
  local function walk(dir)
    if trunc then return end
    local files = fs.files(dir)
    for _, f in ipairs(files) do
      local lf = f:lower()
      local l = idx[lf]
      if not l then l = {}; idx[lf] = l end
      l[#l + 1] = join(dir, f)
    end
    count = count + #files
    if count > max_files or now() > deadline then trunc = true; return end
    for _, d in ipairs(fs.dirs(dir)) do
      local sub = join(dir, d)
      if not (skipn and norm_path(sub, SEP):lower() == skipn) then walk(sub) end
      if trunc then return end
    end
  end
  walk(root)
  search_cache[key] = { idx, trunc }
  return idx, trunc
end

local function tail_score(path, hints)
  local parts = {}
  for seg in dir_of(path):gmatch("[^/\\]+") do parts[#parts + 1] = seg:lower() end
  local h = {}
  for _, x in ipairs(hints) do if x ~= "" then h[#h + 1] = x:lower() end end
  local n = 0
  local i, j = #parts, #h
  while i >= 1 and j >= 1 do
    if parts[i] ~= h[j] then break end
    n = n + 1
    i, j = i - 1, j - 1
  end
  return n
end

local function adg_find_sample(adg_path, fileref, rep, search_budget_s)
  search_budget_s = search_budget_s or M.search_budget or 25.0       -- seconds allowed for the file search (M.search_budget: tests)
  local name = ev(fileref, "Name", "")
  local rel = adg_dirs(xchild(fileref, "RelativePath"))
  local hint = adg_dirs(xpath(fileref, "SearchHint/PathHint"))
  local orig = adg_data_path(fileref)
  if name == "" and orig ~= "" then name = base_of(orig) end
  if name == "" then return "" end
  local adg_dir = dir_of(norm_path(adg_path, SEP))
  -- project folder = the folder that contains "Presets"
  local proj, cur = nil, adg_dir
  while true do
    if base_of(cur):lower() == "presets" then proj = dir_of(cur); break end
    local up = dir_of(cur)
    if up == cur or up == "" then break end
    cur = up
  end
  local cands = {}
  if proj and eb(fileref, "HasRelativePath", true) then cands[#cands + 1] = pjoin(proj, table.concat(rel, SEP), name) end
  cands[#cands + 1] = pjoin(adg_dir, table.concat(rel, SEP), name)
  cands[#cands + 1] = pjoin(adg_dir, name)
  for _, c in ipairs(cands) do
    c = norm_path(c, SEP)
    if path_ok(c, adg_dir) and fs.exists(c) then return c end
  end
  -- file search: folder of the .adg and its parents, up to 4 levels
  local roots = {}
  cur = adg_dir
  for _ = 1, 5 do
    roots[#roots + 1] = cur
    local up = dir_of(cur)
    if up == cur or up == "" or up:match("^%a:$") or up:match("^%a:[/\\]$") or not path_ok(up, adg_dir) then break end
    cur = up
  end
  local deadline = now() + search_budget_s
  local hits, trunc = {}, false
  for lvl, root in ipairs(roots) do
    local skip = lvl > 1 and roots[lvl - 1] or nil
    local idx, t = adg_index(root, skip, deadline)
    trunc = trunc or t
    hits = idx[name:lower()] or {}
    if #hits > 0 then break end
  end
  if #hits > 0 then
    local hl = #rel > 0 and rel or hint
    table.sort(hits, function(a, b)
      local sa, sb = tail_score(a, hl), tail_score(b, hl)
      if sa ~= sb then return sa > sb end
      if #a ~= #b then return #a < #b end
      return a < b
    end)
    if #hits > 1 then rep[#rep + 1] = string.format("Sample %s found more than once (%d), using: %s", name, #hits, hits[1]) end
    return norm_path(hits[1], SEP)
  end
  if orig ~= "" and not path_ok(orig, adg_dir) then
    rep[#rep + 1] = string.format("Sample %s: the kit points to a network folder, it was not opened (copy the samples next to the kit)", name)
  elseif orig ~= "" and fs.exists(orig) then return norm_path(orig, SEP) end
  if trunc then rep[#rep + 1] = string.format("Sample %s: file search stopped early", name) end
  return ""
end

local function adg_pad_devices(b)
  local out = {}
  for _, root in ipairs({ xchild(b, "DevicePresets") or false, xchild(b, "DeviceChain") or false }) do
    if root then
      for _, key in ipairs({ "Device", "Devices" }) do
        for _, dev in ipairs(xiter(root, key)) do
          for _, c in ipairs(dev.kids) do
            if not (c.tag:match("GroupDevice$") or c.tag:match("MixerDevice$")) then out[#out + 1] = c.tag end
          end
        end
      end
    end
  end
  return out
end

-- (GroupDevicePreset of the Drum Rack, name of the wrapper) - the rack may sit inside an Instrument Rack
local function adg_find_drum_preset(root)
  for _, gp in ipairs(xiter(root, "GroupDevicePreset")) do
    local dev = xchild(gp, "Device")
    if dev and #dev.kids > 0 and dev.kids[1].tag == "DrumGroupDevice" then
      local top = xpath(root, "GroupDevicePreset/Device")
      local outer = top and #top.kids > 0 and top.kids[1].tag or nil
      return gp, (outer and outer ~= "DrumGroupDevice") and outer or nil
    end
  end
  return nil, nil
end

local function parse_simpler(simp, cell, adg_path, rep, tag)
  local parts = {}
  for _, p in ipairs(xfindall(simp, "Player/MultiSampleMap/SampleParts/MultiSamplePart")) do
    if xpath(p, "SampleRef/FileRef") then parts[#parts + 1] = p end
  end
  if #parts == 0 then
    rep[#rep + 1] = tag .. ": Simpler without a sample"
    return false
  end
  local part = parts[1]
  if #parts > 1 then rep[#rep + 1] = string.format("%s: %d samples in the Simpler (multisample), only the first one is used", tag, #parts) end
  if cell.name == "" then cell.name = ev(part, "Name", "") end
  local fileref = xpath(part, "SampleRef/FileRef")
  cell.sample = adg_find_sample(adg_path, fileref, rep)
  if cell.sample == "" then
    rep[#rep + 1] = string.format("%s: sample not found: %s", tag, ev(fileref, "Name", "?"))
    cell.raw.sample_ref = ev(fileref, "Name", "")
  end
  cell.root = math.tointeger(floor(ef(part, "RootKey", 60)))
  local dur = ef(part, "SampleRef/DefaultDuration", 0)
  local s0, s1 = ef(part, "SampleStart", 0), ef(part, "SampleEnd", dur)
  local start, fin
  if dur > 0 then start, fin = s0 / dur, min(1.0, (s1 + 1) / dur) else start, fin = 0.0, 1.0 end
  if fin >= 0.99995 then fin = 1.0 end
  local mode = math.tointeger(floor(ef(simp, "Globals/PlaybackMode", 0)))
  if mode == 2 then rep[#rep + 1] = tag .. ": slicing mode not supported, sample used as a whole" end
  -- Start/Length controls of the Simpler (fractions of the region)
  local lm_s = ef(simp, "Player/LoopModulators/SampleStart/Manual", 0)
  local lm_l = ef(simp, "Player/LoopModulators/SampleLength/Manual", 1)
  if mode ~= 2 and (lm_s > 0 or lm_l < 1) then
    local reg = fin - start
    local new_start = start + lm_s * reg
    fin = min(fin, new_start + lm_l * reg)
    start = new_start
    rep[#rep + 1] = string.format("%s: Simpler Start %.3f / Length %.3f applied to the region", tag, lm_s, lm_l)
  end
  cell.start, cell["end"] = rnd(start), rnd(fin)
  cell.reverse = eb(simp, "Player/Reverse/Manual")
  if eb(simp, "Player/LoopModulators/LoopOn/Manual") then
    local sl = xchild(part, "SustainLoop")
    if sl and dur > 0 then cell.loop = { on = true, start = rnd(ef(sl, "Start") / dur), ["end"] = rnd(ef(sl, "End") / dur) } end
  end
  -- pitch: Detune + Transpose + Fine + (SendingNote - RootKey)
  cell.tune_cents = ef(part, "Detune") + 100.0 * ef(simp, "Pitch/TransposeKey/Manual") + ef(simp, "Pitch/TransposeFine/Manual")
  -- level / pan
  cell.vol_db = db_of_linear(ef(part, "Volume", 1.0)) + ef(simp, "VolumeAndPan/Volume/Manual")
  cell.pan = ef(part, "Panorama") + ef(simp, "VolumeAndPan/Panorama/Manual")
  cell.vel_amp = rnd(clamp(ef(simp, "VolumeAndPan/VolumeVelScale/Manual", 0), 0, 1))
  -- envelope
  if mode == 1 then
    cell.oneshot = true
    local fi = ef(simp, "VolumeAndPan/OneShotEnvelope/FadeInTime/Manual")
    local fo = ef(simp, "VolumeAndPan/OneShotEnvelope/FadeOutTime/Manual")
    cell.amp = { a = rnd(fi / 1000.0), r = rnd(fo / 1000.0) }
  else
    cell.oneshot = false
    local env = "VolumeAndPan/Envelope/"
    cell.amp = {
      a = rnd(ef(simp, env .. "AttackTime/Manual") / 1000.0), d = rnd(ef(simp, env .. "DecayTime/Manual") / 1000.0),
      s = rnd(ef(simp, env .. "SustainLevel/Manual", 1.0)), r = rnd(ef(simp, env .. "ReleaseTime/Manual") / 1000.0),
    }
  end
  -- filter
  if eb(simp, "Filter/IsOn/Manual") then
    local sf = xpath(simp, "Filter/Slot/Value/SimplerFilter")
    local node = sf or xpath(simp, "Filter/Slot/Value")
    local ftype = node and ev(node, "Type/Manual") or nil
    local ft = ftype and ADG_FILTER_TYPES[math.tointeger(floor(tonumber(ftype)))] or nil
    if not ft or not node then
      rep[#rep + 1] = string.format("%s: filter type (%s) not supported", tag, tostring(ftype))
    else
      local slope = eb(node, "Slope/Manual", false) and 24 or 12
      cell.filter = { type = ft, hz = rnd(ef(node, "Freq/Manual", 22000.0), 4), res = rnd(clamp(ef(node, "Res/Manual", 0) / 1.25, 0, 1)), slope = slope }
    end
    if node and eb(node, "Envelope/IsOn/Manual") and ef(node, "Envelope/Amount/Manual") ~= 0 then
      rep[#rep + 1] = string.format("%s: filter envelope (Amount %.2f) not mapped", tag, ef(node, "Envelope/Amount/Manual"))
    end
  end
  for _, lp in ipairs({ { "pitch envelope", "Pitch/Envelope/IsOn/Manual" }, { "Shaper", "Shaper/IsOn/Manual" }, { "LFO", "Lfo/IsOn/Manual" },
    { "aux envelope", "AuxEnv/IsOn/Manual" }, { "sub oscillator", "Player/SubOsc/IsOn/Manual" } }) do
    if eb(simp, lp[2]) then rep[#rep + 1] = string.format("%s: %s is switched on, not mapped", tag, lp[1]) end
  end
  if eb(simp, "Globals/PortamentoMode/Manual") or ef(simp, "Globals/PortamentoMode/Manual") > 0 then
    rep[#rep + 1] = tag .. ": portamento not mapped"
  end
  return true
end

function M.parse_adg(path, data)
  local kit = new_kit("adg", path)
  local rep = kit.report
  data = data or fs.read(kit.file)
  local xml
  local ok, err = pcall(function()
    if not data then error("File cannot be read") end
    xml = (sbyte(data, 1) == 0x1F and sbyte(data, 2) == 0x8B) and gunzip(data) or data
  end)
  local root
  if ok then ok, err = pcall(function() root = xml_parse(xml) end) end
  if not ok or not root then
    rep[#rep + 1] = "ADG cannot be read (not gzip XML): " .. tostring(err)
    return kit
  end
  local creator = root.attr.Creator or "?"
  local gp, wrapper = adg_find_drum_preset(root)
  if not gp then
    local top = nil
    local g0 = xpath(root, "GroupDevicePreset/Device")
    if g0 and #g0.kids > 0 then top = g0.kids[1].tag
    elseif #root.kids > 0 then top = root.kids[1].tag end
    if #xiter(root, "DrumGroupDevice") > 0 then top = "DrumGroupDevice" end   -- set form (no GroupDevicePreset)
    if top ~= "DrumGroupDevice" then
      rep[#rep + 1] = string.format("Not a Drum Rack (%s, %s): not supported", top or "unknown device", creator)
      return kit
    end
  end
  rep[#rep + 1] = "ADG: Drum Rack from " .. creator
  if wrapper then rep[#rep + 1] = string.format("Drum Rack is inside %s; its other devices/chains are not evaluated", wrapper) end
  local drum = xiter(root, "DrumGroupDevice")[1]
  -- preset form: GroupDevicePreset/BranchPresets/DrumBranchPreset; set form: DrumGroupDevice/Branches/DrumBranch
  local branches = {}
  if gp then for _, b in ipairs(xfindall(gp, "BranchPresets/DrumBranchPreset")) do branches[#branches + 1] = b end end
  if drum then for _, b in ipairs(xfindall(drum, "Branches/DrumBranch")) do branches[#branches + 1] = b end end
  if gp then
    local rb = xpath(gp, "ReturnBranchPresets")
    if rb and #rb.kids > 0 then rep[#rep + 1] = string.format("Return chains of the Drum Rack not mapped (%d)", #rb.kids) end
  end
  local cells = {}
  for i, b in ipairs(branches) do
    local zs = xchild(b, "ZoneSettings")
    -- v2.6.4 (review DC-N02): ReceivingNote must be a number and yield a key 0..127; otherwise skip only this pad
    -- (before, floor(tonumber(nil)) aborted the whole import).
    local rnv = zs and tonumber(ev(zs, "ReceivingNote"))
    local rkey = rnv and (128 - floor(rnv)) or nil
    if not zs or ev(zs, "ReceivingNote") == nil then
      rep[#rep + 1] = string.format("Pad %d: no ZoneSettings, skipped", i)
    elseif not rkey or rkey < 0 or rkey > 127 then
      rep[#rep + 1] = string.format("Pad %d: invalid ReceivingNote (%s), skipped", i, tostring(ev(zs, "ReceivingNote")))
    else
      local key = math.tointeger(rkey)
      local tag = "Key " .. key
      local tags = adg_pad_devices(b)
      local simps = xiter(b, "OriginalSimpler")
      if #simps == 0 then
        rep[#rep + 1] = string.format("%s: no Simpler in the pad (%s), not supported", tag, #tags > 0 and table.concat(tags, ", ") or "empty")
      else
        local instr = simps[1]
        if #simps > 1 then rep[#rep + 1] = string.format("%s: %d Simplers in the pad (layers), only the first one is used", tag, #simps) end
        local others = {}
        for _, t in ipairs(tags) do if t ~= "OriginalSimpler" then others[#others + 1] = t end end
        if #others > 0 then rep[#rep + 1] = string.format("%s: other devices in the pad not mapped: %s", tag, table.concat(others, ", ")) end
        local c = new_cell()
        c.lokey, c.hikey = key, key
        c.name = ev(b, "Name", "") or ""
        if parse_simpler(instr, c, kit.file, rep, tag) then
          local send = ef(zs, "SendingNote", 60)
          local off = (send - c.root) * 100.0
          if off ~= 0 then
            rep[#rep + 1] = string.format("%s: SendingNote %d ≠ RootKey %d, offset of %s cents added to tune_cents", tag, send, c.root, (off >= 0 and "+" or "") .. fmt_g(off))
          end
          -- mixer of the pad (level/pan/mute)
          local mix = xpath(b, "MixerPreset/AbletonDevicePreset/Device/AudioBranchMixerDevice")
          if mix then
            c.vol_db = c.vol_db + db_of_linear(ef(mix, "Volume/Manual", 1.0))
            c.pan = c.pan + ef(mix, "Panorama/Manual")
            if not eb(mix, "Speaker/Manual", true) then
              c.raw.muted = true
              rep[#rep + 1] = tag .. ": pad is muted in the original"
            end
          end
          c.tune_cents = rnd(c.tune_cents + off)
          c.vol_db = rnd(c.vol_db)
          c.pan = rnd(clamp(c.pan, -1, 1))
          c.choke = math.tointeger(floor(ef(zs, "ChokeGroup", 0)))
          if eb(b, "IsSoloed") then rep[#rep + 1] = tag .. ": pad is soloed in the original" end
          cells[#cells + 1] = c
        end
      end
    end
  end
  sort_cells(cells)
  for _, c in ipairs(cells) do
    if c.filter.slope then
      rep[#rep + 1] = "ADG filter: slope switch assumed as true = 24 dB, false = 12 dB (not measured in Live)"
      break
    end
  end
  kit.cells = cells
  return kit
end

-- ------------------------------------------------------------
-- Battery .kt3 (Kontakt 2 container, spec 2.1) - port of _shared/tt_kitimport_kt3.py
--   wrapper: header 12 90 A8 7F (LE) or 7F A8 90 12 (Mac) + u32 size; stream = zlib or FastLZ (level 1/2)
--   content: XML (Battery 3 itself, converter build 7) or the same object tree in binary form (converter build 18, Geist, 5pin)
-- ------------------------------------------------------------
local KT3_MAGIC_LE, KT3_MAGIC_BE = 0x7FA89012, 0x1290A87F
local KT3_NUM_CELLS = 128
local KT3_PROGRAM_VOL_REF = 0.5                      -- program volume 0.5 = 0 dB
local KT3_FACTORY_ENV = { atkCurving = -0.33199998736381531, attack = 1.0, decay = 750.0, hold = 0.0, release = 4716.5, sustain = 1.0, noteOffLess = 0 }
-- Kontakt default of the envelope (the switched-off spare node in the XML looks the same); the binary format offers no way to find the off state,
-- so this set of values is not applied
local KT3_KONTAKT_ENV = { atkCurving = -0.33199998736381531, attack = 1.0, decay = 750.0, hold = 0.0, release = 1050.0, sustain = 0.25, noteOffLess = 0 }
local KT3_FX_CLASS = { [17] = "Shaper", [26] = "LoFi", [21] = "Filter", [30] = "Compressor", [11] = "Inverter", [45] = "SendLevels" }
local KT3_FILTER_XML = {
  lp1pole = { "lp", 6 }, lp2pole = { "lp", 12 }, lp4pole = { "lp", 24 },
  hp1pole = { "hp", 6 }, hp2pole = { "hp", 12 }, hp4pole = { "hp", 24 },
  bp2pole = { "bp", 12 }, bp4pole = { "bp", 24 },
}
local KT3_FILTER_BIN = { [6] = "lp2pole", [4] = "bp2pole" }
local KT3_CUTOFF_HZ0, KT3_CUTOFF_OCT = 33.0, 9.0       -- hz = 33 * 2^(9*x)

local function kt3_error(msg) error(msg, 0) end

-- ---- Entpacker
-- FastLZ level 1 or 2 (level from the upper 3 bits of the first byte); start = 0-based start of the stream
local function unpack_fastlz(b, start)
  local first_byte = sbyte(b, start + 1)
  if not first_byte then kt3_error("FastLZ: stream ends in the middle of a record") end
  local level = (first_byte >> 5) + 1
  if level ~= 1 and level ~= 2 then kt3_error(string.format("FastLZ level %d unknown", level)) end
  local ip, stop = start + 1, #b
  local out, n = {}, 0
  local first = true
  local function need(v)
    if v == nil then kt3_error("FastLZ: stream ends in the middle of a record") end
    return v
  end
  while ip <= stop do
    local c = sbyte(b, ip)
    ip = ip + 1
    if first then c = c & 31; first = false end
    local t = c >> 5
    if t == 0 then
      local l = c + 1
      for i = 0, l - 1 do
        local v = sbyte(b, ip + i)
        if v == nil then break end
        n = n + 1
        out[n] = v
      end
      ip = ip + l
    else
      local l = t
      if t == 7 then
        if level == 1 then
          l = l + need(sbyte(b, ip))
          ip = ip + 1
        else
          repeat
            local code = need(sbyte(b, ip))
            ip = ip + 1
            l = l + code
          until code ~= 255
        end
      end
      local code = need(sbyte(b, ip))
      ip = ip + 1
      local ofs = ((c & 31) << 8) + code
      if level == 2 and code == 255 and (c & 31) == 31 then
        ofs = 8191 + (need(sbyte(b, ip)) << 8) + need(sbyte(b, ip + 1))
        ip = ip + 2
      end
      local ref0 = n - ofs - 1
      if ref0 < 0 then kt3_error("FastLZ: invalid back reference") end
      for i = 0, l + 1 do out[n + 1 + i] = out[ref0 + 1 + i] end
      n = n + l + 2
    end
  end
  return bytes_to_string(out, n)
end
M.unpack_fastlz = unpack_fastlz

local function is_zlib(b, i)                        -- i is 0-based
  local a, c = sbyte(b, i + 1), sbyte(b, i + 2)
  return a == 0x78 and (c == 0x01 or c == 0x5E or c == 0x9C or c == 0xDA) and ((a << 8) | c) % 31 == 0
end

-- size = 0: search for the zlib stream behind the header; the first candidate whose unpacked start is "<?xml" or a program chunk (28 00) is accepted
local function find_zlib_stream(data)
  local from = 1
  while true do
    local a, b = sfind(data, "x[\1\94\156\218]", from)
    if not a then return -1 end
    from = b + 1
    local i = a - 1
    if i >= 16 and is_zlib(data, i) then
      local ok, head = pcall(inflate, ssub(data, i + 1, i + 8192), 3, 32)
      if ok and (ssub(head, 1, 5) == "<?xml" or ssub(head, 1, 2) == "\40\0") then return i end
    end
  end
end

-- (payload, info{container, endian, start})
local function kt3_unpack(data)
  if #data < 16 then kt3_error("file too short") end
  local magic = sunpack("<I4", data, 1)
  local endian, size
  if magic == KT3_MAGIC_LE then endian, size = "le", sunpack("<I4", data, 5)
  elseif magic == KT3_MAGIC_BE then endian, size = "be", sunpack(">I4", data, 5)
  else kt3_error(string.format("not a Battery 3 file (signature %08X)", magic)) end
  local start = (size > 0 and size < #data) and (#data - size) or -1
  if start < 16 then
    start = find_zlib_stream(data)
    if start < 0 then kt3_error("data stream not found") end
  end
  if is_zlib(data, start) then
    local ok, out = pcall(inflate, data, start + 3)
    if not ok then kt3_error("zlib: " .. tostring(out)) end
    return out, { container = "zlib", endian = endian, start = start }
  end
  return unpack_fastlz(data, start), { container = "fastlz", endian = endian, start = start }
end
M.kt3_unpack = kt3_unpack

-- ---- helpers
local function cents_of(ratio)
  if ratio and ratio > 0 then return 1200.0 * log(ratio, 2) end
  return 0.0
end
local function hz_of(x) return KT3_CUTOFF_HZ0 * 2.0 ^ (KT3_CUTOFF_OCT * x) end
local function fnum(s, default)
  local n = tonumber(s)
  if n == nil then return default or 0.0 end
  return n + 0.0
end
local function inum(s, default)
  local n = tonumber(s)
  if n == nil then return default or 0 end
  return math.tointeger(n >= 0 and floor(n) or -floor(-n)) or (default or 0)
end

-- html.unescape for the K2 XML (numeric and the Latin-1/basic entities)
local HTML_ENT = { amp = "&", lt = "<", gt = ">", quot = '"', apos = "'" }
do
  local names = { "nbsp", "iexcl", "cent", "pound", "curren", "yen", "brvbar", "sect", "uml", "copy", "ordf", "laquo", "not", "shy", "reg", "macr",
    "deg", "plusmn", "sup2", "sup3", "acute", "micro", "para", "middot", "cedil", "sup1", "ordm", "raquo", "frac14", "frac12", "frac34", "iquest",
    "Agrave", "Aacute", "Acirc", "Atilde", "Auml", "Aring", "AElig", "Ccedil", "Egrave", "Eacute", "Ecirc", "Euml", "Igrave", "Iacute", "Icirc", "Iuml",
    "ETH", "Ntilde", "Ograve", "Oacute", "Ocirc", "Otilde", "Ouml", "times", "Oslash", "Ugrave", "Uacute", "Ucirc", "Uuml", "Yacute", "THORN", "szlig",
    "agrave", "aacute", "acirc", "atilde", "auml", "aring", "aelig", "ccedil", "egrave", "eacute", "ecirc", "euml", "igrave", "iacute", "icirc", "iuml",
    "eth", "ntilde", "ograve", "oacute", "ocirc", "otilde", "ouml", "divide", "oslash", "ugrave", "uacute", "ucirc", "uuml", "yacute", "thorn", "yuml" }
  for i, nme in ipairs(names) do HTML_ENT[nme] = utf8.char(159 + i) end
end
local function html_unescape(s)
  if not s or not sfind(s, "&", 1, true) then return s or "" end
  return (s:gsub("&(#?[%w]+);", function(e)
    if HTML_ENT[e] then return HTML_ENT[e] end
    local h = e:match("^#[xX](%x+)$")
    if h then local cp = tonumber(h, 16); if cp and cp < 0x110000 then return utf8.char(cp) end end
    local d = e:match("^#(%d+)$")
    if d then local cp = tonumber(d); if cp and cp < 0x110000 then return utf8.char(cp) end end
    return nil
  end))
end

local function latin1_to_utf8(s)
  return (s:gsub("[\128-\255]", function(c) return utf8.char(c:byte()) end))
end

-- does the file exist? Windows ignores case anyway; otherwise fall back to case_resolve
-- base = folder of the kit: network paths only on its share (path_ok)
local function isfile_ci(path, base)
  if not path_ok(path, base) then return "" end
  if fs.exists(path) then return path end
  if SEP == "\\" then return "" end
  local r = case_resolve(path)
  if r ~= "" and fs.exists(r) then return r end
  return ""
end

-- os.path.dirname (ntpath): roots stay roots
local function py_dirname(p)
  local drive, rest = p:match("^(%a:)(.*)$")
  if not drive then drive, rest = "", p end
  local i = rest:find("[/\\][^/\\]*$")
  if not i then return drive end
  local head = rest:sub(1, i)
  local stripped = head:gsub("[/\\]+$", "")
  if stripped == "" then stripped = head end
  return drive .. stripped
end

local sample_cache, sample_cache_n = {}, 0

-- sample path relative to the folder of the .kt3 (ups x ".." then folders, file); ups < 0 = absolute path in the kit. Fallback: an ancestor of the
-- .kt3 folder whose name matches a folder of the path, and from there the remaining folder names (kit and samples copied elsewhere)
local function rel_sample_uncached(kt3dir, ups, dirs, fname)
  if ups >= 0 then
    local parts = { kt3dir }
    for _ = 1, ups do parts[#parts + 1] = ".." end
    for _, d in ipairs(dirs) do parts[#parts + 1] = d end
    parts[#parts + 1] = fname
    local hit = isfile_ci(norm_path(pjoin(table.unpack(parts)), SEP), kt3dir)
    if hit ~= "" then return hit end
  end
  local base = norm_path(kt3dir, SEP)
  local anc = {}
  while true do
    anc[#anc + 1] = base
    local up = py_dirname(base)
    if up == base then break end
    base = up
  end
  for _, a in ipairs(anc) do
    local name = base_of(a):lower()
    for k = #dirs, 1, -1 do
      if dirs[k]:lower() == name then
        local parts = { a }
        for j = k + 1, #dirs do parts[#parts + 1] = dirs[j] end
        parts[#parts + 1] = fname
        local hit = isfile_ci(norm_path(pjoin(table.unpack(parts)), SEP), kt3dir)
        if hit ~= "" then return hit end
      end
    end
  end
  return ""
end

local function rel_sample(kt3dir, ups, dirs, fname)
  local key = kt3dir .. "|" .. ups .. "|" .. table.concat(dirs, "\1") .. "|" .. fname
  local v = sample_cache[key]
  if v == nil then
    if sample_cache_n > 20000 then sample_cache, sample_cache_n = {}, 0 end
    v = rel_sample_uncached(kt3dir, ups, dirs, fname)
    sample_cache[key] = v
    sample_cache_n = sample_cache_n + 1
  end
  return v
end

-- (frames, sample rate) from the bytes of a WAV file in memory, otherwise nil
local function wav_frames_bytes(buf)
  local j, ch, bits, rate = 12, nil, nil, nil
  while j + 8 <= #buf do
    local cid, sz = ssub(buf, j + 1, j + 4), (sunpack("<I4", buf, j + 5))
    if cid == "fmt " then
      if j + 24 > #buf then return nil end
      ch, rate = (sunpack("<I2", buf, j + 11)), (sunpack("<I4", buf, j + 13))
      bits = (sunpack("<I2", buf, j + 23))
    elseif cid == "data" then
      if ch and ch ~= 0 and bits and bits ~= 0 then
        return min(sz, #buf - j - 8) // (ch * max(1, bits // 8)), rate
      end
      return nil
    end
    j = j + 8 + sz + (sz & 1)
  end
  return nil
end

-- embedded WAV files in the header area before the data stream: "RIFF <u32 n> WAVE" -> { offset (0-based), length n + 8, frames, sample rate }
local function find_embedded(data, limit)
  local out = {}
  local head = ssub(data, 1, limit)
  local from = 1
  while true do
    local a, b = sfind(head, "RIFF....WAVE", from)
    if not a then break end
    from = b + 1
    local n = (sunpack("<I4", head, a + 4)) + 8
    if a - 1 + n <= limit then
      local fr, rate = wav_frames_bytes(ssub(data, a, a + n - 1))
      out[#out + 1] = { a - 1, n, fr or false, rate or false }
    end
  end
  return out
end

-- assigns the embedded WAVs to the zones: keys = one sample key per zone; as many WAVs as zones -> in order, as many as
-- different samples -> by first occurrence; otherwise a message and no assignment (false)
local function embed_index(keys, emb, rep)
  local res = {}
  if #emb == 0 then
    for i = 1, #keys do res[i] = false end
    return res
  end
  if #emb == #keys then
    for i = 1, #keys do res[i] = emb[i] end
    return res
  end
  local uniq, pos = {}, {}
  for _, k in ipairs(keys) do
    if not pos[k] then uniq[#uniq + 1] = k; pos[k] = #uniq end
  end
  if #emb == #uniq then
    for i, k in ipairs(keys) do res[i] = emb[pos[k]] end
    return res
  end
  rep[#rep + 1] = string.format("%d embedded WAV files match neither %d zones nor %d different samples, ignored", #emb, #keys, #uniq)
  for i = 1, #keys do res[i] = false end
  return res
end

local function label(cell, idx) return string.format("Cell %d '%s' (key %d)", idx, cell.name, cell.lokey) end
local function short(cell, idx) return string.format("%d '%s'", idx, cell.name) end

-- summary lines (Python _Report.agg/flush): similar notes of many cells go into ONE line; the state is kept in rep._agg until flush
local AGG_LIMIT = 6
local function agg(rep, title, detail)
  local a = rep._agg
  if not a then a = { groups = {}, order = {} }; rep._agg = a end
  if not a.groups[title] then a.groups[title] = {}; a.order[#a.order + 1] = title end
  table.insert(a.groups[title], detail)
end
local function agg_flush(rep)
  local a = rep._agg
  if not a then return end
  for _, t in ipairs(a.order) do
    local d = a.groups[t]
    local more = #d > AGG_LIMIT and string.format("; ... and %d more", #d - AGG_LIMIT) or ""
    local first = {}
    for i = 1, math.min(#d, AGG_LIMIT) do first[i] = d[i] end
    rep[#rep + 1] = string.format("%s (%d): %s%s", t, #d, table.concat(first, "; "), more)
  end
  rep._agg = nil
end

-- layer choice: the zone with the highest highVelocity, then the highest lowVelocity (the earliest on a tie)
local function choose_primary(zones)
  local best = 1
  for i = 2, #zones do
    local a, b = zones[i], zones[best]
    if a.hivel > b.hivel or (a.hivel == b.hivel and a.lovel > b.lovel) then best = i end
  end
  return best
end

-- ---- XML content
-- tolerant tree building (the K2 XML is not well-formed: value="<none>")
local function kt3_xml_tree(text)
  local root = { tag = "#root", a = {}, kids = {}, parent = nil }
  local cur = root
  local pos = 1
  while true do
    local lt = sfind(text, "<", pos, true)
    if not lt then break end
    local p = lt + 1
    local close = false
    if ssub(text, p, p) == "/" then close = true; p = p + 1 end
    local ts, te = sfind(text, "^[%a_][%w_]*", p)
    local matched = false
    if ts then
      local tag = ssub(text, ts, te)
      p = te + 1
      local attrs_start = p
      while true do
        local as, ae = sfind(text, '^%s+[%w_:%-]+="[^"]*"', p)
        if not as then break end
        p = ae + 1
      end
      local attrs = ssub(text, attrs_start, p - 1)
      local _, we = sfind(text, "^%s*", p)
      p = we + 1
      local selfc = false
      if ssub(text, p, p) == "/" then selfc = true; p = p + 1 end
      if ssub(text, p, p) == ">" then
        matched = true
        pos = p + 1
        if close then
          local c = cur
          while c and c.tag ~= tag do c = c.parent end
          if c and c.parent then cur = c.parent end
        else
          local a = {}
          for k, v in attrs:gmatch('([%w_:%-]+)="([^"]*)"') do a[k] = v end
          local n = { tag = tag, a = a, kids = {}, parent = cur }
          cur.kids[#cur.kids + 1] = n
          if not selfc then cur = n end
        end
      end
    end
    if not matched then pos = lt + 1 end
  end
  return root
end

local function nfind(n, tag)
  local out = {}
  for _, k in ipairs(n.kids) do if k.tag == tag then out[#out + 1] = k end end
  return out
end
local function nfirst(n, tag)
  for _, k in ipairs(n.kids) do if k.tag == tag then return k end end
  return nil
end
local function nparams(n)
  local d = {}
  for _, k in ipairs(n.kids) do
    if k.tag == "V" then d[k.a.name or ""] = html_unescape(k.a.value or "") end
  end
  return d
end
local function ndesc(n, tag, out)
  out = out or {}
  for _, k in ipairs(n.kids) do
    if k.tag == tag then out[#out + 1] = k end
    ndesc(k, tag, out)
  end
  return out
end

-- sample reference file_ex2: '@' + 'b'* + ('d' + 3 digits length + name)* + 'F' + 11 characters + file name; 'm' = monolith. (ups, dirs, fname, mono) or nil
local function parse_file_ex2(s)
  s = html_unescape(s or "")
  if ssub(s, 1, 1) ~= "@" then return nil end
  local i, ups, dirs, mono = 2, 0, {}, ""
  while i <= #s do
    local c = ssub(s, i, i)
    if c == "b" then
      ups = ups + 1
      i = i + 1
    elseif (c == "d" or c == "m") and ssub(s, i + 1, i + 3):match("^%d%d%d$") then
      local n = tonumber(ssub(s, i + 1, i + 3))
      local name = ssub(s, i + 4, i + 3 + n)
      if c == "d" then dirs[#dirs + 1] = name else mono = name end
      i = i + 4 + n
    elseif c == "F" then
      return ups, dirs, ssub(s, i + 12), mono
    else
      return nil
    end
  end
  return nil
end

local function xml_zone(z)
  local pn = nfirst(z, "Parameters")
  local p = pn and nparams(pn) or {}
  local smp = nfirst(z, "Sample")
  local sv = smp and nparams(smp) or {}
  local loops = {}
  local lps = nfirst(z, "Loops")
  for _, lp in ipairs(lps and nfind(lps, "Loop") or {}) do
    local lv = nparams(lp)
    loops[#loops + 1] = { mode = lv.mode or "oneshot", start = inum(lv.loopStart), length = inum(lv.loopLength), count = inum(lv.loopCount) }
  end
  return {
    group = inum(z.a.groupIdx, -1),
    lokey = inum(p.lowKey), hikey = inum(p.highKey), root = inum(p.rootKey, 60),
    lovel = inum(p.lowVelocity, 1), hivel = inum(p.highVelocity, 127),
    vol = fnum(p.zoneVolume, 1.0), pan = fnum(p.zonePan), tune = fnum(p.zoneTune, 1.0),
    sstart = inum(p.sampleStart), send = inum(p.sampleEnd),
    ex2 = sv.file_ex2 or "", loops = loops,
  }
end

local function mod_targets(mod)
  local tg = nfirst(mod, "Targets")
  local out = {}
  for _, t in ipairs(tg and nfind(tg, "Target") or {}) do out[#out + 1] = nparams(t).target or false end
  return out
end
local function has_target(list, name)
  for _, t in ipairs(list) do if t == name then return true end end
  return false
end

-- active volume envelope (ms) or nil
local function xml_env(group)
  local im = nfirst(group, "IntModulators")
  for _, mod in ipairs(im and nfind(im, "K2_IntMod") or {}) do
    local env = nfirst(mod, "Envelope")
    if env and env.a.type == "ahdsr" then
      if not (nparams(mod).bypass == "yes" or not has_target(mod_targets(mod), "volume")) then
        local e = nparams(env)
        return { attack = fnum(e.attack), hold = fnum(e.hold), decay = fnum(e.decay), sustain = fnum(e.sustain, 1.0), release = fnum(e.release),
          noteOffLess = e.noteOffLessMode == "yes" and 1 or 0, atkCurving = fnum(e.atkCurving) }
      end
    end
  end
  return nil
end

local function xml_other_mods(group)
  local out = {}
  local im = nfirst(group, "IntModulators")
  for _, mod in ipairs(im and nfind(im, "K2_IntMod") or {}) do
    local v = nparams(mod)
    if v.bypass ~= "yes" then
      local targets = mod_targets(mod)
      local kind = ""
      for _, k in ipairs(mod.kids) do
        if k.tag == "Envelope" or k.tag == "LFO" then kind = k.tag .. ":" .. (k.a.type or ""); break end
      end
      if not (kind == "Envelope:ahdsr" and has_target(targets, "volume")) then
        local ts = {}
        for _, t in ipairs(targets) do if t then ts[#ts + 1] = t end end
        out[#out + 1] = string.format("%s->%s", kind ~= "" and kind or (v.name or "?"), #ts > 0 and table.concat(ts, ",") or "?")
      end
    end
  end
  return out
end

-- active filter effect of the group: (type name, cutoff, resonance) or nil; other active FX as names
local function xml_filter(group)
  local flt, others = nil, {}
  local fx = nfirst(group, "GroupInsertFX")
  for _, e in ipairs(fx and nfind(fx, "K2_Effect") or {}) do
    if nparams(e).bypass ~= "yes" then
      for _, sub in ipairs(e.kids) do
        if sub.tag ~= "V" then
          if sub.tag == "Filter" then
            local sv = nparams(sub)
            local ty = sub.a.type or ""
            if ty:sub(1, 2) == "eq" then others[#others + 1] = string.format("EQ (%s)", ty)
            elseif not flt then flt = { ty, fnum(sv.cutoff), fnum(sv.resonance) } end
          elseif sub.tag ~= "SendLevels" then
            others[#others + 1] = sub.tag
          end
        end
      end
    end
  end
  return flt, others
end

-- velocity -> volume (depth 0..1) from the ExtMod velocity; nil if none is present/active
local function xml_velamp(group)
  local em = nfirst(group, "ExtModulators")
  for _, mod in ipairs(em and nfind(em, "K2_ExtMod") or {}) do
    local v = nparams(mod)
    if v.source == "velocity" and v.bypass ~= "yes" then
      local tg = nfirst(mod, "Targets")
      for _, t in ipairs(tg and nfind(tg, "Target") or {}) do
        local tv = nparams(t)
        if tv.target == "volume" then return fnum(tv.intensity, 1.0) end
      end
    end
  end
  return nil
end

local function build_cell_common(cell, idx, zones, rep)
  local z = zones[choose_primary(zones)]
  cell.lokey, cell.hikey = z.lokey, z.hikey
  if #zones > 1 then
    local layers = {}
    for _, x in ipairs(zones) do
      local b = base_of(x.path or "")
      layers[#layers + 1] = { sample = b ~= "" and b or (x.fname or ""), lovel = x.lovel, hivel = x.hivel }
    end
    cell.raw.layers = layers
    local pb = base_of(z.path or "")
    agg(rep, "Velocity layers: only the layer of the highest velocity is played, layer switching cannot be mapped",
      string.format("%s (%d layers, using %d-%d %s)", short(cell, idx), #zones, z.lovel, z.hivel, pb ~= "" and pb or "?"))
  end
  return z
end

-- take over the sample path, determine frames, start/end/loop as fractions
local function finish_sample(cell, idx, z, rep, frames_hint)
  cell.sample = z.path or ""
  local frames = nil
  if cell.sample ~= "" then
    local wf = wav_frames(cell.sample)
    if wf then
      frames = wf
      if frames_hint and frames_hint ~= 0 and frames_hint ~= frames then
        rep[#rep + 1] = string.format("%s: sample has %d frames, the kit lists %d", label(cell, idx), frames, frames_hint)
      end
    end
  end
  if frames == nil and z.emb then frames = z.emb[3] or nil end
  if frames == nil then frames = frames_hint end
  cell.raw.frames = frames
  local ss, se = z.sstart, z.send
  if ss ~= 0 or se ~= 0 then
    if frames and frames ~= 0 then
      cell.start = ss > 0 and rnd(clamp(ss / frames, 0.0, 1.0)) or 0.0
      if se < 0 then cell["end"] = rnd(clamp((frames + se) / frames, 0.0, 1.0))
      elseif se > 0 then cell["end"] = rnd(clamp(se / frames, 0.0, 1.0)) end
      rep[#rep + 1] = string.format("%s: sample start %d / end %d frames in the kit (negative end = counted from the end of the file) -> start %.4f, end %.4f",
        label(cell, idx), ss, se, cell.start, cell["end"])
    else
      cell.raw.sample_start_end = { ss, se }
      rep[#rep + 1] = string.format("%s: sample start/end (raw %d/%d) not converted, sample length unknown", label(cell, idx), ss, se)
    end
  end
  for _, lp in ipairs(z.loops or {}) do
    if lp.mode ~= "oneshot" and frames and frames ~= 0 and lp.length > 0 then
      cell.loop = { on = true, start = rnd(clamp(lp.start / frames, 0, 1)), ["end"] = rnd(clamp((lp.start + lp.length) / frames, 0, 1)) }
      cell.raw.loop_mode = lp.mode
      break
    end
  end
  return frames
end

local function apply_filter(cell, idx, ftype_name, cutoff, res, rep, raw_code)
  cell.raw.filter_raw = { type = raw_code ~= nil and raw_code or ftype_name, cutoff = rnd(cutoff, 6), res = rnd(res, 6) }
  local fx = ftype_name and KT3_FILTER_XML[ftype_name]
  if fx then
    local t, slope = fx[1], fx[2]
    cell.filter = { type = t, hz = rnd(hz_of(cutoff), 2), res = rnd(clamp(res, 0.0, 1.0)), slope = slope }
    rep[#rep + 1] = string.format("%s: filter %s %d dB/oct, cutoff %.0f Hz (scale 33 Hz*2^(9x), calibrated against one SFZ value), resonance %.3f",
      label(cell, idx), t:upper(), slope, cell.filter.hz, res)
  else
    rep[#rep + 1] = string.format("%s: filter type %s (raw %s), cutoff %.4f, resonance %.4f not converted",
      label(cell, idx), ftype_name or "?", raw_code == nil and "None" or tostring(raw_code), cutoff, res)
  end
end

local function apply_env(cell, idx, env, rep, factory)
  local ms = {}
  for k, v in pairs(env) do ms[k] = rnd(v, 4) end
  cell.raw.env_ms = ms
  if env.noteOffLess ~= 0 then cell.oneshot = true
  elseif factory then cell.oneshot = nil
  else cell.oneshot = false end
  if factory then return end
  cell.amp = { a = rnd(env.attack / 1000.0, 6), d = rnd(env.decay / 1000.0, 6), s = rnd(clamp(env.sustain, 0.0, 1.0)), r = rnd(env.release / 1000.0, 6) }
  if env.hold > 0 then agg(rep, "Hold stage of the envelope cannot be mapped", string.format("%s %.0f ms", short(cell, idx), env.hold)) end
end

local function parse_xml_kit(kit, text, kt3dir, emb)
  local rep = kit.report
  local root = kt3_xml_tree(text)
  local progs = ndesc(root, "K2_Program")
  if #progs == 0 then kt3_error("no K2_Program in the XML") end
  local prog = progs[1]
  local pname = html_unescape(prog.a.name or "")
  if pname ~= "" then kit.name = pname end
  local ppn = nfirst(prog, "Parameters")
  local pp = ppn and nparams(ppn) or {}
  local pv = fnum(pp.volume, KT3_PROGRAM_VOL_REF)
  local prog_db = db_of_linear(pv / KT3_PROGRAM_VOL_REF)
  kit.program_volume, kit.program_db = rnd(pv, 6), rnd(prog_db, 3)
  if abs(prog_db) > 0.05 then
    rep[#rep + 1] = string.format("Program volume %.4f = %+.2f dB (reference 0.5 = 0 dB by converter convention, not verified for Battery's own kits with 1.0) NOT added to the cells", pv, prog_db)
  end
  -- voice groups -> choke
  local vgs = {}
  local poly = nfirst(prog, "Polyphony")
  for _, vg in ipairs(poly and nfind(poly, "VoiceGroup") or {}) do
    vgs[inum(vg.a.index)] = inum(nparams(vg).exclusionGroup, -1)
  end
  local groups = {}
  local grp = nfirst(prog, "Groups")
  for _, g in ipairs(grp and nfind(grp, "K2_Group") or {}) do groups[inum(g.a.index)] = g end
  local bygroup = {}
  local zn = nfirst(prog, "Zones")
  local xz, ex2keys = {}, {}
  for _, z in ipairs(zn and nfind(zn, "K2_Zone") or {}) do
    xz[#xz + 1] = xml_zone(z)
    ex2keys[#ex2keys + 1] = xz[#xz].ex2
  end
  local embz = embed_index(ex2keys, emb, rep)
  for zi, zz in ipairs(xz) do
    zz.emb = embz[zi] or nil
    local ups, dirs, fname, mono = parse_file_ex2(zz.ex2)
    zz.path = ""
    if ups then
      if mono ~= "" then zz.mono = mono else zz.path = rel_sample(kt3dir, ups, dirs, fname) end
      zz.fname = fname
    end
    bygroup[zz.group] = bygroup[zz.group] or {}
    table.insert(bygroup[zz.group], zz)
  end
  local gkeys = {}
  for gi in pairs(bygroup) do gkeys[#gkeys + 1] = gi end
  table.sort(gkeys)
  local cells = {}
  for _, gi in ipairs(gkeys) do
    local g = groups[gi]
    if not g then
      rep[#rep + 1] = string.format("Zone refers to group %d, which does not exist (skipped)", gi)
    else
      local zones = bygroup[gi]
      local gpn = nfirst(g, "Parameters")
      local gp = gpn and nparams(gpn) or {}
      local c = new_cell()
      local gname = html_unescape(g.a.name or "")
      c.name = gname ~= "" and gname or stem_of(zones[1].fname or "")
      local z = build_cell_common(c, gi, zones, rep)
      local bl, bh = inum(gp.batteryLowKey, -1), inum(gp.batteryHighKey, -1)
      if bl >= 0 and bh >= bl and not (bl == c.lokey and bh == c.hikey) then
        agg(rep, "Cell key differs from the zone key, the zone key is used", string.format("%s: %d-%d", short(c, gi), bl, bh))
      end
      c.root = gp.keyTracking == "yes" and z.root or c.lokey
      c.vol_db = rnd(db_of_linear(fnum(gp.volume, 1.0)) + db_of_linear(z.vol), 4)
      c.pan = rnd(clamp(fnum(gp.pan) + z.pan, -1.0, 1.0), 4)
      local gt = fnum(gp.tune, 1.0)
      gt = gt > 0 and gt or 1.0                      -- the converter writes 0 for "no tuning"
      local zt = z.tune > 0 and z.tune or 1.0
      c.tune_cents = rnd(cents_of(gt * zt), 3)
      if gp.keyTracking == "yes" and z.root ~= c.lokey then
        agg(rep, "Key tracking on, root != key: sample is played transposed", string.format("%s (%+d semitones)", short(c, gi), c.lokey - z.root))
      end
      c.reverse = gp.reverse == "yes"
      local vgi = inum(gp.voiceGroup, -1)
      if (vgs[vgi] or -1) >= 0 then c.choke = vgs[vgi] + 1 end
      local env = xml_env(g)
      if env then apply_env(c, gi, env, rep) end
      local va = xml_velamp(g)
      if va ~= nil then
        c.vel_amp = rnd(clamp(va, 0.0, 1.0))
        if va < 0 or va > 1 then agg(rep, "Velocity depth outside 0..1, limited", string.format("%s %.3f", short(c, gi), va)) end
      end
      local flt, other_fx = xml_filter(g)
      if flt then apply_filter(c, gi, flt[1], flt[2], flt[3], rep) end
      if #other_fx > 0 then
        c.raw.fx_aktiv = other_fx
        agg(rep, "Active insert FX not mapped", string.format("%s [%s]", short(c, gi), table.concat(other_fx, ", ")))
      end
      local mods = xml_other_mods(g)
      if #mods > 0 then
        c.raw.mods_aktiv = mods
        agg(rep, "Active modulators not mapped", string.format("%s [%s]", short(c, gi), table.concat(mods, ", ")))
      end
      if gp.muted == "yes" then
        -- a muted cell does not sound in the original (e.g. switched-off microphone layers): do not import it
        kit.skipped = kit.skipped or {}
        table.insert(kit.skipped, { cell_index = gi, name = c.name, lokey = c.lokey, reason = "muted" })
        agg(rep, "Muted in the kit, not imported", short(c, gi))
      else
        if gp.releaseTrigger == "yes" then
          c.raw.release_trigger = true
          agg(rep, "Release trigger cell (plays on note-off), cannot be mapped", short(c, gi))
        end
        if z.path == "" and z.emb then
          c.raw.embedded = { offset = z.emb[1], length = z.emb[2], name = z.fname or "" }
          agg(rep, "Sample is embedded in the .kt3 (no separate sample file, cannot be loaded)", short(c, gi))
        elseif z.mono and z.mono ~= "" then
          c.raw.monolith = z.mono
          agg(rep, "Sample is inside a monolith (.nkx), no separate file", string.format("%s in '%s'", short(c, gi), z.mono))
        elseif z.path == "" then
          agg(rep, "Sample file not found", string.format("%s -> %s", short(c, gi), z.fname or "?"))
        end
        finish_sample(c, gi, z, rep)
        c.raw.cell_index = gi
        cells[#cells + 1] = c
      end
    end
  end
  return cells
end

-- ---- binary content
local function u32(o, off) return (sunpack("<I4", o, off + 1)) end          -- off is 0-based
local function i32(o, off) return (sunpack("<i4", o, off + 1)) end
local function u16(o, off) return (sunpack("<I2", o, off + 1)) end
local function f32(o, off) return (sunpack("<f", o, off + 1)) end

-- the 128 group header records: FF FF FF FF <u32 record length> <u32 n> <n UTF-16 characters> <vol f32><pan f32><tune f32> ...; list { start, end_of_name, name } (0-based)
local function bin_groups(o)
  local res = {}
  local from = 1
  while true do
    local a, b = sfind(o, "\255\255\255\255", from, true)
    if not a then break end
    from = b + 1                                   -- finditer: non-overlapping
    local p = a - 1
    if p + 12 <= #o then
      local rl, n = u32(o, p + 4), u32(o, p + 8)
      if n <= 300 and rl == 4 + 2 * n + 36 then
        local e = p + 12 + 2 * n
        if e + 36 <= #o then
          local tail = ssub(o, e + 12 + 1, e + 36)
          if sbyte(tail, 4) == 1 and sbyte(tail, 15) == 6 then
            res[#res + 1] = { p, e, utf16le_to_utf8(ssub(o, p + 12 + 1, e)) }
          end
        end
      end
    end
  end
  return res
end

-- sample table at the end of the file: u32 count, per entry u32 token count + tokens; list { ups, dirs, fname } or nil
local function bin_sample_table(o, count)
  local stop = #o - (8 * count + 4)
  if stop <= 0 then return nil end
  for p = stop - 4, math.max(1, stop - 200000), -1 do
    if u32(o, p) == count then
      local q, out, ok = p + 4, {}, true
      for _ = 1, count do
        if q + 4 > stop then ok = false; break end
        local nt = u32(o, q)
        q = q + 4
        local ups, dirs, fname = 0, {}, nil
        for _t = 1, nt do
          if q >= stop then ok = false; break end
          local t = sbyte(o, q + 1)
          q = q + 1
          if t == 3 then
            ups = ups + 1
          elseif t == 1 then                          -- root of an absolute path: u32 drive/volume
            if q + 4 > stop then ok = false; break end
            q = q + 4
            ups = -1
          elseif t == 2 or t == 4 then
            if q + 4 > stop then ok = false; break end
            local n = u32(o, q)
            if n > 400 or q + 4 + 2 * n > stop then ok = false; break end
            local s = utf16le_to_utf8(ssub(o, q + 4 + 1, q + 4 + 2 * n))
            q = q + 4 + 2 * n
            if t == 2 then dirs[#dirs + 1] = s else fname = s end
          else
            ok = false
            break
          end
        end
        if not ok or fname == nil then ok = false; break end
        out[#out + 1] = { ups, dirs, fname }
      end
      if ok and q == stop then return out end
    end
  end
  return nil
end

local function bin_zone(o, p)
  local d = {}
  d.group = u32(o, p - 4)
  d.sstart, d.send = i32(o, p + 81), i32(o, p + 85)
  d.lovel, d.hivel = u16(o, p + 93), u16(o, p + 95)
  d.lokey, d.hikey = u16(o, p + 97), u16(o, p + 99)
  d.root = u16(o, p + 109)
  d.vol, d.pan, d.tune = f32(o, p + 111), f32(o, p + 115), f32(o, p + 119)
  d.smp = u32(o, p + 123)
  d.rate = u32(o, p + 131)
  d.frames = u32(o, p + 136)
  d.loops = {}
  return d
end

local ENV_LEAD = "\7\0\69\0\0\0\1\144\0\0\0\0\0\4\0\0\0\0\0\0\0\50\0\0\0\63\0\44\0\0\0\0\16\0"

-- last occurrence of needle (plain) in s[1..stop]
local function rfind_plain(s, needle, stop)
  local last = nil
  local from = 1
  while true do
    local a, b = sfind(s, needle, from, true)
    if not a or b > stop then break end
    last = a
    from = a + 1
  end
  return last
end

local function parse_binary_kit(kit, o, kt3dir, emb)
  local rep = kit.report
  local zpos = {}
  do
    local from = 1
    while true do
      local a, b = sfind(o, "\1\147\0\70\0\0\0", from, true)
      if not a then break end
      zpos[#zpos + 1] = a - 1
      from = b + 1
    end
  end
  if #zpos == 0 then kt3_error("no zones found in the binary content") end
  local zones = {}
  for i, p in ipairs(zpos) do zones[i] = bin_zone(o, p) end
  local groups = bin_groups(o)
  if #groups ~= KT3_NUM_CELLS then kt3_error(string.format("found %d group headers instead of %d", #groups, KT3_NUM_CELLS)) end
  local tbl = bin_sample_table(o, #zones)
  if not tbl then rep[#rep + 1] = "Sample table cannot be read: no sample paths" end
  local vgs = {}
  do
    local from = 1
    while true do
      local a, b = sfind(o, "\50\0.\0\0\0\0\96\0....", from)
      if not a then break end
      from = b + 1
      local n = u32(o, b - 4)                       -- the four bytes (word 2) = the last four of the match
      if n <= 100 then
        local q = b + 2 * n                         -- m.end() (0-based = b) + 2n
        if q + 15 <= #o then vgs[#vgs + 1] = i32(o, q + 11) end
      end
    end
  end
  local ekeys = {}
  for i, z in ipairs(zones) do
    if tbl and z.smp < #tbl then
      local e = tbl[z.smp + 1]
      ekeys[i] = "T:" .. e[1] .. "|" .. table.concat(e[2], "\1") .. "|" .. e[3]
    else
      ekeys[i] = "N:" .. z.smp
    end
  end
  local embz = embed_index(ekeys, emb, rep)
  local bygroup = {}
  for zi, z in ipairs(zones) do
    z.emb = embz[zi] or nil
    if tbl and z.smp < #tbl then
      local e = tbl[z.smp + 1]
      z.path = rel_sample(kt3dir, e[1], e[2], e[3])
      z.fname = e[3]
    else
      z.path, z.fname = "", ""
    end
    bygroup[z.group] = bygroup[z.group] or {}
    table.insert(bygroup[z.group], z)
  end
  local gkeys = {}
  for gi in pairs(bygroup) do gkeys[#gkeys + 1] = gi end
  table.sort(gkeys)
  local cells = {}
  for _, gi in ipairs(gkeys) do
    if gi >= KT3_NUM_CELLS then
      rep[#rep + 1] = string.format("Zone with cell number %d outside 0..127 skipped", gi)
    else
      local gdef = groups[gi + 1]
      local gs, ge, gname = gdef[1], gdef[2], gdef[3]
      local gnext = gi + 1 < KT3_NUM_CELLS and groups[gi + 2][1] or #o
      local gprev = gi > 0 and groups[gi][2] or math.max(0, gs - 6000)
      local zl = bygroup[gi]
      local c = new_cell()
      c.name = gname ~= "" and gname or stem_of(zl[1].fname)
      local z = build_cell_common(c, gi, zl, rep)
      local vol, pan, tune = f32(o, ge), f32(o, ge + 4), f32(o, ge + 8)
      local tail = ssub(o, ge + 12 + 1, ge + 36)
      local kt, rev, rtrig = sbyte(tail, 1), sbyte(tail, 2), sbyte(tail, 3)
      local vgi = (sunpack("<i4", tail, 11))
      c.root = kt == 1 and z.root or c.lokey
      c.vol_db = rnd(db_of_linear(vol) + db_of_linear(z.vol), 4)
      c.pan = rnd(clamp(pan + z.pan, -1.0, 1.0), 4)
      local gt = tune > 0 and tune or 1.0
      local zt = z.tune > 0 and z.tune or 1.0
      c.tune_cents = rnd(cents_of(gt * zt), 3)
      c.reverse = rev ~= 0
      if kt == 1 and z.root ~= c.lokey then
        agg(rep, "Key tracking on, root != key: sample is played transposed", string.format("%s (%+d semitones)", short(c, gi), c.lokey - z.root))
      end
      if vgi >= 0 and vgi < #vgs and vgs[vgi + 1] >= 0 then c.choke = vgs[vgi + 1] + 1
      elseif vgi >= #vgs then c.raw.voice_group = vgi end
      if rtrig ~= 0 then
        c.raw.release_trigger = true
        agg(rep, "Release trigger cell (plays on note-off), cannot be mapped", short(c, gi))
      end
      -- check the key range from the cell header against the zone
      local seg = ssub(o, gprev + 1, gs)
      local ka, kb = sfind(seg, "\1\6\0\0\0....\1\7\0\0\0\255\255\255\255")
      if ka then
        local bl, bh = u32(seg, ka + 4), u32(seg, ka + 8)
        if not (bl == c.lokey and bh == c.hikey) then
          agg(rep, "Cell key differs from the zone key, the zone key is used", string.format("%s: %d-%d", short(c, gi), bl, bh))
        end
      end
      -- insert FX (records before the name): evaluate filters, only report other active ones
      local others = {}
      local from = 1
      while true do
        local a, b = sfind(seg, "\1%%\0....\1\80\0\22\0\0\0", from)
        if not a then break end
        from = b + 1
        local clen = u32(seg, a + 2)
        local p = a - 1 + 7                          -- absolute to seg (0-based): m.start() + 7
        local bypass = sbyte(seg, p + 7 + 9 + 1)     -- o[p+7:p+29][9]
        local rest = ssub(seg, p + 29 + 1, p + clen)
        if not (bypass ~= 0 or #rest < 10) then
          local cid = u32(rest, 4)
          if cid == 21 and #rest >= 4 + 4 + 2 + 7 + 12 then
            local code, cut, res = sunpack("<I4ff", rest, 4 + 4 + 2 + 7 + 1)
            apply_filter(c, gi, KT3_FILTER_BIN[code], cut, res, rep, code)
          elseif cid ~= 45 then
            others[#others + 1] = string.format("%s(class %d)", KT3_FX_CLASS[cid] or "FX", cid)
          end
        end
      end
      if #others > 0 then
        c.raw.fx_aktiv = others
        agg(rep, "Active insert FX not mapped", string.format("%s [%s]", short(c, gi), table.concat(others, ", ")))
      end
      -- volume envelope (first ENV_AHDSR of the cell) and velocity depth
      local blk = ssub(o, gs + 1, gnext)
      local ea, eb2 = sfind(blk, ENV_LEAD, 1, true)
      if ea then
        local q = eb2                                -- em.end() (0-based)
        local atk_c, att, dec, hold, rel, sus = sunpack("<ffffff", blk, q + 1)
        local env = { atkCurving = atk_c, attack = att, decay = dec, hold = hold, release = rel, sustain = sus, noteOffLess = sbyte(blk, q + 24 + 1) }
        local function same(ref)
          for k, fv in pairs(ref) do
            if not (abs(env[k] - fv) < 0.001 * max(1.0, abs(fv))) then return false end
          end
          return true
        end
        local factory, kontakt = same(KT3_FACTORY_ENV), same(KT3_KONTAKT_ENV)
        apply_env(c, gi, env, rep, factory or kontakt)
        if kontakt then
          agg(rep, "Envelope = Kontakt default (A 1 / D 750 / S 0.25 / R 1050 ms); the binary format cannot tell it apart from 'switched off', not applied", short(c, gi))
        elseif not factory then
          rep[#rep + 1] = string.format("%s: envelope differs from the factory setting (A %.1f / D %.1f / H %.1f / S %.3f / R %.1f ms, factory 1 / 750 / 0 / 1 / 4716.5), unit assumed to be ms as in the XML, the converter's SFZ cross-check differs",
            label(c, gi), att, dec, hold, sus, rel)
        end
      else
        agg(rep, "Volume envelope not found", short(c, gi))
      end
      local vi = sfind(blk, "VEL_VOLUME", 1, true)
      local vj = vi and rfind_plain(ssub(blk, 1, vi - 1), "\6\0\0\0volume", vi - 1) or nil
      if vj then
        local va = f32(blk, vj - 1 + 10)
        if va >= -1.0001 and va <= 1.0001 then c.vel_amp = rnd(clamp(va, 0.0, 1.0)) end
      end
      finish_sample(c, gi, z, rep, z.frames)
      if z.path == "" and z.emb then
        c.raw.embedded = { offset = z.emb[1], length = z.emb[2], name = z.fname }
        agg(rep, "Sample is embedded in the .kt3 (no separate sample file, cannot be loaded)", short(c, gi))
      elseif z.path == "" then
        agg(rep, "Sample file not found", string.format("%s -> %s", short(c, gi), z.fname ~= "" and z.fname or "?"))
      end
      c.raw.cell_index = gi
      c.raw.sample_rate = z.rate
      cells[#cells + 1] = c
    end
  end
  rep[#rep + 1] = "Binary format: program volume and program voice group names not read; hold stage, LFOs, pitch envelope and modulation targets other than velocity to volume are not evaluated"
  return cells
end

-- entry point: reads a .kt3 into the kit model; unreadable files give an empty kit with the reason in the report
function M.parse_kt3(path, data)
  local kit = new_kit("kt3", path)
  local rep = kit.report
  local ok, err = pcall(function()
    data = data or fs.read(kit.file)
    if not data then kt3_error("File cannot be read: " .. kit.file) end
    local payload, info = kt3_unpack(data)
    local kt3dir = dir_of(kit.file)
    local cells, kind
    local emb = info.start > 600 and find_embedded(data, info.start) or {}
    if ssub(payload, 1, 5) == "<?xml" then
      cells = parse_xml_kit(kit, latin1_to_utf8(payload), kt3dir, emb)
      kind = "XML"
    else
      cells = parse_binary_kit(kit, payload, kt3dir, emb)
      kind = "binary"
    end
    local keys, korder = {}, {}
    for _, c in ipairs(cells) do
      if not keys[c.lokey] then keys[c.lokey] = {}; korder[#korder + 1] = c.lokey end
      table.insert(keys[c.lokey], c)
    end
    table.sort(korder)
    for _, k in ipairs(korder) do
      local cl = keys[k]
      if #cl > 1 then
        agg(rep, "Several cells on the same key (they sound together in the original, e.g. microphone layers)", string.format("key %d: %d cells (%s ...)", k, #cl, cl[1].name))
      end
    end
    agg_flush(rep)
    table.insert(rep, 1, string.format("Battery 3 kit (%s, %s, %d cells)", kind, info.container, #cells))
    for i, c in ipairs(cells) do c._i = i end
    table.sort(cells, function(a, b)
      if a.lokey ~= b.lokey then return a.lokey < b.lokey end
      local ia, ib = a.raw.cell_index or 0, b.raw.cell_index or 0
      if ia ~= ib then return ia < ib end
      return a._i < b._i
    end)
    for _, c in ipairs(cells) do c._i = nil end
    kit.cells = cells
  end)
  if not ok then
    rep._agg = nil
    rep[#rep + 1] = "kt3 cannot be read: " .. tostring(err)
  end
  return kit
end

-- ------------------------------------------------------------
-- Entry point: file -> kit model (by extension)
-- ------------------------------------------------------------
function M.parse_file(path, data)
  data = type(data) == "string" and data or fs.read(path)
  if not data then error("cannot read " .. path) end
  local ext = (path:match("%.([%w]+)$") or ""):lower()
  if ext == "kt3" then return M.parse_kt3(path, data)
  elseif ext == "sfz" then return M.parse_sfz(path, data)
  elseif ext == "adg" then return M.parse_adg(path, data) end
  error("unsupported file type: ." .. ext .. " (supported: .kt3, .sfz, .adg)")
end

-- ------------------------------------------------------------
-- Mapping to TT-DRUMCLUTCH pads (spec 3) - port of to_pads
-- ------------------------------------------------------------
local PF_VOL, PF_PAN, PF_TRNA, PF_FINA = 0, 1, 2, 3
local PF_MUTE, PF_MODE, PF_NOTE, PF_KILL = 7, 9, 10, 11
local PF_ATK, PF_DEC, PF_SUS, PF_REL = 13, 14, 15, 16
local PF_1SHOT, PF_ROOT, PF_GAINA = 17, 18, 19
local PF_START_A, PF_REV_A = 26, 28
local FLT_TYPE, FLT_CUT, FLT_RES = 43, 44, 45
local PF_CHOKE = 117
local PF_END_A = 118          -- sample end in % of the length (plug-in 2.3.0; kits only fill slot A)
local MAX_PADS = 16
local FULL_RELEASE_S = 10.0       -- release from this length on with full sustain = "play the sample to the end"
M.PF = { VOL = 0, PAN = 1, TRNA = 2, FINA = 3, MUTE = 7, MODE = 9, NOTE = 10, KILL = 11, ATK = 13, DEC = 14, SUS = 15, REL = 16,
  END_A = 118, ONESHOT = 17, ROOT = 18, GAINA = 19, START_A = 26, REV_A = 28, FLT_TYPE = 43, FLT_CUT = 44, FLT_RES = 45, CHOKE = 117 }

local FLT_IDX = {
  ["lp,6"] = 0, ["lp,12"] = 1, ["lp,24"] = 2, ["hp,6"] = 3, ["hp,12"] = 4, ["hp,24"] = 5,
  ["bp,12"] = 6, ["bp,24"] = 7, ["notch,12"] = 8, ["notch,24"] = 9,
}

-- Hz -> FLT_CUT (0..100): 100*log(hz/20)/log(1000)
local function flt_cut_value(hz)
  return clamp(100.0 * log(max(hz, 0.000001) / 20.0) / log(1000.0), 0.0, 100.0)
end

local function is_full_sample(c)
  local amp = c.amp
  if c.oneshot then return true end
  return amp.r ~= nil and amp.r >= FULL_RELEASE_S and (amp.s == nil or amp.s >= 0.999)
end

local function trunc0(x) return x >= 0 and floor(x) or -floor(-x) end          -- Python int(): towards zero

-- returns { pads = { {pad (0..15), used, cell, sample_a, sample_b, fields = {[field index] = value}} x16 }, report = {...} }
function M.to_pads(kit)
  local rep = {}
  local cells = kit.cells
  if #cells > MAX_PADS then
    local rest = {}
    for i = MAX_PADS + 1, #cells do rest[#rest + 1] = string.format("%d %s", cells[i].lokey, cells[i].name) end
    rep[#rep + 1] = string.format("%d cells in the kit, only the first %d (by key) become pads; not imported: %s", #cells, MAX_PADS, table.concat(rest, ", "))
  end
  local pads, vel_seen, vel_keys = {}, {}, {}
  for i = 0, MAX_PADS - 1 do
    local pad = { pad = i, used = false, cell = "", sample_a = "", sample_b = "", fields = {} }
    pads[#pads + 1] = pad
    local c = cells[i + 1]
    if c then
      local tag = string.format("Pad %d (key %d %s)", i + 1, c.lokey, c.name)
      local f = pad.fields
      pad.used, pad.cell, pad.sample_a = true, c.name, c.sample
      if c.sample == "" then rep[#rep + 1] = tag .. ": sample missing, pad stays silent" end
      f[PF_VOL] = 100
      f[PF_PAN] = rnd(100.0 * c.pan, 4)
      local cents = c.tune_cents
      local st = trunc0(cents / 100.0)               -- towards zero; the rest becomes fine tuning
      if abs(st) > 24 then
        rep[#rep + 1] = string.format("%s: transpose %+d st outside ±24, limited", tag, st)
        st = st > 0 and 24 or -24
      end
      f[PF_TRNA], f[PF_FINA] = st, rnd(cents - 100.0 * trunc0(cents / 100.0), 4)
      f[PF_MODE], f[PF_NOTE], f[PF_KILL] = 0, c.lokey, -1
      f[PF_ROOT] = c.lokey          -- kit mode: the pitch offset is already contained in tune_cents
      f[PF_GAINA] = rnd(clamp(100.0 * 10 ^ (c.vol_db / 20.0), 0, 200), 4)
      if c.vol_db > 6.02 then
        rep[#rep + 1] = string.format("%s: level %+.2f dB above the gain limit (+6 dB), limited", tag, c.vol_db)
      end
      -- envelope
      local amp = c.amp
      if is_full_sample(c) then
        -- "play the full sample": DEC 600 s at SUS 0 is practically flat (engine drop -0.09 dB / 6 s); a real fade-in value
        -- (Attack/FadeIn) is kept, REL is the fixed fade-out
        local a = (c.oneshot and amp.a and amp.a ~= 0) and amp.a or 0.0
        f[PF_ATK], f[PF_DEC], f[PF_SUS], f[PF_REL], f[PF_1SHOT] = max(0.0005, a), 600, 0, 0.05, 1
      else
        f[PF_ATK] = max(0.0005, amp.a or 0.0)
        f[PF_DEC] = max(0.001, amp.d or 0.0)
        f[PF_SUS] = amp.s == nil and 1.0 or amp.s
        f[PF_REL] = max(0.001, amp.r ~= nil and amp.r or 0.05)
        f[PF_1SHOT] = 0
      end
      -- START_A/END_A count in playing direction: in reverse, playback starts at the end of the region
      local sp, ep = c.start, c["end"]
      if c.reverse then sp, ep = 1.0 - c["end"], 1.0 - c.start end
      f[PF_START_A] = rnd(100.0 * sp, 4)
      f[PF_REV_A] = c.reverse and 1 or 0
      local flt = c.filter
      if flt.type then
        local idx = FLT_IDX[flt.type .. "," .. tostring(flt.slope)]
        if idx == nil then            -- there is no 6 dB band/notch: use the next type with 12 dB
          idx = FLT_IDX[flt.type .. ",12"]
          rep[#rep + 1] = string.format("%s: filter %s %s dB mapped as 12 dB", tag, flt.type, tostring(flt.slope))
        end
        f[FLT_TYPE], f[FLT_CUT], f[FLT_RES] = idx, rnd(flt_cut_value(flt.hz), 4), rnd(100.0 * flt.res, 4)
      end
      if c.choke ~= 0 then f[PF_CHOKE] = c.choke end
      if c.raw.muted then f[PF_MUTE] = 1 end
      -- what cannot be mapped
      local end_pct = max(1.0, rnd(100.0 * ep, 2))        -- plug-in: 0 = "whole", therefore at least 1
      if end_pct < 100.0 then                                    -- full length is the default and is not listed
        f[PF_END_A] = end_pct
        rep[#rep + 1] = string.format("%s: end at %.1f %% of the sample length", tag, end_pct)
      end
      if c.loop then
        rep[#rep + 1] = string.format("%s: loop %.1f-%.1f %% not mapped", tag, 100.0 * c.loop.start, 100.0 * c.loop["end"])
      end
      if c.vel_amp ~= nil and abs(c.vel_amp - 1.0) > 0.001 then
        local k = math.tointeger(rnd(100.0 * c.vel_amp, 0))          -- Python round(): exact halves go to the even number
        if not vel_seen[k] then vel_seen[k] = {}; vel_keys[#vel_keys + 1] = k end
        table.insert(vel_seen[k], c.lokey)
      end
    end
  end
  table.sort(vel_keys)
  for _, pct in ipairs(vel_keys) do
    local ks = {}
    for _, k in ipairs(vel_seen[pct]) do ks[#ks + 1] = tostring(k) end
    rep[#rep + 1] = string.format("Velocity influence on volume %d %% (keys %s) not mapped", pct, table.concat(ks, ","))
  end
  return { pads = pads, report = rep }
end

-- ------------------------------------------------------------
-- Kit file v2 (spec 4, reference _shared/tt_kitbin.py): float32 word stream, little endian
--   KMAG, 32 x { L, L bytes }, [KPAR, reset, n, n x (pad, field, value)], serial number, target id
-- ------------------------------------------------------------
local KMAG, KPAR, NSLOT, PATHMAX, KPAR_MAX, SERIAL_MAX = 5260227, 5260228, 32, 1023, 2048, 16777215

-- slots: list (1..32) of paths (UTF-8; empty = slot empty), pad_params: nil (old format) or list { {pad, field, value}, ... } (already sorted)
function M.build_bin(slots, pad_params, serial, target, reset)
  local w, n = {}, 0
  local function put(v)
    n = n + 1
    w[n] = string.pack("<f", v)
  end
  put(KMAG)
  for i = 1, NSLOT do
    local p = slots[i] or ""
    if #p > PATHMAX then error("path longer than " .. PATHMAX .. " bytes") end
    put(#p)
    for c = 1, #p do put(sbyte(p, c)) end
  end
  if pad_params then
    if #pad_params > KPAR_MAX then error("more than " .. KPAR_MAX .. " parameter triples") end
    put(KPAR); put(reset == false and 0 or 1); put(#pad_params)
    for _, t in ipairs(pad_params) do put(t[1]); put(t[2]); put(t[3]) end
  end
  if serial < 0 or serial > SERIAL_MAX or serial ~= floor(serial) then error("serial out of range") end
  if target < 0 or target > SERIAL_MAX or target ~= floor(target) then error("target out of range") end
  put(serial); put(target)
  return table.concat(w, "", 1, n), n
end

-- to_pads result -> (slots, triples, notes about paths that are too long)
function M.pads_to_bin_input(res)
  local slots, triples, long = {}, {}, {}
  for i = 1, NSLOT do slots[i] = "" end
  for _, p in ipairs(res.pads) do
    if p.used then
      if p.sample_a ~= "" then
        if #p.sample_a > PATHMAX then long[#long + 1] = p.sample_a else slots[p.pad + 1] = p.sample_a end
      end
      local keys = {}
      for k in pairs(p.fields) do keys[#keys + 1] = k end
      table.sort(keys)
      for _, k in ipairs(keys) do triples[#triples + 1] = { p.pad, k, p.fields[k] } end
    end
  end
  return slots, triples, long
end

-- complete chain without the REAPER interface: file -> kit model -> pads -> bin bytes. Returns kit, res, bin, texts
function M.import_file(path, serial, target)
  local kit = M.parse_file(path)
  local res = M.to_pads(kit)
  local slots, triples, long = M.pads_to_bin_input(res)
  for _, p in ipairs(long) do res.report[#res.report + 1] = "Path longer than 1023 bytes, slot stays empty: " .. p end
  local bin = M.build_bin(slots, triples, serial or 1, target or 0, true)
  return kit, res, bin, slots
end

-- ------------------------------------------------------------
-- Test/library mode: kitimport_test.lua sets TT_KITIMPORT_LIB and only gets the function table
-- ------------------------------------------------------------
if rawget(_G, "TT_KITIMPORT_LIB") then return M end

-- ------------------------------------------------------------
-- REAPER action (location of the bin, target instance, serial number: like "TT-DRUMCLUTCH Load Kit.lua")
-- ------------------------------------------------------------
-- Location of the bin: where the FX finds it with file_open("tt-drumclutch-kit.bin") (folder of tt-drumclutch.jsfx, otherwise <resource path>/Data).
-- Searched: 1. folder of this script, 2. <resource path>/Effects up to four levels deep (folders starting with "_" - backups - are skipped), 3. Data.
local function kitDir()
  local res = reaper.GetResourcePath():gsub("\\", "/")
  local srcn = debug.getinfo(1, "S").source or ""
  local me = srcn:sub(1, 1) == "@" and srcn:sub(2):gsub("\\", "/"):match("^(.*)/") or nil
  if me and reaper.file_exists(me .. "/tt-drumclutch.jsfx") then return me end
  local function find(dir, depth)
    if reaper.file_exists(dir .. "/tt-drumclutch.jsfx") then return dir end
    if depth <= 0 then return nil end
    local i = 0
    while true do
      local sub = reaper.EnumerateSubdirectories(dir, i)
      if not sub then break end
      if sub:sub(1, 1) ~= "_" then
        local hit = find(dir .. "/" .. sub, depth - 1)
        if hit then return hit end
      end
      i = i + 1
    end
    return nil
  end
  return find(res .. "/Effects", 4) or (res .. "/Data")
end

-- serial number of this write (integer < 2^24, exact in float32); a new number makes reloading the same kit a change as well
local function serial() return math.floor(reaper.time_precise() * 1000) % 16777215 + 1 end

-- parameter index of "Kit Target" in an FX instance, nil = no TT-DRUMCLUTCH v1.4.0 or later
-- v2.6.4 (review DC-M07): recognise the instance by its file identifier (fx_ident) like Save Bank, not by the renamable
-- display name; the name only counts if REAPER returns no identifier. A renamed instance was invisible otherwise.
local function isDCIdent(okI, id, nm)
  if okI and id and id ~= "" then return id:lower():find("tt-drumclutch.jsfx", 1, true) ~= nil end
  return nm ~= nil and nm:upper():find("DRUMCLUTCH", 1, true) ~= nil
end

local function targetParam(tr, fx)
  local _, name = reaper.TrackFX_GetFXName(tr, fx, "")
  local okI, id = reaper.TrackFX_GetNamedConfigParm(tr, fx, "fx_ident")
  if not isDCIdent(okI, id, name) then return nil end
  for i = reaper.TrackFX_GetNumParams(tr, fx) - 1, 0, -1 do
    local _, pn = reaper.TrackFX_GetParamName(tr, fx, i, "")
    if pn and pn:find("Kit Target", 1, true) then return i end
  end
  return nil
end

-- 25.10.2026: the same proof through the TakeFX API (take FX instance)
local function targetParamTk(take, fx)
  local _, name = reaper.TakeFX_GetFXName(take, fx, "")
  local okI, id = reaper.TakeFX_GetNamedConfigParm(take, fx, "fx_ident")
  if not isDCIdent(okI, id, name) then return nil end
  for i = reaper.TakeFX_GetNumParams(take, fx) - 1, 0, -1 do
    local _, pn = reaper.TakeFX_GetParamName(take, fx, i, "")
    if pn and pn:find("Kit Target", 1, true) then return i end
  end
  return nil
end

-- read/write parameters: track FX or take FX route depending on the target entry
local function fxGet(t, pi) return t.take and reaper.TakeFX_GetParam(t.take, t.tfx, pi) or reaper.TrackFX_GetParam(t.tr, t.fx, pi) end
local function fxSet(t, pi, v) if t.take then reaper.TakeFX_SetParam(t.take, t.tfx, pi, v) else reaper.TrackFX_SetParam(t.tr, t.fx, pi, v) end end

local function drumclutchOn(tr, out)
  for fx = 0, reaper.TrackFX_GetCount(tr) - 1 do
    local pi = targetParam(tr, fx)
    if pi then out[#out + 1] = { tr = tr, fx = fx, pi = pi } end
  end
  for i = 0, reaper.CountTrackMediaItems(tr) - 1 do
    local item = reaper.GetTrackMediaItem(tr, i)
    for t = 0, reaper.CountTakes(item) - 1 do
      local take = reaper.GetTake(item, t)
      for fx = 0, reaper.TakeFX_GetCount(take) - 1 do
        local pi = targetParamTk(take, fx)
        if pi then out[#out + 1] = { tr = tr, take = take, tfx = fx, pi = pi } end
      end
    end
  end
end

-- choose the target: 1. last focused FX window (track, master or take FX; bit 4 = window
-- open, not focused), 2. exactly one instance on the selected tracks, 3. exactly one instance in the project; otherwise nil (= send to all)
local function pickTarget()
  local rv, tnum, inum, fxn = reaper.GetFocusedFX2()
  -- 25.10.2026: handle take FX (bit 2) as well; before, a
  -- focused take window fell back to the track search and hit the wrong instance there.
  if rv and rv ~= 0 and (rv & 2) == 2 and tnum and inum and inum >= 0 then
    -- take FX: fxnumber = take index<<16 | FX index (as in Save Bank)
    local tr = reaper.GetTrack(0, tnum - 1)
    local item = tr and reaper.GetTrackMediaItem(tr, inum)
    local take = item and reaper.GetTake(item, (fxn or 0) >> 16)
    local tfx = (fxn or 0) & 0xFFFF
    local pi = take and targetParamTk(take, tfx)
    if pi then return { tr = tr, take = take, tfx = tfx, pi = pi }, "focused FX window (take)" end
  elseif rv and rv ~= 0 and (rv & 1) == 1 and (inum or -1) == -1 and tnum and fxn then
    -- track FX (bit 1, master = tnum 0) - also covers "open, not focused" (bit 4)
    local tr = tnum == 0 and reaper.GetMasterTrack(0) or reaper.GetTrack(0, tnum - 1)
    local pi = tr and targetParam(tr, fxn)
    if pi then return { tr = tr, fx = fxn, pi = pi }, "focused FX window" end
  end
  local sel = {}
  for i = 0, reaper.CountSelectedTracks(0) - 1 do drumclutchOn(reaper.GetSelectedTrack(0, i), sel) end
  if #sel == 1 then return sel[1], "selected track" end
  local all = {}
  drumclutchOn(reaper.GetMasterTrack(0), all)
  for i = 0, reaper.CountTracks(0) - 1 do drumclutchOn(reaper.GetTrack(0, i), all) end
  if #all == 1 then return all[1], "only instance in the project" end
  return nil, #all == 0 and "no TT-DRUMCLUTCH 2.2+ in the project" or "no unique instance"
end

local TITLE = "TT-DRUMCLUTCH Import Kit"
local MAX_REPORT_LINES = 45

local function main()
  local rv, file = reaper.GetUserFileNameForRead("", "TT-DRUMCLUTCH: Pick a kit file (.kt3 Battery, .sfz, .adg Ableton Drum Rack)", "")
  if not rv or file == "" then return end

  local ok, kit = pcall(M.parse_file, file)
  if not ok then
    reaper.MB("Could not read the kit file:\n" .. file .. "\n\n" .. tostring(kit), TITLE, 0)
    return
  end
  if #kit.cells == 0 then
    reaper.MB("No usable cells found in:\n" .. file .. "\n\n" .. table.concat(kit.report, "\n"), TITLE, 0)
    return
  end
  local res = M.to_pads(kit)
  local slots, triples, long = M.pads_to_bin_input(res)
  local report = {}
  for _, r in ipairs(kit.report) do report[#report + 1] = r end
  for _, r in ipairs(res.report) do report[#report + 1] = r end
  for _, p in ipairs(long) do report[#report + 1] = "Path longer than 1023 bytes, slot stays empty: " .. p end

  -- 09.12.2026 (release check): without a single sample file found (missing sample folder, embedded samples) the kit file would
  -- have carried 32 empty paths and reset = 1: all pads of the target instance (without target: of all instances) emptied without asking.
  -- Now ask before the instance id is set or anything is written.
  local anySample = false
  for i = 1, 32 do if slots[i] and slots[i] ~= "" then anySample = true end end
  if not anySample then
    local ans = reaper.MB("No sample file of this kit was found on disk (missing sample folder or samples embedded in the kit file).\n\n"
      .. "Importing anyway clears all 32 sample slots and resets all pads of the target instance.\n\nImport anyway?", TITLE, 4)
    if ans ~= 6 then return end
  end

  -- set the target, write the id to the instance and read it back (the bin carries the value the FX sees)
  local tgt, why = pickTarget()
  local token, tgtName = 0, nil
  if tgt then
    token = serial()
    fxSet(tgt, tgt.pi, token)          -- take FX instance: TakeFX SetParam (25.10.2026)
    local v = fxGet(tgt, tgt.pi)
    token = math.floor((v or 0) + 0.5)
    if token <= 0 then token = 0 end
    local _, tn = reaper.GetTrackName(tgt.tr)
    tgtName = tn .. (tgt.take and " (take FX)" or "")
  end

  local okb, bin = pcall(M.build_bin, slots, triples, serial(), token, true)
  if not okb then
    reaper.MB("Could not build the kit file:\n" .. tostring(bin), TITLE, 0)
    return
  end
  local DIR = kitDir()
  local f = io.open(DIR .. "/tt-drumclutch-kit.bin", "wb")
  if not f then
    reaper.MB("Could not write the kit binary file:\n" .. DIR, TITLE, 0)
    return
  end
  f:write(bin)
  f:close()

  -- kit.txt: readable reference (32 path lines as with Load Kit), followed by the import report
  local t = io.open(DIR .. "/tt-drumclutch-kit.txt", "w")
  if t then
    for i = 1, 32 do t:write(slots[i], "\r\n") end
    t:write("\r\n# Import report: ", kit.name, " (", kit.format, ")\r\n")
    for _, r in ipairs(report) do t:write("# ", r, "\r\n") end
    t:close()
  end

  local used = 0
  for _, p in ipairs(res.pads) do if p.used then used = used + 1 end end
  local dest
  if token > 0 then
    dest = string.format("Target: the TT-DRUMCLUTCH on track \"%s\" (%s). Only this instance adopts the kit; it is saved with the project.", tgtName or "?", why)
  else
    dest = string.format("Target: ALL open TT-DRUMCLUTCH instances (%s - focus one FX window or select one track to pick an instance). Each instance saves its kit with the project.", why)
  end
  local shown = {}
  for i = 1, math.min(#report, MAX_REPORT_LINES) do shown[#shown + 1] = "- " .. report[i] end
  if #report > MAX_REPORT_LINES then shown[#shown + 1] = string.format("... and %d more line(s), see tt-drumclutch-kit.txt", #report - MAX_REPORT_LINES) end
  reaper.MB(string.format(
    "Kit imported: %s (%s) - %d pad(s) with sample and parameters (P01-P%02d).\n\nSource:\n%s\n\nTT-DRUMCLUTCH adopts the kit automatically (~0.5 s) and replaces all pad settings and samples. %s\n\nImport report (%d line(s)):\n%s",
    kit.name, kit.format, used, math.max(used, 1), file, dest, #report, #shown > 0 and table.concat(shown, "\n") or "- nothing to report"), TITLE, 0)
end

main()
