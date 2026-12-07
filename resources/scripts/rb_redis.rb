#!/usr/bin/env ruby

require 'chef'
require 'optparse'

options = {}
OptionParser.new do |opts|
  opts.banner = 'Usage: rb_redis [options]'

  opts.on('--terminal', 'Open redis-cli (terminal)') do
    options[:terminal] = true
  end

  opts.on('--list-incident-keys', 'List all incident keys in database 0') do
    options[:list_incident_keys] = true
  end

  opts.on('--replication-status', 'Check replication status') do
    options[:replication_status] = true
  end

  opts.on('-h', '--help', 'Show this help message') do
    puts opts
    exit
  end
end.parse!

Chef::Config.from_file('/etc/chef/client.rb')
Chef::Config[:node_name]  = 'admin'
Chef::Config[:client_key] = '/etc/chef/admin.pem'
Chef::Config[:http_retry_count] = 5

hostname = `hostname -s`.strip
node = Chef::Node.load(hostname)

auth_file = '/run/rb-secrets/redis/auth.conf'
redis_password = File.exist?(auth_file) && File.read(auth_file)[/^requirepass (\S+)/, 1]
unless redis_password
  begin
    redis_password = Chef::DataBagItem.load('passwords', 'redis')['pass']
  rescue
    redis_password = nil
  end
end

redis_master = node['redborder']['managers_per_services']['redis'].first
redis_port = node['redis']['port']

# the password on stdin (--askpass), never -a: arguments are visible to every user in ps
redis_cli = lambda do |*args|
  return system('redis-cli', *args) unless redis_password
  IO.popen(['redis-cli', '--askpass', *args], 'w') { |io| io.puts(redis_password) }
end

if options[:terminal]
  # stdin is the user's: the environment, readable only by root, carries the password
  ENV['REDISCLI_AUTH'] = redis_password if redis_password
  exec('redis-cli', '-h', redis_master.to_s, '-p', redis_port.to_s)
elsif options[:list_incident_keys]
  redis_cli.call('-h', redis_master.to_s, '-p', redis_port.to_s, '--scan')
elsif options[:replication_status]
  redis_cli.call('-p', redis_port.to_s, 'INFO', 'replication')
else
  puts OptionParser.new { |opts|
    opts.banner = 'Usage: rb_redis [options]'

    opts.on('--terminal', 'Open redis-cli (terminal)')
    opts.on('--list-incident-keys', 'List all keys in database 0')
    opts.on('--replication-status', 'Check replication status')
    opts.on('-h', '--help', 'Show this help message')
  }
end
