ARG TARGETARCH

FROM debian:trixie-slim AS build-env
ENV DEBIAN_FRONTEND=noninteractive
ARG TARGETARCH
ARG TESTS
ARG SOURCE_COMMIT
ARG BUSYBOX_VERSION=1.36.1
ARG BUSYBOX_SHA256=b8cc24c9574d809e7279c3be349795c5d5ceb6fdf19ca709f80cde50e47de314
ARG SUPERVISOR_VERSION=4.3.0
ARG GO_VERSION=1.24.1
ARG PYTHON_A2S_VERSION=1.4.1

RUN apt-get update
RUN apt-get -y install apt-utils
RUN apt-get -y install build-essential curl git python3 python3-pip python3-venv shellcheck

# Install Go 1.24 manually
RUN GOARCH="${TARGETARCH:-$(dpkg --print-architecture)}" \
    && curl -fL -o /tmp/go.tar.gz "https://go.dev/dl/go${GO_VERSION}.linux-${GOARCH}.tar.gz" \
    && tar -C /usr/local -xzf /tmp/go.tar.gz \
    && rm /tmp/go.tar.gz
ENV PATH=$PATH:/usr/local/go/bin
ENV GOPATH=/go
ENV PATH=$PATH:$GOPATH/bin

WORKDIR /build/busybox
COPY ./busybox.config /build/busybox/.config
RUN set -eu; \
    for base in \
        https://sources.buildroot.net/busybox \
        https://downloads.yoctoproject.org/mirror/sources \
        https://busybox.net/downloads; do \
        echo "Fetching busybox-${BUSYBOX_VERSION}.tar.bz2 from ${base}"; \
        curl -fsSL --retry 3 --retry-all-errors --connect-timeout 15 --max-time 300 \
            -o /tmp/busybox.tar.bz2 "${base}/busybox-${BUSYBOX_VERSION}.tar.bz2" && break || true; \
    done; \
    echo "${BUSYBOX_SHA256}  /tmp/busybox.tar.bz2" | sha256sum -c -; \
    tar xjf /tmp/busybox.tar.bz2 --strip-components=1 -C /build/busybox; \
    make -j"$(nproc)"; \
    cp busybox /usr/local/bin/

WORKDIR /build/env2cfg
COPY ./env2cfg/ /build/env2cfg/
RUN if [ "${TESTS:-true}" = true ]; then \
    python3 -m venv ../env2cfg.tests.venv \
    && ../env2cfg.tests.venv/bin/pip3 install tox~=4.28.4 \
    && ../env2cfg.tests.venv/bin/tox \
    ; \
    fi

WORKDIR /build/valheim-logfilter
COPY ./valheim-logfilter/ /build/valheim-logfilter/
RUN if [ "${TESTS:-true}" = true ]; then \
    go test ./... \
    ; \
    fi
RUN go build -ldflags="-s -w" \
    && mv valheim-logfilter /usr/local/bin/

WORKDIR /build
COPY bootstrap /usr/local/sbin/
COPY valheim-tests /usr/local/bin/
COPY valheim-status /usr/local/bin/
COPY valheim-is-idle /usr/local/bin/
COPY valheim-bootstrap /usr/local/bin/
COPY valheim-backup /usr/local/bin/
COPY valheim-updater /usr/local/bin/
COPY valheim-plus-updater /usr/local/bin/
COPY bepinex-updater /usr/local/bin/
COPY valheim-server /usr/local/bin/
COPY defaults /usr/local/etc/valheim/
COPY common /usr/local/etc/valheim/
COPY contrib/* /usr/local/share/valheim/contrib/
RUN chmod 755 /usr/local/sbin/bootstrap /usr/local/bin/valheim-*
RUN if [ "${TESTS:-true}" = true ]; then \
    shellcheck -a -x -s bash -e SC2034 \
    /usr/local/sbin/bootstrap \
    /usr/local/bin/valheim-tests \
    /usr/local/bin/valheim-backup \
    /usr/local/bin/valheim-is-idle \
    /usr/local/bin/valheim-bootstrap \
    /usr/local/bin/valheim-server \
    /usr/local/bin/valheim-updater \
    /usr/local/bin/valheim-plus-updater \
    /usr/local/bin/bepinex-updater \
    /usr/local/share/valheim/contrib/*.sh \
    ; \
    fi
WORKDIR /
RUN rm -rf /usr/local/lib/
# Debian's pip is modded to install to /usr/local by default.
RUN pip3 install --break-system-packages \
    python-a2s==${PYTHON_A2S_VERSION} \
    supervisor==${SUPERVISOR_VERSION} \
    /build/env2cfg
COPY supervisord.conf /usr/local/etc/supervisord.conf
RUN mkdir -p /usr/local/etc/supervisor/conf.d/ \
    && chmod 640 /usr/local/etc/supervisord.conf
RUN echo "${SOURCE_COMMIT:-unknown}" > /usr/local/etc/git-commit.HEAD


# Native 32-bit libraries for steamcmd/Valheim on amd64 hosts.
FROM --platform=linux/386 debian:buster-slim AS libs-amd64
ENV DEBIAN_FRONTEND=noninteractive
RUN sed -i -E 's/(deb|security).debian.org/archive.debian.org/g' /etc/apt/sources.list \
    && apt-get update \
    && apt-get -y --no-install-recommends install \
    libc6-dev \
    libstdc++6 \
    libsdl2-2.0-0 \
    libcurl4 \
    && rm -rf /var/lib/apt/lists/* /tmp/* /var/tmp/* \
    && mkdir -p /out/lib /out/usr/lib \
    && cp -a /lib/ld-linux.so.2 /out/lib/ \
    && cp -a /lib/i386-linux-gnu /out/lib/ \
    && cp -a /usr/lib/i386-linux-gnu /out/usr/lib/

# arm64 hosts emulate x86 via box64/box86 and install their libraries in the final stage.
FROM debian:trixie-slim AS libs-arm64
RUN mkdir -p /out/lib /out/usr/lib

FROM libs-${TARGETARCH} AS arch-libs


FROM debian:trixie-slim
ENV DEBIAN_FRONTEND=noninteractive
ARG TARGETARCH
COPY --from=build-env /usr/local/ /usr/local/
COPY --from=arch-libs /out/ /tmp/arch-libs/
RUN cp -a /tmp/arch-libs/lib/. /lib/ \
    && cp -a /tmp/arch-libs/usr/lib/. /usr/lib/ \
    && rm -rf /tmp/arch-libs
COPY fake-supervisord /usr/bin/supervisord

# On arm64, steamcmd (32-bit x86) runs under box86 and the Valheim server
# (64-bit x86) under box64. Box86 executes as a 32-bit ARM process, so the
# host CPU must support AArch32 (e.g. Raspberry Pi 4/5; not Apple Silicon or Graviton).
RUN if [ "${TARGETARCH}" = "arm64" ]; then \
    dpkg --add-architecture armhf \
    && dpkg --add-architecture amd64 \
    && apt-get update \
    && apt-get -y --no-install-recommends install curl ca-certificates gnupg \
    && curl -fsSL https://ryanfortner.github.io/box64-debs/KEY.gpg | gpg --dearmor -o /usr/share/keyrings/box64-debs.gpg \
    && curl -fsSL https://ryanfortner.github.io/box86-debs/KEY.gpg | gpg --dearmor -o /usr/share/keyrings/box86-debs.gpg \
    && echo "deb [signed-by=/usr/share/keyrings/box64-debs.gpg] https://ryanfortner.github.io/box64-debs/debian ./" > /etc/apt/sources.list.d/box64.list \
    && echo "deb [signed-by=/usr/share/keyrings/box86-debs.gpg] https://ryanfortner.github.io/box86-debs/debian ./" > /etc/apt/sources.list.d/box86.list \
    && apt-get update \
    && apt-get -y --no-install-recommends install \
       box64-generic-arm box86-generic-arm \
       libc6:armhf libstdc++6:armhf libsdl2-2.0-0:armhf libcurl4:armhf \
       libc6:amd64 libstdc++6:amd64 libsdl2-2.0-0:amd64 libpulse0:amd64 libatomic1:amd64 \
    && rm -rf /var/lib/apt/lists/* \
    ; fi

RUN groupadd -g "${PGID:-0}" -o valheim \
    && useradd -g "${PGID:-0}" -u "${PUID:-0}" -o --create-home valheim \
    && apt-get update \
    && apt-get -y --no-install-recommends install apt-utils \
    && apt-get -y dist-upgrade \
    && apt-get -y --no-install-recommends install \
    libc6-dev \
    libsdl2-2.0-0 \
    curl \
    iproute2 \
    libcurl4 \
    ca-certificates \
    procps \
    locales \
    unzip \
    zip \
    rsync \
    openssh-client \
    jq \
    python3 \
    libpulse-dev \
    libatomic1 \
    libc6 \
    tini \
    && echo 'LANG="en_US.UTF-8"' > /etc/default/locale \
    && echo "en_US.UTF-8 UTF-8" >> /etc/locale.gen \
    && rm -f /bin/sh \
    && ln -s /bin/bash /bin/sh \
    && locale-gen \
    && update-alternatives --install /usr/bin/python python /usr/bin/python3 1 \
    && apt-get clean \
    && mkdir -p /var/spool/cron/crontabs /var/log/supervisor /opt/valheim /opt/steamcmd /home/valheim/.config/unity3d/IronGate /config /var/run/valheim \
    && ln -s /config /home/valheim/.config/unity3d/IronGate/Valheim \
    && ln -s /usr/local/bin/busybox /usr/local/bin/bc \
    && ln -s /usr/local/bin/busybox /usr/local/bin/bunzip2 \
    && ln -s /usr/local/bin/busybox /usr/local/bin/bzcat \
    && ln -s /usr/local/bin/busybox /usr/local/bin/bzip2 \
    && ln -s /usr/local/bin/busybox /usr/local/bin/crontab \
    && ln -s /usr/local/bin/busybox /usr/local/bin/httpd \
    && ln -s /usr/local/bin/busybox /usr/local/bin/iostat \
    && ln -s /usr/local/bin/busybox /usr/local/bin/killall \
    && ln -s /usr/local/bin/busybox /usr/local/bin/less \
    && ln -s /usr/local/bin/busybox /usr/local/bin/lsof \
    && ln -s /usr/local/bin/busybox /usr/local/bin/ping \
    && ln -s /usr/local/bin/busybox /usr/local/bin/ping6 \
    && ln -s /usr/local/bin/busybox /usr/local/bin/setuidgid \
    && ln -s /usr/local/bin/busybox /usr/local/bin/ssl_client \
    && ln -s /usr/local/bin/busybox /usr/local/bin/traceroute \
    && ln -s /usr/local/bin/busybox /usr/local/bin/traceroute6 \
    && ln -s /usr/local/bin/busybox /usr/local/bin/unxz \
    && ln -s /usr/local/bin/busybox /usr/local/bin/vi \
    && ln -s /usr/local/bin/busybox /usr/local/bin/wget \
    && ln -s /usr/local/bin/busybox /usr/local/bin/xz \
    && ln -s /usr/local/bin/busybox /usr/local/bin/xzcat \
    && ln -s /usr/local/bin/busybox /usr/local/bin/xxd \
    && ln -s /usr/local/bin/busybox /usr/local/sbin/crond \
    && ln -s /usr/local/bin/busybox /usr/local/sbin/mkpasswd \
    && ln -s /usr/local/bin/busybox /usr/local/sbin/syslogd \
    && curl -L -o /tmp/steamcmd_linux.tar.gz https://steamcdn-a.akamaihd.net/client/installer/steamcmd_linux.tar.gz \
    && tar xzvf /tmp/steamcmd_linux.tar.gz -C /opt/steamcmd/ \
    && chown -R valheim:valheim /var/run/valheim \
    && chown -R root:root /opt/steamcmd \
    && chmod u=rwx,go=rx /opt/steamcmd/steamcmd.sh \
    /opt/steamcmd/linux32/steamcmd \
    /opt/steamcmd/linux32/steamerrorreporter \
    /usr/bin/supervisord \
    && cd "/opt/steamcmd" \
    && su - valheim -c "if [ \"$(uname -m)\" = aarch64 ]; then export DEBUGGER=box86; fi; /opt/steamcmd/steamcmd.sh +login anonymous +quit" \
    && rm -rf /var/lib/apt/lists/* /tmp/* /var/tmp/* \
    && date --utc --iso-8601=seconds > /usr/local/etc/build.date

EXPOSE 2456-2458/udp
EXPOSE 9001/tcp
EXPOSE 80/tcp
WORKDIR /
CMD ["/usr/local/sbin/bootstrap"]
