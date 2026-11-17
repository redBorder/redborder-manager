#!/usr/bin/env ruby
# rb_openbao_rotate_databag_key.rb: rotate the encrypted data bag key. The old key sat on disk on every node
# for years, so: new key, every encrypted data bag item re-encrypted with it, new key into OpenBao
# (secret/cert_data_bag_secret), the agents re-render /etc/chef/encrypted_data_bag_secret on every manager.
#
# Run as root on one manager after rb_openbao_migrate.rb (OpenBao mode), with every manager unsealed.
# Keys and decrypted items stay in process memory; only /run/rb_openbao (tmpfs) holds old+new key while the
# rotation runs, so an interrupted run can be finished by running this again. Values are never printed.
# Any error rolls back to the old key; if the rollback fails too, run the script again (it finishes forward).
# Sensors keep a copy of the key on disk: the script prints the step for them at the end.

require 'chef'
require 'json'
require 'open3'
require 'securerandom'
require 'optparse'
require 'fileutils'

options = { yes: false, dry_run: false }
OptionParser.new do |opts|
  opts.banner = 'Usage: rb_openbao_rotate_databag_key.rb [--yes] [--dry-run]'
  opts.on('--yes', 'do not ask for confirmation') { options[:yes] = true }
  opts.on('--dry-run', 'only check that every item can be re-encrypted; change nothing') { options[:dry_run] = true }
end.parse!

KEY_FILE = '/etc/chef/encrypted_data_bag_secret'.freeze
RUN_KEY_FILE = '/run/rb-secrets/chef-databag/encrypted_data_bag_secret'.freeze
STATE = '/run/rb_openbao/databag-key-rotation.json'.freeze
KV_PATH = 'cert_data_bag_secret'.freeze
RSA = '/root/.ssh/rsa'.freeze
SSH = %w(ssh -o ConnectTimeout=5 -o LogLevel=quiet -o UserKnownHostsFile=/dev/null -o PasswordAuthentication=no
         -o StrictHostKeyChecking=no -i).push(RSA).freeze
AGENT_INTERVAL = 75 # agent re-reads KV every 1m (static_secret_render_interval) + margin

def step(msg)
  puts "\n== #{msg}"
end

def die(msg)
  abort "ERROR: #{msg}"
end

die 'run as root' unless Process.uid.zero?
die "#{KEY_FILE} is not a symlink into /run: run rb_openbao_migrate.rb first" unless File.symlink?(KEY_FILE)

Chef::Config.from_file('/etc/chef/client.rb')
Chef::Config[:node_name] = 'admin'
Chef::Config[:client_key] = '/etc/chef/admin.pem'
Chef::Config[:http_retry_count] = 5
Chef::Log.level = :warn

status = JSON.parse(`BAO_ADDR=unix:///run/openbao/openbao.sock /usr/bin/bao status -format=json 2>/dev/null`) rescue nil
die 'OpenBao does not answer on /run/openbao/openbao.sock' unless status
die 'OpenBao is sealed: run rb_openbao unseal first' if status['sealed']

# Chef uses the key stripped (load_secret); the file and KV keep the trailing newline
def decrypt(raw, key)
  Chef::EncryptedDataBagItem.new(raw, key.strip).to_hash
rescue StandardError
  nil
end

# "bag/id" => raw item, only items with encrypted fields
def encrypted_items
  Chef::DataBag.list.keys.sort.each_with_object({}) do |bag, h|
    Chef::DataBag.load(bag).keys.sort.each do |id|
      raw = Chef::DataBagItem.load(bag, id).raw_data
      h["#{bag}/#{id}"] = raw if raw.values.any? { |v| v.is_a?(Hash) && v.key?('encrypted_data') }
    end
  end
end

# Re-encrypt every item that still decrypts with from_key so it decrypts with to_key. Each new ciphertext is
# checked in memory before it is saved. An item that decrypts with neither key stops everything (nothing of
# it is written). Returns the number of items that needed it.
def convert(from_key, to_key, save: true)
  n = 0
  encrypted_items.each do |name, raw|
    next if decrypt(raw, to_key)
    plain = decrypt(raw, from_key) or raise "#{name}: decrypts with neither the old nor the new key"
    enc = Chef::EncryptedDataBagItem.encrypt_data_bag_item(plain, to_key.strip)
    raise "#{name}: re-encrypted item does not decrypt back to the same data" unless decrypt(enc, to_key) == plain
    n += 1
    next unless save
    bag, = name.split('/', 2)
    item = Chef::DataBagItem.new
    item.data_bag(bag)
    item.raw_data = enc
    item.save
  end
  n
end

# rb_openbao import replaces the KV secret (root from the unseal key it asks on the terminal; dev: dev token)
def store_key(key)
  out, st = Open3.capture2('/usr/bin/rb_openbao', 'import', stdin_data: { KV_PATH => { 'key' => key } }.to_json)
  puts out
  st.success?
end

def ssh(node, *cmd)
  system(*SSH, "root@#{node}", *cmd, out: File::NULL, err: File::NULL)
end

##############################
# 1. Keys and items, checked
##############################
step 'Checking every encrypted data bag item'
state = (JSON.parse(File.read(STATE)) rescue nil)
if state
  old_key, new_key = state.values_at('old', 'new')
  puts "  an earlier rotation did not finish (#{STATE}): finishing it"
else
  old_key = File.read(KEY_FILE)
  new_key = "#{SecureRandom.alphanumeric(128)}\n" # same format as rb_configure_leader.sh
end
items = encrypted_items
todo = begin
  convert(old_key, new_key, save: false)
rescue StandardError => e
  die "#{e.message}: nothing changed"
end
puts "  #{items.size} encrypted items, #{todo} to re-encrypt, all checked in memory: #{items.keys.join(', ')}"

host = `hostname -s`.strip
managers = `serf members -status alive -format=json 2>/dev/null`.then { |o| JSON.parse(o)['members'].map { |m| m['name'] } rescue [host] }
others = managers - [host]
# Registered sensors that run chef-client themselves (they hold a copy of the key)
sensors = []
Chef::Search::Query.new.search(:node, 'redborder_sensor_id:* AND ohai_time:*') { |n| sensors << n.name }
sensors = sensors.sort - managers
puts "  managers: #{managers.join(', ')}"
puts "  sensors with a copy of the key: #{sensors.empty? ? 'none' : sensors.join(', ')}"
exit 0 if options[:dry_run]

unless sensors.empty?
  puts <<~MSG

    Sensors keep a copy of the key on disk and their cookbooks turn a failed decrypt into empty secrets.
    BEFORE going on, on each sensor as root: systemctl stop chef-client
  MSG
end
unless options[:yes]
  print "\nRotate the data bag key (chef-client is stopped on every manager meanwhile)? [y/N] "
  die 'aborted, nothing changed' unless $stdin.gets.to_s.strip.casecmp?('y')
end

#########################################################################
# 2. No Chef run in between: cookbooks rescue a failed decrypt into an
#    empty hash and would render empty secrets
#########################################################################
step 'Stopping chef-client on every manager'
stopped = []
at_exit do
  stopped.each { |n| n == host ? system('systemctl start chef-client') : ssh(n, 'systemctl', 'start', 'chef-client') }
end
system('systemctl stop chef-client') ? stopped << host : die('could not stop chef-client here')
others.each do |n|
  ssh(n, 'systemctl', 'stop', 'chef-client') ? stopped << n : die("could not stop chef-client on #{n} (ssh with #{RSA}): nothing changed")
end

#############################
# 3. Switch, verify, or roll back
#############################
unless state
  FileUtils.mkdir_p(File.dirname(STATE), mode: 0o700)
  File.open(STATE, File::WRONLY | File::CREAT | File::EXCL, 0o600) { |f| f.write({ 'old' => old_key, 'new' => new_key }.to_json) }
end

step 'New key into OpenBao'
unless store_key(new_key)
  FileUtils.rm_f(STATE) unless state # nothing changed yet
  die 'rb_openbao import failed: nothing changed in the data bags'
end
kv_at = Time.now

begin
  step 'Re-encrypting the data bag items'
  puts "  #{convert(old_key, new_key)} items re-encrypted"

  step 'Waiting for the agents to render the new key'
  90.times { break if (File.read(RUN_KEY_FILE) rescue '') == new_key; sleep 1 }
  puts((File.read(RUN_KEY_FILE) rescue '') == new_key ? '  rendered here' : '  WARNING: not rendered here after 90s, check openbao-agent')
  sleep([kv_at + AGENT_INTERVAL - Time.now, 0].max) # every agent re-read KV at least once
  # A webui on a manager that still had the old key may have saved an item meanwhile
  n = convert(old_key, new_key)
  puts "  #{n} items saved meanwhile with the old key, re-encrypted" if n.positive?
  bad = encrypted_items.reject { |_, raw| decrypt(raw, new_key) }.keys
  raise "still not readable with the new key: #{bad.join(', ')}" unless bad.empty?
rescue StandardError => e
  warn "ERROR: #{e.message}"
  step 'Rolling back to the old key'
  begin
    puts "  #{convert(new_key, old_key)} items back on the old key"
    raise 'rb_openbao import of the old key failed' unless store_key(old_key)
    FileUtils.rm_f(STATE)
    die 'rolled back: the old key is active again'
  rescue StandardError => e2
    die "rollback failed (#{e2.message}): run this script again, it finishes the rotation from #{STATE}"
  end
end
FileUtils.rm_f(STATE)

step 'Done'
puts <<~MSG
  Every encrypted item now needs the new key; OpenBao keeps the old one as the previous version of
  secret/#{KV_PATH} (needed only to restore a backup taken before today). Take a new backup.
  Sensors still have the old key on disk. On each sensor (chef-client stopped before), as root:
    ( umask 077; ssh root@<manager> cat #{KEY_FILE} > #{KEY_FILE}.new ) && mv -f #{KEY_FILE}.new #{KEY_FILE}
    systemctl start chef-client
MSG
