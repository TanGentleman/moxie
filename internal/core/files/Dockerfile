# The base of every moxie image. ~/.moxie/images/NAME.Dockerfile adds lines to it.
FROM node:24-bookworm-slim@sha256:115c0283a4266dd3efe6c0cd3841738842d8fd66fb8b4fd2eebbaee2ff7d27b8
# socat links the box to its proxy (boot.sh). Pi would download rg and fd.
RUN apt-get update \
 && apt-get install -y --no-install-recommends bash ca-certificates curl fd-find gh git jq less procps python3 ripgrep socat unzip xz-utils \
 && rm -rf /var/lib/apt/lists/* \
 && ln -s /usr/bin/fdfind /usr/local/bin/fd \
 && sed -i 's|http://|https://|' /etc/apt/sources.list.d/debian.sources
# --before keeps what Pi depends on as it was that day, so a rebuild changes nothing.
RUN npm install -g --ignore-scripts --before=2026-12-23 @earendil-works/pi-coding-agent@1.11.0
# Updating Pi means changing the version and day above, not updating it inside a box.
ENV LANG=C.UTF-8 PI_OFFLINE=1
RUN mkdir -p /moxie
