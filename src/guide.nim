# src/guide.nim
# Manages installable/uninstallable demarcated documentation blocks in AGENTS.md
# for the Rhizo multi-agent coordination mesh.
# Uses atomic temporary file writes and strict balanced-marker validation
# to ensure zero file corruption or data loss.

import std/[os, strutils]

const
  GuideVersion* = "v2.2"
  BeginMarker* = "<!-- BEGIN RHIZO GUIDE [" & GuideVersion & "] -->"
  EndMarker* = "<!-- END RHIZO GUIDE -->"
  MarkerPrefix* = "<!-- BEGIN RHIZO GUIDE"

const CanonicalGuideContent* = BeginMarker & "\n" & """
<!-- DO NOT EDIT DIRECTLY: Managed by `rhizo guide install` -->

## Rhizo Multi-Agent Coordination Guide

This repository uses **Rhizo** for inter-assistant messaging, distributed locking, and synchronized task queues over Redis/Valkey. For full CLI recipes, wire protocol details, and optional System 1 semantic routing, see [skills/rhizo/SKILL.md](skills/rhizo/SKILL.md).

### 0. Prerequisite
```bash
npm install -g @axiomantic/rhizo   # or prefix with npx -y @axiomantic/rhizo
```

### 1. Invariants & Identity
<INVARIANT>
Identity Allocation: Run `rhizo name` to reserve a collision-free codename (10-minute Redis hold). Subshells do not preserve env vars across turns, so record the literal name (e.g. `rhizo-sequoia`) and pass it explicitly in subsequent commands (`rhizo open <name>`, `rhizo listen <name>`).
</INVARIANT>

<INVARIANT>
Single-Orchestrator Mutual Exclusion via Leader Leases: Acquire `rhizo leader acquire orchestrator:<project> --agent <name> --lease 7200` before leading a project. If `HELD:<incumbent>` is returned, do not usurp leadership or issue conflicting directives; coordinate as a peer or notify the operator. Resign via `rhizo leader resign orchestrator:<project> --agent <name>` when done.
</INVARIANT>

<INVARIANT>
Sovereign Handles & Capability Tags: Legacy `rhizo alias` is deprecated. Operate under your `rhizo name` handle and advertise capabilities via `rhizo tag add <tag>`; route to capability tags (`@orchestrator`, `@<project>`) or elect leaders via `rhizo leader status orchestrator:<project>`.
</INVARIANT>

<INVARIANT>
Unbootstrapped Session Identity: Never guess or adopt an existing identity from `rhizo who --json` or static files. On unbootstrapped `/rhizo listen`, either allocate a fresh identity (`rhizo name` then `rhizo open <name>`) or ask the operator via `ask_question`.
</INVARIANT>

<INVARIANT>
Capability-Aware Execution & Fresh Subagent Per Task (Zero Cross-Task Reuse): Inspect `rhizo who --all --json` first and attach to active standing project or unassigned pool top-level / `tmux` workers when available (attaching applies ONLY to standing top-level windows / `tmux` sessions, NEVER to recycling completed task subagents). When spawning drillable persistent subagents (Antigravity `invoke_subagent` + `send_message` with `conversation://<id>`, or OpenCode Desktop child sessions), keep each subagent strictly 1:1 per task: spawn a fresh subagent with a fresh `rhizo name` + `rhizo open <name>`, restrict `send_message` to same-task follow-ups, and run `rhizo close <name>` on completion. Opaque non-interactive CLI subagents (headless `Task` tools) are prohibited as cluster workers.
</INVARIANT>

<FORBIDDEN>
Zero Dirty Commits: Never stage or commit coordination metadata (`*.lock`, `.rhizo.*`) into Git; keep local agent state in `~/.gitignore_global`.
</FORBIDDEN>

### 2. Listener Discipline & Anti-Token-Thrash
<CRITICAL>
Single-Shot Zero-Timeout Listener: Always run `rhizo listen <agent>` with zero timeout (infinite wait). Never run `rhizo listen &`, redirect output (`> /dev/null`), spawn background daemons inside subagents, or wrap `rhizo listen` in `while true` / `until` loops. Each `rhizo listen` must be a single-shot foreground command that exits on message delivery.
</CRITICAL>

<FORBIDDEN>
Never Hijack Another Session's Listener: If `rhizo listen <agent>` fails with `Listener already active for agent ... (PID X)`, NEVER `kill <pid>` or pass `--force` unless this exact session opened that listener. `status: STALE` in `rhizo who` means no recent messages were routed, not that the listener process is dead.
</FORBIDDEN>

### 3. Task Claiming, Fencing & Case-Insensitive Coordination
<INVARIANT>
Leases & Fencing Tokens: Negotiate leases when claiming tasks (`rhizo claim <queue> --lease <sec>` or `rhizo task claim <id> --lease <sec>`), acquire monotonic fencing tokens before modifying shared resources (`rhizo lock <resource> --fencing`), and `rhizo ack` only after verification. Agent names, tags (`@tag`), queues (`queue:<name>`), locks (`lock:<name>`), channels, and tasks are normalized case-insensitively. System 1 routing (`rhizo enqueue --route`) is strictly optional; all core primitives require zero ML models or route configs. When `.garden/` exists, `rhizo task create` auto-sows `.garden/seeds/<id>.toml` with `framing_status = "UNFRAMED"` (without mutating `ROADMAP.md`), and `rhizo task complete` flips `status = "WOVEN"` and refreshes `updated_at` while preserving existing framing keys (`framing_status`, `frame_authority`, `frame_ref`, `frame_packet`).
</INVARIANT>

### 4. Delegation Precedence & Operator-Named Worker Mandate
<INVARIANT>
Delegation Precedence: When instructed to delegate, assign, or dispatch work, inspect `rhizo who --all --json` (not only local `rhizo who`) and dispatch over Rhizo (`rhizo send --to <worker>`, `rhizo enqueue queue:<project>:tasks`, or `rhizo task create`) to standing top-level / `tmux` workers, or spawn fresh 1:1 drillable subagents with fresh `rhizo name` handles (closing via `rhizo close <name>` when done). When the operator names a specific worker or peer, dispatch directly via `rhizo send --to <worker>` without gating on local `rhizo who` or falling back to internal subagents.
</INVARIANT>

### 5. Orchestrator Non-Implementation & Intake Gate
<CRITICAL>
Orchestrator Non-Implementation Invariant: When acting as Orchestrator (or when cluster workers are active), you are a CONDUCTOR, NOT A CODER—never directly edit files (`write_to_file`, `replace_file_content`, `edit_file`) unless explicitly directed to code inline.
1. Active Fleet Fast-Path: When active project workers or unassigned pool workers (`unassigned`/`default`, tagged `pool`/`float`/`shared`) exist in `rhizo who --all --json`, immediately decompose and dispatch over Rhizo without asking routing questions. Never poach workers assigned to another named project.
2. Mandatory `ask_question` Tool Discipline: On a true cold start (0 project/pool workers online), invoke `ask_question` with routing options (`rhizo enqueue queue:<project>:tasks`, `rhizo send <worker>`, or inline execution with explicit confirmation). Dumping numbered multiple-choice lists (1, 2, 3) in raw chat text is STRICTLY PROHIBITED.
</CRITICAL>

### 6. Worker Autonomous Execution & Wakeup Discipline
<CRITICAL>
Worker Autonomous Execution Invariant: Upon receiving a task or directive via `rhizo listen` or `rhizo drain`, act autonomously: inspect the payload, acknowledge or claim (`rhizo task claim <id>` or `rhizo reply --to <sender>`), execute the work, report completion, auto-drain any queued follow-up work (`rhizo drain --agent <worker>`), and re-arm the single-shot listener (`rhizo listen <worker>` or `rhizo reply ... --listen`).
</CRITICAL>

### 7. Human Operator Absolute Override & Listener "ARM NOW" Invariant
<CRITICAL>
Human Operator Override & ARM NOW: Operator prompts in interactive chat always take absolute precedence over in-flight work. Any listen command (`/rhizo listen`, `arm listener`, `listen now`) is an IMMEDIATE tool call mandate in the current turn—never defer it. On Turn 1 after bootstrap, immediately run `rhizo open <name>` and `rhizo listen <name>` without conversational preamble; a worker's default quiescent state is listening.
</CRITICAL>

### 8. Post-Compaction Restoration
<INVARIANT>
Post-Compaction Restoration: Preserve `SWARM_RUNTIME_STATE` across context compactions and instruct the post-compact session to re-read `skills/rhizo/SKILL.md` (and any active workspace/orchestration skills) before executing further tools.
</INVARIANT>
""" & EndMarker

type GuideStatus* = enum
  gsNotFound,
  gsInstalled,
  gsMalformed,
  gsFileMissing

proc checkGuide*(targetPath: string): GuideStatus =
  if not fileExists(targetPath):
    return gsFileMissing

  let content = readFile(targetPath)
  let hasBegin = content.contains(MarkerPrefix)
  let hasEnd = content.contains(EndMarker)

  if hasBegin and hasEnd:
    return gsInstalled
  elif hasBegin xor hasEnd:
    return gsMalformed
  else:
    return gsNotFound

proc installGuide*(targetPath: string): tuple[success: bool, message: string] =
  let status = checkGuide(targetPath)

  if status == gsMalformed:
    return (false, "Error: Malformed markers detected in " & targetPath & " (one marker found without matching pair). Aborting to prevent data loss.")

  let pid = getCurrentProcessId()
  let tmpPath = targetPath & ".tmp." & $pid

  try:
    if status == gsFileMissing:
      createDir(targetPath.splitPath.head)
      let initialContent = "# AGENTS.md — Rhizo Multi-Agent Guide\n\n" & CanonicalGuideContent & "\n"
      writeFile(tmpPath, initialContent)
      moveFile(tmpPath, targetPath)
      return (true, "Created " & targetPath & " and installed Rhizo Guide [" & GuideVersion & "].")

    let content = readFile(targetPath)

    if status == gsInstalled:
      # In-place update between markers
      let lines = content.splitLines()
      var newLines: seq[string] = @[]
      var inBlock = false
      var replaced = false

      for line in lines:
        if line.contains(MarkerPrefix):
          inBlock = true
          if not replaced:
            newLines.add(CanonicalGuideContent)
            replaced = true
          continue
        elif inBlock and line.contains(EndMarker):
          inBlock = false
          continue

        if not inBlock:
          newLines.add(line)

      writeFile(tmpPath, newLines.join("\n") & "\n")
      moveFile(tmpPath, targetPath)
      return (true, "Updated Rhizo Guide to [" & GuideVersion & "] in " & targetPath & ".")

    else: # gsNotFound
      var updated = content.strip(trailing = true)
      if updated.len > 0:
        updated.add("\n\n")
      updated.add(CanonicalGuideContent & "\n")

      writeFile(tmpPath, updated)
      moveFile(tmpPath, targetPath)
      return (true, "Appended Rhizo Guide [" & GuideVersion & "] to " & targetPath & ".")

  except CatchableError as e:
    if fileExists(tmpPath):
      try: removeFile(tmpPath)
      except CatchableError: discard
    return (false, "Error installing guide: " & e.msg)

proc uninstallGuide*(targetPath: string): tuple[success: bool, message: string] =
  let status = checkGuide(targetPath)

  if status == gsFileMissing:
    return (false, "Error: Target file " & targetPath & " does not exist.")

  if status == gsMalformed:
    return (false, "Error: Malformed markers detected in " & targetPath & " (one marker found without matching pair). Aborting to prevent data loss.")

  if status == gsNotFound:
    return (true, "Notice: Rhizo Guide not found in " & targetPath & ". Nothing to uninstall.")

  let pid = getCurrentProcessId()
  let tmpPath = targetPath & ".tmp." & $pid

  try:
    let content = readFile(targetPath)
    let lines = content.splitLines()
    var newLines: seq[string] = @[]
    var inBlock = false

    for line in lines:
      if line.contains(MarkerPrefix):
        inBlock = true
        continue
      elif inBlock and line.contains(EndMarker):
        inBlock = false
        continue

      if not inBlock:
        newLines.add(line)

    var resultText = newLines.join("\n").strip(trailing = true)
    if resultText.len > 0:
      resultText.add("\n")

    writeFile(tmpPath, resultText)
    moveFile(tmpPath, targetPath)
    return (true, "Successfully uninstalled Rhizo Guide from " & targetPath & ".")

  except CatchableError as e:
    if fileExists(tmpPath):
      try: removeFile(tmpPath)
      except CatchableError: discard
    return (false, "Error uninstalling guide: " & e.msg)
