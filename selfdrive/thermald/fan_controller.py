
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
  # POLICY (2026-11-26, user order): the EON fan runs ALWAYS at MAX.
  # The temp/load band policy is removed on purpose. On this device the
  # thermal zones thermald reads (thermal_config: cpu 10/12, gpu16, pm8994_tz)
  # DO NOT EXIST and read 0, so any temp-driven policy computes speed 0 and
  # actively writes "fan off" to the chip - the fan stopped while the device
  # overheated. Fan control was disabled in this fork for a reason; the only
  # safe software policy here is hard-wired MAX with periodic re-assert.
  FAN_SPEED_MAX = 65535
  # Re-write MAX every 10 s in case the chip state is lost (thermald loop = 0.5 s)
  REASSERT_S = 10.0

  def __init__(self) -> None:
    super().__init__()
    self.is_oneplus = os.path.isfile('/ONEPLUS')
    cloudlog.info("Setting up EON fan handler (always-MAX policy)")

    self.fan_speed = -1
    self.i2c_failed = False
    self.last_write = 0.0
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
    if self.i2c_failed:
      return
    # FIXME: this is such an ugly hack to get the right index
    val = speed // 16384

    bus = SMBus(7, force=True)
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
        try:
          if val == 0:
            bus.write_i2c_block_data(0x67, 0xa, [0])
          else:
            bus.write_i2c_block_data(0x67, 0xa, [0x20])
            bus.write_i2c_block_data(0x67, 0x8, [(val - 1) << 6])
        except OSError:
          # no fan controller chip on the bus: never crash thermald over the
          # fan, log once and leave the speed unchanged
          bus.close()
          if not self.i2c_failed:
            self.i2c_failed = True
            cloudlog.exception("EON fan I2C write failed - fan control disabled")
          return
    bus.close()
    self.fan_speed = speed
    self.last_write = time.monotonic()

  def update(self, max_cpu_temp: float, ignition: bool) -> int:
    # ALWAYS MAX, temp and ignition deliberately ignored (see class comment).
    # Re-assert periodically in case the chip state is lost.
    if self.fan_speed != self.FAN_SPEED_MAX or (time.monotonic() - self.last_write) > self.REASSERT_S:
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
