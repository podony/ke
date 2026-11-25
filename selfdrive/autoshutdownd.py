#!/usr/bin/env python3
import os
import time
import cereal.messaging as messaging
from openpilot.common.params import Params


def main():
  # Gated by the dragonpilot UI toggle (both keys already whitelisted in
  # params.cc/params_min.cc, defaults set by manager.py: off / 30 minutes):
  #   dp_device_auto_shutdown      0/1
  #   dp_device_auto_shutdown_in   minutes
  # The old hardcoded 60s killer powered off battery-less bench setups (no
  # USB, offroad) with no way to stop it, and printed its counter every 5s.
  shutdown_count = 0
  device_state_sock = messaging.sub_sock('deviceState')
  params = Params()

  while 1:
    msg = messaging.recv_sock(device_state_sock, wait=True)
    if msg is not None:
      if not msg.deviceState.usbOnline and not msg.deviceState.started:
        shutdown_count += 5
      else:
        shutdown_count = 0
    else:
      shutdown_count = 0

    enabled = params.get_bool("dp_device_auto_shutdown")
    if not enabled:
      shutdown_count = 0

    try:
      shutdown_at = max(60, int(params.get("dp_device_auto_shutdown_in") or 30) * 60)
    except (TypeError, ValueError):
      shutdown_at = 30 * 60

    if enabled and shutdown_count >= shutdown_at > 0:
      os.system('LD_LIBRARY_PATH="" svc power shutdown')

    time.sleep(5)


if __name__ == "__main__":
  main()
