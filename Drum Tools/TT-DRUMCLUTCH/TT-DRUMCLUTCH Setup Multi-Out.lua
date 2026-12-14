-- ============================================================
-- TT-DRUMCLUTCH Setup Multi-Out
-- TimTechlor / TT-DRUMCLUTCH Sampler
--
-- Creates the REAPER routing for the pads that have their own output (OUT 3/4 ... 33/34 in the plug-in):
--   - the DRUMCLUTCH track gets 34 channels (main 1/2, pad pairs 3/4 .. 33/34) and sends only 1/2 to its parent,
--   - for every used pair a track is added next to it that receives that pair; its name is the pad name.
-- Choose the instance by selecting its track (not needed with only one instance in the project). Run the script again
-- after changing the routing: existing tracks are kept and renamed, no duplicates are created. Tracks of pairs that are
-- no longer used are left alone. One undo point.
-- Why the new tracks are not folder children of the DRUMCLUTCH track: a child would send its audio back into the track
-- it receives from, which is a feedback loop.
-- ============================================================

local TEST = rawget(_G, "TTDC_TEST")                 -- test hook: { answers = {...}, msgs = {}, done = false }
local TITLE = "TT-DRUMCLUTCH Setup Multi-Out"
local NN = 24576                                     -- query block in gmem (see phxNamesPoll in the JSFX)
local TAG = "P_EXT:TT_DC_MULTIOUT"                   -- "<fx guid>|<pair>" on a created track
local TAGNAME = "P_EXT:TT_DC_MULTIOUT_NAME"          -- the name the script has set last
local ID_PARAM = 64                                  -- slider 65 "Kit Target" = instance id
local NCH = 34

local PADNAMES = { "KICK", "SNARE", "CL HH", "OP HH", "CLAP", "RIM", "RIDE", "CRASH",
                   "TOM LO", "TOM MD", "TOM HI", "SHAKER", "COWBELL", "TAMB", "PERC", "SNAP" }

reaper.gmem_attach("ttphx")

local function finish()
  if TEST then TEST.done = true end
end

local function msg(text)
  if TEST then TEST.msgs[#TEST.msgs + 1] = text; return end
  reaper.MB(text, TITLE, 0)
end

local function isDC(tr, fx)
  local okI, id = reaper.TrackFX_GetNamedConfigParm(tr, fx, "fx_ident")
  if okI and id and id ~= "" then return id:lower():find("tt-drumclutch.jsfx", 1, true) ~= nil end
  local _, nm = reaper.TrackFX_GetFXName(tr, fx, "")
  return (nm or ""):upper():find("DRUMCLUTCH", 1, true) ~= nil
end

local function idParam(tr, fx)
  for i = reaper.TrackFX_GetNumParams(tr, fx) - 1, 0, -1 do
    local _, n = reaper.TrackFX_GetParamName(tr, fx, i, "")
    if n and n:find("Kit Target", 1, true) then return i end
  end
  return ID_PARAM
end

local function collect()
  local all = {}
  for i = 0, reaper.CountTracks(0) - 1 do
    local tr = reaper.GetTrack(0, i)
    for fx = 0, reaper.TrackFX_GetCount(tr) - 1 do
      if isDC(tr, fx) then all[#all + 1] = { tr = tr, fx = fx } end
    end
  end
  return all
end

-- Every queried instance needs its own id, otherwise two instances would answer the same query. The ids are only
-- borrowed: restoreIds() puts the old values back, so a run that is cancelled or fails leaves the project as it was.
local borrowed = {}
local function restoreIds()
  for _, b in ipairs(borrowed) do
    if reaper.ValidatePtr2(0, b.tr, "MediaTrack*") then reaper.TrackFX_SetParam(b.tr, b.fx, b.pid, b.value) end
  end
  borrowed = {}
end
reaper.atexit(restoreIds)

local function borrowIds(all, list)
  local count = {}
  local function read(it)
    it.pid = idParam(it.tr, it.fx)
    return math.floor(reaper.TrackFX_GetParam(it.tr, it.fx, it.pid) + 0.5)
  end
  for _, it in ipairs(all) do
    local id = read(it)
    count[id] = (count[id] or 0) + 1
  end
  for _, it in ipairs(list) do
    local id = read(it)
    if id < 1 or count[id] > 1 then
      borrowed[#borrowed + 1] = { tr = it.tr, fx = it.fx, pid = it.pid, value = id }
      repeat id = math.random(1, 16777214) until not count[id]
      count[id] = 1
      reaper.TrackFX_SetParam(it.tr, it.fx, it.pid, id)
    end
    it.id = id
  end
end

-- ---------- ask the instances for their pad maps (one after the other, asynchronously) ----------
local serial = math.floor(reaper.time_precise() * 1000) % 16000000 + 1

local function readReply()
  local pads = {}
  for p = 0, 15 do
    local o = NN + 16 + p * 112
    local function v(k) return math.floor(reaper.gmem_read(o + k) + 0.5) end
    local len, t = math.max(0, math.min(95, v(4))), {}
    for i = 1, len do t[i] = string.char(math.max(1, math.min(255, v(4 + i)))) end
    local name = (table.concat(t):gsub("%.[^%.]*$", ""))
    pads[p] = { out = math.max(0, math.min(16, v(3))), name = name ~= "" and name or PADNAMES[p + 1] }
  end
  return pads
end

local function query(list, onDone)
  local i, start, last = 1, reaper.time_precise(), 0
  local sent = {}
  local function step()
    local it = list[i]
    if not it then restoreIds(); return onDone() end
    local ack = math.floor(reaper.gmem_read(NN + 2) + 0.5)
    local now = reaper.time_precise()
    if sent[ack] then
      it.pads = readReply()
      i, start, last, sent = i + 1, now, 0, {}
    elseif now - start > 3 then
      restoreIds()
      msg("TT-DRUMCLUTCH does not answer. Check that the plug-in is not bypassed or offline, that the audio device is running and that the current plug-in version is loaded.")
      return finish()
    elseif now - last > 0.25 then
      serial = serial + 1
      reaper.gmem_write(NN + 1, it.id)
      reaper.gmem_write(NN, serial)
      sent[serial] = true
      last = now
    end
    reaper.defer(step)
  end
  step()
end

-- ---------- tracks ----------
local function getStr(tr, key)
  local _, s = reaper.GetSetMediaTrackInfo_String(tr, key, "", false)
  return s or ""
end
local function setStr(tr, key, s) reaper.GetSetMediaTrackInfo_String(tr, key, s, true) end

local function index(tr) return math.floor(reaper.GetMediaTrackInfo_Value(tr, "IP_TRACKNUMBER")) - 1 end
local function depth(tr) return math.floor(reaper.GetMediaTrackInfo_Value(tr, "I_FOLDERDEPTH")) end

local function findTagged(tag)
  for i = 0, reaper.CountTracks(0) - 1 do
    local tr = reaper.GetTrack(0, i)
    if getStr(tr, TAG) == tag then return tr end
  end
  return nil
end

-- receive of dst that takes channels src/src+1 (0-based src) from srcTr; destination tracks are compared by pointer
local function findSend(srcTr, chan, dst)
  for i = 0, reaper.GetTrackNumSends(srcTr, 0) - 1 do
    if math.floor(reaper.GetTrackSendInfo_Value(srcTr, 0, i, "I_SRCCHAN")) == chan then
      local d = reaper.GetTrackSendInfo_Value(srcTr, 0, i, "P_DESTTRACK")
      if not dst or d == dst then return i end
    end
  end
  return nil
end

local function addSend(srcTr, chan, dst)
  local s = reaper.CreateTrackSend(srcTr, dst)
  reaper.SetTrackSendInfo_Value(srcTr, 0, s, "I_SRCCHAN", chan)
  reaper.SetTrackSendInfo_Value(srcTr, 0, s, "I_DSTCHAN", 0)
  reaper.SetTrackSendInfo_Value(srcTr, 0, s, "I_SENDMODE", 0)       -- post-fader: the DRUMCLUTCH fader still moves the whole kit
  reaper.SetTrackSendInfo_Value(srcTr, 0, s, "D_VOL", 1)
  reaper.SetTrackSendInfo_Value(srcTr, 0, s, "D_PAN", 0)
  reaper.SetTrackSendInfo_Value(srcTr, 0, s, "I_MIDIFLAGS", 31)     -- audio only
end

-- index behind the DRUMCLUTCH track (behind its folder if it is a folder parent) and behind the tracks created before
local function insertIndex(it)
  local i = index(it.tr)
  local n = reaper.CountTracks(0)
  if depth(it.tr) == 1 then
    local lvl = 1
    while lvl > 0 and i + 1 < n do
      i = i + 1
      lvl = lvl + depth(reaper.GetTrack(0, i))
    end
  end
  local prefix = it.guid .. "|"
  while i + 1 < n and getStr(reaper.GetTrack(0, i + 1), TAG):sub(1, #prefix) == prefix do i = i + 1 end
  return i + 1
end

-- folder level in front of track idx (0-based)
local function levelBefore(idx)
  local lvl = 0
  for i = 0, idx - 1 do lvl = lvl + depth(reaper.GetTrack(0, i)) end
  return lvl
end

-- new track on the folder level of the DRUMCLUTCH track
local function insertTrack(it)
  local at = insertIndex(it)
  local want = levelBefore(index(it.tr))
  local prev = reaper.GetTrack(0, at - 1)
  local after = levelBefore(at)
  reaper.InsertTrackAtIndex(at, true)
  local tr = reaper.GetTrack(0, at)
  reaper.SetMediaTrackInfo_Value(tr, "D_VOL", 1)                    -- unity gain whatever the default track settings say: same mix as before
  reaper.SetMediaTrackInfo_Value(tr, "D_PAN", 0)
  if after < want then
    local k = want - after
    reaper.SetMediaTrackInfo_Value(prev, "I_FOLDERDEPTH", depth(prev) + k)
    reaper.SetMediaTrackInfo_Value(tr, "I_FOLDERDEPTH", -k)
  end
  return tr
end

local function mapPins(it, pair)
  for pin = pair * 2, pair * 2 + 1 do           -- 0-based pin = 0-based channel
    local lo, hi = reaper.TrackFX_GetPinMappings(it.tr, it.fx, 1, pin)
    if lo == 0 and hi == 0 then
      reaper.TrackFX_SetPinMappings(it.tr, it.fx, 1, pin, pin < 32 and (1 << pin) or 0, pin >= 32 and (1 << (pin - 32)) or 0)
    end
  end
end

local function setup(list)
  local created, updated, kept, skipped, limited = 0, 0, 0, 0, 0
  -- Instances on one track share the channels 3-34: only a track with exactly one instance that uses own outputs can be set up.
  local users, order, shared = {}, {}, 0
  for _, it in ipairs(list) do
    local uses = false
    for p = 0, 15 do if it.pads[p].out > 0 then uses = true end end
    if uses then
      if not users[it.tr] then users[it.tr] = {}; order[#order + 1] = it.tr end
      users[it.tr][#users[it.tr] + 1] = it
    end
  end
  list = {}
  for _, tr in ipairs(order) do
    if #users[tr] == 1 then list[#list + 1] = users[tr][1] else shared = shared + 1 end
  end
  local conflict = "A track holds several TT-DRUMCLUTCH instances with own outputs. They share the channels 3-34, so their pairs cannot be separated: move them to separate tracks."
  if #list == 0 then
    msg(shared > 0 and conflict or "No pad has its own output yet. Set OUT for the pads in TT-DRUMCLUTCH (or SYSTEM tab: ALL: OWN OUT) and run this script again.")
    return
  end

  reaper.Undo_BeginBlock()
  reaper.PreventUIRefresh(1)
  for _, it in ipairs(list) do
    local names = {}
    for p = 0, 15 do
      local d = it.pads[p]
      if d.out > 0 then
        names[d.out] = names[d.out] and (names[d.out] .. " + " .. d.name) or d.name
      end
    end
    if next(names) then
      if reaper.GetMediaTrackInfo_Value(it.tr, "I_NCHAN") < NCH then
        reaper.SetMediaTrackInfo_Value(it.tr, "I_NCHAN", NCH)
      end
      -- the pad pairs must not reach the parent or a multichannel master a second time
      local parent = reaper.GetMediaTrackInfo_Value(it.tr, "C_MAINSEND_NCH")   -- 0 = all channels
      if parent == 0 or parent > 2 then
        reaper.SetMediaTrackInfo_Value(it.tr, "C_MAINSEND_NCH", 2)
        if parent > 2 then limited = limited + 1 end
      end
      for pair = 1, 16 do
        local name = names[pair]
        if name then
          mapPins(it, pair)
          local tag, chan = it.guid .. "|" .. pair, pair * 2
          local tr = findTagged(tag)
          if tr then
            if getStr(tr, "P_NAME") == getStr(tr, TAGNAME) and getStr(tr, "P_NAME") ~= name then
              setStr(tr, "P_NAME", name); setStr(tr, TAGNAME, name); updated = updated + 1
            else
              kept = kept + 1
            end
            if not findSend(it.tr, chan, tr) then addSend(it.tr, chan, tr) end
          elseif findSend(it.tr, chan) then
            skipped = skipped + 1                 -- this pair is already routed by hand
          else
            tr = insertTrack(it)
            setStr(tr, "P_NAME", name); setStr(tr, TAG, tag); setStr(tr, TAGNAME, name)
            addSend(it.tr, chan, tr)
            created = created + 1
          end
        end
      end
    end
  end
  reaper.PreventUIRefresh(-1)
  reaper.TrackList_AdjustWindows(false)
  reaper.UpdateArrange()
  reaper.Undo_EndBlock("TT-DRUMCLUTCH: set up multi-out", -1)
  local text = string.format("Multi-out ready: %d track(s) added, %d renamed, %d unchanged.", created, updated, kept)
  if skipped > 0 then text = text .. string.format("\n%d pair(s) already have a send of their own and were left alone.", skipped) end
  if limited > 0 then text = text .. "\nThe parent/master send of the DRUMCLUTCH track carried more than two channels; it now carries 1/2 only." end
  if shared > 0 then text = text .. "\n" .. conflict end
  msg(text)
end

local function main()
  local all = collect()
  if #all == 0 then msg("No TT-DRUMCLUTCH on a track of this project."); return finish() end
  local list = {}
  for _, it in ipairs(all) do
    if reaper.IsTrackSelected(it.tr) then list[#list + 1] = it end
  end
  if #list == 0 then
    if #all > 1 then
      msg("There are several TT-DRUMCLUTCH instances. Select the track of the one to set up and run the script again.")
      return finish()
    end
    list = all
  end
  borrowIds(all, list)
  for _, it in ipairs(list) do it.guid = reaper.TrackFX_GetFXGUID(it.tr, it.fx) end
  query(list, function() setup(list); finish() end)
end

main()
