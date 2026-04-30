#!/bin/bash
# Script to stop the full homelab setup
docker compose \
  -f docker-compose.base.yml \
  -f docker-compose.proxy.yml \
  -f docker-compose.vpn.yml \
  -f docker-compose.media.yml \
  -f docker-compose.home.yml \
  down