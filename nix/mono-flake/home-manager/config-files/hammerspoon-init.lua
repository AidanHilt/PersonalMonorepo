-- TODO We NEED to be able to properly test lua, as much as that's possible
-- Hammerspoon config for this machine.
--
-- Currently it does one job: ACCELERATED ARROW-KEY REPEAT. Holding Left/Right
-- (in any app; Ghostty is the main one) sweeps the caret faster the longer the
-- key is held, instead of macOS's fixed linear repeat rate -- macOS exposes no
-- ramp-up setting of its own (System Settings > Keyboard only has a fixed
-- delay and a fixed rate).
--
-- How it works: an eventtap swallows the Left/Right key-down -- plus every
-- native auto-repeat of it, which arrives as a further key-down with no key-up
-- in between -- and re-emits synthetic key-downs on a timer whose interval
-- shrinks on every tick (clamped at minMs). The matching key-up is always
-- passed through untouched, so apps see a real release and the acceleration
-- resets. Up/Down, and every other key, are never touched.
--
-- MIGRATION NOTE: Hammerspoon 1.x (what the "hammerspoon" Homebrew cask in
-- modules/roles/darwin/darwin-universal.nix installs) is deprecated upstream;
-- Hammerspoon 2 is planned but not stable yet. Nothing below is v1-specific,
-- but revisit this file when v2 ships.

-- Always run after login, and keep the menu bar icon around: it is where
-- "Reload Config" lives, which you need after granting Accessibility access.
hs.autoLaunch(true)
hs.menuBarVisible(true)

-- ===========================================================================
-- TUNING: the single customization point.
--
-- Each variant is either a timing table (below) or `false` to leave that
-- variant on macOS's native linear repeat:
--   plain  -- Left/Right alone: caret movement
--   shift  -- Shift+Left/Right: text selection
--   option -- Option+Left/Right: word jumps (Shift+Option uses this too)
--
-- `acceleration` is just the shared default referenced by the variants; give a
-- variant its own table here if you want it to ramp differently.
-- ===========================================================================

-- One accelerated run: the first repeat lands `startMs` after the key goes
-- down, each later one is `factor` * the previous interval later, and the
-- interval never drops below `minMs`.
local TIMING = {
  startMs = 120,
  minMs = 15,
  factor = 0.9,
}

local TUNING = {
  leftRight = {
    acceleration = TIMING,
    plain = TIMING,
    shift = TIMING,
    option = TIMING,
  },
}

-- ===========================================================================
-- Implementation -- nothing below should need editing to tune behaviour.
-- ===========================================================================

-- hs.keycodes.map names the arrow keys "left"/"right" (keycodes 123/124); take
-- them from the map rather than hardcoding the numbers.
local LEFT = hs.keycodes.map["left"]
local RIGHT = hs.keycodes.map["right"]

local KEY_DOWN = hs.eventtap.event.types.keyDown
local KEY_UP = hs.eventtap.event.types.keyUp

-- Marks the events we post ourselves, so that if they come back through our own
-- tap (they do) we can tell them apart from real hardware presses instead of
-- re-repeating them.
local OWN_EVENT_MARKER = 0x48414d52 -- "HAMR"
local USER_DATA = hs.eventtap.event.properties
  and hs.eventtap.event.properties.eventSourceUserData

-- The run in progress, or nil: { keycode, mods, timing, interval, timer }.
local repeatRun = nil

local function stopRepeat()
  if not repeatRun then
    return
  end
  if repeatRun.timer then
    repeatRun.timer:stop()
  end
  repeatRun = nil
end

local function postKeyDown(keycode, mods)
  local event = hs.eventtap.event.newKeyEvent(mods, keycode, true)
  if USER_DATA then
    event:setProperty(USER_DATA, OWN_EVENT_MARKER)
  end
  event:post()
end

-- Emit one repeat, then shorten the interval for the next one. Stops for good
-- once stopRepeat() (key-up) clears repeatRun.
local function tick()
  if not repeatRun then
    return
  end
  postKeyDown(repeatRun.keycode, repeatRun.mods)
  repeatRun.interval =
    math.max(repeatRun.timing.minMs, repeatRun.interval * repeatRun.timing.factor)
  repeatRun.timer = hs.timer.doAfter(repeatRun.interval / 1000, tick)
end

-- Which TUNING entry applies to the modifiers currently held, or nil if this
-- press should be left to macOS entirely. Cmd/Ctrl/Fn (and any combination
-- with them) always pass through; so does a variant switched off with `false`.
local function timingFor(flags)
  if flags.cmd or flags.ctrl or flags.fn then
    return nil
  end

  local leftRight = TUNING.leftRight
  local timing
  if flags.alt then
    -- Shift+Option is select-by-word: use option's timing, shift is only kept
    -- as a modifier on the re-emitted events.
    timing = leftRight.option
  elseif flags.shift then
    timing = leftRight.shift
  else
    timing = leftRight.plain
  end

  if timing == false or timing == nil then
    return nil
  end
  return timing
end

-- Only the modifiers we allow through, so a re-emitted event can never pick up
-- Cmd/Ctrl/Fn by accident.
local function modifiersFor(flags)
  local mods = {}
  if flags.shift then
    mods.shift = true
  end
  if flags.alt then
    mods.alt = true
  end
  return mods
end

local function onKeyEvent(event)
  if USER_DATA and event:getProperty(USER_DATA) == OWN_EVENT_MARKER then
    -- Our own synthetic repeat coming back through the tap: hand it on
    -- untouched. Returning true here would swallow the repeat we just posted.
    return false
  end

  local keycode = event:getKeyCode()
  if keycode ~= LEFT and keycode ~= RIGHT then
    return false
  end

  if event:getType() == KEY_UP then
    -- Always let the release through so the focused app sees it, and reset so
    -- the next press starts slow again.
    if repeatRun and repeatRun.keycode == keycode then
      stopRepeat()
    end
    return false
  end

  local flags = event:getFlags()
  local timing = timingFor(flags)

  if repeatRun and repeatRun.keycode == keycode then
    -- Native auto-repeat of a key we already suppressed: suppress these too
    -- (otherwise the linear repeat races ours), keep the current acceleration,
    -- but follow any modifier change (e.g. Shift pressed mid-hold).
    if not timing then
      stopRepeat()
      return false
    end
    repeatRun.mods = modifiersFor(flags)
    repeatRun.timing = timing
    return true
  end

  if not timing then
    return false
  end

  -- A different arrow is mid-run (Left held, Right just pressed): abandon that
  -- run and start a fresh one on this key.
  stopRepeat()

  repeatRun = {
    keycode = keycode,
    mods = modifiersFor(flags),
    timing = timing,
    interval = timing.startMs,
  }
  -- Fire one key-down immediately so the caret moves as soon as the key goes
  -- down, instead of only after startMs.
  postKeyDown(repeatRun.keycode, repeatRun.mods)
  repeatRun.timer = hs.timer.doAfter(repeatRun.interval / 1000, tick)
  return true
end

if not (LEFT and RIGHT) then
  hs.alert.show(
    "Hammerspoon: could not resolve the Left/Right keycodes (hs.keycodes.map); "
      .. "accelerated arrow repeat is off.",
    10
  )
end

local arrowRepeat = hs.eventtap.new({ KEY_DOWN, KEY_UP }, onKeyEvent)

if not arrowRepeat:start() then
  -- Without Accessibility permission the tap cannot be created at all. That is
  -- a one-time manual grant per machine: System Settings > Privacy & Security >
  -- Accessibility > enable Hammerspoon. After granting it, reload the config
  -- from the Hammerspoon menu bar icon ("Reload Config") and the tap is live.
  hs.alert.show(
    "Hammerspoon: accelerated arrow repeat needs Accessibility access "
      .. "(System Settings > Privacy & Security > Accessibility). Grant it, "
      .. "then reload the config from the Hammerspoon menu bar icon.",
    10
  )
end
