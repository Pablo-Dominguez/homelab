FROM tsaridas/stremio-docker:latest

USER root

# 1. Force the repositories to a specific STABLE version (3.20)
# This prevents the 'symbol not found' mismatch between apps and libraries
RUN echo "https://dl-cdn.alpinelinux.org/alpine/v3.20/main" > /etc/apk/repositories && \
    echo "https://dl-cdn.alpinelinux.org/alpine/v3.20/community" >> /etc/apk/repositories

# 2. Upgrade the entire system first to fix the 'Relocating' errors
# Then install the specific drivers and ffmpeg
RUN apk update && \
    apk upgrade --available && \
    apk add --no-cache \
    mesa-va-gallium \
    mesa-dri-gallium \
    libva-utils \
    libva \
    ffmpeg \
    libhwy

# 3. Standard Stremio Hardware variables
ENV LIBVA_DRIVER_NAME=radeonsi
ENV DRI_NAME=renderD128
ENV XDG_RUNTIME_DIR=/tmp

# Clear Stremio's hardware probe cache
RUN rm -rf /root/.stremio-server/stremio-cache