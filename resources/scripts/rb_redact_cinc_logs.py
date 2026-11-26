#!/usr/bin/env python3
# Redacts the Cinc server's internal secrets in the install logs. Installs before OpenBao ran reconfigure with
# diffs on, so these logs hold the diff of chef-server-running.json, secrets included. rb_openbao scan does not
# know these values: they only live in the Cinc secrets file.
import glob
import subprocess

CTL = '/usr/lib/redborder/bin/rb_cinc_server_ctl'
KEYS = [('opscode_erchef', 'sql_password'), ('opscode_erchef', 'sql_ro_password'),
        ('oc_bifrost', 'sql_password'), ('oc_bifrost', 'sql_ro_password'), ('oc_bifrost', 'superuser_id'),
        ('oc_id', 'sql_password'), ('oc_id', 'sql_ro_password'), ('oc_id', 'secret_key_base'),
        ('bookshelf', 'sql_password'), ('bookshelf', 'sql_ro_password'),
        ('bookshelf', 'access_key_id'), ('bookshelf', 'secret_access_key'),
        ('redis_lb', 'password'), ('postgresql', 'db_superuser_password')]
LOGS = glob.glob('/root/.install-*.log') + glob.glob('/root/.rb_migrate_to_cinc.log')


def secret(service, key):
    out = subprocess.run([CTL, 'show-secret', service, key], capture_output=True)
    v = out.stdout.strip()
    return v if out.returncode == 0 and len(v) >= 8 else None


values = [v for v in (secret(*k) for k in KEYS) if v]
for f in LOGS:
    # in place: a daemon writing to it keeps the same inode
    with open(f, 'r+b') as io:
        data = io.read()
        new = data
        for v in values:
            new = new.replace(v, b'<redacted>')
        if new != data:
            io.seek(0)
            io.write(new)
            io.truncate()
            print('  redacted (Cinc server secrets): %s' % f)
