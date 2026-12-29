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

# Status of the virtual IPs of keepalived in this node, for redborder-monitor.
#
#   rb_keepalived_status.sh -r                    (root, rb-keepalived-status.timer)
#     reads the state of keepalived and the firewall, that need root, into $CACHE
#   rb_keepalived_status.sh -v <vip> -m <metric>  (redborder-monitor, without root)
#     prints one metric of a VIP from $CACHE; nothing (exit 1) when $CACHE is older than
#     MAX_AGE, so redborder-monitor sends no value instead of a wrong one
#
#   state              2 MASTER, 1 BACKUP, 0 FAULT, keepalived stopped or VIP not in this node
#   transition         time of the last change of state of the VRRP instance (epoch)
#   priority           effective priority of the VRRP instance
#   vip                1 if the VIP is on an interface of the node (lo does not count:
#                      with LVS DR every node has it on lo)
#   redirect           1 if the REDIRECT of the VIP is in the nat table now
#   redirect_permanent 1 if firewalld has the REDIRECT as a permanent direct rule
#   selinux            1 if the notify scripts of the instance can run firewall-cmd
#                      (label keepalived_unconfined_script_exec_t, or SELinux disabled)
#
# redborder-monitor runs with NoNewPrivileges: it cannot use sudo.

CACHE_DIR=/run/rb_keepalived_status
CACHE=$CACHE_DIR/status
MAX_AGE=120
CONF=/etc/keepalived/keepalived.conf
PIDFILE=/run/keepalived.pid
DUMP=/tmp/keepalived.data

usage() {
  echo "Usage: $0 -r | -v <vip> -m <state|transition|priority|vip|redirect|redirect_permanent|selinux>" >&2
  exit 1
}

refresh=0
vip=""
metric=""
while getopts "rv:m:h" opt; do
  case $opt in
    r) refresh=1 ;;
    v) vip=$OPTARG ;;
    m) metric=$OPTARG ;;
    *) usage ;;
  esac
done
if [ "$refresh" = 0 ]; then
  [[ $vip =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]] || usage
  [[ $metric =~ ^(state|transition|priority|vip|redirect|redirect_permanent|selinux)$ ]] || usage
fi

# VIP and notify scripts of each vrrp_instance of the configuration: "<vip> <script>..."
conf_instances() {
  [ -r "$CONF" ] || return
  awk '
    function flush() { if (n > 0) for (i = 1; i <= n; i++) print vips[i], scripts }
    /^[[:space:]]*vrrp_instance[[:space:]]/ { flush(); inside = 1; n = 0; scripts = ""; ipblock = 0; next }
    /^[[:space:]]*(virtual_server|vrrp_sync_group|global_defs)[[:space:]]/ { flush(); inside = 0; n = 0; next }
    !inside { next }
    /virtual_ipaddress[[:space:]]*\{/ { ipblock = 1; next }
    ipblock && /\}/ { ipblock = 0; next }
    ipblock { ip = $1; sub(/\/.*/, "", ip); vips[++n] = ip; next }
    /^[[:space:]]*notify(_master|_backup|_fault|_stop)?[[:space:]]/ { s = $2; gsub(/"/, "", s); scripts = scripts " " s }
    END { flush() }
  ' "$CONF"
}

# "<vip> <state> <transition> <priority>" of each VIP of the instances that keepalived runs now
keepalived_instances() {
  local pid
  pid=$(cat "$PIDFILE" 2>/dev/null)
  [[ $pid =~ ^[0-9]+$ ]] && kill -0 "$pid" 2>/dev/null || return
  rm -f "$DUMP"
  kill -s USR1 "$pid" 2>/dev/null || return
  for _ in $(seq 1 20); do
    [ -s "$DUMP" ] && break
    sleep 0.1
  done
  sleep 0.2
  # The dump has the password of the VRRP instances: only some fields are read and it is removed
  awk '
    function flush() { for (i = 1; i <= n; i++) print vips[i], state, trans, prio }
    /^ VRRP Instance = / { flush(); inside = 1; n = 0; state = "FAULT"; trans = 0; prio = 0; ipblock = 0; next }
    /^------< / { flush(); inside = 0; n = 0; next }
    !inside { next }
    /^   State = / { state = $3 }
    /^   Last transition = / { trans = int($4) }
    /^   Effective priority = / { prio = $4 }
    /^   Virtual IP \(/ { ipblock = 1; next }
    ipblock && /^     [0-9]/ { ip = $1; sub(/\/.*/, "", ip); vips[++n] = ip; next }
    ipblock { ipblock = 0 }
    END { flush() }
  ' "$DUMP" 2>/dev/null
  rm -f "$DUMP" /tmp/keepalived_check.data /tmp/keepalived_parent.data
}

refresh_cache() {
  local tmp nat permanent labels selinux_on line v scripts s
  tmp=$(mktemp "$CACHE_DIR/status.XXXXXX") || return
  declare -A seen state trans prio
  while read -r v s t p; do
    [ -n "$v" ] || continue
    case $s in
      MASTER) state[$v]=2 ;;
      BACKUP) state[$v]=1 ;;
      *) state[$v]=0 ;;
    esac
    trans[$v]=$t
    prio[$v]=$p
  done < <(keepalived_instances)

  nat=$(iptables -w 5 -t nat -S PREROUTING 2>/dev/null)
  permanent=""
  if firewall-cmd --state >/dev/null 2>&1; then
    permanent=$(firewall-cmd --permanent --direct --get-all-rules 2>/dev/null)
  fi
  selinux_on=0
  if command -v getenforce >/dev/null 2>&1 && [ "$(getenforce 2>/dev/null)" != "Disabled" ]; then
    selinux_on=1
  fi
  local addrs
  addrs=$(ip -o -4 addr show 2>/dev/null | awk '$2 != "lo" { print $4 }')

  while read -r line; do
    v=${line%% *}
    scripts=${line#* }
    [ "$scripts" = "$line" ] && scripts=""
    [[ $v =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]] || continue
    [ -n "${seen[$v]}" ] && continue
    seen[$v]=1
    local vre=${v//./\\.}
    local labeled=1
    if [ "$selinux_on" = 1 ]; then
      for s in $scripts; do
        ls -Z "$s" 2>/dev/null | grep -q keepalived_unconfined_script_exec_t || labeled=0
      done
    fi
    {
      echo "$v state ${state[$v]:-0}"
      echo "$v transition ${trans[$v]:-0}"
      echo "$v priority ${prio[$v]:-0}"
      grep -qxE "${vre}/[0-9]+" <<< "$addrs" && echo "$v vip 1" || echo "$v vip 0"
      grep -qE -- "-d ${vre}(/32)? .*-j REDIRECT" <<< "$nat" && echo "$v redirect 1" || echo "$v redirect 0"
      grep -qE -- "nat PREROUTING [0-9]+ .*-d ${vre}(/32)? .*-j REDIRECT" <<< "$permanent" \
        && echo "$v redirect_permanent 1" || echo "$v redirect_permanent 0"
      echo "$v selinux $labeled"
    } >> "$tmp"
  done < <(conf_instances)
  # No secrets in it: redborder-monitor reads it
  chmod 0644 "$tmp"
  mv -f "$tmp" "$CACHE"
}

if [ "$refresh" = 1 ]; then
  [ "$(id -u)" = 0 ] || { echo "$0 -r needs root" >&2; exit 1; }
  mkdir -p "$CACHE_DIR" && chmod 0755 "$CACHE_DIR"
  exec 9> "$CACHE_DIR/lock"
  flock -w 20 9 || exit 1
  refresh_cache
  exit $?
fi

[ -r "$CACHE" ] || exit 1
[ $(( $(date +%s) - $(stat -c %Y "$CACHE") )) -lt $MAX_AGE ] || exit 1
value=$(awk -v v="$vip" -v m="$metric" '$1 == v && $2 == m { print $3; exit }' "$CACHE")
# A VIP that keepalived of this node does not have in its configuration
[ -n "$value" ] || exit 1
echo "$value"
