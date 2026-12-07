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

# A failing systemctl is reported, not hidden, and does not fail the install
# or the removal. A shim in place of /usr/bin/systemctl (the maintainer
# scripts do not see /usr/local/sbin) fails daemon-reload, and try-restart and
# stop of this package's units; everything else goes to the real systemctl.
apt-get install -y -qq /pkg/flare-standby_0.0.0~test1_amd64.deb >/dev/null
systemctl start flare-standby.service
sleep 2
systemctl is-active --quiet flare-standby.service || fail "flare-standby.service is not active after start (warn test)"
w1=$(pid_of flare-standby.service)
mv /usr/bin/systemctl /usr/bin/systemctl.real
cat > /usr/bin/systemctl <<'SHIM'
#!/bin/sh
case "$1" in
daemon-reload) exit 5 ;;
try-restart|stop)
	case "${2:-}" in flare-standby*) exit 5 ;; esac ;;
esac
exec /usr/bin/systemctl.real "$@"
SHIM
chmod 0755 /usr/bin/systemctl

out=$(apt-get install -y -qq /pkg/flare-standby_0.0.0~test2_amd64.deb 2>&1) \
	|| fail "the upgrade failed when try-restart failed: $out"
echo "$out" | grep -q 'flare-standby: warning: systemctl daemon-reload failed (exit 5); run it by hand before starting a unit' \
	|| fail "no postinst warning for the failed daemon-reload: $out"
echo "$out" | grep -q 'flare-standby: warning: systemctl try-restart flare-standby.service failed (exit 5)' \
	|| fail "no warning for the failed try-restart: $out"
dpkg -s flare-standby | grep -q '^Version: 0.0.0~test2$' || fail "the upgrade did not install test2 (warn test)"
[ "$(pid_of flare-standby.service)" = "$w1" ] || fail "flare-standby.service was restarted although try-restart failed"

out=$(apt-get remove -y -qq flare-standby 2>&1) || fail "the removal failed when stop failed: $out"
echo "$out" | grep -q 'flare-standby: warning: systemctl stop flare-standby.service failed (exit 5)' \
	|| fail "no warning for the failed stop: $out"
# apt's progress output ends lines with CR: drop it before anchoring at the end
echo "$out" | tr -d '\r' | grep -q 'flare-standby: warning: systemctl daemon-reload failed (exit 5); run it by hand$' \
	|| fail "no postrm warning for the failed daemon-reload: $out"
dpkg -s flare-standby 2>/dev/null | grep -q '^Status: install ok installed' && fail "the package is still installed (warn test)"

mv -f /usr/bin/systemctl.real /usr/bin/systemctl
systemctl stop flare-standby.service || true
echo DEB_WARN_OK
