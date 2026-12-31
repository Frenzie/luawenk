# wenk

Touch gesture daemon in LuaJIT, a port of [gestures](https://github.com/natask/gestures). *Wenk* is Dutch for a sign made with a body movement, or in other words a type of gesture.

It reads `/dev/input/event*`, recognises swipes, pinches and taps on touchpads
and touchscreens, and runs the commands configured in `$GESTURES_CONFIG` or
`~/.config/gestures.conf`.

```bash
./wenk.lua                  # run
./wenk.lua debug gesture    # run with gesture logging
```

wenk needs read access to `/dev/input/event*` and, for the features below, write access to `/dev/uinput`.

## Built-in keyboard

On Wayland `xdotool` only reaches X11 windows, so wenk sends key commands through a virtual keyboard of its own. The configuration stays the same:

```
xdotool key ctrl+shift+Tab super+w
xdotool keydown ctrl+alt
xdotool keyup Alt
```

- Keys are sent by position on a US QWERTY layout.
- Anything else is run as a normal command: other `xdotool` subcommands, options other than `--clearmodifiers`, unknown key names, other programs.
- Without `/dev/uinput`, or with `WENK_UINPUT=0`, `xdotool` is run as before.

## Grab

Normally the compositor sees the same touches as wenk, which is annoying with the default swipes in KWin (that can't be disabled). With `grab` wenk takes the device for itself and passes touches on through a copy, leaving out configured gestures. The approach was technically taken from
[InputActions](https://github.com/taj-ny/InputActions), though if I'd known that was all it did I needn't have looked there. ;-)

```
{
  'grab': 'True',            # all devices
  'touchpad': {
    'grab': 'False',         # or per device kind
    ...
  }
}
```

Hidden from the compositor:

- Three or more fingers, once a finger count with any `swipe` or `pinch` command is down. Larger counts go with it.
- A two-finger pinch, from the moment it is recognised.

On a touchscreen the start of every touch is held back for 50 ms to count the fingers, so other touches arrive 50 ms late. A third finger landing after that lifts the ones already shown.

Good to know:

- The compositor lists the device twice under the same name.
- On `SIGINT`, `SIGTERM` or `SIGHUP` wenk waits up to two seconds for fingers to leave grabbed devices; a second signal stops it at once.
- If wenk hangs, a grabbed device is dead until `kill -9`.

## Tests

```bash
luajit test_arena.lua   # gesture recognition
luajit test_grab.lua    # grab
```
