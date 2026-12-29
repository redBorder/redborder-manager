#!/bin/bash

#######################################################################
# Copyright (c) 2026 ENEO Tecnología S.L.
# This file is part of redBorder.
# redBorder is free software: you can redistribute it and/or modify
# it under the terms of the GNU Affero General Public License License as published by
# the Free Software Foundation, either version 3 of the License, or
# (at your option) any later version.
# redBorder is distributed in the hope that it will be useful,
# but WITHOUT ANY WARRANTY; without even the implied warranty of
# MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
# GNU Affero General Public License License for more details.
# You should have received a copy of the GNU Affero General Public License License
# along with redBorder. If not, see <http://www.gnu.org/licenses/>.
#######################################################################

# Monitors of redborder-monitor that need root, read in advance.
#
#   rb_root_monitors.sh -r          (root, rb-root-monitors.timer)
#     runs the commands into $CACHE, only the ones that apply to this node:
#       system_temp, peripheral_temp, pch_temp, fan   IPMI (ipmitool needs root and
#                                                     /dev/ipmi0), when the node has it
#       cache_hits                                    page cache hit ratio (cachestat,
#                                                     eBPF), when Kafka runs here
#   rb_root_monitors.sh -m <monitor> (redborder-monitor, without root)
#     prints the value of a monitor from $CACHE; nothing (exit 1) when $CACHE is
#     older than MAX_AGE or has no value for it, so no wrong value is sent
#
# redborder-monitor runs with NoNewPrivileges and PrivateDevices: it cannot use
# sudo nor see /dev/ipmi0. The commands and their output are the ones its
# monitors ran with sudo before.

CACHE_DIR=/run/rb_root_monitors
CACHE=$CACHE_DIR/status
MAX_AGE=180
SENSOR=/usr/lib/redborder/bin/rb_get_sensor.sh
CACHESTAT=/usr/share/bcc/tools/cachestat

usage() {
  echo "Usage: $0 -r | -m <system_temp|peripheral_temp|pch_temp|fan|cache_hits>" >&2
  exit 1
}

refresh=0
monitor=""
while getopts "rm:h" opt; do
  case $opt in
    r) refresh=1 ;;
    m) monitor=$OPTARG ;;
    *) usage ;;
  esac
done

ipmi_device() {
  [ -e /dev/ipmi0 ] || [ -e /dev/ipmi/0 ] || [ -e /dev/ipmidev/0 ]
}

# "<monitor> <value>" when the command gives a value
put() {
  [ -n "$2" ] && echo "$1 $2"
}

refresh_cache() {
  local tmp
  tmp=$(mktemp "$CACHE_DIR/status.XXXXXX") || return
  {
    if ipmi_device && [ -x "$SENSOR" ]; then
      put system_temp "$($SENSOR -t Temperature -s 'System Temp' 2>/dev/null)"
      put peripheral_temp "$($SENSOR -t Temperature -s 'Peripheral[ Temp]*' 2>/dev/null)"
      put pch_temp "$($SENSOR -t Temperature -s 'PCH Temp' 2>/dev/null)"
      put fan "$($SENSOR -t Fan -a -s 'FAN[ ]*' 2>/dev/null)"
    fi
    if [ -x "$CACHESTAT" ] && systemctl -q is-active kafka; then
      put cache_hits "$($CACHESTAT 1 1 2>/dev/null | awk 'NR==2 {sub(/%/, ""); print $4}')"
    fi
  } > "$tmp"
  chmod 0644 "$tmp"
  mv -f "$tmp" "$CACHE"
}

if [ $refresh -eq 1 ]; then
  [ "$(id -u)" = 0 ] || { echo "$0 -r needs root" >&2; exit 1; }
  mkdir -p "$CACHE_DIR" && chmod 0755 "$CACHE_DIR"
  exec 9>"$CACHE_DIR/lock"
  flock -w 20 9 || exit 1
  refresh_cache
  exit $?
fi

[ -n "$monitor" ] || usage
[ -r "$CACHE" ] || exit 1
[ $(( $(date +%s) - $(stat -c %Y "$CACHE") )) -lt $MAX_AGE ] || exit 1
value=$(awk -v m="$monitor" '$1 == m { print $2; exit }' "$CACHE")
[ -n "$value" ] || exit 1
echo "$value"
