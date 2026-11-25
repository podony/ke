
#!/usr/bin/env python3
import os
from smbus2 import SMBus

from abc import ABC, abstractmethod

from openpilot.common.realtime import DT_TRML
from openpilot.common.numpy_fast import interp
from openpilot.system.swaglog import cloudlog
from openpilot.selfdrive.controls.lib.pid import PIDController

class BaseFanController(ABC):
  @abstractmethod
  def update(self, cur_temp: float, ignition: bool, max_cpu_load: float = 0.0) -> int:
    pass


class TiciFanController(BaseFanController):
  def __init__(self) -> None:
    super().__init__()
    cloudlog.info("Setting up TICI fan handler")

    self.last_ignition = False
    self.controller = PIDController(k_p=0, k_i=4e-3, k_f=1, rate=(1 / DT_TRML))

  def update(self, cur_temp: float, ignition: bool, max_cpu_load: float = 0.0) -> int:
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
  # Temp thresholds to control fan speed - high hysteresis
  # (lowered from upstream 50/65/80: battery-less build, quality fan - cool early)
  TEMP_THRS_H = [45., 60., 75., 10000]
  # Temp thresholds to control fan speed - low hysteresis
  TEMP_THRS_L = [40., 55., 70., 10000]
  # Fan speed options
  FAN_SPEEDS = [0, 16384, 32768, 65535]
  # Max per-core CPU usage (%) that counts as "under load" -> fan goes to MAX.
  # The installed fan is an expensive quality unit: no reason to save it,
  # cooling headroom beats throttling/heat stress on the battery-less device.
  LOAD_MAX_FAN_PCT = 40.0

  def __init__(self) -> None:
    super().__init__()
    self.is_oneplus = os.path.isfile('/ONEPLUS')
    cloudlog.info("Setting up EON fan handler")

    self.fan_speed = -1
    self.i2c_failed = False
    self.setup_eon_fan()

  def setup_eon_fan(self) -> None:
    os.system("echo 2 > /sys/module/dwc3_msm/parameters/otg_switch")
    if self.is_oneplus:
      bus = SMBus(7, force=True)
      bus.write_byte_data(0x21, 0x10, 0xf)   # mask all interrupts
      bus.write_byte_data(0x21, 0x03, 0x1)   # set drive current and global interrupt disable
      bus.write_byte_data(0x21, 0x02, 0x2)   # needed?
      bus.write_byte_data(0x21, 0x04, 0x4)   # manual override source

  def set_eon_fan(self, speed: int) -> None:
    if self.fan_speed != speed:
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

  def update(self, max_cpu_temp: float, ignition: bool, max_cpu_load: float = 0.0) -> int:
    # Under load (onroad/ignition or sustained high CPU): fan to MAX.
    # Expensive fan, battery-less device - cool hard, no fan-saving concerns.
    if ignition or max_cpu_load >= self.LOAD_MAX_FAN_PCT:
      if self.fan_speed != self.FAN_SPEEDS[-1]:
        self.set_eon_fan(self.FAN_SPEEDS[-1])
      return self.fan_speed

    new_speed_h = next(speed for speed, temp_h in zip(self.FAN_SPEEDS, self.TEMP_THRS_H) if temp_h > max_cpu_temp)
    new_speed_l = next(speed for speed, temp_l in zip(self.FAN_SPEEDS, self.TEMP_THRS_L) if temp_l > max_cpu_temp)

    if new_speed_h > self.fan_speed:
      self.set_eon_fan(new_speed_h)
    elif new_speed_l < self.fan_speed:
      self.set_eon_fan(new_speed_l)

    return self.fan_speed

class UnoFanController(BaseFanController):
  def __init__(self) -> None:
    super().__init__()
    cloudlog.info("Setting up UNO fan handler")

  def update(self, max_cpu_temp: float, ignition: bool, max_cpu_load: float = 0.0) -> int:
    new_speed = int(interp(max_cpu_temp, [40.0, 80.0], [0, 80]))

    if not ignition:
      new_speed = min(30, new_speed)

    return new_speed
