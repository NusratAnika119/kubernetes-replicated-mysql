#!/usr/bin/env bash
# Deletes the whole kind cluster, with all data in it. .env is kept.
#
#   ./scripts/down.sh   (or: make down)
set -euo pipefail
kind delete cluster --name mysql-lab
