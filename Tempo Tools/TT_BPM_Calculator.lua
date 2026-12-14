-- @description TT-BPM2MS2HZ (note values to milliseconds and Hertz)
-- @author Tim Techlor
-- @version 1.6.0
-- @license MIT
-- @provides
--   TT_Wordmark.png
--   bpm2ms2hz-manual.html
--   img/bpm2ms2hz/bpm2ms2hz-web-console.png
--   img/bpm2ms2hz/tt-bpm2ms2hz-front.png
--   img/bpm2ms2hz/tt-bpm2ms2hz-options.png
--   img/bpm2ms2hz/tt-bpm2ms2hz-wide-bars.png
-- @about
--   # TT-BPM2MS2HZ
--
--   Converts note values at the project tempo into milliseconds and Hertz,
--   in a tool window drawn in the TimTechlor UI kit look (ReaImGui).
--
--   - The tempo follows the project by default; the slider switches to a
--     manual tempo, FROM PROJECT switches back to sync.
--   - Click any value to copy it to the clipboard.
--   - Tabs: NOTE VALUES (1/1 to 1/32, dotted, triplets) and BARS (1 to 64
--     bars, selectable time signature).
--   - OPTIONS: tooltips on/off, AUTO FIT, UI size, font size, dotted and
--     triplet rows, wordmark watermark. All settings are saved.
--
--   Manual: bpm2ms2hz-manual.html next to the script.
--
--   Requires the ReaPack extension "ReaImGui: ReaScript binding for Dear
--   ImGui" (cfillion, repository "ReaTeam Extensions").
-- @changelog
--   v1.6.0
--   - New Tempo Terminal front: embedded pixel wordmark, high-contrast tempo display and grouped, right-aligned values.
--   - Wide view shows the beat and bar lengths against the selected meter; the narrow view stacks both panels.
--   - Click a value for a cell highlight and a three-second copy confirmation with units; clipboard text stays numeric.
--   - OPTIONS fits the visible window, font sizing uses measured text, and keyboard capture is released to REAPER.
--   v1.5.1
--   - FIX: toast and flash durations now measure real time (reaper.time_precise) instead of CPU time, so they last as intended under load.
--   v1.5.0
--   - New name: TT-BPM2MS2HZ (formerly "BPM2MS2HZ Calculator"); file name and saved settings stay the same.
--   - New look after the TT UI kit 7: panels, LED switches, tempo slider and value tables drawn like the TimTechlor plugins.
--   - Every control has a tooltip; OPTIONS > TOOLTIPS ON / OFF switches them off (saved).
--   - NEW: OPTIONS > AUTO FIT ON / OFF (default on): dragging the window edge rescales the UI to the new window size (25 to 400 %); the UI SIZE buttons 100 / 125 / 150 / 200 / 300 % resize the window. Saved.
--   - Wide windows show the tempo panel and the table side by side.
--   - Mouse wheel over the tempo slider: 1 BPM per step (Shift: 0.1 BPM).
--   - Version shown in the window header.
--[[====================================================================
  TT-BPM2MS2HZ for REAPER  ·  GUI  ·  v1.6.0
  =====================================================================
  Converts note values from the project tempo into milliseconds and Hertz.

    ms  =  60000 / BPM * beats      (1 beat = 1 quarter note)
    Hz  =  1000 / ms

  Structure (v1.6.0):
    - Data and calculation (unchanged since 1.0.0): DIVISIONS, VARIANTS,
      BAR_COUNTS, SIGNATURES, note_rows(), bar_rows().
    - Kit layer: the TimTechlor UI kit 7 look, rewritten for the ImGui shim
      (require 'imgui' '0.10'). Drawing happens on a design grid via the
      DrawList; the scale follows the window size (AUTO FIT).
    - Classic view (1.0.0 interface) as a fallback if the kit view throws
      an error (message in the REAPER console).
  Settings: ExtState namespace 'TT_BPM_Calculator' (since 1.0.0, do not
  change), since 1.5.0: tips, autofit, zoom, layout = '3'.
  Test hook: global table TT_BPM2MS2HZ_HOOK (tests/screenshots only):
    .defaults (do not load settings), .nosave (save nothing),
    .notitle (window without title bar), .diag (receives sc/mode/W/H per
    frame), .pending = { tab = 1|2, options = bool, winsize = {w, h},
    winpos = {x, y} }
    is applied in the next frame
    and cleared.

  Requires: ReaPack -> "Dear ImGui bindings" (cfillion)
  https://github.com/cfillion/reaimgui
  Optional: TT_Wordmark.png next to this script (watermark)
====================================================================]]

local VERSION = "1.6.0"

--------------------------------------------------------------------
-- Load ImGui (ReaPack package "Dear ImGui bindings")
--------------------------------------------------------------------
local ok, ImGui = pcall(function()
  package.path = reaper.ImGui_GetBuiltinPath() .. '/?.lua'
  return require('imgui') '0.10'
end)

if not ok then
  reaper.MB(
    'This script requires the "Dear ImGui bindings" by cfillion.\n\n' ..
    'Install them via ReaPack:\n' ..
    'Extensions -> ReaPack -> Browse Packages -> "Dear ImGui" -> Install.',
    'TT-BPM2MS2HZ', 0)
  return
end

local HOOK = TT_BPM2MS2HZ_HOOK   -- nil in normal use

--------------------------------------------------------------------
-- Constants & palette (Tim Techlor design guide)
--------------------------------------------------------------------
local WINDOW_TITLE = "TT-BPM2MS2HZ"
local WORDMARK_ASPECT = 1120 / 107   -- TT_Wordmark.png

local rgba = function(r, g, b, a)
  return ImGui.ColorConvertDouble4ToU32(r, g, b, a)
end

-- Core Black / Core White / Acid Green (#39FF14)
local ACID       = rgba(0.224, 1.000, 0.078, 1.0)
local ACID_SOFT  = rgba(0.180, 0.640, 0.110, 1.0)   -- dimmed acid green
local ACID_FAINT = rgba(0.224, 1.000, 0.078, 0.22)  -- decorative lines
local ACID_PAD   = rgba(0.224, 1.000, 0.078, 0.50)  -- solder pads
local WHITE      = rgba(0.930, 0.930, 0.930, 1.0)
local DIM        = rgba(0.470, 0.480, 0.490, 1.0)
local BLACK      = rgba(0.016, 0.016, 0.020, 1.0)
local PANEL      = rgba(0.055, 0.058, 0.063, 1.0)
local LINE       = rgba(0.145, 0.145, 0.150, 1.0)
local ACID_DARK  = rgba(0.090, 0.250, 0.050, 0.850)
local TITLE_BG   = rgba(0.024, 0.024, 0.027, 1.0)

local DIVISIONS  = { 1, 2, 4, 8, 16, 32 }
local BAR_COUNTS = { 1, 2, 4, 8, 16, 32, 64 }
local SIGNATURES = { { 4, 4 }, { 3, 4 }, { 5, 4 }, { 7, 4 },
                     { 6, 8 }, { 9, 8 }, { 12, 8 } }

local VARIANTS = {
  { suffix = '',  factor = 1,     color = ACID,  soft = ACID_SOFT, kind = 'full'    }, -- full note value
  { suffix = '.', factor = 1.5,   color = DIM,   soft = nil,       kind = 'dotted'  }, -- dotted
  { suffix = 'T', factor = 2 / 3, color = WHITE, soft = nil,       kind = 'triplet' }, -- triplet
}

local state = {
  bpm        = reaper.Master_GetTempo(),
  sync       = true,
  sig_ix     = 1,
  toast      = nil,
  toast_t    = 0,
  last_bpm   = nil,
  flash_t    = 0,
  font_scale = 1.0,
  dotted     = true,
  triplet    = true,
  watermark  = true,
  -- since 1.5.0
  tab        = 1,      -- 1 = NOTE VALUES, 2 = BARS (not saved, as in 1.0.0)
  options    = false,  -- OPTIONS box open
  tips       = true,
  autofit    = true,
  zoom       = 1.0,
}

--------------------------------------------------------------------
-- Persistent settings (survive REAPER restarts via ExtState)
--------------------------------------------------------------------
local SETTINGS = 'TT_BPM_Calculator'

local function save_settings()
  if HOOK and HOOK.nosave then return end   -- screenshot run: leave the user settings untouched
  reaper.SetExtState(SETTINGS, 'font_scale', string.format('%.2f', state.font_scale), true)
  reaper.SetExtState(SETTINGS, 'dotted',    state.dotted    and '1' or '0', true)
  reaper.SetExtState(SETTINGS, 'triplet',   state.triplet   and '1' or '0', true)
  reaper.SetExtState(SETTINGS, 'watermark', state.watermark and '1' or '0', true)
  reaper.SetExtState(SETTINGS, 'sig_ix',    tostring(state.sig_ix), true)
  -- since 1.5.0
  reaper.SetExtState(SETTINGS, 'tips',      state.tips      and '1' or '0', true)
  reaper.SetExtState(SETTINGS, 'autofit',   state.autofit   and '1' or '0', true)
  reaper.SetExtState(SETTINGS, 'zoom',      string.format('%.2f', state.zoom), true)
end

local function load_settings()
  local function get(key)
    return reaper.GetExtState(SETTINGS, key)
  end

  local scale = tonumber(get('font_scale'))
  if scale then
    state.font_scale = math.min(1.50, math.max(0.80, scale))
  end

  if get('dotted')    ~= '' then state.dotted    = get('dotted')    == '1' end
  if get('triplet')   ~= '' then state.triplet   = get('triplet')   == '1' end
  if get('watermark') ~= '' then state.watermark = get('watermark') == '1' end
  if get('tips')      ~= '' then state.tips      = get('tips')      == '1' end
  if get('autofit')   ~= '' then state.autofit   = get('autofit')   == '1' end

  local zoom = tonumber(get('zoom'))
  if zoom then
    state.zoom = math.min(4.0, math.max(0.25, zoom))
  end

  local sig = tonumber(get('sig_ix'))
  if sig and sig >= 1 and sig <= #SIGNATURES then
    state.sig_ix = math.floor(sig + 0.5)
  end
end

if not (HOOK and HOOK.defaults) then load_settings() end

-- Scaled font size helper (adjusted via OPTIONS)
local function fs(base)
  return math.floor(base * state.font_scale + 0.5)
end

-- Column width helper: base widths in px at 100% font scale
-- (labels: "1/16." = 56, "64 bars" = 74; values: "2812.5" = 64)
local function col_w(base)
  return math.floor(base * state.font_scale + 0.5)
end

--------------------------------------------------------------------
-- Calculation (unchanged since 1.0.0, only pulled out as a row list)
--------------------------------------------------------------------
-- Note values: up to three variants per division; text as on the clipboard (%.1f ms, %.3f Hz)
local function note_rows()
  local beat_ms = 60000 / state.bpm
  local rows = {}
  for _, division in ipairs(DIVISIONS) do
    local beats = 4 / division
    for _, variant in ipairs(VARIANTS) do
      local enabled = (variant.suffix == '') or
                      (variant.suffix == '.' and state.dotted) or
                      (variant.suffix == 'T' and state.triplet)
      if enabled then
        local ms = beat_ms * beats * variant.factor
        local hz = 1000 / ms
        rows[#rows + 1] = {
          label = string.format('1/%d%s', division, variant.suffix),
          variant = variant,
          a = string.format('%.1f', ms), b = string.format('%.3f', hz),
        }
      end
    end
  end
  return rows
end

-- Bars: bar length from the time signature (6/8 = six eighth notes), seconds and Hz with %.3f
local function bar_rows()
  local sig = SIGNATURES[state.sig_ix]
  local beat_sec = 60 / state.bpm
  local bar_beats = sig[1] * 4 / sig[2]
  local rows = {}
  for _, count in ipairs(BAR_COUNTS) do
    local sec = beat_sec * bar_beats * count
    local hz  = 1 / sec
    rows[#rows + 1] = {
      label = (count == 1) and '1 bar' or string.format('%d bars', count),
      a = string.format('%.3f', sec), b = string.format('%.3f', hz),
    }
  end
  return rows
end

--------------------------------------------------------------------
-- Fonts & context
--------------------------------------------------------------------
local font_ui     = ImGui.CreateFont('sans-serif')
local font_bold   = ImGui.CreateFont('sans-serif', ImGui.FontFlags_Bold)
local font_mono   = ImGui.CreateFont('monospace')
local font_mono_b = ImGui.CreateFont('monospace', ImGui.FontFlags_Bold)

-- The classic fallback view does not need an installed brand font either.
local font_brand = font_bold

-- Kit font: Inter Medium (Windows font folder, user fonts, macOS); otherwise the system font
local FONT_UI
do
  local cands = {
    (os.getenv("WINDIR") or "C:/Windows") .. "/Fonts/Inter-Medium.ttf",
    (os.getenv("LOCALAPPDATA") or "") .. "/Microsoft/Windows/Fonts/Inter-Medium.ttf",
    (os.getenv("HOME") or "") .. "/Library/Fonts/Inter-Medium.ttf",
    "/Library/Fonts/Inter-Medium.ttf",
  }
  for _, d in ipairs(cands) do
    local f = io.open(d, "rb")
    if f then
      f:close()
      local ok_f, fo = pcall(ImGui.CreateFontFromFile, d, 0)
      if ok_f and fo then FONT_UI = fo; break end
    end
  end
  FONT_UI = FONT_UI or font_ui
end

local ctx = ImGui.CreateContext(WINDOW_TITLE)
ImGui.Attach(ctx, font_ui)
ImGui.Attach(ctx, font_bold)
ImGui.Attach(ctx, font_mono)
ImGui.Attach(ctx, font_mono_b)
if FONT_UI ~= font_ui then ImGui.Attach(ctx, FONT_UI) end

-- Branding asset: rendered wordmark, searched next to this script first,
-- then in the REAPER Scripts folder
local function find_asset(name)
  local script_src = debug.getinfo(1, 'S').source
  local script_dir = script_src:match('@?(.*[/\\])') or ''
  local candidates = {
    script_dir .. name,
    reaper.GetResourcePath() .. '/Scripts/' .. name,
  }
  for _, path in ipairs(candidates) do
    local file = io.open(path, 'rb')
    if file then
      file:close()
      return path
    end
  end
  return nil
end

local function load_image(name)
  local path = find_asset(name)
  if not path then
    return nil
  end
  local ok_img, image = pcall(ImGui.CreateImage, path, ImGui.ImageFlags_NoErrors)
  if ok_img and image then
    ImGui.Attach(ctx, image)
    return image
  end
  return nil
end

local wordmark = load_image('TT_Wordmark.png')

-- Self-drawn TT-BPM2MS2HZ wordmark: 105 x 9 pixels, 1 column of spacing.
-- The installed font does not matter; the optional TT_Wordmark.png shows "TIM TECHLOR".
local TITLE_MASK = {
  T = {"11111111","11111111","00011000","00011000","00011000","00011000","00011000","00011000","00011000"},
  ["-"] = {"0000","0000","0000","1111","1111","0000","0000","0000","0000"},
  B = {"11111110","11111111","11000011","11000011","11111110","11000011","11000011","11111111","11111110"},
  P = {"11111110","11111111","11000011","11000011","11111111","11111110","11000000","11000000","11000000"},
  M = {"110000011","111000111","111101111","110111011","110010011","110000011","110000011","110000011","110000011"},
  ["2"] = {"11111110","11111111","00000011","00000011","01111111","11111110","11000000","11111111","11111111"},
  S = {"01111111","11111111","11000000","11111110","01111111","00000011","00000011","11111111","11111110"},
  H = {"11000011","11000011","11000011","11111111","11111111","11000011","11000011","11000011","11000011"},
  Z = {"11111111","11111111","00000111","00001110","00011100","00111000","01110000","11111111","11111111"},
}

-- Build once as a real RGBA texture; no system font needed even at 400 %.
local function make_title_image()
  local step, width, height = 8, 840, 72
  local pixels = reaper.new_array(width * height)
  pixels.clear()
  local offset = 0
  for i = 1, #WINDOW_TITLE do
    local mask = TITLE_MASK[WINDOW_TITLE:sub(i, i)]
    local rgb = i <= 3 and 0xF3F7F400 or 0x39FF1400
    for row, bits in ipairs(mask) do
      for col = 1, #bits do
        if bits:sub(col, col) == '1' then
          for j = 0, step - 1 do
            local y = (row - 1) * step + j
            local p = y * width + offset + (col - 1) * step
            local color = rgb | (y % 16 >= 12 and 0x8F or 0xFF)
            for k = 1, step do pixels[p + k] = color end
          end
        end
      end
    end
    offset = offset + (#mask[1] + 1) * step
  end
  local img = ImGui.CreateImageFromSize(width, height)
  ImGui.Image_SetPixels_Array(img, 0, 0, width, height, pixels)
  ImGui.Attach(ctx, img)
  return img
end
local title_ok, title_img = pcall(make_title_image)

--------------------------------------------------------------------
-- Copy helper (shared by both views)
--------------------------------------------------------------------
local function copy_value(value, id, unit)
  state.toast_id, state.toast_unit = id, unit
  ImGui.SetClipboardText(ctx, value)
  state.toast   = value
  state.toast_t = reaper.time_precise()
end

local function set_sync(sync)
  state.sync = sync
  if sync then state.bpm = reaper.Master_GetTempo() end
end

local function set_manual_bpm(bpm)
  state.bpm  = math.floor(math.min(300, math.max(40, bpm)) * 10 + 0.5) / 10
  state.sync = false
end

-- ==================================================================================================================
-- UIKit-7 look: the TimTechlor UI kit 7 drawing layer, ported to the 0.10 shim.
-- Primitives, hit test, tooltip delay and slider are kept. TT-BPM2MS2HZ 1.6.0 replaces the
-- text fitting and the visible widgets with the high-contrast Tempo Terminal variant.
-- ==================================================================================================================
local floor = math.floor
local UK = { sc = 1, ox = 0, oy = 0, dl = nil, ar = 0.2235, ag = 1.0, ab = 0.0784, mxd = 0, shift = false }
local HOVER = { id = nil, t = 0 }
local KIT_ERR = nil
local FONTS = { ui = FONT_UI, mono = font_mono, monob = font_mono_b }

local function f255(v) if v < 0 then v = 0 elseif v > 1 then v = 1 end return floor(v * 255 + 0.5) end
local function C(r, g, b, a) return (f255(r) << 24) | (f255(g) << 16) | (f255(b) << 8) | f255(a or 1) end
local function acid(a) return C(UK.ar, UK.ag, UK.ab, a) end

local function X(x) return UK.ox + x * UK.sc end
local function Y(y) return UK.oy + y * UK.sc end
local function Z(v) return v * UK.sc end
local function lw() local w = floor(UK.sc + 0.5); return w < 1 and 1 or w end

-- Measure the actual pixel width with exactly the font that is drawn. This keeps
-- right cell edges correct at intermediate zooms and with unusual system fonts.
-- No unbounded string cache for automated project tempos.
local function label(x1, x2, cy, s, color, size, font, align, maxh)
  local width = Z(x2 - x1)
  local px = math.max(1, floor(Z(size) + 0.5))
  local fh = maxh and Z(maxh) or math.huge
  while true do
    ImGui.PushFont(ctx, FONTS[font or 'monob'], px)
    UK.fonts = (UK.fonts or 0) + 1
    local w, h = ImGui.CalcTextSize(ctx, s)
    local ratio = math.min(width / math.max(w, 1), fh / math.max(h, 1))
    if ratio >= 0.999 or px == 1 then
      local x = X(x1) + (width - w) * (align or 0)
      ImGui.DrawList_AddText(UK.dl, floor(x + 0.5), floor(Y(cy) - h / 2 + 0.5), color, s)
      ImGui.PopFont(ctx); UK.fonts = UK.fonts - 1
      return
    end
    ImGui.PopFont(ctx); UK.fonts = UK.fonts - 1
    px = math.max(1, math.min(px - 1, floor(px * ratio)))
  end
end

-- ---- Primitive
local function rfill(x, y, w, h, colr, r)
  ImGui.DrawList_AddRectFilled(UK.dl, X(x), Y(y), X(x + w), Y(y + h), colr, Z(r or 0))
end
local function rline(x, y, w, h, colr, r)
  local o = lw() * 0.5
  ImGui.DrawList_AddRect(UK.dl, X(x) + o, Y(y) + o, X(x + w) - o, Y(y + h) - o, colr, Z(r or 0), 0, lw())
end
local function circ(cx, cy, r, colr) ImGui.DrawList_AddCircleFilled(UK.dl, X(cx), Y(cy), Z(r), colr, 0) end
local function line(x1, y1, x2, y2, colr, th) ImGui.DrawList_AddLine(UK.dl, X(x1), Y(y1), X(x2), Y(y2), colr, th or lw()) end
-- vertical gradient, also with rounded corners (bands with a clip rectangle)
local function grad(x, y, w, h, r1, g1, b1, r2, g2, b2, rad, a)
  if (rad or 0) == 0 then
    local c1, c2 = C(r1, g1, b1, a), C(r2, g2, b2, a)
    ImGui.DrawList_AddRectFilledMultiColor(UK.dl, X(x), Y(y), X(x + w), Y(y + h), c1, c1, c2, c2)
    return
  end
  local n = floor(h * UK.sc / 4)
  if n < 2 then n = 2 elseif n > 12 then n = 12 end
  for k = 0, n - 1 do
    local f = (k + 0.5) / n
    local colr = C(r1 + (r2 - r1) * f, g1 + (g2 - g1) * f, b1 + (b2 - b1) * f, a)
    ImGui.DrawList_PushClipRect(UK.dl, X(x) - 2, Y(y + h * k / n), X(x + w) + 2, Y(y + h * (k + 1) / n) + 0.5, true); UK.clips = (UK.clips or 0) + 1
    ImGui.DrawList_AddRectFilled(UK.dl, X(x), Y(y), X(x + w), Y(y + h), colr, Z(rad))
    ImGui.DrawList_PopClipRect(UK.dl); UK.clips = UK.clips - 1
  end
end

-- ---- Input
local function hit(id, x, y, w, h)
  ImGui.SetCursorScreenPos(ctx, X(x), Y(y))
  ImGui.InvisibleButton(ctx, id, math.max(1, Z(w)), math.max(1, Z(h)))
  return ImGui.IsItemHovered(ctx), ImGui.IsItemActive(ctx)
end
local function tipfor(id, s)
  if not state.tips or not s then return end
  if ImGui.IsItemHovered(ctx) and not ImGui.IsMouseDown(ctx, 0) then
    local now = reaper.time_precise()
    if HOVER.id ~= id then HOVER.id = id; HOVER.t = now end
    if now - HOVER.t > 0.35 then ImGui.SetTooltip(ctx, s) end
  elseif HOVER.id == id then
    HOVER.id = nil
  end
end

-- ---- Widgets of the TT front
local INK, SOFT, EDGE, LCD = 0xF3F7F4FF, 0xB8C6BEFF, 0x354039FF, 0x080C09FF
local function panel(x, y, w, h)
  rfill(x, y + 2, w, h, 0x00000099, 3)
  rfill(x, y, w, h, 0x151816FF, 3)
  rline(x, y, w, h, EDGE, 3)
  rfill(x + 3, y + 1, w - 6, 1, 0xFFFFFF0B)
  rfill(x + 3, y + h - 2, w - 6, 1, 0x00000044)
end

local function rule(x, y, w)
  rfill(x, y, w, 1, EDGE)
  rfill(x, y, 26, 1, ACID)
end

local function btn(id, x, y, w, h, text, on, primary, tiptxt, size)
  local hov, act = hit(id, x, y, w, h)
  local clicked = ImGui.IsItemActivated(ctx)
  local bg = on and ACID or (act and 0x263628FF or (hov and 0x29302AFF or 0x191E1BFF))
  rfill(x, y, w, h, bg, 2)
  if not on then
    rline(x, y, w, h, (hov or primary) and acid(0.75) or 0x49544CFF, 2)
    rfill(x + 2, y + 1, w - 4, 1, 0xFFFFFF0A)
  end
  local fg = on and LCD or (primary and ACID or INK)
  label(x + 4, x + w - 4, y + h / 2, text, fg, size or 15, 'monob', 0.5, h - 4)
  tipfor(id, tiptxt)
  return clicked
end

local function toggle(id, x, y, w, h, on, text, tiptxt)
  local hov = hit(id, x, y, w, h)
  local clicked = ImGui.IsItemActivated(ctx)
  if clicked then on = not on end
  rfill(x, y + 1, w, h, 0x00000080, 3)
  grad(x, y, w, h, 0.15, 0.175, 0.155, 0.077, 0.085, 0.08, 3)
  rline(x, y, w, h, hov and ACID or (on and acid(0.65) or 0x59645DFF), 3)
  local lx, ly = x + 14, y + h * 0.5
  circ(lx, ly, 5.8, on and acid(0.25) or 0x070A08FF)
  circ(lx, ly, 3.6, on and ACID or 0x68756DFF)
  if on then circ(lx - 0.9, ly - 1.1, 1.2, 0xFFFFFFDD) end
  label(x + 25, x + w - 6, ly, text, on and INK or SOFT, 14)
  tipfor(id, tiptxt)
  return clicked
end

-- Slider drawing of the template (hslider), here without its own input: the tempo input sets an absolute value from
-- the mouse position (see tempo_slider), so only the picture is used.
local function hslider_draw(x, y, w, h, t, hot)
  local ty = y + h * 0.5 - 2
  rfill(x - 1, ty - 1, w + 2, 6, C(0, 0, 0, 0.5), 3)
  rfill(x, ty, w, 4, C(0.035, 0.038, 0.035), 2)
  if t > 0.004 then rfill(x, ty, math.max(4, w * t), 4, acid(0.95), 2) end
  local hx = x + t * w
  rfill(hx - 4.5, y + 1.5, 10, h, C(0, 0, 0, 0.45), 3)
  if hot then grad(hx - 5, y, 10, h, 0.36, 0.38, 0.36, 0.20, 0.21, 0.20, 2)
  else grad(hx - 5, y, 10, h, 0.28, 0.30, 0.28, 0.15, 0.16, 0.15, 2) end
  rfill(hx - 4, y, 8, 1, C(1, 1, 1, 0.22))
  rfill(hx - 0.5, y + 2, 1, h - 4, acid(1))
end
-- ==================================================================================================================
-- End of the kit layer
-- ==================================================================================================================

--------------------------------------------------------------------
-- Tempo Terminal: fixed grid; only the whole front zooms, not each block on its own.
--------------------------------------------------------------------
local MARG, GAP, HEAD, FOOT = 12, 10, 50, 38
local COL1, COL_T, TABS_H = 400, 326, 34
local OPT_W, OPT_H = 376, 268
local ZOOMS = { 1.0, 1.25, 1.5, 2.0, 3.0 }
local WIN_RESIZE, WIN_DES       -- window target and last design size incl. window border
local WIN_SET, WIN_POS          -- only for the screenshot hook
local ZOOM_DIRTY = false

local function sizes(f)
  local z = {
    f = f, tbl = floor(18 * f + 0.5), info = 14 * f,
    bpm = floor(48 * f + 0.5), rows = #DIVISIONS * (1 + (state.dotted and 1 or 0) + (state.triplet and 1 or 0)),
  }
  -- Use the reserve inside the cells first; a larger font must not shrink AUTO FIT
  -- in the same ratio. Tabs always have the same height.
  local notes_h = 30 + 20 + 6 + z.rows * math.max(24, z.tbl + 3)
  local bars_h = 30 + 66 + 6 + #BAR_COUNTS * math.max(32, z.tbl + 8)
  z.th = math.max(notes_h, bars_h)
  z.compact = 174 + math.max(0, z.bpm - 54)
  return z
end

local function layout_for(wide, z, small)
  local tw = small and 362 or COL1
  local left = small and 240 or COL_T
  local body = TABS_H + 6 + z.th
  local tx = wide and MARG + left + GAP or MARG
  local ty = wide and HEAD or HEAD + z.compact + GAP
  return {
    W = tx + tw + MARG, H = ty + body + FOOT,
    wide = wide, tx = tx, ty = ty, tw = tw,
    pw = wide and left or tw, ph = wide and body or z.compact,
  }
end

local function choose_layout(cw, ch)
  local z = sizes(state.font_scale)
  local a, b = layout_for(false, z), layout_for(true, z)
  local function fit(l) return math.min(cw / l.W, ch / l.H) end
  local layout = fit(b) > fit(a) and b or a
  if state.autofit and fit(layout) < 0.25 then
    -- Keep the 25 % lower limit even in the smallest 160x160 content area:
    -- same rows and switches, more compact columns instead of a cut-off front.
    z = sizes(math.min(1, state.font_scale))
    layout = layout_for(true, z, true)
  end
  return layout, z, fit(layout)
end

local function ground(cw, ch)
  local top, bot = 0x101411FF, 0x090B0AFF
  ImGui.DrawList_AddRectFilledMultiColor(UK.dl, UK.gx, UK.gy, UK.gx + cw, UK.gy + ch, top, top, bot, bot)
end

local function screw(x, y)
  circ(x, y, 4.7, 0x030403FF)
  circ(x, y, 3.8, 0x383E3AFF)
  line(x - 2.7, y + 1.7, x + 2.7, y - 1.7, 0x0B100CFF, math.max(1, Z(1.4)))
  line(x - 2, y + 2.5, x + 2.8, y - 0.5, 0x75857888)
end

local function header(w)
  rfill(0, 0, w, HEAD - 6, 0x0B0D0CFF)
  screw(11, 12); screw(w - 11, 12)
  if title_ok and title_img then
    ImGui.DrawList_AddImage(UK.dl, title_img, X(26), Y(14), X(236), Y(32))
  else
    label(26, 236, 23, WINDOW_TITLE, ACID, 22)
  end
  label(246, w - 134, 24, "v" .. VERSION, SOFT, 14, 'mono')
  rule(MARG, HEAD - 7, w - 2 * MARG)
  return btn("b_options", w - 120, 8, 94, 29, "OPTIONS", state.options, true,
    "Adjust the window, font size, note variants, wordmark and tooltips.")
end

local function footer(w, y)
  local copied = state.toast and reaper.time_precise() - state.toast_t < 3
  local fg = copied and ACID or SOFT
  rfill(MARG, y + 6, w - 2 * MARG, 1, EDGE)
  screw(11, y + 26); screw(w - 11, y + 26)
  if copied then
    line(26, y + 22, 30, y + 26, ACID, Z(2))
    line(30, y + 26, 38, y + 17, ACID, Z(2))
  else
    rline(26, y + 15, 9, 11, SOFT, 1)
    rfill(29, y + 18, 9, 11, 0x0B0D0CFF, 1)
    rline(29, y + 18, 9, 11, SOFT, 1)
  end
  local message = copied and ("COPIED  " .. state.toast .. " " .. (state.toast_unit or "")) or "Click a value to copy"
  label(47, w - 169, y + 22, message, fg, 14, copied and 'monob' or 'mono')
  if wordmark and state.watermark then
    local h = 132 / WORDMARK_ASPECT
    ImGui.DrawList_AddImage(UK.dl, wordmark, X(w - 158), Y(y + 22 - h/2), X(w - 26), Y(y + 22 + h/2),
      0, 0, 1, 1, 0xFFFFFF76)
  end
end

-- ---- Project/manual tempo: absolute slider with 0.1 BPM, mouse wheel 1 or 0.1 BPM
local function tempo_slider(x, cy, w)
  local hov, act = hit("s_bpm", x - 6, cy - 14, w + 12, 28)
  if act then
    set_manual_bpm(40 + (UK.mxd - x) * 260 / w)
  elseif hov then
    local wheel = ImGui.GetMouseWheel(ctx)
    if wheel and wheel ~= 0 then set_manual_bpm(state.bpm + wheel * (UK.shift and 0.1 or 1)) end
  end
  tipfor("s_bpm", "Click or drag for manual tempo (40 to 300 BPM); scroll for 1 BPM steps or Shift-scroll for 0.1 BPM.")
  return hov or act
end

local function tempo_track(x, cy, w, hot)
  for i = 0, 26 do
    local h = i % 5 == 0 and 5 or 2
    rfill(x + w * i / 26, cy - 5 - h, 1, h, 0x708075FF)
  end
  hslider_draw(x, cy - 10, w, 20, math.max(0, math.min(1, (state.bpm - 40) / 260)), hot)
  label(x - 36, x - 10, cy, "40", SOFT, 14)
  label(x + w + 10, x + w + 37, cy, "300", SOFT, 14, 'monob', 1)
end

local function signature()
  local sig = SIGNATURES[state.sig_ix]
  return string.format("%d/%d", sig[1], sig[2]), sig
end

-- The two bar strips are not level meters: the top one is a quarter note, the bottom one the whole
-- bar, divided by the denominator. In 6/8 two of the six cells are a quarter note.
local function references(x, y, w, h, z, wide)
  local meter, sig = signature()
  local beat_name = sig[2] == 8 and "1/4 NOTE" or "1 BEAT"
  local beat = string.format("%.2f ms", 60000 / state.bpm)
  local bar = string.format("%.3f s", 60 / state.bpm * sig[1] * 4 / sig[2])
  if not wide then
    local mid = x + w * 0.47
    rfill(x + 12, y, w - 24, 1, EDGE)
    rfill(mid, y + 7, 1, h - 14, EDGE)
    label(x + 13, mid - 12, y + h/2, beat_name .. " " .. beat, INK, z.info, 'monob', 0.5)
    label(mid + 10, x + w - 12, y + h/2, "1 BAR (" .. meter .. ") " .. bar, SOFT, z.info, 'monob', 0.5)
    return
  end
  panel(x, y, w, h)
  local l, r = x + 16, x + w - 16
  label(l, r - 90, y + 21, "REFERENCE", INK, 15)
  label(r - 88, r, y + 21, meter, SOFT, 16, 'monob', 1)
  rule(l, y + 39, r - l)
  local rh = (h - 48) / 2
  for k = 1, 2 do
    local yy = y + 40 + (k - 1) * rh
    local count = k == 1 and sig[2] / 4 or sig[1]
    local sw = (r - l - (sig[1] - 1) * 3) / sig[1]
    label(l, l + 70, yy + rh * 0.38, k == 1 and beat_name or "1 BAR", SOFT, 15)
    label(l + 78, r, yy + rh * 0.38, k == 1 and beat or bar,
      k == 1 and INK or SOFT, 25 * z.f, 'monob', 1, rh * 0.54)
    for i = 1, sig[1] do
      local sx, sy = l + (i - 1) * (sw + 3), yy + rh * 0.68
      local active = i <= count
      rfill(sx, sy, sw, 8, 0x070B08FF)
      rfill(sx + 1, sy + 1, sw - 2, 6, active and (k == 1 and 0x39FF14D0 or 0x72A67AFF) or 0x334036FF)
    end
    if k == 1 then rfill(l, yy + rh, r - l, 1, EDGE) end
  end
end

local function p_tempo(l, z)
  local x, y, w, h = MARG, HEAD, l.pw, l.ph
  local top = l.wide and floor((h - GAP) * 0.51) or h
  panel(x, y, w, top)
  local narrow = w < 300
  local sx = x + w - (narrow and 134 or 162)
  label(x + 14, x + 80, y + 23, "TEMPO", INK, 15)
  local hints = l.wide and top >= 214
  local display_h = top - (l.wide and (hints and 139 or 101) or 112)
  local dx, dy, dw = x + 12, y + 44, w - 24
  local cy = dy + display_h * 0.5
  -- Evaluate input before drawing so tempo and tables switch in the same frame.
  local sy = l.wide and dy + display_h + 30 or y + top - 51
  local hot = tempo_slider(x + 48, sy, w - 96)
  if toggle("t_sync", sx, y + 9, x + w - sx - 12, 28, state.sync, "FROM PROJECT",
      "Follow the REAPER project tempo live or switch to manual tempo without changing the project.") then
    set_sync(not state.sync)
  end
  if not narrow then
    label(x + 81, sx - 8, y + 23, state.sync and "PROJECT" or "MANUAL", state.sync and ACID or SOFT, 13)
  end
  tempo_track(x + 48, sy, w - 96, hot)
  if hints then
    rule(dx, y + top - 43, dw)
    label(dx, dx + dw/2 - 3, y + top - 22, "WHEEL  1 BPM", SOFT, 13, 'monob', 0.5)
    label(dx + dw/2 + 3, dx + dw, y + top - 22, "SHIFT  0.1 BPM", SOFT, 13, 'monob', 0.5)
  end
  rfill(dx, dy, dw, display_h, LCD, 2)
  rline(dx, dy, dw, display_h, 0x314337FF, 2)
  rfill(dx + 2, dy + 1, dw - 4, 2, 0x00000094)
  local sz = math.min(display_h - 6, l.wide and 56 * z.f or z.bpm)
  local number = string.format("%.2f", state.bpm)
  local edge = dx + dw / 2 + math.min((dw - 110) / 2, #number * sz * 0.3 - 25)
  label(dx + 8, edge, cy, number, state.sync and ACID or INK, sz, 'monob', 1, display_h - 6)
  label(edge + 9, dx + dw - 7, cy + sz * 0.20, "BPM", SOFT, 18)
  hit("t_bpm", dx, dy, dw, display_h)
  tipfor("t_bpm", "Green follows the project tempo; white shows a manual tempo.")
  if l.wide then references(x, y + top + GAP, w, h - top - GAP, z, true)
  else references(x, y + h - 32, w, 32, z, false) end
end

local function p_tabs(x, y, w)
  local bw = (w - 6) / 2
  if btn("tab_notes", x, y, bw, TABS_H, "NOTE VALUES", state.tab == 1, false,
      "Show straight, dotted and triplet note values from 1/1 to 1/32 in milliseconds and hertz.", 16) then
    state.tab = 1
  end
  if btn("tab_bars", x + bw + 6, y, bw, TABS_H, "BARS", state.tab == 2, false,
      "Whole bars from 1 to 64 are shown in seconds and hertz for the selected time signature.", 16) then
    state.tab = 2
  end
end

local function value_cell(id, x1, x2, y, h, text, unit, sz)
  local hov = hit(id, x1, y, x2 - x1, h)
  if ImGui.IsItemActivated(ctx) then copy_value(text, id, unit) end
  local marked = state.toast_id == id and state.toast == text and reaper.time_precise() - state.toast_t < 3
  if hov or marked then
    rfill(x1, y, x2 - x1, h, acid(marked and 0.16 or 0.09))
    if marked then rfill(x1, y + 2, 2, h - 4, ACID) end
  end
  local fg = (hov or marked) and ACID or (unit == "s" and SOFT or INK)
  label(x1 + 6, x2 - 8, y + h/2, text, fg, sz, 'monob', 1, h - 2)
  tipfor(id, string.format("Click to copy %s %s to the clipboard.", text, unit))
end

local function p_signatures(x, y, w)
  label(x + 14, x + w - 14, y + 16, "TIME SIGNATURE", SOFT, 14)
  local cw = (w - 24 - 6 * 4) / #SIGNATURES
  for i, s in ipairs(SIGNATURES) do
    local text = string.format("%d/%d", s[1], s[2])
    if btn("sig" .. i, x + 12 + (i - 1) * (cw + 4), y + 30, cw, 29, text, state.sig_ix == i, false,
        string.format("Use %s for this table: %d %s notes per bar.", text, s[1], s[2] == 8 and 'eighth' or 'quarter')) then
      state.sig_ix = i
      save_settings()
    end
  end
end

local VARIANT_NAME = {full = "STRAIGHT", dotted = "DOTTED", triplet = "TRIPLET"}
local function results(x, y, w, h, z)
  local bars = state.tab == 2
  if bars then y, h = y + 66, h - 66 end
  local rows = bars and bar_rows() or note_rows()
  local show_kind = not bars and z.f < 1.2
  local x0, x3 = x + 15, x + w - 7
  local x1 = x + w * (show_kind and 0.405 or 0.335)
  local x2 = x + w * (show_kind and 0.715 or 0.685)
  local unit = bars and "s" or "ms"
  label(x0, x1 - 4, y + 15, bars and "BARS" or "NOTE", SOFT, 15)
  label(x1 + 4, x2 - 8, y + 15, unit, SOFT, 16, 'monob', 1)
  label(x2 + 4, x3 - 8, y + 15, "Hz", SOFT, 16, 'monob', 1)
  rule(x + 8, y + 29, w - 16)
  local gap = bars and 0 or 4
  local rh = (h - 36 - 5 * gap) / #rows
  local yy = y + 30
  for i, r in ipairs(rows) do
    local kind = r.variant and r.variant.kind
    local first = kind == 'full'
    if first and i > 1 then
      rfill(x + 8, yy + 1.5, w - 16, 1, EDGE)
      yy = yy + gap
    end
    if first or (bars and i % 2 == 1) then rfill(x + 7, yy, w - 14, rh, 0xFFFFFF09) end
    if first then rfill(x + 7, yy + 4, 2, rh - 8, ACID) end
    local sz = bars and 22 * z.f or z.tbl
    label(x0, show_kind and x + 75 or x1 - 6, yy + rh/2, r.label,
      (bars or first) and INK or SOFT, bars and 18 * z.f or 17 * z.f, 'monob', 0, rh - 2)
    if show_kind then
      label(x + 82, x1 - 5, yy + rh/2, VARIANT_NAME[kind], SOFT, 13, 'mono')
    end
    local id = "c_" .. r.label .. "_"
    value_cell(id .. unit, x1, x2, yy, rh, r.a, unit, sz)
    value_cell(id .. "hz", x2, x3, yy, rh, r.b, "Hz", sz)
    yy = yy + rh
  end
end

-- ---- OPTIONS as a real modal in the visible area, also at a fixed zoom
local function pct(v) return string.format("%d%%", floor(v * 100 + 0.5)) end

local function p_options(sc)
  panel(0, 0, OPT_W, OPT_H)
  label(14, 160, 25, "OPTIONS", INK, 18)
  if toggle("o_tips", 214, 10, 148, 30, state.tips, state.tips and "TOOLTIPS ON" or "TOOLTIPS OFF",
      "Show or hide tooltips for all controls.") then
    state.tips = not state.tips
    HOVER.id = nil
    save_settings()
  end
  rule(14, 49, 348)
  label(14, 93, 73, "UI SIZE", SOFT, 15)
  label(98, 187, 73, pct(sc), INK, 17)
  if toggle("o_autofit", 214, 58, 148, 30, state.autofit, state.autofit and "AUTO FIT ON" or "AUTO FIT OFF",
      "Fit the entire panel to the window (25 to 400%) or keep the current size and allow scrolling.") then
    state.autofit = not state.autofit
    state.zoom = sc
    save_settings()
  end
  for i, f in ipairs(ZOOMS) do
    if btn("o_z" .. i, 14 + (i - 1) * 71, 96, 64, 30, pct(f), math.abs(sc - f) < 0.005, false,
        "Resize to " .. pct(f) .. " of the design size; AUTO FIT follows the next window resize.") then
      state.zoom, WIN_RESIZE = f, f
      save_settings()
    end
  end
  label(14, 150, 152, "FONT SIZE", SOFT, 15)
  if btn("o_fdn", 172, 137, 52, 30, "-", false, false,
      "Reduce the tempo and table font sizes in 5% steps down to 80%.", 19) then
    state.font_scale = math.max(80, floor(state.font_scale * 100 + 0.5) - 5) / 100
    save_settings()
  end
  label(225, 309, 152, pct(state.font_scale), INK, 17, 'monob', 0.5)
  if btn("o_fup", 310, 137, 52, 30, "+", false, false,
      "Enlarge the tempo and table font sizes in 5% steps up to 150%.", 19) then
    state.font_scale = math.min(150, floor(state.font_scale * 100 + 0.5) + 5) / 100
    save_settings()
  end
  label(14, 108, 192, "NOTE ROWS", SOFT, 15)
  if toggle("o_dotted", 116, 177, 115, 30, state.dotted, "DOTTED",
      "Show dotted notes such as 1/4. at one and a half times the straight duration.") then
    state.dotted = not state.dotted
    save_settings()
  end
  if toggle("o_triplet", 237, 177, 125, 30, state.triplet, "TRIPLETS",
      "Show triplets such as 1/4T at two thirds of the straight duration.") then
    state.triplet = not state.triplet
    save_settings()
  end
  rfill(14, 217, 348, 1, EDGE)
  if toggle("o_wm", 14, 226, 155, 30, state.watermark, "WATERMARK",
      "Show or hide the Tim Techlor image in the footer when TT_Wordmark.png is installed.") then
    state.watermark = not state.watermark
    save_settings()
  end
  if btn("o_close", 255, 226, 107, 30, "DONE", true, false,
      "Close OPTIONS; changes are saved immediately.") then
    state.options = false
  end
end

local function draw_ui_kit(cw, ch)
  if cw <= 0 or ch <= 0 then return end
  local mx, my = ImGui.GetMousePos(ctx)
  UK.shift = (ImGui.GetKeyMods(ctx) & ImGui.Mod_Shift) ~= 0
  UK.dl = ImGui.GetWindowDrawList(ctx)
  local gx, gy = ImGui.GetCursorScreenPos(ctx)
  UK.gx, UK.gy = gx, gy
  local l, z, fit = choose_layout(cw, ch)
  local w, h = l.W, l.H
  local sc = state.zoom
  if state.autofit then
    sc = math.max(0.25, math.min(4, floor(fit * 100 + 0.0001) / 100))
    if math.abs(sc - state.zoom) > 0.001 then state.zoom = sc; ZOOM_DIRTY = true end
    if ZOOM_DIRTY and not ImGui.IsMouseDown(ctx, 0) then ZOOM_DIRTY = false; save_settings() end
  end
  local ww, wh = ImGui.GetWindowSize(ctx)
  WIN_DES = { w, h, ww - cw, wh - ch }
  UK.sc = sc
  UK.ox = gx + math.max(0, (cw - w * sc) / 2)
  UK.oy = gy + math.max(0, (ch - h * sc) / 2)
  UK.mxd = (mx - UK.ox) / sc
  if HOOK and HOOK.diag then
    HOOK.diag.sc, HOOK.diag.mode, HOOK.diag.W, HOOK.diag.H = sc, l.wide and 2 or 1, w, h
  end

  -- The box follows the visible client area, not the scrolled front.
  local vx, vy = gx + ImGui.GetScrollX(ctx), gy + ImGui.GetScrollY(ctx)
  local os = math.max(0.01, math.min(sc, (cw - 8) / OPT_W, (ch - 8) / OPT_H))
  local ox, oy = vx + (cw - OPT_W * os) / 2, vy + (ch - OPT_H * os) / 2
  local inbox = mx >= ox and mx < ox + OPT_W * os and my >= oy and my < oy + OPT_H * os
  local over_opts = state.options and inbox
  ground(math.max(cw, w * sc), math.max(ch, h * sc))
  if over_opts then ImGui.BeginDisabled(ctx, true); UK.disabled = true end
  local opened = header(w)
  if over_opts then ImGui.EndDisabled(ctx); UK.disabled = false end
  if opened then state.options = not state.options end

  local locked = state.options or opened
  if locked then ImGui.BeginDisabled(ctx, true); UK.disabled = true end
  p_tabs(l.tx, l.ty, l.tw)
  local table_y = l.ty + TABS_H + 6
  panel(l.tx, table_y, l.tw, z.th)
  -- Time signature and tempo first: references and table never show an old frame.
  if state.tab == 2 then p_signatures(l.tx, table_y, l.tw) end
  p_tempo(l, z)
  results(l.tx, table_y, l.tw, z.th, z)
  footer(w, h - FOOT)
  if locked then ImGui.EndDisabled(ctx); UK.disabled = false end
  if state.options then
    ImGui.DrawList_AddRectFilled(UK.dl, vx, vy, vx + cw, vy + ch, 0x020503B8)
    UK.sc, UK.ox, UK.oy = os, ox, oy
    rfill(2, 4, OPT_W, OPT_H, 0x000000A0, 3)
    p_options(sc)
    if not opened and not inbox and ImGui.IsMouseClicked(ctx, 0) then state.options = false end
  end
  ImGui.SetCursorScreenPos(ctx, gx, gy)
  ImGui.Dummy(ctx, math.max(1, w * sc), math.max(1, h * sc))
end

-- Style colours of the kit view
local function acid_a(a) return 0x39FF1400 | math.floor(255 * a + 0.5) end
local KIT_COLS = {
  { ImGui.Col_WindowBg, 0x0D0E0DFF }, { ImGui.Col_ChildBg, 0x0D0E0DFF }, { ImGui.Col_PopupBg, 0x121412FF },
  { ImGui.Col_Text, 0xD6E2D6FF }, { ImGui.Col_TextDisabled, 0x8C8C8CFF },
  { ImGui.Col_Border, acid_a(0.35) }, { ImGui.Col_FrameBg, 0x1B1C1BFF }, { ImGui.Col_FrameBgHovered, acid_a(0.18) },
  { ImGui.Col_FrameBgActive, acid_a(0.30) },
  { ImGui.Col_Button, 0x1B1C1BFF }, { ImGui.Col_ButtonHovered, acid_a(0.25) }, { ImGui.Col_ButtonActive, acid_a(0.5) },
  { ImGui.Col_ScrollbarBg, 0x0D0E0DFF }, { ImGui.Col_ScrollbarGrab, 0x1B1C1BFF }, { ImGui.Col_ScrollbarGrabHovered, acid_a(0.35) },
  { ImGui.Col_Separator, acid_a(0.30) }, { ImGui.Col_TitleBg, 0x0D0E0DFF }, { ImGui.Col_TitleBgActive, 0x121412FF },
  { ImGui.Col_ResizeGrip, acid_a(0.25) }, { ImGui.Col_ResizeGripHovered, acid_a(0.6) }, { ImGui.Col_ResizeGripActive, 0x39FF14FF },
}

local function kit_frame()
  for _, c in ipairs(KIT_COLS) do ImGui.PushStyleColor(ctx, c[1], c[2]) end
  ImGui.PushStyleVar(ctx, ImGui.StyleVar_WindowRounding, 0)
  ImGui.PushStyleVar(ctx, ImGui.StyleVar_WindowPadding, 0, 0)
  ImGui.PushStyleVar(ctx, ImGui.StyleVar_WindowMinSize, 160, 184)
  ImGui.PushStyleVar(ctx, ImGui.StyleVar_WindowTitleAlign, 0.5, 0.5)
  ImGui.PushFont(ctx, FONT_UI, 14)

  ImGui.SetNextWindowSize(ctx, MARG * 2 + COL1, 824, ImGui.Cond_FirstUseEver)
  -- Do not reset saved windows of the old kit view (layout=3).
  if not (HOOK and HOOK.nosave) and reaper.GetExtState(SETTINGS, 'layout') ~= '3' then
    ImGui.SetNextWindowSize(ctx, MARG * 2 + COL1, 824, ImGui.Cond_Always)
    reaper.SetExtState(SETTINGS, 'layout', '3', true)
  end
  if WIN_SET then
    ImGui.SetNextWindowSize(ctx, WIN_SET[1], WIN_SET[2], ImGui.Cond_Always)
    WIN_SET = nil
  end
  if WIN_POS then
    ImGui.SetNextWindowPos(ctx, WIN_POS[1], WIN_POS[2], ImGui.Cond_Always)
    WIN_POS = nil
  end
  if WIN_RESIZE and WIN_DES then
    -- Round up: never drop from 125 to 124 percent because of half a pixel.
    ImGui.SetNextWindowSize(ctx, math.ceil(WIN_DES[1] * WIN_RESIZE + WIN_DES[3]),
      math.ceil(WIN_DES[2] * WIN_RESIZE + WIN_DES[4]), ImGui.Cond_Always)
    WIN_RESIZE = nil
  end
  local flags = ImGui.WindowFlags_NoCollapse | ImGui.WindowFlags_NoNavInputs
  if state.autofit then
    ImGui.SetNextWindowScroll(ctx, 0, 0)
    flags = flags | ImGui.WindowFlags_NoScrollbar | ImGui.WindowFlags_NoScrollWithMouse
  else
    flags = flags | ImGui.WindowFlags_HorizontalScrollbar
  end
  if HOOK and HOOK.notitle then flags = flags | ImGui.WindowFlags_NoTitleBar end
  local visible, open = ImGui.Begin(ctx, WINDOW_TITLE, true, flags)
  if visible then
    local cw, ch = ImGui.GetContentRegionAvail(ctx)
    local ok_k, err = pcall(draw_ui_kit, cw, ch)
    if not ok_k then
      if UK.disabled then ImGui.EndDisabled(ctx); UK.disabled = false end
      -- close open font/clip stacks of the kit view before the classic view takes over
      while (UK.fonts or 0) > 0 do ImGui.PopFont(ctx); UK.fonts = UK.fonts - 1 end
      while (UK.clips or 0) > 0 and UK.dl do ImGui.DrawList_PopClipRect(UK.dl); UK.clips = UK.clips - 1 end
      KIT_ERR = tostring(err)
      reaper.ShowConsoleMsg("TT-BPM2MS2HZ: UI kit view failed, using the classic view.\n" .. KIT_ERR .. "\n")
    end
    ImGui.End(ctx)
  end
  ImGui.PopFont(ctx)
  ImGui.PopStyleVar(ctx, 4)
  ImGui.PopStyleColor(ctx, #KIT_COLS)
  return open
end

--------------------------------------------------------------------
-- Classic view (1.0.0 interface, now only a fallback if the kit view fails)
--------------------------------------------------------------------
local STYLE_COLORS = {
  { ImGui.Col_WindowBg,             BLACK },
  { ImGui.Col_TitleBg,              TITLE_BG },
  { ImGui.Col_TitleBgActive,        TITLE_BG },
  { ImGui.Col_TitleBgCollapsed,     TITLE_BG },
  { ImGui.Col_Border,               LINE },
  { ImGui.Col_PopupBg,              PANEL },
  { ImGui.Col_Text,                 WHITE },
  { ImGui.Col_TextDisabled,         DIM },
  { ImGui.Col_Separator,            LINE },
  { ImGui.Col_Tab,                  BLACK },
  { ImGui.Col_TabHovered,           rgba(0.070, 0.130, 0.050, 1.0) },
  { ImGui.Col_TabSelected,          PANEL },
  { ImGui.Col_TabSelectedOverline,  ACID },
  { ImGui.Col_TableHeaderBg,        PANEL },
  { ImGui.Col_TableRowBg,           rgba(0, 0, 0, 0) },
  { ImGui.Col_TableRowBgAlt,        rgba(1, 1, 1, 0.022) },
  { ImGui.Col_TableBorderStrong,    LINE },
  { ImGui.Col_TableBorderLight,     rgba(0.085, 0.085, 0.090, 1.0) },
  { ImGui.Col_Header,               ACID_DARK },
  { ImGui.Col_HeaderHovered,        ACID_DARK },
  { ImGui.Col_HeaderActive,         rgba(0.110, 0.300, 0.060, 0.9) },
  { ImGui.Col_FrameBg,              PANEL },
  { ImGui.Col_FrameBgHovered,       rgba(0.085, 0.088, 0.094, 1.0) },
  { ImGui.Col_FrameBgActive,        ACID_DARK },
  { ImGui.Col_SliderGrab,           ACID },
  { ImGui.Col_SliderGrabActive,     WHITE },
  { ImGui.Col_CheckMark,            ACID },
  { ImGui.Col_Button,               PANEL },
  { ImGui.Col_ButtonHovered,        ACID_DARK },
  { ImGui.Col_ButtonActive,         rgba(0.110, 0.300, 0.060, 0.9) },
  { ImGui.Col_ScrollbarBg,          BLACK },
  { ImGui.Col_ScrollbarGrab,        PANEL },
  { ImGui.Col_ScrollbarGrabHovered, LINE },
}

local function tip(text)
  if state.tips and ImGui.IsItemHovered(ctx) then ImGui.SetTooltip(ctx, text) end
end

local function draw_value_cell(text, copy_text, color)
  if color then
    ImGui.PushStyleColor(ctx, ImGui.Col_Text, color)
  end

  local clicked = ImGui.Selectable(ctx, text)

  if color then
    ImGui.PopStyleColor(ctx, 1)
  end
  if clicked then
    copy_value(copy_text)
  end
  tip('Click to copy:  ' .. copy_text)
end

-- Center a column header label over its value column
local function centered_header(label, cwid)
  local text_w = ImGui.CalcTextSize(ctx, label)
  local pad    = math.max(0, (cwid - text_w) / 2)
  ImGui.SetCursorPosX(ctx, ImGui.GetCursorPosX(ctx) + pad)
  ImGui.TableHeader(ctx, label)
end

local function draw_decor()
  local dl     = ImGui.GetWindowDrawList(ctx)
  local wx, wy = ImGui.GetWindowPos(ctx)
  local ww, wh = ImGui.GetWindowSize(ctx)

  if wordmark and state.watermark then
    local wm_w = math.min(ww * 0.9, 300 * state.font_scale)
    local wm_h = wm_w / WORDMARK_ASPECT
    local x = wx + ww - wm_w - 20 * state.font_scale
    local y = wy + wh - wm_h - 42 * state.font_scale
    ImGui.DrawList_AddImage(dl, wordmark, x, y, x + wm_w, y + wm_h,
      0, 0, 1, 1, rgba(1, 1, 1, 0.05))
  end

  local base_y = wy + wh - 20 * state.font_scale
  for i = 0, 2 do
    local bx = wx + 24 * state.font_scale + i * 22
    ImGui.DrawList_AddLine(dl, bx, base_y, bx + 14, base_y - 14, ACID_FAINT, 1)
    ImGui.DrawList_AddCircleFilled(dl, bx + 16, base_y - 16, 1.6, ACID_PAD, 6)
  end

  local tag = '// BPM2MS2HZ'
  ImGui.PushFont(ctx, font_mono, fs(12))
  local tag_w, tag_h = ImGui.CalcTextSize(ctx, tag)
  ImGui.PopFont(ctx)
  local tx = wx + ww - tag_w - 18 * state.font_scale
  local ty = base_y - tag_h - 2
  ImGui.DrawList_AddTextEx(dl, font_mono, fs(12), tx, ty,
    rgba(0.224, 1.000, 0.078, 0.60), tag)
end

local function draw_gradient_separator()
  ImGui.Separator(ctx)
  local ix, iy = ImGui.GetItemRectMin(ctx)
  local ax, _  = ImGui.GetItemRectMax(ctx)
  local dl     = ImGui.GetWindowDrawList(ctx)
  ImGui.DrawList_AddRectFilledMultiColor(dl,
    ix, iy + 1.5, ax, iy + 3.0,
    rgba(0.224, 1.000, 0.078, 0.85), rgba(0.224, 1.000, 0.078, 0.0),
    rgba(0.224, 1.000, 0.078, 0.0), rgba(0.224, 1.000, 0.078, 0.85))
end

local function draw_options_popup()
  if not ImGui.BeginPopup(ctx, '##options') then
    return
  end
  ImGui.PushFont(ctx, font_ui, fs(12))
  ImGui.SeparatorText(ctx, 'FONT SIZE')
  if ImGui.Button(ctx, '  -  ') then
    state.font_scale = math.max(0.80, state.font_scale - 0.05)
    save_settings()
  end
  tip('Smaller font size for tempo, info lines and tables (80 to 150 %).')
  ImGui.SameLine(ctx, 0, 8)
  ImGui.TextColored(ctx, ACID,
    string.format('%d%%', math.floor(state.font_scale * 100 + 0.5)))
  ImGui.SameLine(ctx, 0, 8)
  if ImGui.Button(ctx, '  +  ') then
    state.font_scale = math.min(1.50, state.font_scale + 0.05)
    save_settings()
  end
  tip('Larger font size for tempo, info lines and tables (80 to 150 %).')
  ImGui.SameLine(ctx, 0, 8)
  ImGui.TextDisabled(ctx, 'scales the whole UI')

  ImGui.SeparatorText(ctx, 'NOTE VARIANTS')
  local changed_dot, dotted = ImGui.Checkbox(ctx, 'dotted   (1/4.)', state.dotted)
  if changed_dot then
    state.dotted = dotted
    save_settings()
  end
  tip('Show dotted note values (x 1.5) in the note table.')
  local changed_tri, triplet = ImGui.Checkbox(ctx, 'triplets (1/4T)', state.triplet)
  if changed_tri then
    state.triplet = triplet
    save_settings()
  end
  tip('Show triplet note values (x 2/3) in the note table.')

  ImGui.SeparatorText(ctx, 'BRANDING')
  local changed_wm, watermark = ImGui.Checkbox(ctx, 'wordmark watermark', state.watermark)
  if changed_wm then
    state.watermark = watermark
    save_settings()
  end
  tip('Show the TimTechlor wordmark as a faint watermark behind the window.')
  local changed_tp, tips = ImGui.Checkbox(ctx, 'tooltips', state.tips)
  if changed_tp then
    state.tips = tips
    save_settings()
  end
  tip('Show or hide these tooltips.')
  ImGui.PopFont(ctx)
  ImGui.EndPopup(ctx)
end

local function draw_header()
  local sig     = SIGNATURES[state.sig_ix]
  local beat_ms = 60000 / state.bpm
  local bar_sec = 60 / state.bpm * sig[1] * 4 / sig[2]

  do
    local line_x  = ImGui.GetCursorPosX(ctx)
    local avail_w = ImGui.GetContentRegionAvail(ctx)
    ImGui.PushFont(ctx, font_brand, fs(17))
    local name_w = ImGui.CalcTextSize(ctx, 'TT-BPM2MS2HZ  v' .. VERSION)
    ImGui.SetCursorPosX(ctx, line_x + math.max(0, (avail_w - name_w) / 2))
    ImGui.TextColored(ctx, ACID, 'TT-BPM2MS2HZ')
    ImGui.SameLine(ctx, 0, 8)
    ImGui.TextColored(ctx, DIM, 'v' .. VERSION)
    ImGui.PopFont(ctx)
  end

  do
    local line_x  = ImGui.GetCursorPosX(ctx)
    local avail_w = ImGui.GetContentRegionAvail(ctx)
    local pad_x, _pad_y = ImGui.GetStyleVar(ctx, ImGui.StyleVar_FramePadding)
    ImGui.PushFont(ctx, font_ui, fs(12))
    local opt_w = ImGui.CalcTextSize(ctx, 'OPTIONS')
    ImGui.PopFont(ctx)
    local btn_w = opt_w + pad_x * 2 + 2

    ImGui.PushFont(ctx, font_bold, fs(11))
    local tempo_w = ImGui.CalcTextSize(ctx, 'TEMPO')
    ImGui.SetCursorPosX(ctx, line_x + math.max(0, (avail_w - tempo_w) / 2))
    ImGui.TextColored(ctx, ACID, 'TEMPO')
    ImGui.PopFont(ctx)

    ImGui.SameLine(ctx, math.max(0, line_x + avail_w - btn_w))
    if ImGui.Button(ctx, 'OPTIONS') then
      ImGui.OpenPopup(ctx, '##options')
    end
    tip('Font size, note variants, watermark and tooltips.')
    draw_options_popup()
  end

  local flashing  = (reaper.time_precise() - state.flash_t) < 0.35
  local bpm_color = flashing and WHITE or (state.sync and ACID or WHITE)
  local bpm_text  = string.format('%.2f', state.bpm)

  ImGui.PushFont(ctx, font_ui, fs(13))
  local unit_w = ImGui.CalcTextSize(ctx, 'BPM')
  ImGui.PopFont(ctx)

  ImGui.PushFont(ctx, font_mono_b, fs(36))
  local text_w = ImGui.CalcTextSize(ctx, bpm_text)
  local free_w = ImGui.GetContentRegionAvail(ctx)
  local pad    = math.max(0, (free_w - text_w - 8 - unit_w) / 2)
  ImGui.SetCursorPosX(ctx, ImGui.GetCursorPosX(ctx) + pad)
  ImGui.TextColored(ctx, bpm_color, bpm_text)
  ImGui.SameLine(ctx, 0, 8)
  ImGui.PushFont(ctx, font_ui, fs(13))
  ImGui.TextColored(ctx, DIM, 'BPM')
  ImGui.PopFont(ctx)
  ImGui.PopFont(ctx)

  do
    local pad_x, _pad_y = ImGui.GetStyleVar(ctx, ImGui.StyleVar_FramePadding)
    ImGui.PushFont(ctx, font_ui, fs(12))
    local cb_text_w = ImGui.CalcTextSize(ctx, '  from project')
    local cb_w  = cb_text_w + pad_x * 2 + 15
    local av_w  = ImGui.GetContentRegionAvail(ctx)
    ImGui.SetCursorPosX(ctx, ImGui.GetCursorPosX(ctx) + math.max(0, (av_w - cb_w) / 2))
    ImGui.PopFont(ctx)

    ImGui.PushStyleColor(ctx, ImGui.Col_FrameBg, rgba(0.070, 0.180, 0.040, 1.0))
    ImGui.PushStyleColor(ctx, ImGui.Col_Border, ACID)
    ImGui.PushStyleVar(ctx, ImGui.StyleVar_FrameBorderSize, 1)
    local changed, sync = ImGui.Checkbox(ctx, '  from project', state.sync)
    ImGui.PopStyleVar(ctx, 1)
    ImGui.PopStyleColor(ctx, 2)
    tip('On: the tempo follows the project tempo live; off: manual tempo from the slider.')
    if changed then
      set_sync(sync)
    end
  end

  ImGui.PushFont(ctx, font_ui, fs(15))
  ImGui.PushStyleVar(ctx, ImGui.StyleVar_FramePadding, 0, 6)
  ImGui.PushStyleVar(ctx, ImGui.StyleVar_FrameBorderSize, 1)
  ImGui.PushStyleColor(ctx, ImGui.Col_FrameBg,        BLACK)
  ImGui.PushStyleColor(ctx, ImGui.Col_FrameBgHovered, rgba(0.045, 0.045, 0.050, 1.0))
  ImGui.PushStyleColor(ctx, ImGui.Col_FrameBgActive,  ACID_DARK)
  ImGui.PushStyleColor(ctx, ImGui.Col_Border,         ACID)
  ImGui.SetNextItemWidth(ctx, -1)
  local moved, bpm = ImGui.SliderDouble(ctx, '##bpm', state.bpm, 40, 300,
    ' ', ImGui.SliderFlags_AlwaysClamp)
  if moved then
    state.bpm  = math.floor(bpm * 10 + 0.5) / 10
    state.sync = false
  end
  tip('Manual tempo from 40 to 300 BPM in 0.1 BPM steps.')
  ImGui.PopStyleColor(ctx, 4)
  ImGui.PopStyleVar(ctx, 2)
  ImGui.PopFont(ctx)

  ImGui.PushFont(ctx, font_mono, fs(12))
  local info_1 = string.format('1 beat = %.2f ms', beat_ms)
  local info_2 = string.format('1 bar (%d/%d) = %.3f s', sig[1], sig[2], bar_sec)
  local w1 = ImGui.CalcTextSize(ctx, info_1)
  ImGui.SetCursorPosX(ctx, ImGui.GetCursorPosX(ctx) +
    math.max(0, (ImGui.GetContentRegionAvail(ctx) - w1) / 2))
  ImGui.TextColored(ctx, DIM, info_1)
  local w2 = ImGui.CalcTextSize(ctx, info_2)
  ImGui.SetCursorPosX(ctx, ImGui.GetCursorPosX(ctx) +
    math.max(0, (ImGui.GetContentRegionAvail(ctx) - w2) / 2))
  ImGui.TextColored(ctx, DIM, info_2)
  ImGui.PopFont(ctx)

  draw_gradient_separator()
end

local function draw_notes()
  if not ImGui.BeginTable(ctx, 'notes', 3, ImGui.TableFlags_RowBg) then
    return
  end
  ImGui.TableSetupColumn(ctx, 'NOTE', ImGui.TableColumnFlags_WidthFixed, col_w(56))
  ImGui.TableSetupColumn(ctx, 'MS',   ImGui.TableColumnFlags_WidthFixed, col_w(64))
  ImGui.TableSetupColumn(ctx, 'HZ',   ImGui.TableColumnFlags_WidthFixed, col_w(64))

  ImGui.PushFont(ctx, font_mono_b, fs(12))
  ImGui.TableNextRow(ctx, ImGui.TableRowFlags_Headers)
  ImGui.TableNextColumn(ctx)
  ImGui.TableHeader(ctx, 'NOTE')
  ImGui.TableNextColumn(ctx)
  centered_header('MS', col_w(64))
  ImGui.TableNextColumn(ctx)
  centered_header('HZ', col_w(64))
  ImGui.PopFont(ctx)

  ImGui.PushFont(ctx, font_mono, fs(14))
  for _, r in ipairs(note_rows()) do
    ImGui.TableNextRow(ctx)
    ImGui.TableNextColumn(ctx)
    ImGui.TextColored(ctx, r.variant.color, r.label)
    ImGui.TableNextColumn(ctx)
    draw_value_cell(string.format('%6s', r.a), r.a, r.variant.soft)
    ImGui.TableNextColumn(ctx)
    draw_value_cell(string.format('%6s', r.b), r.b, r.variant.soft)
  end
  ImGui.PopFont(ctx)
  ImGui.EndTable(ctx)
end

local function draw_bars()
  local sig = SIGNATURES[state.sig_ix]

  ImGui.PushFont(ctx, font_bold, fs(11))
  ImGui.TextColored(ctx, ACID, 'TIME SIGNATURE')
  ImGui.PopFont(ctx)

  ImGui.SameLine(ctx, 0, 10)
  ImGui.SetNextItemWidth(ctx, 90)
  local current = string.format('%d/%d', sig[1], sig[2])
  if ImGui.BeginCombo(ctx, '##signature', current) then
    for index, s in ipairs(SIGNATURES) do
      if ImGui.Selectable(ctx, string.format('%d/%d', s[1], s[2])) then
        state.sig_ix = index
        save_settings()
      end
    end
    ImGui.EndCombo(ctx)
  end
  tip('Time signature: sets the bar length of this table.')

  if not ImGui.BeginTable(ctx, 'bars', 3, ImGui.TableFlags_RowBg) then
    return
  end
  ImGui.TableSetupColumn(ctx, 'BARS', ImGui.TableColumnFlags_WidthFixed, col_w(74))
  ImGui.TableSetupColumn(ctx, 'SEC',  ImGui.TableColumnFlags_WidthFixed, col_w(64))
  ImGui.TableSetupColumn(ctx, 'HZ',   ImGui.TableColumnFlags_WidthFixed, col_w(64))

  ImGui.PushFont(ctx, font_mono_b, fs(12))
  ImGui.TableNextRow(ctx, ImGui.TableRowFlags_Headers)
  ImGui.TableNextColumn(ctx)
  ImGui.TableHeader(ctx, 'BARS')
  ImGui.TableNextColumn(ctx)
  centered_header('SEC', col_w(64))
  ImGui.TableNextColumn(ctx)
  centered_header('HZ', col_w(64))
  ImGui.PopFont(ctx)

  ImGui.PushFont(ctx, font_mono, fs(14))
  for _, r in ipairs(bar_rows()) do
    ImGui.TableNextRow(ctx)
    ImGui.TableNextColumn(ctx)
    ImGui.TextColored(ctx, ACID, r.label)
    ImGui.TableNextColumn(ctx)
    draw_value_cell(string.format('%6s', r.a), r.a, ACID_SOFT)
    ImGui.TableNextColumn(ctx)
    draw_value_cell(string.format('%6s', r.b), r.b, ACID_SOFT)
  end
  ImGui.PopFont(ctx)
  ImGui.EndTable(ctx)
end

local function draw_footer()
  draw_gradient_separator()
  ImGui.PushFont(ctx, font_mono, fs(12))
  ImGui.PushTextWrapPos(ctx, 0)
  if state.toast and (reaper.time_precise() - state.toast_t) < 3 then
    ImGui.TextColored(ctx, ACID, '>>  copied:  ' .. state.toast)
  else
    ImGui.TextColored(ctx, DIM, 'Click any value to copy it to the clipboard')
  end
  ImGui.PopTextWrapPos(ctx)
  ImGui.PopFont(ctx)
end

local function classic_frame()
  ImGui.SetNextWindowSize(ctx, 420, 580, ImGui.Cond_FirstUseEver)
  ImGui.PushStyleVar(ctx, ImGui.StyleVar_WindowMinSize, 280, 360)
  ImGui.PushStyleVar(ctx, ImGui.StyleVar_WindowRounding, 0)
  ImGui.PushStyleVar(ctx, ImGui.StyleVar_FrameRounding, 0)
  ImGui.PushStyleVar(ctx, ImGui.StyleVar_CellPadding, 6, 3)
  ImGui.PushStyleVar(ctx, ImGui.StyleVar_WindowTitleAlign, 0.5, 0.5)
  ImGui.PushStyleVar(ctx, ImGui.StyleVar_ItemSpacing, 8, 5)
  ImGui.PushStyleVar(ctx, ImGui.StyleVar_WindowPadding, 10, 10)
  for _, style in ipairs(STYLE_COLORS) do
    ImGui.PushStyleColor(ctx, style[1], style[2])
  end

  local visible, open = ImGui.Begin(ctx, WINDOW_TITLE, true, ImGui.WindowFlags_NoNavInputs)
  if visible then
    draw_decor()
    draw_header()
    if ImGui.BeginTabBar(ctx, '##tabs') then
      if ImGui.BeginTabItem(ctx, 'NOTE VALUES') then
        draw_notes()
        ImGui.EndTabItem(ctx)
      end
      if ImGui.BeginTabItem(ctx, 'BARS') then
        draw_bars()
        ImGui.EndTabItem(ctx)
      end
      ImGui.EndTabBar(ctx)
    end
    draw_footer()
    ImGui.End(ctx)
  end

  ImGui.PopStyleColor(ctx, #STYLE_COLORS)
  ImGui.PopStyleVar(ctx, 7)
  return open
end

--------------------------------------------------------------------
-- Frame loop
--------------------------------------------------------------------
local function frame()
  -- No text input: leave global REAPER shortcuts incl. transport to the host.
  -- No own Space binding and no second transport command. Shift+wheel stays active.
  ImGui.SetNextFrameWantCaptureKeyboard(ctx, false)
  if HOOK and HOOK.pending then
    local p = HOOK.pending
    HOOK.pending = nil
    if p.tab then state.tab = p.tab end
    if p.options ~= nil then state.options = p.options end
    if p.winsize then WIN_SET = { p.winsize[1], p.winsize[2] } end
    if p.winpos then WIN_POS = { p.winpos[1], p.winpos[2] } end
  end
  if state.sync then
    state.bpm = reaper.Master_GetTempo()
  end
  if state.bpm ~= state.last_bpm then
    state.last_bpm = state.bpm
    state.flash_t  = reaper.time_precise()
  end

  local open
  if KIT_ERR then open = classic_frame() else open = kit_frame() end

  if open then
    reaper.defer(frame)
  end
end

reaper.defer(frame)
