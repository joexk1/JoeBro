---
name: joebro
description: Use JoeBro's shared agent substrate — send push notifications to the user's phone, share durable project memory across harnesses, check or coordinate other running agents, and invoke installed JoeBro plugins.
---

# JoeBro Agent Substrate Skill

Use this skill whenever you are working in a project connected to JoeBro and want to:
1. **Notify the user on their phone** when a long task finishes, hits a blocker, or needs a decision.
2. **Read or save durable project memory** so Claude Code, Codex, Antigravity, OpenCode, and the Personal Agent all share the same facts.
3. **Coordinate across other running coding agents** (list, inspect, or send follow-ups).
4. **Use or build JoeBro plugins** for headless integrations (calendar, email, smart home, custom tools).

## 1. Push Notifications to the User's Phone

Use the `joebro_ping` MCP tool (available whenever the `joebro` MCP server is enabled):

- **When to ping:**
  - Long build/deploy/render/test run finished cleanly and the user may be away from their desk.
  - You are genuinely blocked on a decision, missing credential, or approval.
- **When NOT to ping:**
  - Routine intermediate steps or quick replies while the user is actively watching.
- **Keep messages short and actionable** (1–2 sentences: what happened + what's next).

Example MCP call:
```json
{
  "tool": "joebro_ping",
  "arguments": {
    "message": "Build finished and all 134 tests passed. Ready for your review."
  }
}
```

## 2. Shared Memory Across All Harnesses

- Start non-trivial work in a repo by calling `memory_project_brief` (or `memory_recall`) to get durable project facts, commands, and gotchas learned by other agents.
- When you discover a durable fact (architecture decision, gotcha, build/test command, user preference for the repo), save it with `memory_remember` — keep facts concise, concrete, and free of secrets or raw logs.
- When an old fact becomes outdated, update it with `memory_supersede` rather than leaving contradictions.

## 3. Multi-Agent Coordination

- `coding_agents_list`: See what other agents are running on the user's machines (`claude`, `codex`, `opencode`, `agy`), their status, and what they are doing.
- `coding_agent_detail`: Read another agent's recent transcript/progress.
- `coding_agent_send`: Hand off an instruction or follow-up to another running or idle agent.

## 4. Plugins & Headless Connectors

- `joebro_plugin_list`: See installed headless plugins and connectors.
- `joebro_plugin_spec`: Read the `joebro.plugin/1` spec when creating a new plugin for the user.
- `joebro_plugin_install` / `joebro_plugin_test`: Install and verify a plugin so every agent harness and the Personal Agent can use it immediately.
