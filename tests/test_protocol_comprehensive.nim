# /Users/eek/Development/rhizo/tests/test_protocol_comprehensive.nim
# Consolidated in-process Nim test suite for Core Protocol, Multicast/Broadcast,
# Messaging Banners, Cross-Project Tenancy, Session Pubkey, Hooks, Agy Ear, Audit Tickets, and Routing CLI.

import tripwire
import tripwire/plugins/osproc as nfos
import tripwire/plugins/httpclient as hf
import ./plugins/redis_tripwire
import std/[os, osproc, strutils, json, options, times, net, asyncdispatch, asyncnet, unittest]
import config, capabilities, redis, guide, routing, session_crypto, journal, rhizo
import ./test_helpers

let initialWorkingDir = getCurrentDir()
let testTmpRoot = getTempDir() / ("rhizo_proto_comp_" & $getCurrentProcessId())
let testRedisUrl = getEnv("RHIZO_REDIS_URL", "redis://127.0.0.1:6379")
let testPrefix = "test_rhizo_proto_" & $getCurrentProcessId() & ":"
var suiteCounter = 0

removeDir(testTmpRoot)
createDir(testTmpRoot)

proc nextTmpDir(name: string): string =
  inc suiteCounter
  result = testTmpRoot / (name & "_" & $suiteCounter)
  removeDir(result)
  createDir(result)

proc saveAndInitProtoEnv(fakeHome: string, projectName: string = "test_project", secretVal: string = ""): seq[tuple[k, v: string, present: bool]] =
  let keys = [
    "HOME", "USERPROFILE", "XDG_CONFIG_HOME", "APPDATA",
    "RHIZO_REDIS_URL", "RHIZO_VALKEY_URL", "REDIS_URL",
    "RHIZO_PREFIX", "RHIZO_REDIS_PREFIX", "RHIZO_PROJECT",
    "RHIZO_CONFIG", "RHIZO_PROFILE", "RHIZO_SECRET", "RHIZO_SECRET_FILE",
    "RHIZO_ENCRYPT", "RHIZO_CLUSTER", "RHIZO_ALLOW_DRIFT",
    "RHIZO_AGENT_NAME", "RHIZO_AGENT_ID", "RHIZO_SESSION_ID",
    "ANTIGRAVITY_CONVERSATION_ID", "ANTIGRAVITY_AGENTAPI_EXE",
    "RHIZO_SUPPRESS_ACK_WAKE"
  ]
  for k in keys:
    result.add((k, getEnv(k, ""), existsEnv(k)))
    if k notin ["RHIZO_EAR_DISABLED", "RHIZO_TEST"]:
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
  if secretVal.len > 0:
    putEnv("RHIZO_SECRET", secretVal)
  try: setCurrentDir(fakeHome) except CatchableError: discard

proc restoreProtoEnv(saved: seq[tuple[k, v: string, present: bool]]) =
  try: setCurrentDir(initialWorkingDir) except CatchableError: discard
  for item in saved:
    if item.present: putEnv(item.k, item.v)
    else: delEnv(item.k)

proc sha256HexLower(data: string): string =
  computeSha256(data)

suite "Rhizo Core Messaging, Directory, Tags, Reply & Encryption Suite":

  setup:
    cleanupRedisPrefix(testRedisUrl, testPrefix)

  teardown:
    try: setCurrentDir(initialWorkingDir) except CatchableError: discard
    cleanupRedisPrefix(testRedisUrl, testPrefix)

  test "agent registration, who directory filtering, tag management, and close":
    sandbox:
      allow(redisPluginInstance)
      allow(nfos.osprocPluginInstance)
      let tmpHome = nextTmpDir("proto_dir")
      let saved = saveAndInitProtoEnv(tmpHome, "test_project")
      defer:
        restoreProtoEnv(saved)
        try: removeDir(tmpHome) except CatchableError: discard

      check runRhizoInProcess(["open", "nim_test_bot", "backend,worker"]).code == 0

      let rWhoTxt = runRhizoInProcess(["who", "*"])
      check rWhoTxt.code == 0
      check rWhoTxt.outStr.contains("nim_test_bot")
      check rWhoTxt.outStr.contains("ACTIVE")

      let rWhoJson = runRhizoInProcess(["who", "*", "--json"])
      check rWhoJson.code == 0
      let agents = parseJson(rWhoJson.outStr.strip())
      check agents.kind == JArray
      var foundBot = false
      for a in agents:
        if a{"agent"}.getStr("") == "nim_test_bot" or a{"name"}.getStr("") == "nim_test_bot":
          foundBot = true
          check a["status"].getStr() == "ACTIVE"
          check a["state"].getStr() == "IDLE"
      check foundBot

      let rTagFilter = runRhizoInProcess(["who", "backend", "--json"])
      check rTagFilter.code == 0
      check rTagFilter.outStr.contains("nim_test_bot")

      let rMiss = runRhizoInProcess(["who", "nonexistent_tag_xyz", "--json"])
      check rMiss.code == 0
      check not rMiss.outStr.contains("nim_test_bot")

      # Tag mutations + unregistered rejection
      check runRhizoInProcess(["tag", "add", "nim,systems", "nim_test_bot"]).code == 0
      check runRhizoInProcess(["who", "systems", "--json"]).outStr.contains("nim_test_bot")
      check runRhizoInProcess(["tag", "remove", "systems", "nim_test_bot"]).code == 0
      check not runRhizoInProcess(["who", "systems", "--json"]).outStr.contains("nim_test_bot")
      check runRhizoInProcess(["tag", "add", "x", "unregistered_ghost_bot"]).code != 0

      check runRhizoInProcess(["close", "nim_test_bot"]).code == 0

  test "events:monitor pubsub receives structured JSON for agent register, status, and unregister":
    sandbox:
      allow(redisPluginInstance)
      allow(nfos.osprocPluginInstance)
      let tmpHome = nextTmpDir("proto_monitor")
      let saved = saveAndInitProtoEnv(tmpHome, "test_project")
      defer:
        restoreProtoEnv(saved)
        try: removeDir(tmpHome) except CatchableError: discard

      let parsed = parseRedisUrl(testRedisUrl)
      let subClient = waitFor openAsync(parsed.host, parsed.port.Port)
      defer:
        try: waitFor subClient.close() except CatchableError: discard
      if parsed.password.len > 0:
        waitFor subClient.auth(parsed.password)
      if parsed.db != 0:
        discard waitFor subClient.select(parsed.db)

      let monitorChan = testPrefix & "events:monitor"
      waitFor subClient.subscribe(monitorChan)

      proc readMonitorEvent(): JsonNode =
        let msgFut = subClient.nextMessage()
        var waited = 0
        while not msgFut.finished and waited < 2000:
          poll(50)
          waited += 50
        if not msgFut.finished:
          return newJNull()
        let msg = msgFut.read()
        if msg.channel != monitorChan:
          return newJNull()
        parseJson(msg.message)

      check runRhizoInProcess(["open", "mon_bot", "worker"]).code == 0
      check readMonitorEvent() == %*{"domain": "agent", "action": "register", "agent": "mon_bot"}

      check runRhizoInProcess(["status", "busy", "Running tests", "mon_bot"]).code == 0
      check readMonitorEvent() == %*{"domain": "agent", "action": "status", "agent": "mon_bot", "state": "busy"}

      # Failed tag mutation must not publish to events:monitor before unregister
      check runRhizoInProcess(["tag", "add", "x", "unregistered_mon_ghost"]).code != 0

      check runRhizoInProcess(["close", "mon_bot"]).code == 0
      check readMonitorEvent() == %*{"domain": "agent", "action": "unregister", "agent": "mon_bot"}

  test "point-to-point send, reply threading, multicast @tag, broadcast, and ping-pong":
    sandbox:
      allow(redisPluginInstance)
      allow(nfos.osprocPluginInstance)
      let tmpHome = nextTmpDir("proto_msg")
      let saved = saveAndInitProtoEnv(tmpHome, "test_project")
      defer:
        restoreProtoEnv(saved)
        try: removeDir(tmpHome) except CatchableError: discard

      check runRhizoInProcess(["open", "alice", "lead"]).code == 0
      check runRhizoInProcess(["open", "bob", "worker,nim"]).code == 0
      check runRhizoInProcess(["open", "carol", "worker,qa"]).code == 0

      # Direct send + listen + reply threading
      let rSend = runRhizoInProcess(["send", "--to", "bob", "--from", "alice", "--type", "task", "--subject", "Compute Product", "--body", "Compute 15 * 15"])
      check rSend.code == 0

      let rCheckInbox = runRhizoInProcess(["check-inbox", "bob"])
      check rCheckInbox.code == 0
      check rCheckInbox.outStr.strip() == "1"

      # Peek inbox without draining
      let rPeek = runRhizoInProcess(["inbox", "bob", "--peek", "--json"])
      check rPeek.code == 0
      let peekArr = parseJson(rPeek.outStr.strip())
      check peekArr.len == 1
      let msgId = peekArr[0]["id"].getStr()

      let rListenBob = runRhizoInProcess(["listen", "bob", "--timeout", "2"])
      check rListenBob.code == 0
      var bobMsgJson: JsonNode = nil
      for line in rListenBob.outStr.splitLines():
        if line.strip().startsWith("{"):
          bobMsgJson = parseJson(line.strip())
          break
      check bobMsgJson != nil
      check bobMsgJson["subject"].getStr() == "Compute Product"
      check bobMsgJson["body"].getStr() == "Compute 15 * 15"
      check bobMsgJson["type"].getStr() == "task"
      check bobMsgJson["sig"].getStr().len == 64

      let rReply = runRhizoInProcess(["reply", "--to", "alice", "--from", "bob", "--reply-to", msgId, "--subject", "Re: Compute Product", "--body", "Result is 225"])
      check rReply.code == 0

      let rDrainAlice = runRhizoInProcess(["drain", "alice", "--format", "json"])
      check rDrainAlice.code == 0
      let aliceMsgs = parseJson(rDrainAlice.outStr.strip())
      check aliceMsgs.len == 1
      check aliceMsgs[0]["reply_to"].getStr() == msgId
      check aliceMsgs[0]["body"].getStr() == "Result is 225"

      # Multicast --tags worker
      check runRhizoInProcess(["broadcast", "--tags", "worker", "--from", "alice", "--subject", "Multi", "--body", "Hello workers"]).code == 0
      check runRhizoInProcess(["drain", "bob", "--format", "json"]).outStr.contains("Hello workers")
      check runRhizoInProcess(["drain", "carol", "--format", "json"]).outStr.contains("Hello workers")

      # Broadcast
      check runRhizoInProcess(["broadcast", "--from", "alice", "--subject", "Cluster Notice", "--body", "All hands"]).code == 0
      check runRhizoInProcess(["drain", "bob", "--format", "json"]).outStr.contains("All hands")
      check runRhizoInProcess(["drain", "carol", "--format", "json"]).outStr.contains("All hands")

  test "firewall drops forged HMAC, corrupt AES ciphertext, and non-JSON payloads; E2EE roundtrips cleanly":
    sandbox:
      allow(redisPluginInstance)
      allow(nfos.osprocPluginInstance)
      let tmpHome = nextTmpDir("proto_sec")
      let saved = saveAndInitProtoEnv(tmpHome, "test_project")
      defer:
        restoreProtoEnv(saved)
        try: removeDir(tmpHome) except CatchableError: discard

      check runRhizoInProcess(["open", "sec_bot", "worker"]).code == 0
      let rSec = runRhizoInProcess(["get-secret"])
      check rSec.code == 0
      let secret = rSec.outStr.strip()
      check secret.len == 64

      var client = openRedisClient(testRedisUrl)
      defer: (try: client.close() except CatchableError: discard)

      # 1. Forged HMAC dropped
      let forged = $(%*{
        "id": "forged_01", "from": "attacker", "to": "sec_bot", "type": "task",
        "tags": ["test_project"], "subject": "Attack", "body": "INJECT",
        "timestamp": "2026-09-19T00:00:00Z", "sig": "0".repeat(64), "encrypted": false
      })
      discard client.lPush(testPrefix & "inbox:sec_bot", forged)
      let rForged = runRhizoInProcess(["listen", "sec_bot", "--timeout", "1"])
      check rForged.code == 0
      check rForged.outStr.strip() == ""
      check rForged.errStr.contains("Dropping unauthenticated/tampered message")

      # 2. Corrupted encrypted payload with valid HMAC dropped
      let badCipher = "NOT_VALID_BASE64_AES_CIPHERTEXT"
      let canon = "msg_corrupt_1|sender|sec_bot|task|Corrupt|" & badCipher & "|2026-09-19T00:00:00Z"
      let sig = computeHmacSha256(secret, canon)
      let corruptPayload = $(%*{
        "id": "msg_corrupt_1", "from": "sender", "to": "sec_bot", "type": "task",
        "tags": ["test_project"], "subject": "Corrupt", "body": badCipher,
        "timestamp": "2026-09-19T00:00:00Z", "sig": sig, "encrypted": true
      })
      discard client.lPush(testPrefix & "inbox:sec_bot", corruptPayload)
      let rCorr = runRhizoInProcess(["listen", "sec_bot", "--timeout", "1"])
      check rCorr.code == 0
      check rCorr.outStr.strip() == ""
      check rCorr.errStr.contains("Dropping corrupted/undecryptable message")
      check client.lLen(testPrefix & "inbox:sec_bot") == 0

      # 3. Non-JSON garbage dropped
      discard client.lPush(testPrefix & "inbox:sec_bot", "NOT JSON {{{ GARBAGE")
      let rNonJson = runRhizoInProcess(["listen", "sec_bot", "--timeout", "1"])
      check rNonJson.code == 0
      check rNonJson.outStr.strip() == ""

      # 4. E2EE roundtrip keeps ciphertext opaque in Redis and decrypts cleanly on listen
      putEnv("RHIZO_ENCRYPT", "1")
      let secretBody = "TopSecret_Payload_12345_!@#$"
      check runRhizoInProcess(["send", "--to", "sec_bot", "--from", "sec_bot", "--subject", "Encrypted", "--body", secretBody]).code == 0
      let rawRedis = client.lIndex(testPrefix & "inbox:sec_bot", 0)
      check not rawRedis.contains(secretBody)
      check parseJson(rawRedis)["encrypted"].getBool() == true

      let rE2E = runRhizoInProcess(["listen", "sec_bot", "--timeout", "2"])
      check rE2E.code == 0
      check parseJson(rE2E.outStr.strip())["body"].getStr() == secretBody

      # Argument validation negative controls
      check runRhizoInProcess(["send", "--to", "nobody"]).code == 1
      check runRhizoInProcess(["send", "--subject", "Task", "--body", "Details"]).code == 1
      check runRhizoInProcess(["broadcast"]).code == 1
      check runRhizoInProcess(["reply", "--subject", "Re", "--body", "Done"]).code == 1
      check runRhizoInProcess(["reply", "--to", "alice", "--subject", "Re"]).code == 1

suite "Rhizo Message Banners, Cross-Machine Safety, Tenancy & Zero-Disk JSON Suite":

  setup:
    cleanupRedisPrefix(testRedisUrl, testPrefix)

  teardown:
    try: setCurrentDir(initialWorkingDir) except CatchableError: discard
    cleanupRedisPrefix(testRedisUrl, testPrefix)

  test "banner bifurcation, remote PID safety, cross-project task gate, and zero on-disk JSON":
    sandbox:
      allow(redisPluginInstance)
      allow(nfos.osprocPluginInstance)
      let tmpHome = nextTmpDir("msg_banners")
      let saved = saveAndInitProtoEnv(tmpHome, "test_project")
      defer:
        restoreProtoEnv(saved)
        try: removeDir(tmpHome) except CatchableError: discard

      check runRhizoInProcess(["open", "alice", "worker"]).code == 0
      check runRhizoInProcess(["open", "bob", "worker"]).code == 0

      # 1. Default send -> conversational coordination banner
      check runRhizoInProcess(["send", "--to", "bob", "--from", "alice", "--subject", "Status Query", "--body", "Sync?"]).code == 0
      let r1 = runRhizoInProcess(["listen", "bob", "2"])
      check r1.code == 0
      check r1.errStr.contains("CONVERSATIONAL COORDINATION")
      check not r1.errStr.contains("IMMEDIATE AUTONOMOUS ACTION REQUIRED")
      check r1.errStr.contains("Do NOT run 'rhizo task claim'")

      # 2. send --task -> autonomous action banner
      check runRhizoInProcess(["send", "--to", "bob", "--from", "alice", "--task", "--subject", "TASK: Build", "--body", "Build telemetry"]).code == 0
      let r2 = runRhizoInProcess(["listen", "bob", "2"])
      check r2.code == 0
      check r2.errStr.contains("IMMEDIATE AUTONOMOUS ACTION REQUIRED")
      check r2.errStr.contains("AUTONOMOUS WORKER MANDATE")

      # 3. broadcast -> cluster awareness banner
      check runRhizoInProcess(["broadcast", "--from", "alice", "--subject", "AUDIT_RATIFIED: Done", "--body", "Merged"]).code == 0
      let r3 = runRhizoInProcess(["listen", "bob", "2"])
      check r3.code == 0
      check r3.errStr.contains("CLUSTER AWARENESS")
      check not r3.errStr.contains("IMMEDIATE AUTONOMOUS ACTION REQUIRED")

      # 4. Cross-machine listener PID not killed / not STALLED
      var client = openRedisClient(testRedisUrl)
      defer: (try: client.close() except CatchableError: discard)
      check runRhizoInProcess(["open", "charlie", "worker"]).code == 0
      discard client.setEx(testPrefix & "listener:charlie", 300, $(%*{
        "pid": 9999999, "host": "remote-node-02", "machine_id": "remote-machine-uuid-9999", "started": getTime().toUnix()
      }))
      let rProbe = runRhizoInProcess(["probe", "charlie", "--json"])
      check rProbe.code == 0
      check parseJson(rProbe.outStr.strip()){"status"}.getStr("") != "STALLED"

      # 5. Cross-project task tenancy gate
      putEnv("RHIZO_PROJECT", "alpha_project")
      check runRhizoInProcess(["open", "alpha_worker", "worker"]).code == 0
      putEnv("RHIZO_PROJECT", "beta_project")
      check runRhizoInProcess(["open", "beta_worker", "worker"]).code == 0
      putEnv("RHIZO_PROJECT", "alpha_project")
      let rDenied = runRhizoInProcess(["send", "--to", "beta_worker", "--from", "alpha_worker", "--type", "task", "--subject", "Cross", "--body", "Go"])
      check rDenied.code != 0
      check rDenied.errStr.contains("Cross-project task assignment denied")
      let rAllowed = runRhizoInProcess(["send", "--to", "beta_worker", "--from", "alpha_worker", "--type", "task", "--cross-project", "beta_project", "--subject", "Cross", "--body", "Go"])
      check rAllowed.code == 0

      # 6. Zero on-disk JSON artifacts
      putEnv("RHIZO_PROJECT", "test_project")
      let rhizoDir = tmpHome / ".config" / "rhizo"
      check runRhizoInProcess(["open", "worker_x", "worker"]).code == 0
      check not fileExists(rhizoDir / "sessions.json")
      check runRhizoInProcess(["session", "set", "sess_test_123", "worker_x"]).code == 0
      check not fileExists(rhizoDir / "sessions.json")
      check runRhizoInProcess(["session", "list", "--json"]).outStr.contains("sess_test_123")
      check runRhizoInProcess(["task", "create", "task-purge-nim", "--title", "Zero Disk Purge"]).code == 0
      check runRhizoInProcess(["task", "claim", "task-purge-nim", "--worker", "worker_x", "--no-vine"]).code == 0
      check not fileExists(rhizoDir / "current_task_worker_x.json")
      check not fileExists(rhizoDir / "current_task.json")
      check runRhizoInProcess(["task", "complete", "task-purge-nim", "--worker", "worker_x", "--skip-gate"]).code == 0

suite "Rhizo Orchestrator Scoping & Session Pubkey Suite":

  setup:
    cleanupRedisPrefix(testRedisUrl, testPrefix)

  teardown:
    cleanupRedisPrefix(testRedisUrl, testPrefix)

  test "@orchestrator and @lead resolve per-project without leakage; receiver resolves session_pubkey from Redis":
    sandbox:
      allow(redisPluginInstance)
      allow(nfos.osprocPluginInstance)
      let tmpHome = nextTmpDir("tenancy")
      let saved = saveAndInitProtoEnv(tmpHome, "proj_alpha")
      defer:
        restoreProtoEnv(saved)
        try: removeDir(tmpHome) except CatchableError: discard

      var client = openRedisClient(testRedisUrl)
      defer: (try: client.close() except CatchableError: discard)

      putEnv("RHIZO_PROJECT", "proj_alpha")
      check runRhizoInProcess(["open", "alpha_lead", "lead"]).code == 0
      check runRhizoInProcess(["leader", "acquire", "orchestrator:proj_alpha", "--agent", "alpha_lead", "--lease", "300"]).code == 0
      check runRhizoInProcess(["open", "alpha_worker", "worker"]).code == 0

      putEnv("RHIZO_PROJECT", "proj_beta")
      check runRhizoInProcess(["open", "beta_lead", "lead"]).code == 0
      check runRhizoInProcess(["leader", "acquire", "orchestrator:proj_beta", "--agent", "beta_lead", "--lease", "300"]).code == 0
      check runRhizoInProcess(["open", "beta_worker", "worker"]).code == 0

      putEnv("RHIZO_PROJECT", "proj_alpha")
      let rAlpha = runRhizoInProcess(["send", "--to", "@orchestrator", "--from", "alpha_worker", "--subject", "Alpha", "--body", "Done"])
      check rAlpha.code == 0
      check rAlpha.outStr.contains("alpha_lead")
      check parseJson(runRhizoInProcess(["drain", "alpha_lead", "10"]).outStr.strip())[0]["subject"].getStr() == "Alpha"

      putEnv("RHIZO_PROJECT", "proj_omega")
      check runRhizoInProcess(["open", "my_lead", "lead"]).code == 0
      check runRhizoInProcess(["leader", "acquire", "orchestrator:proj_omega", "--agent", "my_lead", "--lease", "300"]).code == 0
      check runRhizoInProcess(["open", "my_worker", "worker"]).code == 0
      let rLead = runRhizoInProcess(["send", "--to", "@lead", "--from", "my_worker", "--subject", "Lead Check", "--body", "Ping"])
      check rLead.code == 0
      check rLead.outStr.contains("my_lead")

      # Missing leader in proj_gamma must NOT leak to alpha_lead/beta_lead
      putEnv("RHIZO_PROJECT", "proj_gamma")
      check runRhizoInProcess(["open", "gamma_worker", "worker"]).code == 0
      let rLeak = runRhizoInProcess(["send", "--to", "@orchestrator", "--from", "gamma_worker", "--subject", "Gamma", "--body", "Leak?"])
      check rLeak.code != 0
      check rLeak.errStr.contains("No active leader found for role @orchestrator in project 'proj_gamma'")
      check client.lLen(testPrefix & "inbox:alpha_lead") == 0

      # Session pubkey binding + omitted wire pubkey verification via Redis
      putEnv("RHIZO_PROJECT", "proj_alpha")
      check runRhizoInProcess(["open", "pub_alice", "worker"]).code == 0
      check runRhizoInProcess(["open", "pub_bob", "worker"]).code == 0
      let pubHex = client.hGet(testPrefix & "agent:pub_alice", "session_pubkey")
      check pubHex.len == 64
      check client.get(testPrefix & "agent:pub_alice:session_pubkey") == pubHex

      let rHb = runRhizoInProcess(["heartbeat", "pub_alice", "--json"])
      check rHb.code == 0
      check parseJson(rHb.outStr.strip())["session_pubkey"].getStr() == pubHex

      check runRhizoInProcess(["send", "--to", "pub_bob", "--from", "pub_alice", "--subject", "Attested", "--body", "Verified"]).code == 0
      var msgNode = parseJson(client.lIndex(testPrefix & "inbox:pub_bob", 0))
      msgNode.delete("session_pubkey")
      client.lSet(testPrefix & "inbox:pub_bob", 0, $msgNode)

      let rListen = runRhizoInProcess(["listen", "pub_bob", "2"])
      check rListen.code == 0
      check not rListen.errStr.contains("WARNING: Message has session_sig but no authoritative public key found")
      for line in rListen.outStr.splitLines():
        if line.strip().startsWith("{"):
          check parseJson(line.strip())["session_verified"].getBool() == true

suite "Rhizo Lifecycle Hooks, Agy Ear, Audit Tickets & Routing CLI Suite":

  setup:
    cleanupRedisPrefix(testRedisUrl, testPrefix)

  teardown:
    try: setCurrentDir(initialWorkingDir) except CatchableError: discard
    cleanupRedisPrefix(testRedisUrl, testPrefix)

  test "hook stop, hook install across harnesses, agy-pre-invocation, agy-post-tool, and agy-stop":
    sandbox:
      allow(redisPluginInstance)
      allow(nfos.osprocPluginInstance)
      let tmpHome = nextTmpDir("hooks_home")
      let projDir = nextTmpDir("hooks_proj")
      let secret = "test-secret-key-32-chars-long!!"
      let saved = saveAndInitProtoEnv(tmpHome, "hooks_proj", secret)
      defer:
        try: setCurrentDir(initialWorkingDir) except CatchableError: discard
        restoreProtoEnv(saved)
        try: removeDir(tmpHome) except CatchableError: discard
        try: removeDir(projDir) except CatchableError: discard

      var client = openRedisClient(testRedisUrl)
      defer: (try: client.close() except CatchableError: discard)

      # 1. Native hook stop
      let agent = "test_native_hook_agent"
      check parseJson(runRhizoInProcess(["hook", "stop", "--agent", agent]).outStr.strip()).len == 0
      check runRhizoInProcess(["open", agent, "test"]).code == 0
      let rDead = runRhizoInProcess(["hook", "stop", "--agent", agent])
      check rDead.code == 0
      let jDead = parseJson(rDead.outStr.strip())
      check jDead["decision"].getStr() == "block"
      check jDead["reason"].getStr().contains("listener is DEAD")

      check runRhizoInProcess(["send", "--from", "sender", "--to", agent, "--subject", "Audit Alert", "--body", "CVE-2026-99"]).code == 0
      let rMsg = runRhizoInProcess(["hook", "stop", "--agent", agent])
      check rMsg.code == 0
      let jMsg = parseJson(rMsg.outStr.strip())
      check jMsg["decision"].getStr() == "block"
      check jMsg["reason"].getStr().contains("Audit Alert")
      check jMsg["reason"].getStr().contains("CVE-2026-99")

      # 2. hook install variants
      setCurrentDir(projDir)
      check runRhizoInProcess(["hook", "install", "--codex", "--agent", agent]).code == 0
      let codexHooks = parseJson(readFile(projDir / ".codex" / "hooks.json"))
      check codexHooks["hooks"]["Stop"][0]["command"].getStr().contains("hook codex-stop --agent " & agent)

      check runRhizoInProcess(["hook", "install", "--opencode"]).code == 0
      check fileExists(tmpHome / ".config" / "opencode" / "plugins" / "rhizo-ear.js")
      check runRhizoInProcess(["hook", "install", "--opencode", "--local"]).code == 0
      check fileExists(projDir / ".opencode" / "plugins" / "rhizo-ear.js")

      check runRhizoInProcess(["hook", "install", "--pi"]).code == 0
      check fileExists(tmpHome / ".pi" / "agent" / "extensions" / "rhizo-ear.ts")
      removeDir(tmpHome / ".pi")
      check runRhizoInProcess(["hook", "install", "--pi", "--global"]).code == 0
      check fileExists(tmpHome / ".pi" / "agent" / "extensions" / "rhizo-ear.ts")
      check readFile(tmpHome / ".pi" / "agent" / "extensions" / "rhizo-ear.ts").contains("parseListenerLine")
      check runRhizoInProcess(["hook", "install", "pi", "--local"]).code == 0
      check fileExists(projDir / ".pi" / "agent" / "extensions" / "rhizo-ear.ts")
      check runRhizoInProcess(["hook", "install", "--harness=opencode", "--local"]).code == 0
      let rBadHarness = runRhizoInProcess(["hook", "install", "--harness=unsupported"])
      check rBadHarness.combined.contains("Error: Unknown harness 'unsupported'")

      check runRhizoInProcess(["hook", "install", "--antigravity", "--local", "--agent", "agy-w"]).code == 0
      let agyHooks = parseJson(readFile(projDir / ".agents" / "hooks.json"))["rhizo"]
      check agyHooks["PreInvocation"][0]["command"].getStr().contains("hook agy-pre-invocation --agent agy-w")
      check agyHooks["PostToolUse"][0]["matcher"].getStr() == "*"
      check agyHooks["Stop"][0]["command"].getStr().contains("hook agy-stop --agent agy-w")

      # 3. agy-pre-invocation
      let preDir = nextTmpDir("pre_inv")
      setCurrentDir(preDir)
      check runRhizoInProcess(["hook", "agy-pre-invocation", "--agent", "pre-a"]).outStr.strip() == "{}"
      writeFile(preDir / ".vine.json", $(%*{"task_id": "task-xyz-123", "strand_path": "/tmp/strand-xyz", "status": "IN_PROGRESS"}))
      let rPre2 = runRhizoInProcess(["hook", "agy-pre-invocation", "--agent", "pre-a"])
      check rPre2.code == 0
      let ephem = parseJson(rPre2.outStr.strip())["injectSteps"][0]["ephemeralMessage"].getStr()
      check ephem.contains("task-xyz-123")
      check ephem.contains("/tmp/strand-xyz")

      # 4. agy-post-tool updates state, activity, last_seen, and active task lease
      let ptAgent = "test-posttool-agent"
      let taskKey = testPrefix & "task:task-agy-lease"
      let agentKey = testPrefix & "agent:" & ptAgent
      discard client.hSet(taskKey, "id", "task-agy-lease")
      discard client.hSet(taskKey, "state", "CLAIMED")
      discard client.hSet(taskKey, "worker", ptAgent)
      discard client.hSet(taskKey, "lease_until", $(getTime().toUnix() + 10))
      discard client.hSet(agentKey, "current_task", "task-agy-lease")
      let ptStdin = $(%*{"toolCall": {"name": "run_command", "arguments": {"CommandLine": "nimble build", "toolSummary": "Build release"}}})
      let rPt = runRhizoInProcess(["hook", "agy-post-tool", "--agent", ptAgent], ptStdin, hasStdin = true)
      check rPt.code == 0
      check rPt.outStr.strip() == "{}"
      check client.hGet(agentKey, "state") == "busy"
      check client.hGet(agentKey, "activity") == "Executing: run_command (Build release)"
      check parseInt(client.hGet(taskKey, "lease_until")) >= getTime().toUnix() + 295

      # 5. agy-stop clean vs unread vs 3-strike thrash valve
      let stopAgent = "test-stop-agent"
      let stopKey = testPrefix & "agent:" & stopAgent
      let stopInbox = testPrefix & "inbox:" & stopAgent
      let thrashKey = testPrefix & "hook_blocks:" & stopAgent
      discard client.hSet(stopKey, "state", "busy")
      discard client.hSet(stopKey, "last_version_notified:rhizo", RhizoVersion)
      check runRhizoInProcess(["hook", "agy-stop", "--agent", stopAgent]).outStr.strip() == "{}"
      check client.hGet(stopKey, "state") == "idle"

      discard client.lPush(stopInbox, $(%*{"id": "m1", "from": "t", "to": stopAgent, "type": "task", "subject": "Work", "body": "Now", "timestamp": "2026-11-09T22:00:00Z"}))
      let rStopUnread = runRhizoInProcess(["hook", "agy-stop", "--agent", stopAgent])
      let jUnread = parseJson(rStopUnread.outStr.strip())
      check jUnread["decision"].getStr() == "continue"
      check jUnread["reason"].getStr().toLowerAscii.contains("unread message")

      discard client.hSet(stopKey, "state", "busy")
      client.setk(thrashKey, "3")
      check runRhizoInProcess(["hook", "agy-stop", "--agent", stopAgent]).outStr.strip() == "{}"
      check client.hGet(stopKey, "state") == "idle"

  test "agy-ear routine ACK suppression, task delivery, woven gate interlock, and per-auditor audit ticket isolation":
    sandbox:
      allow(redisPluginInstance)
      allow(nfos.osprocPluginInstance)
      let tmpHome = nextTmpDir("agy_ear")
      let secret = "test-secret-key-32-chars-long!!"
      let saved = saveAndInitProtoEnv(tmpHome, "ear_proj", secret)
      defer:
        restoreProtoEnv(saved)
        try: removeDir(tmpHome) except CatchableError: discard

      var client = openRedisClient(testRedisUrl)
      defer: (try: client.close() except CatchableError: discard)

      # 1. agy-ear streaming + routine ACK suppression
      let earAgent = "test-ear-worker"
      let convId = "conv-ear-" & $getCurrentProcessId()
      let logFile = tmpHome / "agentapi.log"
      let mockExe = when defined(windows): tmpHome / "agentapi.py" else: tmpHome / "agentapi"
      when defined(windows):
        writeFile(mockExe, "import sys\nwith open(r\"" & logFile & "\", \"a\", encoding=\"utf-8\") as f:\n    f.write(\" \".join(sys.argv[1:]) + \"\\n\")\n")
      else:
        writeFile(mockExe, "#!/bin/sh\necho \"$@\" >> \"" & logFile & "\"\nexit 0\n")
        setFilePermissions(mockExe, {fpUserRead, fpUserWrite, fpUserExec})

      let agKey = testPrefix & "agent:" & earAgent
      discard client.hSet(agKey, "agy_conversation_id", convId)
      discard client.hSet(agKey, "agy_agentapi_exe", mockExe)
      discard client.hSet(agKey, "last_version_notified:rhizo", RhizoVersion)
      discard client.hSet(testPrefix & "sessions", "agy:" & convId, earAgent)

      putEnv("ANTIGRAVITY_CONVERSATION_ID", convId)
      putEnv("ANTIGRAVITY_AGENTAPI_EXE", mockExe)
      putEnv("RHIZO_SUPPRESS_ACK_WAKE", "1")

      let ackCanon = "msg_ack_01|peer|" & earAgent & "|reply|Task Claimed|ACK claimed|2026-11-09T22:00:00Z"
      discard client.lPush(testPrefix & "inbox:" & earAgent, $(%*{
        "id": "msg_ack_01", "from": "peer", "to": earAgent, "type": "reply",
        "subject": "Task Claimed", "body": "ACK claimed", "timestamp": "2026-11-09T22:00:00Z",
        "sig": computeHmacSha256(secret, ackCanon)
      }))
      check runRhizoInProcess(["listen", earAgent, "--agy-ear", "--timeout", "1", "-q"]).code == 0
      check (not fileExists(logFile) or readFile(logFile).len == 0)

      let taskCanon = "msg_task_01|lead|" & earAgent & "|task|Important Directive: Ship|Execute|2026-11-09T22:00:00Z"
      discard client.lPush(testPrefix & "inbox:" & earAgent, $(%*{
        "id": "msg_task_01", "from": "lead", "to": earAgent, "type": "task", "task_id": "task-core-feat",
        "subject": "Important Directive: Ship", "body": "Execute", "timestamp": "2026-11-09T22:00:00Z",
        "sig": computeHmacSha256(secret, taskCanon)
      }))
      check runRhizoInProcess(["listen", earAgent, "--agy-ear", "--timeout", "1", "-q"]).code == 0
      check fileExists(logFile)
      let logged = readFile(logFile)
      check logged.contains("send-message")
      check logged.contains(convId)
      check client.hGet(agKey, "state") == "busy"
      check client.hGet(agKey, "activity").contains("Delivered: Important Directive: Ship")

      # 2. vine WOVEN interlock allows task complete without --skip-gate
      check runRhizoInProcess(["task", "create", "task-woven-gate", "--title", "Woven Test", "--target", earAgent]).code == 0
      check runRhizoInProcess(["task", "claim", "task-woven-gate", "--worker", earAgent, "--no-vine"]).code == 0
      let wKey = testPrefix & "vine:strand:task-woven-gate"
      discard client.hSet(wKey, "task_id", "task-woven-gate")
      discard client.hSet(wKey, "status", "WOVEN")
      discard client.hSet(wKey, "lifecycle_state", "WOVEN")
      let rComp = runRhizoInProcess(["task", "complete", "task-woven-gate"])
      check rComp.code == 0
      check rComp.outStr.contains("COMPLETED")

      # 3. Audit ticket minted on STRAND_SUBMITTED + per-recipient ticket isolation
      let aud = "remocha-auditor"
      let impl = "remocha-implementer"
      let tId = "task-per-aud-hash-" & $getCurrentProcessId()
      let vineKey = "vine:strand:" & tId
      defer: discard client.del(@[vineKey, testPrefix & "strand:" & tId, testPrefix & "vine:strand:" & tId])

      let c1 = "m_aud_1|lead|" & aud & "|event|STRAND_SUBMITTED: " & tId & "|{\"event\":\"STRAND_SUBMITTED\",\"task_id\":\"" & tId & "\"}|2026-11-12T12:00:00Z"
      discard client.lPush(testPrefix & "inbox:" & aud, $(%*{
        "id": "m_aud_1", "from": "lead", "to": aud, "type": "event", "task_id": tId,
        "subject": "STRAND_SUBMITTED: " & tId,
        "body": "{\"event\":\"STRAND_SUBMITTED\",\"task_id\":\"" & tId & "\"}",
        "timestamp": "2026-11-12T12:00:00Z", "sig": computeHmacSha256(secret, c1)
      }))
      let d1 = parseJson(runRhizoInProcess(["drain", "1", aud, "--format", "json"]).outStr.strip())
      let tkt1 = d1["audit_ticket"].getStr()
      let hash1 = d1["audit_ticket_hash"].getStr()
      check tkt1.len == 16
      check sha256HexLower(tkt1) == hash1

      let c2 = "m_impl_2|lead|" & impl & "|event|STRAND_SUBMITTED: " & tId & "|{\"event\":\"STRAND_SUBMITTED\",\"task_id\":\"" & tId & "\"}|2026-11-12T12:00:01Z"
      discard client.lPush(testPrefix & "inbox:" & impl, $(%*{
        "id": "m_impl_2", "from": "lead", "to": impl, "type": "event", "task_id": tId,
        "subject": "STRAND_SUBMITTED: " & tId,
        "body": "{\"event\":\"STRAND_SUBMITTED\",\"task_id\":\"" & tId & "\"}",
        "timestamp": "2026-11-12T12:00:01Z", "sig": computeHmacSha256(secret, c2)
      }))
      let d2 = parseJson(runRhizoInProcess(["drain", "1", impl, "--format", "json"]).outStr.strip())
      let tkt2 = d2["audit_ticket"].getStr()
      let hash2 = d2["audit_ticket_hash"].getStr()
      check tkt2.len == 16
      check tkt1 != tkt2
      check client.hGet(vineKey, "audit_ticket_hash:" & aud) == hash1
      check client.hGet(vineKey, "audit_ticket_hash:" & impl) == hash2
      check client.hGet(vineKey, "audit_ticket_hash") == hash1

  test "route init, route lint, missing routes file, setup --help, and typo suggestion":
    sandbox:
      allow(redisPluginInstance)
      allow(nfos.osprocPluginInstance)
      allow(hf.httpclientPluginInstance)
      let tmpDir = nextTmpDir("routing_cli")
      let saved = saveAndInitProtoEnv(tmpDir, "routing_proj")
      defer:
        try: setCurrentDir(initialWorkingDir) except CatchableError: discard
        restoreProtoEnv(saved)
        try: removeDir(tmpDir) except CatchableError: discard

      setCurrentDir(tmpDir)
      let rInit = runRhizoInProcess(["route", "init"])
      check rInit.code == 0
      check fileExists(tmpDir / "rhizo-routes.yaml")
      let rLint = runRhizoInProcess(["route", "lint"])
      check rLint.code == 0
      check rLint.outStr.contains("Route configuration is valid")

      let rBadFile = runRhizoInProcess(["route", "--routes-file=/nonexistent/routes.yaml", "some task"])
      check rBadFile.code == 1
      check (rBadFile.errStr.toLowerAscii.contains("not found") or rBadFile.errStr.toLowerAscii.contains("missing"))

      let rTypo = runRhizoInProcess(["setup"])
      check rTypo.code == 1
      check rTypo.errStr.contains("Did you mean 'rhizo route setup'?")

      let rSetupHelp = runRhizoInProcess(["route", "setup", "--help"])
      check rSetupHelp.code == 0
      check rSetupHelp.outStr.contains("rhizo route setup")
      check rSetupHelp.outStr.contains("--daemon")

      try: setCurrentDir(initialWorkingDir) except CatchableError: discard

var livenessPortChan: Channel[int]
livenessPortChan.open()

proc runMockAgyLivenessServer(maxRequests: int) {.thread.} =
  var srv = newSocket()
  srv.setSockOpt(OptReuseAddr, true)
  srv.bindAddr(Port(0), "127.0.0.1")
  srv.listen()
  let (_, boundPort) = srv.getLocalAddr()
  livenessPortChan.send(int(boundPort))
  try:
    for _ in 0 ..< maxRequests:
      var client: Socket = nil
      srv.accept(client)
      try:
        var reqHead = ""
        while true:
          let line = client.recvLine()
          if line == "" or line == "\r\n":
            break
          reqHead.add(line & "\n")
        var contentLen = 0
        for hLine in reqHead.splitLines():
          let lower = hLine.toLowerAscii()
          if lower.startsWith("content-length:"):
            try: contentLen = parseInt(hLine.split(':', 1)[1].strip())
            except ValueError: discard
        var reqBody = ""
        if contentLen > 0:
          reqBody = client.recv(contentLen)

        let headLower = reqHead.toLowerAscii()
        let pathOk = reqHead.startsWith("POST /product.v1.ConversationService/GetConversation ")
        let protoOk = "connect-protocol-version: 1" in headLower
        let csrfOk = "x-antigravity-csrf-token: test-csrf" in headLower

        var statusLine = "200 OK"
        var respBody = "{}"
        if not (pathOk and protoOk and csrfOk):
          statusLine = "400 Bad Request"
          respBody = "{\"error\":\"missing_headers_or_path\"}"
        else:
          let parsed = parseJson(reqBody)
          let cid = parsed.getOrDefault("conversationId").getStr("")
          if cid == "conv-alive":
            statusLine = "200 OK"
            respBody = "{\"conversationId\":\"conv-alive\",\"annotations\":{\"archived\":false}}"
          elif cid == "conv-archived":
            statusLine = "200 OK"
            respBody = "{\"conversationId\":\"conv-archived\",\"annotations\":{\"archived\":true}}"
          elif cid == "conv-missing":
            statusLine = "404 Not Found"
            respBody = "{\"code\":\"not_found\",\"message\":\"conversation not found\"}"
          else:
            statusLine = "500 Internal Server Error"
            respBody = "{\"error\":\"internal\"}"

        let httpResp = "HTTP/1.1 " & statusLine & "\r\n" &
                       "Content-Type: application/json\r\n" &
                       "Content-Length: " & $respBody.len & "\r\n" &
                       "Connection: close\r\n\r\n" & respBody
        client.send(httpResp)
      finally:
        try: client.close() except CatchableError: discard
  finally:
    try: srv.close() except CatchableError: discard

suite "Rhizo Router Liveness & Global Journal Audit Trail Suite":

  test "checkAntigravityConversationLiveness handles alive, archived, not_found, 5xx, and refused port; shouldRouterSweepAgent covers all branches":
    sandbox:
      allow(hf.httpclientPluginInstance)
      var thr: Thread[int]
      createThread(thr, runMockAgyLivenessServer, 4)
      let port = livenessPortChan.recv()
      let lsAddr = "127.0.0.1:" & $port

      check checkAntigravityConversationLiveness(lsAddr, "test-csrf", "conv-alive", 2000) == clAlive
      check checkAntigravityConversationLiveness(lsAddr, "test-csrf", "conv-archived", 2000) == clArchived
      check checkAntigravityConversationLiveness(lsAddr, "test-csrf", "conv-missing", 2000) == clNotFound
      check checkAntigravityConversationLiveness(lsAddr, "test-csrf", "conv-err", 2000) == clUnreachable

      joinThread(thr)
      # Closed port -> connection refused -> clUnreachable
      check checkAntigravityConversationLiveness(lsAddr, "test-csrf", "conv-alive", 1000) == clUnreachable
      check checkAntigravityConversationLiveness("", "test-csrf", "conv-alive", 1000) == clUnreachable
      check checkAntigravityConversationLiveness(lsAddr, "test-csrf", "", 1000) == clUnreachable

    # Pure sweep decision helper branches including negative controls
    check shouldRouterSweepAgent(clArchived, 1000, 1005, 86400) == (true, "conversation_archived")
    check shouldRouterSweepAgent(clNotFound, 1000, 1005, 86400) == (true, "conversation_not_found")
    check shouldRouterSweepAgent(clUnreachable, 1000, 1000 + 86401, 86400) == (true, "router_idle_expired")
    # Negative controls: unreachable within TTL, zero lastSeen, and alive even if old
    check shouldRouterSweepAgent(clUnreachable, 1000, 1000 + 86400, 86400) == (false, "")
    check shouldRouterSweepAgent(clUnreachable, 0, 200000, 86400) == (false, "")
    check shouldRouterSweepAgent(clAlive, 1000, 1000 + 999999, 86400) == (false, "")

  test "appendJournalEntry schema, transcript lookup, Redis XADD/PUBLISH, and automatic CLI audit trail":
    sandbox:
      allow(redisPluginInstance)
      allow(nfos.osprocPluginInstance)
      let tmpHome = nextTmpDir("journal_audit")
      let saved = saveAndInitProtoEnv(tmpHome, "journal_proj")
      let prevJournalEnv = getEnv("GARDEN_JOURNAL_PATH", "")
      let hadJournalEnv = existsEnv("GARDEN_JOURNAL_PATH")
      let journalPath = tmpHome / "nested" / "journal.jsonl"
      defer:
        if hadJournalEnv: putEnv("GARDEN_JOURNAL_PATH", prevJournalEnv)
        else: delEnv("GARDEN_JOURNAL_PATH")
        restoreProtoEnv(saved)
        try: removeDir(tmpHome) except CatchableError: discard
        try: removeDir(testTmpRoot) except CatchableError: discard

      # 1. Negative control: without GARDEN_JOURNAL_PATH in test mode, real ~/.local/share/garden/journal.jsonl is untouched
      delEnv("GARDEN_JOURNAL_PATH")
      let defaultPathInFakeHome = tmpHome / ".local" / "share" / "garden" / "journal.jsonl"
      check getJournalPath() == defaultPathInFakeHome
      appendJournalEntry("agent_opened", "rhizo", "journal_proj", agent = "ignored_bot", redisUrl = testRedisUrl, redisPrefix = testPrefix)
      check not fileExists(defaultPathInFakeHome)

      # 2. Explicit GARDEN_JOURNAL_PATH: schema fields, transcript_path derivation, and Redis XADD
      putEnv("GARDEN_JOURNAL_PATH", journalPath)
      check getJournalPath() == journalPath

      let transcriptDir = tmpHome / ".gemini" / "antigravity" / "brain" / "conv-j1" / ".system_generated" / "logs"
      createDir(transcriptDir)
      let transcriptFile = transcriptDir / "transcript.jsonl"
      writeFile(transcriptFile, "{\"turn\":1}\n")

      appendJournalEntry(
        event = "custom_event",
        source = "rhizo",
        project = "journal_proj",
        taskId = "task-j0",
        seedId = "seed-j0",
        agent = "j_helper",
        auditor = "j_aud",
        harness = "antigravity",
        conversationId = "conv-j1",
        summary = "Direct journal test",
        details = %*{"instructions": truncatePreview("x".repeat(600), 500)},
        redisUrl = testRedisUrl,
        redisPrefix = testPrefix
      )
      check fileExists(journalPath)
      let directLines = readFile(journalPath).strip().splitLines()
      check directLines.len == 1
      let j0 = parseJson(directLines[0])
      check j0["ts"].getStr().endsWith("Z")
      check j0["epoch"].getBiggestInt() > 0
      check j0["event"].getStr() == "custom_event"
      check j0["source"].getStr() == "rhizo"
      check j0["project"].getStr() == "journal_proj"
      check j0["task_id"].getStr() == "task-j0"
      check j0["seed_id"].getStr() == "seed-j0"
      check j0["agent"].getStr() == "j_helper"
      check j0["auditor"].getStr() == "j_aud"
      check j0["harness"].getStr() == "antigravity"
      check j0["conversation_id"].getStr() == "conv-j1"
      check j0["transcript_path"].getStr() == transcriptFile
      check j0["summary"].getStr() == "Direct journal test"
      check j0["details"]["instructions"].getStr().len == 500
      check j0["details"]["instructions"].getStr().endsWith("...")

      var rClient = openRedisClient(testRedisUrl)
      defer: (try: rClient.close() except CatchableError: discard)
      check rClient.xlen(testPrefix & "journal") >= 1

      # 3. Automatic CLI audit trail: open, send, reply, task create, close, sweep (dry-run vs real)
      check runRhizoInProcess(["open", "j_alice", "worker"]).code == 0
      check runRhizoInProcess(["open", "j_bob", "worker"]).code == 0

      let longBody = "Instruction: " & "a".repeat(620)
      check runRhizoInProcess([
        "send", "--to", "j_bob", "--from", "j_alice",
        "--subject", "Long Task", "--body", longBody, "--task-id", "task-j1"
      ]).code == 0

      check runRhizoInProcess([
        "reply", "--to", "j_alice", "--from", "j_bob",
        "--subject", "Re: Long Task", "--body", "Completed"
      ]).code == 0

      let longSpec = "Spec: " & "b".repeat(620)
      check runRhizoInProcess([
        "task", "create", "task-j2", "--title", "Queued Job",
        "--spec", longSpec, "--target", "j_bob"
      ]).code == 0

      check runRhizoInProcess(["close", "j_bob"]).code == 0

      # Dry-run sweep must NOT emit agent_swept
      discard rClient.del(@[testPrefix & "heartbeat:j_alice"])
      let lineCountBeforeDrySweep = readFile(journalPath).strip().splitLines().len
      check runRhizoInProcess(["sweep", "--dry-run"]).code == 0
      check readFile(journalPath).strip().splitLines().len == lineCountBeforeDrySweep

      # Real sweep emits agent_swept for j_alice
      check runRhizoInProcess(["sweep"]).code == 0

      let allLines = readFile(journalPath).strip().splitLines()
      var sawOpenedAlice = false
      var sawOpenedBob = false
      var sawSendMsg = false
      var sawReplyMsg = false
      var sawTaskCreateMsg = false
      var sawClosedBob = false
      var sawSweptAlice = false
      for ln in allLines:
        let node = parseJson(ln)
        let ev = node["event"].getStr()
        if ev == "agent_opened" and node["agent"].getStr() == "j_alice":
          sawOpenedAlice = true
        elif ev == "agent_opened" and node["agent"].getStr() == "j_bob":
          sawOpenedBob = true
        elif ev == "message_sent":
          let det = node["details"]
          let instr = det["instructions"].getStr()
          check instr.len <= 500
          if det["subject"].getStr() == "Long Task" and det["task_id"].getStr() == "task-j1":
            check det["from"].getStr() == "j_alice"
            check det["to"].getStr() == "j_bob"
            check det["recipients"].len == 1
            check det["recipients"][0].getStr() == "j_bob"
            check instr.len == 500
            check instr.endsWith("...")
            sawSendMsg = true
          elif det["subject"].getStr() == "Re: Long Task":
            check det["from"].getStr() == "j_bob"
            check det["to"].getStr() == "j_alice"
            sawReplyMsg = true
          elif det["task_id"].getStr() == "task-j2":
            check det["subject"].getStr() == "Queued Job"
            check det["to"].getStr() == "j_bob"
            check instr.len == 500
            check instr.endsWith("...")
            sawTaskCreateMsg = true
        elif ev == "agent_closed" and node["agent"].getStr() == "j_bob":
          sawClosedBob = true
        elif ev == "agent_swept" and node["agent"].getStr() == "j_alice":
          sawSweptAlice = true

      check sawOpenedAlice
      check sawOpenedBob
      check sawSendMsg
      check sawReplyMsg
      check sawTaskCreateMsg
      check sawClosedBob
      check sawSweptAlice

  test "pi-ear continuous listen avoids router_active spin and isolates Pi from Antigravity router":
    sandbox:
      allow(redisPluginInstance)
      allow(nfos.osprocPluginInstance)
      let tmpHome = nextTmpDir("pi_router_home")
      let secret = "test-secret-key-32-chars-long!!"
      let saved = saveAndInitProtoEnv(tmpHome, "pi_router_proj", secret)
      let savedPiSid = getEnv("PI_SESSION_ID", "")
      let savedRhizoSid = getEnv("RHIZO_SESSION_ID", "")
      let savedAgyConv = getEnv("ANTIGRAVITY_CONVERSATION_ID", "")
      defer:
        if savedPiSid.len > 0: putEnv("PI_SESSION_ID", savedPiSid) else: delEnv("PI_SESSION_ID")
        if savedRhizoSid.len > 0: putEnv("RHIZO_SESSION_ID", savedRhizoSid) else: delEnv("RHIZO_SESSION_ID")
        if savedAgyConv.len > 0: putEnv("ANTIGRAVITY_CONVERSATION_ID", savedAgyConv) else: delEnv("ANTIGRAVITY_CONVERSATION_ID")
        try: setCurrentDir(initialWorkingDir) except CatchableError: discard
        restoreProtoEnv(saved)
        try: removeDir(tmpHome) except CatchableError: discard

      var client = openRedisClient(testRedisUrl)
      defer: (try: client.close() except CatchableError: discard)

      let piAgent = "pi_ear_worker"
      let agyAgent = "agy_router_worker"
      let myMid = getMachineId()
      let myHost = getHostNameStr()
      let myPid = getCurrentProcessId()

      # Register Pi agent even when ANTIGRAVITY_CONVERSATION_ID is inherited in the shell
      putEnv("RHIZO_SESSION_ID", "pi:ses_pi_isolated")
      putEnv("ANTIGRAVITY_CONVERSATION_ID", "conv-parent-agy")
      check runRhizoInProcess(["open", piAgent, "pi_router_proj"]).code == 0
      check client.hGet(testPrefix & "agent:" & piAgent, "harness") == "pi"
      let piAgyConv = client.hGet(testPrefix & "agent:" & piAgent, "agy_conversation_id")
      check piAgyConv == redisNil or piAgyConv.len == 0

      # Simulate an active Antigravity host router (stdout=false)
      discard client.setEx(testPrefix & "router:" & myMid, 60, $(%*{
        "pid": myPid,
        "host": myHost,
        "machine_id": myMid,
        "started": getTime().toUnix(),
        "heartbeat": getTime().toUnix(),
        "stdout": false
      }))

      # 1. Negative control: non-continuous listen for an Antigravity agent DOES return router_active
      delEnv("RHIZO_SESSION_ID")
      check runRhizoInProcess(["open", agyAgent, "pi_router_proj"]).code == 0
      let rAgyListen = runRhizoInProcess(["listen", agyAgent, "--quiet"])
      check rAgyListen.code == 0
      let agyOut = parseJson(rAgyListen.outStr.strip())
      check agyOut["status"].getStr() == "router_active"

      # 2. Pi agent with only Antigravity host router (stdout=false) must NOT falsely exit with router_active
      putEnv("RHIZO_SESSION_ID", "pi:ses_pi_isolated")
      delEnv("ANTIGRAVITY_CONVERSATION_ID")
      let rPiNonCont = runRhizoInProcess(["listen", piAgent, "--quiet", "-t", "1"])
      check rPiNonCont.code == 0
      check not rPiNonCont.outStr.contains("router_active")

      # 3. Simulate active pi-ear listener: non-continuous listen returns router_active, while --continuous stays listening
      discard client.setEx(testPrefix & "listener:" & piAgent, 60, $(%*{
        "pid": myPid,
        "host": myHost,
        "machine_id": myMid,
        "started": getTime().toUnix(),
        "mode": "pi-ear"
      }))
      let rPiManual = runRhizoInProcess(["listen", piAgent, "--quiet"])
      check rPiManual.code == 0
      let piManualOut = parseJson(rPiManual.outStr.strip())
      check piManualOut["status"].getStr() == "router_active"

      # --continuous must NOT short-circuit on router_active; it stays listening and delivers messages
      check runRhizoInProcess(["send", "--from", "orch", "--to", piAgent, "--subject", "Pi Ping", "--body", "deliver-in-continuous"]).code == 0
      let rPiCont = runRhizoInProcess(["listen", piAgent, "--continuous", "--quiet", "-t", "1"])
      check rPiCont.code == 0
      check not rPiCont.outStr.contains("router_active")
      let delivered = parseJson(rPiCont.outStr.strip())
      check delivered["subject"].getStr() == "Pi Ping"
      check delivered["body"].getStr() == "deliver-in-continuous"

  test "key_id mismatch diagnostic, legacy envelope fallback, and rhizo secret export/import":
    sandbox:
      allow(redisPluginInstance)
      allow(nfos.osprocPluginInstance)
      let tmpHome = nextTmpDir("rhizo_secret_keyid")
      let secretA = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
      let secretB = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
      let saved = saveAndInitProtoEnv(tmpHome, "secret_proj", secretA)
      defer:
        restoreProtoEnv(saved)
        try: removeDir(tmpHome) except CatchableError: discard

      let kidA = keyIdOf(secretA)
      let kidB = keyIdOf(secretB)
      check kidA.len == 8
      check kidB.len == 8
      check kidA != kidB

      # Mismatched key_id emits actionable diagnostic naming both fingerprints
      let canon = "m1|a|b|msg|subj|body|2026-12-27T00:00:00Z"
      let sigB = computeHmacSha256(secretB, canon)
      let (okMismatch, diagMismatch) = verifyEnvelopeHmac(secretA, canon, sigB, kidB)
      check not okMismatch
      check diagMismatch == "HMAC key mismatch (local key_id " & kidA & " != sender key_id " & kidB & ") — sync cluster secret with 'rhizo secret export' / 'rhizo secret import'"

      # Legacy envelope without key_id fails cleanly without misleading key_id mismatch
      let (okLegacy, diagLegacy) = verifyEnvelopeHmac(secretA, canon, sigB, "")
      check not okLegacy
      check diagLegacy == ""

      # Matching secret succeeds
      let sigA = computeHmacSha256(secretA, canon)
      let (okMatch, diagMatch) = verifyEnvelopeHmac(secretA, canon, sigA, kidA)
      check okMatch
      check diagMatch == ""

      # Test rhizo secret export / import round-trip, validation, and 0600 permissions
      delEnv("RHIZO_SECRET")
      let secretPath = tmpHome / ".config" / "rhizo" / "secret"
      putEnv("RHIZO_SECRET_FILE", secretPath)

      let rImpBad = runRhizoInProcess(["secret", "import", "not-valid-hex"])
      check rImpBad.code != 0

      let rImpShort = runRhizoInProcess(["secret", "import", "abcd1234"])
      check rImpShort.code != 0

      let rImpOk = runRhizoInProcess(["secret", "import", secretB])
      check rImpOk.code == 0
      check rImpOk.outStr.contains(kidB)
      check fileExists(secretPath)
      when not defined(windows):
        let perms = getFilePermissions(secretPath)
        check perms == {fpUserRead, fpUserWrite}

      let rExpRaw = runRhizoInProcess(["secret", "export"])
      check rExpRaw.code == 0
      check rExpRaw.outStr.strip() == secretB

      let rExpJson = runRhizoInProcess(["secret", "export", "--json"])
      check rExpJson.code == 0
      let expObj = parseJson(rExpJson.outStr.strip())
      check expObj["secret"].getStr() == secretB
      check expObj["key_id"].getStr() == kidB

      # Drain emits key_id mismatch diagnostic when envelope signed by different secret
      let agent = "kid_bot"
      check runRhizoInProcess(["open", agent, "secret_proj"]).code == 0
      var client = openRedisClient(testRedisUrl)
      defer: (try: client.close() except CatchableError: discard)
      let fakeEnv = $(%*{
        "id": "msg_kid_mismatch",
        "from": "remote",
        "to": agent,
        "type": "message",
        "subject": "Mismatch",
        "body": "secret mismatch",
        "timestamp": "2026-12-27T00:00:00Z",
        "sig": computeHmacSha256(secretA, "msg_kid_mismatch|remote|" & agent & "|message|Mismatch|secret mismatch|2026-12-27T00:00:00Z"),
        "key_id": kidA
      })
      discard client.rPush(testPrefix & "inbox:" & agent, fakeEnv)
      let rDrain = runRhizoInProcess(["drain", agent, "--json"])
      check rDrain.code == 0
      check rDrain.errStr.contains("HMAC key mismatch (local key_id " & kidB & " != sender key_id " & kidA & ")")

  test "remote Codex wakeup guard omits send_message_to_thread for remote machine_id":
    sandbox:
      allow(redisPluginInstance)
      allow(nfos.osprocPluginInstance)
      let tmpHome = nextTmpDir("rhizo_codex_remote")
      let secret = "cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc"
      let saved = saveAndInitProtoEnv(tmpHome, "codex_guard_proj", secret)
      defer:
        restoreProtoEnv(saved)
        try: removeDir(tmpHome) except CatchableError: discard

      var client = openRedisClient(testRedisUrl)
      defer: (try: client.close() except CatchableError: discard)
      let codexAgent = "codex_peer"
      let myMid = getMachineId()

      check runRhizoInProcess(["open", codexAgent, "codex_guard_proj"]).code == 0
      let sessKey = "codex:thr_remote_guard_1"
      let cfg = resolveFullConfig()
      setRedisSessionMapping(cfg, sessKey, codexAgent, "codex_guard_proj", tmpHome)

      # Local agent emits native_wakeup_required=true and send_message_to_thread
      discard client.hSet(testPrefix & "agent:" & codexAgent, "machine_id", myMid)
      let rLocal = runRhizoInProcess(["send", "--from", "orch", "--to", codexAgent, "--subject", "Local", "--body", "ping", "--json"])
      check rLocal.code == 0
      let localJson = parseJson(rLocal.outStr.strip())
      check localJson.hasKey("native_wakeup_required")
      check localJson["native_wakeup_required"].getBool() == true
      check localJson["wake_tool_call"]["tool"].getStr() == "send_message_to_thread"

      # Remote agent omits wakeup instruction in both send and session resolve
      discard client.hSet(testPrefix & "agent:" & codexAgent, "machine_id", "remote-host-uuid-9999")
      let rRemote = runRhizoInProcess(["send", "--from", "orch", "--to", codexAgent, "--subject", "Remote", "--body", "ping", "--json"])
      check rRemote.code == 0
      let remoteJson = parseJson(rRemote.outStr.strip())
      check not remoteJson.hasKey("native_wakeup_required")
      check not remoteJson.hasKey("wake_tool_call")

      let rSessRemote = runRhizoInProcess(["session", "resolve", codexAgent, "--json"])
      check rSessRemote.code == 0
      let sessJson = parseJson(rSessRemote.outStr.strip())
      check sessJson["native_wakeup_required"].getBool() == false
      check not sessJson.hasKey("wake_tool_call")

      # getRedisTime returns server Unix seconds close to wall clock
      let serverNow = getRedisTime(client)
      check abs(serverNow - getTime().toUnix()) < 60

  test "blackboard key_id embedding, legacy 3-part compatibility, and mismatch diagnostic":
    let secretA = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
    let secretB = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
    let kidA = keyIdOf(secretA)
    let kidB = keyIdOf(secretB)
    let cfg = RhizoConfig(encrypt: true)

    # New 4-part format embeds 8-char key_id and decrypts cleanly with matching key
    let encoded = encodeBlackboardValue("bb-secret-val", secretA, cfg)
    check encoded.startsWith("aes256:" & kidA & ":")
    check decryptBlackboardValue(encoded, secretA, cfg, "room:r, key:k") == "bb-secret-val"

    # Wrong key emits actionable key_id mismatch diagnostic and aborts cleanly
    let bbMismatch = captureIoSplit(proc() =
      try:
        discard decryptBlackboardValue(encoded, secretB, cfg, "room:r, key:k")
        check false
      except CliExitError as e:
        check e.exitCode == 1
    )
    check bbMismatch.errStr.contains("HMAC key mismatch (local key_id " & kidB & " != sender key_id " & kidA & ")")

    # Legacy 3-part format (aes256:<sig>:<cipher>) still decrypts cleanly
    let encParts = encoded.split(":")
    let legacyRaw = "aes256:" & encParts[2] & ":" & encParts[3..^1].join(":")
    check decryptBlackboardValue(legacyRaw, secretA, cfg, "room:r, key:k") == "bb-secret-val"

  test "openAsyncRedisClient enforces TLS handshake on rediss:// and never sends plaintext AUTH":
    sandbox:
      allow(redisPluginInstance)
      let listener = newAsyncSocket(buffered = false)
      defer: (try: listener.close() except CatchableError: discard)
      listener.bindAddr(Port(0), "127.0.0.1")
      listener.listen()
      let (_, boundPort) = listener.getLocalAddr()
      var receivedBytes = ""
      var failedTls = false
      proc runProbe() {.async.} =
        proc runServer(): Future[void] {.async.} =
          let peer = await listener.accept()
          try:
            receivedBytes = await peer.recv(64)
          except CatchableError:
            discard
          finally:
            try: peer.close() except CatchableError: discard
        let srvFut = runServer()
        let tlsUrl = "rediss://acluser:aclpass@127.0.0.1:" & $boundPort.int & "/0"
        try:
          let r = await openAsyncRedisClient(tlsUrl, connectTimeoutMs = -1, readTimeoutMs = -1)
          try: await r.close() except CatchableError: discard
        except CatchableError:
          failedTls = true
        await srvFut
      waitFor runProbe()
      check failedTls
      check not receivedBytes.contains("AUTH")
      check not receivedBytes.contains("acluser")
      check not receivedBytes.contains("aclpass")
      check receivedBytes.len >= 2 and receivedBytes[0] == '\x16' and receivedBytes[1] == '\x03'

  test "register.lua and directory.lua JSON preserve host/machine_id/os/arch/repo_id/capabilities including pipe characters":
    sandbox:
      allow(redisPluginInstance)
      allow(nfos.osprocPluginInstance)
      let tmpHome = nextTmpDir("dir_caps")
      let saved = saveAndInitProtoEnv(tmpHome, "cap_dir_proj")
      defer:
        restoreProtoEnv(saved)
        try: removeDir(tmpHome) except CatchableError: discard

      var client = openRedisClient(testRedisUrl)
      defer: (try: client.close() except CatchableError: discard)

      putEnv("RHIZO_OS", "linux")
      putEnv("RHIZO_ARCH", "amd64")
      putEnv("RHIZO_CAPABILITIES", "cuda,docker")
      check runRhizoInProcess(["open", "cap_worker", "worker", "--cap", "gpu,Docker", "--repo-id", "github.com/org/repo|pipe"]).code == 0
      # Also place a pipe character in activity to verify delimiter safety
      discard client.hSet(testPrefix & "agent:cap_worker", "activity", "build|stage=1|ok")

      let rWho = runRhizoInProcess(["who", "*", "--json"])
      check rWho.code == 0
      let agents = parseJson(rWho.outStr.strip())
      var found = false
      for a in agents:
        if a["agent"].getStr() == "cap_worker":
          found = true
          check a["host"].getStr().len > 0
          check a["machine_id"].getStr().len > 0
          check a["os"].getStr() == "linux"
          check a["arch"].getStr() == "x86_64"
          check a["repo_id"].getStr() == "github.com/org/repo|pipe"
          check a["activity"].getStr() == "build|stage=1|ok"
          check a["capabilities"] == %*["cuda", "docker", "gpu"]
      check found

      # Legacy agent missing os/arch/repo_id/capabilities still renders cleanly
      discard runLuaScript(testRedisUrl, registerLua, registerSha, [testPrefix, "legacy_bare", "worker", "150", "cap_dir_proj", "0"])
      let rWhoText = runRhizoInProcess(["who", "*"])
      check rWhoText.code == 0
      check rWhoText.outStr.contains("cap_worker")
      check rWhoText.outStr.contains("linux/x86_64")
      check rWhoText.outStr.contains("legacy_bare")

  test "affinity queues enforce strict fail-closed matching, ordering, DLQ expiry, lease reclaim, and task.lua gate":
    sandbox:
      allow(redisPluginInstance)
      allow(nfos.osprocPluginInstance)
      let tmpHome = nextTmpDir("affinity_q")
      let saved = saveAndInitProtoEnv(tmpHome, "affinity_proj", "dddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddd")
      defer:
        restoreProtoEnv(saved)
        try: removeDir(tmpHome) except CatchableError: discard

      var client = openRedisClient(testRedisUrl)
      defer: (try: client.close() except CatchableError: discard)

      let qName = "aff_jobs"
      let cfg = resolveFullConfig()

      # Register darwin worker, linux worker (with docker), and legacy bare worker (no os/arch/repo_id/caps)
      discard runLuaScript(testRedisUrl, registerLua, registerSha, [testPrefix, "w_darwin", "worker", "150", "affinity_proj", "0", "mac-box", "mid-mac", "darwin", "arm64", "github.com/org/a", "metal"])
      discard runLuaScript(testRedisUrl, registerLua, registerSha, [testPrefix, "w_linux", "worker", "150", "affinity_proj", "0", "lin-box", "mid-lin", "linux", "x86_64", "github.com/org/a", "docker,gpu"])
      discard runLuaScript(testRedisUrl, registerLua, registerSha, [testPrefix, "w_legacy", "worker", "150", "affinity_proj", "0"])

      # Enqueue: unconstrained task -> queue:{q}, constrained linux task -> queue:{q}:affinity
      let idFree = doEnqueue(cfg, qName, "task", "orch", "Free", "any worker")
      let idLin1 = doEnqueue(cfg, qName, "task", "orch", "Lin1", "first linux", requires = parseAffinitySpec("os=linux,cap=docker"))
      let idLin2 = doEnqueue(cfg, qName, "task", "orch", "Lin2", "second linux", requires = parseAffinitySpec("os=linux"))
      check client.lLen(testPrefix & "queue:{" & qName & "}") == 1
      check client.lLen(testPrefix & "queue:{" & qName & "}:affinity") == 2

      # Legacy worker missing os/caps fails closed and cannot steal affinity tasks
      let rLeg = runRhizoInProcess(["claim", qName, "--worker", "w_legacy", "--timeout", "0"])
      check rLeg.code == 0
      let legObj = parseJson(rLeg.outStr.strip())
      check legObj["id"].getStr() == idFree
      check client.lLen(testPrefix & "queue:{" & qName & "}:affinity") == 2

      # Re-enqueue an unconstrained task; darwin worker skips both linux tasks and claims unconstrained
      let idFree2 = doEnqueue(cfg, qName, "task", "orch", "Free2", "any worker 2")
      let rDar = runRhizoInProcess(["claim", qName, "--worker", "w_darwin", "--timeout", "0"])
      check rDar.code == 0
      check parseJson(rDar.outStr.strip())["id"].getStr() == idFree2
      check client.lLen(testPrefix & "queue:{" & qName & "}:affinity") == 2

      # Linux worker claims oldest affinity task first (idLin1)
      let rLin1 = runRhizoInProcess(["claim", qName, "--worker", "w_linux", "--timeout", "0", "--lease", "10"])
      check rLin1.code == 0
      check parseJson(rLin1.outStr.strip())["id"].getStr() == idLin1

      # Force lease expiry on idLin1 and confirm reclaim returns it to :affinity (not unconstrained queue)
      discard client.zAdd(testPrefix & "leases:{" & qName & "}", 1, idLin1)
      let rLin2 = runRhizoInProcess(["claim", qName, "--worker", "w_linux", "--timeout", "0"])
      check rLin2.code == 0
      let lin2Id = parseJson(rLin2.outStr.strip())["id"].getStr()
      check lin2Id == idLin2
      check client.lLen(testPrefix & "queue:{" & qName & "}") == 0
      check client.lLen(testPrefix & "queue:{" & qName & "}:affinity") == 1

      # Expired affinity task moves to DLQ on scan and clears attempts_key entry
      let expiredId = doEnqueue(cfg, qName, "task", "orch", "DeadLin", "expired", requires = parseAffinitySpec("os=linux"), unmatchedTtl = 1)
      var expNode = parseJson(client.lIndex(testPrefix & "queue:{" & qName & "}:affinity", 0))
      expNode["expires_at"] = %(getTime().toUnix() - 5)
      client.lSet(testPrefix & "queue:{" & qName & "}:affinity", 0, $expNode)
      discard client.hSet(testPrefix & "attempts:{" & qName & "}", expiredId, "2")
      # Oldest item (idLin1) is claimed first; next scan visits and evicts expiredId to DLQ
      let rDrainLin = runRhizoInProcess(["claim", qName, "--worker", "w_linux", "--timeout", "0"])
      check rDrainLin.code == 0
      check parseJson(rDrainLin.outStr.strip())["id"].getStr() == idLin1
      let rExpireScan = runRhizoInProcess(["claim", qName, "--worker", "w_linux", "--timeout", "0"])
      check rExpireScan.code == 0
      check rExpireScan.outStr.strip().len == 0
      check client.lLen(testPrefix & "queue:{" & qName & "}:affinity") == 0
      check client.lLen(testPrefix & "queue:dlq:{" & qName & "}") == 1
      check parseJson(client.lIndex(testPrefix & "queue:dlq:{" & qName & "}", 0))["id"].getStr() == expiredId
      check client.hExists(testPrefix & "attempts:{" & qName & "}", expiredId) == false

      # Negative control: non-array JSON object for requires.capabilities fails closed in claim.lua
      let badObjId = "bad_obj_caps_1"
      let badObjPayload = $(%*{"id": badObjId, "kind": "task", "from": "orch", "title": "BadCaps", "body": "obj caps", "requires": {"capabilities": {"docker": true}}})
      discard client.lPush(testPrefix & "queue:{" & qName & "}:affinity", badObjPayload)
      let rBadObjClaim = runRhizoInProcess(["claim", qName, "--worker", "w_linux", "--timeout", "0"])
      check rBadObjClaim.code == 0
      check rBadObjClaim.outStr.strip().len == 0
      check client.lLen(testPrefix & "queue:{" & qName & "}:affinity") == 1
      discard client.del(testPrefix & "queue:{" & qName & "}:affinity")

      # task.lua create & claim enforce strict fail-closed requires check
      let rCreate = runRhizoInProcess(["task", "create", "t_aff_1", "--title", "Linux GPU task", "--require", "os=linux,arch=x86_64,cap=gpu"])
      check rCreate.code == 0
      let rBadLegacy = runRhizoInProcess(["task", "claim", "t_aff_1", "--worker", "w_legacy", "--no-vine"])
      check rBadLegacy.code != 0
      check rBadLegacy.errStr.contains("ERR_CAPABILITY_MISMATCH")
      let rBadDarwin = runRhizoInProcess(["task", "claim", "t_aff_1", "--worker", "w_darwin", "--no-vine"])
      check rBadDarwin.code != 0
      check rBadDarwin.errStr.contains("ERR_CAPABILITY_MISMATCH")
      # Negative control: raw Redis JSON object for requires.capabilities fails closed in task.lua (before w_linux holds a lease)
      let rCreateBadObj = runRhizoInProcess(["task", "create", "t_aff_bad_obj", "--title", "Bad object caps"])
      check rCreateBadObj.code == 0
      discard client.hSet(testPrefix & "task:t_aff_bad_obj", "requires", """{"capabilities":{"docker":true}}""")
      let rClaimBadObj = runRhizoInProcess(["task", "claim", "t_aff_bad_obj", "--worker", "w_linux", "--no-vine"])
      check rClaimBadObj.code != 0
      check rClaimBadObj.errStr.contains("ERR_CAPABILITY_MISMATCH")

      let rOkLinux = runRhizoInProcess(["task", "claim", "t_aff_1", "--worker", "w_linux", "--no-vine"])
      check rOkLinux.code == 0
      check rOkLinux.outStr.contains("CLAIMED task 't_aff_1'")
