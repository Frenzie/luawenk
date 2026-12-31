# wenk

Touch gesture daemon in LuaJIT, a port of [gestures](https://github.com/natask/gestures). *Wenk* is Dutch for a sign made with a body movement, or in other words a type of gesture.

It reads `/dev/input/event*`, recognises swipes, pinches and taps on touchpads
and touchscreens, and runs the commands configured in `$GESTURES_CONFIG` or
`~/.config/gestures.conf`.

```bash
./wenk.lua                  # run
./wenk.lua debug            # everything
./wenk.lua debug gesture    # angle, slot, gesture or raw
./wenk.lua debug stop       # don't run any commands, just show the action
```

To read `/dev/input/event*` you need to be in the `input` group:


```
sudo usermod -aG input $USER
```

And log in again. The built-in keyboard and grab also need to be able to write to `/dev/uinput`. On my system that works because I have Steam installed, which adds the following rule:

```
$ cat /usr/lib/udev/rules.d/60-steam-input.rules | rg uinput
KERNEL=="uinput", SUBSYSTEM=="misc", TAG+="uaccess", OPTIONS+="static_node=uinput"
```

## Configuration

The config file is a faux Python object, similar to JSON. You can use single quotes and `#` comments. A short example:

```
{
  'touchpad': {
    'swipe': {
      '3': {
        't': ['xdotool key super+w'],
        'l': {
          'start': ['xdotool keydown alt', 'xdotool key Tab'],
          'update': {'l': ['xdotool key Left'], 'r': ['xdotool key Right']},
          'end': ['xdotool keyup alt'],
          'rep': 150
        }
      }
    },
    'pinch': {
      '2': {
        'i': {'start': ['xdotool key ctrl+minus']},
        'o': {'start': ['xdotool key ctrl+plus']}
      }
    }
  },
  'touchscreen': { ... }
}
```

From the outside in:

- `touchpad` or `touchscreen`. Each has its own set of gestures.
- `swipe` or `pinch`.
- The number of fingers. Swipes need at least three, pinches at least two, and five is the most.
- The direction. For a swipe that's `l`, `r`, `u`, `d` or one of the diagonals `lu`, `ld`, `ru`, `rd`. For a pinch it's `i` (in) or `o` (out). A tap is `t` under `swipe`, and is simply a list of commands.
- What to run and when: `start` when the gesture is recognised, `end` when you lift your fingers, and `update` every time you move a bit further while they're still down. `update` is split by the direction you're moving in at that moment, so you can go back and forth within one gesture.
- `rep` sets how far you have to move for the next `update`. It has to be a number, not a string. Smaller means more often.

There's also `pinch_deadzone_enabled`, which makes a pinch only count once every finger has moved. It's off unless you turn it on, either at the top level or for one kind of device.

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
