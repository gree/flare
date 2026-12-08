#!/bin/sh
# Build the flare-standby .deb from the single flared binary of
# Dockerfile.flare-standby-jammy (everything but glibc linked in).
#
#   docker build -f Dockerfile.flare-standby-jammy --target binary --output out .
#   packaging/flare-standby/build-deb.sh out/flared 0.1.0~rc80 dist
#     -> dist/flare-standby_0.1.0~rc80_amd64.deb
#
# The package installs the binary as /usr/lib/flare-standby/flared (so it
# does not collide with kvs-flare's /usr/bin/flared) with /usr/bin/flare-standby
# pointing at it, the systemd units, an example configuration, and the
# flare-standby system user. Nothing starts until /etc/flare-standby/standby.conf
# exists and the unit is enabled.
set -eu

bin=$1
version=$2
outdir=$3
here=$(cd "$(dirname "$0")" && pwd)

case "$version" in
	[0-9]*) ;;
	*) echo "version must start with a digit (got '$version')" >&2; exit 2 ;;
esac

root=$(mktemp -d)
chmod 0755 "$root"
trap 'rm -rf "$root"' EXIT

install -D -m 0755 "$bin" "$root/usr/lib/flare-standby/flared"
mkdir -p "$root/usr/bin"
ln -s ../lib/flare-standby/flared "$root/usr/bin/flare-standby"
install -D -m 0644 "$here/flare-standby.service" "$root/lib/systemd/system/flare-standby.service"
install -D -m 0644 "$here/flare-standby@.service" "$root/lib/systemd/system/flare-standby@.service"
install -D -m 0644 "$here/standby.conf.example" "$root/usr/share/flare-standby/standby.conf.example"
mkdir -p "$root/etc/flare-standby"

mkdir -p "$root/DEBIAN"
size=$(du -sk "$root" | cut -f1)
cat > "$root/DEBIAN/control" <<EOF
Package: flare-standby
Version: $version
Architecture: amd64
Maintainer: Masaki Fujimoto <fujimoto@php.net>
Installed-Size: $size
Depends: libc6 (>= 2.35), adduser
Section: database
Priority: optional
Homepage: https://github.com/gree/flare
Description: external standby of a flare cluster (WAL follower)
 flared --wal-standby-follow keeps a copy of each partition of a flare
 cluster on a host outside it: a first copy by snapshot, then the master's
 WAL. flared --wal-standby-restore builds a new cluster from that copy.
 One binary: every library but glibc is linked in (RocksDB 8.9.1).
EOF

cat > "$root/DEBIAN/postinst" <<'EOF'
#!/bin/sh
set -e
# A failing systemctl does not fail the install (the package is in place
# either way), but it is reported on stderr with what is left to do by hand.
warn() {
	echo "flare-standby: warning: $*" >&2
}
if [ "$1" = configure ]; then
	if ! getent passwd flare-standby >/dev/null; then
		adduser --system --group --home /var/lib/flare-standby --no-create-home flare-standby >/dev/null
	fi
	if [ -d /run/systemd/system ]; then
		systemctl daemon-reload >/dev/null \
			|| warn "systemctl daemon-reload failed (exit $?); run it by hand before starting a unit"
		# Upgrade ($2 = the version replaced): the running followers still
		# execute the replaced binary. Restart every active unit of this
		# package (the plain unit and each template instance) so that it
		# runs the new one; a stopped unit stays stopped. A follower resumes
		# from its durable cursor.
		if [ -n "${2:-}" ]; then
			for u in $(systemctl list-units --type=service --state=active --plain --no-legend \
					'flare-standby.service' 'flare-standby@*.service' | awk '{print $1}'); do
				systemctl try-restart "$u" \
					|| warn "systemctl try-restart $u failed (exit $?); it may still run the replaced binary: restart it by hand"
			done
		fi
	fi
fi
exit 0
EOF

cat > "$root/DEBIAN/prerm" <<'EOF'
#!/bin/sh
set -e
warn() {
	echo "flare-standby: warning: $*" >&2
}
# Removal stops every unit of this package (the plain unit and each template
# instance). An upgrade does not stop them here: postinst restarts the active
# ones once the new binary is in place, so a follower is down only for the
# restart itself.
if [ "$1" = remove ] && [ -d /run/systemd/system ]; then
	for u in $(systemctl list-units --type=service --all --plain --no-legend \
			'flare-standby.service' 'flare-standby@*.service' | awk '{print $1}'); do
		systemctl stop "$u" \
			|| warn "systemctl stop $u failed (exit $?); its flared may still be running: stop it by hand"
	done
fi
exit 0
EOF

cat > "$root/DEBIAN/postrm" <<'EOF'
#!/bin/sh
set -e
if [ -d /run/systemd/system ]; then
	systemctl daemon-reload >/dev/null \
		|| echo "flare-standby: warning: systemctl daemon-reload failed (exit $?); run it by hand" >&2
fi
# The data under /var/lib/flare-standby and the configuration are kept,
# also on purge: a standby's copy is the point of having one.
exit 0
EOF
chmod 0755 "$root/DEBIAN/postinst" "$root/DEBIAN/prerm" "$root/DEBIAN/postrm"

mkdir -p "$outdir"
out="$outdir/flare-standby_${version}_amd64.deb"
dpkg-deb --root-owner-group --build "$root" "$out" >/dev/null
echo "$out"
