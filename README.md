이게 뭐임?  
oci 재시도 툴  
생성 될 때 까지 돌아간다

## 현재 설정

기본 설정은 아래와 같음

| 항목 | 값 |
|---|---|
| 리전 | `ap-osaka-1` |
| 컴파트먼트 | 루트 테넌시 |
| 셰이프 | `VM.Standard.A1.Flex` — 2 OCPU / 12GB |
| 부트 볼륨 | 200GB |
| 이미지 | Canonical Ubuntu 24.04 (aarch64), 매 50회마다 최신본 자동 재조회 |
| 서브넷 | `public-subnet-osaka` (10.0.0.0/24, 공인 IP 할당) |
| SSH 키 | `~/.ssh/id_ed25519.pub` |
| 재시도 주기 | 약 70~110초 (`--no-retry` 로 호출 1회 ≈ 2초 + 대기 90초 ± 20초) |

입맛 맞춰 바꾸기

## 텔레그램 알림

예제 설정을 복사하고 OCI 리소스 식별자를 적절히 입력

```bash
cp config.env.example config.env
chmod 600 config.env
```

`config.env`에 텔레그램 봇 토큰과 챗 아이디를 입력

1. 텔레그램에서 **@BotFather** → `/newbot` → 토큰 발급
2. 만든 봇과 대화를 한 번 시작한 뒤:
   ```bash
   curl "https://api.telegram.org/bot<토큰>/getUpdates" | jq '.result[].message.chat.id'
   ```
3. `config.env` 의 `TELEGRAM_BOT_TOKEN`, `TELEGRAM_CHAT_ID` 에 입력
4. 이미 실행 중이라면 재시작:
   ```bash
   launchctl kickstart -k gui/$(id -u)/com.example.oci-retry
   ```

## 실행 관리

`com.example.oci-retry.plist.example`을 복사해서 파일 안의 `/ABSOLUTE/PATH/TO/OCI`와 `/ABSOLUTE/PATH/TO/HOME`을 실제 절대 경로로 세팅

```bash
# 로컬 launchd 설정 생성 및 설치
cp com.example.oci-retry.plist.example com.example.oci-retry.plist
cp com.example.oci-retry.plist "$HOME/Library/LaunchAgents/"

# 등록 + 즉시 시작
launchctl bootstrap gui/$(id -u) "$HOME/Library/LaunchAgents/com.example.oci-retry.plist"

# 상태 확인
launchctl print gui/$(id -u)/com.example.oci-retry | head -20

# 실시간 로그
tail -f retry.log

# 중지 + 등록 해제
launchctl bootout gui/$(id -u)/com.example.oci-retry

# 재시작 (설정 변경 후)
launchctl kickstart -k gui/$(id -u)/com.example.oci-retry
```

## 동작 방식

- **용량 부족** (`Out of host capacity`) → 정상 재시도
- **429 요청 과다** → 지수 백오프 (120초 → 최대 30분)
- **한도 초과 / 인증 오류** → 재시도해도 소용없으므로 알림 후 즉시 중단
- **성공** → 공인 IP 조회 → 텔레그램 + 데스크톱 알림 → `SUCCESS.txt` 기록 후 종료
