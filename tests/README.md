# x-mode tests

Five layers:


- **`lint/`** (via `lint.sh`) — `qmllint` over `quickshell/x-mode/*.qml`. The
  Quickshell/qs.* modules are not on the lint import path, so their "not found"
  warnings are expected; only real errors fail.
- **`harness_test.sh`** — the suite's own helpers, in a plain shell with no nest.
  `wait_until` has to be *text*: `wait_until 5 [ "$(f)" = 1 ]` expands the
  substitution once, before the first check, so it waits for nothing and a step
  that took a moment longer reads as a flake. The test pins that a quoted
  condition is re-evaluated on every poll, and that one which never holds still
  gives up on time.
- **`unit/`** — pure Lua, no compositor: the parsing modules in `hypr/x-mode/`
  (settings, theme, MRU, the Super-as-Ctrl plan, the macOS text-chord table)
  plus one test that loads the
  whole config against a stub `hl` to check it survives Omarchy's keybindings
  scan. Geometry has no unit layer on purpose: it is the plugin's (`Snap::`),
  and the nest covers it. The runner gives every test a throwaway `HOME` and
  `$X_MODE_STATE`, so a test that loads the config cannot reach the session's
  files.
- **`qml/`** — pure JS, no compositor: the shell plugin's shared logic in
  `quickshell/x-mode/logic.js`, run with `qmltestrunner` offscreen.
- **`nest/`** — scenarios in a nested Hyprland: a window inside the real session
  running the repo's `x-mode.lua` and the freshly built plugin, with its own
  `$X_MODE_STATE`, so nothing here touches the live session or
  `~/.local/state`.

## Run

```sh
bash tests/run.sh       # lint, harness, unit, qml, then nest
tests/nest/run.sh       # nest only
bash tests/unit/run.sh  # pure lua only
bash tests/qml/run.sh   # pure JS only
bash tests/harness_test.sh   # the wait helpers only
```

In an agent session these are started detached and checked with a short command
rather than waited for -- see the section in `../AGENTS.md`, and `tests/async.sh`,
which keeps one log per label:

```sh
bash tests/async.sh run suite bash tests/run.sh
bash tests/async.sh status suite
```

Every finished run is also appended to a history outside the nest state
(`~/.local/state/x-mode-tests/history.jsonl`, overridable with
`X_MODE_TEST_HISTORY`), one line per run with the first-pass result of every
scenario, so a failure the funnel re-ran and then passed is still visible:

```sh
bash tests/async.sh history     # runs, consecutive greens, quarantine
bash tests/async.sh gate 2      # exit 0 only if the last two runs were green
```

`gate` is what makes "the suite does not fail on its own" checkable: one green run
says it can pass, two in a row says it does not fail by itself. The quarantine
lists every scenario that has ever failed and later passed, with how often — it is
a report, never an exclusion: nothing is taken out of a run or out of the gate
because it is on the list.

The `run` records the command's actual exit in `<log>.exit` and atomically
publishes `<log>.status`: the same text `status` prints, the exit, log path and
`session:` stamp. `.pi/extensions/test-status.ts` records matching-session
receipts in the conversation. Confirmed green (finished, exit 0, recognized
success summary, at least one reported check, zero FAIL/WARN/NOT RUN) does not
start a model turn. Red or incomplete evidence does; another session's run never
does. No model is needed to execute, wait for, or announce a green test run.

`test_status_test.sh` runs the watcher's Node tests without a model or compositor:
green/red/unknown routing, session isolation, duplicate suppression and the real
detached runner's exit evidence. Node must support native TypeScript stripping
(Node 22.18+); the wrapper emits suite-format verdicts so Node failures are counted.

Nest scenarios can be picked by name, whole or in part:

```sh
tests/nest/run.sh pointer                    # just the pointer tool's own test
tests/nest/run.sh integration/no_gaps snap   # several
tests/nest/run.sh close                      # anything whose name matches
```

A scenario's output is printed whether it passes or fails: a note it wants to
make, or a message from a tool it ran, is exactly what swallowing would hide.

`nest_clean()` runs between files, so a selected scenario is as isolated as it
is in a full run. The run starts one nest per worker (`NEST_JOBS`, default 3;
`NEST_JOBS=1` keeps a single nest). `NEST_WORKSPACE=4` maps those windows on
workspace 4 and leaves the view where it is. The workspace has to be the one
on screen: a window whose workspace is not visible is suspended, and the nest
stops committing. With a number set, the windows are not pinned, because a
pinned window is drawn on every workspace. A scenario that fails is reported once. The nest does not retry it.
`tests/auto.sh` runs the whole suite and, only when that is red, shrinks the
nest failures: the failed names together, then each name that fails again by
itself. A pass at either step is left alone. The original output stays in
`<receipt>.suite`; the receipt lists only what is still red. A warning, a
NOT RUN line, or a failure without a scenario name stays red. Start that with
`bash tests/async.sh run suite bash tests/auto.sh`.

The nest is a window on this desktop. Its class is `aquamarine` (the wayland
backend's app id). The pack keeps that class, and `Hyprland`, out of same-app
groups, so several nests stay separate windows. A runtime window rule on that
class keeps a nest from taking focus when it appears, and pins it. A covered
window on this workspace gets no frames: the unfocused-render timer skips any
window whose workspace is visible, so a nest that ends up under another app
never finishes starting. The pin keeps it above the rest of the desktop. A
1px corner layer commits ten times a second as a backstop for a nest something
else has still covered; the layer goes away with the rule. A click on the
titlebar focuses that nest. A nest that maps later does not hand focus back.
The windows are staggered by a titlebar each, so the click lands on the one it
is aimed at. The runner removes the rule when it exits. A screenshot reapplies
the rule while grim is waiting, which is what produces the frame grim is
blocked on.

Each nest has its own runtime directory, `/tmp/xmn-<slot>`. The name is that
short on purpose: Hyprland's event socket path has to fit in 107 bytes, and
the dock connects to that socket.
That is where its Hyprland socket, the x-mode state file and the command files
the pack writes for the switcher and the snap preview all land. It has to be
short (a unix socket path tops out around 108 bytes, and
`$XDG_RUNTIME_DIR/hypr/<signature>/.socket.sock` under `tests/.nest` runs past
that) and it has to be separate: with the real one, a keypress or a drag in the
nest would write the command files the shell of the session being used reads, and
an overlay would flash on the desktop the user is sitting in front of. Because
the directory is not the test's own, anything that connects to the nest needs
`nest_display` (the absolute socket path) rather than a bare socket name.

The nest layer builds `hyprbars` first (incrementally) and needs a running
Hyprland session (for the nest) plus the hyprpm headers. Between files it
closes the windows and restores a clean `settings.json`, and a fresh run starts
from an empty state dir: a test that fails midway otherwise leaves settings
behind that change how the next one lays out windows.

Requirements: `hyprpm` headers (`hyprpm update`), `quickshell`/`qs` (the fake top
bar and the dock), a terminal to open test windows (`foot`, `kitty`), and Qt's
`qmllint` / `qmltestrunner` (in `/usr/lib/qt6/bin`). The input tools need
`wayland-scanner` and the `wayland-client` headers, plus `xkbcommon` for the
keyboard and `wayland-protocols` (the xdg-shell XML) for the dialog helper. The
one pixels test needs `grim` and ImageMagick's `compare` (`magick`).

## Scenarios

| file | checks |
|---|---|
| `snap_test.sh` | halves keep the bar/gap/border inset and do not overlap |
| `group_test.sh` | a same-app window joins; the tabbar grows the chrome without pushing the visual top |
| `topbar_test.sh` | with the bar gone (shell restart) a snap still clears where it was |
| `nogaps_test.sh` | the panel's file + reload zeroes the gaps and re-lays the snapped windows; the pack returns the desktop's own gaps when the option goes off and when x-mode goes off, and Omarchy's own gaps toggle (`⇧⌘⌫`) is not bound |
| `focus_test.sh` | the focused window ends up topmost, including after a same-app window joins |
| `pointer_test.sh` | a titlebar drag moves the window through the drag session, and a click does not |
| `qml_test.sh` | the plugin loads in a real Quickshell (see below) |
| `integration/almost_maximize_key_test.sh` | Super+Alt+A is most of the workarea, not all of it |
| `integration/alt_tab_no_resize_test.sh` | Alt+Tab leaves the geometry alone |
| `integration/alt_tab_switches_group_tab_test.sh` | Alt+Tab and Alt+Shift+Tab move through a group's tabs |
| `integration/always_tabbar_single_tab_test.sh` | alwaysTabbar pushes a lone window down by the tabbar |
| `integration/compact_tabs_layout_test.sh` | compact tabs stay one row, cap at 240px, leftover drags the window |
| `integration/compact_tabs_per_app_test.sh` | a per-app compactTabs rule, including alwaysTabbar and shrinking tabs |
| `integration/arrange_counts_group_once_test.sh` | a group of tabs takes one half, not two |
| `integration/arrange_fades_test.sh` | the arrange fades the windows out first and reveals them at full opacity |
| `integration/arrange_tiling_to_tabs_test.sh` | five tiled windows all fade, gather into tabs and come back together |
| `integration/arrange_keeps_workspaces_test.sh` | the arrange arranges a window where it already is |
| `integration/chrome_off_drag_reaches_bar_test.sh` | without chrome the box reaches the bar |
| `integration/chrome_off_no_group_test.sh` | a chrome-off window is never grouped |
| `integration/ctrl_as_super_test.sh` | Super as Ctrl: the free Super+keys are bound, occupied ones and the flag being off are not |
| `integration/ctrl_as_super_shift_punct_test.sh` | punctuation takes a Shift variant too, and the bind fires: Cmd+Shift+\ reaches the app as Ctrl+Shift+\ |
| `integration/ctrl_click_test.sh` | Super+click (left/right/middle) is bound as Ctrl+click |
| `integration/steal_occupied_test.sh` | an occupied Super key stolen for one app is Ctrl+key there and the original action everywhere else (Super+Q, Super+Tab, Super+F) |
| `integration/ctrl_c_shift_test.sh` | Ctrl+C goes in shifted for the flagged app and stays plain for the rest |
| `integration/reopen_tab_test.sh` | Cmd+Shift+T is Ctrl+Shift+T once Shortcuts asks, and Super as Ctrl does not also bind it |
| `integration/client_fullscreen_not_pushed_test.sh` | a window the app made fullscreen is not re-clamped below the bar |
| `integration/ctrl_tab_switch_behavior_test.sh` | Ctrl+1..9 switch tabs once the option is on |
| `integration/ctrl_tab_switch_binds_test.sh` | Ctrl+1..9 binds are opt-in |
| `integration/switcher_keeps_super_tab_test.sh` | Super+Tab is the switcher for an app with Super as Ctrl too |
| `integration/dock_appears_test.sh` | the dock is a 40px card, centred, reserving nothing |
| `integration/dock_click_focuses_app_test.sh` | clicking an icon focuses and raises that app |
| `integration/dock_click_same_app_no_tab_switch_test.sh` | clicking the focused app's icon does not switch tabs |
| `integration/dock_click_switches_workspace_test.sh` | clicking an icon on another workspace moves there |
| `integration/dock_hides_when_x_mode_off_test.sh` | the dock follows the x-mode on/off flag |
| `integration/dock_inset_follows_card_test.sh` | the snap inset follows the dock card’s real width |
| `integration/dock_icon_layout_test.sh` | the icon layout the click helpers assume |
| `integration/dock_menu_focuses_other_workspace_test.sh` | a window row on another workspace moves there |
| `integration/dock_menu_hides_new_for_single_instance_test.sh` | a single-instance app gets no New row |
| `integration/dock_menu_lists_windows_test.sh` | the menu lists every window and a row focuses that one |
| `integration/dock_menu_pin_rebuilds_test.sh` | pinning a running app rebuilds the card and the dock stays alive |
| `integration/dock_menu_pin_writes_file_test.sh` | the menu's Pin row writes the class, and Unpin clears it |
| `integration/dock_menu_quit_closes_app_test.sh` | the menu's last row quits the app |
| `integration/dock_offset_follows_gaps_test.sh` | the dock's edge inset follows the gaps |
| `integration/dock_order_new_app_bottom_test.sh` | a new running app joins the bottom of the column, and a relaunch is new again |
| `integration/dock_pinned_drag_reorders_test.sh` | dragging an icon past its neighbour rewrites the pinned order |
| `integration/dock_pinned_first_test.sh` | a pinned app's icon comes before the running ones |
| `integration/dock_pinned_shown_when_not_running_test.sh` | a pinned app that is not running still gets an icon |
| `integration/dock_right_click_menu_test.sh` | a right-click opens the context menu layer |
| `integration/dock_snap_clears_dock_test.sh` | a right-snapped window stops before the dock |
| `integration/drag_follows_pointer_live_test.sh` | mid-drag the window follows and keeps its size |
| `integration/drag_out_of_zone_test.sh` | a snapped window dragged out of its zone keeps its size |
| `integration/drag_snap_survives_new_window_test.sh` | a window opening mid-drag does not steal the snap |
| `integration/drag_snap_zones_test.sh` | side strips give halves, the top strip maximizes, corners quarter |
| `integration/drag_down_then_focus_keeps_box_test.sh` | a dragged window keeps its drop when another window takes focus |
| `integration/drag_up_clamps_to_bar_test.sh` | dragging up leaves the chrome below the bar |
| `integration/capture_keys_test.sh` | the macOS capture keys run Omarchy's capture commands with the matching mode, and the window-move spelling of those digits is gone |
| `integration/text_chords_test.sh` | the macOS text chords: a tagged terminal gets readline's chord and everything else its toolkit's (the bytes the app received are read back) |
| `integration/arrow_keys_unbound_test.sh` | Cmd+arrows are the pack's text chords, not Omarchy's directional focus, and still do not move focus |
| `integration/follow_mouse_detached_test.sh` | follow_mouse stays 2 and a click focuses the window under the cursor |
| `integration/fullscreen_exit_restores_size_test.sh` | leaving fullscreen restores the floating box, not the fullscreen size |
| `integration/fullscreen_holds_others_under_test.sh` | a fullscreen window keeps the others under it |
| `integration/fullscreen_pinned_over_test.sh` | a pinned window stays above fullscreen and is raised |
| `integration/fullscreen_switcher_exits_test.sh` | Super+Tab leaves fullscreen once another app is selected |
| `integration/group_close_focus_test.sh` | closing the active tab keeps focus in the group, not on a foreign app |
| `integration/group_keys_unbound_test.sh` | Cmd+G and Cmd+Alt+G stay unbound and do not group a window |
| `integration/group_join_keeps_visual_top_test.sh` | joining a group pushes the box down instead of pinning it to the top |
| `integration/group_join_raises_test.sh` | a window joining a group raises it above another app |
| `integration/group_tab_switch_no_resize_test.sh` | switching tabs leaves the geometry alone |
| `integration/group_tabbar_click_stable_test.sh` | clicking the tabbar leaves geometry and z-order alone |
| `integration/install_arrange_halves_test.sh` | the arrange marker deals the open windows into halves once |
| `integration/join_same_app_focus_test.sh` | a new same-app window becomes the active tab, not a hidden one |
| `integration/lone_group_below_bar_test.sh` | a lone window turned into a group of one is pushed back below the bar |
| `integration/maximize_top_slop_test.sh` | the top band maximizes only inside the slop |
| `integration/maximize_via_two_bindings_test.sh` | Super+Alt+F and Ctrl+Alt+Up maximize alike |
| `integration/new_tab_appends_test.sh` | a new same-app window is the last tab, not the slot after the current one |
| `integration/new_window_below_topbar_test.sh` | a new window, lone or joining a group, lands below the bar |
| `integration/no_gaps_free_window_stays_test.sh` | No gaps re-lays out a snapped window and leaves a free one alone |
| `integration/no_gaps_keeps_border_test.sh` | No gaps keeps a 1px border on the xmode workspace and leaves the desktop gaps |
| `integration/no_gaps_xmode_only_test.sh` | No gaps pulls an xmode window to the edge and leaves dwindle its gaps |
| `integration/no_gaps_symmetric_insets_test.sh` | every inset changes with the gaps and every one comes back |
| `integration/open_window_keeps_existing_test.sh` | a window opening must not move the windows already placed |
| `integration/oversized_snap_anchors_test.sh` | a snap smaller than the client minimum keeps the snapped edge and overhangs |
| `integration/oversized_snap_cycle_test.sh` | a grown snap still cycles wider on the next press |
| `integration/oversized_window_test.sh` | a settled window grown to twice the monitor is fitted back inside it |
| `integration/resnap_after_reload_test.sh` | a snapped window keeps its zone across a reload |
| `integration/same_app_across_workspaces_no_group_test.sh` | a same-app window on another space is not a tab |
| `integration/scratchpad_keys_unbound_test.sh` | Cmd+S and Cmd+Alt+S stay unbound |
| `integration/select_all_test.sh` | Cmd+A reaches the app as Ctrl+A with a Russian group active, where Omarchy's name-based send fails |
| `integration/small_window_still_tabs_test.sh` | a 120x90 window is still a tab, not a popup |
| `integration/snap_cycle_chrome_off_keys_test.sh` | the cycle by key does not creep on a window without chrome |
| `integration/snap_cycle_chrome_off_test.sh` | re-snapping a window without chrome does not creep down |
| `integration/snap_cycle_thirds_test.sh` | Super+Alt+Left/Right cycle half, two thirds, a third |
| `integration/snap_geometry_stable_over_cursor_test.sh` | a snapped window does not move under a still cursor |
| `integration/snap_half_flags_test.sh` | x_mode_snap_top_half turns the strip's top into a top half |
| `integration/snap_hotkeys_maximize_restore_test.sh` | Super+Alt+F fills the workarea and Ctrl+Alt+Down restores |
| `integration/snap_hotkeys_quarters_test.sh` | Ctrl+Alt+U/I/J/K give the four quarters |
| `integration/snap_no_chrome_reaches_bar_test.sh` | without chrome a snap reaches the bar, not the titlebar inset |
| `integration/snap_preview_layer_test.sh` | the preview layer is up inside a zone while dragging and gone outside |
| `integration/snap_ungrouped_full_geometry_test.sh` | snapping one window keeps the client and makes no group |
| `integration/snap_zone_tolerance_reload_test.sh` | a vertically shifted window is put back in its zone |
| `integration/super_q_closes_app_test.sh` | Super+Q closes every tab of the app and nothing else |
| `integration/super_q_single_window_test.sh` | Super+Q on an ungrouped window closes just it |
| `integration/super_w_closes_window_test.sh` | Super+W closes the window and keeps the focus in the group |
| `integration/super_w_ctrl_w_test.sh` | a class that steals Cmd+W gets Ctrl+W instead of the pack closing it, and a file that still carries the older `ctrlW` flag keeps doing the same |
| `integration/super_w_single_window_test.sh` | and closes an ungrouped window on its own |
| `integration/switcher_click_flagged_test.sh` | a click on an icon switches apps while the row is over a Ctrl+click window |
| `integration/switcher_cycles_apps_test.sh` | Super+Tab cycles apps and writes the switcher's command file |
| `integration/switcher_mru_order_test.sh` | the switcher's next app is the one used before this one |
| `integration/tab_close_active_only_test.sh` | only the current tab's close button closes |
| `integration/tab_close_ignores_unfocused_group_test.sh` | a close button on an unfocused group closes nothing |
| `integration/tab_close_keeps_group_raised_test.sh` | closing the current tab keeps focus and the raise in the group |
| `integration/tab_drag_no_hang_test.sh` | a tab drag leaves the compositor answering and the group intact |
| `integration/tab_drag_reorder_test.sh` | dragging a tab rewrites the order without moving the group |
| `integration/tab_click_raises_test.sh` | clicking a lone tab (alwaysTabbar or compact) of a window behind another app focuses and raises it |
| `integration/tabbar_plus_opens_window_test.sh` | the + slot opens another window that joins the group |
| `integration/tiling_hotkeys_unbound_test.sh` | Super+O, Super+L and Super+T stay unbound |
| `integration/titlebar_click_no_raise_other_test.sh` | a titlebar click still raises the right window with No gaps on |
| `integration/titlebar_click_raises_test.sh` | clicking a titlebar focuses and raises that window |
| `integration/titlebar_click_wrong_window_test.sh` | clicking the right window raises the right window |
| `integration/titlebar_drawn_test.sh` | the titlebar band is actually painted |
| `integration/resize_after_open_clears_bar_test.sh` | a window resized after opening still clears the bar (known gap, reported) |
| `integration/titlebar_rmb_no_drag_test.sh` | a right-button drag does nothing, a left-button drag moves |
| `integration/key_pin_test.sh` | a card pins one app against the desktop: the pack's tabs own Cmd+1..0 everywhere while that class is Always off and Super-as-Ctrl Always on for it, so Cmd+3 arrives as exactly the bytes a physical Ctrl+3 does, and a class with no card still switches tabs |
| `integration/gaps_toggle_retired_test.sh` | the pack retires Omarchy's own gaps toggle on every load — the state file it sources goes, and the reload the pack schedules brings the desktop's gaps back — including when x-mode is switched on from the panel |
| `integration/global_keys_test.sh` | a keyboard replacement forced on for every app (options.keys) reaches an app with no entry of its own: the generated Super-as-Ctrl binds exist for it, a globally stolen Super+Q arrives as Ctrl+Q, and the app is not closed |
| `integration/lock_key_test.sh` | Ctrl+Cmd+Q locks the screen (Omarchy's lock command) and takes Omarchy's Calculator key with it; turning the option off gives the Calculator back, turning it on takes it again |
| `integration/fade_opacity_reset_test.sh` | a reload leaves no window dimmed: the arrange fade runs in 25ms steps and the timers die with the config, so a window stuck at the first step (0.9, seen as a translucent titlebar) has to come back at 1 on the next load |
| `integration/digit_tabs_test.sh` | with the workspaces on the F keys, the freed Cmd+1..0 follow each app's card: a reserved digit switches the pack's tab (and is eaten even with no such tab), `Super as Ctrl` alone hands over Ctrl+digit (byte-equal to a physical one), both flags mean the tab, and with neither the digit does nothing |
| `integration/dialog_above_parent_test.sh` | a Wayland dialog stays above the window it was opened from when that parent takes the focus |
| `integration/workspaces_on_fkeys_test.sh` | the workspace keys move to Super+F1..F10 and the pack binds the freed digits itself — Cmd+0 as the tenth tab, no generated super-ctrl bind left on them |

`focus_test.sh` relies on `hyprctl clients -j` being in z-order (topmost last),
which is what `lib.sh`'s helpers read.

## nest scenarios and integration scenarios

`nest/*_test.sh` checks the mechanism: a snap keeps its inset, a same-app window
joins, focus raises. `nest/integration/*_test.sh` are regressions for bugs that
actually happened, each naming the symptom in its header. Both run in the same
nest, so `run.sh` picks up both and nothing needs a second compositor.

When an assertion here hard-codes a number, say which configuration it belongs
to: `visual_top >= 36` is the gaps-on inset (bar 24 + gap 12), while with gaps
off the titlebar sits at 25 and the contract is `>= bar_top`. Comparing against
`bar_top` states the rule; a literal only states one case.

## Writing a test

Source `../lib.sh` and use its helpers:

```sh
. "$(dirname "$0")/../lib.sh"

open_window foot
snap foot left
assert_ge "$(visual_top foot)" 36 "the titlebar clears the bar"
```

Helpers: `key` (a chord in the nest), `open_window`, `open_command` (for a window
that needs arguments, like a zenity dialog), `open_xdgchild` (a Wayland dialog:
a toplevel and a child that names it as its xdg parent, see `tests/xdgchild/`),
`nest_clean`, `win_geom`, `visible_geom`, `visual_top`,
`group_size`, `group_order`, `active_class`, `active_address`,
`active_tab_index`, `group_tab`, `topmost`, `bind_count`, `bind_count_desc`,
`snap`, `bar_top`, `bar_height`, `tab_height`, `tab_point`, `tab_close_point`,
`plus_point`, `compact_strip`, `compact_tab_point`, `compact_plus_point`, `compact_drag_point`, `viewed_workspace`, `gaps_out`, `border_size`, `plugin_option`,
`nest_ctl`, `nest_socket`, `nest_display`, `titlebar_point`, `drag_to`,
`place_frac`, `nest_screenshot`, `image_diff`, the `pointer_*` and `dock_*`
families below, and `assert_eq/ne/ge/le/between`.

Waiting is `wait_until 5 'condition'`: the condition is text, evaluated on every
poll, so quote it, or pass the name of a function the scenario defines (the
shorter spelling for a condition asked about twice). `wait_until 5 [ "$(f)" = 1 ]`
is the trap — the caller expands the substitution once, so it waits for nothing —
and `harness_test.sh` fails if the helper ever goes back to doing that. A value
the text compares against has to be captured in a `local` before the call: the
helper shifts its own `$1`, so a bare `$1` inside the text is not yours any more.

Three things about the tabbar, all found the hard way:

- The tabbar is the band directly above the window box and one `tab_height`
  tall. The `+` button owns the last 34px of the width and the rest splits
  evenly, so `tab_point CLASS I N` and `tab_close_point CLASS I N` give the
  middle of a tab and of its close button (the last 24px of the tab). Compact
  tabs (`compact_strip` / `compact_tab_point`) sit in the titlebar instead:
  they cap at 240px, then the `+` and a 72px drag handle.
- Both members of a group report `hidden: false`, so the current tab cannot be
  found that way; `active_tab_index` matches the active window's address against
  the tab order instead. A click on a background tab focuses it, so the index has
  to be re-read before the next click.
- `hyprctl keyword` refuses plugin values ('non-legacy parsers').
  `plugin_option x_mode_snap_top_half true` goes through `hyprctl eval` and
  `hl.config` instead.

`visible_geom` is `win_geom` for a group: an inactive tab stays mapped, so
`win_geom` can read a window nobody can see.

`hyprctl dispatch` here takes a dispatcher object, not the legacy string: use
`hl.dsp.window.close({ window = 'address:$addr' })`, not `killactive`.

## What there is to wait for, and what no event covers

The events a config can subscribe to on a window are: `open`, `open_early`,
`active`, `class`, `title`, `update_rules`, `move_to_workspace`, `fullscreen`,
`pin`, `urgent`, `close`, `destroy` and `kill`; alongside `config.reloaded`,
`config.props_refreshed`, the `monitor.*` and `workspace.*` families, `layer.*`
and `input.keyboard.key`. **There is no size or geometry event.**

Measuring the order for a window opened in the nest shows what that means. It
reports `class` and `title` while it is still 0x0, then `open_early`, then
`update_rules` with a provisional size, then `active`, then `open`, and then
`title` and `update_rules` again once the geometry has settled:

```
window.class        y=0   size=0
window.title        y=0   size=0
window.open_early   y=0   size=0
window.update_rules y=26  size=500
window.active       y=26  size=500
window.open         y=26  size=500
window.title        y=64  size=424     <- the settled size
window.update_rules y=64  size=424
```

That second `title` is tempting as a "the window has settled" signal, and it is
not one: it is the client writing its own title at that moment. Measured across
three clients, `foot` and `kitty` do rewrite it after settling (kitty three times
over) while `zenity` writes it once, before it has any geometry, and never again.

A resize afterwards emits **nothing at all**. With a single window: 11 events while
it opened, then 0 across a resize that moved it from y=64 to y=14 — above a bar at
24. So neither `title` nor anything else tells a scenario that the geometry moved.
`window.update_rules` is the best of a bad set — it fires repeatedly around
settling for all three clients, after as well as before the geometry stops
changing — but it does not fire on that resize either, and it fires for *every*
window whenever one opens, because Hyprland re-evaluates the rules.

There is still no geometry event. The fit lives in the plugin instead:
`CHyprBar::updateWindow` runs at the end of every move and resize
(`updateWindowDecos` calls it), and `Snap::clampToWorkArea` refits a box that is
too big for the work area with the same gap, border and `chromeH` a snap uses,
and keeps the chrome below the reserved top. A box that already fits is left
where the user or the app put it: this runs from the *next* `updateWindow`, an
unrelated later event, so pulling a moved window back inside would yank it into
its old box whenever anything else touched the geometry — a snapped window
dragged a little down flew back into its snap when another window opened
(`drag_down_then_focus_keeps_box_test.sh`). A drag is left alone while it owns
the window: a box that is too big stays too big for the whole drag, and the fit
would fight it; `pointer_test.sh` is why that skip is on the drag, not after it.
A group grows its chrome upward with no event of its own; the same `updateWindow`
sees the new `chromeH` and pushes the box down.

`resize_after_open_clears_bar_test.sh` holds that down: Hyprland resizes around
the window's centre, so growing a window moves its top-left up (measured at -39
with the bar at 24 before the fix), and the window has to end up clear of the bar
again. `oversized_window_test.sh` is the same fit after the window has settled.

A client can also refuse to shrink below its own minimum (kdenlive is 1027 wide
on a 938 half). Hyprland then grows the box around its centre, which walked the
left edge of a left snap off-screen (observed at x=-43). `Snap::contentBox`
grows the target to `CWindow::minSize()` and keeps the snapped edge put, so the
window overhangs the far side of its zone instead; `oversized_snap_anchors_test.sh`
holds that down, and `oversized_snap_cycle_test.sh` that the Super+Alt+arrow cycle
still steps on from there (its candidates are grown the same way, or the wider
window matches none of them and the next press only re-snaps the same half).

Unplugging a monitor (or powering the only one off, which Hyprland treats as a
destroy and then a virtual FALLBACK `monitor.added`) leaves floats whole screens
away. `hyprbars.fit` force-pages them back onto the same half, configures the
client, and does not raise: `monitor_added_restores_click_test.sh` is a click on
the restored titlebar, `monitor_added_group_once_test.sh` that a two-tab group is
fitted once and both tabs share that slot. The ordinary `monitor.removed` page
restore is `monitor_removed_restores_page_test.sh`.

Upstream has the fitting code but does not call it here:
`CDefaultFloatingAlgorithm::fitBoxInWorkArea()` clamps into `space->workArea(true)`
and accounts for the window's chrome through `getWindowExtentsUnified`, but it is
only reached from `newTarget()` (placement) and `movedTarget()` (moving between
monitors or workspaces) — never from a resize. The event request is
hyprwm/Hyprland#15519, unanswered. The plugin fit above is what stands in for
it. If upstream ever refits on resize, `clampToWorkArea` can go.

Waiting on a fixed sleep is how a test turns flaky. `wait_for_count CLASS N
[SECONDS]` is the helper for "until it appears": a window opened through
`gtk-launch` (the dock's New and the tabbar `+`, via `omarchy-x-mode-launch.cmd`) takes much longer on a cold start than a
plain window. And note that the pack's own launch paths inherit the nest's `HOME`,
so a window they open reads no user config at all — a `foot` launched that way has
no `foot.ini` and is unthemed.

## The pointer

`tests/pointer/` builds a small Wayland client that injects real input through
`zwlr_virtual_pointer_manager_v1`, so a scenario can click and drag a titlebar
instead of calling the pack's snap function. Hyprland turns a virtual pointer
into an ordinary `IPointer`, so a warp runs `mouseMoveUnified()` and emits
`input.mouse.move`, and a button press emits `input.mouse.button` — the two
events hyprbars' titlebar and its drag session listen to. That is why a drag
here exercises the same path a mouse does.

`lib.sh` builds it into `.nest/pointer/` (`build_pointer`, called by
`nest_start`) and exposes:

```sh
pointer_move  X Y
pointer_click X Y [BUTTON]
pointer_drag  X1 Y1 X2 Y2 [BUTTON]
pointer_press [BUTTON]
pointer_release [BUTTON]
pointer_begin / pointer_do "COMMAND" / pointer_end
```

`BUTTON` is `left` (default), `right`, `middle`, or a numeric code. Coordinates
are logical pixels in the nest's layout; the extent is taken from the monitor,
so nothing in a test has to know the monitor size. `titlebar_point CLASS`
returns the middle of a window's titlebar, which is where a drag has to start,
and `drag_to CLASS X Y` is grab-by-titlebar-and-let-go, the gesture a user makes.
`place_frac CLASS FX FY FW FH` parks a window at percentages of the monitor, so
two windows do not overlap and a click has one answer.

A process per command cannot hold a button down: the virtual pointer dies with
the process and takes the held button with it, so the gesture ends before the
next command. Scenarios that have to pause mid-gesture use one long-lived
session instead, `pointer_begin` / `pointer_do` / `pointer_end`, which drives the
tool's `hold` mode over a bash coprocess.

Two details of the real gesture, both hit while writing these tests. The first
motion after the press only crosses `binds:drag_threshold`, so the window starts
moving on the second one. And the right half stops short of the dock inset, so
its x is left of the midpoint: compare against `snap right` or check the side,
not `mw/2`.

The nest is a host window, so its logical size follows the host scale: the
900x1000 the harness asks for is 450x500 at scale 2. A hard-coded coordinate
can therefore land off the screen, and a warp past the edge is clamped, so the
click quietly hits nothing. When a scenario has to place a window itself, take
the size from `pointer_extent` and use fractions of it.

`nest/pointer_test.sh` guards the tool itself: if the protocol disappears or a
warp stops reaching `input.mouse.move`, the window does not move and every
scenario built on the pointer would fail for the wrong reason.

## Screenshots

`nest_screenshot FILE` captures the nest with `grim`, and `image_diff A B` returns
how many pixels differ. That is the only way to check something that is only
pixels — the titlebar is drawn into the window's own render pass, so there is no
layer or property to ask about.

Two things to know. grim captures the output in physical pixels while the geometry
helpers are logical, so a region has to be scaled by the monitor's scale. And grim
against a nested compositor sometimes fails to get a buffer, and a shot taken
mid-frame is not what a comparison wants, so `nest_screenshot` settles and retries,
and a test should take a shot it does not look at before the one it compares.
Comparisons want a band that changes and a control band that does not, or a torn
frame reads as a change.

## The keyboard

`tests/keyboard/` presses key combinations in the nest:

```sh
key super+alt+left        # the snap cycle
key alt+tab               # next tab of the group
key o                     # a plain key
key -d 5 a b c            # several keys, 5ms apart
key -l us,ru -g 1 super+a # pressed with the second group active
```

Why a tool of our own, when `wtype` is installed: `wtype` types into a client but
no keybind fires. Hyprland's `CKeybindManager::onKeyEvent` resolves the pressed
key through `m_xkbTranslationState`, the compositor's own keymap, while a client
gets its keysym from the device's keymap, and `wtype` sends a synthetic keymap of
its own with its own keycode numbering. So the two disagree and nothing matches —
`logo`/`win`/`mod4`, raw keycodes and delays between the modifier and the key all
made no difference.

So this sends the keymap `xkbcommon` builds from the system rules (pc105/us), the
same layout Hyprland resolves against, and presses keys with libinput-style
codes: Hyprland does `keycode + 8` before the xkb lookup, which lands on the
standard XKB keycode only when the client sends the evdev code. The modifier mask
comes from an xkb state built on that same keymap, so Mod4 really is 64, and the
tool founds the keycode by looking for the key that produces the wanted symbol,
so a test only names symbols.

`lib.sh` builds it into `.nest/keyboard/` (`build_keyboard`) and exposes `key`.
`-l` builds the uploaded keymap from another layout (`us,ru`) and `-g` leaves it in
that group (`1`), so a chord can be pressed the way it is pressed on a keyboard
with a Russian group active: the bind still matches (Hyprland matches through its
own keymap, first group), while a `send_key_state` that names its key cannot
resolve it.
Requires the `xkbcommon` headers as well as `wayland-scanner`.

The bind *table* is still worth checking where the behaviour is what matters
(`bind_count`, `bind_count_desc`): those catch a bind coming back or never being
installed, which a keypress test cannot see. Note that a bind made with a raw
keycode (`CTRL + code:10`) reports an empty `key`, which is why the description is
needed there.

`tests/xdgchild/` opens a Wayland dialog:

```sh
open_xdgchild xmode-app xmode-app    # a toplevel and a child that names it as its xdg parent
```

Two toplevels of one connection, the second with `xdg_toplevel.set_parent`
pointing at the first, so Hyprland floats it and `hyprbars.groupable` refuses it
a tab: the shape of Geary's Accounts window, a separate floating window of the
same app. `set_parent` and not modal: modal comes from the separate
xdg-dialog-v1 protocol, and the pack turns Hyprland's modal blocking off anyway.
X11 would not do for the raise test -- Hyprland's `CWindowState::moveToZ` already
lifts an X11 transient stack, so an X11 dialog is above its parent with or
without the pack, and only a Wayland toplevel exercises the path this covers.
`lib.sh` builds it into `.nest/xdgchild/` (`build_xdgchild`, with the xdg-shell
XML from `wayland-protocols`).

## The dock

The dock is a Quickshell layer surface, so a scenario that needs it starts a
Quickshell of its own against the nest (the same trick as `nest/qml_test.sh`),
and the pointer tool reaches its icons because both talk to the nest:

```sh
dock_start
open_window foot
open_window kitty
dock_settle
read -r px py <<<"$(dock_icon_point 1)"
pointer_click "$px" "$py"
dock_stop
```

`dock_icon_point INDEX` computes the middle of the INDEXth icon: the card is
`iconSize + 2*pad` wide (26 + 14), the column is centred in it, and icons stack
with `iconSpacing` (6) between them, so the first centre is `pad + iconSize/2`
below the card's top. `dock_icon_layout_test.sh` pins that arithmetic, because
every other dock click depends on it. Icons are ordered pinned first, then in
launch order (newest at the bottom), so with only foot and kitty the icons are 0
and 1 as long as they were opened in that order -- `dock_order_new_app_bottom`
opens them inside out on purpose to pin the order rule itself.

`dock_layer_box NAMESPACE` finds a layer's box; the menu is a layer called
`x-mode-dock-menu`, which is how a right-click can be observed at all.

A third app for the switcher's order test comes from `foot --app-id=...`, which
Hyprland reads as the class: a dialog would work too, but a `zenity --info` puts
an "Information" window on screen for the whole run.

`dock_pin '["kitty"]'` writes the pinned list the dock reads from its HOME (the
nest's, thanks to the redirected HOME above), and `dock_menu_row_point`
computes the middle of a menu row. Pass it the row-height list the test expects
(26 for a row, 7 for a separator) so the click says which menu it is aiming at.
For a running app with one window that is `"26 7 26 7 26 26"`: New, separator,
the window row, separator, Pin/Unpin, Quit. `Quit` is the last row of every menu
the dock builds, so it can be aimed at without knowing the rows above it.

What the menu rows do is covered, but the ones that *launch* are not: they call
`launchApp` (the same path as the tabbar `+`), which is a real spawn, so a test
that clicked them would open windows instead of staying local. Pin/Unpin and
Quit act locally and are tested. The tabbar `+` scenario starts the dock so that
path is covered from the other side.

`nest_clean()` also clears the pinned file and any desktop entries written into
the dock's HOME, and switches back to the first workspace: all three outlive one
scenario. Without the first two a dock test starts with the previous one's icons,
and a leftover single-instance entry changes the menu for the class it names,
shifting the rows the menu tests click on. Without the third, a scenario that
switches workspace decides where the next one opens its windows — two same-app
windows that land on one space group instead of staying apart, which is how the
workspace test above failed in a full run while passing alone.

The dock runs with the nest's own runtime directory and `HOME` (see the Run
section): the same-isolation reasons apply, and it needs both, because the state
file the plugin reads and the command files it writes all live there, and because
the pinned list belongs in the nest's HOME rather than the user's.

`nest/run.sh` stops the dock on exit, so a scenario that fails midway cannot
leave a Quickshell running against the nest.

## unit layer

Pure logic that does not need a compositor. It lives in sibling modules next to
`x-mode.lua`, so the tests load them directly with plain `lua`. Geometry is not
here any more: it is `Snap::` in the plugin, and the nest is its test layer.

| file | module | covers |
|---|---|---|
| `settings_test.lua` | `hypr/x-mode/settings.lua` | options/apps parsing, the apps section vs the whole file, the legacy array, the per-app flags and their sets, the merge of the two old files, the rule diff |
| `supermap_test.lua` | `hypr/x-mode/supermap.lua` | the keysym list, the free-key plan from a `hyprctl binds` table (occupied, submap and own binds left out, keycode binds mapped back to their key, Shift variants for letters only), the stealable occupied list (digits and Super+W skipped, foreign Lua dropped, steal wraps kept) |
| `scan_stub_test.lua` | `hypr/x-mode/x-mode.lua` | the whole config loads under Omarchy's keybindings-scan stub `hl` (every field a callable proxy) without spinning on a query result |
| `theme_test.lua` | `hypr/x-mode/theme.lua` | the TOML subset (inline comments, quotes), hex/rgb conversion, the bar color defaults |
| `mru_test.lua` | `hypr/x-mode/mru.lua` | touch ordering, step wrapping, sort by MRU then focus |

Adding to a module is the way to make something unit-testable: `x-mode.lua`
still holds the event/state layer (binds, `hl.dispatch`, grouping, switcher),
which the nest layer exercises instead.

## qml layer

Same idea for the shell plugin: the pure JS it shares lives in
`quickshell/x-mode/logic.js` (`.pragma library`), so it can be tested with
`qmltestrunner` offscreen, without a Quickshell runtime.

| file | covers |
|---|---|
| `tst_logic.qml` | `parseEnabled` (on/off/1/0/true/false/empty/junk), `shellQuote`, `parseApps` (object, legacy array, the three states, the off list, invalid), `cleanName`, `lastSegment`, `iconLetter`, `webappHostFromExec`, `parseSwitcherCmd`, `parseSnapCmd`, `rectsIntersect`, `samePins`, `buildDockApps` (group/order/skips/bestAddr, launch order, pin moves a running app), `reconcileDockOrder` (append new, drop gone), `dockAppsSig` (title moves the sig), `iconScanCommand` (apps/devices/categories/pixmaps), `togglePinInList`, `movePinInList`, `pinSlotIndex`, `buildMenuActions` (order/single/pin), `filterPanelApps`, `findPanelApp`, `panelCfgFor`, `mergePanelCfg` (only what was pinned is written), `setPanelFlag`, `setKeyFlag`, `setOccupiedKey`, `keyFlagState`/`keyFlagCycle`/`keyFlagDescription`/`keyStealState` (follows the desktop, Always on, Always off), `globalScopeCfg`, `setGlobalFlag`, `setGlobalSteal`, `hasGlobalSteal`, `globalKeysSummary`, `appKeysSummary`, `parseThemeAccents`, `stealToggleLabel`, `sameOccupiedList`, `buildPanelRunning` |

What is *not* unit-testable this way: the components themselves. `import
Quickshell` fails under `qmltestrunner` (`plugin "quickshell-coreplugin" not
found`) — the Quickshell types are linked into the Quickshell binary, there is no
plugin to dlopen.

So a component is exercised by `nest/qml_test.sh`, which starts a real
Quickshell with a minimal config that instantiates the plugin's Dock against the
nest and checks it comes up. That catches what `qmllint` cannot: a broken
import, a binding that throws, a missing property.

The config folder has to provide the `qs.*` modules the plugin imports
(`Quickshell` resolves them relative to the config), so the test symlinks
Omarchy's `Commons`/`Ui` into it, and imports the plugin by `file:` URL (an
absolute path import is rejected).

Add to `logic.js` to make more of the plugin testable without a compositor.
