-- @description TT-WindowFit - Resize compatible floating JSFX windows
-- @author TimTechlor
-- @version 1.0.0
-- @provides
--   [main=main] .
--   [nomain] TT-WindowFit-Startup.lua
-- @about
--   Optional automatic sizing for compatible floating JSFX windows in REAPER.
--   Install js_ReaScriptAPI through ReaPack, restart REAPER, then run TT-WindowFit
--   from the Action List. Run it again to stop. Start with REAPER is opt-in.
--   Your JSFX still works if you do not install or run the helper.
--
--   **Developers:** Use a unique gmem namespace and declare WindowFit protocol 1
--   in your main JSFX. See README-DEVELOPERS.md and the stand-alone JSFX example
--   in the source repository: https://github.com/timtechlor/reapack-TimTechlor
--   No TT UI code or package is required by your JSFX.
--   Floating track and master FX only; docked windows and take FX are not resized.
-- @changelog
--   Fit floating JSFX windows to UI SIZE, with optional startup.
--   Documented protocol-1 opt-in for third-party JSFX; legacy TT effects still work.

-- License: MIT (see LICENSE)
--
-- HOW IT WORKS
-- A JSFX cannot resize its own floating window. A compatible JSFX therefore
-- leaves a size request in shared memory (gmem), and this action performs the
-- resize with js_ReaScriptAPI. The action runs as a deferred loop:
--   1. About once per second it scans the FX of the current project and
--      remembers which compatible JSFX exist and which of them float.
--   2. At most every 80 ms it looks for a new request token in each known
--      gmem namespace and resizes the matching floating window, keeping it
--      inside the work area of its monitor.
--   3. Every 0.4 s it advances a heartbeat so the JSFX can show that the
--      helper is running.
--
-- GMEM PROTOCOL 1 (cells relative to the base declared by the JSFX)
--   base + 38   width change in whole pixels    written by the JSFX
--   base + 39   height change in whole pixels   written by the JSFX
--   base + 45   request token                   written by the JSFX after both changes
--   base + 46   heartbeat, 1 .. 1,000,000       written by this action only
-- The changes are added to the current outer window size; they are not
-- absolute sizes. A JSFX opts in with two lines in the header of its main file:
--   options:gmem=<unique namespace>
--   // @windowfit 1 <base>
-- Older TT effects have no such line; they are recognized by "tth_view".
--
-- FILES
--   TT-WindowFit.lua           this action; run it again to stop it
--   TT-WindowFit-Startup.lua   adds or removes the optional block in Scripts/__startup.lua
--
-- GLOBALS READ BEFORE LOADING
--   TTWF_TEST = true      return the TTWF table (clamp, poll) without starting the loop
--   TTWF_STARTUP = true   set by the startup block: no questions, no stop request

local TTWF = {}

-- Timing in seconds
local POLL_INTERVAL = 0.08       -- shortest gap between two request checks
local SCAN_INTERVAL = 1.0        -- how often the project is scanned for FX and windows
local HEARTBEAT_INTERVAL = 0.4   -- how often the heartbeat cell advances

-- gmem protocol 1: cells relative to the declared base
local CELL_WIDTH_DELTA = 38
local CELL_HEIGHT_DELTA = 39
local CELL_REQUEST_TOKEN = 45
local CELL_HEARTBEAT = 46
local HEARTBEAT_WRAP = 1000000   -- heartbeat values run from 1 to this value, then start again
-- The highest cell used is base + 46, and it has to stay below 2^20.
local MAX_PROTOCOL_BASE = 1048529
-- Older TT effects that do not set tth_gmb use this base.
local LEGACY_DEFAULT_BASE = 5190

-- Window limits in outer window pixels
local MIN_WINDOW_WIDTH = 120
local MIN_WINDOW_HEIGHT = 90
-- A larger change is treated as garbage in shared memory, not as a size wish.
local MAX_DELTA_PIXELS = 100000

local MASTER_TRACK_INDEX = -1
-- TrackFX index offset for the input FX chain (the monitoring FX on the master).
local INPUT_FX_FLAG = 0x1000000
local UTF8_BOM = "\239\187\191"
local EFFECTS_DIR = reaper.GetResourcePath() .. "/Effects/"

local started_by_startup_block = TTWF_STARTUP == true

-- fx_ident -> { namespace = string, base = number }, or false for an FX that
-- does not take part. Kept for the whole run, so header edits need a restart.
local protocol_info_cache = {}

-- namespace -> { base, last_token, is_present, windows = { hwnd, ... } }
local known_namespaces = {}

local last_poll_time = -math.huge
local last_scan_time = -math.huge
local last_heartbeat_time = -math.huge
local heartbeat_value = 0

TTWF.count = 0   -- number of resizes performed (read by the test script)
TTWF.last = nil  -- details of the last resize (read by the test script)

local function read_file(path)
  local file = io.open(path, "rb")
  if not file then
    return nil
  end
  local content = file:read("*a")
  file:close()
  return content
end

-------------------------------------------------------------------------------
-- Recognizing compatible JSFX
-------------------------------------------------------------------------------

-- Returns the namespace of the gmem= token on an "options:" line, nil when the
-- line has no such token, or false when the token is malformed or repeated.
local function gmem_namespace_of_options_line(line)
  local namespace = nil
  local options = line:match("^%s*options:(.*)")
  for token in options:gmatch("%S+") do
    if token:sub(1, 2) == "//" then
      break
    end
    if token:match("^gmem=") then
      if namespace then
        return false
      end
      namespace = token:match("^gmem=([%w_%.%-]+)$")
      if not namespace then
        return false
      end
    end
  end
  return namespace
end

-- Reads an explicit protocol-1 declaration from the JSFX header, that is from
-- everything before the first section line such as @init.
-- Returns { namespace, base } or nil.
-- The parser is strict on purpose: example lines in comments or code must
-- never turn an unrelated effect into a resize target. Anything ambiguous
-- (a second declaration, a block comment that ends mid-line, an inline block
-- comment) disables the opt-in instead of guessing.
local function read_protocol_declaration(source)
  if not source:find("@windowfit", 1, true) then
    return nil
  end
  source = source:gsub("^" .. UTF8_BOM, "")

  local namespace = nil
  local base = nil
  local in_block_comment = false
  for line in source:gmatch("[^\r\n]+") do
    if in_block_comment or line:match("^%s*/%*") then
      in_block_comment = not line:find("*/", 1, true)
      local code_after_comment = not in_block_comment and not line:match("%*/%s*$")
      if code_after_comment then
        return nil
      end
    elseif line:match("^%s*@") then
      break
    elseif line:match("^%s*//%s*@windowfit") then
      local declared_base = tonumber(line:match("^%s*// @windowfit 1 (%d+)%s*$"))
      if base or not declared_base or declared_base > MAX_PROTOCOL_BASE then
        return nil
      end
      base = declared_base
    elseif line:find("/*", 1, true) and not line:match("^%s*//") then
      return nil
    elseif line:match("^%s*options:") then
      local line_namespace = gmem_namespace_of_options_line(line)
      if line_namespace == false or (line_namespace and namespace) then
        return nil
      end
      namespace = namespace or line_namespace
    end
  end

  if namespace and base then
    return { namespace = namespace, base = base }
  end
  return nil
end

-- Effects built on the older TT theme have no @windowfit line. They are
-- recognized by the theme variable tth_view and keep their mailbox at tth_gmb.
local function read_legacy_tt_declaration(source)
  local namespace = source:match("\n%s*options:[^\n]-gmem=([%w_%-%.]+)")
    or source:match("^options:[^\n]-gmem=([%w_%-%.]+)")
  if not namespace or not source:find("tth_view", 1, true) then
    return nil
  end
  local base = tonumber(source:match("\ntth_gmb%s*=%s*(%d+)")) or LEGACY_DEFAULT_BASE
  return { namespace = namespace, base = base }
end

local function read_protocol_info(fx_ident)
  local source = read_file(EFFECTS_DIR .. fx_ident) or read_file(fx_ident)
  if not source then
    return false
  end
  return read_protocol_declaration(source) or read_legacy_tt_declaration(source) or false
end

-- Only JSFX can take part. Checking the type first keeps the scan from
-- reading large plug-in binaries (VST, CLAP, ...) as if they were source files.
local function is_jsfx(track, fx_index)
  local ok, fx_type = reaper.TrackFX_GetNamedConfigParm(track, fx_index, "fx_type")
  if not ok or fx_type == "" then
    return true  -- type unknown: let the file check decide
  end
  return fx_type:upper():sub(1, 2) == "JS"
end

local function protocol_info_for(track, fx_index)
  local ok, fx_ident = reaper.TrackFX_GetNamedConfigParm(track, fx_index, "fx_ident")
  if not ok or not fx_ident or fx_ident == "" then
    return false
  end
  local info = protocol_info_cache[fx_ident]
  if info == nil then
    info = is_jsfx(track, fx_index) and read_protocol_info(fx_ident)
    protocol_info_cache[fx_ident] = info
  end
  return info
end

-------------------------------------------------------------------------------
-- Scanning the project
-------------------------------------------------------------------------------

local function get_track(track_index)
  if track_index == MASTER_TRACK_INDEX then
    return reaper.GetMasterTrack(0)
  end
  return reaper.GetTrack(0, track_index)
end

-- Calls visit(track, fx_index) for every FX in the main and input FX chains
-- of the master track and of all tracks in the current project.
local function for_each_track_fx(visit)
  for track_index = MASTER_TRACK_INDEX, reaper.CountTracks(0) - 1 do
    local track = get_track(track_index)
    if track then
      for fx = 0, reaper.TrackFX_GetCount(track) - 1 do
        visit(track, fx)
      end
      for fx = 0, reaper.TrackFX_GetRecCount(track) - 1 do
        visit(track, INPUT_FX_FLAG + fx)
      end
    end
  end
end

-- A namespace that is new, or back after being absent, adopts the token that
-- is already in gmem. Otherwise a request left over from earlier (or a token
-- that dropped to 0 while nobody used the namespace) would resize a window.
local function adopt_current_token(namespace, entry)
  reaper.gmem_attach(namespace)
  entry.last_token = reaper.gmem_read(entry.base + CELL_REQUEST_TOKEN)
end

-- Refreshes which compatible effects are in the project and which of their
-- windows float.
local function scan_project()
  local windows_by_namespace = {}
  for_each_track_fx(function(track, fx_index)
    local info = protocol_info_for(track, fx_index)
    if not info then
      return
    end
    local entry = known_namespaces[info.namespace]
    if not entry then
      entry = {}
      known_namespaces[info.namespace] = entry
    end
    entry.base = info.base

    local windows = windows_by_namespace[info.namespace]
    if not windows then
      windows = {}
      windows_by_namespace[info.namespace] = windows
      if not entry.is_present then
        adopt_current_token(info.namespace, entry)
      end
    end
    local hwnd = reaper.TrackFX_GetFloatingWindow(track, fx_index)
    if hwnd then
      windows[#windows + 1] = hwnd
    end
  end)

  for namespace, entry in pairs(known_namespaces) do
    entry.is_present = windows_by_namespace[namespace] ~= nil
    entry.windows = windows_by_namespace[namespace] or {}
  end
end

-------------------------------------------------------------------------------
-- Resizing a window
-------------------------------------------------------------------------------

-- js_ReaScriptAPI reports top > bottom on macOS, where y grows upwards.
-- Returning top < bottom lets the rest of the code ignore the platform.
local function get_window_rect(hwnd)
  local ok, left, top, right, bottom = reaper.JS_Window_GetRect(hwnd)
  if not ok then
    return nil
  end
  return left, math.min(top, bottom), right, math.max(top, bottom)
end

local function is_point_in_window(x, y, hwnd)
  local left, top, right, bottom = get_window_rect(hwnd)
  if not left then
    return false
  end
  return x >= left and x < right and y >= top and y < bottom
end

-- Instances of the same effect share one namespace, so a request does not say
-- which window sent it. The window that was just clicked is normally under the
-- mouse or in the foreground.
local function pick_target_window(windows)
  if #windows <= 1 then
    return windows[1]
  end
  local mouse_x, mouse_y = reaper.GetMousePosition()
  for _, hwnd in ipairs(windows) do
    if is_point_in_window(mouse_x, mouse_y, hwnd) then
      return hwnd
    end
  end
  local foreground = reaper.JS_Window_GetForeground and reaper.JS_Window_GetForeground()
  for _, hwnd in ipairs(windows) do
    if hwnd == foreground then
      return hwnd
    end
  end
  return windows[1]
end

-- Fits a window into a work area. Public for the test script.
-- (left, top) = top left corner, (width, height) = requested outer size,
-- (area_left, area_top, area_right, area_bottom) = work area with area_top < area_bottom.
-- The size is limited first; then the window slides back inside the area, so a
-- window that grows past the right or bottom edge moves instead of being cut.
function TTWF.clamp(left, top, width, height, area_left, area_top, area_right, area_bottom)
  local area_width = area_right - area_left
  local area_height = area_bottom - area_top
  width = math.max(MIN_WINDOW_WIDTH, math.min(width, area_width))
  height = math.max(MIN_WINDOW_HEIGHT, math.min(height, area_height))
  if left + width > area_right then
    left = area_right - width
  end
  if top + height > area_bottom then
    top = area_bottom - height
  end
  if left < area_left then
    left = area_left
  end
  if top < area_top then
    top = area_top
  end
  return left, top, width, height
end

-- Work area (monitor without taskbar or dock) of the monitor that holds the
-- rectangle, or nil when js_ReaScriptAPI cannot tell.
local function get_work_area(left, top, right, bottom)
  if not reaper.JS_Window_GetViewportFromRect then
    return nil
  end
  local want_work_area = true
  local area_left, area_top, area_right, area_bottom =
    reaper.JS_Window_GetViewportFromRect(left, top, right, bottom, want_work_area)
  local is_valid = area_right and area_bottom and area_right > area_left and area_bottom ~= area_top
  if not is_valid then
    return nil
  end
  return area_left, math.min(area_top, area_bottom), area_right, math.max(area_top, area_bottom)
end

-- gmem is shared with any code that uses the namespace. A value that is not a
-- finite, reasonable number must not reach the window API.
local function to_whole_pixels(delta)
  local is_usable = delta == delta and math.abs(delta) <= MAX_DELTA_PIXELS
  if not is_usable then
    return nil
  end
  return math.floor(delta + 0.5)
end

local function resize_window(namespace, entry)
  local hwnd = pick_target_window(entry.windows)
  if not hwnd then
    return
  end
  local left, top, right, bottom = get_window_rect(hwnd)
  if not left then
    return
  end

  -- Attach again: the scan that ran just before may have switched namespaces.
  reaper.gmem_attach(namespace)
  local delta_width = to_whole_pixels(reaper.gmem_read(entry.base + CELL_WIDTH_DELTA))
  local delta_height = to_whole_pixels(reaper.gmem_read(entry.base + CELL_HEIGHT_DELTA))
  if not delta_width or not delta_height then
    return
  end

  local requested_width = (right - left) + delta_width
  local requested_height = (bottom - top) + delta_height
  local new_left, new_top, new_width, new_height
  local area_left, area_top, area_right, area_bottom = get_work_area(left, top, right, bottom)
  if area_left then
    new_left, new_top, new_width, new_height = TTWF.clamp(left, top, requested_width, requested_height,
      area_left, area_top, area_right, area_bottom)
  else
    new_left = left
    new_top = top
    new_width = math.max(MIN_WINDOW_WIDTH, requested_width)
    new_height = math.max(MIN_WINDOW_HEIGHT, requested_height)
  end
  reaper.JS_Window_SetPosition(hwnd, new_left, new_top, new_width, new_height)

  TTWF.count = TTWF.count + 1
  TTWF.last = {
    ns = namespace,
    dw = delta_width,
    dh = delta_height,
    w = new_width,
    h = new_height,
    l = new_left,
    t = new_top,
    clamped = new_width < requested_width or new_height < requested_height,
  }
end

-------------------------------------------------------------------------------
-- Polling
-------------------------------------------------------------------------------

-- Returns true when a new heartbeat value is due.
local function advance_heartbeat(now)
  if now - last_heartbeat_time < HEARTBEAT_INTERVAL then
    return false
  end
  last_heartbeat_time = now
  heartbeat_value = heartbeat_value % HEARTBEAT_WRAP + 1
  return true
end

-- Writes the heartbeat (when due) to every namespace that is in the project
-- and returns the namespaces whose request token changed. A changed token is
-- used up even when no window floats, so a click in a docked or embedded view
-- does not resize a window that is floated later.
local function collect_requests(write_heartbeat)
  local requests = {}
  for namespace, entry in pairs(known_namespaces) do
    if entry.is_present then
      reaper.gmem_attach(namespace)
      if write_heartbeat then
        reaper.gmem_write(entry.base + CELL_HEARTBEAT, heartbeat_value)
      end
      local token = reaper.gmem_read(entry.base + CELL_REQUEST_TOKEN)
      if token ~= entry.last_token then
        entry.last_token = token
        requests[#requests + 1] = namespace
      end
    end
  end
  return requests
end

-- One step of the helper. Public so a test script can drive it without the loop.
function TTWF.poll()
  if not reaper.JS_Window_GetRect then
    return
  end
  local now = reaper.time_precise()
  if now - last_poll_time < POLL_INTERVAL then
    return
  end
  last_poll_time = now

  if now - last_scan_time >= SCAN_INTERVAL then
    scan_project()
    last_scan_time = now
  end

  local heartbeat_due = advance_heartbeat(now)
  local requests = collect_requests(heartbeat_due)
  if #requests == 0 then
    return
  end

  -- Window handles can be up to a second old: a window may have closed, or
  -- it was floated just before the click. Refresh them before resizing.
  if last_scan_time < now then
    scan_project()
    last_scan_time = now
  end
  for _, namespace in ipairs(requests) do
    resize_window(namespace, known_namespaces[namespace])
  end
end

if TTWF_TEST then
  return TTWF
end

-------------------------------------------------------------------------------
-- Running as an action
-------------------------------------------------------------------------------

local TITLE = "TT-WindowFit"
local STARTUP_MODULE_FILE = "TT-WindowFit-Startup.lua"

-- ExtState keys. Section and names are shared with other TT tools; keep them.
local EXT_SECTION = "TT"
local KEY_RUNNING = "TT_WindowFit_running"           -- "1" while a loop runs (not saved)
local KEY_RUNNING_TIME = "TT_WindowFit_running_t"    -- time of the last "still running" update
local KEY_STOP = "TT_WindowFit_stop"                 -- "1" asks the running loop to end
local KEY_COMMAND = "WindowFit_cmd"                  -- named command ID of this action
local KEY_NO_JS_TOLD = "WindowFit_nojs_told"         -- missing extension already reported at startup
local KEY_STARTUP_ASKED = "WindowFit_startup_asked"  -- startup question already asked

-- The loop refreshes KEY_RUNNING_TIME this often. An older time stamp means
-- the loop ended without clearing KEY_RUNNING, for example after a crash.
local ALIVE_UPDATE_INTERVAL = 0.5
local ALIVE_TIMEOUT = 2.0

local MAIN_SECTION = 0
local MB_OK = 0
local MB_YESNO = 4
local IDYES = 6
-- set_action_options flag 1: starting the action again terminates the running
-- instance without a question (atexit then cleans up).
local ACTION_OPTION_TERMINATE_ON_RELAUNCH = 1

local MISSING_JS_MESSAGE = "TT-WindowFit needs the extension js_ReaScriptAPI.\n\n"
  .. "Install it with ReaPack: Extensions > ReaPack > Browse packages > search 'js_ReaScriptAPI' > Install, "
  .. "then restart REAPER and run this action again.\n\n"
  .. "Without it the plug-ins still work; the window just does not follow the zoom buttons."

local STARTUP_QUESTION = "Start TT-WindowFit automatically with REAPER?\n\n"
  .. "This adds a clearly marked block to Scripts/__startup.lua. A backup of the file is made first, "
  .. "and nothing else in it is changed.\n\n"
  .. "To undo this later, delete the block from that file (or use the startup option in TT-Reapermanager)."

-- Path of this file. The action context cannot be used for it: when the startup
-- block or another script loads this file, the context belongs to that caller.
local this_file = debug.getinfo(1, "S").source:gsub("^@", "")
local this_dir = (this_file:gsub("\\", "/")):match("^(.*)/[^/]*$") or ""

local function same_path(path_a, path_b)
  local normalized_a = path_a:gsub("\\", "/"):lower()
  local normalized_b = path_b:gsub("\\", "/"):lower()
  return normalized_a == normalized_b
end

local _, action_file, action_section, action_command = reaper.get_action_context()
local started_as_action = not started_by_startup_block
  and action_file ~= nil
  and same_path(action_file, this_file)
  and action_command ~= nil
  and action_command > 0

local own_section = nil
local own_command = nil

-- Finds this action's command ID for the toolbar toggle. When started as an
-- action, the ID is also stored, because a run from the startup block has no
-- action context of its own.
local function find_own_command()
  if started_as_action then
    local named_id = reaper.ReverseNamedCommandLookup(action_command) or ""
    reaper.SetExtState(EXT_SECTION, KEY_COMMAND, named_id, true)
    return action_section, action_command
  end
  local named_id = reaper.GetExtState(EXT_SECTION, KEY_COMMAND)
  if named_id == "" then
    return nil
  end
  local bare_id = named_id:gsub("^_", "")
  local command = reaper.NamedCommandLookup("_" .. bare_id)
  if not command or command == 0 then
    return nil
  end
  return MAIN_SECTION, command
end

local function set_toggle_state(state)
  if not own_command then
    return
  end
  reaper.SetToggleCommandState(own_section, own_command, state)
  reaper.RefreshToolbar2(own_section, own_command)
end

local function report_missing_js_extension()
  if started_by_startup_block then
    -- Tell once, not at every start of REAPER.
    if reaper.GetExtState(EXT_SECTION, KEY_NO_JS_TOLD) == "1" then
      return
    end
    reaper.SetExtState(EXT_SECTION, KEY_NO_JS_TOLD, "1", true)
  end
  reaper.ShowMessageBox(MISSING_JS_MESSAGE, TITLE, MB_OK)
end

local function is_another_instance_running()
  if reaper.GetExtState(EXT_SECTION, KEY_RUNNING) ~= "1" then
    return false
  end
  local alive_time = tonumber(reaper.GetExtState(EXT_SECTION, KEY_RUNNING_TIME)) or 0
  return reaper.time_precise() - alive_time < ALIVE_TIMEOUT
end

-- Asks once, on a manual start, whether the helper should start with REAPER.
-- Only "Yes" changes __startup.lua.
local function offer_startup_block()
  if reaper.GetExtState(EXT_SECTION, KEY_STARTUP_ASKED) == "1" or this_dir == "" then
    return
  end
  local loaded, startup = pcall(dofile, this_dir .. "/" .. STARTUP_MODULE_FILE)
  if not loaded or type(startup) ~= "table" or startup.is_installed() then
    return
  end
  reaper.SetExtState(EXT_SECTION, KEY_STARTUP_ASKED, "1", true)
  if reaper.ShowMessageBox(STARTUP_QUESTION, TITLE, MB_YESNO) ~= IDYES then
    return
  end
  local ok, err = startup.install(this_file)
  if not ok then
    reaper.ShowMessageBox("Could not write __startup.lua: " .. tostring(err), TITLE, MB_OK)
  end
end

local function shut_down()
  reaper.SetExtState(EXT_SECTION, KEY_RUNNING, "0", false)
  set_toggle_state(0)
end

local last_alive_update = -math.huge

local function main_loop()
  if reaper.GetExtState(EXT_SECTION, KEY_STOP) == "1" then
    shut_down()
    return
  end
  local now = reaper.time_precise()
  if now - last_alive_update >= ALIVE_UPDATE_INTERVAL then
    last_alive_update = now
    reaper.SetExtState(EXT_SECTION, KEY_RUNNING, "1", false)
    reaper.SetExtState(EXT_SECTION, KEY_RUNNING_TIME, tostring(now), false)
  end
  TTWF.poll()
  reaper.defer(main_loop)
end

if started_as_action and reaper.set_action_options then
  reaper.set_action_options(ACTION_OPTION_TERMINATE_ON_RELAUNCH)
end

if not reaper.JS_Window_GetRect then
  report_missing_js_extension()
  return
end

-- Starting the action while the helper runs means "stop". The stop goes through
-- ExtState because the running loop may come from the startup block, which
-- REAPER does not treat as an instance of this action.
if is_another_instance_running() then
  if not started_by_startup_block then
    reaper.SetExtState(EXT_SECTION, KEY_STOP, "1", false)
  end
  return
end
reaper.SetExtState(EXT_SECTION, KEY_STOP, "0", false)

if not started_by_startup_block then
  offer_startup_block()
end

own_section, own_command = find_own_command()
set_toggle_state(1)
reaper.atexit(shut_down)
main_loop()
