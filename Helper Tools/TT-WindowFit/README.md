# TT-WindowFit

A free helper script for REAPER.

TimTechlor plug-ins can scale their UI, but REAPER does not resize the floating window for them. TT-WindowFit does.

Your plug-ins work without it. You then resize the window by hand.

## Requirements

- REAPER
- [TT-REAPERMANAGER](https://timtechlor.de/reapermanager/) or [ReaPack](https://reapack.com)

- js_ReaScriptAPI (install it with TT-REAPERMANAGER or ReaPack)

## Install

**Recommended: [TT-REAPERMANAGER](https://timtechlor.de/reapermanager/)**

1. Download and start TT-REAPERMANAGER (free, Windows, macOS, Linux).
2. Open **Tim Techlor's Scripts** on the left and find **TT-WindowFit**. The repository is built in, there is no address to enter.
3. Close REAPER, click **Install**, then **Apply plan**. REAPER must stay closed while the plan runs.

Later updates: **Update all**.

### Plan B: ReaPack inside REAPER

1. Install ReaPack and restart REAPER.
2. **Extensions > ReaPack > Browse packages**. Search `js_ReaScriptAPI`, right-click, **Install**, **Apply**.
3. **Extensions > ReaPack > Import repositories**. Paste this URL:
   `https://github.com/timtechlor/reapack-TimTechlor/raw/main/index.xml`
4. **Extensions > ReaPack > Browse packages**. Search `TT-WindowFit`, right-click, **Install**, **Apply**.
5. Restart REAPER.

## First run

Open **Actions > Show action list**, search `TT-WindowFit` and run it.

On the first run it asks: **Start TT-WindowFit automatically with REAPER?**

- **Yes:** it adds a marked block to `Scripts/__startup.lua`. An existing file is backed up first.
- **No:** it runs until you stop it or close REAPER.

The question comes only once. To get it again: close REAPER, open `reaper-extstate.ini` in the REAPER resource folder, delete the line `WindowFit_startup_asked=1` under `[TT]`, then start REAPER and run TT-WindowFit.

## Daily use

Float the plug-in window and open **OPTIONS** in the plug-in.

| Item | Meaning |
|---|---|
| **FIT HELPER: ON / OFF** | Status only. ON means the helper is running and has found this plug-in. |
| **AUTO FIT ON** | Drag the window edge and the UI scales with it. Pick a UI SIZE and the window resizes to match (needs the helper). |
| **AUTO FIT OFF** | UI SIZE changes the UI only. The window stays as it is. |
| **UI SIZE** | The zoom of the plug-in UI. |

AUTO FIT is set per plug-in instance and saved with the project.

The window is kept inside the screen's work area, so it can move a little or end up smaller than asked.

## Stop

Run the **TT-WindowFit** action again. On REAPER older than 7.03, REAPER may ask what to do with the running script: choose to terminate it.

With automatic start on, it starts again the next time you open REAPER.

## Uninstall

1. Stop the helper.
2. If you chose automatic start: open `Scripts/__startup.lua` in the REAPER resource folder (**Options > Show REAPER resource path**). Delete everything from the line `-- >>> TT-WindowFit ...` to the line `-- <<< TT-WindowFit <<<`, including both lines.
3. **Extensions > ReaPack > Browse packages**. Right-click TT-WindowFit, **Uninstall**, **Apply**.

Backup files named `__startup.lua.bak-ttwf-...` stay in `Scripts/`. You can delete them.

## Troubleshooting

| Problem | What to do |
|---|---|
| Message "needs the extension js_ReaScriptAPI" | Install it with TT-REAPERMANAGER (or ReaPack), restart REAPER, run TT-WindowFit again. |
| FIT HELPER: OFF | Run TT-WindowFit. Wait two seconds. |
| ON, but the window does not resize | Float the window. Set AUTO FIT ON. Pick the UI SIZE again. |
| First click after loading a plug-in does nothing | Wait a second and pick the size again. |
| The wrong window resizes | Several copies are floating. Keep the mouse over the one you mean, or float only one. |
| The window is too small for the UI | The screen limits it. Pick a smaller UI SIZE. |
| "Could not write __startup.lua" | Check that the file is writable. If the message says the block is incomplete, delete the leftover marker line. |

## Limits

- Floating windows of track FX and master FX only (input and monitoring FX included).
- No docked windows, no FX chain window, no take FX, no FX inside containers.
- Only the current project.
- It does not open windows for you.

## Developers

Your own JSFX can use TT-WindowFit. See [README-DEVELOPERS.md](README-DEVELOPERS.md) and [examples/windowfit-minimal.jsfx](examples/windowfit-minimal.jsfx).

## Keep it free

TT-WindowFit is free. If it helps you, you can leave a tip:

- https://paypal.me/timtechlor
- https://shop.electronicanarchy.de/product/acid-season-tip

License: MIT, see [LICENSE](LICENSE).
