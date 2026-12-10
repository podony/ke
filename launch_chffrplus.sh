#!/usr/bin/bash

if [ -z "$BASEDIR" ]; then
  BASEDIR="/data/openpilot"
fi

source "$BASEDIR/launch_env.sh"

# EON marker: this launcher is only installed on the Bolt EON (Termux)
if [ ! -f /EON ]; then
  touch /EON
fi


DIR="$( cd "$( dirname "${BASH_SOURCE[0]}" )" >/dev/null && pwd )"

# Upload EON diagnostic logs to GitHub logs/ branch (non-fatal, WiFi required).
# Logic lives in scripts/eon_upload_logs.sh so controlsd's crash handler and
# manual runs use the exact same path.
function upload_eon_logs {
  bash "$BASEDIR/scripts/eon_upload_logs.sh" >> /data/params/eon_log_upload.txt 2>&1
}

# No-SSH fallback channel: serve curated diag files over USB ethernet/RNDIS.
# PC side: bash fetch_eon_logs.sh  (curl http://172.30.1.1:8099/<file>)
# Only copies of diag .txt files are exposed — never /data/params itself.
function serve_eon_logs {
  local servedir="/data/params/eon_serve"
  mkdir -p "$servedir"
  (
    while true; do
      for f in eon_ssh_diag.txt eon_apk_diag.txt eon_carlist_diag.txt \
               eon_controlsd_crash.txt eon_controlsd_stage.txt eon_manager_boot.log \
               eon_diag_report.txt eon_libs_diag.txt eon_log_upload.txt eon_boot_hw.txt; do
        [ -s "/data/params/$f" ] && cp -f "/data/params/$f" "$servedir/$f"
      done
      [ -s "$BASEDIR/eon_logs/summary.txt" ] && cp -f "$BASEDIR/eon_logs/summary.txt" "$servedir/summary.txt"
      sleep 20
    done
  ) &
  ( cd "$servedir" && python3 -m http.server 8099 >/dev/null 2>&1 ) &
}

# EON: spin the phone's own fan to MAX at the very start of boot (2026-12-10,
# user order "무조건 full 파워 쿨러"). thermald's EonFanController keeps the fan
# at MAX forever, but it only comes up AFTER this whole launch chain (symlink
# fix, params_pyx verify/minutes-long build, build.py) - the boot window was
# uncooled. Best-effort here: fan chip 0x3d first, TUSB320 0x67 fallback
# (same register values as EonFanController's MAX path). Never fails the boot.
function eon_fan_max {
  local PY=""
  for cand in python3 /data/data/com.termux/files/usr/bin/python3 /system/comma/usr/bin/python3; do
    command -v "$cand" >/dev/null 2>&1 && { PY="$cand"; break; }
  done
  [ -z "$PY" ] && { echo "$(date) fan_max SKIPPED: no python3" >> /data/params/eon_boot_hw.txt; return 0; }
  "$PY" - >> /data/params/eon_boot_hw.txt 2>&1 <<'PYEOF'
import datetime
try:
    from smbus2 import SMBus
    bus = SMBus(7, force=True)
    try:
        bus.write_i2c_block_data(0x3d, 0, [0x13])    # fan chip, val=3 -> MAX
        via = "0x3d"
    except OSError:
        bus.write_i2c_block_data(0x67, 0xa, [0x20])  # TUSB320 fallback, MAX
        bus.write_i2c_block_data(0x67, 0x8, [0x80])
        via = "0x67"
    bus.close()
    print(datetime.datetime.now(), "fan MAX via", via)
except Exception as e:
    print(datetime.datetime.now(), "fan MAX FAILED:", repr(e))
PYEOF
}

# EON: drop the cpufreq governors from the kernel default "performance"
# (2026-12-10, user order after 95C on-road WITH the fan confirmed spinning at
# MAX). Live-verified 2026-11-25: all 4 Krait cores sat at scaling_governor
# =performance, i.e. pinned at max frequency 24/7 - the single biggest CPU
# heat source found in the audit. "interactive" is the stock Android governor
# on this SoC family: hysteresis-based, it jumps to max on load spikes, so
# controlsd/pandad latency is what stock EON always had. Fall back to
# "conservative" if the kernel lacks interactive; NEVER write a governor the
# kernel does not list. Result is logged for post-boot verification.
function eon_cpufreq_governor {
  local gov=""
  for cand in interactive conservative; do
    if grep -qw "$cand" /sys/devices/system/cpu/cpu0/cpufreq/scaling_available_governors 2>/dev/null; then
      gov="$cand"; break
    fi
  done
  if [ -z "$gov" ]; then
    echo "$(date) cpufreq governor SKIPPED: neither interactive nor conservative available ($(cat /sys/devices/system/cpu/cpu0/cpufreq/scaling_available_governors 2>/dev/null))" >> /data/params/eon_boot_hw.txt
    return 0
  fi
  for cpu in /sys/devices/system/cpu/cpu[0-9]*; do
    [ -f "$cpu/cpufreq/scaling_governor" ] || continue
    echo "$gov" > "$cpu/cpufreq/scaling_governor" 2>/dev/null
  done
  echo "$(date) cpufreq governor -> $gov; now: $(for g in /sys/devices/system/cpu/cpu*/cpufreq/scaling_governor; do cat "$g" 2>/dev/null; done | tr '\n' ' ')" >> /data/params/eon_boot_hw.txt
}

# Onboarding gate guarantee (EON): thermald NEVER goes onroad unless
#   HasAcceptedTerms == terms_version ("2") AND
#   CompletedTrainingVersion == training_version ("0.2.0") or Passive
# (selfdrive/thermald/thermald.py startup_conditions). While the gate is
# closed IsOnroad stays 0 forever: camerad/controlsd/modeld never start and
# the UI sits on the initial "waiting" screen even with panda + ignition OK.
# A /data/params wipe (device reset) recreates these as the manager defaults
# "0"/"0", and the training wizard that normally sets them is only reachable
# onroad -> circular lockout (this is what bricked onroad after the
# 2026-11-13 reset; ke-2225-era devices still had the accepted values).
# This fork has no stock Passive=1 default, so guarantee the accepted values
# on EVERY boot (idempotent: only rewrites mismatched values, old value is
# logged). Both stores are written: Python reads flat /data/params/<key>,
# the prebuilt C++ UI reads /data/params/d/<key>. Bytes must match
# system/version.py exactly (no trailing newline).
function ensure_onboard_gate {
  mkdir -p /data/params/d 2>/dev/null
  fix_gate_param() {
    local key="$1" want="$2" cur=""
    for base in /data/params/d /data/params; do
      cur=$(cat "$base/$key" 2>/dev/null)
      if [ "$cur" != "$want" ]; then
        printf '%s' "$want" > "$base/$key" 2>/dev/null && \
          echo "$(date) onboard-gate: $key '$cur' -> '$want' ($base)" >> /data/params/eon_onboard_gate.txt
      fi
    done
  }
  fix_gate_param HasAcceptedTerms 2
  fix_gate_param CompletedTrainingVersion 0.2.0
}

function two_init {
  fix_openpilot_symlinks "$BASEDIR"

  # open the thermald onroad gate before manager starts (see above)
  ensure_onboard_gate

  # Upload diagnostic logs to GitHub logs/ branch (non-fatal)
  upload_eon_logs &
  # Serve the same logs over USB for the PC (no SSH needed)
  serve_eon_logs &

  # convert to no ir ctrl param
  if [ -f /data/media/0/no_ir_ctrl ]; then
    echo -n 1 > /data/params/d/dp_device_no_ir_ctrl
  fi

  mount -o remount,rw /system
  # font installer
  if [ -f /EON ]; then
    if [ ! -f /system/fonts/NotoSansCJKtc-Regular.otf ]; then
      rm -fr /system/fonts/NotoSansTC*.otf
      rm -fr /system/fonts/NotoSansSC*.otf
      rm -fr /system/fonts/NotoSansKR*.otf
      rm -fr /system/fonts/NotoSansJP*.otf
      cp -rf /data/openpilot/selfdrive/assets/fonts/NotoSansCJKtc-* /system/fonts/
      cp -rf /data/openpilot/selfdrive/assets/fonts/fonts.xml /system/etc/fonts.xml
      chmod 644 /system/etc/fonts.xml
      chmod 644 /system/fonts/NotoSansCJKtc-*
    fi
  fi

  # openpilot ssh key installer
  # Re-install if the param file is missing OR empty (a previous failed
  # boot can leave an empty file, which would otherwise stay empty forever).
  # Diagnostics: /tmp is wiped on reboot, keep ssh diag in /data/params.
  SSHDIAG=/data/params/eon_ssh_diag.txt
  # NOTE: $SSHD was referenced 15 times below but never assigned, so every
  # ">> $SSHD" diagnostic died with an ambiguous-redirect error. Bind it here.
  SSHD=$SSHDIAG
  # Merge public keys into the GithubSshKeys param instead of overwriting it:
  # keep every existing key line, add any missing keys from $1, drop duplicate
  # lines, and never write a private-key line. This preserves the COMMA user
  # key that stock EON put in the param across a BRUNCH (re)install.
  merge_ssh_keys() {
    local sk_src="$1"
    local sk_tmp="/data/params/d/GithubSshKeys.tmp"
    [ -n "$sk_src" ] && [ -f "$sk_src" ] || return 0
    # `&& echo` guards: a source without a trailing newline would fuse its
    # last key line with the next file's first line before sort runs.
    { [ -f /data/params/d/GithubSshKeys ] && cat /data/params/d/GithubSshKeys && echo
      cat "$sk_src" && echo
    } | tr -d '\r' | grep -v 'PRIVATE KEY' | grep -v '^[[:space:]]*$' | sort -u > "$sk_tmp"
    if [ -s "$sk_tmp" ]; then
      cat "$sk_tmp" > /data/params/d/GithubSshKeys
    fi
    rm -f "$sk_tmp"
    return 0
  }
  install_authkeys() {
    # Push the param key into every authorized_keys an sshd variant may read.
    # Termux sshd authenticates root against $HOME/.ssh/authorized_keys
    # (/data/data/com.termux/files/home) - NOT /root, which is not writable
    # on Termux; NEOS sshd uses /root/.ssh. Cover both plus the raw param
    # copy. Missing the Termux location is why ssh was refused even with a
    # non-empty GithubSshKeys param.
    #
    # MERGE, never blind-append: `cat param >> authorized_keys` corrupts the
    # file when the target lacks a trailing newline - the last existing key
    # and the first param key fuse into one garbage line and BOTH stop
    # working (the "ssh key changed after install" lockout). Merge existing
    # + param through dedup and write atomically instead.
    merge_authkeys() {
      local tgt="$1" dir tmp
      dir="$(dirname "$tgt")"
      mkdir -p "$dir" 2>/dev/null || return 0
      chmod 700 "$dir" 2>/dev/null
      tmp="$tgt.merge.tmp"
      { [ -f "$tgt" ] && cat "$tgt" && echo; cat /data/params/d/GithubSshKeys && echo; } \
        | tr -d '\r' | grep -v 'PRIVATE KEY' | grep -v '^[[:space:]]*$' | sort -u > "$tmp" 2>/dev/null
      if [ -s "$tmp" ]; then
        cat "$tmp" > "$tgt"
        chmod 600 "$tgt" 2>/dev/null
      fi
      rm -f "$tmp"
    }
    merge_authkeys /data/params/d/authorized_keys
    for h in /data/data/com.termux/files/home "$HOME" /root; do
      [ -d "$h" ] || continue
      merge_authkeys "$h/.ssh/authorized_keys" || continue
      echo "$(date) authkeys -> $h ($(wc -c < "$h/.ssh/authorized_keys") bytes)" >> $SSHD
    done
  }
  persist_hostkeys() {
    # Keep sshd host keys stable across builds/reinstalls. A regenerated
    # host key (pkg reinstall, fresh Termux data) is what makes the PC's
    # known_hosts reject the device after a build. Stash keys in
    # /data/params (survives everything below /data/openpilot churn) and
    # restore them whenever sshd's etc dir lost them.
    HK_STORE=/data/params/ssh_hostkeys
    HK_DIR=""
    for cand in /data/data/com.termux/files/usr/etc/ssh /system/etc/ssh /usr/etc/ssh /etc/ssh; do
      if [ -d "$cand" ]; then HK_DIR="$cand"; break; fi
    done
    [ -n "$HK_DIR" ] || return 0
    mkdir -p "$HK_STORE" 2>/dev/null || return 0
    for k in "$HK_STORE"/ssh_host_*_key; do
      [ -f "$k" ] || continue
      t="$HK_DIR/$(basename "$k")"
      if [ ! -f "$t" ]; then
        cp "$k" "$t" 2>/dev/null && chmod 600 "$t" 2>/dev/null
        echo "$(date) restored host key $(basename "$k") -> $HK_DIR" >> $SSHD
      fi
    done
    for k in "$HK_DIR"/ssh_host_*_key; do
      [ -f "$k" ] || continue
      [ -f "$HK_STORE/$(basename "$k")" ] || cp "$k" "$HK_STORE/" 2>/dev/null
    done
    if ! ls "$HK_DIR"/ssh_host_*_key >/dev/null 2>&1; then
      KEYGEN=""
      for cand in ssh-keygen /data/data/com.termux/files/usr/bin/ssh-keygen /system/bin/ssh-keygen; do
        command -v "$cand" >/dev/null 2>&1 && { KEYGEN="$cand"; break; }
      done
      if [ -n "$KEYGEN" ]; then
        "$KEYGEN" -t ed25519 -f "$HK_STORE/ssh_host_ed25519_key" -N '' -q 2>>$SSHD
        cp "$HK_STORE"/ssh_host_ed25519_key* "$HK_DIR/" 2>/dev/null
        echo "$(date) generated fresh host key (store + $HK_DIR)" >> $SSHD
      fi
    fi
  }
  if [ ! -f /data/params/d/GithubSshKeys ] || [ ! -s /data/params/d/GithubSshKeys ]; then
    echo "two_init: ssh keys (re)install path entered" >> $SSHD
    [ ! -f "$BASEDIR/system/comma/home/setup_keys" ] && echo "BASEDIR setup_keys file MISSING: $BASEDIR/system/comma/home/setup_keys" >> $SSHD
    echo -n openpilot > /data/params/d/GithubUsername
    SETUP_KEYS="/system/comma/home/setup_keys"
    if [ ! -f "$SETUP_KEYS" ] && [ -f "$BASEDIR/system/comma/home/setup_keys" ]; then
      mkdir -p /system/comma/home
      cp -f "$BASEDIR/system/comma/home/setup_keys" "$SETUP_KEYS"
      echo "copied setup_keys from $BASEDIR -> $SETUP_KEYS" >> $SSHD
    fi
    if [ -f "$SETUP_KEYS" ]; then
      merge_ssh_keys "$SETUP_KEYS"
    fi
    # Fallback: if the key file is still empty, write it directly from the
    # repo copy so an empty GithubSshKeys can never persist.
    if [ ! -s /data/params/d/GithubSshKeys ] && [ -f "$BASEDIR/system/comma/home/setup_keys" ]; then
      merge_ssh_keys "$BASEDIR/system/comma/home/setup_keys"
      echo "fallback: merged key directly from BASEDIR ($(wc -c < /data/params/d/GithubSshKeys) bytes)" >> $SSHD
    fi
    echo -n 1 > /data/params/d/SshEnabled
    setprop persist.neos.ssh 1 2>/dev/null || true
    echo "wrote GithubSshKeys ($(wc -c < /data/params/d/GithubSshKeys) bytes)" >> $SSHD
    if [ ! -s /data/params/d/GithubSshKeys ]; then
      echo "ERROR: GithubSshKeys is STILL EMPTY after all fallbacks" >> $SSHD
    fi
  else
    echo "two_init: ssh keys already present, skipped" >> $SSHD
  fi

  # Final guarantee: the param file must never be empty. This runs on EVERY
  # boot regardless of the branch taken above, and writes the raw file
  # directly (independent of the params .so key table).
  # Runs on EVERY boot even when the param is already non-empty, so keys added
  # to setup_keys later (e.g. the COMMA user key) reach the auth file without
  # deleting keys already present there (merge + dedup, never overwrite).
  if [ -f "$BASEDIR/system/comma/home/setup_keys" ]; then
    merge_ssh_keys "$BASEDIR/system/comma/home/setup_keys"
    echo "final check: merged GithubSshKeys ($(wc -c < /data/params/d/GithubSshKeys) bytes)" >> $SSHD
  fi
  if [ -s /data/params/d/GithubSshKeys ]; then
    install_authkeys
  fi

  # Belt-and-suspenders SSH bring-up (double/triple redundant):
  #  1) Android init may not start sshd on this Termux EON, so also launch
  #     it directly from here if it is not already listening on 8022.
  #  2) Make the param key readable by any sshd variant: copy to the
  #     conventional authorized_keys locations as well.
  #  3) Ensure the sshd config (if present) points at our key file.
  if [ -f /data/params/d/GithubSshKeys ]; then
    install_authkeys
    persist_hostkeys

    if ! (echo > /dev/tcp/127.0.0.1/8022) 2>/dev/null; then
      SSHD_BIN=""
      for cand in /system/bin/sshd /usr/bin/sshd /usr/local/bin/sshd /data/data/com.termux/files/usr/bin/sshd; do
        if [ -x "$cand" ]; then SSHD_BIN="$cand"; break; fi
      done
      if [ -n "$SSHD_BIN" ]; then
        nohup "$SSHD_BIN" -D -e >> /data/params/eon_ssh_diag.txt 2>&1 &
        echo "launched $SSHD_BIN pid=$!" >> $SSHD
      else
        echo "no sshd binary found, trying termux pkg install openssh" >> $SSHD
        PKG=""
        for cand in /data/data/com.termux/files/usr/bin/pkg /system/bin/pkg /usr/bin/pkg; do
          if [ -x "$cand" ]; then PKG="$cand"; break; fi
        done
        if [ -n "$PKG" ]; then
          "$PKG" install -y openssh >> /data/params/eon_ssh_diag.txt 2>&1 || true
          for cand in /data/data/com.termux/files/usr/bin/sshd /usr/bin/sshd /usr/local/bin/sshd; do
            if [ -x "$cand" ]; then SSHD_BIN="$cand"; break; fi
          done
          if [ -n "$SSHD_BIN" ]; then
            nohup "$SSHD_BIN" -D -e >> /data/params/eon_ssh_diag.txt 2>&1 &
            echo "launched $SSHD_BIN after pkg install pid=$!" >> $SSHD
          else
            echo "pkg install ran but sshd still missing - see diag" >> $SSHD
          fi
        else
          echo "no pkg binary found either" >> $SSHD
        fi
      fi
    else
      echo "sshd already listening on 8022" >> $SSHD
    fi
  fi

  # watchdog: termux sessions are killed when backgrounded; re-check
  # the ssh key AND the ssh port every 60s for 10 minutes. Extracted to
  # scripts/eon_ssh_watchdog.sh: the old inline sh -c string blind-appended
  # keys (cat >> authorized_keys), which fuses two keys into one garbage
  # line when the target lacks a trailing newline - the exact mechanism of
  # "ssh key changed after install" lockouts. The script merges instead.
  nohup bash "$BASEDIR/scripts/eon_ssh_watchdog.sh" "$BASEDIR" >> /data/params/eon_ssh_diag.txt 2>&1 &
  echo "ssh watchdog started (key refill + sshd, 60s x 10)" >> $SSHD

  # params split-brain: Python stores params FLAT (/data/params/<key>) but the
  # prebuilt C++ UI reads/writes /data/params/d/<key> (strace-verified). Without
  # a sync the UI dropdown never sees dp_car_list and UI switch toggles never
  # reach Python. Sync once now (before manager writes dp_car_list the loop
  # picks it up within seconds) and keep syncing forever.
  bash "$BASEDIR/scripts/eon_params_sync.sh" --once 2>/dev/null
  nohup bash "$BASEDIR/scripts/eon_params_sync.sh" 5 >> /data/params/eon_params_sync.txt 2>&1 &
  echo "params sync started (flat <-> d/, 5s)" >> $SSHD
  if [ ! -f /ONEPLUS ] && ! $(grep -q "letv" /proc/cmdline); then
    sed -i -e 's#/dev/input/event1#/dev/input/event2#g' ~/.bash_profile
    touch /ONEPLUS
  else
    if [ ! -f /LEECO ]; then
      touch /LEECO
    fi
  fi
  mount -o remount,r /system

  # always update to the latest update.zip
  if [ -f /ONEPLUS ]; then
    cp -f "$BASEDIR/system/hardware/eon/update.zip" "/data/media/0/update.zip"
  fi

  # set IO scheduler
  setprop sys.io.scheduler noop
  for f in /sys/block/*/queue/scheduler; do
    echo noop > $f
  done

  # *** shield cores 2-3 ***

  # TODO: should we enable this?
  # offline cores 2-3 to force recurring timers onto the other cores
  #echo 0 > /sys/devices/system/cpu/cpu2/online
  #echo 0 > /sys/devices/system/cpu/cpu3/online
  #echo 1 > /sys/devices/system/cpu/cpu2/online
  #echo 1 > /sys/devices/system/cpu/cpu3/online

  # android gets two cores
  echo 0-1 > /dev/cpuset/background/cpus
  echo 0-1 > /dev/cpuset/system-background/cpus
  echo 0-1 > /dev/cpuset/foreground/cpus
  echo 0-1 > /dev/cpuset/foreground/boost/cpus
  echo 0-1 > /dev/cpuset/android/cpus

  # openpilot gets all the cores
  echo 0-3 > /dev/cpuset/app/cpus

  # mask off 2-3 from RPS and XPS - Receive/Transmit Packet Steering
  echo 3 | tee  /sys/class/net/*/queues/*/rps_cpus
  echo 3 | tee  /sys/class/net/*/queues/*/xps_cpus

  # *** set up governors ***

  # 2026-11-25 heat audit: forcing "performance" pins DDR/memlat/GPU clocks
  # at max (comma's own comment below: +50mW offroad, +500mW onroad).
  # REVERTED to the kernel/Android defaults (scaling / thermal-aware
  # governors) to cut EON heat. The m4m max_freq CAP below is kept - it
  # lowers the ceiling instead of pinning it. Uncomment the governor lines
  # if on-road testing shows camera/modeld bandwidth stalls.
  # +50mW offroad, +500mW onroad for 30% more RAM bandwidth
  #echo "performance" > /sys/class/devfreq/soc:qcom,cpubw/governor
  # available freq:
  # 192000000 307200000 384000000 441600000 537600000 614400000 691200000
  # 768000000 844800000 902400000 979200000 "1056000000" 1132800000
  # 1190400000 1286400000 1363200000 1440000000 1516800000 1593600000
  if [ -f /ONEPLUS ]; then
    echo 1363200 > /sys/class/devfreq/soc:qcom,m4m/max_freq
  else
    echo 1056000 > /sys/class/devfreq/soc:qcom,m4m/max_freq
  fi
  #echo "performance" > /sys/class/devfreq/soc:qcom,m4m/governor

  # unclear if these help, but they don't seem to hurt
  #echo "performance" > /sys/class/devfreq/soc:qcom,memlat-cpu0/governor
  #echo "performance" > /sys/class/devfreq/soc:qcom,memlat-cpu2/governor

  # GPU
  #echo "performance" > /sys/class/devfreq/b00000.qcom,kgsl-3d0/governor

  # /sys/class/devfreq/soc:qcom,mincpubw is the only one left at "powersave"
  # it seems to gain nothing but a wasted 500mW

  # *** set up IRQ affinities ***

  # Collect RIL and other possibly long-running I/O interrupts onto CPU 1
  echo 1 > /proc/irq/78/smp_affinity_list # qcom,smd-modem (LTE radio)
  echo 1 > /proc/irq/33/smp_affinity_list # ufshcd (flash storage)
  echo 1 > /proc/irq/35/smp_affinity_list # wifi (wlan_pci)
  echo 1 > /proc/irq/6/smp_affinity_list  # MDSS

  # USB traffic needs realtime handling on cpu 3
  [ -d "/proc/irq/733" ] && echo 3 > /proc/irq/733/smp_affinity_list
  if [ -f /ONEPLUS ]; then
    [ -d "/proc/irq/736" ] && echo 3 > /proc/irq/736/smp_affinity_list # USB for OP3T
  fi

  # GPU and camera get cpu 2
  CAM_IRQS="177 178 179 180 181 182 183 184 185 186 192"
  for irq in $CAM_IRQS; do
    echo 2 > /proc/irq/$irq/smp_affinity_list
  done
  echo 2 > /proc/irq/193/smp_affinity_list # GPU

  # give GPU threads RT priority
  for pid in $(pgrep "kgsl"); do
    chrt -f -p 52 $pid
  done

  # the flippening!
  LD_LIBRARY_PATH="" content insert --uri content://settings/system --bind name:s:user_rotation --bind value:i:1

  # disable bluetooth
  service call bluetooth_manager 8

  # wifi scan
  wpa_cli IFNAME=wlan0 SCAN

  # install missing libs
  LIB_PATH="/data/openpilot/system/hardware/eon/libs"
  LIBDIAG="/data/params/eon_libs_diag.txt"
  # site-packages location depends on the image: NEOS ships
  # /system/comma/usr/lib/python3.8, BRUNCH runs on Termux
  # (/data/data/com.termux/files/usr/lib/python3.X). Ask the interpreter
  # itself; a hardcoded NEOS path silently installs into nothing on Termux,
  # which leaves strenum missing -> every car brand import fails -> empty
  # car list and no fingerprint candidates.
  PY_BIN=""
  PY_LIB_DEST=""
  for cand in python3 /system/comma/usr/bin/python3 /data/data/com.termux/files/usr/bin/python3; do
    if command -v "$cand" >/dev/null 2>&1; then
      d=$("$cand" -c 'import site; print(site.getsitepackages()[0])' 2>/dev/null)
      if [ -n "$d" ] && [ -d "$d" ]; then
        PY_BIN="$cand"
        PY_LIB_DEST="$d"
        break
      fi
    fi
  done
  if [ -z "$PY_LIB_DEST" ]; then
    PY_LIB_DEST="/system/comma/usr/lib/python3.8/site-packages"
  fi
  echo "$(date) python=$PY_BIN site=$PY_LIB_DEST" >> "$LIBDIAG"
  # /system is only a mount point on NEOS; on Termux remount fails harmlessly
  mount -o remount,rw /system 2>/dev/null || true

  install_pylib() {
    # $1 = module dir/file name inside $LIB_PATH (tar.gz or bare file)
    local m="$1"
    if [ -d "$PY_LIB_DEST/$m" ] || [ -f "$PY_LIB_DEST/$m" ]; then
      return 0
    fi
    echo "Installing $m..."
    if [ -f "$LIB_PATH/$m.tar.gz" ]; then
      tar -zxf "$LIB_PATH/$m.tar.gz" -C "$PY_LIB_DEST/" 2>>"$LIBDIAG"
      echo "$(date) install $m rc=$?" >> "$LIBDIAG"
    elif [ -f "$LIB_PATH/$m" ]; then
      cp -f "$LIB_PATH/$m" "$PY_LIB_DEST/" 2>>"$LIBDIAG"
      echo "$(date) copy $m rc=$?" >> "$LIBDIAG"
    else
      echo "$(date) install $m SKIPPED: no artifact in $LIB_PATH" >> "$LIBDIAG"
    fi
  }

  install_pylib tomli
  # libgfortran (NEOS-only lib dir; skip silently on Termux)
  if [ -d /system/comma/usr/lib ] && [ ! -f "/system/comma/usr/lib/libgfortran.so.5.0.0" ]; then
    echo "Installing libgfortran..."
    tar -zxf "$LIB_PATH/libgfortran.tar.gz" -C /system/comma/usr/lib/ 2>>"$LIBDIAG"
    echo "$(date) install libgfortran rc=$?" >> "$LIBDIAG"
  fi
  # mapd
  install_pylib opspline
  install_pylib overpy
  # laika
  install_pylib hatanaka
  install_pylib ncompress.cpython-38.so
  install_pylib importlib_resources
  install_pylib zipp.py
  # updated
  install_pylib markdown_it
  install_pylib mdurl
  # panda
  install_pylib spidev.cpython-38.so
  # StrEnum in values.py - every car brand import depends on this;
  # if the tarball path failed, try pip as a last resort (pure python pkg).
  install_pylib strenum
  if [ ! -d "$PY_LIB_DEST/strenum" ] && [ -n "$PY_BIN" ]; then
    echo "$(date) strenum missing, trying pip fallback" >> "$LIBDIAG"
    "$PY_BIN" -m pip install --no-input strenum >> "$LIBDIAG" 2>&1
    echo "$(date) pip strenum rc=$?" >> "$LIBDIAG"
  fi
  mount -o remount,r /system 2>/dev/null || true

  # osm server
  if [ -f /data/params/d/dp_mapd ]; then
    dp_mapd=`cat /data/params/d/dp_mapd`
    if [ $dp_mapd == "1" ]; then
      MODULE="osm-3s_v0.7.56"
      if [ ! -d /data/media/0/osm/ ]; then
        tar -vxf "/data/openpilot/system/hardware/eon/libs/$MODULE.tar.xz" -C /data/media/0/
        mv "/data/media/0/$MODULE" /data/media/0/osm
      fi
    fi
  fi

  # Check for NEOS update
  if [ -f /LEECO ] && [ $(< /VERSION) != "$REQUIRED_NEOS_VERSION" ]; then
    echo "Installing NEOS update"
    NEOS_PY="$DIR/system/hardware/eon/neos.py"
    MANIFEST="$DIR/system/hardware/eon/neos.json"
    $NEOS_PY --swap-if-ready $MANIFEST
    $DIR/system/hardware/eon/updater $NEOS_PY $MANIFEST
  fi

  # One-time fix for a subset of OP3T with gyro orientation offsets.
  # Remove and regenerate qcom sensor registry. Only done on OP3T mainboards.
  # Performed exactly once. The old registry is preserved just-in-case, and
  # doubles as a flag denoting we've already done the reset.
  if [ -f /ONEPLUS ] && [ ! -f "/persist/comma/op3t-sns-reg-backup" ]; then
    echo "Performing OP3T sensor registry reset"
    mv /persist/sensors/sns.reg /persist/comma/op3t-sns-reg-backup &&
      rm -f /persist/sensors/sensors_settings /persist/sensors/error_log /persist/sensors/gyro_sensitity_cal &&
      echo "restart" > /sys/kernel/debug/msm_subsys/slpi &&
      sleep 5  # Give Android sensor subsystem a moment to recover
  fi

  # make sure we have the latest os version number.
  mount -o remount,rw /system
  echo -n "$REQUIRED_NEOS_VERSION" > /VERSION
  mount -o remount,r /system
}

function fix_openpilot_symlinks {
  # In git, openpilot/{common,selfdrive,system,third_party,tools} are symlinks
  # to the real trees (../common etc.). A plain `git clone` on a filesystem
  # that does not honor symlinks (e.g. a Windows checkout re-copied) turns
  # them into tiny text files, which breaks every `import openpilot.*`.
  # Re-create them here so device boot never depends on how the repo arrived.
  local d="$1"
  [ -n "$d" ] || d="$BASEDIR"
  [ -d "$d/openpilot" ] || return 0
  # NOTE the ../ prefix: the link lives inside $d/openpilot/, so the target
  # must be relative to that directory. Targets without ../ point the link at
  # itself (openpilot/common -> common), which is exactly what broke every
  # `import openpilot.*` and kept the manager from starting.
  local pairs="common:../common selfdrive:../selfdrive/ system:../system/ third_party:../third_party tools:../tools"
  local pair link target
  for pair in $pairs; do
    link="$d/openpilot/${pair%%:*}"
    target="${pair#*:}"
    if [ -f "$link" ] && [ ! -L "$link" ]; then
      rm -f "$link" 2>/dev/null
      ln -s "$target" "$link" 2>/dev/null
      echo "fixed openpilot symlink: $link -> $target"
    elif [ -L "$link" ] && [ ! -e "$link" ]; then
      # dangling or self-referential link: plain ln -s would fail on the
      # existing name, so remove and re-create it
      rm -f "$link" 2>/dev/null
      ln -s "$target" "$link" 2>/dev/null
      echo "replaced broken openpilot symlink: $link -> $target"
    elif [ ! -e "$link" ] && [ ! -L "$link" ]; then
      ln -s "$target" "$link" 2>/dev/null
    fi
  done
}


function agnos_init {
  # wait longer for weston to come up
  if [ -f "$BASEDIR/prebuilt" ]; then
    sleep 3
  fi

  # TODO: move this to agnos
  sudo rm -f /data/etc/NetworkManager/system-connections/*.nmmeta

  # set success flag for current boot slot
  sudo abctl --set_success

  # Check if AGNOS update is required
  if [ $(< /VERSION) != "$AGNOS_VERSION" ]; then
    AGNOS_PY="$DIR/system/hardware/tici/agnos.py"
    MANIFEST="$DIR/system/hardware/tici/agnos.json"
    if $AGNOS_PY --verify $MANIFEST; then
      sudo reboot
    fi
    $DIR/system/hardware/tici/updater $AGNOS_PY $MANIFEST
  fi
}

function launch {
  # Remove orphaned git lock if it exists on boot
  [ -f "$DIR/.git/index.lock" ] && rm -f $DIR/.git/index.lock

  # fix openpilot symlink tree before anything imports python
  fix_openpilot_symlinks "$DIR"

  # fan to MAX + governors off "performance" before ANY heavy boot work
  # (params_pyx build etc. run minutes before thermald comes up)
  eon_fan_max
  eon_cpufreq_governor

  # Pull time from panda
  $DIR/selfdrive/boardd/set_time.py

  # Check to see if there's a valid overlay-based update available. Conditions
  # are as follows:
  #
  # 1. The BASEDIR init file has to exist, with a newer modtime than anything in
  #    the BASEDIR Git repo. This checks for local development work or the user
  #    switching branches/forks, which should not be overwritten.
  # 2. The FINALIZED consistent file has to exist, indicating there's an update
  #    that completed successfully and synced to disk.

  if [ -f "${BASEDIR}/.overlay_init" ]; then
    find ${BASEDIR}/.git -newer ${BASEDIR}/.overlay_init | grep -q '.' 2> /dev/null
    if [ $? -eq 0 ]; then
      echo "${BASEDIR} has been modified, skipping overlay update installation"
    else
      if [ -f "${STAGING_ROOT}/finalized/.overlay_consistent" ]; then
        if [ ! -d /data/safe_staging/old_openpilot ]; then
          echo "Valid overlay update found, installing"
          LAUNCHER_LOCATION="${BASH_SOURCE[0]}"

          mv $BASEDIR /data/safe_staging/old_openpilot
          mv "${STAGING_ROOT}/finalized" $BASEDIR
          cd $BASEDIR

          echo "Restarting launch script ${LAUNCHER_LOCATION}"
          unset REQUIRED_NEOS_VERSION
          unset AGNOS_VERSION
          exec "${LAUNCHER_LOCATION}"
        else
          echo "openpilot backup found, not updating"
          # TODO: restore backup? This means the updater didn't start after swapping
        fi
      fi
    fi
  fi

  # handle pythonpath
  ln -sfn $(pwd) /data/pythonpath
  export PYTHONPATH="$PWD"

  # hardware specific init
  if [ -f /EON ]; then
    two_init
  elif [ -f /TICI ]; then
    tici_init
  fi

  # EON: params_pyx.so must be bionic-linked and carry the dp_cam_decel keys.
  # The committed .so (from 2225) already satisfies this, so the full
  # Cython+g++ rebuild is now the EXCEPTION, not the rule: a minutes-long
  # 4-core compile on every boot was the single biggest load/heat source on
  # the battery-less device. Verify the existing .so first (import + key
  # check, ~1s); rebuild only when it is missing, older than its sources,
  # or fails verification. nice -n 19 keeps the rest of the boot responsive
  # in the rare rebuild case.
  #
  # CRITICAL: a FAILED rebuild must not leave a half-written .so behind, or
  # every python process that imports openpilot.common.params dies with a
  # .so import error and the whole UI looks broken (empty car list, empty
  # ssh keys param, missing menus). Back up the working .so first and restore
  # it if the rebuild does not end with SUCCESS.
  #
  # NOTE: the SUCCESS check runs against a PER-BOOT log (/tmp), not the
  # append-only /data/params log - an old SUCCESS line used to mask a fresh
  # FAILED build.
  if [ -f /EON ] && [ -f "$DIR/build_params_pyx.sh" ]; then
    BUILD_LOG=/tmp/eon_params_build_once.log
    : > "$BUILD_LOG"
    NEEDS_BUILD=0
    if [ ! -f "$DIR/common/params_pyx.so" ]; then
      echo "params_pyx.so missing - building" >> "$BUILD_LOG"
      NEEDS_BUILD=1
    elif [ "$DIR/common/params_pyx.pyx" -nt "$DIR/common/params_pyx.so" ] || \
         [ "$DIR/common/params_pyx.cpp" -nt "$DIR/common/params_pyx.so" ] || \
         [ "$DIR/common/params_min.cc" -nt "$DIR/common/params_pyx.so" ]; then
      echo "params_pyx sources newer than .so - building" >> "$BUILD_LOG"
      NEEDS_BUILD=1
    elif ! ( cd "$DIR" && nice -n 19 python -c "
import sys; sys.path.insert(0, '$DIR')
from common.params_pyx import Params
p = Params()
for k in ['dp_car_list','dp_cam_decel','dp_cam_decel_mode','dp_cam_decel_start',
          'dp_cam_decel_end','dp_cam_decel_bump_dist','dp_cam_decel_bump_speed',
          'dp_curve_decel','dp_curve_decel_curv_factor',
          'dp_cam_decel_safety_factor',
          # every dp_ key a python process reads via Params: a stale .so
          # missing ANY of these raises UnknownKeyName inside controlsd /
          # planners / road_speed_limiter -> "waiting for controls" crash-loop
          'dp_0813','dp_alka','dp_car_assigned','dp_car_dashcam_mode_removal',
          'dp_device_auto_shutdown','dp_device_auto_shutdown_in',
          'dp_device_disable_temp_check','dp_device_no_ir_ctrl','dp_fileserv',
          'dp_lat_controller','dp_lat_lane_change_assist_speed',
          'dp_lat_lane_priority_mode','dp_lat_lane_priority_mode_speed_based',
          'dp_logging','dp_long_accel_btn','dp_long_accel_profile','dp_long_de2e',
          'dp_long_missing_lead_warning','dp_long_personality_btn',
          'dp_mapd','dp_mapd_vision_turn_control','dp_no_fan_ctrl','dp_no_gps_ctrl',
          'dp_otisserv','dp_device_display_flight_panel','dp_ui_rainbow',
          'dp_toyota_auto_lock','dp_toyota_auto_unlock','dp_toyota_enhanced_bsm',
          'dp_toyota_sng','dp_toyota_zss','dp_vag_timebomb_bypass',
          'dp_long_use_df_tune','dp_long_use_krkeegen_tune',
          'dp_device_enable_comma_registration','dp_hkg_min_steer_speed_bypass']:
    assert p.check_key(k), 'MISSING: ' + k
" ) >> "$BUILD_LOG" 2>&1; then
      echo "params_pyx.so failed verification - building" >> "$BUILD_LOG"
      NEEDS_BUILD=1
    fi
    if [ "$NEEDS_BUILD" -eq 1 ]; then
      if [ -f "$DIR/common/params_pyx.so" ]; then
        cp -f "$DIR/common/params_pyx.so" /data/params/params_pyx.so.bak
      fi
      ( cd "$DIR" && nice -n 19 bash build_params_pyx.sh ) >> "$BUILD_LOG" 2>&1
      if grep -q "^SUCCESS$" "$BUILD_LOG" 2>/dev/null; then
        echo "params_pyx rebuild OK" >> "$BUILD_LOG"
      else
        echo "params_pyx rebuild FAILED - restoring previous .so" >> "$BUILD_LOG"
        if [ -f /data/params/params_pyx.so.bak ]; then
          cp -f /data/params/params_pyx.so.bak "$DIR/common/params_pyx.so"
        fi
      fi
    else
      echo "params_pyx.so verified good - rebuild skipped (load/heat optimization)" >> "$BUILD_LOG"
    fi
    cat "$BUILD_LOG" >> /data/params/eon_params_build.log
  fi

  # EON diagnostics: keep car-list import failures visible
  cp -f /tmp/car_list_diag.txt /data/params/eon_carlist_diag.txt 2>/dev/null || true

  # write tmux scrollback to a file
  tmux capture-pane -pq -S-1000 > /tmp/launch_log

  # start manager
  # stderr mirrored to a file: the console (pts/1) discards boot crashes,
  # which made a manager boot failure undiagnosable after the fact.
  cd selfdrive/manager
  ./build.py 2>>/data/params/eon_manager_boot.log && ./manager.py 2>>/data/params/eon_manager_boot.log

  # if broken, keep on screen error
  while true; do sleep 1; done
}

launch
