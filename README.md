<p align="center">
  <img src="README_assets/logo.png" alt="JoeBro" width="120">
</p>

<h1 align="center">JoeBro</h1>

<p align="center">Local-first agent orchestration and a personal agent for Mac and iPhone. Your files, your models, your machine.</p>

<p align="center">
  <a href="https://github.com/joexk1/JoeBro/stargazers"><img src="https://img.shields.io/github/stars/joexk1/JoeBro?style=flat&logo=github&label=stars" alt="GitHub stars"></a>
  <a href="https://github.com/joexk1/JoeBro/releases"><img src="https://img.shields.io/github/downloads/joexk1/JoeBro/total?style=flat&label=downloads" alt="Downloads"></a>
  <a href="https://github.com/joexk1/JoeBro/releases/latest"><img src="https://img.shields.io/github/v/release/joexk1/JoeBro?style=flat&label=release" alt="Latest release"></a>
  <img src="https://img.shields.io/badge/platform-macOS%20%7C%20iOS-lightgrey?style=flat&logo=apple" alt="Platform: macOS and iOS">
  <a href="LICENSE"><img src="https://img.shields.io/github/license/joexk1/JoeBro?style=flat&label=license" alt="License: GPLv3"></a>
  <a href="https://github.com/joexk1/JoeBro/commits/main"><img src="https://img.shields.io/github/last-commit/joexk1/JoeBro/main?style=flat&label=last%20commit" alt="Last commit"></a>
</p>

![Claude Code, Codex, OpenCode and Antigravity, side by side](README_assets/plates/mac-plate-orchestration.png)

JoeBro is a free, open-source, local-first app for running your coding agents and personal agent from your own Mac and iPhone. Your files, MCP servers, memory, models, and keys stay on your machine. No account, no JoeBro server, no telemetry. Nothing leaves your network unless you pick a cloud API.

In 2.0, the old workspace bloat is gone and everything useful now lives in one unified local backend shared between Mac and iPhone. It's faster, cleaner, and focuses on the parts people actually use: coding-agent orchestration and a personal agent that works everywhere you do.

> Want the older workspace version or the Windows/Linux Rust app? **[JoeBro Legacy](https://github.com/joexk1/JoeBro-Legacy)** has the final workspace releases for macOS (notarised), iOS, and Rust.

**Website:** [joebro.pages.dev](https://joebro.pages.dev/) · **iPhone app:** [JoeBro Mobile](https://github.com/joexk1/JoeBro-Mobile) · **Plugins:** [joebro-plugins](https://github.com/joexk1/joebro-plugins) · **Legacy:** [JoeBro Legacy](https://github.com/joexk1/JoeBro-Legacy)

---

### Install with one command

```bash
curl -fsSL https://joebro.pages.dev/install.sh | bash
```

Downloads the signed Mac app, verifies it, wires JoeBro into Claude Code, Codex, and OpenCode, and offers to set up the iPhone app. Needs macOS 26 or later (Apple Silicon). Or grab the `.dmg` straight from [Releases](https://github.com/joexk1/JoeBro/releases/latest).

---

## Own your orchestration

Run **Claude Code, Codex, OpenCode, and Antigravity** side by side as structured live threads. Split panes, nested subagents, queued follow-ups, native permission modes, effort controls, and live usage rings. Approve or steer any agent from your Mac or your phone.

![One personal agent, shared across Mac and iPhone](README_assets/plates/mac-plate-personal.png)

---

## Bring your own personal agent models

One personal agent shared between Mac and iPhone. Run **local models** (Ollama, LM Studio, `localinf`, llama.cpp, vLLM) or plug in **your own API keys** (Anthropic, OpenAI, Google, OpenRouter). Switch models whenever you like without losing your chat history, MCPs, or memory.

![Bring your own personal agent models](README_assets/plates/mac-plate-byo-models.png)

---

## Local live voice

Hit the lightning bolt in the Personal Agent to open **Live Voice**: a full-screen Living ASCII orb with speech-to-speech, interruption, and tool calls saved straight into your normal chat log.

![Talk to your agent, completely locally](README_assets/plates/mac-plate-live-voice.png)

---

## Theming

Drop in your own photo wallpapers, dial the UI opacity from translucent glass to frosted to solid, pick a colour palette (Mono, Cobalt, Ember, Phosphor, Violet, Rose, Moss, Sand), and switch between dark and light mode.

![Wallpapers, glass opacity, and palettes](README_assets/plates/mac-plate-theming.png)

---

## Local-first, no account

![Local-first. No account. No cloud middleman.](README_assets/plates/mac-plate-local-first-no-account.png)

- **Your files and repos:** Agents work directly on your folders, with isolated git worktrees for Night Shift overnight runs.
- **Your memory and MCPs:** One local SQLite memory store and MCP tool pool shared across every agent and device.
- **Your agent access:** Your iPhone pairs straight to your backend over LAN or Tailscale with a local token.
- **Open source (GPL-3.0):** Read the code, self-host the backend on a Mac or Raspberry Pi, and keep it running as long as you want.

---

## Build from source

1. Clone this repo and open `JoeBro.xcodeproj` in Xcode.
2. Copy `Config/Local.xcconfig.example` to `Config/Local.xcconfig` and set `DEVELOPMENT_TEAM`.
3. Pick the **JoeBro** scheme and press Run.

See [GETTING_STARTED.md](GETTING_STARTED.md) and [RELEASING.md](RELEASING.md) for more.
