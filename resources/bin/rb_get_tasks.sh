#!/bin/bash

#######################################################################
# Copyright (c) 2014 ENEO Tecnología S.L.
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

# Fast path for the options of the druid-overlord monitors: the same values read through
# druid-router.service with curl and jq, without loading Ruby nor asking zookeeper (~0.5 s).
# Any other option, or any failure, goes to the Ruby script
ROUTER_URL="http://druid-router.service:8888/druid/indexer/v1"
OPTS=$(echo "$*" | tr -d ' -' | fold -w1 | sort -u | tr -d '\n')

get() {
  curl -sf --max-time 3 "${ROUTER_URL}/$1" 2>/dev/null
}

fast_path() {
  local workers pending running waiting
  case "$OPTS" in
    np) get pendingTasks | jq -e 'length' ;;
    nw) get waitingTasks | jq -e 'length' ;;
    nr) get runningTasks | jq -e 'length' ;;
    nu) get tasks | jq -e 'length' ;;
    c|cn) get workers | jq -e 'map(.worker.capacity) | add' ;;
    o|no)
      workers=$(get workers) && pending=$(get pendingTasks) || return 1
      jq -en --argjson w "$workers" --argjson p "$pending" \
        '($w | map(.worker.capacity) | add) as $cap | select($cap > 0)
         | (100 * (($w | map(.currCapacityUsed) | add) + ($p | length)) / $cap) | ceil'
      ;;
    d|dn)
      # tasks of the current hour (id with _YYYY-MM-DDTHH:) count twice when there are no others
      workers=$(get workers) && pending=$(get pendingTasks) && running=$(get runningTasks) \
        && waiting=$(get waitingTasks) || return 1
      jq -en --argjson w "$workers" --argjson t "$(echo "$pending $running $waiting" | jq -cs 'add')" \
        --arg hour "_$(date +%Y-%m-%dT%H:)" \
        '($w | map(.worker.capacity) | add) as $cap | select($cap > 0)
         | ($t | map(select(.id != null and (.id | contains($hour)))) | length) as $current
         | (($t | length) - $current) as $other
         | (100 * ((if $other > 0 then 1 else 2 end) * $current + $other) / $cap) | ceil'
      ;;
    *) return 1 ;;
  esac
}

if command -v jq >/dev/null 2>&1 && out=$(fast_path) && [ -n "$out" ]; then
  echo "$out"
  exit 0
fi

source /etc/profile.d/rvm.sh

/usr/lib/redborder/scripts/rb_get_tasks.rb $*

