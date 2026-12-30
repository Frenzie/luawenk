-- Sends `xdotool key|keydown|keyup` commands through a /dev/uinput virtual
-- keyboard, which works on Wayland too. Key names are mapped to key positions
-- assuming a US QWERTY layout.

local ffi = require("ffi")
local bit = require("bit")

ffi.cdef[[
typedef struct {
  long tv_sec, tv_usec;
  uint16_t type, code;
  int32_t value;
} wenk_uinput_event_t;

typedef struct {
  uint16_t bustype, vendor, product, version;
  char name[80];
  uint32_t ff_effects_max;
} wenk_uinput_setup_t;

int open(const char *pathname, int flags, ...);
int close(int fd);
ssize_t write(int fd, const void *buf, size_t count);
int ioctl(int fd, unsigned long request, ...);
char *strerror(int errnum);
]]

local EV_SYN, EV_KEY = 0x00, 0x01
local SYN_REPORT = 0x00
local O_WRONLY, O_NONBLOCK = 1, 0x800
local BUS_VIRTUAL = 0x06

-- _IOC encoding of x86 and ARM
local function IOC(dir, nr, size)
  return dir * 0x40000000 + size * 0x10000 + 0x55 * 0x100 + nr -- 0x55 = 'U'
end
local UI_DEV_CREATE = IOC(0, 1, 0)
local UI_DEV_SETUP  = IOC(1, 3, ffi.sizeof("wenk_uinput_setup_t"))
local UI_SET_EVBIT  = IOC(1, 100, 4)
local UI_SET_KEYBIT = IOC(1, 101, 4)

-- X keysym name -> Linux key code
local KEYS = {
  Shift_L = 42,     -- KEY_LEFTSHIFT
  Shift_R = 54,     -- KEY_RIGHTSHIFT
  Control_L = 29,   -- KEY_LEFTCTRL
  Control_R = 97,   -- KEY_RIGHTCTRL
  Alt_L = 56,       -- KEY_LEFTALT
  Alt_R = 100,      -- KEY_RIGHTALT
  ISO_Level3_Shift = 100, -- KEY_RIGHTALT
  Super_L = 125,    -- KEY_LEFTMETA
  Super_R = 126,    -- KEY_RIGHTMETA
  -- xdotool aliases
  shift = 42,       -- KEY_LEFTSHIFT
  ctrl = 29,        -- KEY_LEFTCTRL
  control = 29,     -- KEY_LEFTCTRL
  alt = 56,         -- KEY_LEFTALT
  meta = 56,        -- KEY_LEFTALT
  altgr = 100,      -- KEY_RIGHTALT
  super = 125,      -- KEY_LEFTMETA
  win = 125,        -- KEY_LEFTMETA
  Escape = 1,       -- KEY_ESC
  BackSpace = 14,   -- KEY_BACKSPACE
  Tab = 15,         -- KEY_TAB
  Return = 28,      -- KEY_ENTER
  space = 57,       -- KEY_SPACE
  Caps_Lock = 58,   -- KEY_CAPSLOCK
  Num_Lock = 69,    -- KEY_NUMLOCK
  Scroll_Lock = 70, -- KEY_SCROLLLOCK
  Print = 99,       -- KEY_SYSRQ
  Pause = 119,      -- KEY_PAUSE
  Home = 102,       -- KEY_HOME
  Up = 103,         -- KEY_UP
  Page_Up = 104,    -- KEY_PAGEUP
  Prior = 104,      -- KEY_PAGEUP
  Left = 105,       -- KEY_LEFT
  Right = 106,      -- KEY_RIGHT
  End = 107,        -- KEY_END
  Down = 108,       -- KEY_DOWN
  Page_Down = 109,  -- KEY_PAGEDOWN
  Next = 109,       -- KEY_PAGEDOWN
  Insert = 110,     -- KEY_INSERT
  Delete = 111,     -- KEY_DELETE
  Menu = 127,       -- KEY_COMPOSE
  minus = 12,        -- KEY_MINUS
  equal = 13,        -- KEY_EQUAL
  bracketleft = 26,  -- KEY_LEFTBRACE
  bracketright = 27, -- KEY_RIGHTBRACE
  semicolon = 39,    -- KEY_SEMICOLON
  apostrophe = 40,   -- KEY_APOSTROPHE
  grave = 41,        -- KEY_GRAVE
  backslash = 43,    -- KEY_BACKSLASH
  comma = 51,        -- KEY_COMMA
  period = 52,       -- KEY_DOT
  slash = 53,        -- KEY_SLASH
  XF86AudioMute = 113,         -- KEY_MUTE
  XF86AudioLowerVolume = 114,  -- KEY_VOLUMEDOWN
  XF86AudioRaiseVolume = 115,  -- KEY_VOLUMEUP
  XF86AudioNext = 163,         -- KEY_NEXTSONG
  XF86AudioPlay = 164,         -- KEY_PLAYPAUSE
  XF86AudioPrev = 165,         -- KEY_PREVIOUSSONG
  XF86AudioStop = 166,         -- KEY_STOPCD
  XF86Back = 158,              -- KEY_BACK
  XF86Forward = 159,           -- KEY_FORWARD
  XF86Reload = 173,            -- KEY_REFRESH
  XF86MonBrightnessDown = 224, -- KEY_BRIGHTNESSDOWN
  XF86MonBrightnessUp = 225,   -- KEY_BRIGHTNESSUP
}

-- Keysyms that need Shift -> code of the unshifted key
local SHIFTED = {
  exclam = 2,        -- KEY_1
  at = 3,            -- KEY_2
  numbersign = 4,    -- KEY_3
  dollar = 5,        -- KEY_4
  percent = 6,       -- KEY_5
  asciicircum = 7,   -- KEY_6
  ampersand = 8,     -- KEY_7
  asterisk = 9,      -- KEY_8
  parenleft = 10,    -- KEY_9
  parenright = 11,   -- KEY_0
  underscore = 12,   -- KEY_MINUS
  plus = 13,         -- KEY_EQUAL
  braceleft = 26,    -- KEY_LEFTBRACE
  braceright = 27,   -- KEY_RIGHTBRACE
  colon = 39,        -- KEY_SEMICOLON
  quotedbl = 40,     -- KEY_APOSTROPHE
  asciitilde = 41,   -- KEY_GRAVE
  bar = 43,          -- KEY_BACKSLASH
  less = 51,         -- KEY_COMMA
  greater = 52,      -- KEY_DOT
  question = 53,     -- KEY_SLASH
}

local SHIFT = KEYS.Shift_L

local function add_run(chars, first)
  for i = 1, #chars do KEYS[chars:sub(i, i)] = first + i - 1 end
end
add_run("1234567890", 2)  -- KEY_1 .. KEY_0
add_run("qwertyuiop", 16) -- KEY_Q .. KEY_P
add_run("asdfghjkl", 30)  -- KEY_A .. KEY_L
add_run("zxcvbnm", 44)    -- KEY_Z .. KEY_M
for i = 1, 10 do KEYS["F"..i] = 58 + i end       -- KEY_F1 .. KEY_F10
KEYS.F11, KEYS.F12 = 87, 88                      -- KEY_F11, KEY_F12
for i = 13, 24 do KEYS["F"..i] = 170 + i end     -- KEY_F13 .. KEY_F24

-- xdotool ignores case for named keys
local KEYS_LOWER = {}
for name, code in pairs(KEYS) do
  if #name > 1 then KEYS_LOWER[name:lower()] = code end
end

local function lookup(name, out)
  local code = KEYS[name]
  if code then out[#out+1] = code; return true end
  code = SHIFTED[name]
  if not code and #name == 1 and name:match("%u") then
    code = KEYS[name:lower()] -- "A" means shift+a
  end
  if code then
    out[#out+1] = SHIFT
    out[#out+1] = code
    return true
  end
  code = KEYS_LOWER[name:lower()]
  if code then out[#out+1] = code; return true end
  return false
end

local M = {}

local MODES = {
  key     = { down = true,  up = true  },
  keydown = { down = true,  up = false },
  keyup   = { down = false, up = true  },
}

--- Returns a spec for emit(), or nil and a reason if the command has to be
--- run as a real xdotool instead.
function M.parse(argv)
  if argv[1] ~= "xdotool" then return nil, "not an xdotool command" end
  local mode = MODES[argv[2] or ""]
  if not mode then return nil, "unsupported xdotool subcommand" end
  local chords = {}
  for i = 3, #argv do
    local a = argv[i]
    if a == "--clearmodifiers" then
      -- no-op: a separate device has no held modifiers
    elseif a:sub(1, 1) == "-" and #a > 1 then
      return nil, "unsupported xdotool option "..a
    else
      local codes = {}
      for name in a:gmatch("[^+]+") do
        if not lookup(name, codes) then
          return nil, "unknown key name "..name
        end
      end
      if #codes == 0 then return nil, "empty key sequence" end
      chords[#chords+1] = codes
    end
  end
  if #chords == 0 then return nil, "no keys given" end
  return { down = mode.down, up = mode.up, chords = chords }
end

local fd = -1

local function errno_string()
  return ffi.string(ffi.C.strerror(ffi.errno()))
end

--- Call at startup: keys sent before the compositor has picked up the new
--- device are lost.
function M.init()
  if fd >= 0 then return true end
  local path = os.getenv("WENK_UINPUT_PATH") or "/dev/uinput"
  local f = ffi.C.open(path, bit.bor(O_WRONLY, O_NONBLOCK))
  if f < 0 then return nil, "cannot open "..path..": "..errno_string() end

  local function fail(what)
    local err = what..": "..errno_string()
    ffi.C.close(f)
    return nil, err
  end

  if ffi.C.ioctl(f, UI_SET_EVBIT, ffi.cast("int", EV_KEY)) < 0 then
    return fail("UI_SET_EVBIT")
  end
  local enabled = {}
  local function enable(code)
    if enabled[code] then return true end
    enabled[code] = true
    return ffi.C.ioctl(f, UI_SET_KEYBIT, ffi.cast("int", code)) >= 0
  end
  for _, tbl in ipairs({ KEYS, SHIFTED }) do
    for _, code in pairs(tbl) do
      if not enable(code) then return fail("UI_SET_KEYBIT") end
    end
  end

  local setup = ffi.new("wenk_uinput_setup_t[1]")
  setup[0].bustype = BUS_VIRTUAL
  setup[0].vendor  = 0x1209
  setup[0].product = 0x7765
  setup[0].version = 1
  ffi.copy(setup[0].name, "wenk virtual keyboard")
  if ffi.C.ioctl(f, UI_DEV_SETUP, setup) < 0 then return fail("UI_DEV_SETUP") end
  if ffi.C.ioctl(f, UI_DEV_CREATE) < 0 then return fail("UI_DEV_CREATE") end

  fd = f
  return true
end

function M.ready()
  return fd >= 0
end

function M.close()
  if fd >= 0 then
    ffi.C.close(fd)
    fd = -1
  end
end

local EVENT_SIZE = ffi.sizeof("wenk_uinput_event_t")

local function put(buf, n, code, value)
  buf[n].type, buf[n].code, buf[n].value = EV_KEY, code, value
  buf[n+1].type, buf[n+1].code, buf[n+1].value = EV_SYN, SYN_REPORT, 0
  return n + 2
end

--- Keys go down in the order written and come up in reverse.
function M.emit(spec)
  if fd < 0 then return nil, "virtual keyboard not initialised" end
  for _, codes in ipairs(spec.chords) do
    local count = #codes
    local buf = ffi.new("wenk_uinput_event_t[?]", count * 4)
    local n = 0
    if spec.down then
      for i = 1, count do n = put(buf, n, codes[i], 1) end
    end
    if spec.up then
      for i = count, 1, -1 do n = put(buf, n, codes[i], 0) end
    end
    local size = n * EVENT_SIZE
    if ffi.C.write(fd, buf, size) ~= size then
      return nil, "write to uinput failed: "..errno_string()
    end
  end
  return true
end

return M
