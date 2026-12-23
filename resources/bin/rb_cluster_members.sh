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
BACKUP_BASE="/var/lib/redborder/retired_managers"

usage() {
  echo "Usage: $(basename $0) list"
  echo "       $(basename $0) retire <manager> [-y]"
  echo
  echo "  list     Members of the cluster and their id"
  echo "  retire   Remove a manager from the cluster for good. Its id is never reused. Do it only"
  echo "           after the manager is switched off or reinstalled: the other managers stop"
  echo "           counting on it in their next chef-client run (zookeeper ensemble, /etc/hosts)."
  echo "           Its chef node, client and role are saved in $BACKUP_BASE/<manager>_<date>"
  echo "           and then deleted from the chef server."
  echo "           -y skips the confirmation, except for a manager alive in serf: then its name"
  echo "           has to be typed."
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
  local name=$1 yes=$2 data item alive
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
  alive=0
  if serf members -status alive -format json 2>/dev/null | jq -e --arg n "$name" '.members[] | select(.name == $n)' &>/dev/null; then
    alive=1
    echo "WARNING: $name is alive in serf. Retire it only after it is switched off or reinstalled."
  fi

  echo "Member $(echo "$item" | jq -r .member_id) ($name, $(echo "$item" | jq -r .ipaddress_sync)) will be removed from the cluster for good:"
  echo "  - the other managers stop counting on it in their next chef-client run (zookeeper, /etc/hosts...)"
  echo "  - its member id is never used again: if it is installed again, it joins as a new member"
  if [ $alive -eq 1 ]; then
    echo "  - its chef node, client and role are kept (it is alive in serf)"
  else
    echo "  - its chef node, client and role are saved in $BACKUP_BASE and deleted from the chef server"
  fi
  if [ $alive -eq 1 ]; then
    # Retiring a running manager breaks the cluster (zookeeper ensemble without it while it runs):
    # -y does not skip this confirmation
    [ "$yes" == "-y" ] && echo "$name is alive in serf: -y is not enough, confirm it by hand"
    read -p "Type the name of the manager ($name) to retire it anyway: " CONFIRM
    [ "$CONFIRM" == "$name" ] || { echo "Aborted"; exit 1; }
  elif [ "$yes" != "-y" ]; then
    read -p "Continue? (y/n): " CONFIRM
    [ "$CONFIRM" == "y" ] || { echo "Aborted"; exit 1; }
  fi

  TMPDIR=$(mktemp -d)
  trap 'rm -rf $TMPDIR' EXIT
  echo "$item" | jq --argjson t "$(date +%s)" '.state = "retired" | .retired_at = $t' > $TMPDIR/item.json
  if knife data bag from file $BAG $TMPDIR/item.json -c $KNIFE_CONF &>/dev/null; then
    echo "$name retired. The other managers apply it in their next chef-client run."
    echo "SeaweedFS: if it was the only master, the master moves to the S3 managers left, and if only one"
    echo "S3 manager is left, replication goes to 000. With 3 masters, if it was one of them, remove it"
    echo "by hand from the raft peers (cluster.raft.remove in weed shell)."
  else
    echo "Error retiring $name"
    exit 1
  fi

  # A manager alive with that name (reinstalled with the same name and already running): its chef
  # objects are the ones of the new installation
  if [ $alive -eq 1 ]; then
    echo "$name is alive in serf: its chef node, client and role are kept"
    return
  fi
  delete_chef_objects "$name" "$item"
}

# Saves the chef node, client and role of a retired manager in $BACKUP_BASE/<name>_<date> and
# deletes them from the chef server: searches (role:manager...) would still return it. An object
# whose backup fails is not deleted. The node can be restored with
# 'knife node from file <dir>/node.json' (and the role with 'knife role from file'); the client is
# created again when the manager is installed
delete_chef_objects() {
  local name=$1 item=$2 dir kind out rc
  dir="$BACKUP_BASE/${name}_$(date +%Y%m%d%H%M%S)"
  mkdir -p "$dir" && chmod 700 "$BACKUP_BASE" "$dir" || { echo "WARNING: cannot create $dir: chef objects of $name kept"; return; }
  echo "$item" > "$dir/member.json" && chmod 600 "$dir/member.json"

  for kind in node client role; do
    if [ "$kind" == "node" ]; then
      out=$(knife node show "$name" -l -F json -c $KNIFE_CONF 2>&1)
    else
      out=$(knife $kind show "$name" -F json -c $KNIFE_CONF 2>&1)
    fi
    rc=$?
    if [ $rc -ne 0 ]; then
      if echo "$out" | grep -q "could not be found"; then
        echo "  chef $kind $name: not found"
      else
        echo "  WARNING: chef $kind $name could not be saved, it is kept: $(echo "$out" | grep -v '^INFO' | head -n 1)"
      fi
      continue
    fi
    echo "$out" | grep -v '^INFO: Using configuration' > "$dir/$kind.json"
    chmod 600 "$dir/$kind.json"
    if knife $kind delete "$name" -y -c $KNIFE_CONF &>/dev/null; then
      echo "  chef $kind $name: saved in $dir/$kind.json and deleted"
    else
      echo "  WARNING: chef $kind $name saved in $dir/$kind.json but could not be deleted"
    fi
  done
}

case "$1" in
  list) list ;;
  retire) retire "$2" "$3" ;;
  *) usage ;;
esac
