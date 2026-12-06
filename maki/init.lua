-- Metronome plugin entry point.
--
-- Installed into ~/.config/maki/init.lua by scripts/install.sh, inside a
-- managed block so the user's own code is preserved. Loading a module has no
-- side effects: the tools, the commands and the panel are registered by the
-- runtime once a project is bound. Loading them here is what makes /reload a
-- proof that the installed tree is complete and compiles.

local modules = {
  "metronome.config",
  "metronome.state",
  "metronome.roles",
  "metronome.runner",
  "metronome.git",
  "metronome.qualify",
  "metronome.questions",
  "metronome.analyze",
  "metronome.engine",
  "metronome.actions",
  "metronome.review",
  "metronome.merge",
  "metronome.calibrate",
  "metronome.deploy",
  "metronome.fence",
  "metronome.preflight",
  "metronome.tools",
  "metronome.commands",
  "metronome.mode",
  "metronome.runtime",
  "metronome.ui.render",
  "metronome.ui.panel",
}

for _, name in ipairs(modules) do
  local ok, err = pcall(require, name)
  if not ok then
    maki.log.error("metronome: cannot load " .. name .. ": " .. tostring(err))
  end
end

-- Register the tool and command surface. The runtime is the view and the human
-- controls over the engine CLI; the adapters only shape the call, so a broken
-- project fails at the call, not at plugin load.
local function wire()
  local deps = {
    config = require("metronome.config"),
    state = require("metronome.state"),
    roles = require("metronome.roles"),
    runner = require("metronome.runner"),
    git = require("metronome.git"),
    qualify = require("metronome.qualify"),
    questions = require("metronome.questions"),
    analyze = require("metronome.analyze"),
    implement = require("metronome.engine"),
    engine = require("metronome.engine"),
    actions = require("metronome.actions"),
    review = require("metronome.review"),
    no_mistakes = require("metronome.no_mistakes"),
    merge = require("metronome.merge"),
    calibrate = require("metronome.calibrate"),
    deploy = require("metronome.deploy"),
    fence = require("metronome.fence"),
    preflight = require("metronome.preflight"),
    mode = require("metronome.mode"),
    ui_render = require("metronome.ui.render"),
    ui_panel = require("metronome.ui.panel"),
    -- Several tasks progress at once: each one runs in its own plugin-lifetime
    -- spawn. Tests leave this out and stay synchronous.
    async = true,
  }
  local runtime, err = require("metronome.runtime").new(deps)
  if not runtime then
    maki.log.error("metronome: runtime not wired: " .. tostring(err))
    return
  end
  require("metronome.tools").register(runtime)
  require("metronome.commands").register(runtime)
  local routed, route_err = require("metronome.mode").register(runtime)
  if not routed then
    maki.log.warn("metronome: natural-language mode not wired: " .. tostring(route_err))
  end
  -- Nothing is drained here: `metronome tick` is the loop, and the plugin only
  -- forwards a human's command to it. No perpetual sleep loop can suspend a
  -- coroutine for the life of the plugin.
  maki.log.info("metronome: tools and /metronome commands registered")

  -- Resume interrupted work after a reload or a crash. Deferred by a few
  -- seconds: running it during plugin load blocks maki's startup, because the
  -- TUI is not ready yet. The journal is the truth, so every active task is
  -- walked back to running and re-dispatched.
  if type(maki.defer_fn) == "function" then
    maki.defer_fn(function()
      pcall(runtime.resume)
    end, 3000)
  end

end

local wired, wire_err = pcall(wire)
if not wired then
  maki.log.error("metronome: wiring failed: " .. tostring(wire_err))
end
