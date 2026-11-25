#!/usr/bin/env python3
import os
import time
import datetime

from openpilot.common.params import Params
from openpilot.system.hardware.eon.hardware import getprop
from openpilot.system.swaglog import cloudlog

def main():
  prev = b""
  params = Params()
  while True:
    with open("/dev/__properties__", 'rb') as f:
      cur = f.read()

    if cur != prev:
      prev = cur

      # 0 for shutdown, 1 for reboot
      prop = getprop("sys.shutdown.requested")
      if prop is not None and len(prop) > 0:
        os.system("pkill -9 loggerd")
        params.put("LastSystemShutdown", f"'{prop}' {datetime.datetime.now()}")
        os.sync()

        time.sleep(120)
        cloudlog.error('shutdown false positive')
        break

    # 2026-11-25 heat audit: this read pulls the whole ~1MB /dev/__properties__
    # blob; at 10Hz it was 10MB/s of pure polling I/O onroad. 1Hz still catches
    # sys.shutdown.requested well before the 120s grace below matters.
    time.sleep(1.0)

if __name__ == "__main__":
  main()
