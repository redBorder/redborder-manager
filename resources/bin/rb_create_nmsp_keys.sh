#!/bin/bash

JSON="/var/chef/data/data_bag/passwords/nmspd-key-hashes.json"
# The keystore has the private key: it goes to the encrypted item passwords/nmspd-keystore,
# that only managers can read, and not to the rbnmsp cookbook, that every node can download
KEYSTORE_JSON="/var/chef/data/data_bag_encrypted/passwords/nmspd-keystore.json"

source /etc/profile
source $RBLIB/rb_manager_functions.sh

FORCE=0
UPLOAD=0
ASK=1
CUSTOM_MAC=""
STORE_KEYSTORE=""

while getopts "fum:s:" name
do
  case $name in
    f) FORCE=1; ASK=0;;
    u) UPLOAD=1; ASK=0;;
    m) CUSTOM_MAC="$OPTARG";;
    s) STORE_KEYSTORE="$OPTARG";;
  esac
done

# Uploads a keystore to the encrypted item passwords/nmspd-keystore
# (rb_upload_chef_data.sh deletes the json once it is uploaded)
function store_keystore() {
  local keystore="$1"
  [ -s "$keystore" ] || return 1
  mkdir -p "$(dirname $KEYSTORE_JSON)"
  (umask 077; printf '{"id": "nmspd-keystore", "aes_keystore": "%s"}\n' "$(base64 -w0 "$keystore")" > "$KEYSTORE_JSON")
  /usr/lib/redborder/bin/rb_upload_chef_data.sh -y -f "$KEYSTORE_JSON"
  local ret=$?
  rm -f "$KEYSTORE_JSON"
  return $ret
}

# -s <keystore>: only upload a keystore that already exists (clusters that had it in the cookbook)
if [ -n "$STORE_KEYSTORE" ]; then
  store_keystore "$STORE_KEYSTORE"
  exit $?
fi

if [ $FORCE -eq 0 -a $UPLOAD -eq 1 ]; then
  OVR="n"
else
  OVR="y"
fi

# If Keys was configured, we ask if it can be overwrite
if [ $FORCE -eq 0 -a $ASK -eq 1 -a -f /var/chef/data/data_bag/passwords/nmspd-key-hashes.json ]; then
  echo -n "The manager has a RSA key configured. Would you like to overwrite it? (y/N) "
  read OVR
fi

# Force overwrite NMSP keys
if [ "x$OVR" == "xy" -o "x$OVR" == "xY" ]; then
  if [ -n "$CUSTOM_MAC" ]; then
    NMSPMAC="$CUSTOM_MAC"
  else
    DEFAULT_IFACE=$(ip route show default 2>/dev/null | awk '/default/ {print $5; exit}')
    if [ -n "$DEFAULT_IFACE" ] && [ -f "/sys/class/net/$DEFAULT_IFACE/address" ]; then
      NMSPMAC=$(cat "/sys/class/net/$DEFAULT_IFACE/address")
    else
      NMSPMAC=$(ip a | grep link/ether | head -n 1 | awk '{print $2}')
    fi
  fi
  if [ "x$NMSPMAC" == "x" ]; then
      NMSPMAC="$(< /dev/urandom tr -dc a-f0-9 | head -c2 | sed 's/ //g'):$(< /dev/urandom tr -dc a-f0-9 | head -c2 | sed 's/ //g'):$(< /dev/urandom tr -dc a-f0-9 | head -c2 | sed 's/ //g'):$(< /dev/urandom tr -dc a-f0-9 | head -c2 | sed 's/ //g'):$(< /dev/urandom tr -dc a-f0-9 | head -c2 | sed 's/ //g'):$(< /dev/urandom tr -dc a-f0-9 | head -c2 | sed 's/ //g'):"
  fi
  rm -f /var/chef/data/data_bag/passwords/nmspd-key-hashes.json
  # The keys are made in a private temporary directory, only the keystore is kept
  KEYS_DIR=$(mktemp -d)
  trap 'rm -rf "$KEYS_DIR"' EXIT

  RB_BIN=""
  if [ -x /usr/bin/rb-nmsp ]; then
    RB_BIN="/usr/bin/rb-nmsp"
  elif command -v rb-nmsp &>/dev/null; then
    RB_BIN="$(command -v rb-nmsp)"
  fi

  if [ -n "$RB_BIN" ]; then
    "$RB_BIN" config-gen "$KEYS_DIR/" /var/chef/data/data_bag/passwords/ "$NMSPMAC"
    if [ $? -eq 0 ]; then
        UPLOAD=1
    fi
  elif [ -f /usr/lib/redborder-nmsp/rb-nmsp.jar ]; then
    java -cp /usr/lib/redborder-nmsp/deps/*:/usr/lib/redborder-nmsp/rb-nmsp.jar net.redborder.nmsp.NmspConsumer config-gen "$KEYS_DIR/" /var/chef/data/data_bag/passwords/ "$NMSPMAC"
    if [ $? -eq 0 ]; then
        UPLOAD=1
    fi
  fi
fi

if [ $UPLOAD -eq 1 -a -f /var/chef/data/data_bag/passwords/nmspd-key-hashes.json ]; then
  rvm gemset use default
  # The keystore first: the hashes item is what tells chef that the keys exist
  if [ -n "$KEYS_DIR" ] && ! store_keystore "$KEYS_DIR/aes.keystore"; then
    echo "ERROR: the keystore could not be uploaded to the data bag passwords/nmspd-keystore"
    exit 1
  fi
  /usr/lib/redborder/bin/rb_upload_chef_data.sh -y -f /var/chef/data/data_bag/passwords/nmspd-key-hashes.json
fi

if [ -f /var/chef/data/data_bag/passwords/nmspd-key-hashes.json ]; then
  MAC=$(grep -o '"macAddress": *"[^"]*"' /var/chef/data/data_bag/passwords/nmspd-key-hashes.json | cut -d'"' -f4)
  SHA2=$(grep -o '"sha2KeyHashHex": *"[^"]*"' /var/chef/data/data_bag/passwords/nmspd-key-hashes.json | cut -d'"' -f4)
  SHA1=$(grep -o '"keyHashHex": *"[^"]*"' /var/chef/data/data_bag/passwords/nmspd-key-hashes.json | cut -d'"' -f4)

  echo ""
  echo "=========================================================================="
  echo "                     NMSP Authorization Details                           "
  echo "=========================================================================="
  echo "MAC Address:     $MAC"
  echo "SHA-256 Hash:    $SHA2"
  echo "SHA-1 Hash:      $SHA1"
  echo ""
  echo "Command to run on Cisco WLC CLI:"
  echo "  config auth-list add sha256-fingerprint $MAC $SHA2"
  echo "=========================================================================="
  echo ""
fi
