# /Users/eek/Development/rhizo/tests/test_coordination_and_security.nim
# Consolidated in-process Nim test suite for Pulse cron scheduler, Ed25519 session
# cryptography, Strand Lua 3-key lifecycle & cluster slot affinity, Vine strand claim
# provisioning, distributed lock fencing, WISM, watchdog, supervision checks, and role separation.

import tripwire
import tripwire/plugins/osproc as nfos
import tripwire/plugins/httpclient as hf
import ./plugins/redis_tripwire
import std/[os, strutils, json, options, times, sets, unittest]
import config, redis, rhizo
import ./test_helpers

let initialWorkingDir = getCurrentDir()
let testTmpRoot = getTempDir() / ("rhizo_coord_sec_" & $getCurrentProcessId())
let testRedisUrl = getEnv("RHIZO_REDIS_URL", "redis://127.0.0.1:6379")
let testPrefix = "test_rhizo_cs_" & $getCurrentProcessId() & ":"
let rhizoRepoRoot = parentDir(currentSourcePath().parentDir())
var suiteCounter = 0

removeDir(testTmpRoot)
createDir(testTmpRoot)

proc nextTmpDir(name: string): string =
  inc suiteCounter
  result = testTmpRoot / (name & "_" & $suiteCounter)
  removeDir(result)
  createDir(result)

proc saveAndInitCoordEnv(fakeHome: string, projectName: string = "test_project"): seq[tuple[k, v: string, present: bool]] =
  let keys = [
    "HOME", "USERPROFILE", "XDG_CONFIG_HOME", "APPDATA", "PATH",
    "RHIZO_REDIS_URL", "RHIZO_VALKEY_URL", "REDIS_URL",
    "RHIZO_PREFIX", "RHIZO_REDIS_PREFIX", "RHIZO_PROJECT",
    "RHIZO_CONFIG", "RHIZO_PROFILE", "RHIZO_SECRET", "RHIZO_SECRET_FILE",
    "RHIZO_ENCRYPT", "RHIZO_CLUSTER", "RHIZO_ALLOW_DRIFT",
    "RHIZO_AGENT_NAME", "RHIZO_AGENT_ID", "RHIZO_SESSION_ID",
    "RHIZO_SESSION_PRIVKEY", "RHIZO_ALLOW_ROLE_IDS",
    "ANTIGRAVITY_CONVERSATION_ID", "OPENCODE_SESSION_ID",
    "PI_SESSION_ID", "CODEX_SESSION_ID"
  ]
  for k in keys:
    result.add((k, getEnv(k, ""), existsEnv(k)))
    if k notin ["PATH", "RHIZO_EAR_DISABLED", "RHIZO_TEST"]:
      delEnv(k)
  putEnv("HOME", fakeHome)
  putEnv("USERPROFILE", fakeHome)
  putEnv("XDG_CONFIG_HOME", fakeHome)
  putEnv("APPDATA", fakeHome)
  putEnv("RHIZO_REDIS_URL", testRedisUrl)
  putEnv("RHIZO_PREFIX", testPrefix)
  putEnv("RHIZO_REDIS_PREFIX", testPrefix)
  putEnv("RHIZO_PROJECT", projectName)
  putEnv("RHIZO_ALLOW_DRIFT", "1")
  try: setCurrentDir(fakeHome) except CatchableError: discard

proc restoreCoordEnv(saved: seq[tuple[k, v: string, present: bool]]) =
  try: setCurrentDir(initialWorkingDir) except CatchableError: discard
  for item in saved:
    if item.present: putEnv(item.k, item.v)
    else: delEnv(item.k)

proc evalStrandLuaWithPrefix(client: Redis, luaScript: string, prefix: string, args: openArray[string]): tuple[ok: bool, output: string] =
  var fullArgs = @[prefix]
  for a in args: fullArgs.add(a)
  try:
    let res = client.eval(luaScript, @[], fullArgs)
    result = (true, formatRedisValue(res))
  except CatchableError as e:
    result = (false, e.msg)

proc evalStrandLua(client: Redis, luaScript: string, args: openArray[string]): tuple[ok: bool, output: string] =
  evalStrandLuaWithPrefix(client, luaScript, testPrefix, args)

proc callDoStrand(cfg: RhizoConfig, action: string, args: openArray[string]): tuple[ok: bool, output: string] =
  let argSeq = @args
  var ok = true
  var outStr = ""
  let (_, errStr) = captureIoSplit(proc() =
    try:
      outStr = doStrand(cfg, action, argSeq)
    except CliExitError:
      ok = false
  )
  if ok:
    result = (true, outStr)
  else:
    result = (false, errStr)

proc cleanupMirroredVineStrand(client: Redis, strandId, project, strandPath: string) =
  let sid = strandId.toLowerAscii()
  let proj = project.toLowerAscii()
  try:
    discard client.del(@["vine:strand:" & sid])
    discard client.sRem("vine:strands", sid)
    for st in ["provisioned", "submitted", "gate_passed", "ratified", "rejected", "woven", "synced"]:
      discard client.sRem("vine:strands:state:" & st, sid)
    if proj.len > 0:
      discard client.sRem("vine:strands:project:" & proj, sid)
    if strandPath.len > 0:
      discard client.hDel("vine:strands:by_path", strandPath)
  except CatchableError:
    discard

suite "Rhizo Pulse Cron Scheduler & Mock Time Suite":

  setup:
    cleanupRedisPrefix(testRedisUrl, testPrefix)

  teardown:
    try: setCurrentDir(initialWorkingDir) except CatchableError: discard
    cleanupRedisPrefix(testRedisUrl, testPrefix)

  test "pulse add, list, remove, cron advancement, queue claim/ack, zero duplicates, and monotonic fencing":
    sandbox:
      allow(redisPluginInstance)
      allow(nfos.osprocPluginInstance)
      let tmpHome = nextTmpDir("pulse_home")
      let saved = saveAndInitCoordEnv(tmpHome, "pulse_project")
      defer:
        restoreCoordEnv(saved)
        try: removeDir(tmpHome) except CatchableError: discard

      var client = openRedisClient(testRedisUrl)
      defer: (try: client.close() except CatchableError: discard)

      # 1. Add, list, duplicate fail, remove
      let rAdd = runRhizoInProcess([
        "pulse", "add", "heartbeat-01", "*/5 * * * *",
        "--queue", "tasks", "--body", "Worker Heartbeat", "--title", "Heartbeat Monitor"
      ])
      check rAdd.code == 0
      check rAdd.outStr.contains("registered successfully")

      let rList = runRhizoInProcess(["pulse", "list", "--json"])
      check rList.code == 0
      let listJson = parseJson(rList.outStr.strip())
      check listJson["status"].getStr() == "OK"
      check listJson["pulses"].len == 1
      let p0 = listJson["pulses"][0]
      check p0["id"].getStr() == "heartbeat-01"
      check p0["cron"].getStr() == "*/5 * * * *"
      check p0["queue"].getStr() == "tasks"
      check p0["body"].getStr() == "Worker Heartbeat"
      check p0["title"].getStr() == "Heartbeat Monitor"
      check p0["total_ticks"].getInt() == 0
      check p0["status"].getStr() == "ACTIVE"
      check p0["next_run"].getBiggestInt() > 0

      let rDup = runRhizoInProcess([
        "pulse", "add", "heartbeat-01", "*/10 * * * *", "--queue", "other", "--body", "Dup"
      ])
      check rDup.code != 0
      check rDup.combined.contains("already exists")

      let rRem = runRhizoInProcess(["pulse", "remove", "heartbeat-01"])
      check rRem.code == 0
      check rRem.outStr.contains("removed successfully")
      check runRhizoInProcess(["pulse", "list"]).outStr.contains("No active pulses registered.")
      check runRhizoInProcess(["pulse", "remove", "non-existent-pulse"]).code != 0

      # 2. @every 30s + time advance + monotonic fencing tokens
      check runRhizoInProcess([
        "pulse", "add", "fast-pulse", "@every 30s",
        "--queue", "fast_jobs", "--body", "Fast job payload", "--title", "Fast Pulse 30s"
      ]).code == 0
      let initialNextRun = parseJson(runRhizoInProcess(["pulse", "list", "--json"]).outStr.strip())["pulses"][0]["next_run"].getBiggestInt()
      check runRhizoInProcess(["pulse", "tick"]).outStr.contains("No due pulses to tick")

      check runRhizoInProcess(["time", "advance", "35"]).code == 0
      let rTick1 = runRhizoInProcess(["pulse", "tick", "--json"])
      check rTick1.code == 0
      let tick1 = parseJson(rTick1.outStr.strip())
      check tick1["ticked"].getInt() == 1
      check tick1["pulses"][0]["id"].getStr() == "fast-pulse"
      check tick1["pulses"][0]["total_ticks"].getInt() == 1
      check tick1["pulses"][0]["next_run"].getBiggestInt() > initialNextRun

      # Immediate second tick before advancing again -> not due
      check runRhizoInProcess(["pulse", "tick", "--json"]).outStr.contains("\"ticked\":0")

      check runRhizoInProcess(["time", "advance", "35"]).code == 0
      let tick2 = parseJson(runRhizoInProcess(["pulse", "tick", "--json"]).outStr.strip())
      check tick2["ticked"].getInt() == 1
      check tick2["pulses"][0]["total_ticks"].getInt() == 2
      check tick2["pulses"][0]["fencing_token"].getInt() == 2

      # 3. --immediate + claim + ack + zero duplicate ticks + fencing progression
      check runRhizoInProcess([
        "pulse", "add", "db-vacuum", "0 0 * * *",
        "--queue", "scheduled_tasks", "--body", "Execute database vacuum",
        "--title", "Nightly DB Vacuum", "--immediate"
      ]).code == 0
      let rTickImm = runRhizoInProcess(["pulse", "tick"])
      check rTickImm.code == 0
      check rTickImm.outStr.contains("Ticked and enqueued 1 pulse(s)")

      putEnv("RHIZO_AGENT_NAME", "pulse_worker_1")
      let rClaim = runRhizoInProcess(["claim", "scheduled_tasks", "--timeout", "2"])
      check rClaim.code == 0
      let claimed = parseJson(rClaim.outStr.strip())
      check claimed["type"].getStr() == "pulse"
      check claimed["to"].getStr() == "queue:scheduled_tasks"
      check claimed["subject"].getStr() == "Nightly DB Vacuum"
      check claimed["body"].getStr() == "Execute database vacuum"
      check claimed["from"].getStr() == "system:pulse"
      check claimed["sig"].getStr().len > 0

      let rAck = runRhizoInProcess(["ack", "scheduled_tasks", claimed["id"].getStr()])
      check rAck.code == 0
      check rAck.outStr.contains("ACK:")

      for i in 0 ..< 5:
        check runRhizoInProcess([
          "pulse", "add", "ha-pulse-" & $i, "@every 60s",
          "--queue", "ha_sink", "--body", "Payload " & $i, "--immediate"
        ]).code == 0
      let tickHa = parseJson(runRhizoInProcess(["pulse", "tick", "--json"]).outStr.strip())
      check tickHa["ticked"].getInt() == 5
      check client.lLen(testPrefix & "queue:{ha_sink}") == 5
      check parseJson(runRhizoInProcess(["pulse", "tick", "--json"]).outStr.strip())["ticked"].getInt() == 0

      cleanupRedisPrefix(testRedisUrl, testPrefix)
      check runRhizoInProcess([
        "pulse", "add", "fence-pulse", "@every 10s",
        "--queue", "fenced_queue", "--body", "Fence", "--immediate"
      ]).code == 0
      var tokens: seq[int] = @[]
      for cycle in 0 ..< 3:
        if cycle > 0:
          check runRhizoInProcess(["time", "advance", "15"]).code == 0
        let tNode = parseJson(runRhizoInProcess(["pulse", "tick", "--json"]).outStr.strip())
        check tNode["ticked"].getInt() == 1
        tokens.add(tNode["pulses"][0]["fencing_token"].getInt())
      check tokens[0] < tokens[1] and tokens[1] < tokens[2]

suite "Rhizo Session Cryptographic Attestation Suite":

  setup:
    cleanupRedisPrefix(testRedisUrl, testPrefix)

  teardown:
    try: setCurrentDir(initialWorkingDir) except CatchableError: discard
    cleanupRedisPrefix(testRedisUrl, testPrefix)

  test "Ed25519 keygen 0600, signed send/drain, tamper/forgery/spoof rejection, rotation, lock/task verify, and probe":
    sandbox:
      allow(redisPluginInstance)
      allow(nfos.osprocPluginInstance)
      let tmpHome = nextTmpDir("crypto_home")
      let saved = saveAndInitCoordEnv(tmpHome, "crypto_project")
      defer:
        restoreCoordEnv(saved)
        try: removeDir(tmpHome) except CatchableError: discard

      var client = openRedisClient(testRedisUrl)
      defer: (try: client.close() except CatchableError: discard)

      check runRhizoInProcess(["open", "alice", "crypto,test"]).code == 0
      check runRhizoInProcess(["open", "bob", "crypto,test"]).code == 0
      check runRhizoInProcess(["open", "eve", "crypto,test"]).code == 0

      let aliceKeyPath = tmpHome / ".config" / "rhizo" / "sessions" / "alice.key"
      check fileExists(aliceKeyPath)
      let perms = getFilePermissions(aliceKeyPath)
      check fpUserRead in perms
      check fpUserWrite in perms
      when not defined(windows):
        check fpGroupRead notin perms
        check fpOthersRead notin perms

      let alicePub = client.hGet(testPrefix & "agent:alice", "session_pubkey")
      check alicePub.len == 64

      # 1. Valid signed send + drain
      putEnv("RHIZO_AGENT_NAME", "alice")
      check runRhizoInProcess(["send", "--to", "bob", "--subject", "Signed Hello", "--body", "Crypto body"]).code == 0
      let rawSigned = parseJson(client.lIndex(testPrefix & "inbox:bob", 0))
      check rawSigned["session_sig"].getStr().len == 128
      check rawSigned["session_pubkey"].getStr() == alicePub

      let rDrainOk = runRhizoInProcess(["drain", "1", "bob"])
      check rDrainOk.code == 0
      let dOk = parseJson(rDrainOk.outStr.strip())
      check dOk["session_verified"].getBool() == true

      # 2. Corrupt session_sig dropped
      check runRhizoInProcess(["send", "--to", "bob", "--subject", "Corrupt Sig", "--body", "Body"]).code == 0
      var msgCorrupt = parseJson(client.rPop(testPrefix & "inbox:bob"))
      let origSig = msgCorrupt["session_sig"].getStr()
      let badSig = (if origSig[0] != '0': "0" else: "1") & origSig[1..^1]
      msgCorrupt["session_sig"] = %badSig
      discard client.lPush(testPrefix & "inbox:bob", $msgCorrupt)
      let rDropSig = runRhizoInProcess(["drain", "1", "bob"])
      check rDropSig.outStr.strip() in ["", "[]"]

      # 3. Tampered body dropped
      check runRhizoInProcess(["send", "--to", "bob", "--subject", "Tamper", "--body", "Original"]).code == 0
      var msgTamper = parseJson(client.rPop(testPrefix & "inbox:bob"))
      msgTamper["body"] = %"Evil"
      discard client.lPush(testPrefix & "inbox:bob", $msgTamper)
      check runRhizoInProcess(["drain", "1", "bob"]).outStr.strip() in ["", "[]"]

      # 4. Cross-session key spoof rejected
      let evePriv = readFile(tmpHome / ".config" / "rhizo" / "sessions" / "eve.key").strip()
      putEnv("RHIZO_SESSION_PRIVKEY", evePriv)
      check runRhizoInProcess(["send", "--to", "bob", "--subject", "Spoof", "--body", "From Fake Alice"]).code == 0
      delEnv("RHIZO_SESSION_PRIVKEY")
      check runRhizoInProcess(["drain", "1", "bob"]).outStr.strip() in ["", "[]"]

      # 5. Key rotation on re-open
      let priv1 = readFile(aliceKeyPath).strip()
      check runRhizoInProcess(["open", "alice", "crypto,test"]).code == 0
      let alicePub2 = client.hGet(testPrefix & "agent:alice", "session_pubkey")
      let priv2 = readFile(aliceKeyPath).strip()
      check alicePub2 != alicePub
      check priv2 != priv1

      # 6. Lock attestation + verify + forgery detection + unlock cleanup
      putEnv("RHIZO_AGENT_NAME", "alice")
      let rLock = runRhizoInProcess(["lock", "build_mutex", "60"])
      check rLock.code == 0
      check rLock.outStr.contains("LOCKED")
      let rLockVer = runRhizoInProcess(["lock", "verify", "build_mutex"])
      check rLockVer.code == 0
      check rLockVer.outStr.contains("VERIFIED")
      check rLockVer.outStr.contains("alice")

      let lockSigKey = testPrefix & "lock:sig:{crypto_project:build_mutex}"
      client.setk(lockSigKey, "00".repeat(64))
      let rLockForge = runRhizoInProcess(["lock", "verify", "build_mutex"])
      check rLockForge.code != 0
      check rLockForge.outStr.contains("FORGERY")

      check runRhizoInProcess(["unlock", "build_mutex"]).code == 0
      check client.get(lockSigKey) == redisNil

      # 7. Task claim attestation + verify + forgery detection
      check runRhizoInProcess(["open", "worker_1", "worker"]).code == 0
      check runRhizoInProcess(["task", "create", "task_sec_99", "--title", "Security Task"]).code == 0
      putEnv("RHIZO_AGENT_NAME", "worker_1")
      check runRhizoInProcess(["task", "claim", "task_sec_99", "--worker", "worker_1", "--no-vine"]).code == 0
      let rTaskVer = runRhizoInProcess(["task", "verify", "task_sec_99"])
      check rTaskVer.code == 0
      check rTaskVer.outStr.contains("VERIFIED")
      check rTaskVer.outStr.contains("worker_1")

      discard client.hSet(testPrefix & "task:task_sec_99", "claim_sig", "ab".repeat(64))
      let rTaskForge = runRhizoInProcess(["task", "verify", "task_sec_99"])
      check rTaskForge.code != 0
      check rTaskForge.outStr.contains("FORGERY")

      # 8. probe displays session_pubkey in JSON and text
      let rProbeJson = runRhizoInProcess(["probe", "alice", "--json"])
      check rProbeJson.code == 0
      check parseJson(rProbeJson.outStr.strip())["session_pubkey"].getStr() == alicePub2
      let rProbeTxt = runRhizoInProcess(["probe", "alice"])
      check rProbeTxt.code == 0
      check rProbeTxt.outStr.contains("Session Pubkey")
      check rProbeTxt.outStr.contains(alicePub2)

suite "Rhizo Strand Lua Lifecycle & Cluster Slot Affinity Suite":

  setup:
    cleanupRedisPrefix(testRedisUrl, testPrefix)

  teardown:
    cleanupRedisPrefix(testRedisUrl, testPrefix)

  test "scripts/strand.lua full 3-key lifecycle and multi-key cluster hash tags":
    sandbox:
      allow(redisPluginInstance)
      let strandLua = readFile(rhizoRepoRoot / "scripts" / "strand.lua")
      var client = openRedisClient(testRedisUrl)
      defer: (try: client.close() except CatchableError: discard)

      # 1. create + duplicate rejection
      let (ok1, out1) = evalStrandLua(client, strandLua, [
        "create", "task-foo-01", "rhizo", "/workspaces/rhizo/task-foo-01/rhizo",
        "strand/task-foo-01", "main", "commit_abc123", "alice", "pubkey_alice_999",
        "rhizo-orchestrator", "/canonical/rhizo"
      ])
      check ok1
      let d1 = parseJson(out1)
      check d1["status"].getStr() == "OK"
      check d1["state"].getStr() == "PROVISIONED"
      check client.sismember(testPrefix & "strands", "task-foo-01") == 1
      check client.sismember(testPrefix & "strands:state:provisioned", "task-foo-01") == 1

      let (okDup, outDup) = evalStrandLua(client, strandLua, [
        "create", "task-foo-01", "rhizo", "/path", "branch", "main", "c1", "alice"
      ])
      check not okDup
      check outDup.contains("already exists")

      # 2. submit + duplicate submit + inspect gate + self-ratify rejection + heartbeat lease + anti-blink floor + weave gate
      check evalStrandLua(client, strandLua, ["create", "task-blink-01", "rhizo", "/path", "strand/blink-01", "main", "c1", "alice", "pubkey_alice"]).ok
      let (okSub, outSub) = evalStrandLua(client, strandLua, ["submit", "task-blink-01", "gate_token_ok", "alice", "pubkey_alice", "head_commit_789"])
      check okSub
      check parseJson(outSub)["state"].getStr() == "SUBMITTED"
      check not evalStrandLua(client, strandLua, ["submit", "task-blink-01", "gate_token_2", "alice"]).output.contains("OK")
      check not evalStrandLua(client, strandLua, ["weave", "task-blink-01", "merge_sha_1", "orchestrator"]).ok

      let rNoInspect = evalStrandLua(client, strandLua, ["ratify", "task-blink-01", "pubkey_bob", "bob", "audit_tok", "Approved", "0"])
      check not rNoInspect.ok
      check rNoInspect.output.contains("Audit inspection violation")

      let rInsp = evalStrandLua(client, strandLua, ["inspect", "task-blink-01", "head_commit_789"])
      check rInsp.ok
      let inspJson = parseJson(rInsp.output)
      check inspJson["status"].getStr() == "OK"
      check inspJson["id"].getStr() == "task-blink-01"
      check inspJson["inspected_tree_sha"].getStr() == "head_commit_789"
      check client.hGet(testPrefix & "strand:task-blink-01", "inspected_tree_sha") == "head_commit_789"

      discard client.sAdd(testPrefix & "agents", "alice")
      discard client.setEx(testPrefix & "heartbeat:alice", 120, "1")
      let rSelf1 = evalStrandLua(client, strandLua, ["ratify", "task-blink-01", "pubkey_alice", "alice", "audit_tok", "Approved", "0"])
      check not rSelf1.ok
      check rSelf1.output.contains("auditor_pubkey cannot match author_pubkey")

      let rSelf2 = evalStrandLua(client, strandLua, ["ratify", "task-blink-01", "pubkey_diff", "alice", "audit_tok", "Approved", "0"])
      check not rSelf2.ok
      check rSelf2.output.contains("auditor cannot match author")

      let rNoHb = evalStrandLua(client, strandLua, ["ratify", "task-blink-01", "pubkey_bob", "bob", "audit_tok", "Approved", "0"])
      check not rNoHb.ok
      check rNoHb.output.contains("does not hold an active heartbeat lease")

      discard client.setEx(testPrefix & "heartbeat:bob", 120, "1")
      let rBlink = evalStrandLua(client, strandLua, ["ratify", "task-blink-01", "pubkey_bob", "bob", "audit_tok", "Approved", "30"])
      check not rBlink.ok
      check rBlink.output.contains("Anti-blink temporal floor violation")

      client.setk(testPrefix & "mock_time_offset", "35")
      let rRat = evalStrandLua(client, strandLua, ["ratify", "task-blink-01", "pubkey_bob", "bob", "audit_token_verified", "Thoroughly tested", "30"])
      check rRat.ok
      check parseJson(rRat.output)["state"].getStr() == "RATIFIED"

      let rWeave = evalStrandLua(client, strandLua, ["weave", "task-blink-01", "merge_sha_final", "orchestrator"])
      check rWeave.ok
      check parseJson(rWeave.output)["state"].getStr() == "WOVEN"

      # 3. reject & resubmit + list & get
      check evalStrandLua(client, strandLua, ["create", "task-rej-01", "rhizo", "/path", "strand/rej-01", "main", "c1", "alice", "pk_a"]).ok
      check evalStrandLua(client, strandLua, ["submit", "task-rej-01", "tok1", "alice", "pk_a"]).ok
      let rRej = evalStrandLua(client, strandLua, ["reject", "task-rej-01", "pk_c", "charlie", "Missing negative controls"])
      check rRej.ok
      check parseJson(rRej.output)["state"].getStr() == "REJECTED"
      check client.sismember(testPrefix & "strands:state:rejected", "task-rej-01") == 1

      let rResub = evalStrandLua(client, strandLua, ["submit", "task-rej-01", "tok2", "alice", "pk_a", "head_v2"])
      check rResub.ok
      check parseJson(rResub.output)["state"].getStr() == "SUBMITTED"

      let rGet = evalStrandLua(client, strandLua, ["get", "task-rej-01"])
      check rGet.ok
      check parseJson(rGet.output)["strand"]["id"].getStr() == "task-rej-01"
      let rListSub = evalStrandLua(client, strandLua, ["list", "submitted"])
      check rListSub.ok
      check parseJson(rListSub.output)["count"].getInt() == 1

      # 4. Multi-key Redis Cluster hash tag slot affinity across Lua scripts
      check readFile(rhizoRepoRoot / "scripts" / "claim.lua").contains("queue:{")
      check readFile(rhizoRepoRoot / "scripts" / "claim.lua").contains("leases:{")
      check readFile(rhizoRepoRoot / "scripts" / "floor.lua").contains("floor:{")
      check readFile(rhizoRepoRoot / "scripts" / "ballot.lua").contains("ballot:{")
      check readFile(rhizoRepoRoot / "scripts" / "workflow.lua").contains("workflow:{")
      check readFile(rhizoRepoRoot / "scripts" / "blackboard.lua").contains("blackboard:{")

  test "scripts/strand.lua cross-prefix vine:strand:<id> mirroring and cluster/test prefix isolation":
    sandbox:
      allow(redisPluginInstance)
      let strandLua = readFile(rhizoRepoRoot / "scripts" / "strand.lua")
      var client = openRedisClient(testRedisUrl)
      defer: (try: client.close() except CatchableError: discard)

      let pidSuffix = $getCurrentProcessId()
      let mirrorPrefix = "mirror_rhizo_ns_" & pidSuffix & ":"
      let mirrorId = "task-mirror-ut-" & pidSuffix
      let mirrorProj = "rhizo_mirror_ut_" & pidSuffix
      let mirrorPath = "/tmp/rhizo_mirror_ut_" & pidSuffix

      let clusterPrefix = "{team}:rhizo:"
      let clusterId = "task-cluster-ut-" & pidSuffix
      let clusterProj = "rhizo_cluster_ut_" & pidSuffix
      let clusterPath = "/tmp/rhizo_cluster_ut_" & pidSuffix

      let isolatedPrefix = "test_isolated_ns:"
      let isoId = "task-iso-ut-" & pidSuffix
      let isoProj = "rhizo_iso_ut_" & pidSuffix
      let isoPath = "/tmp/rhizo_iso_ut_" & pidSuffix

      try:
        check not client.exists("vine:strand:" & mirrorId)
        check not client.exists("vine:strand:" & clusterId)
        check not client.exists("vine:strand:" & isoId)

        # 1. Positive control: non-test_, non-{tag} prefix mirrors create -> submit -> inspect -> ratify -> weave to vine:*
        let rCreate = evalStrandLuaWithPrefix(client, strandLua, mirrorPrefix, [
          "create", mirrorId, mirrorProj, mirrorPath, "strand/" & mirrorId,
          "main", "base_sha_mirror", "alice", "pk_alice", "orch_mirror", "/canonical/rhizo"
        ])
        check rCreate.ok
        let cJson = parseJson(rCreate.output)
        check cJson["status"].getStr() == "OK"
        check cJson["state"].getStr() == "PROVISIONED"
        check client.hGet("vine:strand:" & mirrorId, "state") == "PROVISIONED"
        check client.hGet("vine:strand:" & mirrorId, "project") == mirrorProj
        check client.hGet("vine:strand:" & mirrorId, "strand_path") == mirrorPath
        check client.sismember("vine:strands", mirrorId) == 1
        check client.sismember("vine:strands:state:provisioned", mirrorId) == 1
        check client.sismember("vine:strands:project:" & mirrorProj, mirrorId) == 1
        check client.hGet("vine:strands:by_path", mirrorPath) == mirrorId

        let rSub = evalStrandLuaWithPrefix(client, strandLua, mirrorPrefix, [
          "submit", mirrorId, "gate_tok_mirror", "alice", "pk_alice", "tree_sha_mirror", "head_sha_mirror"
        ])
        check rSub.ok
        check parseJson(rSub.output)["state"].getStr() == "SUBMITTED"
        check client.hGet("vine:strand:" & mirrorId, "state") == "SUBMITTED"
        check client.hGet("vine:strand:" & mirrorId, "status") == "READY_FOR_AUDIT"
        check client.hGet("vine:strand:" & mirrorId, "gate_token") == "gate_tok_mirror"
        check client.hGet("vine:strand:" & mirrorId, "merge_tree_sha") == "tree_sha_mirror"
        check client.sismember("vine:strands:state:provisioned", mirrorId) == 0
        check client.sismember("vine:strands:state:submitted", mirrorId) == 1

        let rInsp = evalStrandLuaWithPrefix(client, strandLua, mirrorPrefix, ["inspect", mirrorId, "tree_sha_mirror"])
        check rInsp.ok
        check client.hGet("vine:strand:" & mirrorId, "inspected_tree_sha") == "tree_sha_mirror"

        discard client.sAdd(mirrorPrefix & "agents", "bob")
        discard client.setEx(mirrorPrefix & "heartbeat:bob", 120, "1")
        let rRat = evalStrandLuaWithPrefix(client, strandLua, mirrorPrefix, [
          "ratify", mirrorId, "pk_bob", "bob", "audit_tok_mirror", "Verified mirrored strand", "0"
        ])
        check rRat.ok
        check parseJson(rRat.output)["state"].getStr() == "RATIFIED"
        check client.hGet("vine:strand:" & mirrorId, "state") == "RATIFIED"
        check client.hGet("vine:strand:" & mirrorId, "status") == "AUDIT_RATIFIED"
        check client.hGet("vine:strand:" & mirrorId, "auditor") == "bob"
        check client.hGet("vine:strand:" & mirrorId, "audit_token") == "audit_tok_mirror"
        check client.sismember("vine:strands:state:submitted", mirrorId) == 0
        check client.sismember("vine:strands:state:ratified", mirrorId) == 1

        let rWeave = evalStrandLuaWithPrefix(client, strandLua, mirrorPrefix, [
          "weave", mirrorId, "merge_sha_mirror", "orch_mirror"
        ])
        check rWeave.ok
        check parseJson(rWeave.output)["state"].getStr() == "WOVEN"
        check client.hGet("vine:strand:" & mirrorId, "state") == "WOVEN"
        check client.hGet("vine:strand:" & mirrorId, "status") == "WOVEN"
        check client.hGet("vine:strand:" & mirrorId, "merge_commit") == "merge_sha_mirror"
        check client.sismember("vine:strands:state:ratified", mirrorId) == 0
        check client.sismember("vine:strands:state:woven", mirrorId) == 1
        check client.sismember("vine:strands", mirrorId) == 1
        check client.sismember("vine:strands:project:" & mirrorProj, mirrorId) == 1
        check client.hGet("vine:strands:by_path", mirrorPath) == redisNil

        # 2. Negative control: Redis Cluster {tag} prefix MUST NOT cross-prefix mirror to vine:*
        check evalStrandLuaWithPrefix(client, strandLua, clusterPrefix, [
          "create", clusterId, clusterProj, clusterPath, "strand/" & clusterId,
          "main", "base_cl", "alice", "pk_a", "orch_c", "/canonical/rhizo"
        ]).ok
        check evalStrandLuaWithPrefix(client, strandLua, clusterPrefix, [
          "submit", clusterId, "gate_cl", "alice", "pk_a", "tree_cl", "head_cl"
        ]).ok
        check evalStrandLuaWithPrefix(client, strandLua, clusterPrefix, ["inspect", clusterId, "tree_cl"]).ok
        discard client.sAdd(clusterPrefix & "agents", "bob")
        discard client.setEx(clusterPrefix & "heartbeat:bob", 120, "1")
        check evalStrandLuaWithPrefix(client, strandLua, clusterPrefix, [
          "ratify", clusterId, "pk_bob", "bob", "audit_cl", "Cluster local only", "0"
        ]).ok
        check client.hGet(clusterPrefix & "strand:" & clusterId, "state") == "RATIFIED"
        check client.sismember(clusterPrefix & "strands", clusterId) == 1
        check not client.exists("vine:strand:" & clusterId)
        check client.sismember("vine:strands", clusterId) == 0
        check client.sismember("vine:strands:state:provisioned", clusterId) == 0
        check client.sismember("vine:strands:state:submitted", clusterId) == 0
        check client.sismember("vine:strands:state:ratified", clusterId) == 0
        check client.sismember("vine:strands:project:" & clusterProj, clusterId) == 0

        # 3. Negative control: test_* prefix MUST NOT cross-prefix mirror to vine:*
        check evalStrandLuaWithPrefix(client, strandLua, isolatedPrefix, [
          "create", isoId, isoProj, isoPath, "strand/" & isoId,
          "main", "base_iso", "alice", "pk_a", "orch_i", "/canonical/rhizo"
        ]).ok
        check evalStrandLuaWithPrefix(client, strandLua, isolatedPrefix, [
          "submit", isoId, "gate_iso", "alice", "pk_a", "tree_iso", "head_iso"
        ]).ok
        check client.hGet(isolatedPrefix & "strand:" & isoId, "state") == "SUBMITTED"
        check client.sismember(isolatedPrefix & "strands", isoId) == 1
        check not client.exists("vine:strand:" & isoId)
        check client.sismember("vine:strands", isoId) == 0
        check client.sismember("vine:strands:state:provisioned", isoId) == 0
        check client.sismember("vine:strands:state:submitted", isoId) == 0
        check client.sismember("vine:strands:project:" & isoProj, isoId) == 0
      finally:
        cleanupMirroredVineStrand(client, mirrorId, mirrorProj, mirrorPath)
        cleanupMirroredVineStrand(client, clusterId, clusterProj, clusterPath)
        cleanupMirroredVineStrand(client, isoId, isoProj, isoPath)
        cleanupRedisPrefix(testRedisUrl, mirrorPrefix)
        cleanupRedisPrefix(testRedisUrl, clusterPrefix)
        cleanupRedisPrefix(testRedisUrl, isolatedPrefix)

  test "scripts/strand.lua extended contract metadata, ownership disjointness, epic seal, and doStrand staticRead round-trip":
    sandbox:
      allow(redisPluginInstance)
      var client = openRedisClient(testRedisUrl)
      defer: (try: client.close() except CatchableError: discard)

      let cfg = RhizoConfig(redisUrl: testRedisUrl, prefix: testPrefix, project: "rhizo")

      # 1. Extended 18-arg create (owned_paths, sealed_paths, build_command) round-trip via doStrand (staticRead)
      let rC1 = callDoStrand(cfg, "create", [
        "task-contract-01", "rhizo", "/workspaces/rhizo/task-contract-01/rhizo",
        "strand/task-contract-01", "main", "base_111", "alice", "pk_alice", "rhizo-orch",
        "/canonical/rhizo", "mac-ut", "git-worktree", "epic/unify", "base_111", "rhizo-orch",
        """["src/api/**","tests/api_test.nim"]""", """["src/contracts/interface.nim"]""", "nimble test"
      ])
      check rC1.ok
      let c1 = parseJson(rC1.output)
      check c1["status"].getStr() == "OK"
      check c1["id"].getStr() == "task-contract-01"
      check c1["state"].getStr() == "PROVISIONED"
      check c1["parent_branch"].getStr() == "epic/unify"
      let expectedOwned = %*["src/api/**", "tests/api_test.nim"]
      let expectedSealed = %*["src/contracts/interface.nim"]
      check parseJson(c1["owned_paths"].getStr()) == expectedOwned
      check parseJson(c1["sealed_paths"].getStr()) == expectedSealed
      check c1["build_command"].getStr() == "nimble test"

      let rG1 = callDoStrand(cfg, "get", ["task-contract-01"])
      check rG1.ok
      let g1 = parseJson(rG1.output)["strand"]
      check g1["id"].getStr() == "task-contract-01"
      check parseJson(g1["owned_paths"].getStr()) == expectedOwned
      check parseJson(g1["sealed_paths"].getStr()) == expectedSealed
      check g1["build_command"].getStr() == "nimble test"
      check g1["parent_branch"].getStr() == "epic/unify"
      check g1["intended_merge_base"].getStr() == "base_111"
      check g1["machine_id"].getStr() == "mac-ut"

      let rList = callDoStrand(cfg, "list", ["provisioned", "rhizo"])
      check rList.ok
      let listJson = parseJson(rList.output)
      check listJson["status"].getStr() == "OK"
      check listJson["count"].getInt() == 1
      check listJson["strands"][0]["id"].getStr() == "task-contract-01"
      check parseJson(listJson["strands"][0]["owned_paths"].getStr()) == expectedOwned
      check parseJson(listJson["strands"][0]["sealed_paths"].getStr()) == expectedSealed
      check listJson["strands"][0]["build_command"].getStr() == "nimble test"

      # 2. Sibling ownership overlap rejection + escaping path negative control + disjoint / cross-epic positive controls
      let rOverlap = callDoStrand(cfg, "create", [
        "task-contract-overlap", "rhizo", "/workspaces/rhizo/task-contract-overlap/rhizo",
        "strand/task-contract-overlap", "main", "base_111", "bob", "pk_bob", "rhizo-orch",
        "/canonical/rhizo", "mac-ut", "git-worktree", "epic/unify", "base_111", "rhizo-orch",
        """["src/api/v2/handler.nim"]""", "[]", "nimble test"
      ])
      check not rOverlap.ok
      check rOverlap.output.contains("Ownership overlap on parent_branch 'epic/unify' with active strand 'task-contract-01'")
      check not client.exists(testPrefix & "strand:task-contract-overlap")

      let rEscape = callDoStrand(cfg, "create", [
        "task-contract-escape", "rhizo", "/workspaces/rhizo/task-contract-escape/rhizo",
        "strand/task-contract-escape", "main", "base_111", "bob", "pk_bob", "rhizo-orch",
        "/canonical/rhizo", "mac-ut", "git-worktree", "epic/unify", "base_111", "rhizo-orch",
        """["../outside.nim"]""", "[]", ""
      ])
      check not rEscape.ok
      check rEscape.output.contains("Invalid or escaping path pattern")

      let rDisjoint = callDoStrand(cfg, "create", [
        "task-contract-02", "rhizo", "/workspaces/rhizo/task-contract-02/rhizo",
        "strand/task-contract-02", "main", "base_111", "bob", "pk_bob", "rhizo-orch",
        "/canonical/rhizo", "mac-ut", "git-worktree", "epic/unify", "base_111", "rhizo-orch",
        """["src/cli/**"]""", "[]", "nimble check"
      ])
      check rDisjoint.ok
      check parseJson(rDisjoint.output)["state"].getStr() == "PROVISIONED"

      let rOtherEpic = callDoStrand(cfg, "create", [
        "task-contract-other-epic", "rhizo", "/workspaces/rhizo/task-contract-other-epic/rhizo",
        "strand/task-contract-other-epic", "main", "base_111", "carol", "pk_carol", "rhizo-orch",
        "/canonical/rhizo", "mac-ut", "git-worktree", "epic/other", "base_111", "rhizo-orch",
        """["src/api/**"]""", "[]", ""
      ])
      check rOtherEpic.ok
      check parseJson(rOtherEpic.output)["state"].getStr() == "PROVISIONED"

      # 3. seal_epic, get_epic_seal, mark_epic_pending, and sync_base via doStrand
      let rMissingSeal = callDoStrand(cfg, "get_epic_seal", ["rhizo", "epic/unify"])
      check rMissingSeal.ok
      let missingJson = parseJson(rMissingSeal.output)
      check missingJson["status"].getStr() == "NOT_FOUND"
      check missingJson["project"].getStr() == "rhizo"
      check missingJson["epic"].getStr() == "epic/unify"

      let rSeal1 = callDoStrand(cfg, "seal_epic", [
        "rhizo", "epic/unify", """{"src/contracts/interface.nim":"sha256_v1"}""",
        """["src/contracts/interface.nim"]""", "task-contract-01", "0"
      ])
      check rSeal1.ok
      let s1 = parseJson(rSeal1.output)
      check s1["status"].getStr() == "OK"
      check s1["project"].getStr() == "rhizo"
      check s1["epic"].getStr() == "epic/unify"
      check s1["sealed_hashes"]["src/contracts/interface.nim"].getStr() == "sha256_v1"
      check s1["sealed_paths"].len == 1
      check s1["sealed_paths"][0].getStr() == "src/contracts/interface.nim"
      check s1["needs_full_gate"].getStr() == "0"
      check s1["sealed_by_strand"].getStr() == "task-contract-01"

      let rSeal2 = callDoStrand(cfg, "seal_epic", [
        "rhizo", "epic/unify", """{"src/contracts/types.nim":"sha256_v2"}""",
        """["src/contracts/interface.nim","src/contracts/types.nim"]""", "task-contract-02", "0"
      ])
      check rSeal2.ok
      let rGetSeal = callDoStrand(cfg, "get_epic_seal", ["rhizo", "epic/unify"])
      check rGetSeal.ok
      let gs = parseJson(rGetSeal.output)
      check gs["status"].getStr() == "OK"
      check gs["sealed_hashes"].len == 2
      check gs["sealed_hashes"]["src/contracts/interface.nim"].getStr() == "sha256_v1"
      check gs["sealed_hashes"]["src/contracts/types.nim"].getStr() == "sha256_v2"
      check gs["sealed_paths"].len == 2
      check gs["sealed_paths"][0].getStr() == "src/contracts/interface.nim"
      check gs["sealed_paths"][1].getStr() == "src/contracts/types.nim"
      check gs["sealed_by_strand"].getStr() == "task-contract-02"

      let rBadSeal = callDoStrand(cfg, "seal_epic", ["rhizo", "epic/unify", "{not-json", "[]"])
      check not rBadSeal.ok
      check rBadSeal.output.contains("Invalid hashes_json")

      let rMark1 = callDoStrand(cfg, "mark_epic_pending", ["rhizo", "epic/unify", "1", "contract-updated"])
      check rMark1.ok
      check parseJson(rMark1.output)["needs_full_gate"].getStr() == "1"
      check parseJson(callDoStrand(cfg, "get_epic_seal", ["rhizo", "epic/unify"]).output)["needs_full_gate"].getStr() == "1"

      let rMark0 = callDoStrand(cfg, "mark_epic_pending", ["rhizo", "epic/unify", "0", "gate-cleared"])
      check rMark0.ok
      check parseJson(rMark0.output)["needs_full_gate"].getStr() == "0"
      check parseJson(callDoStrand(cfg, "get_epic_seal", ["rhizo", "epic/unify"]).output)["needs_full_gate"].getStr() == "0"

      let rSync = callDoStrand(cfg, "sync_base", ["task-contract-02", "commit_synced_222", "merge_base_222", "SYNCED"])
      check rSync.ok
      let syncJson = parseJson(rSync.output)
      check syncJson["status"].getStr() == "OK"
      check syncJson["base_commit"].getStr() == "commit_synced_222"
      check syncJson["intended_merge_base"].getStr() == "merge_base_222"
      let gSynced = parseJson(callDoStrand(cfg, "get", ["task-contract-02"]).output)["strand"]
      check gSynced["state"].getStr() == "SYNCED"
      check gSynced["base_commit"].getStr() == "commit_synced_222"
      check gSynced["intended_merge_base"].getStr() == "merge_base_222"
      check client.sismember(testPrefix & "strands:state:synced", "task-contract-02") == 1
      check client.sismember(testPrefix & "strands:state:provisioned", "task-contract-02") == 0

      let rSyncMissing = callDoStrand(cfg, "sync_base", ["task-missing-99", "c_000"])
      check not rSyncMissing.ok
      check rSyncMissing.output.contains("does not exist")

      # WOVEN negative control for sync_base: updates base_commit without reverting WOVEN state
      check callDoStrand(cfg, "submit", ["task-contract-02", "gate_c2", "bob", "pk_bob", "tree_c2", "head_c2"]).ok
      check callDoStrand(cfg, "inspect", ["task-contract-02", "tree_c2"]).ok
      discard client.sAdd(testPrefix & "agents", "dave")
      discard client.setEx(testPrefix & "heartbeat:dave", 120, "1")
      check callDoStrand(cfg, "ratify", ["task-contract-02", "pk_dave", "dave", "audit_c2", "Verified", "0"]).ok
      check callDoStrand(cfg, "weave", ["task-contract-02", "merge_c2", "rhizo-orch"]).ok
      check callDoStrand(cfg, "sync_base", ["task-contract-02", "commit_post_weave", "merge_base_post_weave", "SYNCED"]).ok
      let gWoven = parseJson(callDoStrand(cfg, "get", ["task-contract-02"]).output)["strand"]
      check gWoven["state"].getStr() == "WOVEN"
      check gWoven["base_commit"].getStr() == "commit_post_weave"
      check gWoven["intended_merge_base"].getStr() == "merge_base_post_weave"

suite "Rhizo Task Claim Strand Provisioning Suite":

  setup:
    cleanupRedisPrefix(testRedisUrl, testPrefix)

  teardown:
    try: setCurrentDir(initialWorkingDir) except CatchableError: discard
    cleanupRedisPrefix(testRedisUrl, testPrefix)

  test "mock vine success with spaces, --strand override, --no-vine, and failure rollback":
    sandbox:
      allow(redisPluginInstance)
      allow(nfos.osprocPluginInstance)
      let tmpDir = nextTmpDir("claim_strand")
      let binDir = tmpDir / "bin"
      let homeDir = tmpDir / "home"
      let customWs = tmpDir / "custom spaces workspace" / "task-101" / "proj"
      let explicitDir = tmpDir / "explicit_dir"
      createDir(binDir)
      createDir(homeDir)
      createDir(customWs)
      createDir(explicitDir)

      let saved = saveAndInitCoordEnv(homeDir, "strand_proj")
      let origPath = getEnv("PATH", "")
      putEnv("PATH", binDir & $PathSep & origPath)
      defer:
        putEnv("PATH", origPath)
        restoreCoordEnv(saved)
        try: setCurrentDir(initialWorkingDir) except CatchableError: discard
        try: removeDir(tmpDir) except CatchableError: discard

      proc writeMockVine(mode: string, customPath: string = "") =
        when defined(windows):
          let escapedPath = customPath.replace("\\", "\\\\")
          var script = "@echo off\r\n"
          if mode == "success":
            script.add("if \"%~1\"==\"new\" (\r\n  echo {\"status\":\"created\",\"task_id\":\"%~2\",\"strand_path\":\"" & escapedPath & "\"}\r\n  exit /b 0\r\n)\r\nexit /b 1\r\n")
          elif mode == "fail":
            script.add("echo Fatal: workspace allocation failed 1>&2\r\nexit /b 1\r\n")
          elif mode == "invalid_json":
            script.add("echo Not JSON at all\r\nexit /b 0\r\n")
          elif mode == "missing_path":
            script.add("echo {\"status\":\"created\"}\r\nexit /b 0\r\n")
          elif mode == "ghost_path":
            script.add("echo {\"status\":\"created\",\"strand_path\":\"" & escapedPath & "\"}\r\nexit /b 0\r\n")
          writeFile(binDir / "vine.cmd", script)
          writeFile(binDir / "vine.bat", script)
        else:
          let vineExe = binDir / "vine"
          var script = "#!/bin/sh\n"
          if mode == "success":
            script.add("if [ \"$1\" = \"new\" ]; then\n  printf '{\"status\":\"created\",\"task_id\":\"%s\",\"strand_path\":\"%s\"}\\n' \"$2\" \"" & customPath & "\"\n  exit 0\nfi\nexit 1\n")
          elif mode == "fail":
            script.add("echo \"Fatal: workspace allocation failed\" >&2\nexit 1\n")
          elif mode == "invalid_json":
            script.add("echo \"Not JSON at all\"\nexit 0\n")
          elif mode == "missing_path":
            script.add("echo '{\"status\":\"created\"}'\nexit 0\n")
          elif mode == "ghost_path":
            script.add("printf '{\"status\":\"created\",\"strand_path\":\"%s\"}\\n' \"" & customPath & "\"\nexit 0\n")
          writeFile(vineExe, script)
          setFilePermissions(vineExe, {fpUserRead, fpUserWrite, fpUserExec})

      setCurrentDir(tmpDir)

      # 1. Mock vine success with spaces in path
      writeMockVine("success", customWs)
      putEnv("RHIZO_AGENT_NAME", "test-worker-1")
      check runRhizoInProcess(["task", "create", "task-101", "--title", "Strand Space Test"]).code == 0
      let rClaim1 = runRhizoInProcess(["task", "claim", "task-101", "--lease", "600"])
      check rClaim1.code == 0
      check rClaim1.outStr.contains(customWs.lastPathPart)
      check rClaim1.errStr.contains("[VINE] Provisioned isolated strand:")
      let g1 = parseJson(runRhizoInProcess(["task", "get", "task-101", "--json"]).outStr.strip())
      check g1["state"].getStr() == "IN_PROGRESS"
      check g1["owner"].getStr() == "test-worker-1"
      check g1["strand_path"].getStr() == expandFilename(customWs)

      # 2. Explicit --strand valid & non-existent negative control
      putEnv("RHIZO_AGENT_NAME", "test-worker-2")
      check runRhizoInProcess(["task", "create", "task-102", "--title", "Override Test"]).code == 0
      check runRhizoInProcess(["task", "claim", "task-102", "--strand", explicitDir]).code == 0
      check parseJson(runRhizoInProcess(["task", "get", "task-102", "--json"]).outStr.strip())["strand_path"].getStr() == expandFilename(explicitDir)

      check runRhizoInProcess(["task", "create", "task-103", "--title", "Bad Strand"]).code == 0
      let rBad = runRhizoInProcess(["task", "claim", "task-103", "--strand", tmpDir / "does_not_exist"])
      check rBad.code != 0
      check rBad.errStr.contains("Specified strand path does not exist on disk")

      # 3. --no-vine
      putEnv("RHIZO_AGENT_NAME", "test-worker-3")
      check runRhizoInProcess(["task", "create", "task-104", "--title", "No Vine"]).code == 0
      let rNoVine = runRhizoInProcess(["task", "claim", "task-104", "--no-vine"])
      check rNoVine.code == 0
      check rNoVine.outStr.contains("CLAIMED task 'task-104' for worker 'test-worker-3'")
      check parseJson(runRhizoInProcess(["task", "get", "task-104", "--json"]).outStr.strip())["strand_path"].getStr() == ""

      # 4. Failure modes leave task QUEUED and unowned
      putEnv("RHIZO_AGENT_NAME", "test-worker-4")
      check runRhizoInProcess(["task", "create", "task-105", "--title", "Fail Test"]).code == 0

      writeMockVine("fail")
      let rFail1 = runRhizoInProcess(["task", "claim", "task-105"])
      check rFail1.code != 0
      check rFail1.errStr.contains("Fatal: workspace allocation failed")
      let gFail = parseJson(runRhizoInProcess(["task", "get", "task-105", "--json"]).outStr.strip())
      check gFail["state"].getStr() == "QUEUED"
      check gFail["owner"].getStr() == ""

      writeMockVine("invalid_json")
      let rFail2 = runRhizoInProcess(["task", "claim", "task-105"])
      check rFail2.code != 0
      check rFail2.errStr.contains("Failed to parse Vine output as JSON")

      writeMockVine("missing_path")
      let rFail3 = runRhizoInProcess(["task", "claim", "task-105"])
      check rFail3.code != 0
      check rFail3.errStr.contains("Vine output missing valid 'strand_path'")

      writeMockVine("ghost_path", tmpDir / "ghost_strand")
      let rFail4 = runRhizoInProcess(["task", "claim", "task-105"])
      check rFail4.code != 0
      check rFail4.errStr.contains("Provisioned strand path does not exist on disk")

suite "Rhizo Coordination Invariants, WISM, Watchdog & Role Separation Suite":

  setup:
    cleanupRedisPrefix(testRedisUrl, testPrefix)

  teardown:
    try: setCurrentDir(initialWorkingDir) except CatchableError: discard
    cleanupRedisPrefix(testRedisUrl, testPrefix)

  test "detachment guard, distributed lock fencing, WISM DAG, ruling ledger, reminders, watchdog, and role separation":
    sandbox:
      allow(redisPluginInstance)
      allow(nfos.osprocPluginInstance)
      let tmpHome = nextTmpDir("coord_home")
      let saved = saveAndInitCoordEnv(tmpHome, "coord_project")
      defer:
        restoreCoordEnv(saved)
        try: removeDir(tmpHome) except CatchableError: discard

      var client = openRedisClient(testRedisUrl)
      defer: (try: client.close() except CatchableError: discard)

      # 1. Supervision detachment regular-file stdout guard + --force negative control
      when defined(posix):
        let rDetach = runRhizoInProcessFileStdout(["listen", "detached_worker", "2"])
        check rDetach.code != 0
        check rDetach.errStr.contains("Unsupervised detachment detected")
        check rDetach.errStr.contains("breaks supervisor")
        check runRhizoInProcess(["open", "detached_worker", "worker"]).code == 0
        putEnv("RHIZO_AGENT_NAME", "tester")
        check runRhizoInProcess(["send", "--to", "detached_worker", "--from", "tester", "--subject", "init", "--body", "ok"]).code == 0
        check runRhizoInProcessFileStdout(["listen", "detached_worker", "1", "--force"]).code == 0
        delEnv("RHIZO_AGENT_NAME")

      # 2. Distributed lock mutual exclusion, unauthorized unlock, TTL, and monotonic --fencing
      check runRhizoInProcess(["lock"]).errStr.contains("Error: Missing lock name.")
      check runRhizoInProcess(["unlock"]).errStr.contains("Error: Missing lock name.")
      let rL1 = runRhizoInProcess(["--agent-name=agent_lock_owner", "lock", "deploy_mutex_test", "10"])
      check rL1.code == 0
      check rL1.outStr.contains("LOCKED coord_project:deploy_mutex_test by agent_lock_owner")
      check client.ttl(testPrefix & "lock:{coord_project:deploy_mutex_test}") in 7..10

      let rConflict = runRhizoInProcess(["--agent-name=intruder_agent", "lock", "deploy_mutex_test", "10"])
      check rConflict.code == 1
      check rConflict.errStr.contains("already held")
      check runRhizoInProcess(["--agent-name=intruder_agent", "unlock", "deploy_mutex_test"]).code == 1
      check runRhizoInProcess(["--agent-name=agent_lock_owner", "unlock", "deploy_mutex_test"]).code == 0

      let tok1 = parseInt(runRhizoInProcess(["--agent-name=agent_lock_owner", "lock", "deploy_mutex_test", "10", "--fencing", "--raw"]).outStr.strip())
      check runRhizoInProcess(["--agent-name=agent_lock_owner", "unlock", "deploy_mutex_test"]).code == 0
      let tok2 = parseInt(runRhizoInProcess(["--agent-name=agent_lock_owner", "lock", "deploy_mutex_test", "10", "--fencing", "--raw"]).outStr.strip())
      check runRhizoInProcess(["--agent-name=agent_lock_owner", "unlock", "deploy_mutex_test"]).code == 0
      check tok2 == tok1 + 1

      # 3. Scatter reply correlation
      check runRhizoInProcess(["open", "scatter_w1", "team"]).code == 0
      let rSc = runRhizoInProcess([
        "reply", "--to", "lead", "--reply-to", "sc_99999_lead_1234",
        "--from", "scatter_w1", "--subject", "Re: Status", "--body", "Report 100% complete"
      ])
      check rSc.code == 0
      check client.rPop(testPrefix & "inbox:scatter:sc_99999_lead_1234").contains("Report 100% complete")

      # 4. Single-active-lease invariant + WISM DAG dependency unblocking
      check runRhizoInProcess(["task", "create", "wism-task-1", "--title", "Parent Foundation"]).code == 0
      check runRhizoInProcess(["task", "create", "wism-task-2", "--title", "Child Dependent", "--depends-on", "wism-task-1"]).code == 0
      check parseJson(runRhizoInProcess(["task", "get", "wism-task-2", "--json"]).outStr.strip())["state"].getStr() == "BLOCKED"

      let rBlockedClaim = runRhizoInProcess(["task", "claim", "wism-task-2", "--worker", "wism-child", "--no-vine"])
      check rBlockedClaim.code != 0
      check rBlockedClaim.errStr.contains("BLOCKED by incomplete dependencies")

      check runRhizoInProcess(["task", "claim", "wism-task-1", "--worker", "wism-parent", "--lease", "60", "--no-vine"]).code == 0
      check runRhizoInProcess(["task", "create", "wism-extra", "--title", "Extra"]).code == 0
      let rMultiLease = runRhizoInProcess(["task", "claim", "wism-extra", "--worker", "wism-parent", "--no-vine"])
      check rMultiLease.code != 0
      check rMultiLease.errStr.contains("already holds active lease")

      check runRhizoInProcess(["task", "yield", "wism-task-1", "--worker", "wism-parent", "--reason", "handoff"]).code == 0
      check runRhizoInProcess(["task", "claim", "wism-task-1", "--worker", "wism-parent", "--lease", "60", "--no-vine"]).code == 0
      check runRhizoInProcess(["task", "complete", "wism-task-1", "--worker", "wism-parent"]).code == 0

      check runRhizoInProcess(["task", "claim", "wism-task-1", "--worker", "wism-parent", "--no-vine"]).errStr.contains("already COMPLETED")
      check parseJson(runRhizoInProcess(["task", "get", "wism-task-2", "--json"]).outStr.strip())["state"].getStr() == "QUEUED"

      check runRhizoInProcess(["task", "claim", "wism-task-2", "--worker", "wism-child", "--lease", "60", "--no-vine"]).code == 0
      check parseJson(runRhizoInProcess(["task", "current", "wism-child", "--json"]).outStr.strip())["state"].getStr() == "IN_PROGRESS"
      check runRhizoInProcess(["task", "progress", "wism-task-2", "Implemented tests", "--worker", "wism-child"]).code == 0
      check runRhizoInProcess(["task", "gate-report", "wism-task-2", "--gate-token", "GATE-OK-SHA-999", "--worker", "wism-child"]).code == 0
      check parseJson(runRhizoInProcess(["task", "get", "wism-task-2", "--json"]).outStr.strip())["state"].getStr() == "READY_TO_WEAVE"
      check runRhizoInProcess(["task", "complete", "wism-task-2", "--worker", "wism-child"]).code == 0
      check runRhizoInProcess(["task", "current", "wism-child", "--json"]).outStr.strip() == "{}"

      # 5. Operator ruling ledger + audit trail + reminders
      check runRhizoInProcess(["decision", "propose", "dec-arch-01", "--title", "Enable Rift Strands", "--by", "architect"]).code == 0
      let rDec1 = runRhizoInProcess(["decision", "verify", "dec-arch-01"])
      check rDec1.code == 1
      check rDec1.outStr.strip() == "PROPOSED"
      check runRhizoInProcess(["decision", "approve", "dec-arch-01", "--note", "Approved"]).code == 0
      let rDec2 = runRhizoInProcess(["decision", "verify", "dec-arch-01"])
      check rDec2.code == 0
      check rDec2.outStr.strip() == "APPROVED"

      let auditOut = runRhizoInProcess(["audit", "list", "--json"]).outStr
      check auditOut.contains("task.create")
      check auditOut.contains("decision.propose")
      check auditOut.contains("decision.approve")

      let remJson = parseJson(runRhizoInProcess([
        "remind", "add", "Must use vine strands", "--priority", "CRITICAL", "--cadence", "15m", "--ttl", "2h", "--by", "operator"
      ]).outStr.strip())
      check remJson["status"].getStr() == "OK"
      let remId = remJson["id"].getStr()
      let rListRem = parseJson(runRhizoInProcess(["remind", "list", "--for", "worker_alpha", "--json"]).outStr.strip())
      check rListRem["total"].getInt() == 1
      check rListRem["reminders"][0]["due_for_target"].getBool() == true
      check runRhizoInProcess(["remind", "ack", remId, "--agent", "worker_alpha"]).code == 0
      check runRhizoInProcess(["remind", "dismiss", remId]).code == 0
      check parseJson(runRhizoInProcess(["remind", "list", "--json"]).outStr.strip())["total"].getInt() == 0

      # 6. Watchdog liveness states & stepped backoff streaks
      let wdAgent = "watchdog-agent-1"
      let rWdIdle = runRhizoInProcess(["watchdog", "check", "--agent", wdAgent, "--json"])
      check rWdIdle.code == 0
      check parseJson(rWdIdle.outStr.strip())["substatus"].getStr() == "IDLE"

      check runRhizoInProcess(["send", "--to", wdAgent, "--subject", "Wake", "--body", "Work", "--from", "sender-1"]).code == 0
      let rWdUnread = runRhizoInProcess(["watchdog", "check", "--agent", wdAgent, "--json"])
      check rWdUnread.code == 2
      check parseJson(rWdUnread.outStr.strip())["substatus"].getStr() == "UNREAD_MESSAGES"
      check runRhizoInProcess(["drain", "1", wdAgent, "--json"]).code == 0

      check runRhizoInProcess(["enqueue", "render_queue", "--subject", "Frame", "--body", "{\"id\":\"t-100\"}"]).code == 0
      let rWdRearm = runRhizoInProcess(["watchdog", "check", "--agent", wdAgent, "--json"])
      check rWdRearm.code == 2
      check parseJson(rWdRearm.outStr.strip())["substatus"].getStr() == "REARM_LISTENER"
      discard client.del(@[testPrefix & "queue:render_queue", testPrefix & "queue:{render_queue}"])

      check runRhizoInProcess(["watchdog", "check", "--agent", wdAgent, "--expect-listening", "--json"]).code == 2

      discard client.setEx(testPrefix & "listener:" & wdAgent, 60, $(%*{"pid": getCurrentProcessId(), "host": "127.0.0.1", "started": getTime().toUnix()}))
      for (streakIdx, expectedCadence) in [(1, 1800), (2, 3600), (3, 7200)]:
        let rOk = runRhizoInProcess(["watchdog", "check", "--agent", wdAgent, "--json"])
        check rOk.code == 0
        let jOk = parseJson(rOk.outStr.strip())
        check jOk["streak"].getInt() == streakIdx
        check jOk["recommended_cadence"].getInt() == expectedCadence
      let rMax = runRhizoInProcess(["watchdog", "check", "--agent", wdAgent, "--json"])
      check parseJson(rMax.outStr.strip())["substatus"].getStr() == "MAX_STREAK_REACHED"
      check runRhizoInProcess(["watchdog", "reset", "--agent", wdAgent, "--json"]).code == 0

      # 7. Fail-fast identity, strict integer validation, unknown flags (exit 2), aliases & role-as-id separation
      check runRhizoInProcess(["open"]).code == 1
      check runRhizoInProcess(["listen"]).code == 1
      check runRhizoInProcess(["close"]).code == 1
      check runRhizoInProcess(["session", "register", "dummy"]).code == 1
      check runRhizoInProcess(["send", "--bogus-flag-xyz"]).code == 2
      check runRhizoInProcess(["open", "--bogus-flag-xyz"]).code == 2
      check runRhizoInProcess(["task", "claim", "t-1", "--bogus-flag-xyz"]).code == 2

      check runRhizoInProcess(["lock", "test_lock", "not_a_number"]).code == 1
      check runRhizoInProcess(["claim", "test_q", "--lease", "bad_lease"]).code == 1
      check runRhizoInProcess(["scatter", "--targets", "a", "--subject", "s", "--body", "b", "--quorum", "bad_quorum"]).code == 1
      check runRhizoInProcess(["sub", "test_chan", "bad_timeout"]).code == 1

      for badRole in ["architect", "anynng-architect", "myproj-orchestrator", "extrudel-auditor"]:
        let rRole = runRhizoInProcess(["open", badRole])
        check rRole.code == 1
        check rRole.errStr.contains("ERR_ROLE_AS_ID")

      check runRhizoInProcess(["open", "architect", "--allow-role-id"]).code == 0
      putEnv("RHIZO_ALLOW_ROLE_IDS", "1")
      check runRhizoInProcess(["open", "anynng-architect"]).code == 0
      delEnv("RHIZO_ALLOW_ROLE_IDS")

      check runRhizoInProcess(["open", "u-rec-1", "worker"]).code == 0
      check runRhizoInProcess(["open", "u-snd-1", "--role", "architect"]).code == 0
      check runRhizoInProcess(["open", "--id", "u-id-1", "--role", "verifier"]).code == 0
      check client.hGet(testPrefix & "agent:u-snd-1", "role") == "architect"
      check client.hGet(testPrefix & "agent:u-id-1", "role") == "verifier"

      let rAlias = runRhizoInProcess([
        "send", "--recipient", "u-rec-1", "--sender", "u-snd-1",
        "--title", "AliasSubject", "--message", "AliasBody", "--json"
      ])
      check rAlias.code == 0
      check runRhizoInProcess(["drain", "u-rec-1", "--json"]).outStr.contains("AliasBody")

      try: setCurrentDir(initialWorkingDir) except CatchableError: discard
      try: removeDir(testTmpRoot) except CatchableError: discard
