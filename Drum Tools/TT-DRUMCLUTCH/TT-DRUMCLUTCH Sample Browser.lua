-- ============================================================
-- TT-DRUMCLUTCH Sample Browser
-- TimTechlor / TT-DRUMCLUTCH Sampler
--
-- Browses the disk for samples (WAV, AIFF, FLAC, OGG, MP3), previews them and loads the chosen file into a pad
-- of TT-DRUMCLUTCH. Why a script: a JSFX cannot read folders. The script reads the disk and sends the path through
-- gmem (namespace ttphx) to the chosen instance; the instance loads the file as with drag & drop.
--
-- Operation
--   Left:   drives, folders (Home, Desktop ...) and favourites (FAV+ remembers the current folder).
--   Middle: folder and file list. Click a folder to open it, click a file to select it (AUTO-PLAY plays
--           it), double click or LOAD loads it into the target pad.
--   Top:    INSTANCE = which TT-DRUMCLUTCH (click = list), PAD = target pad (follows the pad selection in the plug-in whenever you click
--           another pad there), A/B = target sample, NEXT = move on to the next pad after loading.
--   Keys:   Up/Down, Page Up/Down, Home/End = selection, Enter = load/open folder, Space = play/stop,
--           Backspace = folder up, Left/Right = pad -/+, Tab = A/B.
-- The window stays open (dockable) until you close it.
-- While it is running, this script also serves the < > buttons (previous/next sample) on the front panel of TT-DRUMCLUTCH:
-- the front panel sends the current path, the script finds the neighbouring sample in the same folder and sends it back as a request.
-- If you do not want a window, run "TT-DRUMCLUTCH Service.lua" instead (same job without a window).
-- ============================================================

local TEST = rawget(_G, "TTPB_TEST")                 -- test hook (pf_browser_test.lua only)
local HEADLESS = rawget(_G, "TTPB_HEADLESS")         -- windowless mode (script "TT-DRUMCLUTCH Service"): only serve the < > sample navigation
local SCRIPT_TITLE = "TT-DRUMCLUTCH Sample Browser"
local EXT = "TT_DRUMCLUTCH_BROWSER"
local BR = 5340                                      -- request block in gmem (see phxBrowserPoll in the JSFX)
local ID_PARAM = 64                                  -- slider 65 "Kit Target" = instance id (fallback index; the name is searched first)
local SLIDER_PAD = 1                                 -- slider 2 "Selected Pad" (fallback index, value 1..16)
local MAXPATH = 1023                             -- v1.7.0 (up to 1.6.0: 127)
local BRP = 16384                                -- characters of the request path in gmem (see PHX_BRP in the JSFX)
local NBP = 20480                                -- characters of the navigation query in gmem (PHX_NBP)
local NB = 5500                                      -- query from the front panel: sample navigation (see phxNeighbor in the JSFX)
local HB = 5640                                      -- heartbeat of this script
local EXTS = { wav = true, aif = true, aiff = true, flac = true, ogg = true, mp3 = true }
local OS_WIN = reaper.GetOS():find("Win") ~= nil

reaper.gmem_attach("ttphx")

-- ---------- path helpers (internally with "/") ----------
local function norm(p)
  p = p:gsub("\\", "/")
  if #p > 1 and p:sub(-1) == "/" and not p:match("^%a:/$") then p = p:sub(1, -2) end
  return p
end
local function join(d, n) if d:sub(-1) == "/" then return d .. n end return d .. "/" .. n end
local function parentOf(d)
  if d == "/" or d:match("^%a:/?$") then return nil end
  local p = d:match("^(.*)/[^/]+$")
  if not p then return nil end
  if p == "" then return "/" end
  if p:match("^%a:$") then p = p .. "/" end
  return p
end
local function native(p) if OS_WIN then return (p:gsub("/", "\\")) end return p end
local function baseName(p) return p:match("([^/]+)/?$") or p end

-- natural sorting (numbers in names as numbers: kick2 < kick10), case-insensitive
local function natLess(a, b)
  a, b = a:lower(), b:lower()
  local ia, ib = 1, 1
  while ia <= #a and ib <= #b do
    local da, db = a:match("^%d+", ia), b:match("^%d+", ib)
    if da and db then
      local na, nb = tonumber(da), tonumber(db)
      if na ~= nb then return na < nb end
      if #da ~= #db then return #da < #db end
      ia = ia + #da; ib = ib + #db
    else
      local ca, cb = a:sub(ia, ia), b:sub(ib, ib)
      if ca ~= cb then return ca < cb end
      ia = ia + 1; ib = ib + 1
    end
  end
  return (#a - ia) < (#b - ib)
end

-- ---------- state ----------
local S = {
  cwd = "", folders = {}, files = {}, rows = {}, scroll = 0, sel = 0,
  favs = {}, places = {}, drives = {},
  pad = 0, slot = 0, nextOn = false, autoPlay = true, vol = 0.8,
  inst = {}, instKey = nil, lastPluginPad = -1, status = "", statusT = 0, info = "",
  pv = nil, pvEnd = 0, pending = nil, lastClickT = 0, lastClickRow = -1, lastDown = false,
  frame = 0, scanT = 0, padT = 0,
}

local function setStatus(t) S.status = t; S.statusT = reaper.time_precise() end

-- ---------- favourites / places ----------
local function loadFavs()
  S.favs = {}
  local raw = reaper.GetExtState(EXT, "favs")
  for line in (raw or ""):gmatch("[^\n]+") do S.favs[#S.favs + 1] = line end
end
local function saveFavs() reaper.SetExtState(EXT, "favs", table.concat(S.favs, "\n"), true) end

local function dirExists(d)
  return (reaper.EnumerateSubdirectories(d, 0) ~= nil) or (reaper.EnumerateFiles(d, 0) ~= nil)
end

local function buildPlaces()
  S.places = {}
  local home = os.getenv("USERPROFILE") or os.getenv("HOME")
  if home then
    home = norm(home)
    S.places[#S.places + 1] = { name = "HOME", path = home }
    for _, n in ipairs({ "Desktop", "Documents", "Music", "Downloads" }) do
      local p = join(home, n)
      if dirExists(p) then S.places[#S.places + 1] = { name = n:upper(), path = p } end
    end
  end
  local proj = reaper.GetProjectPath("")
  if proj and proj ~= "" then S.places[#S.places + 1] = { name = "PROJECT", path = norm(proj) } end
  S.places[#S.places + 1] = { name = "REAPER MEDIA", path = norm(reaper.GetResourcePath() .. "/Data") }
  S.drives = {}
  if OS_WIN then
    for c = string.byte("C"), string.byte("Z") do
      local d = string.char(c) .. ":/"
      if dirExists(d) then S.drives[#S.drives + 1] = { name = string.char(c) .. ":", path = d } end
    end
  else
    S.drives[#S.drives + 1] = { name = "/", path = "/" }
    if dirExists("/Volumes") then S.drives[#S.drives + 1] = { name = "VOLUMES", path = "/Volumes" } end
  end
end

-- ---------- read directory ----------
local function lowerSort(t) table.sort(t, natLess) end

local function readDir(dir)
  local folders, files = {}, {}
  reaper.EnumerateSubdirectories(dir, -1); reaper.EnumerateFiles(dir, -1)   -- discard the cache
  local i = 0
  while true do
    local d = reaper.EnumerateSubdirectories(dir, i)
    if not d then break end
    local c = d:sub(1, 1)
    if c ~= "." and c ~= "$" then folders[#folders + 1] = d end
    i = i + 1
  end
  i = 0
  while true do
    local f = reaper.EnumerateFiles(dir, i)
    if not f then break end
    local e = f:match("%.([^.]+)$")
    if e and EXTS[e:lower()] and f:sub(1, 1) ~= "." then files[#files + 1] = f end
    i = i + 1
  end
  lowerSort(folders); lowerSort(files)
  return folders, files
end

local function rebuildRows()
  S.rows = {}
  if parentOf(S.cwd) then S.rows[#S.rows + 1] = { kind = "up", name = ".." } end
  for _, d in ipairs(S.folders) do S.rows[#S.rows + 1] = { kind = "dir", name = d } end
  for _, f in ipairs(S.files) do S.rows[#S.rows + 1] = { kind = "file", name = f } end
end

local stopPreview

local function cd(dir)
  dir = norm(dir)
  S.cwd = dir
  S.folders, S.files = readDir(dir)
  rebuildRows()
  S.scroll = 0; S.sel = 0; S.info = ""
  stopPreview()
  reaper.SetExtState(EXT, "dir", dir, true)
end

-- ---------- preview ----------
-- 09.12.2026 (release check): Xen_StartSourcePreview/Xen_StopSourcePreview come from the js_ReaScriptAPI extension, not from
-- REAPER itself (only found in reaper_js_ReaScriptAPI64.dll). Without it the script aborted at the first preview (AUTO-PLAY) with
-- "attempt to call a nil value". Now: a message in the status line, loading keeps working.
-- History: "-- ---------- preview (Xen_* is part of REAPER itself, no extension needed) ----------"
function stopPreview()
  if S.pv and reaper.Xen_StopSourcePreview then reaper.Xen_StopSourcePreview(S.pv) end
  S.pv = nil
  S.pvEnd = 0
end

local function srcInfo(path)
  local src = reaper.PCM_Source_CreateFromFile(path)
  if not src then return nil end
  local len = reaper.GetMediaSourceLength(src)
  local sr = reaper.GetMediaSourceSampleRate(src)
  local ch = reaper.GetMediaSourceNumChannels(src)
  reaper.PCM_Source_Destroy(src)
  return len, sr, ch
end

local function startPreview(path)
  stopPreview()
  if not reaper.Xen_StartSourcePreview then setStatus("PREVIEW NEEDS js_ReaScriptAPI (ReaPack) - LOAD WORKS"); return end
  local src = reaper.PCM_Source_CreateFromFile(path)
  if not src then setStatus("CANNOT READ FILE"); return end
  local len = reaper.GetMediaSourceLength(src)
  S.pv = reaper.Xen_StartSourcePreview(src, S.vol, false)
  S.pvEnd = reaper.time_precise() + (len or 0)
end

local function selectedFile()
  local r = S.rows[S.sel]
  if r and r.kind == "file" then return r, join(S.cwd, r.name) end
  return nil
end

local function updateInfo()
  local r, path = selectedFile()
  if not r then S.info = ""; return end
  local len, sr, ch = srcInfo(path)
  if len then
    S.info = string.format("%s   |   %.2f s   |   %d Hz   |   %s", r.name, len, math.floor((sr or 0) + 0.5), (ch == 1 and "MONO") or (ch == 2 and "STEREO") or (tostring(ch) .. " CH"))
  else
    S.info = r.name .. "   |   UNREADABLE"
  end
end

-- ---------- TT-DRUMCLUTCH instances ----------
-- 25.10.2026: entries can be track FX (it.take = nil) or
-- take FX (it.take + it.fx = FX index in the take) - all parameter access goes through
-- these wrappers so that both routes work the same way.
local function fxName(it)
  if it.take then local _, n = reaper.TakeFX_GetFXName(it.take, it.fx, ""); return n end
  local _, n = reaper.TrackFX_GetFXName(it.tr, it.fx, "")
  return n
end
-- v2.6.4 (review DC-M07): recognise the instance by its file identifier (fx_ident) like Save Bank; the display name (renamable) only counts
-- if REAPER returns no identifier. History: (fxName(it) or ""):find("TT%-DRUMCLUTCH")
local function isDC(it)
  local okI, id
  if it.take then okI, id = reaper.TakeFX_GetNamedConfigParm(it.take, it.fx, "fx_ident")
  else okI, id = reaper.TrackFX_GetNamedConfigParm(it.tr, it.fx, "fx_ident") end
  if okI and id and id ~= "" then return id:lower():find("tt-drumclutch.jsfx", 1, true) ~= nil end
  return (fxName(it) or ""):find("TT%-DRUMCLUTCH") ~= nil
end
-- v2.6.4 (review DC-N01): is the target still valid? For take FX also check the take (item deleted/cut between two scans).
local function instValid(it)
  if not it or not reaper.ValidatePtr2(0, it.tr, "MediaTrack*") then return false end
  if it.take and not reaper.ValidatePtr2(0, it.take, "MediaItem_Take*") then return false end
  return true
end
local function fxGuid(it)
  if it.take then return reaper.TakeFX_GetFXGUID(it.take, it.fx) end
  return reaper.TrackFX_GetFXGUID(it.tr, it.fx)
end
local function fxNumParams(it)
  return it.take and reaper.TakeFX_GetNumParams(it.take, it.fx) or reaper.TrackFX_GetNumParams(it.tr, it.fx)
end
local function fxParamName(it, i)
  if it.take then local _, n = reaper.TakeFX_GetParamName(it.take, it.fx, i, ""); return n end
  local _, n = reaper.TrackFX_GetParamName(it.tr, it.fx, i, "")
  return n
end
local function fxGetP(it, i)
  return it.take and reaper.TakeFX_GetParam(it.take, it.fx, i) or reaper.TrackFX_GetParam(it.tr, it.fx, i)
end
local function fxSetP(it, i, v)
  if it.take then reaper.TakeFX_SetParam(it.take, it.fx, i, v) else reaper.TrackFX_SetParam(it.tr, it.fx, i, v) end
end

-- find the parameter index by name (like "TT-DRUMCLUTCH Load Kit"); fall back to the fixed index
local function paramIndex(it, name, fallback)
  for i = fxNumParams(it) - 1, 0, -1 do
    local pn = fxParamName(it, i)
    if pn and pn:find(name, 1, true) then return i end
  end
  return fallback
end

local function addInst(list, it)
  local guid = fxGuid(it)
  if not guid then return end
  it.guid = guid
  S.pidx = S.pidx or {}
  if not S.pidx[guid] then
    S.pidx[guid] = { id = paramIndex(it, "Kit Target", ID_PARAM), pad = paramIndex(it, "Selected Pad", SLIDER_PAD) }
  end
  it.pid = S.pidx[guid].id
  it.ppad = S.pidx[guid].pad
  list[#list + 1] = it
end

local function scanInstances()
  local list = {}
  local function addTrack(tr, num)
    local _, tn = reaper.GetTrackName(tr)
    local sel = reaper.IsTrackSelected(tr)
    for fx = 0, reaper.TrackFX_GetCount(tr) - 1 do
      local it = { tr = tr, fx = fx, track = tn or "", num = num, sel = sel }
      if isDC(it) then addInst(list, it) end
    end
    -- 25.10.2026: also count the take FX of this track's items (invisible before)
    for i = 0, reaper.CountTrackMediaItems(tr) - 1 do
      local item = reaper.GetTrackMediaItem(tr, i)
      for t = 0, reaper.CountTakes(item) - 1 do
        local take = reaper.GetTake(item, t)
        for fx = 0, reaper.TakeFX_GetCount(take) - 1 do
          local it = { tr = tr, take = take, fx = fx, track = tn or "", num = num, sel = sel }
          if isDC(it) then addInst(list, it) end
        end
      end
    end
  end
  -- the master track counts as well now (invisible before)
  addTrack(reaper.GetMasterTrack(0), 0)
  for i = 0, reaper.CountTracks(0) - 1 do addTrack(reaper.GetTrack(0, i), i + 1) end
  S.inst = list
  -- determine the target: remembered instance, else focused FX window, else the first on a selected track, else the first one
  local keep
  for _, it in ipairs(list) do if it.guid == S.instKey then keep = it end end
  if not keep then
    -- choice like "TT-DRUMCLUTCH Load Kit": focus (track, master or take FX) before selection before list
    local rv, tnum, inum, fxn = reaper.GetFocusedFX2()
    if rv and rv ~= 0 and (rv & 2) == 2 and tnum and inum and inum >= 0 then
      local tr = reaper.GetTrack(0, tnum - 1)
      local item = tr and reaper.GetTrackMediaItem(tr, inum)
      local take = item and reaper.GetTake(item, (fxn or 0) >> 16)
      if take then for _, it in ipairs(list) do if it.take == take and it.fx == ((fxn or 0) & 0xFFFF) then keep = it end end end
    elseif rv and rv ~= 0 and (rv & 1) == 1 and (inum or -1) == -1 and tnum and fxn then
      for _, it in ipairs(list) do if not it.take and it.num == tnum and it.fx == (fxn & 0xFFFF) then keep = it end end
    end
    if not keep then for _, it in ipairs(list) do if it.sel then keep = it; break end end end
    keep = keep or list[1]
    S.instKey = keep and keep.guid or nil
    S.lastPluginPad = -1
  end
end

local function currentInst()
  for _, it in ipairs(S.inst) do if it.guid == S.instKey then return it end end
  return nil
end

local function instLabel(it)
  if not it then return "NO TT-DRUMCLUTCH FOUND" end
  local nm = it.track ~= "" and it.track or "(unnamed)"
  if it.num == 0 then return string.format("MASTER: %s", nm) end
  return string.format("%d: %s%s", it.num, nm, it.take and " (take FX)" or "")
end

-- follow the pad selection of the plug-in as soon as it changes
local function syncPad()
  local it = currentInst()
  if not instValid(it) then return end
  local v = fxGetP(it, it.ppad)
  local p = math.max(0, math.min(15, math.floor((v or 1) + 0.5) - 1))
  if p ~= S.lastPluginPad then S.lastPluginPad = p; S.pad = p end
end

-- instance id (slider 65): assigns a free number if the instance has none yet
local function ensureId(it)
  local v = fxGetP(it, it.pid)
  v = math.floor((v or 0) + 0.5)
  if v < 1 then
    local used = {}
    for _, o in ipairs(S.inst) do
      local ov = fxGetP(o, o.pid)
      if ov and ov >= 1 then used[math.floor(ov + 0.5)] = true end
    end
    math.randomseed(math.floor(reaper.time_precise() * 1000) % 2147483647)
    repeat v = math.random(1, 16777215) until not used[v]
    fxSetP(it, it.pid, v)
    local chk = fxGetP(it, it.pid)
    if math.floor((chk or 0) + 0.5) ~= v then return nil end
  end
  return v
end

local sendOrder
local lastSerial = 0
local function nextSerial()
  local s = math.floor(reaper.time_precise() * 1000) % 16777215 + 1
  if s == lastSerial then s = s % 16777215 + 1 end
  lastSerial = s
  return s
end

-- send a request to an instance (fields first, serial number last); flags 1 = play the pad once afterwards
sendOrder = function(id, pad, slot, p, flags)
  reaper.gmem_write(BR + 1, id)
  reaper.gmem_write(BR + 2, pad)
  reaper.gmem_write(BR + 3, slot)
  reaper.gmem_write(BR + 4, #p)
  for i = 1, #p do reaper.gmem_write(BRP + i - 1, p:byte(i)) end   -- v1.7.0: history BR + 4 + i
  reaper.gmem_write(BR + 138, flags or 0)
  local ser = nextSerial()
  reaper.gmem_write(BR, ser)            -- last: counts as a new request
  return ser
end

local function loadSelected()
  local r, path = selectedFile()
  if not r then setStatus("SELECT A FILE FIRST"); return end
  local it = currentInst()
  if not instValid(it) then setStatus("NO TT-DRUMCLUTCH INSTANCE - ADD ONE TO A TRACK"); return end
  local id = ensureId(it)
  if not id then setStatus("CANNOT ASSIGN INSTANCE ID"); return end
  local p = native(path)
  if #p > MAXPATH then setStatus(string.format("PATH TOO LONG (%d > %d) - MOVE THE FILE CLOSER TO THE ROOT", #p, MAXPATH)); return end
  local ser = sendOrder(id, S.pad, S.slot, p, 0)
  S.pending = { ser = ser, t = reaper.time_precise(), pad = S.pad, slot = S.slot, name = r.name }
  if S.nextOn then S.pad = (S.pad + 1) % 16 end
end

local function checkAck()
  local p = S.pending
  if not p then return end
  if math.floor(reaper.gmem_read(BR + 140) + 0.5) == p.ser then
    if reaper.gmem_read(BR + 141) > 0.5 then
      setStatus(string.format("LOADED: %s -> PAD %02d %s", p.name, p.pad + 1, p.slot == 0 and "A" or "B"))
    else
      setStatus("PLUGIN REFUSED THE FILE (PATH TOO LONG?)")
    end
    S.pending = nil
  elseif reaper.time_precise() - p.t > 2 then
    setStatus("NO ANSWER - IS THE PROJECT PLAYING/FX ACTIVE? (THE FX MUST BE RUNNING)")
    S.pending = nil
  end
end

-- ---------- service: sample navigation (< > on the front panel) ----------
local lastReq = reaper.gmem_read(NB)      -- ignore queries from before the start
local hbCount = 0

local function listAudio(dir)
  local files = {}
  reaper.EnumerateFiles(dir, -1)
  local i = 0
  while true do
    local f = reaper.EnumerateFiles(dir, i)
    if not f then break end
    local e = f:match("%.([^.]+)$")
    if e and EXTS[e:lower()] and f:sub(1, 1) ~= "." then files[#files + 1] = f end
    i = i + 1
  end
  table.sort(files, natLess)
  return files
end

local function handleNeighbor()
  local id = math.floor(reaper.gmem_read(NB + 1) + 0.5)
  local pad = math.floor(reaper.gmem_read(NB + 2) + 0.5)
  local slot = math.floor(reaper.gmem_read(NB + 3) + 0.5)
  local dir = reaper.gmem_read(NB + 4) >= 0 and 1 or -1
  local L = math.floor(reaper.gmem_read(NB + 5) + 0.5)
  if L < 1 or L > MAXPATH then return end
  local t = {}
  for i = 1, L do t[i] = string.char(math.max(1, math.min(255, math.floor(reaper.gmem_read(NBP + i - 1) + 0.5)))) end
  local path = table.concat(t)
  local folder, name = path:match("^(.*)[/\\]([^/\\]+)$")
  if not folder then return end
  local sep = path:sub(#folder + 1, #folder + 1)
  -- v2.6.4 (review DC-M08): list a drive root ("C:" or "") with a separator, otherwise EnumerateFiles reads the current directory.
  local files = listAudio((folder == "" or folder:match("^%a:$")) and (folder .. sep) or folder)
  if #files == 0 then return end
  local idx
  local lname = name:lower()
  for i, f in ipairs(files) do if f:lower() == lname then idx = i; break end end
  local n = idx and ((idx - 1 + dir) % #files + 1) or (dir > 0 and 1 or #files)
  for _ = 1, #files do
    local cand = folder .. sep .. files[n]
    if #cand <= MAXPATH then
      sendOrder(id, pad, slot, cand, 1)
      return cand
    end
    n = (n - 1 + dir) % #files + 1
  end
end

local function serviceStep()
  hbCount = (hbCount + 1) % 1000000
  reaper.gmem_write(HB, hbCount)
  local ser = reaper.gmem_read(NB)
  if ser ~= lastReq then
    lastReq = ser
    -- if window and service run at the same time, only the first one handles the query (marker in NB + 141; v1.7.0: no longer NB + 140 = 5640, that is the heartbeat HB)
    if reaper.gmem_read(NB + 141) ~= ser then
      reaper.gmem_write(NB + 141, ser)
      local got = handleNeighbor()
      if got then setStatus("NEIGHBOUR: " .. baseName(norm(got))) end
    end
  end
end

-- ---------- drawing ----------
local COL = {
  bg = { 0.043, 0.051, 0.043 }, panel = { 0.075, 0.087, 0.075 }, border = { 0.20, 0.25, 0.20 },
  acid = { 0.224, 1.0, 0.078 }, ink = { 0.82, 0.87, 0.82 }, dim = { 0.50, 0.58, 0.50 },
  sel = { 0.10, 0.30, 0.08 }, hot = { 0.12, 0.15, 0.12 }, folder = { 0.80, 0.86, 0.45 },
}
local function setc(c, a) gfx.set(c[1], c[2], c[3], a or 1) end
local function rect(x, y, w, h, c, a, fill) setc(c, a); gfx.rect(x, y, w, h, fill == nil and 1 or fill) end

local function fit(str, maxw)
  local w = gfx.measurestr(str)
  if w <= maxw then return str end
  local s = str
  while #s > 1 and gfx.measurestr(s .. "...") > maxw do s = s:sub(1, -2) end
  return s .. "..."
end
local function text(x, y, str, c, maxw)
  setc(c)
  gfx.x = x; gfx.y = y
  gfx.drawstr(maxw and fit(str, maxw) or str)
end

local mx, my, click, down, rclick
local function inside(x, y, w, h) return mx >= x and mx < x + w and my >= y and my < y + h end

local function button(x, y, w, h, label, active)
  local hot = inside(x, y, w, h)
  rect(x, y, w, h, active and COL.sel or (hot and COL.hot or COL.panel))
  rect(x, y, w, h, active and COL.acid or COL.border, 1, 0)
  local tw, th = gfx.measurestr(label)
  text(x + (w - tw) / 2, y + (h - th) / 2, label, active and COL.acid or COL.ink)
  return hot and click
end

local FONT_H = 18
local function draw()
  local W, H = gfx.w, gfx.h
  rect(0, 0, W, H, COL.bg)
  gfx.setfont(1, "Segoe UI", 15)
  _, FONT_H = gfx.measurestr("Ag")
  local pad = 8

  -- header line
  gfx.setfont(2, "Segoe UI", 18, string.byte("b"))
  text(pad, 6, "TT-DRUMCLUTCH SAMPLE BROWSER", COL.acid)
  gfx.setfont(1)

  -- target line
  local ty = 34
  local it = currentInst()
  text(pad, ty + 4, "TARGET", COL.dim)
  local ix = pad + 58
  local iw = math.max(180, math.min(320, W - 560))
  if button(ix, ty, iw, 24, fit("INSTANCE  " .. instLabel(it), iw - 12), false) then
    local items, n = {}, #S.inst
    for i, o in ipairs(S.inst) do items[#items + 1] = (o.guid == S.instKey and "!" or "") .. instLabel(o) end
    if n == 0 then items[1] = "#NO TT-DRUMCLUTCH FOUND" end
    gfx.x = ix; gfx.y = ty + 24
    local c = gfx.showmenu(table.concat(items, "|"))
    if c > 0 and S.inst[c] then S.instKey = S.inst[c].guid; S.lastPluginPad = -1 end
  end
  local px = ix + iw + 10
  text(px, ty + 4, "PAD", COL.dim)
  if button(px + 34, ty, 24, 24, "<") then S.pad = (S.pad + 15) % 16 end
  text(px + 64, ty + 4, string.format("%02d", S.pad + 1), COL.acid)
  if button(px + 90, ty, 24, 24, ">") then S.pad = (S.pad + 1) % 16 end
  local sx = px + 126
  if button(sx, ty, 30, 24, "A", S.slot == 0) then S.slot = 0 end
  if button(sx + 34, ty, 30, 24, "B", S.slot == 1) then S.slot = 1 end
  if button(sx + 74, ty, 58, 24, "NEXT", S.nextOn) then S.nextOn = not S.nextOn end

  -- path line
  local py = 66
  local up = parentOf(S.cwd)
  if button(pad, py, 40, 24, "UP") and up then cd(up) end
  local isFav = false
  for _, f in ipairs(S.favs) do if f == S.cwd then isFav = true end end
  local favLabel = isFav and "FAV-" or "FAV+"
  if button(W - pad - 52, py, 52, 24, favLabel) then
    if isFav then
      for i = #S.favs, 1, -1 do if S.favs[i] == S.cwd then table.remove(S.favs, i) end end
    else
      S.favs[#S.favs + 1] = S.cwd
    end
    saveFavs()
  end
  rect(pad + 46, py, W - pad * 2 - 46 - 58, 24, COL.panel)
  text(pad + 52, py + 4, native(S.cwd), COL.ink, W - pad * 2 - 46 - 70)

  -- sidebar
  local sbW = 190
  local top = 98
  local bottom = H - 96
  rect(pad, top, sbW, bottom - top, COL.panel)
  rect(pad, top, sbW, bottom - top, COL.border, 1, 0)
  local yy = top + 4
  local function place(name, path, c)
    if yy + 20 > bottom then return end
    local hot = inside(pad, yy, sbW, 20)
    if hot then rect(pad + 1, yy, sbW - 2, 20, COL.hot) end
    text(pad + 8, yy + 1, name, c or COL.ink, sbW - 16)
    if hot and click then cd(path) end
    yy = yy + 20
  end
  text(pad + 8, yy, "DRIVES", COL.dim); yy = yy + 18
  for _, d in ipairs(S.drives) do place(d.name, d.path) end
  yy = yy + 6
  text(pad + 8, yy, "PLACES", COL.dim); yy = yy + 18
  for _, d in ipairs(S.places) do place(d.name, d.path) end
  yy = yy + 6
  text(pad + 8, yy, "FAVORITES", COL.dim); yy = yy + 18
  for _, f in ipairs(S.favs) do place(baseName(f), f, COL.folder) end

  -- list
  local lx = pad + sbW + 8
  local lw = W - lx - pad
  local rowH = 22
  rect(lx, top, lw, bottom - top, COL.panel)
  rect(lx, top, lw, bottom - top, COL.border, 1, 0)
  local vis = math.max(1, math.floor((bottom - top - 4) / rowH))
  local nrows = #S.rows
  if gfx.mouse_wheel ~= 0 and inside(lx, top, lw, bottom - top) then
    S.scroll = S.scroll - math.floor(gfx.mouse_wheel / 120) * 3
    gfx.mouse_wheel = 0
  end
  S.scroll = math.max(0, math.min(math.max(0, nrows - vis), S.scroll))
  if S.sel > 0 then
    if S.sel - 1 < S.scroll then S.scroll = S.sel - 1 end
    if S.sel > S.scroll + vis then S.scroll = S.sel - vis end
  end
  for k = 1, vis do
    local idx = S.scroll + k
    local r = S.rows[idx]
    if not r then break end
    local ry = top + 2 + (k - 1) * rowH
    local hot = inside(lx, ry, lw - 12, rowH)
    if idx == S.sel then rect(lx + 1, ry, lw - 2, rowH, COL.sel) elseif hot then rect(lx + 1, ry, lw - 2, rowH, COL.hot) end
    local c = r.kind == "file" and (idx == S.sel and COL.acid or COL.ink) or COL.folder
    local label = r.kind == "file" and r.name or (r.kind == "up" and ".." or "[ " .. r.name .. " ]")
    text(lx + 8, ry + 2, label, c, lw - 28)
    if hot and click then
      if r.kind == "file" then
        local now = reaper.time_precise()
        if idx == S.lastClickRow and now - S.lastClickT < 0.4 then loadSelected()
        else
          S.sel = idx; updateInfo()
          if S.autoPlay then startPreview(join(S.cwd, r.name)) end
        end
        S.lastClickT = now; S.lastClickRow = idx
      elseif r.kind == "up" then cd(parentOf(S.cwd) or S.cwd); break
      else cd(join(S.cwd, r.name)); break end
    end
  end
  if nrows > vis then   -- scroll bar
    local bh = math.max(20, (bottom - top - 4) * vis / nrows)
    local by = top + 2 + (bottom - top - 4 - bh) * (S.scroll / math.max(1, nrows - vis))
    rect(lx + lw - 9, by, 6, bh, COL.border)
  end
  if nrows == 0 then text(lx + 10, top + 8, "EMPTY FOLDER", COL.dim) end
  if #S.files == 0 and nrows > 0 then text(lx + 10, bottom - 22, "NO AUDIO FILES IN THIS FOLDER (WAV AIFF FLAC OGG MP3)", COL.dim, lw - 20) end

  -- footer line
  local fy = bottom + 8
  text(pad, fy, S.info ~= "" and S.info or "NO FILE SELECTED", S.info ~= "" and COL.ink or COL.dim, W - pad * 2)
  local by2 = fy + 26
  local playing = S.pv and reaper.time_precise() < S.pvEnd
  if button(pad, by2, 80, 26, playing and "STOP" or "PLAY", playing) then
    if playing then stopPreview() else local _, p = selectedFile(); if p then startPreview(p) end end
  end
  if button(pad + 88, by2, 80, 26, "LOAD") then loadSelected() end
  if button(pad + 176, by2, 120, 26, "AUTO-PLAY", S.autoPlay) then S.autoPlay = not S.autoPlay; reaper.SetExtState(EXT, "autoplay", S.autoPlay and "1" or "0", true) end
  local vx = pad + 308
  text(vx, by2 + 4, "VOL", COL.dim)
  local vw = 120
  rect(vx + 40, by2 + 9, vw, 8, COL.panel); rect(vx + 40, by2 + 9, vw, 8, COL.border, 1, 0)
  rect(vx + 40, by2 + 9, vw * S.vol, 8, COL.acid)
  if down and inside(vx + 34, by2, vw + 12, 26) then
    S.vol = math.max(0, math.min(1, (mx - (vx + 40)) / vw))
    S.volDirty = true
  elseif S.volDirty and not down then
    S.volDirty = false
    reaper.SetExtState(EXT, "vol", tostring(S.vol), true)
  end
  local st = (reaper.time_precise() - S.statusT < 8) and S.status or ""
  text(vx + vw + 60, by2 + 4, st, st:find("LOADED") and COL.acid or COL.folder, W - (vx + vw + 60) - pad)
  text(pad, H - 22, "Enter = load   Space = play   Backspace = up   Left/Right = pad   Tab = A/B   Wheel = scroll", COL.dim, W - pad * 2)
end

-- ---------- keys ----------
local function moveSel(delta, absolute)
  local n = #S.rows
  if n == 0 then return end
  local s = absolute and delta or (S.sel + delta)
  s = math.max(1, math.min(n, s))
  S.sel = s
  local r = S.rows[s]
  if r.kind == "file" then
    updateInfo()
    if S.autoPlay then startPreview(join(S.cwd, r.name)) end
  else S.info = "" end
end

local function keys()
  local ch = gfx.getchar()
  while ch and ch > 0 do
    if ch == 30064 then moveSel(-1)
    elseif ch == 1685026670 then moveSel(1)
    elseif ch == 1885828464 then moveSel(-10)
    elseif ch == 1885824110 then moveSel(10)
    elseif ch == 1752132965 then moveSel(1, true)
    elseif ch == 6647396 then moveSel(#S.rows, true)
    elseif ch == 13 then
      local r = S.rows[S.sel]
      if r then
        if r.kind == "file" then loadSelected()
        elseif r.kind == "up" then cd(parentOf(S.cwd) or S.cwd)
        else cd(join(S.cwd, r.name)) end
      end
    elseif ch == 32 then
      if S.pv and reaper.time_precise() < S.pvEnd then stopPreview() else local _, p = selectedFile(); if p then startPreview(p) end end
    elseif ch == 8 then local up = parentOf(S.cwd); if up then cd(up) end
    elseif ch == 1818584692 then S.pad = (S.pad + 15) % 16
    elseif ch == 1919379572 then S.pad = (S.pad + 1) % 16
    elseif ch == 9 then S.slot = 1 - S.slot
    elseif ch == 27 then stopPreview() end
    ch = gfx.getchar()
  end
  return ch
end

-- ---------- main loop ----------
local function saveWindow()
  local d, x, y, w, h = gfx.dock(-1, 0, 0, 0, 0)
  reaper.SetExtState(EXT, "win", string.format("%d,%d,%d,%d,%d", d, x, y, w, h), true)
end

local function loop()
  S.frame = S.frame + 1
  mx, my = gfx.mouse_x, gfx.mouse_y
  down = (gfx.mouse_cap & 1) == 1
  click = down and not S.lastDown
  S.lastDown = down
  local now = reaper.time_precise()
  if now - S.scanT > 1.0 then S.scanT = now; scanInstances() end
  if now - S.padT > 0.2 then S.padT = now; syncPad() end
  serviceStep()
  checkAck()
  local ch = keys()
  draw()
  gfx.update()
  if TEST and TEST.frame then TEST.frame(S, { cd = cd, moveSel = moveSel, loadSelected = loadSelected, draw = draw }) end
  if ch ~= -1 then reaper.defer(loop) else stopPreview(); saveWindow() end
end

-- windowless mode (script "TT-DRUMCLUTCH Service"): heartbeat and sample navigation only
if HEADLESS then
  local function hl() serviceStep(); reaper.defer(hl) end
  hl()
  return
end

-- start
loadFavs()
buildPlaces()
S.autoPlay = reaper.GetExtState(EXT, "autoplay") ~= "0"
local v0 = tonumber(reaper.GetExtState(EXT, "vol")); if v0 then S.vol = math.max(0, math.min(1, v0)) end
local d0, x0, y0, w0, h0 = 0, 100, 100, 900, 620
local ws = reaper.GetExtState(EXT, "win")
if ws ~= "" then
  local a, b, c, d, e = ws:match("(-?%d+),(-?%d+),(-?%d+),(%d+),(%d+)")
  if a then d0, x0, y0, w0, h0 = tonumber(a), tonumber(b), tonumber(c), tonumber(d), tonumber(e) end
end
if TEST and TEST.win then d0, x0, y0, w0, h0 = 0, TEST.win[1], TEST.win[2], TEST.win[3], TEST.win[4] end
gfx.init(SCRIPT_TITLE, w0, h0, d0, x0, y0)
gfx.setfont(1, "Segoe UI", 15)
scanInstances()
local startDir = (TEST and TEST.dir) or reaper.GetExtState(EXT, "dir")
if startDir == "" or not dirExists(startDir) then startDir = (S.places[1] and S.places[1].path) or "/" end
cd(startDir)
reaper.atexit(function() stopPreview() end)
loop()
