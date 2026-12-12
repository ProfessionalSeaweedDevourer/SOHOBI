#!/bin/bash
# SOHOBI 의 지금 상태를 한 번에 찍는다: 리포와 PR, 워크플로 실패, 화면과 백엔드 응답, 리비전, 모델 배포명, 이번 달 비용.
# 쓰는 법: bash scripts/sohobi-status.sh
# 원격 서비스는 읽기만 한다(로컬 git 은 fetch 로 origin 참조만 갱신). gh 나 az 인증이 없으면 그 절만 건너뛴다.
# 조회가 하나라도 실패하면 '[조회 실패]' 줄을 찍고 종료 코드 1 로 끝난다. 빈 결과는 '(없음)' 으로 찍어 실패와 가른다.
set -u
cd "$(dirname "$0")/.."
APP=sohobi-backend; RG=rg-sohobi-prod
SWA=https://ashy-sea-0fe74f200.2.azurestaticapps.net
ERR=$(mktemp); trap 'rm -f "$ERR"' EXIT
FAILS=0
code() { curl -s -o /dev/null -m "${2:-10}" -w '%{http_code}' "$1" 2>/dev/null; }
has() { command -v "$1" >/dev/null 2>&1; }
# show <이름> <명령...>: 성공하면 출력(비면 '(없음)'), 실패하면 이유 첫 줄을 찍고 실패 수를 센다
show() {
  local label="$1" out; shift
  if out=$("$@" 2>"$ERR"); then
    if [ -n "$out" ]; then printf '%s\n' "$out" | sed 's/^/  /'; else echo "  (없음)"; fi
  else FAILS=$((FAILS+1)); echo "  [조회 실패] $label: $(head -1 "$ERR")"; fi
}

echo "== 리포 ($(date '+%Y-%m-%d %H:%M'))"
git fetch -q origin 2>"$ERR" || echo "주의: fetch 실패, 아래 main 은 마지막 fetch 시점 값이다 ($(head -1 "$ERR"))"
echo "main: $(git log -1 --format='%h %ad %s' --date=short origin/main)"
if has gh && gh auth status --hostname github.com >/dev/null 2>&1; then
  echo "열린 PR:"; show "PR 목록" gh pr list --state open --json number,title,headRefName -q '.[] | "#\(.number) \(.title) (\(.headRefName))"'
  echo "최근 워크플로 실패(20건 중):"; show "워크플로 실행" gh run list --limit 20 --json conclusion,workflowName,createdAt -q '.[] | select(.conclusion=="failure" or .conclusion=="timed_out" or .conclusion=="startup_failure") | "\(.createdAt[0:16]) \(.workflowName) \(.conclusion)"'
else echo "gh 인증 없음: PR 과 워크플로 절 건너뜀"; fi

echo; echo "== 화면 (000 은 응답 없음)"
echo "SWA 주소 $SWA -> $(code $SWA)"
echo "sohobi.net -> $(code https://sohobi.net 6)"

echo; echo "== 백엔드"
ENV_HOST=""
[ -f backend/.env ] && ENV_HOST=$(grep -E '^BACKEND_HOST=' backend/.env | cut -d= -f2- | tr -d '"\r')
ENV_HOST="${ENV_HOST%/}"
LIVE=""; AZ=0
# az account show 는 로컬 프로필만 읽으므로, 토큰을 실제로 받아 봐서 만료를 잡는다
if has az && az account get-access-token --query expiresOn -o tsv >/dev/null 2>"$ERR"; then AZ=1
elif has az; then echo "az 인증 실패: $(head -1 "$ERR")"
else echo "az 없음"; fi
if [ $AZ = 1 ]; then
  SUBNAME=$(az account show --query name -o tsv 2>/dev/null)
  echo "구독: $SUBNAME / 리소스 그룹: $RG"
  FQDN=$(az containerapp show -n $APP -g $RG --query properties.configuration.ingress.fqdn -o tsv 2>"$ERR") || { FAILS=$((FAILS+1)); echo "  [조회 실패] 백엔드 주소: $(head -1 "$ERR")"; }
  [ -n "${FQDN:-}" ] && LIVE="https://$FQDN" && echo "실제 주소: $LIVE"
  echo "리비전(활성만):"; show "리비전 목록" az containerapp revision list -n $APP -g $RG --query "[].{revision:name, traffic:properties.trafficWeight, health:properties.healthState, state:properties.runningState, created:properties.createdTime}" -o table
  # 최신 리비전이 부팅에 실패하면 플랫폼이 옛 리비전을 살려 둔다(2026-06 과금 사고). 그때는 위 표가 정상처럼 보인다
  LR=$(az containerapp show -n $APP -g $RG --query "[properties.latestRevisionName, properties.latestReadyRevisionName]" -o tsv 2>/dev/null | tr '\n' ' ')
  set -- $LR; [ "${1:-}" != "${2:-}" ] && echo "주의: 최신 리비전 ${1:-?} 가 준비되지 않았다. 준비된 것은 ${2:-없음}"
  echo "모델 배포명:"; show "모델 배포명" az containerapp show -n $APP -g $RG --query "properties.template.containers[0].env[?contains(name, 'DEPLOYMENT')].[name, value]" -o tsv
fi
if [ -n "$LIVE" ]; then
  H=$(code "$LIVE/health" 40); [ "$H" = 000 ] && H=$(code "$LIVE/health" 40)   # 유휴 축소에서 깨어나는 첫 요청은 늦다
  echo "/health (실제 주소) -> $H"
  [ -n "$ENV_HOST" ] && [ "$ENV_HOST" != "$LIVE" ] && echo "주의: backend/.env 의 BACKEND_HOST 가 실제 주소와 다르다 ($ENV_HOST -> $(code "$ENV_HOST/health" 8))"
elif [ -n "$ENV_HOST" ]; then
  echo "실제 주소 미확인. backend/.env 주소는 낡았을 수 있다: $ENV_HOST/health -> $(code "$ENV_HOST/health" 40)"
fi
[ -f backend/.env ] || echo "backend/.env 파일 없음"

echo; echo "== 이번 달 비용"
if [ $AZ = 1 ]; then
  SUB=$(az account show --query id -o tsv 2>/dev/null)
  if RAW=$(az rest --method post --url "https://management.azure.com/subscriptions/$SUB/providers/Microsoft.CostManagement/query?api-version=2023-11-01" \
      --body '{"type":"ActualCost","timeframe":"MonthToDate","dataset":{"granularity":"None","aggregation":{"totalCost":{"name":"Cost","function":"Sum"}}}}' \
      --query "properties.rows" -o json 2>"$ERR"); then
    printf '%s' "$RAW" | python3 -c 'import json,sys
rows=json.load(sys.stdin) or []
n=sys.argv[1]
print("구독 %s: %.0f %s (사용량 기준, 청구서와 다를 수 있음)" % (n, rows[0][0], rows[0][-1]) if rows else "구독 %s: 이번 달 집계 0건" % n)' "$SUBNAME"
  elif grep -q -e 429 -e TooManyRequests "$ERR"; then FAILS=$((FAILS+1)); echo "  [조회 실패] 요청 한도(429), 1분 뒤 다시"
  else FAILS=$((FAILS+1)); echo "  [조회 실패] 비용: $(head -1 "$ERR")"; fi
else echo "az 인증 없음: 건너뜀"; fi

[ "$FAILS" -eq 0 ] || { echo; echo "== 조회 실패 ${FAILS}건: 위 결과는 불완전하다"; exit 1; }
