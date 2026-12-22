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
require 'getopt/std'
require_relative '/usr/lib/redborder/lib/check/check_functions.rb'
require_relative 'rb_check_chef_functions.rb'

opt = Getopt::Std.getopts("cq")

opt["c"] ? colorless = true : colorless = false
opt["q"] ? quiet = true : quiet = false

# Only the chef-server primary (marked by rb_configure_leader.sh) runs erchef: in any other manager
# the opscode-* services must be stopped, and erchef.service must resolve to the primary only
PRIMARY_MARK = "/etc/redborder/chef-server-primary"
CHEF_SERVER_UNITS = %w[opscode-oc_id opscode-redis_lb opscode-nginx
                       opscode-erchef opscode-oc_bifrost opscode-opensearch]
# opscode-bookshelf  is inactive
# opscode-postgresql is inactive

has_errors = false
nodes = get_nodes_with_service("chef-client")
primaries = []
erchef_nodes = []

title_ok("Chef",colorless, quiet)

nodes.each do |node|
  status = 0
  subtitle("Services status", colorless, quiet)

  status_service = get_service_status("chef-client", node)
  print_service_status("chef-client", node, status_service, colorless, quiet)
  status = 1 if status_service != 0

  # One call per node: the mark, then the state of each unit in CHEF_SERVER_UNITS order
  output = execute_command_on_node(node, "test -f #{PRIMARY_MARK} && echo primary; systemctl is-active #{CHEF_SERVER_UNITS.join(' ')}").split("\n")
  primary = output.first == "primary"
  output.shift if primary
  primaries << node if primary

  CHEF_SERVER_UNITS.each_with_index do |service, index|
    active = output[index] == "active"
    erchef_nodes << node if active && service == "opscode-erchef"

    if primary
      print_service_status(service, node, active ? 0 : 1, colorless, quiet)
      status = 1 unless active
    elsif active
      print_error("  #{service} is running on #{node}, which is not the chef-server primary", colorless, quiet)
      status = 1
    else
      print_ok("  #{service} stopped on #{node} (not the chef-server primary)", colorless, quiet)
    end
  end

  if status == 0

    subtitle("Chef\'s last time execution", colorless, quiet)
    return_value, seconds_from_last_run, interval, splay = check_last_chef_run(node)
    if return_value == 0
      text = "Chef\'s last run was #{seconds_from_last_run}s ago"
    else
      text = "Chef\'s last run was #{seconds_from_last_run}s ago, when its interval and splay are #{interval}s and #{splay}s"
      has_errors = true
    end
    print_command_output(text, return_value, colorless, quiet)

    subtitle("knife commands", colorless, quiet)
    %w[node client].each do |command|
      if system("knife #{command} list &> /dev/null")
        return_value = 0
      else
        return_value = 1
        has_errors = true
      end
      print_command_output("knife #{command} list", return_value, colorless, quiet)
    end

  else
    has_errors = true
  end
end

subtitle("Chef server primary", colorless, quiet)
return_value = primaries.size == 1 ? 0 : 1
print_command_output("Nodes marked as chef-server primary: #{primaries.empty? ? 'none' : primaries.join(', ')}", return_value, colorless, quiet)
has_errors = true if return_value != 0

return_value = erchef_nodes.size == 1 ? 0 : 1
print_command_output("Nodes running opscode-erchef: #{erchef_nodes.empty? ? 'none' : erchef_nodes.join(', ')}", return_value, colorless, quiet)
has_errors = true if return_value != 0

return_value, text = check_erchef_service_resolution(erchef_nodes)
print_command_output(text, return_value, colorless, quiet)
has_errors = true if return_value != 0

exit 1 if has_errors
