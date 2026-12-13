-- ============================================================
-- TT-DRUMCLUTCH Note Names
-- TimTechlor / TT-DRUMCLUTCH Sampler
--
-- Shows the sample names of the pads as note names in REAPER's piano roll. Why a script: a JSFX cannot set note names.
-- The script asks the plug-in for its pad map through gmem (namespace ttphx) and writes the names to the track of the
-- instance and to the tracks that send MIDI to it.
--
--   - Instances: those on the selected tracks; with no DRUMCLUTCH on a selected track, all instances of the project.
--   - Kit pads are named on their kit note on MIDI channel 1 (the only channel kit mode listens on); multitrack pads on
--     their root key, on their channel. Channel remapping of MIDI sends and the input transpose are taken into account.
--   - Only pads with a sample get a name. Run the script again after changing samples or notes.
--   - Names set by this script are remembered: running it again updates or removes them. Note names you (or another
--     script) set are never overwritten without asking.
-- ============================================================

local TEST = rawget(_G, "TTDC_TEST")                 -- test hook: { answers = {...}, msgs = {}, done = false }
local TITLE = "TT-DRUMCLUTCH Note Names"
local NN = 24576                                     -- query block in gmem (see phxNamesPoll in the JSFX)
local EXTKEY = "P_EXT:TT_DC_NOTENAMES"
local ID_PARAM = 64                                  -- slider 65 "Kit Target" = instance id

reaper.gmem_attach("ttphx")

local function finish()
  if TEST then TEST.done = true end
end

local function msg(text, mbtype)
  if TEST then
    TEST.msgs[#TEST.msgs + 1] = text
    if mbtype and mbtype > 0 then return table.remove(TEST.answers or {}, 1) or 2 end
    return 1
  end
  return reaper.MB(text, TITLE, mbtype or 0)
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
  local function add(tr)
    for fx = 0, reaper.TrackFX_GetCount(tr) - 1 do
      if isDC(tr, fx) then all[#all + 1] = { tr = tr, fx = fx } end
    end
  end
  add(reaper.GetMasterTrack(0))
  for i = 0, reaper.CountTracks(0) - 1 do add(reaper.GetTrack(0, i)) end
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
    pads[p] = { note = v(0), mode = v(1), root = v(2), out = v(3), name = (table.concat(t):gsub("%.[^%.]*$", "")) }
  end
  return pads, math.floor(reaper.gmem_read(NN + 3) + 0.5)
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
      it.pads, it.trans = readReply()
      i, start, last, sent = i + 1, now, 0, {}
    elseif now - start > 3 then
      restoreIds()
      msg("TT-DRUMCLUTCH does not answer. Check that the plug-in is not bypassed or offline, that the audio device is running and that the current plug-in version is loaded.")
      return finish()
    elseif now - last > 0.25 then
      -- sent again with a new serial until answered (a new instance id may need one audio block to arrive)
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

-- ---------- note names ----------
-- tracks that get the names of an instance: its own track (flags = nil) and every track sending MIDI to it
local function targetTracks(tr)
  local out = { { tr = tr } }
  for i = 0, reaper.GetTrackNumSends(tr, -1) - 1 do
    local midi = math.floor(reaper.GetTrackSendInfo_Value(tr, -1, i, "I_MIDIFLAGS"))
    local mute = reaper.GetTrackSendInfo_Value(tr, -1, i, "B_MUTE") > 0.5
    local src = reaper.GetTrackSendInfo_Value(tr, -1, i, "P_SRCTRACK")
    if src and midi % 32 ~= 31 and not mute and reaper.ValidatePtr2(0, src, "MediaTrack*") then out[#out + 1] = { tr = src, flags = midi } end
  end
  return out
end

-- channel (0-15, -1 = all) on the sending track whose notes arrive on channel chan of the instance, nil = none
local function sourceChannel(flags, chan)
  if not flags then return chan end
  local from, to = flags % 32, math.floor(flags / 32) % 32
  if to == 0 then
    if from == 0 or from == chan + 1 then return chan end
    return nil
  end
  if to ~= chan + 1 then return nil end
  return from - 1
end

-- every line of the track entry: pitch, channel, name, FX GUIDs of the instances the name belongs to
local function stored(tr)
  local list = {}
  local _, raw = reaper.GetSetMediaTrackInfo_String(tr, EXTKEY, "", false)
  for line in (raw or ""):gmatch("[^\n]+") do
    local pitch, chan, name, owners = line:match("^(%d+)\t(%-?%d+)\t([^\t]+)\t?(.*)$")
    if pitch then list[#list + 1] = { pitch = tonumber(pitch), chan = tonumber(chan), name = name, owners = owners } end
  end
  return list
end

-- an entry is handled if one of its instances is processed now or no longer exists
local function handled(e, sel, alive)
  if e.owners == "" then return true end
  for g in e.owners:gmatch("[^,]+") do
    if sel[g] or not alive[g] then return true end
  end
  return false
end

local function line(e) return string.format("%d\t%d\t%s\t%s", e.pitch, e.chan, e.name, e.owners) end

local function getName(tr, pitch, chan)
  local n = reaper.GetTrackMIDINoteNameEx(0, tr, pitch, chan)
  return (n and n ~= "") and n or nil
end

local function channelsOf(chan)
  if chan >= 0 then return { chan } end
  local t = { -1 }
  for c = 0, 15 do t[#t + 1] = c end
  return t
end

-- remove exactly the names this script has set for these instances (a name changed by hand since then stays);
-- returns the lines of the entries that belong to other instances
local function removeOurs(tr, sel, alive)
  local rest = {}
  for _, e in ipairs(stored(tr)) do
    if handled(e, sel, alive) then
      for _, c in ipairs(channelsOf(e.chan)) do
        if getName(tr, e.pitch, c) == e.name then reaper.SetTrackMIDINoteNameEx(0, tr, e.pitch, c, "") end
      end
    else
      rest[#rest + 1] = e
    end
  end
  local lines = {}
  for _, e in ipairs(rest) do lines[#lines + 1] = line(e) end
  reaper.GetSetMediaTrackInfo_String(tr, EXTKEY, table.concat(lines, "\n"), true)
  return rest
end

local function foreignName(tr, e)
  for _, c in ipairs(channelsOf(e.chan)) do
    local n = getName(tr, e.pitch, c)
    if n and n ~= e.name then return n end
  end
  return nil
end

local function apply(list, all)
  local sel, alive = {}, {}
  for _, it in ipairs(all) do alive[reaper.TrackFX_GetFXGUID(it.tr, it.fx)] = true end
  for _, it in ipairs(list) do
    it.guid = reaper.TrackFX_GetFXGUID(it.tr, it.fx)
    sel[it.guid] = true
  end

  -- wanted names per track
  local wanted, order = {}, {}
  local function use(tr)
    if not wanted[tr] then wanted[tr] = {}; order[#order + 1] = tr end
    return wanted[tr]
  end
  for _, it in ipairs(list) do
    for _, target in ipairs(targetTracks(it.tr)) do
      local w = use(target.tr)
      for p = 0, 15 do
        local d = it.pads[p]
        if d.name ~= "" then
          local pitch = (d.mode == 0 and d.note or d.root) - it.trans
          local chan = sourceChannel(target.flags, d.mode == 0 and 0 or d.mode - 1)
          if chan and pitch >= 0 and pitch <= 127 then
            local key = pitch * 32 + chan + 1
            local name = d.name:gsub("[\r\n\t]", " ")
            if not w[key] then
              w[key] = { pitch = pitch, chan = chan, name = name, owners = it.guid }
            else
              if not w[key].name:find(name, 1, true) then w[key].name = w[key].name .. " + " .. name end
              if not w[key].owners:find(it.guid, 1, true) then w[key].owners = w[key].owners .. "," .. it.guid end
            end
          end
        end
      end
    end
  end
  -- tracks named earlier that are no longer connected (send removed or muted) are cleaned up too
  local function former(tr)
    for _, e in ipairs(stored(tr)) do
      if handled(e, sel, alive) then use(tr); return end
    end
  end
  former(reaper.GetMasterTrack(0))
  for i = 0, reaper.CountTracks(0) - 1 do former(reaper.GetTrack(0, i)) end

  local mine = 0
  for _, tr in ipairs(order) do
    for _, e in ipairs(stored(tr)) do if handled(e, sel, alive) then mine = mine + 1 end end
  end
  if mine > 0 then
    local a = msg("These tracks already carry note names from this script.\n\nYes = update them\nNo = remove them\nCancel = change nothing", 3)
    if a == 2 then return end
    if a == 7 then
      reaper.Undo_BeginBlock()
      for _, tr in ipairs(order) do removeOurs(tr, sel, alive) end
      reaper.Undo_EndBlock("TT-DRUMCLUTCH: remove note names", -1)
      msg("Note names removed.")
      return
    end
  end

  -- foreign names on the pitches we want to use (our own old names do not count)
  local foreign, example = 0, nil
  for _, tr in ipairs(order) do
    local ours = {}
    for _, e in ipairs(stored(tr)) do ours[e.pitch .. "\t" .. e.name] = true end
    for _, e in pairs(wanted[tr]) do
      local n = foreignName(tr, e)
      if n and not ours[e.pitch .. "\t" .. n] then
        e.foreign = true
        foreign, example = foreign + 1, example or n
      end
    end
  end
  local overwrite = false
  if foreign > 0 then
    local a = msg(string.format("%d note(s) already have a name that was not set by this script (e.g. \"%s\").\n\nYes = overwrite them\nNo = keep them and name the other notes\nCancel = change nothing", foreign, example), 3)
    if a == 2 then return end
    overwrite = a == 6
  end

  reaper.Undo_BeginBlock()
  local count, tracks = 0, 0
  for _, tr in ipairs(order) do
    local rest = removeOurs(tr, sel, alive)
    local keys = {}
    for k in pairs(wanted[tr]) do keys[#keys + 1] = k end
    table.sort(keys)
    local lines, taken, set = {}, {}, 0
    for _, k in ipairs(keys) do
      local e = wanted[tr][k]
      if overwrite or not e.foreign then
        reaper.SetTrackMIDINoteNameEx(0, tr, e.pitch, e.chan, e.name)
        lines[#lines + 1] = line(e)
        taken[k] = true
        set = set + 1
      end
    end
    for _, e in ipairs(rest) do
      if not taken[e.pitch * 32 + e.chan + 1] then lines[#lines + 1] = line(e) end
    end
    reaper.GetSetMediaTrackInfo_String(tr, EXTKEY, table.concat(lines, "\n"), true)
    count = count + set
    if set > 0 then tracks = tracks + 1 end
  end
  reaper.Undo_EndBlock("TT-DRUMCLUTCH: set note names", -1)
  msg(string.format("%d note name(s) set on %d track(s).", count, tracks))
end

local function main()
  local all = collect()
  if #all == 0 then msg("No TT-DRUMCLUTCH in this project."); return finish() end
  local list = {}
  for _, it in ipairs(all) do
    if reaper.IsTrackSelected(it.tr) then list[#list + 1] = it end
  end
  if #list == 0 then list = all end
  borrowIds(all, list)
  query(list, function() apply(list, all); finish() end)
end

main()
