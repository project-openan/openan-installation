FROM ubuntu:22.04

# The binary installer tests execute the real install/uninstall scripts, which
# create and delete system paths (/etc/nginx, /var/www/openan, /var/lib/...,
# systemd unit files). They must therefore run in a throw-away container; this
# image only provides the tools the suite itself needs.
ENV DEBIAN_FRONTEND=noninteractive
RUN apt-get update \
    && apt-get install -y --no-install-recommends \
        bash \
        ca-certificates \
        curl \
        kcov \
        python3 \
        python3-yaml \
        util-linux \
    && rm -rf /var/lib/apt/lists/*

WORKDIR /work
CMD ["bash", "tests/binary/run.sh"]
