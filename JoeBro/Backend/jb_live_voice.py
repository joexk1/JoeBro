"""Personal Agent Live Voice bridge for JoeBro.

Separates the Live Voice model from JoeBro's thinking/tool-calling model:
- Live conversation & speech: configured live_model (default: lfm3-audio-2b) via live_endpoint_url or localinf
- Tool-calling & reasoning brain: Personal Agent's configured default_model / default_endpoint_id
- Persistence: every turn saves to PHONE_SESSION_ID with tool_events, thinking, and memories_used.
"""
import json
import random
import re
import time
import urllib.request

import jb_core
import jb_small

LIVE_MODELS = [{"id": "lfm3-audio-2b", "name": "LFM3 Audio 2B"}]
VOICE = "female"
_LIVE_KV_WARM = False
FILLER_PHRASES = [
    "One sec, let me check that for you.",
    "On it, taking a quick look.",
    "Sure thing, give me just a moment.",
    "Checking on that right now.",
    "Hold on, let me pull that up.",
]
THINK_PHRASES = [
    "Hmm, let me think about that.",
    "Hmm, good question.",
    "Give me a second to think about that.",
]
PROGRESS_PHRASES = [
    "Just looking through the results.",
    "Still checking that for you.",
    "Almost got it, one more sec.",
]
_FILLER_CACHE = {}  # phrase -> [(audio_b64, sr), ...]
_LAST_FILLER = None
_LAST_THINK = None
_LAST_PROGRESS = None

TOOL_LABELS = {
    "manage_events": "checking calendar",
    "create_event": "adding to calendar",
    "list_emails": "checking inbox",
    "read_email": "reading email",
    "send_email": "sending email",
    "reply_to_email": "replying to email",
    "manage_reminders": "checking reminders",
    "remind_me": "setting reminder",
    "get_weather": "checking weather",
    "get_location": "checking location",
    "shopping_list": "updating shopping list",
    "web_search": "searching the web",
    "fetch_url": "reading page",
    "muse_recall": "checking memory",
    "muse_remember": "saving memory",
    "health_data": "checking health data",
    "coding_agents": "checking coding agents",
    "recent_coding_sessions": "checking coding sessions",
    "find_tools": "finding the right tool",
}


def _localinf_root(h):
    row = h.store.one("select id, base_url from endpoints where lower(trim(name))='localinf' and is_enabled=1 limit 1")
    if row and row.get("base_url"):
        base = str(row["base_url"]).rstrip("/")
        if base.endswith("/v1"):
            base = base[:-3]
        return row["id"], base
    return "localinf", "http://localinf.local:8080"


def _live_config(h):
    """Resolve the dedicated Live Voice model, endpoint URL, and auth headers cleanly
    separately from JoeBro's thinking/tool model."""
    live_model = str(h.pref("live_model") or "lfm3-audio-2b").strip() or "lfm3-audio-2b"
    custom_url = str(h.pref("live_endpoint_url") or "").strip().rstrip("/")
    if custom_url:
        if custom_url.endswith("/v1"):
            custom_url = custom_url[:-3]
        live_root = custom_url
    else:
        _, live_root = _localinf_root(h)
    headers = {"Content-Type": "application/json"}
    api_key = str(h.pref("live_api_key") or "").strip()
    if api_key:
        headers["Authorization"] = f"Bearer {api_key}"
    return live_model, live_root, headers


def _thinking_target(h):
    """Resolve JoeBro's thinking/tool-calling model (follows Personal Agent's configured
    default model/endpoint, falling back to localinf joebrotest1)."""
    ep_id = str(h.pref("default_endpoint_id") or "").strip()
    model = str(h.pref("default_model") or "").strip()
    if ep_id and model:
        return ep_id, model
    local_ep, _ = _localinf_root(h)
    return (ep_id or local_ep), (model or "joebrotest1")


_CHITCHAT = re.compile(
    r"^\s*(?:(?:hey|hi|hello|yo|oh|well|awesome|great|cool|okay|ok|nice|perfect|sweet|brilliant|that(?:'s| was) (?:good|great|awesome|perfect|helpful))[,\s]+)*"
    r"(?:hey|hi|hello|yo|morning|evening|afternoon|good (?:morning|afternoon|evening|night)|"
    r"how(?:'s| is) it going|how are you(?: doing)?|what(?:'s| is) up|sup|thanks?(?: you)?(?: so much| a lot| mate| man)?|"
    r"cheers|nice|cool|awesome|great|okay|ok|got it|will do|bye|goodbye|see ya|stop|never ?mind|"
    r"who are you|what(?:'s| is) your name)[?.!, ]*$",
    re.I,
)

_ROUTER_MODEL = "qwen3.5-0.8b"
_ROUTER_MAP = {"A": "live", "B": "think", "C": "tool"}
_ROUTER_SYSTEM = (
    "Classify the user's request as A, B, or C.\n"
    "A = casual chat, greetings, jokes, personal opinions/favourites ('your favourite...', 'do you prefer...'), or simple timeless facts.\n"
    "B = timeless explanations, brainstorming, or trade-offs using general knowledge only (no current/2026 facts, no personal data).\n"
    "C = needs current/up-to-date web info (best/latest products or AI models, sports scores/fixtures, news, weather, prices, GitHub) OR personal data/actions (calendar, email, reminders, shopping list, health/sleep/steps, memories, coding agents, Spotify/playlists, WhatsApp, YouTube).\n\n"
    "Examples:\n"
    "\"Hey how's it going?\" -> A\n"
    "\"Who's your favourite footballer?\" -> A\n"
    "\"Do you prefer coffee or tea?\" -> A\n"
    "\"Tell me a joke\" -> A\n"
    "\"Pros and cons of Rust vs Go?\" -> B\n"
    "\"Explain how transformers work\" -> B\n"
    "\"What's the best local AI model for an iPhone right now?\" -> C\n"
    "\"Who's playing in the Premier League tonight?\" -> C\n"
    "\"Did Chelsea win last night?\" -> C\n"
    "\"Check my calendar for tomorrow\" -> C\n"
    "\"What's the weather right now?\" -> C\n"
    "\"How many steps did I walk today?\" -> C\n"
    "\"Are my coding agents done?\" -> C\n"
    "\"Add bread to my shopping list\" -> C\n"
    "\"Make me a chill Spotify playlist\" -> C\n"
    "\"Remind me in 20 minutes to check the oven\" -> C\n\n"
    "Answer with only A, B, or C."
)
_FALLBACK_TOOL_RX = re.compile(
    r"\b(calendar|event|meeting|email|inbox|remind|weather|shopping|search|look up|score|scores|match|playing|won|news|price|github|sleep|steps|coding agent)\b",
    re.I,
)


_OPINION_GUARD = re.compile(
    r"\b(do you have a favou?rite|what(?:'s| is) your favou?rite|who(?:'s| is) your favou?rite|"
    r"do you (?:like|prefer|enjoy|support|root for)|would you rather|are you a fan of|"
    r"who are you|what(?:'s| is) your name|what can you do|tell me about yourself)\b",
    re.I,
)
_HARD_TOOL_RX = re.compile(
    r"\b(calendar|email|inbox|remind|weather|shopping|search|look up|score|scores|playing tonight|who won)\b",
    re.I,
)


def _route_turn(phone_root, headers, text, prev_assistant="", prev_had_tools=False):
    """Route via localinf's resident System-One classifier (/v1/route): 'live', 'think', or 'tool'."""
    low = (text or "").strip().lower()
    if not low or _CHITCHAT.fullmatch(low):
        return "live"
    if _OPINION_GUARD.search(low) and not _HARD_TOOL_RX.search(low):
        return "live"
    if prev_assistant and re.search(r"can(?:'t|not) look|don(?:'t| not) have access|real[- ]?time", prev_assistant.lower()):
        return "tool"
    user_payload = f'"{text.strip()}" ->'
    if prev_had_tools and prev_assistant and re.search(r"\b(that|it|them|those|more|else|again|tomorrow|next|link|article|read|open)\b", low):
        user_payload = f'Context (previous reply used tools): {jb_small._clip(prev_assistant, 140)}\n"{text.strip()}" ->'
    try:
        req = urllib.request.Request(
            phone_root + "/v1/route",
            data=json.dumps({
                "model": _ROUTER_MODEL,
                "system": _ROUTER_SYSTEM,
                "user": user_payload,
                "options": ["A", "B", "C"],
            }).encode(),
            headers=headers,
            method="POST",
        )
        with urllib.request.urlopen(req, timeout=4) as r:
            choice = (json.loads(r.read()).get("choice") or "").strip().upper()
            if choice in _ROUTER_MAP:
                return _ROUTER_MAP[choice]
    except Exception:
        pass
    return "tool" if _FALLBACK_TOOL_RX.search(low) else "live"


def _synth_cached_phrase(phone_root, headers, live_model, phrase):
    key = (live_model, phrase)
    if key in _FILLER_CACHE:
        return _FILLER_CACHE[key]
    chunks = []
    try:
        req = urllib.request.Request(
            phone_root + "/v1/voice/turn",
            data=json.dumps({
                "text": f"Say only: {phrase}",
                "voice": VOICE,
                "system": "Repeat only the exact short phrase requested, naturally.",
            }).encode(),
            headers=headers,
            method="POST",
        )
        with urllib.request.urlopen(req, timeout=30) as r:
            for raw in r:
                s = raw.decode("utf-8", "ignore").strip()
                if not s.startswith("data: "):
                    continue
                m = json.loads(s[6:])
                if m.get("audio_b64"):
                    chunks.append((m["audio_b64"], m.get("sr", 24000)))
                if m.get("done"):
                    break
        urllib.request.urlopen(urllib.request.Request(phone_root + "/v1/voice/reset", data=b"{}", headers=headers, method="POST"), timeout=5).read()
    except Exception:
        pass
    if chunks:
        _FILLER_CACHE[key] = chunks
    return chunks


def _get_filler(phone_root, headers, live_model, kind="tool"):
    global _LAST_FILLER, _LAST_THINK
    if kind == "think":
        choices = [p for p in THINK_PHRASES if p != _LAST_THINK]
        uncached = [p for p in choices if (live_model, p) not in _FILLER_CACHE]
        phrase = random.choice(uncached if uncached else choices)
        _LAST_THINK = phrase
        return _synth_cached_phrase(phone_root, headers, live_model, phrase)
    choices = [p for p in FILLER_PHRASES if p != _LAST_FILLER]
    uncached = [p for p in choices if (live_model, p) not in _FILLER_CACHE]
    phrase = random.choice(uncached if uncached else choices)
    _LAST_FILLER = phrase
    out = _synth_cached_phrase(phone_root, headers, live_model, phrase)
    uncached_prog = [p for p in PROGRESS_PHRASES if (live_model, p) not in _FILLER_CACHE]
    if uncached_prog and len(_FILLER_CACHE) >= 2:
        _synth_cached_phrase(phone_root, headers, live_model, uncached_prog[0])
    return out


def _get_cached_progress(live_model):
    """Return an already-cached mid-task progress clip (0ms, zero model swap)."""
    global _LAST_PROGRESS
    ready = [p for p in PROGRESS_PHRASES if (live_model, p) in _FILLER_CACHE]
    if not ready:
        return []
    choices = [p for p in ready if p != _LAST_PROGRESS] or ready
    phrase = random.choice(choices)
    _LAST_PROGRESS = phrase
    return _FILLER_CACHE[(live_model, phrase)]


_COMPLEX_RX = re.compile(
    r"\b(compare|prepare|plan|organize|organise|triage|prioriti[sz]e|briefing|catch me up|my day|"
    r"move|reschedule|cancel|delete|send|reply|draft|create|schedule|book|remind me|"
    r"playlist|spotify|whatsapp|youtube|make me a|put together|build a|"
    r"research|explain|why|how does|against my calendar|and also|plus )\b",
    re.I,
)


def _is_long_horizon(text):
    low = (text or "").strip().lower()
    return len(low) > 85 or bool(_COMPLEX_RX.search(low))


def _static_about_snippet(h):
    """Static user bio for KV-cacheable live voice system prompt (never changes turn-to-turn)."""
    try:
        about = jb_small._clip(h.muse_read("about-me"), 420)
        return ("About the user: " + about) if about else ""
    except Exception:
        return ""


def _recent_voice_history(h, sid, limit=6):
    """Last few user/assistant exchanges for native multi-turn LFM3-Audio-2B context."""
    rows = h.store.rows(
        "select role, content from messages where session_id=? and role in ('user','assistant') order by id desc limit ?",
        (sid, limit + 1),
    )[::-1]
    if rows and rows[-1]["role"] == "user":
        rows = rows[:-1]
    hist = [{"role": r["role"], "content": jb_small._clip(r["content"], 220)} for r in rows[-limit:] if (r.get("content") or "").strip()]
    while hist and hist[0]["role"] != "user":
        hist.pop(0)
    return hist
def _spoken_digest(text):
    """Strip markdown, URLs, emojis, and long raw dumps so the voice model speaks a crisp summary."""
    s = re.sub(r"^\s*\[live\]\s*", "", text or "", flags=re.I)
    s = re.sub(r"https?://\S+", "", s)
    s = re.sub(r"[*_`#>\[\]]+", "", s)
    s = s.encode("ascii", "ignore").decode("ascii")
    s = re.sub(r"\s+", " ", s).strip()
    return s[:650]


def _sse_write(h, obj):
    h.wfile.write(("data: " + json.dumps(obj, ensure_ascii=False) + "\n\n").encode("utf-8"))
    h.wfile.flush()


def _handle_turn(h, body):
    live_model, phone_root, live_headers = _live_config(h)
    think_ep, think_model = _thinking_target(h)
    sid = jb_core.PHONE_SESSION_ID

    h.send_response(200)
    h.send_header("Content-Type", "text/event-stream")
    h.send_header("Cache-Control", "no-cache")
    h.send_header("Connection", "close")
    h.end_headers()

    try:
        user_text = (body.get("text") or "").strip()
        audio_b64 = body.get("audio_b64")

        if not user_text and audio_b64:
            _sse_write(h, {"type": "status", "label": "hearing you"})
            asr_req = urllib.request.Request(
                phone_root + "/v1/voice/asr",
                data=json.dumps({"audio_b64": audio_b64}).encode(),
                headers=live_headers,
                method="POST",
            )
            with urllib.request.urlopen(asr_req, timeout=30) as r:
                user_text = (json.loads(r.read()).get("text") or "").strip()
            if user_text:
                _sse_write(h, {"type": "heard", "text": user_text})

        if not user_text:
            _sse_write(h, {"type": "done", "empty": True})
            return

        # Check previous assistant message (only count as tool follow-up if it actually ran tools!)
        prev_row = h.store.one(
            "select content, metadata from messages where session_id=? and role='assistant' order by id desc limit 1",
            (sid,),
        )
        prev_asst = (prev_row.get("content") or "") if prev_row else ""
        prev_meta = {}
        try:
            prev_meta = json.loads((prev_row or {}).get("metadata") or "{}")
        except Exception:
            pass
        prev_had_tools = bool(prev_meta.get("tool_events"))

        # Save user message to the Personal Agent chat log
        h.add_message(sid, "user", user_text, {"live_voice": True})

        route_kind = _route_turn(phone_root, live_headers, user_text, prev_asst, prev_had_tools)

        # 1. Pure conversational / opinion turn -> stay 100% resident on Live Voice model with KV-cache reuse!
        global _LIVE_KV_WARM
        if route_kind == "live":
            _sse_write(h, {"type": "status", "label": "thinking"})
            about = _static_about_snippet(h)
            # Only seed history on the first turn after reset/tool-swap; consecutive turns reuse live Metal KV cache!
            history = [] if _LIVE_KV_WARM else _recent_voice_history(h, sid, limit=4)
            sys_prompt = (
                f"You are {h.phone_agent_name()}, the user's personal assistant in live voice mode. "
                "Keep replies brief, warm, direct, and natural for spoken dialogue (1 to 2 short sentences max). "
                "Never repeat or rephrase the user's question back to them."
            )
            if about:
                sys_prompt += "\n\n" + about
            live_req = urllib.request.Request(
                phone_root + "/v1/voice/turn",
                data=json.dumps({
                    "text": user_text,
                    "history": history,
                    "voice": VOICE,
                    "model": live_model,
                    "system": sys_prompt,
                }).encode(),
                headers=live_headers,
                method="POST",
            )
            full_text = ""
            speaking_sent = False
            with urllib.request.urlopen(live_req, timeout=120) as r:
                for raw in r:
                    s = raw.decode("utf-8", "ignore").strip()
                    if not s.startswith("data: "):
                        continue
                    m = json.loads(s[6:])
                    if m.get("error"):
                        _sse_write(h, {"type": "error", "detail": m["error"].get("message") or "voice error"})
                        break
                    if m.get("text"):
                        full_text += m["text"]
                        _sse_write(h, {"type": "text", "delta": m["text"]})
                    if m.get("audio_b64"):
                        if not speaking_sent:
                            speaking_sent = True
                            _sse_write(h, {"type": "status", "label": "speaking"})
                        _sse_write(h, {"type": "audio", "audio_b64": m["audio_b64"], "sr": m.get("sr", 24000)})
                    if m.get("done"):
                        break
            if full_text.strip():
                _LIVE_KV_WARM = True
                h.add_message(sid, "assistant", full_text.strip(), {"live_voice": True, "model": live_model})
            _sse_write(h, {"type": "done"})
            return

        # 2. Tool or deep-thinking turn -> breaks live KV cache, plays filler, delegates to thinking model
        _LIVE_KV_WARM = False
        _sse_write(h, {"type": "status", "label": "thinking" if route_kind == "think" else "checking…"})
        for b64, sr in _get_filler(phone_root, live_headers, live_model, kind=route_kind):
            _sse_write(h, {"type": "audio", "audio_b64": b64, "sr": sr, "filler": True})
        _sse_write(h, {"type": "filler_end"})

        tool_events = []
        memories_used = []
        tool_count = 0
        last_update_at = time.monotonic()

        def emit_cb(ev):
            nonlocal tool_count, last_update_at
            t = ev.get("type")
            if t == "tool_start":
                tool_count += 1
                name = ev.get("tool") or ""
                clean_name = name.split("__", 1)[-1] if "__" in name else name
                label = TOOL_LABELS.get(name) or TOOL_LABELS.get(clean_name) or clean_name.replace("_", " ")
                _sse_write(h, {"type": "status", "label": label, "tool": name})
                # On longer multi-step tasks, drop a cached spoken check-in ("Just looking through the results.")
                if tool_count >= 2 and (time.monotonic() - last_update_at) >= 5.5:
                    prog = _get_cached_progress(live_model)
                    if prog:
                        last_update_at = time.monotonic()
                        for b64, sr in prog:
                            _sse_write(h, {"type": "audio", "audio_b64": b64, "sr": sr, "filler": True})
                        _sse_write(h, {"type": "filler_end"})
            elif t == "tool_done":
                tool_events.append({
                    "tool": ev.get("tool"),
                    "command": ev.get("command") or ev.get("tool"),
                    "output": ev.get("output") or "",
                    "exit_code": ev.get("exit_code", 0),
                })
            elif t == "memories_used":
                memories_used.extend(ev.get("data") or [])

        # Keep live voice snappy and cool: use 'low' effort so multi-step tool chains don't stall on long thinking
        effort = "low"
        turn_req = h.phone_turn({
            "session": sid,
            "message": user_text,
            "endpoint_id": think_ep,
            "model": think_model,
            "effort": effort,
        })
        turn_req["endpoint_id"] = think_ep
        turn_req["model"] = think_model
        turn_req["effort"] = effort
        turn_req["_live_voice"] = True
        if route_kind == "think":
            turn_req["_live_think_only"] = True
        _sse_write(h, {"type": "status", "label": "thinking"})
        answer, thinking, returned_events = h.run_agent(turn_req, emit=emit_cb)
        if not tool_events and returned_events:
            tool_events = list(returned_events)

        meta = {"live_voice": True, "model": think_model}
        if thinking:
            meta["thinking"] = thinking
        if tool_events:
            meta["tool_events"] = tool_events
        if memories_used:
            meta["memories_used"] = memories_used
        h.add_message(sid, "assistant", answer, meta)
        _sse_write(h, {"type": "text", "delta": answer})

        # Speak the concise answer in the active live_model voice
        digest = _spoken_digest(answer)[:320]
        speak_req = urllib.request.Request(
            phone_root + "/v1/voice/turn",
            data=json.dumps({
                "text": f"Say this aloud naturally in 1 to 2 short sentences:\n{digest}",
                "voice": VOICE,
                "system": "Speak the given answer aloud naturally and concisely. Do not add extra words.",
            }).encode(),
            headers=live_headers,
            method="POST",
        )
        speaking_sent = False
        audio_chunks = 0
        with urllib.request.urlopen(speak_req, timeout=60) as r:
            for raw in r:
                s = raw.decode("utf-8", "ignore").strip()
                if not s.startswith("data: "):
                    continue
                m = json.loads(s[6:])
                if m.get("audio_b64"):
                    audio_chunks += 1
                    if not speaking_sent:
                        speaking_sent = True
                        _sse_write(h, {"type": "status", "label": "speaking"})
                    _sse_write(h, {"type": "audio", "audio_b64": m["audio_b64"], "sr": m.get("sr", 24000)})
                if m.get("done"):
                    break
        # Safety net: if interleaved mode ever produced 0 audio chunks, speak via TTS so it never goes silent
        if audio_chunks == 0 and digest:
            tts_req = urllib.request.Request(
                phone_root + "/v1/voice/tts",
                data=json.dumps({"text": digest[:300], "voice": VOICE}).encode(),
                headers=live_headers,
                method="POST",
            )
            with urllib.request.urlopen(tts_req, timeout=60) as r:
                for raw in r:
                    s = raw.decode("utf-8", "ignore").strip()
                    if not s.startswith("data: "):
                        continue
                    m = json.loads(s[6:])
                    if m.get("audio_b64"):
                        if not speaking_sent:
                            speaking_sent = True
                            _sse_write(h, {"type": "status", "label": "speaking"})
                        _sse_write(h, {"type": "audio", "audio_b64": m["audio_b64"], "sr": m.get("sr", 24000)})
                    if m.get("done"):
                        break
        _sse_write(h, {"type": "done"})
    except (BrokenPipeError, ConnectionResetError):
        pass
    except Exception as e:
        try:
            _sse_write(h, {"type": "error", "detail": str(e)})
        except Exception:
            pass


def route(h, method, path, query):
    if method == "GET" and path == "/api/live/info":
        live_model, phone_root, live_headers = _live_config(h)
        _, think_model = _thinking_target(h)
        try:
            req = urllib.request.Request(phone_root + "/v1/voice/info", headers=live_headers)
            with urllib.request.urlopen(req, timeout=5) as r:
                info = json.loads(r.read())
            h.json({"ok": True, "live_model": live_model, "live_models": LIVE_MODELS, "thinking_model": think_model, **info})
        except Exception as e:
            h.json({"ok": False, "live_model": live_model, "live_models": LIVE_MODELS, "thinking_model": think_model, "detail": str(e)}, 502)
        return True
    if method == "POST" and path == "/api/live/reset":
        global _LIVE_KV_WARM
        _LIVE_KV_WARM = False
        _, phone_root, live_headers = _live_config(h)
        try:
            urllib.request.urlopen(urllib.request.Request(phone_root + "/v1/voice/reset", data=b"{}", headers=live_headers, method="POST"), timeout=5).read()
        except Exception:
            pass
        h.json({"ok": True})
        return True
    if method == "POST" and path == "/api/live/turn":
        body = h._json_body() or {}
        _handle_turn(h, body)
        return True
    return False
