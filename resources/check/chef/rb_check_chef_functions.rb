require 'chef'

def check_last_chef_run(node_name)

  Chef::Config.from_file("/etc/chef/client.rb")
  Chef::Config[:client_key] = "/etc/chef/client.pem"
  Chef::Config[:http_retry_count] = 5
  node = Chef::Node.load(node_name)
  last_chef_time = Time.at(node['ohai_time'])
  interval = node['chef-client']["interval"]
  splay =    node["chef-client"]["splay"]
  time_now = Time.new

  seconds_from_last_run = (time_now - last_chef_time).to_i.round
  if seconds_from_last_run < 3 * (interval + splay)
    [0, seconds_from_last_run, interval, splay]
  else
    [1, seconds_from_last_run, interval, splay]
  end
end

# erchef.service must resolve only to the addresses of the nodes running erchef (the primary)
def check_erchef_service_resolution(erchef_nodes)
  cdomain = File.read("/etc/redborder/cdomain").split.first
  name = "erchef.service.#{cdomain}"
  resolved = `getent ahostsv4 #{name}`.split("\n").map { |line| line.split.first }.uniq.sort
  expected = erchef_nodes.map { |node| get_node(node)["ipaddress_sync"] }.compact.uniq.sort

  if !resolved.empty? && resolved == expected
    [0, "#{name} resolves to #{resolved.join(', ')}"]
  else
    [1, "#{name} resolves to #{resolved.empty? ? 'nothing' : resolved.join(', ')}, expected #{expected.empty? ? 'one erchef node' : expected.join(', ')}"]
  end
rescue StandardError => e
  [1, "#{name} could not be checked: #{e.message}"]
end
