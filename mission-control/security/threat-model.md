# Mission Control Threat Model

## Scope
- OpenClaw multi-agent control plane
- Gateway runtime and cron/event orchestration
- Cross-agent messaging and Telegram trace delivery
- Workspace files and policy assets

## Assets
- API keys and provider credentials
- Agent prompts, policies, contracts
- Session transcripts and A2A trace logs
- Repository source code and deployment scripts

## Trust Boundaries
- External providers (model APIs)
- Messaging channels (Telegram/WhatsApp/Discord/etc.)
- Local machine runtime and file system
- Agent tool execution boundary (`exec`, file edits, network)

## Top Threats
- Secret leakage in repo/config/session logs
- Prompt injection via untrusted web/content inputs
- Tool misuse (unsafe exec or destructive command execution)
- Silent routing drift (wrong model/provider or wrong target agent)
- Observability gaps hiding failed delegated runs

## Controls
- Secrets in `env.*` only, never hard-coded in tracked files
- Research-first + repo determinism gates before implementation
- Build auto-fix loop with bounded retries
- A2A digest/trace split with correlation IDs and delivery metrics
- Control-loop watchdog + self-heal + evaluator scoring

## Residual Risks
- Human-approved high-risk actions can still be misused
- Third-party channel outages can delay trace visibility
- Model regressions can pass syntax checks but degrade quality

## Security SLO
- Zero plaintext secrets in tracked files
- Zero unresolved critical policy drift items per release
- Control-loop reports updated on schedule
