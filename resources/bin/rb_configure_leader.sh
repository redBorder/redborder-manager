#!/bin/bash
# redborder LEADER node initialization
# This node is the first of the cluster. It install and configure chef-server

source /etc/profile
source $RBLIB/rb_manager_functions.sh
source $RBETC/rb_init_conf.conf

# cinc-server-ctl runs on the ruby embedded in cinc-server (3.1). It must not
# see the gems of the rvm ruby loaded by /etc/profile (ruby-3.4.11): their
# native extensions are not compatible with it ("incompatible library version")
function cinc_server_ctl() {
  env -u GEM_HOME -u GEM_PATH -u GEM_ROOT -u RUBYOPT -u RUBYLIB -u BUNDLE_GEMFILE /usr/bin/cinc-server-ctl "$@"
}

# Waits until erchef answers "pong" in /_status: erchef and its upstreams (postgresql, bifrost and
# opensearch) are up. After cinc-server-ctl reconfigure opensearch is the last one, and user-create
# and org-create fail until it is (a fixed sleep 30 was used before: enough most of the times)
function wait_for_erchef() {
  local attempt
  for attempt in $(seq 1 60); do
    # jq -en with input: jq 1.6 -e exits 0 with no input at all (erchef not answering yet)
    curl -sk --max-time 5 https://localhost:4443/_status | jq -en 'input | .status == "pong"' &>/dev/null && return 0
    sleep 5
  done
  return 1
}

# Prints whether a chef user or org is in the chef server: exists, missing or unknown
# (chef_object_state <user|org> <name>). cinc-server-ctl exits with 100 both when the object is not
# found and when erchef does not answer: only "could not be found" in its output means missing
function chef_object_state() {
  local out
  out=$(cinc_server_ctl $1-show $2 2>&1) && { echo exists; return; }
  echo "$out" | grep -q "could not be found" && echo missing || echo unknown
}

# Runs a cinc-server-ctl command that creates a user or an organization and its key file, until
# the file is there (create_with_retries <file> <user|org> <name> <cinc-server-ctl arguments...>).
# Under load the command can create the object and fail before writing the key: every attempt
# after that would get a 409 (already exists), so before a new attempt the object is deleted
# when it is there without its key. Only an object created by this run: one that was already in
# the chef server (an installed leader run again, or a new leader on an external postgresql that
# has the cluster) is in use, and org-delete removes every node, client, role and data bag
function create_with_retries() {
  local file=$1 kind=$2 name=$3 attempt state
  shift 3
  # Before the first attempt: is the object already in the chef server?
  for attempt in 1 2 3 4 5; do
    state=$(chef_object_state $kind $name)
    [ "$state" != "unknown" ] && break
    error_title "WARNING: cannot check if the $kind $name is in the chef server (attempt $attempt/5)"
    [ $attempt -lt 5 ] && sleep 10 && wait_for_erchef
  done
  case $state in
    exists)
      [ -s "$file" ] && return 0
      error_title "ERROR the $kind $name is already in the chef server and its key is not in $file: not creating or deleting it"
      return 1
      ;;
    unknown)
      error_title "ERROR cannot check if the $kind $name is in the chef server: not creating it"
      return 1
      ;;
  esac
  # missing: this run creates it
  for attempt in 1 2 3 4 5; do
    cinc_server_ctl "$@"
    [ -s "$file" ] && return 0
    error_title "WARNING: cinc-server-ctl $1 failed (attempt $attempt/5)"
    [ $attempt -lt 5 ] || break
    sleep 10
    wait_for_erchef
    # Second guard: never in an installed leader
    if [ -f /etc/redborder/cluster-installed.txt ]; then
      error_title "ERROR the $kind $name has no key file in an installed leader: not deleting it"
      return 1
    fi
    # Only when it is surely there (not when erchef does not answer)
    if [ "$(chef_object_state $kind $name)" == "exists" ]; then
      echo "INFO: the $kind $name was created by this run without its key, deleting it before the next attempt"
      cinc_server_ctl $kind-delete $name -y
    fi
  done
  return 1
}

function configure_db(){
  # Configuring database passwords
  [ "x$REDBORDERDBPASS" == "x" ] && REDBORDERDBPASS="`< /dev/urandom tr -dc A-Za-z0-9 | head -c128 | sed 's/ //g'`"
  [ "x$DRUIDDBPASS" == "x" ] && DRUIDDBPASS="`< /dev/urandom tr -dc A-Za-z0-9 | head -c128 | sed 's/ //g'`"
  [ "x$RADIUSPASS" == "x" ] && RADIUSPASS="`< /dev/urandom tr -dc A-Za-z0-9 | head -c128 | sed 's/ //g'`"
  [ "x$MONITORSPASS" == "x" ] && MONITORSPASS="`< /dev/urandom tr -dc A-Za-z0-9 | head -c128 | sed 's/ //g'`"
  [ "x$AIRFLOWPASS" == "x" ] && AIRFLOWPASS="`< /dev/urandom tr -dc A-Za-z0-9 | head -c128 | sed 's/ //g'`"

  # Druid DATABASE
  env PGPASSWORD=$DB_ADMINPASS psql -U $DB_ADMINUSER -h $DB_HOST -c "CREATE USER druid WITH PASSWORD '$DRUIDDBPASS';"
  env PGPASSWORD=$DB_ADMINPASS psql -U $DB_ADMINUSER -h $DB_HOST -c "DROP DATABASE IF EXISTS druid;"
  env PGPASSWORD=$DB_ADMINPASS psql -U $DB_ADMINUSER -h $DB_HOST -c "GRANT druid TO $DB_ADMINUSER;"
  env PGPASSWORD=$DB_ADMINPASS psql -U $DB_ADMINUSER -h $DB_HOST -c "CREATE DATABASE druid OWNER druid;"

  # redborder DATABASE
  env PGPASSWORD=$DB_ADMINPASS psql -U $DB_ADMINUSER -h $DB_HOST -c "CREATE USER redborder WITH PASSWORD '$REDBORDERDBPASS';"
  env PGPASSWORD=$DB_ADMINPASS psql -U $DB_ADMINUSER -h $DB_HOST -c "DROP DATABASE IF EXISTS redborder;"
  env PGPASSWORD=$DB_ADMINPASS psql -U $DB_ADMINUSER -h $DB_HOST -c "GRANT redborder TO $DB_ADMINUSER;"
  env PGPASSWORD=$DB_ADMINPASS psql -U $DB_ADMINUSER -h $DB_HOST -c "CREATE DATABASE redborder OWNER redborder;"

  # radius DATABASE
  env PGPASSWORD=$DB_ADMINPASS psql -U $DB_ADMINUSER -h $DB_HOST -c "CREATE USER radius WITH PASSWORD '$RADIUSPASS';"
  env PGPASSWORD=$DB_ADMINPASS psql -U $DB_ADMINUSER -h $DB_HOST -c "DROP DATABASE IF EXISTS radius;"
  env PGPASSWORD=$DB_ADMINPASS psql -U $DB_ADMINUSER -h $DB_HOST -c "GRANT radius TO $DB_ADMINUSER;"
  env PGPASSWORD=$DB_ADMINPASS psql -U $DB_ADMINUSER -h $DB_HOST -c "CREATE DATABASE radius OWNER radius;"

  # monitors DATABASE
  env PGPASSWORD=$DB_ADMINPASS psql -U $DB_ADMINUSER -h $DB_HOST -c "CREATE USER monitors WITH PASSWORD '$MONITORSPASS';"
  env PGPASSWORD=$DB_ADMINPASS psql -U $DB_ADMINUSER -h $DB_HOST -c "DROP DATABASE IF EXISTS monitors;"
  env PGPASSWORD=$DB_ADMINPASS psql -U $DB_ADMINUSER -h $DB_HOST -c "GRANT monitors TO $DB_ADMINUSER;"
  env PGPASSWORD=$DB_ADMINPASS psql -U $DB_ADMINUSER -h $DB_HOST -c "CREATE DATABASE monitors OWNER monitors;"

  # Replication User
  env PGPASSWORD=$DB_ADMINPASS psql -U $DB_ADMINUSER -h $DB_HOST -c "CREATE USER rep REPLICATION LOGIN CONNECTION LIMIT 100;"

  # airflow DATABASE
  env PGPASSWORD=$DB_ADMINPASS psql -U $DB_ADMINUSER -h $DB_HOST -c "CREATE USER airflow WITH PASSWORD '$AIRFLOWPASS';"
  env PGPASSWORD=$DB_ADMINPASS psql -U $DB_ADMINUSER -h $DB_HOST -c "DROP DATABASE IF EXISTS airflow;"
  env PGPASSWORD=$DB_ADMINPASS psql -U $DB_ADMINUSER -h $DB_HOST -c "GRANT airflow TO $DB_ADMINUSER;"
  env PGPASSWORD=$DB_ADMINPASS psql -U $DB_ADMINUSER -h $DB_HOST -c "CREATE DATABASE airflow OWNER airflow;"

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

function configure_dataBags(){

  # Chef server configuration file
  ERCHEFCFG="/opt/cinc-project/embedded/service/opscode-erchef/sys.config"
  #S3INITCONF="${RBETC}/s3_init_conf.yml"
  S3INITCONF=$(if [ -f "${RBETC}/s3_init_conf.yml" ]; then echo "${RBETC}/s3_init_conf.yml"; else echo "${RBETC}/rb_init_conf.yml"; fi)
  S3MALWAREINITCONF=$(if [ -f "${RBETC}/s3_malware_init_conf.yml" ]; then echo "${RBETC}/s3_malware_init_conf.yml"; else echo "${RBETC}/rb_malware_init_conf.yml"; fi)

  # Data bag encrypted key
  [ "x$DATABAGKEY" == "x" ] && DATABAGKEY="`< /dev/urandom tr -dc A-Za-z0-9 | head -c128 | sed 's/ //g'`"
  # Only root can read it until the chef-client run (cookbook rb-manager) gives it to the group webui
  (umask 077; echo $DATABAGKEY > /etc/chef/encrypted_data_bag_secret)
  chmod 0600 /etc/chef/encrypted_data_bag_secret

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
  "s3_malware_access_key_id": "$S3_MALWARE_KEY",
  "s3_malware_secret_key_id": "$S3_MALWARE_SECRET",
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

  cat > /var/chef/data/data_bag_encrypted/passwords/vrrp.json <<-_RBEOF_
{
  "id": "vrrp",
  "username": "vrrp",
  "start_id": "$(( ( RANDOM % 191 ) + 10 ))",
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
  "port": "$OPSCODE_DBPORT",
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
  "port": "$OPSCODE_DBPORT",
  "pass": "$REDBORDERDBPASS"
}
_RBEOF_

  # DB radius passwords
  cat > /var/chef/data/data_bag_encrypted/passwords/db_radius.json <<- _RBEOF2_
{
  "id": "db_radius",
  "username": "radius",
  "database": "radius",
  "hostname": "$OPSCODE_DBHOST",
  "port": "$OPSCODE_DBPORT",
  "pass": "$RADIUSPASS"
}
_RBEOF2_

  # Vault passwords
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
  cat > /var/chef/data/data_bag_encrypted/passwords/webui_secret.json <<-_RBEOF_
{
  "id": "webui_secret",
  "secret": "$WEBISECRET"
}
_RBEOF_

  #redis password token
  REDIS_SECRET="`< /dev/urandom tr -dc A-Za-z0-9 | head -c128 | sed 's/ //g'`"
  cat > /var/chef/data/data_bag_encrypted/passwords/redis.json <<-_RBEOF_
{
  "id": "redis",
  "pass": "$REDIS_SECRET"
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

  # SNMP credentials of this installation. Not encrypted: proxies and cloud sensors
  # do not have the data bag secret
  SNMP_AUTH_PASS="`< /dev/urandom tr -dc A-Za-z0-9 | head -c32 | sed 's/ //g'`"
  SNMP_PRIV_PASS="`< /dev/urandom tr -dc A-Za-z0-9 | head -c32 | sed 's/ //g'`"
  SNMP_INTERNAL_PASS="`< /dev/urandom tr -dc A-Za-z0-9 | head -c32 | sed 's/ //g'`"
  SNMP_COMMUNITY="`< /dev/urandom tr -dc A-Za-z0-9 | head -c32 | sed 's/ //g'`"
  cat > /var/chef/data/data_bag/rBglobal/snmp.json <<-_RBEOF_
{
  "id": "snmp",
  "username": "rb_snmp",
  "auth_password": "$SNMP_AUTH_PASS",
  "priv_password": "$SNMP_PRIV_PASS",
  "internal_password": "$SNMP_INTERNAL_PASS",
  "community": "$SNMP_COMMUNITY"
}
_RBEOF_
  chmod 0600 /var/chef/data/data_bag/rBglobal/snmp.json

  #drill password token
  DRILL_SECRET="`< /dev/urandom tr -dc A-Za-z0-9 | head -c128 | sed 's/ //g'`"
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
  "port": "$OPSCODE_DBPORT",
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
  cat > /var/chef/data/data_bag/rBglobal/ipvirtual-external-redborder-syslog2kafka.json <<-_RBEOF_
{
  "id": "ipvirtual-external-redborder-syslog2kafka"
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
  env CDOMAIN=$cdomain rb_create_nginx_certs > /var/chef/data/data_bag/certs/nginx.json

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
  # With an error: rb_bootstrap_leader.rb sets leader=ready when this script ends without one, and
  # a lock left by a run that failed would announce a leader that is not configured
  if [ -f /var/lock/leader-configuring.lock ]; then
    error_title "ERROR this manager is being configured by another run (/var/lock/leader-configuring.lock). If no other run is going on, remove the lock and run rb_configure_leader.sh again"
    exit 1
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

  # Delete encrypted data BAGS
  rm -rf /var/chef/data/data_bag_encrypted/*

  # Configure data bags permissions
  $RBBIN/rb_configure_chef_data_bag_acls.sh

  # COOKBOOKS
  # Save into cache directory
  e_title "Uploading cookbooks"
  mkdir -p /var/chef/cache/cookbooks/

  $RBBIN/rb_upload_cookbooks.sh

  e_title "Registering chef-client ..."
  chef-client
  # Adding chef role to node
  knife node -c /root/.chef/knife.rb run_list add $CLIENTNAME "role[manager]"
  knife node -c /root/.chef/knife.rb run_list add $CLIENTNAME "role[$CLIENTNAME]"
  # The permissions of client.pem (and of the other chef keys) are set by the chef-client run
  # (cookbook rb-manager): only root and the group webui can read it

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

  # Replace chef-server SV init scripts by systemd scripts
  cinc_server_ctl graceful-kill &>/dev/null
  if [ "$(ls -A /opt/cinc-project/service)" ]; then
    e_title "Stopping default private-chef-server services"
    cinc_server_ctl stop &>/dev/null
    e_title "Starting systemd chef-server services"
    for svc in `ls /opt/cinc-project/service/`;do
      i=${svc#opscode-}
      systemctl enable opscode-$i &>/dev/null && systemctl start opscode-$i &>/dev/null
      # The link keeps its own name (opscode-erchef), not the one of the systemd unit
      rm -f /opt/cinc-project/service/$svc &>/dev/null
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

# Add erchef domain /etc/hosts (chef-client manages these names later, see rb_update_hosts.sh)
grep -q erchef.${cdomain} /etc/hosts
[ $? -ne 0 ] && echo "$IPLEADER  erchef.service.${cdomain}" >> /etc/hosts
set_external_service_names

# Chef server Installation
e_title "Installing Cinc-Server from repository"
yum install -y redborder-cinc-server

# Read S3 & Postgresql configuration
rb_init_chef

# Set cinc-server.rb configuration file (S3)
mkdir -p /etc/cinc-project
[ -f /etc/redborder/chef-server-s3.rb ] && cat /etc/redborder/chef-server-s3.rb >> /etc/cinc-project/cinc-server.rb #&& rm -f /etc/redborder/chef-server-s3.rb

# Set chef-server.rb configuration file (postgresql) and obtain database credentials
if [ -f /etc/redborder/chef-server-postgresql.rb ]; then
  cat /etc/redborder/chef-server-postgresql.rb >> /etc/cinc-project/cinc-server.rb
  DB_ADMINUSER=$(cat /etc/redborder/chef-server-postgresql.rb | grep "db_superuser.]" | awk {'print $3'} | tr -d "\"")
  DB_ADMINPASS=$(cat /etc/redborder/chef-server-postgresql.rb | grep "db_superuser_password.]" | awk {'print $3'}| tr -d "\"")
  DB_HOST=$(cat /etc/redborder/chef-server-postgresql.rb | grep "vip.]" | awk {'print $3'}| tr -d "\"")
  #rm -f /etc/redborder/chef-server-postgresql.rb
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
cinc_server_ctl reconfigure | tee -a /root/.install-cinc-server.log

# TODO: check if this is the way or file acls
[ -f /etc/cinc-project/private-cinc-secrets.json ] && chown cinc. /etc/cinc-project/private-cinc-secrets.json

e_title "Waiting for erchef"
if ! wait_for_erchef; then
  error_title "ERROR erchef is not ready after 5 minutes, leader node NOT configured"
  exit 1
fi

# Chef user creation
# $ chef-server-ctl user-create USER_NAME FIRST_NAME LAST_NAME EMAIL 'PASSWORD' --filename FILE_NAME
if ! create_with_retries /etc/cinc-project/$CHEFUSER.pem user $CHEFUSER user-create $CHEFUSER $CHEFUSER $CHEFUSER $CHEFUSER@$cdomain \'$CHEFPASS\' --filename /etc/cinc-project/$CHEFUSER.pem; then
  error_title "ERROR creating the chef user $CHEFUSER, leader node NOT configured"
  exit 1
fi
# Chef organization creation
# $ chef-server-ctl org-create short_name 'full_organization_name' --association_user user_name --filename ORGANIZATION-validator.pem
if ! create_with_retries /etc/cinc-project/$CHEFORG-validator.pem org $CHEFORG org-create $CHEFORG \'$CHEFORG\' --association_user $CHEFUSER --filename /etc/cinc-project/$CHEFORG-validator.pem; then
  error_title "ERROR creating the chef organization $CHEFORG, leader node NOT configured"
  exit 1
fi

# This node is the chef-server primary: the only one that runs erchef (cookbook cinc-server)
echo "$CLIENTNAME" > /etc/redborder/chef-server-primary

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
for service in redborder-vortex webui rb-workers redborder-netflow2kafka redborder-sflow2kafka redborder-mem2incident; do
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
