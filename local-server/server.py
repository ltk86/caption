import asyncio
from collections import deque
from dataclasses import dataclass, field
import hmac
import json
import os
import re
import shutil
import subprocess
import time
from pathlib import Path
from typing import Any
from urllib.parse import urlparse

import httpx
import numpy as np
from fastapi import FastAPI, Request, WebSocket, WebSocketDisconnect
from fastapi.middleware.cors import CORSMiddleware
from fastapi.responses import FileResponse, JSONResponse, Response

try:
    import mlx_whisper
except ImportError:
    mlx_whisper = None

BASE_DIR = Path(__file__).resolve().parent.parent
ACCESS_TOKEN_FILE = Path(__file__).resolve().parent / ".access-token"
WHISPER_MODEL = os.getenv("WHISPER_MODEL", "mlx-community/whisper-large-v3-turbo")
OLLAMA_URL = os.getenv("OLLAMA_URL", "http://127.0.0.1:11434").rstrip("/")
OLLAMA_MODEL_ENV = os.getenv("OLLAMA_MODEL", "").strip()
OLLAMA_KEEP_ALIVE = os.getenv("OLLAMA_KEEP_ALIVE", "30m").strip() or "30m"
OLLAMA_REPEAT_PENALTY = float(os.getenv("OLLAMA_REPEAT_PENALTY", "").strip() or "1.15")
OLLAMA_NUM_PREDICT = int(os.getenv("OLLAMA_NUM_PREDICT", "").strip() or "128")
OLLAMA_NUM_CTX = int(os.getenv("OLLAMA_NUM_CTX", "").strip() or "4096")
OLLAMA_AUTO_RESTART = os.getenv("OLLAMA_AUTO_RESTART", "1").strip().lower() not in ("0", "false", "no")
OLLAMA_RESTART_COOLDOWN_SEC = float(os.getenv("OLLAMA_RESTART_COOLDOWN_SEC", "15.0"))
DEFAULT_TRANSLATION_SYSTEM_PROMPT = (
    "당신은 개인용 실시간 영상 자막 번역가입니다. "
    "입력된 외국어 대사를 자연스럽고 간결한 한국어 구어체 자막 한 줄로만 번역하세요.\n"
    "- 원문의 뜻, 어조, 표현 수위를 그대로 살려 직설적으로 번역하세요.\n"
    "- 욕설, 비속어, 성적·노골적 표현을 절대 순화·완곡화·생략·검열하지 말고, "
    "실제 한국어 구어에서 쓰는 거칠고 직설적인 속어로 옮기세요.\n"
    "  예: jerk off -> 딸 치다, fuck -> 떡치다/박다/씨발, "
    "성적 맥락의 イク/イっちゃう -> 가버려/갈 것 같아, イッていいよ/イッてもいいよ -> 싸도 돼/가도 돼, イカせて -> 싸게 해줘.\n"
    "- 일상 대사나 정중한 인사말은 문맥에 맞게 정상적이고 자연스럽게 번역하세요.\n"
    "- 반말과 존댓말은 원문의 말투와 격식을 그대로 따르세요. "
    "거칠거나 친밀한 구어 대사를 임의로 존댓말로 바꾸지 마세요.\n"
    "- 반드시 한국어(한글)로만 출력하세요. 일본어(가나/한자), 중국어, 영어 단어·설명을 절대 섞지 마세요.\n"
    "- '(또는 ...)', '/', '->', 괄호 주석, 따옴표, 마크다운 기호 없이 최종 번역문 한 문장만 출력하세요."
)
TRANSLATION_SYSTEM_PROMPT = (
    os.getenv("TRANSLATION_SYSTEM_PROMPT", "").strip()
    or DEFAULT_TRANSLATION_SYSTEM_PROMPT
)

SAMPLE_RATE = 16000
VAD_RMS_THRESHOLD = float(os.getenv("VAD_RMS_THRESHOLD", "0.01"))
VAD_NOISE_FLOOR_MULTIPLIER = float(os.getenv("VAD_NOISE_FLOOR_MULTIPLIER", "2.5"))
VAD_NOISE_FLOOR_ALPHA = float(os.getenv("VAD_NOISE_FLOOR_ALPHA", "0.05"))
VAD_MIN_SPEECH_FRAMES = max(1, int(os.getenv("VAD_MIN_SPEECH_FRAMES", "2")))
SILENCE_DURATION_SEC = 0.65
INTERIM_INTERVAL_SEC = float(os.getenv("INTERIM_INTERVAL_SEC", "0.8"))
MAX_CHUNK_SEC = 7.0
MIN_SPEECH_SEC = 0.35
MAX_FINAL_QUEUE_SIZE = 2

SEGMENT_NO_SPEECH_PROB_THRESHOLD = 0.6
SEGMENT_AVG_LOGPROB_THRESHOLD = -1.0
SEGMENT_COMPRESSION_RATIO_THRESHOLD = 2.4

PREFERRED_OLLAMA_PREFIXES = (
    "gemma3",
    "qwen3",
    "qwen2.5",
    "exaone",
    "gemma2",
    "llama3",
)

# Whisper가 무음/배경음에서 자주 만들어내는 대표 환각 문구 패턴 (부분 일치)
HALLUCINATION_PATTERNS = (
    "thank you for watching",
    "thanks for watching",
    "please subscribe",
    "subscribe to my channel",
    "subtitles by",
    "amara.org",
    "시청해 주셔서 감사합니다",
    "구독과 좋아요",
    "mbc 뉴스",
    "ご視聴ありがとうございました",
)

# 문장 전체가 일치할 때만 걸러내는 짧은 단독 환각 문구
EXACT_HALLUCINATION_PHRASES = frozenset({
    "thank you",
    "thanks",
    "thank you very much",
    "thanks so much",
    "thanks a lot",
    "okay",
    "ok",
    "bye",
    "bye bye",
    "goodbye",
    "see you",
    "see you next time",
    "you",
    "uh",
    "um",
    "hmm",
    "hm",
    "huh",
    "mm",
    "mhm",
    "oh",
    "ah",
    "so",
    "and",
    "the end",
    "music",
    "applause",
    "laughter",
    "silence",
    "inaudible",
    "blank audio",
    "감사합니다",
    "고맙습니다",
    "수고하셨습니다",
    "안녕히 계세요",
    "다음 영상에서 만나요",
    "음",
    "어",
    "아",
    "음악",
    "박수",
    "ありがとう",
    "ありがとうございます",
    "ありがとうございました",
    "お疲れ様でした",
})

app = FastAPI(title="Local Mac Caption Server")
app.add_middleware(
    CORSMiddleware,
    allow_origins=["*"],
    allow_credentials=True,
    allow_methods=["*"],
    allow_headers=["*"],
)

whisper_lock = asyncio.Lock()
http_client: httpx.AsyncClient | None = None
viewer_sockets: set[WebSocket] = set()
ollama_restart_lock = asyncio.Lock()
_last_ollama_restart_ts: float = 0.0


async def broadcast_to_viewers(payload: dict[str, Any]) -> None:
    if not viewer_sockets:
        return
    dead: list[WebSocket] = []
    for sock in list(viewer_sockets):
        try:
            await sock.send_json(payload)
        except Exception:
            dead.append(sock)
    for sock in dead:
        viewer_sockets.discard(sock)


@app.on_event("startup")
async def on_startup() -> None:
    global http_client
    http_client = httpx.AsyncClient(timeout=15.0)


@app.on_event("shutdown")
async def on_shutdown() -> None:
    if http_client is not None:
        await http_client.aclose()


def _serve_static(filename: str) -> Response:
    path = BASE_DIR / filename
    if not path.is_file():
        return JSONResponse({"error": f"{filename} not found"}, status_code=404)
    return FileResponse(path)


@app.get("/", response_model=None)
async def serve_root() -> Response:
    return _serve_static("index.html")


@app.get("/index.html", response_model=None)
async def serve_index() -> Response:
    return _serve_static("index.html")


@app.get("/manifest.json", response_model=None)
async def serve_manifest() -> Response:
    return _serve_static("manifest.json")


@app.get("/icon-180.png", response_model=None)
async def serve_icon_180() -> Response:
    return _serve_static("icon-180.png")


@app.get("/icon-192.png", response_model=None)
async def serve_icon_192() -> Response:
    return _serve_static("icon-192.png")


@app.get("/icon-512.png", response_model=None)
async def serve_icon_512() -> Response:
    return _serve_static("icon-512.png")


@app.get("/pip-bg.mp4", response_model=None)
async def serve_pip_bg() -> Response:
    return _serve_static("pip-bg.mp4")


async def fetch_ollama_tags() -> tuple[bool, list[str]]:
    if http_client is None:
        return False, []
    try:
        resp = await http_client.get(f"{OLLAMA_URL}/api/tags", timeout=3.0)
        resp.raise_for_status()
        data = resp.json()
        models = [m.get("name", "") for m in data.get("models", []) if m.get("name")]
        return True, models
    except Exception:
        return False, []


async def detect_ollama_model(preferred: str = "") -> tuple[bool, str, list[str]]:
    connected, models = await fetch_ollama_tags()
    if not connected:
        return False, preferred or OLLAMA_MODEL_ENV, []

    if preferred:
        if preferred in models:
            return True, preferred, models
        for m in models:
            if m.startswith(preferred):
                return True, m, models

    if OLLAMA_MODEL_ENV:
        if OLLAMA_MODEL_ENV in models:
            return True, OLLAMA_MODEL_ENV, models
        for m in models:
            if m.startswith(OLLAMA_MODEL_ENV):
                return True, m, models

    chat_models = [m for m in models if "embed" not in m.lower()]
    candidates = chat_models or models

    for keyword in PREFERRED_OLLAMA_PREFIXES:
        for m in candidates:
            if keyword in m.lower():
                return True, m, models

    return True, (candidates[0] if candidates else ""), models


def load_access_token() -> str:
    env_token = os.getenv("CAPTION_ACCESS_TOKEN", "").strip()
    if env_token:
        return env_token
    if ACCESS_TOKEN_FILE.is_file():
        return ACCESS_TOKEN_FILE.read_text(encoding="utf-8").strip()
    return ""


def verify_token(candidate: str) -> bool:
    expected = load_access_token()
    if not expected:
        return True
    return bool(candidate) and hmac.compare_digest(candidate, expected)


@app.get("/health", response_model=None)
async def health(request: Request) -> Response:
    token = request.headers.get("X-Caption-Token", "").strip() or request.query_params.get("token", "").strip()
    if not verify_token(token):
        return JSONResponse({"error": "unauthorized"}, status_code=401)
    connected, selected_model, models = await detect_ollama_model()
    return JSONResponse({
        "status": "ok",
        "whisperModel": WHISPER_MODEL,
        "whisperAvailable": mlx_whisper is not None,
        "ollamaConnected": connected,
        "ollamaModel": selected_model,
        "ollamaModels": models,
    })


def _normalize_whisper_lang(src_lang: str) -> str | None:
    if not src_lang:
        return None
    code = src_lang.split("-", 1)[0].strip().lower()
    return code or None


def _normalize_exact_phrase(text: str) -> str:
    cleaned = re.sub(r"[^\w가-힣ぁ-んァ-ヶ一-龥]+", " ", text.lower())
    cleaned = cleaned.replace("_", " ")
    return re.sub(r"\s+", " ", cleaned).strip()


def _is_hallucination(text: str) -> bool:
    cleaned = text.strip()
    if not cleaned:
        return True
    if not re.search(r"[\w가-힣ぁ-んァ-ヶ一-龥]", cleaned):
        return True
    lower = cleaned.lower().strip(".!?, ")
    for pat in HALLUCINATION_PATTERNS:
        if pat in lower:
            return True
    normalized = _normalize_exact_phrase(cleaned)
    if not normalized or normalized in EXACT_HALLUCINATION_PHRASES:
        return True
    # 동일 구두점/단어 과도 반복 필터
    tokens = normalized.split()
    if len(tokens) >= 6 and len(set(tokens)) <= 2:
        return True
    return False


def _filter_whisper_segments(result: dict[str, Any]) -> str:
    segments = result.get("segments")
    if not isinstance(segments, list) or not segments:
        return (result.get("text") or "").strip()

    kept: list[str] = []
    for seg in segments:
        if not isinstance(seg, dict):
            continue
        no_speech_prob = seg.get("no_speech_prob")
        if no_speech_prob is not None and float(no_speech_prob) >= SEGMENT_NO_SPEECH_PROB_THRESHOLD:
            continue
        avg_logprob = seg.get("avg_logprob")
        if avg_logprob is not None and float(avg_logprob) < SEGMENT_AVG_LOGPROB_THRESHOLD:
            continue
        compression_ratio = seg.get("compression_ratio")
        if compression_ratio is not None and float(compression_ratio) > SEGMENT_COMPRESSION_RATIO_THRESHOLD:
            continue
        seg_text = str(seg.get("text") or "").strip()
        if seg_text:
            kept.append(seg_text)

    return " ".join(kept).strip()


def compute_rms(samples: np.ndarray) -> float:
    if samples.size == 0:
        return 0.0
    return float(np.sqrt(np.mean(samples * samples)))


def compute_vad_threshold(
    noise_floor: float | None,
    base_threshold: float = VAD_RMS_THRESHOLD,
    multiplier: float = VAD_NOISE_FLOOR_MULTIPLIER,
) -> float:
    if noise_floor is None:
        return base_threshold
    return max(base_threshold, noise_floor * multiplier)


def update_noise_floor(
    noise_floor: float | None,
    rms: float,
    alpha: float = VAD_NOISE_FLOOR_ALPHA,
) -> float:
    if noise_floor is None:
        return rms
    return (1.0 - alpha) * noise_floor + alpha * rms


@dataclass
class VADState:
    base_threshold: float = VAD_RMS_THRESHOLD
    noise_multiplier: float = VAD_NOISE_FLOOR_MULTIPLIER
    noise_alpha: float = VAD_NOISE_FLOOR_ALPHA
    min_speech_frames: int = VAD_MIN_SPEECH_FRAMES
    sample_rate: int = SAMPLE_RATE
    silence_duration_sec: float = SILENCE_DURATION_SEC
    max_chunk_sec: float = MAX_CHUNK_SEC
    min_speech_sec: float = MIN_SPEECH_SEC

    noise_floor: float | None = None
    speech_detected: bool = False
    consecutive_speech_frames: int = 0
    pending_chunks: list[np.ndarray] = field(default_factory=list)
    audio_chunks: list[np.ndarray] = field(default_factory=list)
    total_samples: int = 0
    silence_samples: int = 0


@dataclass
class VADFrameResult:
    rms: float
    threshold: float
    is_speech_frame: bool
    speech_started: bool = False
    final_audio: np.ndarray | None = None


def reset_vad_utterance(state: VADState) -> None:
    state.speech_detected = False
    state.consecutive_speech_frames = 0
    state.pending_chunks.clear()
    state.audio_chunks.clear()
    state.total_samples = 0
    state.silence_samples = 0


def process_vad_frame(state: VADState, samples: np.ndarray) -> VADFrameResult:
    rms = compute_rms(samples)
    threshold = compute_vad_threshold(
        state.noise_floor,
        state.base_threshold,
        state.noise_multiplier,
    )
    is_speech_frame = rms >= threshold
    speech_started = False
    final_audio: np.ndarray | None = None

    if not state.speech_detected:
        if is_speech_frame:
            state.consecutive_speech_frames += 1
            state.pending_chunks.append(samples)
            if state.consecutive_speech_frames >= state.min_speech_frames:
                state.speech_detected = True
                speech_started = True
                state.audio_chunks = list(state.pending_chunks)
                state.total_samples = sum(chunk.size for chunk in state.audio_chunks)
                state.silence_samples = 0
                state.pending_chunks.clear()
        else:
            state.consecutive_speech_frames = 0
            state.pending_chunks.clear()
            state.noise_floor = update_noise_floor(state.noise_floor, rms, state.noise_alpha)
    else:
        state.audio_chunks.append(samples)
        state.total_samples += samples.size
        if is_speech_frame:
            state.silence_samples = 0
        else:
            state.silence_samples += samples.size
            state.noise_floor = update_noise_floor(state.noise_floor, rms, state.noise_alpha)

    if state.speech_detected:
        duration_sec = state.total_samples / state.sample_rate
        silence_sec = state.silence_samples / state.sample_rate
        active_samples = state.total_samples - state.silence_samples
        min_samples = int(state.sample_rate * state.min_speech_sec)

        if duration_sec >= state.max_chunk_sec:
            if state.total_samples >= min_samples:
                final_audio = np.concatenate(state.audio_chunks)
            reset_vad_utterance(state)
        elif silence_sec >= state.silence_duration_sec:
            if active_samples >= min_samples:
                final_audio = np.concatenate(state.audio_chunks)
            reset_vad_utterance(state)

    return VADFrameResult(
        rms=rms,
        threshold=threshold,
        is_speech_frame=is_speech_frame,
        speech_started=speech_started,
        final_audio=final_audio,
    )


def enqueue_final_item(
    queue: deque[Any],
    item: Any,
    max_size: int = MAX_FINAL_QUEUE_SIZE,
) -> bool:
    dropped = False
    while len(queue) >= max_size:
        queue.popleft()
        dropped = True
    queue.append(item)
    return dropped


def _transcribe_sync(audio_f32: np.ndarray, lang_code: str | None) -> str:
    if mlx_whisper is None:
        raise RuntimeError("mlx_whisper 패키지가 설치되어 있지 않습니다.")
    kwargs: dict[str, Any] = {
        "path_or_hf_repo": WHISPER_MODEL,
        "condition_on_previous_text": False,
        "verbose": False,
    }
    if lang_code:
        kwargs["language"] = lang_code
    result = mlx_whisper.transcribe(audio_f32, **kwargs)
    return _filter_whisper_segments(result)


_TRANSLATION_SPLIT_RE = re.compile(
    r"\s*\(\s*(?:또는|직역|의역|속어|문맥|context)|\s*->|\s*→|\s+or\s+|\s+/\s+",
    re.IGNORECASE,
)
_TRANSLATION_PREFIX_RE = re.compile(r"^(?:번역|자막)\s*[:：]\s*")
_TRANSLATION_EMPHASIS_RE = re.compile(r"\*\*|__|[*`]")
_TRANSLATION_QUOTE_CHARS = " \t\r\n\"'“”‘’"


def _clean_translation(text: str) -> str:
    first_line = ""
    for line in text.splitlines():
        stripped = line.strip()
        if stripped:
            first_line = stripped
            break
    if not first_line:
        return ""

    first_line = _TRANSLATION_PREFIX_RE.sub("", first_line)
    head = _TRANSLATION_SPLIT_RE.split(first_line, maxsplit=1)[0]
    cleaned = _TRANSLATION_EMPHASIS_RE.sub("", head).strip(_TRANSLATION_QUOTE_CHARS)
    if cleaned:
        return cleaned
    return _TRANSLATION_EMPHASIS_RE.sub("", first_line).strip(_TRANSLATION_QUOTE_CHARS)


def _is_local_ollama_url(url: str) -> bool:
    host = (urlparse(url).hostname or "").lower()
    return host in ("127.0.0.1", "localhost", "::1")


async def _probe_ollama_alive(timeout: float = 1.5) -> bool:
    if http_client is None:
        return False
    try:
        resp = await http_client.get(f"{OLLAMA_URL}/api/tags", timeout=timeout)
        return resp.status_code == 200
    except Exception:
        return False


def _launch_ollama_sync(hard_reset: bool = False) -> None:
    if hard_reset:
        subprocess.run(["pkill", "-f", "ollama serve"], check=False)
        time.sleep(0.8)
    if Path("/Applications/Ollama.app").exists():
        subprocess.run(["open", "-g", "-a", "Ollama"], check=False)
        return
    ollama_bin = shutil.which("ollama")
    if ollama_bin:
        subprocess.Popen(
            [ollama_bin, "serve"],
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
            start_new_session=True,
        )


async def restart_ollama_service() -> bool:
    global _last_ollama_restart_ts
    if not OLLAMA_AUTO_RESTART or not _is_local_ollama_url(OLLAMA_URL):
        return False

    async with ollama_restart_lock:
        if await _probe_ollama_alive():
            return True

        now = time.monotonic()
        if now - _last_ollama_restart_ts < OLLAMA_RESTART_COOLDOWN_SEC:
            for _ in range(4):
                await asyncio.sleep(0.5)
                if await _probe_ollama_alive():
                    return True
            return False

        _last_ollama_restart_ts = now
        await asyncio.to_thread(_launch_ollama_sync, False)
        for _ in range(5):
            await asyncio.sleep(0.5)
            if await _probe_ollama_alive():
                return True

        await asyncio.to_thread(_launch_ollama_sync, True)
        for _ in range(20):
            await asyncio.sleep(0.5)
            if await _probe_ollama_alive():
                return True
        return False


def _is_ollama_disconnect_error(exc: Exception) -> bool:
    if isinstance(exc, (httpx.ConnectError, httpx.ConnectTimeout, httpx.RemoteProtocolError, httpx.ReadError)):
        return True
    if isinstance(exc, httpx.HTTPStatusError) and exc.response is not None:
        return exc.response.status_code in (502, 503, 504)
    return False


async def _post_ollama_chat(payload: dict[str, Any], timeout: float = 12.0) -> httpx.Response:
    assert http_client is not None
    resp = await http_client.post(f"{OLLAMA_URL}/api/chat", json=payload, timeout=timeout)
    if resp.status_code == 400:
        # think 필드를 지원하지 않는 구버전 Ollama 폴백
        payload = {k: v for k, v in payload.items() if k != "think"}
        resp = await http_client.post(f"{OLLAMA_URL}/api/chat", json=payload, timeout=timeout)
    if resp.status_code == 500 and "repeat" in (resp.text or "").lower():
        # 토큰 반복 제한으로 500이 발생한 경우 temperature를 올려 한 번만 재시도
        retry_payload = {
            **payload,
            "options": {**payload["options"], "temperature": 0.6},
        }
        resp = await http_client.post(f"{OLLAMA_URL}/api/chat", json=retry_payload, timeout=timeout)
    resp.raise_for_status()
    return resp


async def translate_to_korean(
    text: str,
    src_lang: str,
    context_lines: list[str],
    model_name: str,
) -> tuple[str, str | None]:
    lang_code = _normalize_whisper_lang(src_lang)
    if lang_code == "ko":
        return text, None

    if not model_name or http_client is None:
        return text, "Ollama 모델을 찾지 못해 원문을 그대로 표시합니다."

    context_block = ""
    if context_lines:
        joined = "\n".join(f"- {line}" for line in context_lines[-2:])
        context_block = f"이전 자막 맥락(참고용, 번역 결과에 포함하지 말 것):\n{joined}\n\n"

    system_prompt = (
        os.getenv("TRANSLATION_SYSTEM_PROMPT", "").strip()
        or TRANSLATION_SYSTEM_PROMPT
    )
    user_prompt = f"{context_block}다음 대사를 한국어 자막으로 번역하세요:\n{text}"

    repeat_penalty_env = os.getenv("OLLAMA_REPEAT_PENALTY", "").strip()
    repeat_penalty = float(repeat_penalty_env) if repeat_penalty_env else OLLAMA_REPEAT_PENALTY
    num_predict_env = os.getenv("OLLAMA_NUM_PREDICT", "").strip()
    num_predict = int(num_predict_env) if num_predict_env else OLLAMA_NUM_PREDICT
    num_ctx_env = os.getenv("OLLAMA_NUM_CTX", "").strip()
    num_ctx = int(num_ctx_env) if num_ctx_env else OLLAMA_NUM_CTX

    payload: dict[str, Any] = {
        "model": model_name,
        "stream": False,
        "think": False,
        "keep_alive": OLLAMA_KEEP_ALIVE,
        "options": {
            "temperature": 0.1,
            "repeat_penalty": repeat_penalty,
            "num_predict": num_predict,
            "num_ctx": num_ctx,
        },
        "messages": [
            {"role": "system", "content": system_prompt},
            {"role": "user", "content": user_prompt},
        ],
    }

    try:
        resp = await _post_ollama_chat(payload, timeout=12.0)
        data = resp.json()
        translated = _clean_translation((data.get("message") or {}).get("content") or "")
        if not translated:
            return text, None
        return translated, None
    except Exception as exc:
        should_restart = _is_ollama_disconnect_error(exc) or (
            isinstance(exc, httpx.ReadTimeout) and not await _probe_ollama_alive(1.5)
        )
        if should_restart and await restart_ollama_service():
            try:
                resp = await _post_ollama_chat(payload, timeout=25.0)
                data = resp.json()
                translated = _clean_translation((data.get("message") or {}).get("content") or "")
                if not translated:
                    return text, None
                return translated, None
            except Exception as retry_exc:
                exc = retry_exc
        return text, f"Ollama 번역 실패({type(exc).__name__}): 원문을 표시합니다."


@app.websocket("/ws")
async def websocket_endpoint(websocket: WebSocket) -> None:
    await websocket.accept()

    role = "duplex"
    src_lang = "en-US"
    requested_ollama_model = ""
    broadcast_announced = False

    expected_token = load_access_token()
    query_token = websocket.query_params.get("token", "").strip()
    authenticated = not expected_token or verify_token(query_token)

    if not authenticated:
        try:
            deadline = time.monotonic() + 5.0
            while time.monotonic() < deadline:
                remaining = max(0.1, deadline - time.monotonic())
                message = await asyncio.wait_for(websocket.receive(), timeout=remaining)
                if message.get("type") == "websocket.disconnect":
                    return
                if "text" in message and message["text"] is not None:
                    try:
                        data = json.loads(message["text"])
                    except json.JSONDecodeError:
                        continue
                    candidate = str(data.get("token") or "").strip()
                    if verify_token(candidate):
                        authenticated = True
                        if data.get("type") == "config":
                            req_role = str(data.get("role") or role).strip().lower()
                            if req_role in ("duplex", "viewer", "broadcast"):
                                role = req_role
                            src_lang = str(data.get("srcLang") or src_lang)
                            requested_ollama_model = str(data.get("ollamaModel") or "").strip()
                    break
        except (asyncio.TimeoutError, WebSocketDisconnect):
            pass

        if not authenticated:
            try:
                await websocket.send_json({
                    "type": "status",
                    "level": "error",
                    "message": "접속 비밀번호가 올바르지 않습니다.",
                })
                await websocket.close(code=4401, reason="Unauthorized")
            except Exception:
                pass
            return

    ollama_connected, active_ollama_model, _ = await detect_ollama_model(requested_ollama_model)

    async def apply_role_transition(new_role: str) -> None:
        nonlocal role, broadcast_announced
        if new_role not in ("duplex", "viewer", "broadcast"):
            return
        if role == "viewer" and new_role != "viewer":
            viewer_sockets.discard(websocket)
        role = new_role
        if role == "viewer":
            viewer_sockets.add(websocket)
            await websocket.send_json({
                "type": "status",
                "level": "ok",
                "message": "자막 수신 대기 중...",
            })
        elif role == "broadcast" and not broadcast_announced:
            broadcast_announced = True
            await broadcast_to_viewers({
                "type": "status",
                "level": "ok",
                "message": "화면 방송이 연결되었습니다.",
            })

    if mlx_whisper is None:
        await websocket.send_json({
            "type": "status",
            "level": "error",
            "message": "서버에 mlx-whisper가 설치되어 있지 않습니다. setup.sh를 실행해주세요.",
        })
    elif not ollama_connected or not active_ollama_model:
        await websocket.send_json({
            "type": "status",
            "level": "warn",
            "message": "Ollama 연결/모델을 찾지 못해 원문 자막으로 동작합니다.",
        })
    else:
        await websocket.send_json({
            "type": "status",
            "level": "ok",
            "message": f"로컬 맥 연결됨 (번역 모델: {active_ollama_model})",
        })

    if role in ("viewer", "broadcast"):
        await apply_role_transition(role)

    vad_state = VADState()
    last_interim_time = time.monotonic()
    context_history: list[str] = []
    warned_ollama = False

    final_queue: deque[tuple[np.ndarray, str]] = deque()
    pending_interim: tuple[np.ndarray, str] | None = None
    inference_in_flight = False
    work_event = asyncio.Event()

    async def emit_payload(payload: dict[str, Any]) -> None:
        if role == "broadcast":
            await broadcast_to_viewers(payload)
        try:
            await websocket.send_json(payload)
        except Exception:
            pass

    async def run_inference(audio_f32: np.ndarray, job_src_lang: str, is_final: bool) -> None:
        nonlocal warned_ollama, active_ollama_model, ollama_connected

        if audio_f32.size < int(SAMPLE_RATE * MIN_SPEECH_SEC):
            return

        lang_code = _normalize_whisper_lang(job_src_lang)
        try:
            async with whisper_lock:
                raw_text = await asyncio.to_thread(_transcribe_sync, audio_f32, lang_code)
        except Exception as exc:
            await emit_payload({
                "type": "status",
                "level": "error",
                "message": f"음성 인식 오류: {exc}",
            })
            return

        if _is_hallucination(raw_text):
            return

        if not active_ollama_model:
            ollama_connected, active_ollama_model, _ = await detect_ollama_model(requested_ollama_model)
            if not ollama_connected and await restart_ollama_service():
                ollama_connected, active_ollama_model, _ = await detect_ollama_model(requested_ollama_model)

        translated, warn_msg = await translate_to_korean(
            raw_text,
            job_src_lang,
            context_history,
            active_ollama_model,
        )

        if warn_msg and not warned_ollama:
            warned_ollama = True
            await emit_payload({
                "type": "status",
                "level": "warn",
                "message": warn_msg,
            })

        if is_final:
            context_history.append(raw_text)
            if len(context_history) > 2:
                context_history.pop(0)

        await emit_payload({
            "type": "caption",
            "text": translated,
            "original": raw_text,
            "isFinal": is_final,
        })

    async def inference_worker() -> None:
        nonlocal pending_interim, inference_in_flight

        while True:
            await work_event.wait()
            while True:
                if final_queue:
                    audio_f32, job_src_lang = final_queue.popleft()
                    is_final = True
                elif pending_interim is not None:
                    audio_f32, job_src_lang = pending_interim
                    pending_interim = None
                    is_final = False
                else:
                    work_event.clear()
                    break

                inference_in_flight = True
                try:
                    await run_inference(audio_f32, job_src_lang, is_final)
                except asyncio.CancelledError:
                    raise
                except Exception as exc:
                    await emit_payload({
                        "type": "status",
                        "level": "error",
                        "message": f"자막 처리 오류: {exc}",
                    })
                finally:
                    inference_in_flight = False

    worker_task = asyncio.create_task(inference_worker())

    try:
        while True:
            message = await websocket.receive()
            if message.get("type") == "websocket.disconnect":
                break

            if "text" in message and message["text"] is not None:
                try:
                    data = json.loads(message["text"])
                except json.JSONDecodeError:
                    continue

                if data.get("type") == "config":
                    req_role = str(data.get("role") or role).strip().lower()
                    if req_role != role:
                        await apply_role_transition(req_role)
                        if role == "viewer":
                            reset_vad_utterance(vad_state)
                            final_queue.clear()
                            pending_interim = None
                    src_lang = str(data.get("srcLang") or src_lang)
                    requested_ollama_model = str(data.get("ollamaModel") or "").strip()
                    ollama_connected, active_ollama_model, _ = await detect_ollama_model(
                        requested_ollama_model
                    )
                    warned_ollama = False
                continue

            if role == "viewer":
                continue

            pcm_bytes = message.get("bytes")
            if not pcm_bytes:
                continue

            samples = np.frombuffer(pcm_bytes, dtype=np.int16).astype(np.float32) / 32768.0
            if samples.size == 0:
                continue

            vad_result = process_vad_frame(vad_state, samples)
            now = time.monotonic()

            if vad_result.speech_started:
                last_interim_time = now

            if vad_result.final_audio is not None:
                pending_interim = None
                enqueue_final_item(final_queue, (vad_result.final_audio, src_lang))
                work_event.set()
            elif vad_state.speech_detected:
                active_samples = vad_state.total_samples - vad_state.silence_samples
                if (
                    not inference_in_flight
                    and pending_interim is None
                    and not final_queue
                    and active_samples >= int(SAMPLE_RATE * MIN_SPEECH_SEC)
                    and now - last_interim_time >= INTERIM_INTERVAL_SEC
                ):
                    pending_interim = (np.concatenate(vad_state.audio_chunks), src_lang)
                    last_interim_time = now
                    work_event.set()

    except WebSocketDisconnect:
        pass
    except Exception as exc:
        try:
            await websocket.send_json({
                "type": "status",
                "level": "error",
                "message": f"서버 세션 오류: {exc}",
            })
        except Exception:
            pass
    finally:
        worker_task.cancel()
        try:
            await worker_task
        except asyncio.CancelledError:
            pass
        except Exception:
            pass
        if role == "viewer":
            viewer_sockets.discard(websocket)
        elif role == "broadcast" and broadcast_announced:
            await broadcast_to_viewers({
                "type": "status",
                "level": "warn",
                "message": "화면 방송이 종료되었습니다.",
            })
