#!/bin/bash

# Reserves the current zookeeper myid of this manager in the zookeeper_myids data bag
# (item myid_<id> => {"node": "<node name>"}), so cookbook-zookeeper keeps that id instead of
# computing it from the position of the manager in the list (Redmine #27542).
# Run on upgrade by the redborder-manager rpm on every manager. It can be run again at any time:
# an existing reservation is never overwritten.
#
# The data bag is created on every manager upgrade, so it exists when a 1-node cluster grows
# (new clusters get it from rb_configure_leader.sh). Nothing to reserve without a myid
# (zookeeper not configured yet) or with a standalone zookeeper (a single host keeps id 1 and
# reserves nothing). If myid_<id> already belongs to another
# manager (two managers with the same id, left by the old ids), it is left as it is and
# chef-client gives this manager a free id.

source /etc/profile

KNIFE_CONF="${KNIFE_CONF:-/root/.chef/knife.rb}"
CLIENT_CONF="${CLIENT_CONF:-/etc/chef/client.rb}"
MYID_FILE="${MYID_FILE:-/tmp/zookeeper/myid}"
ZK_LIST="${ZK_LIST:-/etc/zookeeper.list}"
BAG="zookeeper_myids"

# Only installed with redborder-manager, so this is a manager. Without knife.rb it is not
# configured yet (rb_configure_leader.sh / rb_configure_custom.sh): nothing to do.
[ -f "$KNIFE_CONF" ] || exit 0

if ! knife data bag show $BAG -c $KNIFE_CONF &>/dev/null; then
  if knife data bag create $BAG -c $KNIFE_CONF &>/dev/null; then
    echo "$BAG data bag created"
  else
    echo "Error creating the $BAG data bag"
    exit 1
  fi
fi

[ -f "$MYID_FILE" ] || exit 0
[ "$(grep -c . "$ZK_LIST" 2>/dev/null)" -gt 1 ] || exit 0

ID=$(head -n 1 "$MYID_FILE" | tr -dc '0-9')
if [ -z "$ID" ] || [ "$ID" -lt 1 ] || [ "$ID" -gt 253 ]; then
  echo "myid '$(head -n 1 "$MYID_FILE")' is not a zookeeper server id, nothing to reserve"
  exit 0
fi

NODE=$(sed -n "s/^node_name[[:space:]]*[\"']\([^\"']*\)[\"'].*/\1/p" "$CLIENT_CONF" 2>/dev/null | head -n 1)
[ -n "$NODE" ] || NODE=$(hostname -s)

OWNER=$(knife data bag show $BAG myid_$ID -c $KNIFE_CONF -F json 2>/dev/null \
        | sed -n 's/.*"node"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p')
if [ "$OWNER" == "$NODE" ]; then
  echo "$BAG/myid_$ID already reserved for $NODE, nothing to do"
  exit 0
elif [ -n "$OWNER" ]; then
  echo "WARNING: $BAG/myid_$ID is reserved for $OWNER, not for $NODE: chef-client will give $NODE a free id"
  exit 0
fi

TMPDIR=$(mktemp -d)
trap 'rm -rf $TMPDIR' EXIT

cat > $TMPDIR/myid_$ID.json <<_RBEOF_
{
  "id": "myid_$ID",
  "node": "$NODE"
}
_RBEOF_
if knife data bag from file $BAG $TMPDIR/myid_$ID.json -c $KNIFE_CONF; then
  echo "$BAG/myid_$ID reserved for $NODE"
else
  echo "Error reserving $BAG/myid_$ID for $NODE"
  exit 1
fi
