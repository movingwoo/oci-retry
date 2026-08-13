#!/bin/bash
# Oracle Cloud Always Free A1.Flex 인스턴스 생성 재시도 스크립트
#
# "Out of host capacity" 로 생성이 실패하는 동안 계속 재시도하고,
# 성공하면 알림을 보낸 뒤 종료합니다.

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/config.env"

export PATH="/opt/homebrew/bin:$PATH"

LOG_FILE="$SCRIPT_DIR/retry.log"
SUCCESS_FILE="$SCRIPT_DIR/SUCCESS.txt"

log() {
  printf '[%s] %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" | tee -a "$LOG_FILE"
}

notify() {
  local title="$1" body="$2"

  if [[ -n "$TELEGRAM_BOT_TOKEN" && -n "$TELEGRAM_CHAT_ID" ]]; then
    curl -sS -m 20 -X POST \
      "https://api.telegram.org/bot${TELEGRAM_BOT_TOKEN}/sendMessage" \
      -d chat_id="$TELEGRAM_CHAT_ID" \
      -d text="${title}"$'\n\n'"${body}" >/dev/null \
      || log "WARN: 텔레그램 전송 실패"
  fi

  # 토큰 오설정 대비 로컬 알림 폴백
  osascript -e "display notification \"${body//\"/\'}\" with title \"${title//\"/\'}\" sound name \"Glass\"" 2>/dev/null || true
}

# 최신 Ubuntu aarch64 이미지 OCID 조회
resolve_image() {
  oci compute image list \
    --compartment-id "$COMPARTMENT_ID" \
    --operating-system "$IMAGE_OS" \
    --operating-system-version "$IMAGE_OS_VERSION" \
    --shape "$SHAPE" \
    --sort-by TIMECREATED --sort-order DESC \
    --limit 1 2>/dev/null \
    | jq -r '.data[0].id // empty'
}

if [[ -f "$SUCCESS_FILE" ]]; then
  log "이미 생성에 성공한 기록이 있습니다 ($SUCCESS_FILE). 종료합니다."
  exit 0
fi

SSH_KEY="$(cat "$SSH_PUBLIC_KEY_FILE")"
if [[ -z "$SSH_KEY" ]]; then
  log "FATAL: SSH 공개키를 읽을 수 없습니다: $SSH_PUBLIC_KEY_FILE"
  exit 1
fi

IMAGE_ID="$(resolve_image)"
if [[ -z "$IMAGE_ID" ]]; then
  log "FATAL: 이미지 조회 실패. OCI 인증 설정을 확인하세요."
  exit 1
fi

log "=== 재시도 시작 ==="
log "shape=$SHAPE ${OCPUS}코어/${MEMORY_GB}GB, boot=${BOOT_VOLUME_GB}GB, AD=$AVAILABILITY_DOMAIN"
log "image=$IMAGE_ID"

attempt=0
backoff=0

while true; do
  attempt=$((attempt + 1))

  # 주기적으로 이미지 OCID 갱신 (구 이미지 폐기 대비)
  if (( attempt % IMAGE_REFRESH_EVERY == 0 )); then
    fresh="$(resolve_image)"
    if [[ -n "$fresh" && "$fresh" != "$IMAGE_ID" ]]; then
      log "이미지 갱신: $fresh"
      IMAGE_ID="$fresh"
    fi
  fi

  # --no-retry 필수: CLI 내장 재시도는 500(용량부족)과 429를 자동으로 5회쯤
  # 되풀이해서 삼켜버립니다. 그러면 로그의 시도 횟수가 실제 호출 수와 어긋나고,
  # 아래 429 백오프 로직에 오류가 도달하지 못해 무력화됩니다.
  output="$(oci --no-retry --connection-timeout 20 --read-timeout 60 \
    compute instance launch \
    --availability-domain "$AVAILABILITY_DOMAIN" \
    --compartment-id "$COMPARTMENT_ID" \
    --shape "$SHAPE" \
    --shape-config "{\"ocpus\":${OCPUS},\"memoryInGBs\":${MEMORY_GB}}" \
    --image-id "$IMAGE_ID" \
    --subnet-id "$SUBNET_ID" \
    --boot-volume-size-in-gbs "$BOOT_VOLUME_GB" \
    --assign-public-ip true \
    --display-name "$DISPLAY_NAME" \
    --metadata "{\"ssh_authorized_keys\":\"${SSH_KEY}\"}" \
    2>&1)"
  rc=$?

  if [[ $rc -eq 0 ]]; then
    instance_id="$(printf '%s' "$output" | jq -r '.data.id // empty' 2>/dev/null)"
    log "생성 성공! attempt=$attempt instance=$instance_id"

    log "RUNNING 상태 및 공인 IP 대기 중..."
    oci compute instance get --instance-id "$instance_id" \
      --wait-for-state RUNNING --wait-interval-seconds 10 >/dev/null 2>&1 \
      || log "WARN: RUNNING 대기 시간 초과 — 콘솔에서 상태를 확인하세요."
    public_ip="$(oci compute instance list-vnics --instance-id "$instance_id" 2>/dev/null \
      | jq -r '.data[0]["public-ip"] // empty')"

    {
      echo "생성 시각: $(date '+%Y-%m-%d %H:%M:%S')"
      echo "시도 횟수: $attempt"
      echo "인스턴스 ID: $instance_id"
      echo "공인 IP: ${public_ip:-(확인 필요)}"
      echo "접속: ssh ubuntu@${public_ip:-<IP>}"
    } > "$SUCCESS_FILE"

    notify "OCI 인스턴스 생성 성공" \
      "IP: ${public_ip:-확인 필요}
시도 ${attempt}회 만에 성공
접속: ssh ubuntu@${public_ip:-<IP>}"

    log "완료. SUCCESS.txt 참고. 스크립트를 종료합니다."
    exit 0
  fi

  # --- 실패 원인 분류 ---
  if grep -qiE 'out of (host )?capacity' <<<"$output"; then
    # 즉시 0으로 리셋하지 않고 3/4씩 천천히 감쇠 — 429와 용량부족이 번갈아 나와도
    # 백오프가 무력화되지 않도록. 1/2 감쇠는 너무 빨라서 레이트 리밋 천장으로
    # 다시 급강하하는 것이 실측으로 확인됨(429 비율 30% 고착).
    backoff=$(( backoff * 3 / 4 ))
    (( backoff < 15 )) && backoff=0
    log "시도 #${attempt}: 용량 부족 (재시도 계속)"

  elif grep -qiE 'TooManyRequests|429|rate limit' <<<"$output"; then
    backoff=$(( backoff == 0 ? 120 : backoff * 2 ))
    (( backoff > MAX_BACKOFF )) && backoff=$MAX_BACKOFF
    log "시도 #${attempt}: 요청 과다(429). ${backoff}초 추가 대기."

  elif grep -qiE 'timed out|timeout|ConnectionError|RequestException|Max retries exceeded' <<<"$output"; then
    # 네트워크 일시 장애 — 용량 부족과 동일하게 평상시 주기로 재시도
    backoff=$(( backoff * 3 / 4 ))
    (( backoff < 15 )) && backoff=0
    log "시도 #${attempt}: 네트워크 일시 오류 (재시도 계속)"

  elif grep -qiE 'LimitExceeded|QuotaExceeded' <<<"$output"; then
    log "시도 #${attempt}: 한도 초과 — 이미 무료 한도를 다 쓴 상태일 수 있습니다."
    log "$output"
    notify "OCI 재시도 중단" "한도 초과(LimitExceeded). 기존 인스턴스를 확인하세요."
    exit 1

  elif grep -qiE 'NotAuthenticated|NotAuthorized|InvalidParameter|401|403' <<<"$output"; then
    log "시도 #${attempt}: 설정/인증 오류 — 재시도해도 해결되지 않습니다."
    log "$output"
    notify "OCI 재시도 중단" "인증 또는 파라미터 오류. 로그를 확인하세요."
    exit 1

  else
    backoff=$(( backoff * 3 / 4 ))
    (( backoff < 15 )) && backoff=0
    log "시도 #${attempt}: 알 수 없는 오류"
    log "$(printf '%s' "$output" | head -20)"
  fi

  sleep_for=$(( BASE_INTERVAL + RANDOM % (JITTER * 2 + 1) - JITTER + backoff ))
  (( sleep_for < 30 )) && sleep_for=30
  sleep "$sleep_for"
done
