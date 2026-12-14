# TT-WindowFit for JSFX developers

TT-WindowFit is an optional REAPER action. Your JSFX decides how to draw its UI and can ask the action to resize its **floating** window. There is no TT theme import, no dependency on TT-Reapermanager, and no need to change your DSP. Installing and using your effect must not require this helper.

Source and packages: https://github.com/timtechlor/reapack-TimTechlor

## Try it in an empty REAPER project

1. Install `js_ReaScriptAPI` via ReaPack, then restart REAPER. Install the **TT-WindowFit** package. For a private test, put the two Lua files beside each other under REAPER's resource-directory `Scripts/`, and use **Actions → Show action list → New action → Load ReaScript** to register **TT-WindowFit.lua** only.
2. Run **TT-WindowFit** in the Action List. You can answer **No** to start with REAPER: it still runs for this session. Running the action again stops it. If you say **Yes**, the helper adds its own marked block to `Scripts/__startup.lua` (after saving a backup of that file); remove that block (or use TT-Reapermanager's startup option if you have it) before uninstalling.
3. Copy [examples/windowfit-minimal.jsfx](examples/windowfit-minimal.jsfx) under the resource-directory `Effects/`. Load it as a top-level track FX in a scratch project and float its window. Use **Small** and **Large** after it reads **WindowFit active**. The requested content area is 320 × 150 or 520 × 240, with one extra pixel on each axis. The host can constrain the result.
4. Stop the action and wait about 1.5 seconds after the last heartbeat change. The two buttons still change the selection, and you can still resize manually; no window request is sent. The demo has no audio or MIDI processing.

## Protocol 1

In the header of the **main JSFX file** (before `@init` or any other section):

```text
options:gmem=YourVendor_YourEffect
// @windowfit 1 5190
```

Add the `gmem=` token to an existing `options:` line if applicable, rather than adding a second namespace. Use a unique namespace per effect type and matching capitalization, not a shared vendor-wide namespace. For portability use ASCII letters, digits and underscores, beginning with a letter. Reserve each of the four cells below. The base is a decimal integer from **0 through 1,048,529** inclusive; 5190 is only an example. Keep the header value and the value your EEL code uses identical. Put the marker after the options line, outside your ReaPack metadata block. It is a WindowFit comment, not a ReaPack tag.

The opt-in line must be written exactly as shown: `//`, one space, `@windowfit 1`, one space, the base. The helper ignores the opt-in (rather than guessing) if the header contains a second `@windowfit` line, a second `gmem=` token, a block comment whose closing `*/` is followed by more text on the same line, or a `/*` in the middle of a line that is not a `//` comment.

| Cell | Writer | Meaning |
|---|---|---|
| `base + 38` | JSFX | Signed whole-pixel width **delta**, e.g. `ceil(target_w) + 1 - gfx_w`. |
| `base + 39` | JSFX | Signed whole-pixel height **delta**, calculated the same way. |
| `base + 45` | JSFX | Change token. Publish **after** both deltas on an explicit UI action. Use a nonnegative integer (the example increments modulo 1,000,000). Do not reset the shared cell from `@init`. |
| `base + 46` | Helper | Heartbeat, nominally every 0.4 seconds; values cycle from 1 to 1,000,000. Watch for a **change**, not a particular value. Treat it as inactive after about 1.5 seconds without change. Never write to this cell. |

A zero delta means unchanged on that axis, subject to the helper's actual window clamp. Negative values ask it to shrink. Derive deltas from a modest positive target size and a valid `gfx_w`/`gfx_h`, and never write every frame. The helper rounds deltas to whole pixels and ignores a request whose deltas are not finite or larger than 100,000 pixels. It adds the deltas to the current **outer** window rectangle; it does not treat the values as absolute sizes. Where the viewport API returns a valid work area, it clamps and repositions to fit that area, with a nominal floor of 120 × 90 outer pixels. If viewport detection is unavailable, the floor still applies, but monitor clamping does not. Draw for the actual `gfx_w`/`gfx_h`, including after manual resize or a monitor/DPI change. Do not rely on an exact host window size.

The helper scans the project about once per second and checks for requests at most once per 80 ms. When a request arrives it scans again before resizing, so a window floated just before the click is found and a closed window is not used. When it first sees a namespace (or sees it again after the effect was removed), it records the current token rather than applying a pre-existing request. A request made while no window of that namespace floats, for example from an embedded FX chain view, is discarded; it does not resize a window floated later. Treat the four cells as a last-writer-wins mailbox, **not** an event queue or handshake. The heartbeat indicates that the helper sees a supported effect with this namespace, not that any particular instance is floating or a resize succeeded. There is no acknowledgment or per-instance ID.

**ExtState:** third-party JSFX do not read or write any ExtState. The helper privately uses section `TT`: transient `TT_WindowFit_running`, `TT_WindowFit_running_t`, `TT_WindowFit_stop`; persistent `WindowFit_cmd`, `WindowFit_nojs_told`, `WindowFit_startup_asked`. These keys are not a public API.

## Package your own effect

Keep one shared action installation. Do not bundle another copy of the action inside your own JSFX package. ReaPack `@provides` lists files in your package, not separately installable dependencies. Suggested text in the description (`@about`) of your JSFX, using the metadata comment style of your package:

```text
Optional: automatic floating-window resize requires TT-WindowFit with
protocol-1 support and js_ReaScriptAPI. Install the helper separately and
run it from REAPER's Action List. Manual resizing and audio/MIDI features
work without it.
```

The WindowFit runtime itself is just the action plus its adjacent startup module. The README, license and example are developer materials, not extra REAPER actions. Add the example to your test profile, not to the runtime package.

## Limits and host smoke test

- Supported lookup: top-level track/master FX and input/monitor FX in the current project; only floating windows are resized. No take FX, docked or embedded views, or FX inside containers. The action does not open a window for you.
- Same-effect instances share a namespace. If several matching windows float, the helper selects one under the mouse, otherwise the foreground match, otherwise the first match. Test with one floating copy when you need deterministic targeting. Separate effects must not reuse a namespace, even with different bases. Only share the namespace with cooperating code: apart from the delta check above, the helper does not validate shared-memory writes.
- Start the helper, allow at least one scan and a heartbeat change, click **Large** once and check resize and telltale status. Click **Small**, move the floating window near the edge of a second display, and repeat. Stop the action and confirm manual resizing still works. Test an existing TT effect after updating the helper: the original `tth_view` discovery and legacy mailbox remain supported.
- Restart the action after changing the JSFX header, names or paths; discovery is cached for the whole run. When diagnosing an unrecognized effect, inspect the main `.jsfx` file, not just an imported library.

MIT for the WindowFit source; preserve attribution and the license notice when redistributing it. See [LICENSE](LICENSE). Questions and bug reports: https://github.com/timtechlor/reapack-TimTechlor/issues

References: [Cockos JSFX file format and gmem options](https://www.reaper.fm/sdk/js/js.php), [Cockos graphics API](https://www.reaper.fm/sdk/js/gfx.php), [Cockos ReaScript API](https://www.reaper.fm/sdk/reascript/reascripthelp.html), [ReaPack package metadata](https://github.com/cfillion/reapack-index/wiki/Packaging-Documentation).
