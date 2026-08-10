#!/usr/bin/env bash
# A/B the TextureMesh candidate-view truncation on a fixed mesh.
#
# Each variant only differs by --max-candidate-views, so the mesh, images and
# every other option stay identical across runs. Requires scene_dense.mvs and
# scene_mesh.ply to already exist in the run directory.
#
# Usage: scripts/ab_texture_truncation.sh [run-dir] [max-candidate-views...]
set -euo pipefail

RUN_DIR="${1:-/workspace/outputs/data-ext4}"
shift || true
OPENMVS_DIR="$RUN_DIR/openmvs"
BIN="/workspace/build/third_party/openmvs/bin/TextureMesh"
LOG_DIR="$RUN_DIR/trunc-ab"

# 0 = keep all candidates (OpenMVS upstream behaviour), 8 = project default
VARIANTS=("$@")
if [[ ${#VARIANTS[@]} -eq 0 ]]; then
  VARIANTS=(0 8)
fi

mkdir -p "$LOG_DIR"

for maxViews in "${VARIANTS[@]}"; do
  name="cand$maxViews"
  echo "=== --max-candidate-views $maxViews ==="
  start=$SECONDS
  "$BIN" \
    "$OPENMVS_DIR/scene_dense.mvs" \
    --working-folder "$OPENMVS_DIR" \
    --mesh-file scene_mesh.ply \
    --output-file "scene_texture_$name.ply" \
    --max-candidate-views "$maxViews" \
    --max-threads 12 \
    --cuda-device 0 \
    --archive-type 1 \
    --verbosity 3 \
    --patch-packing-heuristic 100 \
    --global-seam-leveling 0 \
    --local-seam-leveling 0 \
    >"$LOG_DIR/$name.log" 2>&1
  echo "wall_seconds_total: $((SECONDS-start))" | tee -a "$LOG_DIR/$name.log"
  # keep the interesting lines handy while the sweep runs
  grep -E "Candidate views|Selected view quality|Label seam edges|Assigning the best view|Generating texture atlas|Mesh texturing completed" \
    "$LOG_DIR/$name.log" || true
  echo
done

echo "logs written to $LOG_DIR"
