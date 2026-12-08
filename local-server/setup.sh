#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
cd "$SCRIPT_DIR"

# Python 3.10+ 탐색 (mlx-whisper / 최신 타입 힌트 호환)
PYTHON_BIN=""
for candidate in \
  /opt/homebrew/bin/python3.13 \
  /opt/homebrew/bin/python3.12 \
  /opt/homebrew/bin/python3.11 \
  /opt/homebrew/bin/python3.10 \
  "$(command -v python3.13 2>/dev/null || true)" \
  "$(command -v python3.12 2>/dev/null || true)" \
  "$(command -v python3.11 2>/dev/null || true)" \
  "$(command -v python3.10 2>/dev/null || true)" \
  "$(command -v python3 2>/dev/null || true)"; do
  if [ -n "$candidate" ] && [ -x "$candidate" ]; then
    if "$candidate" -c "import sys; sys.exit(0 if sys.version_info >= (3, 10) else 1)" 2>/dev/null; then
      PYTHON_BIN="$candidate"
      break
    fi
  fi
done

if [ -z "$PYTHON_BIN" ]; then
  echo "❌ Python 3.10 이상이 필요합니다 (현재 macOS 기본 python3는 3.9 이하일 수 있습니다)."
  echo "   다음 명령으로 설치한 뒤 다시 실행해주세요:"
  echo "   brew install python@3.12"
  exit 1
fi

echo "✓ 사용할 Python: $PYTHON_BIN ($("$PYTHON_BIN" --version))"

if [ ! -d ".venv" ]; then
  echo "→ 가상환경(.venv) 생성 중..."
  "$PYTHON_BIN" -m venv .venv
fi

echo "→ 패키지 설치 중 (mlx-whisper, fastapi 등)..."
.venv/bin/python -m pip install --upgrade pip
.venv/bin/pip install -r requirements.txt

echo ""
echo "✅ 설치가 완료되었습니다."
echo "   서버 실행: ./start.sh"
echo "   참고: 첫 음성 인식 실행 시 Whisper 모델(약 1.5GB)을 자동으로 내려받습니다."
