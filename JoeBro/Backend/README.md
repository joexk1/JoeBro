# JoeBro Backend (Self-Hostable Agent Substrate & Orchestrator)

Standalone Python 3.9+ server (zero mandatory third-party deps) powering both **JoeBro** (macOS) and **JoeBro Mobile** (iOS).

## Quick Start (Self-Hosted)

```bash
JOEBRO_DATA_DIR=~/.joebro-server \
python3 joebro_backend.py --host 0.0.0.0 --port 8771
```

## Features
- **Structured Agent Orchestration** (`jb_adapters.py`): native protocol adapters for Antigravity (`agy acp`), Claude Code (`stream-json`), Codex (`codex app-server`), and OpenCode (`opencode run --format json`).
- **Real-Time Event Stream** (`GET /api/events/stream`): Server-Sent Events pushing deltas, tool calls, approvals, and status updates immediately.
- **Headless Substrate**: Shared Memory (`jb_sharedmem.py`), Plugins (`jb_plugins.py`), MCP servers, Skills (including bundled `skills/joebro/SKILL.md`), CalDAV Calendar, IMAP/SMTP Email, Apple Reminders & Health sync, and Personal Agent (BYO API key).
- **Single-Pill Push & Live Activities** (`jb_push.py`): APNs push notifications + Dynamic Island updates without Lock Screen pill stacking.
