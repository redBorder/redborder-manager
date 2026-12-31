#!/bin/bash

# Creates the SNMP credentials (rBglobal/snmp) on clusters installed before they
# were generated per installation. The item is not encrypted because proxies and
# cloud sensors do not have the data bag secret.
# It is only created (POST), so an existing item is never overwritten, even if
# several managers run this at the same time.

source /etc/profile

KNIFE_CONF="/root/.chef/knife.rb"

function random_secret(){
  < /dev/urandom tr -dc A-Za-z0-9 | head -c32
}

if knife data bag show rBglobal snmp -c $KNIFE_CONF &>/dev/null; then
  echo "rBglobal/snmp data bag item already exists, nothing to do"
  exit 0
fi

TMPDIR=$(mktemp -d)
trap 'rm -rf $TMPDIR' EXIT
chmod 0700 $TMPDIR

cat > $TMPDIR/snmp.json <<_RBEOF_
{
  "id": "snmp",
  "username": "rb_snmp",
  "auth_password": "$(random_secret)",
  "priv_password": "$(random_secret)",
  "internal_password": "$(random_secret)",
  "community": "$(random_secret)"
}
_RBEOF_

if knife raw -m POST -i $TMPDIR/snmp.json /data/rBglobal -c $KNIFE_CONF &>/dev/null; then
  echo "rBglobal/snmp data bag item created"
elif knife data bag show rBglobal snmp -c $KNIFE_CONF &>/dev/null; then
  echo "rBglobal/snmp data bag item created by another manager"
else
  echo "Error creating rBglobal/snmp data bag item"
  exit 1
fi
