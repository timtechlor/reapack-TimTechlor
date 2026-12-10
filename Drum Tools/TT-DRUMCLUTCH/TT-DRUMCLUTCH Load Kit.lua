-- ============================================================
-- TT-DRUMCLUTCH Load Kit
-- TimTechlor / TT-DRUMCLUTCH Sampler
--
-- Picks any audio file from the kit folder, reads the folder and
-- distributes the audio files sorted across the 16 sample-A slots of
-- TT-DRUMCLUTCH. Writes:
--   tt-drumclutch-kit.bin  machine format (float32 byte stream,
--                      checked by the FX every ~0.5 s)
--   tt-drumclutch-kit.txt  readable reference (32 lines of paths)
--
-- Usage: Actions -> Show action list -> "New action..." ->
-- load this script once -> run it.
--
-- Target (since TT-DRUMCLUTCH 1.4.0): the kit goes to ONE instance -
-- the TT-DRUMCLUTCH whose FX window was focused last, else the only
-- TT-DRUMCLUTCH on the selected track(s), else the only one in the
-- project. If none of these is unique, every open instance adopts
-- it (as before). Each instance saves its kit paths with the
-- project, so projects keep their own kits.
-- ============================================================

-- P26 (review A5): target instance. The loader sets the hidden parameter "Kit Target" (slider 65, v1.4.0 and later) on the target
-- to a new id and writes the same number as the last word of the bin (up to v1.6.0: word 4098); only the instance with a matching id
-- takes over the kit. Id 0 = all instances (older FX versions do not read the word and always take it over).
-- History: "The kit file is global: every TT-DRUMCLUTCH instance (and every project) on this computer uses the kit written last."

-- P25 (review A19): no fixed user path any more. The bin has to be where the FX finds it with
-- file_open("tt-drumclutch-kit.bin"): in the folder of tt-drumclutch.jsfx (REAPER looks there first, then in
-- <resource path>/Data). Searched: 1. the folder of this script (script and FX are together, e.g. in the
-- release package), 2. <resource path>/Effects up to four levels deep (folders starting with "_" - backups -
-- are skipped), 3. otherwise <resource path>/Data.
-- History: local DIR = "<fixed path into the developer's Effects folder>"
local function kitDir()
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
local DIR = kitDir()

-- P25: second-to-last word (up to v1.6.0 word 4097) = serial number of this write (integer < 2^24, exact in float32). The FX (v1.3.4 and later) applies the
-- bin only if it has changed since its last poll; the number makes reloading the same
-- kit a change as well. Older FX versions (up to 1.6.x) expect the old format with 128 words per slot and do not read the new bin.
local function serial() return math.floor(reaper.time_precise() * 1000) % 16777215 + 1 end

-- P26: parameter index of "Kit Target" in an FX instance, nil = no TT-DRUMCLUTCH v1.4.0 or later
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

-- all TT-DRUMCLUTCH instances (v1.4.0 and later) of a track - track FX and take FX of the items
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
-- open, not focused), 2. exactly one instance on the selected tracks,
-- 3. exactly one instance in the project; otherwise nil (= send to all)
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
  return nil, #all == 0 and "no TT-DRUMCLUTCH found in the project" or "no unique instance"
end

-- v1.7.0: any supported audio file picks the folder (the plug-in loads WAV, AIFF, FLAC, OGG and MP3). History: filter "wav" and the title "Pick any WAV".
-- v1.0.0 (07.12.2026): the dialog starts in the bundled TR-909 kit (kits/TR909 next to the plug-in), so that a fresh
-- installation finds a kit right away. History: GetUserFileNameForRead("", ...)
local startFile = ""
do
  local kd = DIR
  local f909 = kd and (kd .. "/kits/TR909/01_KICK_BT3A0D3.wav")
  if f909 and reaper.file_exists(f909) then startFile = f909 end
end
local rv, file = reaper.GetUserFileNameForRead(startFile, "TT-DRUMCLUTCH: Pick any audio file from the kit folder", "")
if not rv or file == "" then return end

-- v2.6.4 (review DC-M08): capture the separator as well. A file in the drive root (C:\kick.wav) gave "C:" - EnumerateFiles("C:")
-- then reads the current directory of drive C:, not C:\; on macOS/Linux (/kick.wav) it gave "" and aborted.
-- History: local dir = file:match("^(.*)[/\\]"); if not dir or dir == "" then ... end
local dir, sep = file:match("^(.*)([/\\])[^/\\]*$")
if not dir then
  reaper.MB("Could not determine the folder.", "TT-DRUMCLUTCH Load Kit", 0)
  return
end
local listDir = (dir == "" or dir:match("^%a:$")) and (dir .. sep) or dir

-- v1.7.0 (review): the folder is read with EnumerateFiles. History: 'local _, listing = reaper.ExecProcess("cmd /c dir /b ...")' - ExecProcess returns ONE string
-- (exit code, newline, output), so "listing" was always nil ("Folder could not be read"); dir /b would also have mangled umlauts (OEM code page).
local wavs = {}
local fi = 0
while true do
  local line = reaper.EnumerateFiles(listDir, fi)
  if not line then break end
  fi = fi + 1
  local ext = line:lower():match("%.(%w+)$")
  if ext == "wav" or ext == "aif" or ext == "aiff" or ext == "flac" or ext == "ogg" or ext == "mp3" then wavs[#wavs + 1] = line end   -- v1.7.0: all supported formats (was WAV only)
end
table.sort(wavs, function(a, b) return a:lower() < b:lower() end)

if #wavs == 0 then
  reaper.MB("No audio files in:\n" .. listDir, "TT-DRUMCLUTCH Load Kit", 0)
  return
end

-- Assemble 32 paths (1-16 = sample A of P01-P16, 17-32 = sample B of P01-P16; entries without a file stay empty)
-- v1.7.0: paths of up to 1023 bytes fit (the kit file is no longer padded to 128 words per slot); a longer path is left out and reported.
-- History: "the FX reads at most 120 characters per path (one slot = 128 words)" and "if #slots[i] > 120".
local MAXPATH = 1023
local slots, skipped = {}, {}
for i = 1, 32 do
  slots[i] = wavs[i] and (dir .. sep .. wavs[i]) or ""   -- v2.6.4: separator of the chosen file (before: fixed "\\", wrong on macOS/Linux)   -- v1.7.0 (review): files 17-32 go to sample B, as the manual says. History: (i <= 16 and wavs[i]) - B stayed empty
  if #slots[i] > MAXPATH then skipped[#skipped + 1] = wavs[i]; slots[i] = "" end
end

-- P26: set the target, write the id to the instance and read it back (the bin carries the value the FX sees)
local tgt, why = pickTarget()
local token, tgtName = 0, nil
if tgt then
  token = serial()
  fxSet(tgt, tgt.pi, token)            -- take FX instance: TakeFX SetParam (25.10.2026)
  local v = fxGet(tgt, tgt.pi)
  token = math.floor((v or 0) + 0.5)
  if token <= 0 then token = 0 end
  local _, tn = reaper.GetTrackName(tgt.tr)
  tgtName = tn .. (tgt.take and " (take FX)" or "")
end

-- v1.0.0 (07.12.2026, user listening test: "kick clearly louder, clap a bit louder, hi-hats clearly quieter"): optional
-- kit-settings.txt in the kit folder. Lines "pad gain_a choke" (pad 1-16, GAIN A 0-200 %, choke group 0-32; until 09.12.2026 0-8), "#" = comment.
-- The values go to the FX as the parameter block of kit file v2 (PHX_KPAR, reset 0: only the fields named)
-- (PF_GAINA = 19, PF_CHOKE = 117). The samples stay unchanged (TR-909 licence: do not alter the samples).
-- 09.12.2026 (release check): Load Kit now ALWAYS writes GAIN A and CHOKE for all 16 pads - from
-- kit-settings.txt, neutral for pads not listed and without a file (100 %, 0 = no choke group). Before, the level and choke
-- settings of the TR-909 kit (hats 25 %, choke 1) stayed in place when the next folder had no file. Other pad parameters
-- stay untouched (reset 0). Choke 0-32 as in the plug-in. History: "Without a file Load Kit writes no block (as before: paths only)",
-- only the pads listed, choke 0-8.
local KP_GAINA, KP_CHOKE = 19, 117
local padGain, padChoke = {}, {}
for p = 1, 16 do padGain[p] = 100; padChoke[p] = 0 end
local settingsPads = 0
do
  local kf = io.open(dir .. sep .. "kit-settings.txt", "r")
  if kf then
    for line in kf:lines() do
      local s = line:gsub("#.*$", "")
      local p, g, c = s:match("^%s*(%d+)%s+([%d%.]+)%s+(%d+)")
      p, g, c = tonumber(p), tonumber(g), tonumber(c)
      if p and g and c and p >= 1 and p <= 16 then
        padGain[p] = math.max(0, math.min(200, g))
        padChoke[p] = math.max(0, math.min(32, math.floor(c)))
        settingsPads = settingsPads + 1
      end
    end
    kf:close()
  end
end
local kitPars = {}
for p = 1, 16 do
  kitPars[#kitPars + 1] = { p - 1, KP_GAINA, padGain[p] }
  kitPars[#kitPars + 1] = { p - 1, KP_CHOKE, padChoke[p] }
end

-- kit.bin (v1.7.0 format): word 0 = marker 5260227, then per slot one float32 length + one float32 byte per character
-- (no padding), then two words: serial number and target id. History: 128 words per slot, serial/target at words 4097/4098.
-- v2 (FX 2.2.0+): between the 32 slots and the two last words an optional parameter block [5260228][reset][n] n x (pad, field, value).
local f = io.open(DIR .. "/tt-drumclutch-kit.bin", "wb")
if not f then
  reaper.MB("Could not write the kit binary file:\n" .. DIR, "TT-DRUMCLUTCH Load Kit", 0)
  return
end
f:write(string.pack("f", 5260227))
for i = 1, 32 do
  local p = slots[i]
  f:write(string.pack("f", #p))
  for c = 1, #p do f:write(string.pack("f", p:byte(c))) end
end
if #kitPars > 0 then
  f:write(string.pack("f", 5260228)); f:write(string.pack("f", 0)); f:write(string.pack("f", #kitPars))
  for _, t3 in ipairs(kitPars) do f:write(string.pack("fff", t3[1], t3[2], t3[3])) end
end
f:write(string.pack("f", serial()))   -- P25: serial number (second-to-last word)
f:write(string.pack("f", token))      -- P26: target id (last word), 0 = all instances
f:close()

-- kit.txt: readable reference
local t = io.open(DIR .. "/tt-drumclutch-kit.txt", "w")
if t then
  for i = 1, 32 do t:write(slots[i], "\r\n") end
  t:close()
end

local n = math.min(#wavs, 32)
local note = ""
if #skipped > 0 then
  note = "\n\nLeft out (path longer than 1023 bytes):\n" .. table.concat(skipped, "\n")
end
if settingsPads > 0 then
  note = note .. string.format("\n\nkit-settings.txt: GAIN A and choke group of %d pad(s) set from the kit folder; the other pads get GAIN A 100 %% and no choke group.", settingsPads)
else
  note = note .. "\n\nNo kit-settings.txt in the folder: GAIN A of all 16 pads set to 100 %, choke groups off."
end
-- P26: the message names the target. History: "The kit is global: all instances and projects on this computer use it."
local dest
if token > 0 then
  dest = string.format("Target: the TT-DRUMCLUTCH on track \"%s\" (%s). Only this instance adopts the kit; it is saved with the project.", tgtName or "?", why)
else
  dest = string.format("Target: ALL open TT-DRUMCLUTCH instances (%s - focus one FX window or select one track to pick an instance). Each instance saves its kit with the project.", why)
end
reaper.MB(string.format(
  "Kit written: %d file(s) - %d on sample A (P01-P%02d)%s.\n\nSource folder:\n%s\n\nTT-DRUMCLUTCH adopts the kit automatically (~0.5 s) and replaces all 32 samples of the pads (sample B too). %s%s",
  n, math.min(n, 16), math.min(n, 16), n > 16 and string.format(", %d on sample B (P01-P%02d)", n - 16, n - 16) or "", dir, dest, note), "TT-DRUMCLUTCH Load Kit", 0)
