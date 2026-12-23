# dbus-daemon and avahi-daemon as unprivileged pod sidecars, for apps that
# browse mDNS through Avahi's D-Bus API (kubernetes/apps/home-automation/atvloadly).
# renovate: datasource=docker depName=docker.io/library/alpine
ARG BASE=docker.io/library/alpine:3.25.1@sha256:deacde40308b959536d03736c06b3d40e090189155a25fe244ec5c606cf9dc2e

FROM ${BASE}

RUN set -eux; \
    apk add --no-cache \
        avahi \
        avahi-tools \
        dbus; \
    rm -f /etc/avahi/services/*.service; \
    # dbus-daemon drops clients whose uid it cannot look up.
    adduser -D -H -u 1000 -s /sbin/nologin app

COPY pod-bus.conf /etc/dbus-1/pod-bus.conf

USER 1000:1000
