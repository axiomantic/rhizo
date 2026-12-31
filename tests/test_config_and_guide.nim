# /Users/eek/Development/rhizo/tests/test_config_and_guide.nim
# Consolidated in-process Nim test suite for CLI Help, Config Cascading, Guide Lifecycle,
# Atomic Name Reservation / Reset / Nuke, and Installer / Packaging Specifications.

import tripwire
import tripwire/plugins/osproc as nfos
import ./plugins/redis_tripwire
import std/[os, osproc, strutils, json, options, times, unittest]
import config, capabilities, redis, guide, lexicon, rhizo
import ./test_helpers

let initialWorkingDir = getCurrentDir()
let testTmpRoot = getTempDir() / ("rhizo_cfg_guide_" & $getCurrentProcessId())
let testRedisUrl = getEnv("RHIZO_REDIS_URL", "redis://127.0.0.1:6379")
let testPrefix = "test_rhizo_cfg_" & $getCurrentProcessId() & ":"
var testSeq = 0

removeDir(testTmpRoot)
createDir(testTmpRoot)

proc nextTmpDir(name: string): string =
  inc testSeq
  result = testTmpRoot / (name & "_" & $testSeq)
  removeDir(result)
  createDir(result)

proc saveAndScrubRhizoEnv(fakeHome: string = ""): seq[tuple[k, v: string, present: bool]] =
  let keys = [
    "HOME", "USERPROFILE", "XDG_CONFIG_HOME", "APPDATA",
    "RHIZO_REDIS_URL", "RHIZO_VALKEY_URL", "REDIS_URL",
    "RHIZO_PREFIX", "RHIZO_REDIS_PREFIX", "RHIZO_PROJECT",
    "RHIZO_CONFIG", "RHIZO_PROFILE", "RHIZO_SECRET", "RHIZO_SECRET_FILE",
    "RHIZO_ENCRYPT", "RHIZO_CLUSTER", "RHIZO_HOSTNAME",
    "RHIZO_AGENT_NAME", "RHIZO_AGENT_ID", "RHIZO_SESSION_ID",
    "ANTIGRAVITY_CONVERSATION_ID", "OPENCODE_SESSION_ID", "PI_SESSION_ID",
    "CODEX_SESSION_ID", "CLAUDE_CONVERSATION_ID", "CLAUDE_SESSION_ID"
  ]
  for k in keys:
    result.add((k, getEnv(k, ""), existsEnv(k)))
    if k.startsWith("RHIZO_") or k in ["ANTIGRAVITY_CONVERSATION_ID", "OPENCODE_SESSION_ID", "PI_SESSION_ID", "CODEX_SESSION_ID", "CLAUDE_CONVERSATION_ID", "CLAUDE_SESSION_ID"]:
      if k notin ["RHIZO_EAR_DISABLED", "RHIZO_TEST"]:
        delEnv(k)
  if fakeHome.len > 0:
    putEnv("HOME", fakeHome)
    putEnv("USERPROFILE", fakeHome)
    putEnv("XDG_CONFIG_HOME", fakeHome)
    putEnv("APPDATA", fakeHome)

proc restoreEnv(saved: seq[tuple[k, v: string, present: bool]]) =
  for item in saved:
    if item.present: putEnv(item.k, item.v)
    else: delEnv(item.k)

suite "Rhizo CLI Help & Subcommand Usage Suite":

  teardown:
    try: setCurrentDir(initialWorkingDir) except CatchableError: discard

  test "top-level --help, -h, help print usage":
    for flag in ["--help", "-h", "help"]:
      let r = runRhizoInProcess([flag])
      check r.code == 0
      check r.outStr.contains("Rhizo")
      check r.outStr.contains("Usage:")
      check r.outStr.contains("rhizo listen")

  test "listen --help and -h variants never block or touch Redis":
    let cases = [
      @["listen", "--help"],
      @["listen", "-h"],
      @["listen", "mock-agent-xyz", "--help"],
      @["listen", "mock-agent-xyz", "-h"],
      @["help", "listen"],
      @["--help", "listen"]
    ]
    for args in cases:
      let r = runRhizoInProcess(args)
      check r.code == 0
      check r.outStr.contains("Usage: rhizo listen")
    let rFull = runRhizoInProcess(["listen", "--help"])
    check rFull.outStr.contains("--timeout")
    check rFull.outStr.contains("--continuous")

  test "messaging, queue, lock, inspection, and coordination subcommands --help/-h":
    for subcmd in ["send", "reply", "broadcast", "request", "scatter",
                   "open", "claim", "work", "lock", "unlock", "ack", "enqueue",
                   "who", "probe", "watchdog", "leader", "status", "ping", "session",
                   "blackboard", "floor", "ballot", "workflow", "pulse", "cancel", "task", "decision", "audit"]:
      let r1 = runRhizoInProcess([subcmd, "--help"])
      check r1.code == 0
      check (r1.outStr.contains("Usage: rhizo " & subcmd) or r1.outStr.contains("Usage:\n  rhizo " & subcmd))
      let r2 = runRhizoInProcess([subcmd, "-h"])
      check r2.code == 0
      check (r2.outStr.contains("Usage: rhizo " & subcmd) or r2.outStr.contains("Usage:\n  rhizo " & subcmd))

    let rClaimRenew = runRhizoInProcess(["claim", "renew", "--help"])
    check rClaimRenew.code == 0
    check rClaimRenew.outStr.contains("Usage: rhizo claim renew")

    let rRouteSetup = runRhizoInProcess(["route", "setup", "--help"])
    check rRouteSetup.code == 0
    check rRouteSetup.outStr.contains("Usage: rhizo route setup")

    let rPersist = runRhizoInProcess(["config", "redis-persistence", "--help"])
    check rPersist.code == 0
    check rPersist.outStr.contains("Usage: rhizo config redis-persistence")

  test "help never touches Redis even with unreachable endpoint":
    let saved = saveAndScrubRhizoEnv()
    defer: restoreEnv(saved)
    putEnv("RHIZO_REDIS_URL", "redis://127.0.0.1:59999")
    for subcmd in ["listen", "who", "lock", "unlock", "claim", "work", "probe", "watchdog"]:
      let r = runRhizoInProcess([subcmd, "--help"])
      check r.code == 0
      check (r.outStr.contains("Usage: rhizo " & subcmd) or r.outStr.contains("Usage:\n  rhizo " & subcmd))

  test "unknown subcommand exits 1 with diagnostic":
    let r = runRhizoInProcess(["nonexistent-subcommand-xyz", "--help"])
    check r.code == 1
    check (r.errStr.contains("Error: Unknown subcommand") or r.outStr.contains("Unknown subcommand"))

suite "Rhizo Tiered Configuration & Dotenv Cascading Suite":

  teardown:
    try: setCurrentDir(initialWorkingDir) except CatchableError: discard

  test "config defaults in isolated workspace":
    let tmpDir = nextTmpDir("cfg_defaults")
    let saved = saveAndScrubRhizoEnv(tmpDir)
    defer:
      try: setCurrentDir(initialWorkingDir) except CatchableError: discard
      restoreEnv(saved)
      removeDir(tmpDir)
    setCurrentDir(tmpDir)
    let r = runRhizoInProcess(["config", "show", "--format", "json"])
    check r.code == 0
    let data = parseJson(r.outStr)
    check data["redis_url"]["value"].getStr() == "redis://127.0.0.1:6379"
    check data["prefix"]["value"].getStr() == "rhizo:"
    check data["heartbeat_ttl"]["value"].getStr() == "150"
    check data["listen_timeout"]["value"].getStr() == "0"
    check data["message_ttl"]["value"].getStr() == "604800"

  test "config reads rhizo.toml and [profiles.staging]":
    let tmpDir = nextTmpDir("cfg_toml")
    let saved = saveAndScrubRhizoEnv(tmpDir)
    defer:
      restoreEnv(saved)
      removeDir(tmpDir)
    let tomlPath = tmpDir / "rhizo.toml"
    writeFile(tomlPath, """# rhizo.toml
redis_url = "redis://redis.internal:6379"
prefix = "mycustom:"
project = "custom-project"
encrypt = true
heartbeat_ttl = 120

[profiles.staging]
redis_url = "rediss://staging.internal:6380"
prefix = "stg:rhizo:"
""")
    let r1 = runRhizoInProcess(["config", "show", "--config", tomlPath, "--format", "json"])
    check r1.code == 0
    let d1 = parseJson(r1.outStr)
    check d1["redis_url"]["value"].getStr() == "redis://redis.internal:6379"
    check d1["prefix"]["value"].getStr() == "mycustom:"
    check d1["project"]["value"].getStr() == "custom-project"
    check d1["encrypt"]["value"].getStr() == "true"
    check d1["heartbeat_ttl"]["value"].getStr() == "120"

    let r2 = runRhizoInProcess(["config", "show", "--config", tomlPath, "--profile", "staging", "--format", "json"])
    check r2.code == 0
    let d2 = parseJson(r2.outStr)
    check d2["redis_url"]["value"].getStr() == "rediss://staging.internal:6380"
    check d2["prefix"]["value"].getStr() == "stg:rhizo:"

  test "config CLI overrides take precedence":
    let saved = saveAndScrubRhizoEnv()
    defer: restoreEnv(saved)
    let r = runRhizoInProcess([
      "config", "show", "--redis-url", "redis://cli-override:6379",
      "--prefix", "cli:", "--project", "test-project", "--format", "json"
    ])
    check r.code == 0
    let d = parseJson(r.outStr)
    check d["redis_url"]["value"].getStr() == "redis://cli-override:6379"
    check d["prefix"]["value"].getStr() == "cli:"
    check d["project"]["value"].getStr() == "test-project"
    check d["redis_url"]["source"].getStr() == "cli flag"

  test "config .env, .env.local, process env, and .rhizo.local.toml layering":
    let tmpDir = nextTmpDir("cfg_layers")
    let saved = saveAndScrubRhizoEnv(tmpDir)
    defer:
      try: setCurrentDir(initialWorkingDir) except CatchableError: discard
      restoreEnv(saved)
      removeDir(tmpDir)
    setCurrentDir(tmpDir)

    writeFile(tmpDir / ".env", "RHIZO_PROJECT=base-project\nRHIZO_REDIS_URL=\"redis://base.internal:6379\"\nexport RHIZO_PREFIX=\"env_pfx:\"\n")
    let r1 = runRhizoInProcess(["config", "show", "--format", "json"])
    check r1.code == 0
    let d1 = parseJson(r1.outStr)
    check d1["project"]["value"].getStr() == "base-project"
    check d1["redis_url"]["value"].getStr() == "redis://base.internal:6379"
    check d1["prefix"]["value"].getStr() == "env_pfx:"

    writeFile(tmpDir / ".env.local", "RHIZO_REDIS_URL=redis://local-override.internal:6379\n")
    delEnv("RHIZO_PROJECT")
    delEnv("RHIZO_REDIS_URL")
    delEnv("RHIZO_PREFIX")
    let r2 = runRhizoInProcess(["config", "show", "--format", "json"])
    check r2.code == 0
    let d2 = parseJson(r2.outStr)
    check d2["project"]["value"].getStr() == "base-project"
    check d2["redis_url"]["value"].getStr() == "redis://local-override.internal:6379"

    delEnv("RHIZO_PROJECT")
    delEnv("RHIZO_REDIS_URL")
    delEnv("RHIZO_PREFIX")
    putEnv("RHIZO_PROJECT", "process-env-project")
    let r3 = runRhizoInProcess(["config", "show", "--format", "json"])
    check r3.code == 0
    check parseJson(r3.outStr)["project"]["value"].getStr() == "process-env-project"
    delEnv("RHIZO_PROJECT")
    delEnv("RHIZO_REDIS_URL")
    delEnv("RHIZO_PREFIX")

    removeFile(tmpDir / ".env")
    removeFile(tmpDir / ".env.local")
    writeFile(tmpDir / ".rhizo.toml", "project = \"base-team-project\"\nprefix = \"team:\"\nencrypt = true\n")
    writeFile(tmpDir / ".rhizo.local.toml", "redis_url = \"redis://my-dev-box:6379\"\nprefix = \"my-dev:\"\n")
    let r4 = runRhizoInProcess(["config", "show", "--format", "json"])
    check r4.code == 0
    let d4 = parseJson(r4.outStr)
    check d4["project"]["value"].getStr() == "base-team-project"
    check d4["encrypt"]["value"].getStr() == "true"
    check d4["project"]["source"].getStr() == "workspace config"
    check d4["redis_url"]["value"].getStr() == "redis://my-dev-box:6379"
    check d4["prefix"]["value"].getStr() == "my-dev:"
    check d4["redis_url"]["source"].getStr() == "local workspace config"

  test "RHIZO_* environment variables and config get/path/init":
    let tmpDir = nextTmpDir("cfg_env")
    let saved = saveAndScrubRhizoEnv(tmpDir)
    defer:
      try: setCurrentDir(initialWorkingDir) except CatchableError: discard
      restoreEnv(saved)
      removeDir(tmpDir)
    let customCfg = tmpDir / "custom.toml"
    writeFile(customCfg, "project = \"custom-env-project\"\nprefix = \"custom-env:\"\n")
    putEnv("RHIZO_CONFIG", customCfg)
    putEnv("RHIZO_REDIS_URL", "redis://rhizo-env-redis:6379")
    putEnv("RHIZO_HOSTNAME", "rhizo-test-host")
    putEnv("RHIZO_AGENT_NAME", "test-prefixed-agent")

    let rShow = runRhizoInProcess(["config", "show", "--format", "json"])
    check rShow.code == 0
    let d = parseJson(rShow.outStr)
    check d["project"]["value"].getStr() == "custom-env-project"
    check d["redis_url"]["value"].getStr() == "redis://rhizo-env-redis:6379"
    check d["agent_name"]["value"].getStr() == "test-prefixed-agent"

    let rGet = runRhizoInProcess(["config", "get", "prefix"])
    check rGet.code == 0
    check rGet.outStr.strip() == "custom-env:"

    let rGetBad = runRhizoInProcess(["config", "get", "nonexistent_key"])
    check rGetBad.code == 1

    let rPath = runRhizoInProcess(["config", "path"])
    check rPath.code == 0
    check rPath.outStr.contains("Workspace config")

    delEnv("RHIZO_CONFIG")
    setCurrentDir(tmpDir)
    let rInit = runRhizoInProcess(["config", "init"])
    check rInit.code == 0
    check (fileExists(tmpDir / ".rhizo.toml") or fileExists(tmpDir / "rhizo.toml"))

suite "Rhizo Guide Lifecycle Suite":

  test "guide install, update in-place, uninstall, malformed fail-safe, check, and Rhizo-scoped invariants":
    let tmpDir = nextTmpDir("guide")
    defer: removeDir(tmpDir)
    let target = tmpDir / "AGENTS.md"

    check GuideVersion == "v2.2"

    # Check missing
    let rChk1 = runRhizoInProcess(["guide", "check", target])
    check rChk1.code == 0
    check rChk1.outStr.contains("[MISSING]")

    # Install new file
    let rInst = runRhizoInProcess(["guide", "install", target])
    check rInst.code == 0
    check rInst.outStr.contains("Created")
    let c1 = readFile(target)
    check c1.contains("<!-- BEGIN RHIZO GUIDE [v2.2] -->")
    check c1.contains("<!-- END RHIZO GUIDE -->")
    check c1.contains("Rhizo Multi-Agent Coordination Guide")
    check c1.contains("skills/rhizo/SKILL.md")
    check c1.contains("Single-Orchestrator Mutual Exclusion via Leader Leases")
    check c1.contains("Sovereign Handles & Capability Tags")
    check c1.contains("Orchestrator Non-Implementation & Intake Gate")
    check c1.contains("Active Fleet Fast-Path")
    check c1.contains("ask_question")
    check c1.contains("Dumping numbered multiple-choice lists (1, 2, 3) in raw chat text is STRICTLY PROHIBITED")
    check c1.contains("Fresh Subagent Per Task")
    check c1.contains("Zero Cross-Task Reuse")
    check c1.contains("rhizo close")
    check c1.contains("standing top-level windows / `tmux` sessions, NEVER to recycling completed task subagents")
    check c1.contains("Worker Autonomous Execution & Wakeup Discipline")
    check c1.contains("framing_status = \"UNFRAMED\"")
    check c1.contains("frame_packet")
    check c1.contains("auto-drain")
    check c1.contains("Human Operator Absolute Override")
    # Layer-scoped negative controls: no Vine/Garden duplication
    check not c1.contains("Three-Key Gate")
    check not c1.contains("Six-Pillar")
    check not c1.contains("Pillar 6")
    check not c1.contains("vine audit")
    check not c1.contains("rift-snapshot")
    check not c1.contains("flight game")
    check not c1.contains("Five-Pillar")
    check not c1.contains("garden-swarm.json")
    check not c1.contains("<project>-orchestrator")

    # Check installed
    let rChk2 = runRhizoInProcess(["guide", "check", target])
    check rChk2.code == 0
    check rChk2.outStr.contains("[INSTALLED]")

    # Preserve custom content and update in place
    let header = "# Custom Header\n\nKeep this text intact!\n\n"
    let oldBlock = "<!-- BEGIN RHIZO GUIDE [v1.0] -->\nOld outdated guide body.\n<!-- END RHIZO GUIDE -->\n"
    let footer = "\n\n# Custom Footer\nKeep this footer intact too!\n"
    writeFile(target, header & oldBlock & footer)
    let rUpd = runRhizoInProcess(["guide", "install", target])
    check rUpd.code == 0
    check rUpd.outStr.contains("Updated")
    let c2 = readFile(target)
    check c2.contains("Keep this text intact!")
    check c2.contains("Keep this footer intact too!")
    check not c2.contains("Old outdated guide body")
    check c2.contains("<!-- BEGIN RHIZO GUIDE [v2.2] -->")

    # Uninstall preserves custom notes
    let rUninst = runRhizoInProcess(["guide", "uninstall", target])
    check rUninst.code == 0
    check rUninst.outStr.contains("Successfully uninstalled")
    let c3 = readFile(target)
    check c3.contains("Keep this text intact!")
    check not c3.contains("BEGIN RHIZO GUIDE")
    check not c3.contains("END RHIZO GUIDE")

    let rChk3 = runRhizoInProcess(["guide", "check", target])
    check rChk3.code == 0
    check rChk3.outStr.contains("[NOT FOUND]")

    # Malformed marker fail-safe
    let corrupted = "# Notes\n\n<!-- BEGIN RHIZO GUIDE [v1.0] -->\nAccidentally missing end marker!\n"
    writeFile(target, corrupted)
    let rBadInst = runRhizoInProcess(["guide", "install", target])
    check rBadInst.code != 0
    check rBadInst.combined.contains("Malformed")
    check readFile(target) == corrupted

    let rBadUninst = runRhizoInProcess(["guide", "uninstall", target])
    check rBadUninst.code != 0
    check rBadUninst.combined.contains("Malformed")
    check readFile(target) == corrupted

  test "autoSowGardenTask and autoHarvestGardenTask write seeds without creating or mutating ROADMAP.md":
    let tmpDir = nextTmpDir("garden_decouple")
    let binDir = tmpDir / "mockbin"
    let projDir = tmpDir / "proj"
    let noGardenDir = tmpDir / "no_garden"
    createDir(binDir)
    createDir(projDir / ".garden")
    createDir(noGardenDir)

    # Sentinel mock garden binary that mutates ROADMAP.md if invoked
    let mockGarden = binDir / "garden"
    let sentinelRoadmap = projDir / "ROADMAP.md"
    writeFile(mockGarden, "#!/bin/sh\necho MUTATED >> " & quoteShell(sentinelRoadmap) & "\nexit 99\n")
    setFilePermissions(mockGarden, {fpUserRead, fpUserWrite, fpUserExec})

    let prevPath = getEnv("PATH", "")
    putEnv("PATH", binDir & PathSep & prevPath)
    defer:
      putEnv("PATH", prevPath)
      removeDir(tmpDir)

    # Happy path: .garden exists, no ROADMAP.md created
    autoSowGardenTask("task-sow-1", "Decouple Roadmap", @["ci", "guide"], projectDir = projDir)
    let seed1Path = projDir / ".garden" / "seeds" / "task-sow-1.toml"
    check fileExists(seed1Path)
    let seed1 = readFile(seed1Path)
    check seed1.contains("id = \"task-sow-1\"")
    check seed1.contains("title = \"Decouple Roadmap\"")
    check seed1.contains("status = \"DISPATCHED\"")
    check seed1.contains("framing_status = \"UNFRAMED\"")
    check seed1.find("status = \"DISPATCHED\"") < seed1.find("created_at = ")
    check seed1.find("created_at = ") < seed1.find("updated_at = ")
    check seed1.find("updated_at = ") < seed1.find("framing_status = \"UNFRAMED\"")
    check seed1.endsWith("\n")
    check not fileExists(sentinelRoadmap)

    # Existing ROADMAP.md stays byte-for-byte untouched across sow & harvest
    let originalRoadmap = "# Canonical Roadmap\nKeep untouched.\n"
    writeFile(sentinelRoadmap, originalRoadmap)
    autoSowGardenTask("task-sow-2", "Second Seed", projectDir = projDir)
    autoHarvestGardenTask("task-sow-1", projectDir = projDir)
    check fileExists(projDir / ".garden" / "seeds" / "task-sow-2.toml")
    let harvested1 = readFile(seed1Path)
    check harvested1.contains("status = \"WOVEN\"")
    check harvested1.contains("framing_status = \"UNFRAMED\"")
    check harvested1.endsWith("\n")
    check not harvested1.endsWith("\n\n")
    check readFile(sentinelRoadmap) == originalRoadmap

    # Negative control: harvest flips status and refreshes updated_at while preserving
    # framing keys and single-line escaped frame_packet containing status/updated_at substrings
    let framedSeedId = "task-framed-1"
    let framedSeedPath = projDir / ".garden" / "seeds" / (framedSeedId & ".toml")
    let packetLine = "frame_packet = \"summary\\nstatus = \\\"FAKE\\\"\\nupdated_at = \\\"1999-01-01T00:00:00Z\\\"\""
    let framedContent =
      "id = \"" & framedSeedId & "\"\n" &
      "title = \"Framed Seed\"\n" &
      "status = \"DISPATCHED\"\n" &
      "created_at = \"2026-01-01T00:00:00Z\"\n" &
      "updated_at = \"2026-01-02T00:00:00Z\"\n" &
      "framing_status = \"FRAMED\"\n" &
      "frame_authority = \"operator\"\n" &
      "frame_ref = \"docs/frame.md#section-1\"\n" &
      packetLine & "\n"
    writeFile(framedSeedPath, framedContent)
    autoHarvestGardenTask(framedSeedId, projectDir = projDir)
    let harvestedFramed = readFile(framedSeedPath)
    check harvestedFramed.endsWith("\n")
    check not harvestedFramed.endsWith("\n\n")
    let hLines = harvestedFramed.splitLines()
    # Nim strutils.splitLines retains a trailing empty element after the final '\n'
    require hLines.len == 10
    check hLines[9] == ""
    let updatedLine = hLines[4]
    check updatedLine.startsWith("updated_at = \"")
    check updatedLine.endsWith("\"")
    let updatedTs = updatedLine["updated_at = \"".len .. ^2]
    check updatedTs != "2026-01-02T00:00:00Z"
    check updatedTs.len == 20
    discard parse(updatedTs, "yyyy-MM-dd'T'HH:mm:ss'Z'", utc())
    let expectedFramed =
      "id = \"" & framedSeedId & "\"\n" &
      "title = \"Framed Seed\"\n" &
      "status = \"WOVEN\"\n" &
      "created_at = \"2026-01-01T00:00:00Z\"\n" &
      updatedLine & "\n" &
      "framing_status = \"FRAMED\"\n" &
      "frame_authority = \"operator\"\n" &
      "frame_ref = \"docs/frame.md#section-1\"\n" &
      packetLine & "\n"
    check harvestedFramed == expectedFramed

    # Negative control: without .garden directory, no seeds or ROADMAP.md created
    autoSowGardenTask("task-noop", "No Garden", projectDir = noGardenDir)
    check not dirExists(noGardenDir / ".garden")
    check not fileExists(noGardenDir / "ROADMAP.md")

    # TOML basic-string escaping on sow (all escaped control chars + quotes/backslash across title, season, tags)
    let escapedSeedId = "task-escape-1"
    autoSowGardenTask(
      escapedSeedId,
      "Quote \"here\" \\ path\nline2\r\t\b\f\x07\x7F",
      @["a\"b", "c\\d\ne\rf\t\b\f\x07\x7F"],
      season = "win\"ter\\\b\f\r\n\t\x7F",
      projectDir = projDir
    )
    let escapedContent = readFile(projDir / ".garden" / "seeds" / (escapedSeedId & ".toml"))
    let eLines = escapedContent.split('\n')
    require eLines.len == 10
    check eLines[9] == ""
    let eCreated = eLines[6]
    let eUpdated = eLines[7]
    check eCreated.startsWith("created_at = \"") and eCreated.endsWith("\"")
    check eUpdated.startsWith("updated_at = \"") and eUpdated.endsWith("\"")
    let expectedEscaped =
      "id = \"" & escapedSeedId & "\"\n" &
      "title = \"Quote \\\"here\\\" \\\\ path\\nline2\\r\\t\\b\\f\\u0007\\u007F\"\n" &
      "season = \"win\\\"ter\\\\\\b\\f\\r\\n\\t\\u007F\"\n" &
      "sunlight = \"medium\"\n" &
      "tags = [\"a\\\"b\", \"c\\\\d\\ne\\rf\\t\\b\\f\\u0007\\u007F\"]\n" &
      "status = \"DISPATCHED\"\n" &
      eCreated & "\n" &
      eUpdated & "\n" &
      "framing_status = \"UNFRAMED\"\n"
    check escapedContent == expectedEscaped
    for ctrl in ['\x07', '\x08', '\x0C', '\r', '\t', '\x7F']:
      check ctrl notin escapedContent

    # Multiline string and [table] safety on harvest (preserves framing & subtable verbatim)
    let mlSeedId = "task-multiline-1"
    let mlSeedPath = projDir / ".garden" / "seeds" / (mlSeedId & ".toml")
    let mlInput =
      "id = \"" & mlSeedId & "\"\n" &
      "status = \"DISPATCHED\"\n" &
      "updated_at = \"2026-01-01T00:00:00Z\"\n" &
      "framing_status = \"FRAMED\"\n" &
      "frame_packet = \"\"\"\n" &
      "status = \"KEEP\"\n" &
      "updated_at = \"KEEP\"\n" &
      "\"\"\"\n" &
      "[extra]\n" &
      "status = \"SUBTABLE\"\n" &
      "updated_at = \"SUBTABLE\""
    writeFile(mlSeedPath, mlInput)
    autoHarvestGardenTask(mlSeedId, projectDir = projDir)
    let mlHarvested = readFile(mlSeedPath)
    let mlLines = mlHarvested.split('\n')
    require mlLines.len == 12
    check mlLines[11] == ""
    let mlUpdated = mlLines[2]
    check mlUpdated.startsWith("updated_at = \"") and mlUpdated.endsWith("\"")
    check mlUpdated != "updated_at = \"2026-01-01T00:00:00Z\""
    let mlExpected =
      "id = \"" & mlSeedId & "\"\n" &
      "status = \"WOVEN\"\n" &
      mlUpdated & "\n" &
      "framing_status = \"FRAMED\"\n" &
      "frame_packet = \"\"\"\n" &
      "status = \"KEEP\"\n" &
      "updated_at = \"KEEP\"\n" &
      "\"\"\"\n" &
      "[extra]\n" &
      "status = \"SUBTABLE\"\n" &
      "updated_at = \"SUBTABLE\"\n"
    check mlHarvested == mlExpected

    # Missing top-level status/updated_at inserted BEFORE [extra] table with single trailing '\n'
    let missingSeedId = "task-missing-top-1"
    let missingSeedPath = projDir / ".garden" / "seeds" / (missingSeedId & ".toml")
    let missingInput =
      "id = \"" & missingSeedId & "\"\n" &
      "framing_status = \"UNFRAMED\"\n" &
      "[extra]\n" &
      "status = \"SUBTABLE\"\n" &
      "updated_at = \"SUBTABLE\"\n"
    writeFile(missingSeedPath, missingInput)
    autoHarvestGardenTask(missingSeedId, projectDir = projDir)
    let missingHarvested = readFile(missingSeedPath)
    let missingLines = missingHarvested.split('\n')
    require missingLines.len == 8
    check missingLines[7] == ""
    let missingUpdated = missingLines[3]
    check missingUpdated.startsWith("updated_at = \"") and missingUpdated.endsWith("\"")
    let missingExpected =
      "id = \"" & missingSeedId & "\"\n" &
      "framing_status = \"UNFRAMED\"\n" &
      "status = \"WOVEN\"\n" &
      missingUpdated & "\n" &
      "[extra]\n" &
      "status = \"SUBTABLE\"\n" &
      "updated_at = \"SUBTABLE\"\n"
    check missingHarvested == missingExpected

    # Direct helper checks: same-line triple quotes, escaped quotes in """, and literal '''
    let edgeNow = "2026-12-31T00:00:00Z"
    let edgeInput =
      "id = \"edge\"\n" &
      "inline = \"\"\"one line\"\"\"\n" &
      "escaped = \"\"\"has \\\"\"\" inside\"\"\"\n" &
      "literal = '''\n" &
      "status = \"LIT_KEEP\" \\\n" &
      "'''\n" &
      "status = \"DISPATCHED\"\n" &
      "updated_at = \"2026-01-01T00:00:00Z\""
    let edgeExpected =
      "id = \"edge\"\n" &
      "inline = \"\"\"one line\"\"\"\n" &
      "escaped = \"\"\"has \\\"\"\" inside\"\"\"\n" &
      "literal = '''\n" &
      "status = \"LIT_KEEP\" \\\n" &
      "'''\n" &
      "status = \"WOVEN\"\n" &
      "updated_at = \"" & edgeNow & "\"\n"
    check rewriteSeedTomlWoven(edgeInput, edgeNow) == edgeExpected

    # Multiline status/updated_at replacement must drop continuation lines (valid TOML)
    let mlValInput =
      "id = \"ml-val\"\n" &
      "status = \"\"\"\n" &
      "DISPATCHED\n" &
      "\"\"\"\n" &
      "updated_at = '''\n" &
      "2026-01-01T00:00:00Z\n" &
      "'''\n"
    let mlValExpected =
      "id = \"ml-val\"\n" &
      "status = \"WOVEN\"\n" &
      "updated_at = \"" & edgeNow & "\"\n"
    check rewriteSeedTomlWoven(mlValInput, edgeNow) == mlValExpected

    # Multiline array status replacement must also drop continuation lines
    let mlArrStatusInput =
      "id = \"ml-arr-status\"\n" &
      "status = [\n" &
      "  \"OPEN\",\n" &
      "]\n" &
      "updated_at = \"2026-01-01T00:00:00Z\"\n"
    let mlArrStatusExpected =
      "id = \"ml-arr-status\"\n" &
      "status = \"WOVEN\"\n" &
      "updated_at = \"" & edgeNow & "\"\n"
    check rewriteSeedTomlWoven(mlArrStatusInput, edgeNow) == mlArrStatusExpected

    # Nested multiline arrays must not be mistaken for [table] headers
    let nestedArrInput =
      "tags = [\n" &
      "  [\"a\", \"b\"],\n" &
      "  [\"c\", \"d\"],\n" &
      "]\n" &
      "status = \"DISPATCHED\"\n" &
      "updated_at = \"2026-01-01T00:00:00Z\"\n"
    let nestedArrExpected =
      "tags = [\n" &
      "  [\"a\", \"b\"],\n" &
      "  [\"c\", \"d\"],\n" &
      "]\n" &
      "status = \"WOVEN\"\n" &
      "updated_at = \"" & edgeNow & "\"\n"
    check rewriteSeedTomlWoven(nestedArrInput, edgeNow) == nestedArrExpected

    let nestedArrMissingInput =
      "tags = [\n" &
      "  [\"a\", \"b\"],\n" &
      "]\n" &
      "[extra]\n" &
      "status = \"KEEP\"\n"
    let nestedArrMissingExpected =
      "tags = [\n" &
      "  [\"a\", \"b\"],\n" &
      "]\n" &
      "status = \"WOVEN\"\n" &
      "updated_at = \"" & edgeNow & "\"\n" &
      "[extra]\n" &
      "status = \"KEEP\"\n"
    check rewriteSeedTomlWoven(nestedArrMissingInput, edgeNow) == nestedArrMissingExpected

    # Prefix collisions, double trailing '\n\n', empty input, and CRLF normalization
    let prefixInput =
      "id = \"pfx\"\n" &
      "status_extra = \"KEEP\"\n" &
      "updated_at_ms = 123\n" &
      "status = \"DISPATCHED\"\n" &
      "updated_at = \"2026-01-01T00:00:00Z\"\n\n"
    let prefixExpected =
      "id = \"pfx\"\n" &
      "status_extra = \"KEEP\"\n" &
      "updated_at_ms = 123\n" &
      "status = \"WOVEN\"\n" &
      "updated_at = \"" & edgeNow & "\"\n"
    check rewriteSeedTomlWoven(prefixInput, edgeNow) == prefixExpected

    check rewriteSeedTomlWoven("", edgeNow) ==
      "status = \"WOVEN\"\nupdated_at = \"" & edgeNow & "\"\n"

    check rewriteSeedTomlWoven("id = \"a\"\r\nstatus = \"DISPATCHED\"\r\nupdated_at = \"2026-01-01T00:00:00Z\"\r\n", edgeNow) ==
      "id = \"a\"\nstatus = \"WOVEN\"\nupdated_at = \"" & edgeNow & "\"\n"

    check rewriteSeedTomlWoven("id = \"a\"\r\n\r\n", edgeNow) ==
      "id = \"a\"\nstatus = \"WOVEN\"\nupdated_at = \"" & edgeNow & "\"\n"

    # Negative controls: path traversal / unsafe task IDs must not write inside or outside .garden/seeds/
    let seedsDir = projDir / ".garden" / "seeds"
    let outsideEscape = projDir / ".garden" / "escape.toml"
    var seedFilesBefore: seq[string] = @[]
    for _, path in walkDir(seedsDir):
      seedFilesBefore.add(path)
    check not isSafeGardenTaskId("")
    check not isSafeGardenTaskId(".")
    check not isSafeGardenTaskId("..")
    check not isSafeGardenTaskId("../escape")
    check not isSafeGardenTaskId("a/b")
    check not isSafeGardenTaskId("a\\b")
    check not isSafeGardenTaskId("a..b")
    check not isSafeGardenTaskId("a\0b")
    check not isSafeGardenTaskId("a\nb")
    check not isSafeGardenTaskId("a\rb")
    check not isSafeGardenTaskId("a\tb")
    check not isSafeGardenTaskId("a\x01b")
    check not isSafeGardenTaskId("a\x7fb")
    check not isSafeGardenTaskId("C:escape")
    check not isSafeGardenTaskId("foo:bar")
    check not isSafeGardenTaskId(" task")
    check not isSafeGardenTaskId("task ")
    check not isSafeGardenTaskId("task.")
    check isSafeGardenTaskId("task-safe-1")
    check isSafeGardenTaskId("task_sec_99")
    check isSafeGardenTaskId("v1.2-fix")

    for badId in ["../escape", "a/b", "a\\b", "", ".", "..", "a..b", "a\0b", "a\nb", "C:escape", " task", "task ", "task."]:
      autoSowGardenTask(badId, "x", projectDir = projDir)
    check not fileExists(outsideEscape)
    check not fileExists(seedsDir / "a" / "b.toml")
    var seedFilesAfter: seq[string] = @[]
    for _, path in walkDir(seedsDir):
      seedFilesAfter.add(path)
    check seedFilesAfter.len == seedFilesBefore.len
    for p in seedFilesAfter:
      check p in seedFilesBefore

    let outsideContent = "id = \"escape\"\nstatus = \"KEEP\"\nupdated_at = \"2026-01-01T00:00:00Z\"\n"
    writeFile(outsideEscape, outsideContent)
    for badId in ["../escape", "a/b", "a\\b"]:
      autoHarvestGardenTask(badId, projectDir = projDir)
    check readFile(outsideEscape) == outsideContent

    # Symlink-escape negative controls: dangling symlink on sow, live symlink on harvest, symlinked seedsDir
    when defined(posix):
      let outsideNew = projDir / ".garden" / "dangling_target.toml"
      let danglingLink = seedsDir / "dangling-sym.toml"
      let liveLink = seedsDir / "live-sym.toml"
      createSymlink(outsideNew, danglingLink)
      createSymlink(outsideEscape, liveLink)
      autoSowGardenTask("dangling-sym", "x", projectDir = projDir)
      check not fileExists(outsideNew)
      autoHarvestGardenTask("live-sym", projectDir = projDir)
      check readFile(outsideEscape) == outsideContent

      let symProjDir = tmpDir / "sym_proj"
      let outsideSeeds = tmpDir / "outside_seeds"
      createDir(symProjDir / ".garden")
      createDir(outsideSeeds)
      createSymlink(outsideSeeds, symProjDir / ".garden" / "seeds")
      let outsideSeedsTarget = outsideSeeds / "sym-dir-task.toml"
      autoSowGardenTask("sym-dir-task", "x", projectDir = symProjDir)
      check not fileExists(outsideSeedsTarget)
      writeFile(outsideSeedsTarget, outsideContent)
      autoHarvestGardenTask("sym-dir-task", projectDir = symProjDir)
      check readFile(outsideSeedsTarget) == outsideContent

suite "Rhizo Atomic Name Reservation, Open, Reset & Nuke Suite":

  setup:
    cleanupRedisPrefix(testRedisUrl, testPrefix)

  teardown:
    cleanupRedisPrefix(testRedisUrl, testPrefix)

  test "name allocation, TTL reservation, collision avoidance, open cleanup, nuke, and project-scoped reset":
    sandbox:
      allow(redisPluginInstance)
      allow(nfos.osprocPluginInstance)
      let tmpHome = nextTmpDir("name_home")
      let saved = saveAndScrubRhizoEnv(tmpHome)
      setCurrentDir(tmpHome)
      defer:
        try: setCurrentDir(initialWorkingDir) except CatchableError: discard
        restoreEnv(saved)
        removeDir(tmpHome)

      var r = openRedisClient(testRedisUrl)
      defer: (try: r.close() except CatchableError: discard)

      # 1. Basic name reservation
      let r1 = runRhizoInProcess(["--prefix", testPrefix, "--redis-url", testRedisUrl, "name"])
      check r1.code == 0
      let name1 = r1.outStr.strip()
      check name1.len > 0
      let heldKey1 = testPrefix & "held_name:" & name1
      check r.get(heldKey1) == "1"
      let ttl1 = r.ttl(heldKey1)
      check ttl1 > 550 and ttl1 <= 600

      # 2. Custom prefix, TTL, and JSON output
      let r2 = runRhizoInProcess(["--prefix", testPrefix, "--redis-url", testRedisUrl, "name", "myproj", "--ttl", "300", "--json"])
      check r2.code == 0
      let j2 = parseJson(r2.outStr.strip())
      check j2["name"].getStr().startsWith("myproj-")
      check j2["prefix"].getStr() == "myproj"
      check j2["ttl"].getInt() == 300
      check j2["held"].getBool() == true
      check j2["name"].getStr() == "myproj-" & j2["codename"].getStr()
      let ttl2 = r.ttl(testPrefix & "held_name:" & j2["name"].getStr())
      check ttl2 > 250 and ttl2 <= 300

      # 3. Collision-free 5x allocation
      var seenNames: seq[string] = @[]
      for _ in 0 ..< 5:
        let rBatch = runRhizoInProcess(["--prefix", testPrefix, "--redis-url", testRedisUrl, "name", "batch"])
        check rBatch.code == 0
        let bn = rBatch.outStr.strip()
        check bn notin seenNames
        seenNames.add(bn)
        check r.get(testPrefix & "held_name:" & bn) == "1"

      # 4. open clears held_name and activates agent
      let rOpenPrep = runRhizoInProcess(["--prefix", testPrefix, "--redis-url", testRedisUrl, "name", "openproc"])
      check rOpenPrep.code == 0
      let openName = rOpenPrep.outStr.strip()
      check r.get(testPrefix & "held_name:" & openName) == "1"

      let rOpen = runRhizoInProcess(["--prefix", testPrefix, "--redis-url", testRedisUrl, "open", openName, "worker"])
      check rOpen.code == 0
      check r.get(testPrefix & "held_name:" & openName) == redisNil
      check r.sismember(testPrefix & "active_agents", openName) == 1
      check r.get(testPrefix & "heartbeat:" & openName) == "1"

      # 5. Bare open fails fast without identity (in fresh nuked session state)
      check runRhizoInProcess(["--prefix", testPrefix, "--redis-url", testRedisUrl, "nuke"]).code == 0
      let rBare = runRhizoInProcess(["--prefix", testPrefix, "--redis-url", testRedisUrl, "open"])
      check rBare.code == 1
      check rBare.errStr.contains("No agent name specified")

      # 6. Nuke clears reserved/active keys
      discard runRhizoInProcess(["--prefix", testPrefix, "--redis-url", testRedisUrl, "open", openName, "worker"])
      let rNuke = runRhizoInProcess(["--prefix", testPrefix, "--redis-url", testRedisUrl, "nuke", "--json"])
      check rNuke.code == 0
      let jNuke = parseJson(rNuke.outStr.strip())
      check jNuke["status"].getStr() == "ok"
      check jNuke["mode"].getStr() == "nuke"
      check jNuke["deleted_keys"].getInt() > 0
      check r.keys(testPrefix & "*").len == 0

      # 7. open --session-id auto-assigns lexicon name
      let rSes = runRhizoInProcess(["--prefix", testPrefix, "--redis-url", testRedisUrl, "open", "--session-id", "test_ses_auto"])
      check rSes.code == 0
      check rSes.outStr.contains("Registered Successfully")
      let active = r.sMembers(testPrefix & "active_agents")
      check active.len == 1
      check r.get(testPrefix & "heartbeat:" & active[0]) == "1"

      # 8. Project-scoped reset vs --all
      discard runRhizoInProcess(["--prefix", testPrefix, "--redis-url", testRedisUrl, "nuke"])
      check runRhizoInProcess(["--prefix", testPrefix, "--redis-url", testRedisUrl, "--project", "alpha_proj", "open", "alpha_agent", "worker"]).code == 0
      check runRhizoInProcess(["--prefix", testPrefix, "--redis-url", testRedisUrl, "--project", "beta_proj", "open", "beta_agent", "worker"]).code == 0
      let rRst = runRhizoInProcess(["--prefix", testPrefix, "--redis-url", testRedisUrl, "reset", "alpha_proj", "--json"])
      check rRst.code == 0
      let jRst = parseJson(rRst.outStr.strip())
      check jRst["status"].getStr() == "ok"
      var closedAlpha = false
      var closedBeta = false
      for c in jRst["closed_agents"]:
        if c.getStr() == "alpha_agent": closedAlpha = true
        if c.getStr() == "beta_agent": closedBeta = true
      check closedAlpha
      check not closedBeta
      check r.sismember(testPrefix & "active_agents", "beta_agent") == 1

      let rRstAll = runRhizoInProcess(["--prefix", testPrefix, "--redis-url", testRedisUrl, "reset", "--all", "--json"])
      check rRstAll.code == 0
      check r.keys(testPrefix & "*").len == 0

suite "Rhizo Installer & Packaging Spec Verification Suite":

  test "SKILL.md, skills/rhizo/SKILL.md, wire_spec.md, scripts, scoop, homebrew, and release workflow specs":
    let pkgJson = parseJson(readFile(initialWorkingDir / "package.json"))
    let curVer = pkgJson["version"].getStr()
    check curVer.len > 0

    let rootSkill = readFile(initialWorkingDir / "SKILL.md").replace("\r\n", "\n")
    let pkgSkill = readFile(initialWorkingDir / "skills" / "rhizo" / "SKILL.md").replace("\r\n", "\n")
    check rootSkill.len > 0
    check rootSkill == pkgSkill
    check pkgSkill.startsWith("---\n")
    check pkgSkill.contains("name: rhizo")
    check pkgSkill.contains("description:")
    check pkgSkill.contains("Fresh Subagent Per Task")
    check pkgSkill.contains("Zero Cross-Task Reuse")
    check pkgSkill.contains("rhizo close")
    check fileExists(initialWorkingDir / "skills" / "rhizo" / "references" / "wire_spec.md")

    let installSh = initialWorkingDir / "scripts" / "install.sh"
    let installPs1 = initialWorkingDir / "scripts" / "install.ps1"
    check fileExists(installSh)
    check fileExists(installPs1)
    let psContent = readFile(installPs1)
    check psContent.contains("param(")
    check psContent.contains("ErrorActionPreference")

    let scoop = parseJson(readFile(initialWorkingDir / "packaging" / "scoop" / "rhizo.json"))
    check scoop["version"].getStr() == curVer
    check scoop["architecture"].hasKey("64bit")

    let formula = readFile(initialWorkingDir / "Formula" / "rhizo.rb")
    check formula.contains("class Rhizo < Formula")
    check formula.contains("version \"" & curVer & "\"")
    check formula.contains("license \"MIT\"")
    check formula.contains("on_macos do")
    check formula.contains("on_linux do")
    for tb in ["rhizo-darwin-arm64.tar.gz", "rhizo-darwin-amd64.tar.gz", "rhizo-linux-arm64.tar.gz", "rhizo-linux-amd64.tar.gz"]:
      check formula.contains(tb)
    check formula.contains("#{opt_pkgshare}/skills/rhizo")
    check formula.contains("test do")

    let releaseYml = readFile(initialWorkingDir / ".github" / "workflows" / "release.yml")
    check releaseYml.contains("publish-release")
    check releaseYml.contains("skills")

    removeDir(testTmpRoot)

  test "printAuditTicketBanner surfaces Key 3 Six-Pillar & Pillar 6 inspect reminder":
    let captured = captureIoSplit(proc() =
      printAuditTicketBanner("rhizo-nike", "task-test-ah", "deadbeef01234567")
    )
    let expectedBanner =
      "\n================================================================================\n" &
      "[AUDIT TICKET] Strand task-test-ah audit ticket: deadbeef01234567\n" &
      "  Inspect: vine audit inspect task-test-ah (verify Six Pillars incl. Pillar 6: Anti-Heuristic & Non-Arbitrary Decision Logic)\n" &
      "  Approve: vine audit approve task-test-ah --auditor rhizo-nike --ticket deadbeef01234567 --evidence \"...\" --listen\n" &
      "  Reject : vine audit reject task-test-ah --auditor rhizo-nike --ticket deadbeef01234567 --reason \"...\" --listen\n" &
      "================================================================================\n"
    check captured.outStr == ""
    check captured.errStr == expectedBanner

  test "detectHarness recognizes EEK_SESSION_ID, eek: session prefix, and returns unknown when unset":
    const harnessVars = [
      "OPENCODE_SESSION_ID", "PI_SESSION_ID", "CODEX_SESSION_ID", "EEK_SESSION_ID",
      "CLAUDE_CODE", "CLAUDE_PROJECT_ROOT", "RHIZO_SESSION_ID",
      "ANTIGRAVITY_APP_DIR", "ANTIGRAVITY_CONVERSATION_ID",
      "CURSOR_APP", "CURSOR_PROJECT_DIR", "GITHUB_COPILOT"
    ]
    var saved: seq[(string, bool, string)] = @[]
    for k in harnessVars:
      saved.add((k, existsEnv(k), getEnv(k, "")))
      delEnv(k)
    try:
      var emptyCfg = RhizoConfig()
      check detectHarness(emptyCfg) == "unknown"

      putEnv("EEK_SESSION_ID", "eek-live-1")
      check detectHarness(emptyCfg) == "eek"
      delEnv("EEK_SESSION_ID")

      putEnv("RHIZO_SESSION_ID", "eek:sess-1")
      check detectHarness(emptyCfg) == "eek"
      delEnv("RHIZO_SESSION_ID")

      var cfgWithSid = RhizoConfig(sessionId: "eek:sess-2")
      check detectHarness(cfgWithSid) == "eek"
    finally:
      for (k, existed, v) in saved:
        if existed: putEnv(k, v)
        else: delEnv(k)

  test "parseRedisUrl parses TLS, ACL username, empty username, db, and rejects invalid schemes":
    let p1 = parseRedisUrl("rediss://alice:s3cr3t@redis.example.com:6380/2")
    check p1 == (host: "redis.example.com", port: 6380, username: "alice", password: "s3cr3t", db: 2, tls: true)

    let p2 = parseRedisUrl("valkeys://bob:pw@valkey.internal:6379/5")
    check p2 == (host: "valkey.internal", port: 6379, username: "bob", password: "pw", db: 5, tls: true)

    let p3 = parseRedisUrl("redis://:pass@127.0.0.1:6379/0")
    check p3 == (host: "127.0.0.1", port: 6379, username: "", password: "pass", db: 0, tls: false)

    expect ValueError:
      discard parseRedisUrl("http://127.0.0.1:6379/0")

  test "normalizeRepoUrl, repoSlugFromId, and resolveRepoId handle SSH/HTTPS/ports/root-SHA fallback":
    sandbox:
      allow(nfos.osprocPluginInstance)
      check normalizeRepoUrl("git@github.com:org/repo.git") == "github.com/org/repo"
      check normalizeRepoUrl("https://github.com/org/repo.git") == "github.com/org/repo"
      check normalizeRepoUrl("ssh://git@github.com:22/org/repo/") == "github.com/org/repo"
      check normalizeRepoUrl("HTTPS://GitHub.COM:443/Org/My-Repo.git/") == "github.com/org/my-repo"
      check normalizeRepoUrl("ssh://git@git.internal:2222/team/service.git") == "git.internal:2222/team/service"
      check normalizeRepoUrl("file:///tmp/local-repo") == ""

      check repoSlugFromId("github.com/org/my-repo") == "my-repo"
      check repoSlugFromId("github.com/org/my-repo/") == "my-repo"

      let repoDir = nextTmpDir("repo_id_test")
      check execCmd("git -C " & quoteShell(repoDir) & " init -q") == 0
      check execCmd("git -C " & quoteShell(repoDir) & " config user.email test@example.com") == 0
      check execCmd("git -C " & quoteShell(repoDir) & " config user.name Test") == 0
      writeFile(repoDir / "README.md", "hi\n")
      check execCmd("git -C " & quoteShell(repoDir) & " add README.md") == 0
      check execCmd("git -C " & quoteShell(repoDir) & " commit -q -m init") == 0

      let (rootShaOut, rootCode) = execCmdEx("git -C " & quoteShell(repoDir) & " rev-list --max-parents=0 HEAD")
      check rootCode == 0
      let expectedRootSha = rootShaOut.strip().toLowerAscii()
      check resolveRepoId(repoDir) == expectedRootSha

      check execCmd("git -C " & quoteShell(repoDir) & " remote add origin git@github.com:Axiomantic/rhizo.git") == 0
      check resolveRepoId(repoDir) == "github.com/axiomantic/rhizo"

      writeFile(repoDir / ".rhizo.toml", "repo_id = \"custom/canonical-id\"\nproject = \"canonical-proj\"\n")
      check resolveRepoId(repoDir) == "custom/canonical-id"

  test "resolveFallbackMachineId persists non-localhost UUID and falls back cleanly":
    let tmpMid = nextTmpDir("mid_test")
    let primaryPath = tmpMid / "sub" / "machine_id"
    let fallbackPath = tmpMid / "fallback_machine_id"
    let id1 = resolveFallbackMachineId(primaryPath, fallbackPath)
    check id1.len == 36
    check id1.toLowerAscii != "localhost"
    check id1.count('-') == 4
    check resolveFallbackMachineId(primaryPath, fallbackPath) == id1

    let unwritablePrimary = tmpMid / "blocker_file"
    writeFile(unwritablePrimary, "not-a-dir")
    let idFb = resolveFallbackMachineId(unwritablePrimary / "machine_id", fallbackPath)
    check idFb.len == 36
    check idFb.toLowerAscii != "localhost"
    check fileExists(fallbackPath)
    check resolveFallbackMachineId(unwritablePrimary / "machine_id", fallbackPath) == idFb

  test "resolveFullConfig resolves canonical project across mismatched checkout folder names":
    let saved = saveAndScrubRhizoEnv()
    defer: restoreEnv(saved)
    let dirA = nextTmpDir("checkout_laptop_a")
    let dirB = nextTmpDir("checkout_box_b")
    for d in [dirA, dirB]:
      check execCmd("git -C " & quoteShell(d) & " init -q") == 0
      check execCmd("git -C " & quoteShell(d) & " remote add origin git@github.com:Axiomantic/shared-proj.git") == 0

    setCurrentDir(dirA)
    let cfgA = resolveFullConfig()
    setCurrentDir(dirB)
    let cfgB = resolveFullConfig()
    check cfgA.project == "shared-proj"
    check cfgB.project == "shared-proj"

    # Committed .rhizo.toml project overrides remote slug and folder basename
    writeFile(dirA / ".rhizo.toml", "project = \"explicit-canon\"\n")
    setCurrentDir(dirA)
    let cfgExplicit = resolveFullConfig()
    check cfgExplicit.project == "explicit-canon"
    putEnv("RHIZO_PROJECT", "explicit-canon")
    let cfgMatchingEnv = resolveFullConfig()
    check cfgMatchingEnv.project == "explicit-canon"
    putEnv("RHIZO_PROJECT", "wrong-proj")
    expect CliExitError:
      discard resolveFullConfig()

  test "capabilities detection, normalization, and affinity spec parsing with negative controls":
    let saved = saveAndScrubRhizoEnv()
    defer: restoreEnv(saved)

    putEnv("RHIZO_OS", "macOS")
    putEnv("RHIZO_ARCH", "AMD64")
    check detectOs() == "darwin"
    check detectArch() == "x86_64"

    putEnv("RHIZO_OS", "Linux")
    putEnv("RHIZO_ARCH", "aarch64")
    check detectOs() == "linux"
    check detectArch() == "arm64"

    putEnv("RHIZO_CAPABILITIES", "Docker, gpu , docker")
    check resolveCapabilities(@["metal,GPU", "nim"]) == @["docker", "gpu", "metal", "nim"]

    let parsed = parseAffinitySpec("os=Darwin, arch=amd64, repo_id=GitHub.com/Org/Repo, cap=GPU, cap=Docker, cap=gpu")
    check parsed["os"].getStr() == "darwin"
    check parsed["arch"].getStr() == "x86_64"
    check parsed["repo_id"].getStr() == "github.com/org/repo"
    check parsed["capabilities"] == %*["docker", "gpu"]

    for bad in ["", "   ", "os", "os=", "=linux", "os=linux,", "os=linux,,arch=arm64", "unknown=val", "os=linux,os=darwin"]:
      expect ValueError:
        discard parseAffinitySpec(bad)
    setCurrentDir(initialWorkingDir)

  test "getHostNameStr honors RHIZO_HOSTNAME override and falls back cleanly":
    let saved = saveAndScrubRhizoEnv()
    defer: restoreEnv(saved)

    putEnv("RHIZO_HOSTNAME", "  custom-cluster-host  ")
    check getHostNameStr() == "custom-cluster-host"

    putEnv("RHIZO_HOSTNAME", "   ")
    let fallbackHost = getHostNameStr()
    check fallbackHost.len > 0
    check fallbackHost != "custom-cluster-host"
