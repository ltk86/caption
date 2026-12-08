#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
cd "$SCRIPT_DIR"

if [ ! -x ".venv/bin/uvicorn" ]; then
  echo "❌ 가상환경이 준비되지 않았습니다. 먼저 ./setup.sh 를 실행해주세요."
  exit 1
fi

PORT="${PORT:-8765}"
echo "🚀 로컬 맥 자막 서버 시작 (포트: $PORT)"
echo "   브라우저 접속: http://localhost:$PORT"
echo "   종료하려면 Ctrl+C를 누르세요."

exec .venv/bin/uvicorn server:app --host 0.0.0.0 --port "$PORT"
