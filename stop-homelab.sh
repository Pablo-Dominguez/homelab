#!/bin/bash

# 1. Define the list of compose files in order
COMPOSE_FILES=(
  -f docker-compose.base.yml
  -f docker-compose.proxy.yml
  -f docker-compose.vpn.yml
  -f docker-compose.media.yml
  -f docker-compose.home.yml
  -f docker-compose.services.yml
  -f docker-compose.immich.yml
  -f docker-compose.nextcloud.yml
)

# 2. Take the stack down. --remove-orphans also removes containers whose
#    service no longer exists in the split compose files, which `down` alone
#    leaves running.
echo "Stopping homelab..."
docker compose "${COMPOSE_FILES[@]}" down --remove-orphans