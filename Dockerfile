FROM tsaridas/stremio-docker:latest

USER root

# Directly add the Edge Community repository (where libva-utils lives)
# Then update and install the drivers
RUN echo "http://dl-cdn.alpinelinux.org/alpine/edge/main" >> /etc/apk/repositories && \
    echo "http://dl-cdn.alpinelinux.org/alpine/edge/community" >> /etc/apk/repositories 

# 2. PERFORM FULL DISTRIBUTION UPGRADE (Critical Step)
#    This updates libdrm, musl, and libgcc to match the new drivers.
RUN apk update && \
    apk upgrade --available --no-cache

RUN apk update && \
    # 2. Install Drivers and the Fresh FFmpeg
    apk add --no-cache \
    libva-utils \
    mesa-va-gallium \
    mesa-vdpau-gallium \
    mesa-dri-gallium \
    ffmpeg

# 2. THE FIX: Force Stremio to listen on 0.0.0.0
# Force AMD Driver variables
ENV LIBVA_DRIVER_NAME=radeonsi
ENV DRI_NAME=renderD128
