#!/bin/bash
# redborder LEADER node initialization
# This node is the first of the cluster. It install and configure chef-server

source /etc/profile
source $RBLIB/rb_manager_functions.sh
source $RBETC/rb_init_conf.conf

function cinc_server_ctl() {
  $RBBIN/rb_cinc_server_ctl "$@"
}

function configure_db(){
  # Configuring database passwords
  [ "x$REDBORDERDBPASS" == "x" ] && REDBORDERDBPASS="`< /dev/urandom tr -dc A-Za-z0-9 | head -c128 | sed 's/ //g'`"
  [ "x$DRUIDDBPASS" == "x" ] && DRUIDDBPASS="`< /dev/urandom tr -dc A-Za-z0-9 | head -c128 | sed 's/ //g'`"
  [ "x$RADIUSPASS" == "x" ] && RADIUSPASS="`< /dev/urandom tr -dc A-Za-z0-9 | head -c128 | sed 's/ //g'`"
  [ "x$MONITORSPASS" == "x" ] && MONITORSPASS="`< /dev/urandom tr -dc A-Za-z0-9 | head -c128 | sed 's/ //g'`"
  [ "x$AIRFLOWPASS" == "x" ] && AIRFLOWPASS="`< /dev/urandom tr -dc A-Za-z0-9 | head -c128 | sed 's/ //g'`"

  # the admin password in a pgpass file in tmpfs, not in psql's environment
  mkdir -p -m 0700 /run/redborder
  export PGPASSFILE=/run/redborder/pgpass
  local pw=${DB_ADMINPASS//\\/\\\\}
  (umask 077; printf '%s:*:*:%s:%s\n' "$DB_HOST" "$DB_ADMINUSER" "${pw//:/\\:}" > $PGPASSFILE)
  unset pw

  # Druid DATABASE
  printf "%s\n" "CREATE USER druid WITH PASSWORD '$DRUIDDBPASS';" | psql -U $DB_ADMINUSER -h $DB_HOST
  psql -U $DB_ADMINUSER -h $DB_HOST -c "DROP DATABASE IF EXISTS druid;"
  psql -U $DB_ADMINUSER -h $DB_HOST -c "GRANT druid TO $DB_ADMINUSER;"
  psql -U $DB_ADMINUSER -h $DB_HOST -c "CREATE DATABASE druid OWNER druid;"

  # redborder DATABASE
  printf "%s\n" "CREATE USER redborder WITH PASSWORD '$REDBORDERDBPASS';" | psql -U $DB_ADMINUSER -h $DB_HOST
  psql -U $DB_ADMINUSER -h $DB_HOST -c "DROP DATABASE IF EXISTS redborder;"
  psql -U $DB_ADMINUSER -h $DB_HOST -c "GRANT redborder TO $DB_ADMINUSER;"
  psql -U $DB_ADMINUSER -h $DB_HOST -c "CREATE DATABASE redborder OWNER redborder;"

  # radius DATABASE
  printf "%s\n" "CREATE USER radius WITH PASSWORD '$RADIUSPASS';" | psql -U $DB_ADMINUSER -h $DB_HOST
  psql -U $DB_ADMINUSER -h $DB_HOST -c "DROP DATABASE IF EXISTS radius;"
  psql -U $DB_ADMINUSER -h $DB_HOST -c "GRANT radius TO $DB_ADMINUSER;"
  psql -U $DB_ADMINUSER -h $DB_HOST -c "CREATE DATABASE radius OWNER radius;"

  # monitors DATABASE
  printf "%s\n" "CREATE USER monitors WITH PASSWORD '$MONITORSPASS';" | psql -U $DB_ADMINUSER -h $DB_HOST
  psql -U $DB_ADMINUSER -h $DB_HOST -c "DROP DATABASE IF EXISTS monitors;"
  psql -U $DB_ADMINUSER -h $DB_HOST -c "GRANT monitors TO $DB_ADMINUSER;"
  psql -U $DB_ADMINUSER -h $DB_HOST -c "CREATE DATABASE monitors OWNER monitors;"

  # Replication User
  psql -U $DB_ADMINUSER -h $DB_HOST -c "CREATE USER rep REPLICATION LOGIN CONNECTION LIMIT 100;"

  # airflow DATABASE
  printf "%s\n" "CREATE USER airflow WITH PASSWORD '$AIRFLOWPASS';" | psql -U $DB_ADMINUSER -h $DB_HOST
  psql -U $DB_ADMINUSER -h $DB_HOST -c "DROP DATABASE IF EXISTS airflow;"
  psql -U $DB_ADMINUSER -h $DB_HOST -c "GRANT airflow TO $DB_ADMINUSER;"
  psql -U $DB_ADMINUSER -h $DB_HOST -c "CREATE DATABASE airflow OWNER airflow;"

  shred -u $PGPASSFILE
  unset PGPASSFILE
}

function configure_sensor_nodes(){
  # CEP sensor
  mkdir -p /var/chef/data/node/
  cat > /var/chef/data/node/cep.json <<- _RBEOF2_
{
  "name": "cep",
  "chef_environment": "_default",
  "run_list": [
    "role[cep-sensor]"
  ],
  "normal": {
    "ipaddress": "127.0.0.1",
    "rbname": "CEP",
    "rbversion": null,
    "redborder": {
      "ipaddress": "127.0.0.1",
      "observation_id": "",
      "parent_id": null,
      "sensor_uuid": "$(cat /proc/sys/kernel/random/uuid)"
    }
  }
}
_RBEOF2_
}

# secret fields wait in tmpfs until 'rb_openbao init' imports them
function seed(){
  ( umask 077; mkdir -p /run/rb_openbao/seed && cat > /run/rb_openbao/seed/$1.json )
}

function configure_dataBags(){

  # Chef server configuration file
  ERCHEFCFG="/opt/cinc-project/embedded/service/opscode-erchef/sys.config"
  #S3INITCONF="${RBETC}/s3_init_conf.yml"
  S3INITCONF=$(if [ -f "${RBETC}/s3_init_conf.yml" ]; then echo "${RBETC}/s3_init_conf.yml"; else echo "${RBETC}/rb_init_conf.yml"; fi)
  S3MALWAREINITCONF=$(if [ -f "${RBETC}/s3_malware_init_conf.yml" ]; then echo "${RBETC}/s3_malware_init_conf.yml"; else echo "${RBETC}/rb_malware_init_conf.yml"; fi)

  # Data bag encrypted key
  [ "x$DATABAGKEY" == "x" ] && DATABAGKEY="`< /dev/urandom tr -dc A-Za-z0-9 | head -c128 | sed 's/ //g'`"
  # create the webui group now: without it the webui's first db:seed fails (keys are root:webui 0640)
  getent group webui >/dev/null || groupadd -r webui
  install -d -m 0711 /run/rb-secrets && install -d -m 0750 -g webui /run/rb-secrets/chef-databag
  ( umask 027; echo "$DATABAGKEY" > /run/rb-secrets/chef-databag/encrypted_data_bag_secret )
  chgrp webui /run/rb-secrets/chef-databag/encrypted_data_bag_secret
  ln -sfn /run/rb-secrets/chef-databag/encrypted_data_bag_secret /etc/chef/encrypted_data_bag_secret
  ( umask 077; mkdir -p /run/rb_openbao/seed
    ruby -rjson -e 'print({ "key" => File.read(ARGV[0]) }.to_json)' /run/rb-secrets/chef-databag/encrypted_data_bag_secret > /run/rb_openbao/seed/cert_data_bag_secret.json )

  # Obtaining chef database current configuration
  OPSCODE_DBHOST="`grep {db_host $ERCHEFCFG | sed 's/[^"]*"//' | sed 's/"},[ ]*$//'`"
  [ "x$OPSCODE_DBHOST" == "x127.0.0.1" ] && OPSCODE_DBHOST=$IPLEADER
  OPSCODE_DBPORT="`grep {db_port $ERCHEFCFG |sed 's/.*{db_port, //' | sed 's/},//'`"
  # The database passwords are not in sys.config / database.yml: erchef, oc_bifrost and oc_id read
  # them from the veil secrets (database.yml only has a placeholder and, in Cinc 15.10, a comment
  # line with the word "password" that broke the JSON of the data bag). Read the real ones.
  OPSCODE_DBPASS="$(cinc_server_ctl show-secret opscode_erchef sql_password 2>/dev/null)"
  OPSCODE_OCID_PASS="$(cinc_server_ctl show-secret oc_id sql_password 2>/dev/null)"
  OPSCODE_OCBIFROST_PASS="$(cinc_server_ctl show-secret oc_bifrost sql_password 2>/dev/null)"

  # Obtaining chef cookbook storage current configuration
  S3KEY="`grep -A 4 '^s3:' ${S3INITCONF} | grep access_key  | awk '{print $2}'`"
  S3SECRET="`grep -A 4 '^s3:' ${S3INITCONF} | grep secret_key | awk '{print $2}'`"
  S3HOST="`cat /etc/redborder/rb_init_conf.yml | grep endpoint | awk {'print $2'}`" #CHECK If bookshelf enabled, this value will be empty
  S3URL="`grep s3_url, $ERCHEFCFG | sed 's/[^"]*"//' | sed 's/"},[ ]*$//'`"
  S3EXTERNALURL="`grep s3_external_url $ERCHEFCFG | sed 's/[^"]*"//' | sed 's/"},[ ]*$//'`" #CHECK when {s3_external_url, host_header},
  S3BUCKET="`grep s3_platform_bucket_name $ERCHEFCFG | sed 's/[^"]*"//' | sed 's/"},[ ]*$//'`"

  # Obtaining S3 malware bucket configuration
  S3_MALWARE_KEY="`grep -A 4 '^malware:' ${S3MALWAREINITCONF} | grep access_key | awk '{print $2}'`"
  S3_MALWARE_SECRET="`grep -A 4 '^malware:' ${S3MALWAREINITCONF} | grep secret_key | awk '{print $2}'`"
  S3_MALWARE_BUCKET="`grep -A 4 '^malware:' ${S3MALWAREINITCONF} | grep bucket | awk '{print $2}'`"
  S3_MALWARE_HOST="`grep -A 4 '^malware:' ${S3MALWAREINITCONF} | grep endpoint | awk '{print $2}'`"

  # IF S3HOST not found, set default: s3.service
  [ "x$S3HOST" = "x" ] && S3HOST="s3.service"

  VRRPPASS=`< /dev/urandom tr -dc A-Za-z0-9 | head -c8 | sed 's/ //g'`

  # Vault data bag configuration
  HASH_KEY="yourenterprisekey"
  HASH_FUNCTION="SHA256"

  ## Data bags ##
  mkdir -p /var/chef/data/data_bag_encrypted/passwords/
  mkdir -p /var/chef/data/data_bag/passwords/
  mkdir -p /var/chef/data/data_bag/rBglobal/
  mkdir -p /var/chef/data/data_bag/certs/
  mkdir -p /var/chef/data/data_bag/backend/

  ## DB opscode (chef) passwords
  cat > /var/chef/data/data_bag_encrypted/passwords/db_opscode_chef.json <<-_RBEOF_
{
  "id": "db_opscode_chef",
  "username": "opscode_chef",
  "database": "opscode_chef",
  "hostname": "$OPSCODE_DBHOST",
  "port": "$OPSCODE_DBPORT",
  "pass": "$OPSCODE_DBPASS",
  "ocid_pass": "$OPSCODE_OCID_PASS",
  "ocbifrost_pass": "$OPSCODE_OCBIFROST_PASS"
}
_RBEOF_
  # monitors rBglobal
  cat > /var/chef/data/data_bag/rBglobal/monitors.json <<-_RBEOF_
{
  "id": "monitors",
  "description": "available monitors"
}

_RBEOF_

  cat > /var/chef/data/data_bag/rBglobal/splitintrusion.json <<-_RBEOF_
{
  "id": "splitintrusion",
  "logstash": false
}
_RBEOF_

  cat > /var/chef/data/data_bag/rBglobal/malware-bucket.json <<-_RBEOF_
{
  "id": "malware-bucket", 
  "s3_malware_bucket": "$S3_MALWARE_BUCKET",
  "s3_malware_host": "$S3_MALWARE_HOST"
}

_RBEOF_

  # S3 passwords
  cat > /var/chef/data/data_bag/passwords/s3.json <<-_RBEOF_
{
  "id": "s3",
  "s3_access_key_id": "$S3KEY",
  "s3_secret_key_id": "$S3SECRET",
  "s3_host": "$S3HOST",
  "s3_url": "$S3URL",
  "s3_external_url": "$S3EXTERNALURL",
  "s3_bucket": "$S3BUCKET"
}
_RBEOF_

  # on-prem S3 keys are already in OpenBao (cookbook-minio); external S3 keys stay here
  if [ -f /etc/redborder/s3_init_conf.yml ]; then
    sed -i '/"s3_access_key_id"\|"s3_secret_key_id"/d' /var/chef/data/data_bag/passwords/s3.json
  fi

  cat > /var/chef/data/data_bag_encrypted/passwords/vrrp.json <<-_RBEOF_
{
  "id": "vrrp",
  "username": "vrrp",
  "start_id": "$(( ( RANDOM % 191 ) + 10 ))"
}
_RBEOF_
  seed vrrp <<-_RBEOF_
{
  "pass": "$VRRPPASS"
}
_RBEOF_

  # DB druid passwords
  cat > /var/chef/data/data_bag_encrypted/passwords/db_druid.json <<-_RBEOF_
{
  "id": "db_druid",
  "username": "druid",
  "database": "druid",
  "hostname": "$OPSCODE_DBHOST",
  "port": "$OPSCODE_DBPORT"
}
_RBEOF_
  seed db_druid <<-_RBEOF_
{
  "pass": "$DRUIDDBPASS"
}
_RBEOF_

  # DB redborder passwords
  cat > /var/chef/data/data_bag_encrypted/passwords/db_redborder.json <<-_RBEOF_
{
  "id": "db_redborder",
  "username": "redborder",
  "database": "redborder",
  "hostname": "$OPSCODE_DBHOST",
  "port": "$OPSCODE_DBPORT"
}
_RBEOF_
  seed db_redborder <<-_RBEOF_
{
  "pass": "$REDBORDERDBPASS"
}
_RBEOF_

  # DB radius passwords
  cat > /var/chef/data/data_bag_encrypted/passwords/db_radius.json <<-_RBEOF2_
{
  "id": "db_radius",
  "username": "radius",
  "database": "radius",
  "hostname": "$OPSCODE_DBHOST",
  "port": "$OPSCODE_DBPORT"
}
_RBEOF2_
  seed db_radius <<-_RBEOF2_
{
  "pass": "$RADIUSPASS"
}
_RBEOF2_

  # Vault passwords
  # not a secret: HASH_KEY is the same fixed value on every install
  cat > /var/chef/data/data_bag_encrypted/passwords/vault.json <<-_RBEOF_
{
  "id": "vault",
  "hash_key": "$HASH_KEY",
  "hash_function": "$HASH_FUNCTION"
}
_RBEOF_

  # Elasticache configuration
  cat > /var/chef/data/data_bag/rBglobal/elasticache.json <<-_RBEOF_
{
  "id": "elasticache",
  "cfg_address": "$ELASTICACHE_ADDRESS",
  "cfg_port": ${ELASTICACHE_PORT:-11211}
}
_RBEOF_

  # Licenses configuration
  cat > /var/chef/data/data_bag/rBglobal/licenses.json <<-_RBEOF_
{
  "id": "licenses",
  "licenses": {},
  "sensors": {}
}
_RBEOF_

  # External services
  MODE_PG="external"
  MODE_S3="external"
  [ -f /etc/redborder/postgresql_init_conf.yml ] && MODE_PG="onpremise"
  [ -f /etc/redborder/s3_init_conf.yml ] && MODE_S3="onpremise"
  cat > /var/chef/data/data_bag/rBglobal/external_services.json <<-_RBEOF_
{
  "id": "external_services",
  "postgresql": "$MODE_PG",
  "s3": "$MODE_S3"
}
_RBEOF_

  #webui secret token
  WEBISECRET="`< /dev/urandom tr -dc A-Za-z0-9 | head -c128 | sed 's/ //g'`"
  seed webui_secret <<-_RBEOF_
{
  "secret": "$WEBISECRET"
}
_RBEOF_


  #hub tokens: unique per installation. The auth token is shared by the hubs of the
  #cluster and only readable by managers (passwords bag). The registration token is
  #used by satellites to enrol their key, so proxies must be able to read it (rBglobal bag)
  HUB_AUTH_TOKEN="`< /dev/urandom tr -dc A-Za-z0-9 | head -c64 | sed 's/ //g'`"
  cat > /var/chef/data/data_bag_encrypted/passwords/hub.json <<-_RBEOF_
{
  "id": "hub",
  "auth_token": "$HUB_AUTH_TOKEN"
}
_RBEOF_

  HUB_REGISTRATION_TOKEN="`< /dev/urandom tr -dc A-Za-z0-9 | head -c64 | sed 's/ //g'`"
  cat > /var/chef/data/data_bag/rBglobal/hub.json <<-_RBEOF_
{
  "id": "hub",
  "registration_token": "$HUB_REGISTRATION_TOKEN"
}
_RBEOF_

  #drill password token
  DRILL_SECRET="`< /dev/urandom tr -dc A-Za-z0-9 | head -c128 | sed 's/ //g'`"
  # not a secret: it only guards a truststore of public certificates
  cat > /var/chef/data/data_bag_encrypted/passwords/drill.json <<-_RBEOF_
{
  "id": "drill",
  "truststore_password": "$DRILL_SECRET"
}
_RBEOF_

  #airflow password token
  AIRFLOW_USER="airflow"
  AIRFLOW_SECRET="`< /dev/urandom tr -dc A-Za-z0-9 | head -c32 | sed 's/ //g'`"
  cat > /var/chef/data/data_bag_encrypted/passwords/db_airflow.json <<-_RBEOF_
{
  "id": "db_airflow",
  "user": "$AIRFLOW_USER",
  "database": "airflow",
  "hostname": "$OPSCODE_DBHOST",
  "port": "$OPSCODE_DBPORT"
}
_RBEOF_
  seed db_airflow <<-_RBEOF_
{
  "pass": "$AIRFLOW_SECRET"
}
_RBEOF_

  #kafka topics #TODO
  cat > /var/chef/data/data_bag/backend/kafka_topics.json <<-_RBEOF_
{
  "id": "kafka_topics",
  "topics": {
    "rb_flow": {
      "partitions": 1,
      "replication_factor": 1,
      "log_compaction": false
    },
    "rb_event": {
      "partitions": 1,
      "replication_factor": 1,
      "log_compaction": false
    }
  }
}
_RBEOF_

  ## Domain
  cat > /var/chef/data/data_bag/rBglobal/domain.json <<-_RBEOF_
{
  "id": "domain",
  "name": "${cdomain}"
}
_RBEOF_

  ## Public domain
  [ "x$PUBLICCDOMAIN" == "x" ] && PUBLICCDOMAIN="$cdomain"
  cat > /var/chef/data/data_bag/rBglobal/publicdomain.json <<-_RBEOF_
{
  "id": "publicdomain",
  "name": "${PUBLICCDOMAIN}"
}
_RBEOF_

  ## Generating cluster uuid
  mkdir -p /var/chef/data/data_bag/rBglobal
  cat > /var/chef/data/data_bag/rBglobal/cluster.json <<-_RBEOF_
{
  "id": "cluster",
  "uuid": "$(cat /proc/sys/kernel/random/uuid)"
}
_RBEOF_

  ## Generating external virtual ip
  mkdir -p /var/chef/data/data_bag/rBglobal
  cat > /var/chef/data/data_bag/rBglobal/ipvirtual-external-nginx.json <<-_RBEOF_
{
  "id": "ipvirtual-external-nginx"
}
_RBEOF_

  mkdir -p /var/chef/data/data_bag/rBglobal
  cat > /var/chef/data/data_bag/rBglobal/ipvirtual-external-redborder-netflow2kafka.json <<-_RBEOF_
{
  "id": "ipvirtual-external-redborder-netflow2kafka"
}
_RBEOF_

  mkdir -p /var/chef/data/data_bag/rBglobal
  cat > /var/chef/data/data_bag/rBglobal/ipvirtual-external-redborder-sflow2kafka.json <<-_RBEOF_
{
  "id": "ipvirtual-external-redborder-sflow2kafka"
}
_RBEOF_

  mkdir -p /var/chef/data/data_bag/rBglobal
  cat > /var/chef/data/data_bag/rBglobal/ipvirtual-external-kafka.json <<-_RBEOF_
{
  "id": "ipvirtual-external-kafka"
}
_RBEOF_

  mkdir -p /var/chef/data/data_bag/rBglobal
  cat > /var/chef/data/data_bag/rBglobal/ipvirtual-internal-postgresql.json <<-_RBEOF_
{
  "id": "ipvirtual-internal-postgresql"
}
_RBEOF_

  # existing installs have no such item until rb_openbao migrate
  cat > /var/chef/data/data_bag/rBglobal/openbao.json <<-_RBEOF_
{
  "id": "openbao",
  "secrets": true
}
_RBEOF_


LICMODE=$(head -n 1 /etc/licmode 2>/dev/null)
  if [ "x$LICMODE" != "xglobal" -a "x$LICMODE" != "xorganization" ]; then
    LICMODE="global"
    echo -n $LICMODE > /etc/licmode
  fi
  
  mkdir -p /var/chef/data/data_bag_encrypted/rBglobal/
  cat > /var/chef/data/data_bag_encrypted/rBglobal/licmode.json <<- _RBEOF2_
{
  "id": "licmode",
  "mode": "$LICMODE"
}
_RBEOF2_

  ## Initial certificate for certs data bag

  ## Create root pem from the chef server admin.pem
  mkdir -p /var/chef/data/data_bag_encrypted/certs
  cat > /var/chef/data/data_bag_encrypted/certs/root.json <<-_RBEOF_
{
  "id": "root",
  "certname": "root",
  "private_rsa": "`cat /etc/chef/admin.pem | tr '\n' '|' | sed 's/|/\\\\n/g'`"
}
_RBEOF_
}

function create_buckets(){
  echo "create_buckets"
}

function configure_leader(){
  # Check if leader is configuring now
  if [ -f /var/lock/leader-configuring.lock ]; then
    echo "INFO: this manager is being configuring just now!"
    exit 0
  fi
  touch /var/lock/leader-configuring.lock

  # Create specific role for this node
  e_title "Creating custom chef role"
  mv /var/chef/data/role/manager_node.json /var/chef/data/role/$(hostname -s).json
  # Change hostname in new role
  sed -i "s/manager_node/$(hostname -s)/g" /var/chef/data/role/$(hostname -s).json

  # Configure databases
  e_title "Configuring DataBases"
  configure_db

  # Configure Sensors nodes
  e_title "Configuring Sensor nodes"
  configure_sensor_nodes

  # Configure DataBags
  e_title "Configuring Data bags"
  configure_dataBags

  # Upload chef data (ROLES, DATA BAGS, ENVIRONMENTS ...)
  e_title "Uploading chef data (ROLES, DATA BAGS, ENVIRONMENTS ...)"
  $RBBIN/rb_upload_chef_data.sh -y
  printf '{"s3_malware_access_key_id":"%s","s3_malware_secret_key_id":"%s"}' "$S3_MALWARE_KEY" "$S3_MALWARE_SECRET" \
    | $RBBIN/rb_malware_vault.sh create >/dev/null || e_title "WARNING: could not create the malware vault (IPS malware upload)"

  # Delete encrypted data BAGS
  rm -rf /var/chef/data/data_bag_encrypted/*
  # uploaded now: off the disk (shred is best effort on XFS)
  for f in /var/chef/data/data_bag/certs/*.json /var/chef/data/data_bag/passwords/s3.json /var/chef/data/data_bag/rBglobal/malware-bucket.json; do
    [ -f "$f" ] && shred -u "$f"
  done

  # Configure data bags permissions
  $RBBIN/rb_configure_chef_data_bag_acls.sh

  # COOKBOOKS
  # Save into cache directory
  e_title "Uploading cookbooks"
  mkdir -p /var/chef/cache/cookbooks/

  $RBBIN/rb_upload_cookbooks.sh

  e_title "Registering chef-client ..."
  install -d -m 0711 /run/rb-secrets && install -d -m 0750 -g webui /run/rb-secrets/chef-client
  # chef-client refuses to write its key through a symlink (O_NOFOLLOW): use the /run path
  sed -i 's|^client_key .*|client_key       "/run/rb-secrets/chef-client/client.pem"|' /etc/chef/client.rb
  ln -sfn /run/rb-secrets/chef-client/client.pem /etc/chef/client.pem
  chef-client
  # Adding chef role to node
  knife node -c /root/.chef/knife.rb run_list add $CLIENTNAME "role[manager]"
  knife node -c /root/.chef/knife.rb run_list add $CLIENTNAME "role[$CLIENTNAME]"
  # readable for the webui (Chef API)
  chgrp webui /run/rb-secrets/chef-client/client.pem && chmod 0640 /run/rb-secrets/chef-client/client.pem

  # MANAGER MODES
  e_title "Configuring manager mode"
  # Set manager role
  [ "x$MANAGERMODE" == "x" ] && MANAGERMODE="custom"
  $RBBIN/rb_set_mode $MANAGERMODE

  # Update timestamp #??#
  $RBBIN/rb_update_timestamp &>/dev/null

  # Copy web certificates (use only chef-server certificate) #CHECK #??#
  mkdir -p /root/.chef/trusted_certs/
  rsync /var/opt/cinc-project/nginx/ca/*.crt /root/.chef/trusted_certs/
  mkdir -p /home/redborder/.chef/trusted_certs/
  rsync /var/opt/cinc-project/nginx/ca/*.crt /home/redborder/.chef/trusted_certs/
  chown -R redborder:redborder /home/redborder/.chef

  # Clean yum data (to install packages from chef)
  yum clean all

  #Add client to admins group
  knife group add client `hostname -s` admins &>/dev/null

  # Multiple runs of chef-client
  e_title "Configuring Chef-Client. Please wait...  "

  e_title "redborder install run (1/2) $(date)" | tee -a /root/.install-chef-client.log
  chef-client | tee -a /root/.install-chef-client.log

  # logged output: the unseal key stays in /run until 'rb_openbao show-key'
  e_title "Initialising OpenBao"
  /usr/bin/rb_openbao init 2>&1 | tee -a /root/.install-chef-client.log
  if [ ${PIPESTATUS[0]} -ne 0 ]; then
    e_title "ERROR: OpenBao initialisation failed, aborting install (see /root/.install-chef-client.log)"
    exit 1
  fi

  # Replace chef-server SV init scripts by systemd scripts
  cinc_server_ctl graceful-kill &>/dev/null
  if [ "$(ls -A /opt/cinc-project/service)" ]; then
    e_title "Stopping default private-chef-server services"
    cinc_server_ctl stop &>/dev/null
    e_title "Starting systemd chef-server services"
    for i in `ls /opt/cinc-project/service/ | sed 's/opscode-//g'`;do
      systemctl enable opscode-$i &>/dev/null && systemctl start opscode-$i &>/dev/null
      rm -rf /opt/cinc-project/service/$i &>/dev/null
    done
  fi

  e_title "redborder install run (2/2) $(date)" | tee -a /root/.install-chef-client.log
  chef-client | tee -a /root/.install-chef-client.log
}

function set_external_service_names {
  S3_IP=$(serf members -tag s3=ready | awk {'print $2'} |cut -d ":" -f 1 | head -n1)
  grep -q s3.service /etc/hosts
  [ $? -ne 0 -a "x$S3_IP" != "x" ] && echo "$S3_IP  s3.service s3.service.${cdomain}" >> /etc/hosts

  PSQL_IP=$(serf members -tag postgresql=ready | awk {'print $2'} |cut -d ":" -f 1 | head -n1)
  grep -q master.postgresql.service /etc/hosts
  [ $? -ne 0 -a "x$PSQL_IP" != "x" ] && echo "$PSQL_IP  master.postgresql.service" >> /etc/hosts
}

########
# MAIN #
########
start_script=$(date +%s) # Save init time

CHEFUSER="admin" # Chef server admin user
CHEFORG="redborder" # Chef org
CHEFPASS="redborder" # Chef pass

CLIENTNAME=`hostname -s`
IPLEADER=`serf members -status alive -name=$CLIENTNAME -format=json | jq -r .members[].addr | cut -d ":" -f 1`
MANAGERMODE=`serf members -status alive -name=$CLIENTNAME -format=json | jq -r .members[].tags.mode`

# Get cdomain
cdomain=$(head -n 1 /etc/redborder/cdomain | tr '\n' ' ' | awk '{print $1}')

############################################
# CHEF SERVER Installation & Configuration #
############################################

# Add erchef domain /etc/hosts (consul is not ready at this moment)
grep -q erchef.${cdomain} /etc/hosts
[ $? -ne 0 ] && echo "$IPLEADER  erchef.service.${cdomain}" >> /etc/hosts
set_external_service_names

# Chef server Installation
e_title "Installing Cinc-Server from repository"
yum install -y redborder-cinc-server

# Read S3 & Postgresql configuration
rb_init_chef

# secrets only in private-cinc-secrets.json, not in cinc-server.rb or chef-server-running.json
mkdir -p /etc/cinc-project
echo "insecure_addon_compat false" >> /etc/cinc-project/cinc-server.rb

# Set chef-server.rb configuration file (S3)
[ -f /run/redborder/chef-server-s3.rb ] && grep -vE "access_key_id|secret_access_key" /run/redborder/chef-server-s3.rb >> /etc/cinc-project/cinc-server.rb

# Set chef-server.rb configuration file (postgresql) and obtain database credentials
if [ -f /run/redborder/chef-server-postgresql.rb ]; then
  grep -v "db_superuser_password" /run/redborder/chef-server-postgresql.rb >> /etc/cinc-project/cinc-server.rb
  DB_ADMINUSER=$(cat /run/redborder/chef-server-postgresql.rb | grep "db_superuser.]" | awk {'print $3'} | tr -d "\"")
  DB_ADMINPASS=$(cat /run/redborder/chef-server-postgresql.rb | grep "db_superuser_password.]" | awk {'print $3'}| tr -d "\"")
  DB_HOST=$(cat /run/redborder/chef-server-postgresql.rb | grep "vip.]" | awk {'print $3'}| tr -d "\"")
  #rm -f /run/redborder/chef-server-postgresql.rb
else
  DB_ADMINUSER="opscode-pgsql"
  DB_ADMINPASS="" #TODO
  DB_HOST=$IPLEADER
fi

# Set chef-server internal nginx port to 4443
echo "nginx['ssl_port'] = 4443" >> /etc/cinc-project/cinc-server.rb
echo "nginx['non_ssl_port'] = 4480" >> /etc/cinc-project/cinc-server.rb

# Chef server initial configuration
e_title "Configuring Cinc-Server"
# cinc-server-ctl runs its own Chef: no diffs in its log, no backups on disk
for l in 'diff_disabled true' 'file_backup_path "/run/chef-backup"'; do
  grep -qxF "$l" /opt/cinc-project/embedded/cookbooks/solo.rb || echo "$l" >> /opt/cinc-project/embedded/cookbooks/solo.rb
done
# secrets before the first reconfigure, via stdin (its prompt reads the value twice), not argv or env
[ -s /etc/cinc-project/private-cinc-secrets.json ] || install -m 0600 /dev/null /etc/cinc-project/private-cinc-secrets.json
if [ -f /run/redborder/chef-server-postgresql.rb ]; then
  printf '%s\n%s\n' "$DB_ADMINPASS" "$DB_ADMINPASS" | cinc_server_ctl set-db-superuser-password --yes
fi
if [ -f /run/redborder/chef-server-s3.rb ]; then
  for k in access_key_id secret_access_key; do
    v=$(sed -n "s/^bookshelf\['$k'\] = \"\(.*\)\"$/\1/p" /run/redborder/chef-server-s3.rb)
    printf '%s\n%s\n' "$v" "$v" | cinc_server_ctl set-secret bookshelf $k
  done
  unset v
fi
cinc_server_ctl reconfigure | tee -a /root/.install-cinc-server.log
shred -u /run/redborder/chef-server-s3.rb /run/redborder/chef-server-postgresql.rb 2>/dev/null

# TODO: check if this is the way or file acls
[ -f /etc/cinc-project/private-cinc-secrets.json ] && chown cinc. /etc/cinc-project/private-cinc-secrets.json

# TODO: Check why we need to sleep here
echo "Sleeping for 30 seconds"
sleep 30

# Chef user creation
# $ chef-server-ctl user-create USER_NAME FIRST_NAME LAST_NAME EMAIL 'PASSWORD' --filename FILE_NAME
cinc_server_ctl user-create $CHEFUSER $CHEFUSER $CHEFUSER $CHEFUSER@$cdomain \'$CHEFPASS\' --filename /etc/cinc-project/$CHEFUSER.pem
# Chef organization creation
# $ chef-server-ctl org-create short_name 'full_organization_name' --association_user user_name --filename ORGANIZATION-validator.pem
cinc_server_ctl org-create $CHEFORG \'$CHEFORG\' --association_user $CHEFUSER --filename /etc/cinc-project/$CHEFORG-validator.pem

# the next Chef run shreds this copy once OpenBao has it
ruby -rjson -e 'print({ "secrets_json" => File.read(ARGV[0]) }.to_json)' /etc/cinc-project/private-cinc-secrets.json | seed chef_server

# Copy and create certs
[ ! -f /etc/chef/$CHEFUSER.pem ] && cp /etc/cinc-project/$CHEFUSER.pem /etc/chef
[ ! -f /etc/chef/$CHEFORG-validator.pem ] && cp /etc/cinc-project/$CHEFORG-validator.pem /etc/chef/$CHEFORG-validator.pem

# Knife configuration
mkdir -p /root/.chef
[ ! -f /root/.chef/knife.rb ] && cp /etc/chef/knife.rb.default /root/.chef/knife.rb

# Create new client.rb file
[ ! -f /etc/chef/client.rb ] && cp /etc/chef/client.rb.default /etc/chef/client.rb

# Customize client.rb
sed -i "s/\HOSTNAME/$CLIENTNAME/g" /etc/chef/client.rb
# Chef: no diffs in logs, backups only in memory
grep -q '^diff_disabled' /etc/chef/client.rb || echo 'diff_disabled true' >> /etc/chef/client.rb
grep -q '^file_backup_path' /etc/chef/client.rb || echo 'file_backup_path "/run/chef-backup"' >> /etc/chef/client.rb
sed -i "s|^chef_server_url .*|chef_server_url  \"https://erchef.service.$cdomain:4443/organizations/$CHEFORG\"|" /etc/chef/client.rb

# Customize knife.rb
sed -i "s/\HOSTNAME/admin/g" /root/.chef/knife.rb
sed -i "s|^chef_server_url .*|chef_server_url  \"https://erchef.service.$cdomain:4443/organizations/$CHEFORG\"|" /root/.chef/knife.rb
sed -i "s/client\.pem/admin\.pem/g" /root/.chef/knife.rb

# Configure LEADER
configure_leader

#rm -f /etc/cinc-project/cinc-server.rb
rm -f /var/lock/leader-configuring.lock

e_title "Enabling chef-client service"
systemctl enable chef-client
systemctl start chef-client

e_title "Starting default services"
for service in logstash webui rb-workers redborder-netflow2kafka redborder-sflow2kafka redborder-mem2incident; do
  [ "$(systemctl is-enabled $service 2>/dev/null)" = "enabled" ] && systemctl start $service &>/dev/null &
done

# Configure default druid rule (load 1 month, drop forever)
e_title "Configuring default 1 month data retention"
/usr/lib/redborder/bin/rb_druid_rules -t _default -p none -d p1m -i 1

# Copy dhclient hook
cp -f /usr/lib/redborder/lib/dhclient-enter-hooks /etc/dhcp/dhclient-enter-hooks
end_script=$(date +%s) # Save finish scrip time
runtime=$((end_script-start_script)) # Calculate duration of script
runtime_min=$(echo "scale=2; $runtime / 60" | bc -l) # Calculate duration of script in minutes

e_title "Leader Node configured! ($runtime_min minutes)"

date > /etc/redborder/cluster-installed.txt
