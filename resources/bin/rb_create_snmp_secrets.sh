#!/bin/bash

# Creates the SNMP credentials (passwords/snmp, encrypted) on clusters installed
# before they were generated per installation. Only the managers can read them.
# It is only created (POST), so an existing item is never overwritten, even if
# several managers run this at the same time. They are never written to disk.

source /etc/profile

KNIFE_CONF="/root/.chef/knife.rb"

knife exec -c $KNIFE_CONF -E '
require "securerandom"

rest = Chef::ServerAPI.new(Chef::Config[:chef_server_url])

begin
  rest.get("data/passwords/snmp")
  puts "passwords/snmp data bag item already exists, nothing to do"
  exit 0
rescue Net::HTTPClientException => e
  raise unless e.response.code == "404"
end

item = { "id" => "snmp", "username" => "rb_snmp" }
%w[auth_password priv_password internal_password community].each do |key|
  item[key] = SecureRandom.alphanumeric(32)
end
secret = Chef::EncryptedDataBagItem.load_secret("/etc/chef/encrypted_data_bag_secret")

begin
  rest.post("data/passwords", Chef::EncryptedDataBagItem.encrypt_data_bag_item(item, secret))
  puts "passwords/snmp data bag item created"
rescue Net::HTTPClientException => e
  raise unless e.response.code == "409"
  puts "passwords/snmp data bag item created by another manager"
end
'
RET=$?
[ $RET -eq 0 ] || echo "Error creating passwords/snmp data bag item"
exit $RET
