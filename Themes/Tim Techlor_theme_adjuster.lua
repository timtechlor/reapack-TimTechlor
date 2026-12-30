-- @description Tim Techlor Theme Adjuster
-- @version 1.1.2
-- @author Tim Techlor
-- @about
--   Opens the Tim Techlor Theme Adjuster: from the action list, by a click on the TIM TECHLOR wordmark in the
--   transport, and from Options > Themes > Theme Adjuster / Color Controls.
--   REAPER starts the menu entry only from Scripts/Cockos. The adjuster puts a copy of this file there the first
--   time it opens; from then on the menu works too. The window itself is TT_ThemeAdjuster.lua.
-- @changelog
--   1.1.2 Fixed: with a ReaPack or TT-REAPERMANAGER install, the wordmark and the theme menu did not open the adjuster.
--   1.1.1 Version follows the theme. No changes to the menu entry.
--   1.1.0 Version follows the theme. Also opens from a click on the TIM TECHLOR wordmark in the transport.
--   1.0.3 Version follows the theme. No changes to the menu entry.
--   1.0.2 Version follows the theme. No changes to the menu entry.
--   1.0.1 Version follows the theme. No changes to the menu entry.
--   1.0.0 Menu entry for the Tim Techlor theme. Runs TT_ThemeAdjuster.lua.

local R = reaper
local VERSION = "1.1.2"
local sep = package.config:sub(1, 1)

local function dirname(p)
  return (p or ""):gsub("^@", ""):match("^(.*[/\\])") or ""
end

local here = dirname(debug.getinfo(1, "S").source)
local res = (R.GetResourcePath and R.GetResourcePath()) or ""
local cands = { here .. "TT_ThemeAdjuster.lua" }
if res ~= "" then
  -- ReaPack folder first: an older copy unzipped by hand may still sit in Scripts/TimTechlor
  for _, d in ipairs({ "TimTechlor ReaScripts" .. sep .. "Themes", "TimTechlor" .. sep .. "Themes", "TimTechlor" }) do
    cands[#cands + 1] = res .. sep .. "Scripts" .. sep .. d .. sep .. "TT_ThemeAdjuster.lua"
  end
end

local target
for _, p in ipairs(cands) do
  local f = io.open(p, "rb")
  if f then f:close(); target = p; break end
end

if not target then
  local expect = (res ~= "" and (res .. sep) or "") .. "Scripts" .. sep .. "TimTechlor ReaScripts" .. sep .. "Themes" .. sep .. "TT_ThemeAdjuster.lua"
  R.MB("The Tim Techlor Theme Adjuster was not found.\n\nExpected:\n" .. expect
    .. "\n\nReinstall the theme with ReaPack or TT-REAPERMANAGER, or copy the Scripts folder from the theme package into the REAPER resource path.",
    "Tim Techlor", 0)
  return
end

local ok, err = pcall(dofile, target)
if not ok then
  R.ShowConsoleMsg("Tim Techlor Theme Adjuster: " .. tostring(err) .. "\n")
  R.MB(tostring(err), "Tim Techlor Theme Adjuster", 0)
end
