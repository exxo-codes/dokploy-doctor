# A throwaway "server" for tests/e2e.sh: Debian with its own Docker daemon.
#
# It uses two official images and no package manager, so it builds offline:
# - the Dokploy image is Debian with bash, coreutils, curl, openssl and iproute2
# - docker:dind brings a static dockerd, and iptables with its musl libraries
ARG DIND=docker:29-dind
ARG DEBIAN=dokploy/dokploy:v0.32.0

FROM ${DIND} AS dind

FROM ${DEBIAN}
COPY --from=dind /usr/local/bin/ /usr/local/bin/
COPY --from=dind /lib/ld-musl-*.so.1 /lib/
COPY --from=dind /usr/lib/libxtables.so.12 /usr/lib/libmnl.so.0 /usr/lib/libnftnl.so.11 /usr/local/lib/
COPY --from=dind /usr/lib/xtables /usr/lib/xtables
COPY --from=dind /usr/sbin/xtables-nft-multi /usr/sbin/
RUN --network=none for n in iptables ip6tables; do \
      for s in "" -save -restore; do ln -s xtables-nft-multi "/usr/sbin/$n$s"; done; \
    done \
    && mkdir -p /etc/docker \
    && iptables --version
WORKDIR /root
HEALTHCHECK NONE
# dockerd is started by the test, not by the container, so that the test can
# restart it like systemd would.
ENTRYPOINT ["docker-init", "--"]
CMD ["sleep", "infinity"]
