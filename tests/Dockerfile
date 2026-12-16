# Test bed for artix-toolbox.sh: a throwaway Artix install with bats.
# Built and used by tests/run-tests.sh.
FROM artixlinux/artixlinux:latest

RUN pacman -Syu --noconfirm --needed bash sudo git libnewt diffutils gawk sed grep findutils \
      which procps-ng shadow coreutils kbd libutempter jq zip unzip \
    && pacman -Scc --noconfirm

# bats-core (not packaged for Artix), pinned
RUN git clone --quiet --depth 1 --branch v1.11.1 https://github.com/bats-core/bats-core /tmp/bats \
    && /tmp/bats/install.sh /usr/local && rm -rf /tmp/bats

# A normal user with passwordless sudo (the toolbox refuses to run as root),
# and the greeter user greetd's package would create
RUN useradd -m -G wheel tester \
    && echo 'tester ALL=(ALL:ALL) NOPASSWD: ALL' > /etc/sudoers.d/tester \
    && useradd -r -M -s /usr/bin/nologin greeter

# No dinit runs in a container: a dinitctl that only records what it was asked
RUN printf '#!/bin/sh\necho "dinitctl $*" >> /tmp/dinitctl.log\nexit 0\n' > /usr/local/bin/dinitctl \
    && chmod 755 /usr/local/bin/dinitctl

WORKDIR /src
