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
KAFKA="kafka.service:9092"

usage() {
  echo "Usage: $(basename $0) list"
  echo "       $(basename $0) retire <manager> [-y]"
  echo "       $(basename $0) kafka [-y] [-t <topic>]"
  echo
  echo "  list     Members of the cluster and their id"
  echo "  retire   Remove a manager from the cluster for good. Its id is never reused. Do it only"
  echo "           after the manager is switched off or reinstalled: the other managers stop"
  echo "           counting on it in their next chef-client run (zookeeper ensemble, /etc/hosts)."
  echo "           Its chef node, client and role are saved in $BACKUP_BASE/<manager>_<date>"
  echo "           and then deleted from the chef server."
  echo "           -y skips the confirmation, except for a manager alive in serf: then its name"
  echo "           has to be typed."
  echo "  kafka    Move the kafka partitions that have replicas in brokers that are not in the"
  echo "           cluster (the broker of a retired manager) to the brokers of the cluster. The"
  echo "           partitions that were only in those brokers get a new leader and start empty:"
  echo "           their data was only there. retire offers it at the end."
  echo "           -y does not ask, -t only for this topic"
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
    echo "  - then its kafka partitions can be moved to the other brokers (it asks first)"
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

  # Its kafka partitions are not moved by kafka: the ones that were only in its broker have no
  # leader any more
  echo
  kafka_fix "$yes"
}

# Ids of the brokers of the cluster, separated by commas
kafka_live_brokers() {
  timeout 60 kafka-broker-api-versions --bootstrap-server $KAFKA 2>/dev/null \
    | sed -nE 's/^[^ ]+:[0-9]+ \(id: ([0-9]+) .*/\1/p' | sort -n | paste -sd, -
}

# Partitions with replicas in brokers that are not in the cluster, one per line:
# <topic> <partition> <leader> <replicas>
kafka_partitions_out() {
  local live=$1 topic=$2
  timeout 120 kafka-topics --bootstrap-server $KAFKA --describe ${topic:+--topic "$topic"} 2>/dev/null \
    | gawk -v live="$live" '
        BEGIN { n = split(live, l, ","); for (i = 1; i <= n; i++) up[l[i]] = 1 }
        /^[[:space:]]+Topic:/ {
          for (i = 1; i <= NF; i++) {
            if ($i == "Topic:") t = $(i + 1)
            if ($i == "Partition:") p = $(i + 1)
            if ($i == "Leader:") ld = $(i + 1)
            if ($i == "Replicas:" && $(i - 1) != "Adding" && $(i - 1) != "Removing") r = $(i + 1)
          }
          m = split(r, rs, ",")
          for (i = 1; i <= m; i++) if (!(rs[i] in up)) { print t, p, ld, r; break }
        }'
}

# Reassignment json: every partition keeps its replicas in the cluster and the ones that are not
# are replaced by other brokers of the cluster (round robin), with the same number of replicas if
# there are brokers enough
kafka_plan() {
  local live=$1
  gawk -v live="$live" '
    BEGIN { n = split(live, l, ","); for (i = 1; i <= n; i++) up[l[i]] = 1; next_b = 1; printf "{\"version\":1,\"partitions\":[" }
    {
      m = split($4, rs, ","); want = (m < n) ? m : n; delete used; out = ""; c = 0
      for (i = 1; i <= m; i++) if (rs[i] in up) { out = out (c++ ? "," : "") rs[i]; used[rs[i]] = 1 }
      for (tries = 0; c < want && tries < n; tries++) {
        b = l[next_b]; next_b = next_b % n + 1
        if (!(b in used)) { out = out (c++ ? "," : "") b; used[b] = 1 }
      }
      printf "%s{\"topic\":\"%s\",\"partition\":%s,\"replicas\":[%s]}", (NR > 1 ? "," : ""), $1, $2, out
    }
    END { print "]}" }'
}

# Partitions being reassigned, as reassignment json (current replicas). With the brokers of the
# cluster, only the ones with replicas in brokers that are not in it
kafka_pending_json() {
  local live=$1
  timeout 60 kafka-reassign-partitions --bootstrap-server $KAFKA --list 2>/dev/null \
    | gawk -v live="$live" '
        BEGIN { n = split(live, l, ","); for (i = 1; i <= n; i++) up[l[i]] = 1; printf "{\"version\":1,\"partitions\":[" }
        match($0, /^(.+)-([0-9]+): replicas: ([0-9,]+)\./, m) {
          if (live != "") { k = split(m[3], rs, ","); out = 0; for (i = 1; i <= k; i++) if (!(rs[i] in up)) out = 1; if (!out) next }
          printf "%s{\"topic\":\"%s\",\"partition\":%s,\"replicas\":[%s]}", (c++ ? "," : ""), m[1], m[2], m[3] }
        END { print "]}" }'
}

kafka_fix() {
  local yes=$1 topic=$2 live out total leaderless pending dir i
  command -v kafka-topics &>/dev/null || return 0
  live=$(kafka_live_brokers)
  if [ -z "$live" ]; then
    echo "kafka: no answer from $KAFKA: check the partitions later with: $(basename $0) kafka"
    return 0
  fi
  out=$(kafka_partitions_out "$live" "$topic")
  if [ -z "$out" ]; then
    echo "kafka: no partition has replicas in brokers that are not in the cluster (brokers: $live)"
    return 0
  fi
  total=$(echo "$out" | wc -l)
  leaderless=$(echo "$out" | awk '$3 == "none"' | wc -l)
  echo "kafka: $total partitions have replicas in brokers that are not in the cluster (brokers: $live)."
  echo "  $leaderless of them have no leader: nothing can be written or read in them. They get a new"
  echo "  leader in the brokers of the cluster and start empty: their data was only in those brokers."
  echo "$out" | awk '{ print $1 }' | sort | uniq -c | awk '{ printf "    %-30s %s partitions\n", $2, $1 }' | head -n 15
  [ $(echo "$out" | awk '{ print $1 }' | sort -u | wc -l) -gt 15 ] && echo "    ..."
  if [ "$yes" != "-y" ]; then
    read -p "Move them to the brokers of the cluster now? (y/n): " CONFIRM
    [ "$CONFIRM" == "y" ] || { echo "Not moved. Do it later with: $(basename $0) kafka"; return 0; }
  fi

  dir=$(mktemp -d)
  # A reassignment in progress (to or from a broker that is not in the cluster) blocks a new one
  pending=$(kafka_pending_json "$live")
  if [ "$(echo "$pending" | jq '.partitions | length')" -gt 0 ]; then
    echo "$pending" > $dir/cancel.json
    timeout 120 kafka-reassign-partitions --bootstrap-server $KAFKA --reassignment-json-file $dir/cancel.json --cancel &>/dev/null \
      && echo "  reassignments in progress cancelled: $(jq '.partitions | length' $dir/cancel.json)"
  fi

  echo "$out" | kafka_plan "$live" > $dir/plan.json
  cp $dir/plan.json /var/log/kafka_reassign_retired_$(date +%Y%m%d%H%M%S).json 2>/dev/null
  if ! timeout 120 kafka-reassign-partitions --bootstrap-server $KAFKA --reassignment-json-file $dir/plan.json --execute &>$dir/execute.log; then
    echo "  ERROR: kafka-reassign-partitions failed: $(grep -v WARN $dir/execute.log | head -n 2)"
    rm -rf $dir
    return 1
  fi
  echo "  reassignment started: $total partitions"

  # The new replicas can not copy from a leader that does not exist: a leader is elected among the
  # replicas in the cluster (unclean: the partition starts empty)
  if [ "$leaderless" -gt 0 ]; then
    echo "$out" | awk '$3 == "none"' \
      | gawk 'BEGIN { printf "{\"partitions\":[" } { printf "%s{\"topic\":\"%s\",\"partition\":%s}", (NR > 1 ? "," : ""), $1, $2 } END { print "]}" }' > $dir/election.json
    sleep 5
    timeout 120 kafka-leader-election --bootstrap-server $KAFKA --election-type unclean --path-to-json-file $dir/election.json &>/dev/null
    echo "  leaders elected for the partitions without leader"
  fi

  # The controller does not complete a reassignment whose new replicas joined the ISR with an
  # unclean election: submitting it again (--additional) makes it check them
  for i in 1 2 3 4 5 6; do
    sleep 10
    [ "$(kafka_pending_json | jq '.partitions | length')" -eq 0 ] && break
    [ $i -eq 1 ] && timeout 120 kafka-reassign-partitions --bootstrap-server $KAFKA --reassignment-json-file $dir/plan.json --execute --additional &>/dev/null
  done
  rm -rf $dir

  out=$(kafka_partitions_out "$live" "$topic")
  if [ -z "$out" ] && [ "$(kafka_pending_json | jq '.partitions | length')" -eq 0 ]; then
    echo "  done: every partition is in the brokers of the cluster"
  else
    echo "  WARNING: not finished yet ($(echo "$out" | grep -c .) partitions left): check it with 'rbcli kafka status'"
    return 1
  fi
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
  kafka)
    shift
    yes="" topic=""
    while [ $# -gt 0 ]; do
      case "$1" in
        -y) yes="-y" ;;
        -t) topic="$2"; shift ;;
        *) usage ;;
      esac
      shift
    done
    kafka_fix "$yes" "$topic"
    ;;
  *) usage ;;
esac
