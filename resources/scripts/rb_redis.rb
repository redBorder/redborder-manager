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

# OpenBao installs: the agent renders the password into memory (/run); older installs use the data bag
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

# REDISCLI_AUTH instead of -a: arguments are visible to every user in ps
ENV['REDISCLI_AUTH'] = redis_password if redis_password

if options[:terminal]
  exec("redis-cli -h #{redis_master} -p #{redis_port}")
elsif options[:list_incident_keys]
  system("redis-cli -h #{redis_master} -p #{redis_port} --scan")
elsif options[:replication_status]
  system("redis-cli -p #{redis_port} INFO replication")
else
  puts OptionParser.new { |opts|
    opts.banner = 'Usage: rb_redis [options]'

    opts.on('--terminal', 'Open redis-cli (terminal)')
    opts.on('--list-incident-keys', 'List all keys in database 0')
    opts.on('--replication-status', 'Check replication status')
    opts.on('-h', '--help', 'Show this help message')
  }
end
