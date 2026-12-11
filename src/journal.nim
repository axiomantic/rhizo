# src/journal.nim
# Shared Global Journal Helper for Rhizo & Garden cross-layer audit trail.
# Appends compact JSONL records to ~/.local/share/garden/journal.jsonl (or GARDEN_JOURNAL_PATH)
# and best-effort emits to Redis Stream ({pfx}journal) and Monitor Pub/Sub ({pfx}events:monitor).

import std/[os, strutils, json, times, net]
import config, redis

proc getJournalPath*(): string =
  let envPath = getEnv("GARDEN_JOURNAL_PATH", "").strip()
  if envPath.len > 0:
    return envPath
  return getHomeDir() / ".local" / "share" / "garden" / "journal.jsonl"

proc truncatePreview*(s: string, maxLen: int = 500): string =
  if maxLen <= 0:
    return ""
  if s.len <= maxLen:
    return s
  if maxLen <= 3:
    return s[0 ..< maxLen]
  return s[0 ..< (maxLen - 3)] & "..."

proc isTestJournalContext*(redisPrefix: string): bool =
  ## Prevents unit tests from polluting ~/.local/share/garden/journal.jsonl or
  ## injecting unexpected journal events into events:monitor unless GARDEN_JOURNAL_PATH
  ## is explicitly configured for the test.
  if getEnv("GARDEN_JOURNAL_PATH", "").strip().len > 0:
    return false
  when defined(inProcessTest):
    return true
  else:
    if getEnv("RHIZO_TEST", "") in ["1", "true", "yes"] or getEnv("PYTEST_CURRENT_TEST", "").len > 0:
      return true
    let pLow = redisPrefix.toLowerAscii()
    if pLow.startsWith("test_") or "tw_test" in pLow or ":tw_" in pLow:
      return true
    return false

proc appendJournalEntry*(
  event, source, project: string;
  taskId = "", seedId = "", agent = "", auditor = "", harness = "",
  conversationId = "", transcriptPath = "", summary = "",
  details: JsonNode = newJNull(),
  redisUrl = "", redisPrefix = "rhizo:"
) =
  if isTestJournalContext(redisPrefix):
    return

  var effectiveTranscript = transcriptPath.strip()
  let cleanConv = if conversationId.startsWith("agy:"): conversationId[4..^1].strip()
                  else: conversationId.strip()
  if effectiveTranscript.len == 0 and cleanConv.len > 0:
    let candidate = getHomeDir() / ".gemini" / "antigravity" / "brain" / cleanConv / ".system_generated" / "logs" / "transcript.jsonl"
    try:
      if fileExists(candidate):
        effectiveTranscript = candidate
    except CatchableError:
      discard

  var entry = newJObject()
  entry["ts"] = %(now().utc.format("yyyy-MM-dd'T'HH:mm:ss'Z'"))
  entry["epoch"] = %(getTime().toUnix())
  entry["event"] = %event
  entry["source"] = %(if source.len > 0: source else: "rhizo")
  entry["project"] = %project
  entry["task_id"] = %taskId
  entry["seed_id"] = %seedId
  entry["agent"] = %agent
  entry["auditor"] = %auditor
  entry["harness"] = %harness
  entry["conversation_id"] = %conversationId
  entry["transcript_path"] = %effectiveTranscript
  entry["summary"] = %summary
  entry["details"] = if details.isNil: newJNull() else: details

  let line = $entry

  try:
    let jPath = getJournalPath()
    let parent = parentDir(jPath)
    if parent.len > 0:
      createDir(parent)
    let f = open(jPath, fmAppend)
    try:
      f.writeLine(line)
    finally:
      f.close()
  except CatchableError:
    discard

  if redisUrl.strip().len > 0:
    try:
      let pfx = if redisPrefix.len > 0: redisPrefix else: "rhizo:"
      let parsed = parseRedisUrl(redisUrl)
      var rClient = open(parsed.host, parsed.port.Port, connectTimeoutMs = 500, readTimeoutMs = 500)
      try:
        if parsed.password.len > 0:
          rClient.auth(parsed.password)
        if parsed.db != 0:
          discard rClient.select(parsed.db)
        discard rClient.xadd(pfx & "journal", @[("payload", line)], id = "*", maxLen = 5000, approximate = true)
        let monPayload = $(%*{"domain": "journal", "event": event, "project": project})
        discard rClient.publish(pfx & "events:monitor", monPayload)
      finally:
        try: rClient.close() except CatchableError: discard
    except CatchableError:
      discard
