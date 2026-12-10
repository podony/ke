
#!/usr/bin/env python3
import os
import time
from smbus2 import SMBus

from abc import ABC, abstractmethod

from openpilot.common.realtime import DT_TRML
from openpilot.common.numpy_fast import interp
from openpilot.system.swaglog import cloudlog
from openpilot.selfdrive.controls.lib.pid import PIDController

class BaseFanController(ABC):
  @abstractmethod
  def update(self, cur_temp: float, ignition: bool) -> int:
    pass


class TiciFanController(BaseFanController):
  def __init__(self) -> None:
    super().__init__()
    cloudlog.info("Setting up TICI fan handler")

    self.last_ignition = False
    self.controller = PIDController(k_p=0, k_i=4e-3, k_f=1, rate=(1 / DT_TRML))

  def update(self, cur_temp: float, ignition: bool) -> int:
    self.controller.neg_limit = -(100 if ignition else 30)
    self.controller.pos_limit = -(30 if ignition else 0)

    if ignition != self.last_ignition:
      self.controller.reset()

    error = 70 - cur_temp
    fan_pwr_out = -int(self.controller.update(
                      error=error,
                      feedforward=interp(cur_temp, [60.0, 100.0], [0, -100])
                    ))

    self.last_ignition = ignition
    return fan_pwr_out

class EonFanController(BaseFanController):
  # POLICY (2026-11-26, user order; hardened 2026-12-10): the EON fan runs
  # ALWAYS at MAX, UNCONDITIONALLY.
  # The temp/load band policy is removed on purpose. On this device the
  # thermal zones thermald reads (thermal_config: cpu 10/12, gpu16, pm8994_tz)
  # DO NOT EXIST and read 0, so any temp-driven policy computes speed 0 and
  # actively writes "fan off" to the chip - the fan stopped while the device
  # overheated. Fan control was disabled in this fork for a reason; the only
  # safe software policy here is hard-wired MAX with periodic re-assert.
  # 2026-12-10: the old permanent-fail latch (one transient bus error at boot
  # = fan dead forever) is GONE. Failed writes are retried on the REASSERT_S
  # cadence forever, and the SMBus open itself is inside the try so a busy
  # /dev/i2c-7 can never crash thermald or silence the fan.
  FAN_SPEED_MAX = 65535
  # Re-write MAX every 10 s in case the chip state is lost (thermald loop = 0.5 s).
  # Also the RETRY cadence after a failed write - never once per loop.
  REASSERT_S = 10.0

  def __init__(self) -> None:
    super().__init__()
    self.is_oneplus = os.path.isfile('/ONEPLUS')
    cloudlog.info("Setting up EON fan handler (always-MAX policy)")

    # 0 (not -1): update() returns this and deviceState.fanSpeedPercentDesired
    # is UInt16 - a negative value would throw inside pycapnp and crash thermald.
    self.fan_speed = 0
    self.i2c_fail_count = 0
    self.last_attempt = 0.0
    self.setup_eon_fan()
    # spin the fan up immediately, don't wait for the first update()
    self.set_eon_fan(self.FAN_SPEED_MAX)

  def setup_eon_fan(self) -> None:
    os.system("echo 2 > /sys/module/dwc3_msm/parameters/otg_switch")
    if self.is_oneplus:
      bus = SMBus(7, force=True)
      bus.write_byte_data(0x21, 0x10, 0xf)   # mask all interrupts
      bus.write_byte_data(0x21, 0x03, 0x1)   # set drive current and global interrupt disable
      bus.write_byte_data(0x21, 0x02, 0x2)   # needed?
      bus.write_byte_data(0x21, 0x04, 0x4)   # manual override source

  def set_eon_fan(self, speed: int) -> None:
    # Attempt stamp at ENTRY (success or failure): update() gates on this, so
    # a failing bus retries at 1/REASSERT_S Hz, never once per 0.5 s loop.
    self.last_attempt = time.monotonic()
    # FIXME: this is such an ugly hack to get the right index
    val = speed // 16384

    try:
      bus = SMBus(7, force=True)
      try:
        if self.is_oneplus:
          bus.write_byte_data(0x21, 0x04, 0x2)
          bus.write_byte_data(0x21, 0x03, (val*2)+1)
          bus.write_byte_data(0x21, 0x04, 0x4)
        else:
          try:
            i = [0x1, 0x3 | 0, 0x3 | 0x08, 0x3 | 0x10][val]
            bus.write_i2c_block_data(0x3d, 0, [i])
          except OSError:
            # tusb320
            if val == 0:
              bus.write_i2c_block_data(0x67, 0xa, [0])
            else:
              bus.write_i2c_block_data(0x67, 0xa, [0x20])
              bus.write_i2c_block_data(0x67, 0x8, [(val - 1) << 6])
      finally:
        bus.close()
      if self.i2c_fail_count:
        cloudlog.info(f"EON fan I2C recovered after {self.i2c_fail_count} failed attempts")
        self.i2c_fail_count = 0
      self.fan_speed = speed
    except OSError:
      # no fan controller chip answering on the bus (or /dev/i2c-7 busy):
      # never crash thermald over the fan, log with backoff, keep retrying
      self.i2c_fail_count += 1
      if self.i2c_fail_count == 1 or self.i2c_fail_count % 60 == 0:
        cloudlog.exception(f"EON fan I2C write failed (attempt {self.i2c_fail_count}) - "
                           f"retrying every {self.REASSERT_S:.0f}s")

  def update(self, max_cpu_temp: float, ignition: bool) -> int:
    # ALWAYS MAX, temp and ignition deliberately ignored (see class comment).
    # Re-assert (and retry failed writes) on the REASSERT_S cadence only.
    if (time.monotonic() - self.last_attempt) > self.REASSERT_S:
      self.set_eon_fan(self.FAN_SPEED_MAX)
    return self.fan_speed

class UnoFanController(BaseFanController):
  def __init__(self) -> None:
    super().__init__()
    cloudlog.info("Setting up UNO fan handler")

  def update(self, max_cpu_temp: float, ignition: bool) -> int:
    new_speed = int(interp(max_cpu_temp, [40.0, 80.0], [0, 80]))

    if not ignition:
      new_speed = min(30, new_speed)

    return new_speed
