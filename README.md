# ComfyUI on RunPod — preinstalled image

새 RunPod Pod를 띄울 때마다 ComfyUI 커스텀 노드와 워크플로우를 다시
설치하지 않기 위한 사전설치 이미지와 셋팅 스크립트입니다.
수기 셋팅 없이 Pod 시작 후 약 1분 안에 ComfyUI가 뜨는 것을
A40 Pod에서 검증했습니다.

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

## 실측 메모 (A40, 시간당 0.60달러)

- 기준 이미지 태그:
  `ghcr.io/aieeiee/crew-mentor-comfyui:16d7ee5ea381c20d6b56d52fecbd4c5e68d284dd`
- 모델 프리로드 기본값은 `none`입니다. 프리로드가 네트워크 볼륨
  IO 경합의 원인이 돼서, 첫 작업이 모델을 직접 읽는 쪽이
  빠릅니다. 필요하면 환경변수 `CREW_MENTOR_PRELOAD`를
  `clip`·`anchor`·`all` 중 하나로 바꿀 수 있습니다.
- setup 완료까지 약 1분 (수기 셋팅 없음).
- 첫 클립은 모델 cold 로딩 때문에 오래 걸릴 수 있습니다.
  실측에서는 첫 클립 37분 38초, 모델이 RAM에 올라간 warm
  상태에서는 약 3분 38초였습니다.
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
- 비밀번호와 토큰은 파일에 기록하지 마세요. 환경변수로만
  전달합니다.
