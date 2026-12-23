# Crew Mentor ComfyUI image for RunPod.
# Models are NOT baked in: they live on the RunPod global volume
# (model-storage-global, mounted at /workspace-global) and are linked
# via extra_model_paths.yaml by setup.sh at container start.
FROM runpod/comfyui:4.2.1-comfyuiv0.48.0-cuda13.2

# Custom nodes used by the production workflows. ComfyUI-piFlow is
# REQUIRED for clips (Load LakonLab Adapter / pi-Flow Scheduler /
# DWD Decode); fail the build loudly if it cannot be installed, so a
# broken image never reaches a pod. Spark-Attn is deliberately NOT
# installed: production clips run dense attention (2026-12-23 audit).
# piFlow lives at a fixed path; setup.sh symlinks it into custom_nodes
# AFTER the base image's preinstall extraction finishes. Do not create
# /workspace/runpod-slim/ComfyUI here: a pre-existing dir makes the base
# start.sh skip its first-time copy, and the extraction wipes any
# symlink made before it (2026-12-23 failure).
RUN mkdir -p /opt/crew-mentor/custom_nodes && cd /opt/crew-mentor/custom_nodes && \
    git clone --depth 1 https://github.com/Lakonik/ComfyUI-piFlow.git && \
    test -d ComfyUI-piFlow
# KJNodes/Civicomfy were cloned but never symlinked into custom_nodes
# (2026-12-24 audit) and no production workflow needs them; removed so
# the image does not promise nodes that never register. NOTE: piFlow is
# cloned from HEAD unpinned - a rebuild can pick up upstream changes;
# verify node names in setup.sh after any rebuild.

COPY setup.sh /usr/local/bin/crew-mentor-setup.sh
COPY entrypoint.sh /usr/local/bin/crew-mentor-entrypoint.sh
RUN chmod +x /usr/local/bin/crew-mentor-setup.sh /usr/local/bin/crew-mentor-entrypoint.sh

# Setup execution guarantee: base image entrypoint is tini -- /start.sh
# (no CMD). Keep tini, but route through our entrypoint, which always
# launches setup in the background before exec'ing /start.sh. The
# RunPod template start command can stay EMPTY; setting it to
# crew-mentor-setup.sh is also safe (entrypoint drops it, setup is
# flock single-instance).

# I2I anchor workflow (Qwen Image Edit 2511).
# All nodes are ComfyUI core (TextEncodeQwenImageEditPlus,
# FluxKontextMultiReferenceLatentMethod, ModelSamplingAuraFlow);
# no extra custom node is required. Model weights stay on the
# global volume: qwen_image_edit_2511_fp8mixed.safetensors,
# Qwen-Image-Edit-2511-Lightning-8steps-V1.0-bf16.safetensors,
# qwen_2.5_vl_7b_fp8_scaled.safetensors, qwen_image_vae.safetensors.
COPY workflows/ /opt/crew-mentor/workflows/

# RunPod exposes 8188 (ComfyUI) and 8888 (Jupyter) via its proxy.
EXPOSE 8188 8888

ENTRYPOINT ["/usr/bin/tini", "-s", "-g", "--", "/usr/local/bin/crew-mentor-entrypoint.sh"]
