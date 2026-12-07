#!/bin/bash

# Creates the hub tokens on clusters installed before they were generated per
# installation:
#   - OpenBao secret/hub: auth_token (seeded into /run/rb_openbao/seed/hub.json)
#   - rBglobal/hub: registration_token, readable by proxies to enrol satellites
# Each item is created only if it is missing; existing items are never overwritten.

source /etc/profile

KNIFE_CONF="/root/.chef/knife.rb"
SECRET_FILE="/etc/chef/encrypted_data_bag_secret"
SEED_DIR="/run/rb_openbao/seed"

TMPDIR=$(mktemp -d)
trap 'rm -rf $TMPDIR' EXIT
chmod 0700 $TMPDIR

RET=0

# hub auth_token: seed into OpenBao (if already migrated or rendered, leave it alone;
# if passwords/hub still exists pre-migration, migration will import it)
if [ -s /run/rb-secrets/redborder-hub/hub.json ] || \
   knife data bag show rBglobal openbao -c $KNIFE_CONF &>/dev/null || \
   knife data bag show passwords hub -c $KNIFE_CONF --secret-file $SECRET_FILE &>/dev/null; then
  echo "hub auth_token already exists, nothing to do"
elif [ ! -s "$SEED_DIR/hub.json" ]; then
  HUB_AUTH_TOKEN="`< /dev/urandom tr -dc A-Za-z0-9 | head -c64 | sed 's/ //g'`"
  if ( umask 077; mkdir -p "$SEED_DIR" && cat > "$SEED_DIR/hub.json" <<_RBEOF_
{
  "auth_token": "$HUB_AUTH_TOKEN"
}
_RBEOF_
  ); then
    echo "hub auth_token seeded for OpenBao"
  else
    echo "Error seeding hub auth_token for OpenBao"
    RET=1
  fi
fi

# rBglobal/hub (plain)
if knife data bag show rBglobal hub -c $KNIFE_CONF &>/dev/null; then
  echo "rBglobal/hub data bag item already exists, nothing to do"
else
  HUB_REGISTRATION_TOKEN="`< /dev/urandom tr -dc A-Za-z0-9 | head -c64 | sed 's/ //g'`"
  cat > $TMPDIR/rbglobal_hub.json <<_RBEOF_
{
  "id": "hub",
  "registration_token": "$HUB_REGISTRATION_TOKEN"
}
_RBEOF_
  if knife data bag from file rBglobal $TMPDIR/rbglobal_hub.json -c $KNIFE_CONF; then
    echo "rBglobal/hub data bag item created"
  else
    echo "Error creating rBglobal/hub data bag item"
    RET=1
  fi
fi

exit $RET
