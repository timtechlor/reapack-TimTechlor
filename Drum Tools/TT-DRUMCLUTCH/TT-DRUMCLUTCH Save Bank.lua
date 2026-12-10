-- TT-DRUMCLUTCH Save Bank (v0.6.0, P25: no fixed user path, float32 header check)
-- Saves the complete parameter and FX state of TT-DRUMCLUTCH as
-- tt-drumclutch-bank1..8.bin (slot is asked for). Loading: B1-B8 in the
-- SYSTEM tab.
--
-- Mechanism: JSFX may only READ files, so this takes the detour over
-- the project serialize blob: the project is written as a copy to a
-- temp RPP, the base64 JS_SER is extracted, decoded and stored as a
-- binary file - exactly the format bankLoad in the FX expects
-- (magic, phxVer, 2112 words pad state, 96 words FX).

-- P25 (review A19): no fixed user path any more. The bank files have to be where the FX finds them with
-- file_open("tt-drumclutch-bankN.bin"): in the folder of tt-drumclutch.jsfx. Search as in "TT-DRUMCLUTCH Load Kit.lua": folder of this
-- script, else <resource path>/Effects up to four levels deep ("_" folders skipped), else <resource path>/Data.
-- History: local FXDIR = "<fixed path into the developer's Effects folder>"
local function fxDir()
  local res = reaper.GetResourcePath():gsub("\\", "/")
  local src = debug.getinfo(1, "S").source or ""
  local me = src:sub(1, 1) == "@" and src:sub(2):gsub("\\", "/"):match("^(.*)/") or nil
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
local FXDIR = fxDir()

local b64tab = {}
for i = 1, #("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/") do
  b64tab[("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"):sub(i, i)] = i - 1
end

local function b64decode(s)
  local out, buf, bits = {}, 0, 0
  for c in s:gmatch("[A-Za-z0-9+/]") do
    buf = buf * 64 + b64tab[c]
    bits = bits + 6
    if bits >= 8 then
      bits = bits - 8
      out[#out + 1] = string.char(math.floor(buf / 2 ^ bits) % 256)
      -- 15.10.2026: remove consumed bits; otherwise dividing the growing accumulator
      -- loses precision (even the version word was 1.5 instead of 6, followed by wrong bank data).
      buf = buf % 2 ^ bits
    end
  end
  return table.concat(out)
end

-- 24.10.2026 (review R001): with several DRUMCLUTCH instances choose the matching JS_SER block instead of always the first one.
-- Order in the RPP as in the saved state: MASTERFXLIST before the TRACK blocks, per track FXCHAIN before the ITEMs (take FX inside).
-- 15.11.2026 (review F2): recognise the instance by its file identifier (fx_ident), not by the renamable display name - a renamed
-- instance was otherwise missing from the list, and the index pointed to the blob of another one. The name only counts if REAPER returns no identifier.
local function isDC(okI, id, nm)
  if okI and id and id ~= "" then return id:lower():find("tt-drumclutch.jsfx", 1, true) ~= nil end
  return nm ~= nil and nm:upper():find("DRUMCLUTCH", 1, true) ~= nil
end

local function collectInstances()
  local list = {}
  local function addTrack(tr)
    for fx = 0, reaper.TrackFX_GetCount(tr) - 1 do
      local okI, id = reaper.TrackFX_GetNamedConfigParm(tr, fx, "fx_ident")
      local _, nm = reaper.TrackFX_GetFXName(tr, fx, "")
      if isDC(okI, id, nm) then list[#list + 1] = { tr = tr, fx = fx } end
    end
    for ii = 0, reaper.CountTrackMediaItems(tr) - 1 do
      local it = reaper.GetTrackMediaItem(tr, ii)
      for tk = 0, reaper.CountTakes(it) - 1 do
        local tkp = reaper.GetTake(it, tk)
        for fx = 0, reaper.TakeFX_GetCount(tkp) - 1 do
          local okI, id = reaper.TakeFX_GetNamedConfigParm(tkp, fx, "fx_ident")
          local _, nm = reaper.TakeFX_GetFXName(tkp, fx, "")
          if isDC(okI, id, nm) then list[#list + 1] = { tr = tr, take = tkp, fx = fx } end
        end
      end
    end
  end
  addTrack(reaper.GetMasterTrack(0))
  for i = 0, reaper.CountTracks(0) - 1 do addTrack(reaper.GetTrack(0, i)) end
  return list
end

-- which match is meant: 1. focused FX window (track or take FX), 2. exactly one instance on the selected tracks.
local function pickIndex(list)
  local rv, tnum, inum, fxn = reaper.GetFocusedFX2()
  if rv and rv > 0 then
    for i, e in ipairs(list) do
      if (rv & 1) == 1 and inum == -1 then
        local tr = tnum == 0 and reaper.GetMasterTrack(0) or reaper.GetTrack(0, tnum - 1)
        if not e.take and e.tr == tr and e.fx == fxn then return i end
      elseif (rv & 2) == 2 then
        local tr = tnum == 0 and reaper.GetMasterTrack(0) or reaper.GetTrack(0, tnum - 1)
        local it = tr and reaper.GetTrackMediaItem(tr, inum)
        local tk = it and reaper.GetTake(it, fxn >> 16)
        if e.take and e.take == tk and e.fx == (fxn & 0xFFFF) then return i end
      end
    end
  end
  local sel = {}
  for i, e in ipairs(list) do
    if reaper.IsTrackSelected(e.tr) then sel[#sel + 1] = i end
  end
  if #sel == 1 then return sel[1] end
  return nil
end

local function main()
  local ok, slot = reaper.GetUserInputs("TT-DRUMCLUTCH Save Bank", 1, "Slot (1-8):", "1")
  if not ok then return end
  slot = math.floor(tonumber(slot) or 0)
  if slot < 1 or slot > 8 then
    reaper.ShowConsoleMsg("TT-DRUMCLUTCH: invalid slot " .. tostring(slot) .. " (1-8)\n")
    return
  end

  -- Save the project as a copy (does not modify the project itself)
  local proj = reaper.EnumProjects(-1)
  local tmpRpp = FXDIR .. "/_banktmp.rpp"
  -- 2.0.2 / 15.10.2026: options=0 saves a project copy to tmpRpp without changing the project name.
  -- History: options=1 requests a track template of the selected tracks, not an RPP project copy.
  -- API: https://www.reaper.fm/sdk/reascript/reascripthelp.html#Main_SaveProjectEx
  reaper.Main_SaveProjectEx(proj, tmpRpp, 0)

  local fh = io.open(tmpRpp, "r")
  if not fh then
    reaper.ShowConsoleMsg("TT-DRUMCLUTCH: temp RPP not writable\n")
    return
  end
  -- review 14.10.2026 (F8): do not take the FIRST JS_SER (it can belong to another JSFX on the track) but the first one with
  -- the DRUMCLUTCH signature (magic as float32, tolerance as below). History: if b then blob = b break end
  local blob, first, blobs = "", "", {}
  local inSer, parts = false, {}
  for line in fh:lines() do
    -- 15.10.2026: REAPER stores <JS_SER as a multi-line Base64 block up to the closing >.
    -- History: only line:match("JS_SER%s+([A-Za-z0-9+/=]+)"); found no block in real RPP files.
    local b = line:match("JS_SER%s+([A-Za-z0-9+/=]+)")
    if line:match("^%s*<JS_SER%s*$") then
      inSer, parts = true, {}
    elseif inSer then
      if line:match("^%s*>%s*$") then
        b = table.concat(parts)
        inSer = false
      else
        local payload = line:match("^%s*([A-Za-z0-9+/=]+)%s*$")
        if payload then parts[#parts + 1] = payload end
      end
    end
    if b then
      if first == "" then first = b end
      local r = b64decode(b)
      if #r >= 8 and math.abs(string.unpack("<f", r, 1) - 1480923721) < 256 then blobs[#blobs + 1] = b end
    end
  end
  fh:close()
  os.remove(tmpRpp)

  -- R001: matches = DRUMCLUTCH instances in RPP order. With several, choose the intended one (focus/selection), otherwise abort.
  if #blobs == 1 then
    -- 1.0.0 (review A04): count the instances even if exactly one state was recognised. Two instances but only one state
    -- recognised: the assignment is uncertain (before, that one state was saved even if the other instance was meant).
    local inst = collectInstances()
    if #inst > 1 then
      reaper.ShowConsoleMsg(string.format("TT-DRUMCLUTCH: %d instances found but only 1 saved state - bank not saved (play/save the project once, then try again)\n", #inst))
      return
    end
    blob = blobs[1]
  elseif #blobs > 1 then
    local inst = collectInstances()
    if #inst ~= #blobs then   -- review F2: without equal counts the assignment by position is not safe
      reaper.ShowConsoleMsg(string.format("TT-DRUMCLUTCH: %d instances found but %d saved states - bank not saved (save the project once, then try again)\n", #inst, #blobs))
      return
    end
    local idx = pickIndex(inst)
    if not idx then
      reaper.ShowConsoleMsg(string.format("TT-DRUMCLUTCH: %d instances in the project - focus the FX window or select the track of the one to save, then save the bank again\n", #blobs))
      return
    end
    blob = blobs[idx] or ""
    if blob == "" then
      reaper.ShowConsoleMsg("TT-DRUMCLUTCH: the chosen instance was not found in the saved project - play/save once first\n")
      return
    end
  end
  if blob == "" then blob = first end   -- no match: take the first one as before (the check below then reports the error)

  if blob == "" then
    reaper.ShowConsoleMsg("TT-DRUMCLUTCH: no JS_SER in the project - play/save once first, then save the bank\n")
    return
  end

  local raw = b64decode(blob)
  if #raw < 8 then
    reaper.ShowConsoleMsg("TT-DRUMCLUTCH: serialized state is too short\n")
    return
  end
  -- P25: the FX writes its header with file_var = float32. 1480923721 is not exact in float32 (it reads back as
  -- 1480923776), so compare as float with the same tolerance as the FX. Historie: string.unpack("<I4") (the bit
  -- pattern of the float, never equal to the magic number - the script could never save).
  local magic = string.unpack("<f", raw, 1)
  local ver = string.unpack("<f", raw, 5)
  if math.abs(magic - 1480923721) >= 256 then
    reaper.ShowConsoleMsg("TT-DRUMCLUTCH: unexpected blob (magic " .. tostring(magic) .. ")\n")
    return
  end

  local out = assert(io.open(FXDIR .. "/tt-drumclutch-bank" .. slot .. ".bin", "wb"))
  out:write(raw)
  out:close()
  reaper.ShowConsoleMsg(string.format("TT-DRUMCLUTCH: bank %d saved (%d bytes, version %d)\n", slot, #raw, math.floor(ver + 0.5)))
end

main()
