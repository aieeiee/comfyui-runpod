#!/usr/bin/env bash
# Idempotent Crew Mentor setup for a RunPod pod.
#
# ORDER MATTERS (2026-12-23 failure): the base image's start.sh first
# extracts/syncs the baked ComfyUI bundle into /workspace/runpod-slim
# ("preinstall" extraction; first boot copies to ComfyUI.incomplete and
# renames it, upgrades rsync --delete). Anything this script creates in
# ComfyUI/custom_nodes BEFORE that finishes is wiped by the extraction,
# and creating ComfyUI/ ourselves makes start.sh skip its first-time
# copy entirely. So: wait for extraction, THEN symlink piFlow, THEN
# make sure ComfyUI (re)starts with the symlink in place, THEN verify
# the pi-Flow nodes are actually registered. Verification failure is a
# hard error, not a warning.
#
# Ports: 8188 is the base image's password proxy (unauthenticated
# requests get 401); ComfyUI itself listens on 127.0.0.1:18188. All
# health/node checks and any restart here use the internal port.
set -euo pipefail

GLOBAL="${GLOBAL_VOLUME:-/workspace-global}"
COMFYUI_DIR="${COMFYUI_DIR:-/workspace/runpod-slim/ComfyUI}"
BAKED_DIR="${BAKED_COMFYUI_DIR:-/opt/comfyui-baked}"
PIFLOW_SRC="${PIFLOW_SRC:-/opt/crew-mentor/custom_nodes/ComfyUI-piFlow}"
INTERNAL_PORT="${COMFYUI_INTERNAL_PORT:-18188}"
EXTRACT_WAIT_SECONDS="${EXTRACT_WAIT_SECONDS:-600}"
BACKEND_WAIT_SECONDS="${BACKEND_WAIT_SECONDS:-600}"
START_WAIT_SECONDS="${START_WAIT_SECONDS:-300}"
BACKEND="http://127.0.0.1:$INTERNAL_PORT"

# Single instance + status markers: entrypoint launches setup on every
# boot, and a manual crew-mentor-setup.sh run must not race it
# (duplicate backend restarts / manifest-style overwrites). A second
# invocation exits 0 immediately; progress is inspectable via markers.
SETUP_LOCK="${CREW_MENTOR_SETUP_LOCK:-/tmp/crew-mentor-setup.lock}"
SETUP_STATUS="${CREW_MENTOR_SETUP_STATUS:-/tmp/crew-mentor-setup.status}"
exec 9>"$SETUP_LOCK"
if ! flock -n 9; then
  echo "[setup] another setup instance is running; exiting"
  exit 0
fi
echo "running $(date -Is)" > "$SETUP_STATUS"
trap 'rc=$?; if [ "$rc" -eq 0 ]; then echo "done $(date -Is)" > "$SETUP_STATUS"; else echo "failed rc=$rc $(date -Is)" > "$SETUP_STATUS"; fi' EXIT

# Preload set selection (2026-12-24): preloading every model (73GB)
# from the global network volume while the first job cold-loads the
# same volume caused a 37m38s first clip; warm clips take ~3m38s.
# Preload itself is the IO-contention source, so the default is
# NO preload: the first job reads its models directly, with nothing
# else competing for volume IO. Opt in per pod only when the set is
# known up front and the first job can wait for preload to finish:
#   none   no preload                [default]
#   clip   H3 video set (5 models)
#   anchor Qwen Image Edit set (4 models)
#   all    both sets (9 models; slow first job, no cold switch later)
# Aliases h3=clip and edit=anchor keep older templates working.
# Trade-off: switching job type later cold-loads the other set once.
PRELOAD_STATUS="${CREW_MENTOR_PRELOAD_STATUS:-/tmp/crew-mentor-preload.status}"
case "${CREW_MENTOR_PRELOAD:-none}" in
  clip|h3)     PRELOAD_SET="clip" ;;
  anchor|edit) PRELOAD_SET="anchor" ;;
  all)         PRELOAD_SET="all" ;;
  none)        PRELOAD_SET="none" ;;
  *)
    echo "[setup] ERROR CREW_MENTOR_PRELOAD='${CREW_MENTOR_PRELOAD}' invalid; use clip|anchor|all|none" >&2
    echo "failed set=invalid $(date -Is)" > "$PRELOAD_STATUS"
    exit 1 ;;
esac
# Separate from setup status from the very start, so a stale "done"
# from a previous boot can never be mistaken for this boot's preload.
# Before submitting the first job, wait for this file to say done
# (or skipped); setup done alone does NOT mean preload finished.
echo "pending set=$PRELOAD_SET $(date -Is)" > "$PRELOAD_STATUS"
echo "[setup] preload set=$PRELOAD_SET (status: $PRELOAD_STATUS)"

# Local-disk model copy (2026-12-24 warm-speed fix): reading models
# directly from the global network volume (geesefs) makes every job
# cold-load (~35min) because dynamic VRAM paging unloads models
# between jobs and small random reads on geesefs collapse to
# ~13MB/s. Sequential copy to the pod-local NVMe (/workspace) is
# fast (~3.5-5min for 35GB) and reloads from local disk take tens
# of seconds. CREW_MENTOR_LOCAL_COPY: clip|anchor|all|none
# (default clip). Status file gates the feeder: no queue submission
# before copy completes. A copy of the status also lands in the
# output dir so the external feeder can read it via /view.
LOCAL_COPY_STATUS="${CREW_MENTOR_LOCAL_COPY_STATUS:-/tmp/crew-mentor-local-copy.status}"
LOCAL_MODELS_DIR="${CREW_MENTOR_LOCAL_MODELS_DIR:-/workspace/models-local}"
case "${CREW_MENTOR_LOCAL_COPY:-clip}" in
  clip|h3)     LOCAL_COPY_SET="clip" ;;
  anchor|edit) LOCAL_COPY_SET="anchor" ;;
  all)         LOCAL_COPY_SET="all" ;;
  none)        LOCAL_COPY_SET="none" ;;
  *)
    echo "[setup] ERROR CREW_MENTOR_LOCAL_COPY='${CREW_MENTOR_LOCAL_COPY}' invalid; use clip|anchor|all|none" >&2
    echo "failed set=invalid $(date -Is)" > "$LOCAL_COPY_STATUS"
    exit 1 ;;
esac
echo "pending set=$LOCAL_COPY_SET $(date -Is)" > "$LOCAL_COPY_STATUS"
echo "[setup] local copy set=$LOCAL_COPY_SET dest=$LOCAL_MODELS_DIR (status: $LOCAL_COPY_STATUS)"

# VRAM mode validation (default normal; see OOM audit note at
# vram_arg_wanted). Fail fast on a typo instead of silently
# falling back, so the pod env is exactly what was intended.
case "${CREW_MENTOR_VRAM_MODE:-normal}" in
  normal|highvram|gpuonly|lowvram|novram)
    VRAM_MODE="${CREW_MENTOR_VRAM_MODE:-normal}" ;;
  *)
    echo "[setup] ERROR CREW_MENTOR_VRAM_MODE='${CREW_MENTOR_VRAM_MODE}' invalid; use normal|highvram|gpuonly|lowvram|novram" >&2
    exit 1 ;;
esac
echo "[setup] vram mode=$VRAM_MODE (normal = no flag, dynamic VRAM on, OOM-safe default)"

echo "[setup] global=$GLOBAL comfyui=$COMFYUI_DIR backend=$BACKEND"
# Base image refuses to start ComfyUI without COMFYUI_PASSWORD (>=12
# chars). Set it in the RunPod template environment, never in git.
if [ -z "${COMFYUI_PASSWORD:-}" ] || [ "${#COMFYUI_PASSWORD}" -lt 12 ]; then
  echo "[setup] WARNING COMFYUI_PASSWORD unset or <12 chars: ComfyUI will not start."
  echo "[setup] ACTION: in RunPod > Edit Pod/Template > Environment Variables,"
  echo "[setup]   add COMFYUI_PASSWORD with a password YOU choose (>=12 chars),"
  echo "[setup]   save, and restart the pod. The same value is the login for"
  echo "[setup]   both ComfyUI (8188) and Jupyter (8888) - write it down;"
  echo "[setup]   setup never generates one, so nobody else knows it."
  # Fail fast (2026-12-24 audit): continuing would preload tens of GB and
  # even start a backend on 18188, but the 8188 auth proxy / Jupyter login
  # would still be unusable - billed time with no usable UI.
  echo "[setup] ERROR aborting setup until COMFYUI_PASSWORD is set" >&2
  exit 1
else
  echo "[setup] COMFYUI_PASSWORD set (len=${#COMFYUI_PASSWORD}); use that same"
  echo "[setup]   value to log in to ComfyUI (8188) and Jupyter (8888)."
fi

# --- 1. Wait for the base image's preinstall extraction to finish ---
# Done means: core files present, no staging dir left, and the bundle
# manifest matches the baked one (an upgrade writes it only at the end).
extraction_done() {
  [ -f "$COMFYUI_DIR/main.py" ] \
    && [ -d "$COMFYUI_DIR/comfy" ] \
    && [ -d "$COMFYUI_DIR/custom_nodes" ] \
    && [ ! -d "${COMFYUI_DIR}.incomplete" ] || return 1
  if [ -f "$BAKED_DIR/.runpod-bundle-version" ] \
     && [ -f "$COMFYUI_DIR/.runpod-bundle-version" ]; then
    cmp -s "$BAKED_DIR/.runpod-bundle-version" \
           "$COMFYUI_DIR/.runpod-bundle-version" || return 1
  fi
  return 0
}
waited=0
until extraction_done; do
  if [ "$waited" -ge "$EXTRACT_WAIT_SECONDS" ]; then
    echo "[setup] ERROR preinstall extraction not finished after ${EXTRACT_WAIT_SECONDS}s" >&2
    echo "[setup] $COMFYUI_DIR contents:" >&2
    ls -la "$COMFYUI_DIR" >&2 2>/dev/null || echo "[setup] (does not exist)" >&2
    exit 1
  fi
  if [ $((waited % 60)) -eq 0 ]; then
    echo "[setup] waiting for preinstall extraction (${waited}s)..."
  fi
  sleep 5
  waited=$((waited + 5))
done
echo "[setup] preinstall extraction done (${waited}s)"

# --- 2. piFlow symlink, only now that custom_nodes is final ---
if [ ! -d "$PIFLOW_SRC" ]; then
  echo "[setup] ERROR piFlow source missing: $PIFLOW_SRC" >&2
  exit 1
fi
PIFLOW_LINK="$COMFYUI_DIR/custom_nodes/ComfyUI-piFlow"
if [ -e "$PIFLOW_LINK" ] && [ ! -L "$PIFLOW_LINK" ]; then
  # A real directory (e.g. manual clone): keep it aside, never delete.
  aside="${PIFLOW_LINK}.aside.$(date +%Y%m%d%H%M%S)"
  echo "[setup] moving existing real dir aside: $aside"
  mv "$PIFLOW_LINK" "$aside"
fi
ln -sfn "$PIFLOW_SRC" "$PIFLOW_LINK"
[ -d "$PIFLOW_LINK" ] || { echo "[setup] ERROR piFlow symlink broken: $PIFLOW_LINK" >&2; exit 1; }
echo "[setup] piFlow symlinked into $COMFYUI_DIR/custom_nodes"

if [ ! -d "$GLOBAL" ]; then
  echo "[setup] ERROR global volume not mounted: $GLOBAL does not exist" >&2
  echo "[setup] ACTION: attach model-storage-global at /workspace-global and restart" >&2
  exit 1
fi
mkdir -p "$GLOBAL/crew-mentor/anchors" "$GLOBAL/crew-mentor/clips" \
         "$GLOBAL/crew-mentor/preinstall" "$GLOBAL/crew-mentor/workflows"

# Locate the models tree on the global volume (layout may vary).
# /models bug (2026-12-23): a stale extra_model_paths.yaml on the volume
# had "base_path: /models", which does not exist in the pod (volume is
# mounted at /workspace-global), so every loader came up empty. Detect
# the real tree by a required model file, rewrite every copy of
# extra_model_paths.yaml (ComfyUI dir AND volume copies the base image
# may restore from), and fail loudly instead of silently continuing.
REQUIRED_MODELS="
diffusion_models/minimax_h3_fl2va_pruned_int8_convrot.safetensors
loras/pi_h3_1_5_4step_dwd_adapter_int8_convrot.safetensors
text_encoders/qwen3vl_32b_minimax_h3_nvfp4_awq.safetensors
vae/minimax_h3_video_vae_int8_convrot.safetensors
vae/minimax_h3_audio_vae_fp32.safetensors
diffusion_models/qwen_image_edit_2511_fp8mixed.safetensors
loras/Qwen-Image-Edit-2511-Lightning-8steps-V1.0-bf16.safetensors
text_encoders/qwen_2.5_vl_7b_fp8_scaled.safetensors
vae/qwen_image_vae.safetensors
"
MODELS_SRC=""
for cand in "$GLOBAL/models" "$GLOBAL" "$GLOBAL/ComfyUI/models" \
            "$GLOBAL/runpod-slim/ComfyUI/models" "$GLOBAL/ComfyUI" \
            "$GLOBAL/runpod-slim/ComfyUI"; do
  if [ -f "$cand/diffusion_models/minimax_h3_fl2va_pruned_int8_convrot.safetensors" ] \
     || [ -f "$cand/diffusion_models/qwen_image_edit_2511_fp8mixed.safetensors" ]; then
    MODELS_SRC="$cand"; break
  fi
done
if [ -z "$MODELS_SRC" ]; then
  # Layout drift fallback: find a required file, derive the tree root.
  hit="$(find "$GLOBAL" -maxdepth 6 -path '*/diffusion_models/minimax_h3_fl2va_pruned_int8_convrot.safetensors' 2>/dev/null | head -1 || true)"
  [ -n "$hit" ] && MODELS_SRC="$(dirname "$(dirname "$hit")")"
fi
echo "[setup] models_src=${MODELS_SRC:-not-found}"
if [ -z "$MODELS_SRC" ]; then
  echo "[setup] ERROR no model tree under $GLOBAL (expected diffusion_models/*.safetensors)" >&2
  echo "[setup] $GLOBAL top level:" >&2
  ls -la "$GLOBAL" >&2 2>/dev/null || echo "[setup] (volume not mounted?)" >&2
  exit 1
fi
case "$MODELS_SRC" in
  /models|/models/*)
    echo "[setup] ERROR models_src resolved to stale /models path; volume must mount at $GLOBAL" >&2
    exit 1 ;;
esac
missing=0
for f in $REQUIRED_MODELS; do
  if [ -f "$MODELS_SRC/$f" ] && [ -s "$MODELS_SRC/$f" ]; then
    echo "[setup] model ok: $f ($(stat -c%s "$MODELS_SRC/$f" 2>/dev/null || echo '?') bytes)"
  else
    echo "[setup] ERROR model missing: $MODELS_SRC/$f" >&2
    missing=1
  fi
done
[ "$missing" -eq 0 ] || exit 1

# --- Local-disk copy of the selected model set (sequential only) ---
CLIP_MODELS_EARLY="
diffusion_models/minimax_h3_fl2va_pruned_int8_convrot.safetensors
loras/pi_h3_1_5_4step_dwd_adapter_int8_convrot.safetensors
text_encoders/qwen3vl_32b_minimax_h3_nvfp4_awq.safetensors
vae/minimax_h3_video_vae_int8_convrot.safetensors
vae/minimax_h3_audio_vae_fp32.safetensors"
ANCHOR_MODELS_EARLY="
diffusion_models/qwen_image_edit_2511_fp8mixed.safetensors
loras/Qwen-Image-Edit-2511-Lightning-8steps-V1.0-bf16.safetensors
text_encoders/qwen_2.5_vl_7b_fp8_scaled.safetensors
vae/qwen_image_vae.safetensors"
case "$LOCAL_COPY_SET" in
  clip)   local_copy_files="$CLIP_MODELS_EARLY" ;;
  anchor) local_copy_files="$ANCHOR_MODELS_EARLY" ;;
  all)    local_copy_files="$CLIP_MODELS_EARLY $ANCHOR_MODELS_EARLY" ;;
  none)   local_copy_files="" ;;
esac
MODELS_LOCAL_OK=0
if [ "$LOCAL_COPY_SET" = "none" ]; then
  echo "skipped set=none $(date -Is)" > "$LOCAL_COPY_STATUS"
  echo "[setup] local copy skipped (CREW_MENTOR_LOCAL_COPY=none)"
else
  echo "running set=$LOCAL_COPY_SET $(date -Is)" > "$LOCAL_COPY_STATUS"
  copy_start=$(date +%s)
  copy_bytes=0
  copy_failed=0
  # Disk space check: need set size + 2GB headroom on local disk.
  need_bytes=0
  for f in $local_copy_files; do
    sz="$(stat -c%s "$MODELS_SRC/$f" 2>/dev/null || echo 0)"
    dst="$LOCAL_MODELS_DIR/$f"
    if [ -f "$dst" ] && [ "$(stat -c%s "$dst" 2>/dev/null || echo 0)" = "$sz" ]; then
      continue
    fi
    need_bytes=$((need_bytes + sz))
  done
  mkdir -p "$LOCAL_MODELS_DIR"
  avail_kb="$(df -Pk "$LOCAL_MODELS_DIR" | awk 'NR==2{print $4}')"
  avail_bytes=$((avail_kb * 1024))
  echo "[setup] local copy need=$need_bytes avail=$avail_bytes dest=$LOCAL_MODELS_DIR"
  if [ "$avail_bytes" -lt $((need_bytes + 2147483648)) ]; then
    echo "[setup] ERROR local disk space insufficient for model copy; enlarge volume disk before start" >&2
    echo "failed set=$LOCAL_COPY_SET reason=disk_space $(date -Is)" > "$LOCAL_COPY_STATUS"
    exit 1
  fi
  for f in $local_copy_files; do
    src="$MODELS_SRC/$f"
    dst="$LOCAL_MODELS_DIR/$f"
    src_size="$(stat -c%s "$src")"
    if [ -f "$dst" ] && [ "$(stat -c%s "$dst" 2>/dev/null || echo 0)" = "$src_size" ]; then
      echo "[setup] local copy skip (same size): $f"
      copy_bytes=$((copy_bytes + src_size))
      continue
    fi
    mkdir -p "$(dirname "$dst")"
    echo "[setup] local copy: $f ($src_size bytes)"
    if ! cp "$src" "$dst.part"; then
      echo "[setup] ERROR local copy failed: $f" >&2
      copy_failed=1
      break
    fi
    dst_size="$(stat -c%s "$dst.part")"
    if [ "$dst_size" != "$src_size" ]; then
      echo "[setup] ERROR local copy size mismatch: $f src=$src_size dst=$dst_size" >&2
      rm -f "$dst.part"
      copy_failed=1
      break
    fi
    mv "$dst.part" "$dst"
    copy_bytes=$((copy_bytes + src_size))
  done
  copy_secs=$(( $(date +%s) - copy_start ))
  if [ "$copy_failed" -ne 0 ]; then
    echo "failed set=$LOCAL_COPY_SET $(date -Is)" > "$LOCAL_COPY_STATUS"
    exit 1
  fi
  MODELS_LOCAL_OK=1
  echo "done set=$LOCAL_COPY_SET $(date -Is) bytes=$copy_bytes secs=$copy_secs" > "$LOCAL_COPY_STATUS"
  echo "[setup] local copy done set=$LOCAL_COPY_SET bytes=$copy_bytes secs=$copy_secs"
fi
mkdir -p "$MODELS_SRC/checkpoints" "$MODELS_SRC/diffusion_models" \
         "$MODELS_SRC/text_encoders" "$MODELS_SRC/vae" "$MODELS_SRC/loras" \
         "$MODELS_SRC/model_patches" "$MODELS_SRC/clip_vision" \
         "$MODELS_SRC/controlnet" "$MODELS_SRC/embeddings" \
         "$MODELS_SRC/upscale_models"

PATHS_CHANGED=0
NEW_PATHS="$(mktemp)"
if [ "$MODELS_LOCAL_OK" = "1" ]; then
  # Local copy first (fast NVMe), global volume as fallback for the
  # set that was not copied.
  cat > "$NEW_PATHS" <<YAML
crew_mentor_local:
  base_path: $LOCAL_MODELS_DIR
  checkpoints: checkpoints
  diffusion_models: diffusion_models
  unet: diffusion_models
  text_encoders: text_encoders
  clip: text_encoders
  vae: vae
  loras: loras
  model_patches: model_patches
  clip_vision: clip_vision
  controlnet: controlnet
  embeddings: embeddings
  upscale_models: upscale_models
crew_mentor_global:
  base_path: $MODELS_SRC
YAML
else
  cat > "$NEW_PATHS" <<YAML
crew_mentor_global:
  base_path: $MODELS_SRC
YAML
fi
cat >> "$NEW_PATHS" <<YAML
  checkpoints: checkpoints
  diffusion_models: diffusion_models
  unet: diffusion_models
  text_encoders: text_encoders
  clip: text_encoders
  vae: vae
  loras: loras
  model_patches: model_patches
  clip_vision: clip_vision
  controlnet: controlnet
  embeddings: embeddings
  upscale_models: upscale_models
YAML
# Rewrite the ComfyUI copy plus any volume copy (the /models stale file
# lived on the volume; leaving it lets a later restore re-break paths).
for dest in "$COMFYUI_DIR/extra_model_paths.yaml" \
            "$GLOBAL/extra_model_paths.yaml" \
            "$GLOBAL/ComfyUI/extra_model_paths.yaml" \
            "$GLOBAL/runpod-slim/ComfyUI/extra_model_paths.yaml"; do
  [ -d "$(dirname "$dest")" ] || continue
  if [ "$dest" != "$COMFYUI_DIR/extra_model_paths.yaml" ] && [ ! -f "$dest" ]; then
    continue
  fi
  if ! cmp -s "$NEW_PATHS" "$dest" 2>/dev/null; then
    if [ -f "$dest" ] && grep -q 'base_path:[[:space:]]*/models' "$dest"; then
      echo "[setup] repairing stale base_path /models in $dest"
      cp -f "$dest" "$dest.bak-models-bug" 2>/dev/null || true
    fi
    cp "$NEW_PATHS" "$dest"
    PATHS_CHANGED=1
    echo "[setup] extra_model_paths.yaml written: $dest (base_path=$MODELS_SRC)"
  else
    echo "[setup] extra_model_paths.yaml unchanged: $dest"
  fi
done
rm -f "$NEW_PATHS"
if grep -Rqs 'base_path:[[:space:]]*/models' \
     "$COMFYUI_DIR/extra_model_paths.yaml" "$GLOBAL/extra_model_paths.yaml" 2>/dev/null; then
  echo "[setup] ERROR stale base_path /models still present after repair" >&2
  exit 1
fi

# Install I2I Edit workflow + keeper into the global volume so every
# pod shares the same recipe (idempotent overwrite of our own files).
if [ -d /opt/crew-mentor/workflows ]; then
  cp -f /opt/crew-mentor/workflows/*.json "$GLOBAL/crew-mentor/workflows/" 2>/dev/null || true
  mkdir -p "$GLOBAL/crew-mentor/keeper"
  cp -f /opt/crew-mentor/keeper/*.py "$GLOBAL/crew-mentor/keeper/" 2>/dev/null || true
  echo "[setup] I2I workflow + keeper installed to global"
  # Also install into ComfyUI's user workflows dir so they appear in the
  # ComfyUI workflow list (2026-12-23: files only in /opt + global volume
  # were invisible in the UI and the clip test could not run).
  USER_WF="$COMFYUI_DIR/user/default/workflows"
  mkdir -p "$USER_WF"
  cp -f /opt/crew-mentor/workflows/*.json "$USER_WF/"
  for wf in "$USER_WF"/*.json; do
    [ -f "$wf" ] && echo "[setup] workflow in ComfyUI list: $(basename "$wf")"
  done
fi

# Runnable workflow defaults: shipped workflows must run as-is for a
# smoke test (no __PLACEHOLDER__ values). Their LoadImage defaults are
# default_anchor.png (clip) and c591_mon_*.png (anchor refs); guarantee
# those files exist in ComfyUI input, preferring real anchors from the
# global volume and falling back to a generated 1280x992 gradient.
INPUT_DIR="$COMFYUI_DIR/input"
mkdir -p "$INPUT_DIR"
if [ ! -f "$INPUT_DIR/default_anchor.png" ]; then
  anchor_src=""
  for pat in 'warm_walk*.png' 'default_anchor.png' '*.png'; do
    anchor_src="$(find "$GLOBAL/crew-mentor/anchors" "$GLOBAL/anchors" \
      -maxdepth 3 -name "$pat" 2>/dev/null | head -1 || true)"
    [ -n "$anchor_src" ] && break
  done
  if [ -n "$anchor_src" ] && [ -f "$anchor_src" ]; then
    cp -f "$anchor_src" "$INPUT_DIR/default_anchor.png"
    echo "[setup] default_anchor.png from $anchor_src"
  else
    python3 - "$INPUT_DIR/default_anchor.png" <<'PYEOF'
import struct, sys, zlib
w, h = 1280, 992
rows = b"".join(
    b"\x00" + bytes((240, 240, 240)) * w for _ in range(h))
def chunk(tag, data):
    c = struct.pack(">I", len(data)) + tag + data
    return c + struct.pack(">I", zlib.crc32(tag + data) & 0xFFFFFFFF)
png = (b"\x89PNG\r\n\x1a\n"
       + chunk(b"IHDR", struct.pack(">IIBBBBB", w, h, 8, 2, 0, 0, 0))
       + chunk(b"IDAT", zlib.compress(rows))
       + chunk(b"IEND", b""))
open(sys.argv[1], "wb").write(png)
PYEOF
    echo "[setup] WARNING default_anchor.png is a blank gradient (no anchor on volume); smoke test only, identity will NOT match"
  fi
fi
for ref in c591_mon_duo_front.png c591_mon_face_seoyeon.png c591_mon_face_jun.png; do
  if [ ! -f "$INPUT_DIR/$ref" ]; then
    ref_src="$(find "$GLOBAL" -maxdepth 5 -name "$ref" 2>/dev/null | head -1 || true)"
    if [ -n "$ref_src" ] && [ -f "$ref_src" ]; then
      cp -f "$ref_src" "$INPUT_DIR/$ref"
    else
      cp -f "$INPUT_DIR/default_anchor.png" "$INPUT_DIR/$ref"
      echo "[setup] WARNING $ref not on volume; using default_anchor.png placeholder - anchor identity will NOT match"
    fi
    echo "[setup] workflow default input ready: $ref"
  fi
done

# Output persistence (2026-12-24 audit): ComfyUI writes to
# $COMFYUI_DIR/output on the pod-local disk, which dies on Terminate.
# Link it to the global volume so clips survive; preserve existing files.
OUTPUT_DIR="$COMFYUI_DIR/output"
GLOBAL_OUTPUT="$GLOBAL/crew-mentor/output"
mkdir -p "$GLOBAL_OUTPUT"
if [ -L "$OUTPUT_DIR" ]; then
  echo "[setup] output already symlinked: $(readlink "$OUTPUT_DIR")"
elif [ -d "$OUTPUT_DIR" ]; then
  cp -an "$OUTPUT_DIR"/. "$GLOBAL_OUTPUT"/ 2>/dev/null || true
  mv "$OUTPUT_DIR" "${OUTPUT_DIR}.local-aside.$(date +%Y%m%d%H%M%S)"
  ln -s "$GLOBAL_OUTPUT" "$OUTPUT_DIR"
  echo "[setup] output symlinked to $GLOBAL_OUTPUT (existing files preserved)"
else
  ln -s "$GLOBAL_OUTPUT" "$OUTPUT_DIR"
  echo "[setup] output symlinked to $GLOBAL_OUTPUT"
fi

# Publish local-copy status where the external feeder can read it
# (output dir is on the global volume, served via /view). Feeder
# must not submit before this says done/skipped for this boot.
cp -f "$LOCAL_COPY_STATUS" "$GLOBAL_OUTPUT/local_copy_status.txt" 2>/dev/null || true
echo "[setup] local copy status published: $(cat "$LOCAL_COPY_STATUS")"

# RAM preload is deferred to after node/model verification (see below):
# preloading first delayed the ready signal by the full model read and
# page-cache eviction made preloading all 9 models futile when they do
# not fit in RAM.

# --- 3. ComfyUI up, with piFlow loaded; verify nodes after startup ---
backend_up() { curl -sf --max-time 5 "$BACKEND/system_stats" > /dev/null 2>&1; }

# Node check against the internal port. object_info keys are class
# names; display names appear inside too, accept either spelling.
nodes_ok() {
  local info
  info="$(curl -sf --max-time 30 "$BACKEND/object_info" 2>/dev/null)" || return 1
  # Registered class names contain spaces (2026-12-24 audit: checking
  # "LoadLakonLabAdapter"/"DWDDecode" never matches object_info keys
  # "Load LakonLab Adapter"/"DWD Decode", so setup restarted the backend
  # and exited failed even with piFlow correctly loaded).
  local node
  for node in "Load LakonLab Adapter" "pi-Flow Scheduler" "DWD Decode" \
              "MiniMaxH3ImageToVideo" "MiniMaxH3SigmaShift" \
              "TextEncodeQwenImageEditPlus" "CreateVideo" "SaveVideo"; do
    case "$info" in
      *"\"$node\""*) echo "[setup] node ok: $node" ;;
      *) echo "[setup] node missing: $node"; return 1 ;;
    esac
  done
  # Model filenames must appear in loader options: file existence alone
  # does not prove extra_model_paths.yaml was loaded by this backend.
  local f base
  for f in $REQUIRED_MODELS; do
    base="$(basename "$f")"
    case "$info" in
      *"$base"*) echo "[setup] loader sees model: $base" ;;
      *) echo "[setup] loader does NOT see model: $base"; return 1 ;;
    esac
  done
  return 0
}

comfy_python() {
  if [ -n "${COMFYUI_VENV_NAME:-}" ] && [ -x "$COMFYUI_DIR/$COMFYUI_VENV_NAME/bin/python" ]; then
    echo "$COMFYUI_DIR/$COMFYUI_VENV_NAME/bin/python"; return
  fi
  local py
  for py in "$COMFYUI_DIR"/.venv*/bin/python; do
    [ -x "$py" ] && { echo "$py"; return; }
  done
  command -v python3 || command -v python
}

# VRAM mode (2026-12-24 OOM audit, confirmed): default is normal
# (no flag, dynamic VRAM paging ON). Measured on an A40 pod with
# CREW_MENTOR_LOCAL_COPY=clip + CREW_MENTOR_PRELOAD=none +
# CREW_MENTOR_VRAM_MODE=normal: setup+copy 4m35s (pod created ->
# queue fed), cold clip 4m47s, warm clips 3m43s and 3m44s, OOM 0,
# queue held at 7. The earlier --highvram + local-copy combination
# OOM-killed every job: highvram keeps models resident and leaves
# no headroom for activations once models load fast from local
# NVMe. Do NOT make highvram the default again (it was the default
# in the slow-clip audit, before local copy existed). Override
# only deliberately: CREW_MENTOR_VRAM_MODE=highvram|gpuonly|
# lowvram|novram.
vram_arg_wanted() {
  case "${CREW_MENTOR_VRAM_MODE:-normal}" in
    normal)   echo "" ;;
    highvram) echo "--highvram" ;;
    gpuonly)  echo "--gpu-only" ;;
    lowvram)  echo "--lowvram" ;;
    novram)   echo "--novram" ;;
    *)        echo "" ;;
  esac
}
# True when a running backend already matches the wanted VRAM mode.
# The base start.sh launches ComfyUI with its own args; without this
# check the wanted mode would silently not apply. In normal mode a
# backend carrying any VRAM flag (e.g. --highvram) does NOT match
# and must be restarted without it.
backend_has_vram_arg() {
  local want pid cmd
  want="$(vram_arg_wanted)"
  for pid in $(pgrep -f '[m]ain\.py' || true); do
    cmd="$(tr '\0' ' ' < "/proc/$pid/cmdline" 2>/dev/null || true)"
    if [ -n "$want" ]; then
      case "$cmd" in *"$want"*) return 0 ;; esac
    else
      case "$cmd" in
        *--highvram*|*--lowvram*|*--novram*|*--gpu-only*) return 1 ;;
      esac
    fi
  done
  [ -z "$want" ]
}

start_backend() {
  local py
  py="$(comfy_python)"
  local vram_arg
  vram_arg="$(vram_arg_wanted)"
  echo "[setup] starting ComfyUI backend: $py main.py --enable-manager $vram_arg --listen 127.0.0.1 --port $INTERNAL_PORT"
  mkdir -p "$GLOBAL/crew-mentor"
  ( cd "$COMFYUI_DIR" && PYTORCH_CUDA_ALLOC_CONF="${PYTORCH_CUDA_ALLOC_CONF:-expandable_segments:True}" \
      nohup "$py" main.py --enable-manager $vram_arg \
      --listen 127.0.0.1 --port "$INTERNAL_PORT" \
      >> "$GLOBAL/crew-mentor/comfyui.log" 2>&1 & )
  local waited=0
  until backend_up; do
    if [ "$waited" -ge "$START_WAIT_SECONDS" ]; then
      echo "[setup] ERROR ComfyUI backend not up after ${START_WAIT_SECONDS}s; see $GLOBAL/crew-mentor/comfyui.log" >&2
      return 1
    fi
    sleep 5
    waited=$((waited + 5))
  done
  echo "[setup] ComfyUI backend up (${waited}s)"
}

restart_backend() {
  # Never kill a running/queued job on a manual setup re-run.
  local queue
  queue="$(curl -sf --max-time 10 "$BACKEND/queue" 2>/dev/null || true)"
  case "$queue" in
    *'"queue_running": []'*'"queue_pending": []'*|*'"queue_running":[]'*'"queue_pending":[]'*) ;;
    "")
      echo "[setup] WARNING queue state unknown; proceeding with restart" ;;
    *)
      if [ "${CREW_MENTOR_FORCE_RESTART:-}" != "1" ]; then
        echo "[setup] ERROR queue not empty; refusing to restart backend (set CREW_MENTOR_FORCE_RESTART=1 to override)" >&2
        echo "[setup] queue: $queue" >&2
        return 1
      fi ;;
  esac
  echo "[setup] restarting ComfyUI backend so piFlow/model paths load"
  local pid cmd
  for pid in $(pgrep -f '[m]ain\.py' || true); do
    cmd="$(tr '\0' ' ' < "/proc/$pid/cmdline" 2>/dev/null || true)"
    case "$cmd" in
      *main.py*"--port $INTERNAL_PORT"*|*main.py*"--port 8188"*)
        echo "[setup] stopping backend pid $pid"
        kill "$pid" 2>/dev/null || true ;;
    esac
  done
  local waited=0
  while backend_up && [ "$waited" -lt 60 ]; do sleep 2; waited=$((waited + 2)); done
  start_backend
}

if backend_up; then
  echo "[setup] ComfyUI backend already responding on $INTERNAL_PORT"
  if [ "$PATHS_CHANGED" = "1" ] || ! nodes_ok || ! backend_has_vram_arg; then
    restart_backend
  fi
else
  # Base start.sh may still be in its venv/deps phase after extraction.
  # Give it time to start ComfyUI itself; only start our own backend if
  # it never comes up (or start.sh is not running at all).
  if pgrep -f '[s]tart\.sh' > /dev/null 2>&1; then
    echo "[setup] waiting for base start.sh to bring ComfyUI up..."
    waited=0
    until backend_up || [ "$waited" -ge "$BACKEND_WAIT_SECONDS" ]; do
      sleep 5
      waited=$((waited + 5))
    done
    echo "[setup] backend wait done (${waited}s, up=$(backend_up && echo yes || echo no))"
  fi
  if backend_up; then
    if [ "$PATHS_CHANGED" = "1" ] || ! nodes_ok || ! backend_has_vram_arg; then
      restart_backend
    fi
  else
    start_backend
  fi
fi

# Perf diagnostics (2026-12-24 slow-clip audit): record how the
# backend was actually launched (base start.sh args are otherwise
# invisible) plus GPU/torch facts, so a slow clip can be attributed
# to launch flags vs cold volume reads vs kernel fallback.
echo "[setup] diag: backend cmdline(s):"
for pid in $(pgrep -f '[m]ain\.py' || true); do
  echo "[setup] diag: pid=$pid $(tr '\0' ' ' < "/proc/$pid/cmdline" 2>/dev/null || echo '?')"
done
command -v nvidia-smi > /dev/null 2>&1 && \
  nvidia-smi --query-gpu=name,memory.total,driver_version --format=csv,noheader 2>/dev/null | \
  sed 's/^/[setup] diag: gpu /' || echo "[setup] diag: nvidia-smi unavailable"
"$(comfy_python)" -c 'import torch; print("[setup] diag: torch", torch.__version__, "cuda", torch.version.cuda, "arch", torch.cuda.get_device_capability() if torch.cuda.is_available() else None)' 2>/dev/null \
  || echo "[setup] diag: torch version probe failed"

# Final verification after startup: clips cannot run without these.
if ! nodes_ok; then
  echo "[setup] ERROR pi-Flow nodes not registered after startup; clips will fail" >&2
  echo "[setup] symlink: $(ls -la "$PIFLOW_LINK" 2>&1)" >&2
  exit 1
fi
# RAM preload (page cache), background + RAM-aware. Runs only after
# node/model verification so the ready signal is not delayed, and
# only for the selected set (see PRELOAD_SET at the top). The first
# job must wait for $PRELOAD_STATUS to say done/skipped: submitting
# while preload is still cat-ing tens of GB from the network volume
# recreates the 37m38s first-clip IO contention.
# Status: pending|running|done|skipped|failed, always with set=<set>.
CLIP_MODELS="
      diffusion_models/minimax_h3_fl2va_pruned_int8_convrot.safetensors
      loras/pi_h3_1_5_4step_dwd_adapter_int8_convrot.safetensors
      text_encoders/qwen3vl_32b_minimax_h3_nvfp4_awq.safetensors
      vae/minimax_h3_video_vae_int8_convrot.safetensors
      vae/minimax_h3_audio_vae_fp32.safetensors"
ANCHOR_MODELS="
      diffusion_models/qwen_image_edit_2511_fp8mixed.safetensors
      loras/Qwen-Image-Edit-2511-Lightning-8steps-V1.0-bf16.safetensors
      text_encoders/qwen_2.5_vl_7b_fp8_scaled.safetensors
      vae/qwen_image_vae.safetensors"
case "$PRELOAD_SET" in
  clip)   preload_files="$CLIP_MODELS" ;;
  anchor) preload_files="$ANCHOR_MODELS" ;;
  all)    preload_files="$CLIP_MODELS $ANCHOR_MODELS" ;;
  none)   preload_files="" ;;
esac
if [ "$PRELOAD_SET" = "none" ]; then
  echo "skipped set=none $(date -Is)" > "$PRELOAD_STATUS"
  echo "[setup] preload skipped (CREW_MENTOR_PRELOAD=none)"
else
  echo "running set=$PRELOAD_SET $(date -Is)" > "$PRELOAD_STATUS"
  (
    mem_kb="$(awk '/MemTotal/{print $2}' /proc/meminfo 2>/dev/null || echo 0)"
    budget=$((mem_kb * 1024 * 70 / 100))
    used=0
    for f in $preload_files; do
      target="$MODELS_SRC/$f"
      [ -f "$target" ] || continue
      size="$(stat -c%s "$target" 2>/dev/null || echo 0)"
      if [ "$budget" -gt 0 ] && [ $((used + size)) -gt "$budget" ]; then
        echo "[preload] skip (RAM budget): $f"
        continue
      fi
      echo "[preload] $target"
      cat "$target" > /dev/null || true
      used=$((used + size))
    done
    echo "done set=$PRELOAD_SET $(date -Is) bytes=$used" > "$PRELOAD_STATUS"
    echo "[preload] done set=$PRELOAD_SET bytes=$used"
  ) >> "${CREW_MENTOR_SETUP_LOG:-/tmp/crew-mentor-setup.log}" 2>&1 &
  echo "[setup] preload started in background set=$PRELOAD_SET (status: $PRELOAD_STATUS)"
  echo "[setup] wait for preload status done/skipped before first job"
fi

# Verify workflows are visible via ComfyUI userdata API (best effort:
# older builds may not expose it, file presence above is the fallback).
WF_LIST="$(curl -sf --max-time 10 "$BACKEND/userdata?dir=workflows" 2>/dev/null || true)"
if [ -n "$WF_LIST" ]; then
  echo "[setup] ComfyUI workflow list: $WF_LIST"
else
  echo "[setup] workflow list API unavailable; files in user/default/workflows:"
  ls -1 "$COMFYUI_DIR/user/default/workflows" 2>/dev/null || true
fi
echo "[setup] done"
