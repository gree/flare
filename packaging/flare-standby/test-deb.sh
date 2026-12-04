#!/bin/sh
# Run inside a plain ubuntu container with the .deb under /pkg: install it,
# check the binary, user, units and example, start the follower (no cluster:
# it keeps retrying discovery) and remove the package.
set -eu
export DEBIAN_FRONTEND=noninteractive
apt-get update -qq >/dev/null
apt-get install -y -qq /pkg/*.deb >/dev/null
grep PRETTY_NAME /etc/os-release
dpkg -s flare-standby | grep -E '^(Status|Version)'
{ flare-standby --version || true; } | grep '^flare '
id flare-standby
test -f /lib/systemd/system/flare-standby.service
test -f /lib/systemd/system/flare-standby@.service
test -f /usr/share/flare-standby/standby.conf.example
test -d /etc/flare-standby
# the follower starts with the example layout (no cluster: it only retries discovery)
mkdir -p /var/lib/flare-standby && chown flare-standby:flare-standby /var/lib/flare-standby
sed 's/flare-0.example:12121, flare-1.example:12121/127.0.0.1:1/' /usr/share/flare-standby/standby.conf.example > /etc/flare-standby/standby.conf
su -s /bin/sh flare-standby -c 'timeout 5 /usr/lib/flare-standby/flared --wal-standby-follow /etc/flare-standby/standby.conf' > /tmp/f.log 2>&1 || rc=$?
echo "follower exit=${rc:-0} (124 = still running at the timeout)"
test "${rc:-0}" = 124
test -d /var/lib/flare-standby/p0
apt-get remove -y -qq flare-standby >/dev/null
test ! -e /usr/lib/flare-standby/flared
echo DEB_OK
