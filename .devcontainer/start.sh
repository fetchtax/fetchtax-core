#!/usr/bin/env bash
# GitHub Codespaces (and any dev container tool) runs the self-hosting
# quickstart (quickstart/README.md) in the cloud, so trying fetchtax needs
# only a browser. devcontainer.json (plain JSON, so no comments there) runs
# Docker inside the container (docker-in-docker, about 4 GB of memory and
# 10 GB of disk for Supabase's stack) and forwards the console's port 3000.
#
# This script starts the quickstart whenever the container starts. The
# output goes to the codespace's creation log and to
# /tmp/fetchtax-quickstart.log.
set -euo pipefail
cd "$(dirname "$0")/.."
# The docker-in-docker daemon starts with the container; wait for it.
for _ in $(seq 1 60); do
  docker info >/dev/null 2>&1 && break
  sleep 2
done
./quickstart/install.sh 2>&1 | tee /tmp/fetchtax-quickstart.log
