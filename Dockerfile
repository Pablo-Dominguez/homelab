FROM tsaridas/stremio-docker:latest

USER root

# Directly add the Edge Community repository (where libva-utils lives)
# Then update and install the drivers
RUN echo "http://dl-cdn.alpinelinux.org/alpine/edge/community" >> /etc/apk/repositories && \
    apk update && \
    apk add --no-cache libva-utils mesa-va-gallium

# Force AMD Driver variables
ENV LIBVA_DRIVER_NAME=radeonsi
ENV DRI_NAME=renderD128
