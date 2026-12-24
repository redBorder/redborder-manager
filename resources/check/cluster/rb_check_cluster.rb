#!/usr/bin/env ruby

# Members of the cluster (#27592): the cluster_members data bag is the list of managers, and the
# member id their stable id (zookeeper myid, order of seaweedfs masters and keepalived priorities)

require 'getopt/std'
require 'json'
require_relative '/usr/lib/redborder/lib/check/check_functions.rb'

opt = Getopt::Std.getopts("cq")
colorless = opt["c"] ? true : false
quiet = opt["q"] ? true : false

BAG = 'cluster_members'.freeze
has_errors = false

title_ok("Cluster members", colorless, quiet)

members = begin
  get_node(`hostname -s`.strip) # loads the chef configuration
  Chef::DataBag.load(BAG).keys.map { |id| Chef::DataBagItem.load(BAG, id).raw_data }
rescue StandardError => e
  print_error("  #{BAG} data bag could not be read: #{e.message}", colorless, quiet)
  exit 1
end
active = members.select { |m| (m['state'] || 'active') == 'active' }
ids = active.map { |m| [m['name'], m['member_id'].to_i] }.to_h
# serf members in a stable order: same output in every manager. A retired manager that serf
# still lists but not alive (left/failed until serf reaps it) is not a manager any more
retired = members.select { |m| m['state'] == 'retired' }.map { |m| m['name'] } - ids.keys
alive = begin
  JSON.parse(`serf members -status alive -format json 2>/dev/null`)['members'].map { |m| m['name'] }
rescue StandardError
  nil
end
managers = get_cluster_members.reject { |name| retired.include?(name) && alive && !alive.include?(name) }.sort

subtitle("Managers of the cluster (serf) in the #{BAG} data bag", colorless, quiet)
duplicated = ids.values.group_by(&:itself).select { |_id, list| list.size > 1 }.keys
duplicated.each do |id|
  print_error("  member id #{id} is used by more than one manager", colorless, quiet)
  has_errors = true
end
managers.each do |name|
  if ids.key?(name)
    print_ok("#{name} (member #{ids[name]})", colorless, quiet)
  else
    print_error("  #{name} is not an active member of the cluster (rb_cluster_members.sh list)", colorless, quiet)
    has_errors = true
  end
end

subtitle("Topology read completely in the last chef-client run", colorless, quiet)
managers.each do |name|
  begin
    info = get_node(name).attributes.dig('redborder', 'cluster_members')
    if info.nil?
      print_error("  #{name}: no cluster members data yet (older cookbook or chef-client not run)", colorless, quiet)
      has_errors = true
    elsif info['degraded']
      print_error("  #{name}: degraded (#{Array(info['reasons']).join('; ')})", colorless, quiet)
      has_errors = true
    else
      print_ok(name, colorless, quiet)
    end
  rescue StandardError => e
    print_error("  #{name}: #{e.message}", colorless, quiet)
    has_errors = true
  end
end

subtitle("Last known good list (/etc/redborder/cluster_members.json) as the data bag", colorless, quiet)
expected = ids.sort_by { |_n, id| id }.map { |n, id| "#{id}:#{n}" }.join(',')
managers.each do |name|
  local = execute_command_on_node(name, "jq -r '[.members[] | \\\"\\(.member_id):\\(.name)\\\"] | join(\\\",\\\")' /etc/redborder/cluster_members.json 2>/dev/null").strip
  if local == expected
    print_ok(name, colorless, quiet)
  else
    print_error("  #{name}: #{local.empty? ? 'missing' : local} (data bag: #{expected})", colorless, quiet)
    has_errors = true
  end
end

zk_nodes = (get_nodes_with_service('zookeeper') & managers).sort
unless zk_nodes.empty?
  subtitle("Zookeeper myid is the member id", colorless, quiet)
  zk_nodes.each do |name|
    # /var/lib/zookeeper since cookbook-zookeeper moved the data out of /tmp (kept there before)
    myid = execute_command_on_node(name, 'cat /var/lib/zookeeper/myid 2>/dev/null || cat /tmp/zookeeper/myid 2>/dev/null').strip
    if ids[name] && myid == ids[name].to_s
      print_ok("#{name} (myid #{myid})", colorless, quiet)
    else
      print_error("  #{name}: myid #{myid.empty? ? 'missing' : myid}, member id #{ids[name] || 'none'}", colorless, quiet)
      has_errors = true
    end
  end
end

exit 1 if has_errors
