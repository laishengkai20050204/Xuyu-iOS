"""手机端内置流媒体音乐播控引擎（Option A）。

- 音源解析：优先酷我公开搜索接口（国内直连 ~0.2s），自动跳过试听/VIP 截断片段，
  仅选择完整公开音频流；失败时自动回退网易云公开搜索接口；也支持直接播放公开 HTTP(S) 音频 URL。
- 本地缓存：缓存至 `/var/lib/xuyu/media_cache`（默认上限 250 MB，LRU 自动清理），
  通过 HMAC-SHA256 签名链接 `/v2/media/stream/{track_id}?sig=...&exp=...` 提供
  完整 HTTP 206 Range 断点续传与进度拖拽支持。
- 指令总线：维护 per-user 递增 `cmd_seq` 队列，同时经 `voice-stream` SSE 与
  `GET /v2/media/commands?after=<seq>` 双通道下发到 iOS / Desktop 客户端。
"""
from __future__ import annotations

import ast
import hashlib
import hmac
import html
import json
import os
import re
import secrets
import threading
import time
import urllib.parse
import urllib.request
from collections import deque
from concurrent.futures import ThreadPoolExecutor
from dataclasses import dataclass, field
from typing import Any

from .config import DATA_ROOT, log

MEDIA_CACHE_DIR = os.path.join(DATA_ROOT, "media_cache")
HMAC_KEY_PATH = os.path.join(DATA_ROOT, ".media_hmac_key")
MAX_CACHE_BYTES = 250 * 1024 * 1024  # 250 MB LRU 上限
MAX_TRACK_BYTES = 35 * 1024 * 1024   # 单首上限 35 MB
MAX_DURATION_SEC = 900               # 单首上限 15 分钟
URL_SIG_TTL_SEC = 12 * 3600          # 签名有效期 12 小时
QUERY_CACHE_TTL_SEC = 6 * 3600

_UA = (
    "Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) "
    "AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Mobile/15E148 Safari/604.1"
)
_DIRECT_OPENER = urllib.request.build_opener(urllib.request.ProxyHandler({}))

_ALLOWED_ACTIONS = {
    "play", "enqueue", "set_playlist", "enqueue_batch",
    "pause", "resume", "stop", "next", "prev", "volume", "seek", "status",
    "mode", "play_mode", "set_mode", "play_index", "remove", "remove_track",
    "clear", "clear_queue",
}

PLAY_MODE_LABELS: dict[str, str] = {
    "list_loop": "列表循环",
    "sequence": "顺序播放",
    "single_loop": "单曲循环",
    "shuffle": "随机播放",
}

_PLAY_MODE_ALIASES: dict[str, str] = {
    "list_loop": "list_loop",
    "list": "list_loop",
    "loop": "list_loop",
    "repeat_all": "list_loop",
    "all": "list_loop",
    "cycle": "list_loop",
    "列表循环": "list_loop",
    "循环播放": "list_loop",
    "循环": "list_loop",
    "全部循环": "list_loop",
    "sequence": "sequence",
    "sequential": "sequence",
    "order": "sequence",
    "ordered": "sequence",
    "in_order": "sequence",
    "顺序": "sequence",
    "顺序播放": "sequence",
    "single_loop": "single_loop",
    "single": "single_loop",
    "repeat_one": "single_loop",
    "one": "single_loop",
    "单曲": "single_loop",
    "单曲循环": "single_loop",
    "shuffle": "shuffle",
    "random": "shuffle",
    "rand": "shuffle",
    "随机": "shuffle",
    "随机播放": "shuffle",
}


def normalize_play_mode(raw: Any) -> str | None:
    if raw is None:
        return None
    s = str(raw).strip().lower()
    if not s:
        return None
    return _PLAY_MODE_ALIASES.get(s) or _PLAY_MODE_ALIASES.get(str(raw).strip())


def _normalize_queries(queries: Any) -> list[str]:
    items: list[Any]
    if queries is None:
        return []
    if isinstance(queries, str):
        raw = queries.strip()
        if not raw:
            return []
        if raw.startswith("["):
            try:
                parsed = json.loads(raw)
                items = parsed if isinstance(parsed, list) else [raw]
            except Exception:
                items = [raw]
        else:
            items = [x.strip() for x in re.split(r"[\n,;；]+", raw) if x.strip()]
    elif isinstance(queries, (list, tuple)):
        items = list(queries)
    else:
        return []
    out: list[str] = []
    seen: set[str] = set()
    for it in items:
        s = str(it or "").strip()
        if not s:
            continue
        k = " ".join(s.lower().split())
        if k in seen:
            continue
        seen.add(k)
        out.append(s)
        if len(out) >= 12:
            break
    return out


def _clean_text(raw: Any) -> str:
    s = str(raw or "")
    s = re.sub(r"\\+u([0-9a-fA-F]{4})", lambda m: chr(int(m.group(1), 16)), s)
    s = html.unescape(s).replace("\xa0", " ").strip()
    return " ".join(s.split())


def _is_full_audio(content_length: int, duration_sec: int) -> bool:
    if content_length <= 0:
        return False
    # 酷我/网易试听占位文件通常为 ~180KB，完整音频按 >= 64kbps (8KB/s) 估算
    min_bytes = 300_000
    if duration_sec > 30:
        min_bytes = max(min_bytes, int(duration_sec * 6_500))
    return content_length >= min_bytes


def _safe_track_id(source: str) -> str:
    return hashlib.sha1(source.encode("utf-8", errors="ignore")).hexdigest()[:20]


def _load_or_create_hmac_key() -> bytes:
    try:
        os.makedirs(DATA_ROOT, exist_ok=True)
        if os.path.isfile(HMAC_KEY_PATH):
            with open(HMAC_KEY_PATH, "rb") as f:
                data = f.read().strip()
                if len(data) >= 16:
                    return data
        key = secrets.token_hex(32).encode("ascii")
        fd = os.open(HMAC_KEY_PATH, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
        with os.fdopen(fd, "wb") as f:
            f.write(key)
        return key
    except Exception:
        return secrets.token_hex(32).encode("ascii")


def _prune_cache(cache_dir: str = MEDIA_CACHE_DIR, max_bytes: int = MAX_CACHE_BYTES) -> None:
    try:
        entries: list[tuple[float, int, str]] = []
        total = 0
        for name in os.listdir(cache_dir):
            path = os.path.join(cache_dir, name)
            if not os.path.isfile(path) or name.endswith(".tmp"):
                continue
            try:
                st = os.stat(path)
                entries.append((st.st_mtime, st.st_size, path))
                total += st.st_size
            except OSError:
                continue
        if total <= max_bytes:
            return
        entries.sort(key=lambda x: x[0])
        for _, sz, path in entries:
            if total <= max_bytes:
                break
            try:
                os.remove(path)
                total -= sz
            except OSError:
                pass
    except Exception:
        pass


def _download_to_cache(url: str, track_id: str, ext: str = "mp3", referer: str = "") -> tuple[str, int]:
    os.makedirs(MEDIA_CACHE_DIR, exist_ok=True)
    clean_ext = ext.lower().lstrip(".")
    if clean_ext not in ("mp3", "m4a", "aac", "ogg", "wav", "flac"):
        clean_ext = "mp3"
    dest = os.path.join(MEDIA_CACHE_DIR, f"{track_id}.{clean_ext}")
    if os.path.isfile(dest) and os.path.getsize(dest) > 16_384:
        try:
            os.utime(dest, None)
        except OSError:
            pass
        return dest, os.path.getsize(dest)

    hdrs = {"User-Agent": _UA}
    if referer:
        hdrs["Referer"] = referer
    tmp = f"{dest}.{os.getpid()}.{threading.get_ident()}.tmp"
    size = 0
    try:
        req = urllib.request.Request(url, headers=hdrs)
        with _DIRECT_OPENER.open(req, timeout=20) as resp:
            cl = int(resp.headers.get("Content-Length") or 0)
            if cl > MAX_TRACK_BYTES:
                raise ValueError(f"音频文件过大（{cl // 1024 // 1024} MB）")
            with open(tmp, "wb") as f:
                while True:
                    chunk = resp.read(65536)
                    if not chunk:
                        break
                    size += len(chunk)
                    if size > MAX_TRACK_BYTES:
                        raise ValueError("音频文件超过大小限制")
                    f.write(chunk)
        if size < 16_384:
            raise ValueError("下载到的音频内容过小，可能无效")
        os.replace(tmp, dest)
        _prune_cache()
        return dest, size
    except Exception:
        try:
            if os.path.exists(tmp):
                os.remove(tmp)
        except OSError:
            pass
        raise


def _head_content_length(url: str, referer: str = "") -> int:
    hdrs = {"User-Agent": _UA}
    if referer:
        hdrs["Referer"] = referer
    try:
        req = urllib.request.Request(url, headers=hdrs, method="HEAD")
        with _DIRECT_OPENER.open(req, timeout=5) as r:
            return int(r.headers.get("Content-Length") or 0)
    except Exception:
        return 0


def _search_kuwo(query: str) -> dict[str, Any] | None:
    q = urllib.parse.quote(query)
    search_url = (
        f"http://search.kuwo.cn/r.s?all={q}&ft=music&rformat=json"
        "&encoding=utf8&rn=15&pn=0&vipver=1"
    )
    req = urllib.request.Request(
        search_url,
        headers={"User-Agent": _UA, "Referer": "http://www.kuwo.cn/"},
    )
    with _DIRECT_OPENER.open(req, timeout=8) as r:
        raw = r.read().decode("utf-8", errors="ignore")
    try:
        data = ast.literal_eval(raw)
    except Exception:
        data = json.loads(raw)
    songs = data.get("abslist") or []
    if not isinstance(songs, list):
        return None

    for s in songs:
        if not isinstance(s, dict):
            continue
        rid = str(s.get("MUSICRID") or "").replace("MUSIC_", "").strip()
        if not rid or not rid.isdigit():
            continue
        try:
            dur = int(float(s.get("DURATION") or 0))
        except (TypeError, ValueError):
            dur = 0
        if dur > MAX_DURATION_SEC:
            continue

        conv_url = f"http://antiserver.kuwo.cn/anti.s?type=convert_url&rid={rid}&format=mp3&response=url"
        try:
            creq = urllib.request.Request(
                conv_url,
                headers={"User-Agent": _UA, "Referer": "http://www.kuwo.cn/"},
            )
            with _DIRECT_OPENER.open(creq, timeout=5) as cr:
                play_url = cr.read().decode("utf-8", errors="ignore").strip()
        except Exception:
            continue
        if not play_url.startswith(("http://", "https://")):
            continue

        cl = _head_content_length(play_url, referer="http://www.kuwo.cn/")
        if not _is_full_audio(cl, dur):
            continue

        title = _clean_text(s.get("SONGNAME")) or query
        artist = _clean_text(s.get("ARTIST"))
        cover = str(s.get("hts_MVPIC") or "").strip()
        if cover.startswith("http://"):
            cover = "https://" + cover[7:]
        tid = _safe_track_id(f"kuwo:{rid}")
        path, size = _download_to_cache(play_url, tid, ext="mp3", referer="http://www.kuwo.cn/")
        if not _is_full_audio(size, dur):
            try:
                os.remove(path)
            except OSError:
                pass
            log(f"[media] kuwo skipped truncated download rid={rid} size={size} dur={dur}")
            continue
        return {
            "id": tid,
            "title": title,
            "artist": artist,
            "duration": dur,
            "cover_url": cover,
            "source": "kuwo",
            "ext": "mp3",
            "mime": "audio/mpeg",
            "size": size,
            "path": path,
        }
    return None


def _search_netease(query: str) -> dict[str, Any] | None:
    q = urllib.parse.quote(query)
    req = urllib.request.Request(
        f"https://music.163.com/api/search/get/web?type=1&s={q}&limit=10",
        headers={"User-Agent": _UA, "Referer": "https://music.163.com/"},
    )
    with _DIRECT_OPENER.open(req, timeout=8) as r:
        data = json.loads(r.read().decode("utf-8", errors="ignore"))
    songs = (data.get("result") or {}).get("songs") or []
    if not songs:
        return None
    ids = [int(s["id"]) for s in songs if s.get("id")]
    if not ids:
        return None
    ids_param = json.dumps(ids, separators=(",", ":"))
    ureq = urllib.request.Request(
        f"https://music.163.com/api/song/enhance/player/url?ids={ids_param}&br=128000",
        headers={"User-Agent": _UA, "Referer": "https://music.163.com/"},
    )
    with _DIRECT_OPENER.open(ureq, timeout=8) as ur:
        udata = json.loads(ur.read().decode("utf-8", errors="ignore"))
    umap = {int(u["id"]): u for u in (udata.get("data") or []) if u.get("id")}

    for s in songs:
        sid = int(s.get("id") or 0)
        u = umap.get(sid) or {}
        play_url = str(u.get("url") or "").strip()
        if not play_url or int(u.get("code") or 0) != 200 or u.get("freeTrialInfo"):
            continue
        dur = int((s.get("duration") or 0) / 1000)
        if dur > MAX_DURATION_SEC:
            continue
        sz = int(u.get("size") or 0)
        if not _is_full_audio(sz, dur):
            continue

        title = _clean_text(s.get("name")) or query
        artists = [_clean_text(a.get("name")) for a in (s.get("artists") or []) if a.get("name")]
        artist = " / ".join(artists[:3])
        cover = ""
        try:
            dreq = urllib.request.Request(
                f"https://music.163.com/api/song/detail/?ids=[{sid}]",
                headers={"User-Agent": _UA, "Referer": "https://music.163.com/"},
            )
            with _DIRECT_OPENER.open(dreq, timeout=5) as dr:
                det = json.loads(dr.read().decode("utf-8", errors="ignore"))
                cover = str(((det.get("songs") or [{}])[0].get("album") or {}).get("picUrl") or "").strip()
                if cover.startswith("http://"):
                    cover = "https://" + cover[7:]
        except Exception:
            pass
        tid = _safe_track_id(f"netease:{sid}")
        ext = str(u.get("type") or "mp3").lower()
        if ext not in ("mp3", "m4a", "aac", "ogg", "flac"):
            ext = "mp3"
        mime = "audio/mp4" if ext in ("m4a", "aac") else ("audio/flac" if ext == "flac" else "audio/mpeg")
        path, size = _download_to_cache(play_url, tid, ext=ext, referer="https://music.163.com/")
        return {
            "id": tid,
            "title": title,
            "artist": artist,
            "duration": dur,
            "cover_url": cover,
            "source": "netease",
            "ext": ext,
            "mime": mime,
            "size": size,
            "path": path,
        }
    return None


@dataclass
class _UserMediaState:
    seq: int = field(default_factory=lambda: int(time.time() * 1000))
    commands: deque[dict[str, Any]] = field(default_factory=lambda: deque(maxlen=64))
    client_state: dict[str, Any] = field(default_factory=dict)
    play_mode: str = "list_loop"
    queue: list[dict[str, Any]] = field(default_factory=list)
    updated_at: float = 0.0


class PhoneMediaManager:
    """线程安全的多账号音乐解析缓存与播控指令总线。"""

    def __init__(self) -> None:
        self._lock = threading.RLock()
        self._hmac_key: bytes = _load_or_create_hmac_key()
        self._users: dict[str, _UserMediaState] = {}
        self._tracks: dict[str, dict[str, Any]] = {}
        self._query_cache: dict[str, tuple[float, dict[str, Any]]] = {}

    def _user(self, user_id: str) -> _UserMediaState:
        uid = user_id or "default"
        st = self._users.get(uid)
        if st is None:
            st = _UserMediaState()
            self._users[uid] = st
        return st

    def sign_stream_path(self, track_id: str, ttl: int = URL_SIG_TTL_SEC) -> str:
        exp = int(time.time()) + max(60, ttl)
        msg = f"{track_id}:{exp}".encode("ascii")
        sig = hmac.new(self._hmac_key, msg, hashlib.sha256).hexdigest()[:32]
        return f"/v2/media/stream/{track_id}?exp={exp}&sig={sig}"

    def verify_stream_sig(self, track_id: str, exp_raw: str, sig: str) -> bool:
        try:
            exp = int(exp_raw or "0")
        except (TypeError, ValueError):
            return False
        if exp < int(time.time()):
            return False
        if not sig or not track_id:
            return False
        msg = f"{track_id}:{exp}".encode("ascii")
        expected = hmac.new(self._hmac_key, msg, hashlib.sha256).hexdigest()[:32]
        return hmac.compare_digest(expected, sig)

    def get_track_file(self, track_id: str) -> tuple[str | None, str]:
        with self._lock:
            meta = self._tracks.get(track_id)
            if meta and os.path.isfile(meta.get("path") or ""):
                return meta["path"], meta.get("mime") or "audio/mpeg"
        for ext, mime in (("mp3", "audio/mpeg"), ("m4a", "audio/mp4"), ("aac", "audio/aac"), ("ogg", "audio/ogg"), ("flac", "audio/flac")):
            cand = os.path.join(MEDIA_CACHE_DIR, f"{track_id}.{ext}")
            if os.path.isfile(cand):
                return cand, mime
        return None, "audio/mpeg"

    def _public_track(self, meta: dict[str, Any]) -> dict[str, Any]:
        tid = meta["id"]
        return {
            "id": tid,
            "title": meta.get("title") or "未命名音轨",
            "artist": meta.get("artist") or "",
            "duration": int(meta.get("duration") or 0),
            "cover_url": meta.get("cover_url") or "",
            "source": meta.get("source") or "",
            "mime": meta.get("mime") or "audio/mpeg",
            "stream_path": self.sign_stream_path(tid),
        }

    def resolve_track(self, query_or_url: str) -> dict[str, Any]:
        q = (query_or_url or "").strip()
        if not q:
            raise ValueError("歌名或链接不能为空。")

        if q.startswith(("http://", "https://")):
            tid = _safe_track_id(f"url:{q}")
            parsed = urllib.parse.urlparse(q)
            base_name = os.path.basename(parsed.path) or "在线音频"
            ext = os.path.splitext(base_name)[1].lstrip(".").lower() or "mp3"
            if ext not in ("mp3", "m4a", "aac", "ogg", "wav", "flac"):
                ext = "mp3"
            mime = "audio/mp4" if ext in ("m4a", "aac") else ("audio/wav" if ext == "wav" else "audio/mpeg")
            path, size = _download_to_cache(q, tid, ext=ext)
            meta = {
                "id": tid,
                "title": _clean_text(urllib.parse.unquote(os.path.splitext(base_name)[0])) or "在线音频",
                "artist": parsed.netloc,
                "duration": 0,
                "cover_url": "",
                "source": "url",
                "ext": ext,
                "mime": mime,
                "size": size,
                "path": path,
            }
            with self._lock:
                self._tracks[tid] = meta
            return self._public_track(meta)

        norm_key = " ".join(q.lower().split())
        now = time.time()
        with self._lock:
            cached = self._query_cache.get(norm_key)
            if cached and (now - cached[0]) < QUERY_CACHE_TTL_SEC:
                meta = cached[1]
                if os.path.isfile(meta.get("path") or ""):
                    return self._public_track(meta)

        meta: dict[str, Any] | None = None
        last_err: Exception | None = None
        for name, fn in (("kuwo", _search_kuwo), ("netease", _search_netease)):
            try:
                meta = fn(q)
                if meta is not None:
                    break
            except Exception as e:
                last_err = e
                log(f"[media] {name} search failed for {q!r}: {type(e).__name__}: {e}")

        if meta is None:
            hint = f"（{last_err}）" if last_err else ""
            raise RuntimeError(f"没有找到可完整播放的「{q}」音源{hint}，换个关键词或现场版试试。")

        with self._lock:
            self._tracks[meta["id"]] = meta
            self._query_cache[norm_key] = (now, meta)
        log(f"[media] resolved {q!r} -> {meta['source']} {meta['title']!r} - {meta['artist']!r} ({meta['duration']}s, {meta['size']//1024}KB)")
        return self._public_track(meta)

    def _enqueue_cmd(self, user_id: str, cmd: dict[str, Any]) -> dict[str, Any]:
        with self._lock:
            u = self._user(user_id)
            u.seq = max(u.seq + 1, int(time.time() * 1000))
            entry = dict(cmd)
            entry["seq"] = u.seq
            entry["created_at"] = time.time()
            u.commands.append(entry)
            return entry

    def current_seq(self, user_id: str) -> int:
        with self._lock:
            return self._user(user_id).seq

    def get_commands_after(self, user_id: str, after_seq: int) -> tuple[int, list[dict[str, Any]]]:
        with self._lock:
            u = self._user(user_id)
            if after_seq < 0:
                return u.seq, []
            cmds = [dict(c) for c in u.commands if int(c.get("seq") or 0) > after_seq]
            return u.seq, cmds

    def update_client_state(self, user_id: str, payload: dict[str, Any]) -> dict[str, Any]:
        pm = normalize_play_mode(payload.get("play_mode"))
        raw_queue = payload.get("queue")
        clean_queue: list[dict[str, Any]] = []
        if isinstance(raw_queue, list):
            for it in raw_queue[:100]:
                if not isinstance(it, dict):
                    continue
                title = _clean_text(it.get("title"))
                tid = str(it.get("id") or "").strip()[:64]
                if not title and not tid:
                    continue
                clean_queue.append({
                    "id": tid,
                    "title": title or "未命名音轨",
                    "artist": _clean_text(it.get("artist")),
                })
        try:
            q_idx = int(payload.get("queue_index")) if payload.get("queue_index") is not None else -1
        except (TypeError, ValueError):
            q_idx = -1
        st = {
            "playing": bool(payload.get("playing")),
            "title": _clean_text(payload.get("title")),
            "artist": _clean_text(payload.get("artist")),
            "track_id": str(payload.get("track_id") or "").strip()[:64],
            "position": max(0.0, float(payload.get("position") or 0.0)),
            "duration": max(0.0, float(payload.get("duration") or 0.0)),
            "volume": max(0.0, min(1.0, float(payload.get("volume") if payload.get("volume") is not None else 1.0))),
            "device": _clean_text(payload.get("device"))[:40],
            "play_mode": pm or "",
            "queue_index": q_idx,
            "queue": clean_queue,
        }
        with self._lock:
            u = self._user(user_id)
            if pm:
                u.play_mode = pm
            else:
                st["play_mode"] = u.play_mode
            if clean_queue:
                u.queue = clean_queue
            u.client_state = st
            u.updated_at = time.time()
        return st

    def get_client_state(self, user_id: str) -> dict[str, Any]:
        with self._lock:
            u = self._user(user_id)
            out = dict(u.client_state)
            out["play_mode"] = u.play_mode
            out["queue"] = list(u.queue)
            out["seq"] = u.seq
            out["updated_at"] = u.updated_at
            return out

    def _track_summary(self, track: dict[str, Any]) -> dict[str, str]:
        return {
            "id": str(track.get("id") or ""),
            "title": _clean_text(track.get("title")) or "未命名音轨",
            "artist": _clean_text(track.get("artist")),
        }

    def set_playlist(
        self,
        user_id: str,
        queries: list[str],
        *,
        replace: bool = True,
        play_mode: str | None = None,
        start_index: int | None = None,
    ) -> tuple[bool, str, list[dict[str, Any]]]:
        clean_qs = _normalize_queries(queries)
        if not clean_qs:
            return False, "播放列表不能为空，请提供至少一首歌曲名称。", []

        pm = normalize_play_mode(play_mode)
        if play_mode and not pm:
            return False, f"不支持的播放模式：{play_mode}（可选：list_loop / sequence / single_loop / shuffle）。", []

        resolved_slots: list[dict[str, Any] | None] = [None] * len(clean_qs)
        failed: list[str] = []

        def _fetch(idx_q: tuple[int, str]) -> tuple[int, str, dict[str, Any] | None]:
            i, q = idx_q
            try:
                return i, q, self.resolve_track(q)
            except Exception as e:
                log(f"[media] playlist resolve failed for {q!r}: {e}")
                return i, q, None

        workers = max(1, min(4, len(clean_qs)))
        with ThreadPoolExecutor(max_workers=workers) as ex:
            for i, q, tr in ex.map(_fetch, enumerate(clean_qs)):
                if tr is not None:
                    resolved_slots[i] = tr
                else:
                    failed.append(q)

        resolved: list[dict[str, Any]] = []
        seen_ids: set[str] = set()
        for tr in resolved_slots:
            if tr is None:
                continue
            tid = str(tr.get("id") or "")
            if tid and tid in seen_ids:
                continue
            if tid:
                seen_ids.add(tid)
            resolved.append(tr)

        if not resolved:
            return False, f"未能解析到可完整播放的歌曲（失败：{'、'.join(failed)}）。", []

        with self._lock:
            u = self._user(user_id)
            if pm:
                u.play_mode = pm
            summaries = [self._track_summary(t) for t in resolved]
            if replace:
                u.queue = summaries
            else:
                existing_ids = {x.get("id") for x in u.queue if x.get("id")}
                for s in summaries:
                    if s["id"] and s["id"] in existing_ids:
                        continue
                    u.queue.append(s)
                    if s["id"]:
                        existing_ids.add(s["id"])
            active_mode = u.play_mode

        cmd: dict[str, Any] = {
            "action": "set_playlist" if replace else "enqueue_batch",
            "tracks": resolved,
        }
        if pm:
            cmd["play_mode"] = pm
        if start_index is not None:
            cmd["index"] = max(0, min(len(resolved) - 1, int(start_index)))
        self._enqueue_cmd(user_id, cmd)

        titles = "、".join(
            f"{idx + 1}. {t['title']}" + (f"({t['artist']})" if t.get("artist") else "")
            for idx, t in enumerate(resolved)
        )
        mode_lbl = PLAY_MODE_LABELS.get(active_mode, active_mode)
        verb = "已设置播放列表" if replace else "已批量加入播放列表"
        msg = f"{verb}（共 {len(resolved)} 首，当前{mode_lbl}）：{titles}。"
        if failed:
            msg += f" 未找到：{'、'.join(failed)}。"
        return True, msg, resolved

    def play_music(
        self,
        user_id: str,
        query: str = "",
        *,
        mode: str = "play",
        queries: list[str] | None = None,
        play_mode: str | None = None,
    ) -> tuple[bool, str, dict[str, Any] | None]:
        mode_l = str(mode or "play").strip().lower()
        clean_qs = _normalize_queries(queries)
        if clean_qs:
            replace = mode_l not in ("enqueue", "append", "add")
            ok, msg, tracks = self.set_playlist(user_id, clean_qs, replace=replace, play_mode=play_mode)
            return ok, msg, (tracks[0] if tracks else None)

        if mode_l in ("replace", "playlist", "set_playlist"):
            q_one = (query or "").strip()
            if q_one:
                ok, msg, tracks = self.set_playlist(user_id, [q_one], replace=True, play_mode=play_mode)
                return ok, msg, (tracks[0] if tracks else None)
            return False, "请提供歌名或歌曲列表 queries。", None

        pm = normalize_play_mode(play_mode)
        if play_mode and not pm:
            return False, f"不支持的播放模式：{play_mode}（可选：list_loop / sequence / single_loop / shuffle）。", None

        act = "enqueue" if mode_l in ("enqueue", "append", "add") else "play"
        try:
            track = self.resolve_track(query)
        except Exception as e:
            return False, str(e), None

        with self._lock:
            u = self._user(user_id)
            if pm:
                u.play_mode = pm
            summary = self._track_summary(track)
            if not any(x.get("id") == summary["id"] for x in u.queue if summary["id"]):
                u.queue.append(summary)
            active_mode = u.play_mode

        cmd: dict[str, Any] = {"action": act, "track": track}
        if pm:
            cmd["play_mode"] = pm
        self._enqueue_cmd(user_id, cmd)
        verb = "已加入播放队列" if act == "enqueue" else "已开始在手机上播放"
        artist_part = f" - {track['artist']}" if track.get("artist") else ""
        dur_part = f"（{track['duration'] // 60}:{track['duration'] % 60:02d}）" if track.get("duration") else ""
        mode_part = f"，{PLAY_MODE_LABELS.get(active_mode, active_mode)}" if pm else ""
        return True, f"{verb}：《{track['title']}》{artist_part}{dur_part}{mode_part}", track

    def control_music(
        self,
        user_id: str,
        action: str,
        value: float | None = None,
        *,
        play_mode: str | None = None,
        query: str | None = None,
    ) -> tuple[bool, str]:
        act = str(action or "").strip().lower()
        if act not in _ALLOWED_ACTIONS:
            return False, f"不支持的播放控制指令：{act}"

        if act == "status":
            st = self.get_client_state(user_id)
            mode_lbl = PLAY_MODE_LABELS.get(st.get("play_mode") or "list_loop", "列表循环")
            vol_pct = int(round(float(st.get("volume") if st.get("volume") is not None else 0.85) * 100))
            parts: list[str] = []
            if st.get("title"):
                state_txt = "播放中" if st.get("playing") else "已暂停"
                parts.append(f"当前{state_txt}：《{st['title']}》{(' - ' + st['artist']) if st.get('artist') else ''}")
            else:
                parts.append("当前没有正在播放的歌曲")
            parts.append(f"模式：{mode_lbl}")
            parts.append(f"音量：{vol_pct}%")
            q = st.get("queue") or []
            if q:
                shown = q[:15]
                items = "、".join(
                    f"{i + 1}. {t.get('title') or '未命名'}" + (f"({t['artist']})" if t.get("artist") else "")
                    for i, t in enumerate(shown)
                )
                more = f" 等共 {len(q)} 首" if len(q) > 15 else f"（共 {len(q)} 首）"
                parts.append(f"播放列表{more}：{items}")
            else:
                parts.append("播放列表为空")
            return True, "；".join(parts) + "。"

        if act in ("mode", "play_mode", "set_mode"):
            raw_mode = play_mode if play_mode is not None else query
            pm = normalize_play_mode(raw_mode)
            if not pm:
                return False, "请指定有效播放模式：list_loop（列表循环）/ sequence（顺序播放）/ single_loop（单曲循环）/ shuffle（随机播放）。"
            with self._lock:
                self._user(user_id).play_mode = pm
            self._enqueue_cmd(user_id, {"action": "set_mode", "play_mode": pm})
            return True, f"已切换为{PLAY_MODE_LABELS[pm]}。"

        if act == "play_index":
            if value is None:
                return False, "请提供要播放的曲目序号 value（从 1 开始）。"
            idx = max(0, int(value) - 1)
            self._enqueue_cmd(user_id, {"action": "play_index", "index": idx})
            return True, f"已切换到播放列表第 {idx + 1} 首。"

        if act in ("remove", "remove_track"):
            q_txt = str(query or "").strip()
            if value is not None:
                idx = max(0, int(value) - 1)
                with self._lock:
                    u = self._user(user_id)
                    removed_title = ""
                    if 0 <= idx < len(u.queue):
                        removed_title = u.queue.pop(idx).get("title") or ""
                self._enqueue_cmd(user_id, {"action": "remove_track", "index": idx})
                return True, f"已从播放列表移除第 {idx + 1} 首{f'《{removed_title}》' if removed_title else ''}。"
            if q_txt:
                ql = q_txt.lower()
                with self._lock:
                    u = self._user(user_id)
                    u.queue = [
                        it for it in u.queue
                        if ql not in (it.get("title") or "").lower() and ql not in (it.get("artist") or "").lower()
                    ]
                self._enqueue_cmd(user_id, {"action": "remove_track", "query": q_txt})
                return True, f"已尝试从播放列表移除包含「{q_txt}」的歌曲。"
            return False, "移除歌曲请提供序号 value（从 1 开始）或关键词 query。"

        if act in ("clear", "clear_queue"):
            with self._lock:
                self._user(user_id).queue = []
            self._enqueue_cmd(user_id, {"action": "clear_queue"})
            return True, "已清空播放列表。"

        cmd: dict[str, Any] = {"action": act}
        if act == "volume":
            try:
                v = float(value if value is not None else 0.7)
            except (TypeError, ValueError):
                v = 0.7
            if v > 1.0:
                v = v / 100.0
            cmd["volume"] = max(0.0, min(1.0, v))
            self._enqueue_cmd(user_id, cmd)
            return True, f"已将播放器音量调整到 {int(round(cmd['volume'] * 100))}%。"
        if act == "seek":
            try:
                pos = max(0.0, float(value if value is not None else 0.0))
            except (TypeError, ValueError):
                pos = 0.0
            cmd["position"] = pos
            self._enqueue_cmd(user_id, cmd)
            return True, f"已跳转到 {int(pos // 60)}:{int(pos % 60):02d}。"

        self._enqueue_cmd(user_id, cmd)
        labels = {
            "pause": "已暂停播放。",
            "resume": "已恢复播放。",
            "stop": "已停止播放并收起播放器。",
            "next": "已切换到下一首。",
            "prev": "已切换到上一首。",
        }
        return True, labels.get(act, f"已执行播放指令：{act}。")


PHONE_MEDIA = PhoneMediaManager()
