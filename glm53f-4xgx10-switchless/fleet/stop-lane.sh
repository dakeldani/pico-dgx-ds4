#!/usr/bin/env bash
# Stop the glm53f lane: the frontend first (so no request is left mid-flight), then ranks 3..0, then the vision
# sidecar. Stops only this lane's own processes by exact name; never touches another lane.
set -uo pipefail
WORKERS=(dakeldani@192.168.50.128 dakeldani@192.168.50.34 dakeldani@192.168.50.150)  # rank 1,2,3
LOG_DIR=${LOG_DIR:-$HOME/glm53f-lane}
ENGINE_SOCK=${ENGINE_SOCK:-/tmp/glm53f-engine.sock}
ADMIN_SOCK=${ADMIN_SOCK:-/tmp/glm53f-admin.sock}

echo "[1/3] frontend + vision on rank 0"
pkill -x glm53ffront 2>/dev/null && echo "  glm53ffront stopped" || echo "  glm53ffront not running"
pkill -f "tools/vision/vision_encoder.py" 2>/dev/null && echo "  vision sidecar stopped" || echo "  vision sidecar not running"
sleep 3
echo "[2/3] ranks 3..1"
for w in "${WORKERS[@]}"; do
  ssh -o BatchMode=yes "$w" "pkill -x glm53f_rank 2>/dev/null && echo '  rank stopped on \$(hostname -s)' || echo '  rank not running on \$(hostname -s)'"
done
echo "[3/3] rank 0"
pkill -x glm53f_rank 2>/dev/null && echo "  rank 0 stopped" || echo "  rank 0 not running"
rm -f "$ENGINE_SOCK" "$ADMIN_SOCK"
echo "[ok] glm53f lane stopped"
