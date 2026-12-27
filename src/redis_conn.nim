# src/redis_conn.nim
# Shared TLS- and ACL-aware Redis/Valkey connection helpers for Rhizo.

import std/[os, strutils, net, asyncdispatch, asyncnet, times]
import config, redis

when defined(ssl):
  proc newRedisTlsContext(): SslContext =
    let insecure = getEnv("RHIZO_REDIS_TLS_INSECURE", "").strip().toLowerAscii in ["1", "true", "yes"]
    let caFile = getEnv("RHIZO_REDIS_TLS_CA", "").strip()
    let verifyMode = if insecure: CVerifyNone else: CVerifyPeer
    if caFile.len > 0:
      return newContext(verifyMode = verifyMode, caFile = caFile)
    return newContext(verifyMode = verifyMode)

  proc tlsSniHostname(host: string): string =
    if isIpAddress(host): "" else: host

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
        let ctx = newRedisTlsContext()
        wrapConnectedSocket(ctx, result.socket, handshakeAsClient, tlsSniHostname(parsed.host))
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

proc openAsyncRedisClient*(
  redisUrl: string,
  connectTimeoutMs: int = -1,
  readTimeoutMs: int = -1
): Future[AsyncRedis] {.async.} =
  let parsed = parseRedisUrl(redisUrl)
  if parsed.tls:
    when defined(ssl):
      # Open without credentials/db so openAsync never transmits AUTH/SELECT
      # before the TLS handshake completes.
      let r = await openAsync(
        parsed.host,
        parsed.port.Port,
        connectTimeoutMs = connectTimeoutMs,
        readTimeoutMs = readTimeoutMs
      )
      try:
        let ctx = newRedisTlsContext()
        wrapConnectedSocket(ctx, r.socket, handshakeAsClient, tlsSniHostname(parsed.host))
        # Complete and verify the TLS handshake via awaited asyncnet I/O before
        # redis.nim's AsyncRedis.managedSend (which uses asyncCheck) transmits AUTH/SELECT.
        await r.socket.send("*1\c\L$4\c\LPING\c\L")
        let probeLine = await r.socket.recvLine()
        if probeLine.len == 0 or (probeLine[0] != '+' and probeLine[0] != '-'):
          raise newException(ValueError, "TLS handshake completed but peer did not reply with a valid Redis/Valkey RESP response")
        r.username = parsed.username
        r.password = parsed.password
        r.db = parsed.db
        if parsed.username.len > 0:
          await r.auth(parsed.username, parsed.password)
        elif parsed.password.len > 0:
          await r.auth(parsed.password)
        if parsed.db != 0:
          discard await r.select(parsed.db)
        return r
      except CatchableError as e:
        try: await r.close() except CatchableError: discard
        raise e
    else:
      raise newException(ValueError, "TLS Redis/Valkey URLs (rediss:// / valkeys://) require a binary compiled with -d:ssl")
  else:
    return await openAsync(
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
