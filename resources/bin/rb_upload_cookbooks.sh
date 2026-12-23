#!/bin/bash

#######################################################################
# Copyright (c) 2024 ENEO Tecnologia S.L.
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

# Returns 0 if uploaded, 2 if the cookbook does not exist, 1 on any other error.
# knife exits with 0 even when it cannot find the cookbook (it only prints
# "ERROR: Cannot find a cookbook named ..."), so its output is checked too
function upload_cookbook() {
  local cookbook="$1"
  local output rc

  output=$(knife cookbook upload "$cookbook" 2>&1)
  rc=$?
  if echo "$output" | grep -q "Cannot find a cookbook named"; then
    echo "Error: Cookbook '$cookbook' not found in the cookbook path."
    return 2
  fi
  if [[ $rc -ne 0 ]] || echo "$output" | grep -q "^ERROR:"; then
    echo "Error: Cookbook '$cookbook' could not be uploaded."
    echo "$output" | grep "^ERROR:"
    echo "checking cookbook dependencies"

    declare -a dependencies
    if [ -d /var/chef/cookbooks/$cookbook ] && [ -f /var/chef/cookbooks/$cookbook/metadata.rb ]; then

      while IFS= read -r line; do
        if [[ $line =~ ^depends[[:space:]]+\'([a-zA-Z0-9_-]+)\'([[:space:]]|\n)* ]]; then
          dependencies+=(${BASH_REMATCH[1]})
        fi
      done < /var/chef/cookbooks/$cookbook/metadata.rb

      for dependency in ${dependencies[@]}; do
        upload_cookbook "$dependency"
        if [ $? -ne 0 ]; then
          echo "Error dependency: $dependency"
          echo "Trying to upload dependency cookbook..."
        else
          echo "dependency cookbook '$dependency' uploaded and verified successfully."
        fi
      done 
    fi
    return 1
  fi
}


listCookbooks="rb-common rb-selinux rb-firewall zookeeper kafka druid http2k memcached cinc-server
                nginx geoip webui snmp rbmonitor rbscanner redis drill airflow
                rb-netflow2kafka rb-vortex rb-sflow2kafka rb-syslog2kafka seaweedfs postgresql aerospike yara cape
                rsyslog freeradius rbnmsp n2klocd rbale rbcep k2http rblogstatter rb-arubacentral rbcgroup rb-flow-agent 
                rb-chrony rb-clamav rb-postfix keepalived snort barnyard2 rbaioutliers snort3 mem2incident secor 
                rb-druid-indexer rb-agents rb-reputation rb-net-tools vsftpd rb-alarm-engine rb-hub-satellite grr rb-license
                rb-proxy rb-ips rb-intrusion rb-mailgateway rb-manager" # The order matters! (please keep proxy ips and manager at the end)

max_retries=3
retry_delay=5
failed=()

for n in $listCookbooks; do
  for ((retry = 1; retry <= max_retries; retry++)); do
    echo "Uploading cookbook: $n (attempt $retry/$max_retries)"
    upload_cookbook "$n"
    rc=$?
    if [[ $rc -eq 0 ]]; then
      echo "Cookbook '$n' uploaded and verified successfully."
      break
    elif [[ $rc -eq 2 ]]; then
      # Retrying does not help if the cookbook is not there
      failed+=("$n")
      break
    elif ((retry == max_retries)); then
      echo "Error: Failed to upload and verify cookbook '$n' after $max_retries attempts."
      failed+=("$n")
    else
      echo "Error verifying cookbook '$n'. Retrying in $retry_delay seconds..."
      sleep $retry_delay
    fi
  done
done

if [[ ${#failed[@]} -gt 0 ]]; then
  echo "Error: these cookbooks could not be uploaded: ${failed[*]}"
  exit 1
fi
