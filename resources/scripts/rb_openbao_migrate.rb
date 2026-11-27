#!/usr/bin/env ruby
# rb_openbao_migrate.rb: move an existing manager's secrets into OpenBao, like a new install.
#
# Run as root in a terminal (asks for the unseal key) after 'dnf update' on every manager and rb_upload_cookbooks.sh.
# Leader only: the other managers are handled over root SSH. Safe to run again.
#
# The last step rotates what rb_openbao can: old values remain in freed disk blocks and logs.

require 'chef'
require 'json'
require 'open3'
require 'base64'
require 'fileutils'
require 'optparse'
require 'etc'
require 'net/http'

options = { yes: false, vacuum_journal: false }
OptionParser.new do |opts|
  opts.banner = 'Usage: rb_openbao_migrate.rb [--yes] [--vacuum-journal]'
  opts.on('--yes', 'do not ask for confirmation before changing anything') { options[:yes] = true }
  opts.on('--vacuum-journal', 'delete the systemd journal (binary, cannot be redacted; old Chef runs may have logged secrets)') do
    options[:vacuum_journal] = true
  end
end.parse!

DATA_BAG_SECRET = '/etc/chef/encrypted_data_bag_secret'.freeze
CLIENT_KEY = '/etc/chef/client.pem'.freeze
RUN_CLIENT_KEY = '/run/rb-secrets/chef-client/client.pem'.freeze
RUN_DATA_BAG_SECRET = '/run/rb-secrets/chef-databag/encrypted_data_bag_secret'.freeze
CHEF_SERVER_SECRETS = '/etc/cinc-project/private-cinc-secrets.json'.freeze
CHEF_SERVER_SECRETS_RUN = '/run/rb-secrets/cinc-server/private-cinc-secrets.json'.freeze
CHEF_SERVER_RB = '/etc/cinc-project/cinc-server.rb'.freeze
CHEF_SERVER_SOLO = '/opt/cinc-project/embedded/cookbooks/solo.rb'.freeze
# rb_migrate_to_cinc.sh keeps the Chef server's configuration, keys and secrets for a rollback to Chef
CHEF_LEFTOVERS = '/etc/opscode /var/opt/opscode/nginx/ca /var/backups/rb_migrate_to_cinc-* /root/cinc-server-config.tgz'.freeze
CHEF_SERVER_RB_SECRET = /^(bookshelf\['(access_key_id|secret_access_key)'\]|postgresql\['db_superuser_password'\])\s*=/.freeze
CERT_APPS = %w(s3 erchef http2k redborder-hub webui rb-aioutliers).freeze
LOG_FILE = /\A(\/var\/log\/|\/root\/\.install-.*\.log\z)/

def step(msg)
  puts "\n== #{msg}"
end

def die(msg)
  abort "ERROR: #{msg}"
end

die 'run as root' unless Process.uid.zero?
at_exit { system('systemctl start chef-client') if $chef_stopped }
die 'run in an interactive terminal (the unseal key is asked)' unless $stdin.tty?
die '/usr/bin/rb_openbao not found: dnf update from the repo with the OpenBao packages first' unless File.executable?('/usr/bin/rb_openbao')
die 'this manager still runs Chef: migrate it to Cinc first (rb_migrate_to_cinc.sh)' if File.directory?('/opt/opscode/bin') && !File.directory?('/opt/cinc-project')

Chef::Config.from_file('/etc/chef/client.rb')
Chef::Config[:node_name] = 'admin'
Chef::Config[:client_key] = '/etc/chef/admin.pem'
Chef::Config[:http_retry_count] = 5
Chef::Log.level = :warn
host = `hostname -s`.strip
webui_group = (Etc.getgrnam('webui') rescue nil) ? 'webui' : 'root'

# Cluster: the other managers join before the switch, or their services lose the old secrets.
# They are reached like rbcli does: root SSH on the sync network.
def consul(path)
  JSON.parse(Net::HTTP.get(URI("http://127.0.0.1:8500/v1/#{path}")))
end

def on_node(node, cmd)
  system('ssh', '-o', 'ConnectTimeout=5', '-o', 'LogLevel=quiet', '-o', 'UserKnownHostsFile=/dev/null',
         '-o', 'PasswordAuthentication=no', '-o', 'StrictHostKeyChecking=no', '-i', '/root/.ssh/rsa', "root@#{node}", cmd)
end

def joined_managers
  consul('health/service/openbao').select { |s| s['Checks'].any? && s['Checks'].all? { |c| c['Status'] == 'passing' } }.map { |s| s['Node']['Node'] }
end

managers = consul('catalog/nodes').map { |n| n['Node'] }
peers = managers - [host]

migrated = (Chef::DataBagItem.load('rBglobal', 'openbao').raw_data rescue {})
if migrated['migrated']
  puts "This cluster was migrated to OpenBao on #{migrated['migrated']}: nothing to do."
  puts 'To rotate the passwords again: rb_openbao rotate --all'
  exit 0
end

recipes = (Chef::ServerAPI.new.get('cookbooks/rb-manager/_latest')['all_files'] || []).map { |f| f['name'] } rescue []
die 'the Chef server does not have the new rb-manager cookbook: run rb_upload_cookbooks.sh first' unless recipes.include?('recipes/openbao.rb')

##########################
# 1. OpenBao initialised
##########################
# only the OpenBao part of the configuration: the rest waits for the secrets (rb-manager refuses until then)
# Chef must not log diffs of, or back up, files that held secrets (as on new installs)
client_rb = %q(grep -q '^diff_disabled' /etc/chef/client.rb || echo 'diff_disabled true' >> /etc/chef/client.rb; ) +
            %q(grep -q '^file_backup_path' /etc/chef/client.rb || echo 'file_backup_path "/run/chef-backup"' >> /etc/chef/client.rb)
openbao_recipe = ->(n) { "#{client_rb}; chef-client --no-color -o 'role[#{n}],recipe[rb-manager::openbao]' >> /root/.openbao-migrate-chef.log 2>&1" }
step "Installing OpenBao on #{managers.join(', ')} (several minutes)"
system(openbao_recipe.call(host)) || die('chef-client for OpenBao failed here (see /root/.openbao-migrate-chef.log)')
system('systemctl stop chef-client')
failed = peers.map { |n| Thread.new { [n, on_node(n, "#{openbao_recipe.call(n)}; rc=$?; systemctl stop chef-client; exit $rc")] } }.map(&:value).reject { |_, ok| ok }.map(&:first)
die "chef-client for OpenBao failed on #{failed.join(', ')} (see /root/.openbao-migrate-chef.log there)" unless failed.empty?
status = JSON.parse(`BAO_ADDR=unix:///run/openbao/openbao.sock /usr/bin/bao status -format=json 2>/dev/null`) rescue nil
die 'OpenBao does not answer on /run/openbao/openbao.sock (see /root/.openbao-migrate-chef.log)' unless status
unless status['initialized']
  puts 'Not initialised yet: initialising'
  system('/usr/bin/rb_openbao', 'init') || die('rb_openbao init failed')
  puts 'Save the unseal key now (it is needed for the import below and after every reboot):'
  system('/usr/bin/rb_openbao', 'show-key') || die('rb_openbao show-key failed: run it, then this script again')
  status = JSON.parse(`BAO_ADDR=unix:///run/openbao/openbao.sock /usr/bin/bao status -format=json 2>/dev/null`)
end
die 'OpenBao is sealed: run rb_openbao unseal first' if status['sealed']
puts 'initialised and unsealed'

# Asked once; every rb_openbao call below gets it on stdin (never argv or environment)
require 'io/console'
key = nil
3.times do
  k = $stdin.getpass('OpenBao unseal key (spaces optional): ').split.join.downcase
  break key = k if k.match?(/\A\h{64}\z/)
  puts "  not a valid unseal key (64 hexadecimal characters, #{k.length} entered)"
end
die 'no valid unseal key entered' unless key

def with_key(key, *cmd)
  r, w = IO.pipe
  w.puts(key)
  w.close
  system(*cmd, in: r)
ensure
  r&.close
end

# initialised by an older rb_openbao: add what newer versions generate, never change a value
with_key(key, '/usr/bin/rb_openbao', 'setup') || die('rb_openbao setup failed (wrong unseal key?)')

if peers.any?
  step "Other managers: #{peers.join(', ')}"
  waiting = peers - joined_managers
  unless waiting.empty?
    puts "  joining #{waiting.join(', ')}"
    waiting.each do |n|
      # right after the init the new cluster sometimes refuses the first join: retry before giving up
      out, st = nil
      3.times do |i|
        sleep 15 if i.positive?
        out, st = Open3.capture2e('/usr/bin/rb_openbao', 'internal', 'unseal-node', n, stdin_data: "#{key}\n")
        break if st.success?
      end
      puts st.success? ? "  #{n}: #{out.lines.last.to_s.strip}" : "  #{n}: unseal failed:\n#{out.gsub(/^/, '    ')}"
    end
    36.times { break if (peers - joined_managers).empty?; sleep 5 }
  end
  waiting = peers - joined_managers
  die "not joined and unsealed yet: #{waiting.join(', ')} (check port 8200 on the sync network, then run this script again)" unless waiting.empty?
  puts '  all joined and unsealed'
end

################################
# 2. Collect the old secrets
################################
step 'Reading secrets from data bags and /etc/chef'
secret = File.exist?(DATA_BAG_SECRET) ? Chef::EncryptedDataBagItem.load_secret(DATA_BAG_SECRET) : nil
items = {} # "bag/id" => [data hash, encrypted?]
load_item = lambda do |bag, id|
  item_key = "#{bag}/#{id}"
  return items[item_key] if items.key?(item_key)
  raw = Chef::DataBagItem.load(bag, id).raw_data
  encrypted = raw.values.any? { |v| v.is_a?(Hash) && v.key?('encrypted_data') }
  items[item_key] = [encrypted ? Chef::EncryptedDataBagItem.new(raw, secret).to_hash : raw.to_hash, encrypted]
rescue Net::HTTPClientException, Net::HTTPServerException
  items[item_key] = nil
end

found = {} # OpenBao KV path => fields
add = lambda do |path, fields|
  fields = fields.reject { |_, v| v.nil? || v.to_s.empty? }
  found[path] = fields unless fields.empty?
end

(d, = load_item.call('passwords', 'redis')) && add.call('redis', 'pass' => d['pass'])
(d, = load_item.call('passwords', 'hub')) && add.call('hub', 'auth_token' => d['auth_token'])
(d, = load_item.call('passwords', 'vault')) && add.call('vault', 'hash_key' => d['hash_key'])
%w(db_redborder db_druid db_radius db_airflow vrrp).each do |i|
  (d, = load_item.call('passwords', i)) && add.call(i, 'pass' => d['pass'])
end
(d, = load_item.call('passwords', 'webui_secret')) && add.call('webui_secret', 'secret' => d['secret'])
ext, = load_item.call('rBglobal', 'external_services')
onprem_s3 = ext && ext['s3'] == 'onpremise'
if onprem_s3 && (d, = load_item.call('passwords', 's3'))
  add.call('s3', 's3_access_key_id' => d['s3_access_key_id'], 's3_secret_key_id' => d['s3_secret_key_id'])
end
if (d, = load_item.call('rBglobal', 'malware-bucket'))
  add.call('s3_malware', 's3_malware_access_key_id' => d['s3_malware_access_key_id'],
                         's3_malware_secret_key_id' => d['s3_malware_secret_key_id'])
end
CERT_APPS.each do |app|
  (d, = load_item.call('certs', app)) && d["#{app}_key"] &&
    add.call("cert_#{app}", 'key' => Base64.urlsafe_decode64(d["#{app}_key"]))
end
(d, = load_item.call('certs', 'rsa_pem')) && add.call('cert_rsa', 'key' => d['private_rsa'])
if File.file?(CLIENT_KEY) && !File.symlink?(CLIENT_KEY)
  add.call("cert_chef_client_#{host}", 'key' => File.read(CLIENT_KEY))
end
if File.file?(DATA_BAG_SECRET) && !File.symlink?(DATA_BAG_SECRET)
  add.call('cert_data_bag_secret', 'key' => File.read(DATA_BAG_SECRET))
end

# the next Chef run renders it into /run and shreds this copy; once rendered, OpenBao has the newer one
chef_server_here = system('systemctl -q is-enabled opscode-erchef')
if File.file?(CHEF_SERVER_SECRETS) && chef_server_here && !File.exist?(CHEF_SERVER_SECRETS_RUN)
  add.call('chef_server', 'secrets_json' => File.read(CHEF_SERVER_SECRETS))
end

if found.empty?
  puts 'Nothing left in the old places (migrated already)'
else
  puts "Found #{found.size} secrets: #{found.keys.sort.join(', ')}"
  unless options[:yes]
    print "\nImport them into OpenBao and switch this install to OpenBao secrets? [y/N] "
    die 'aborted, nothing changed' unless $stdin.gets.to_s.strip.casecmp?('y')
  end

  ######################
  # 3. Into OpenBao
  ######################
  # A chef-client run in the middle (old mode, fields already gone) would render empty passwords
  system('systemctl stop chef-client') && ($chef_stopped = true)

  # old installers appended the S3 keys and the DB superuser password to chef-server.rb (now cinc-server.rb)
  chef_server_rb = File.file?(CHEF_SERVER_RB) ? File.read(CHEF_SERVER_RB) : ''
  if chef_server_here && (chef_server_rb.match?(CHEF_SERVER_RB_SECRET) || !chef_server_rb.include?('insecure_addon_compat false'))
    step 'Chef server secrets out of cinc-server.rb'
    value = ->(attr, key) { chef_server_rb[/^#{attr}\['#{key}'\]\s*=\s*["']([^"']*)["']/, 1] }
    ctl = '/usr/lib/redborder/bin/rb_cinc_server_ctl'
    # the secret goes to its prompt, which reads it twice; never argv or env
    ctl_stdin = lambda do |secret, *args|
      IO.popen([ctl, *args], 'w', out: File::NULL) { |io| io.write("#{secret}\n#{secret}\n") }
      $?.success?
    end
    keys = %w[access_key_id secret_access_key].to_h { |k| [k, value.call('bookshelf', k)] }
    if keys.values.all?
      keys.all? { |k, v| ctl_stdin.call(v, 'set-secret', 'bookshelf', k) } ||
        die('cinc-server-ctl set-secret bookshelf failed: nothing else was changed')
    end
    if (pass = value.call('postgresql', 'db_superuser_password'))
      ctl_stdin.call(pass, 'set-db-superuser-password', '--yes') ||
        die('cinc-server-ctl set-db-superuser-password failed: nothing else was changed')
    end
    kept = chef_server_rb.lines.reject { |l| l.match?(CHEF_SERVER_RB_SECRET) || l.start_with?('insecure_addon_compat') }
    File.write(CHEF_SERVER_RB, "insecure_addon_compat false\n#{kept.join}")
    # reconfigure's own Chef run would log the diff of chef-server-running.json, secrets included (as rb-manager::harden_secrets)
    if File.file?(CHEF_SERVER_SOLO)
      solo = File.read(CHEF_SERVER_SOLO).gsub(/^(diff_disabled|file_backup_path)\s.*\n/, '')
      File.write(CHEF_SERVER_SOLO, "#{solo}diff_disabled true\nfile_backup_path \"/run/chef-backup\"\n")
    end
    system("#{ctl} reconfigure >> /root/.openbao-migrate-chef.log 2>&1") ||
      die('cinc-server-ctl reconfigure failed (see /root/.openbao-migrate-chef.log)')
    puts '  cinc-server.rb: secret lines removed, insecure_addon_compat false, values in the secrets file'
    found['chef_server'] = { 'secrets_json' => File.read(CHEF_SERVER_SECRETS) }
  end

  step 'Importing into OpenBao'
  out, st = Open3.capture2('/usr/bin/rb_openbao', 'import', stdin_data: "#{key}\n#{found.to_json}")
  puts out
  die 'rb_openbao import failed: nothing else was changed' unless st.success?
end

#############################################################
# 4. The switch first: OpenBao mode ignores the old fields
#############################################################
system('systemctl stop chef-client') && ($chef_stopped = true)
step 'Switching to OpenBao secrets'
flag = Chef::DataBagItem.new
flag.data_bag('rBglobal')
flag.raw_data = { 'id' => 'openbao', 'secrets' => true }
flag.save
puts '  rBglobal/openbao: secrets = true'

#######################################
# 5. Data bags without secret fields
#######################################
step 'Removing secret fields from the data bags'
save_item = lambda do |bag, id, data, encrypted|
  item = Chef::DataBagItem.new
  item.data_bag(bag)
  item.raw_data = encrypted ? Chef::EncryptedDataBagItem.encrypt_data_bag_item(data, secret) : data
  item.save
  puts "  #{bag}/#{id}: secret fields removed"
end
delete_item = lambda do |bag, id|
  next unless items["#{bag}/#{id}"] || (load_item.call(bag, id) rescue nil)
  Chef::DataBagItem.new.destroy(bag, id)
  puts "  #{bag}/#{id}: deleted"
end
strip_fields = lambda do |bag, id, fields|
  d, enc = load_item.call(bag, id)
  next unless d && fields.any? { |f| d.key?(f) }
  save_item.call(bag, id, d.reject { |k, _| fields.include?(k) }, enc)
end

delete_item.call('passwords', 'redis')
delete_item.call('passwords', 'hub')
delete_item.call('passwords', 'vault')
delete_item.call('passwords', 'webui_secret')
%w(db_redborder db_druid db_radius db_airflow vrrp).each { |i| strip_fields.call('passwords', i, %w(pass)) }
strip_fields.call('passwords', 's3', %w(s3_access_key_id s3_secret_key_id)) if onprem_s3
# the malware keys move to the chef-vault item malware_vault/keys (IPS sensors)
if (d, = load_item.call('rBglobal', 'malware-bucket')) && d['s3_malware_secret_key_id']
  keys = d.slice('s3_malware_access_key_id', 's3_malware_secret_key_id').to_json
  _, st = Open3.capture2('/usr/lib/redborder/bin/rb_malware_vault.sh', 'create', stdin_data: keys)
  if st.success?
    strip_fields.call('rBglobal', 'malware-bucket', %w(s3_malware_access_key_id s3_malware_secret_key_id))
  else
    warn 'WARNING: could not create the malware vault: rBglobal/malware-bucket keeps its keys'
  end
end
CERT_APPS.each { |app| strip_fields.call('certs', app, ["#{app}_key"]) }
delete_item.call('certs', 'root')
delete_item.call('certs', 'rsa_pem')
delete_item.call('certs', 'nginx') # unused, held an unencrypted private key

################################################
# 6. Chef's own keys into /run
################################################
step 'Chef keys into /run'

move_to_run = lambda do |etc_path, run_path|
  next if File.symlink?(etc_path) || !File.file?(etc_path)
  FileUtils.mkdir_p('/run/rb-secrets')
  File.chmod(0o711, '/run/rb-secrets')
  FileUtils.mkdir_p(File.dirname(run_path), mode: 0o750)
  FileUtils.chown('root', webui_group, File.dirname(run_path))
  File.open(run_path, File::WRONLY | File::CREAT | File::TRUNC, 0o640) { |f| f.write(File.read(etc_path)) }
  FileUtils.chown('root', webui_group, run_path)
  system('shred', '-u', etc_path) || die("could not shred #{etc_path}")
  File.symlink(run_path, etc_path)
  puts "  #{etc_path} -> #{run_path}"
end
move_to_run.call(CLIENT_KEY, RUN_CLIENT_KEY)
move_to_run.call(DATA_BAG_SECRET, RUN_DATA_BAG_SECRET)
# chef-client refuses to write or read its key through a symlink: point it at /run directly
client_rb = File.read('/etc/chef/client.rb')
unless client_rb.include?(RUN_CLIENT_KEY)
  File.write('/etc/chef/client.rb', client_rb.sub(/^client_key .*$/, %(client_key       "#{RUN_CLIENT_KEY}")))
  puts "  client.rb: client_key #{RUN_CLIENT_KEY}"
end
# Another manager's own Chef server secrets file: generated when its (stopped) Chef server was installed, unused
if File.file?(CHEF_SERVER_SECRETS) && !chef_server_here && !system('systemctl -q is-active opscode-erchef')
  system('shred', '-u', CHEF_SERVER_SECRETS) || die("could not shred #{CHEF_SERVER_SECRETS}")
  puts "  shredded (unused here): #{CHEF_SERVER_SECRETS}"
end
leftovers = %(for p in #{CHEF_LEFTOVERS}; do [ -e "$p" ] || continue; find "$p" -type f -exec shred -u {} + && rm -rf "$p" && echo "  $(hostname -s): shredded $p"; done)
system(leftovers)
peers.each { |n| on_node(n, leftovers) }
# Chef renders the S3 keys into /run; chef-server-{s3,postgresql}.rb were only install inputs
%w(/root/.s3cfg_initial /root/.s3cfg_malware_initial /root/.mcli/config.json /etc/redborder/s3_init_conf.yml
   /etc/redborder/s3_malware_init_conf.yml /etc/redborder/chef-server-s3.rb /etc/redborder/chef-server-postgresql.rb).each do |f|
  next if File.symlink?(f) || !File.file?(f)
  system('shred', '-u', f) || die("could not shred #{f}")
  puts "  shredded: #{f}"
end

#################################################
# 7. Chef: every service switches to /run files
#################################################
step 'Running chef-client twice here, then once on the other managers (output in /root/.openbao-migrate-chef.log)'
here_ok = false
2.times do |i|
  here_ok = system("chef-client --no-color >> /root/.openbao-migrate-chef.log 2>&1")
  puts "  run #{i + 1}: #{here_ok ? 'ok' : 'FAILED (see the log)'}"
  system('systemctl stop chef-client') # the run starts the daemon again; its own run would follow this one
end
system('systemctl start chef-client')
puts "  chef-client on #{peers.join(', ')} (several minutes)..." if peers.any?
chef_failed = peers.map do |n|
  Thread.new { [n, on_node(n, 'chef-client --no-color >> /root/.openbao-migrate-chef.log 2>&1')] }
end.map(&:value).reject { |_, ok| ok }.map(&:first)
peers.each { |n| puts "  #{n}: #{chef_failed.include?(n) ? 'FAILED (see /root/.openbao-migrate-chef.log there)' : 'ok'}" }
chef_failed.unshift(host) unless here_ok

#########################################################
# 8. Cleanup: scan knows every value now (all in OpenBao)
#########################################################
step 'Cleanup'
puts '  searching the disk for old secret values (several minutes)...'
scan, = Open3.capture2e('/usr/bin/rb_openbao', 'scan')
files = scan.lines.grep_v(/\Aknown: /).filter_map { |l| l[/\A(\/[^:]+): contains /, 1] }.uniq
found.delete('chef_server') # a whole JSON file: its lines are not values to redact in logs
values = found.values.flat_map(&:values).map(&:to_s).select { |v| v.length >= 8 }
values += found.values.flat_map(&:values).map(&:to_s).select { |v| v.include?("\n") }.flat_map { |v| v.lines.map(&:strip) }.select { |v| v.length >= 16 }
values = values.uniq
others = []
files.each do |f|
  if f !~ LOG_FILE || f.end_with?('.gz')
    others << f
    next
  end
  # in place: the daemons writing to it keep the same inode
  File.open(f, 'r+b') do |io|
    data = io.read
    values.each { |v| data = data.gsub(v.b, '<redacted>'.b) }
    io.rewind
    io.write(data)
    io.truncate(io.pos)
  end
  puts "  redacted: #{f}"
end
redact_cinc = '/usr/lib/redborder/scripts/rb_redact_cinc_logs.py'
system(redact_cinc)
peers.each { |n| on_node(n, redact_cinc) }
others.each { |f| puts "  STILL CONTAINS A SECRET (check by hand): #{f}" }

if options[:vacuum_journal]
  system('journalctl --rotate >/dev/null && journalctl --vacuum-time=1s >/dev/null')
  puts '  journal deleted'
else
  puts '  journal kept (binary, cannot be redacted; --vacuum-journal deletes it)'
end

rotated = false
if chef_failed.any?
  step 'Rotation skipped'
  puts "  Fix chef-client on #{chef_failed.join(', ')}, then on this manager: rb_openbao rotate --all"
else
  step 'Rotating passwords (new values in OpenBao and in Redis/PostgreSQL; services restart within a minute)'
  rotated = with_key(key, '/usr/bin/rb_openbao', 'rotate', '--all')
  puts '  rotation FAILED: fix the cause, then run this script again' unless rotated
end

key = nil

if rotated
  flag = Chef::DataBagItem.new
  flag.data_bag('rBglobal')
  flag.raw_data = { 'id' => 'openbao', 'secrets' => true, 'migrated' => Time.now.utc.strftime('%Y-%m-%d %H:%M UTC') }
  tries = 0
  begin
    flag.save
  rescue Net::HTTPClientException, Net::HTTPFatalError, SystemCallError
    # the s3 rotation restarts erchef
    raise if (tries += 1) > 18
    sleep 10
    retry
  end
end

step 'Result'
puts '  searching the disk again (several minutes)...'
puts `/usr/bin/rb_openbao scan 2>&1`.lines.grep_v(/\Aknown: /).join
puts "\nDone. New values: Redis, PostgreSQL, webui and S3 passwords."
puts 'Not rotated, their old values may remain in freed disk blocks: VRRP password (rb_openbao rotate vrrp),'
puts 'TLS private keys, the data bag key and the Chef server keys. See the rb_openbao README, Password rotation.'
