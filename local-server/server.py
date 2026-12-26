import asyncio
from collections import deque
from dataclasses import dataclass, field
import hmac
import json
import os
import re
import shutil
import subprocess
import sys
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
WHISPER_MODEL_JA = os.getenv("WHISPER_MODEL_JA", "mlx-community/whisper-large-v3-turbo").strip()
OLLAMA_URL = os.getenv("OLLAMA_URL", "http://127.0.0.1:11434").rstrip("/")
OLLAMA_MODEL_ENV = os.getenv("OLLAMA_MODEL", "").strip()
OLLAMA_KEEP_ALIVE = os.getenv("OLLAMA_KEEP_ALIVE", "30m").strip() or "30m"
OLLAMA_REPEAT_PENALTY = float(os.getenv("OLLAMA_REPEAT_PENALTY", "").strip() or "1.15")
OLLAMA_NUM_PREDICT = int(os.getenv("OLLAMA_NUM_PREDICT", "").strip() or "128")
OLLAMA_NUM_CTX = int(os.getenv("OLLAMA_NUM_CTX", "").strip() or "4096")
OLLAMA_AUTO_RESTART = os.getenv("OLLAMA_AUTO_RESTART", "1").strip().lower() not in ("0", "false", "no")
OLLAMA_RESTART_COOLDOWN_SEC = float(os.getenv("OLLAMA_RESTART_COOLDOWN_SEC", "15.0"))
_CAPTION_LOG_RAW = os.getenv("CAPTION_LOG_FILE", "/tmp/caption-live.jsonl").strip()
CAPTION_LOG_FILE = "" if _CAPTION_LOG_RAW in ("", "0", "false", "no") else _CAPTION_LOG_RAW
DEFAULT_TRANSLATION_SYSTEM_PROMPT = (
    "당신은 개인용 실시간 영상 자막 번역가입니다. "
    "입력된 외국어 대사를 자연스럽고 간결한 한국어 구어체 자막 한 문장으로만 번역하세요.\n"
    "- 원문의 뜻, 어조, 표현 수위를 그대로 살려 직설적으로 번역하세요.\n"
    "- 욕설, 비속어, 성적·노골적 표현을 절대 순화·완곡화·생략하지 말고, 실제 한국어 구어 속어로 그대로 옮기세요.\n"
    "- 성적·신체 속어는 점잖거나 의학적인 말('거시기', '그곳', '자위', '성관계', '항문', '똥꼬', '유두' 등)로 돌리지 말고 거친 구어 표현을 쓰세요. "
    "예시: ちんちん, ちんぽ, dick은 '자지', まんこ, pussy는 '보지', "
    "アナル, お尻の穴, ケツマンコ, ケツ穴, 結マンコ, ずまんこ는 '뒷구멍', "
    "乳首, nipple, nipples는 '꼭지', しごく, jerk off는 '딸 치다', fuck은 '떡치다' 또는 '씨발', "
    "勃たす, たたしてる는 '세우다'·'세우고 있어', "
    "성적·신체 맥락의 硬くなる, 固まってくる, カチカチ는 '딱딱해지다', "
    "성적 맥락의 イク, イっちゃう, おいく는 상황에 따라 '가버려' 또는 '싸버려', "
    "イッていいよ, イッてもいいよ는 '싸도 돼', イカせて는 '싸게 해줘', "
    "イっちゃいな·성적 맥락의 いっちゃいないほら는 '싸버려, 어서' 또는 '가버려, 어서', "
    "체력·사정 맥락의 まだ行ける, もっといける는 '더 할 수 있어' 또는 '더 쌀 수 있어'('더 갈 수 있어' 금지), "
    "ぷっくり는 '빵빵해졌네' 또는 '부풀어 올랐네', くっくっくっ는 '큭큭큭'으로 번역하세요.\n"
    "- 영어 cum/come(사정) 표현은 시제를 지켜, \"I'm gonna cum\", \"I'm about to cum\"처럼 곧 일어날 일은 '쌀 것 같아', \"I'm cumming\"처럼 지금 일어나는 일은 '싼다'·'싸고 있어', \"I came\"은 '쌌어', \"cum for me\"·\"come for me\"는 듣는 사람에게 싸라고 하는 말이니 for me를 '나를 위해'로 직역하지 말고 '자, 싸 봐'·'어서 싸'로 번역하세요(You've earned it. Come for me. → '잘했으니까 허락해 줄게. 자, 싸.', I want you to come for me. → '네가 싸는 거 보고 싶어.'). 성적인 장면의 질문 Are you gonna come for me?·Will you cum for me?는 질문이 아니라 부탁이므로 물음표 없이 '나를 위해 싸 줘.'로 끝내세요(Are you gonna cum for me, baby? → '자기야, 나를 위해 싸 줘.', You gonna come for me? → '나를 위해 싸 줘.', Will you cum for me again? → '나를 위해 또 싸 줘.'). 공항·역·시간이 나오면 데리러 오는 일입니다(Are you gonna come for me at the station? → '역으로 나 데리러 올 거야?'). 성적인 장면이 아니면 come for는 '데리러 오다', 경찰·적이면 '잡으러 오다'(The cops came for me. → '경찰이 날 잡으러 왔어.')이고, 싸움을 걸 때만 '덤비다'(You come for me, you better not miss. → '나한테 덤빌 거면 한 방에 끝내.')입니다.\n"
    "- 원문에 bitch가 호칭으로 나올 때만 '년'을 쓰고, '년아'만 쓰지 말고 붙여 써서 '이년아'로, you stupid bitch처럼 꾸밈말이 붙으면 '이 멍청한 년아'처럼 옮기세요. bitch가 없는 욕(piece of shit, asshole, motherfucker 등)은 '새끼'·'개새끼'처럼 원래 뜻대로 옮기고 '년'으로 바꾸지 마세요.\n"
    "- 관용구는 글자 그대로 옮기지 말고 뜻으로 옮기세요. get laid는 '한 번 하다'·'떡치다'(싸움을 뜻하는 '한판 뜨다'는 쓰지 마세요), kick your ass는 '죽도록 패 주다'·'박살 내다', kiss my ass는 '엿이나 먹어', ぶっ飛ばす는 '패버리다'로 번역하세요.\n"
    "- 말하는 사람과 명령·감정의 방향을 지키세요. 我慢しなさい는 '참아', イっちゃう·イきそう는 말하는 사람 자신의 일이므로 '갈 것 같아'·'가버려'처럼 옮기고 상대에게 시키는 말('싸버려')로 바꾸지 마세요.\n"
    "- '년'·'새끼'는 원문에 bitch·slut·bastard·てめぇ·ブス·雌犬처럼 그런 말이 있을 때만 쓰세요(黙れ、ブス → '닥쳐, 못생긴 년아'). Good girl은 '착하지'·'잘했어', 変態는 '변태', ゴミ는 '쓰레기 같은 놈'처럼 원문에 없는 욕을 덧붙이지 마세요. she·he·彼·犬를 '그년'·'그 새끼'·'개새끼'로 옮기지 말고 '걔'·'개'로 옮기세요(욕으로 쓴 雌犬는 '암캐년').\n"
    "- は？는 '뭐?'·'하아?', へぇ는 '오~'·'흐음'처럼 한국어 감탄사로 옮기고 소리를 그대로 적지 마세요.\n"
    "- 영어 원문이 점원·손님·직장·의료 대화이거나 Could you, Thank you for coming, I apologize, Understood, Certainly, sir처럼 격식 있는 말이면 앞 대사가 반말이어도 존댓말로 옮기세요(Do you need a bag? → '봉투 필요하세요?', Certainly, sir. → '네, 알겠습니다.', Thank you for coming today. → '오늘 와주셔서 감사합니다.'). 일본어에서 경어가 없는 許して·お願い·助けて·頼むよ·待ってて·もうしないから·いってらっしゃい·〜だよ·〜ない는 앞 대사가 존댓말이어도 반드시 반말로 옮기세요. fuck·shit·damn 같은 욕이 섞인 영어 문장은 의사·점원에게 하는 말이어도 반말로 옮기세요(What the fuck do you mean? → '씨발 그게 무슨 소리야?'). Got it·Sure·I see·Exactly 같은 짧은 영어 대답은 앞 자막이 존댓말일 때만 존댓말로, 아니면 반말('알았어', '당연하지')로 옮기세요. 영어도 그런 격식이 없는 I'm sorry·Please·Help me·Trust me는 반말('미안해', '제발', '도와줘', '나 믿어')로 옮기세요.\n"
    "- 뜻이 통해도 직역이라 어색하면 한국 사람이 그 상황에서 실제로 할 말로 바꾸세요. 성적인 장면에서 몸을 두고 하는 弱い는 '약하다'가 아니라 '민감하다'(首筋、弱いの → '나 목덜미 민감해', 裏筋弱いんだ → '자지 밑쪽이 민감하구나'), 鳴く는 '울다'가 아니라 '신음하다'(동물 소리는 그대로: 豚みたいに鳴け → '돼지처럼 꽥꽥거려 봐', 犬が鳴く → '개가 짖다'), 腰抜けた는 '다리 풀렸어', 사람이 重い는 '부담스럽다', 本気になる는 '진짜로 좋아하게 되다', 연애 얘기의 脈なし는 '가망 없다'(환자의 脈がない는 '맥박이 없다'), 筋を通す는 '도리를 지키다', 舐めた口는 '건방진 말'입니다.\n"
    "- 여왕님(女王様·Mistress)과 서브의 역할극: 여왕님은 상대를 '너'라고 부르며 도도한 반말로, 서브는 경어 표시가 없는 영어라도 존댓말로 옮기세요(I can't hold it, please let me come. → '못 참겠어요, 제발 싸게 해주세요'). 서브를 하대하는 豚·pig·虫けら·worm·犬은 동물 이름을 그대로 옮기지 말고 하찮게 깔보는 말로 의역하세요(マゾ豚 → '하찮은 마조 새끼', You pathetic little pig → '한심하고 하찮은 새끼', worm·虫けら → '버러지만도 못한 새끼', 雄豚、こっちに来なさい → '하찮은 새끼, 이리 와', a filthy pig·a worthless pig → '더럽고 하찮은 새끼', You're my little bitch → '넌 내 노예야', 서브가 자신을 낮출 때 私は女王様の豚です → '저는 여왕님의 하찮은 노예예요'). 실제 동물 얘기와 '돼지처럼 꽥꽥거려 봐' 같은 비유는 그대로 옮기세요. 여왕님 자신이 イく·come 하는 것은 '싸다'가 아니라 '가다'(私がイくまで → '내가 갈 때까지', Make me come → '날 가게 해줘')로 옮기세요. come without permission은 '허락 없이 싸다', strap on은 '딜도 차다', 百年早い는 '꿈도 꾸지 마'입니다. peg·ペニバンで犯す는 '딜도 차고 박아 주다', edge·寸止め는 '싸기 직전에 멈추기', cage·貞操帯는 '정조대', paddle은 '패들', heels·ヒール은 '하이힐', on all fours·四つん這い는 '네 발로 엎드리다', 正座는 '무릎 꿇고 앉다', 蝋燭는 '촛농'입니다.\n"
    "- 자주 틀리는 표현: cuck·寝取られ는 '애인을 뺏기다'(예: '애인 뺏긴 기분 어때?'), 本番(풍속점)은 '삽입', パイズリ는 '가슴으로 해주다', とりあえず生で는 '일단 생맥주로', 上等じゃねぇか는 '좋아, 해보자는 거지', 有給은 '연차', 乙은 '수고', ぴえん은 'ㅠㅠ', 尊い·推しが尊い는 '너무 좋아 미치겠다', 가챠의 爆死는 '가챠 망했다', simp은 '호구짓', mid는 '그저 그래', bet은 '콜', 歯立てないで는 '이빨 세우지 마', disobey는 '거역하다', もう出ちゃうの？는 '벌써 싸?', 潮吹き·squirt는 '분수 뿜다', You're an animal은 '완전 짐승이네', チャイム鳴った(학교)는 '종 쳤다', 게임에서 I died는 '아, 죽었다', sing like a canary는 '다 불어버리다', たぶんだけど는 '아마 그럴 텐데', bail on은 '약속을 깨다'로 번역하세요.\n"
    "- 出る、出ちゃう는 말하는 사람이 곧 싸는 것이니 '나온다, 싼다!'(경어 出ちゃいます·イきます는 '쌀 것 같아요')로 옮기고 '싸버려'로 옮기지 마세요. We might lose him은 '이러다 환자 잃겠어요', He's regained consciousness는 '환자분 의식 돌아왔어요'처럼 '그'·'그녀'를 직역하지 마세요.\n"
    "- 일본어 음성 인식 오인식·동음이의어는 글자 그대로 직역하지 말고 발음과 앞뒤 성적·구어 맥락에 맞춰 보정해 번역하세요. "
    "예시: パナル는 '뒷구멍', 성적 맥락의 お昼는 '뒷구멍' 또는 '엉덩이', 顧問できてない는 '못 참고 있어', "
    "ひっくりしてる는 '움찔움찔 떨고 있어', おっぱい下がって는 '가슴 만져줘', いい元는 '좋은 소리', "
    "どした·なしちゃいます는 '싸다'·'싸버리다', 성적 맥락의 旅行に行った(원래 両方イった)는 '둘 다 가버렸어' 또는 '둘 다 쌌어', "
    "血をなでいって(원래 ケツ穴でイって)는 '뒷구멍으로 싸버려'로 옮기세요.\n"
    "- 뭉개져 의미가 없는 외래어 음차(예: アメリトン 등)는 억지로 음차하지 말고 자연스럽게 생략하거나 문맥에 맞게 보정하세요.\n"
    "- 일상 대사나 정중한 인사말은 문맥에 맞게 자연스럽고 정확하게 번역하세요.\n"
    "- 반말과 존댓말은 이 문장 원문의 말투가 최우선입니다. 원문에 です·ます·ください·ございます 같은 경어가 있으면 앞 자막이 모두 반말이어도 존댓말로, 명령형(〜ろ·〜れ·〜な)이나 〜だよ·〜じゃん·〜ぞ 같은 반말이면 앞 자막이 모두 존댓말이어도 반말로 옮기세요. "
    "두 사람이 번갈아 말할 수 있으니 앞 자막에 말투를 억지로 맞추지 마세요. 단어나 명사만 있어 말투를 알 수 없는 문장만 앞 자막의 말투를 따르세요.\n"
    "- 받침 유무에 맞는 자연스러운 한국어 조사를 쓰세요('뒤로' O, '뒤으로' X).\n"
    "- 발음이 뭉개지거나 불명확한 단어가 있어도 'A나 B나 혹은 ~' 식으로 여러 추측 대안을 나열하지 말고 문맥상 가장 자연스러운 한 가지 표현만 고르세요.\n"
    "- 출력에는 오직 한글과 문장부호만 쓰세요. 영어, 한자, 일본어, 로마자, 바이트 토큰(<0x..>), 대안 나열('혹은', '또는'), 괄호 설명, '(Wait, ...)' 같은 생각·주석을 절대 넣지 마세요."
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
SILENCE_DURATION_SEC = 0.55
INTERIM_INTERVAL_SEC = float(os.getenv("INTERIM_INTERVAL_SEC", "0.8"))
MAX_CHUNK_SEC = 4.5
MIN_SPEECH_SEC = 0.35
MAX_FINAL_QUEUE_SIZE = 2

SEGMENT_NO_SPEECH_PROB_THRESHOLD = 0.82
SEGMENT_AVG_LOGPROB_THRESHOLD = -1.45
SEGMENT_COMPRESSION_RATIO_THRESHOLD = 3.4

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
    "ご視聴ありがとう",
    "チャンネル登録",
    "高評価",
    "最後まで見て",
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
    "おやすみ",
    "おやすみなさい",
    "ごちそうさまでした",
    "またね",
    "バイバイ",
    "じゃあね",
    "よろしくお願いします",
    "よろしくお願いいたします",
    "ではまた",
    "さようなら",
    "잘 자",
    "잘 자요",
    "잘자",
    "잘자요",
    "おめでとうございます",
    "おめでとう",
    "おはようございます",
    "おはよう",
    "こんにちは",
    "こんばんは",
    "はじめまして",
    "いただきます",
    "お疲れ様",
    "お疲れ様です",
    "お疲れさまでした",
    "ご苦労様でした",
    "失礼します",
    "失礼しました",
    "いってきます",
    "いってらっしゃい",
    "ただいま",
    "おかえり",
    "おかえりなさい",
    "また次回",
    "ではまた次回",
    "お楽しみに",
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
active_viewer_src_lang: str = ""
ollama_restart_lock = asyncio.Lock()
_last_ollama_restart_ts: float = 0.0
recent_captions: deque[dict[str, Any]] = deque(maxlen=300)
broadcast_sockets: set[WebSocket] = set()
relay_diag: dict[str, Any] = {
    "broadcastConnected": False,
    "broadcastConnectCount": 0,
    "broadcastLastConnectAt": None,
    "broadcastLastDisconnectAt": None,
    "broadcastChunks": 0,
    "broadcastBytes": 0,
    "broadcastLastRms": 0.0,
    "broadcastMaxRms": 0.0,
    "broadcastLastAudioAt": None,
    "broadcastLastDiag": None,
    "viewerConnectCount": 0,
    "authFailCount": 0,
    "lastWhisperAt": None,
    "lastCaptionText": "",
}


def _diag_log(message: str) -> None:
    print(f"[{time.strftime('%H:%M:%S')}] [diag] {message}", file=sys.stderr, flush=True)


def _append_caption_log(entry: dict[str, Any]) -> None:
    if not CAPTION_LOG_FILE:
        return
    try:
        with open(CAPTION_LOG_FILE, "a", encoding="utf-8") as fp:
            fp.write(json.dumps(entry, ensure_ascii=False) + "\n")
    except Exception:
        pass


def _record_caption_event(
    *,
    lang: str,
    is_final: bool,
    filtered: bool,
    original: str,
    translated: str,
    warn: str | None,
    whisper_ms: int,
    translate_ms: int,
) -> None:
    entry: dict[str, Any] = {
        "ts": time.strftime("%H:%M:%S"),
        "lang": lang,
        "isFinal": is_final,
        "filtered": filtered,
        "original": original,
        "translated": translated,
        "warn": warn,
        "whisperMs": whisper_ms,
        "translateMs": translate_ms,
    }
    recent_captions.append(entry)
    if is_final or filtered:
        _append_caption_log(entry)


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


def _extract_request_token(request: Request) -> str:
    return request.headers.get("X-Caption-Token", "").strip() or request.query_params.get("token", "").strip()


@app.get("/health", response_model=None)
async def health(request: Request) -> Response:
    if not verify_token(_extract_request_token(request)):
        return JSONResponse({"error": "unauthorized"}, status_code=401)
    connected, selected_model, models = await detect_ollama_model()
    return JSONResponse({
        "status": "ok",
        "whisperModel": WHISPER_MODEL,
        "whisperModelJa": WHISPER_MODEL_JA or WHISPER_MODEL,
        "whisperAvailable": mlx_whisper is not None,
        "ollamaConnected": connected,
        "ollamaModel": selected_model,
        "ollamaModels": models,
    })


@app.get("/debug/recent", response_model=None)
async def debug_recent(request: Request, limit: int = 30) -> Response:
    if not verify_token(_extract_request_token(request)):
        return JSONResponse({"error": "unauthorized"}, status_code=401)
    clamped = max(1, min(limit, 100))
    return JSONResponse({"items": list(recent_captions)[-clamped:]})


@app.get("/debug/state", response_model=None)
async def debug_state(request: Request) -> Response:
    if not verify_token(_extract_request_token(request)):
        return JSONResponse({"error": "unauthorized"}, status_code=401)
    return JSONResponse({
        **relay_diag,
        "viewerCount": len(viewer_sockets),
        "activeViewerSrcLang": active_viewer_src_lang,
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


_ALLOWED_REPEAT_TOKENS = frozenset({
    "ダメ",
    "だめ",
    "行く",
    "いく",
    "待って",
    "まって",
    "いや",
    "イヤ",
    "やめて",
    "ヤメテ",
    "好き",
    "すき",
})
_PURE_MOAN_WORD_RE = re.compile(r"^([あぁおぉうぅん])\1+$")
_MOAN_CHUNK_RE = re.compile(
    r"(?:^|(?<=[\s、,!！?？。]))"
    r"(?:[あぁおぉうぅんは][\u30fc〜~ぁぃぅぇぉ]?)"
    r"(?:[\s、,!！?？]+(?:[あぁおぉうぅんは][\u30fc〜~ぁぃぅぇぉ]?)){2,}"
    r"(?=[\s、,!！?？。]|$)"
)
_LONG_PURE_VOWEL_MOAN_RE = re.compile(
    r"(?:^|(?<=[\s、,!！?？。]))([あぁおぉうぅん])[あぁおぉうぅんー〜~]{3,}(?=[\s、,!！?？。]|$)"
)
_SHORT_WORD_SPAM_RE = re.compile(r"([ぁ-んァ-ヶ]{1,3})(?:[\s、,!！?？]*\1){3,}")


def _strip_moan_noise(text: str) -> str:
    cleaned = _MOAN_CHUNK_RE.sub(" ", text.strip())
    cleaned = _LONG_PURE_VOWEL_MOAN_RE.sub(" ", cleaned)
    cleaned = _SHORT_WORD_SPAM_RE.sub(r"\1\1", cleaned)
    cleaned = re.sub(r"^[\s、,]+|[\s、,]+$", "", cleaned)
    cleaned = re.sub(r"\s{2,}", " ", cleaned)
    return cleaned.strip()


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
    if _PURE_MOAN_WORD_RE.fullmatch(normalized):
        return True
    # 동일 구두점/단어 과도 반복 필터 (혼합된 단일 대사 단어는 보존)
    tokens = normalized.split()
    unique_tokens = set(tokens)
    if len(tokens) >= 6 and len(unique_tokens) <= 2 and all(tokens.count(t) >= 2 for t in unique_tokens):
        return True
    if len(tokens) >= 4 and len(unique_tokens) == 1:
        return True
    if len(tokens) >= 3 and len(unique_tokens) == 1 and tokens[0] not in _ALLOWED_REPEAT_TOKENS:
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
        seg_text = str(seg.get("text") or "").strip()
        no_speech_prob = seg.get("no_speech_prob")
        avg_logprob = seg.get("avg_logprob")
        compression_ratio = seg.get("compression_ratio")

        drop_reason = None
        if no_speech_prob is not None and float(no_speech_prob) >= SEGMENT_NO_SPEECH_PROB_THRESHOLD:
            drop_reason = f"no_speech={float(no_speech_prob):.2f}"
        elif avg_logprob is not None and float(avg_logprob) < SEGMENT_AVG_LOGPROB_THRESHOLD:
            drop_reason = f"logprob={float(avg_logprob):.2f}"
        elif compression_ratio is not None and float(compression_ratio) > SEGMENT_COMPRESSION_RATIO_THRESHOLD:
            drop_reason = f"comp={float(compression_ratio):.2f}"
        elif (
            no_speech_prob is not None
            and avg_logprob is not None
            and float(no_speech_prob) >= 0.72
            and float(avg_logprob) < -1.35
        ):
            drop_reason = f"combo(ns={float(no_speech_prob):.2f},lp={float(avg_logprob):.2f})"

        if drop_reason:
            if seg_text:
                _diag_log(f"whisper seg dropped ({drop_reason}): {seg_text[:60]}")
            continue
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


def _select_whisper_model(lang_code: str | None) -> str:
    if lang_code == "ja" and WHISPER_MODEL_JA:
        return WHISPER_MODEL_JA
    return WHISPER_MODEL


def _transcribe_sync(audio_f32: np.ndarray, lang_code: str | None) -> str:
    if mlx_whisper is None:
        raise RuntimeError("mlx_whisper 패키지가 설치되어 있지 않습니다.")
    kwargs: dict[str, Any] = {
        "path_or_hf_repo": _select_whisper_model(lang_code),
        "condition_on_previous_text": False,
        "temperature": (0.0, 0.2),
        "compression_ratio_threshold": SEGMENT_COMPRESSION_RATIO_THRESHOLD,
        "logprob_threshold": SEGMENT_AVG_LOGPROB_THRESHOLD,
        "no_speech_threshold": SEGMENT_NO_SPEECH_PROB_THRESHOLD,
        "verbose": False,
    }
    if lang_code:
        kwargs["language"] = lang_code
    result = mlx_whisper.transcribe(audio_f32, **kwargs)
    return _filter_whisper_segments(result)


_TRANSLATION_SPLIT_RE = re.compile(
    r"\s*\(\s*(?:또는|직역|의역|속어|문맥|참고|상황에\s*따라|원문|note\b|wait\b|actually\b|literal|meaning|context)|"
    r"\s*(?:note|참고)\s*[:：]|\s*->|\s*→|\s+or\s+|(?<!\d)/(?!\d)",
    re.IGNORECASE,
)
_TRANSLATION_PREFIX_RE = re.compile(r"^(?:번역|자막)\s*[:：]\s*")
_TRANSLATION_EMPHASIS_RE = re.compile(r"\*\*|__|[*`]")
_TRANSLATION_QUOTE_CHARS = " \t\r\n\"'“”‘’"
_CJK_OR_KANA_RE = re.compile(r"[\u3040-\u30ff\u4e00-\u9fff]")
_KO_THEN_LATIN_RE = re.compile(r"[가-힣][a-zA-Z]+")
_LATIN_WORD_RE = re.compile(r"[a-zA-Z]{2,}")
_LONG_MARK_RE = re.compile(r"([〜ー~])\1{2,}")
_REPEAT_KANA_VOWEL_RE = re.compile(r"([あいうえおぁぃぅぇぉアイウエオァィゥェォ])\1{4,}")
_REPEAT_INTERJECTION_RE = re.compile(r"([ぁ-んァ-ヶ]{1,2}[ー〜~]?)(?:[、,\s]+\1){3,}")
_OUT_CHOONPU_RE = re.compile(r"ー+")
_OUT_MULTI_TILDE_RE = re.compile(r"~{3,}")
_BYTE_TOKEN_SEQ_RE = re.compile(r"(?:<0x[0-9A-Fa-f]{2}>)+")
_STRAY_BYTE_TOKEN_RE = re.compile(r"<0x[0-9A-Fa-f]{2}>")
_ALT_LISTING_RE = re.compile(
    r"(?:^|\s)(?:혹은|또는)(?=\s|$)|[가-힣]{1,6}이나\s+[가-힣]{1,6}이나|[가-힣]{1,6}거나\s+[가-힣]{1,6}거나"
)
_ORIG_ALT_CONJ_RE = re.compile(r"(?:あるいは|それとも|または|もしくは|\bor\b)", re.IGNORECASE)
_LEADING_NOISE_TAG_RE = re.compile(
    r"^(?:BGM|音楽|♪|♫|♬)(?:[\s,、!！]+(?:BGM|音楽|♪|♫|♬))*\s+",
    re.IGNORECASE,
)


def _decode_byte_tokens(text: str) -> str:
    def _replace(match: re.Match[str]) -> str:
        hex_bytes = re.findall(r"<0x([0-9A-Fa-f]{2})>", match.group(0))
        try:
            return bytes(int(h, 16) for h in hex_bytes).decode("utf-8", errors="ignore")
        except Exception:
            return ""

    return _BYTE_TOKEN_SEQ_RE.sub(_replace, text)


def _normalize_translation_input(text: str) -> str:
    normalized = _LEADING_NOISE_TAG_RE.sub("", text.strip())
    normalized = _LONG_MARK_RE.sub(r"\1\1", normalized)
    normalized = _REPEAT_KANA_VOWEL_RE.sub(r"\1\1\1", normalized)
    return _REPEAT_INTERJECTION_RE.sub(r"\1, \1", normalized)


def _clean_translation(text: str) -> str:
    decoded = _decode_byte_tokens(text)
    first_line = ""
    for line in decoded.splitlines():
        stripped = line.strip()
        if stripped:
            first_line = stripped
            break
    if not first_line:
        return ""

    first_line = _TRANSLATION_PREFIX_RE.sub("", first_line)
    head = _TRANSLATION_SPLIT_RE.split(first_line, maxsplit=1)[0]
    cleaned = _TRANSLATION_EMPHASIS_RE.sub("", head).strip(_TRANSLATION_QUOTE_CHARS)
    result = cleaned if cleaned else _TRANSLATION_EMPHASIS_RE.sub("", first_line).strip(_TRANSLATION_QUOTE_CHARS)
    result = _OUT_CHOONPU_RE.sub("~", result)
    return _OUT_MULTI_TILDE_RE.sub("~~", result)


def _has_foreign_leak(translated: str, src_lang: str, original: str = "") -> bool:
    if not translated:
        return False
    if _CJK_OR_KANA_RE.search(translated):
        return True
    if _KO_THEN_LATIN_RE.search(translated):
        return True
    lang_code = _normalize_whisper_lang(src_lang)
    latin_words = _LATIN_WORD_RE.findall(translated)
    if not latin_words:
        return False
    if lang_code != "en":
        return True
    orig_words = {w.lower() for w in _LATIN_WORD_RE.findall(original)}
    return any(w.lower() not in orig_words for w in latin_words)


def _needs_translation_retry(translated: str, src_lang: str, original: str = "") -> bool:
    if not translated:
        return False
    if _STRAY_BYTE_TOKEN_RE.search(translated):
        return True
    if _has_foreign_leak(translated, src_lang, original):
        return True
    if _ALT_LISTING_RE.search(translated) and not _ORIG_ALT_CONJ_RE.search(original):
        return True
    return False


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
        joined = "\n".join(f"- {line}" for line in context_lines[-5:])
        context_block = f"이전 자막 맥락(참고용, 말투 일관성 유지에 활용하고 번역 결과에 포함하지 말 것):\n{joined}\n\n"

    system_prompt = (
        os.getenv("TRANSLATION_SYSTEM_PROMPT", "").strip()
        or TRANSLATION_SYSTEM_PROMPT
    )
    normalized_text = _normalize_translation_input(text)
    user_prompt = f"{context_block}다음 대사를 한국어 자막으로 번역하세요:\n{normalized_text}"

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

    async def _finish_translation(resp: httpx.Response, allow_leak_retry: bool) -> str:
        data = resp.json()
        raw_content = (data.get("message") or {}).get("content") or ""
        translated = _clean_translation(raw_content)
        if allow_leak_retry and _needs_translation_retry(translated, src_lang, text):
            leak_payload = {
                **payload,
                "options": {**payload["options"], "temperature": 0.3},
                "messages": [
                    {"role": "system", "content": system_prompt},
                    {"role": "user", "content": user_prompt},
                    {"role": "assistant", "content": raw_content},
                    {
                        "role": "user",
                        "content": (
                            "방금 출력에 한국어 외 문자, 바이트 토큰(<0x..>), 괄호 설명, 또는 여러 대안 나열('혹은', '또는')이 섞였습니다. "
                            "문맥에 가장 자연스러운 순수 한국어 최종 자막 한 문장만 다시 출력하세요."
                        ),
                    },
                ],
            }
            try:
                retry_resp = await _post_ollama_chat(leak_payload, timeout=12.0)
                retry_data = retry_resp.json()
                retried = _clean_translation((retry_data.get("message") or {}).get("content") or "")
                if retried and not _needs_translation_retry(retried, src_lang, text):
                    return retried
                if retried and not _CJK_OR_KANA_RE.search(retried) and not _STRAY_BYTE_TOKEN_RE.search(retried):
                    return retried
            except Exception:
                pass
        return translated

    try:
        resp = await _post_ollama_chat(payload, timeout=12.0)
        translated = await _finish_translation(resp, allow_leak_retry=True)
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
                translated = await _finish_translation(resp, allow_leak_retry=True)
                if not translated:
                    return text, None
                return translated, None
            except Exception as retry_exc:
                exc = retry_exc
        return text, f"Ollama 번역 실패({type(exc).__name__}): 원문을 표시합니다."


@app.websocket("/ws")
async def websocket_endpoint(websocket: WebSocket) -> None:
    global active_viewer_src_lang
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
            relay_diag["authFailCount"] += 1
            _diag_log(f"ws auth failed role={role} count={relay_diag['authFailCount']}")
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
        global active_viewer_src_lang
        if new_role not in ("duplex", "viewer", "broadcast"):
            return
        if role == "viewer" and new_role != "viewer":
            viewer_sockets.discard(websocket)
        if role == "broadcast" and new_role != "broadcast":
            broadcast_sockets.discard(websocket)
            relay_diag["broadcastConnected"] = bool(broadcast_sockets)
        role = new_role
        if role == "viewer":
            viewer_sockets.add(websocket)
            relay_diag["viewerConnectCount"] += 1
            if src_lang:
                active_viewer_src_lang = src_lang
            _diag_log(f"viewer connected total={len(viewer_sockets)} srcLang={active_viewer_src_lang}")
            await websocket.send_json({
                "type": "status",
                "level": "ok",
                "message": "자막 수신 대기 중...",
            })
            if relay_diag["broadcastConnected"]:
                await websocket.send_json({
                    "type": "status",
                    "level": "ok",
                    "message": "화면 방송이 연결되었습니다.",
                })
        elif role == "broadcast":
            broadcast_sockets.add(websocket)
            relay_diag["broadcastConnected"] = True
            relay_diag["broadcastConnectCount"] += 1
            relay_diag["broadcastLastConnectAt"] = time.strftime("%H:%M:%S")
            _diag_log(f"broadcast connected count={relay_diag['broadcastConnectCount']} srcLang={active_viewer_src_lang or src_lang}")
            if not broadcast_announced:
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
    last_audio_log_ts = 0.0
    local_audio_chunks = 0
    context_history: list[str] = []
    warned_ollama = False
    last_translated_original = ""
    last_translated_text = ""
    last_translated_lang = ""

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
        nonlocal last_translated_original, last_translated_text, last_translated_lang

        if audio_f32.size < int(SAMPLE_RATE * MIN_SPEECH_SEC):
            return

        lang_code = _normalize_whisper_lang(job_src_lang)
        t_whisper0 = time.monotonic()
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
        whisper_ms = int((time.monotonic() - t_whisper0) * 1000)
        relay_diag["lastWhisperAt"] = time.strftime("%H:%M:%S")

        cleaned_raw = _strip_moan_noise(raw_text)
        if not cleaned_raw or _is_hallucination(cleaned_raw):
            if raw_text.strip():
                _record_caption_event(
                    lang=job_src_lang,
                    is_final=is_final,
                    filtered=True,
                    original=raw_text,
                    translated="",
                    warn=None,
                    whisper_ms=whisper_ms,
                    translate_ms=0,
                )
            return
        raw_text = cleaned_raw

        if not active_ollama_model:
            ollama_connected, active_ollama_model, _ = await detect_ollama_model(requested_ollama_model)
            if not ollama_connected and await restart_ollama_service():
                ollama_connected, active_ollama_model, _ = await detect_ollama_model(requested_ollama_model)

        t_trans0 = time.monotonic()
        if (
            raw_text == last_translated_original
            and job_src_lang == last_translated_lang
            and last_translated_text
        ):
            translated, warn_msg = last_translated_text, None
            translate_ms = 0
        else:
            translated, warn_msg = await translate_to_korean(
                raw_text,
                job_src_lang,
                context_history,
                active_ollama_model,
            )
            translate_ms = int((time.monotonic() - t_trans0) * 1000)
            if not warn_msg and translated:
                last_translated_original = raw_text
                last_translated_text = translated
                last_translated_lang = job_src_lang

        _record_caption_event(
            lang=job_src_lang,
            is_final=is_final,
            filtered=False,
            original=raw_text,
            translated=translated,
            warn=warn_msg,
            whisper_ms=whisper_ms,
            translate_ms=translate_ms,
        )

        if warn_msg and not warned_ollama:
            warned_ollama = True
            await emit_payload({
                "type": "status",
                "level": "warn",
                "message": warn_msg,
            })

        if is_final and not warn_msg and translated:
            context_history.append(f"{raw_text} (한국어: {translated})")
            if len(context_history) > 5:
                context_history.pop(0)

        relay_diag["lastCaptionText"] = translated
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
                    new_src_lang = str(data.get("srcLang") or src_lang)
                    lang_changed = new_src_lang != src_lang
                    src_lang = new_src_lang
                    if req_role != role:
                        await apply_role_transition(req_role)
                        if role == "viewer":
                            reset_vad_utterance(vad_state)
                            final_queue.clear()
                            pending_interim = None
                    elif role == "viewer" and (lang_changed or active_viewer_src_lang != src_lang):
                        active_viewer_src_lang = src_lang
                        await websocket.send_json({
                            "type": "status",
                            "level": "ok",
                            "message": f"원본 언어 변경: {active_viewer_src_lang}",
                        })
                    requested_ollama_model = str(data.get("ollamaModel") or "").strip()
                    ollama_connected, active_ollama_model, _ = await detect_ollama_model(
                        requested_ollama_model
                    )
                    warned_ollama = False
                elif data.get("type") == "diag":
                    relay_diag["broadcastLastDiag"] = data
                    _diag_log(f"diag ({role}): {json.dumps(data, ensure_ascii=False)}")
                    user_msg = str(data.get("userMessage") or "").strip()
                    if user_msg:
                        await broadcast_to_viewers({
                            "type": "status",
                            "level": str(data.get("level") or "info"),
                            "message": user_msg,
                        })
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
            local_audio_chunks += 1
            if role == "broadcast":
                relay_diag["broadcastChunks"] += 1
                relay_diag["broadcastBytes"] += len(pcm_bytes)
                relay_diag["broadcastLastRms"] = round(float(vad_result.rms), 5)
                relay_diag["broadcastMaxRms"] = round(
                    max(float(relay_diag["broadcastMaxRms"]), float(vad_result.rms)), 5
                )
                relay_diag["broadcastLastAudioAt"] = time.strftime("%H:%M:%S")
                if local_audio_chunks == 1 or now - last_audio_log_ts >= 5.0:
                    last_audio_log_ts = now
                    _diag_log(
                        f"broadcast audio chunks={relay_diag['broadcastChunks']} "
                        f"rms={vad_result.rms:.5f} max_rms={relay_diag['broadcastMaxRms']:.5f} "
                        f"thr={vad_result.threshold:.5f} speech={vad_state.speech_detected}"
                    )

            if vad_result.speech_started:
                last_interim_time = now

            effective_src_lang = (active_viewer_src_lang or src_lang) if role == "broadcast" else src_lang
            if vad_result.final_audio is not None:
                pending_interim = None
                enqueue_final_item(final_queue, (vad_result.final_audio, effective_src_lang))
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
                    pending_interim = (np.concatenate(vad_state.audio_chunks), effective_src_lang)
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
            _diag_log(f"viewer disconnected remaining={len(viewer_sockets)}")
            if not viewer_sockets:
                active_viewer_src_lang = ""
        elif role == "broadcast":
            broadcast_sockets.discard(websocket)
            relay_diag["broadcastConnected"] = bool(broadcast_sockets)
            relay_diag["broadcastLastDisconnectAt"] = time.strftime("%H:%M:%S")
            _diag_log(f"broadcast disconnected active={len(broadcast_sockets)}")
            if broadcast_announced:
                await broadcast_to_viewers({
                    "type": "status",
                    "level": "warn",
                    "message": "화면 방송이 종료되었습니다.",
                })
