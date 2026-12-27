# src/redis_conn.nim
# Shared TLS- and ACL-aware Redis/Valkey connection helper for Rhizo.

import std/[os, strutils, net, times]
import config, redis

proc openRedisClient*(
  redisUrl: string,
  connectTimeoutMs: int = -1,
  readTimeoutMs: int = -1
): Redis =
  let parsed = parseRedisUrl(redisUrl)
  if parsed.tls:
    when defined(ssl):
      # Open without credentials/db so redis.open never transmits AUTH/SELECT
      # before the TLS handshake completes.
      result = open(
        parsed.host,
        parsed.port.Port,
        connectTimeoutMs = connectTimeoutMs,
        readTimeoutMs = readTimeoutMs
      )
      try:
        let insecure = getEnv("RHIZO_REDIS_TLS_INSECURE", "").strip().toLowerAscii in ["1", "true", "yes"]
        let caFile = getEnv("RHIZO_REDIS_TLS_CA", "").strip()
        let verifyMode = if insecure: CVerifyNone else: CVerifyPeer
        let ctx = if caFile.len > 0:
          newContext(verifyMode = verifyMode, caFile = caFile)
        else:
          newContext(verifyMode = verifyMode)
        wrapConnectedSocket(ctx, result.socket, handshakeAsClient, parsed.host)
        result.username = parsed.username
        result.password = parsed.password
        result.db = parsed.db
        if parsed.username.len > 0:
          result.auth(parsed.username, parsed.password)
        elif parsed.password.len > 0:
          result.auth(parsed.password)
        if parsed.db != 0:
          discard result.select(parsed.db)
      except CatchableError as e:
        try: result.close() except CatchableError: discard
        raise e
    else:
      raise newException(ValueError, "TLS Redis/Valkey URLs (rediss:// / valkeys://) require a binary compiled with -d:ssl")
  else:
    result = open(
      parsed.host,
      parsed.port.Port,
      password = parsed.password,
      username = parsed.username,
      db = parsed.db,
      connectTimeoutMs = connectTimeoutMs,
      readTimeoutMs = readTimeoutMs
    )

proc getRedisTime*(client: Redis): int64 =
  ## Returns the Redis server's current Unix timestamp (seconds) via TIME,
  ## falling back to local wall clock only if TIME fails or returns unexpected output.
  if client != nil:
    try:
      let res = client.rawCommand("TIME")
      if res.kind == vkList and res.listVal.len >= 1:
        let secVal = res.listVal[0]
        if secVal.kind in [vkString, vkStatus] and secVal.strVal.len > 0:
          return parseBiggestInt(secVal.strVal.strip())
        elif secVal.kind == vkInteger:
          return secVal.intVal
    except CatchableError:
      discard
  return getTime().toUnix()
