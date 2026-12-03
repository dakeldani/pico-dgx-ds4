#!/usr/bin/env bash
# glm53f lane runner for our switched mesh (barako CRS804) — built 2026-12-02 for polgas.local's fleet.
# The recipe ships no launcher for a switched mesh (only the switchless-ring example), so this is ours:
#   rank 0 on this box (polgas): glm53f_rank + glm53ffront serve on 127.0.0.1:9000 + 192.168.50.210:9000 + the vision sidecar
#   ranks 1..3 over ssh (tomas, dagul, bab): glm53f_rank only
# Idempotent: no-op when the lane is already serving. DRY_RUN=1 prints the plan and runs ring_test only.
# The lane binds :9000, the port every serving lane on this fleet uses — it refuses to start when another
# lane holds it (the GLM ablit lane and the pico lane both live there), and never stops anything itself.
set -uo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
REPO=$(cd "$HERE/.." && pwd)
FLEET=${FLEET:-$HERE/fleet.conf}
DRY_RUN=${DRY_RUN:-0}
PORT=${PORT:-9000}
MODEL_NAME=${MODEL_NAME:-glm53f}
# Vision sidecar: needs the visual.* weights + config.json + processor_config.json on rank 0. We export them from
# the checkpoint's shards as ONE vision.safetensors (1.05 GiB BF16, 347 tensors, strict-load verified) on polgas —
# no 191G checkpoint restore needed. Default VISION=1 when that file is present.
VISION_DIR=${VISION_DIR:-/home/dakeldani/models/glm53f-vision}
VISION_PY=${VISION_PY:-$( [[ -x $HOME/venvs/glm53f-vision/bin/python ]] && echo "$HOME/venvs/glm53f-vision/bin/python" || echo python3 )}
VISION=${VISION:-$( [[ -f $VISION_DIR/vision.safetensors ]] && echo 1 || echo 0 )}
VISION_PORT=${VISION_PORT:-18950}
ENGINE_SOCK=${ENGINE_SOCK:-/tmp/glm53f-engine.sock}
ADMIN_SOCK=${ADMIN_SOCK:-/tmp/glm53f-admin.sock}
TABLE_FILE=${TABLE_FILE:-$HOME/glm53f-lane/sessions.json}
LOG_DIR=${LOG_DIR:-$HOME/glm53f-lane}
# The frontend tokenises; its compiled default (/srv/spark-llm/.../tokenizer.json) does not exist on this
# box, so point --tokenizer at the served checkpoint's own tokenizer (copied here, hash-verified).
TOKENIZER=${TOKENIZER:-$HOME/models/glm53f-glw/tokenizer.json}
# glm53ffront serve() refuses an unspecified address (0.0.0.0): listen on loopback and on the LAN address
# the gateway's extra_hosts pin reaches.
LAN_IP=${LAN_IP:-192.168.50.210}
RANK_BIN=${RANK_BIN:-$REPO/engine/build/server/glm53f_rank}
FRONT_BIN=${FRONT_BIN:-$REPO/frontend/target/release/glm53ffront}
RING_TEST=${RING_TEST:-$REPO/engine/build/comm/ring_test}
WEIGHTS_DIR=${WEIGHTS_DIR:-/home/dakeldani/models/glm53f-glw}
WORKER_RANK_BIN=${WORKER_RANK_BIN:-/home/dakeldani/glm53f_rank}   # staged on the workers (no clone there)
WORKER_FLEET=${WORKER_FLEET:-/home/dakeldani/glm53f-lane/fleet.conf}
WORKERS=(dakeldani@192.168.50.128 dakeldani@192.168.50.34 dakeldani@192.168.50.150)  # rank 1,2,3

die() { echo "[E] $*" >&2; exit 1; }

[[ -f $FLEET ]] || die "no fleet file $FLEET"
[[ -x $RANK_BIN ]] || die "no engine binary $RANK_BIN (cmake --build engine/build)"
[[ -x $FRONT_BIN ]] || die "no frontend binary $FRONT_BIN (cargo build --release --manifest-path frontend/Cargo.toml)"
[[ -f $TOKENIZER ]] || die "no tokenizer at $TOKENIZER — the frontend tokenises; copy the checkpoint's tokenizer.json there"
if [[ $VISION == 1 ]]; then
  [[ -f $VISION_DIR/vision.safetensors ]] || die "VISION=1 but no $VISION_DIR/vision.safetensors (export it from the checkpoint's model.visual.* shards)"
  [[ -f $VISION_DIR/config.json ]] || die "VISION=1 but no $VISION_DIR/config.json (the sidecar reads vision_config from it)"
  "$VISION_PY" -c "from transformers.models.glm5_next.modeling_glm5_next import Glm5NextVisionModel" 2>/dev/null \
    || die "VISION=1 but $VISION_PY has no transformers with glm5_next (venv: ~/venvs/glm53f-vision)"
fi

# --- :9000 guard: never fight another lane for the port --------------------------------------------------------------
if holder=$(ss -ltnpH "sport = :$PORT" 2>/dev/null | head -1) && [[ -n $holder ]]; then
  echo "[E] port $PORT is already held: $holder" >&2
  echo "[E] another lane is serving there (GLM ablit / pico). Stop it first — this script never stops a lane." >&2
  exit 1
fi

# --- already serving? no-op -------------------------------------------------------------------------------------------
if pgrep -x glm53ffront >/dev/null || pgrep -x glm53f_rank >/dev/null; then
  echo "[i] the glm53f lane is already running (glm53f_rank/glm53ffront); nothing to do."
  exit 0
fi

plan() {
  cat <<EOF
glm53f lane plan (fleet: $FLEET)
  rank 0  polgas  $RANK_BIN --fleet $FLEET --rank 0 --dir $WEIGHTS_DIR --dense w4 --dflash2 --name $MODEL_NAME --socket $ENGINE_SOCK
  workers        $WORKER_RANK_BIN (staged) + $WORKER_FLEET
  rank 1  tomas   (same over ssh)
  rank 2  dagul   (same over ssh)
  rank 3  bab     (same over ssh)
  front   glm53ffront serve --listen 127.0.0.1:$PORT --listen $LAN_IP:$PORT --engine-socket $ENGINE_SOCK --model-name $MODEL_NAME --admin-socket $ADMIN_SOCK --tokenizer $TOKENIZER
  vision  $( [[ $VISION == 1 ]] && echo "tools/vision/vision_encoder.py on 127.0.0.1:$VISION_PORT (model $VISION_DIR, py $VISION_PY)" || echo "off (VISION=0)" )
  logs    $LOG_DIR/rank{0..3}.log, front.log, vision.log
EOF
}

# --- ring_test first: RingBus over a switched mesh is untested; fail loudly, never half-serve -------------------------
ring_test() {
  echo "[i] ring_test across all four boxes (RingBus over the switch is untested — this is the gate)"
  # ring_test binds TCP :18620 on each rank's ring-link address (engine/comm/ring.h: port = 18620, not a CLI
  # option). A serving lane's engine owns that port on the same addresses, so the gate CANNOT run beside a live
  # lane — it is a window action, like the lane start itself. Say so instead of dumping core on bind().
  if holder=$(ss -ltnpH "sport = :18620" 2>/dev/null | head -1) && [[ -n $holder ]]; then
    echo "[E] TCP :18620 is held: $holder" >&2
    die "ring_test needs :18620 free on the ring-link addresses; a serving lane's engine holds it — run the gate in the lane window"
  fi
  mkdir -p "$LOG_DIR"
  local r=1 w
  for w in "${WORKERS[@]}"; do
    ssh -o BatchMode=yes "$w" "mkdir -p $(dirname "$WORKER_FLEET") $LOG_DIR" || die "cannot prepare $w"
    scp -q -o BatchMode=yes "$RING_TEST" "$w:/home/dakeldani/ring_test"
    scp -q -o BatchMode=yes "$FLEET" "$w:$WORKER_FLEET"
    ssh -o BatchMode=yes "$w" "setsid nohup /home/dakeldani/ring_test --fleet $WORKER_FLEET --rank $r correct integrity latency > $LOG_DIR/ring_test.$r.log 2>&1 < /dev/null &" 
    r=$((r + 1))
  done
  sleep 3
  "$RING_TEST" --fleet "$FLEET" --rank 0 correct integrity latency 2>&1 | tee "$LOG_DIR/ring_test.0.log"
  local rc=${PIPESTATUS[0]}
  sleep 2
  for r in 1 2 3; do
    echo "--- ring_test rank $r: $(ssh -o BatchMode=yes "${WORKERS[$((r-1))]}" "tail -n 2 $LOG_DIR/ring_test.$r.log" 2>&1 | tail -1)"
  done
  [[ $rc == 0 ]] || die "ring_test failed (rc=$rc) — the ring does not work over our mesh; not starting the lane."
}

if [[ $DRY_RUN == 1 ]]; then
  plan
  echo
  ring_test
  echo "[i] DRY_RUN: plan printed, ring_test done. Nothing started."
  exit 0
fi

# --- start ------------------------------------------------------------------------------------------------------------
mkdir -p "$LOG_DIR"
echo "[1/3] rank 0 on $(hostname -s)"
setsid nohup "$RANK_BIN" --fleet "$FLEET" --rank 0 --dir "$WEIGHTS_DIR" --dense w4 --dflash2 \
  --name "$MODEL_NAME" --socket "$ENGINE_SOCK" > "$LOG_DIR/rank0.log" 2>&1 < /dev/null &
echo "[2/3] ranks 1-3 over ssh"
r=1
for w in "${WORKERS[@]}"; do
  ssh -o BatchMode=yes "$w" "mkdir -p $(dirname $WORKER_FLEET)" && scp -q -o BatchMode=yes "$FLEET" "$w:$WORKER_FLEET"
  ssh -o BatchMode=yes "$w" "setsid nohup $WORKER_RANK_BIN --fleet $WORKER_FLEET --rank $r --dir $WEIGHTS_DIR --dense w4 --dflash2 --name $MODEL_NAME --socket $ENGINE_SOCK > $LOG_DIR/rank$r.log 2>&1 < /dev/null &"
  r=$((r + 1))
done
# rank 0 listens once all four ranks have loaded and agreed
for i in $(seq 1 240); do
  grep -qiE "listening|ready|serving" "$LOG_DIR/rank0.log" 2>/dev/null && break
  pgrep -x glm53f_rank >/dev/null || die "rank 0 exited during load — see $LOG_DIR/rank0.log"
  sleep 5
done
[[ -S $ENGINE_SOCK ]] || die "engine socket $ENGINE_SOCK did not appear — see $LOG_DIR/rank0.log"
echo "[3/3] frontend on :$PORT"
setsid nohup "$FRONT_BIN" serve --listen "127.0.0.1:$PORT" --listen "$LAN_IP:$PORT" --engine-socket "$ENGINE_SOCK" \
  --model-name "$MODEL_NAME" --admin-socket "$ADMIN_SOCK" --table-file "$TABLE_FILE" --tokenizer "$TOKENIZER" \
  > "$LOG_DIR/front.log" 2>&1 < /dev/null &
if [[ $VISION == 1 ]]; then
  setsid nohup "$VISION_PY" "$REPO/tools/vision/vision_encoder.py" --model "$VISION_DIR" --host 127.0.0.1 \
    --port "$VISION_PORT" --max-images 100 > "$LOG_DIR/vision.log" 2>&1 < /dev/null &
fi
for i in $(seq 1 60); do
  curl -fsS --max-time 3 "http://127.0.0.1:$PORT/health" >/dev/null 2>&1 && { echo "[ok] glm53f is serving on :$PORT"; exit 0; }
  sleep 5
done
die "frontend did not answer /health on :$PORT within 300 s — see $LOG_DIR/front.log"
