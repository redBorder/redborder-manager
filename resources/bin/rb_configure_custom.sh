#!/bin/bash
# redborder CUSTOM node initialization

source /etc/profile
source $RBLIB/rb_manager_functions.sh

KNIFE_RB=/root/.chef/knife.rb
CHEF_ATTEMPTS=5
CHEF_RETRY_WAIT=30

# With several managers joining at the same time the chef server can answer 403/500 to the
# validator (erchef timing out under load). The node was left without client, node and run list,
# and the script still ended with "configured!". Each chef step below is retried and checked.

# Waits before the next attempt (not after the last one). With a random part: the managers that
# failed together under load do not all come back to erchef at the same time
function chef_retry_wait() {
  local attempt=$1
  [ "$attempt" -lt "$CHEF_ATTEMPTS" ] && sleep $((CHEF_RETRY_WAIT + RANDOM % CHEF_RETRY_WAIT))
  return 0
}

# Uploads the role of this manager (/var/chef/data/role/<hostname>.json)
function upload_chef_role() {
  local attempt
  for attempt in $(seq 1 $CHEF_ATTEMPTS); do
    knife role -c $KNIFE_RB from file /var/chef/data/role/$CLIENTNAME.json
    knife role -c $KNIFE_RB show $CLIENTNAME &>/dev/null && return 0
    error_title "WARNING: uploading the role $CLIENTNAME failed (attempt $attempt/$CHEF_ATTEMPTS)"
    chef_retry_wait $attempt
  done
  return 1
}

# Registers the client and the node of this manager in the chef server
function register_chef_client() {
  local attempt
  for attempt in $(seq 1 $CHEF_ATTEMPTS); do
    chef-client
    if [ -f /etc/chef/client.pem ] && knife node -c $KNIFE_RB show $CLIENTNAME &>/dev/null; then
      return 0
    fi
    error_title "WARNING: chef-client registration failed (attempt $attempt/$CHEF_ATTEMPTS)"
    # A failed registration can leave the client in the chef server without its key here,
    # and the validator cannot create it again until it is deleted
    [ ! -f /etc/chef/client.pem ] && knife client -c $KNIFE_RB delete $CLIENTNAME -y &>/dev/null
    chef_retry_wait $attempt
  done
  return 1
}

# Prints the roles of this manager that are not in its run list
function missing_chef_roles() {
  local role run_list
  run_list=$(knife node -c $KNIFE_RB show $CLIENTNAME -r 2>/dev/null) || run_list=""
  for role in "role[manager]" "role[$CLIENTNAME]"; do
    echo "$run_list" | grep -qF "$role" || echo "$role"
  done
}

# Adds the roles that are not yet in the run list of this node
function add_chef_run_list() {
  local attempt role
  for attempt in $(seq 1 $CHEF_ATTEMPTS); do
    while read -r role; do
      [ -n "$role" ] && knife node -c $KNIFE_RB run_list add $CLIENTNAME "$role"
    done <<< "$(missing_chef_roles)"
    [ -z "$(missing_chef_roles)" ] && return 0
    error_title "WARNING: adding the roles to the run list failed (attempt $attempt/$CHEF_ATTEMPTS)"
    chef_retry_wait $attempt
  done
  return 1
}

# Checks that the client of this node is in the admins group of the chef server (the clients of
# the group only: the text output also has its users and actors, and grep -w would take
# "jenkins-manager1" for "manager1")
function in_chef_admins_group() {
  # jq -en with input: jq 1.6 -e exits 0 with no input at all (knife failing), and the node was taken
  # as a member of the group
  knife group -c $KNIFE_RB show admins -F json 2>/dev/null | jq -en --arg c "$CLIENTNAME" 'input | .clients | index($c) != null' &>/dev/null
}

# Adds the client of this node to the admins group of the chef server
function add_chef_admins_group() {
  local attempt
  for attempt in $(seq 1 $CHEF_ATTEMPTS); do
    in_chef_admins_group || knife group -c $KNIFE_RB add client $CLIENTNAME admins &>/dev/null
    in_chef_admins_group && return 0
    error_title "WARNING: adding $CLIENTNAME to the admins group failed (attempt $attempt/$CHEF_ATTEMPTS)"
    chef_retry_wait $attempt
  done
  return 1
}

########
# MAIN #
########
start_script=$(date +%s) # Save init time

CHEFORG="redborder"
CLIENTNAME=$(hostname -s)
MANAGERMODE=$(serf members -status alive -name=$CLIENTNAME -format=json | jq -r .members[].tags.mode)

# Get cdomain
[ -f /etc/redborder/cdomain ] && cdomain=$(head -n 1 $RBETC/cdomain | tr '\n' ' ' | awk '{print $1}')

# Keep the original DNS servers (chef-client uses them for /etc/resolv.conf)
cp -f /etc/resolv.conf $RBETC/original_resolv.conf

# Bootstrap names in /etc/hosts. Once chef-client runs, rb_update_hosts.sh
# replaces them with all the managers that run each service
IPLEADER=$(serf members -status alive -tag leader=ready | awk {'print $2'} |cut -d ":" -f 1 | head -n1)
[ "x$IPLEADER" == "x" ] && IPLEADER=$(serf members -status alive -tag cluster=ready | awk {'print $2'} |cut -d ":" -f 1 | head -n1)
grep -q erchef.service.${cdomain} /etc/hosts
[ $? -ne 0 -a "x$IPLEADER" != "x" ] && echo "$IPLEADER   erchef.service.${cdomain}" >> /etc/hosts

IP_S3=$(serf members -status alive -tag s3=ready | awk {'print $2'} |cut -d ":" -f 1 | head -n1)
grep -q s3.service.${cdomain} /etc/hosts
[ $? -ne 0 -a "x$IP_S3" != "x" ] && echo "$IP_S3   s3.service s3.service.${cdomain}" >> /etc/hosts

# Add master.postgresql.service to /etc/hosts (only once: the script can be run again)
IP_PG=$(serf members -tag postgresql=ready | awk {'print $2'} |cut -d ":" -f 1 | head -n1)
grep -q master.postgresql.service /etc/hosts
[ $? -ne 0 -a "x$IP_PG" != "x" ] && echo "$IP_PG master.postgresql.service" >> /etc/hosts

# Get chef validator and admin certificates. Each one goes through a file of mktemp (mode
# 0600, random name): with a fixed /tmp name any user could read the key or plant a link
KEYTMP=$(mktemp) && $RBBIN/serf-query-file -q certificate-validator > $KEYTMP && mv -Z $KEYTMP /etc/chef/redborder-validator.pem
[ "x$?" != "x0" ] && error_title "ERROR getting redborder-validator.pem Chef certificate" && exit 1

KEYTMP=$(mktemp) && $RBBIN/serf-query-file -q certificate-admin > $KEYTMP && mv -Z $KEYTMP /etc/chef/admin.pem
[ "x$?" != "x0" ] && error_title "ERROR getting admin.pem Chef certificate" && exit 1

KEYTMP=$(mktemp) && $RBBIN/serf-query-file -q databag-secret > $KEYTMP && mv -Z $KEYTMP /etc/chef/encrypted_data_bag_secret
[ "x$?" != "x0" ] && error_title "ERROR getting encrypted_data_bag_secret Chef data bag secret" && exit 1

#############################
# CHEF CLIENT Configuration #
#############################

# Knife configuration
mkdir -p /root/.chef
[ ! -f /root/.chef/knife.rb ] && cp /etc/chef/knife.rb.default /root/.chef/knife.rb
# Create new client.rb file
[ ! -f /etc/chef/client.rb ] && cp /etc/chef/client.rb.default /etc/chef/client.rb

# Customize client.rb
sed -i "s/\HOSTNAME/$CLIENTNAME/g" /etc/chef/client.rb
sed -i "s|^chef_server_url .*|chef_server_url  \"https://erchef.service.$cdomain:4443/organizations/$CHEFORG\"|" /etc/chef/client.rb

# Customize knife.rb
sed -i "s/\HOSTNAME/admin/g" /root/.chef/knife.rb
sed -i "s|^chef_server_url .*|chef_server_url  \"https://erchef.service.$cdomain:4443/organizations/$CHEFORG\"|" /root/.chef/knife.rb
sed -i "s/client\.pem/admin\.pem/g" /root/.chef/knife.rb

# Create specific role for this node
e_title "Creating custom chef role"
# Already renamed when the script is run again
[ -f /var/chef/data/role/manager_node.json ] && mv /var/chef/data/role/manager_node.json /var/chef/data/role/$(hostname -s).json
# Change hostname in new role
sed -i "s/manager_node/$(hostname -s)/g" /var/chef/data/role/$(hostname -s).json
# Upload custom role (chef-client fails on every run if its run list has a role that is not there)
if ! upload_chef_role; then
  error_title "ERROR uploading the role $CLIENTNAME to the chef server, custom node NOT configured. Run rb_configure_custom.sh again"
  exit 1
fi

# Create chef node and client from files in /etc/chef
e_title "Registering chef-client ..."
if ! register_chef_client; then
  error_title "ERROR registering $CLIENTNAME in the chef server, custom node NOT configured. Run rb_configure_custom.sh again"
  exit 1
fi

# Adding chef roles to node
if ! add_chef_run_list; then
  error_title "ERROR adding the roles to the run list of $CLIENTNAME, custom node NOT configured. Run rb_configure_custom.sh again"
  exit 1
fi

# MANAGER MODES
e_title "Configuring manager mode"
# Set manager role
[ "x$MANAGERMODE" == "x" ] && MANAGERMODE="custom"
$RBBIN/rb_set_mode $MANAGERMODE

# Update timestamp #??#
$RBBIN/rb_update_timestamp &>/dev/null

# Cleaning yum data and cache
yum clean all

#Add client to admins group
if ! add_chef_admins_group; then
  error_title "ERROR adding $CLIENTNAME to the admins group of the chef server, custom node NOT configured. Run rb_configure_custom.sh again"
  exit 1
fi

# Multiple runs of chef-client
e_title "Configuring Chef-Client. Please wait...  "
e_title "redborder install run $(date)" #>>/root/.install-chef-client.log
chef-client #&>/root/.install-chef-client.log
# The permissions of client.pem (and of the other chef keys) are set by the chef-client run
# (cookbook rb-manager): only root and the group webui can read it

e_title "Enabling chef-client service"
systemctl enable chef-client
systemctl start chef-client

# Copy dhclient hook
cp -f /usr/lib/redborder/lib/dhclient-enter-hooks /etc/dhcp/dhclient-enter-hooks
end_script=$(date +%s) # Save finish scrip time
runtime=$((end_script-start_script)) # Calculate duration of script
runtime_min=$(echo "scale=2; $runtime / 60" | bc -l) # Calculate duration of script in minutes

e_title "Custom Node configured! ($runtime_min minutes)"
date > /etc/redborder/cluster-installed.txt
