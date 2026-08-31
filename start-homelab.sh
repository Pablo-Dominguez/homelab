#!/bin/bash
# Script to start the full homelab setup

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

# 2. Merge all files into a single backup file
echo "Merging compose files into docker-compose.full.yml..."
docker compose "${COMPOSE_FILES[@]}" config --no-interpolate > docker-compose.full.yml

# 3. Start the homelab
echo "Starting homelab..."
docker compose "${COMPOSE_FILES[@]}" up -d

echo "Homelab started and docker-compose.full.yml created successfully!"