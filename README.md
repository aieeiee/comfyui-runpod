# ComfyUI on RunPod — preinstalled image

새 RunPod Pod를 띄울 때마다 ComfyUI 커스텀 노드와 워크플로우를 다시
설치하지 않기 위한 사전설치 이미지와 셋팅 스크립트입니다.
수기 셋팅 없이 Pod 시작 후 약 1분 안에 ComfyUI가 뜨는 것을
A40 Pod에서 검증했습니다.

이 저장소의 구조와 비용 계산은 영상에서 설명합니다: [AI 영상 GPU 대여로 싸게 만드는 법, 88분 날리고 배운 구조](https://youtu.be/0GW2AYTXsbU) (2026-12-25 오전 6시 KST 공개)

## 구성

- `Dockerfile` — runpod/comfyui 베이스 + ComfyUI-piFlow 커스텀 노드
  + setup.sh. 모델 가중치는 이미지에 넣지 않습니다.
- `setup.sh` — 멱등 셋팅: 네트워크 볼륨 모델 연결
  (extra_model_paths.yaml), 산출물 폴더 생성, 모델 RAM 프리로드,
  워크플로우 설치, ComfyUI 기동 확인.
- `workflows/` — Qwen Image Edit 2511 I2I 워크플로우와
  MiniMax H3 dense 4-step 워크플로우 (API 형식 JSON).
- `docker-compose.yml` — 포트·마운트·환경변수 선언.
  RunPod Pod는 단일 컨테이너라 compose를 직접 실행하지 않으며,
  setup.sh가 같은 내용을 Pod 안에서 수행합니다.

## 시작 전에 준비할 것 (전수 목록)

이 저장소만으로는 바로 돌지 않습니다. 아래를 먼저 준비하세요.

1. **RunPod 계정 + 잔액**: Pod와 네트워크 볼륨은 사용 시간·용량만큼
   과금됩니다. 작업이 끝나면 Pod를 끄세요.
2. **RunPod API 키 (자동화할 때만)**: 콘솔에서 수동으로 Pod를
   만들면 필요 없습니다. 에이전트·스크립트로 Pod를 올리고 내리려면
   콘솔 > Credentials > API Keys > Create API Key에서 **Restricted**로
   만들고 Pods·Volumes·Catalog 읽기/쓰기만 허용하세요. 키는 한 번만
   보이니 그 자리에서 로컬 인증 파일(저장소 밖, 권한 600)에
   저장하세요. 키 실제 값은 저장소·채팅에 절대 넣지 마세요.
3. **네트워크 볼륨**: 모델 원본을 담을 볼륨을 만들고 Pod에
   `/workspace-global`로 마운트합니다. 모델 9종 전체는 약 73GB라
   볼륨은 100GB 이상을 권장합니다. Pod 로컬 디스크(/workspace)는
   로컬 복사용으로 80GB 이상을 권장합니다. 볼륨은 Pod를 꺼도
   별도로 과금됩니다.
4. **모델 파일 9종 (직접 다운로드)**: 이미지에 모델이 없습니다.
   아래 표대로 Hugging Face에서 받아 볼륨의 `models/` 아래 같은
   경로에 넣으세요. 전부 게이트(동의) 모델이 아니라 Hugging Face
   토큰 없이 받을 수 있습니다(2026-12-24 확인). 단, 각 모델
   라이선스는 직접 확인하세요. 특히 MiniMax H3는 커뮤니티
   라이선스에 제외 지역이 있어 지역에 따라 별도 라이선스가
   필요할 수 있습니다.

   | 볼륨 경로 | 출처 (Hugging Face) |
   |---|---|
   | `models/diffusion_models/minimax_h3_fl2va_pruned_int8_convrot.safetensors` | Comfy-Org/MiniMax-H3 |
   | `models/loras/pi_h3_1_5_4step_dwd_adapter_int8_convrot.safetensors` | Lakonik/pi-H3 |
   | `models/text_encoders/qwen3vl_32b_minimax_h3_nvfp4_awq.safetensors` | Comfy-Org/MiniMax-H3 |
   | `models/vae/minimax_h3_video_vae_int8_convrot.safetensors` | Comfy-Org/MiniMax-H3 |
   | `models/vae/minimax_h3_audio_vae_fp32.safetensors` | Comfy-Org/MiniMax-H3 |
   | `models/diffusion_models/qwen_image_edit_2511_fp8mixed.safetensors` | Comfy-Org/Qwen-Image-Edit (`split_files/` 아래) |
   | `models/loras/Qwen-Image-Edit-2511-Lightning-8steps-V1.0-bf16.safetensors` | lightx2v/Qwen-Image-Edit-2511-Lightning |
   | `models/text_encoders/qwen_2.5_vl_7b_fp8_scaled.safetensors` | Comfy-Org/Qwen-Image (`split_files/` 아래) |
   | `models/vae/qwen_image_vae.safetensors` | Comfy-Org/Qwen-Image (`split_files/` 아래) |

   받는 방법: 브라우저로 각 저장소에서 파일을 내려받아 볼륨에
   올리거나, Pod의 Jupyter 터미널에서 `hf download` 또는 `curl -L`로
   볼륨 경로에 직접 받으세요. 파일명과 폴더가 표와 다르면 setup이
   모델을 못 찾고 실패합니다.
5. **비밀번호**: `COMFYUI_PASSWORD`를 직접 정해 Pod 환경변수에
   넣습니다. 아래 "비밀번호 셋팅" 순서를 따르세요.
6. **GPU Pod**: A40(48GB)에서 검증했습니다. VRAM 32GB 이상을
   권장합니다.

## 빠른 시작 (RunPod)

1. RunPod에서 네트워크 볼륨을 만들고 모델을 올려둡니다.
   이 이미지는 모델을 이미지에 포함하지 않으므로, 사용하는 모델
   (Qwen Image Edit 2511, MiniMax H3 등)을 볼륨에 먼저 준비해야
   합니다. 볼륨을 `/workspace-global`에 마운트하세요.
2. Pod 템플릿 이미지로 아래를 지정합니다. `latest`는 호스트 캐시
   때문에 옛 이미지가 재사용될 수 있어 커밋 SHA 태그 고정을
   권장합니다.

   ```
   ghcr.io/aieeiee/crew-mentor-comfyui:<커밋 SHA 태그>
   ```

3. 포트 8188(ComfyUI), 8888(Jupyter)을 엽니다.
4. 환경변수 `COMFYUI_PASSWORD`를 12자 이상으로 직접 정해서
   넣습니다. 같은 값이 ComfyUI와 Jupyter 로그인 비밀번호입니다.
   setup은 비밀번호를 자동 생성하지 않으며, 없으면 ComfyUI가
   시작되지 않습니다.
5. Pod를 시작하면 setup이 자동으로 돌고, 워크플로우가 ComfyUI
   워크플로 목록에 바로 나타납니다.

## 비밀번호 셋팅 (에이전트용 안내)

에이전트가 이 저장소로 Pod를 띄울 때는 아래 순서로 비밀번호를
셋팅하세요. 사람이 비밀번호를 알려줄 때까지 기다리지 말고,
에이전트가 직접 만들어 로컬에만 저장하는 방식입니다.

1. 비밀번호를 새로 만듭니다. 12자 이상, 무작위 문자열을
   권장합니다. 예:

   ```bash
   mkdir -p ~/.config/comfy-auth
   umask 077
   printf 'COMFYUI_PASSWORD=%s\n' "$(openssl rand -base64 24)" \
     > ~/.config/comfy-auth/runpod.env
   chmod 600 ~/.config/comfy-auth/runpod.env
   ```

   파일 내용은 아래 형식입니다. 실제 값은 각자 만든 값을 쓰고,
   이 문서의 placeholder를 그대로 쓰지 마세요.

   ```
   COMFYUI_PASSWORD=<직접 만든 비밀번호>
   ```

2. Pod를 만들 때 환경변수 `COMFYUI_PASSWORD`에 로컬 파일과
   **같은 값**을 넣습니다. RunPod 콘솔의 Pod 편집 >
   Environment Variables에서 입력하세요. 같은 값이 ComfyUI(8188)와
   Jupyter(8888) 로그인 비밀번호입니다.
3. 자동 큐 피더(작업을 Pod 큐에 계속 넣어주는 스크립트)는
   `~/.config/comfy-auth/runpod.env`를 읽어 인증하고, 큐가
   비지 않게 작업을 채웁니다. Pod를 켤 때는 피더를 반드시
   함께 돌리세요. 수동 제출만으로 켜두면 Pod가 놀면서
   과금만 됩니다. 큐가 비면 Pod를 끄거나 사용자에게
   즉시 알리세요.

주의:

- 비밀번호 실제 값은 공개 저장소, README, 커밋, 채팅에
  절대 넣지 마세요. 문서와 코드에는 `<...>` placeholder만
  남기고, 실제 값은 로컬 인증 파일과 Pod 환경변수에만 둡니다.
- 로컬 인증 파일은 저장소 밖에 두고, `.gitignore` 대상이거나
  아예 Git 관리 밖이어야 합니다. 권한은 `600`으로 제한하세요.
- 비밀번호를 바꾸면 로컬 파일과 Pod 환경변수를 같은 값으로
  함께 바꾸고 Pod를 재시작해야 적용됩니다.

## 실측 메모 (A40, 시간당 0.60달러)

- 기준 이미지 태그:
  `ghcr.io/aieeiee/crew-mentor-comfyui:cb99385ba81efa5ad55625ea2c73b87e88f0434a`
- 모델 프리로드 기본값은 `none`입니다. 프리로드가 네트워크 볼륨
  IO 경합의 원인이 돼서, 첫 작업이 모델을 직접 읽는 쪽이
  빠릅니다. 필요하면 환경변수 `CREW_MENTOR_PRELOAD`를
  `clip`·`anchor`·`all` 중 하나로 바꿀 수 있습니다.
- setup+모델 로컬 복사까지 약 4분 35초 (수기 셋팅 없음,
  A40 실측). 첫 클립(쿨) 4분 47초, 이후 웜 클립
  3분 43초·3분 44초, OOM 0이었습니다. 로컬 복사가 없을 때는
  첫 클립이 37분 38초까지 걸린 적도 있습니다.
- Pod를 끄지 않으면 계속 과금됩니다. 작업이 끝나면 Pod를
  종료하세요. 네트워크 볼륨은 Pod와 별도로 과금됩니다.

## 직접 빌드하기

```bash
docker build -t ghcr.io/<your-account>/crew-mentor-comfyui:latest .
docker push ghcr.io/<your-account>/crew-mentor-comfyui:latest
```

이 저장소에는 GitHub Actions 워크플로우가 포함돼 있지 않습니다.
위처럼 직접 빌드해 푸시하거나, 본인 저장소에 빌드 워크플로우를
추가하세요.

## 주의

- 모델 가중치는 포함돼 있지 않습니다. 각 모델의 라이선스를
  확인하고 직접 준비하세요.
- 비밀번호와 토큰은 저장소 파일에 기록하지 마세요. 로컬
  인증 파일(저장소 밖, 권한 600)과 Pod 환경변수로만
  전달합니다. 자세한 순서는 위 "비밀번호 셋팅"을 보세요.

## 모델 로컬 디스크 복사 (웜 속도)
- 글로벌 볼륨에서 직접 읽으면 작업마다 모델 재로딩이 30분 이상 걸릴 수 있습니다.
- setup이 `CREW_MENTOR_LOCAL_COPY=clip`(기본) 세트를 `/workspace/models-local`(Pod 로컬 NVMe)로 순차 복사하고 크기 대조 후 로컬 경로를 먼저, 글로벌을 폴백으로 씁니다.
- 복사 완료 전에는 자동 큐 피더가 큐를 투입하지 않습니다. 상태 파일: `/tmp/crew-mentor-local-copy.status`
- 볼륨 디스크가 부족하면 Pod 시작 전에 크기를 늘리세요.

## VRAM 모드 (OOM 완화, 2026-12-24 확정)
- 기본값은 `CREW_MENTOR_VRAM_MODE=normal`(플래그 없음, 동적 VRAM 켜짐)입니다. setup.sh 기본값과 docker-compose.yml 모두 normal로 명시돼 있습니다.
- 실측(A40, `CREW_MENTOR_LOCAL_COPY=clip`+`CREW_MENTOR_PRELOAD=none`+`CREW_MENTOR_VRAM_MODE=normal`): 셋팅+복사 4분 35초, 쿨 클립 4분 47초, 웜 3분 43초·3분 44초, OOM 0, 큐 7 유지.
- 이전 `--highvram`+로컬 복사 조합은 OOM으로 전멸했습니다. highvram을 다시 기본값으로 만들지 마세요. 다른 모드(highvram/gpuonly/lowvram/novram)는 의도적으로만 지정하고, 잘못된 값이면 setup이 즉시 실패합니다.
