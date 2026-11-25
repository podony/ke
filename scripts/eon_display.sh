#!/usr/bin/env bash
# EON backlight idle-off toggle. Runs ON the device (or via ssh_eon.sh):
#   bash /data/openpilot/scripts/eon_display.sh status
#   bash /data/openpilot/scripts/eon_display.sh on 300    # blank after 300s idle
#   bash /data/openpilot/scripts/eon_display.sh off
# displayd re-reads this file every second, so changes apply immediately.
CONF=/data/params/dp_display_conf
case "$1" in
  on)     printf '1 %s\n' "${2:-300}" > "$CONF" ;;
  off)    printf '0 300\n' > "$CONF" ;;
  status|"") : ;;
  *) echo "usage: $0 [status|on [secs]|off]"; exit 1 ;;
esac
echo "displayd config: $(cat "$CONF" 2>/dev/null || echo 'default (1 300)')"
