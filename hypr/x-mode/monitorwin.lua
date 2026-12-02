-- Which workspace each window was on, remembered across a monitor going away.
--
-- 0.57 handles the last monitor disappearing by spinning up a headless "FALLBACK"
-- output and moving the workspaces onto it (src/state/FallbackState.cpp). When the
-- real monitor comes back the fallback is destroyed, and everything that lived on it
-- lands on the returning output: windows from several workspaces end up on one. One
-- session showed every window on workspace 2 after the screen had been switched off.
--
-- Hyprland cannot put them back -- it never wrote down where they were -- but the
-- pack can: this is the record, taken the moment the monitor goes and applied when it
-- comes back. Pure (no `hl`): tests/unit/monitorwin_test.lua covers it.
local M = {}

-- The map to write: address -> workspace id. A window that is not mapped is not on
-- screen and does not need remembering; an address without a workspace is not a
-- window this can place.
function M.remember(windows)
  local out = {}
  for _, w in ipairs(windows or {}) do
    if w and w.mapped and w.address ~= nil and w.workspace ~= nil then
      local id = tonumber(w.workspace)
      if id ~= nil then
        out[tostring(w.address)] = id
      end
    end
  end
  return out
end

-- One line per window: "0xaaa 3". Read with parse() below.
function M.dump(map)
  local lines = {}
  for address, ws in pairs(map or {}) do
    lines[#lines + 1] = string.format("%s %d", tostring(address), ws)
  end
  table.sort(lines)
  if #lines == 0 then
    return ""
  end
  return table.concat(lines, "\n") .. "\n"
end

-- A torn or hand-edited file is not a map: a line that does not parse is dropped,
-- and a body with no valid line is empty. Turning half a line into "move this to
-- workspace 0" is worse than doing nothing.
function M.parse(text)
  local out = {}
  for line in tostring(text or ""):gmatch("[^\n]+") do
    local address, ws = line:match("^%s*(0x%x+)%s+(%-?%d+)%s*$")
    if address ~= nil then
      out[address] = tonumber(ws)
    end
  end
  return out
end

-- What a restore should move, in a stable order: only windows that are still there,
-- still mapped, and not already on the remembered workspace. Running it twice is a
-- no-op, which is what makes a second monitor event harmless.
function M.plan(saved, windows)
  local out = {}
  for _, w in ipairs(windows or {}) do
    if w and w.mapped and w.address ~= nil then
      local want = (saved or {})[tostring(w.address)]
      local have = tonumber(w.workspace)
      if want ~= nil and have ~= nil and want ~= have and want >= 1 then
        out[#out + 1] = { address = tostring(w.address), workspace = want }
      end
    end
  end
  table.sort(out, function(a, b) return a.address < b.address end)
  return out
end

return M
