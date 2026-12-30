-- Grabs an evdev touchpad and mirrors it to a /dev/uinput clone, so the caller
-- decides which input frames the compositor gets to see.

local ffi = require("ffi")
local bit = require("bit")

ffi.cdef[[
typedef struct {
  long tv_sec, tv_usec;
  uint16_t type, code;
  int32_t value;
} wenk_clone_event_t;

typedef struct {
  int32_t value, minimum, maximum, fuzz, flat, resolution;
} wenk_clone_absinfo_t;

typedef struct {
  uint16_t code;
  wenk_clone_absinfo_t absinfo;
} wenk_clone_abs_setup_t;

typedef struct {
  uint16_t bustype, vendor, product, version;
  char name[80];
  uint32_t ff_effects_max;
} wenk_clone_setup_t;

typedef struct { long tv_sec, tv_nsec; } wenk_clone_timespec_t;

int open(const char *pathname, int flags, ...);
int close(int fd);
ssize_t write(int fd, const void *buf, size_t count);
int ioctl(int fd, unsigned long request, ...);
int clock_gettime(int clockid, wenk_clone_timespec_t *tp);
char *strerror(int errnum);
]]

local EV_SYN, EV_KEY, EV_ABS = 0x00, 0x01, 0x03
local SYN_REPORT = 0x00
local ABS_PRESSURE = 0x18
local ABS_MT_SLOT, ABS_MT_FIRST, ABS_MT_LAST = 0x2f, 0x30, 0x3d
local ABS_MT_TRACKING_ID = 0x39
local INPUT_PROP_MAX = 0x1f
-- BTN_TOUCH and BTN_TOOL_{FINGER,DOUBLETAP,TRIPLETAP,QUADTAP,QUINTTAP}
local TOUCH_KEYS = { 0x14a, 0x145, 0x14d, 0x14e, 0x14f, 0x148 }
local O_WRONLY, O_NONBLOCK = 1, 0x800
local CLOCK_MONOTONIC = 1
local EBUSY = 16

-- _IOC encoding of x86 and ARM
local function IOC(dir, group, nr, size)
  return dir * 0x40000000 + size * 0x10000 + group * 0x100 + nr
end
local E, U, READ, WRITE = 0x45, 0x55, 2, 1
local BITS_LEN = 96 -- enough for KEY_MAX
local EVIOCGID   = IOC(READ, E, 0x02, 8)
local EVIOCGNAME = IOC(READ, E, 0x06, 80)
local EVIOCGPROP = IOC(READ, E, 0x09, BITS_LEN)
local EVIOCGKEY  = IOC(READ, E, 0x18, BITS_LEN)
local EVIOCGRAB  = IOC(WRITE, E, 0x90, 4)
local function EVIOCGBIT(ev) return IOC(READ, E, 0x20 + ev, BITS_LEN) end
local function EVIOCGABS(abs) return IOC(READ, E, 0x40 + abs, 24) end
local function EVIOCGMTSLOTS(len) return IOC(READ, E, 0x0a, len) end
local UI_DEV_CREATE  = IOC(0, U, 1, 0)
local UI_DEV_SETUP   = IOC(WRITE, U, 3, ffi.sizeof("wenk_clone_setup_t"))
local UI_ABS_SETUP   = IOC(WRITE, U, 4, ffi.sizeof("wenk_clone_abs_setup_t"))
local UI_SET_EVBIT   = IOC(WRITE, U, 100, 4)
local UI_SET_PHYS    = IOC(WRITE, U, 108, ffi.sizeof("char *"))
local UI_SET_PROPBIT = IOC(WRITE, U, 110, 4)
local function UI_SET_BIT(nr) return IOC(WRITE, U, nr, 4) end

-- event type -> { highest code, UI_SET_*BIT number }
local TYPES = {
  [0x01] = { 0x2ff, 101 }, -- EV_KEY
  [0x02] = { 0x0f, 102 },  -- EV_REL
  [0x03] = { 0x3f, 103 },  -- EV_ABS
  [0x04] = { 0x07, 104 },  -- EV_MSC
  [0x05] = { 0x10, 109 },  -- EV_SW
  [0x11] = { 0x0f, 105 },  -- EV_LED
  [0x12] = { 0x07, 106 },  -- EV_SND
}

local M = {}

-- Set as the clone's "phys" so device discovery can tell clones apart.
M.PHYS = "wenk-clone"

local ts = ffi.new("wenk_clone_timespec_t[1]")

--- Monotonic time in seconds.
function M.now()
  ffi.C.clock_gettime(CLOCK_MONOTONIC, ts)
  return tonumber(ts[0].tv_sec) + tonumber(ts[0].tv_nsec) * 1e-9
end

local function errno_string()
  return ffi.string(ffi.C.strerror(ffi.errno()))
end

local function int(v) return ffi.cast("int", v) end

local function test_bit(bits, n)
  return bit.band(bits[bit.rshift(n, 3)], bit.lshift(1, bit.band(n, 7))) ~= 0
end

local Clone = {}
Clone.__index = Clone

local EVENT_SIZE = ffi.sizeof("wenk_clone_event_t")
local OUT_CAP = 1024

function Clone:flush()
  if self.n > 0 then
    ffi.C.write(self.ufd, self.out, self.n * EVENT_SIZE)
    self.n = 0
  end
end

function Clone:put(type, code, value)
  if self.n == OUT_CAP then self:flush() end
  local e = self.out[self.n]
  e.type, e.code, e.value = type, code, value
  self.n = self.n + 1
end

--- Forwards `count` raw input events as read from the grabbed device.
function Clone:write(events, count)
  ffi.C.write(self.ufd, events, count * EVENT_SIZE)
end

--- Makes the clone look untouched: all fingers lifted.
function Clone:neutralize()
  -- descending, so the clone's slot pointer ends up at 0
  for slot = self.nslots - 1, 0, -1 do
    self:put(EV_ABS, ABS_MT_SLOT, slot)
    self:put(EV_ABS, ABS_MT_TRACKING_ID, -1)
  end
  for _, key in ipairs(TOUCH_KEYS) do self:put(EV_KEY, key, 0) end
  self:put(EV_ABS, ABS_PRESSURE, 0)
  self:put(EV_SYN, SYN_REPORT, 0)
  self:flush()
end

--- Copies the grabbed device's current state to the clone. `slot` is the
--- slot the next forwarded event applies to. Untouched slots keep whatever
--- values the clone last saw: `self.stale[slot]` marks those that may differ
--- from the device, and needs another sync once the slot is touched.
function Clone:sync(slot, after_drop)
  local fd = self.fd
  local nslots = self.nslots
  for _, vals in ipairs(self.mt) do
    ffi.C.ioctl(fd, self.mtslots_req, vals)
  end
  local ids = self.mt[1] -- tracking ids; values start at index 1
  for s = 0, nslots - 1 do
    self:put(EV_ABS, ABS_MT_SLOT, s)
    if ids[s + 1] == -1 then
      self:put(EV_ABS, ABS_MT_TRACKING_ID, -1)
      if after_drop then self.stale[s] = true end
    else
      for _, vals in ipairs(self.mt) do
        self:put(EV_ABS, vals[0], vals[s + 1])
      end
      self.stale[s] = false
    end
  end
  self:put(EV_ABS, ABS_MT_SLOT, slot)

  local info = self.absinfo
  for _, code in ipairs(self.abs) do
    if ffi.C.ioctl(fd, EVIOCGABS(code), info) >= 0 then
      self:put(EV_ABS, code, info[0].value)
    end
  end
  local bits = self.bits
  ffi.fill(bits, BITS_LEN)
  if ffi.C.ioctl(fd, EVIOCGKEY, bits) >= 0 then
    for _, code in ipairs(self.keys) do
      self:put(EV_KEY, code, test_bit(bits, code) and 1 or 0)
    end
  end
  self:put(EV_SYN, SYN_REPORT, 0)
  self:flush()
end

--- The slot the device's next event applies to, as of the last event sent.
function Clone:device_slot()
  if ffi.C.ioctl(self.fd, EVIOCGABS(ABS_MT_SLOT), self.absinfo) < 0 then return 0 end
  return self.absinfo[0].value
end

--- Releases the grab and destroys the clone. Does not close the device fd.
function Clone:close()
  if self.ufd >= 0 then
    ffi.C.ioctl(self.fd, EVIOCGRAB, int(0))
    ffi.C.close(self.ufd)
    self.ufd = -1
  end
end

--- Grabs the open evdev device `fd` and creates its clone. Returns nil, a
--- reason, and whether trying again later can help.
function M.create(fd)
  local bits = ffi.new("uint8_t[?]", BITS_LEN)
  local absinfo = ffi.new("wenk_clone_absinfo_t[1]")

  if ffi.C.ioctl(fd, EVIOCGABS(ABS_MT_SLOT), absinfo) < 0 then
    return nil, "device has no multitouch slots", false
  end
  local nslots = absinfo[0].maximum + 1

  -- A grab mid-touch would leave the compositor with a touch that never ends.
  if ffi.C.ioctl(fd, EVIOCGKEY, bits) < 0 then
    return nil, "EVIOCGKEY: "..errno_string(), false
  end
  for i = 0, BITS_LEN - 1 do
    if bits[i] ~= 0 then return nil, "device is in use", true end
  end

  local path = os.getenv("WENK_UINPUT_PATH") or "/dev/uinput"
  local ufd = ffi.C.open(path, bit.bor(O_WRONLY, O_NONBLOCK))
  if ufd < 0 then return nil, "cannot open "..path..": "..errno_string(), false end

  local function fail(what, retry)
    local err = what..": "..errno_string()
    ffi.C.close(ufd)
    return nil, err, retry or false
  end

  local keys, abs, mt_codes = {}, {}, {}
  local abs_setup = ffi.new("wenk_clone_abs_setup_t[1]")
  for evtype, spec in pairs(TYPES) do
    local max, set_nr = spec[1], spec[2]
    ffi.fill(bits, BITS_LEN)
    local any = false
    if ffi.C.ioctl(fd, EVIOCGBIT(evtype), bits) >= 0 then
      for code = 0, max do
        if test_bit(bits, code) then
          if not any then
            any = true
            if ffi.C.ioctl(ufd, UI_SET_EVBIT, int(evtype)) < 0 then return fail("UI_SET_EVBIT") end
          end
          if ffi.C.ioctl(ufd, UI_SET_BIT(set_nr), int(code)) < 0 then return fail("UI_SET_*BIT") end
          if evtype == EV_KEY then
            keys[#keys+1] = code
          elseif evtype == EV_ABS then
            abs_setup[0].code = code
            if ffi.C.ioctl(fd, EVIOCGABS(code), absinfo) < 0 then return fail("EVIOCGABS") end
            abs_setup[0].absinfo = absinfo[0]
            if ffi.C.ioctl(ufd, UI_ABS_SETUP, abs_setup) < 0 then return fail("UI_ABS_SETUP") end
            if code >= ABS_MT_FIRST and code <= ABS_MT_LAST then
              mt_codes[#mt_codes+1] = code
            elseif code ~= ABS_MT_SLOT then
              abs[#abs+1] = code
            end
          end
        end
      end
    end
  end

  ffi.fill(bits, BITS_LEN)
  if ffi.C.ioctl(fd, EVIOCGPROP, bits) >= 0 then
    for prop = 0, INPUT_PROP_MAX do
      if test_bit(bits, prop) and ffi.C.ioctl(ufd, UI_SET_PROPBIT, int(prop)) < 0 then
        return fail("UI_SET_PROPBIT")
      end
    end
  end

  -- Same name and ids as the original, so per-device settings and quirks of
  -- the compositor carry over.
  local setup = ffi.new("wenk_clone_setup_t[1]")
  if ffi.C.ioctl(fd, EVIOCGID, setup) < 0 then return fail("EVIOCGID") end
  if ffi.C.ioctl(fd, EVIOCGNAME, ffi.cast("char *", setup[0].name)) < 0 then return fail("EVIOCGNAME") end
  setup[0].name[79] = 0
  if ffi.C.ioctl(ufd, UI_DEV_SETUP, setup) < 0 then return fail("UI_DEV_SETUP") end
  if ffi.C.ioctl(ufd, UI_SET_PHYS, M.PHYS) < 0 then return fail("UI_SET_PHYS") end

  if ffi.C.ioctl(fd, EVIOCGRAB, int(1)) < 0 then
    return fail("cannot grab device", ffi.errno() == EBUSY)
  end
  if ffi.C.ioctl(ufd, UI_DEV_CREATE) < 0 then
    local _, err = fail("UI_DEV_CREATE")
    ffi.C.ioctl(fd, EVIOCGRAB, int(0))
    return nil, err, false
  end

  -- EVIOCGMTSLOTS buffers: [0] = code, [1..nslots] = value per slot.
  -- Tracking ids go first, as that is the order the kernel reports in.
  table.sort(mt_codes, function(a, b)
    if (a == ABS_MT_TRACKING_ID) ~= (b == ABS_MT_TRACKING_ID) then
      return a == ABS_MT_TRACKING_ID
    end
    return a < b
  end)
  local mt = {}
  for i, code in ipairs(mt_codes) do
    mt[i] = ffi.new("int32_t[?]", nslots + 1)
    mt[i][0] = code
  end
  if #mt == 0 or mt[1][0] ~= ABS_MT_TRACKING_ID then
    local self = setmetatable({ fd = fd, ufd = ufd }, Clone)
    self:close()
    return nil, "device has no tracking ids", false
  end

  return setmetatable({
    fd = fd,
    ufd = ufd,
    nslots = nslots,
    keys = keys,
    abs = abs,
    mt = mt,
    mtslots_req = EVIOCGMTSLOTS((nslots + 1) * 4),
    stale = ffi.new("bool[?]", nslots),
    bits = bits,
    absinfo = absinfo,
    out = ffi.new("wenk_clone_event_t[?]", OUT_CAP),
    n = 0,
  }, Clone)
end

return M
