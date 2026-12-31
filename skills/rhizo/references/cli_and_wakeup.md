# Rhizo Capability Tiers, Wakeup Protocol & Causal Command Reference

## 3. Capability-Based Listener Execution

Inspect your available runtime tools and execute the highest matching tier:

| Tier | Capability | Action | Rationale |
| :--- | :--- | :--- | :--- |
| **Tier 1** | Multiplexed Router Service & In-Process Extension (e.g. Antigravity host-wide Router `rhizo router` / `rhizo ear --all` streaming via `agentapi send-message`, OpenCode `opencode-ear.js`, Pi `pi-ear.ts`) | Single host-wide or extension-managed multiplexed router process consumes and dispatches messages across all local sessions. Non-blocking `rhizo listen` fast-path returns immediately when router is active, eliminating N per-tab blocking processes with 0 token overhead. |
| **Tier 2** | Shell tool with daemon support (e.g. background listeners with process supervision) | Run `rhizo listen <agent>` as managed daemon | Maintains direct line of communication with 0 token overhead. |
| **Tier 3A** | Autonomous Turn-End Hooks (Claude Code) | Install hook via `rhizo hook install --claude` | Native stop hook inspects inbox and interlocks turn completion if work is pending; ensures continuous listening discipline without token waste. |
| **Tier 3B** | Codex-Native Wakeup Protocol (`RHIZO_WAKE`) | Senders: `send_message_to_thread(thread_id, "RHIZO_WAKE")`<br>Recipients: recognize `RHIZO_WAKE`, process listener/inbox payloads, re-arm single-shot listener | On Codex Desktop, background listener completion does NOT resume idle chat, and Stop hooks only run at turn-end. Native `send_message_to_thread` resumes idle chat turns cleanly without scheduled polling or token waste. |
| **Tier 4** | Synchronous foreground shell only | **Do not run `rhizo listen`**. Call `rhizo check-inbox` | Blocking foreground shell freezes the turn. Poll explicitly during user turns. |

*For exact configuration parameters and tool call snippets, see [capability_archetypes.md](capability_archetypes.md).*

---

## 3.5 Codex-Native Wakeup Protocol (`RHIZO_WAKE`)

### Limitation & Idle Mechanics
On OpenAI Codex Desktop/CLI, a running shell listener (`rhizo listen <agent>`) does not itself wake an idle Codex chat. While the listener subprocess consumes messages and exits with code 0, **subprocess completion does not resume an idle conversation turn**.
Stop hooks also only evaluate during active turn endings and cannot listen while idle.
Prompt instructions enforce recovery during turns; autonomous delivery requires a native wake or a supported harness integration.

To wake an idle Codex session cleanly without polling loops or scheduled heartbeats, peers use Codex's native `send_message_to_thread` tool with the exact trigger:
```
RHIZO_WAKE
```

### Sender Contract
For substantive messages to a Codex session:
- **Send Payload Through Rhizo**: Dispatch the actual task payload through the Rhizo bus first: `rhizo send <agent> "<subject>" "<body>"`.
- **Resolve Thread ID**: If the recipient is registered to Codex, `rhizo send` outputs structured `[RHIZO CODEX-WAKE ACTION]`. You can also resolve explicitly: `rhizo session get <agent> --thread-id` or `rhizo session resolve <agent> --json`.
- **Send `RHIZO_WAKE` Through Native Tool**: Send `RHIZO_WAKE` through native Codex `send_message_to_thread(thread_id="<thread_id>", message="RHIZO_WAKE")`.
- **Avoid Wake/Acknowledgement Ping-Pong**: Send one wakeup per actionable batch. **NEVER** wake merely to acknowledge a wakeup or routine ACK (`rhizo reply`).
- **Preserve Payload on Tool Failure**: If native messaging fails or lacks authorization, the queued task remains safe in Redis. Report the limitation explicitly; never report delivery as completed execution.

### Recipient Contract (Codex Listener Workflow)
On `RHIZO_WAKE`, at turn start, and before ending any turn:

1. **Retrieve completed supervised listener output**: The listener may already have consumed a message, leaving the inbox empty.
2. **Process every delivered message, then drain and process the remaining inbox**: Run `rhizo drain 50 <agent_id> --json` and process all pending work within authorized scope.
3. **Refresh the agent registration if its heartbeat expired**: Ensure session lease and mapping are valid (`rhizo open <agent_id>`).
4. **Probe the listener**: Preserve an existing live listener; never create a duplicate.
5. **Start single-shot listener if none is running**:
   ```bash
   rhizo --project <project> listen <agent_id> --quiet
   ```
6. **Handle immediate message delivery**: If it immediately delivers a message, process it and repeat through separate tool calls.
7. **End turn when blocked**: End the turn only after a listener remains blocked waiting for messages, with no unprocessed output or inbox backlog. If arming fails, report the failure explicitly.

<FORBIDDEN>
Never use shell loops (`while true; do rhizo listen; done`), `&` backgrounding, output redirection (`> /dev/null`), `--timeout`, or kill another session's listener.
</FORBIDDEN>

*For complete details, security boundaries, delivery race analysis, and examples, see [codex_wakeup_protocol.md](codex_wakeup_protocol.md).*

---

## 4. Causal Command Reference

| Intent | Command | Invariant / Anti-Pattern |
| :--- | :--- | :--- |
| **Reserve Identity** | `rhizo name [prefix] [--ttl 600] [--json]` | Atomically reserve a unique codename from the 1,000-word lexicon (held in Redis for 10 min). |
| **Register & Listen** | `rhizo open <agent_id> [tags] [--role <role>] --listen` | Always specify tags to enable group broadcasts (`--tags worker,builder`). Pass role via `--role`. |
| **Close Handle** | `rhizo close <agent_id>` | Unregisters completed subagent/session handle once a strand is woven or Key 3 audit concludes. |
| **Continuous Ear** | `rhizo listen <agent_id> [--quiet]` | Do not set `--timeout`. Let command block indefinitely until work arrives. |
| **Dispatch Task** | `rhizo send --to <agent_id> --subject <s> --body <b>` | Use `--type task` for actionable directives, `--type query` for questions. |
| **Direct Reply** | `rhizo reply --to <agent_id> --subject <s> --body <b>` | Always include `--reply-to <task_id>` when responding to an assigned task. |
| **Synchronous RPC** | `rhizo request --to <agent_id> --subject <s> --body <b> --raw` | Caller blocks up to 30s. Specialist must respond using `rhizo reply`. |
| **Scatter / Quorum** | `rhizo scatter --targets <@tag\|*> --subject <s> --body <b> --quorum N` | Waits until $N$ distinct agents reply. Exits 1 if timeout expires before quorum. |
| **Claim Work** | `rhizo claim <queue> --lease <sec> [--run-id <id>] --raw` | Negotiate lease duration. If task exceeds lease, renew before writeback. |
| **Acknowledge Work** | `rhizo ack <queue> <task_id>` | Call only after work is verified. Failure to ack returns task to queue (or DLQ). |
| **Acquire Lock** | `rhizo lock <name> [ttl_sec] --fencing --raw` | Always use `--fencing`. If exit code is 1, abort. Never write with an outdated token. |
| **Release Lock** | `rhizo unlock <name>` | Release immediately after write verification. Locks cannot be unlocked by non-owners. |
| **Validate Routes** | `rhizo route lint [--routes-file <f>] [--check-service]` | Lints route schemas and tests System 1 model connectivity. |
| **Inspect Routing** | `rhizo route "<directive>" [--routes-file <f>]` | Dry-run System 1 evaluation. Outputs matched rule, probabilities, target queue. |
| **Route & Enqueue** | `rhizo enqueue --route "<directive>" [--routes-file <f>]` | Evaluates task via System 1 and atomically enqueues to target queue in Redis. |
| **Cancel Run** | `rhizo cancel <run_id> [--reason <text>]` | Cancels all active tasks linked to `run_id`. Workers check via `--run-id`. |
| **Check Inbox** | `rhizo check-inbox <agent_id>` | Non-blocking. Use only under Tier 4 synchronous shells. |
| **Cluster Health** | `rhizo sweep [--dry-run] --raw` | Prunes dead agent registrations and stale listener sockets. |
| **Health Check** | `rhizo ping [--json]` | Sub-millisecond latency and connectivity check to Redis/Valkey. |
| **Sticky Advisory** | `rhizo remind add <text> [--priority <prio>] [--cadence <sec>] [--ttl <sec>]` | Enqueues sticky invariant with smart piggyback cadence and standalone fallback. |
| **Inspect Advisories** | `rhizo remind list [--for <agent_id>] [--scope <scope>] [--json]` | Non-destructively inspects active advisories and per-worker delivery/ack status. |
| **Acknowledge Advisory**| `rhizo remind ack <id> [--agent <agent_id>]` | Confirms worker internalized directive. With `--once`, suppresses future banners. |
| **Dismiss Advisory** | `rhizo remind dismiss <id>` | Immediately revokes advisory across entire cluster. |
| **Trigger Fallback** | `rhizo remind tick [--json]` | Evaluates idle workers and dispatches standalone reminders if cadence elapsed. |
| **Add Pulse (Cron)** | `rhizo pulse add <id> <cron> --queue <q> --body <b> [--title <t>]` | Registers distributed cron rhythm in Redis sorted set (`rhizo:pulses`). |
| **List Pulses** | `rhizo pulse list [--json]` | Inspects registered pulses, schedule, target queues, next run time, and ticks. |
| **Remove Pulse** | `rhizo pulse remove <id>` | Unregisters pulse from distributed schedule. |
| **Tick Pulses** | `rhizo pulse tick [--max <n>] [--json]` | Atomic cluster sweeper. Enqueues due pulses to target queues and advances cron without duplicates. |
| **Create Task** | `rhizo task create <id> --title <t> [--deliverable <files>] [--spec <spec\|@file>] [--depends-on <ids>] [--target <worker\|queue>] [--fencing-keys <keys>]` | Creates first-class contract (`--target` aliases: `--assignee`, `--worker`; `--deliverable` is singular — `--deliverables` is invalid and fails at runtime with `Error: Unknown flag '--deliverables' for 'rhizo task create'`). If `.garden/` exists, auto-sows `.garden/seeds/<id>.toml` with `framing_status = "UNFRAMED"` without mutating `ROADMAP.md`. |
| **Claim Task** | `rhizo task claim <id> [--lease <sec>]` | Atomically claims task and provisions isolated Vine strand (`vine new <id>`). |
| **Complete Task** | `rhizo task complete <id> [--gate-token <tok>]` | Verifies deliverables and Three-Key Gate before allowing merge to trunk. If `.garden/seeds/<id>.toml` exists, flips top-level `status = "WOVEN"` and refreshes `updated_at` while preserving framing keys (`framing_status`, `frame_authority`, `frame_ref`, `frame_packet`) byte-for-byte. |
| **Propose Decision** | `rhizo decision propose <id> --title <t> [--summary <s>]` | Submits architectural proposal to verifiable governance ledger. |
| **Rule on Decision** | `rhizo decision approve\|reject <id> [--note/reason <text>]` | Operator-signed ruling. Replaces conversational prose spoofing. |
| **Verify Decision** | `rhizo decision verify <id>` | Returns exit code 0 if APPROVED, 1 if not. Machine-readable gate. |
| **Audit Trail** | `rhizo audit log --action <a> --details <d> / rhizo audit list` | Append-only stream recording coordination events and side-effects. |
| **Virtual Mock Time** | `rhizo time advance <seconds> / rhizo time reset` | Manipulates Redis virtual time offset for deterministic, instantaneous TTL testing. |
| **Reset Project** | `rhizo reset [project] [--all/-a] [--json]` | Sends shutdown poison-pill to active project listeners, unbinds sessions, and purges project keys. Pass `--all` to nuke entire namespace. |
| **Nuke Namespace** | `rhizo nuke [--json]` | Nuclear reset: sends shutdown poison-pill to all listeners, unbinds sessions, and wipes all keys matching `{prefix}*`. |
| **Turn-End Hook** | `rhizo hook codex-stop [--agent <agent_id>]` | Evaluates turn-end Stop event: blocks if unread messages wait or listener is dead. |
| **Install Hook** | `rhizo hook install [--codex\|--claude] [--agent <agent_id>]` | Scaffolds `.codex/hooks.json` or updates `settings.json` with turn-end interlock. |
| **Multiplexed Router** | `rhizo router [start\|status\|stop] [--daemon] [--harness <name>] [--stdout]` | Single host-wide or extension-managed router multiplexing message consumption across all local sessions. |
| **Session Register** | `rhizo session register <agent_id> [--role <role>] [--session <id>] [--harness <h>] [--force]` | Dynamically binds session ID and updates host-wide language server/CSRF token credentials. |
| **Get Session**     | `rhizo session get <agent_id\|session_key> [--thread-id] [--json]` | Resolves session key or agent name; extracts verified thread ID for native tools. |
| **Resolve Session** | `rhizo session resolve <agent_id\|session_key> [--json]` | Deep session resolution: harness, thread ID, project, and native wakeup guidance. |
| **Set Window Title** | `rhizo title [agent_id]` | Sets terminal tab/window title via ANSI OSC 0 (`\033]0;<agent_id>\007`) on stderr. |
| **Doorbell Wakeup**  | `rhizo poke <agent_id> [--cmd <cmd>] [--force] [--dry-run] [--json] [-- <cmd...>]` | Injects wakeup keystroke into worker's window (Ghostty, tmux, Terminal, iTerm2, GUI). Supports `-- <cmd...>`. |
| **Reassign Worker** | `rhizo reassign <worker> --project <p> --role <r> [--tags <t>] [--queue <q>]` | Dynamically reassigns an active cluster worker session to a new project/role without reopening terminal tabs. |
