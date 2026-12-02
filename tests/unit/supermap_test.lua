-- supermap.lua is pure, so this runs with plain lua: no Hyprland, no hyprctl.
local repo = os.getenv("X_MODE_REPO") or "."
local supermap = dofile(repo .. "/hypr/x-mode/supermap.lua")

local failures = 0
local function check(name, got, want)
  if got ~= want then
    io.stderr:write(string.format("FAIL %s: got %s, want %s\n", name, tostring(got), tostring(want)))
    failures = failures + 1
  end
end

-- The plan is a list; index it as "<key>/<plain|shift>" for the checks.
local function index(plan)
  local set = {}
  for _, b in ipairs(plan) do
    set[b.key .. "/" .. (b.shift and "shift" or "plain")] = true
  end
  return set
end

-- The keysym list has to carry the keys the app shortcuts need, in the spelling
-- bind strings use.
local function has_key(list, key)
  for _, k in ipairs(list) do
    if k == key then
      return true
    end
  end
  return false
end
check("keys.letter", has_key(supermap.KEYS, "T"), true)
check("keys.nav", has_key(supermap.KEYS, "LEFT"), true)
check("keys.punct", has_key(supermap.KEYS, "comma"), true)
-- The keycode `send_shortcut` sends for a name, so a Cyrillic layout (where the
-- name does not resolve) still gets the physical key.
check("code.W", supermap.key_code("W"), 25)
-- The clipboard's terminal chord: readline's copy/paste are the Insert keys, which
-- no bind needs (nothing binds Super+Insert), only the send.
check("code.insert", supermap.key_code("INSERT"), 118)
check("code.digit", supermap.key_code("1"), 10)
check("digit.1", supermap.digit_name(1), "1")
check("digit.10", supermap.digit_name(10), "0")
check("code.tab", supermap.key_code("TAB"), 23)
check("code.unknown", supermap.key_code("nope"), nil)
check("code.nil", supermap.key_code(nil), nil)

-- A bind table shaped like `hyprctl binds` prints them:
--   SUPER + T           occupied (Omarchy)
--   SUPER + SHIFT + N   occupied
--   SUPER + ALT + LEFT  a different modmask, so LEFT stays free
--   SUPER + H           only inside a submap, so free at the top level
--   SUPER + L           one of ours (the description marks it), so free as well
--   SUPER + code:20     the minus key, written by keycode
--   SUPER + code:10     and its Shift form: Omarchy's workspace binds are
--                       written this way, so SUPER+1 is taken even though no
--                       bind above names the key "1"
local raw = [[
bind
	modmask: 64
	submap: 
	key: T
	keycode: 0
	catchall: false
	description: 
	dispatcher: exec
	arg: x

bind
	modmask: 65
	submap: 
	key: N
	keycode: 0
	catchall: false
	description: 
	dispatcher: exec
	arg: x

bind
	modmask: 65
	submap: 
	key: slash
	keycode: 0
	catchall: false
	description: 
	dispatcher: exec
	arg: x

bind
	modmask: 72
	submap: 
	key: LEFT
	keycode: 0
	catchall: false
	description: 
	dispatcher: exec
	arg: x

bind
	modmask: 64
	submap: resize
	key: H
	keycode: 0
	catchall: false
	description: 
	dispatcher: submap
	arg: reset

bind
	modmask: 64
	submap: 
	key: L
	keycode: 0
	catchall: false
	description: x-mode-super-ctrl L
	dispatcher: __lua
	arg: 1

bind
	modmask: 64
	submap: 
	key: SUPER + code:20
	keycode: 0
	catchall: false
	description: 
	dispatcher: __lua
	arg: 2

bind
	modmask: 64
	submap: 
	key: SUPER + code:10
	keycode: 0
	catchall: false
	description: 
	dispatcher: __lua
	arg: 3

bind
	modmask: 65
	submap: 
	key: SUPER + code:10
	keycode: 0
	catchall: false
	description: 
	dispatcher: __lua
	arg: 4
]]

local set = index(supermap.plan(raw))
check("plan.t.occupied", set["T/plain"], nil)
check("plan.t.shift.free", set["T/shift"], true)
check("plan.n.occupied", set["N/shift"], nil)
check("plan.n.plain.free", set["N/plain"], true)
check("plan.nav.other-mods", set["LEFT/plain"], true)
check("plan.submap.ignored", set["H/plain"], true)
check("plan.own.ignored", set["L/plain"], true)
check("plan.code.minus", set["minus/plain"], nil)
check("plan.code.digit", set["1/plain"], nil)
check("plan.code.digit.shift", set["1/shift"], nil)

-- No binds at all: every key is free.
local empty_plan = index(supermap.plan("bind\n\tmodmask: 4\n\tkey: X\n\n"))
check("plan.empty.t", empty_plan["T/plain"], true)
check("plan.empty.t.shift", empty_plan["T/shift"], true)
check("plan.empty.punct", empty_plan["comma/plain"], true)

-- The digits are never planned, even when nothing holds them: they belong to
-- Omarchy's workspaces, and with the workspaces on the F keys the pack binds
-- them itself so the focused app decides. Planning one here would put two
-- handlers on the same key.
check("plan.empty.digit", empty_plan["1/plain"], nil)
check("plan.empty.digit.ten", empty_plan["0/plain"], nil)
check("plan.empty.digit.shift", empty_plan["1/shift"], nil)

-- Punctuation takes a Shift variant the way a letter does. Hyprland resolves a
-- bind's key through a keyboard state with no modifiers, so the level-0 keysym is
-- what `SUPER + SHIFT + backslash` matches even though the press produces `bar`
-- (KeybindManager::onKeyEvent, m_xkbTranslationState). The apps need it: Cmd+
-- Shift+\ is Ctrl+Shift+\ (Zed's "reveal in the file tree"), Cmd+Shift+/ is Ctrl+?.
check("plan.punct.shift", empty_plan["comma/shift"], true)
check("plan.punct.backslash.shift", empty_plan["backslash/shift"], true)
-- A Shift chord another bind owns is left alone, the same as the plain key.
check("plan.punct.shift.occupied", set["slash/shift"], nil)
check("plan.punct.plain.free", set["slash/plain"], true)
-- Named keys keep their Shift chords to whoever binds them: the pack's own
-- SUPER + SHIFT + TAB, + LEFT, ... live on those.
check("plan.tab.no-shift", empty_plan["TAB/shift"], nil)
check("plan.return.no-shift", empty_plan["RETURN/shift"], nil)

-- Junk input plans nothing rather than raising.
check("plan.junk", #supermap.plan("not a bind table"), 0)

-- Occupied Super keys the panel can steal: in KEYS, Super or Super+Shift, not
-- a generated super-ctrl bind, not a submap, not the digits (those move to F
-- keys in the main panel). Cmd+W is one of them like Cmd+Q and Cmd+F -- it was
-- a replacement of its own before, and the panel shows it in the same list now.
-- A foreign __lua bind cannot be replayed, so stealable() drops it unless the
-- pack wraps that key itself (Q, Tab, W, F).
check("id.plain", supermap.key_id("Q", false), "Q")
check("id.shift", supermap.key_id("TAB", true), "SHIFT+TAB")
check("canon.q", supermap.canonical_id("q"), "Q")
check("canon.shift-tab", supermap.canonical_id("shift+tab"), "SHIFT+TAB")
check("canon.bad", supermap.canonical_id("mouse:272"), nil)
-- 0.57 prints a Lua-bound key as the callback itself, not as `__lua`. Missing that
-- made every Lua bind look like a command, so stealable() offered keys the pack
-- binds itself -- Cmd+Backspace (the pack's text chord) among them, with Omarchy's
-- window transparency as the "command" to replay.
check("lua.spelling.old", supermap.is_lua_dispatcher("__lua"), true)
check("lua.spelling.new", supermap.is_lua_dispatcher("function: 0x55d0c0ffee"), true)
check("lua.spelling.exec", supermap.is_lua_dispatcher("exec"), false)
check("lua.spelling.empty", supermap.is_lua_dispatcher(""), false)

local occ_057 = [[
bind
	modmask: 64
	submap: 
	key: BACKSPACE
	keycode: 0
	catchall: false
	description: Delete to start of line
	dispatcher: function: 0x55d0c0ffee
	arg: 3
]]
check("stealable.057.drop", #supermap.stealable(occ_057, {}, {}), 0)
check("stealable.057.own", #supermap.stealable(occ_057, { BACKSPACE = true }, {}), 1)

local occ_raw = [[
bind
	modmask: 64
	submap: 
	key: T
	keycode: 0
	catchall: false
	description: Toggle floating
	dispatcher: exec
	arg: x

bind
	modmask: 64
	submap: 
	key: W
	keycode: 0
	catchall: false
	description: Close window
	dispatcher: __lua
	arg: 1

bind
	modmask: 64
	submap: 
	key: Q
	keycode: 0
	catchall: false
	description: Close app
	dispatcher: __lua
	arg: 2

bind
	modmask: 64
	submap: 
	key: F
	keycode: 0
	catchall: false
	description: Full screen
	dispatcher: __lua
	arg: 7

bind
	modmask: 64
	submap: 
	key: C
	keycode: 0
	catchall: false
	description: Universal copy
	dispatcher: __lua
	arg: 3

bind
	modmask: 64
	submap: 
	key: B
	keycode: 0
	catchall: false
	description: Browser
	dispatcher: exec
	arg: omarchy-launch-browser

bind
	modmask: 64
	submap: 
	key: SUPER + code:10
	keycode: 0
	catchall: false
	description: Switch to workspace 1
	dispatcher: workspace
	arg: 1

bind
	modmask: 64
	submap: 
	key: L
	keycode: 0
	catchall: false
	description: x-mode-super-ctrl L
	dispatcher: __lua
	arg: 4

bind
	modmask: 64
	submap: resize
	key: H
	keycode: 0
	catchall: false
	description: 
	dispatcher: submap
	arg: reset

bind
	modmask: 65
	submap: 
	key: TAB
	keycode: 0
	catchall: false
	description: Focus on previous window
	dispatcher: __lua
	arg: 5

bind
	modmask: 64
	submap: 
	key: K
	keycode: 0
	catchall: false
	description: x-mode-super-steal K Keybindings
	dispatcher: __lua
	arg: 6
]]

local function by_id(list)
  local set = {}
  for _, e in ipairs(list) do
    set[e.id] = e
  end
  return set
end

local occ = by_id(supermap.occupied_list(occ_raw))
check("occ.t", occ["T"] ~= nil, true)
check("occ.t.disp", occ["T"].dispatcher, "exec")
check("occ.w", occ["W"] ~= nil, true)
check("occ.w.label", occ["W"].label, "⌘W")
check("occ.w.desc", occ["W"].description, "Close window")
-- The bind is the pack's own (__lua), so the panel only sees it when the pack
-- names W as a key it wraps itself -- which is what makes it stealable.
check("occ.w.stealable", supermap.occupied_json(supermap.stealable(occ_raw, { Q = true, W = true })):find('"id":"W"') ~= nil, true)
check("occ.w.foreign-lua", supermap.occupied_json(supermap.stealable(occ_raw, { Q = true })):find('"id":"W"') == nil, true)
check("occ.digit.skip", occ["1"], nil)
check("occ.own-ctrl.skip", occ["L"], nil)
check("occ.submap.skip", occ["H"], nil)
check("occ.q", occ["Q"] ~= nil, true)
check("occ.f", occ["F"] ~= nil, true)
check("occ.c", occ["C"] ~= nil, true)
check("occ.b", occ["B"] ~= nil, true)
check("occ.shift-tab", occ["SHIFT+TAB"] ~= nil, true)
check("occ.steal-wrap", occ["K"] ~= nil, true)
check("occ.t.label", occ["T"].label, "⌘T")
check("occ.shift-tab.label", occ["SHIFT+TAB"].label, "⇧⌘Tab")

-- Panel row order: every plain Super+key first, then the Shift ones, each in
-- KEYS order. Interleaving them by key reads as a jumble in the panel whenever
-- a key has only one of the two forms. This is also the order the rows arrive in.
local function occ_blk(mask, key, desc)
  return "bind\n\tmodmask: " .. mask .. "\n\tsubmap: \n\tkey: " .. key
    .. "\n\tkeycode: 0\n\tcatchall: false\n\tdescription: " .. desc
    .. "\n\tdispatcher: exec\n\targ: x\n\n"
end
local order_raw = occ_blk(64, "TAB", "next") .. occ_blk(65, "TAB", "prev")
  .. occ_blk(64, "F", "full") .. occ_blk(65, "F", "file")
  .. occ_blk(64, "K", "keys") .. occ_blk(65, "B", "browser")
local ids = {}
for _, e in ipairs(supermap.occupied_list(order_raw)) do
  ids[#ids + 1] = e.id
end
check("occ.order", table.concat(ids, ","), "F,K,TAB,SHIFT+B,SHIFT+F,SHIFT+TAB")
check("pretty.comma", supermap.label("comma", false), "⌘,")
check("pretty.esc", supermap.label("ESCAPE", false), "⌘Esc")
check("pretty.enter", supermap.label("RETURN", false), "⌘Enter")
check("pretty.bksp", supermap.label("BACKSPACE", false), "⌘⌫")
check("pretty.left", supermap.label("LEFT", false), "⌘←")
check("pretty.pgup", supermap.label("PAGE_UP", false), "⌘PgUp")

local steal = by_id(supermap.stealable(occ_raw, { Q = true, TAB = true }))
check("steal.t", steal["T"] ~= nil, true)
check("steal.b", steal["B"] ~= nil, true)
check("steal.q", steal["Q"] ~= nil, true)
check("steal.shift-tab", steal["SHIFT+TAB"] ~= nil, true)
check("steal.f.foreign-lua", steal["F"], nil)
check("steal.c.foreign-lua", steal["C"], nil)
local steal_f = by_id(supermap.stealable(occ_raw, { Q = true, TAB = true, F = true }))
check("steal.f.own", steal_f["F"] ~= nil, true)
check("steal.k.wrap", steal["K"] ~= nil, true)
check("steal.k.desc", steal["K"].description, "Keybindings")

local json = supermap.occupied_json(supermap.stealable(occ_raw, { Q = true, TAB = true }))
check("json.has-q", json:find('"id":"Q"', 1, true) ~= nil, true)
check("json.no-c", json:find('"id":"C"', 1, true) == nil, true)
check("json.escapes", supermap.occupied_json({ { id = "Q", key = "Q", shift = false, label = "Super+Q", description = 'say "hi"' } }):find('\\"hi\\"') ~= nil, true)

local with_exec = by_id(supermap.stealable(occ_raw, { Q = true, TAB = true }, { C = "x" }))
check("steal.c.exec-map", with_exec["C"] ~= nil, true)

local omarchy = supermap.parse_omarchy_binds([[
o.bind("SUPER + K", "Keybindings", "omarchy-menu-keybindings")
o.bind("SUPER + RETURN", "Terminal", { omarchy = "terminal" })
o.bind("SUPER + SHIFT + RETURN", "Browser", { omarchy = "browser" })
o.bind("SUPER + ALT + K", "Tmux keybindings", "omarchy-menu-tmux-keybindings")
o.bind("SUPER + C", "Universal copy", universal_clipboard_shortcut("CTRL", "C"))
o.bind_toggle("SUPER + SHIFT + SPACE", "Toggle top bar", "bar")
o.bind("SUPER + SHIFT + P", "Google Photos", { webapp = "https://photos.google.com/", focus = true })
o.bind("SUPER + SHIFT + A", "ChatGPT", { webapp = "https://chatgpt.com" })
o.bind("SUPER + SHIFT + O", "Obsidian", { launch = "obsidian", focus = "^obsidian$" })
o.bind("SUPER + SHIFT + W", "Omawrite", { launch = "omawrite" })
o.bind("SUPER + SHIFT + D", "Docker", { tui = "omarchy-launch-docker-tui" })
o.bind("SUPER + SHIFT + U", "Music TUI", { tui = "cliamp", focus = true })
o.bind("SUPER + SHIFT + Q", "Quoted", { launch = "tea's" })
]])
check("omarchy.k", omarchy["K"], "omarchy-menu-keybindings")
check("omarchy.return", omarchy["RETURN"], "omarchy-launch-terminal")
check("omarchy.shift-return", omarchy["SHIFT+RETURN"], "omarchy-launch-browser")
check("omarchy.alt.skip", omarchy["SHIFT+K"], nil)
check("omarchy.c.fn.skip", omarchy["C"], nil)
check("omarchy.toggle", omarchy["SHIFT+SPACE"], "omarchy-toggle-bar")

-- The other table dispatchers Omarchy's helpers build a command for. Without
-- these the key never reaches the panel's steal list: it stays an opaque
-- __lua callback, so nothing can replay it after an unbind.
check("omarchy.webapp.focus", omarchy["SHIFT+P"], "omarchy-launch-or-focus-webapp 'Google Photos' 'https://photos.google.com/'")
check("omarchy.webapp", omarchy["SHIFT+A"], "omarchy-launch-webapp 'https://chatgpt.com'")
check("omarchy.launch.focus", omarchy["SHIFT+O"], "omarchy-launch-or-focus '^obsidian$' 'uwsm-app -- obsidian'")
check("omarchy.launch", omarchy["SHIFT+W"], "uwsm-app -- 'omawrite'")
check("omarchy.tui", omarchy["SHIFT+D"], "omarchy-launch-tui 'omarchy-launch-docker-tui'")
check("omarchy.tui.focus", omarchy["SHIFT+U"], "omarchy-launch-or-focus-tui 'cliamp'")
check("omarchy.quote", omarchy["SHIFT+Q"], "uwsm-app -- 'tea'\\''s'")

-- The keys the pack binds itself, in the steal list's spelling. Omarchy's files
-- describe what used to be on those keys (her focus on Cmd+Left) and that is not
-- what they do here, so a file-derived replay must not claim them.
check("own.left", supermap.steal_id_of("SUPER + LEFT"), "LEFT")
check("own.shift-left", supermap.steal_id_of("SUPER + SHIFT + LEFT"), "SHIFT+LEFT")
check("own.bracket", supermap.steal_id_of("SUPER + bracketleft"), "bracketleft")
check("own.tab", supermap.steal_id_of("SUPER + TAB"), "TAB")
check("own.alt-scope", supermap.steal_id_of("ALT + TAB"), nil, "not in the steal scope")
check("own.super-alt", supermap.steal_id_of("SUPER + ALT + F"), nil)
check("own.super-ctrl", supermap.steal_id_of("SUPER + CTRL + Q"), nil)
check("own.code", supermap.steal_id_of("SUPER + code:12"), nil)
check("own.mouse", supermap.steal_id_of("SUPER + mouse:272"), nil)
check("own.empty", supermap.steal_id_of(nil), nil)

local function ids(set)
  local out = {}
  for id in pairs(set) do
    out[#out + 1] = id
  end
  table.sort(out)
  return table.concat(out, ",")
end
check("needed.excludes-own", ids(supermap.needed_steal_ids({ Q = true, A = true, F = true }, {})), "A")
check("needed.app", ids(supermap.needed_steal_ids({}, { foot = { ctrl_as_super_keys = { Z = true, TAB = true } } })), "Z")
check("needed.empty", ids(supermap.needed_steal_ids({}, {})), "")
check("bind.plain", supermap.bind_string("T", false), "SUPER + T")
check("bind.shift", supermap.bind_string("T", true), "SUPER + SHIFT + T")
check("replay.exec", supermap.replay_command({ dispatcher = "exec", arg = "omarchy-menu" }), "omarchy-menu")
check("replay.empty-arg", supermap.replay_command({ dispatcher = "exec_cmd" }), "")
check("replay.dispatch", supermap.replay_command({ dispatcher = "workspace", arg = "2" }), "hyprctl dispatch workspace 2")
check("replay.lua", supermap.replay_command({ dispatcher = "__lua", arg = "x" }), nil)
check("replay.none", supermap.replay_command({}), nil)

-- The reconciliation compares what the pack wanted with what the table holds, and
-- it has to see the pack's own binds -- the ones occupied_list deliberately hides.
local TABLE = table.concat({
  "bind", "\tmodmask: 64", "\tsubmap: ", "\tkey: R", "\tkeycode: 0",
  "\tdescription: x-mode-super-ctrl R", "\tdispatcher: __lua", "",
  "bind", "\tmodmask: 65", "\tsubmap: ", "\tkey: T", "\tkeycode: 0",
  "\tdescription: x-mode-super-ctrl SHIFT T", "\tdispatcher: __lua", "",
  "bind", "\tmodmask: 64", "\tsubmap: ", "\tkey: L", "\tkeycode: 0",
  "\tdescription: Lock", "\tdispatcher: exec", "",
}, "\n")
local gen = supermap.generated_list(TABLE)
check("generated.count", #gen, 2)
check("generated.plain", gen[1].id, "R")
check("generated.shift", gen[2].id, "SHIFT+T")
local foreign = 0
for _, e in ipairs(gen) do
  if (e.description or ""):find("Lock", 1, true) then foreign = foreign + 1 end
end
check("generated.skips-foreign", foreign, 0)

-- A bind of ours inside a submap is not the one the reconciliation means: the pack
-- never binds into a submap, so such an entry is somebody else's copy.
local SUBMAP = table.concat({
  "bind", "\tmodmask: 64", "\tsubmap: resize", "\tkey: R", "\tkeycode: 0",
  "\tdescription: x-mode-super-ctrl R", "\tdispatcher: __lua", "",
}, "\n")
check("generated.skips-submap", #supermap.generated_list(SUBMAP), 0)

-- A wrap is part of the map too, and it is told apart from a generated bind.
local WRAP = table.concat({
  "bind", "\tmodmask: 64", "\tsubmap: ", "\tkey: Z", "\tkeycode: 0",
  "\tdescription: x-mode-super-steal Z Undo", "\tdispatcher: __lua", "",
}, "\n")
local wraps = supermap.generated_list(WRAP)
check("generated.steal-kind", #wraps, 1)
check("generated.steal-id", wraps[1].id, "Z")
check("generated.steal-is-steal", wraps[1].kind, "steal")

if failures > 0 then
  os.exit(1)
end
print("supermap ok")

-- keycode -> name, for the pack's keycode-spelled binds (Omarchy's resize steps):
-- a Super-as-Ctrl app has to be handed the key's *name* to type Ctrl+minus.
check("code_name.minus", supermap.code_name(20), "minus")
check("code_name.equal", supermap.code_name(21), "equal")
check("code_name.backspace", supermap.code_name(22), "BACKSPACE")
check("code_name.string", supermap.code_name("20"), "minus")
check("code_name.unknown", supermap.code_name(999), nil)
