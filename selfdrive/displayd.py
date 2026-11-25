#!/usr/bin/env python3
# EON backlight idle-off (battery-less heat management).
#
# Turns the LCD backlight off after an idle window with no touch input and
# restores it on the next touch. Only the backlight lamp dies: openpilot
# keeps running (logging, panda, controls all live), so the device is fully
# functional with the screen dark - roughly 1-2W + panel heat removed.
#
# Safety gate: NEVER blanks while started/onroad (IsOnroad=1). A dark screen
# while driving is unacceptable, so onroad keeps the backlight lit
# unconditionally, and if the backlight is off when the car starts, it is
# restored immediately.
#
# Wake tap: Linux evdev broadcasts to all readers, so the touch that wakes
# the screen is ALSO delivered to _ui. Treat the first tap after blank as a
# wake tap, not a button press.
#
# Config is a plain file, NOT a Params key - a new Params key would require
# the params.cc/params_min.cc whitelist and a params_pyx.so rebuild:
#   /data/params/dp_display_conf   one line: "<enabled> <idle_secs>"  e.g. "1 300"
# Missing/garbage file = defaults (enabled=1, 300s). Toggle: scripts/eon_display.sh
#
# Backlight node: first writable /sys/class/backlight/*/brightness (EON:
# panel0-backlight). While off we re-assert 0 every loop because Android
# auto-brightness can otherwise overwrite our write.
import glob
import os
import select
import time

CONF_PATH = "/data/params/dp_display_conf"
DEFAULT_ENABLED = 1
DEFAULT_SECS = 300
MIN_SECS = 10
LOOP_DT = 1.0


def read_conf(path=CONF_PATH):
  try:
    with open(path) as f:
      parts = f.read().split()
    enabled = 1 if parts[0] in ("1", "on", "true") else 0
    secs = max(MIN_SECS, int(parts[1]))
    return enabled, secs
  except (OSError, IndexError, ValueError):
    return DEFAULT_ENABLED, DEFAULT_SECS


def find_backlight():
  for d in sorted(glob.glob("/sys/class/backlight/*")):
    b = os.path.join(d, "brightness")
    try:
      if os.access(b, os.W_OK):
        return b
    except OSError:
      pass
  return None


def step(idle, off, activity, started, enabled, secs):
  """Pure state machine, unit-tested by _display_idle/harness_display_policy.py.
  Returns (idle, off, action) with action in none|off|on|reassert."""
  idle = 0 if activity else idle + 1
  if started or not enabled:
    # onroad or feature off: the screen must be lit
    return (idle, False, "on") if off else (idle, False, "none")
  if off:
    return (idle, False, "on") if activity else (idle, True, "reassert")
  if idle >= secs:
    return (idle, True, "off")
  return (idle, False, "none")


def open_inputs():
  fds = {}
  for dev in sorted(glob.glob("/dev/input/event*")):
    try:
      fds[os.open(dev, os.O_RDONLY | os.O_NONBLOCK)] = dev
    except OSError:
      pass
  return fds


def main():
  from openpilot.common.params import Params  # lazy: keeps module import light for the harness
  params = Params()

  bl_path = None
  fds = open_inputs()
  idle, off, saved = 0, False, None

  while True:
    if bl_path is None:
      bl_path = find_backlight()
    if not fds:
      fds = open_inputs()

    # wait up to LOOP_DT for any input event on any device (touch, buttons)
    activity = False
    rlist = []
    try:
      rlist, _, _ = select.select(list(fds), [], [], LOOP_DT)
    except (OSError, ValueError):
      pass
    for fd in rlist:
      try:
        if os.read(fd, 4096):
          activity = True
      except OSError:
        try:
          os.close(fd)
        except OSError:
          pass
        fds.pop(fd, None)

    started = params.get_bool("IsOnroad")
    enabled, secs = read_conf()
    idle, off, action = step(idle, off, activity, started, enabled, secs)

    if bl_path is not None and action in ("off", "reassert"):
      try:
        with open(bl_path) as f:
          cur = int(f.read().strip())
        if cur > 0:
          saved = cur
        with open(bl_path, "w") as f:
          f.write("0")
      except (OSError, ValueError):
        pass
    elif bl_path is not None and action == "on":
      try:
        with open(os.path.join(os.path.dirname(bl_path), "max_brightness")) as f:
          mx = int(f.read().strip())
        with open(bl_path, "w") as f:
          f.write(str(saved if saved else mx))
      except (OSError, ValueError):
        pass


if __name__ == "__main__":
  main()
