#!/usr/bin/env ruby

require 'json'
require 'mrdialog'
require 'yaml'
require 'netaddr'
require "#{ENV['RBLIB']}/rb_wiz_lib"
require "#{ENV['RBLIB']}/rb_config_utils.rb"

CONFFILE = "#{ENV['RBETC']}/rb_init_conf.yml"
DIALOGRC = "#{ENV['RBETC']}/dialogrc"
if File.exist?(DIALOGRC)
    ENV['DIALOGRC'] = DIALOGRC
end

def cancel_wizard()

    dialog = MRDialog.new
    dialog.clear = true
    dialog.title = "Setup Wizard Cancelled"

    text = <<EOF

The setup wizard has been cancelled.

To resume the installation, please run the setup again.

EOF
    result = dialog.msgbox(text, 11, 41)
    exit(1)

end


def strip_ansi_for_dialog(text)
    text.gsub(/\e\[[0-9;]*[A-Za-z]/, '')
end

def format_elapsed_time(total_seconds)
    hours = total_seconds / 3600
    minutes = (total_seconds % 3600) / 60
    seconds = total_seconds % 60

    format("%02d:%02d:%02d", hours, minutes, seconds)
end

def manager_ip_for_url(general_conf)
    management_iface = general_conf.dig("network", "management_interface")

    configured_iface = general_conf.dig("network", "interfaces")&.find do |iface|
        iface["device"] == management_iface
    end

    configured_ip = configured_iface&.dig("ip")
    return configured_ip unless configured_ip.nil? || configured_ip.empty?

    Socket.getifaddrs.each do |ifaddr|
        next unless ifaddr.name == management_iface
        next unless ifaddr.addr&.ipv4?

        return ifaddr.addr.ip_address
    end

    nil
end

if File.exist?('/etc/redborder/cluster-installed.txt')

    dialog = MRDialog.new
    dialog.clear = true
    dialog.title = "Manager already installed"
    text = <<EOF

Redborder manager is already installed in this machine.

EOF

result = dialog.msgbox(text, 11, 41)
cancel_wizard

end


puts "\033]0;redborder - setup wizard\007"

general_conf = {
    "hostname" => "",
    "cdomain" => "",
    "cloud" => false,
    "network" => {
        "interfaces" => [],
        "dns" => []
        },
    "serf" => {
        "multicast" => true,
        "sync_net" => "",
        "encrypt_key" => ""
        },
    "s3" => {
        "access_key" => "",
        "secret_key" => "",
        "bucket" => "",
        "endpoint" => ""
        },
    "postgresql" => {
        "superuser" => "",
        "password" => "",
        "host" => "",
        "port" => ""
        },
    "mode" => "full" # default mode
    }

# general_conf will dump its contents as yaml conf into rb_init_conf.yml

# TODO: intro to the wizard, define color set, etc.

text = <<EOF


This wizard will guide you through the essential steps to configure your
device as a Redborder node within a Redborder cluster.

The configuration process includes the following steps:

    - Network settings: Set up your network configuration
    - Serf configuration: Establish Serf communication settings
    - System settings: Configure the hostname, domain, and DNS
    - Node mode selection: Choose the node mode, which determines
    the set of services the node will run and its weight within the cluster

Would you like to proceed with the configuration?

EOF

dialog = MRDialog.new
dialog.clear = true
dialog.title = "Configure wizard"
yesno = dialog.yesno(text,0,0)

unless yesno # yesno is "yes" -> true
    cancel_wizard
end

text = <<EOF


In the next step, you'll configure your device's network settings.

First, you'll be asked to choose one of your interfaces to serve as the management interface. Then, you'll be prompted to select an interface for synchronization.

EOF

dialog = MRDialog.new
dialog.clear = true
dialog.title = "Configure Network"
dialog.msgbox(text,0,0)

netconf = NetConf.new
network_interfaces = netconf.get_network_interfaces()

if network_interfaces.empty?
    dialog = MRDialog.new
    dialog.clear = true
    dialog.title = "Error"

    dialog.msgbox("Error: No network interfaces found. The script will now exit.", 0, 0)
    exit
end

netconf.doit(network_interfaces)
cancel_wizard if netconf.cancel

network_interfaces.delete_if { |iface| iface[0] == netconf.management_iface }

netconf.doitsync(network_interfaces)
cancel_wizard if netconf.cancel

netconf.confdev.each_key do |interface|
    netconf.conf << netconf.confdev[interface].merge("device" => interface)
end

general_conf["network"]["management_interface"] = netconf.management_iface
general_conf["network"]["sync_interface"] = netconf.sync_interface
general_conf["network"]["interfaces"] = netconf.conf

text = <<EOF

In this step, you will configure the Serf service, which is responsible for creating and managing the cluster. Serf coordinates communication between nodes, handles certificate exchange, and determines the initial master node during cluster formation.

For this configuration, you will need to provide the following three parameters:

    - Synchronism network: Define the network for node synchronization.
    - Unicast/Multicast mode: Select the communication mode for cluster coordination.
    - Secret key: Set a key to encrypt Serf network traffic for secure communication.

EOF

dialog = MRDialog.new
dialog.clear = true
dialog.title = "Configure Cluster Service (Serf)"
dialog.no_label = "Cancel"
yesno = dialog.yesno(text,0,0)

cancel_wizard unless yesno

# Initialize hshnet for using in SerfSync configuration
hshnet = {}
listnetdev = Dir.entries("/sys/class/net/").select {|f| !File.directory? f}
listnetdev.each do |netdev|
    # loopback and devices with no pci nor mac are not welcome!
    next if netdev == "lo"
    general_conf["network"]["interfaces"].each do |i|
        if i["device"] == netdev && netdev != general_conf["network"]["management_interface"]
            begin
                n = NetAddr::CIDRv4.create("#{i["ip"]}/#{i["netmask"]}") # get network address from device ipaddr
                hshnet[netdev] = "#{n.network}#{n.netmask}" # format 192.168.1.0/24
            rescue NetAddr::ValidationError => e
                hshnet[netdev] = nil
            end
            break
        end
    end
    if hshnet[netdev].nil? or hshnet[netdev].empty?
        hshnet.delete(netdev)
    end
end

if hshnet.empty?
  text = <<~CONFIGURE_SYNC_NET

    Would you like to automatically configure the synchronism network based on your management interface IP?
    If decide not to, you will need to manually configure it.

  CONFIGURE_SYNC_NET

  dialog = MRDialog.new
  dialog.clear = true
  dialog.title = 'Configure Sync Network?'
  yesno = dialog.yesno(text, 0, 0)

  if yesno
    ip = netconf.conf[0]["ip"].split('.')[0..2].join('.') + '.0'
    netmask = netconf.conf[0]["netmask"]
    cidr = NetAddr::CIDR.create("#{ip}/#{netmask}")
    general_conf['serf']['sync_net'] = cidr.to_s
  else
    text = <<~SYNC_NETWORK_CONFIGURATION

      Please configure the synchronism network.

      Select one of the device networks to designate as the synchronism network. This network is essential for connecting nodes and building the cluster. It also facilitates communication between internal services.

      In some cases, the synchronism network may not have a default gateway and could be isolated from other networks.

    SYNC_NETWORK_CONFIGURATION

    dialog = MRDialog.new
    dialog.clear = true
    dialog.title = 'Configure Sync Network'
    dialog.msgbox(text, 0, 0)

    syncconf = SerfSyncDevConf.new
    syncconf.networks = hshnet
    syncconf.doit(general_conf['network']['sync_interface'])
    cancel_wizard if syncconf.cancel
    general_conf['serf']['sync_net'] = syncconf.conf
  end
else
  text = <<~SYNC_NETWORK_CONFIGURATION

    Please configure the synchronism network.

    Select one of the device networks to designate as the synchronism network. This network is essential for connecting nodes and building the cluster. It also facilitates communication between internal services.

    In some cases, the synchronism network may not have a default gateway and could be isolated from other networks.

  SYNC_NETWORK_CONFIGURATION

  dialog = MRDialog.new
  dialog.clear = true
  dialog.title = 'Configure Sync Network'
  dialog.msgbox(text, 0, 0)

  syncconf = SerfSyncDevConf.new
  syncconf.networks = hshnet
  syncconf.doit(general_conf['network']['sync_interface'])
  cancel_wizard if syncconf.cancel
  general_conf['serf']['sync_net'] = syncconf.conf
end

# Select multicast or unicast
mcastconf = SerfMcastConf.new
mcastconf.doit # launch wizard
cancel_wizard if mcastconf.cancel
general_conf["serf"]["multicast"] = mcastconf.conf

# Password for serf
cryptconf = SerfCryptConf.new
cryptconf.doit # launch wizard
cancel_wizard if cryptconf.cancel
general_conf["serf"]["encrypt_key"] = cryptconf.conf

# Conf for hostname and domain
hostconf = HostConf.new
hostconf.doit # launch wizard
cancel_wizard if hostconf.cancel
general_conf["hostname"] = hostconf.conf[:hostname]
general_conf["cdomain"] = hostconf.conf[:domainname]

# Conf for DNS
    text = <<EOF

Would you like to manually configure DNS servers?

If your network is set to Dynamic and you are receiving DNS servers automatically via DHCP, it is recommended to select 'No' for this option.

EOF

dialog = MRDialog.new
dialog.clear = true
dialog.title = "Configure DNS"
yesno = dialog.yesno(text,0,0)

if yesno # yesno is "yes" -> true
    # configure dns
    dnsconf = DNSConf.new
    dnsconf.doit # launch wizard
    cancel_wizard if dnsconf.cancel
    general_conf["network"]["dns"] = dnsconf.conf
else
    general_conf["network"].delete("dns")
end

# External S3 storage
text = <<EOF

Do you need to use Amazon S3 Storage service?

EOF

dialog = MRDialog.new
dialog.clear = true
dialog.title = "Confirm Configuration"
dialog.dialog_options = "--defaultno"
yesno = dialog.yesno(text,8,50)

if yesno # yesno is "yes" -> true
    # configure dns
    s3conf = S3Conf.new
    s3conf.doit # launch wizard
    cancel_wizard if s3conf.cancel
    general_conf["s3"] = s3conf.conf
else
    general_conf.delete("s3")
end

# External Postgres DataBase
text = <<EOF

Do you want to use Amazon RDS service or other
external PostygreSQL DataBase?

EOF

dialog = MRDialog.new
dialog.clear = true
dialog.title = "Confirm Configuration"
dialog.dialog_options = "--defaultno"
yesno = dialog.yesno(text,8,50)

if yesno # yesno is "yes" -> true
    # configure dns
    rdsconf = RDSConf.new
    rdsconf.doit # launch wizard
    cancel_wizard if rdsconf.cancel
    general_conf["postgresql"] = rdsconf.conf
else
    general_conf.delete("postgresql")
end


# Set mode
modeconf = ModeConf.new
modeconf.doit # launch wizard
cancel_wizard if modeconf.cancel
general_conf["mode"] = modeconf.conf

# Confirm
text = <<EOF

You have selected the following parameter values for your configuration:
EOF

unless general_conf['hostname'].empty?
    text += "\n- Hostname:\n"
    text += "    #{general_conf['hostname']}\n"
end

unless general_conf['cdomain'].empty?
    text += "\n- Domain Name:\n"
    text += "    #{general_conf['cdomain']}\n"
end

unless general_conf["network"]["interfaces"].empty?
    text += "\n- Networking:\n"
    general_conf["network"]["interfaces"].each do |i|
        text += "\n    device: #{i["device"]}\n"
        text += "    mode: #{i["mode"]}\n"
        if i["mode"] == "static"
            text += "    ip: #{i["ip"]}\n"
            text += "    netmask: #{i["netmask"]}\n"
            unless i["gateway"].nil? or i["gateway"] == ""
                text += "    gateway: #{i["gateway"]}\n"
            end
        end
    end
end

unless general_conf["network"]["management_interface"].nil?
    text += "\n- Management Interface:\n"
    text += "    #{general_conf["network"]["management_interface"]}\n"
end

unless general_conf["network"]["sync_interface"].nil?
    text += "\n- Synchronism Interface:\n"
    text += "    #{general_conf["network"]["sync_interface"]}\n"
end

unless general_conf["s3"].nil?
    text += "\n- AWS S3:\n"
    text += "    AWS access key: #{general_conf["s3"]["access_key"]}\n"
    text += "    AWS secret key: #{general_conf["s3"]["secret_key"]}\n"
    text += "    bucket: #{general_conf["s3"]["bucket"]}\n"
    text += "    endpoint: #{general_conf["s3"]["endpoint"]}\n"
end

unless general_conf["postgresql"].nil?
    text += "\n- AWS RDS or External PostgreSQL:\n"
    text += "    superuser: #{general_conf["postgresql"]["superuser"]}\n"
    text += "    password: #{general_conf["postgresql"]["password"]}\n"
    text += "    host: #{general_conf["postgresql"]["host"]}\n"
    text += "    port: #{general_conf["postgresql"]["port"]}\n"
end

text += "\n- Serf:\n"
text += "    mode: #{general_conf["serf"]["multicast"] ? "multicast" : "unicast"}\n"
unless general_conf["serf"]["sync_net"].nil? || general_conf["serf"]["sync_net"].empty?
    text += "    sync net: #{general_conf["serf"]["sync_net"]}\n"
end
text += "    encrypt key: #{general_conf["serf"]["encrypt_key"]}\n"

text += "\n- Mode: #{general_conf["mode"]}\n\n"

unless general_conf["network"]["dns"].nil?
    text += "- DNS:\n"
    general_conf["network"]["dns"].each do |dns|
        text += "    #{dns}\n"
    end
end

text += "\nWould you like to proceed with the installation?\n \n"

dialog = MRDialog.new
dialog.clear = true
dialog.title = "Confirm configuration"
yesno = dialog.yesno(text,0,0)

unless yesno # yesno is "yes" -> true
    cancel_wizard
end

# A manager that joins an existing cluster needs the cluster's OpenBao unseal key (saved after the first
# manager's install) to unlock its OpenBao during the install. Asked before the logged rb_init_conf run and
# kept in memory only (/run): cookbook-openbao hands it to 'rb_openbao unseal', which wipes it. Not asked
# for the first manager; a manager that turns out to be the leader wipes it (rb_configure_leader.sh).
loop do
    # dialog itself, the answer through a pipe: MRDialog#passwordbox writes the answer to a file in /tmp (disk)
    r, w = IO.pipe
    pid = Process.spawn('dialog', '--clear', '--insecure', '--title', 'OpenBao unseal key', '--output-fd', '3',
                        '--passwordbox', "\nOnly when this manager JOINS an existing cluster: the OpenBao unseal key of the cluster\n(saved after the first manager's install).\n\nLeave empty for the first manager of a cluster. Without the key a joining manager\nstays locked until you run 'rb_openbao unseal' on it.", '14', '90', 3 => w)
    w.close
    key = r.read
    r.close
    Process.wait(pid)
    break unless $?.success? # Cancel / Esc: no key
    key = key.gsub(/\s+/, '').downcase
    break if key.empty?
    if key.match?(/\A\h{64}\z/)
        Dir.mkdir('/run/rb_openbao', 0o700) unless Dir.exist?('/run/rb_openbao')
        File.open('/run/rb_openbao/join_key', File::WRONLY | File::CREAT | File::TRUNC, 0o400) { |f| f.write(key) }
        break
    end
    MRDialog.new.tap { |d| d.clear = true }.msgbox("That is not an OpenBao unseal key (64 hexadecimal characters, spaces allowed).", 7, 90)
end

File.open(CONFFILE, 'w') {|f| f.write general_conf.to_yaml } #Store

#exec("#{ENV['RBBIN']}/rb_init_conf.sh")
command = "#{ENV['RBBIN']}/rb_init_conf"
log_file = "/root/.install-rb-init-conf.log"

File.open(log_file, 'w') {}
start_time = Time.now
pid = Process.spawn('script', '-qefc', command, log_file, out: '/dev/null', err: '/dev/null')

progress = 0
MILESTONES = {
  "Registering chef-client"           => 30,
  "/var/www/rb-rails/config/aws.yml"  => 50,
  "/etc/logstash/pipelines"           => 75,
  "private-chef-server"               => 95,
  "Configuring cgroups"               => 99
}
dialog_command = [
  "dialog",
  "--title", "Applying Configuration",
  "--gauge", "Executing rb_init_conf", "20", "100", "0"
]

last_position = 0
recent_lines = []
rb_init_conf_status = nil

IO.popen(dialog_command, "w") do |gauge_io|
  while Process.waitpid(pid, Process::WNOHANG).nil?
    if File.exist?(log_file)
      File.open(log_file, 'r') do |f|
        f.seek(last_position)
        new_output = f.read
        last_position = f.pos
        if new_output && !new_output.empty?
          MILESTONES.each do |keyword, target_pct|
            if new_output.include?(keyword) && progress < target_pct
                progress = target_pct.to_f
            end
          end

          sanitized_output = strip_ansi_for_dialog(new_output)
          recent_lines.concat(sanitized_output.split(/\r?\n/))
          recent_lines = recent_lines.last(8)
        end
      end
    end

    status_output = recent_lines.reject(&:empty?).join("\n")
    status_output = "(waiting for configuration...)" if status_output.empty?

    elapsed_seconds = (Time.now - start_time).to_i
    elapsed_time = format_elapsed_time(elapsed_seconds)

    gauge_io.puts("XXX")
    gauge_io.puts(progress.to_i)
    gauge_io.puts("Running initial configuration: #{elapsed_time}\n\n#{status_output}")
    gauge_io.puts("XXX")
    gauge_io.flush

    progress += (100 - progress) * 0.0005
    sleep 0.5
  end

  rb_init_conf_status = $?
  gauge_io.puts("100")
  gauge_io.flush
end

exit_status = rb_init_conf_status.exitstatus
elapsed_seconds = (Time.now - start_time).to_i
elapsed_time = format_elapsed_time(elapsed_seconds)
manager_ip = manager_ip_for_url(general_conf)
manager_url = manager_ip.nil? ? 'https://<ip>/' : "https://#{manager_ip}/"

dialog = MRDialog.new
dialog.clear = true
dialog.title = "Configuration result"

show_key = false
if exit_status.zero?
  msg = "Manager configuration finished successfully.\nTotal configuration time: #{elapsed_time}\n\nYou can now visit the web interface at #{manager_url}"
  if File.exist?('/run/rb_openbao/unseal_key')
    msg += "\n\nShow the OpenBao unseal key now? It is needed after a reboot and lost\nif this node reboots before you save it (later: rb_openbao show-key)."
    show_key = dialog.yesno(msg, 13, 90)
  else
    dialog.msgbox(msg, 9, 90)
  end
else
  dialog.msgbox("rb_init_conf/bootstrap failed (exit code #{exit_status}).\nCheck #{log_file} for details.", 8, 80)
end

# The OpenBao unseal key is shown here, outside the logged rb_init_conf run, and only once.
if show_key
  # dialog leaves the tty without newline translation (staircase output, garbled paste)
  system('stty', 'sane')
  system('clear')
  begin
    system('/usr/bin/rb_openbao', 'show-key')
  rescue Interrupt
    # rb_openbao already printed what to do next
  end
end

## vim:ts=4:sw=4:expandtab:ai:nowrap:formatoptions=croqln:
