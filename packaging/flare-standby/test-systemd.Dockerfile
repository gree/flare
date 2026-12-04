# An Ubuntu container whose PID 1 is systemd, for test-deb-upgrade.sh.
#   docker build -f packaging/flare-standby/test-systemd.Dockerfile --build-arg BASE=ubuntu:jammy -t flare-standby-systemd .
#   docker run -d --privileged --cgroupns=host -v /sys/fs/cgroup:/sys/fs/cgroup:rw \
#     --tmpfs /run --tmpfs /run/lock -v "$PWD/dist:/pkg:ro" --name t flare-standby-systemd
#   docker exec t sh /test/test-deb-upgrade.sh
ARG BASE=ubuntu:jammy
FROM ${BASE}
ENV DEBIAN_FRONTEND=noninteractive
RUN apt-get update && apt-get install -y systemd procps adduser && rm -rf /var/lib/apt/lists/* \
    && systemctl mask getty.target console-getty.service systemd-logind.service \
       systemd-udevd.service systemd-networkd.service systemd-resolved.service || true
COPY packaging/flare-standby/test-deb-upgrade.sh /test/test-deb-upgrade.sh
STOPSIGNAL SIGRTMIN+3
CMD ["/lib/systemd/systemd"]
