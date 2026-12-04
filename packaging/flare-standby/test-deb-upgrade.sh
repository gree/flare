#!/bin/sh
# Run inside an Ubuntu container whose PID 1 is systemd (see
# test-systemd.Dockerfile), with two builds of the package under /pkg:
# flare-standby_0.0.0~test1_amd64.deb and flare-standby_0.0.0~test2_amd64.deb.
#
# Installs test1, starts the plain unit and one template instance, upgrades
# to test2 and checks that both units were restarted onto the new binary
# (new main PID, its executable is the installed file and not the replaced
# one), that a stopped instance stayed stopped, and that removal stops every
# unit.
set -eu
export DEBIAN_FRONTEND=noninteractive

exe_of() {
	readlink "/proc/$1/exe"
}
pid_of() {
	systemctl show -p MainPID --value "$1"
}
fail() {
	echo "FAIL: $*" >&2
	journalctl --no-pager -n 50 -u flare-standby.service -u 'flare-standby@*.service' >&2 || true
	exit 1
}

apt-get update -qq >/dev/null
apt-get install -y -qq /pkg/flare-standby_0.0.0~test1_amd64.deb >/dev/null

# configurations: no cluster is reachable, so each follower keeps retrying
sed 's/flare-0.example:12121, flare-1.example:12121/127.0.0.1:1/' \
	/usr/share/flare-standby/standby.conf.example > /etc/flare-standby/standby.conf
for name in extra idle; do
	sed -e 's/flare-0.example:12121, flare-1.example:12121/127.0.0.1:1/' \
		-e "s|/var/lib/flare-standby/p|/var/lib/flare-standby/$name-p|" \
		/usr/share/flare-standby/standby.conf.example > "/etc/flare-standby/$name.conf"
done

systemctl start flare-standby.service flare-standby@extra.service
sleep 2
for u in flare-standby.service flare-standby@extra.service; do
	systemctl is-active --quiet "$u" || fail "$u is not active after start"
done
# idle: started and stopped again, must stay stopped across the upgrade
systemctl start flare-standby@idle.service
systemctl stop flare-standby@idle.service

p1=$(pid_of flare-standby.service)
e1=$(pid_of flare-standby@extra.service)
echo "test1: flare-standby pid=$p1 exe=$(exe_of "$p1"); @extra pid=$e1 exe=$(exe_of "$e1")"

apt-get install -y -qq /pkg/flare-standby_0.0.0~test2_amd64.deb >/dev/null
dpkg -s flare-standby | grep -q '^Version: 0.0.0~test2$' || fail "the upgrade did not install test2"
sleep 2

for u in flare-standby.service flare-standby@extra.service; do
	systemctl is-active --quiet "$u" || fail "$u is not active after the upgrade"
done
p2=$(pid_of flare-standby.service)
e2=$(pid_of flare-standby@extra.service)
echo "test2: flare-standby pid=$p2 exe=$(exe_of "$p2"); @extra pid=$e2 exe=$(exe_of "$e2")"
[ "$p2" != "$p1" ] || fail "flare-standby.service was not restarted by the upgrade"
[ "$e2" != "$e1" ] || fail "flare-standby@extra.service was not restarted by the upgrade"
for pid in "$p2" "$e2"; do
	[ "$(exe_of "$pid")" = /usr/lib/flare-standby/flared ] \
		|| fail "pid $pid runs $(exe_of "$pid"), not the installed binary"
done
if systemctl is-active --quiet flare-standby@idle.service; then
	fail "the stopped instance was started by the upgrade"
fi

apt-get remove -y -qq flare-standby >/dev/null
sleep 1
for u in flare-standby.service flare-standby@extra.service; do
	if systemctl is-active --quiet "$u"; then
		fail "$u is still active after removal"
	fi
done
if pgrep -f /usr/lib/flare-standby/flared >/dev/null; then
	fail "a flared process is left after removal"
fi
echo DEB_UPGRADE_OK
