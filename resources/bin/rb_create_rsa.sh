#!/bin/bash

JSON="/var/www/rb-rails/config/rsa-ssh.json"

source /etc/profile
source $RBLIB/rb_manager_functions.sh

FORCE=0
UPLOAD=0
ASK=1

OPENBAO=0
while getopts "fuo" name
do
  case $name in
    f) FORCE=1; ASK=0;;
    u) UPLOAD=1; ASK=0;;
    o) OPENBAO=1;;  # private key only in memory -> OpenBao (secret/cert_rsa); public key to rBglobal/ssh
  esac
done

if [ $OPENBAO -eq 1 ]; then
  T=$(mktemp -d /run/rb_openbao_rsa.XXXXXX)   # tmpfs: the private key never touches the disk
  trap 'rm -rf "$T"' EXIT
  ssh-keygen -q -t rsa -b 4096 -m PEM -f "$T/rsa" -N "" -C "redborder@$(hostname -s)"
  install -d -m 0700 /run/rb_openbao/seed
  ( umask 077; ruby -rjson -e 'print({ "key" => File.read(ARGV[0]) }.to_json)' "$T/rsa" > /run/rb_openbao/seed/cert_rsa.json )
  /usr/bin/rb_openbao import-seeds
  echo "{
 \"id\": \"ssh\",
 \"username\": \"redborder\",
 \"public_rsa\": \"$(cat "$T/rsa.pub")\"
}" > $JSON
  knife data bag from file rBglobal $JSON
  rm -f $JSON
  exit 0
fi

if [ $FORCE -eq 0 -a $UPLOAD -eq 1 ]; then
  OVR="n"
else
  OVR="y"
fi

# If RSA key is configured, we ask if it can be overwrite
if [ $FORCE -eq 0 -a $ASK -eq 1 -a -f /var/www/rb-rails/config/rsa ]; then
  echo -n "The manager has a RSA key configured. Would you like to overwrite it? (y/N) "
  read OVR
fi

# Force overwrite RSA key
if [ "x$OVR" == "xy" -o "x$OVR" == "xY" ]; then
  rm -f /var/www/rb-rails/config/rsa
  ssh-keygen -t rsa -f /var/www/rb-rails/config/rsa -N ""
  ssh-keygen -p -m PEM -f /var/www/rb-rails/config/rsa -N ""
  chown webui:webui /var/www/rb-rails/config/rsa /var/www/rb-rails/config/rsa.pub
  echo "{
 \"id\": \"ssh\",
 \"username\": \"redborder\",
 \"public_rsa\": \"`cat /var/www/rb-rails/config/rsa.pub`\"
}" > $JSON

  knife data bag from file rBglobal $JSON
  rm -f $JSON
  echo "Checking NEW ssh rsa databag: "

  knife data bag show rBglobal ssh
  if [ $? -eq 0 ]; then
    UPLOAD=1
  fi
fi

if [ $UPLOAD -eq 1 -a -f /var/www/rb-rails/config/rsa ]; then
  upload_pem "rsa" "/var/www/rb-rails/config/rsa"
fi
