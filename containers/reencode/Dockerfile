# ffmpeg, x265, SVT-AV1, dovi_tool, hdr10plus_tool and mkvtoolnix for
# kubernetes/apps/media/reencode. Alpine is the one base that packages all of them.
# renovate: datasource=docker depName=docker.io/library/alpine
ARG BASE=docker.io/library/alpine:3.25.1@sha256:deacde40308b959536d03736c06b3d40e090189155a25fe244ec5c606cf9dc2e

FROM ${BASE}

RUN set -eux; \
    apk add --no-cache \
        bash \
        coreutils \
        curl \
        dovi-tool \
        ffmpeg \
        findutils \
        hdr10plus-tool \
        jq \
        mkvtoolnix \
        x265; \
    x265 --version 2>&1 | grep -q '10bit'; \
    ffmpeg -hide_banner -encoders | grep -q libsvtav1

USER 1000:1000
