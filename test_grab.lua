#!/usr/bin/env luajit
-- test_grab.lua
-- Tests which input frames wenk.lua passes on from a grabbed touchpad, using
-- a FIFO as the device and a recording stand-in for uinput_clone.
--
-- Usage: luajit test_grab.lua [/path/to/wenk.lua]

local ffi = require("ffi")
ffi.cdef[[int setenv(const char *name, const char *value, int overwrite);]]

local EV_SYN, EV_ABS = 0, 3
local ABS_MT_SLOT = 0x2f
local ABS_MT_POSITION_X = 0x35
local ABS_MT_POSITION_Y = 0x36
local ABS_MT_TRACKING_ID = 0x39
local LIFT = 0xFFFFFFFF

local FIFO = "/tmp/wenk_test_grab_ev"
local CFG = "/tmp/wenk_test_grab_config"

-- ================= stand-in for uinput_clone =================
local log = {}      -- "sync", "neutralize" or "frame" per thing the clone was sent
local clock = 0
local held = 0
local clone = {}
function clone:feed() end
function clone:frame_done(mode)
  if mode == "hold" then
    held = held + 1
  elseif mode == "forward" then
    self:release_held()
    log[#log+1] = "frame"
  end
end
function clone:release_held()
  for _ = 1, held do log[#log+1] = "frame" end
  held = 0
end
function clone:drop_held() held = 0 end
function clone:neutralize() log[#log+1] = "neutralize" end
function clone:sync() log[#log+1] = "sync" end
function clone:refresh() log[#log+1] = "refresh" end
function clone:close() end
package.loaded["uinput_clone"] = {
  PHYS = "wenk-clone",
  now = function() return clock end,
  create = function() return clone end,
}

local function load_wenk(path)
  local f = assert(io.open(path, "rb"), "cannot open "..path)
  local src = f:read("*a")
  f:close()
  local idx = assert(src:find("if pcall(debug.getlocal", 1, true), "guard not found in "..path)
  src = src:sub(1, idx - 1).."return { create_device = create_device }\n"
  return assert(loadstring(src, "@"..path))()
end

-- ================= event streams =================
local usec = 0
local function frame(events)
  local parts = {}
  events[#events+1] = { EV_SYN, 0, 0 }
  for _, ev in ipairs(events) do
    local e = ffi.new("struct input_event")
    e.time.tv_sec = 1 + math.floor(usec / 1e6)
    e.time.tv_usec = usec % 1e6
    e.type, e.code, e.value = ev[1], ev[2], ev[3]
    parts[#parts+1] = ffi.string(e, ffi.sizeof(e))
  end
  usec = usec + 10000
  return table.concat(parts)
end

local function down(n, x)
  local out = {}
  for f = 0, n - 1 do
    out[#out+1] = frame({
      { EV_ABS, ABS_MT_SLOT, f }, { EV_ABS, ABS_MT_TRACKING_ID, 100 + f },
      { EV_ABS, ABS_MT_POSITION_X, x }, { EV_ABS, ABS_MT_POSITION_Y, 400 },
    })
  end
  return table.concat(out), n
end

local function move(n, from, to, step)
  local out, frames = {}, 0
  for x = from, to, step do
    for f = 0, n - 1 do
      out[#out+1] = frame({
        { EV_ABS, ABS_MT_SLOT, f }, { EV_ABS, ABS_MT_POSITION_X, x },
        { EV_ABS, ABS_MT_POSITION_Y, 400 },
      })
      frames = frames + 1
    end
  end
  return table.concat(out), frames
end

local function spread(steps)
  local out = {}
  for i = 1, steps do
    for f = 0, 1 do
      out[#out+1] = frame({
        { EV_ABS, ABS_MT_SLOT, f }, { EV_ABS, ABS_MT_POSITION_X, 500 + (f * 2 - 1) * 12 * i },
        { EV_ABS, ABS_MT_POSITION_Y, 400 },
      })
    end
  end
  return table.concat(out), steps * 2
end

local function lift(n)
  usec = usec + 30000 -- past the debounce
  local out = {}
  for f = 0, n - 1 do
    out[#out+1] = frame({ { EV_ABS, ABS_MT_SLOT, f }, { EV_ABS, ABS_MT_TRACKING_ID, LIFT } })
  end
  return table.concat(out), n
end

-- ================= harness =================
local dev

local function feed(data)
  local f = assert(io.open(FIFO, "wb"))
  f:write(data)
  f:close()
  for _ = 1, 3 do dev.read_available() end
end

local function count(what)
  local n = 0
  for _, entry in ipairs(log) do
    if entry == what then n = n + 1 end
  end
  return n
end

local function check(name, cond, detail)
  if not cond then
    error(name..": "..detail.." (log: "..table.concat(log, " ")..")", 0)
  end
end

local function scenario(mod, name, fn, kind)
  os.execute("rm -f "..FIFO.."; mkfifo "..FIFO)
  log, clock, held = {}, 100, 0
  dev = assert(mod.create_device(FIFO, 1, kind or "touchpad"), "create_device failed")
  fn(name)
  dev.close()
  io.stderr:write(string.format("  %-34s OK\n", name))
end

local function main(path)
  local f = assert(io.open(CFG, "wb"))
  f:write([[
{
  'touchpad': {
    'grab': 'True',
    'swipe': { '3': { 'l': { 'start': ['true'] }, 't': ['true'] } },
    'pinch': { '2': { 'i': { 'start': ['true'] }, 'o': { 'start': ['true'] } } }
  },
  'touchscreen': {
    'grab': 'True',
    'swipe': { '3': { 'l': { 'start': ['true'] }, 't': ['true'] } }
  }
}
]])
  f:close()
  ffi.C.setenv("GESTURES_CONFIG", CFG, 1)
  local mod = load_wenk(path)
  io.stderr:write("testing "..path.."\n")

  scenario(mod, "unconfigured gesture passes", function(name)
    local d, nd = down(2, 600)
    local m, nm = move(2, 600, 960, 20)
    local l, nl = lift(2)
    feed(d..m..l)
    check(name, log[1] == "sync", "clone not synced before the first frame")
    check(name, count("frame") == nd + nm + nl, "frames were dropped")
    check(name, count("neutralize") == 0 and not dev.deadline(), "clone was reset")
  end)

  scenario(mod, "configured 2f pinch is blocked late", function(name)
    local d, nd = down(2, 500)
    local m, nm = spread(15)
    feed(d..m)
    local passed = count("frame")
    check(name, passed > nd and passed < nd + nm, "expected frames to pass until the pinch was recognised")
    check(name, dev.deadline() ~= nil, "no reset scheduled")
  end)

  scenario(mod, "configured swipe is blocked", function(name)
    local d, nd = down(3, 600)
    feed(d..(move(3, 600, 240, -20)))
    local passed = count("frame")
    check(name, passed == nd - 1, "frames passed after the third finger came down")
    check(name, dev.deadline() == 100.2, "no reset scheduled")

    dev.tick(100.1)
    check(name, count("neutralize") == 0, "reset came too early")
    dev.tick(100.2)
    check(name, count("neutralize") == 1 and not dev.deadline(), "clone was not reset")

    feed((move(3, 240, 200, -20))..(lift(3)))
    check(name, count("frame") == passed, "frames passed while fingers were still down")

    feed((down(1, 300))..(lift(1)))
    check(name, log[#log - 2] == "sync", "clone not synced when forwarding resumed")
    check(name, count("frame") == passed + 2, "frames after the gesture were dropped")
    check(name, count("neutralize") == 1, "clone was reset twice")
  end)

  scenario(mod, "configured tap is blocked", function(name)
    local d, nd = down(3, 500)
    feed(d..(lift(3)))
    check(name, count("frame") == nd - 1, "frames passed after the third finger came down")
    check(name, dev.deadline() ~= nil, "no reset scheduled")

    -- touched again before the reset: it has to happen first
    feed((down(1, 300)))
    local n = #log
    check(name, log[n - 2] == "neutralize" and log[n - 1] == "sync" and log[n] == "frame",
      "expected neutralize, sync, frame")
    check(name, not dev.deadline(), "reset still pending")
  end)

  scenario(mod, "lost events drop the frame", function(name)
    local d, nd = down(1, 300)
    feed(d..frame({
      { EV_ABS, ABS_MT_POSITION_X, 320 }, { EV_SYN, 3, 0 }, { EV_ABS, ABS_MT_POSITION_X, 340 },
    }))
    check(name, count("frame") == nd and log[#log] == "refresh", "incomplete frame was passed on")
    feed((move(1, 360, 360, 20)))
    local n = #log
    check(name, log[n - 1] == "sync" and log[n] == "frame", "clone not synced after lost events")
  end)

  scenario(mod, "touchscreen: touch is held back", function(name)
    local d, nd = down(1, 300)
    local m, nm = move(1, 300, 340, 20)
    feed(d..m)
    check(name, count("frame") == 0, "frames passed before the hold ran out")
    check(name, dev.deadline() == 100.05, "no release scheduled")
    dev.tick(100.05)
    check(name, count("frame") == nd + nm and not dev.deadline(), "held frames were not released")
    feed((move(1, 360, 400, 20))..(lift(1)))
    check(name, count("frame") == nd + nm + 3 + 1, "later frames were not passed on")
    check(name, count("neutralize") == 0, "clone was reset")
  end, "touchscreen")

  scenario(mod, "touchscreen: gesture is never shown", function(name)
    feed((down(3, 600))..(move(3, 600, 240, -20))..(lift(3)))
    dev.tick(100.05)
    check(name, count("frame") == 0, "gesture frames were passed on")
    check(name, count("neutralize") == 0, "clone was reset though it saw nothing")
    check(name, log[#log] == "sync" and count("sync") == 2, "clone not synced once the fingers were up")
    feed((down(1, 300)))
    check(name, count("frame") == 0 and dev.deadline() ~= nil, "next touch was not held back")
  end, "touchscreen")

  scenario(mod, "touchscreen: late finger lifts the rest", function(name)
    local d, nd = down(2, 600)
    feed(d)
    dev.tick(100.05)
    check(name, count("frame") == nd, "held frames were not released")
    feed(frame({
      { EV_ABS, ABS_MT_SLOT, 2 }, { EV_ABS, ABS_MT_TRACKING_ID, 102 },
      { EV_ABS, ABS_MT_POSITION_X, 600 }, { EV_ABS, ABS_MT_POSITION_Y, 400 },
    }))
    check(name, log[#log] == "neutralize", "clone was not reset at once")
    check(name, count("frame") == nd, "frames passed after the third finger came down")
  end, "touchscreen")

  os.execute("rm -f "..FIFO.." "..CFG)
  io.stderr:write("PASS: grabbed devices forward and block as expected.\n")
end

main(arg and arg[1] or "wenk.lua")
