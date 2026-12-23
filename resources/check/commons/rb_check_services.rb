#!/usr/bin/env ruby
#######################################################################
## Copyright (c) 2014 ENEO Tecnología S.L.
## This file is part of redBorder.
## redBorder is free software: you can redistribute it and/or modify
## it under the terms of the GNU Affero General Public License License as published by
## the Free Software Foundation, either version 3 of the License, or
## (at your option) any later version.
## redBorder is distributed in the hope that it will be useful,
## but WITHOUT ANY WARRANTY; without even the implied warranty of
## MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
## GNU Affero General Public License License for more details.
## You should have received a copy of the GNU Affero General Public License License
## along with redBorder. If not, see <http://www.gnu.org/licenses/>.
########################################################################
# Checks that every service enabled in redborder.services is running on its node.
# Optional services (aerospike, keepalived, cape...) are checked only when enabled.
require 'getopt/std'
require_relative '/usr/lib/redborder/lib/check/check_functions.rb'

# Services whose systemd unit names differ from the redborder.services key.
# chef-server runs only in the chef-server primary, whatever the service says: the chef check
# (rb_check_chef.rb) checks it
SERVICE_UNITS = {
  'chef-server' => [],
  'chrony'      => %w[chronyd],
  'firewall'    => %w[firewalld],
  'ftp'         => %w[vsftpd],
  's3'          => %w[seaweedfs-volume seaweedfs-filer],
  'snmp'        => %w[snmpd],
  'snmptrap'    => %w[snmptrapd]
}.freeze

opt = Getopt::Std.getopts("hcq")

def usage
  logit "rb_check_services.rb [-h][-c][-q]"
  logit "    -h         -> Show this help"
  logit "    -c         -> Colorless mode (optional)"
  logit "    -q         -> Quiet mode (optional)"
  logit "Example: rb_check_services.rb"
end

if opt["h"]
  usage
  exit 0
end

colorless = opt["c"] ? true : false
quiet = opt["q"] ? true : false
has_errors = false

title_ok("Enabled services", colorless, quiet)

get_nodes_with_service.each do |node|
  subtitle(node, colorless, quiet)
  units = get_enabled_services(node).flat_map { |service| SERVICE_UNITS.fetch(service, [service]) }
  next if units.empty?

  # One remote call per node: is-active prints one state per unit, in order
  states = execute_command_on_node(node, "systemctl is-active #{units.join(' ')}").split("\n")
  units.each_with_index do |unit, i|
    status = states[i] == "active" ? 0 : 1
    has_errors = true if status != 0
    print_service_status(unit, node, status, colorless, quiet)
  end
end

exit 1 if has_errors
