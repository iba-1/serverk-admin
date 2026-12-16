# Test image for monitor/k01-healthcheck.sh: same userland as the target (EL8).
FROM almalinux:8
RUN dnf -y -q install epel-release && \
    dnf -y -q install bats python3 curl procps-ng util-linux findutils diffutils && \
    dnf clean all
WORKDIR /repo
