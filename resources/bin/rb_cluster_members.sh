#!/bin/bash

# Members of the cluster (#27592): the cluster_members data bag, one item per manager
#   member_<id> => { member_id, name, ipaddress_sync, joined_at, state: active|retired }
# Each manager creates its own item on its first chef-client run (cookbook rb-manager). The member
# id is stable: zookeeper uses it as server id, and it gives the order of the managers (seaweedfs
# masters, keepalived priorities). A manager that the data bag or a chef search does not return is
# never removed: it is kept from the last known good list of each manager
# (/etc/redborder/cluster_members.json). Removing a manager for good is this script's 'retire'.

source /etc/profile

KNIFE_CONF="/root/.chef/knife.rb"
BAG="cluster_members"

usage() {
  echo "Usage: $(basename $0) list"
  echo "       $(basename $0) retire <manager> [-y]"
  echo
  echo "  list     Members of the cluster and their id"
  echo "  retire   Remove a manager from the cluster for good. Its id is never reused. Do it only"
  echo "           after the manager is switched off or reinstalled: the other managers stop"
  echo "           counting on it in their next chef-client run (zookeeper ensemble, /etc/hosts)."
  exit 1
}

# JSON of every item of the data bag, one per line
items() {
  local ids
  ids=$(knife data bag show $BAG -c $KNIFE_CONF -F json 2>/dev/null | jq -r '.[]' 2>/dev/null)
  if [ $? -ne 0 ] || [ -z "$ids" ]; then
    echo "The $BAG data bag does not exist or is empty: no manager has run chef-client with it yet" >&2
    return 1
  fi
  for id in $ids; do
    knife data bag show $BAG $id -c $KNIFE_CONF -F json 2>/dev/null | jq -c .
  done
}

list() {
  local data
  data=$(items) || exit 1
  printf "%-6s %-30s %-16s %-8s %s\n" "ID" "NAME" "SYNC IP" "STATE" "JOINED"
  echo "$data" | jq -r '[.member_id, .name, .ipaddress_sync, (.state // "active"), (.joined_at // 0 | todate)] | @tsv' \
    | sort -n | while IFS=$'\t' read -r id name ip state joined; do
      printf "%-6s %-30s %-16s %-8s %s\n" "$id" "$name" "$ip" "$state" "$joined"
    done
}

retire() {
  local name=$1 yes=$2 data item
  [ -n "$name" ] || usage
  data=$(items) || exit 1
  item=$(echo "$data" | jq -c --arg n "$name" 'select(.name == $n and (.state // "active") == "active")' | head -n 1)
  if [ -z "$item" ]; then
    echo "$name is not an active member of the cluster"
    exit 1
  fi
  if [ "$name" == "$(hostname -s)" ]; then
    echo "This manager cannot retire itself: run it from another manager"
    exit 1
  fi
  if serf members -status alive -format json 2>/dev/null | jq -e --arg n "$name" '.members[] | select(.name == $n)' &>/dev/null; then
    echo "WARNING: $name is alive in serf. Retire it only after it is switched off or reinstalled."
  fi

  echo "Member $(echo "$item" | jq -r .member_id): $name will be removed from the cluster for good"
  if [ "$yes" != "-y" ]; then
    read -p "Continue? (y/n): " CONFIRM
    [ "$CONFIRM" == "y" ] || { echo "Aborted"; exit 1; }
  fi

  TMPDIR=$(mktemp -d)
  trap 'rm -rf $TMPDIR' EXIT
  echo "$item" | jq --argjson t "$(date +%s)" '.state = "retired" | .retired_at = $t' > $TMPDIR/item.json
  if knife data bag from file $BAG $TMPDIR/item.json -c $KNIFE_CONF &>/dev/null; then
    echo "$name retired. The other managers apply it in their next chef-client run."
    echo "SeaweedFS masters and replication are not changed on their own: if $name was a master, see"
    echo "seaweedfs/topology in the node of the other S3 managers."
  else
    echo "Error retiring $name"
    exit 1
  fi
}

case "$1" in
  list) list ;;
  retire) retire "$2" "$3" ;;
  *) usage ;;
esac
