#!/bin/bash
# redborder CUSTOM node initialization

source /etc/profile
source $RBLIB/rb_manager_functions.sh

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

# Add master.postgresql.service to /etc/hosts
IP_PG=$(serf members -tag postgresql=ready | awk {'print $2'} |cut -d ":" -f 1 | head -n1)
echo "$IP_PG master.postgresql.service" >> /etc/hosts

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
mv /var/chef/data/role/manager_node.json /var/chef/data/role/$(hostname -s).json
# Change hostname in new role
sed -i "s/manager_node/$(hostname -s)/g" /var/chef/data/role/$(hostname -s).json
# Upload custom role
knife role -c /root/.chef/knife.rb from file /var/chef/data/role/$CLIENTNAME.json

# Create chef node and client from files in /etc/chef
e_title "Registering chef-client ..."
chef-client

# Adding chef roles to node
knife node -c /root/.chef/knife.rb run_list add $CLIENTNAME "role[manager]"
knife node -c /root/.chef/knife.rb run_list add $CLIENTNAME "role[$CLIENTNAME]"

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
knife group add client `hostname -s` admins &>/dev/null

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
