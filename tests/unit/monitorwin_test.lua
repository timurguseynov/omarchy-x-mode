-- monitorwin.lua is pure, so this runs with plain lua: no Hyprland, no compositor.
--
-- When the last monitor goes away, 0.57 spins up a headless "FALLBACK" output and
-- moves the workspaces onto it; when the monitor comes back the fallback is
-- destroyed and whatever lived on it lands on the returning output. Windows from
-- different workspaces then sit on one, which is what a session showed after a
-- screen was switched off: everything on workspace 2.
--
-- The fix is a remembered map: address -> workspace, written when the monitor goes
-- and applied when it comes back. This pins the two halves that can be pure: what
-- gets written, and which windows a restore should move.
local repo = os.getenv("X_MODE_REPO") or "."
local mw = dofile(repo .. "/hypr/x-mode/monitorwin.lua")

local failures = 0
local function check(name, got, want)
  if got ~= want then
    io.stderr:write(string.format("FAIL %s: got %s, want %s\n", name, tostring(got), tostring(want)))
    failures = failures + 1
  end
end

-- What is written: one address per mapped window, with the workspace it was on.
local windows = {
  { address = "0xaaa", workspace = 1, mapped = true },
  { address = "0xbbb", workspace = 3, mapped = true },
  { address = "0xccc", workspace = 3, mapped = false },
}
local map = mw.remember(windows)
check("remember.count", (function() local n = 0 for _ in pairs(map) do n = n + 1 end return n end)(), 2)
check("remember.ws", map["0xbbb"], 3)
check("remember.unmapped", map["0xccc"], nil)

-- A round trip through the file body has to give the same map back.
local text = mw.dump(map)
local back = mw.parse(text)
check("roundtrip.count", (function() local n = 0 for _ in pairs(back) do n = n + 1 end return n end)(), 2)
check("roundtrip.ws", back["0xaaa"], 1)

-- Damaged input is not a map: a torn write must not turn into "move everything".
check("parse.empty", (function() return next(mw.parse("")) == nil end)(), true)
check("parse.garbage", (function() return next(mw.parse("not a map\n0xzzz\n")) == nil end)(), true)

-- What a restore moves: only windows that are still there and are not already on
-- their workspace. A window that closed meanwhile is not in the plan.
local now = {
  { address = "0xaaa", workspace = 2, mapped = true },
  { address = "0xbbb", workspace = 2, mapped = true },
  { address = "0xddd", workspace = 2, mapped = true },
}
now[1].grouped = true
local plan = mw.plan(back, now)
check("plan.count", #plan, 2)
check("plan.first.address", plan[1].address, "0xaaa")
check("plan.first.workspace", plan[1].workspace, 1)
check("plan.second.address", plan[2].address, "0xbbb")

-- Already in the right place: nothing to do, so a second pass is a no-op.
for _, p in ipairs(plan) do
  for _, w in ipairs(now) do
    if w.address == p.address then w.workspace = p.workspace end
  end
end
check("plan.idempotent", #mw.plan(back, now), 0)

-- A window that is not in the map is left alone: the pack only puts back what it saw.
local only = { { address = "0xnew", workspace = 2, mapped = true } }
check("plan.unknown", #mw.plan(back, only), 0)

if failures > 0 then
  os.exit(1)
end
print("  ok   monitorwin_test")
