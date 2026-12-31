# Rhizo Essential Coordination Workflows

## 6. Essential Coordination Workflows

### A. Agent Identity Allocation & Context Retention
Coding harness tools execute in isolated subshells (`bash -c` / `zsh -c`) that do not preserve shell environment variables across turns (`NAME=$(rhizo name)` is lost in subsequent turns).

1. Acquire an atomically held unique codename:
```bash
rhizo name
# Stdout: rhizo-sequoia
```
2. Note the returned codename in your reasoning context (`"My assigned name is rhizo-sequoia"`).
3. Pass that literal name in all subsequent tool calls:
```bash
rhizo open rhizo-sequoia "backend,worker"
rhizo listen rhizo-sequoia
```

### B. Distributed Locking with Monotonic Fencing
Before editing a shared file, database schema, or deployment resource, acquire a fencing token:
```bash
FENCE=$(rhizo lock file:config.json 60 --fencing --raw) || { echo "Lock collision"; exit 1; }
# Perform edits safely...
# Verify token has not been superseded before saving...
rhizo unlock file:config.json
```
<FORBIDDEN>
Never perform shared mutations if your lease expired. If a lease expires, another agent may have acquired a higher fencing token; proceeding causes silent data overwrites (zombie writes).
</FORBIDDEN>

### C. Competing-Consumers Queue with Dead-Letter Leases
Workers claim tasks from shared project queues:
```bash
# 1. Atomically claim task with a 120s lease:
TASK=$(rhizo claim queue:frontend:tasks --lease 120 --raw) || exit 0
TASK_ID=$(echo "$TASK" | jq -r '.id')
# 2. Execute task...
# 3. Confirm completion and release lease:
rhizo ack queue:frontend:tasks "$TASK_ID"
rhizo reply --to <project>-orchestrator --subject "Task complete" --body '{"status":"ok"}' --reply-to "$TASK_ID"
```

### D. System 1 Intelligent Directive Routing
When receiving unclassified user directives or multi-agent tasks:
1. Validate routing definitions and service health:
```bash
rhizo route lint --check-service
```
2. Test where a directive routes without executing (dry-run):
```bash
rhizo route "Fix off-by-one bounds check in graphics display buffer"
```
3. Atomically classify and dispatch to the resolved queue:
```bash
rhizo enqueue --route "Fix off-by-one bounds check in graphics display buffer"
```
4. If System 1 service is unreachable or unconfigured, fallback to explicit queue enqueue:
```bash
rhizo enqueue queue:firmware:tasks --body '{"directive":"Fix off-by-one..."}'
```

### E. Quorum Consensus Across Agents
Orchestrators fan out decision proposals and await consensus:
```bash
rhizo scatter --targets "@reviewers" --subject "Architecture Approval" --body '{"proposal":"RFC-101"}' --quorum 2 --timeout 30
```

### F. Global Run Cancellation
When an orchestrator aborts a workflow, all worker loops pass `--run-id` to terminate immediately:
```bash
# Orchestrator abort:
rhizo cancel run-90210 --reason "User requested stop"

# Worker loop awareness (exits 0 immediately if run is cancelled):
rhizo claim queue:build:tasks --lease 60 --run-id run-90210
```

### G. Sticky Reminders & Operational Advisories (`rhizo remind`)
Prevent context drift, token amnesia, and late-joining agent ignorance without causing token thrash or banner fatigue:

1. **Add Sticky Advisory**:
```bash
rhizo remind add "MUST run vine gate before completing any task" \
  --priority CRITICAL \
  --cadence 15m \
  --ttl 4h
```
- **Opportunistic Piggyback**: When an agent drains or listens (`rhizo drain`, `rhizo inbox`, `rhizo listen`), Rhizo automatically attaches the top active advisories to the incoming message payload if the agent's cadence window has elapsed.
- **Cadence Anti-Fatigue**: Reminders are not repeated on every message. Once shown, the agent enters a cooldown window (`--cadence 15m`), keeping messages clean.
- **Standalone Fallback**: If an agent is idle or receives no peer messages across its cadence window, `rhizo remind tick` dispatches a standalone HMAC-signed broadcast into its inbox.

2. **Non-Destructive Inspection (Side-Effect Free)**:
```bash
# Peek at active reminders and delivery/ack status for a worker without consuming:
rhizo remind list --for claude-worker-1 --json
```

3. **Worker Acknowledgment & Dismissal**:
```bash
# Worker confirms it has internalized the directive:
rhizo remind ack rem-1 --agent claude-worker-1

# Operator or orchestrator revokes an advisory:
rhizo remind dismiss rem-1
```

### H. First-Class Task Lifecycle & Leases (`rhizo task`)
Replace prose-based task assignments with state-machine-governed contracts:

1. **Create Task with Typed Deliverables Contract**:
```bash
rhizo task create task-auth-01 \
  --title "Implement JWT refresh token rotation" \
  --deliverable "src/auth/jwt.nim,tests/test_jwt.nim" \
  --spec "Rotate tokens every 15 minutes; store revoked tokens in Redis"
```
- Valid flags: `--title <t>`, `--deliverable <files>` (singular; `--deliverables` is invalid and exits 2 with `Error: Unknown flag '--deliverables' for 'rhizo task create'`), `--spec <spec|@file>` (not `--description`), `--depends-on <ids>`, `--target <worker|queue>` (aliases `--assignee`, `--worker`), and `--fencing-keys <keys>`.
- If a `.garden/` directory is present in the project tree, `rhizo task create` automatically sows `.garden/seeds/<id>.toml` with `framing_status = "UNFRAMED"` without auto-mutating canonical `ROADMAP.md` (run `rhizo roadmap` or `garden roadmap --sync` explicitly if you want to regenerate `ROADMAP.md`).

2. **Claim Task & Automatic Vine Strand Virtualization**:
```bash
# Atomically claims task with a 30-minute lease and provisions an isolated Vine strand:
rhizo task claim task-auth-01 --lease 1800
# Automatic stdout: [VINE INTEGRATION] Provisioned Rift CoW strand 'task-auth-01' via 'vine new task-auth-01'
```

3. **Progress Updates**:
```bash
rhizo task progress task-auth-01 --message "Implemented token refresh logic; running tests"
```

4. **Complete Task with Three-Key Gate Verification**:
```bash
# Requires passing 'vine gate' verification token before allowing completion:
rhizo task complete task-auth-01 --gate-token "GATE_PASSED_v0.1"
```
- If `.garden/seeds/<id>.toml` exists, `rhizo task complete` flips top-level `status = "WOVEN"` and refreshes `updated_at` while preserving framing keys (`framing_status`, `frame_authority`, `frame_ref`, `frame_packet`) byte-for-byte.

### I. Cryptographic Operator Decisions & Rulings (`rhizo decision`)
Replace conversational prose spoofing with an immutable, verifiable decision ledger:

1. **Propose Architecture Decision**:
```bash
rhizo decision propose dec-db-01 \
  --title "Migrate session store from Postgres to Redis" \
  --summary "Reduces p99 latency from 45ms to 1.2ms under 10k concurrent agents"
```

2. **Operator Ruling (Approve / Reject)**:
```bash
rhizo decision approve dec-db-01 --note "Approved with 30-day data retention requirement"
# Or:
rhizo decision reject dec-db-01 --reason "Postgres transaction guarantees required for billing"
```

3. **Automated Verification in CI / Pre-Flight**:
```bash
# Exits code 0 if APPROVED, exits code 1 if not approved:
rhizo decision verify dec-db-01 || { echo "Gate blocked: decision not approved"; exit 1; }
```

### J. Single-Shot Listener Discipline & Re-Arming Protocol
<CRITICAL>
Every 'rhizo listen' execution MUST be a single-shot foreground command that terminates immediately upon delivering ONE message.
</CRITICAL>

**Why Bash Loops Are Strictly Forbidden**:
When an agent or task tool executes `while true; do rhizo listen; done`, the subshell never terminates. The harness pauses indefinitely waiting for tool completion, trapping the message payload inside an unmonitored background log. The parent orchestrator never wakes up!

**How to Re-Arm by Capability Tier**:
When `rhizo listen` delivers a message, it exits with code 0 and prints:
```text
[RE-ARM INSTRUCTION FOR CODING AGENT]
Listener Identity: @claude-worker-1 (this is YOU)
Delivered Message: 'msg_104' from @<project>-orchestrator
To continue listening, relaunch this EXACT command using your capability tier (NOT a shell loop!):
  Exact command: rhizo listen claude-worker-1
Capability-Tier Invocations (SKILL.md Section 3):
  - Tier 1 (Continuous Ear & In-Process Extension): Antigravity uses 'rhizo ear' / '--agy-ear' streaming with native hooks ('rhizo hook install --antigravity'); OpenCode/Pi run in-process fibers automatically.
  - Tier 2 (Shell Daemon): run_command(CommandLine="rhizo listen claude-worker-1", IsDaemon=true, WaitMsBeforeAsync=500)
  - Tier 3A (Claude Code Turn-End Hook): rhizo hook install --claude
  - Tier 3B (Codex Native Wakeup): Arm supervised single-shot 'rhizo listen codex-worker-1'; senders wake idle chats via RHIZO_WAKE.
  - Tier 4 (Synchronous Shell): Run 'rhizo listen claude-worker-1' directly in foreground (or 'rhizo check-inbox')
```
Select the invocation matching your runtime environment's capability tier (defined in [Capability-Based Listener Execution](cli_and_wakeup.md#3-capability-based-listener-execution)):
- **Tier 1 (Continuous Ear & In-Process Extension e.g. Antigravity, OpenCode, Pi)**: Antigravity streams turns continuously via `rhizo ear` (`--agy-ear`) and lifecycle hooks (`rhizo hook install --antigravity`); OpenCode/Pi extensions run in-process fibers.
- **Tier 2 (Shell Daemon)**: Launch via `run_command(CommandLine="...", IsDaemon=true, WaitMsBeforeAsync=500)` to maintain direct unblocked conversation flow.
- **Tier 3A (Claude Code Turn-End Hook)**: Install lifecycle stop hook via `rhizo hook install --claude`.
- **Tier 3B (Codex Native Wakeup)**: Arm supervised foreground single-shot `rhizo listen <agent>`. Senders wake idle sessions via `send_message_to_thread(thread_id, "RHIZO_WAKE")`. See [Codex-Native Wakeup Protocol](cli_and_wakeup.md#35-codex-native-wakeup-protocol-rhizo_wake).
- **Tier 4 (Synchronous Foreground Shell)**: Run single-shot in foreground or poll non-blocking via `rhizo check-inbox`.

### K. Health Probing & Watchdog Checks (`rhizo probe`, `rhizo watchdog`)

1. **Agent Health Probe (`rhizo probe`)**:
Assess peer liveness, heartbeat age, registered listener PID/host, and unread inbox depth:
```bash
rhizo probe <agent> [--json]
```

2. **Self-Audit Watchdog Check (`rhizo watchdog check`)**:
Inspect whether the calling session or target agent should be listening, whether work is currently in flight, and detect silent stall conditions:
```bash
rhizo watchdog check [--agent <name>] [--json] [--expect-listening]
```
Exit Codes & Verdicts:
- `0` (`OK` / `LISTENING`): Active listener process healthy and verified.
- `0` (`STAND_DOWN` / `IDLE`): Zero in-flight tasks and zero unread messages. Stand down; listener not required.
- `2` (`ACTION_REQUIRED` / `REARM_LISTENER`): In-flight tasks exist but listener is dead or missing. Run recommended command `rhizo listen <name>`.
- `2` (`ACTION_REQUIRED` / `UNREAD_MESSAGES`): Unconsumed inbox messages waiting. Drain and re-arm listener.

### L. Hybrid Window Targeting & The Doorbell Protocol (`rhizo title`, `rhizo poke`)

1. **Dynamic ANSI Terminal Tab & Window Titling (`rhizo title`)**:
   - `rhizo open <agent_id>` automatically stamps the active terminal tab and window name to `@<agent_id>` using standard ANSI OSC 0 escape sequences (`\033]0;<agent_id>\007`).
   - `rhizo listen <agent_id>` dynamically stamps `@<agent_id> (listening)` while awaiting messages, and restores `@<agent_id>` upon exit.
   - All escape sequences are emitted to `stderr`, keeping `stdout` completely clean for JSON parsing and shell piping (`rhizo listen | jq .`).
   - Run `rhizo title [agent_id]` to manually or programmatically set the window title of the current pane or tab.

2. **Window-Targeted Doorbell Wakeup (`rhizo poke`)**:
   When an agent has stalled, gone deaf, or when external tools (ChatGPT, macOS Accessibility, AppleScript) need to reach an agent window directly by name:
   ```bash
   rhizo poke claude-worker-1
   # Or inject a custom command via -- (or --cmd):
   rhizo poke claude-worker-1 -- rhizo listen claude-worker-1
   ```
   - **Cascading Target Resolution**:
     1. `tmux`: checks `tmux list-panes` matching pane title or window name and dispatches `tmux send-keys -t <pane> <cmd> C-m`.
     2. macOS `Ghostty`: sends native AppleScript (`tell application "Ghostty" ... input text cmd to term ... send key "enter" to term`) without stealing window focus.
     3. macOS `Terminal.app`: uses `do script cmd in selected tab of w`.
     4. macOS `iTerm2`: uses `tell s to write text cmd`.
     5. macOS Universal GUI / Electron / IDEs (Antigravity, Cursor, VS Code, Claude Desktop): falls back to `System Events` targeting window title matches.
   - **Health Interlock Safety Guard**:
     `rhizo poke` queries `rhizo probe <agent>`. If the worker is already actively listening with 0 unread messages, injection is skipped (`status: SKIPPED`) to protect healthy listening agents from having text injected into their stdin.
     Pass `--force` (`-f`) to override this check.
   - **Dry Run**:
     Pass `--dry-run` (`-n`) to inspect window discovery and verify matching windows without executing keystrokes.

### M. Distributed Redis ZSET Cron & Heartbeat Pulses (`rhizo pulse`)

Rhizo provides high-availability distributed cron scheduling without requiring background OS daemons or single-point-of-failure loops:
1. **Register a Recurring Pulse**:
   ```bash
   rhizo pulse add "nightly-audit" "0 2 * * *" --queue "queue:rhizo:tasks" --body "Nightly health audit" --title "Nightly Audit"
   ```
2. **List Registered Pulses**:
   ```bash
   rhizo pulse list [--json]
   ```
3. **Cluster Sweeper Tick (`rhizo pulse tick`)**:
   Any worker or cluster watchdog invoking `rhizo pulse tick` safely evaluates due pulses. Uses atomic Lua scripts over Redis sorted set `rhizo:pulses`:
   ```bash
   rhizo pulse tick [--max 10] [--json]
   ```
   - Automatically enqueues work items to target queues.
   - Calculates the next Unix timestamp from the cron expression.
   - Reschedules atomically with zero duplicate firings across concurrent sweepers.
4. **Remove a Pulse**:
   ```bash
   rhizo pulse remove <pulse_id>
   ```
