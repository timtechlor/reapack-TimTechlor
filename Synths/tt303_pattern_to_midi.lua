-- @noindex
--[[----------------------------------------------------------------------------
  tt303_pattern_to_midi.lua
  Companion ReaScript for the JSFX "TT-303 Acid Machine".

  WHAT IT DOES
    Reads the pattern shown in SEQ mode (bank A/B/C/D, 16 steps) from the
    plugin and writes it as a MIDI item:
      - on the SELECTED track, starting at the EDIT CURSOR
      - 1 step = 1/16 note, follows the project tempo map
      - step note: note number of the pattern (plugin: C2 = MIDI 36)
      - accent step: velocity 127, otherwise 100
      - slide step: the note overlaps into the next step (legato)
      - other steps: gate length from the global SEQ GATE knob
      - rest step (gate off): no note
      - item length = SEQ pattern length (LEN), not always 16
      - the SEQ shuffle is copied into the item

  Select the destination track and set the edit cursor. With several TT-303 in
  the project, open and focus the one you want, or select its track. With one
  TT-303 in the project the destination may be a different track. The action
  reads the saved state of that instance, also with the transport stopped.
  Install it with ReaPack or with "Load ReaScript" in the Action List.

  The values in the settings block below can be changed.
------------------------------------------------------------------------------]]

-- ==== Settings =============================================================
local NOTE_OFFSET    = 0       -- Transpose of the exported notes (semitones). Pattern C2 = MIDI 36.
local ACCENT_VEL     = 127     -- velocity of accent steps
local NORMAL_VEL     = 100     -- velocity of normal steps (like SEQ OUT of the plugin)
local APPLY_SHUFFLE  = true    -- copy the SEQ SHUFFLE swing into the item (odd steps later)
local RESPECT_PATLEN = true    -- true: only the first LEN steps, item length = LEN; false: all 16
local SLIDE_TIE_QN   = 0.0625  -- extra overlap of slide notes in quarter notes (1/64 note),
                               -- so a mono synth glides into the next note
local MIN_NOTE_QN    = 0.01    -- minimum note length for a very small gate
-- ==========================================================================

local STEP_COUNT  = 16
local STEP_QN     = 0.25       -- one 1/16 in quarter notes
local BANK_NAMES  = { [0] = "A", [1] = "B", [2] = "C", [3] = "D" }

-- ---- Helpers -------------------------------------------------------------
local function fail(m)
  reaper.MB(m, "TT-303  Pattern -> MIDI", 0)
end

local function log(m)
  reaper.ShowConsoleMsg("[TT-303 export] " .. m .. "\n")
end

local function clamp(v, lo, hi)
  if v < lo then return lo elseif v > hi then return hi else return v end
end

-- Only track FX with the TT-303 identifier qualify, including renamed instances.
local target = reaper.GetSelectedTrack(0, 0)
if not target then fail("Select the destination track first."); return end
local function is303(track, fx)
  if not track or fx < 0 then return false end
  local ok, ident = reaper.TrackFX_GetNamedConfigParm(track, fx, "fx_ident")
  local leaf = ok and ident:lower():match("([^/\\\\]+)$") or ""
  return leaf == "tt-303 acid machine.jsfx" or leaf == "tt-303_acid_machine.jsfx"
end
local function chooseSource()
  local kind, idx, _, fx = reaper.GetFocusedFX()
  if kind == 1 then
    local tr = idx == 0 and reaper.GetMasterTrack(0) or reaper.GetTrack(0, idx-1)
    if is303(tr, fx) then return tr, fx end
  end
  local all, selected = {}, {}
  for i = -1, reaper.CountTracks(0)-1 do
    local tr = i == -1 and reaper.GetMasterTrack(0) or reaper.GetTrack(0, i)
    for n = 0, reaper.TrackFX_GetCount(tr)-1 do
      if is303(tr,n) then
        all[#all+1] = {tr,n}
        if tr == target then selected[#selected+1] = {tr,n} end
      end
    end
  end
  local found = #selected > 0 and selected or all
  if #found == 1 then return table.unpack(found[1]) end
end
local source, fx = chooseSource()
if not source then fail("Focus the FX window of the TT-303 you want and run the action again."); return end

-- REAPER saves JS_SER as little-endian float32 in base64. Only the fixed
-- prefix (format and four banks) is needed, even for a large user preset bank.
local function bankBytes(track, guid)
  local ok, chunk = reaper.GetTrackStateChunk(track, "", false)
  if not ok then return end
  local prefix, reading, chars = {}, false, 0
  for line in chunk:gmatch("[^\r\n]+") do
    local word = line:match("^%s*(.-)%s*$")
    if word:match("^BYPASS ") then prefix, reading, chars = {}, false, 0
    elseif word == "<JS_SER" then reading = true
    elseif word == ">" then reading = false
    elseif reading and chars < 1372 then
      prefix[#prefix+1] = word; chars = chars + #word
    elseif word == "FXID " .. guid then
      local alphabet = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"
      local out, acc, bits = {}, 0, 0
      for c in table.concat(prefix):gmatch("[A-Za-z0-9+/]") do
        acc = (acc << 6) | (alphabet:find(c,1,true)-1); bits = bits + 6
        if bits >= 8 then
          bits = bits - 8; out[#out+1] = string.char(acc >> bits)
          acc = acc & ((1 << bits)-1)
        end
      end
      return table.concat(out)
    end
  end
end
local raw = bankBytes(source, reaper.TrackFX_GetFXGUID(source,fx))
if not raw or #raw < 1028 or string.unpack("<f",raw) ~= 2 then
  fail("The chosen instance holds no readable TT-303 pattern data."); return
end
local bank = clamp(math.floor(reaper.TrackFX_GetParam(source,fx,24)+0.5),0,3)
local bankNm = BANK_NAMES[bank]
local patLen = clamp(math.floor(reaper.TrackFX_GetParam(source,fx,20)+0.5),1,16)
local gatePct = reaper.TrackFX_GetParam(source,fx,22)
local gateFrac = clamp(gatePct/100,0.05,1)
local shufPct = reaper.TrackFX_GetParam(source,fx,21)
local swFrac = clamp(shufPct/200,0,0.45)

local exportCount = RESPECT_PATLEN and patLen or STEP_COUNT

local steps = {}
local anyNote = false
for s = 0, STEP_COUNT - 1 do
  local note, gate, accent, slide = string.unpack("<ffff",raw,5 + bank*256 + s*16)
  steps[s] = {note=note, gate=gate>0.5, accent=accent>0.5, slide=slide>0.5}
  if steps[s].gate and s < exportCount then anyNote = true end
end

if not anyNote then
  fail("Bank " .. bankNm .. " has no active steps - nothing to export.\n\n" ..
       "Choose another bank in the plugin or switch on some step gates.")
  return
end

-- ---- Destination / position ---------------------------------------
local track = target
local curPos = reaper.GetCursorPosition()
local curQN  = reaper.TimeMap2_timeToQN(0, curPos)
local endQN  = curQN + exportCount * STEP_QN
local endPos = reaper.TimeMap2_QNToTime(0, endQN)

-- start of a step in quarter notes, with the shuffle swing on odd steps
local function stepStartQN(s)
  local sw = (APPLY_SHUFFLE and (s % 2 == 1)) and (swFrac * STEP_QN) or 0
  return curQN + s * STEP_QN + sw
end

-- ---- Build item -------------------------------------------------
reaper.Undo_BeginBlock()

local item = reaper.CreateNewMIDIItemInProj(track, curPos, endPos, false)
local take = item and reaper.GetActiveTake(item)
if not take then
  reaper.Undo_EndBlock("TT-303: pattern export (failed)", -1)
  fail("REAPER returned no MIDI take for the new item.")
  return
end

local inserted = 0
for s = 0, exportCount - 1 do
  local st = steps[s]
  if st.gate then
    local startQN = stepStartQN(s)
    local stopQN
    if st.slide then
      -- held until the next step fires in the plugin, so end just inside the next step
      local nextStart = (s + 1 < exportCount) and stepStartQN(s + 1) or endQN
      stopQN = math.min(nextStart + SLIDE_TIE_QN, endQN)
    else
      stopQN = startQN + gateFrac * STEP_QN
    end
    if stopQN <= startQN then stopQN = startQN + MIN_NOTE_QN end

    local ppqStart = reaper.MIDI_GetPPQPosFromProjQN(take, startQN)
    local ppqStop  = reaper.MIDI_GetPPQPosFromProjQN(take, stopQN)
    local pitch    = clamp(math.floor(st.note + NOTE_OFFSET + 0.5), 0, 127)
    local vel      = st.accent and ACCENT_VEL or NORMAL_VEL

    reaper.MIDI_InsertNote(take, false, false, ppqStart, ppqStop, 0, pitch, vel, true)
    inserted = inserted + 1
  end
end

reaper.MIDI_Sort(take)
reaper.GetSetMediaItemTakeInfo_String(take, "P_NAME", "TT-303 Bank " .. bankNm, true)

-- select only the new item
reaper.SelectAllMediaItems(0, false)
reaper.SetMediaItemSelected(item, true)
reaper.UpdateArrange()

reaper.Undo_EndBlock("TT-303: SEQ pattern (bank " .. bankNm .. ") as MIDI item", -1)

log(string.format(
  "Bank %s: %d note(s) written, %d step(s), gate %d%%, shuffle %d%%%s.",
  bankNm, inserted, exportCount, math.floor(gatePct + 0.5), math.floor(shufPct + 0.5),
  RESPECT_PATLEN and (" (limited to LEN=" .. patLen .. ")") or ""
))
