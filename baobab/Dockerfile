# Use a pre-built Alpine Web-GUI base
FROM jlesage/baseimage-gui:alpine-3.19-v4.6.4

# Install baobab, icons, and standard fonts so text actually renders
RUN apk add --no-cache baobab adwaita-icon-theme ttf-dejavu font-noto

# CRITICAL FIX: Force GTK4 to use software rendering instead of hardware GPU
ENV GSK_RENDERER=cairo
ENV GDK_BACKEND=x11

# Tell the container to launch Baobab when it starts
RUN echo "#!/bin/sh" > /startapp.sh && \
    echo "exec baobab" >> /startapp.sh && \
    chmod +x /startapp.sh

# Set the name that appears on the browser tab
ENV APP_NAME="Baobab"