# Provider compatibility

Otto probes provider versions locally and classifies them without changing provider-global configuration.

| Provider | Minimum supported | Tested range | Current local fixture |
|---|---:|---:|---:|
| Claude Code | 2.1.0 | >=2.1.0 and <3.0.0 | 2.1.187 |
| OpenAI Codex CLI | 0.100.0 | >=0.100.0 and <1.0.0 | 0.144.3 |
| Cursor CLI | calendar build | 2026.08 builds | 2026.08.04-aaa8809 |
| Kimi Code CLI | 0.34.0 | >=0.34.0 and <1.0.0 | 0.34.0 |
| OpenCode | 1.18.0 | >=1.18.0 and <2.0.0 | 1.18.15 |
| Grok Build TUI | 1.0.0 | >=1.0.0 and <2.0.0 | 1.0.3 |
| Generic shell | Configured executable | macOS system shell | system |

Versions below the minimum are reported as unsupported. Versions newer than the tested range or versions that cannot be parsed are reported as untested; Otto keeps launch available so a newly released CLI does not become an artificial outage. Diagnostics and onboarding show the same classification.

Update this matrix and its golden tests whenever provider flags, structured output, session resume, completion markers, or MCP behavior changes. Credentialed smoke tests remain a release gate.

## Automated compatibility and recovery checks

The Provider compatibility and recovery workflow runs daily, on demand, and on changes to its probe.
It installs the newest Codex and Claude CLIs in a temporary runner directory, then checks only their
initialization contracts. It sends no user prompt, starts no model inference, and needs no account or
API key. Hook execution, external MCP servers and session persistence are disabled for Claude.

The probe has a shared deadline, a bounded output budget and process-group cleanup. It suppresses
provider stderr and never prints response payloads, account information or credentials. Run its
hermetic regression tests with `python3 scripts/test-provider-protocol-canary.py`.

Run `python3 scripts/provider-protocol-canary.py --codex /path/to/codex --claude /path/to/claude`
to inspect installed CLIs. A failure exits nonzero and identifies the provider and contract stage.
Review the failed Actions run before updating an adapter; this workflow does not install provider
updates on users' Macs or change their selected executable automatically.

The same job runs existing Swift adapter/handshake tests, the historical v1 workspace migration,
future-schema refusal, process-restoration and interrupted-transaction tests, plus voice approval
and real local-process redirect tests. These checks protect saved-data and restart contracts.
They do not install an old signed app, exercise a real microphone or put the Mac to sleep; packaged
app and hardware acceptance remain separate release checks.
