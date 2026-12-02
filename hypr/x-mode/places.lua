-- Remember which workspace each window was on when a monitor went away, and put
-- them back when it returns.
--
-- 0.57 answers the last monitor disappearing with a headless "FALLBACK" output and
-- moves the workspaces onto it (src/state/FallbackState.cpp). When the real monitor
-- comes back the fallback is destroyed, and everything that lived on it lands on the
-- returning output -- several workspaces' worth of windows on one. A session after a
-- screen was switched off showed every window on workspace 2.
--
-- Hyprland never wrote down where they were, so it cannot put them back; this does.
-- The pure half (what to write, what a restore should move) is `monitorwin.lua`; what
-- is here is the sequence, with the compositor calls arriving as `env` callbacks, so
-- tests/unit can drive it without a compositor:
--
--   windows()                 -> { { address = "0x…", workspace = id, mapped = bool }, … }
--   move(address, workspace)  -> dispatch a window to a workspace, follow = false
--   resnap()                  -> the pack's pass that re-applies the zone boxes
--   write(path, text) / read(path) -> text|nil / remove(path)
--   path                      -> where the record lives
local monitorwin = dofile(((debug.getinfo(1, "S").source or ""):match("^@(.*/)") or "./") .. "monitorwin.lua")

local M = {}

function M.new(env)
  local self = { env = env }

  -- Taken as the monitor goes: after the fallback output has the workspaces, the
  -- answer is already gone.
  function self:remember()
    local ok, text = pcall(function()
      return monitorwin.dump(monitorwin.remember(self.env.windows()))
    end)
    if not ok then
      return
    end
    pcall(function()
      self.env.write(self.env.path, text)
    end)
  end

  -- Applied when it returns. Nothing to read is nothing to do, and the record is
  -- dropped once applied: it describes one transition, not the session.
  function self:restore()
    local saved = monitorwin.parse(self.env.read(self.env.path) or "")
    local plan = monitorwin.plan(saved, self.env.windows())
    for _, p in ipairs(plan) do
      pcall(function()
        self.env.move(p.address, p.workspace)
      end)
    end
    pcall(function()
      self.env.remove(self.env.path)
    end)
    if #plan > 0 then
      -- Their boxes are the pack's: a window that came back to its workspace still
      -- holds the zone it was on, and no load's resnap is going to run for this.
      pcall(function()
        self.env.resnap()
      end)
    end
    return plan
  end

  return self
end

return M
