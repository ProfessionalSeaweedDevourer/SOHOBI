#!/bin/bash
# SOHOBI 의 지금 상태를 한 번에 찍는다: 리포와 PR, 화면과 백엔드 응답, 리비전, 이번 달 비용.
# 쓰는 법: bash scripts/sohobi-status.sh   (읽기만 한다. gh 와 az 로그인이 없으면 그 절만 건너뛴다)
set -u
cd "$(dirname "$0")/.."
APP=sohobi-backend; RG=rg-sohobi-prod
SWA=https://ashy-sea-0fe74f200.2.azurestaticapps.net
code() { curl -s -o /dev/null -m "${2:-10}" -w '%{http_code}' "$1" 2>/dev/null; }
has() { command -v "$1" >/dev/null 2>&1; }

echo "== 리포 ($(date '+%Y-%m-%d %H:%M'))"
git fetch -q origin 2>/dev/null
echo "main: $(git log -1 --format='%h %ad %s' --date=short origin/main)"
if has gh && gh auth status >/dev/null 2>&1; then
  echo "열린 PR:"; gh pr list --state open --json number,title,headRefName -q '.[] | "  #\(.number) \(.title) (\(.headRefName))"'
  echo "최근 워크플로 실패(20건 중):"; gh run list --limit 20 --json conclusion,workflowName,createdAt -q '.[] | select(.conclusion=="failure") | "  \(.createdAt[0:16]) \(.workflowName)"'
else echo "gh 로그인 없음: PR 과 워크플로 절 건너뜀"; fi

echo; echo "== 화면"
echo "새 주소 $SWA -> $(code $SWA)"
echo "sohobi.net -> $(code https://sohobi.net 6) (000 은 응답 없음)"

echo; echo "== 백엔드"
ENV_HOST=$(grep -E '^BACKEND_HOST=' backend/.env 2>/dev/null | cut -d= -f2-)
LIVE=""
if has az && az account show >/dev/null 2>&1; then
  FQDN=$(az containerapp show -n $APP -g $RG --query properties.configuration.ingress.fqdn -o tsv 2>/dev/null)
  [ -n "$FQDN" ] && LIVE="https://$FQDN"
  echo "실제 주소: ${LIVE:-조회 실패}"
  az containerapp revision list -n $APP -g $RG --query "[].{revision:name, active:properties.active, traffic:properties.trafficWeight, health:properties.healthState, state:properties.runningState, created:properties.createdTime}" -o table 2>/dev/null
  echo "모델 배포명:"; az containerapp show -n $APP -g $RG --query "properties.template.containers[0].env[?contains(name, 'DEPLOYMENT')].[name, value]" -o tsv 2>/dev/null | sed 's/^/  /'
else echo "az 로그인 없음: 리비전 절 건너뜀"; fi
[ -n "$LIVE" ] && echo "/health (실제 주소) -> $(code "$LIVE/health" 40)"
if [ -n "$ENV_HOST" ]; then
  if [ -n "$LIVE" ] && [ "$ENV_HOST" != "$LIVE" ]; then echo "주의: backend/.env 의 BACKEND_HOST 가 실제 주소와 다르다 ($ENV_HOST -> $(code "$ENV_HOST/health" 8))"
  elif [ -z "$LIVE" ]; then echo "/health (backend/.env 주소) -> $(code "$ENV_HOST/health" 40)"; fi
else echo "backend/.env 에 BACKEND_HOST 없음"; fi

echo; echo "== 이번 달 비용"
if has az && az account show >/dev/null 2>&1; then
  SUB=$(az account show --query id -o tsv); SUBNAME=$(az account show --query name -o tsv)
  az rest --method post --url "https://management.azure.com/subscriptions/$SUB/providers/Microsoft.CostManagement/query?api-version=2023-11-01" \
    --body '{"type":"ActualCost","timeframe":"MonthToDate","dataset":{"granularity":"None","aggregation":{"totalCost":{"name":"Cost","function":"Sum"}}}}' \
    --query "properties.rows[0]" -o json 2>/dev/null \
    | python3 -c "import json,sys; r=json.load(sys.stdin); print('구독 $SUBNAME: %.0f %s (사용량 기준, 청구서와 다를 수 있음)' % (r[0], r[-1]))" 2>/dev/null \
    || echo "조회 실패(요청 한도 429 면 1분 뒤 다시)"
else echo "az 로그인 없음"; fi
