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

# Usage of a tier (-t <tier>, what redborder-monitor asks every cycle): one request to the
# coordinators with curl and jq. Through Ruby it takes two Ruby starts (rb_get_tiers.rb and
# rb_get_druid_coordinators), more than 1 s each inside the sandbox of redborder-monitor, so the
# druid-coordinator sensor (two tiers, 5 s) was killed. Same output: the % (integer, at most
# 100), nothing when the tier does not exist. Anything else, or no answer, goes on to Ruby.
COORDINATORS_URL="http://druid-coordinator.service:8081/druid/coordinator/v1/tiers?simple"

if [ $# -eq 2 ] && [ "$1" = "-t" ] && command -v jq >/dev/null 2>&1; then
  if tiers=$(curl -sfL --max-time 3 "$COORDINATORS_URL" 2>/dev/null) && [ -n "$tiers" ]; then
    echo "$tiers" | jq -j --arg t "$2" \
      '.[$t] | select(. != null and .currSize != null and (.maxSize // 0) > 0)
       | [((100 * .currSize / .maxSize) | ceil), 100] | min' 2>/dev/null && exit 0
  fi
fi

source /etc/profile.d/rvm.sh

/usr/lib/redborder/scripts/rb_get_tiers.rb $*

