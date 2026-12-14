-- @noindex

-- Optional startup support for TT-WindowFit.
--
-- REAPER runs Scripts/__startup.lua when it starts. This module adds or removes
-- one marked block in that file; the block loads TT-WindowFit.lua with the
-- global TTWF_STARTUP set, so the action starts without asking anything.
-- TT-Reapermanager writes the same markers and the same block text byte for
-- byte, so neither may change.
--
-- Safety rules:
--   * Text outside the block is never changed.
--   * Before every change the old file is saved as
--     __startup.lua.bak-ttwf-YYYYMMDD-HHMMSS (plus "-2", "-3", ... if that name exists).
--   * A file with only one of the two markers is left alone and reported as an error.
--
-- File functions: is_installed(), install(script_path), remove(), startup_file().
-- Text functions (no file access): build_block(script_path), find_block(text),
-- has_block(text), apply(text, script_path), strip(text).

local S = {}

S.BEGIN = "-- >>> TT-WindowFit (managed by TimTechlor, do not edit) >>>"
S.END   = "-- <<< TT-WindowFit <<<"

local BROKEN_BLOCK_ERROR = "incomplete TT-WindowFit block in __startup.lua (missing marker)"

-- Returns the complete block for the given action path. The loader is a single
-- line on purpose: it must match the block other tools write. pcall keeps an
-- error in the action from stopping the rest of __startup.lua.
function S.build_block(script_path)
  local portable_path = script_path:gsub("\\", "/")
  local loader_line = "do local f = loadfile(" .. string.format("%q", portable_path) .. ")"
    .. " if f then TTWF_STARTUP = true pcall(f) TTWF_STARTUP = nil end end"
  return S.BEGIN .. "\n" .. loader_line .. "\n" .. S.END .. "\n"
end

-- Returns the first and last character position of the block, including the
-- line break after the end marker. Returns nil when there is no block, and
-- nil, "broken" when only one marker is present or the end comes first.
function S.find_block(text)
  local block_start = text:find(S.BEGIN, 1, true)
  local end_marker_start, end_marker_stop = text:find(S.END, 1, true)
  if block_start and end_marker_start and end_marker_start > block_start then
    local block_stop = end_marker_stop
    local line_break = text:match("^\r?\n", block_stop + 1)
    if line_break then
      block_stop = block_stop + #line_break
    end
    return block_start, block_stop
  end
  if block_start or end_marker_start then
    return nil, "broken"
  end
  return nil
end

function S.has_block(text)
  local block_start = S.find_block(text)
  return block_start ~= nil
end

-- Inserts the block, or replaces an existing one (for example after the action
-- moved). Returns the new text, or nil and an error message.
function S.apply(text, script_path)
  local block = S.build_block(script_path)
  local block_start, block_stop = S.find_block(text)
  if block_start then
    return text:sub(1, block_start - 1) .. block .. text:sub(block_stop + 1)
  end
  if block_stop == "broken" then
    return nil, BROKEN_BLOCK_ERROR
  end
  if text == "" then
    return block
  end
  -- Append after one empty line, so the block stands apart from the user's code.
  local separator = "\n"
  if not text:match("\n$") then
    separator = "\n\n"
  end
  return text .. separator .. block
end

-- Removes the block. Returns the new text (unchanged when there is no block),
-- or nil and an error message.
function S.strip(text)
  local block_start, block_stop = S.find_block(text)
  if not block_start then
    if block_stop == "broken" then
      return nil, BROKEN_BLOCK_ERROR
    end
    return text
  end
  local before = text:sub(1, block_start - 1)
  local after = text:sub(block_stop + 1)
  -- apply() put an empty line before an appended block; take it away again,
  -- so that repeated install and remove do not pile up empty lines.
  if after == "" and before:match("\n\r?\n$") then
    before = before:gsub("\r?\n$", "")
  end
  return before .. after
end

local function read_file(path)
  local file = io.open(path, "rb")
  if not file then
    return nil
  end
  local content = file:read("*a")
  file:close()
  return content
end

local function write_file(path, content)
  local file, open_error = io.open(path, "wb")
  if not file then
    return nil, open_error
  end
  local written, write_error = file:write(content)
  local closed, close_error = file:close()
  if not written then
    return nil, write_error
  end
  if not closed then
    return nil, close_error
  end
  return true
end

local function file_exists(path)
  local file = io.open(path, "rb")
  if not file then
    return false
  end
  file:close()
  return true
end

-- Two changes within the same second (install, then remove) must not
-- overwrite the first backup, which holds the state before the block.
local function new_backup_path(path)
  local stem = path .. ".bak-ttwf-" .. os.date("%Y%m%d-%H%M%S")
  local candidate = stem
  local counter = 1
  while file_exists(candidate) do
    counter = counter + 1
    candidate = stem .. "-" .. counter
  end
  return candidate
end

local function save_with_backup(path, old_content, new_content)
  if old_content then
    local backup_ok, backup_error = write_file(new_backup_path(path), old_content)
    if not backup_ok then
      return nil, "Backup failed: " .. tostring(backup_error)
    end
  end
  local write_ok, write_error = write_file(path, new_content)
  if not write_ok then
    return nil, "Write failed: " .. tostring(write_error)
  end
  return true
end

function S.startup_file()
  return reaper.GetResourcePath() .. "/Scripts/__startup.lua"
end

function S.is_installed()
  local content = read_file(S.startup_file())
  return content ~= nil and S.has_block(content)
end

-- Adds or updates the block. Returns true, or nil and an error message.
function S.install(script_path)
  local path = S.startup_file()
  local old_content = read_file(path)
  local new_content, err = S.apply(old_content or "", script_path)
  if not new_content then
    return nil, err
  end
  if new_content == old_content then
    return true
  end
  return save_with_backup(path, old_content, new_content)
end

-- Removes the block. Returns true, or nil and an error message.
function S.remove()
  local path = S.startup_file()
  local old_content = read_file(path)
  if not old_content then
    return true
  end
  local new_content, err = S.strip(old_content)
  if not new_content then
    return nil, err
  end
  if new_content == old_content then
    return true
  end
  return save_with_backup(path, old_content, new_content)
end

return S
