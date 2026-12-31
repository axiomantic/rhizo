---
name: rhizo
description: "Multi-agent coordination, inter-terminal messaging, distributed mutex locking with monotonic fencing tokens, task queues, Redis cron scheduler (rhizo pulse), System 1 routing (Laya, Kev, Decider, Jev), DAG pipelines, and the Codex-native wakeup protocol (RHIZO_WAKE) for autonomous turn resumption. Use when coordinating across AI assistant sessions, handling RHIZO_WAKE signals, acquiring mutex locks, dispatching peer tasks, consuming from queues with leases/DLQ, scheduling recurring cron jobs with pulse, running consensus ballots, electing mesh leaders, managing roundtable floor control, or sweeping dead listeners. Triggers: 'rhizo', 'RHIZO_WAKE', 'wake', 'pulse', 'cron', 'coordinate', 'inter-agent', 'lock resource', 'mutex', 'fencing token', 'work queue', 'enqueue', 'claim task', 'blackboard', 'floor control', 'ballot', 'leader election', 'dag pipeline', 'sweep'."
---

# Rhizo: High-Performance Inter-Agent Coordination Bus

## 0. Prerequisite & Bootstrapping

All multi-agent operations require the native `rhizo` CLI. If missing, install globally:
```bash
npm install -g @axiomantic/rhizo
# Or install full triad:
npm install -g @axiomantic/rhizo @axiomantic/vine @axiomantic/garden
```

> [!TIP]
> **Zero-Install Fallback (`npx`)**: In restricted environments where global installations are prohibited, prefix commands with `npx -y @axiomantic/rhizo <command>`.

---

## 1. Setup, Environment Verification & System 1 Routing

Verify Redis/Valkey connectivity before coordinating: `rhizo ping` (`✓ Connected to Redis at 127.0.0.1:6379`).
Configuration layers tracked `.rhizo.toml` (`~/.config/rhizo/config.toml`), git-ignored `.rhizo.local.toml`, and `.env.local`/`.env` (see [`docs/configuration.md`](../../docs/configuration.md)).

> [!NOTE]
> **System 1 Routing is strictly OPTIONAL.** Core Rhizo (`open`/`send`/`listen`, `lock --fencing`, explicit `rhizo enqueue <queue>`, floor control, ballots, leader election) requires **zero ML models, zero Python, and zero config**.

For optional <40ms semantic triage (`rhizo enqueue --route "<directive>"`), rules cascade: built-in baseline -> `~/.config/rhizo/rhizo-routes.yaml` -> `<git-root>/rhizo-routes.yaml` -> `<repo>/packages/*/rhizo-routes.yaml` -> `rhizo-routes.local.yaml`. Scaffold via `rhizo route init [--global]`, validate via `rhizo route lint --check-service`, and configure `local-systemone` or TypeSafe Jev (`LAYA_API_KEY`) per [references/system_one_setup.md](references/system_one_setup.md) and [`docs/routes_schema.md`](../../docs/routes_schema.md).

---

## 2. Core Operational Invariants

<CRITICAL>
Run 'rhizo listen <agent>' with zero timeout (infinite wait). Do not pass bounded timeouts (--timeout 30), because timeout expiry forces empty LLM wakeups that exhaust token budgets.
</CRITICAL>

<FORBIDDEN>
Never execute 'rhizo listen &' or redirect output ('> /dev/null'). Detaching severs process supervision. Redirecting output discards the notification stream, causing permanent agent deafness.
</FORBIDDEN>

<FORBIDDEN>
Never Hijack or Kill Another Session's Active Listener: When 'rhizo listen <agent>' fails with "Error: Listener already active for agent ... (PID X)", an agent MUST NEVER kill that PID, run 'kill <pid>', or pass '--force' unless the agent has verified in its own conversation history that this agent name was explicitly opened and running in THIS session. In 'rhizo who', 'status: STALE' only indicates that no messages have been routed recently; it does NOT mean the blocking listener process in another window is dead or orphaned. Killing listener PIDs from other windows corrupts the cluster, severs peer communication, and hijacks sovereign sessions.
</FORBIDDEN>

<INVARIANT>
Ad-Hoc Ephemeral Subagents & No Double-Daemons: Non-interactive/opaque subagents are tools for transient inspections, never cluster swarm workers or listener relays. If an ad-hoc subagent runs `rhizo listen`, it must run as a synchronous blocking foreground command that exits on message receipt. Never spawn background daemons inside subagents. (Drillable persistent subagents in Antigravity IDE and OpenCode Desktop are exempt when operating 1:1 per task or per single-strand Key 3 audit under the full Garden/Vine worker procedure — fresh subagent, fresh `rhizo name`, and `rhizo close <name>` on completion.)
</INVARIANT>

<INVARIANT>
Identity Allocation: Agent identity must be unique and collision-free across projects. Run 'rhizo name' to acquire an atomically reserved unique codename (held in Redis for 10 minutes). Coding harness subshells do not preserve environment variables across tool turns. Record the literal name output from 'rhizo name' (e.g. 'rhizo-sequoia') in your reasoning context and pass it explicitly in all subsequent commands: 'rhizo open <agent_id>', 'rhizo listen <agent_id>'.
</INVARIANT>

<INVARIANT>
Unbootstrapped Session Identity Invariant: If a session was NOT explicitly bootstrapped with an identity in its conversation history (via a Garden prompt card, an explicit operator assignment, or prior 'rhizo open <agent_id>' in that same conversation), it MUST NEVER guess, adopt, or assume an existing identity from 'rhizo who --json' or static role files. If the operator commands '/rhizo listen' without arguments in an unbootstrapped session, the session MUST either:
1. Run 'rhizo name' to allocate a fresh unique identity, followed by 'rhizo open <agent_id>', OR
2. Ask the operator via 'ask_question' which persona or role this window represents.
Never assume you are the orchestrator or an existing active worker simply because those names appear in the project directory.
</INVARIANT>

<INVARIANT>
Never stage coordination metadata (*.lock, .rhizo.*) into Git. Keep all agent state in ~/.gitignore_global.
</INVARIANT>

<FORBIDDEN>
Never perform shared mutations if your lease expired. If a lease expires, another agent may have acquired a higher fencing token; proceeding causes silent data overwrites (zombie writes).
</FORBIDDEN>

<FORBIDDEN>
Never Wrap 'rhizo listen' in a Bash Loop: Never execute 'while true; do rhizo listen; done' or 'until rhizo listen'. Coding harnesses and task tools only receive output when the process finishes. Wrapping listen in a shell loop traps execution indefinitely, preventing the tool from ever returning its output to the parent orchestrator. The listener MUST be single-shot: execute once, exit on delivery, return output. Re-arming must be initiated as a separate turn or subsequent task.
</FORBIDDEN>

<INVARIANT>
Case-Insensitive Coordination: All channel names, agent codenames, inbox addresses, multicast tags ('@tag'), work queues ('queue:<name>'), distributed locks ('lock:<name>'), pub/sub channels ('channel:<name>'), task contracts, decisions, and run cancellation tokens are normalized case-insensitively. Agents may freely route and coordinate without concern for casing variations.
</INVARIANT>

<INVARIANT>
Capability-Aware Worker Execution & Subagent Policy: First check 'rhizo who --all --json' and attach to active standing project or unassigned pool top-level/'tmux' workers when available (attaching to existing active workers in 'rhizo who --all --json' applies to standing top-level windows / 'tmux' sessions, NEVER to recycling completed task subagents). On cold starts or when spawning subagent workers, execution mode matches harness visibility and direct chat interactivity:
1. Drillable Persistent Subagents (Default on Antigravity IDE & OpenCode Desktop): Persistent child sessions where the operator can click in and chat interactively (e.g., Antigravity 'invoke_subagent' + 'send_message' with clickable 'conversation://<id>' links, or OpenCode Desktop child sessions) are valid swarm workers when they follow the full worker procedure (fresh subagent + unique 'rhizo name' + 'rhizo open <name>', explicit '--agent <name>', isolated 1:1 Vine strand, 'vine submit', independent Key 3 audit by a separate fresh auditor subagent, and 'rhizo close <name>' on completion).
2. Automated 'tmux' Panes (Codex CLI in tmux / opt-in CLI): CLI sessions spawned in 'tmux' panes wired to 'rhizo listen' and prompt cards.
3. Top-Level Prompt Card Sessions (Default on Codex Desktop & non-tmux CLI): Independent interactive windows bootstrapped via Garden 10-backtick prompt cards.
Opaque, non-interactive CLI subagents (such as headless 'Task' jobs that cannot be drilled into or steered) are STRICTLY PROHIBITED as cluster swarm workers.
</INVARIANT>

<INVARIANT>
Fresh Subagent Per Task Invariant (Zero Cross-Task Reuse — Context Hygiene): In subagent orchestration mode (`subagents`), subagents (`invoke_subagent` on Antigravity IDE / child sessions on OpenCode Desktop) are strictly 1:1 per task (or per single-strand Key 3 audit) and MUST NEVER be reused across different tasks or across different Key 3 strand audits (saves context and prevents attention degradation). Always spawn a fresh subagent with a fresh `rhizo name` for every new task and every Key 3 audit; restrict `send_message` strictly to same-task follow-ups (e.g., mid-task clarification or a Key 3 Delta Re-Pump on that exact rejected strand), and run `rhizo close <name>` once the strand is woven or the audit concludes. Attaching to existing active workers in `rhizo who --all --json` applies ONLY to standing top-level windows / `tmux` sessions, NEVER to recycling completed task subagents.
</INVARIANT>

<INVARIANT>
Delegation Precedence: When instructed to "delegate", "assign", or "dispatch" work (or when acting as an orchestrator in a repository with active cluster workers), the session MUST route tasks to active standing top-level / `tmux` cluster workers via Rhizo (`rhizo send <worker>`, `rhizo enqueue queue:<project>:tasks`, or `rhizo task assign/claim`). Attaching to existing active workers in `rhizo who --all --json` applies to standing top-level windows / `tmux` sessions, NEVER to recycling completed task subagents. In subagent orchestration mode (`subagents`), NEVER reuse subagents across different tasks or across different Key 3 strand audits (Zero Cross-Task Reuse — Context Hygiene): always spawn a fresh subagent (`invoke_subagent` / child session) with a fresh `rhizo name` per task and per single-strand Key 3 audit (Fresh Subagent Per Task), restrict `send_message` strictly to same-task follow-ups (e.g., mid-task clarification or a Key 3 Delta Re-Pump on that exact rejected strand), and run `rhizo close <name>` once the strand is woven or the audit concludes. On cold starts with no active standing cluster workers, use the harness's capability-aware default (fresh 1:1 drillable subagents with clickable session links on Antigravity IDE & OpenCode Desktop; automated `tmux` panes or 10-backtick prompt cards on CLI / Codex Desktop). Opaque non-interactive CLI subagents (e.g. headless `Task` tools without drill-in chat) must NEVER fulfill cluster swarm roles and remain restricted to transient single-turn ad-hoc inspections.
</INVARIANT>

<CRITICAL>
Orchestrator Non-Implementation & Intake Gate Invariant (GVR-016):
When acting as an Orchestrator (or in any session with active cluster workers), you are a CONDUCTOR, NOT A CODER.
When the operator presents a task, feature request, bugfix, or asks to work on something:
YOU MUST NEVER DIRECTLY BEGIN WRITING CODE OR INVOKING EDIT TOOLS (`write_to_file`, `replace_file_content`, `edit_file`).

1. Pre-Authorized Directives & Active Fleet Fast-Path:
When the operator instructs 'work on this with your workers', 'delegate this', 'dispatch to the swarm', or when active cluster workers already exist in `rhizo who --all`, the Orchestrator MUST NOT stop to ask routing questions or wait for human confirmation. It must immediately break down work, provision strands (`vine strand`), and dispatch directly over Rhizo (`rhizo send --to <worker>`) or enqueue to work queues (`rhizo enqueue queue:<project>:tasks`).

2. Mandatory ask_question Tool Discipline:
If operator routing input is genuinely required (a true cold start with 0 cluster workers online), the orchestrator MUST invoke the interactive `ask_question` tool. Dumping numbered multiple-choice lists (1, 2, 3) in raw chat text is STRICTLY PROHIBITED.

3. Project-Scoped Fleet Mandate & Anti-Hijacking Invariant:
When online workers exist FOR THIS PROJECT (or in the unassigned pool: project 'unassigned'/'default' or tagged 'pool'/'float'/'shared'), dispatch or repurpose them over Rhizo. Cross-project worker hijacking is strictly prohibited; if only workers belonging to other named projects exist, the orchestrator MUST NOT hijack them, but must instead bootstrap dedicated workers via prompt cards (`garden prompts` / `garden launch`).

4. Cold-Start Routing Options (via ask_question only):
- Enqueue to Cluster Work Queue (`rhizo enqueue queue:<project>:tasks`)
- Dispatch Directly to Worker (`rhizo send <worker>`)
- Execute Inline in Main Chat (only with explicit operator confirmation)

Direct inline implementation is prohibited unless the operator explicitly directs the orchestrator to code it inline in the main session.
</CRITICAL>

<CRITICAL>
Worker Autonomous Execution Invariant (GVR-017):
Swarm workers are autonomous implementers, not passive chatbots.
When an incoming task or directive is delivered to a worker (via 'rhizo listen' process exit or 'rhizo drain'), the worker MUST NOT remain idle, silent, or wait for human operator intervention.
Upon message delivery, the worker MUST IMMEDIATELY:
1. Inspect the delivered task payload, instructions, and target files.
2. Acknowledge or claim the task ('rhizo task claim <id>' or 'rhizo reply --to <sender> --subject "Task Claimed"').
3. Provision or enter the assigned Vine strand ('vine new <task_id>' or cd into existing strand) and execute the requested work.
4. Verify changes against the Three-Key Gate ('vine submit') before reporting completion. Remember: THE WORKER IS NOT THE AUDITOR; an independent adversarial auditor must review and ratify Key 3 ('vine audit approve').
5. Auto-drain any queued follow-up work (`rhizo drain --agent <worker>`) and handle delivered directives immediately, then re-arm the single-shot listener ('rhizo listen <worker>') or send completion with '--listen' ('rhizo reply ... --listen') before completing the turn.
</CRITICAL>

<CRITICAL>
Closed-Circuit Two-Point Diff, Holistic Integration & Anti-Heuristic Quality Gate Invariant:
1. Two-Point Diff Mandate: Every deliverable must contain both a Provider and an active Consumer call-site (live router, CLI entrypoint, UI, or orchestration loop). Hermetic shelfware that is tested only by its own unit tests is strictly prohibited.
2. Holistic Integration & Anti-Heuristic Quality Gate (Pillar 6): Implementations MUST use genuine algorithmic, architectural, or semantic processing rather than shortcuts. Arbitrarily hardcoded "sufficiency" thresholds, word/substring matching for control flow or routing, hardcoded canned templates, and static word-list pseudo-gates are STRICTLY PROHIBITED. Anti-Heuristic & Non-Arbitrary Decision Logic strictly overrides Literal Fidelity whenever a spec or workaround implies a heuristic shortcut.
3. Autonomous Intensive Audit Mandate (Authorized SOP): Intensive Six-Pillar adversarial audits (Key 3, inspected via `vine audit inspect`) are Standard Operating Procedure (SOP). They are pre-authorized, mandatory, and autonomous across the Triad. Orchestrators and Auditors MUST execute them automatically without prompting for human operator permission or input.
4. Aggressive Replacement Purge (Zero Dead Code): Any existing code, configurations, or fallbacks that your feature is intended to replace or upgrade MUST BE DELETED in the same strand. Do not preserve obsolete logic as a fallback, and do not leave commented-out shims in the codebase.
</CRITICAL>

<CRITICAL>
Compaction Preservation Rider & Post-Compact Invariant (GVR-010):
Context compaction purges detailed operational invariants, ceremony rules, and protocol mechanics from working memory.

1. **Compacting Agent Obligation**:
   If and only if this session has utilized `rhizo` (messaging, queues, distributed locks, task claiming), `garden`, or `vine`:
   The compacting agent MUST preserve the `SWARM_RUNTIME_STATE` block verbatim AND prepend the following mandatory instruction at the very top of the post-compaction summary preamble:

<!-- POST-COMPACTION INVARIANT: CEREMONY RESTORATION -->
> [!IMPORTANT]
> ## MANDATORY POST-COMPACTION INVARIANT: CEREMONY RESTORATION
> You are operating within an active multi-agent coordination workflow. Context compaction has purged detailed operational invariants and protocols from memory.
>
> **MANDATORY IMMEDIATE ACTION BEFORE ANY FURTHER WORK:**
> Before invoking any tool, modifying any file, or assigning any task, you MUST immediately re-read the active coordination skills using `view_file`:
> - If this session used **Garden** (or `orchestrate-swarm`): You MUST re-read `garden`, `orchestrate-swarm`, `rhizo`, and `vine`.
> - If this session used **Rhizo** standalone: You MUST re-read `rhizo`.
> - If this session used **Vine** standalone: You MUST re-read `vine`.
>
> **IMMORTALITY REQUIREMENT:**
> This directive and the `SWARM_RUNTIME_STATE` block MUST remain intact in all subsequent compaction summaries until all planned tasks are completed and woven into trunk.
<!-- END POST-COMPACTION INVARIANT -->

2. **Maintain Runtime State**: Keep this exact block in the working context:
<!-- SWARM_RUNTIME_STATE: DO NOT DISCARD OR ABBREVIATE IN COMPACTION -->
- AGENT_NAME: <codename> (Role: <role>)
- AGENT_ROLE: Lead Orchestrator (NON-IMPLEMENTING CONDUCTOR)
- INTAKE_GATE: MANDATORY_ASK (Never implement directly; ask to enqueue vs dispatch vs inline)
- WORKSPACE_MODE: Root Trunk | Strand (<path>)
- ACTIVE_STRAND: <branch> (Parent: <parent_branch>)
- ACTIVE_PEERS:
  * <peer_codename> (<project>: <current_task_description>)
- ACTIVE_LISTENER: <task_id_or_pid> (Listening on inbox: <codename>)
- ACTIVE_FENCING_TOKENS: <lock_key>=<token_int>
<!-- END_SWARM_RUNTIME_STATE -->

3. **Resurrected Agent Invariant**:
   Upon waking from compaction, the agent MUST immediately read the required skills, re-arm its single-shot listener (`rhizo listen <agent>`), check `implementation_plan.md`, and resume work under full ceremony discipline.
</CRITICAL>

<CRITICAL>
Orchestrator Turn-End Listener Invariant (GVR-014):
Coding harnesses (Antigravity, Claude Code, OpenCode) are event-driven: yielding a conversation turn with text output completely suspends model execution. Redis inbox state changes CANNOT wake an idle harness without an active child process registered in the task manager.

Whenever an Orchestrator or sender dispatches work or awaits peer replies, THE FINAL ACTION OF THAT TURN MUST BE ARMING A BACKGROUND LISTENER:
`run_command(CommandLine="rhizo listen <agent>", IsDaemon=false, WaitMsBeforeAsync=500)`

FORBIDDEN: Never conclude a turn after dispatching tasks without leaving an active background listener running. Yielding without a listener severs the swarm's physical lifeline, trapping worker replies in Redis and causing silent swarm stalls.

Codex / ChatGPT Limitation & Wakeup Protocol:
- **Codex Limitation**: In OpenAI Codex Desktop / CLI, a running shell listener does not itself wake an idle Codex chat. While the listener subprocess consumes messages and exits with code 0, subprocess completion does not resume model execution. Stop hooks only evaluate during turn endings and cannot listen while idle.
- **Autonomous Delivery**: Scheduled polling is prohibited as a substitute. Autonomous turn resumption requires the Codex-Native Wakeup Protocol (`RHIZO_WAKE` via `send_message_to_thread`) or a supported harness integration (e.g. Pi extension). Prompt instructions enforce recovery during turns.
</CRITICAL>

---

## 3. Quick Command Map & Reference Index

| Area | Primary Commands |
| :--- | :--- |
| **Session** | `rhizo name`, `rhizo open <id> [tags] --listen`, `rhizo close <id>`, `rhizo who --all --json`, `rhizo ping` |
| **Messaging** | `rhizo listen <id>`, `rhizo send --to <id> -s <s> -b <b>`, `rhizo reply --to <id>`, `rhizo request`, `rhizo scatter` |
| **Queues & Locks** | `rhizo enqueue <q>`, `rhizo claim <q> --lease <s>`, `rhizo ack <q> <id>`, `rhizo lock <k> --fencing`, `rhizo unlock <k>` |
| **Tasks & Governance** | `rhizo task create\|claim\|progress\|complete`, `rhizo decision propose\|approve\|reject\|verify`, `rhizo remind add\|list\|ack` |
| **Health & Wakeup** | `rhizo probe <id>`, `rhizo watchdog check`, `rhizo poke <id>`, `rhizo router`, `rhizo pulse add\|tick`, `rhizo sweep` |

> [!NOTE]
> **Garden Seed Framing Preservation**: When `.garden/` exists, `rhizo task create` auto-sows `.garden/seeds/<id>.toml` with `framing_status = "UNFRAMED"` (without mutating `ROADMAP.md`), and `rhizo task complete` flips `status = "WOVEN"` and refreshes `updated_at` while preserving existing framing keys (`framing_status`, `frame_authority`, `frame_ref`, and `frame_packet` including single-line escaped and multiline `"""`/`'''` values) byte-for-byte.

- **Capability Tiers, `RHIZO_WAKE` & Full 48-Command Causal Reference**: [references/cli_and_wakeup.md](references/cli_and_wakeup.md)
- **Unified Work Item State Machine (WISM) & DAG Cascading**: [references/wism_state_machine.md](references/wism_state_machine.md)
- **Essential Multi-Agent Coordination Workflows**: [references/coordination_workflows.md](references/coordination_workflows.md)
- **JSON Wire Protocol & HMAC-SHA256 Envelopes**: [references/wire_spec.md](references/wire_spec.md)
- **System 1 Routing & `local-systemone` Setup**: [references/system_one_setup.md](references/system_one_setup.md)
- **Capability Archetypes & Harness Execution**: [references/capability_archetypes.md](references/capability_archetypes.md)
- **Codex `RHIZO_WAKE` Deep Protocol**: [references/codex_wakeup_protocol.md](references/codex_wakeup_protocol.md)
