# Use a pre-built Alpine Web-GUI base
FROM jlesage/baseimage-gui:alpine-3.19-v4.6.4

# Install baobab, icons, and standard fonts so text actually renders
RUN apk add --no-cache baobab adwaita-icon-theme ttf-dejavu font-noto

# CRITICAL FIX: Force GTK4 to use software rendering instead of hardware GPU
ENV GSK_RENDERER=cairo
ENV GDK_BACKEND=x11

# Tell the container to launch Baobab when it starts.
#
# Baobab MUST be pointed at the mounted host data (/storage), not at the
# container root:
#   * With no DIRECTORY argument it scans "/" of the container — i.e. the
#     Alpine base + GTK/baobab/font packages (~300 MB) — while the capacity
#     line still reports statvfs() of "/", which overlayfs passes through from
#     the *host* filesystem. That mismatch is why the UI showed
#     "24 GB available / 128 GB" next to a 296 MB treemap.
#   * By default baobab also skips directories on other filesystems, so a bind
#     mount under the scanned path is silently ignored. The compose file mounts
#     each host path below /storage, hence --all-file-systems.
# mkdir -p keeps baobab usable (empty tree) if the bind mount is missing.
RUN mkdir -p /storage && \
    echo "#!/bin/sh" > /startapp.sh && \
    echo "exec baobab --all-file-systems /storage" >> /startapp.sh && \
    chmod +x /startapp.sh

# Set the name that appears on the browser tab
ENV APP_NAME="Baobab"