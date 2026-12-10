-- ============================================================
-- TT-DRUMCLUTCH Service
-- TimTechlor / TT-DRUMCLUTCH Sampler
--
-- Windowless helper for the < > buttons (previous/next sample) on the front panel of TT-DRUMCLUTCH. A JSFX cannot read
-- folders; this script does it for the front panel: it finds the neighbouring sample in the folder of the current sample and sends it to the
-- instance. Run it once (Actions -> Load ReaScript -> Run); it stays in the background until you stop it
-- (Actions -> "Terminate instances") or close REAPER. If you use the sample browser with its window you do not need this script:
-- "TT-DRUMCLUTCH Sample Browser" serves the < > buttons as well.
-- ============================================================
TTPB_HEADLESS = true
local me = ((debug.getinfo(1, "S").source or ""):sub(2):gsub("\\", "/")):match("^(.*)/") or "."
dofile(me .. "/TT-DRUMCLUTCH Sample Browser.lua")
TTPB_HEADLESS = nil
