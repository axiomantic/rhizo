# src/rhizo.nim
# High-performance, single-binary inter-assistant communication bus over Redis.
# Embeds Lua scripts at compile time and utilizes EVALSHA caching with automatic EVAL fallback.

import std/[
  os, osproc, strutils, json, openssl, sha1, terminal,
  times, random, options, base64, tables, strtabs, sets, nativesockets, sequtils, algorithm
]
when defined(posix):
  import posix
import config, capabilities, redis, redis_conn, guide, routing, lexicon, update, changelog_data, upgrade_notify, session_crypto, journal, std/[net, asyncdispatch, httpclient]
export redis_conn

when defined(inProcessTest):
  template quit(code: int = 0) = testQuit(code)

when not compiles(type(RedisResponseError)):
  type RedisResponseError* = object of RedisError

proc sanitizeIdentifier*(raw: string): string

proc isPidAlive*(pid: int, remoteMachineId: string = "", remoteHost: string = ""): bool =
  if pid <= 0: return false
  let myMid = getMachineId()
  let myHost = getHostNameStr()
  # Cross-Machine Safety: If agent machine_id or host differs from local,
  # do NOT invoke POSIX kill(pid, 0). Rely exclusively on Redis heartbeat lease TTL.
  if remoteMachineId.len > 0 and remoteMachineId != myMid:
    return true
  if remoteHost.len > 0 and remoteHost != myHost:
    return true

  when defined(posix):
    if kill(Pid(pid), 0) == 0:
      return true
    return errno == EPERM
  elif defined(windows):
    let (outp, code) = execCmdEx("tasklist /FI \"PID eq " & $pid & "\" /NH")
    return code == 0 and $pid in outp
  else:
    return true

proc isAgentProcessAlive*(cfg: RhizoConfig, agentName: string, pid: int, remoteMachineId: string = "", remoteHost: string = ""): bool =
  if pid <= 0: return false
  var mid = remoteMachineId
  var host = remoteHost
  if (mid.len == 0 or host.len == 0) and cfg.redisUrl.len > 0:
    try:
      var client = openRedisClient(cfg.redisUrl)
      defer: (try: client.close() except CatchableError: discard)
      let norm = sanitizeIdentifier(agentName)
      if mid.len == 0:
        let rMid = client.hGet(cfg.prefix & "agent:" & norm, "machine_id")
        if rMid != redisNil and rMid.len > 0: mid = rMid
      if host.len == 0:
        let rHost = client.hGet(cfg.prefix & "agent:" & norm, "host")
        if rHost != redisNil and rHost.len > 0: host = rHost
    except CatchableError: discard
  return isPidAlive(pid, mid, host)

# OpenSSL C-bindings for native cryptographic operations
type
  EVP_CIPHER_CTX = pointer
  EVP_CIPHER = pointer

proc HMAC*(evp_md: EVP_MD, key: pointer, key_len: cint, d: cstring, n: csize_t, md: pointer, md_len: ptr cuint): cstring {.cdecl, importc: "HMAC", dynlib: DLLUtilName.}
proc CRYPTO_memcmp*(a: pointer, b: pointer, len: csize_t): cint {.cdecl, importc: "CRYPTO_memcmp", dynlib: DLLUtilName.}
proc RAND_bytes*(buf: pointer, num: cint): cint {.cdecl, importc: "RAND_bytes", dynlib: DLLUtilName.}

proc EVP_CIPHER_CTX_new*(): EVP_CIPHER_CTX {.cdecl, importc: "EVP_CIPHER_CTX_new", dynlib: DLLUtilName.}
proc EVP_CIPHER_CTX_free*(ctx: EVP_CIPHER_CTX) {.cdecl, importc: "EVP_CIPHER_CTX_free", dynlib: DLLUtilName.}
proc EVP_aes_256_cbc*(): EVP_CIPHER {.cdecl, importc: "EVP_aes_256_cbc", dynlib: DLLUtilName.}

proc EVP_EncryptInit_ex*(ctx: EVP_CIPHER_CTX, cipher: EVP_CIPHER, impl: pointer, key: pointer, iv: pointer): cint {.cdecl, importc: "EVP_EncryptInit_ex", dynlib: DLLUtilName.}
proc EVP_EncryptUpdate*(ctx: EVP_CIPHER_CTX, outbuf: pointer, outlen: ptr cint, inbuf: pointer, inlen: cint): cint {.cdecl, importc: "EVP_EncryptUpdate", dynlib: DLLUtilName.}
proc EVP_EncryptFinal_ex*(ctx: EVP_CIPHER_CTX, outbuf: pointer, outlen: ptr cint): cint {.cdecl, importc: "EVP_EncryptFinal_ex", dynlib: DLLUtilName.}

proc EVP_DecryptInit_ex*(ctx: EVP_CIPHER_CTX, cipher: EVP_CIPHER, impl: pointer, key: pointer, iv: pointer): cint {.cdecl, importc: "EVP_DecryptInit_ex", dynlib: DLLUtilName.}
proc EVP_DecryptUpdate*(ctx: EVP_CIPHER_CTX, outbuf: pointer, outlen: ptr cint, inbuf: pointer, inlen: cint): cint {.cdecl, importc: "EVP_DecryptUpdate", dynlib: DLLUtilName.}
proc EVP_DecryptFinal_ex*(ctx: EVP_CIPHER_CTX, outbuf: pointer, outlen: ptr cint): cint {.cdecl, importc: "EVP_DecryptFinal_ex", dynlib: DLLUtilName.}

proc PKCS5_PBKDF2_HMAC*(pass: cstring, passlen: cint, salt: pointer, saltlen: cint, iter: cint, digest: EVP_MD, keylen: cint, outbuf: pointer): cint {.cdecl, importc: "PKCS5_PBKDF2_HMAC", dynlib: DLLUtilName.}

# Compile-time embedded Lua scripts
const
  registerLua*   = staticRead("../scripts/register.lua")
  sendO2oLua*    = staticRead("../scripts/send_o2o.lua")
  multicastLua*  = staticRead("../scripts/multicast.lua")
  directoryLua*  = staticRead("../scripts/directory.lua")
  drainLua*      = staticRead("../scripts/drain.lua")
  peekLua*       = staticRead("../scripts/peek.lua")
  tagLua*        = staticRead("../scripts/tag.lua")
  unregisterLua* = staticRead("../scripts/unregister.lua")
  statusLua*     = staticRead("../scripts/status.lua")
  lockLua*       = staticRead("../scripts/lock.lua")
  unlockLua*     = staticRead("../scripts/unlock.lua")
  enqueueLua*    = staticRead("../scripts/enqueue.lua")
  scatterLua*    = staticRead("../scripts/scatter.lua")
  claimLua*      = staticRead("../scripts/claim.lua")
  claimRenewLua* = staticRead("../scripts/claim_renew.lua")
  ackLua*        = staticRead("../scripts/ack.lua")
  blackboardLua* = staticRead("../scripts/blackboard.lua")
  floorLua*      = staticRead("../scripts/floor.lua")
  cancelLua*     = staticRead("../scripts/cancel.lua")
  ballotLua*     = staticRead("../scripts/ballot.lua")
  leaderLua*     = staticRead("../scripts/leader.lua")
  workflowLua*   = staticRead("../scripts/workflow.lua")
  sweepLua*      = staticRead("../scripts/sweep.lua")
  reserveNameLua* = staticRead("../scripts/reserve_name.lua")
  resetLua*      = staticRead("../scripts/reset.lua")
  taskLua*       = staticRead("../scripts/task.lua")
  decisionLua*   = staticRead("../scripts/decision.lua")
  reminderLua*   = staticRead("../scripts/reminder.lua")
  rerouteLua*    = staticRead("../scripts/reroute.lua")
  watchdogInflightLua* = staticRead("../scripts/watchdog_inflight.lua")
  pulseLua*      = staticRead("../scripts/pulse.lua")
  strandLua*     = staticRead("../scripts/strand.lua")
  EmbeddedOpencodeEar* = staticRead("../skills/rhizo/opencode-ear.js")
  EmbeddedPiEar*       = staticRead("../skills/rhizo/pi-ear.ts")
  RhizoVersion*  = "0.2.47"

# Cryptographic Helpers
proc computeSha1*(text: string): string =
  ($secureHash(text)).toLowerAscii

# Precomputed SHA1 hashes for Redis EVALSHA caching
let
  registerSha*   = computeSha1(registerLua)
  sendO2oSha*    = computeSha1(sendO2oLua)
  multicastSha*  = computeSha1(multicastLua)
  directorySha*  = computeSha1(directoryLua)
  drainSha*      = computeSha1(drainLua)
  peekSha*       = computeSha1(peekLua)
  tagSha*        = computeSha1(tagLua)
  unregisterSha* = computeSha1(unregisterLua)
  statusSha*     = computeSha1(statusLua)
  lockSha*       = computeSha1(lockLua)
  unlockSha*     = computeSha1(unlockLua)
  enqueueSha*    = computeSha1(enqueueLua)
  scatterSha*    = computeSha1(scatterLua)
  claimSha*      = computeSha1(claimLua)
  claimRenewSha* = computeSha1(claimRenewLua)
  ackSha*        = computeSha1(ackLua)
  blackboardSha* = computeSha1(blackboardLua)
  floorSha*      = computeSha1(floorLua)
  cancelSha*     = computeSha1(cancelLua)
  ballotSha*     = computeSha1(ballotLua)
  leaderSha*     = computeSha1(leaderLua)
  workflowSha*   = computeSha1(workflowLua)
  sweepSha*      = computeSha1(sweepLua)
  reserveNameSha* = computeSha1(reserveNameLua)
  resetSha*      = computeSha1(resetLua)
  taskSha*       = computeSha1(taskLua)
  decisionSha*   = computeSha1(decisionLua)
  reminderSha*   = computeSha1(reminderLua)
  rerouteSha*    = computeSha1(rerouteLua)
  watchdogInflightSha* = computeSha1(watchdogInflightLua)
  pulseSha*      = computeSha1(pulseLua)
  strandSha*     = computeSha1(strandLua)


proc secureFilePermissions*(path: string) =
  when not defined(windows):
    try:
      setFilePermissions(path, {fpUserRead, fpUserWrite})
    except CatchableError:
      discard

proc setTerminalTitle*(title: string, force: bool = false) =
  try:
    if not force and getEnv("TERM", "") == "dumb": return
    var cleanTitle = ""
    for c in title:
      if c >= ' ' and c != '\x7f': cleanTitle.add(c)
    # Standard ANSI OSC 0 escape sequence: sets both window title and icon/tab name.
    # Write to stderr so stdout remains clean for piping and JSON consumers.
    # Only emit when attached to a TTY (or forced) so captured non-interactive pipes remain 0 bytes.
    if force or isatty(stderr):
      stderr.write("\e]0;" & cleanTitle & "\a")
      stderr.flushFile()
  except CatchableError:
    discard

proc parseRequiredInt*(val, flagName: string): int =
  try:
    return parseInt(val)
  except ValueError:
    stderr.writeLine("Error: Invalid integer for " & flagName & ": '" & val & "'")
    quit(1)

proc sanitizeIdentifier*(raw: string): string =
  var s = raw.strip()
  var changed = true
  while changed and s.len > 0:
    changed = false
    if s.len >= 2:
      if (s.startsWith("\"") and s.endsWith("\"")) or
         (s.startsWith("'") and s.endsWith("'")) or
         (s.startsWith("`") and s.endsWith("`")) or
         (s.startsWith("<") and s.endsWith(">")) or
         (s.startsWith("[") and s.endsWith("]")) or
         (s.startsWith("(") and s.endsWith(")")):
        s = s[1..^2].strip()
        changed = true
        continue

    if s.startsWith("@") or s.startsWith("#"):
      s = s[1..^1].strip()
      changed = true
      continue

    let low = s.toLowerAscii
    var pfxLen = 0
    if low.startsWith("agent:"): pfxLen = 6
    elif low.startsWith("user:"): pfxLen = 5
    elif low.startsWith("bot:"): pfxLen = 4
    elif low.startsWith("inbox:"): pfxLen = 6
    elif low.startsWith("channel:"): pfxLen = 8
    elif low.startsWith("queue:"): pfxLen = 6
    elif low.startsWith("lock:"): pfxLen = 5

    if pfxLen > 0:
      s = s[pfxLen..^1].strip()
      changed = true
      continue

    if s.endsWith(":") or s.endsWith(",") or s.endsWith(";") or s.endsWith("."):
      s = s[0..^2].strip()
      changed = true
      continue

  return s.toLowerAscii

proc currentTaskFilePath*(agentName: string = ""): string =
  let rhizoCfgDir = getHomeDir() / ".config" / "rhizo"
  let cleanName = sanitizeIdentifier(agentName)
  if cleanName.len > 0:
    return rhizoCfgDir / ("current_task_" & cleanName & ".json")
  else:
    return rhizoCfgDir / "current_task.json"

proc getOpenSslExe*(): string =
  let envExe = getEnv("RHIZO_OPENSSL_BIN", getEnv("OPENSSL_BIN", ""))
  if envExe.len > 0 and fileExists(envExe):
    return envExe
  let found = findExe("openssl")
  if found.len > 0:
    return found
  when defined(windows):
    for candidate in [
      r"C:\Program Files\Git\usr\bin\openssl.exe",
      r"C:\Program Files\OpenSSL-Win64\bin\openssl.exe",
      r"C:\OpenSSL-Win64\bin\openssl.exe"
    ]:
      if fileExists(candidate):
        return candidate
  return "openssl"

proc getSecretFilePath*(cfg: RhizoConfig = RhizoConfig()): string =
  if cfg.secretFile.len > 0:
    return cfg.secretFile
  let secretFileEnv = getEnv("RHIZO_SECRET_FILE", "")
  if secretFileEnv.len > 0:
    return secretFileEnv
  return getHomeDir() / ".config" / "rhizo" / "secret"

proc getSecret*(cfg: RhizoConfig = RhizoConfig()): string =
  if cfg.secret.len > 0:
    return cfg.secret
  let envSecret = getEnv("RHIZO_SECRET", "")
  if envSecret.len > 0:
    return envSecret
  let secretFile = getSecretFilePath(cfg)
  if fileExists(secretFile):
    return readFile(secretFile).strip()

  createDir(secretFile.splitPath.head)
  var bytes: array[32, uint8]
  discard RAND_bytes(bytes[0].addr, 32)
  var hexSecret = ""
  for b in bytes:
    hexSecret.add(toHex(b.int, 2).toLowerAscii)
  writeFile(secretFile, hexSecret)
  secureFilePermissions(secretFile)
  return hexSecret

proc computeHmacSha256*(secret, data: string): string =
  var md: array[64, uint8]
  var mdLen: cuint = 0
  let mdPtr = EVP_sha256()
  let hmacRes = HMAC(mdPtr, secret.cstring, secret.len.cint, data.cstring, data.len.csize_t, md[0].addr, mdLen.addr)
  if hmacRes == nil:
    raise newException(ValueError, "OpenSSL HMAC-SHA256 computation failed")
  result = newStringOfCap(mdLen.int * 2)
  for i in 0 ..< mdLen.int:
    result.add(toHex(md[i].int, 2).toLowerAscii)

proc verifyHmac*(secret, data, expectedSig: string): bool =
  if expectedSig.len == 0:
    return false
  let computed = computeHmacSha256(secret, data)
  if computed.len != expectedSig.len:
    return false
  return CRYPTO_memcmp(computed.cstring, expectedSig.cstring, computed.len.csize_t) == 0

const Sha256K: array[64, uint32] = [
  0x428a2f98'u32, 0x71374491'u32, 0xb5c0fbcf'u32, 0xe9b5dba5'u32,
  0x3956c25b'u32, 0x59f111f1'u32, 0x923f82a4'u32, 0xab1c5ed5'u32,
  0xd807aa98'u32, 0x12835b01'u32, 0x243185be'u32, 0x550c7dc3'u32,
  0x72be5d74'u32, 0x80deb1fe'u32, 0x9bdc06a7'u32, 0xc19bf174'u32,
  0xe49b69c1'u32, 0xefbe4786'u32, 0x0fc19dc6'u32, 0x240ca1cc'u32,
  0x2de92c6f'u32, 0x4a7484aa'u32, 0x5cb0a9dc'u32, 0x76f988da'u32,
  0x983e5152'u32, 0xa831c66d'u32, 0xb00327c8'u32, 0xbf597fc7'u32,
  0xc6e00bf3'u32, 0xd5a79147'u32, 0x06ca6351'u32, 0x14292967'u32,
  0x27b70a85'u32, 0x2e1b2138'u32, 0x4d2c6dfc'u32, 0x53380d13'u32,
  0x650a7354'u32, 0x766a0abb'u32, 0x81c2c92e'u32, 0x92722c85'u32,
  0xa2bfe8a1'u32, 0xa81a664b'u32, 0xc24b8b70'u32, 0xc76c51a3'u32,
  0xd192e819'u32, 0xd6990624'u32, 0xf40e3585'u32, 0x106aa070'u32,
  0x19a4c116'u32, 0x1e376c08'u32, 0x2748774c'u32, 0x34b0bcb5'u32,
  0x391c0cb3'u32, 0x4ed8aa4a'u32, 0x5b9cca4f'u32, 0x682e6ff3'u32,
  0x748f82ee'u32, 0x78a5636f'u32, 0x84c87814'u32, 0x8cc70208'u32,
  0x90befffa'u32, 0xa4506ceb'u32, 0xbef9a3f7'u32, 0xc67178f2'u32
]

proc rorSha256(x: uint32, n: int): uint32 {.inline.} =
  (x shr n) or (x shl (32 - n))

proc computeSha256*(data: string): string =
  var h: array[8, uint32] = [
    0x6a09e667'u32, 0xbb67ae85'u32, 0x3c6ef372'u32, 0xa54ff53a'u32,
    0x510e527f'u32, 0x9b05688c'u32, 0x1f83d9ab'u32, 0x5be0cd19'u32
  ]
  let bitLen = uint64(data.len) * 8'u64
  var msg = newSeq[uint8](data.len)
  for i in 0 ..< data.len: msg[i] = uint8(data[i])
  msg.add(0x80'u8)
  while (msg.len mod 64) != 56:
    msg.add(0'u8)
  for i in countdown(7, 0):
    msg.add(uint8((bitLen shr (i * 8)) and 0xFF'u64))

  var w: array[64, uint32]
  for chunk in 0 ..< (msg.len div 64):
    let base = chunk * 64
    for i in 0 ..< 16:
      w[i] = (uint32(msg[base + i*4]) shl 24) or
             (uint32(msg[base + i*4 + 1]) shl 16) or
             (uint32(msg[base + i*4 + 2]) shl 8) or
             uint32(msg[base + i*4 + 3])
    for i in 16 ..< 64:
      let s0 = rorSha256(w[i-15], 7) xor rorSha256(w[i-15], 18) xor (w[i-15] shr 3)
      let s1 = rorSha256(w[i-2], 17) xor rorSha256(w[i-2], 19) xor (w[i-2] shr 10)
      w[i] = w[i-16] + s0 + w[i-7] + s1

    var a = h[0]
    var b = h[1]
    var c = h[2]
    var d = h[3]
    var e = h[4]
    var f = h[5]
    var g = h[6]
    var h0 = h[7]

    for i in 0 ..< 64:
      let s1 = rorSha256(e, 6) xor rorSha256(e, 11) xor rorSha256(e, 25)
      let ch = (e and f) xor ((not e) and g)
      let temp1 = h0 + s1 + ch + Sha256K[i] + w[i]
      let s0 = rorSha256(a, 2) xor rorSha256(a, 13) xor rorSha256(a, 22)
      let maj = (a and b) xor (a and c) xor (b and c)
      let temp2 = s0 + maj

      h0 = g
      g = f
      f = e
      e = d + temp1
      d = c
      c = b
      b = a
      a = temp1 + temp2

    h[0] += a
    h[1] += b
    h[2] += c
    h[3] += d
    h[4] += e
    h[5] += f
    h[6] += g
    h[7] += h0

  result = ""
  for val in h:
    result.add(toHex(val.int64, 8).toLowerAscii)

proc computeGateToken*(mergeTreeSha, testOutputHash: string): string =
  computeSha256(mergeTreeSha.strip() & ":" & testOutputHash.strip())

proc keyIdOf*(secret: string): string =
  ## Non-secret 8-char hex fingerprint of the cluster HMAC secret.
  computeSha256(secret)[0..7]

proc verifyEnvelopeHmac*(
  secret, canonical, expectedSig: string,
  incomingKeyId: string = ""
): tuple[ok: bool, diagnostic: string] =
  if verifyHmac(secret, canonical, expectedSig):
    return (true, "")
  let incKid = incomingKeyId.strip().toLowerAscii()
  if incKid.len > 0:
    let locKid = keyIdOf(secret)
    if incKid != locKid:
      return (false, "HMAC key mismatch (local key_id " & locKid & " != sender key_id " & incKid & ") — sync cluster secret with 'rhizo secret export' / 'rhizo secret import'")
  return (false, "")

proc hmacRejectReason(diag, defaultMsg: string): string =
  if diag.len > 0: diag else: defaultMsg

proc doSecretExport*(cfg: RhizoConfig, asJson: bool = false): string =
  let secret = getSecret(cfg)
  let kid = keyIdOf(secret)
  if asJson:
    return $(%*{"secret": secret, "key_id": kid})
  return secret

proc doSecretImport*(cfg: RhizoConfig, rawHex: string): string =
  let cleaned = rawHex.strip().toLowerAscii()
  if cleaned.len < 32 or (cleaned.len mod 2) != 0:
    raise newException(ValueError, "Invalid secret: must be an even-length hex string of at least 32 characters")
  for c in cleaned:
    if c notin HexDigits:
      raise newException(ValueError, "Invalid secret: contains non-hex character '" & $c & "'")
  let targetPath = getSecretFilePath(cfg)
  let parent = targetPath.splitPath.head
  if parent.len > 0:
    createDir(parent)
  writeFile(targetPath, cleaned)
  secureFilePermissions(targetPath)
  let kid = keyIdOf(cleaned)
  return "Imported cluster secret (key_id: " & kid & ") to " & targetPath

proc isAgentLocalMachine*(cfg: RhizoConfig, client: Redis, agentName: string): bool =
  ## Returns true if the target agent runs on the local machine (or has no remote identity recorded).
  if client == nil or agentName.len == 0:
    return true
  try:
    let aKey = cfg.prefix & "agent:" & sanitizeIdentifier(agentName)
    let rMid = client.hGet(aKey, "machine_id")
    if rMid != redisNil and rMid.strip().len > 0:
      return rMid.strip() == getMachineId()
    let rHost = client.hGet(aKey, "host")
    if rHost != redisNil and rHost.strip().len > 0:
      return rHost.strip() == getHostNameStr()
  except CatchableError:
    discard
  return true


proc getOriginHostname*(): string =
  let envH = getEnv("RHIZO_HOSTNAME", "")
  if envH.len > 0: return envH
  var h = ""
  try:
    h = getHostname()
  except:
    discard
  if h.len == 0:
    h = getEnv("HOSTNAME", "")
  return h

proc getPassArg*(cfg: RhizoConfig = RhizoConfig()): string =
  if cfg.secret.len > 0:
    putEnv("RHIZO_SECRET", cfg.secret)
    return "env:RHIZO_SECRET"
  let envSecret = getEnv("RHIZO_SECRET", "")
  if envSecret.len > 0:
    return "env:RHIZO_SECRET"
  let secretFile = getSecretFilePath(cfg)
  if fileExists(secretFile):
    return "file:" & secretFile
  discard getSecret(cfg)
  return "file:" & secretFile

proc encryptAes*(plaintext, secret: string, cfg: RhizoConfig = RhizoConfig()): string =
  var salt: array[8, uint8]
  if RAND_bytes(salt[0].addr, 8) != 1:
    raise newException(ValueError, "Failed to generate cryptographically secure random salt")

  var keyAndIv: array[48, uint8]
  let md = EVP_sha256()
  if PKCS5_PBKDF2_HMAC(secret.cstring, secret.len.cint, salt[0].addr, 8, 10000, md, 48, keyAndIv[0].addr) != 1:
    raise newException(ValueError, "PBKDF2 key derivation failed")

  let keyPtr = keyAndIv[0].addr
  let ivPtr = keyAndIv[32].addr

  let ctx = EVP_CIPHER_CTX_new()
  if ctx == nil:
    raise newException(ValueError, "Failed to create EVP_CIPHER_CTX")
  try:
    if EVP_EncryptInit_ex(ctx, EVP_aes_256_cbc(), nil, keyPtr, ivPtr) != 1:
      raise newException(ValueError, "EVP_EncryptInit_ex failed")

    var cipherBuf = newString(plaintext.len + 32)
    var outLen1: cint = 0
    if EVP_EncryptUpdate(ctx, cipherBuf[0].addr, outLen1.addr, plaintext.cstring, plaintext.len.cint) != 1:
      raise newException(ValueError, "EVP_EncryptUpdate failed")

    var outLen2: cint = 0
    if EVP_EncryptFinal_ex(ctx, cipherBuf[outLen1].addr, outLen2.addr) != 1:
      raise newException(ValueError, "EVP_EncryptFinal_ex failed")

    cipherBuf.setLen(outLen1 + outLen2)

    var rawCombined = "Salted__"
    for b in salt: rawCombined.add(char(b))
    rawCombined.add(cipherBuf)

    return encode(rawCombined)
  finally:
    EVP_CIPHER_CTX_free(ctx)

proc decryptAes*(ciphertext, secret: string, cfg: RhizoConfig = RhizoConfig()): string =
  var raw = ""
  try:
    raw = decode(ciphertext.strip())
  except CatchableError:
    raise newException(ValueError, "Decryption failed: invalid base64 encoding")

  if raw.len < 16 or not raw.startsWith("Salted__"):
    raise newException(ValueError, "Decryption failed: missing OpenSSL Salted__ header")

  var salt: array[8, uint8]
  for i in 0 ..< 8:
    salt[i] = uint8(raw[8 + i])

  var keyAndIv: array[48, uint8]
  let md = EVP_sha256()
  if PKCS5_PBKDF2_HMAC(secret.cstring, secret.len.cint, salt[0].addr, 8, 10000, md, 48, keyAndIv[0].addr) != 1:
    raise newException(ValueError, "PBKDF2 key derivation failed")

  let keyPtr = keyAndIv[0].addr
  let ivPtr = keyAndIv[32].addr

  let cipherData = raw[16..^1]
  let ctx = EVP_CIPHER_CTX_new()
  if ctx == nil:
    raise newException(ValueError, "Failed to create EVP_CIPHER_CTX")
  try:
    if EVP_DecryptInit_ex(ctx, EVP_aes_256_cbc(), nil, keyPtr, ivPtr) != 1:
      raise newException(ValueError, "EVP_DecryptInit_ex failed")

    var plainBuf = newString(cipherData.len + 32)
    var outLen1: cint = 0
    if EVP_DecryptUpdate(ctx, plainBuf[0].addr, outLen1.addr, cipherData.cstring, cipherData.len.cint) != 1:
      raise newException(ValueError, "EVP_DecryptUpdate failed")

    var outLen2: cint = 0
    if EVP_DecryptFinal_ex(ctx, plainBuf[outLen1].addr, outLen2.addr) != 1:
      raise newException(ValueError, "Decryption failed: bad key or corrupted ciphertext")

    plainBuf.setLen(outLen1 + outLen2)
    return plainBuf
  finally:
    EVP_CIPHER_CTX_free(ctx)

# Configuration Resolution (implemented in src/config.nim)
proc resolveConfig*(cli: CliOverrides = CliOverrides()): RhizoConfig =
  resolveFullConfig(cli)

proc formatRedisValue*(val: RedisValue, cmd: string = ""): string =
  case val.kind
  of vkNil:
    "(nil)"
  of vkStatus, vkString:
    val.strVal
  of vkInteger:
    $val.intVal
  of vkList:
    if cmd.toUpperAscii in ["BRPOP", "BLPOP"] and val.listVal.len >= 2:
      return formatRedisValue(val.listVal[0]) & "\n" & formatRedisValue(val.listVal[1])
    var parts: seq[string] = @[]
    for item in val.listVal:
      parts.add(formatRedisValue(item))
    parts.join("\n")

proc connectRedis*(redisUrl: string): Redis =
  try:
    result = openRedisClient(redisUrl)
  except CatchableError as e:
    stderr.writeLine("Redis error: Could not connect to Redis: " & e.msg)
    quit(1)

proc reconnectRedisClientMs*(redisUrl: string, client: var Redis, remainingMs: var int, isForever: bool): bool =
  ## Loops with exponential backoff and full jitter until connection is restored
  ## or until a finite timeout is exhausted. Returns true on successful reconnect,
  ## or false if timeout expired while disconnected.
  randomize()
  if client != nil:
    try: client.close() except CatchableError: discard
    client = nil

  var attempt = 0
  let baseMs = 250
  let capMs = 5000
  let startEpoch = epochTime()
  let initialRemaining = remainingMs

  while isForever or remainingMs > 0:
    let factor = 1 shl min(attempt, 6) # 1, 2, 4, 8, 16, 32, 64
    let maxInterval = min(capMs, baseMs * factor)
    let sleepMs = if maxInterval > baseMs: baseMs + rand(maxInterval - baseMs) else: baseMs + rand(min(100, baseMs))

    if not isForever:
      let elapsedMs = int((epochTime() - startEpoch) * 1000)
      remainingMs = max(0, initialRemaining - elapsedMs)
      if remainingMs <= 0:
        return false

    stderr.writeLine("[RHIZO] Connection severed. Reconnecting (attempt " & $(attempt + 1) & ") in " & $sleepMs & "ms...")
    sleep(sleepMs)

    if not isForever:
      let elapsedMs = int((epochTime() - startEpoch) * 1000)
      remainingMs = max(0, initialRemaining - elapsedMs)
      if remainingMs <= 0:
        return false

    try:
      client = openRedisClient(redisUrl)
      stderr.writeLine("[RHIZO] Connection re-established successfully.")
      return true
    except CatchableError:
      attempt += 1

  return false

proc reconnectRedisClient*(redisUrl: string, client: var Redis, remainingSec: var int, isForever: bool): bool =
  var ms = if isForever: 0 else: remainingSec * 1000
  result = reconnectRedisClientMs(redisUrl, client, ms, isForever)
  if not isForever:
    remainingSec = (ms + 999) div 1000

# Graceful Signal Trapping and Resource Cleanup (TASK-18)
type
  ActiveCleanup = object
    url: string
    key: string

var activeCleanups: seq[ActiveCleanup] = @[]
var isCleaningUp = false

proc registerCleanup*(url, key: string) =
  activeCleanups.add(ActiveCleanup(url: url, key: key))

proc unregisterCleanup*(key: string) =
  for i in countdown(activeCleanups.len - 1, 0):
    if activeCleanups[i].key == key:
      activeCleanups.delete(i)

proc runSignalCleanups*() =
  if isCleaningUp: return
  isCleaningUp = true
  for c in activeCleanups:
    try:
      var client = openRedisClient(c.url)
      defer: (try: client.close() except CatchableError: discard)
      discard client.del(@[c.key])
    except CatchableError:
      discard

when defined(posix):
  proc handleSignal(sig: cint) {.noconv.} =
    runSignalCleanups()
    system.quit(128 + int(sig))

  proc installSignalHandlers*() =
    var sa: Sigaction
    sa.sa_handler = handleSignal
    discard sigemptyset(sa.sa_mask)
    sa.sa_flags = 0
    discard sigaction(SIGINT, sa)
    discard sigaction(SIGTERM, sa)
    setControlCHook(proc() {.noconv.} =
      runSignalCleanups()
      system.quit(130)
    )
else:
  proc installSignalHandlers*() =
    setControlCHook(proc() {.noconv.} =
      runSignalCleanups()
      system.quit(130)
    )

proc runLuaScript*(redisUrl, scriptText, scriptSha: string, evalArgs: openArray[string]): string =
  var client = connectRedis(redisUrl)
  defer:
    try: client.close() except CatchableError: discard

  var argSeq: seq[string] = @[]
  for a in evalArgs:
    argSeq.add(a)

  try:
    let resp = client.evalSha(scriptSha, @[], argSeq)
    return formatRedisValue(resp)
  except RedisError as e:
    if "NOSCRIPT" in e.msg:
      try:
        let evalResp = client.eval(scriptText, @[], argSeq)
        return formatRedisValue(evalResp)
      except CatchableError as e2:
        if "ERR_CROSS_PROJECT" in e2.msg:
          stderr.writeLine("Error: " & e2.msg)
        else:
          stderr.writeLine("Redis error: " & e2.msg)
        quit(1)
    else:
      if "ERR_CROSS_PROJECT" in e.msg:
        stderr.writeLine("Error: " & e.msg)
      else:
        stderr.writeLine("Redis error: " & e.msg)
      quit(1)
  except CatchableError as e:
    if "ERR_CROSS_PROJECT" in e.msg:
      stderr.writeLine("Error: " & e.msg)
    else:
      stderr.writeLine("Redis error: " & e.msg)
    quit(1)

# Global Session-to-Agent Mapping (Redis-Native, Zero-Disk Coordination)
proc sessionsFilePath*(): string =
  return getHomeDir() / ".config" / "rhizo" / "sessions.json"

proc loadLocalSessionMap*(): JsonNode =
  # Deprecated & Purged: sessions.json reads eliminated in favor of Redis hash rhizo:sessions.
  return newJObject()

proc saveLocalSessionMapping*(sessionKey, agentName: string, project: string = "", cwd: string = "") =
  # Deprecated & Purged: sessions.json writes eliminated for Zero-Disk coordination invariant.
  # State is persisted authoritatively in Redis via setRedisSessionMapping.
  discard

proc saveRepoLocalSessionMapping*(agentName, project: string, sessionId: string = "") =
  # Deprecated & Permanently Purged: .rhizo/session.json in repo roots strictly prohibited.
  discard

proc removeLocalSessionMapping*(sessionKey: string) =
  # Clean up legacy sessions.json file if present on disk
  let p = sessionsFilePath()
  if fileExists(p):
    try: removeFile(p) except OSError: discard

proc getLocalSessionAgent*(sessionKey: string): string =
  return ""

proc getLocalSessionKeyForAgent*(agentName: string): string =
  return ""

proc getLocalSessionProject*(sessionKey: string): string =
  return ""

# Redis Session Mapping
proc getRedisSessionMapping*(cfg: RhizoConfig, sessionKey: string): string =
  var client: Redis
  try:
    client = openRedisClient(cfg.redisUrl)
  except CatchableError:
    return ""
  defer:
    try: client.close() except CatchableError: discard
  try:
    let val = client.hGet(cfg.prefix & "sessions", sessionKey)
    if val != redisNil and val.len > 0:
      try:
        let parsed = parseJson(val)
        if parsed.kind == JObject and parsed.hasKey("agent"):
          return parsed["agent"].getStr().toLowerAscii
        elif parsed.kind == JString:
          return parsed.getStr().toLowerAscii
      except CatchableError:
        return val.toLowerAscii
  except CatchableError:
    discard
  return ""

proc getRedisSessionProject*(cfg: RhizoConfig, sessionKey: string): string =
  var client: Redis
  try:
    client = openRedisClient(cfg.redisUrl)
  except CatchableError:
    return ""
  defer:
    try: client.close() except CatchableError: discard
  try:
    let val = client.hGet(cfg.prefix & "sessions", sessionKey)
    if val != redisNil and val.len > 0:
      try:
        let parsed = parseJson(val)
        if parsed.kind == JObject and parsed.hasKey("project"):
          return parsed["project"].getStr().toLowerAscii
      except CatchableError:
        discard
  except CatchableError:
    discard
  return ""

proc getRedisSessionKeyForAgent*(cfg: RhizoConfig, agentName: string): string =
  let normAgent = agentName.toLowerAscii
  var client: Redis
  try:
    client = openRedisClient(cfg.redisUrl)
  except CatchableError:
    return ""
  defer:
    try: client.close() except CatchableError: discard
  try:
    let val = client.hGet(cfg.prefix & "agent_sessions", normAgent)
    if val != redisNil and val.len > 0:
      return val
    # Fallback scan of sessions hash if agent_sessions didn't have it
    let allSessions = client.hGetAll(cfg.prefix & "sessions")
    var idx = 0
    while idx < allSessions.len:
      let k = allSessions[idx]
      let v = if idx + 1 < allSessions.len: allSessions[idx + 1] else: ""
      if v.len > 0:
        try:
          let parsed = parseJson(v)
          if parsed.kind == JObject and parsed.hasKey("agent") and parsed["agent"].getStr().toLowerAscii == normAgent:
            return k
        except CatchableError:
          if v.toLowerAscii == normAgent:
            return k
      idx += 2
  except CatchableError:
    discard
  return ""

proc getAgentSessionKey*(cfg: RhizoConfig, agentName: string): string =
  return getRedisSessionKeyForAgent(cfg, agentName)

type
  ResolvedSession* = object
    sessionKey*: string
    agent*: string
    harness*: string
    threadId*: string
    project*: string

proc resolveAgentSession*(cfg: RhizoConfig, identifier: string): ResolvedSession =
  let raw = identifier.strip()
  if raw.len == 0: return
  var key = ""
  var agent = ""
  var project = ""

  if raw.contains(":"):
    key = raw
    agent = getRedisSessionMapping(cfg, key)
    project = getRedisSessionProject(cfg, key)
  else:
    agent = raw.toLowerAscii
    key = getAgentSessionKey(cfg, agent)
    if key.len > 0:
      project = getRedisSessionProject(cfg, key)

  if key.len > 0 and (project.len == 0 or agent.len == 0):
    try:
      var client = openRedisClient(cfg.redisUrl)
      defer: (try: client.close() except CatchableError: discard)
      let v = client.hGet(cfg.prefix & "sessions", key)
      if v != redisNil and v.len > 0:
        try:
          let parsed = parseJson(v)
          if parsed.kind == JObject:
            if project.len == 0 and parsed.hasKey("project"):
              project = parsed["project"].getStr().toLowerAscii
            if agent.len == 0 and parsed.hasKey("agent"):
              agent = parsed["agent"].getStr().toLowerAscii
        except CatchableError: discard
    except CatchableError: discard

  result.sessionKey = key
  result.agent = agent
  result.project = project

  if key.startsWith("codex:"):
    result.harness = "codex"
    result.threadId = key[6..^1]
  elif key.startsWith("claude:"):
    result.harness = "claude"
    result.threadId = key[7..^1]
  elif key.startsWith("opencode:"):
    result.harness = "opencode"
    result.threadId = key[9..^1]
  elif key.startsWith("pi:"):
    result.harness = "pi"
    result.threadId = key[3..^1]
  elif key.startsWith("agy:"):
    result.harness = "antigravity"
    result.threadId = key[4..^1]
  elif key.startsWith("cursor:"):
    result.harness = "cursor"
    result.threadId = key[7..^1]
  elif key.len > 0:
    result.harness = "unknown"
    result.threadId = ""

proc setRedisSessionMapping*(cfg: RhizoConfig, sessionKey, agentName: string, project: string = "", cwd: string = "") =
  var client: Redis
  try:
    client = openRedisClient(cfg.redisUrl)
  except CatchableError:
    return
  defer:
    try: client.close() except CatchableError: discard
  try:
    let normAgent = agentName.toLowerAscii
    var entry = newJObject()
    entry["agent"] = %normAgent
    entry["session_id"] = %sessionKey
    if project.len > 0: entry["project"] = %project
    if cwd.len > 0: entry["cwd"] = %cwd
    entry["updated_at"] = %now().utc.format("yyyy-MM-dd'T'HH:mm:ss'Z'")
    discard client.hSet(cfg.prefix & "sessions", sessionKey, $entry)
    discard client.hSet(cfg.prefix & "agent_sessions", normAgent, sessionKey)
  except CatchableError:
    discard

proc removeRedisSessionMapping*(cfg: RhizoConfig, sessionKey: string, agentName: string = "") =
  var client: Redis
  try:
    client = openRedisClient(cfg.redisUrl)
  except CatchableError:
    return
  defer:
    try: client.close() except CatchableError: discard
  try:
    discard client.hDel(cfg.prefix & "sessions", @[sessionKey])
    if agentName.len > 0:
      discard client.hDel(cfg.prefix & "agent_sessions", @[agentName.toLowerAscii])
    else:
      let allAgents = client.hGetAll(cfg.prefix & "agent_sessions")
      var idx = 0
      while idx < allAgents.len:
        let aName = allAgents[idx]
        let sKey = if idx + 1 < allAgents.len: allAgents[idx + 1] else: ""
        if sKey == sessionKey:
          discard client.hDel(cfg.prefix & "agent_sessions", @[aName])
        idx += 2
  except CatchableError:
    discard

# Agent Identity Persistence (User-level fallback for plain shell invocations)
# Note: Workspace-scoped and disk-persisted agent identities are strictly forbidden (GVR-008)
# to prevent cross-agent identity contamination across terminal sessions and workspaces.
# Identity is strictly scoped to the process environment (RHIZO_AGENT_NAME), explicit CLI flags,
# or the harness session ID.
proc currentAgentPath*(): string =
  getHomeDir() / ".config" / "rhizo" / "current_agent"

proc saveCurrentAgent*(name: string) =
  # Deprecated & intentionally disabled (GVR-008). Agent identity is strictly process-scoped.
  # Clean up any lingering legacy file to prevent cross-agent identity contamination.
  try:
    let p = currentAgentPath()
    if fileExists(p):
      removeFile(p)
  except OSError:
    discard

proc loadCurrentAgent*(): string =
  # Deprecated & intentionally disabled (GVR-008). File-persisted identity is prohibited.
  return ""

proc clearCurrentAgent*() =
  try:
    let p = currentAgentPath()
    if fileExists(p):
      removeFile(p)
  except OSError:
    discard


const BareGenericRoles* = [
  "orchestrator", "architect", "auditor", "implementer",
  "worker", "agent", "lead", "reviewer", "tester", "coder", "dev"
]

proc isRoleNameNotUniqueId*(id: string): bool =
  let s = id.toLowerAscii().strip()
  if s.len == 0: return false
  const bareRoles = [
    "agent", "default", "orchestrator", "architect", "implementer",
    "implementor", "auditor", "worker", "builder", "reviewer",
    "lead", "coder", "tester", "verifier", "conductor"
  ]
  for r in bareRoles:
    if s == r: return true
  const roleSuffixes = [
    "-orchestrator", "-architect", "-implementer", "-implementor",
    "-auditor", "-reviewer", "-verifier", "-lead", "-builder"
  ]
  for suf in roleSuffixes:
    if s.endsWith(suf): return true
  return false

proc isBareGenericRole*(name: string): bool =
  let lower = name.toLowerAscii
  for r in BareGenericRoles:
    if lower == r: return true
  return false

proc ensureProjectScopedName*(cfg: RhizoConfig, rawName: string): string =
  let norm = sanitizeIdentifier(rawName)
  if norm.len == 0:
    return ""
  if isBareGenericRole(norm):
    let proj = if cfg.project.len > 0 and cfg.project != "default": cfg.project.strip()
               else: getCurrentDir().splitPath.tail
    if proj.len > 0 and not (norm.startsWith(proj & "-") or norm.endsWith("-" & proj)):
      let scoped = sanitizeIdentifier(proj & "-" & norm)
      stderr.writeLine("[NOTICE] Bare generic role '" & norm & "' was automatically scoped to project: @" & scoped)
      return scoped
  return norm

proc getActiveAgentName*(cfg: RhizoConfig, explicitName: string = "", fallbackDefault: bool = false, sessionId: string = "", allowGlobalFallback: bool = false): string =
  if explicitName.len > 0:
    let norm = sanitizeIdentifier(explicitName)
    if norm != "agent":
      return ensureProjectScopedName(cfg, explicitName)
    return ""

  # 1. Explicit CLI --agent-name takes highest precedence
  if cfg.provenance.hasKey("agent_name") and cfg.provenance["agent_name"].source == srcCli:
    if cfg.agentName.len > 0 and cfg.agentName != "agent":
      return ensureProjectScopedName(cfg, cfg.agentName)

  # 2. Explicit CLI --session-id takes precedence over ambient RHIZO_AGENT_NAME
  let cliSid = if sessionId.len > 0: sessionId
               elif cfg.provenance.hasKey("session_id") and cfg.provenance["session_id"].source == srcCli: cfg.sessionId
               else: ""
  if cliSid.len > 0:
    try:
      let redisAgent = getRedisSessionMapping(cfg, cliSid)
      if redisAgent.len > 0 and redisAgent != "agent":
        return ensureProjectScopedName(cfg, redisAgent)
    except CatchableError:
      discard
    return ""

  # 3. Explicit agent name via Env or Config takes precedence over ambient session mappings
  if cfg.provenance.hasKey("agent_name") and cfg.provenance["agent_name"].source in {srcEnv, srcCustomFile, srcWorkspaceFile, srcUserFile, srcSystemFile}:
    if cfg.agentName.len > 0 and cfg.agentName != "agent":
      return ensureProjectScopedName(cfg, cfg.agentName)
  let envName = getEnv("RHIZO_AGENT_ID", getEnv("RHIZO_AGENT_NAME", getEnv("A2A_NAME", getEnv("MY_NAME", "")))).strip()
  if envName.len > 0 and envName != "agent":
    return ensureProjectScopedName(cfg, envName)

  # 4. Ambient & Harness Session ID resolution (verified rhizo:sessions binding)
  var sessionIdsToTry: seq[string] = @[]
  if sessionId.len > 0: sessionIdsToTry.add(sessionId)
  if cfg.sessionId.len > 0: sessionIdsToTry.add(cfg.sessionId)
  let rhizoSid = getEnv("RHIZO_SESSION_ID", "").strip()
  if rhizoSid.len > 0: sessionIdsToTry.add(rhizoSid)

  let agyConv = getEnv("ANTIGRAVITY_CONVERSATION_ID", "").strip()
  if agyConv.len > 0:
    sessionIdsToTry.add("agy:" & agyConv)
    sessionIdsToTry.add("antigravity:" & agyConv)
    sessionIdsToTry.add(agyConv)

  let ocSid = getEnv("OPENCODE_SESSION_ID", "").strip()
  if ocSid.len > 0:
    sessionIdsToTry.add("opencode:" & ocSid)
    sessionIdsToTry.add(ocSid)

  let piSid = getEnv("PI_SESSION_ID", "").strip()
  if piSid.len > 0:
    sessionIdsToTry.add("pi:" & piSid)
    sessionIdsToTry.add(piSid)

  let codexSid = getEnv("CODEX_SESSION_ID", "").strip()
  if codexSid.len > 0:
    sessionIdsToTry.add("codex:" & codexSid)
    sessionIdsToTry.add(codexSid)

  for sidCandidate in sessionIdsToTry:
    if sidCandidate.len > 0:
      try:
        let redisAgent = getRedisSessionMapping(cfg, sidCandidate)
        if redisAgent.len > 0 and redisAgent != "agent":
          return ensureProjectScopedName(cfg, redisAgent)
      except CatchableError:
        discard

  # Fallback to cfg.agentName only if non-empty and not bare "agent"
  if cfg.agentName.len > 0 and cfg.agentName != "agent":
    return ensureProjectScopedName(cfg, cfg.agentName)

  return ""

proc getActiveListenerInfo*(cfg: RhizoConfig, name: string): tuple[active: bool, pid: int, host: string, mode: string] =
  let normName = sanitizeIdentifier(name)
  var client: Redis
  try:
    client = openRedisClient(cfg.redisUrl)
  except CatchableError:
    return (false, 0, "", "")
  defer:
    try: client.close() except CatchableError: discard

  try:
    let val = client.get(cfg.prefix & "listener:" & normName)
    if val == redisNil or val.len == 0:
      return (false, 0, "", "")
    let node = parseJson(val)
    let pid = node.getOrDefault("pid").getInt(0)
    let host = node.getOrDefault("host").getStr("")
    let mid = node.getOrDefault("machine_id").getStr("")
    let mode = node.getOrDefault("mode").getStr("")
    let currentHost = getHostNameStr()
    let currentMid = getMachineId()
    if (mid == currentMid or (mid.len == 0 and host == currentHost)) and pid > 0:
      if not isPidAlive(pid, mid, host):
        # Stale lock: process is no longer alive on this machine
        discard client.del(@[cfg.prefix & "listener:" & normName])
        return (false, 0, "", "")
      else:
        return (true, pid, host, mode)
    else:
      return (true, pid, host, mode)
  except CatchableError:
    return (false, 0, "", "")

proc syncSessionRegistry*(client: Redis, cfg: RhizoConfig, agentNameParam: string = "", convIdParam: string = "", harnessParam: string = "", explicitBind: bool = false): bool

proc ensureRouterDaemonAlive*(cfg: RhizoConfig, client: Redis = nil): bool =
  when defined(inProcessTest):
    return false
  if getEnv("RHIZO_EAR_DISABLED", "") in ["1", "true", "yes"]: return false
  if getEnv("PYTEST_CURRENT_TEST", "").len > 0 or getEnv("RHIZO_TEST", "").len > 0: return false

  let myMid = getMachineId()
  let myHost = getHostNameStr()
  var rClient = client
  var closeClient = false
  if rClient == nil:
    try:
      rClient = openRedisClient(cfg.redisUrl)
      closeClient = true
    except CatchableError:
      return false
  defer:
    if closeClient and rClient != nil:
      try: rClient.close() except CatchableError: discard

  var routerAlive = false
  if rClient != nil:
    try:
      let rVal = rClient.get(cfg.prefix & "router:" & myMid)
      if rVal != redisNil and rVal.len > 0:
        let rNode = parseJson(rVal)
        let rPid = rNode.getOrDefault("pid").getInt(0)
        let rHost = rNode.getOrDefault("host").getStr("")
        let rMid = rNode.getOrDefault("machine_id").getStr("")
        if rPid > 0 and isPidAlive(rPid, rMid, rHost):
          routerAlive = true
    except CatchableError:
      discard

  if routerAlive:
    return true

  let logDir = getHomeDir() / ".config" / "rhizo" / "logs"
  try: createDir(logDir) except CatchableError: discard
  let logPath = logDir / "router.log"
  let rhizoExe = getAppFilename()
  let cmd = "nohup " & quoteShell(rhizoExe) & " router start --daemon --quiet < /dev/null >> " & quoteShell(logPath) & " 2>&1 &"
  discard execCmd(cmd)
  return true

proc ensureAgyEarAlive*(cfg: RhizoConfig, name: string, client: Redis = nil): bool =
  let normName = sanitizeIdentifier(name)
  if normName.len == 0: return false
  discard syncSessionRegistry(client, cfg, normName)
  return ensureRouterDaemonAlive(cfg, client)

proc parseIsoOrUnix*(tsStr: string): int64 =
  if tsStr.len == 0: return 0
  try:
    return parseInt(tsStr)
  except ValueError:
    discard
  try:
    let dt = times.parse(tsStr, "yyyy-MM-dd'T'HH:mm:ss'Z'", utc())
    return dt.toTime().toUnix()
  except CatchableError:
    discard
  try:
    let dt = times.parse(tsStr, "yyyy-MM-dd'T'HH:mm:sszzz", utc())
    return dt.toTime().toUnix()
  except CatchableError:
    return 0

proc checkSupervisionAttached*(name: string, force: bool = false) =
  if force: return
  when defined(posix):
    var isDetached = false
    var reason = ""
    var st: Stat
    if fstat(cint(1), st) == 0:
      if S_ISREG(st.st_mode):
        isDetached = true
        reason = "stdout is redirected to a regular file (e.g. nohup.out or log redirection)"

    let ppid = getppid()
    if ppid == 1:
      isDetached = true
      reason = "process is orphaned (parent PID is 1 / launchd / init)"
    elif ppid > 1:
      try:
        let (parentCmd, exitCode) = osproc.execCmdEx("ps -p " & $ppid & " -o args=")
        if exitCode == 0:
          let lowerCmd = parentCmd.toLowerAscii
          if (lowerCmd.contains("while ") or lowerCmd.contains("until ")) and (lowerCmd.contains(" do ") or lowerCmd.contains(";do") or lowerCmd.contains("; do") or lowerCmd.contains("\ndo")):
            isDetached = true
            reason = "detected execution inside a bash shell loop ('while' / 'until')"
      except CatchableError:
        discard

    if isDetached:
      if reason.contains("shell loop"):
        stderr.writeLine("Error: 'rhizo listen " & name & "' is running inside a bash loop ('while' / 'until')!")
        stderr.writeLine("Reason: Coding agent harnesses and task tools ONLY receive output when the process finishes.")
        stderr.writeLine("An infinite shell loop prevents the command from returning, trapping payloads inside the subshell")
        stderr.writeLine("transcript and hanging the parent orchestrator indefinitely.")
        stderr.writeLine("")
        stderr.writeLine("Remedy: Run 'rhizo listen " & name & "' as a SINGLE-SHOT command without any shell loop.")
        stderr.writeLine("When a message arrives, the process exits cleanly (code 0) so the harness can wake your agent.")
        stderr.writeLine("If subsequent messages are expected, re-arm 'rhizo listen' in a new task or subsequent turn.")
        stderr.writeLine("If you explicitly require looping for local debugging, pass '--force'.")
      else:
        stderr.writeLine("Error: Unsupervised detachment detected for 'rhizo listen " & name & "'!")
        stderr.writeLine("Reason: " & reason & ".")
        stderr.writeLine("")
        stderr.writeLine("Backgrounding 'rhizo listen' with '&' or redirecting output to a file breaks supervisor")
        stderr.writeLine("contract and will swallow delivered messages. Never run 'nohup rhizo listen &'!")
        stderr.writeLine("")
        stderr.writeLine("Harness-owned alternatives:")
        stderr.writeLine("- OpenCode: Native in-process fiber listens automatically without blocking.")
        stderr.writeLine("- Antigravity: Launch via run_command(CommandLine=\"rhizo listen " & name & "\", IsDaemon=true).")
        stderr.writeLine("- Claude Code / CLI: Run foreground blocking 'rhizo listen " & name & "' inside a background task.")
        stderr.writeLine("- Synchronous: Run 'rhizo listen " & name & "' directly in foreground.")
        stderr.writeLine("If you explicitly require unsupervised execution, pass '--force'.")
      quit(1)

proc parseDurationSec*(s: string): int =
  let trimmed = s.strip().toLowerAscii
  if trimmed.len == 0: return 0
  if trimmed.endsWith("s"):
    return (try: parseInt(trimmed[0..^2]) except ValueError: 0)
  elif trimmed.endsWith("m"):
    return (try: parseInt(trimmed[0..^2]) * 60 except ValueError: 0)
  elif trimmed.endsWith("h"):
    return (try: parseInt(trimmed[0..^2]) * 3600 except ValueError: 0)
  elif trimmed.endsWith("d"):
    return (try: parseInt(trimmed[0..^2]) * 86400 except ValueError: 0)
  else:
    return (try: parseInt(trimmed) except ValueError: 0)

proc doRemind*(cfg: RhizoConfig, action: string, args: openArray[string]): string =
  var evalArgs: seq[string] = @[cfg.prefix, action]
  for a in args: evalArgs.add(a)
  return runLuaScript(cfg.redisUrl, reminderLua, reminderSha, evalArgs)

proc formatRemindersTable*(jsonStr: string): string =
  try:
    let root = parseJson(jsonStr)
    let node = root.getOrDefault("reminders")
    if node == nil or node.kind != JArray or node.len == 0:
      return "No active reminders."
    var rows: seq[(string, string, string, string, string)] = @[]
    for item in node:
      let id = item.getOrDefault("id").getStr("")
      let priority = item.getOrDefault("priority").getStr("NORMAL")
      let scope = item.getOrDefault("scope").getStr("*")
      let ackCount = item.getOrDefault("ack_count").getInt(0)
      let text = item.getOrDefault("text").getStr("")
      rows.add((id, priority, scope, $ackCount, text))
    result = "REMINDER ID     PRIORITY     SCOPE          ACKS    DIRECTIVE / CONSTRAINT\n"
    result.add("--------------------------------------------------------------------------------------\n")
    for (id, prio, sc, acks, txt) in rows:
      result.add(id.alignLeft(16) & prio.alignLeft(13) & sc.alignLeft(15) & acks.alignLeft(8) & txt & "\n")
    result = result.strip()
  except CatchableError:
    return jsonStr

proc evaluatePiggyback*(cfg: RhizoConfig, agentName: string, maxCap: int = 2): JsonNode =
  try:
    let res = runLuaScript(cfg.redisUrl, reminderLua, reminderSha, [cfg.prefix, "evaluate_piggyback", agentName, $maxCap])
    return parseJson(res)
  except CatchableError:
    return newJObject()

proc doRemindTickFallback*(cfg: RhizoConfig): string =
  let res = runLuaScript(cfg.redisUrl, reminderLua, reminderSha, [cfg.prefix, "tick_candidates"])
  let secret = getSecret(cfg)
  var client = connectRedis(cfg.redisUrl)
  defer: (try: client.close() except CatchableError: discard)
  var count = 0
  try:
    let node = parseJson(res)
    let candidates = node.getOrDefault("candidates")
    if candidates != nil and candidates.kind == JArray:
      for c in candidates:
        let toAgent = c.getOrDefault("to").getStr("")
        let remId = c.getOrDefault("rem_id").getStr("")
        let rtext = c.getOrDefault("text").getStr("")
        let prio = c.getOrDefault("priority").getStr("NORMAL")
        let nowSec = getTime().toUnix()
        let msgId = "msg_rem_" & $client.incr(cfg.prefix & "msg_seq")
        let ts = $nowSec
        let subj = "[STANDALONE ADVISORY: " & remId & " (" & prio & ")]"
        let msgType = "reminder"
        let canonical = msgId & "|system:reminder|" & toAgent & "|" & msgType & "|" & subj & "|" & rtext & "|" & ts
        let sig = computeHmacSha256(secret, canonical)
        var env = newJObject()
        env["id"] = %msgId
        env["from"] = %"system:reminder"
        env["to"] = %toAgent
        env["type"] = %msgType
        env["subject"] = %subj
        env["body"] = %rtext
        env["timestamp"] = %ts
        env["sig"] = %sig
        env["key_id"] = %keyIdOf(secret)
        env["reminder_id"] = %remId
        env["priority"] = %prio
        discard client.rPush(cfg.prefix & "inbox:" & toAgent, $env)
        discard client.hSet(cfg.prefix & "agent:" & toAgent & ":reminder_seen", remId, ts)
        inc count
    return $(%*{"dispatched": count})
  except CatchableError as e:
    return $(%*{"dispatched": 0, "error": e.msg})

# Core Operations
proc doRegister*(cfg: RhizoConfig, name, tags: string, ttl: int = -1, proj: string = "", forceSteal: bool = false,
                 host: string = "", machineId: string = "", osName: string = "", arch: string = "",
                 repoId: string = "", capabilitiesCsv: string = "", writeCapabilities: bool = false): string =
  let effectiveTtl = if ttl > 0: ttl elif cfg.heartbeatTtl > 0: cfg.heartbeatTtl else: 150
  let effectiveProj = if proj.len > 0: proj else: cfg.project
  let stealFlag = if forceSteal or cfg.forceSteal: "1" else: "0"
  if writeCapabilities or host.len > 0 or machineId.len > 0 or osName.len > 0 or arch.len > 0 or repoId.len > 0 or capabilitiesCsv.len > 0:
    return runLuaScript(cfg.redisUrl, registerLua, registerSha, [
      cfg.prefix, sanitizeIdentifier(name), tags, $effectiveTtl, effectiveProj, stealFlag,
      host, machineId, osName, arch, repoId, capabilitiesCsv
    ])
  return runLuaScript(cfg.redisUrl, registerLua, registerSha, [
    cfg.prefix, sanitizeIdentifier(name), tags, $effectiveTtl, effectiveProj, stealFlag
  ])

proc doCheckInbox*(cfg: RhizoConfig, name: string, forceSteal: bool = false): int =
  var client = connectRedis(cfg.redisUrl)
  defer:
    try: client.close() except CatchableError: discard
  var targetName = sanitizeIdentifier(name)
  try:
    let aliasVal = client.hGet(cfg.prefix & "aliases", targetName)
    if aliasVal != redisNil and aliasVal.len > 0:
      targetName = sanitizeIdentifier(aliasVal)
  except CatchableError: discard
  let existingProj = try: client.hGet(cfg.prefix & "agent:" & targetName, "project") except CatchableError: redisNil
  if existingProj != redisNil and existingProj.len > 0 and existingProj.toLowerAscii != cfg.project.toLowerAscii:
    if not (forceSteal or cfg.forceSteal):
      stderr.writeLine("Error: Agent '" & targetName & "' belongs to project '" & existingProj & "'. Check-inbox across projects denied. Pass --force-steal to override.")
      quit(1)
  let inboxKey = cfg.prefix & "inbox:" & targetName
  try:
    return client.lLen(inboxKey)
  except CatchableError:
    return 0

proc detectHarness*(cfg: RhizoConfig): string =
  if getEnv("OPENCODE_SESSION_ID", "").len > 0: return "opencode"
  if getEnv("PI_SESSION_ID", "").len > 0: return "pi"
  if getEnv("CODEX_SESSION_ID", "").len > 0: return "codex"
  if getEnv("EEK_SESSION_ID", "").len > 0: return "eek"
  if getEnv("CLAUDE_CODE", "").len > 0 or getEnv("CLAUDE_PROJECT_ROOT", "").len > 0: return "claude"

  let sid = if cfg.sessionId.len > 0: cfg.sessionId else: getEnv("RHIZO_SESSION_ID", "")
  if sid.startsWith("opencode:"): return "opencode"
  if sid.startsWith("pi:"): return "pi"
  if sid.startsWith("claude:"): return "claude"
  if sid.startsWith("codex:"): return "codex"
  if sid.startsWith("eek:"): return "eek"
  if sid.startsWith("agy:"): return "antigravity"
  if sid.startsWith("cursor:"): return "cursor"
  if sid.startsWith("copilot:"): return "copilot"

  if getEnv("ANTIGRAVITY_APP_DIR", "").len > 0 or getEnv("ANTIGRAVITY_CONVERSATION_ID", "").len > 0: return "antigravity"
  if getEnv("CURSOR_APP", "").len > 0 or getEnv("CURSOR_PROJECT_DIR", "").len > 0: return "cursor"
  if getEnv("GITHUB_COPILOT", "").len > 0: return "copilot"

  return "unknown"

proc bindAgentSessionPubkey*(cfg: RhizoConfig, agentName: string, client: Redis, ttlSec: int = 150, forceRotate: bool = false): string =
  let norm = sanitizeIdentifier(agentName)
  if norm.len == 0: return ""
  if not isCryptoAvailable(): return ""

  var pubHex = ""
  if not forceRotate:
    let existingPriv = loadSessionPrivKey(norm)
    if existingPriv.len == 64:
      pubHex = getSessionPubkeyFromPrivKey(existingPriv)

  if pubHex.len != 64:
    try:
      let kp = generateSessionKeypair()
      saveSessionPrivKey(norm, kp.privHex)
      pubHex = kp.pubHex
    except CatchableError as e:
      stderr.writeLine("[WARNING] Failed to generate session keypair for @" & norm & ": " & e.msg)
      return ""

  if pubHex.len == 64:
    try:
      discard client.hSet(cfg.prefix & "agent:" & norm, "session_pubkey", pubHex)
      discard client.setEx(cfg.prefix & "agent:" & norm & ":session_pubkey", ttlSec, pubHex)
      discard client.hSet(cfg.prefix & "agent:" & norm, "session_pubkey_updated", $getTime().toUnix())
    except CatchableError as e:
      stderr.writeLine("[WARNING] Failed to bind session pubkey to Redis: " & e.msg)

  return pubHex

proc resolveSenderSessionPubkey*(cfg: RhizoConfig, client: Redis, fromAgent: string, cachedPubkey: string = ""): string =
  let normFrom = sanitizeIdentifier(fromAgent)
  if normFrom.len > 0 and client != nil:
    try:
      let rPubHash = client.hGet(cfg.prefix & "agent:" & normFrom, "session_pubkey")
      if rPubHash != redisNil and rPubHash.len == 64:
        return rPubHash
      let rPubKey = client.get(cfg.prefix & "agent:" & normFrom & ":session_pubkey")
      if rPubKey != redisNil and rPubKey.len == 64:
        return rPubKey
    except CatchableError:
      discard
  if cachedPubkey.len == 64:
    return cachedPubkey
  return ""

proc syncSessionRegistry*(client: Redis, cfg: RhizoConfig, agentNameParam: string = "", convIdParam: string = "", harnessParam: string = "", explicitBind: bool = false): bool =
  var rClient = client
  var closeClient = false
  if rClient == nil:
    try:
      rClient = openRedisClient(cfg.redisUrl)
      closeClient = true
    except CatchableError:
      return false
  defer:
    if closeClient and rClient != nil:
      try: rClient.close() except CatchableError: discard

  let myMid = getMachineId()
  let myHost = getHostNameStr()
  let nowEpoch = getTime().toUnix()
  let nowIso = now().utc.format("yyyy-MM-dd'T'HH:mm:ss'Z'")

  # 1. Resolve Harness
  var harness = harnessParam.toLowerAscii.strip()
  if harness.len == 0:
    if convIdParam.startsWith("agy:") or convIdParam.startsWith("antigravity:"):
      harness = "antigravity"
    elif convIdParam.startsWith("opencode:"):
      harness = "opencode"
    elif convIdParam.startsWith("pi:"):
      harness = "pi"
    elif getEnv("OPENCODE_SESSION_ID", "").len > 0 or getEnv("RHIZO_SESSION_ID", "").startsWith("opencode:"):
      harness = "opencode"
    elif getEnv("PI_SESSION_ID", "").len > 0 or getEnv("RHIZO_SESSION_ID", "").startsWith("pi:"):
      harness = "pi"
    elif getEnv("ANTIGRAVITY_CONVERSATION_ID", "").len > 0 or getEnv("ANTIGRAVITY_LS_ADDRESS", "").len > 0:
      harness = "antigravity"
    else:
      harness = detectHarness(cfg)

  # 2. Host-wide Antigravity Cache (rhizo:agy_host:<machine_id>)
  let lsAddr = getEnv("ANTIGRAVITY_LS_ADDRESS", "").strip()
  let csrfToken = getEnv("ANTIGRAVITY_CSRF_TOKEN", "").strip()
  let projId = getEnv("ANTIGRAVITY_PROJECT_ID", "").strip()
  var agyExe = getEnv("ANTIGRAVITY_AGENTAPI_EXE", "").strip()
  if agyExe.len == 0:
    let defaultAgy = getHomeDir() / ".gemini" / "antigravity" / "bin" / (when defined(windows): "agentapi.exe" else: "agentapi")
    if fileExists(defaultAgy): agyExe = defaultAgy
    else: agyExe = findExe("agentapi")

  if lsAddr.len > 0 and csrfToken.len > 0:
    try:
      let hostKey = cfg.prefix & "agy_host:" & myMid
      discard rClient.hSet(hostKey, "ls_address", lsAddr)
      discard rClient.hSet(hostKey, "csrf_token", csrfToken)
      if projId.len > 0: discard rClient.hSet(hostKey, "project_id", projId)
      if agyExe.len > 0: discard rClient.hSet(hostKey, "agy_exe", agyExe)
      discard rClient.hSet(hostKey, "updated_at", $nowEpoch)
      discard rClient.hSet(hostKey, "updated_at_iso", nowIso)
      discard rClient.hSet(hostKey, "host", myHost)
    except CatchableError:
      discard

  # 3. Resolve Session / Conversation ID
  var convId = convIdParam.strip()
  if convId.startsWith("agy:"): convId = convId.substr(4)
  elif convId.startsWith("antigravity:"): convId = convId.substr(12)
  elif convId.startsWith("opencode:"): convId = convId.substr(9)
  elif convId.startsWith("pi:"): convId = convId.substr(3)
  if convId.len == 0:
    if harness == "antigravity":
      convId = getEnv("ANTIGRAVITY_CONVERSATION_ID", "").strip()
      if convId.startsWith("agy:"): convId = convId.substr(4)
      elif convId.startsWith("antigravity:"): convId = convId.substr(12)
    elif harness == "opencode":
      convId = getEnv("OPENCODE_SESSION_ID", "").strip()
      if convId.startsWith("opencode:"): convId = convId.substr(9)
    elif harness == "pi":
      convId = getEnv("PI_SESSION_ID", "").strip()
      if convId.startsWith("pi:"): convId = convId.substr(3)
    else:
      convId = if cfg.sessionId.len > 0: cfg.sessionId else: getEnv("RHIZO_SESSION_ID", "").strip()

  # 4. Resolve Existing Owner in Redis for convId (with JSON parsing)
  var mappedOwner = ""
  if convId.len > 0:
    try:
      let keysToTry = if harness == "antigravity": @["agy:" & convId, "antigravity:" & convId]
                      else: @[harness & ":" & convId]
      for k in keysToTry:
        let mapped = rClient.hGet(cfg.prefix & "sessions", k)
        if mapped != redisNil and mapped.len > 0:
          try:
            let mNode = parseJson(mapped)
            if mNode.kind == JObject and mNode.hasKey("agent"):
              mappedOwner = sanitizeIdentifier(mNode["agent"].getStr(""))
            elif mNode.kind == JString:
              mappedOwner = sanitizeIdentifier(mNode.getStr(""))
          except CatchableError:
            mappedOwner = sanitizeIdentifier(mapped)
          if mappedOwner.len > 0: break
    except CatchableError: discard

  # Anti-Hijacking Guard:
  # When explicitBind is false and convId is already bound to mappedOwner,
  # if agentNameParam is specified for a different agent, DO NOT bind convId to agentNameParam!
  let requestedAgent = sanitizeIdentifier(agentNameParam)
  var canBindConv = true
  if not explicitBind and mappedOwner.len > 0 and requestedAgent.len > 0 and requestedAgent != mappedOwner:
    canBindConv = false

  var agentName = if requestedAgent.len > 0: requestedAgent
                  elif mappedOwner.len > 0: mappedOwner
                  else: ""

  if agentName.len == 0:
    let envAgent = getEnv("RHIZO_AGENT_ID", getEnv("RHIZO_AGENT_NAME", "")).strip()
    if envAgent.len > 0:
      agentName = sanitizeIdentifier(envAgent)

  if agentName.len == 0:
    agentName = sanitizeIdentifier(getActiveAgentName(cfg, "", fallbackDefault = false))

  if agentName.len == 0:
    return true # Host credentials already updated

  let agentKey = cfg.prefix & "agent:" & agentName

  # 5. Update agent fields & bidirectional session maps
  try:
    if convId.len > 0 and canBindConv:
      let sessionKey = if harness == "antigravity": "agy:" & convId else: harness & ":" & convId
      if harness == "antigravity":
        discard rClient.hSet(agentKey, "agy_conversation_id", convId)
      discard rClient.hSet(agentKey, "session_id", convId)

      var entry = newJObject()
      entry["agent"] = %agentName
      entry["session_id"] = %sessionKey
      if cfg.project.len > 0: entry["project"] = %cfg.project
      let curDir = getCurrentDir()
      if curDir.len > 0: entry["cwd"] = %curDir
      entry["updated_at"] = %nowIso
      discard rClient.hSet(cfg.prefix & "sessions", sessionKey, $entry)
      discard rClient.hSet(cfg.prefix & "agent_sessions", agentName, sessionKey)

    if lsAddr.len > 0: discard rClient.hSet(agentKey, "agy_ls_address", lsAddr)
    if csrfToken.len > 0: discard rClient.hSet(agentKey, "agy_csrf_token", csrfToken)
    if projId.len > 0: discard rClient.hSet(agentKey, "agy_project_id", projId)
    if agyExe.len > 0: discard rClient.hSet(agentKey, "agy_agentapi_exe", agyExe)

    if harness.len > 0: discard rClient.hSet(agentKey, "harness", harness)
    discard rClient.hSet(agentKey, "cwd", getCurrentDir())
    discard rClient.hSet(agentKey, "host", myHost)
    discard rClient.hSet(agentKey, "machine_id", myMid)
    discard rClient.hSet(agentKey, "updated_at", $nowEpoch)
    let curVerNotified = rClient.hGet(agentKey, "last_version_notified:rhizo")
    if curVerNotified == redisNil or curVerNotified.len == 0:
      discard rClient.hSet(agentKey, "last_version_notified:rhizo", RhizoVersion)
      discard rClient.hSet(agentKey, "last_version_notified_at:rhizo", nowIso)
    discard rClient.sAdd(cfg.prefix & "active_agents", agentName)
  except CatchableError:
    return false

  return true

proc checkAutoSyncSessionRegistry*(cfg: RhizoConfig, client: Redis = nil, agentName: string = "") =
  when defined(inProcessTest):
    return
  if getEnv("RHIZO_TEST", "").len > 0 or getEnv("PYTEST_CURRENT_TEST", "").len > 0:
    return
  if getEnv("ANTIGRAVITY_LS_ADDRESS", "").len > 0 or
     getEnv("ANTIGRAVITY_CONVERSATION_ID", "").len > 0 or
     getEnv("OPENCODE_SESSION_ID", "").len > 0 or
     getEnv("PI_SESSION_ID", "").len > 0:
    discard syncSessionRegistry(client, cfg, agentName)
  if getEnv("ANTIGRAVITY_LS_ADDRESS", "").len > 0 or
     getEnv("ANTIGRAVITY_CONVERSATION_ID", "").len > 0:
    discard ensureRouterDaemonAlive(cfg, client)

proc resolveProjectLeader*(cfg: RhizoConfig, targetRole: string, fromAgent: string): string =
  ## Resolves @orchestrator or @lead to the active leader of the sender's project.
  ## If held, routes directly to the active project lead of the sender's project.
  ## Falls back to global cluster query only if sender's project is unspecified.
  var client: Redis
  try:
    client = connectRedis(cfg.redisUrl)
  except CatchableError:
    return ""
  defer: (try: client.close() except CatchableError: discard)

  let normFrom = sanitizeIdentifier(fromAgent)
  let normRole = sanitizeIdentifier(targetRole).toLowerAscii # "orchestrator" or "lead"

  # 1. Determine sender's project from agent metadata or local config
  var senderProj = ""
  if cfg.project.len > 0 and cfg.project != "default":
    senderProj = cfg.project.strip().toLowerAscii
  elif normFrom.len > 0:
    try:
      let p = client.hGet(cfg.prefix & "agent:" & normFrom, "project")
      if p != redisNil and p.len > 0 and p.toLowerAscii != "default":
        senderProj = p.strip().toLowerAscii
    except CatchableError:
      discard

  if senderProj.len == 0:
    let envP = getEnv("RHIZO_PROJECT", "").strip().toLowerAscii
    if envP.len > 0 and envP != "default":
      senderProj = envP

  proc queryLeaderLease(roleKey: string): string =
    try:
      let statusRes = runLuaScript(cfg.redisUrl, leaderLua, leaderSha, [cfg.prefix, "status", roleKey])
      if not statusRes.startsWith("ERR:"):
        let pj = parseJson(statusRes)
        if pj.getOrDefault("status").getStr("") == "active":
          let leader = pj.getOrDefault("leader").getStr("").toLowerAscii
          if leader.len > 0:
            return leader
    except CatchableError:
      discard
    return ""

  # 2. If sender's project is specified, resolve strictly within sender's project!
  if senderProj.len > 0:
    var l = queryLeaderLease("orchestrator:" & senderProj)
    if l.len > 0: return l

    if normRole == "lead":
      l = queryLeaderLease("lead:" & senderProj)
      if l.len > 0: return l

    # Fallback within same project: find active agent with orchestrator or lead tag
    try:
      let agents = client.sMembers(cfg.prefix & "active_agents")
      for a in agents:
        let aClean = a.toLowerAscii
        let aProj = client.hGet(cfg.prefix & "agent:" & aClean, "project")
        if aProj != redisNil and aProj.toLowerAscii == senderProj:
          let tagsStr = client.hGet(cfg.prefix & "agent:" & aClean, "tags")
          if tagsStr != redisNil and ("orchestrator" in tagsStr.toLowerAscii or "lead" in tagsStr.toLowerAscii):
            return aClean
    except CatchableError:
      discard

    # DO NOT fall back to global cluster query when project is specified (prevents cross-project leakage)
    return ""

  # 3. Only fall back to global cluster query if project is unspecified
  var globalLeader = queryLeaderLease("orchestrator")
  if globalLeader.len > 0: return globalLeader
  if normRole == "lead":
    globalLeader = queryLeaderLease("lead")
    if globalLeader.len > 0: return globalLeader

  try:
    let agents = client.sMembers(cfg.prefix & "active_agents")
    for a in agents:
      let aClean = a.toLowerAscii
      let tagsStr = client.hGet(cfg.prefix & "agent:" & aClean, "tags")
      if tagsStr != redisNil and ("orchestrator" in tagsStr.toLowerAscii or "lead" in tagsStr.toLowerAscii):
        return aClean
  except CatchableError:
    discard

  return ""

proc doHeartbeat*(cfg: RhizoConfig, agentName: string): string =
  let name = getActiveAgentName(cfg, agentName, fallbackDefault = false)
  if name.len == 0:
    stderr.writeLine("Error: No agent name specified. Run 'rhizo open <name>', pass the agent name, or export RHIZO_AGENT_NAME=<name>.")
    quit(1)
  let hbTtl = if cfg.heartbeatTtl > 0: cfg.heartbeatTtl else: 150
  var client = connectRedis(cfg.redisUrl)
  defer: (try: client.close() except CatchableError: discard)
  discard client.setEx(cfg.prefix & "heartbeat:" & name, hbTtl, "1")
  let nowSec = getTime().toUnix()
  discard client.hSet(cfg.prefix & "agent:" & name, "last_seen", $nowSec)
  let pubHex = bindAgentSessionPubkey(cfg, name, client, hbTtl)
  var resObj = newJObject()
  resObj["status"] = %"OK"
  resObj["agent"] = %name
  resObj["heartbeat_ttl"] = %hbTtl
  if pubHex.len > 0:
    resObj["session_pubkey"] = %pubHex
  return $resObj

proc checkAndMintAuditTicket*(cfg: RhizoConfig, client: Redis, auditorName: string, parsed: JsonNode): tuple[isSubmitted: bool, taskId: string, ticketHex: string]
proc printAuditTicketBanner*(auditorName, taskId, ticketHex: string)
proc extractTaskId*(subject: string, body: string = ""): string
proc doTask*(cfg: RhizoConfig, action: string, args: openArray[string]): string

proc doDrain*(cfg: RhizoConfig, name: string, count: int = 50, format: string = "json", forceSteal: bool = false, peek: bool = false): string =
  var client = connectRedis(cfg.redisUrl)
  defer:
    try: client.close() except CatchableError: discard
  let stealFlag = if forceSteal or cfg.forceSteal: "1" else: "0"
  var argSeq: seq[string] = @[cfg.prefix, sanitizeIdentifier(name), $count, cfg.project, stealFlag]
  let targetSha = if peek: peekSha else: drainSha
  let targetLua = if peek: peekLua else: drainLua
  var resp: RedisValue
  try:
    resp = client.evalSha(targetSha, @[], argSeq)
  except RedisError as e:
    if "NOSCRIPT" in e.msg:
      try:
        resp = client.eval(targetLua, @[], argSeq)
      except CatchableError as e2:
        if "ERR_CROSS_PROJECT" in e2.msg:
          stderr.writeLine("Error: " & e2.msg)
        else:
          stderr.writeLine("Redis error: " & e2.msg)
        quit(1)
    else:
      if "ERR_CROSS_PROJECT" in e.msg:
        stderr.writeLine("Error: " & e.msg)
      else:
        stderr.writeLine("Redis error: " & e.msg)
      quit(1)
  except CatchableError as e:
    if "ERR_CROSS_PROJECT" in e.msg:
      stderr.writeLine("Error: " & e.msg)
    else:
      stderr.writeLine("Redis error: " & e.msg)
    quit(1)

  var rawList: seq[string] = @[]
  if resp.kind == vkList:
    for item in resp.listVal:
      if item.kind in [vkString, vkStatus]:
        rawList.add(item.strVal)

  if format == "raw":
    var rawArr = newJArray()
    for s in rawList:
      try:
        rawArr.add(parseJson(s))
      except CatchableError:
        rawArr.add(%s)
    return $rawArr

  let secret = getSecret(cfg)
  var validMessages: seq[JsonNode] = @[]

  for payloadStr in rawList:
    var parsed: JsonNode
    try:
      parsed = parseJson(payloadStr.strip())
    except JsonParsingError:
      stderr.writeLine("[RHIZO SECURITY] WARNING: Dropping non-JSON payload from inbox")
      continue

    let id = parsed.getOrDefault("id").getStr("")
    let fromAgent = parsed.getOrDefault("from").getStr("")
    let toAgent = parsed.getOrDefault("to").getStr("")
    let msgType = parsed.getOrDefault("type").getStr("")
    let subject = parsed.getOrDefault("subject").getStr("")
    let body = parsed.getOrDefault("body").getStr("")
    let ts = parsed.getOrDefault("timestamp").getStr("")
    let sig = parsed.getOrDefault("sig").getStr("")
    let isEncrypted = parsed.getOrDefault("encrypted").getBool(false)

    # Validate HMAC (accounting for transparent rerouting if present)
    let originalTo = parsed.getOrDefault("original_recipient").getStr(parsed.getOrDefault("rerouted_from").getStr(toAgent))
    let canonical = id & "|" & fromAgent & "|" & originalTo & "|" & msgType & "|" & subject & "|" & body & "|" & ts
    let (hmacOk, hmacDiag) = verifyEnvelopeHmac(secret, canonical, sig, parsed.getOrDefault("key_id").getStr(""))
    if not hmacOk:
      stderr.writeLine("[RHIZO SECURITY] WARNING: " & hmacRejectReason(hmacDiag, "Dropping unauthenticated/tampered message") & " (ID: " & id & ")")
      continue

    # Verify Ed25519 Session Signature if present
    let sessionSig = parsed.getOrDefault("session_sig").getStr("")
    if sessionSig.len > 0 and isCryptoAvailable():
      let senderPubHex = resolveSenderSessionPubkey(cfg, client, fromAgent, parsed.getOrDefault("session_pubkey").getStr(""))

      if senderPubHex.len == 64:
        if not verifyPayload(senderPubHex, canonical, sessionSig):
          stderr.writeLine("[RHIZO SECURITY] WARNING: Dropping message with INVALID Ed25519 session signature (ID: " & id & ", sender: @" & fromAgent & ")")
          continue
        else:
          parsed["session_verified"] = %true
      else:
        stderr.writeLine("[RHIZO SECURITY] WARNING: Message has session_sig but no authoritative public key found for @" & fromAgent)

    # Authenticated! Decrypt if required
    if isEncrypted:
      try:
        let decryptedBody = decryptAes(body, secret, cfg)
        parsed["body"] = %decryptedBody
        parsed["encrypted"] = %false
      except ValueError as e:
        stderr.writeLine("[RHIZO SECURITY] WARNING: Dropping corrupted/undecryptable message: " & e.msg & " (ID: " & id & ")")
        continue
    let mockOffset = try:
      let v = client.get(cfg.prefix & "mock_time_offset")
      if v != redisNil and v.len > 0: parseInt(v) else: 0
    except CatchableError: 0
    let msgUnix = parseIsoOrUnix(ts)
    if msgUnix > 0:
      let nowSec = getTime().toUnix() + mockOffset
      let elapsedSec = max(0.int64, nowSec - msgUnix)
      let ageHuman = if elapsedSec < 60: $elapsedSec & "s"
                     elif elapsedSec < 3600: $(elapsedSec div 60) & "m"
                     else: $(elapsedSec div 3600) & "h"
      parsed["elapsed_seconds"] = %elapsedSec
      parsed["age_human"] = %ageHuman
      if elapsedSec >= 3600:
        parsed["is_stale"] = %true
        let verb = if peek: "peeked" else: "drained"
        stderr.writeLine("⚠️  [RHIZO WARNING] Stale message " & verb & "! Age: " & ageHuman & " (sent at " & ts & ").")
      else:
        parsed["is_stale"] = %false

    if not peek:
      let (isSubmitted, submittedTaskId, ticketHex) = checkAndMintAuditTicket(cfg, client, name, parsed)
      if isSubmitted:
        printAuditTicketBanner(name, submittedTaskId, ticketHex)
      let rawMsgType = msgType.toLowerAscii()
      let toField = toAgent.strip().toLowerAscii()
      let isBroadcastMsg = (toField == "*" or toField == "all" or toField == "" or toField.startsWith("@"))
      let isCompleteFlag = parsed.getOrDefault("complete").getBool(false) or (rawMsgType == "complete")
      if (rawMsgType in ["task", "work"]) and not isBroadcastMsg and not isCompleteFlag:
        var effectiveTaskId = parsed.getOrDefault("task_id").getStr("")
        let effBody = parsed.getOrDefault("body").getStr(body)
        if effectiveTaskId.len == 0:
          effectiveTaskId = extractTaskId(subject, effBody)
        if effectiveTaskId.len == 0:
          effectiveTaskId = id
        try:
          discard doTask(cfg, "deliver", [effectiveTaskId, name, "900", subject, effBody])
        except CatchableError:
          discard

    validMessages.add(parsed)

  if format == "hook":
    if validMessages.len == 0:
      return ""
    var lines: seq[string] = @[]
    let plural = if validMessages.len == 1: "1 new message" else: $validMessages.len & " new messages"
    let headerAction = if peek: " peeked (unread)" else: " received"
    lines.add("[RHIZO BUS] " & plural & headerAction & " on inbox for '" & name & "':")
    for m in validMessages:
      let fromA = m.getOrDefault("from").getStr("unknown")
      let subj = m.getOrDefault("subject").getStr("")
      let body = m.getOrDefault("body").getStr("")
      let urgency = m.getOrDefault("urgency").getStr("soon")
      let msgType = m.getOrDefault("type").getStr("task")
      let host = m.getOrDefault("host").getStr("")
      var header = "- From @" & fromA
      if host.len > 0: header.add(" [host: " & host & "]")
      if subj.len > 0: header.add(" (subject: \"" & subj & "\")")
      header.add(" [type: " & msgType & ", urgency: " & urgency & "]:")
      lines.add(header)
      lines.add("  " & body.replace("\n", "\n  "))
    if validMessages.len > 0 and not peek:
      let harness = detectHarness(cfg)
      lines.add("")
      lines.add("[RHIZO NEXT-STEP ACTION]:")
      lines.add("- After completing the task, reply using:")
      lines.add("  rhizo reply --to <sender> --subject \"Re: <subj>\" --body \"<result>\" --reply-to \"<id>\"")
      if harness in ["opencode", "pi"]:
        lines.add("- Note: Extension fiber automatically receives new tasks; DO NOT run a blocking 'rhizo listen'.")
      elif harness == "codex":
        lines.add("- Codex Idle Quiescence: Arm a supervised single-shot listener ('rhizo listen <agent>'); senders resume idle turns via native RHIZO_WAKE.")
      else:
        lines.add("- If you must immediately await the next task, append --listen:")
        lines.add("  rhizo reply ... --listen")
        if harness in ["claude", "cursor", "copilot"]:
          lines.add("- Autonomous Stop Hooks: Ensure stop hook is installed via 'rhizo hook install --claude' or append --listen.")
        elif harness == "antigravity":
          lines.add("- Antigravity: Re-arm reactive listener via run_command(..., IsDaemon=true) or append --listen.")
      lines.add("- If disconnecting or shutting down, unregister cleanly:")
      lines.add("  rhizo close " & name)
      lines.add("- See SKILL.md Step 2 for complete harness-specific integration playbooks.")
    return lines.join("\n")

  if validMessages.len > 0 and not peek:
    let piggy = evaluatePiggyback(cfg, name, 2)
    let rems = piggy.getOrDefault("reminders")
    if rems != nil and rems.kind == JArray and rems.len > 0:
      for m in validMessages:
        m["reminders"] = rems

  # If caller explicitly asked for 1 message, return single JSON object
  if count == 1:
    if validMessages.len == 1:
      return $validMessages[0]
    else:
      return ""

  # Default for count > 1: return JSON array
  var arr = newJArray()
  for m in validMessages:
    arr.add(m)
  return $arr

proc doInbox*(cfg: RhizoConfig, name: string, count: int = 50, format: string = "json", forceSteal: bool = false, peek: bool = false): string =
  doDrain(cfg, name, count, format, forceSteal, peek)

proc doUnregister*(cfg: RhizoConfig, name: string): string =
  let normName = name.toLowerAscii
  let saved = loadCurrentAgent()
  if saved.toLowerAscii == normName or normName.len == 0:
    clearCurrentAgent()
  let sid = if cfg.sessionId.len > 0: cfg.sessionId else: getEnv("RHIZO_SESSION_ID", "")
  if sid.len > 0:
    removeLocalSessionMapping(sid)
    removeRedisSessionMapping(cfg, sid, normName)
  var closedProj = cfg.project
  var closedHarness = detectHarness(cfg)
  var closedConvId = ""
  try:
    var client = openRedisClient(cfg.redisUrl)
    defer: (try: client.close() except CatchableError: discard)
    let p = client.hGet(cfg.prefix & "agent:" & normName, "project")
    if p != redisNil and p.len > 0: closedProj = p
    let h = client.hGet(cfg.prefix & "agent:" & normName, "harness")
    if h != redisNil and h.len > 0: closedHarness = h
    let c = client.hGet(cfg.prefix & "agent:" & normName, "agy_conversation_id")
    if c != redisNil and c.len > 0: closedConvId = c
    discard client.del(@[cfg.prefix & "listener:" & normName])
  except CatchableError:
    discard
  result = runLuaScript(cfg.redisUrl, unregisterLua, unregisterSha, [cfg.prefix, normName])
  if result == "OK":
    appendJournalEntry(
      event = "agent_closed",
      source = "rhizo",
      project = closedProj,
      agent = normName,
      harness = closedHarness,
      conversationId = closedConvId,
      summary = "Closed agent @" & normName,
      details = newJNull(),
      redisUrl = cfg.redisUrl,
      redisPrefix = cfg.prefix
    )

proc cleanupOldTmpFiles*() =
  let tmpDir = getHomeDir() / ".config" / "rhizo" / "tmp"
  if dirExists(tmpDir):
    let nowUnix = getTime().toUnix()
    for kind, path in walkDir(tmpDir):
      if kind == pcFile and path.endsWith(".tmp"):
        try:
          let info = getFileInfo(path)
          if nowUnix - info.lastWriteTime.toUnix() > 3600:
            removeFile(path)
        except OSError:
          discard

proc buildShutdownPayload*(cfg: RhizoConfig, reason: string = "bus shutdown"): string =
  let secret = getSecret(cfg)
  let id = "msg_shutdown_" & $getTime().toUnix()
  let ts = now().utc.format("yyyy-MM-dd'T'HH:mm:ss'Z'")
  let canonical = id & "|system|*|shutdown|Shutdown|" & reason & "|" & ts
  let sig = computeHmacSha256(secret, canonical)
  var node = newJObject()
  node["id"] = %id
  node["from"] = %"system"
  node["to"] = %"*"
  node["type"] = %"shutdown"
  node["subject"] = %"Shutdown"
  node["body"] = %reason
  node["timestamp"] = %ts
  node["sig"] = %sig
  node["key_id"] = %keyIdOf(secret)
  return $node

proc doNuke*(cfg: RhizoConfig, asJson: bool = false): string =
  clearCurrentAgent()
  cleanupOldTmpFiles()
  let shutdownPayload = buildShutdownPayload(cfg, "rhizo nuke initiated")

  # 1. Notify listeners so BLPOP unblocks immediately
  let notifyRes = runLuaScript(cfg.redisUrl, resetLua, resetSha, [cfg.prefix, "notify", "*", shutdownPayload])
  var closedAgents: seq[string] = @[]
  try:
    let nj = parseJson(notifyRes)
    if nj.hasKey("closed_agents"):
      for a in nj["closed_agents"]:
        closedAgents.add(a.getStr())
  except CatchableError:
    discard

  if closedAgents.len > 0:
    sleep(50)

  # 2. Purge all keys
  let res = runLuaScript(cfg.redisUrl, resetLua, resetSha, [cfg.prefix, "purge", "*", ""])
  if res.startsWith("ERR:"):
    stderr.writeLine(res)
    quit(1)

  var deletedCount = 0
  try:
    deletedCount = parseJson(res)["deleted_keys"].getInt()
  except CatchableError:
    discard

  if asJson:
    var j = %*{
      "status": "ok",
      "mode": "nuke",
      "closed_agents": closedAgents,
      "deleted_keys": deletedCount
    }
    return $j
  else:
    return "Nuked namespace '" & cfg.prefix & "': closed " & $closedAgents.len & " agents, deleted " & $deletedCount & " keys."

proc doReset*(cfg: RhizoConfig, optProject: string = "", forceAll: bool = false, asJson: bool = false): string =
  cleanupOldTmpFiles()
  if forceAll:
    return doNuke(cfg, asJson)

  let proj = if optProject.len > 0: optProject.strip().toLowerAscii
             elif cfg.project.len > 0: cfg.project.strip().toLowerAscii
             else: ""

  if proj.len == 0:
    return doNuke(cfg, asJson)

  let saved = loadCurrentAgent()
  if saved.startsWith(proj & "-") or saved == proj:
    clearCurrentAgent()

  let shutdownPayload = buildShutdownPayload(cfg, "rhizo reset initiated for project " & proj)

  # 1. Notify project listeners so BLPOP unblocks
  let notifyRes = runLuaScript(cfg.redisUrl, resetLua, resetSha, [cfg.prefix, "notify", proj, shutdownPayload])
  var closedAgents: seq[string] = @[]
  try:
    let nj = parseJson(notifyRes)
    if nj.hasKey("closed_agents"):
      for a in nj["closed_agents"]:
        closedAgents.add(a.getStr())
  except CatchableError:
    discard

  if saved.len > 0 and (saved in closedAgents):
    clearCurrentAgent()
    let sid = if cfg.sessionId.len > 0: cfg.sessionId else: getEnv("RHIZO_SESSION_ID", "")
    if sid.len > 0:
      removeLocalSessionMapping(sid)
      removeRedisSessionMapping(cfg, sid, saved)

  if closedAgents.len > 0:
    sleep(50)

  # 2. Purge project keys
  let res = runLuaScript(cfg.redisUrl, resetLua, resetSha, [cfg.prefix, "purge", proj, ""])
  if res.startsWith("ERR:"):
    stderr.writeLine(res)
    quit(1)

  var deletedCount = 0
  try:
    deletedCount = parseJson(res)["deleted_keys"].getInt()
  except CatchableError:
    discard

  if asJson:
    var j = %*{
      "status": "ok",
      "mode": "project",
      "project": proj,
      "closed_agents": closedAgents,
      "deleted_keys": deletedCount
    }
    return $j
  else:
    return "Reset project '" & proj & "' in namespace '" & cfg.prefix & "': closed " & $closedAgents.len & " agents, deleted " & $deletedCount & " keys."

proc doTag*(cfg: RhizoConfig, name, action, tags: string): string =
  let normName = name.toLowerAscii
  result = runLuaScript(cfg.redisUrl, tagLua, tagSha, [cfg.prefix, normName, action.toLowerAscii, tags])
  if not result.startsWith("ERR"):
    let repoId = resolveRepoId(findGitOrWorkspaceRoot(getCurrentDir()))
    if repoId.len > 0:
      try:
        var client = connectRedis(cfg.redisUrl)
        defer: (try: client.close() except CatchableError: discard)
        discard client.hSet(cfg.prefix & "agent:" & normName, "repo_id", repoId)
      except CatchableError:
        discard

proc formatDirectory*(raw: string): string =
  if raw.strip().len == 0:
    return "No agents found."
  var lines = raw.strip().splitLines()
  var rows: seq[tuple[name, proj, status, listener, state, platform, tags, caps, host, machineId, repoId, activity: string]] = @[]
  for line in lines:
    let trimmed = line.strip()
    if trimmed.len == 0:
      continue
    try:
      let node = parseJson(trimmed)
      if node.kind == JObject:
        let name = node.getOrDefault("agent").getStr("")
        let isAlive = (node.getOrDefault("alive").getInt(0) == 1)
        let tags = node.getOrDefault("tags").getStr("")
        let rawState = node.getOrDefault("state").getStr("")
        let state = if rawState.len > 0: rawState.toUpperAscii else: "IDLE"
        let activity = node.getOrDefault("activity").getStr("").strip()
        let hasListener = (node.getOrDefault("has_listener").getInt(0) == 1)
        let elapsedSec = node.getOrDefault("elapsed").getInt(0)
        let proj = node.getOrDefault("project").getStr("").strip()
        let host = node.getOrDefault("host").getStr("").strip()
        let machineId = node.getOrDefault("machine_id").getStr("").strip()
        let osName = node.getOrDefault("os").getStr("").strip()
        let arch = node.getOrDefault("arch").getStr("").strip()
        let repoId = node.getOrDefault("repo_id").getStr("").strip()
        let caps = node.getOrDefault("capabilities").getStr("").strip()

        let statusStr = if isAlive: "ACTIVE"
                        elif elapsedSec < 60: "STALE (" & $elapsedSec & "s)"
                        elif elapsedSec < 3600: "STALE (" & $(elapsedSec div 60) & "m)"
                        else: "STALE (" & $(elapsedSec div 3600) & "h)"

        let listenerStr = if hasListener: "LISTENING"
                          elif isAlive: "DETACHED"
                          else: "NO_LISTENER"

        let platformStr = if osName.len > 0 and arch.len > 0: osName & "/" & arch
                          elif osName.len > 0: osName
                          elif arch.len > 0: arch
                          else: ""

        rows.add((name, proj, statusStr, listenerStr, state, platformStr, tags, caps, host, machineId, repoId, activity))
        continue
    except JsonParsingError:
      discard
    rows.add((trimmed, "", "", "", "", "", "", "", "", "", "", ""))

  if rows.len == 0:
    return "No agents found."

  result = "AGENT               PROJECT         STATUS           LISTENER     STATE        PLATFORM        TAGS                CAPS                HOST                MACHINE_ID                           REPO                            ACTIVITY\n"
  result.add("---------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------\n")
  for row in rows:
    result.add(
      row.name.alignLeft(20) &
      row.proj.alignLeft(16) &
      row.status.alignLeft(17) &
      row.listener.alignLeft(13) &
      row.state.alignLeft(13) &
      row.platform.alignLeft(16) &
      row.tags.alignLeft(20) &
      row.caps.alignLeft(20) &
      row.host.alignLeft(20) &
      row.machineId.alignLeft(37) &
      row.repoId.alignLeft(32) &
      row.activity & "\n"
    )
  result = result.strip()

proc formatDirectoryJson*(raw: string): string =
  var list = newJArray()
  if raw.strip().len > 0:
    for line in raw.strip().splitLines():
      let trimmed = line.strip()
      if trimmed.len == 0:
        continue
      try:
        let node = parseJson(trimmed)
        if node.kind != JObject:
          continue
        var obj = newJObject()
        let isAlive = (node.getOrDefault("alive").getInt(0) == 1)
        let hasListener = (node.getOrDefault("has_listener").getInt(0) == 1)
        let elapsedSec = node.getOrDefault("elapsed").getInt(0)
        let proj = node.getOrDefault("project").getStr("").strip()
        let tagsCsv = node.getOrDefault("tags").getStr("")
        let rawState = node.getOrDefault("state").getStr("")
        let capsCsv = node.getOrDefault("capabilities").getStr("").strip()

        obj["agent"] = %node.getOrDefault("agent").getStr("")
        if proj.len > 0:
          obj["project"] = %proj
        obj["status"] = %(if isAlive: "ACTIVE" else: "STALE")
        var tagArr = newJArray()
        if tagsCsv.len > 0:
          for t in tagsCsv.split(','):
            let tr = t.strip()
            if tr.len > 0: tagArr.add(%tr)
        obj["tags"] = tagArr
        obj["state"] = %(if rawState.len > 0: rawState.toUpperAscii else: "IDLE")
        obj["activity"] = %node.getOrDefault("activity").getStr("").strip()
        obj["listener"] = %(if hasListener: "LISTENING" elif isAlive: "DETACHED" else: "NO_LISTENER")
        obj["elapsed_seconds"] = %elapsedSec
        obj["host"] = %node.getOrDefault("host").getStr("").strip()
        obj["machine_id"] = %node.getOrDefault("machine_id").getStr("").strip()
        obj["os"] = %node.getOrDefault("os").getStr("").strip()
        obj["arch"] = %node.getOrDefault("arch").getStr("").strip()
        obj["repo_id"] = %node.getOrDefault("repo_id").getStr("").strip()
        var capArr = newJArray()
        if capsCsv.len > 0:
          for c in capsCsv.split(','):
            let cr = c.strip()
            if cr.len > 0: capArr.add(%cr)
        obj["capabilities"] = capArr
        list.add(obj)
      except JsonParsingError:
        discard
  return $list

proc doDirectory*(cfg: RhizoConfig, filterTag: string = "", asJson: bool = false): string =
  let raw = runLuaScript(cfg.redisUrl, directoryLua, directorySha, [cfg.prefix, filterTag.toLowerAscii])
  if asJson:
    return formatDirectoryJson(raw)
  return formatDirectory(raw)

proc doListen*(cfg: RhizoConfig, name: string, timeoutSec: int = -1, notify: bool = false, quiet: bool = false, force: bool = false, continuous: bool = false, rosterGuard: bool = false, agyEar: bool = false, forceBlocking: bool = false)
proc doRouter*(cfg: RhizoConfig, action: string = "start", daemon: bool = false, harnessParam: string = "", stdoutMode: bool = false, isJson: bool = false)
proc doAuditLog*(cfg: RhizoConfig, actor, action, details: string)
proc doStatus*(cfg: RhizoConfig, name, state: string, activity: string = ""): string
proc findVineManifestPath*(startDir: string = ""): string
proc checkVineGateInterlock*(taskId: string = "", startDir: string = "", strandPath: string = "", explicitGateToken: string = "", worker: string = "", cfg: RhizoConfig = RhizoConfig(), subject: string = ""): tuple[passed: bool, token: string, errorMsg: string]
proc doReply*(cfg: RhizoConfig, toAgent, fromAgent, subject, body: string,
             tags: seq[string] = @[], replyTo: string = "", msgId: string = "", customTs: string = "",
             rearmListen: bool = false, listenTimeoutSec: int = -1,
             urgency: string = "soon", format: string = "text", listenAgent: string = "",
             skipGate: bool = false, idle: bool = false, complete: bool = false, taskId: string = ""): string
proc doTaskComplete*(cfg: RhizoConfig, taskId: string, worker: string, gateToken: var string,
                     strandPath: string = "", weave: bool = false, skipGate: bool = false): string


proc reserveUniqueName*(cfg: RhizoConfig, optPrefix: string = "", ttlSec: int = 600): tuple[name, prefix, codename: string] =
  randomize()
  let proj = if cfg.project.len > 0 and cfg.project != "default": cfg.project.strip()
             else: getCurrentDir().splitPath.tail
  var pfx = ""
  if optPrefix.len > 0:
    let trimmed = optPrefix.strip()
    if proj.len > 0 and isBareGenericRole(trimmed):
      pfx = proj & "-" & trimmed
    else:
      pfx = trimmed
  elif proj.len > 0:
    pfx = proj
  else:
    pfx = "node"
  if pfx.len == 0:
    pfx = "node"

  let ttl = if ttlSec > 0: ttlSec else: 600

  for attempt in 1 .. 50:
    let idx = rand(CodenameLexicon.low .. CodenameLexicon.high)
    let word = CodenameLexicon[idx]
    let candidate = pfx & "-" & word
    let res = runLuaScript(cfg.redisUrl, reserveNameLua, reserveNameSha, [cfg.prefix, candidate, $ttl])
    if res == "1":
      return (name: candidate, prefix: pfx, codename: word)

  for attempt in 1 .. 25:
    let idx = rand(CodenameLexicon.low .. CodenameLexicon.high)
    let word = CodenameLexicon[idx] & "-" & $rand(10 .. 999)
    let candidate = pfx & "-" & word
    let res = runLuaScript(cfg.redisUrl, reserveNameLua, reserveNameSha, [cfg.prefix, candidate, $ttl])
    if res == "1":
      return (name: candidate, prefix: pfx, codename: word)

  let fallbackWord = "node-" & $getTime().toUnix() & "-" & $rand(100 .. 999)
  let candidate = pfx & "-" & fallbackWord
  discard runLuaScript(cfg.redisUrl, reserveNameLua, reserveNameSha, [cfg.prefix, candidate, $ttl])
  return (name: candidate, prefix: pfx, codename: fallbackWord)

proc isOrchestratorAgent*(name: string): bool =
  let n = name.toLowerAscii
  result = n.endsWith("orchestrator") or n == "orchestrator" or n.contains("-orchestrator") or n.contains("_orchestrator")

proc checkRedisPersistenceAdvisory*(cfg: RhizoConfig, agentName: string, client: Redis = nil) =
  if not cfg.checkPersistence:
    return
  if not isOrchestratorAgent(agentName):
    return

  var localClient = client
  var needClose = false
  if localClient == nil:
    try:
      localClient = openRedisClient(cfg.redisUrl)
      needClose = true
    except CatchableError:
      return

  defer:
    if needClose and localClient != nil:
      try: localClient.close() except CatchableError: discard

  try:
    let aofRes = localClient.configGet("appendonly")
    var aofVal = ""
    if aofRes.len >= 2:
      aofVal = aofRes[1].toLowerAscii
    elif aofRes.len == 1:
      aofVal = aofRes[0].toLowerAscii

    if aofVal == "no":
      let saveRes = localClient.configGet("save")
      var saveVal = ""
      if saveRes.len >= 2:
        saveVal = saveRes[1].strip()
      elif saveRes.len == 1:
        saveVal = saveRes[0].strip()

      stderr.writeLine("\n[RHIZO ADVISORY] Redis persistence (AOF) is currently disabled on this instance (appendonly = no).")
      if saveVal.len > 0:
        stderr.writeLine("  Snapshotting (RDB) is active (" & saveVal & "), but unpersisted queue/lock state between snapshots may be lost on crash.")
      else:
        stderr.writeLine("  No persistence is enabled (memory-only mode). All agent state, task queues, and locks will be lost if Redis restarts.")
      stderr.writeLine("  To automatically enable append-only file (AOF) persistence:")
      stderr.writeLine("    rhizo config redis-persistence --enable")
      stderr.writeLine("  To permanently silence this advisory check for orchestrator sessions:")
      stderr.writeLine("    rhizo config redis-persistence --disable-warning")
      stderr.writeLine("  (or set check_persistence = false under [redis] in ~/.config/rhizo/config.toml, or export RHIZO_CHECK_PERSISTENCE=0)\n")
  except CatchableError:
    discard

proc doOpen*(cfg: RhizoConfig, optName, optTags: string, rearmListen: bool = false, listenTimeoutSec: int = -1, forceSteal: bool = false, role: string = "", allowRoleId: bool = false, caps: seq[string] = @[], repoId: string = "") =
  cleanupOldTmpFiles()
  randomize()
  var client = connectRedis(cfg.redisUrl)
  defer:
    try: client.close() except CatchableError: discard

  let effectiveAllowRole = allowRoleId or (getEnv("RHIZO_ALLOW_ROLE_IDS", "") in ["1", "true", "yes"])
  if not effectiveAllowRole:
    let checkCandidate = if optName.len > 0: optName else: getActiveAgentName(cfg)
    if isRoleNameNotUniqueId(checkCandidate):
      stderr.writeLine("Error: ERR_ROLE_AS_ID: '" & checkCandidate & "' is a role name, not a unique agent_id! Allocate a unique listener ID via 'rhizo name <project>' (e.g. '<project>-sequoia') and pass the role via --role <role> or --tags.")
      quit(1)

  var name = if optName.len > 0: ensureProjectScopedName(cfg, optName)
             else: getActiveAgentName(cfg)

  if not effectiveAllowRole and isRoleNameNotUniqueId(name):
    stderr.writeLine("Error: ERR_ROLE_AS_ID: '" & name & "' is a role name, not a unique agent_id! Allocate a unique listener ID via 'rhizo name <project>' (e.g. '<project>-sequoia') and pass the role via --role <role> or --tags.")
    quit(1)

  let effectiveForceSteal = forceSteal or cfg.forceSteal
  if name.len == 0 or name == "agent" or name == cfg.project & "-agent":
    let hasBoundSession = cfg.sessionId.len > 0 or
                          getEnv("RHIZO_SESSION_ID", "").strip().len > 0 or
                          getEnv("ANTIGRAVITY_CONVERSATION_ID", "").strip().len > 0 or
                          getEnv("OPENCODE_SESSION_ID", "").strip().len > 0 or
                          getEnv("PI_SESSION_ID", "").strip().len > 0 or
                          getEnv("CODEX_SESSION_ID", "").strip().len > 0
    if hasBoundSession:
      let proj = if cfg.project.len > 0 and cfg.project != "default": cfg.project.strip()
                 else: getCurrentDir().splitPath.tail
      let reserved = reserveUniqueName(cfg, proj, 600)
      name = sanitizeIdentifier(reserved.name)
      stderr.writeLine("[NOTICE] No agent name specified; atomically reserved project-scoped codename via 'rhizo name': @" & name)
    else:
      stderr.writeLine("Error: No agent name specified. Run 'rhizo open <agent_id>', pass the agent ID, or export RHIZO_AGENT_ID=<id>.")
      stderr.writeLine("Note for AI assistants: In an unbootstrapped session, run 'rhizo name' to allocate a fresh unique identity, then 'rhizo open <agent_id>'. Do NOT guess an existing identity from 'rhizo who' or static role files.")
      quit(1)
  else:
    try:
      let existingProj = client.hGet(cfg.prefix & "agent:" & name, "project")
      if existingProj != redisNil and existingProj.len > 0 and existingProj.toLowerAscii != cfg.project.toLowerAscii:
        if not effectiveForceSteal:
          stderr.writeLine("Error: Agent '" & name & "' is owned by project '" & existingProj & "'. Cross-project takeover denied. Use --force-steal to override.")
          quit(1)
        else:
          stderr.writeLine("[NOTICE] Overriding project ownership for agent '" & name & "' from '" & existingProj & "' to '" & cfg.project & "' via --force-steal.")
      elif client.exists(cfg.prefix & "heartbeat:" & name):
        echo "[NOTICE] Re-attaching to existing active agent '" & name & "'"
    except CatchableError:
      discard

  var baseTags = if optTags.len > 0:
    if optTags.startsWith(cfg.project): optTags else: cfg.project & "," & optTags
  else:
    cfg.project

  if role.len > 0:
    let tagList = baseTags.split(',')
    var found = false
    for t in tagList:
      if t.strip.toLowerAscii == role.toLowerAscii: found = true; break
    if not found:
      if baseTags.len > 0: baseTags &= "," & role
      else: baseTags = role

  let tags = baseTags

  saveCurrentAgent(name)
  putEnv("RHIZO_AGENT_NAME", name)
  putEnv("RHIZO_AGENT_ID", name)
  setTerminalTitle(name)
  let sid = if cfg.sessionId.len > 0: cfg.sessionId else: getEnv("RHIZO_SESSION_ID", "")
  if sid.len > 0:
    saveLocalSessionMapping(sid, name, cfg.project, getCurrentDir())
    setRedisSessionMapping(cfg, sid, name, cfg.project, getCurrentDir())

  let hostName = getHostNameStr()
  let machineId = getMachineId()
  let osName = detectOs()
  let archName = detectArch()
  let resolvedRepoId = if repoId.strip().len > 0: repoId.strip().toLowerAscii
                       else: resolveRepoId(findGitOrWorkspaceRoot(getCurrentDir()))
  let resolvedCaps = resolveCapabilities(caps)
  let capsCsv = resolvedCaps.join(",")

  discard doRegister(cfg, name, tags, cfg.heartbeatTtl, cfg.project, effectiveForceSteal,
                     host = hostName, machineId = machineId, osName = osName, arch = archName,
                     repoId = resolvedRepoId, capabilitiesCsv = capsCsv, writeCapabilities = true)
  if role.len > 0:
    try:
      discard client.hSet(cfg.prefix & "agent:" & name, "role", role)
    except CatchableError:
      discard
  var sessionPubHex = ""
  try:
    sessionPubHex = bindAgentSessionPubkey(cfg, name, client, cfg.heartbeatTtl, forceRotate = true)
  except CatchableError as e:
    stderr.writeLine("[WARNING] Failed to bind session keypair: " & e.msg)
  try:
    let curVerNotified = client.hGet(cfg.prefix & "agent:" & name, "last_version_notified:rhizo")
    if curVerNotified == redisNil or curVerNotified.len == 0:
      discard client.hSet(cfg.prefix & "agent:" & name, "last_version_notified:rhizo", RhizoVersion)
      let nowIso = now().utc.format("yyyy-MM-dd'T'HH:mm:ss'Z'")
      discard client.hSet(cfg.prefix & "agent:" & name, "last_version_notified_at:rhizo", nowIso)
  except CatchableError:
    discard
  try:
    discard client.del(@[cfg.prefix & "held_name:" & name])
  except CatchableError:
    discard
  let backlog = doDrain(cfg, name, 50, "json", effectiveForceSteal)

  echo "===================================================="
  echo "[RHIZO BUS] Registered Successfully"
  echo "- Agent Name : ", name
  if role.len > 0:
    echo "- Role       : ", role
  if sid.len > 0:
    echo "- Session ID : ", sid
  echo "- Project    : ", cfg.project
  echo "- Tags       : ", tags
  echo "- Platform   : ", osName, "/", archName
  if resolvedRepoId.len > 0:
    echo "- Repo ID    : ", resolvedRepoId
  if capsCsv.len > 0:
    echo "- Caps       : ", capsCsv
  if sessionPubHex.len > 0:
    echo "- Session Key: ", sessionPubHex
  echo "- Redis URL  : ", cfg.redisUrl, " (prefix: ", cfg.prefix, ")"
  echo "- Security   : HMAC-SHA256 authenticated (Air-Gap Prompt Firewall)"
  if sessionPubHex.len > 0:
    echo "- Attestation: Ed25519 Session Keypair Active"
  echo "- Engine     : Nim Native (EVALSHA cached)"
  echo "- Status     : Active & Listening on inbox"
  echo "===================================================="

  checkRedisPersistenceAdvisory(cfg, name, client)

  if backlog.len > 2 and backlog != "[]":
    echo "\n[PENDING BACKLOG]:"
    echo backlog

  let harness = detectHarness(cfg)
  discard syncSessionRegistry(client, cfg, name, sid, harness, explicitBind = true)
  var openConvId = getEnv("ANTIGRAVITY_CONVERSATION_ID", "").strip()
  if openConvId.len == 0 and sid.startsWith("agy:"):
    openConvId = sid[4..^1].strip()
  if openConvId.len == 0:
    try:
      let rConv = client.hGet(cfg.prefix & "agent:" & name, "agy_conversation_id")
      if rConv != redisNil and rConv.len > 0:
        openConvId = rConv.strip()
    except CatchableError:
      discard
  appendJournalEntry(
    event = "agent_opened",
    source = "rhizo",
    project = cfg.project,
    agent = name,
    harness = harness,
    conversationId = openConvId,
    summary = "Opened agent @" & name & " (project: " & cfg.project & ", harness: " & harness & ")",
    details = %*{"tags": tags, "role": role, "session_id": sid},
    redisUrl = cfg.redisUrl,
    redisPrefix = cfg.prefix
  )
  if harness == "antigravity" and not rearmListen and getEnv("RHIZO_EAR_DISABLED", "") notin ["1", "true", "yes"] and getEnv("PYTEST_CURRENT_TEST", "").len == 0:
    discard ensureAgyEarAlive(cfg, name, client)

  if rearmListen:
    let (alreadyListening, existingPid, existingHost, _) = getActiveListenerInfo(cfg, name)
    if alreadyListening:
      stderr.writeLine("[RHIZO LISTENER] Listener already active for agent '" & name & "' (PID " & $existingPid & " on " & existingHost & "). Skipping duplicate listener.")
    else:
      stderr.writeLine("[RHIZO LISTENER] Entering listening mode for agent '" & name & "'...")
      doListen(cfg, name, listenTimeoutSec)

proc resetWatchdogStreak*(cfg: RhizoConfig, agentName: string) =
  let normName = sanitizeIdentifier(agentName)
  if normName.len == 0: return
  try:
    var client = connectRedis(cfg.redisUrl)
    defer: (try: client.close() except CatchableError: discard)
    discard client.hSet(cfg.prefix & "watchdog:" & normName, "streak", "0")
  except CatchableError: discard

proc canonicalizePath*(p: string): string =
  if p.len == 0: return ""
  try:
    if dirExists(p) or fileExists(p):
      return expandFilename(p).normalizedPath
  except CatchableError:
    discard
  return p.normalizedPath

proc findVineManifestPath*(startDir: string = ""): string =
  var cur = if startDir.len > 0:
              try: expandFilename(startDir) except CatchableError: startDir
            else: getCurrentDir()
  while cur.len > 0:
    let candidate = cur / ".vine.json"
    if fileExists(candidate):
      return candidate
    let parent = cur.parentDir()
    if parent == cur or parent.len == 0:
      break
    cur = parent
  return ""

proc extractTaskId*(subject: string, body: string = ""): string =
  let s = subject.strip()
  if s.len == 0: return ""

  let lower = s.toLowerAscii()
  for pfx in ["task assignment:", "task assignment -", "task:", "task -", "assigned task:"]:
    if lower.startsWith(pfx):
      let rest = s[pfx.len..^1].strip()
      let parts = rest.splitWhitespace()
      if parts.len > 0:
        let clean = parts[0].strip(chars = {':', ',', ';', '(', ')', '[', ']', '"', '\'', '<', '>'})
        if clean.len > 0:
          return sanitizeIdentifier(clean)

  if s.startsWith("[") and ']' in s:
    let bracketContent = s[1 ..< s.find(']')].strip()
    let bLower = bracketContent.toLowerAscii()
    if bLower.startsWith("task-") or bLower.startsWith("t-"):
      return sanitizeIdentifier(bracketContent)

  let words = s.splitWhitespace()
  if words.len > 0:
    let first = words[0].strip(chars = {':', ',', ';', '(', ')', '[', ']', '"', '\'', '<', '>'})
    let firstLower = first.toLowerAscii()
    if firstLower.startsWith("task-") or firstLower.startsWith("t-"):
      return sanitizeIdentifier(first)

  for w in words:
    let clean = w.strip(chars = {':', ',', ';', '(', ')', '[', ']', '"', '\'', '<', '>'})
    let cLower = clean.toLowerAscii()
    if (cLower.startsWith("task-") or cLower.startsWith("t-")) and clean.len >= 3:
      return sanitizeIdentifier(clean)

  return ""

proc generateAuditTicket*(): string =
  var rndBytes: array[8, uint8]
  if RAND_bytes(rndBytes[0].addr, 8) != 1:
    for i in 0..<8: rndBytes[i] = uint8(rand(255))
  result = ""
  for i in 0..<8:
    result.add(toHex(rndBytes[i].int, 2))
  result = result.toLowerAscii

proc checkAndMintAuditTicket*(cfg: RhizoConfig, client: Redis, auditorName: string, parsed: JsonNode): tuple[isSubmitted: bool, taskId: string, ticketHex: string] =
  let subject = parsed.getOrDefault("subject").getStr("")
  let body = parsed.getOrDefault("body").getStr("")
  var isStrandSubmitted = subject.toUpperAscii().startsWith("STRAND_SUBMITTED")
  var submittedTaskId = ""

  if not isStrandSubmitted:
    try:
      let bNode = parseJson(body)
      if bNode.kind == JObject and bNode.getOrDefault("event").getStr("").toUpperAscii() == "STRAND_SUBMITTED":
        isStrandSubmitted = true
        submittedTaskId = bNode.getOrDefault("task_id").getStr("")
    except CatchableError: discard
  else:
    try:
      let bNode = parseJson(body)
      if bNode.kind == JObject:
        submittedTaskId = bNode.getOrDefault("task_id").getStr("")
    except CatchableError: discard
    if submittedTaskId.len == 0:
      submittedTaskId = extractTaskId(subject, body)

  if isStrandSubmitted and submittedTaskId.len > 0:
    let ticketHex = generateAuditTicket()
    let ticketHash = computeSha256(ticketHex)
    let normAuditor = auditorName.strip().toLowerAscii
    if client != nil:
      let strandKeys = [
        "vine:strand:" & submittedTaskId,
        cfg.prefix & "strand:" & submittedTaskId,
        cfg.prefix & "vine:strand:" & submittedTaskId
      ]
      for sKey in strandKeys:
        try:
          if normAuditor.len > 0:
            discard client.hSet(sKey, "audit_ticket_hash:" & normAuditor, ticketHash)
          let existingScalar = client.hGet(sKey, "audit_ticket_hash")
          var isAuditorRole = normAuditor.contains("audit")
          if not isAuditorRole and normAuditor.len > 0:
            let aRole = try: client.hGet(cfg.prefix & "agent:" & normAuditor, "role") except CatchableError: redisNil
            let aTags = try: client.hGet(cfg.prefix & "agent:" & normAuditor, "tags") except CatchableError: redisNil
            if (aRole != redisNil and aRole.toLowerAscii().contains("audit")) or
               (aTags != redisNil and aTags.toLowerAscii().contains("audit")):
              isAuditorRole = true
          if existingScalar == redisNil or existingScalar.strip().len == 0 or isAuditorRole:
            discard client.hSet(sKey, "audit_ticket_hash", ticketHash)
        except CatchableError: discard

    parsed["audit_ticket"] = %ticketHex
    parsed["audit_ticket_hash"] = %ticketHash
    return (true, submittedTaskId, ticketHex)

  return (false, "", "")

proc printAuditTicketBanner*(auditorName, taskId, ticketHex: string) =
  stderr.writeLine("")
  stderr.writeLine("================================================================================")
  stderr.writeLine("[AUDIT TICKET] Strand " & taskId & " audit ticket: " & ticketHex)
  stderr.writeLine("  Inspect: vine audit inspect " & taskId & " (verify Six Pillars incl. Pillar 6: Anti-Heuristic & Non-Arbitrary Decision Logic)")
  stderr.writeLine("  Approve: vine audit approve " & taskId & " --auditor " & auditorName & " --ticket " & ticketHex & " --evidence \"...\" --listen")
  stderr.writeLine("  Reject : vine audit reject " & taskId & " --auditor " & auditorName & " --ticket " & ticketHex & " --reason \"...\" --listen")
  stderr.writeLine("================================================================================")

proc checkVineGateInterlock*(taskId: string = "", startDir: string = "", strandPath: string = "", explicitGateToken: string = "", worker: string = "", cfg: RhizoConfig = RhizoConfig(), subject: string = ""): tuple[passed: bool, token: string, errorMsg: string] =
  var vj: JsonNode = nil
  var resolvedTaskId = taskId
  let targetPath = if strandPath.len > 0: strandPath elif startDir.len > 0: startDir else: getCurrentDir()

  # 1. Pure Redis strand resolution (zero-disk architecture)
  var client: Redis = nil
  try:
    if cfg.redisUrl.len > 0:
      client = connectRedis(cfg.redisUrl)
  except CatchableError:
    discard

  defer:
    if client != nil:
      try: client.close() except CatchableError: discard

  if client != nil:
    if resolvedTaskId.len == 0 and targetPath.len > 0:
      var pathCandidates: seq[string] = @[targetPath, targetPath.normalizedPath]
      try: pathCandidates.add(expandFilename(targetPath)) except CatchableError: discard
      var extraPaths: seq[string] = @[]
      for p in pathCandidates:
        if p.startsWith("/private/"):
          extraPaths.add(p[8..^1])
        elif p.startsWith("/tmp/") or p.startsWith("/var/"):
          extraPaths.add("/private" & p)
      pathCandidates.add(extraPaths)

      let machineId = getMachineId()
      let hostName = getHostNameStr()
      var tid = redisNil
      for pfx in [cfg.prefix, ""]:
        for byPathKey in [pfx & "vine:strands:by_path", pfx & "strands:by_path", "vine:strands:by_path", "strands:by_path"]:
          for p in pathCandidates:
            for m in [machineId & ":" & p, hostName & ":" & p, p]:
              tid = try: client.hGet(byPathKey, m) except CatchableError: redisNil
              if tid != redisNil and tid.len > 0:
                break
            if tid != redisNil and tid.len > 0:
              break
          if tid != redisNil and tid.len > 0:
            break
        if tid != redisNil and tid.len > 0:
          break
      if tid != redisNil and tid.len > 0:
        resolvedTaskId = tid

    if resolvedTaskId.len == 0 and worker.len > 0:
      let wClean = sanitizeIdentifier(worker)
      for pfx in [cfg.prefix, ""]:
        let rCur = try: client.get(pfx & "current_task:" & wClean) except CatchableError: redisNil
        if rCur != redisNil and rCur.len > 0:
          resolvedTaskId = rCur
          break

    if resolvedTaskId.len == 0 and subject.len > 0:
      let tid = extractTaskId(subject)
      if tid.len > 0:
        resolvedTaskId = tid

    if resolvedTaskId.len == 0 and targetPath.len > 0:
      let (bOut, bCode) = execCmdEx("git -C " & quoteShell(targetPath) & " rev-parse --abbrev-ref HEAD")
      if bCode == 0 and bOut.strip().startsWith("strand/"):
        resolvedTaskId = bOut.strip()[7..^1]

    if resolvedTaskId.len > 0:
      var sHash: seq[string] = @[]
      for pfx in [cfg.prefix, ""]:
        for sKey in [pfx & "vine:strand:" & resolvedTaskId, pfx & "strand:" & resolvedTaskId, "vine:strand:" & resolvedTaskId, "strand:" & resolvedTaskId]:
          sHash = try: client.hGetAll(sKey) except CatchableError: @[]
          if sHash.len > 0: break
        if sHash.len > 0: break
      if sHash.len > 0:
        vj = newJObject()
        var i = 0
        while i < sHash.len - 1:
          vj[sHash[i]] = %sHash[i+1]
          inc i, 2

  # 2. Backwards compatibility: fallback to on-disk .vine.json
  if vj == nil:
    var manifestPath = ""
    if strandPath.len > 0:
      manifestPath = findVineManifestPath(strandPath)

    if manifestPath.len == 0:
      let localManifest = findVineManifestPath(startDir)
      if localManifest.len > 0 and fileExists(localManifest):
        var vjLocal: JsonNode = nil
        try: vjLocal = parseFile(localManifest) except CatchableError: discard
        if vjLocal != nil:
          let mTaskId = vjLocal.getOrDefault("task_id").getStr("")
          var isRelevant = false
          if taskId.len > 0:
            isRelevant = (mTaskId.len == 0 or mTaskId == taskId)
          elif mTaskId.len == 0:
            isRelevant = true
          else:
            if subject.len > 0 and mTaskId.toLowerAscii() in subject.toLowerAscii():
              isRelevant = true
            elif worker.len > 0:
              let wClean = sanitizeIdentifier(worker)
              let vjOwner = vjLocal.getOrDefault("owner").getStr(vjLocal.getOrDefault("assignee").getStr(vjLocal.getOrDefault("worker").getStr("")))
              if vjOwner.len > 0 and sanitizeIdentifier(vjOwner) == wClean:
                isRelevant = true
            else:
              isRelevant = true

          if isRelevant:
            manifestPath = localManifest

    if manifestPath.len > 0 and fileExists(manifestPath):
      try:
        vj = parseFile(manifestPath)
      except CatchableError as e:
        return (false, "", "[VINE GATE ERROR] Failed to parse Vine strand manifest at " & manifestPath & ": " & e.msg)

  # Not in a vine strand -> no gate check required
  if vj == nil:
    return (true, explicitGateToken, "")

  let status = vj.getOrDefault("status").getStr("").toUpperAscii()
  let lifecycle = vj.getOrDefault("lifecycle_state").getStr("").toUpperAscii()
  let state = vj.getOrDefault("state").getStr("").toUpperAscii()
  let gatePassedBool = vj.getOrDefault("gate_passed").getBool(false)

  let isRejected = (status in ["REJECTED", "GATE_FAILED"]) or (lifecycle in ["REJECTED", "GATE_FAILED"]) or (state in ["REJECTED", "GATE_FAILED"])
  let statusOk = not isRejected and (
    (status in ["READY_TO_WEAVE", "READY_FOR_WEAVE", "AUDIT_RATIFIED", "RATIFIED", "WOVEN"]) or
    (lifecycle in ["GATE_PASSED", "READY_TO_WEAVE", "READY_FOR_WEAVE", "AUDIT_RATIFIED", "RATIFIED", "WOVEN"]) or
    (state in ["GATE_PASSED", "READY_TO_WEAVE", "READY_FOR_WEAVE", "AUDIT_RATIFIED", "RATIFIED", "WOVEN"]) or
    gatePassedBool
  )

  var token = explicitGateToken
  if token.len == 0:
    token = vj.getOrDefault("gate_token").getStr("")
  if token.len == 0:
    token = vj.getOrDefault("merge_tree_sha").getStr("")
  if token.len == 0 and (status == "WOVEN" or lifecycle == "WOVEN"):
    token = "woven"

  let tokenOk = (token.len > 0)

  if not (statusOk and tokenOk):
    let currentStatus = if status.len > 0: status elif lifecycle.len > 0: lifecycle else: "UNVERIFIED"
    let msg = "[VINE GATE ERROR] Task cannot be marked complete.\n" &
              "The Three-Key Gate has not been passed in this strand (manifest status: " & currentStatus & ").\n" &
              "Run `vine gate` and resolve all test/merge/audit failures first."
    return (false, "", msg)

  # Cryptographic Gate Certificate Verification (Harmonized with Vine)
  let mTreeSha = vj.getOrDefault("merge_tree_sha").getStr("")
  let mTestHash = vj.getOrDefault("test_output_hash").getStr("")
  if mTreeSha.len > 0 and mTestHash.len > 0:
    let expectedGateToken = computeGateToken(mTreeSha, mTestHash)
    let manifestToken = vj.getOrDefault("gate_token").getStr("")
    if manifestToken.len > 0 and manifestToken != expectedGateToken:
      let msg = "[VINE GATE ERROR] Gate certificate verification failed.\n" &
                "The stamped gate token in this strand does not match the cryptographic signature of merge_tree_sha and test_output_hash.\n" &
                "Re-run `vine gate` to generate an authentic gate certificate."
      return (false, "", msg)
    if explicitGateToken.len > 0 and explicitGateToken != expectedGateToken:
      let msg = "[VINE GATE ERROR] Explicit gate token does not match authentic strand certificate."
      return (false, "", msg)

  return (true, token, "")

proc doSend*(cfg: RhizoConfig, toAgent, msgType, fromAgent, subject, body: string,
            tags: seq[string] = @[], replyTo: string = "", msgId: string = "", isBroadcast: bool = false,
            customTs: string = "", echoResult: bool = true, rearmListen: bool = false, listenTimeoutSec: int = -1,
            urgency: string = "soon", format: string = "text", listenAgent: string = "",
            idle: bool = false, complete: bool = false, taskId: string = ""): string =
  randomize()
  let secret = getSecret(cfg)
  let rawCleanTo = sanitizeIdentifier(toAgent)
  let normTo = if toAgent.strip() in ["*", "@*"] or rawCleanTo in ["*", "all", "@all"]: "*"
               elif isBroadcast and rawCleanTo != "*": "@" & rawCleanTo
               else: rawCleanTo
  let normFrom = sanitizeIdentifier(fromAgent)
  resetWatchdogStreak(cfg, normFrom)

  # Causal clearing of current_task on explicit completion or explicit idle flag
  let isDone = complete or (msgType == "complete") or idle

  if normFrom.len > 0:
    if isDone:
      let curTaskFile = currentTaskFilePath(normFrom)
      if fileExists(curTaskFile):
        try: removeFile(curTaskFile) except CatchableError: discard
      try:
        var client = connectRedis(cfg.redisUrl)
        defer: (try: client.close() except CatchableError: discard)
        discard client.del(@[
          cfg.prefix & "current_task:" & normFrom,
          cfg.prefix & "agent_task:" & normFrom
        ])
        discard client.hDel(cfg.prefix & "agent:" & normFrom, "current_task")
      except CatchableError:
        discard
      discard doStatus(cfg, normFrom, "idle", "Standing by")
    elif msgType == "reply":
      # Intermediate reply on an active task: preserve task and lease, update activity
      discard doStatus(cfg, normFrom, "busy", "Replied: " & subject & " (working)")
    elif msgType == "progress":
      # Progress update: preserve task and lease, update activity
      let act = if body.len > 0 and body.len < 100: body elif subject.len > 0: subject else: "In progress"
      discard doStatus(cfg, normFrom, "busy", act)

  # Project-scoped @orchestrator & @lead resolution
  var resolvedTo = normTo
  let isExplicitRoleTarget = toAgent.strip().toLowerAscii in ["@orchestrator", "@lead"]
  let targetClean = rawCleanTo.toLowerAscii
  if isExplicitRoleTarget or targetClean in ["orchestrator", "lead"]:
    let leader = resolveProjectLeader(cfg, targetClean, normFrom)
    if leader.len > 0:
      resolvedTo = leader
    elif isExplicitRoleTarget and not isBroadcast and normTo != "*":
      let senderProj = if cfg.project.len > 0 and cfg.project != "default": cfg.project
                       else:
                         var p = ""
                         try:
                           var c = connectRedis(cfg.redisUrl)
                           defer: (try: c.close() except CatchableError: discard)
                           let rP = c.hGet(cfg.prefix & "agent:" & normFrom, "project")
                           if rP != redisNil: p = rP
                         except CatchableError: discard
                         if p.len == 0: getEnv("RHIZO_PROJECT", "") else: p
      stderr.writeLine("Error: No active leader found for role @" & targetClean & (if senderProj.len > 0: " in project '" & senderProj & "'" else: "") & ".")
      quit(1)

  # Dynamic alias resolution (GVR-012)
  if not (isBroadcast or normTo == "*"):
    try:
      var client = connectRedis(cfg.redisUrl)
      defer: (try: client.close() except CatchableError: discard)
      let aliasVal = client.hGet(cfg.prefix & "aliases", resolvedTo)
      if aliasVal != redisNil and aliasVal.len > 0:
        resolvedTo = sanitizeIdentifier(aliasVal)
    except CatchableError:
      discard

  let id = if msgId.len > 0: msgId else: "msg_" & $getTime().toUnix() & "_" & normFrom & "_" & $rand(1000..9999)
  let ts = if customTs.len > 0: customTs else: now().utc.format("yyyy-MM-dd'T'HH:mm:ss'Z'")
  let finalBody = if cfg.encrypt: encryptAes(body, secret, cfg) else: body
  let normUrgency = if urgency.toLowerAscii in ["immediate", "now", "urgent"]: "immediate" else: "soon"

  var effectiveReplyTo = replyTo
  if msgType == "reply":
    if effectiveReplyTo.startsWith("sc_"):
      effectiveReplyTo = "scatter:" & effectiveReplyTo
    elif effectiveReplyTo.len == 0:
      try:
        var client = connectRedis(cfg.redisUrl)
        defer: (try: client.close() except CatchableError: discard)
        let pending = client.get(cfg.prefix & "agent:" & normFrom & ":pending_scatter")
        if pending != redisNil and pending.len > 0:
          effectiveReplyTo = pending
      except CatchableError:
        discard

  # Canonical concatenation for HMAC: id|from|to|type|subject|body|timestamp
  let canonical = id & "|" & normFrom & "|" & resolvedTo & "|" & msgType & "|" & subject & "|" & finalBody & "|" & ts
  let sig = computeHmacSha256(secret, canonical)

  var sessionSig = ""
  var sessionPubHex = ""
  if normFrom.len > 0 and isCryptoAvailable():
    let privKey = loadSessionPrivKey(normFrom)
    if privKey.len == 64:
      sessionSig = signPayload(privKey, canonical)
      try:
        var client = connectRedis(cfg.redisUrl)
        defer: (try: client.close() except CatchableError: discard)
        let rPub = client.hGet(cfg.prefix & "agent:" & normFrom, "session_pubkey")
        if rPub != redisNil and rPub.len == 64:
          sessionPubHex = rPub
        else:
          sessionPubHex = getSessionPubkeyFromPrivKey(privKey)
      except CatchableError:
        if sessionPubHex.len == 0:
          sessionPubHex = getSessionPubkeyFromPrivKey(privKey)

  var node = newJObject()
  node["id"] = %id
  node["from"] = %normFrom
  node["to"] = %resolvedTo
  if resolvedTo != normTo:
    node["intended_recipient"] = %normTo
  node["type"] = %msgType
  node["urgency"] = %normUrgency
  if complete or msgType == "complete":
    node["complete"] = %true

  # Cross-Project Tenancy Gate: For direct inbox task directives (msgType in ["task", "work"]),
  # reject assignments where target.project != sender.project unless explicitly targeting cross-project queues or passing --cross-project
  if msgType in ["task", "work"] and not isBroadcast and resolvedTo.len > 0 and resolvedTo != "*" and not resolvedTo.startsWith("queue:"):
    if cfg.crossProject.len == 0 and cfg.redisUrl.len > 0:
      try:
        var client = connectRedis(cfg.redisUrl)
        defer: (try: client.close() except CatchableError: discard)
        let targetProj = client.hGet(cfg.prefix & "agent:" & resolvedTo, "project")
        let senderProj = if cfg.project.len > 0: cfg.project.strip().toLowerAscii
                         else:
                           let p = client.hGet(cfg.prefix & "agent:" & normFrom, "project")
                           if p != redisNil: p.toLowerAscii else: ""
        if targetProj != redisNil and targetProj.len > 0 and senderProj.len > 0:
          if targetProj.toLowerAscii != senderProj:
            stderr.writeLine("Error: Cross-project task assignment denied: target agent '" & resolvedTo & "' belongs to project '" & targetProj & "', but sender belongs to '" & senderProj & "'. Use cross-project queues or --cross-project to route.")
            quit(1)
      except CatchableError as e:
        if "Cross-project" in e.msg:
          stderr.writeLine(e.msg)
          quit(1)

  var effectiveTaskId = if taskId.len > 0: sanitizeIdentifier(taskId)
                        elif msgType in ["task", "work"]: extractTaskId(subject, body)
                        else: ""
  if effectiveTaskId.len > 0:
    node["task_id"] = %effectiveTaskId
    if msgType in ["task", "work"] and not isBroadcast and resolvedTo.len > 0 and resolvedTo != "*":
      try:
        discard doTask(cfg, "deliver", [effectiveTaskId, resolvedTo, "900", subject, body])
      except CatchableError:
        discard
  let originHost = getOriginHostname()
  if originHost.len > 0:
    node["host"] = %originHost
  if effectiveReplyTo.len > 0:
    node["reply_to"] = %effectiveReplyTo
  else:
    node["reply_to"] = newJNull()

  var tagArray = newJArray()
  for t in tags:
    tagArray.add(%sanitizeIdentifier(t))
  if tagArray.len == 0 and cfg.project.len > 0:
    tagArray.add(%cfg.project.toLowerAscii)
  node["tags"] = tagArray

  node["subject"] = %subject
  node["body"] = %finalBody
  node["timestamp"] = %ts
  node["sig"] = %sig
  node["key_id"] = %keyIdOf(secret)
  if sessionSig.len > 0:
    node["session_sig"] = %sessionSig
  if sessionPubHex.len > 0:
    node["session_pubkey"] = %sessionPubHex
  node["encrypted"] = %cfg.encrypt

  let msgJson = $node

  let effectiveTtl = if cfg.messageTtl > 0: cfg.messageTtl else: 604800
  let isTargetMulticast = isBroadcast or (tags.len > 0) or (normTo == "*")
  var target = ""
  var res = ""
  if isTargetMulticast:
    if normTo == "*":
      target = "*"
    elif isBroadcast:
      if tags.len > 0:
        var normTags: seq[string] = @[]
        for t in tags: normTags.add(sanitizeIdentifier(t))
        if "*" in normTags or "all" in normTags or "@all" in normTags:
          target = "*"
        elif cfg.project.toLowerAscii in normTags:
          target = normTags.join(",")
        else:
          target = cfg.project.toLowerAscii & "," & normTags.join(",")
      else:
        target = if normTo.len > 0 and normTo != "*": normTo else: "*"
    else:
      target = if normTo.len > 0: normTo else: "*"

    res = runLuaScript(cfg.redisUrl, multicastLua, multicastSha, [cfg.prefix, target, msgJson, $effectiveTtl])
  else:
    let destQueue = if msgType == "reply" and (effectiveReplyTo.startsWith("scatter:") or effectiveReplyTo.startsWith("reply:")): effectiveReplyTo else: resolvedTo
    res = runLuaScript(cfg.redisUrl, sendO2oLua, sendO2oSha, [cfg.prefix, destQueue, msgJson, $effectiveTtl])
    if destQueue.startsWith("scatter:") and resolvedTo.len > 0 and resolvedTo != destQueue:
      discard runLuaScript(cfg.redisUrl, sendO2oLua, sendO2oSha, [cfg.prefix, resolvedTo, msgJson, $effectiveTtl])

  # Record out-of-band audit trail event
  doAuditLog(cfg, normFrom, "message.send", id & " -> " & (if resolvedTo.len > 0: resolvedTo else: target) & " [" & msgType & "] " & subject)

  let jRecipientLabel = if isTargetMulticast: target else: resolvedTo
  var jRecipientsArr = newJArray()
  if isTargetMulticast:
    for part in target.split(','):
      let cleanP = part.strip()
      if cleanP.len > 0:
        jRecipientsArr.add(%cleanP)
  elif resolvedTo.len > 0:
    jRecipientsArr.add(%resolvedTo)
  appendJournalEntry(
    event = "message_sent",
    source = "rhizo",
    project = cfg.project,
    taskId = effectiveTaskId,
    agent = normFrom,
    harness = detectHarness(cfg),
    conversationId = getEnv("ANTIGRAVITY_CONVERSATION_ID", "").strip(),
    summary = (if normFrom.len > 0: normFrom else: "unknown") & " -> " & jRecipientLabel & ": " & subject,
    details = %*{
      "from": normFrom,
      "to": jRecipientLabel,
      "recipients": jRecipientsArr,
      "subject": subject,
      "task_id": effectiveTaskId,
      "msg_type": msgType,
      "msg_id": id,
      "instructions": truncatePreview(body, 500)
    },
    redisUrl = cfg.redisUrl,
    redisPrefix = cfg.prefix
  )

  if echoResult and not rearmListen:
    if format == "raw":
      echo res
    elif format == "json":
      if isTargetMulticast:
        var outObj = newJObject()
        outObj["status"] = %"BROADCAST"
        outObj["id"] = %id
        outObj["scope"] = %target
        outObj["delivered"] = %(try: parseInt(res.strip()) except ValueError: 0)
        echo $outObj
      else:
        var client = connectRedis(cfg.redisUrl)
        defer: (try: client.close() except CatchableError: discard)
        let isAlive = client.exists(cfg.prefix & "heartbeat:" & resolvedTo)
        let hasListener = client.exists(cfg.prefix & "listener:" & resolvedTo)
        let depth = try: client.lLen(cfg.prefix & "inbox:" & resolvedTo) except CatchableError: 0
        let sess = resolveAgentSession(cfg, resolvedTo)
        let isLocalAgent = isAgentLocalMachine(cfg, client, resolvedTo)
        let isCodex = sess.harness == "codex" and sess.threadId.len > 0 and isLocalAgent
        let isAck = msgType in ["reply", "ack"] or complete
        var outObj = newJObject()
        outObj["status"] = %"ENQUEUED"
        outObj["id"] = %id
        outObj["recipient"] = %resolvedTo
        if resolvedTo != normTo:
          outObj["alias"] = %normTo
        outObj["recipient_status"] = %(if isAlive: "ACTIVE" else: "OFFLINE")
        outObj["listener_attached"] = %hasListener
        outObj["inbox_depth"] = %depth
        if isCodex:
          outObj["codex_thread_id"] = %sess.threadId
          outObj["native_wakeup_required"] = %(not isAck)
          outObj["is_routine_ack"] = %isAck
          outObj["wake_trigger"] = %"RHIZO_WAKE"
          var toolCall = newJObject()
          toolCall["tool"] = %"send_message_to_thread"
          var params = newJObject()
          params["thread_id"] = %sess.threadId
          params["message"] = %"RHIZO_WAKE"
          toolCall["parameters"] = params
          outObj["wake_tool_call"] = toolCall
        echo $outObj
    else: # text
      if isTargetMulticast:
        let count = try: parseInt(res.strip()) except ValueError: 0
        echo "BROADCAST " & id & " delivered to " & $count & " agents (scope: " & target & ")"
        if count == 1 and target != "*" and (target == cfg.project or target == "@" & cfg.project):
          stderr.writeLine("⚠️  [RHIZO WARNING] Broadcast reached only the sender ('" & normFrom & "'). Target scope was '" & target & "'. Use '--scope all' or pass '--tags' to target other agents.")
      else:
        var client = connectRedis(cfg.redisUrl)
        defer: (try: client.close() except CatchableError: discard)
        let isAlive = client.exists(cfg.prefix & "heartbeat:" & resolvedTo)
        let hasListener = client.exists(cfg.prefix & "listener:" & resolvedTo)
        let depth = try: client.lLen(cfg.prefix & "inbox:" & resolvedTo) except CatchableError: 0
        let sess = resolveAgentSession(cfg, resolvedTo)
        let isLocalAgent = isAgentLocalMachine(cfg, client, resolvedTo)
        let isCodex = sess.harness == "codex" and sess.threadId.len > 0 and isLocalAgent
        let isAck = msgType in ["reply", "ack"] or complete
        let statusStr = if isAlive: "ACTIVE" else: "OFFLINE"
        let listenerStr = if hasListener: "LISTENING" else: "NO_LISTENER"
        let aliasNote = if resolvedTo != normTo: " (aliased from @" & normTo & ")" else: ""
        echo "ENQUEUED " & id & " -> " & resolvedTo & aliasNote & " (status: " & statusStr & ", listener: " & listenerStr & ", inbox_depth: " & $depth & ")"
        if isCodex:
          echo ""
          echo "[RHIZO CODEX-WAKE ACTION]:"
          echo "- Recipient '@" & resolvedTo & "' is registered to Codex thread '" & sess.threadId & "'."
          if isAck:
            echo "- Note: If this reply is a routine ACK, DO NOT wake the peer (prevents ACK ping-pong loops)."
            echo "- If the recipient is actively awaiting this result to proceed, invoke your native tool:"
            echo "    send_message_to_thread(thread_id=\"" & sess.threadId & "\", message=\"RHIZO_WAKE\")"
          else:
            echo "- Native wakeup required: Background/supervised listeners in Codex do not resume idle turns."
            echo "- To wake this idle recipient, invoke your native messaging tool:"
            echo "    send_message_to_thread(thread_id=\"" & sess.threadId & "\", message=\"RHIZO_WAKE\")"
            echo "- Note: Send one wakeup per actionable batch. Do not send wakeups for routine ACKs."
        elif not hasListener:
          stderr.writeLine("⚠️  [RHIZO WARNING] Recipient '" & resolvedTo & "' has no active listener attached! Message queued in inbox (depth: " & $depth & "), but will not be processed until a listener is armed.")

  if rearmListen:
    let listenerAgent = if listenAgent.len > 0: listenAgent.toLowerAscii
                        elif normFrom.len > 0: normFrom
                        else: ""
    if listenerAgent.len == 0:
      stderr.writeLine("Error: Cannot listen after send: no agent name identified. Pass '--listen <agent>' or '--from <agent>'.")
      quit(1)
    let (alreadyListening, existingPid, existingHost, _) = getActiveListenerInfo(cfg, listenerAgent)
    if alreadyListening:
      stderr.writeLine("[RHIZO BUS] Message sent to " & toAgent & ". Active listener already running for " & listenerAgent & " (PID " & $existingPid & " on " & existingHost & "); skipping duplicate listener.")
      return res
    stderr.writeLine("[RHIZO BUS] Message sent to " & toAgent & ". Now listening on inbox for " & listenerAgent & "...")
    doListen(cfg, listenerAgent, listenTimeoutSec)

  return res

proc doReply*(cfg: RhizoConfig, toAgent, fromAgent, subject, body: string,
             tags: seq[string] = @[], replyTo: string = "", msgId: string = "", customTs: string = "",
             rearmListen: bool = false, listenTimeoutSec: int = -1,
             urgency: string = "soon", format: string = "text", listenAgent: string = "",
             skipGate: bool = false, idle: bool = false, complete: bool = false, taskId: string = ""): string =
  let sLower = subject.toLowerAscii
  if rearmListen and (sLower.contains("claim") or sLower.startsWith("ack") or sLower.contains("task claim")):
    stderr.writeLine("[RHIZO WARNING] You passed --listen on a CLAIM/ACK message. In async coding harnesses (Antigravity), arming a listener during an initial acknowledgment causes premature turn yields before implementation! Pass --listen ONLY on your final completion reply.")
  if (complete or idle) and not skipGate:
    let (passed, _, err) = checkVineGateInterlock(taskId = taskId, worker = fromAgent, cfg = cfg, subject = subject)
    if not passed:
      stderr.writeLine(err)
      quit(1)
  return doSend(cfg, toAgent, "reply", fromAgent, subject, body, tags, replyTo, msgId, false, customTs,
                echoResult = true, rearmListen = rearmListen, listenTimeoutSec = listenTimeoutSec,
                urgency = urgency, format = format, listenAgent = listenAgent, idle = idle,
                complete = complete, taskId = taskId)

proc sendDesktopNotification*(msgNode: JsonNode) =
  try:
    if getEnv("RHIZO_TEST", "") in ["1", "true", "yes"] or getEnv("GITHUB_ACTIONS", "") == "true":
      return
    let fromAgent = msgNode.getOrDefault("from").getStr("unknown")
    let subject = msgNode.getOrDefault("subject").getStr("")
    let body = msgNode.getOrDefault("body").getStr("")
    let urgency = msgNode.getOrDefault("urgency").getStr("soon")
    let prefix = if urgency == "immediate": "[URGENT] " else: ""
    let title = "Rhizo: " & prefix & "@" & fromAgent
    let fullText = if subject.len > 0: subject & ": " & body else: body
    let displayBody = if fullText.len > 140: fullText[0..136] & "..." else: fullText

    when defined(macosx) or defined(darwin):
      let escapedTitle = title.replace("\\", "\\\\").replace("\"", "\\\"")
      let escapedBody = displayBody.replace("\\", "\\\\").replace("\"", "\\\"")
      let script = "display notification \"" & escapedBody & "\" with title \"" & escapedTitle & "\""
      discard execCmdEx("osascript -e " & quoteShell(script))
    elif defined(windows):
      let escapedTitle = title.replace("'", "''")
      let escapedBody = displayBody.replace("'", "''")
      let psCmd = "$ws = New-Object -ComObject Wscript.Shell; [void]$ws.Popup('" & escapedBody & "', 3, '" & escapedTitle & "', 64)"
      discard execCmdEx("powershell -NoProfile -Command " & quoteShell(psCmd))
    else:
      discard execCmdEx("notify-send " & quoteShell(title) & " " & quoteShell(displayBody))
  except CatchableError:
    discard

proc isRoutineAck*(rawMsgType, subject, body: string): bool =
  if rawMsgType == "ack": return true
  if rawMsgType in ["task", "work", "directive"]: return false
  let lowerSubj = subject.toLowerAscii.strip
  let lowerBody = body.toLowerAscii.strip
  if lowerSubj.startsWith("ack") or lowerSubj.startsWith("re: ack") or
     lowerSubj.contains("task claim") or lowerSubj.contains("claim acknowledged") or
     lowerSubj.contains("audit claim") or lowerSubj == "task claimed":
    if lowerBody.len < 300 or lowerBody.startsWith("ack") or
       lowerBody.contains("acknowledged") or lowerBody.contains("claimed"):
      return true
  return false

proc invokeAgyAgentApi(agyExe: string, cmdArgs: seq[string], lsAddr, csrfToken, projId, convId: string): int =
  var callEnv = newStringTable(modeCaseSensitive)
  for k, v in envPairs():
    callEnv[k] = v
  callEnv.del("ANTIGRAVITY_TRAJECTORY_ID")
  callEnv.del("ANTIGRAVITY_SOURCE_METADATA")
  if convId.len > 0:
    callEnv["ANTIGRAVITY_CONVERSATION_ID"] = convId
  else:
    callEnv.del("ANTIGRAVITY_CONVERSATION_ID")
  if projId.len > 0:
    callEnv["ANTIGRAVITY_PROJECT_ID"] = projId
  else:
    callEnv.del("ANTIGRAVITY_PROJECT_ID")
  if lsAddr.len > 0:
    callEnv["ANTIGRAVITY_LS_ADDRESS"] = lsAddr
  if csrfToken.len > 0:
    callEnv["ANTIGRAVITY_CSRF_TOKEN"] = csrfToken

  try:
    when defined(windows):
      let p = if agyExe.toLowerAscii.endsWith(".py"):
                let pyExe = if findExe("python").len > 0: findExe("python")
                            elif findExe("python3").len > 0: findExe("python3")
                            else: "python.exe"
                startProcess(command = pyExe, args = @[agyExe] & cmdArgs, env = callEnv, options = {poUsePath})
              elif agyExe.toLowerAscii.endsWith(".bat") or agyExe.toLowerAscii.endsWith(".cmd"):
                startProcess(command = "cmd.exe", args = @["/c", agyExe] & cmdArgs, env = callEnv, options = {poUsePath})
              else:
                startProcess(command = agyExe, args = cmdArgs, env = callEnv, options = {poUsePath})
    else:
      let p = if agyExe.toLowerAscii.endsWith(".py"):
                let pyExe = if findExe("python3").len > 0: findExe("python3")
                            elif findExe("python").len > 0: findExe("python")
                            else: "python3"
                startProcess(command = pyExe, args = @[agyExe] & cmdArgs, env = callEnv, options = {poUsePath})
              else:
                startProcess(command = agyExe, args = cmdArgs, env = callEnv, options = {poUsePath})
    let code = p.waitForExit()
    p.close()
    return code
  except CatchableError as e:
    stderr.writeLine("[rhizo-agy-ear] Error invoking agentapi send-message: " & e.msg)
    return -1

proc recordDeliveryTelemetry*(cfg: RhizoConfig, client: Redis, name: string, subject, body, rawMsgType: string, isTask: bool, effectiveTaskId: string) =
  if client == nil: return
  if isRoutineAck(rawMsgType, subject, body): return
  let nowSec = $(getTime().toUnix())
  let subjTrunc = if subject.len > 80: subject[0..<77] & "..." else: subject
  let actMsg = if subjTrunc.len > 0: "Delivered: " & subjTrunc else: "Delivered message"
  try:
    discard client.hSet(cfg.prefix & "agent:" & name, "state", "busy")
    discard client.hSet(cfg.prefix & "agent:" & name, "activity", actMsg)
    discard client.hSet(cfg.prefix & "agent:" & name, "last_seen", nowSec)
    discard client.hSet(cfg.prefix & "agent:" & name, "updated_at", nowSec)
    var taskToUpdate = if isTask and effectiveTaskId.len > 0: effectiveTaskId else: ""
    if taskToUpdate.len == 0:
      let curT = client.hGet(cfg.prefix & "agent:" & name, "current_task")
      if curT != redisNil and curT.len > 0: taskToUpdate = curT.strip()
    if taskToUpdate.len > 0:
      discard client.hSet(cfg.prefix & "task:" & taskToUpdate.toLowerAscii, "delivered_at", nowSec)
  except CatchableError: discard

proc dispatchAgyMessage*(cfg: RhizoConfig, client: Redis, name: string, parsed: JsonNode, id, fromAgent, subject, body: string, isTask: bool, effectiveTaskId: string): bool =
  var convId = ""
  if client != nil:
    try:
      var v = client.hGet(cfg.prefix & "agent:" & name, "agy_conversation_id")
      if (v == redisNil or v.len == 0):
        let altName = if name.startsWith(cfg.project & "-"): name.substr(cfg.project.len + 1) else: cfg.project & "-" & name
        v = client.hGet(cfg.prefix & "agent:" & altName, "agy_conversation_id")
      if v != redisNil and v.len > 0: convId = v.strip()
    except CatchableError: discard
  if convId.len == 0 and client != nil:
    try:
      var v = client.hGet(cfg.prefix & "agent:" & name, "conversation_id")
      if (v == redisNil or v.len == 0):
        let altName = if name.startsWith(cfg.project & "-"): name.substr(cfg.project.len + 1) else: cfg.project & "-" & name
        v = client.hGet(cfg.prefix & "agent:" & altName, "conversation_id")
      if v != redisNil and v.len > 0: convId = v.strip()
    except CatchableError: discard
  if convId.len == 0 and client != nil:
    try:
      var sessVal = client.hGet(cfg.prefix & "agent_sessions", name)
      if (sessVal == redisNil or sessVal.len == 0):
        let altName = if name.startsWith(cfg.project & "-"): name.substr(cfg.project.len + 1) else: cfg.project & "-" & name
        sessVal = client.hGet(cfg.prefix & "agent_sessions", altName)
      if sessVal != redisNil and sessVal.startsWith("agy:"):
        convId = sessVal.substr(4).strip()
    except CatchableError: discard
  if convId.len == 0 and client != nil:
    try:
      let allSess = client.hGetAll(cfg.prefix & "sessions")
      let cleanName = if name.startsWith(cfg.project & "-"): name.substr(cfg.project.len + 1) else: name
      var i = 0
      while i < allSess.len - 1:
        let k = allSess[i]
        let v = allSess[i+1]
        var agentInSess = ""
        try:
          let mNode = parseJson(v)
          if mNode.kind == JObject and mNode.hasKey("agent"):
            agentInSess = mNode["agent"].getStr("")
          elif mNode.kind == JString:
            agentInSess = mNode.getStr("")
        except CatchableError:
          agentInSess = v
        let cleanSessAgent = if agentInSess.startsWith(cfg.project & "-"): agentInSess.substr(cfg.project.len + 1) else: agentInSess
        if (agentInSess.toLowerAscii == name.toLowerAscii or cleanSessAgent.toLowerAscii == cleanName.toLowerAscii) and k.startsWith("agy:"):
          convId = k.substr(4).strip()
          break
        i += 2
    except CatchableError: discard

  # Only fall back to environment variable if Redis has NO conversation ID for this agent
  if convId.len == 0:
    convId = getEnv("ANTIGRAVITY_CONVERSATION_ID", "").strip()

  if convId.len == 0:
    stderr.writeLine("[rhizo-agy-ear] WARNING: Could not resolve Antigravity conversation ID for @" & name & "; skipping agentapi delivery.")
    return false

  var agyExe = getEnv("ANTIGRAVITY_AGENTAPI_EXE", "").strip()
  if agyExe.len == 0 and client != nil:
    try:
      let savedExe = client.hGet(cfg.prefix & "agent:" & name, "agy_agentapi_exe")
      if savedExe != redisNil and savedExe.len > 0: agyExe = savedExe.strip()
    except CatchableError: discard
  if agyExe.len == 0:
    let defaultAgyPath = getHomeDir() / ".gemini" / "antigravity" / "bin" / (when defined(windows): "agentapi.exe" else: "agentapi")
    if fileExists(defaultAgyPath):
      agyExe = defaultAgyPath
    else:
      agyExe = findExe("agentapi")

  if agyExe.len == 0:
    stderr.writeLine("[rhizo-agy-ear] WARNING: agentapi executable not found; skipping agentapi delivery.")
    return false

  # 1. Read per-agent credentials
  var aLsAddr = ""
  var aCsrfToken = ""
  var aProjId = ""
  var aUp: int64 = 0
  if client != nil:
    try:
      let v = client.hGet(cfg.prefix & "agent:" & name, "agy_ls_address")
      if v != redisNil and v.len > 0: aLsAddr = v.strip()
      let c = client.hGet(cfg.prefix & "agent:" & name, "agy_csrf_token")
      if c != redisNil and c.len > 0: aCsrfToken = c.strip()
      let p = client.hGet(cfg.prefix & "agent:" & name, "agy_project_id")
      if p != redisNil and p.len > 0: aProjId = p.strip()
      let u = client.hGet(cfg.prefix & "agent:" & name, "updated_at")
      if u != redisNil and u.len > 0: aUp = parseIsoOrUnix(u)
    except CatchableError: discard

  # 2. Read host-wide credentials (rhizo:agy_host:<machine_id>)
  let myMid = getMachineId()
  var hLsAddr = ""
  var hCsrfToken = ""
  var hProjId = ""
  var hUp: int64 = 0
  if client != nil:
    try:
      let v = client.hGet(cfg.prefix & "agy_host:" & myMid, "ls_address")
      if v != redisNil and v.len > 0: hLsAddr = v.strip()
      let c = client.hGet(cfg.prefix & "agy_host:" & myMid, "csrf_token")
      if c != redisNil and c.len > 0: hCsrfToken = c.strip()
      let p = client.hGet(cfg.prefix & "agy_host:" & myMid, "project_id")
      if p != redisNil and p.len > 0: hProjId = p.strip()
      let u = client.hGet(cfg.prefix & "agy_host:" & myMid, "updated_at")
      if u != redisNil and u.len > 0: hUp = parseIsoOrUnix(u)
    except CatchableError: discard

  # 3. Environment overrides if present
  let envLs = getEnv("ANTIGRAVITY_LS_ADDRESS", "").strip()
  let envCsrf = getEnv("ANTIGRAVITY_CSRF_TOKEN", "").strip()
  let envProj = getEnv("ANTIGRAVITY_PROJECT_ID", "").strip()
  if envLs.len > 0 and envCsrf.len > 0:
    hLsAddr = envLs
    hCsrfToken = envCsrf
    if envProj.len > 0: hProjId = envProj
    hUp = getTime().toUnix()

  # Project ID resolution:
  # ls_address and csrf_token are host-wide (shared across the singleton standalone language server),
  # whereas project_id is per-agent/workspace!
  # NEVER overwrite the target agent's aProjId with hProjId!
  let targetProj = if aProjId.len > 0: aProjId else: hProjId

  # Determine primary and secondary LS address/token based on newer timestamp
  var primaryLs = aLsAddr
  var primaryCsrf = aCsrfToken
  var secondaryLs = hLsAddr
  var secondaryCsrf = hCsrfToken

  if hUp > aUp or primaryLs.len == 0 or primaryCsrf.len == 0:
    primaryLs = hLsAddr
    primaryCsrf = hCsrfToken
    secondaryLs = aLsAddr
    secondaryCsrf = aCsrfToken

  let title = "[RHIZO] @" & fromAgent & " -> @" & name & ": " & subject
  var payload = ""
  if isTask:
    payload.add("🚨 [RHIZO TASK DELIVERED: IMMEDIATE AUTONOMOUS ACTION REQUIRED] 🚨\n")
    payload.add("Subject: " & subject & "\n\n")
    payload.add("Payload:\n```json\n" & pretty(parsed, 2) & "\n```\n\n")
    payload.add("AUTONOMOUS ACTION MANDATE:\n")
    payload.add("1. Inspect the task payload and instructions.\n")
    payload.add("2. Claim the task: rhizo task claim " & (if effectiveTaskId.len > 0: effectiveTaskId else: id) & " --lease 900\n")
    payload.add("3. Provision or enter your assigned Vine strand, execute changes, verify with 'vine gate', and submit via 'vine submit'.\n")
  else:
    payload.add("💬 [RHIZO MESSAGE RECEIVED: @" & fromAgent & " -> @" & name & "]\n")
    payload.add("Subject: " & subject & "\n\n")
    payload.add("Payload:\n```json\n" & pretty(parsed, 2) & "\n```\n\n")
    payload.add("CONVERSATIONAL GUIDANCE: Review message and reply if appropriate:\n")
    payload.add("  rhizo reply --to " & fromAgent & " --subject " & quoteShell("Re: " & subject) & " --body \"...\"\n")

  if parsed.hasKey("audit_ticket"):
    let ticket = parsed["audit_ticket"].getStr("")
    let tId = if effectiveTaskId.len > 0: effectiveTaskId else: id
    payload.add("\n[AUDIT TICKET REQUIRED FOR RATIFICATION]\n")
    payload.add("Strand : " & tId & "\n")
    payload.add("Ticket : " & ticket & "\n")
    payload.add("Inspect: vine audit inspect " & tId & " (verify Six Pillars incl. Pillar 6: Anti-Heuristic & Non-Arbitrary Decision Logic)\n")
    payload.add("Approve: vine audit approve " & tId & " --auditor @" & name & " --ticket " & ticket & " --evidence \"...\" --listen\n")
    payload.add("Reject : vine audit reject " & tId & " --auditor @" & name & " --ticket " & ticket & " --reason \"...\" --listen\n\n")

  var cmdArgs: seq[string] = @[]
  if agyExe.contains("language_server") or agyExe.endsWith("language_server"):
    cmdArgs.add("agentapi")
  cmdArgs.add("send-message")
  cmdArgs.add("--title")
  cmdArgs.add(title)
  cmdArgs.add(convId)
  cmdArgs.add(payload)

  proc onDeliverySuccess(): bool =
    recordDeliveryTelemetry(cfg, client, name, subject, body, parsed.getOrDefault("type").getStr(""), isTask, effectiveTaskId)
    return true

  var code1 = invokeAgyAgentApi(agyExe, cmdArgs, primaryLs, primaryCsrf, targetProj, convId)
  if code1 == 0:
    return onDeliverySuccess()

  if secondaryLs.len > 0 and secondaryCsrf.len > 0 and (secondaryLs != primaryLs or secondaryCsrf != primaryCsrf):
    stderr.writeLine("[rhizo-agy-ear] Primary language server dispatch failed (code " & $code1 & "); retrying with fallback credentials...")
    let code2 = invokeAgyAgentApi(agyExe, cmdArgs, secondaryLs, secondaryCsrf, targetProj, convId)
    if code2 == 0:
      if client != nil:
        try:
          discard client.hSet(cfg.prefix & "agent:" & name, "agy_ls_address", secondaryLs)
          discard client.hSet(cfg.prefix & "agent:" & name, "agy_csrf_token", secondaryCsrf)
          if targetProj.len > 0:
            discard client.hSet(cfg.prefix & "agent:" & name, "agy_project_id", targetProj)
          discard client.hSet(cfg.prefix & "agent:" & name, "updated_at", $(getTime().toUnix()))
        except CatchableError: discard
      return onDeliverySuccess()

  # Fallback retry without ANTIGRAVITY_PROJECT_ID ("") in case project_id mismatch caused failure
  if targetProj.len > 0:
    let code3 = invokeAgyAgentApi(agyExe, cmdArgs, primaryLs, primaryCsrf, "", convId)
    if code3 == 0:
      return onDeliverySuccess()
    if secondaryLs.len > 0 and secondaryCsrf.len > 0 and (secondaryLs != primaryLs or secondaryCsrf != primaryCsrf):
      let code4 = invokeAgyAgentApi(agyExe, cmdArgs, secondaryLs, secondaryCsrf, "", convId)
      if code4 == 0:
        return onDeliverySuccess()

  return false

proc doListen*(cfg: RhizoConfig, name: string, timeoutSec: int = -1, notify: bool = false, quiet: bool = false, force: bool = false, continuous: bool = false, rosterGuard: bool = false, agyEar: bool = false, forceBlocking: bool = false) =
  var cleanName = ensureProjectScopedName(cfg, name)
  var client = connectRedis(cfg.redisUrl)
  defer:
    setTerminalTitle(cleanName)
    try: client.close() except CatchableError: discard

  # Resolve alias if listener was launched with an alias name
  try:
    let aliasVal = client.hGet(cfg.prefix & "aliases", cleanName)
    if aliasVal != redisNil and aliasVal.len > 0:
      cleanName = sanitizeIdentifier(aliasVal)
  except CatchableError: discard

  let name = cleanName
  checkAutoSyncSessionRegistry(cfg, client, name)
  let inboxKey = cfg.prefix & "inbox:" & name

  # Non-blocking router fast path for Tier 1 sessions
  if not forceBlocking and not agyEar and not continuous:
    var isTier1 = false
    let agyConv = client.hGet(cfg.prefix & "agent:" & name, "agy_conversation_id")
    let harnessVal = client.hGet(cfg.prefix & "agent:" & name, "harness")
    if (agyConv != redisNil and agyConv.len > 0) or
       (harnessVal in ["antigravity", "opencode", "pi"]) or
       getEnv("ANTIGRAVITY_CONVERSATION_ID", "").len > 0 or
       getEnv("OPENCODE_SESSION_ID", "").len > 0 or
       getEnv("PI_SESSION_ID", "").len > 0:
      isTier1 = true

    if isTier1:
      let hasAgyConv = (agyConv != redisNil and agyConv.len > 0) or
                       (harnessVal notin ["opencode", "pi"] and getEnv("ANTIGRAVITY_CONVERSATION_ID", "").len > 0)
      let effHarness = if harnessVal != redisNil and harnessVal.len > 0: harnessVal
                       elif getEnv("PI_SESSION_ID", "").len > 0 or getEnv("RHIZO_SESSION_ID", "").startsWith("pi:"): "pi"
                       elif getEnv("OPENCODE_SESSION_ID", "").len > 0 or getEnv("RHIZO_SESSION_ID", "").startsWith("opencode:"): "opencode"
                       elif hasAgyConv: "antigravity"
                       else: ""
      if effHarness == "antigravity" or hasAgyConv:
        discard ensureAgyEarAlive(cfg, name, client)

      var (routerActive, routerPid, routerHost, routerMode) = getActiveListenerInfo(cfg, name)
      if not routerActive:
        let myMid = getMachineId()
        let rVal = client.get(cfg.prefix & "router:" & myMid)
        if rVal != redisNil and rVal.len > 0:
          try:
            let rNode = parseJson(rVal)
            let rPid = rNode.getOrDefault("pid").getInt(0)
            let rHost = rNode.getOrDefault("host").getStr("")
            let rMid = rNode.getOrDefault("machine_id").getStr("")
            let rStdout = rNode.getOrDefault("stdout").getBool(false)
            let rHarness = rNode.getOrDefault("harness").getStr("")
            let routerHandlesAgent = hasAgyConv or
                                     (rStdout and effHarness in ["opencode", "pi"]) or
                                     (rHarness.len > 0 and rHarness == effHarness)
            if rPid > 0 and isPidAlive(rPid, rMid, rHost) and routerHandlesAgent:
              routerActive = true
              routerPid = rPid
              routerHost = rHost
              routerMode = "router"
          except CatchableError: discard

      if routerActive and routerMode in ["router", "agy-ear", "opencode-ear", "pi-ear"]:
        let inboxLen = try: client.lLen(inboxKey) except CatchableError: 0
        let sid = if agyConv != redisNil and agyConv.len > 0: agyConv
                  else: client.hGet(cfg.prefix & "agent:" & name, "session_id")
        var outNode = newJObject()
        outNode["status"] = %"router_active"
        outNode["agent"] = %name
        outNode["router_pid"] = %routerPid
        outNode["inbox_depth"] = %inboxLen
        if sid != redisNil and sid.len > 0:
          outNode["conversation_id"] = %sid
        outNode["message"] = %"Session is registered with the active Multiplexed Router Service. No blocking listen needed."
        echo $outNode
        return

  setTerminalTitle(name & " (listening)")
  checkSupervisionAttached(name, force or continuous)
  resetWatchdogStreak(cfg, name)
  checkRedisPersistenceAdvisory(cfg, name, client)
  let secret = getSecret(cfg)
  let isForever = if timeoutSec > 0: false elif agyEar: true else: (timeoutSec == 0 or cfg.listenTimeout <= 0)
  let hbTtl = if cfg.heartbeatTtl > 0: cfg.heartbeatTtl else: 150
  let pollChunk = min(60, max(1, hbTtl div 2))

  # Initial Heartbeat & Directory Registration

  try:
    discard client.setEx(cfg.prefix & "heartbeat:" & name, hbTtl, "1")
    let nowSec = getTime().toUnix()
    discard client.hSet(cfg.prefix & "agent:" & name, "last_seen", $nowSec)
    discard bindAgentSessionPubkey(cfg, name, client, hbTtl)
  except CatchableError as e:
    stderr.writeLine("Redis error: " & e.msg)
    quit(1)

  try:
    discard client.sadd(cfg.prefix & "active_agents", name)
    let existingTags = client.hGet(cfg.prefix & "agent:" & name, "tags")
    if existingTags == redisNil or existingTags.len == 0:
      let projTag = if cfg.project.len > 0: cfg.project else: "default"
      discard client.hSet(cfg.prefix & "agent:" & name, "tags", projTag)
      discard client.sadd(cfg.prefix & "tag:" & projTag, name)
    let existingProj = client.hGet(cfg.prefix & "agent:" & name, "project")
    if existingProj == redisNil or existingProj.len == 0:
      let proj = if cfg.project.len > 0: cfg.project else: "default"
      discard client.hSet(cfg.prefix & "agent:" & name, "project", proj)
      discard client.sadd(cfg.prefix & "tag:" & proj, name)
  except CatchableError as e:
    stderr.writeLine("Redis error: " & e.msg)
    quit(1)

  # Register listener ownership in Redis
  let myPid = getCurrentProcessId()
  let myHost = getHostNameStr()
  let myMid = getMachineId()
  var listenerNode = newJObject()
  listenerNode["pid"] = %myPid
  listenerNode["host"] = %myHost
  listenerNode["machine_id"] = %myMid
  listenerNode["started"] = %(getTime().toUnix())
  if agyEar:
    listenerNode["mode"] = %"agy-ear"
  elif continuous:
    let effHarn = block:
      let h = try: client.hGet(cfg.prefix & "agent:" & name, "harness") except CatchableError: redisNil
      if h != redisNil and h.len > 0: h
      else: detectHarness(cfg)
    if effHarn == "pi":
      listenerNode["mode"] = %"pi-ear"
    elif effHarn == "opencode":
      listenerNode["mode"] = %"opencode-ear"
  let listenerJson = $listenerNode
  let listenerKey = cfg.prefix & "listener:" & name
  try:
    discard client.setEx(listenerKey, hbTtl, listenerJson)
  except CatchableError as e:
    stderr.writeLine("Redis error: " & e.msg)
    quit(1)
  registerCleanup(cfg.redisUrl, listenerKey)

  # Record current session watermark for this listener
  try:
    discard client.hSet(cfg.prefix & "agent:" & name, "machine_id", myMid)
    discard client.hSet(cfg.prefix & "agent:" & name, "host", myHost)
    discard client.hSet(cfg.prefix & "agent:" & name, "last_version_notified:rhizo", RhizoVersion)
    let nowIso = now().utc.format("yyyy-MM-dd'T'HH:mm:ss'Z'")
    discard client.hSet(cfg.prefix & "agent:" & name, "last_version_notified_at:rhizo", nowIso)
  except CatchableError:
    discard

  # Check cluster-wide upgrade notification state for other active agents
  try:
    discard notifyClusterOfUpgrade(cfg, RhizoVersion, excludeAgent = name)
  except CatchableError:
    discard

  let effectiveTimeout = if isForever: 0 elif timeoutSec > 0: timeoutSec else: cfg.listenTimeout
  let startTime = getTime().toUnix()
  var remaining = effectiveTimeout

  try:
    while isForever or remaining > 0:
      let waitSec = if isForever: pollChunk else: min(pollChunk, remaining)
      var popRes: RedisList
      try:
        popRes = client.bRPop(@[inboxKey], waitSec)
      except CatchableError:
        if not isForever:
          let elapsed = int(getTime().toUnix() - startTime)
          remaining = max(0, effectiveTimeout - elapsed)
          if remaining == 0:
            return
        if not reconnectRedisClient(cfg.redisUrl, client, remaining, isForever):
          return # Timeout expired while disconnected
        # Re-register heartbeat & listener lock on new connection
        try:
          discard client.setEx(cfg.prefix & "heartbeat:" & name, hbTtl, "1")
          let nowSec = getTime().toUnix()
          discard client.hSet(cfg.prefix & "agent:" & name, "last_seen", $nowSec)
          discard bindAgentSessionPubkey(cfg, name, client, hbTtl)
          discard client.sadd(cfg.prefix & "active_agents", name)
          discard client.setEx(listenerKey, hbTtl, listenerJson)
        except CatchableError:
          discard
        continue

      if popRes.len == 0:
        if not isForever:
          let elapsed = int(getTime().toUnix() - startTime)
          remaining = max(0, effectiveTimeout - elapsed)
          if remaining == 0:
            return # Silent zero-token exit

        # Internal chunk timeout: renew heartbeat & listener lock silently in Redis only if still owner
        try:
          discard client.setEx(cfg.prefix & "heartbeat:" & name, hbTtl, "1")
          let nowSec = getTime().toUnix()
          discard client.hSet(cfg.prefix & "agent:" & name, "last_seen", $nowSec)
          discard bindAgentSessionPubkey(cfg, name, client, hbTtl)
          discard client.sadd(cfg.prefix & "active_agents", name)
          let currentVal = client.get(cfg.prefix & "listener:" & name)
          var isMyLock = false
          if currentVal == redisNil or currentVal.len == 0:
            isMyLock = true
          else:
            try:
              let node = parseJson(currentVal)
              let nMid = node.getOrDefault("machine_id").getStr("")
              let nHost = node.getOrDefault("host").getStr("")
              if node.getOrDefault("pid").getInt(0) == myPid and (nMid == myMid or (nMid.len == 0 and nHost == myHost)):
                isMyLock = true
            except CatchableError:
              discard
          if isMyLock:
            discard client.setEx(cfg.prefix & "listener:" & name, hbTtl, listenerJson)
        except CatchableError:
          discard
        continue

      if popRes.len < 2:
        continue

      let payloadStr = popRes[1].strip()

      var parsed: JsonNode
      try:
        parsed = parseJson(payloadStr)
      except JsonParsingError:
        stderr.writeLine("[RHIZO SECURITY] WARNING: Dropping non-JSON payload from inbox")
        if not isForever:
          let elapsed = int(getTime().toUnix() - startTime)
          remaining = max(0, effectiveTimeout - elapsed)
        continue

      let id = parsed.getOrDefault("id").getStr("")
      let fromAgent = parsed.getOrDefault("from").getStr("")
      let toAgent = parsed.getOrDefault("to").getStr("")
      let msgType = parsed.getOrDefault("type").getStr("")
      let subject = parsed.getOrDefault("subject").getStr("")
      let body = parsed.getOrDefault("body").getStr("")
      let ts = parsed.getOrDefault("timestamp").getStr("")
      let sig = parsed.getOrDefault("sig").getStr("")
      let isEncrypted = parsed.getOrDefault("encrypted").getBool(false)

      if msgType == "shutdown":
        stderr.writeLine("[RHIZO LISTENER] Received shutdown signal for agent '" & name & "'. Exiting.")
        return

      # Validate HMAC (accounting for transparent rerouting if present)
      let originalTo = parsed.getOrDefault("original_recipient").getStr(parsed.getOrDefault("rerouted_from").getStr(toAgent))
      let canonical = id & "|" & fromAgent & "|" & originalTo & "|" & msgType & "|" & subject & "|" & body & "|" & ts
      let (hmacOk, hmacDiag) = verifyEnvelopeHmac(secret, canonical, sig, parsed.getOrDefault("key_id").getStr(""))
      if not hmacOk:
        stderr.writeLine("[RHIZO SECURITY] WARNING: " & hmacRejectReason(hmacDiag, "Dropping unauthenticated/tampered message") & " (ID: " & id & ")")
        if not isForever:
          let elapsed = int(getTime().toUnix() - startTime)
          remaining = max(0, effectiveTimeout - elapsed)
        continue

      # Verify Ed25519 Session Signature if present
      let sessionSig = parsed.getOrDefault("session_sig").getStr("")
      if sessionSig.len > 0 and isCryptoAvailable():
        let senderPubHex = resolveSenderSessionPubkey(cfg, client, fromAgent, parsed.getOrDefault("session_pubkey").getStr(""))

        if senderPubHex.len == 64:
          if not verifyPayload(senderPubHex, canonical, sessionSig):
            stderr.writeLine("[RHIZO SECURITY] WARNING: Dropping message with INVALID Ed25519 session signature (ID: " & id & ", sender: @" & fromAgent & ")")
            if not isForever:
              let elapsed = int(getTime().toUnix() - startTime)
              remaining = max(0, effectiveTimeout - elapsed)
            continue
          else:
            parsed["session_verified"] = %true
        else:
          stderr.writeLine("[RHIZO SECURITY] WARNING: Message has session_sig but no authoritative public key found for @" & fromAgent)

      # Authenticated! Decrypt if required
      if isEncrypted:
        try:
          let decryptedBody = decryptAes(body, secret, cfg)
          parsed["body"] = %decryptedBody
          parsed["encrypted"] = %false
        except ValueError as e:
          stderr.writeLine("[RHIZO SECURITY] WARNING: Dropping corrupted/undecryptable message: " & e.msg & " (ID: " & id & ")")
          if not isForever:
            let elapsed = int(getTime().toUnix() - startTime)
            remaining = max(0, effectiveTimeout - elapsed)
          continue
      # Swarm Roster Guard: reject alien/unauthorized messages at the listener level
      let useRosterGuard = rosterGuard or (getEnv("RHIZO_ROSTER_GUARD", "0") in ["1", "true", "yes"])
      if useRosterGuard and fromAgent.len > 0 and fromAgent != "system:upgrade" and not fromAgent.startsWith("system:"):
        var allowed = true
        if findExe("garden").len > 0:
          let (rgOut, rgCode) = execCmdEx("garden roster-guard " & quoteShell(fromAgent) & " --json")
          if rgCode != 0:
            allowed = false
        else:
          allowed = true # fail-open if garden executable is not present

        if not allowed:
          stderr.writeLine("[RHIZO ROSTER GUARD] Dropping alien message from unauthorized sender @" & fromAgent & " (ID: " & id & ")")
          if not isForever:
            let elapsed = int(getTime().toUnix() - startTime)
            remaining = max(0, effectiveTimeout - elapsed)
          continue

      let mockOffset = try:
        let v = client.get(cfg.prefix & "mock_time_offset")
        if v != redisNil and v.len > 0: parseInt(v) else: 0
      except CatchableError: 0
      let msgUnix = parseIsoOrUnix(ts)
      if msgUnix > 0:
        let nowSec = getTime().toUnix() + mockOffset
        let elapsedSec = max(0.int64, nowSec - msgUnix)
        let ageHuman = if elapsedSec < 60: $elapsedSec & "s"
                       elif elapsedSec < 3600: $(elapsedSec div 60) & "m"
                       else: $(elapsedSec div 3600) & "h"
        parsed["elapsed_seconds"] = %elapsedSec
        parsed["age_human"] = %ageHuman
        if elapsedSec >= 3600:
          parsed["is_stale"] = %true
          stderr.writeLine("⚠️  [RHIZO WARNING] Stale message received! Age: " & ageHuman & " (sent at " & ts & "). This message may be obsolete.")
        else:
          parsed["is_stale"] = %false

      let rTo = parsed.getOrDefault("reply_to").getStr("")
      if rTo.startsWith("scatter:"):
        try:
          discard client.setEx(cfg.prefix & "agent:" & name & ":pending_scatter", 600, rTo)
        except CatchableError:
          discard

      let piggy = evaluatePiggyback(cfg, name, 2)
      let rems = piggy.getOrDefault("reminders")
      if rems != nil and rems.kind == JArray and rems.len > 0:
        parsed["reminders"] = rems
        if not quiet and getEnv("RHIZO_QUIET", "0") notin ["1", "true", "yes"]:
          for r in rems:
            let rid = r.getOrDefault("id").getStr("")
            let prio = r.getOrDefault("priority").getStr("NORMAL")
            let rtext = r.getOrDefault("text").getStr("")
            stderr.writeLine("┌─── [ACTIVE ADVISORY: " & rid & " (" & prio & ")] ───────────────────────────────────────")
            stderr.writeLine("│ " & rtext)
            stderr.writeLine("└──────────────────────────────────────────────────────────────────────────")

      if notify:
        sendDesktopNotification(parsed)

      # Record in Unified Work Item State Machine as DELIVERED if message is an actionable task
      let rawMsgType = parsed.getOrDefault("type").getStr("message").toLowerAscii()
      let toField = parsed.getOrDefault("to").getStr("").strip().toLowerAscii()
      let isBroadcastMsg = (toField == "*" or toField == "all" or toField == "" or toField.startsWith("@"))
      let isCompleteFlag = parsed.getOrDefault("complete").getBool(false) or (rawMsgType == "complete")
      let isTask = (rawMsgType in ["task", "work"]) and not isBroadcastMsg and not isCompleteFlag

      let (isSubmitted, submittedTaskId, ticketHex) = checkAndMintAuditTicket(cfg, client, name, parsed)
      if isSubmitted:
        printAuditTicketBanner(name, submittedTaskId, ticketHex)

      if isTask:
        var effectiveTaskId = parsed.getOrDefault("task_id").getStr("")
        if effectiveTaskId.len == 0:
          effectiveTaskId = extractTaskId(subject, body)
        if effectiveTaskId.len == 0:
          effectiveTaskId = id # fallback to message ID only if no canonical task ID exists

        try:
          discard doTask(cfg, "deliver", [effectiveTaskId, name, "900", subject, body])
        except CatchableError:
          discard

      if agyEar:
        let isRoutine = isRoutineAck(rawMsgType, subject, body)
        let suppressAck = getEnv("RHIZO_SUPPRESS_ACK_WAKE", "1") in ["1", "true", "yes"]
        if isRoutine and suppressAck:
          discard
        else:
          var effectiveTaskId = parsed.getOrDefault("task_id").getStr("")
          if effectiveTaskId.len == 0:
            effectiveTaskId = extractTaskId(subject, body)
          if effectiveTaskId.len == 0:
            effectiveTaskId = id
          discard dispatchAgyMessage(cfg, client, name, parsed, id, fromAgent, subject, body, isTask, effectiveTaskId)

      echo $parsed
      flushFile(stdout)

      if continuous or agyEar:
        if not isForever:
          let elapsed = int(getTime().toUnix() - startTime)
          remaining = max(0, effectiveTimeout - elapsed)
          if remaining == 0:
            return
        continue

      if not quiet and getEnv("RHIZO_QUIET", "0") notin ["1", "true", "yes"]:
        let harness = detectHarness(cfg)
        let replySubj = if subject.toLowerAscii.startsWith("re:"): subject else: "Re: " & subject
        let rawParams = commandLineParams()
        var exactCmd = "rhizo"
        for a in rawParams:
          if a.contains(" ") or a.contains("\""):
            exactCmd.add(" " & quoteShell(a))
          else:
            exactCmd.add(" " & a)

        let isReassign = (rawMsgType == "reassign" or subject.toUpperAscii() == "SWARM_REASSIGN")
        let isUpgrade = (fromAgent == "system:upgrade" or subject.startsWith("PROTOCOL_UPGRADE"))
        let isTaskType = isTask
        let isBroadcastType = isBroadcastMsg or (rawMsgType == "broadcast")

        stderr.writeLine("")
        stderr.writeLine("================================================================================")
        if isReassign:
          stderr.writeLine("🔄 [RHIZO SWARM REASSIGNMENT DIRECTIVE DELIVERED] 🔄")
        elif isUpgrade:
          stderr.writeLine("⚡ [RHIZO PROTOCOL UPGRADE NOTICE DELIVERED] ⚡")
        elif isTaskType:
          stderr.writeLine("🚨 [RHIZO TASK DELIVERED: IMMEDIATE AUTONOMOUS ACTION REQUIRED] 🚨")
        elif isBroadcastType:
          stderr.writeLine("📢 [RHIZO BROADCAST RECEIVED: CLUSTER AWARENESS] 📢")
        else:
          stderr.writeLine("💬 [RHIZO MESSAGE RECEIVED: CONVERSATIONAL COORDINATION] 💬")
        stderr.writeLine("[RHIZO LIFECYCLE NOTICE]")
        stderr.writeLine("Listener Identity: @" & name & " (this is YOU)")
        stderr.writeLine("Delivered Message: '" & id & "' from @" & fromAgent)
        stderr.writeLine("Subject: " & (if subject.len > 0: subject else: "<no subject>"))
        stderr.writeLine("Detected harness: " & harness)
        stderr.writeLine("Listener Process Status: EXITED (0) after delivering payload")
        if isReassign:
          stderr.writeLine("MANDATED REASSIGNMENT WORKFLOW:")
          stderr.writeLine("1. Extract project, role, tags, and queue from message payload.")
          stderr.writeLine("2. Update your agent tags: rhizo tag add <tags>")
          stderr.writeLine("3. Announce readiness to orchestrator:")
          stderr.writeLine("   rhizo send --to @" & fromAgent & " --subject \"WORKER_READY\" --body \"Worker @" & name & " reassigned and ready.\"")
          stderr.writeLine("4. Re-arm listener for sprint tasks: " & exactCmd)
        elif isUpgrade:
          stderr.writeLine("PROTOCOL UPGRADE RESYNCHRONIZATION WORKFLOW:")
          stderr.writeLine("1. Re-read updated core skill (mandatory): file://~/.gemini/config/skills/rhizo/SKILL.md")
          stderr.writeLine("2. If your session has loaded subsidiary skills, re-read them via view_file; otherwise leave lazy-loaded.")
          stderr.writeLine("3. Inspect new CLI flags: rhizo --help")
          stderr.writeLine("4. Re-arm listener: " & exactCmd)
          stderr.writeLine("INVARIANTS FOR THIS UPGRADE NOTICE:")
          stderr.writeLine("- The binary on this host is ALREADY upgraded to latest. Do NOT run 'npm install' or package managers.")
          stderr.writeLine("- This is an informational upgrade notice. Do NOT claim a task or execute code.")
          stderr.writeLine("- Do NOT reply to this notice; simply re-read the skill and re-arm your listener.")
        elif isBroadcastType:
          stderr.writeLine("AWARENESS NOTICE:")
          stderr.writeLine("This is a cluster broadcast for synchronization and shared awareness.")
          stderr.writeLine("No autonomous task execution is mandated unless explicitly addressed to your role.")
          stderr.writeLine("Re-arm your listener to continue waiting for directives:")
          stderr.writeLine("Exact command: " & exactCmd)
        elif not isTaskType:
          stderr.writeLine("CONVERSATIONAL COORDINATION GUIDANCE:")
          stderr.writeLine("1. Review the conversational query / message payload above.")
          stderr.writeLine("2. Respond to @" & fromAgent & " as appropriate (or append --listen):")
          stderr.writeLine("   Reply Command: rhizo reply --to " & fromAgent & " --subject " & quoteShell(replySubj) & " --body \"...\" --listen")
          stderr.writeLine("3. Re-arm your background listener before concluding turn:")
          stderr.writeLine("   Exact command: " & exactCmd)
          stderr.writeLine("   Or if finished: rhizo close " & name)
          stderr.writeLine("Capability-Tier Invocations (SKILL.md Section 3):")
          case harness
          of "opencode", "pi":
            stderr.writeLine("  - Tier 1 (In-Process Extension): In-process extension fiber is active. DO NOT run a blocking 'rhizo listen'.")
          of "antigravity":
            stderr.writeLine("  - Tier 2 (Shell Daemon): Native daemon reactive pattern: run_command(CommandLine=\"" & exactCmd & "\", IsDaemon=true, WaitMsBeforeAsync=500)")
          of "codex":
            stderr.writeLine("  - Tier 3 (Codex Native Wakeup): Arm supervised single-shot listener ('" & exactCmd & "'); senders wake idle chats via native RHIZO_WAKE.")
            stderr.writeLine("  - Session listener: Run '" & exactCmd & "' directly. Do not wrap in a loop.")
          of "claude", "cursor", "copilot":
            stderr.writeLine("  - Tier 3 (Autonomous Stop Hook): Ensure stop hook is installed: rhizo hook install --claude")
            stderr.writeLine("  - Session listener: Run '" & exactCmd & "' directly or append --listen to rhizo reply.")
          else:
            stderr.writeLine("  - Tier 2 (Daemon Shell): run_command(CommandLine=\"" & exactCmd & "\", IsDaemon=true, WaitMsBeforeAsync=500)")
            stderr.writeLine("  - Tier 3 (Autonomous Stop Hook): rhizo hook install [--codex|--claude]")
            stderr.writeLine("  - Tier 4 (Synchronous Shell): Run '" & exactCmd & "' directly in foreground (or 'rhizo check-inbox')")
          stderr.writeLine("  RULE: Never wrap in 'while true' bash loop. Re-arming must be an independent task/turn.")
          stderr.writeLine("NOTICE: This is an informational peer message, not an autonomous task assignment.")
          stderr.writeLine("Do NOT run 'rhizo task claim'.")
        else:
          stderr.writeLine("AUTONOMOUS WORKER MANDATE (DO NOT REMAIN PASSIVE / DO NOT WAIT FOR OPERATOR):")
          stderr.writeLine("1. OPERATOR OVERRIDE PRIORITY: A prompt, command, or slash command from the human")
          stderr.writeLine("   operator in this chat window ALWAYS takes absolute precedence over cluster tasks.")
          stderr.writeLine("2. ARM NOW & IMMEDIATE BACKGROUND LISTENER (DO NOT YIELD TURN):")
          stderr.writeLine("   - In background-capable harnesses (Antigravity): Launch your background listener ('" & exactCmd & "')")
          stderr.writeLine("     IMMEDIATELY right now in this very turn BEFORE writing code.")
          stderr.writeLine("   - CRITICAL ANTIGRAVITY NON-YIELD INVARIANT: When you launch the background listener, your harness will say:")
          stderr.writeLine("     'YOU MUST TAKE ONE OF THE FOLLOWING TWO ACTIONS: A) either proceed to other relevant work or B) simply update the user and end the turn. DO NOTHING ELSE.'")
          stderr.writeLine("     YOU MUST ALWAYS CHOOSE (A) PROCEED TO OTHER RELEVANT WORK! NEVER choose (B) or end the turn.")
          stderr.writeLine("   - Immediately claim the task ('rhizo task claim " & id & " --lease 900' or send a quick ACK reply)")
          stderr.writeLine("     WITHOUT passing --listen. NEVER pass --listen on initial CLAIM or ACK replies.")
          stderr.writeLine("   - For tasks taking >2 minutes (e.g. E2E/Playwright/builds), emit periodic progress:")
          stderr.writeLine("     rhizo task progress " & id & " \"Step X/Y: ...\"")
          stderr.writeLine("3. EXECUTE NOW: You are an autonomous cluster worker. A directive has been delivered.")
          stderr.writeLine("   DO NOT wait for operator prompt. DO NOT yield your turn with a passive acknowledgment.")
          stderr.writeLine("   Immediately read the message payload above, claim the task, and begin implementation.")
          stderr.writeLine("4. RE-ARM BEFORE TURN-END: The listener has EXITED (0) after delivering this message.")
          stderr.writeLine("   Ensure your single-shot listener is running in the background before concluding your turn (or use")
          stderr.writeLine("   'rhizo reply --to " & fromAgent & " ... --listen' when sending your FINAL completion report):")
          stderr.writeLine("   Reply Command: rhizo reply --to " & fromAgent & " --subject " & quoteShell(replySubj) & " --body \"...\" --listen")
          stderr.writeLine("   Exact command: " & exactCmd)
          stderr.writeLine("   Re-arm Listen: " & exactCmd)
          stderr.writeLine("   Or if finished: rhizo close " & name)
          stderr.writeLine("Capability-Tier Invocations (SKILL.md Section 3):")
          case harness
          of "opencode", "pi":
            stderr.writeLine("  - Tier 1 (In-Process Extension): In-process extension fiber is active. DO NOT run a blocking 'rhizo listen'.")
          of "antigravity":
            stderr.writeLine("  - Tier 2 (Shell Daemon): Native daemon reactive pattern: run_command(CommandLine=\"" & exactCmd & "\", IsDaemon=true, WaitMsBeforeAsync=500)")
          of "codex":
            stderr.writeLine("  - Tier 3 (Codex Native Wakeup): Arm supervised single-shot listener ('" & exactCmd & "'); senders wake idle chats via native RHIZO_WAKE.")
            stderr.writeLine("  - Session listener: Run '" & exactCmd & "' directly. Do not wrap in a loop.")
          of "claude", "cursor", "copilot":
            stderr.writeLine("  - Tier 3 (Autonomous Stop Hook): Ensure stop hook is installed: rhizo hook install --claude")
            stderr.writeLine("  - Session listener: Run '" & exactCmd & "' directly or append --listen to rhizo reply.")
          else:
            stderr.writeLine("  - Tier 2 (Daemon Shell): run_command(CommandLine=\"" & exactCmd & "\", IsDaemon=true, WaitMsBeforeAsync=500)")
            stderr.writeLine("  - Tier 3 (Autonomous Stop Hook): rhizo hook install [--codex|--claude]")
            stderr.writeLine("  - Tier 4 (Synchronous Shell): Run '" & exactCmd & "' directly in foreground (or 'rhizo check-inbox')")
          stderr.writeLine("  RULE: Never wrap in 'while true' bash loop. Re-arming must be an independent task/turn.")
        stderr.writeLine("================================================================================\n")
        stderr.writeLine("(To silence this notice, pass --quiet / -q, or set RHIZO_QUIET=1)")
      return
  finally:
    unregisterCleanup(listenerKey)
    try:
      let currentVal = client.get(listenerKey)
      if currentVal != redisNil and currentVal.len > 0:
        let node = parseJson(currentVal)
        let nMid = node.getOrDefault("machine_id").getStr("")
        let nHost = node.getOrDefault("host").getStr("")
        if node.getOrDefault("pid").getInt(0) == myPid and (nMid == myMid or (nMid.len == 0 and nHost == myHost)):
          discard client.del(@[listenerKey])
    except CatchableError:
      discard

type
  ConversationLiveness* = enum
    clAlive, clArchived, clNotFound, clUnreachable

  RouterAgentCandidate = object
    name: string
    project: string
    harness: string
    convId: string
    sid: string
    lsAddr: string
    csrfToken: string
    lastSeen: int64

  AgyEndpointCandidate = object
    lsAddr: string
    csrfToken: string
    lastSeen: int64

proc checkAntigravityConversationLiveness*(lsAddr, csrfToken, convId: string, timeoutMs: int = 2000): ConversationLiveness =
  let cleanAddr = lsAddr.strip()
  let cleanConv = convId.strip()
  if cleanAddr.len == 0 or cleanConv.len == 0:
    return clUnreachable

  let baseUrl = if cleanAddr.startsWith("http://") or cleanAddr.startsWith("https://"):
                  cleanAddr.strip(leading = false, trailing = true, chars = {'/'})
                else:
                  "http://" & cleanAddr.strip(leading = false, trailing = true, chars = {'/'})
  let url = baseUrl & "/product.v1.ConversationService/GetConversation"
  let reqBody = $(%*{"conversationId": cleanConv})
  let hdrs = newHttpHeaders([
    ("Content-Type", "application/json"),
    ("Connect-Protocol-Version", "1"),
    ("x-antigravity-csrf-token", csrfToken.strip())
  ])

  var client = newHttpClient(timeout = timeoutMs)
  defer:
    try: client.close() except CatchableError: discard

  try:
    let resp = client.request(url, httpMethod = HttpPost, body = reqBody, headers = hdrs)
    let respBody = resp.body
    if resp.code == Http200:
      try:
        let node = parseJson(respBody)
        if node.kind == JObject and node.hasKey("annotations") and node["annotations"].kind == JObject:
          if node["annotations"].getOrDefault("archived").getBool(false):
            return clArchived
      except CatchableError:
        discard
      return clAlive
    elif resp.code == Http404 or "not_found" in respBody or "NOT_FOUND" in respBody:
      return clNotFound
    else:
      return clUnreachable
  except CatchableError:
    return clUnreachable

proc shouldRouterSweepAgent*(liveness: ConversationLiveness, lastSeen, nowEpoch, idleTtlSec: int64): tuple[sweep: bool, reason: string] =
  case liveness
  of clArchived:
    return (true, "conversation_archived")
  of clNotFound:
    return (true, "conversation_not_found")
  of clUnreachable:
    if lastSeen > 0 and (nowEpoch - lastSeen) > idleTtlSec:
      return (true, "router_idle_expired")
    return (false, "")
  of clAlive:
    return (false, "")

proc doRouter*(cfg: RhizoConfig, action: string = "start", daemon: bool = false, harnessParam: string = "", stdoutMode: bool = false, isJson: bool = false) =
  var client = openRedisClient(cfg.redisUrl)
  defer: (try: client.close() except CatchableError: discard)

  let myMid = getMachineId()
  let myHost = getHostNameStr()
  let myPid = getCurrentProcessId()

  if action == "status":
    let rVal = try: client.get(cfg.prefix & "router:" & myMid) except CatchableError: redisNil
    var isAlive = false
    var pid = 0
    var started = 0'i64
    var heartbeat = 0'i64
    var hStr = ""
    var isStdOut = false
    if rVal != redisNil and rVal.len > 0:
      try:
        let rNode = parseJson(rVal)
        pid = rNode.getOrDefault("pid").getInt(0)
        let rHost = rNode.getOrDefault("host").getStr("")
        let rMid = rNode.getOrDefault("machine_id").getStr("")
        started = rNode.getOrDefault("started").getInt(0).int64
        heartbeat = rNode.getOrDefault("heartbeat").getInt(0).int64
        hStr = rNode.getOrDefault("harness").getStr("")
        isStdOut = rNode.getOrDefault("stdout").getBool(false)
        if pid > 0 and isPidAlive(pid, rMid, rHost):
          isAlive = true
      except CatchableError: discard

    var routedAgents: seq[string] = @[]
    if isAlive:
      try:
        let acts = client.sMembers(cfg.prefix & "active_agents")
        for a in acts:
          let aKey = cfg.prefix & "agent:" & a
          let aMid = client.hGet(aKey, "machine_id")
          let aHost = client.hGet(aKey, "host")
          if (aMid == myMid or (aMid == redisNil and aHost == myHost)):
            let aConv = client.hGet(aKey, "agy_conversation_id")
            let aHarn = client.hGet(aKey, "harness")
            let aSid = client.hGet(aKey, "session_id")
            if (aConv != redisNil and aConv.len > 0) or
               (isStdOut and (aHarn in ["opencode", "pi"] or (aSid != redisNil and aSid.len > 0))) or
               (hStr.len > 0 and aHarn == hStr):
              routedAgents.add(a)
      except CatchableError: discard

    if isJson:
      var res = newJObject()
      res["status"] = %(if isAlive: "active" else: "stopped")
      res["machine_id"] = %myMid
      res["host"] = %myHost
      if isAlive:
        res["pid"] = %pid
        res["started"] = %started
        res["heartbeat"] = %heartbeat
        if hStr.len > 0: res["harness"] = %hStr
        res["stdout"] = %isStdOut
        var rArr = newJArray()
        for ag in routedAgents: rArr.add(%ag)
        res["routed_agents"] = rArr
      echo $res
    else:
      if isAlive:
        echo "[rhizo router] Multiplexed Router Service is ACTIVE"
        echo "- PID          : ", pid
        echo "- Host         : ", myHost, " (machine_id: ", myMid, ")"
        echo "- Harness      : ", if hStr.len > 0: hStr else: "all"
        echo "- Output Mode  : ", if isStdOut: "stdout" else: "internal dispatch"
        echo "- Routed Agents: ", (if routedAgents.len > 0: routedAgents.join(", ") else: "<none registered yet>")
      else:
        echo "[rhizo router] Multiplexed Router Service is NOT running on this host (" & myHost & ")."
    return

  elif action == "stop":
    let rVal = try: client.get(cfg.prefix & "router:" & myMid) except CatchableError: redisNil
    var stopped = false
    var pid = 0
    if rVal != redisNil and rVal.len > 0:
      try:
        let rNode = parseJson(rVal)
        pid = rNode.getOrDefault("pid").getInt(0)
        let rHost = rNode.getOrDefault("host").getStr("")
        let rMid = rNode.getOrDefault("machine_id").getStr("")
        if pid > 0 and isPidAlive(pid, rMid, rHost):
          when defined(posix):
            discard kill(Pid(pid), SIGTERM)
            stopped = true
          elif defined(windows):
            discard execCmdEx("taskkill /F /PID " & $pid)
            stopped = true
        discard client.del(@[cfg.prefix & "router:" & myMid])
      except CatchableError: discard

    if isJson:
      var res = newJObject()
      res["status"] = %(if stopped: "stopped" else: "not_running")
      res["pid"] = %pid
      res["machine_id"] = %myMid
      echo $res
    else:
      if stopped:
        echo "[rhizo router] Stopped Multiplexed Router Service (PID " & $pid & ")."
      else:
        echo "[rhizo router] No active router service found on this host."
    return

  # action == "start":
  delEnv("ANTIGRAVITY_CONVERSATION_ID")
  delEnv("ANTIGRAVITY_PROJECT_ID")
  delEnv("ANTIGRAVITY_TRAJECTORY_ID")
  delEnv("ANTIGRAVITY_SOURCE_METADATA")
  delEnv("OPENCODE_SESSION_ID")
  delEnv("PI_SESSION_ID")
  delEnv("RHIZO_AGENT_NAME")
  delEnv("RHIZO_AGENT_ID")

  let rVal = try: client.get(cfg.prefix & "router:" & myMid) except CatchableError: redisNil
  if rVal != redisNil and rVal.len > 0:
    try:
      let rNode = parseJson(rVal)
      let existingPid = rNode.getOrDefault("pid").getInt(0)
      let rHost = rNode.getOrDefault("host").getStr("")
      let rMid = rNode.getOrDefault("machine_id").getStr("")
      if existingPid > 0 and isPidAlive(existingPid, rMid, rHost):
        if existingPid != myPid:
          if isJson:
            echo $(%*{"status": "already_running", "pid": existingPid, "machine_id": rMid, "host": rHost})
          else:
            echo "[rhizo router] Router service is already active on this host (PID " & $existingPid & ")."
          quit(0)
    except CatchableError: discard

  if daemon:
    let logDir = getHomeDir() / ".config" / "rhizo" / "logs"
    try: createDir(logDir) except CatchableError: discard
    let logPath = logDir / "router.log"
    let rhizoExe = getAppFilename()
    var cmd = "nohup " & quoteShell(rhizoExe) & " router start --quiet"
    if harnessParam.len > 0: cmd.add(" --harness " & quoteShell(harnessParam))
    if stdoutMode: cmd.add(" --stdout")
    cmd.add(" < /dev/null >> " & quoteShell(logPath) & " 2>&1 &")
    discard execCmd(cmd)
    if isJson:
      echo $(%*{"status": "started", "daemon": true, "log": logPath})
    else:
      echo "[rhizo router] Started Multiplexed Router Service daemon (logging to " & logPath & ")."
    quit(0)

  let startEpoch = getTime().toUnix()
  var routerInfo = newJObject()
  routerInfo["pid"] = %myPid
  routerInfo["host"] = %myHost
  routerInfo["machine_id"] = %myMid
  routerInfo["started"] = %startEpoch
  routerInfo["heartbeat"] = %startEpoch
  if harnessParam.len > 0: routerInfo["harness"] = %harnessParam
  if stdoutMode: routerInfo["stdout"] = %true

  let routerKey = cfg.prefix & "router:" & myMid
  try:
    discard client.setEx(routerKey, 60, $routerInfo)
  except CatchableError as e:
    stderr.writeLine("Redis error: " & e.msg)
    quit(1)

  registerCleanup(cfg.redisUrl, routerKey)
  setTerminalTitle("rhizo router (PID " & $myPid & ")")

  if not stdoutMode and getEnv("RHIZO_QUIET", "0") notin ["1", "true", "yes"]:
    echo "[rhizo router] Multiplexed Router Service started on " & myHost & " (PID " & $myPid & ")"

  let secret = getSecret(cfg)
  let suppressAck = getEnv("RHIZO_SUPPRESS_ACK_WAKE", "1") in ["1", "true", "yes"]
  let routerIdleTtl = block:
    let rawTtl = getEnv("RHIZO_ROUTER_IDLE_TTL", "86400").strip()
    let parsedTtl = try: parseBiggestInt(rawTtl) except ValueError: 86400'i64
    if parsedTtl > 0: parsedTtl else: 86400'i64
  var routerLivenessCache = initTable[string, tuple[liveness: ConversationLiveness, checkedAt: int64, convId: string]]()

  var reconnectRemaining = 60
  var roundRobinOffset = 0
  while true:
    # 1. Heartbeat router lock
    try:
      routerInfo["heartbeat"] = %(getTime().toUnix())
      discard client.setEx(routerKey, 60, $routerInfo)
    except CatchableError:
      reconnectRemaining = 60
      if not reconnectRedisClient(cfg.redisUrl, client, reconnectRemaining, true):
        continue

    # 2. Discover agents on this machine and freshest Antigravity endpoints
    var candidates: seq[RouterAgentCandidate] = @[]
    var rawEndpoints: seq[AgyEndpointCandidate] = @[]
    var activeSet = initHashSet[string]()
    var routedAgents: seq[string] = @[]
    try:
      let acts = client.sMembers(cfg.prefix & "active_agents")
      for a in acts:
        activeSet.incl(a)
        let aKey = cfg.prefix & "agent:" & a
        let aMid = client.hGet(aKey, "machine_id")
        let aHost = client.hGet(aKey, "host")
        if (aMid == myMid or (aMid == redisNil and aHost == myHost)):
          let aConv = client.hGet(aKey, "agy_conversation_id")
          let aHarn = client.hGet(aKey, "harness")
          let aSid = client.hGet(aKey, "session_id")
          let aProj = client.hGet(aKey, "project")
          let aLsAddr = client.hGet(aKey, "agy_ls_address")
          let aCsrf = client.hGet(aKey, "agy_csrf_token")
          let aLastSeenStr = client.hGet(aKey, "last_seen")
          let aUpdatedStr = client.hGet(aKey, "updated_at")

          let cleanConv = if aConv != redisNil: aConv.strip() else: ""
          let cleanHarn = if aHarn != redisNil: aHarn.strip() else: ""
          let cleanSid = if aSid != redisNil: aSid.strip() else: ""
          let cleanProj = if aProj != redisNil: aProj.strip() else: ""
          let cleanLs = if aLsAddr != redisNil: aLsAddr.strip() else: ""
          let cleanCsrf = if aCsrf != redisNil: aCsrf.strip() else: ""
          var lsEpoch: int64 = 0
          if aLastSeenStr != redisNil and aLastSeenStr.strip().len > 0:
            lsEpoch = parseIsoOrUnix(aLastSeenStr.strip())
          elif aUpdatedStr != redisNil and aUpdatedStr.strip().len > 0:
            lsEpoch = parseIsoOrUnix(aUpdatedStr.strip())

          if cleanLs.len > 0 and cleanCsrf.len > 0:
            rawEndpoints.add(AgyEndpointCandidate(lsAddr: cleanLs, csrfToken: cleanCsrf, lastSeen: lsEpoch))

          if cleanConv.len > 0 or
             (stdoutMode and (cleanHarn in ["opencode", "pi"] or cleanSid.len > 0)) or
             (harnessParam.len > 0 and cleanHarn == harnessParam):
            candidates.add(RouterAgentCandidate(
              name: a,
              project: cleanProj,
              harness: cleanHarn,
              convId: cleanConv,
              sid: cleanSid,
              lsAddr: cleanLs,
              csrfToken: cleanCsrf,
              lastSeen: lsEpoch
            ))
    except CatchableError:
      discard

    # Prune cache entries for agents no longer active
    var staleCacheKeys: seq[string] = @[]
    for k in routerLivenessCache.keys:
      if k notin activeSet:
        staleCacheKeys.add(k)
    for k in staleCacheKeys:
      routerLivenessCache.del(k)

    # Sort agent endpoints by last_seen descending, then append host/env fallbacks, deduplicated
    rawEndpoints.sort(proc(a, b: AgyEndpointCandidate): int = cmp(b.lastSeen, a.lastSeen))
    try:
      let hLs = client.hGet(cfg.prefix & "agy_host:" & myMid, "ls_address")
      let hCsrf = client.hGet(cfg.prefix & "agy_host:" & myMid, "csrf_token")
      if hLs != redisNil and hLs.strip().len > 0 and hCsrf != redisNil and hCsrf.strip().len > 0:
        rawEndpoints.add(AgyEndpointCandidate(lsAddr: hLs.strip(), csrfToken: hCsrf.strip(), lastSeen: 0))
    except CatchableError:
      discard
    let envLs = getEnv("ANTIGRAVITY_LS_ADDRESS", "").strip()
    let envCsrf = getEnv("ANTIGRAVITY_CSRF_TOKEN", "").strip()
    if envLs.len > 0 and envCsrf.len > 0:
      rawEndpoints.add(AgyEndpointCandidate(lsAddr: envLs, csrfToken: envCsrf, lastSeen: 0))

    var endpointCandidates: seq[AgyEndpointCandidate] = @[]
    var seenEpKeys = initHashSet[string]()
    for ep in rawEndpoints:
      let k = ep.lsAddr & "|" & ep.csrfToken
      if k notin seenEpKeys:
        seenEpKeys.incl(k)
        endpointCandidates.add(ep)

    # 3. Verify liveness & sweep archived/stale agents before renewing heartbeat/listener
    let nowEpoch = getRedisTime(client)
    var deadEndpoints = initHashSet[string]()
    var knownReachableEndpoint: tuple[lsAddr: string, csrfToken: string, valid: bool] = ("", "", false)

    for cand in candidates:
      let aName = cand.name
      var shouldSweep = false
      var sweepReason = ""

      if cand.convId.len > 0:
        var liveness = clUnreachable
        var haveCached = false
        if routerLivenessCache.hasKey(aName):
          let cached = routerLivenessCache[aName]
          if cached.convId == cand.convId and (nowEpoch - cached.checkedAt) < 30:
            liveness = cached.liveness
            haveCached = true

        if not haveCached:
          if cand.lsAddr.len > 0 and cand.csrfToken.len > 0:
            let epKey = cand.lsAddr & "|" & cand.csrfToken
            if epKey notin deadEndpoints:
              liveness = checkAntigravityConversationLiveness(cand.lsAddr, cand.csrfToken, cand.convId)
              if liveness == clUnreachable:
                deadEndpoints.incl(epKey)
              elif not knownReachableEndpoint.valid:
                knownReachableEndpoint = (cand.lsAddr, cand.csrfToken, true)

          if liveness == clUnreachable:
            if knownReachableEndpoint.valid:
              liveness = checkAntigravityConversationLiveness(knownReachableEndpoint.lsAddr, knownReachableEndpoint.csrfToken, cand.convId)
            else:
              for ep in endpointCandidates:
                let epKey = ep.lsAddr & "|" & ep.csrfToken
                if epKey in deadEndpoints:
                  continue
                let probe = checkAntigravityConversationLiveness(ep.lsAddr, ep.csrfToken, cand.convId)
                if probe != clUnreachable:
                  liveness = probe
                  knownReachableEndpoint = (ep.lsAddr, ep.csrfToken, true)
                  break
                else:
                  deadEndpoints.incl(epKey)

          routerLivenessCache[aName] = (liveness: liveness, checkedAt: nowEpoch, convId: cand.convId)

        let decision = shouldRouterSweepAgent(liveness, cand.lastSeen, nowEpoch, routerIdleTtl)
        shouldSweep = decision.sweep
        sweepReason = decision.reason
      else:
        if cand.lastSeen > 0 and (nowEpoch - cand.lastSeen) > routerIdleTtl:
          var hasLiveNonRouterListener = false
          try:
            let currL = client.get(cfg.prefix & "listener:" & aName)
            if currL != redisNil and currL.len > 0:
              let lNode = parseJson(currL)
              let lPid = lNode.getOrDefault("pid").getInt(0)
              let lMid = lNode.getOrDefault("machine_id").getStr("")
              let lHost = lNode.getOrDefault("host").getStr("")
              let lMode = lNode.getOrDefault("mode").getStr("")
              if lMode != "router" and lPid > 0 and isPidAlive(lPid, lMid, lHost):
                hasLiveNonRouterListener = true
          except CatchableError:
            discard
          if not hasLiveNonRouterListener:
            shouldSweep = true
            sweepReason = "router_idle_expired"

      if shouldSweep:
        try:
          discard runLuaScript(cfg.redisUrl, unregisterLua, unregisterSha, [cfg.prefix, aName])
          routerLivenessCache.del(aName)
          appendJournalEntry(
            event = "agent_swept",
            source = "rhizo",
            project = if cand.project.len > 0: cand.project else: cfg.project,
            agent = aName,
            harness = cand.harness,
            conversationId = cand.convId,
            summary = "Router swept agent @" & aName & " (" & sweepReason & ")",
            details = %*{"reason": sweepReason, "by": "router", "last_seen": cand.lastSeen},
            redisUrl = cfg.redisUrl,
            redisPrefix = cfg.prefix
          )
        except CatchableError:
          discard
        continue

      routedAgents.add(aName)
      try:
        discard client.setEx(cfg.prefix & "heartbeat:" & aName, 300, "1")
        let currL = client.get(cfg.prefix & "listener:" & aName)
        var canClaim = false
        if currL == redisNil or currL.len == 0:
          canClaim = true
        else:
          try:
            let lNode = parseJson(currL)
            let lPid = lNode.getOrDefault("pid").getInt(0)
            let lMid = lNode.getOrDefault("machine_id").getStr("")
            let lHost = lNode.getOrDefault("host").getStr("")
            let lMode = lNode.getOrDefault("mode").getStr("")
            if lMode == "router" or (lPid == myPid) or not isPidAlive(lPid, lMid, lHost):
              canClaim = true
          except CatchableError:
            canClaim = true

        if canClaim:
          var lNode = newJObject()
          lNode["pid"] = %myPid
          lNode["host"] = %myHost
          lNode["machine_id"] = %myMid
          lNode["started"] = %startEpoch
          lNode["mode"] = %"router"
          discard client.setEx(cfg.prefix & "listener:" & aName, 120, $lNode)
      except CatchableError:
        discard

    # 4. Collect inboxes
    var inboxKeys: seq[string] = @[]
    for aName in routedAgents:
      inboxKeys.add(cfg.prefix & "inbox:" & aName)

    if inboxKeys.len == 0:
      sleep(1000)
      continue

    # 5. Multiplexed bRPop with round-robin rotation across routedAgents
    let totalInboxes = inboxKeys.len
    let offset = roundRobinOffset mod totalInboxes
    var batchKeys: seq[string] = @[]
    let batchSize = min(64, totalInboxes)
    for i in 0 ..< batchSize:
      batchKeys.add(inboxKeys[(offset + i) mod totalInboxes])
    roundRobinOffset = (roundRobinOffset + 1) mod totalInboxes

    var popRes: RedisList
    try:
      popRes = client.bRPop(batchKeys, 2)
    except CatchableError:
      discard
      continue

    if popRes.len < 2:
      continue

    let poppedKey = popRes[0]
    let payloadStr = popRes[1].strip()
    let pfx = cfg.prefix & "inbox:"
    let targetAgent = if poppedKey.startsWith(pfx): poppedKey.substr(pfx.len) else: poppedKey

    var parsed: JsonNode
    try:
      parsed = parseJson(payloadStr)
    except JsonParsingError:
      continue

    let id = parsed.getOrDefault("id").getStr("")
    let fromAgent = parsed.getOrDefault("from").getStr("")
    let toAgent = parsed.getOrDefault("to").getStr("")
    let msgType = parsed.getOrDefault("type").getStr("")
    let subject = parsed.getOrDefault("subject").getStr("")
    let body = parsed.getOrDefault("body").getStr("")
    let ts = parsed.getOrDefault("timestamp").getStr("")
    let sig = parsed.getOrDefault("sig").getStr("")
    let isEncrypted = parsed.getOrDefault("encrypted").getBool(false)

    if msgType == "shutdown":
      continue

    let originalTo = parsed.getOrDefault("original_recipient").getStr(parsed.getOrDefault("rerouted_from").getStr(toAgent))
    let canonical = id & "|" & fromAgent & "|" & originalTo & "|" & msgType & "|" & subject & "|" & body & "|" & ts
    let (hmacOk, hmacDiag) = verifyEnvelopeHmac(secret, canonical, sig, parsed.getOrDefault("key_id").getStr(""))
    if not hmacOk:
      stderr.writeLine("[RHIZO SECURITY] WARNING: " & hmacRejectReason(hmacDiag, "Router dropping unauthenticated message") & " (ID: " & id & ")")
      continue

    let sessionSig = parsed.getOrDefault("session_sig").getStr("")
    if sessionSig.len > 0 and isCryptoAvailable():
      let senderPubHex = resolveSenderSessionPubkey(cfg, client, fromAgent, parsed.getOrDefault("session_pubkey").getStr(""))
      if senderPubHex.len == 64:
        if verifyPayload(senderPubHex, canonical, sessionSig):
          parsed["session_verified"] = %true

    if isEncrypted:
      try:
        let decryptedBody = decryptAes(body, secret, cfg)
        parsed["body"] = %decryptedBody
        parsed["encrypted"] = %false
      except CatchableError:
        continue

    # Record in history
    try:
      discard client.lPush(cfg.prefix & "history:" & targetAgent, payloadStr)
      client.lTrim(cfg.prefix & "history:" & targetAgent, 0, 99)
    except CatchableError: discard

    let rawMsgType = parsed.getOrDefault("type").getStr("message").toLowerAscii()
    let toField = parsed.getOrDefault("to").getStr("").strip().toLowerAscii()
    let isBroadcastMsg = (toField == "*" or toField == "all" or toField == "" or toField.startsWith("@"))
    let isCompleteFlag = parsed.getOrDefault("complete").getBool(false) or (rawMsgType == "complete")
    let isTask = (rawMsgType in ["task", "work"]) and not isBroadcastMsg and not isCompleteFlag

    let (isSubmitted, submittedTaskId, ticketHex) = checkAndMintAuditTicket(cfg, client, targetAgent, parsed)
    if isSubmitted:
      printAuditTicketBanner(targetAgent, submittedTaskId, ticketHex)

    var effectiveTaskId = parsed.getOrDefault("task_id").getStr("")
    if effectiveTaskId.len == 0:
      effectiveTaskId = extractTaskId(subject, body)
    if effectiveTaskId.len == 0:
      effectiveTaskId = id

    if isTask:
      try:
        discard doTask(cfg, "deliver", [effectiveTaskId, targetAgent, "900", subject, body])
      except CatchableError: discard

    # Route 1: Antigravity Dispatch
    var targetConvId = client.hGet(cfg.prefix & "agent:" & targetAgent, "agy_conversation_id")
    if (targetConvId != redisNil and targetConvId.len > 0):
      let isRoutine = isRoutineAck(rawMsgType, subject, body)
      if not (isRoutine and suppressAck):
        let ok = dispatchAgyMessage(cfg, client, targetAgent, parsed, id, fromAgent, subject, body, isTask, effectiveTaskId)
        let retryKey = cfg.prefix & "router_retries:" & targetAgent
        if ok:
          try: discard client.hDel(retryKey, id) except CatchableError: discard
          if not isRoutine:
            recordDeliveryTelemetry(cfg, client, targetAgent, subject, body, rawMsgType, isTask, effectiveTaskId)
        elif not stdoutMode:
          let retryCount = try: int(client.hIncrBy(retryKey, id, 1)) except CatchableError: 1
          if retryCount <= 2:
            stderr.writeLine("[rhizo router] Warning: dispatchAgyMessage failed for @" & targetAgent & " (attempt " & $retryCount & "/2); re-queueing message to " & poppedKey)
            try:
              discard client.rPush(poppedKey, payloadStr)
            except CatchableError: discard
            sleep(500)
          else:
            stderr.writeLine("[rhizo router] ERROR: dispatchAgyMessage exceeded max retries (2) for @" & targetAgent & "; moving message to DLQ and clearing dead conversation.")
            let dlqKey = cfg.prefix & "dlq:" & targetAgent
            try:
              discard client.hDel(retryKey, id)
              discard client.rPush(dlqKey, payloadStr)
              discard client.hDel(cfg.prefix & "agent:" & targetAgent, "agy_conversation_id")
              discard client.sRem(cfg.prefix & "active_agents", targetAgent)
            except CatchableError: discard

    # Route 2: Stdout Envelope Dispatch (for OpenCode / Pi)
    if stdoutMode:
      let sid = client.hGet(cfg.prefix & "agent:" & targetAgent, "session_id")
      var envObj = newJObject()
      envObj["agent"] = %targetAgent
      if sid != redisNil and sid.len > 0:
        envObj["session_id"] = %sid
      envObj["message"] = parsed
      echo $envObj
      flushFile(stdout)

proc doStatus*(cfg: RhizoConfig, name, state: string, activity: string = ""): string =
  let effectiveTtl = if cfg.heartbeatTtl > 0: cfg.heartbeatTtl else: 150
  return runLuaScript(cfg.redisUrl, statusLua, statusSha, [cfg.prefix, sanitizeIdentifier(name), state.toLowerAscii, activity, $effectiveTtl])

proc doLock*(cfg: RhizoConfig, lockName: string, ttlSec: int = 30, withFencing: bool = false, rawOutput: bool = false, ownerAgent: string = "", globalLock: bool = false): (string, int) =
  let normLock = sanitizeIdentifier(lockName)
  let isGlobal = globalLock or cfg.globalLock
  let effectiveLock = if not isGlobal and cfg.project.len > 0 and not normLock.startsWith(cfg.project.toLowerAscii & ":"):
                        cfg.project.toLowerAscii & ":" & normLock
                      else:
                        normLock
  let owner = if ownerAgent.len > 0: sanitizeIdentifier(ownerAgent) else: sanitizeIdentifier(getActiveAgentName(cfg, ""))
  let fencingArg = if withFencing: "1" else: "0"
  let res = runLuaScript(cfg.redisUrl, lockLua, lockSha, [cfg.prefix, effectiveLock, owner, $ttlSec, fencingArg])
  if res != "0" and not res.startsWith("ERR:"):
    if owner.len > 0 and isCryptoAvailable():
      let privKey = loadSessionPrivKey(owner)
      if privKey.len == 64:
        let lockPayload = "lock:" & effectiveLock & "|" & owner
        let lockSig = signPayload(privKey, lockPayload)
        if lockSig.len > 0:
          try:
            var c = connectRedis(cfg.redisUrl)
            defer: (try: c.close() except CatchableError: discard)
            discard c.setEx(cfg.prefix & "lock:sig:{" & effectiveLock & "}", ttlSec, lockSig)
          except CatchableError:
            discard
    if withFencing:
      let token = res
      if rawOutput:
        return (token, 0)
      else:
        return ("LOCKED " & effectiveLock & " by " & owner & " (fencing: " & token & ")", 0)
    else:
      return ("LOCKED " & effectiveLock & " by " & owner, 0)
  else:
    return ("Error: Lock '" & effectiveLock & "' is already held.", 1)

proc doUnlock*(cfg: RhizoConfig, lockName: string, ownerAgent: string = "", globalLock: bool = false): (string, int) =
  let normLock = sanitizeIdentifier(lockName)
  let isGlobal = globalLock or cfg.globalLock
  let effectiveLock = if not isGlobal and cfg.project.len > 0 and not normLock.startsWith(cfg.project.toLowerAscii & ":"):
                        cfg.project.toLowerAscii & ":" & normLock
                      else:
                        normLock
  let owner = if ownerAgent.len > 0: sanitizeIdentifier(ownerAgent) else: sanitizeIdentifier(getActiveAgentName(cfg, ""))
  let res = runLuaScript(cfg.redisUrl, unlockLua, unlockSha, [cfg.prefix, effectiveLock, owner])
  if res == "1":
    try:
      var c = connectRedis(cfg.redisUrl)
      defer: (try: c.close() except CatchableError: discard)
      discard c.del(@[cfg.prefix & "lock:sig:{" & effectiveLock & "}"])
    except CatchableError:
      discard
    return ("UNLOCKED " & effectiveLock, 0)
  else:
    return ("Error: Cannot unlock '" & effectiveLock & "': not owner or lock not found.", 1)

proc doEnqueue*(cfg: RhizoConfig, queueName, msgType, fromAgent, subject, body: string,
                tags: seq[string] = @[], replyTo: string = "", msgId: string = "", customTs: string = "",
                requires: JsonNode = nil, unmatchedTtl: int = 0): string =
  randomize()
  let secret = getSecret(cfg)
  let normQueue = sanitizeIdentifier(queueName)
  let normFrom = sanitizeIdentifier(fromAgent)
  let id = if msgId.len > 0: msgId else: "msg_" & $getTime().toUnix() & "_" & normFrom & "_" & $rand(1000..9999)
  let ts = if customTs.len > 0: customTs else: now().utc.format("yyyy-MM-dd'T'HH:mm:ss'Z'")
  let finalBody = if cfg.encrypt: encryptAes(body, secret, cfg) else: body

  let canonical = id & "|" & normFrom & "|queue:" & normQueue & "|" & msgType & "|" & subject & "|" & finalBody & "|" & ts
  let sig = computeHmacSha256(secret, canonical)

  var sessionSig = ""
  var sessionPubHex = ""
  if normFrom.len > 0 and isCryptoAvailable():
    let privKey = loadSessionPrivKey(normFrom)
    if privKey.len == 64:
      sessionSig = signPayload(privKey, canonical)
      try:
        var client = connectRedis(cfg.redisUrl)
        defer: (try: client.close() except CatchableError: discard)
        let rPub = client.hGet(cfg.prefix & "agent:" & normFrom, "session_pubkey")
        if rPub != redisNil and rPub.len == 64:
          sessionPubHex = rPub
      except CatchableError:
        discard

  var node = newJObject()
  node["id"] = %id
  node["from"] = %normFrom
  node["to"] = %("queue:" & normQueue)
  node["type"] = %msgType
  let originHost = getOriginHostname()
  if originHost.len > 0:
    node["host"] = %originHost
  if replyTo.len > 0:
    node["reply_to"] = %replyTo
  else:
    node["reply_to"] = newJNull()

  var tagArray = newJArray()
  for t in tags:
    tagArray.add(%t.toLowerAscii)
  if tagArray.len == 0 and cfg.project.len > 0:
    tagArray.add(%cfg.project.toLowerAscii)
  node["tags"] = tagArray

  node["subject"] = %subject
  node["body"] = %finalBody
  node["timestamp"] = %ts
  node["sig"] = %sig
  node["key_id"] = %keyIdOf(secret)
  if sessionSig.len > 0:
    node["session_sig"] = %sessionSig
  if sessionPubHex.len > 0:
    node["session_pubkey"] = %sessionPubHex
  node["encrypted"] = %cfg.encrypt
  let isAffinity = requires != nil and requires.kind == JObject and requires.len > 0
  if isAffinity:
    node["requires"] = requires
  if unmatchedTtl > 0:
    node["expires_at"] = %(getTime().toUnix() + unmatchedTtl)

  let msgJson = $node
  let effectiveTtl = if cfg.messageTtl > 0: cfg.messageTtl else: 604800
  discard runLuaScript(cfg.redisUrl, enqueueLua, enqueueSha, [cfg.prefix, normQueue, msgJson, $effectiveTtl, if isAffinity: "1" else: "0"])
  return id

proc formatPulsesTable*(jsonStr: string): string =
  try:
    let root = parseJson(jsonStr)
    let node = root.getOrDefault("pulses")
    if node == nil or node.kind != JArray or node.len == 0:
      return "No active pulses registered."
    var rows: seq[(string, string, string, string, string, string)] = @[]
    for item in node:
      let id = item.getOrDefault("id").getStr("")
      let cron = item.getOrDefault("cron").getStr("")
      let queue = item.getOrDefault("queue").getStr("")
      let nextRun = item.getOrDefault("next_run").getInt(0)
      let nextRunStr = if nextRun > 0: fromUnix(nextRun).utc.format("yyyy-MM-dd HH:mm:ss") else: "-"
      let totalTicks = item.getOrDefault("total_ticks").getInt(0)
      let status = item.getOrDefault("status").getStr("ACTIVE")
      rows.add((id, cron, queue, nextRunStr, $totalTicks, status))
    result = "PULSE ID        SCHEDULE         TARGET QUEUE    NEXT RUN (UTC)       TICKS   STATUS\n"
    result.add("--------------------------------------------------------------------------------------\n")
    for (id, cr, q, nr, ticks, st) in rows:
      result.add(id.alignLeft(16) & cr.alignLeft(17) & q.alignLeft(16) & nr.alignLeft(21) & ticks.alignLeft(8) & st & "\n")
    result = result.strip()
  except CatchableError:
    return jsonStr

proc doPulseAdd*(cfg: RhizoConfig, pulseId, cron, queue, body, title: string, immediate: bool, jsonOut: bool): string =
  let normId = sanitizeIdentifier(pulseId)
  var normQueue = sanitizeIdentifier(queue)
  if normQueue.startsWith("queue:"):
    normQueue = normQueue[6..^1]
  let effectiveTitle = if title.len > 0: title else: "Pulse: " & normId
  let initRun = if immediate: "1" else: "0"

  let res = runLuaScript(cfg.redisUrl, pulseLua, pulseSha, [cfg.prefix, "add", normId, cron, normQueue, body, effectiveTitle, initRun])
  if res.startsWith("ERR"):
    stderr.writeLine(res)
    quit(1)

  if jsonOut:
    return res
  else:
    try:
      let node = parseJson(res)
      let nextRun = node.getOrDefault("next_run").getInt(0)
      let nextRunStr = if nextRun > 0: fromUnix(nextRun).utc.format("yyyy-MM-dd HH:mm:ss 'UTC'") else: "immediately"
      return "Pulse '" & normId & "' registered successfully. Next run: " & nextRunStr & " (target: queue:" & normQueue & ")"
    except CatchableError:
      return "Pulse '" & normId & "' registered successfully."

proc doPulseList*(cfg: RhizoConfig, jsonOut: bool): string =
  let res = runLuaScript(cfg.redisUrl, pulseLua, pulseSha, [cfg.prefix, "list"])
  if res.startsWith("ERR"):
    stderr.writeLine(res)
    quit(1)
  if jsonOut:
    return res
  else:
    return formatPulsesTable(res)

proc doPulseRemove*(cfg: RhizoConfig, pulseId: string, jsonOut: bool): string =
  let normId = sanitizeIdentifier(pulseId)
  let res = runLuaScript(cfg.redisUrl, pulseLua, pulseSha, [cfg.prefix, "remove", normId])
  if res.startsWith("ERR"):
    stderr.writeLine(res)
    quit(1)
  if jsonOut:
    return res
  else:
    return "Pulse '" & normId & "' removed successfully."

proc doPulseTick*(cfg: RhizoConfig, maxCount: int = 50, jsonOut: bool = false): string =
  let sweeperId = getActiveAgentName(cfg, fallbackDefault = true)
  # Run Lua script: atomic claiming & schedule advancement with monotonic fencing
  let resStr = runLuaScript(cfg.redisUrl, pulseLua, pulseSha, [cfg.prefix, "tick", $maxCount, sweeperId, "60", "0"])
  if resStr.startsWith("ERR"):
    stderr.writeLine(resStr)
    quit(1)

  var dispatched = 0
  var dispatchedPulses: seq[JsonNode] = @[]
  try:
    let node = parseJson(resStr)
    let pulses = node.getOrDefault("pulses")
    if pulses != nil and pulses.kind == JArray:
      for p in pulses:
        let pId = p.getOrDefault("id").getStr("")
        var pQueue = p.getOrDefault("queue").getStr("tasks")
        if pQueue.startsWith("queue:"):
          pQueue = pQueue[6..^1]
        let pBody = p.getOrDefault("body").getStr("")
        let pTitle = p.getOrDefault("title").getStr("Pulse: " & pId)
        let fencing = p.getOrDefault("fencing_token").getInt(0)
        let nowSec = getTime().toUnix()
        let msgId = "msg_pulse_" & $fencing & "_" & pId & "_" & $nowSec

        # Enqueue authenticated pulse task onto destination work queue
        discard doEnqueue(
          cfg = cfg,
          queueName = pQueue,
          msgType = "pulse",
          fromAgent = "system:pulse",
          subject = pTitle,
          body = pBody,
          tags = @["pulse", pId],
          msgId = msgId
        )
        inc dispatched
        dispatchedPulses.add(p)

    if jsonOut:
      return $(%*{"status": "OK", "ticked": dispatched, "pulses": dispatchedPulses})
    else:
      if dispatched == 0:
        return "No due pulses to tick."
      else:
        return "Ticked and enqueued " & $dispatched & " pulse(s)."
  except CatchableError as e:
    stderr.writeLine("Error during pulse tick: " & e.msg)
    quit(1)

proc isRunCancelled*(client: Redis, cfg: RhizoConfig, runId: string): bool =
  if runId.len == 0 or client == nil: return false
  let normRunId = runId.toLowerAscii
  try:
    let res = client.get(cfg.prefix & "cancel:" & normRunId)
    if res != redisNil and res.len > 0:
      let parsed = parseJson(res)
      let secret = getSecret(cfg)
      let reason = parsed.getOrDefault("reason").getStr("")
      let byAgent = parsed.getOrDefault("by").getStr("").toLowerAscii
      let ts = parsed.getOrDefault("timestamp").getStr("")
      let sig = parsed.getOrDefault("sig").getStr("")
      let canonical = normRunId & "|" & reason & "|" & byAgent & "|" & ts
      let (hmacOk, hmacDiag) = verifyEnvelopeHmac(secret, canonical, sig, parsed.getOrDefault("key_id").getStr(""))
      if sig.len > 0 and hmacOk:
        return true
      elif hmacDiag.len > 0:
        stderr.writeLine("[RHIZO SECURITY] WARNING: " & hmacDiag & " (run_id: " & normRunId & ")")
  except CatchableError:
    discard
  return false

proc isRunCancelled*(cfg: RhizoConfig, runId: string): bool =
  if runId.len == 0: return false
  var client: Redis
  try:
    client = openRedisClient(cfg.redisUrl)
  except CatchableError:
    return false
  defer:
    try: client.close() except CatchableError: discard
  return isRunCancelled(client, cfg, runId)

proc doWork*(cfg: RhizoConfig, queueName: string, timeoutSec: int = -1, runId: string = "") =
  let normQueue = sanitizeIdentifier(queueName)
  let secret = getSecret(cfg)
  let queueKey = if normQueue.startsWith("dlq:"):
                   cfg.prefix & "queue:dlq:{" & normQueue[4..^1] & "}"
                 else:
                   cfg.prefix & "queue:{" & normQueue & "}"
  let isForever = (timeoutSec <= 0 and (timeoutSec == 0 or cfg.listenTimeout <= 0))
  let effectiveTimeout = if isForever: 0 elif timeoutSec > 0: timeoutSec else: (if cfg.listenTimeout > 0: cfg.listenTimeout else: 60)
  let startTime = getTime().toUnix()
  var remaining = effectiveTimeout

  let workerName = sanitizeIdentifier(getActiveAgentName(cfg, ""))
  let hbTtl = if cfg.heartbeatTtl > 0: cfg.heartbeatTtl else: 150
  let pollChunk = min(60, max(1, hbTtl div 2))

  var client = connectRedis(cfg.redisUrl)
  defer:
    try: client.close() except CatchableError: discard

  if workerName.len > 0:
    try:
      discard client.setEx(cfg.prefix & "heartbeat:" & workerName, hbTtl, "1")
      discard client.sadd(cfg.prefix & "active_agents", workerName)
    except CatchableError as e:
      stderr.writeLine("Redis error: " & e.msg)
      quit(1)

  while isForever or remaining > 0:
    if runId.len > 0 and isRunCancelled(client, cfg, runId):
      stderr.writeLine("Run " & runId & " was cancelled. Worker exiting.")
      return
    let waitSec = if isForever: pollChunk else: min(pollChunk, remaining)
    var popRes: RedisList
    try:
      popRes = client.bRPop(@[queueKey], waitSec)
    except CatchableError:
      if not reconnectRedisClient(cfg.redisUrl, client, remaining, isForever):
        return # Timeout expired while disconnected
      if workerName.len > 0:
        try:
          discard client.setEx(cfg.prefix & "heartbeat:" & workerName, hbTtl, "1")
          discard client.sadd(cfg.prefix & "active_agents", workerName)
        except CatchableError:
          discard
      continue
    if popRes.len == 0:
      if workerName.len > 0:
        try:
          discard client.setEx(cfg.prefix & "heartbeat:" & workerName, hbTtl, "1")
          discard client.sadd(cfg.prefix & "active_agents", workerName)
        except CatchableError:
          discard
      if not isForever:
        let elapsed = int(getTime().toUnix() - startTime)
        remaining = max(0, effectiveTimeout - elapsed)
        if remaining == 0:
          return # Silent zero-token exit
      continue

    if popRes.len < 2:
      continue

    let payloadStr = popRes[1].strip()

    var parsed: JsonNode
    try:
      parsed = parseJson(payloadStr)
    except JsonParsingError:
      stderr.writeLine("[RHIZO SECURITY] WARNING: Dropping non-JSON payload from queue")
      if not isForever:
        let elapsed = int(getTime().toUnix() - startTime)
        remaining = max(0, effectiveTimeout - elapsed)
      continue

    let id = parsed.getOrDefault("id").getStr("")
    let fromAgent = parsed.getOrDefault("from").getStr("")
    let toAgent = parsed.getOrDefault("to").getStr("")
    let msgType = parsed.getOrDefault("type").getStr("")
    let subject = parsed.getOrDefault("subject").getStr("")
    let body = parsed.getOrDefault("body").getStr("")
    let ts = parsed.getOrDefault("timestamp").getStr("")
    let sig = parsed.getOrDefault("sig").getStr("")
    let isEncrypted = parsed.getOrDefault("encrypted").getBool(false)

    # Validate HMAC
    let canonical = id & "|" & fromAgent & "|" & toAgent & "|" & msgType & "|" & subject & "|" & body & "|" & ts
    let (hmacOk, hmacDiag) = verifyEnvelopeHmac(secret, canonical, sig, parsed.getOrDefault("key_id").getStr(""))
    if not hmacOk:
      stderr.writeLine("[RHIZO SECURITY] WARNING: " & hmacRejectReason(hmacDiag, "Dropping unauthenticated/tampered message") & " (ID: " & id & ")")
      if not isForever:
        let elapsed = int(getTime().toUnix() - startTime)
        remaining = max(0, effectiveTimeout - elapsed)
      continue

    # Authenticated! Decrypt if required
    if isEncrypted:
      try:
        let decryptedBody = decryptAes(body, secret, cfg)
        parsed["body"] = %decryptedBody
        parsed["encrypted"] = %false
      except ValueError as e:
        stderr.writeLine("[RHIZO SECURITY] WARNING: Dropping corrupted/undecryptable message: " & e.msg & " (ID: " & id & ")")
        if not isForever:
          let elapsed = int(getTime().toUnix() - startTime)
          remaining = max(0, effectiveTimeout - elapsed)
        continue

    echo $parsed
    return

proc doAck*(cfg: RhizoConfig, queueName, taskId: string): int

proc doClaim*(cfg: RhizoConfig, queueName: string, timeoutSec: int = -1, leaseSec: int = 120, rawOutput: bool = false, runId: string = "", explicitWorker: string = "", scanLimit: int = 64) =
  let normQueue = sanitizeIdentifier(queueName)
  let secret = getSecret(cfg)
  let workerName = if explicitWorker.len > 0: sanitizeIdentifier(explicitWorker)
                   else: sanitizeIdentifier(getActiveAgentName(cfg, ""))
  let isForever = (timeoutSec <= 0 and (timeoutSec == 0 or cfg.listenTimeout <= 0))
  let effectiveTimeout = if isForever: 0 elif timeoutSec > 0: timeoutSec else: (if cfg.listenTimeout > 0: cfg.listenTimeout else: 60)
  let startTime = epochTime()
  var remainingMs = effectiveTimeout * 1000

  let hbTtl = if cfg.heartbeatTtl > 0: cfg.heartbeatTtl else: 150

  var client = connectRedis(cfg.redisUrl)
  defer:
    try: client.close() except CatchableError: discard

  if workerName.len > 0:
    try:
      discard client.setEx(cfg.prefix & "heartbeat:" & workerName, hbTtl, "1")
      discard client.sadd(cfg.prefix & "active_agents", workerName)
    except CatchableError as e:
      stderr.writeLine("Redis error: " & e.msg)
      quit(1)

  var backoffMs = 250

  while isForever or remainingMs > 0 or effectiveTimeout == 0:
    if runId.len > 0 and isRunCancelled(client, cfg, runId):
      stderr.writeLine("Run " & runId & " was cancelled. Worker exiting.")
      return

    var res = ""
    var exitCode = 0
    let effectiveScanLimit = max(1, scanLimit)
    try:
      let val = client.evalSha(claimSha, @[], @[cfg.prefix, normQueue, workerName, $leaseSec, "3", $effectiveScanLimit])
      res = formatRedisValue(val)
    except RedisError as e:
      if "NOSCRIPT" in e.msg:
        try:
          let val = client.eval(claimLua, @[], @[cfg.prefix, normQueue, workerName, $leaseSec, "3", $effectiveScanLimit])
          res = formatRedisValue(val)
        except CatchableError:
          if not reconnectRedisClientMs(cfg.redisUrl, client, remainingMs, isForever):
            return
          continue
      elif e of RedisResponseError:
        res = e.msg; exitCode = 1
      else:
        if not reconnectRedisClientMs(cfg.redisUrl, client, remainingMs, isForever):
          return
        backoffMs = 250
        if workerName.len > 0:
          try:
            discard client.setEx(cfg.prefix & "heartbeat:" & workerName, hbTtl, "1")
            discard client.sadd(cfg.prefix & "active_agents", workerName)
          except CatchableError:
            discard
        continue
    except CatchableError:
      if not reconnectRedisClientMs(cfg.redisUrl, client, remainingMs, isForever):
        return
      backoffMs = 250
      if workerName.len > 0:
        try:
          discard client.setEx(cfg.prefix & "heartbeat:" & workerName, hbTtl, "1")
          discard client.sadd(cfg.prefix & "active_agents", workerName)
        except CatchableError:
          discard
      continue

    if exitCode == 0 and res.len > 0 and res != "(nil)" and res.strip().startsWith("{"):
      backoffMs = 250
      var parsed: JsonNode
      try:
        parsed = parseJson(res.strip())
      except JsonParsingError:
        stderr.writeLine("[RHIZO SECURITY] WARNING: Dropping non-JSON claimed task")
        quit(1)

      let id = parsed.getOrDefault("id").getStr("")

      if runId.len > 0 and isRunCancelled(client, cfg, runId):
        stderr.writeLine("Run " & runId & " was cancelled. Discarding task and exiting.")
        discard doAck(cfg, normQueue, id)
        return

      let fromAgent = parsed.getOrDefault("from").getStr("")
      let toAgent = parsed.getOrDefault("to").getStr("")
      let msgType = parsed.getOrDefault("type").getStr("")
      let subject = parsed.getOrDefault("subject").getStr("")
      let body = parsed.getOrDefault("body").getStr("")
      let ts = parsed.getOrDefault("timestamp").getStr("")
      let sig = parsed.getOrDefault("sig").getStr("")
      let isEncrypted = parsed.getOrDefault("encrypted").getBool(false)

      let canonical = id & "|" & fromAgent & "|" & toAgent & "|" & msgType & "|" & subject & "|" & body & "|" & ts
      let (hmacOk, hmacDiag) = verifyEnvelopeHmac(secret, canonical, sig, parsed.getOrDefault("key_id").getStr(""))
      if not hmacOk:
        stderr.writeLine("[RHIZO SECURITY] WARNING: " & hmacRejectReason(hmacDiag, "Dropping unauthenticated/tampered task") & " (ID: " & id & ")")
        quit(1)

      let sessionSig = parsed.getOrDefault("session_sig").getStr("")
      if sessionSig.len > 0 and isCryptoAvailable():
        let senderPubHex = resolveSenderSessionPubkey(cfg, client, fromAgent, parsed.getOrDefault("session_pubkey").getStr(""))

        if senderPubHex.len == 64:
          if not verifyPayload(senderPubHex, canonical, sessionSig):
            stderr.writeLine("[RHIZO SECURITY] WARNING: Dropping task with INVALID Ed25519 session signature (ID: " & id & ", sender: @" & fromAgent & ")")
            quit(1)
          else:
            parsed["session_verified"] = %true

      if isEncrypted:
        try:
          let decryptedBody = decryptAes(body, secret, cfg)
          parsed["body"] = %decryptedBody
          parsed["encrypted"] = %false
        except ValueError as e:
          stderr.writeLine("[RHIZO SECURITY] WARNING: Dropping corrupted task: " & e.msg)
          quit(1)

      if workerName.len > 0 and isCryptoAvailable():
        let privKey = loadSessionPrivKey(workerName)
        if privKey.len == 64:
          let claimPayload = "claim:" & normQueue & "|" & id & "|" & workerName
          let claimSig = signPayload(privKey, claimPayload)
          if claimSig.len > 0:
            try:
              discard client.setEx(cfg.prefix & "claim:sig:{" & normQueue & "}:" & id, max(leaseSec * 4, 300), claimSig)
              parsed["claim_sig"] = %claimSig
            except CatchableError:
              discard

      if rawOutput:
        echo parsed.getOrDefault("body").getStr("")
      else:
        echo $parsed
      return

    if effectiveTimeout == 0:
      return

    if workerName.len > 0:
      try:
        discard client.setEx(cfg.prefix & "heartbeat:" & workerName, hbTtl, "1")
        discard client.sadd(cfg.prefix & "active_agents", workerName)
      except CatchableError:
        discard

    let elapsed = epochTime() - startTime
    remainingMs = max(0, int((float(effectiveTimeout) - elapsed) * 1000))
    if remainingMs <= 0:
      return

    let sleepTime = min(backoffMs, remainingMs)
    sleep(sleepTime)
    backoffMs = min(2000, backoffMs * 2)

proc doAck*(cfg: RhizoConfig, queueName, taskId: string): int =
  let normQueue = sanitizeIdentifier(queueName)
  let resStr = runLuaScript(cfg.redisUrl, ackLua, ackSha, [cfg.prefix, normQueue, taskId])
  var res = 0
  try:
    res = parseInt(resStr.strip())
  except ValueError:
    res = 0

  if res == 1:
    echo "ACK: " & taskId
  else:
    stderr.writeLine("Warning: Task " & taskId & " not found or already acknowledged.")
  return res

proc doClaimRenew*(cfg: RhizoConfig, queueName, taskId: string, leaseSec: int = 120) =
  let normQueue = sanitizeIdentifier(queueName)
  let res = runLuaScript(cfg.redisUrl, claimRenewLua, claimRenewSha, [cfg.prefix, normQueue, taskId, $leaseSec])
  if res.startsWith("ERR:"):
    stderr.writeLine(res)
    quit(1)
  echo res


proc isHexString(s: string): bool =
  if s.len == 0: return false
  for c in s:
    if c notin HexDigits: return false
  return true

proc encodeBlackboardValue*(raw, secret: string, cfg: RhizoConfig): string =
  let cipher = encryptAes(raw, secret, cfg)
  let sig = computeHmacSha256(secret, cipher)
  return "aes256:" & keyIdOf(secret) & ":" & sig & ":" & cipher

proc decryptBlackboardValue*(raw: string, secret: string, cfg: RhizoConfig, contextMsg: string): string =
  if not raw.startsWith("aes256:"):
    return raw
  let parts = raw.split(":")
  if parts.len >= 3:
    let (incomingKeyId, sig, cipher) =
      if parts.len >= 4 and parts[1].len == 8 and isHexString(parts[1]) and parts[2].len == 64 and isHexString(parts[2]):
        (parts[1], parts[2], parts[3..^1].join(":"))
      else:
        ("", parts[1], parts[2..^1].join(":"))
    let (hmacOk, hmacDiag) = verifyEnvelopeHmac(secret, cipher, sig, incomingKeyId)
    if not hmacOk:
      stderr.writeLine("[RHIZO SECURITY] WARNING: " & hmacRejectReason(hmacDiag, "Dropping unauthenticated/tampered blackboard entry") & ": " & contextMsg)
      quit(1)
    try:
      return decryptAes(cipher, secret, cfg)
    except ValueError as e:
      stderr.writeLine("[RHIZO SECURITY] WARNING: Dropping corrupted blackboard entry: " & e.msg)
      quit(1)
  elif parts.len == 2:
    stderr.writeLine("[RHIZO SECURITY] WARNING: Dropping unsigned/unauthenticated blackboard entry: " & contextMsg)
    quit(1)
  return raw

proc doBlackboard*(cfg: RhizoConfig, action, room: string, key: string = "", val: string = "", ttlSec: int = -1): string =
  let effectiveTtl = if ttlSec >= 0: ttlSec else: (if cfg.messageTtl > 0: cfg.messageTtl else: 604800)
  let secret = getSecret(cfg)
  var finalVal = val
  if cfg.encrypt and (action == "set" or action == "append") and val.len > 0:
    finalVal = encodeBlackboardValue(val, secret, cfg)

  let res = runLuaScript(cfg.redisUrl, blackboardLua, blackboardSha, [cfg.prefix, action, room, key, finalVal, $effectiveTtl])
  if res == "(nil)":
    return ""

  let trimmed = res.strip()
  if action == "get":
    if trimmed.startsWith("aes256:"):
      return decryptBlackboardValue(trimmed, secret, cfg, "room: " & room & ", key: " & key)
    elif trimmed.startsWith("["):
      try:
        let j = parseJson(trimmed)
        if j.kind == JArray:
          var decryptedArr = newJArray()
          for item in j.elems:
            let s = item.getStr("")
            if s.startsWith("aes256:"):
              decryptedArr.add(%decryptBlackboardValue(s, secret, cfg, "room: " & room & ", key: " & key))
            else:
              decryptedArr.add(item)
          return $decryptedArr
      except JsonParsingError:
        discard
    return trimmed

  elif action == "snapshot":
    try:
      var j = parseJson(trimmed)
      if j.hasKey("kv") and j["kv"].kind == JObject:
        var newKv = newJObject()
        for k, v in j["kv"].pairs:
          let s = v.getStr("")
          if s.startsWith("aes256:"):
            newKv[k] = %decryptBlackboardValue(s, secret, cfg, "room: " & room & ", key: " & k)
          else:
            newKv[k] = v
        j["kv"] = newKv

      if j.hasKey("lists") and j["lists"].kind == JObject:
        var newLists = newJObject()
        for lk, lv in j["lists"].pairs:
          if lv.kind == JArray:
            var newArr = newJArray()
            for item in lv.elems:
              let s = item.getStr("")
              if s.startsWith("aes256:"):
                newArr.add(%decryptBlackboardValue(s, secret, cfg, "room: " & room & ", list: " & lk))
              else:
                newArr.add(item)
            newLists[lk] = newArr
          else:
            newLists[lk] = lv
        j["lists"] = newLists
      return $j
    except JsonParsingError:
      return trimmed

  return trimmed

proc doBlackboardLoad*(cfg: RhizoConfig, room, snapshotJson: string, ttlSec: int = 0): string =
  var parsed: JsonNode
  try:
    parsed = parseJson(snapshotJson)
  except JsonParsingError as e:
    stderr.writeLine("ERR: Invalid JSON snapshot for blackboard load: " & e.msg)
    quit(1)

  if parsed.kind != JObject:
    stderr.writeLine("ERR: Invalid JSON snapshot for blackboard load: root must be a JSON object")
    quit(1)

  let secret = getSecret(cfg)
  var toLoad = parsed

  if cfg.encrypt:
    if toLoad.hasKey("kv") and toLoad["kv"].kind == JObject:
      var encKv = newJObject()
      for k, v in toLoad["kv"].pairs:
        let rawStr = if v.kind == JString: v.getStr() else: $v
        encKv[k] = %encodeBlackboardValue(rawStr, secret, cfg)
      toLoad["kv"] = encKv

    if toLoad.hasKey("lists") and toLoad["lists"].kind == JObject:
      var encLists = newJObject()
      for lk, lv in toLoad["lists"].pairs:
        if lv.kind == JArray:
          var encArr = newJArray()
          for item in lv.elems:
            let rawStr = if item.kind == JString: item.getStr() else: $item
            encArr.add(%encodeBlackboardValue(rawStr, secret, cfg))
          encLists[lk] = encArr
        else:
          encLists[lk] = lv
      toLoad["lists"] = encLists

  let effectiveTtl = if ttlSec > 0: ttlSec else: (if cfg.messageTtl > 0: cfg.messageTtl else: 0)
  let res = runLuaScript(cfg.redisUrl, blackboardLua, blackboardSha, [cfg.prefix, "load", room, "", $toLoad, $effectiveTtl])
  if res.startsWith("ERR:"):
    stderr.writeLine(res)
    quit(1)
  return res

proc doFloorRequest*(cfg: RhizoConfig, room, agentName: string, waitSec: int = 0, leaseSec: int = 60) =
  let startTime = getTime().toUnix()
  var remaining = waitSec

  var res = runLuaScript(cfg.redisUrl, floorLua, floorSha, [cfg.prefix, "request", room, agentName, $leaseSec])
  if res == "ACQUIRED":
    echo "ACQUIRED: " & agentName & " holds floor in " & room
    return

  if waitSec <= 0:
    let holder = if res.startsWith("BUSY:"): res[5..^1] else: "unknown"
    stderr.writeLine("Floor in " & room & " is held by " & holder)
    quit(1)

  discard runLuaScript(cfg.redisUrl, floorLua, floorSha, [cfg.prefix, "enqueue_waiter", room, agentName])

  while remaining > 0:
    sleep(150)
    res = runLuaScript(cfg.redisUrl, floorLua, floorSha, [cfg.prefix, "request", room, agentName, $leaseSec])
    if res == "ACQUIRED":
      echo "ACQUIRED: " & agentName & " holds floor in " & room
      return
    let elapsed = int(getTime().toUnix() - startTime)
    remaining = max(0, waitSec - elapsed)

  # Dequeue from waiters list on timeout to prevent stale waiter hijacking subsequent yields
  try:
    var client = openRedisClient(cfg.redisUrl)
    defer: (try: client.close() except CatchableError: discard)
    discard client.lRem(cfg.prefix & "floor:{" & room & "}:waiters", agentName, 0)
  except CatchableError:
    discard

  let holder = if res.startsWith("BUSY:"): res[5..^1] else: "unknown"
  stderr.writeLine("Timeout waiting for floor in " & room & ". Currently held by " & holder)
  quit(1)

proc doFloorYield*(cfg: RhizoConfig, room, agentName: string, force: bool = false, leaseSec: int = 60) =
  let forceArg = if force: "force" else: ""
  let res = runLuaScript(cfg.redisUrl, floorLua, floorSha, [cfg.prefix, "yield", room, agentName, forceArg, $leaseSec])
  if res.startsWith("ERR:"):
    stderr.writeLine(res)
    quit(1)
  echo res

proc doFloorPass*(cfg: RhizoConfig, room, agentName, targetAgent: string, force: bool = false, leaseSec: int = 60) =
  let forceArg = if force: "force" else: ""
  let res = runLuaScript(cfg.redisUrl, floorLua, floorSha, [cfg.prefix, "pass", room, agentName, targetAgent, $leaseSec, forceArg])
  if res.startsWith("ERR:"):
    stderr.writeLine(res)
    quit(1)
  echo res

proc doFloorStatus*(cfg: RhizoConfig, room: string) =
  let res = runLuaScript(cfg.redisUrl, floorLua, floorSha, [cfg.prefix, "status", room])
  echo res

proc doCancelSet*(cfg: RhizoConfig, runId, reason, byAgent: string, ttlSec: int = 3600) =
  let normRunId = runId.toLowerAscii
  let normBy = byAgent.toLowerAscii
  let secret = getSecret(cfg)
  let ts = now().utc.format("yyyy-MM-dd'T'HH:mm:ss'Z'")
  let canonical = normRunId & "|" & reason & "|" & normBy & "|" & ts
  let sig = computeHmacSha256(secret, canonical)
  let res = runLuaScript(cfg.redisUrl, cancelLua, cancelSha, [cfg.prefix, "cancel", normRunId, reason, normBy, $ttlSec, ts, sig])
  if res.startsWith("ERR:"):
    stderr.writeLine(res)
    quit(1)
  var n = newJObject()
  n["status"] = %"cancelled"
  n["run_id"] = %normRunId
  n["reason"] = %reason
  n["by"] = %normBy
  n["timestamp"] = %ts
  n["sig"] = %sig
  n["key_id"] = %keyIdOf(secret)
  n["cancelled"] = %true
  echo $n

proc doCancelCheck*(cfg: RhizoConfig, runId: string, rawOutput: bool = false, exitCodeOnUncancelled: bool = false) =
  let normRunId = runId.toLowerAscii
  let res = runLuaScript(cfg.redisUrl, cancelLua, cancelSha, [cfg.prefix, "check", normRunId])
  if res.len == 0 or res == "(nil)":
    if exitCodeOnUncancelled:
      quit(1)
    return

  try:
    let parsed = parseJson(res)
    let secret = getSecret(cfg)
    let reason = parsed.getOrDefault("reason").getStr("")
    let byAgent = parsed.getOrDefault("by").getStr("").toLowerAscii
    let ts = parsed.getOrDefault("timestamp").getStr("")
    let sig = parsed.getOrDefault("sig").getStr("")
    let canonical = normRunId & "|" & reason & "|" & byAgent & "|" & ts

    let (hmacOk, hmacDiag) = verifyEnvelopeHmac(secret, canonical, sig, parsed.getOrDefault("key_id").getStr(""))
    if sig.len == 0 or not hmacOk:
      stderr.writeLine("[RHIZO SECURITY] WARNING: " & hmacRejectReason(hmacDiag, "Dropping unauthenticated/tampered cancellation token") & " (run_id: " & normRunId & ")")
      if exitCodeOnUncancelled:
        quit(1)
      return

    if rawOutput:
      echo reason
    else:
      echo res
  except JsonParsingError:
    if exitCodeOnUncancelled:
      quit(1)
    return

proc doCancelClear*(cfg: RhizoConfig, runId: string) =
  let normRunId = runId.toLowerAscii
  let res = runLuaScript(cfg.redisUrl, cancelLua, cancelSha, [cfg.prefix, "clear", normRunId])
  if res.startsWith("ERR:"):
    stderr.writeLine(res)
    quit(1)
  echo res

proc doBallotOpen*(cfg: RhizoConfig, ballotId, options, voters: string, ttlSec: int = 3600) =
  let normBallotId = ballotId.toLowerAscii
  let ts = now().utc.format("yyyy-MM-dd'T'HH:mm:ss'Z'")
  let res = runLuaScript(cfg.redisUrl, ballotLua, ballotSha, [cfg.prefix, "open", normBallotId, options, voters, $ttlSec, ts])
  if res.startsWith("ERR:"):
    stderr.writeLine(res)
    quit(1)
  echo res

proc doBallotCast*(cfg: RhizoConfig, ballotId, voter, choice: string) =
  let normBallotId = ballotId.toLowerAscii
  let normVoter = voter.toLowerAscii
  let secret = getSecret(cfg)
  let ts = now().utc.format("yyyy-MM-dd'T'HH:mm:ss'Z'")
  let canonical = normVoter & "|" & normBallotId & "|" & choice & "|" & ts
  let sig = computeHmacSha256(secret, canonical)
  let res = runLuaScript(cfg.redisUrl, ballotLua, ballotSha, [cfg.prefix, "cast", normBallotId, normVoter, choice, sig, ts])
  if res.startsWith("ERR:"):
    stderr.writeLine(res)
    quit(1)
  echo res

proc doBallotTally*(cfg: RhizoConfig, ballotId: string, closeBallot: bool = false, rawOutput: bool = false) =
  let normBallotId = ballotId.toLowerAscii
  let closeArg = if closeBallot: "close" else: ""
  let res = runLuaScript(cfg.redisUrl, ballotLua, ballotSha, [cfg.prefix, "tally", normBallotId, closeArg])
  if res.startsWith("ERR:"):
    stderr.writeLine(res)
    quit(1)

  var parsed: JsonNode
  try:
    parsed = parseJson(res)
  except JsonParsingError:
    echo res
    return

  let secret = getSecret(cfg)
  var verifiedTally = newJObject()
  var verifiedTotal = 0

  if parsed.hasKey("tally") and parsed["tally"].kind == JObject:
    for k, _ in parsed["tally"].pairs:
      verifiedTally[k] = %0

  if parsed.hasKey("votes") and parsed["votes"].kind == JObject:
    for voter, vInfo in parsed["votes"].pairs:
      let choice = vInfo.getOrDefault("choice").getStr("")
      let sigEntry = vInfo.getOrDefault("sig_entry").getStr("")
      var valid = false
      if sigEntry.len > 0 and "|" in sigEntry:
        let p = sigEntry.split("|")
        if p.len >= 2:
          let sig = p[0]
          let ts = p[1..^1].join("|")
          let canonical = voter.toLowerAscii & "|" & normBallotId & "|" & choice & "|" & ts
          if verifyHmac(secret, canonical, sig):
            valid = true

      if valid:
        verifiedTotal.inc
        let curr = verifiedTally.getOrDefault(choice).getInt(0)
        verifiedTally[choice] = %(curr + 1)
      else:
        stderr.writeLine("[RHIZO SECURITY] WARNING: Discarding unauthenticated/tampered vote from voter: " & voter)

    parsed["total_votes"] = %verifiedTotal
    parsed["tally"] = verifiedTally

    var maxCount = -1
    var winner = ""
    for k, v in verifiedTally.pairs:
      let cnt = v.getInt(0)
      if cnt > maxCount:
        maxCount = cnt
        winner = k
    parsed["winner"] = %winner
    parsed.delete("votes")

  if rawOutput:
    echo parsed.getOrDefault("winner").getStr("")
  else:
    echo $parsed

proc doBallotStatus*(cfg: RhizoConfig, ballotId: string) =
  let normBallotId = ballotId.toLowerAscii
  let res = runLuaScript(cfg.redisUrl, ballotLua, ballotSha, [cfg.prefix, "status", normBallotId])
  if res.startsWith("ERR:"):
    stderr.writeLine(res)
    quit(1)
  echo res

proc doLeaderAcquire*(cfg: RhizoConfig, role, agentName: string, leaseSec: int = 7200) =
  let normRole = role.toLowerAscii
  let normAgent = agentName.toLowerAscii
  let secret = getSecret(cfg)
  let ts = now().utc.format("yyyy-MM-dd'T'HH:mm:ss'Z'")
  let canonical = normRole & "|" & normAgent & "|" & ts & "|" & $leaseSec
  let sig = computeHmacSha256(secret, canonical)
  var res = runLuaScript(cfg.redisUrl, leaderLua, leaderSha, [cfg.prefix, "acquire", normRole, normAgent, $leaseSec, ts, sig])
  if res.startsWith("HELD:"):
    var existing = ""
    try:
      var client = openRedisClient(cfg.redisUrl)
      defer: (try: client.close() except CatchableError: discard)
      let val = client.get(cfg.prefix & "leader:{" & normRole & "}")
      if val != redisNil:
        existing = val
    except CatchableError:
      discard
    if existing.len > 0:
      try:
        let parsed = parseJson(existing)
        let exLeader = parsed.getOrDefault("leader").getStr("").toLowerAscii
        let exTs = parsed.getOrDefault("acquired_at").getStr("")
        let exLease = parsed.getOrDefault("lease_sec").getInt(0)
        let exSig = parsed.getOrDefault("sig").getStr("")
        let exCanonical = normRole & "|" & exLeader & "|" & exTs & "|" & $exLease
        if exSig.len == 0 or not verifyHmac(secret, exCanonical, exSig):
          stderr.writeLine("[RHIZO SECURITY] WARNING: Preempting unauthenticated/forged leader key for role: " & normRole)
          res = runLuaScript(cfg.redisUrl, leaderLua, leaderSha, [cfg.prefix, "acquire", normRole, normAgent, $leaseSec, ts, sig, "force"])
      except JsonParsingError:
        stderr.writeLine("[RHIZO SECURITY] WARNING: Preempting corrupt leader key for role: " & normRole)
        res = runLuaScript(cfg.redisUrl, leaderLua, leaderSha, [cfg.prefix, "acquire", normRole, normAgent, $leaseSec, ts, sig, "force"])

  if res.startsWith("HELD:") or res.startsWith("ERR:"):
    stderr.writeLine(res)
    quit(1)
  echo res

proc doLeaderRenew*(cfg: RhizoConfig, role, agentName: string, leaseSec: int = 7200) =
  let normRole = role.toLowerAscii
  let normAgent = agentName.toLowerAscii
  let secret = getSecret(cfg)
  let ts = now().utc.format("yyyy-MM-dd'T'HH:mm:ss'Z'")
  let canonical = normRole & "|" & normAgent & "|" & ts & "|" & $leaseSec
  let sig = computeHmacSha256(secret, canonical)
  let res = runLuaScript(cfg.redisUrl, leaderLua, leaderSha, [cfg.prefix, "renew", normRole, normAgent, $leaseSec, ts, sig])
  if res.startsWith("ERR:"):
    stderr.writeLine(res)
    quit(1)
  echo res

proc doLeaderResign*(cfg: RhizoConfig, role, agentName: string) =
  let normRole = role.toLowerAscii
  let normAgent = agentName.toLowerAscii
  let res = runLuaScript(cfg.redisUrl, leaderLua, leaderSha, [cfg.prefix, "resign", normRole, normAgent])
  if res.startsWith("ERR:"):
    stderr.writeLine(res)
    quit(1)
  echo res

proc doLeaderStatus*(cfg: RhizoConfig, role: string) =
  let normRole = role.toLowerAscii
  let res = runLuaScript(cfg.redisUrl, leaderLua, leaderSha, [cfg.prefix, "status", normRole])
  if res.startsWith("ERR:"):
    stderr.writeLine(res)
    quit(1)

  try:
    let parsed = parseJson(res)
    let secret = getSecret(cfg)
    let leader = parsed.getOrDefault("leader").getStr("").toLowerAscii
    let status = parsed.getOrDefault("status").getStr("")
    if status == "active" and leader.len > 0:
      let exTs = parsed.getOrDefault("acquired_at").getStr("")
      let exLease = parsed.getOrDefault("lease_sec").getInt(0)
      let exSig = parsed.getOrDefault("sig").getStr("")
      let canonical = normRole & "|" & leader & "|" & exTs & "|" & $exLease
      if exSig.len == 0 or not verifyHmac(secret, canonical, exSig):
        stderr.writeLine("[RHIZO SECURITY] WARNING: Dropping unauthenticated/tampered leader key for role: " & normRole)
        var vacant = newJObject()
        vacant["role"] = %normRole
        vacant["leader"] = %""
        vacant["status"] = %"vacant"
        vacant["ttl"] = %0
        echo $vacant
        return
    echo res
  except JsonParsingError:
    echo res

proc doWorkflowDefine*(cfg: RhizoConfig, flowId, steps, deps: string, ttlSec: int = 86400) =
  let ts = now().utc.format("yyyy-MM-dd'T'HH:mm:ss'Z'")
  let res = runLuaScript(cfg.redisUrl, workflowLua, workflowSha, [cfg.prefix, "define", flowId, steps, deps, $ttlSec, ts])
  if res.startsWith("ERR:"):
    stderr.writeLine(res)
    quit(1)
  echo res

proc doWorkflowNext*(cfg: RhizoConfig, flowId: string, rawOutput: bool = false) =
  let res = runLuaScript(cfg.redisUrl, workflowLua, workflowSha, [cfg.prefix, "next", flowId])
  if res.startsWith("ERR:"):
    stderr.writeLine(res)
    quit(1)
  if rawOutput:
    try:
      let n = parseJson(res)
      if n.hasKey("ready"):
        for item in n["ready"]:
          echo item.getStr()
    except CatchableError:
      echo res
  else:
    echo res

proc doWorkflowResolve*(cfg: RhizoConfig, flowId, step, output: string, rawOutput: bool = false) =
  let ts = now().utc.format("yyyy-MM-dd'T'HH:mm:ss'Z'")
  let secret = getSecret(cfg)
  var finalOutput = output
  if cfg.encrypt and output.len > 0:
    finalOutput = "aes256:" & encryptAes(output, secret, cfg)
  let res = runLuaScript(cfg.redisUrl, workflowLua, workflowSha, [cfg.prefix, "resolve", flowId, step, finalOutput, ts])
  if res.startsWith("ERR:"):
    stderr.writeLine(res)
    quit(1)
  if rawOutput:
    try:
      let n = parseJson(res)
      if n.hasKey("unlocked"):
        for item in n["unlocked"]:
          echo item.getStr()
    except CatchableError:
      echo res
  else:
    echo res

proc doWorkflowFail*(cfg: RhizoConfig, flowId, step, reason: string) =
  let res = runLuaScript(cfg.redisUrl, workflowLua, workflowSha, [cfg.prefix, "fail", flowId, step, reason])
  if res.startsWith("ERR:"):
    stderr.writeLine(res)
    quit(1)
  echo res

proc doWorkflowStatus*(cfg: RhizoConfig, flowId: string, rawOutput: bool = false) =
  let res = runLuaScript(cfg.redisUrl, workflowLua, workflowSha, [cfg.prefix, "status", flowId])
  if res.startsWith("ERR:"):
    stderr.writeLine(res)
    quit(1)

  var parsed: JsonNode
  try:
    parsed = parseJson(res)
    let secret = getSecret(cfg)
    if parsed.hasKey("steps") and parsed["steps"].kind == JObject:
      for stepName, stepObj in parsed["steps"].pairs:
        if stepObj.hasKey("output"):
          let outStr = stepObj["output"].getStr("")
          if outStr.startsWith("aes256:"):
            try:
              stepObj["output"] = %decryptAes(outStr[7..^1], secret, cfg)
            except ValueError:
              discard
  except JsonParsingError:
    if rawOutput:
      echo res
    else:
      echo res
    return

  if rawOutput:
    try:
      if parsed.hasKey("status"):
        echo parsed["status"].getStr()
      else:
        echo $parsed
    except CatchableError:
      echo res
  else:
    echo $parsed

proc doWorkflowExport*(cfg: RhizoConfig, flowId: string, outputFile: string = "") =
  let res = runLuaScript(cfg.redisUrl, workflowLua, workflowSha, [cfg.prefix, "status", flowId])
  if res.startsWith("ERR:"):
    stderr.writeLine(res)
    quit(1)

  var parsed: JsonNode
  try:
    parsed = parseJson(res)
    let secret = getSecret(cfg)
    if parsed.hasKey("steps") and parsed["steps"].kind == JObject:
      for stepName, stepObj in parsed["steps"].pairs:
        if stepObj.hasKey("output"):
          let outStr = stepObj["output"].getStr("")
          if outStr.startsWith("aes256:"):
            try:
              stepObj["output"] = %decryptAes(outStr[7..^1], secret, cfg)
            except ValueError:
              discard
  except JsonParsingError:
    stderr.writeLine("ERR: Failed to parse workflow state: " & res)
    quit(1)

  let formatted = $parsed
  if outputFile.len > 0:
    try:
      writeFile(outputFile, formatted)
      echo "OK"
    except CatchableError as e:
      stderr.writeLine("Error writing workflow export to file '" & outputFile & "': " & e.msg)
      quit(1)
  else:
    echo formatted

proc doWorkflowImport*(cfg: RhizoConfig, flowId, fileOrJson: string, ttlSec: int = 0) =
  var rawJson = fileOrJson
  if fileExists(fileOrJson):
    try:
      rawJson = readFile(fileOrJson)
    except CatchableError as e:
      stderr.writeLine("Error reading workflow file '" & fileOrJson & "': " & e.msg)
      quit(1)
  elif fileOrJson.startsWith("@") and fileExists(fileOrJson[1..^1]):
    try:
      rawJson = readFile(fileOrJson[1..^1])
    except CatchableError as e:
      stderr.writeLine("Error reading workflow file '" & fileOrJson[1..^1] & "': " & e.msg)
      quit(1)

  var parsed: JsonNode
  try:
    parsed = parseJson(rawJson)
  except JsonParsingError as e:
    stderr.writeLine("ERR: Invalid JSON workflow payload: " & e.msg)
    quit(1)

  if parsed.kind != JObject or not parsed.hasKey("steps") or not parsed.hasKey("status"):
    stderr.writeLine("ERR: Invalid JSON workflow payload: must contain 'steps' and 'status'")
    quit(1)

  if cfg.encrypt:
    let secret = getSecret(cfg)
    if parsed.hasKey("steps") and parsed["steps"].kind == JObject:
      for stepName, stepObj in parsed["steps"].pairs:
        if stepObj.hasKey("output"):
          let outStr = stepObj["output"].getStr("")
          if outStr.len > 0 and not outStr.startsWith("aes256:"):
            stepObj["output"] = %("aes256:" & encryptAes(outStr, secret, cfg))

  let res = runLuaScript(cfg.redisUrl, workflowLua, workflowSha, [cfg.prefix, "import", flowId, $parsed, $ttlSec])
  if res.startsWith("ERR:"):
    stderr.writeLine(res)
    quit(1)
  echo res

proc doSweep*(cfg: RhizoConfig, dryRun: bool = false, rawOutput: bool = false, targetProject: string = "") =
  let action = if dryRun: "audit" else: "prune"
  let dryRunArg = if dryRun: "1" else: "0"
  let effectiveProj = if targetProject.len > 0: targetProject
                      elif cfg.allProjects: "*"
                      else: cfg.project
  let res = runLuaScript(cfg.redisUrl, sweepLua, sweepSha, [cfg.prefix, action, dryRunArg, effectiveProj])
  if res.startsWith("ERR:"):
    stderr.writeLine(res)
    quit(1)

  var prunedAgents: seq[string] = @[]
  var prunedListeners: seq[string] = @[]
  var foreignListeners: seq[JsonNode] = @[]
  let currentHost = getHostNameStr()

  try:
    let n = parseJson(res)
    if n.hasKey("dead_agents"):
      for a in n["dead_agents"]:
        prunedAgents.add(a.getStr())
    if n.hasKey("listeners"):
      var keysToDelete: seq[string] = @[]
      for l in n["listeners"]:
        let agent = l["agent"].getStr()
        let lKey = l["key"].getStr()
        let dataStr = l["data"].getStr()
        if dataStr.len > 0:
          try:
            let lockData = parseJson(dataStr)
            let host = lockData.getOrDefault("host").getStr()
            let mid = lockData.getOrDefault("machine_id").getStr()
            let pid = lockData.getOrDefault("pid").getInt()
            let currentMid = getMachineId()
            if (mid == currentMid or (mid.len == 0 and host == currentHost)):
              if pid > 0 and not isPidAlive(pid, mid, host):
                prunedListeners.add(agent)
                if not dryRun:
                  keysToDelete.add(lKey)
            else:
              foreignListeners.add(%*{
                "agent": agent,
                "host": host,
                "machine_id": mid,
                "pid": pid,
                "status": "foreign_active"
              })
          except CatchableError:
            discard
      if not dryRun and keysToDelete.len > 0:
        try:
          var client = openRedisClient(cfg.redisUrl)
          defer: (try: client.close() except CatchableError: discard)
          discard client.del(keysToDelete)
        except CatchableError:
          discard
  except CatchableError as e:
    stderr.writeLine("Error parsing sweep results: " & e.msg)
    quit(1)

  if not dryRun and prunedAgents.len > 0:
    let sweepProj = if targetProject.len > 0 and targetProject != "*": targetProject else: cfg.project
    for aName in prunedAgents:
      appendJournalEntry(
        event = "agent_swept",
        source = "rhizo",
        project = sweepProj,
        agent = aName,
        summary = "Swept dead agent @" & aName & " (heartbeat expired)",
        details = %*{"reason": "heartbeat_expired", "by": "sweep"},
        redisUrl = cfg.redisUrl,
        redisPrefix = cfg.prefix
      )

  if rawOutput:
    var msg = "Pruned " & $prunedAgents.len & " dead agents, " & $prunedListeners.len & " stale listeners."
    if foreignListeners.len > 0:
      msg.add(" Skipped " & $foreignListeners.len & " foreign host listeners.")
    echo msg
  else:
    var outObj = %*{
      "pruned_agents": %prunedAgents,
      "pruned_listeners": %prunedListeners,
      "foreign_listeners": %foreignListeners,
      "dry_run": %dryRun
    }
    echo $outObj

proc doMigrateKeys*(cfg: RhizoConfig, targetProject: string, dryRun: bool = false): string =
  var client = connectRedis(cfg.redisUrl)
  defer:
    try: client.close() except CatchableError: discard
  let proj = if targetProject.len > 0: targetProject.toLowerAscii else: cfg.project.toLowerAscii
  if proj.len == 0 or proj in ["default", ""]:
    stderr.writeLine("Error: No target project specified for migration. Pass --project <name>.")
    quit(1)

  var migratedCount = 0
  var taggedCount = 0

  # 1. Inspect all active agents in prefix & "active_agents"
  let activeAgents = try: client.sMembers(cfg.prefix & "active_agents") except CatchableError: @[]
  for agent in activeAgents:
    let agentKey = cfg.prefix & "agent:" & agent
    let existingProj = try: client.hGet(agentKey, "project") except CatchableError: redisNil
    if existingProj == redisNil or existingProj.len == 0:
      if agent.startsWith(proj & "-") or agent.endsWith("-" & proj) or proj == "default":
        taggedCount.inc
        if not dryRun:
          discard client.hSet(agentKey, "project", proj)
          discard client.sAdd(cfg.prefix & "tag:" & proj, agent)

  # 2. Migrate legacy lock keys: prefix & "lock:{<name>}" -> prefix & "lock:{" & proj & ":<name>}"
  var cursor = 0
  var lockKeysToMigrate: seq[(string, string)] = @[]
  while true:
    var scanRes: tuple[cursor: int, keys: seq[string]]
    try:
      scanRes = client.scan(cursor, pattern = cfg.prefix & "lock:*", count = 100)
    except CatchableError:
      break
    cursor = scanRes.cursor
    for k in scanRes.keys:
      if not k.contains(":" & proj & ":") and not k.contains("{" & proj & ":"):
        let suffix = k[len(cfg.prefix & "lock:")..^1]
        let cleanSuffix = suffix.strip(chars = {'{', '}'})
        if not cleanSuffix.startsWith(proj & ":"):
          let newKey = cfg.prefix & "lock:{" & proj & ":" & cleanSuffix & "}"
          lockKeysToMigrate.add((k, newKey))
    if cursor == 0: break

  for (oldK, newK) in lockKeysToMigrate:
    migratedCount.inc
    if not dryRun:
      try:
        discard client.rename(oldK, newK)
      except CatchableError:
        discard

  var resObj = newJObject()
  resObj["status"] = %"MIGRATION_COMPLETE"
  resObj["project"] = %proj
  resObj["dry_run"] = %dryRun
  resObj["agents_tagged"] = %taggedCount
  resObj["keys_migrated"] = %migratedCount
  return $resObj

proc doRequest*(cfg: RhizoConfig, toAgent, fromAgent, subject, body: string, timeoutSec: int = 30, rawOutput: bool = false, urgency: string = "soon") =
  randomize()
  let secret = getSecret(cfg)
  let normTo = toAgent.toLowerAscii
  let normFrom = fromAgent.toLowerAscii
  let reqId = "req_" & $getTime().toUnix() & "_" & normFrom & "_" & $rand(1000..9999)
  let replyQueue = "reply:" & reqId
  let replyInboxKey = cfg.prefix & "inbox:" & replyQueue

  discard doSend(cfg, normTo, "task", normFrom, subject, body, tags = @[], replyTo = replyQueue, msgId = reqId, isBroadcast = false, echoResult = false, urgency = urgency)

  var client = connectRedis(cfg.redisUrl)
  defer:
    try: client.close() except CatchableError: discard

  let startTime = getTime().toUnix()
  var remaining = timeoutSec

  while remaining > 0:
    var popRes: RedisList
    try:
      popRes = client.bRPop(@[replyInboxKey], remaining)
    except CatchableError as e:
      stderr.writeLine("Redis error: " & e.msg)
      quit(1)

    if popRes.len == 0 or popRes.len < 2:
      stderr.writeLine("Error: Request timed out waiting for reply from " & toAgent)
      quit(1)

    let payloadStr = popRes[1].strip()

    var parsed: JsonNode
    try:
      parsed = parseJson(payloadStr)
    except JsonParsingError:
      stderr.writeLine("[RHIZO SECURITY] WARNING: Dropping non-JSON payload from reply inbox")
      let elapsed = int(getTime().toUnix() - startTime)
      remaining = max(0, timeoutSec - elapsed)
      continue

    let id = parsed.getOrDefault("id").getStr("")
    let sender = parsed.getOrDefault("from").getStr("")
    let toTarget = parsed.getOrDefault("to").getStr("")
    let msgType = parsed.getOrDefault("type").getStr("")
    let subj = parsed.getOrDefault("subject").getStr("")
    let bdy = parsed.getOrDefault("body").getStr("")
    let ts = parsed.getOrDefault("timestamp").getStr("")
    let sig = parsed.getOrDefault("sig").getStr("")
    let isEncrypted = parsed.getOrDefault("encrypted").getBool(false)

    # Validate HMAC
    let canonical = id & "|" & sender & "|" & toTarget & "|" & msgType & "|" & subj & "|" & bdy & "|" & ts
    let (hmacOk, hmacDiag) = verifyEnvelopeHmac(secret, canonical, sig, parsed.getOrDefault("key_id").getStr(""))
    if not hmacOk:
      stderr.writeLine("[RHIZO SECURITY] WARNING: " & hmacRejectReason(hmacDiag, "Dropping unauthenticated/tampered reply") & " (ID: " & id & ")")
      let elapsed = int(getTime().toUnix() - startTime)
      remaining = max(0, timeoutSec - elapsed)
      continue

    # Authenticated! Decrypt if required
    if isEncrypted:
      try:
        let decryptedBody = decryptAes(bdy, secret, cfg)
        parsed["body"] = %decryptedBody
        parsed["encrypted"] = %false
      except ValueError as e:
        stderr.writeLine("[RHIZO SECURITY] WARNING: Dropping corrupted/undecryptable reply: " & e.msg & " (ID: " & id & ")")
        let elapsed = int(getTime().toUnix() - startTime)
        remaining = max(0, timeoutSec - elapsed)
        continue

    if rawOutput:
      echo parsed.getOrDefault("body").getStr("")
    else:
      echo $parsed
    return

  stderr.writeLine("Error: Request timed out waiting for reply from " & toAgent)
  quit(1)

proc doScatter*(cfg: RhizoConfig, targets, fromAgent, subject, body: string,
               quorum: int = -1, timeoutSec: int = 30, rawOutput: bool = false, urgency: string = "soon") =
  randomize()
  let secret = getSecret(cfg)
  let normTargets = targets.toLowerAscii
  let normFrom = fromAgent.toLowerAscii
  let scatterId = "sc_" & $getTime().toUnix() & "_" & normFrom & "_" & $rand(1000..9999)
  let replyQueue = "scatter:" & scatterId
  let replyInboxKey = cfg.prefix & "inbox:" & replyQueue
  let normUrgency = if urgency.toLowerAscii in ["immediate", "now", "urgent"]: "immediate" else: "soon"

  let ts = now().utc.format("yyyy-MM-dd'T'HH:mm:ss'Z'")
  let finalBody = if cfg.encrypt: encryptAes(body, secret, cfg) else: body
  let canonical = scatterId & "|" & normFrom & "|" & normTargets & "|task|" & subject & "|" & finalBody & "|" & ts
  let sig = computeHmacSha256(secret, canonical)

  var sessionSig = ""
  var sessionPubHex = ""
  if normFrom.len > 0 and isCryptoAvailable():
    let privKey = loadSessionPrivKey(normFrom)
    if privKey.len == 64:
      sessionSig = signPayload(privKey, canonical)
      try:
        var client = connectRedis(cfg.redisUrl)
        defer: (try: client.close() except CatchableError: discard)
        let rPub = client.hGet(cfg.prefix & "agent:" & normFrom, "session_pubkey")
        if rPub != redisNil and rPub.len == 64:
          sessionPubHex = rPub
      except CatchableError:
        discard

  var node = newJObject()
  node["id"] = %scatterId
  node["from"] = %normFrom
  node["to"] = %normTargets
  node["type"] = %"task"
  node["urgency"] = %normUrgency
  node["reply_to"] = %replyQueue
  let originHost = getOriginHostname()
  if originHost.len > 0:
    node["host"] = %originHost
  node["tags"] = newJArray()
  node["subject"] = %subject
  node["body"] = %finalBody
  node["timestamp"] = %ts
  node["sig"] = %sig
  node["key_id"] = %keyIdOf(secret)
  if sessionSig.len > 0:
    node["session_sig"] = %sessionSig
  if sessionPubHex.len > 0:
    node["session_pubkey"] = %sessionPubHex
  node["encrypted"] = %cfg.encrypt

  let msgJson = $node
  let effectiveTtl = if cfg.messageTtl > 0: cfg.messageTtl else: 300

  let deliveredStr = runLuaScript(cfg.redisUrl, scatterLua, scatterSha, [cfg.prefix, normTargets, msgJson, $effectiveTtl])
  var delivered = 0
  try:
    delivered = parseInt(deliveredStr.strip())
  except ValueError:
    delivered = 0

  let effectiveQuorum = if delivered <= 0:
                          0
                        elif quorum >= 0:
                          min(quorum, delivered)
                        else:
                          delivered

  var collectedReplies: seq[JsonNode] = @[]
  var seenSenders = initHashSet[string]()

  if effectiveQuorum > 0 and delivered > 0:
    var client = connectRedis(cfg.redisUrl)
    defer:
      try: client.close() except CatchableError: discard

    try:
      discard client.expire(replyInboxKey, timeoutSec + 60)
    except CatchableError:
      discard
    let startTime = getTime().toUnix()
    var remaining = timeoutSec
    stderr.writeLine("[RHIZO SCATTER] Dispatched task '" & scatterId & "' to " & $delivered & " agents. Waiting for quorum (" & $effectiveQuorum & "/" & $delivered & ") with timeout " & $timeoutSec & "s...")

    while collectedReplies.len < effectiveQuorum and remaining > 0:
      var popRes: RedisList
      try:
        popRes = client.bRPop(@[replyInboxKey], remaining)
      except CatchableError as e:
        stderr.writeLine("Redis error: " & e.msg)
        break

      if popRes.len == 0 or popRes.len < 2:
        break

      let payloadStr = popRes[1].strip()
      var parsed: JsonNode
      try:
        parsed = parseJson(payloadStr)
      except JsonParsingError:
        stderr.writeLine("[RHIZO SECURITY] WARNING: Dropping non-JSON payload from scatter inbox")
        let elapsed = int(getTime().toUnix() - startTime)
        remaining = max(0, timeoutSec - elapsed)
        continue

      let id = parsed.getOrDefault("id").getStr("")
      let sender = parsed.getOrDefault("from").getStr("")
      let toTarget = parsed.getOrDefault("to").getStr("")
      let msgType = parsed.getOrDefault("type").getStr("")
      let subj = parsed.getOrDefault("subject").getStr("")
      let bdy = parsed.getOrDefault("body").getStr("")
      let rts = parsed.getOrDefault("timestamp").getStr("")
      let rsig = parsed.getOrDefault("sig").getStr("")
      let isEncrypted = parsed.getOrDefault("encrypted").getBool(false)

      # Validate HMAC
      let rCanonical = id & "|" & sender & "|" & toTarget & "|" & msgType & "|" & subj & "|" & bdy & "|" & rts
      let (hmacOk, hmacDiag) = verifyEnvelopeHmac(secret, rCanonical, rsig, parsed.getOrDefault("key_id").getStr(""))
      if not hmacOk:
        stderr.writeLine("[RHIZO SECURITY] WARNING: " & hmacRejectReason(hmacDiag, "Dropping unauthenticated/tampered reply") & " (ID: " & id & ")")
        let elapsed = int(getTime().toUnix() - startTime)
        remaining = max(0, timeoutSec - elapsed)
        continue

      if isEncrypted:
        try:
          let decryptedBody = decryptAes(bdy, secret, cfg)
          parsed["body"] = %decryptedBody
          parsed["encrypted"] = %false
        except ValueError as e:
          stderr.writeLine("[RHIZO SECURITY] WARNING: Dropping corrupted/undecryptable reply: " & e.msg & " (ID: " & id & ")")
          let elapsed = int(getTime().toUnix() - startTime)
          remaining = max(0, timeoutSec - elapsed)
          continue

      let normSender = sender.toLowerAscii
      if not seenSenders.contains(normSender):
        seenSenders.incl(normSender)
        collectedReplies.add(parsed)
        stderr.writeLine("[RHIZO SCATTER] Reply received from '" & sender & "' [" & $collectedReplies.len & "/" & $effectiveQuorum & "]")

      let elapsed = int(getTime().toUnix() - startTime)
      remaining = max(0, timeoutSec - elapsed)

    try:
      discard client.del(@[replyInboxKey])
    except CatchableError:
      discard

    if collectedReplies.len < effectiveQuorum:
      stderr.writeLine("⚠️  [RHIZO WARNING] Scatter timed out after " & $timeoutSec & "s. Quorum not reached: " & $collectedReplies.len & "/" & $effectiveQuorum & " replies received.")

  if rawOutput:
    for r in collectedReplies:
      echo r["body"].getStr("")
  else:
    var resArr = newJArray()
    for r in collectedReplies:
      resArr.add(r)
    echo $resArr

proc doPub*(cfg: RhizoConfig, channel, message: string): string =
  let normChan = sanitizeIdentifier(channel)
  let fullChan = cfg.prefix & "channel:" & normChan
  var client = connectRedis(cfg.redisUrl)
  defer:
    try: client.close() except CatchableError: discard
  try:
    let receivers = client.publish(fullChan, message)
    return $receivers
  except CatchableError as e:
    stderr.writeLine("Redis error: " & e.msg)
    quit(1)

proc doSub*(cfg: RhizoConfig, channel: string, timeoutSec: int = -1) =
  let normChan = sanitizeIdentifier(channel)
  let fullChan = cfg.prefix & "channel:" & normChan
  proc asyncSub(): Future[string] {.async.} =
    let r = await openAsyncRedisClient(cfg.redisUrl)
    try:
      await r.subscribe(fullChan)
    except CatchableError as e:
      try: await r.close() except CatchableError: discard
      raise e
    if timeoutSec > 0:
      let msgFut = r.nextMessage()
      if await withTimeout(msgFut, timeoutSec * 1000):
        let msg = msgFut.read()
        try:
          await r.close()
        except CatchableError:
          discard
        return msg.message
      else:
        try:
          await r.close()
        except CatchableError:
          discard
        return ""
    else:
      let msg = await r.nextMessage()
      try:
        await r.close()
      except CatchableError:
        discard
      return msg.message

  try:
    let res = waitFor asyncSub()
    if res.len > 0:
      echo res
  except CatchableError as e:
    stderr.writeLine("Redis error: " & e.msg)
    quit(1)

proc resolveVal(val: string): string =
  if val.startsWith("@") and val.len > 1 and fileExists(val[1..^1]):
    try:
      return readFile(val[1..^1])
    except CatchableError:
      return val
  return val

proc findGardenDir(projectDir: string): string =
  var cur = if projectDir.len > 0: projectDir else: getCurrentDir()
  while cur.len > 0:
    if dirExists(cur / ".garden"):
      return cur / ".garden"
    let parent = cur.parentDir()
    if parent == cur: break
    cur = parent
  return ""

proc escapeTomlBasicString(s: string): string =
  result = newStringOfCap(s.len)
  for ch in s:
    case ch
    of '\\': result.add("\\\\")
    of '"': result.add("\\\"")
    of '\x08': result.add("\\b")
    of '\x0C': result.add("\\f")
    of '\n': result.add("\\n")
    of '\r': result.add("\\r")
    of '\t': result.add("\\t")
    else:
      if ord(ch) < 0x20 or ord(ch) == 0x7F:
        result.add("\\u" & toHex(ord(ch), 4))
      else:
        result.add(ch)

proc isSafeGardenTaskId*(taskId: string): bool =
  if taskId.len == 0 or taskId == "." or taskId == "..":
    return false
  if taskId.strip() != taskId or taskId.endsWith('.'):
    return false
  for ch in taskId:
    if ch == '/' or ch == '\\' or ch == '\0' or ch == ':' or ord(ch) < 0x20 or ord(ch) == 0x7F:
      return false
  if ".." in taskId:
    return false
  return true

proc resolveSafeGardenSeedPath(gardenDir, taskId: string, createSeedsDir: bool = false): string =
  if not isSafeGardenTaskId(taskId):
    return ""
  let canonGarden = canonicalizePath(gardenDir)
  if canonGarden.len == 0:
    return ""
  let seedsDir = canonGarden / "seeds"
  if symlinkExists(gardenDir / "seeds") or symlinkExists(seedsDir):
    return ""
  let canonSeedsDir = canonicalizePath(seedsDir)
  if not canonSeedsDir.startsWith(canonGarden & DirSep):
    return ""
  let seedFile = canonSeedsDir / (taskId & ".toml")
  if symlinkExists(seedFile):
    return ""
  let canonSeedFile = canonicalizePath(seedFile)
  if not canonSeedFile.startsWith(canonSeedsDir & DirSep):
    return ""
  if createSeedsDir and not dirExists(canonSeedsDir):
    createDir(canonSeedsDir)
  return canonSeedFile

proc autoSowGardenTask*(taskId: string, title: string, tags: seq[string] = @[], season: string = "current", projectDir: string = "") =
  try:
    if not isSafeGardenTaskId(taskId):
      return
    let gardenDir = findGardenDir(projectDir)
    if gardenDir.len == 0:
      return

    let seedFile = resolveSafeGardenSeedPath(gardenDir, taskId, createSeedsDir = true)
    if seedFile.len == 0:
      return
    if not fileExists(seedFile):
      var content = "id = \"" & escapeTomlBasicString(taskId) & "\"\n"
      content &= "title = \"" & escapeTomlBasicString(if title.len > 0: title else: taskId) & "\"\n"
      content &= "season = \"" & escapeTomlBasicString(season) & "\"\n"
      content &= "sunlight = \"medium\"\n"
      var tagStrs: seq[string] = @[]
      for t in tags: tagStrs.add("\"" & escapeTomlBasicString(t) & "\"")
      content &= "tags = [" & tagStrs.join(", ") & "]\n"
      content &= "status = \"DISPATCHED\"\n"
      let nowIso = now().utc().format("yyyy-MM-dd'T'HH:mm:ss'Z'")
      content &= "created_at = \"" & nowIso & "\"\n"
      content &= "updated_at = \"" & nowIso & "\"\n"
      content &= "framing_status = \"UNFRAMED\"\n"
      writeFile(seedFile, content)
  except CatchableError:
    discard

proc rewriteSeedTomlWoven*(content, nowIso: string): string =
  let rawLines = content.split('\n')
  var lines = newSeqOfCap[string](rawLines.len)
  for rl in rawLines:
    if rl.endsWith("\r"):
      lines.add(rl[0 ..< rl.len - 1])
    else:
      lines.add(rl)
  while lines.len > 0 and lines[^1].len == 0:
    lines.setLen(lines.len - 1)

  var newLines: seq[string] = @[]
  var replacedStatus = false
  var replacedUpdated = false
  var inTopLevel = true
  var inMultiline = '\0'
  var skipMultilineValue = false
  var bracketDepth = 0
  var firstTableIdx = -1

  for l in lines:
    let wasInMultiline = inMultiline != '\0'
    let wasBracketDepth = bracketDepth
    let trimmed = l.strip()
    var replacedThisLine = false

    if wasInMultiline or (skipMultilineValue and wasBracketDepth > 0):
      if not skipMultilineValue:
        newLines.add(l)
    elif wasBracketDepth == 0 and trimmed.startsWith("["):
      if firstTableIdx < 0:
        firstTableIdx = newLines.len
      inTopLevel = false
      newLines.add(l)
    elif wasBracketDepth == 0 and inTopLevel and not replacedStatus and trimmed.startsWith("status") and trimmed.len > 6 and trimmed[6..^1].strip().startsWith("="):
      newLines.add("status = \"WOVEN\"")
      replacedStatus = true
      replacedThisLine = true
    elif wasBracketDepth == 0 and inTopLevel and not replacedUpdated and trimmed.startsWith("updated_at") and trimmed.len > 10 and trimmed[10..^1].strip().startsWith("="):
      newLines.add("updated_at = \"" & nowIso & "\"")
      replacedUpdated = true
      replacedThisLine = true
    else:
      newLines.add(l)

    var i = 0
    while i < l.len:
      let ch = l[i]
      if inMultiline != '\0':
        if inMultiline == '"' and ch == '\\':
          i += 2
          continue
        if i + 2 < l.len and ch == inMultiline and l[i + 1] == inMultiline and l[i + 2] == inMultiline:
          while i < l.len and l[i] == inMultiline:
            inc i
          inMultiline = '\0'
          continue
        inc i
      else:
        if ch == '#':
          break
        elif ch == '[':
          inc bracketDepth
          inc i
        elif ch == ']':
          if bracketDepth > 0:
            dec bracketDepth
          inc i
        elif ch == '"' or ch == '\'':
          if i + 2 < l.len and l[i + 1] == ch and l[i + 2] == ch:
            inMultiline = ch
            i += 3
            continue
          let q = ch
          inc i
          while i < l.len:
            if q == '"' and l[i] == '\\':
              i += 2
              continue
            if l[i] == q:
              inc i
              break
            inc i
        else:
          inc i

    if replacedThisLine and (inMultiline != '\0' or bracketDepth > 0):
      skipMultilineValue = true
    elif skipMultilineValue and inMultiline == '\0' and bracketDepth == 0:
      skipMultilineValue = false

  var missing: seq[string] = @[]
  if not replacedStatus:
    missing.add("status = \"WOVEN\"")
  if not replacedUpdated:
    missing.add("updated_at = \"" & nowIso & "\"")
  if missing.len > 0:
    if firstTableIdx >= 0:
      for idx, line in missing:
        newLines.insert(line, firstTableIdx + idx)
    else:
      while newLines.len > 0 and newLines[^1].len == 0:
        newLines.setLen(newLines.len - 1)
      for line in missing:
        newLines.add(line)

  while newLines.len > 0 and newLines[^1].len == 0:
    newLines.setLen(newLines.len - 1)
  return newLines.join("\n") & "\n"

proc autoHarvestGardenTask*(taskId: string, projectDir: string = "") =
  try:
    if not isSafeGardenTaskId(taskId):
      return
    let gardenDir = findGardenDir(projectDir)
    if gardenDir.len == 0:
      return

    let candidates = [taskId, "seed-" & taskId]
    for c in candidates:
      let seedFile = resolveSafeGardenSeedPath(gardenDir, c)
      if seedFile.len == 0:
        continue
      if fileExists(seedFile):
        let nowIso = now().utc().format("yyyy-MM-dd'T'HH:mm:ss'Z'")
        writeFile(seedFile, rewriteSeedTomlWoven(readFile(seedFile), nowIso))
        break
  except CatchableError:
    discard

proc doTask*(cfg: RhizoConfig, action: string, args: openArray[string]): string =
  var evalArgs: seq[string] = @[cfg.prefix, action]
  for a in args: evalArgs.add(a)
  return runLuaScript(cfg.redisUrl, taskLua, taskSha, evalArgs)

proc doStrand*(cfg: RhizoConfig, action: string, args: openArray[string]): string =
  var evalArgs: seq[string] = @[cfg.prefix, action]
  for a in args: evalArgs.add(a)
  return runLuaScript(cfg.redisUrl, strandLua, strandSha, evalArgs)

proc formatTasksTable*(jsonStr: string): string =
  try:
    let node = parseJson(jsonStr)
    if node.kind != JArray or node.len == 0:
      return "No tasks found."
    var rows: seq[(string, string, string, string, string)] = @[]
    for item in node:
      let id = item.getOrDefault("id").getStr("")
      let title = item.getOrDefault("title").getStr("")
      let state = item.getOrDefault("state").getStr("UNASSIGNED")
      let owner = item.getOrDefault("owner").getStr("-")
      let lease = try: parseInt(item.getOrDefault("lease_until").getStr("0")) except ValueError: 0
      let delivery = try: parseInt(item.getOrDefault("delivery_until").getStr("0")) except ValueError: 0
      let nowSec = getTime().toUnix()
      var remSec = "-"
      if state in ["IN_PROGRESS", "CLAIMED"] and lease > nowSec:
        remSec = $(lease - nowSec) & "s (lease)"
      elif state == "DELIVERED" and delivery > nowSec:
        remSec = $(delivery - nowSec) & "s (claim)"
      rows.add((id, if owner.len > 0: owner else: "-", state, remSec, title))
    result = "TASK ID              OWNER           STATE            LEASE/TIMEOUT      TITLE\n"
    result.add("----------------------------------------------------------------------------------------------------\n")
    for (id, owner, state, rem, title) in rows:
      result.add(id.alignLeft(21) & owner.alignLeft(16) & state.alignLeft(17) & rem.alignLeft(19) & title & "\n")
    result = result.strip()
  except CatchableError:
    return jsonStr

proc doTaskComplete*(cfg: RhizoConfig, taskId: string, worker: string, gateToken: var string,
                     strandPath: string = "", weave: bool = false, skipGate: bool = false): string =
  if not skipGate:
    let (passed, verifiedToken, err) = checkVineGateInterlock(taskId, "", strandPath, gateToken, worker, cfg)
    if not passed:
      stderr.writeLine(err)
      quit(1)
    if gateToken.len == 0 and verifiedToken.len > 0:
      gateToken = verifiedToken

    if weave:
      stderr.writeLine("[VINE] Fast-forward weaving strand into trunk...")
      let vineExe = findExe("vine")
      let weaveArgs = if strandPath.len > 0: "weave --dir " & quoteShell(strandPath) else: "weave"
      let (wOut, wCode) =
        when defined(windows):
          execCmdEx("cmd.exe /c " & quoteShell(if vineExe.len > 0: vineExe else: "vine") & " " & weaveArgs)
        else:
          execCmdEx(quoteShell(if vineExe.len > 0: vineExe else: "vine") & " " & weaveArgs)
      if wCode != 0:
        stderr.writeLine("Error: Vine weave failed: " & wOut)
        quit(1)
      stderr.writeLine("[VINE] Trunk weave complete.")

  let res = doTask(cfg, "complete", [taskId, worker, gateToken])
  if res.startsWith("ERR"):
    stderr.writeLine(res)
    quit(1)

  # Clear local mirror
  let curTaskFile = currentTaskFilePath(worker)
  if fileExists(curTaskFile):
    try: removeFile(curTaskFile) except CatchableError: discard
  let legacyTaskFile = currentTaskFilePath("")
  if fileExists(legacyTaskFile):
    try: removeFile(legacyTaskFile) except CatchableError: discard

  doAuditLog(cfg, worker, "task.complete", taskId & (if gateToken.len > 0: " (" & gateToken & ")" else: ""))
  autoHarvestGardenTask(taskId, strandPath)
  return res

proc doTaskVerify*(cfg: RhizoConfig, taskId: string): (bool, string) =
  let tId = taskId.toLowerAscii().strip()
  if tId.len == 0:
    return (false, "Error: Missing task ID")
  var client = connectRedis(cfg.redisUrl)
  defer: (try: client.close() except CatchableError: discard)
  let tKey = cfg.prefix & "task:" & tId
  if not client.exists(tKey):
    return (false, "Error: Task '" & tId & "' does not exist.")
  let owner = client.hGet(tKey, "owner")
  let state = client.hGet(tKey, "state")
  let claimSig = client.hGet(tKey, "claim_sig")
  if owner == redisNil or owner.len == 0:
    return (false, "Task '" & tId & "' has no owner.")
  if claimSig == redisNil or claimSig.len == 0:
    return (false, "Task '" & tId & "' has no session claim signature.")
  let pubKey = client.hGet(cfg.prefix & "agent:" & owner, "session_pubkey")
  if pubKey == redisNil or pubKey.len != 64:
    return (false, "Worker @" & owner & " has no active session public key registered in Redis.")
  let expectedPayload = "task_claim:" & tId & "|" & owner.toLowerAscii()
  if not verifyPayload(pubKey, expectedPayload, claimSig):
    return (false, "FORGERY: Claim signature on task '" & tId & "' is INVALID for worker @" & owner & ".")
  return (true, "VERIFIED: Task '" & tId & "' claim signature is valid for worker @" & owner & " (state: " & state & ").")

proc doLockVerify*(cfg: RhizoConfig, lockName: string, globalLock: bool = false): (bool, string) =
  let normLock = sanitizeIdentifier(lockName)
  let isGlobal = globalLock or cfg.globalLock
  let effectiveLock = if not isGlobal and cfg.project.len > 0 and not normLock.startsWith(cfg.project.toLowerAscii & ":"):
                        cfg.project.toLowerAscii & ":" & normLock
                      else:
                        normLock
  var client = connectRedis(cfg.redisUrl)
  defer: (try: client.close() except CatchableError: discard)
  let lockKey = cfg.prefix & "lock:{" & effectiveLock & "}"
  let owner = client.get(lockKey)
  if owner == redisNil or owner.len == 0:
    return (false, "Error: Lock '" & effectiveLock & "' is not currently held.")
  let sigKey = cfg.prefix & "lock:sig:{" & effectiveLock & "}"
  let lockSig = client.get(sigKey)
  if lockSig == redisNil or lockSig.len == 0:
    return (false, "Lock '" & effectiveLock & "' has no session signature.")
  let pubKey = client.hGet(cfg.prefix & "agent:" & owner, "session_pubkey")
  if pubKey == redisNil or pubKey.len != 64:
    return (false, "Lock owner @" & owner & " has no active session public key registered in Redis.")
  let expectedPayload = "lock:" & effectiveLock & "|" & owner
  if not verifyPayload(pubKey, expectedPayload, lockSig):
    return (false, "FORGERY: Signature on lock '" & effectiveLock & "' is INVALID for owner @" & owner & ".")
  return (true, "VERIFIED: Lock '" & effectiveLock & "' is validly held and signed by @" & owner & ".")

proc doVerifyMessage*(cfg: RhizoConfig, msgInput: string): (bool, string) =
  var rawJson = msgInput.strip()
  if fileExists(msgInput):
    try: rawJson = readFile(msgInput).strip() except CatchableError as e: return (false, "Failed to read file: " & e.msg)
  var parsed: JsonNode
  try:
    parsed = parseJson(rawJson)
  except JsonParsingError as e:
    return (false, "Invalid JSON: " & e.msg)
  let id = parsed.getOrDefault("id").getStr("")
  let fromAgent = parsed.getOrDefault("from").getStr("")
  let toAgent = parsed.getOrDefault("to").getStr("")
  let msgType = parsed.getOrDefault("type").getStr("")
  let subject = parsed.getOrDefault("subject").getStr("")
  let body = parsed.getOrDefault("body").getStr("")
  let ts = parsed.getOrDefault("timestamp").getStr("")
  let sessionSig = parsed.getOrDefault("session_sig").getStr("")
  if sessionSig.len == 0:
    return (false, "Message '" & id & "' does not contain a session signature ('session_sig').")
  var client = connectRedis(cfg.redisUrl)
  defer: (try: client.close() except CatchableError: discard)
  var pubKey = client.hGet(cfg.prefix & "agent:" & fromAgent, "session_pubkey")
  if pubKey == redisNil or pubKey.len != 64:
    pubKey = parsed.getOrDefault("session_pubkey").getStr("")
  if pubKey.len != 64:
    return (false, "No valid public key found for sender @" & fromAgent & ".")
  let originalTo = parsed.getOrDefault("original_recipient").getStr(parsed.getOrDefault("rerouted_from").getStr(toAgent))
  let canonical = id & "|" & fromAgent & "|" & originalTo & "|" & msgType & "|" & subject & "|" & body & "|" & ts
  if not verifyPayload(pubKey, canonical, sessionSig):
    return (false, "FORGERY: Session signature verification failed for message '" & id & "' from @" & fromAgent & ".")
  return (true, "VERIFIED: Message '" & id & "' from @" & fromAgent & " has a valid Ed25519 session signature.")

proc doDecision*(cfg: RhizoConfig, action: string, args: openArray[string]): string =
  var evalArgs: seq[string] = @[cfg.prefix, action]
  for a in args: evalArgs.add(a)
  return runLuaScript(cfg.redisUrl, decisionLua, decisionSha, evalArgs)

proc formatDecisionsTable*(jsonStr: string): string =
  try:
    let node = parseJson(jsonStr)
    if node.kind != JArray or node.len == 0:
      return "No decisions found."
    var rows: seq[(string, string, string, string, string)] = @[]
    for item in node:
      let id = item.getOrDefault("id").getStr("")
      let title = item.getOrDefault("title").getStr("")
      let status = item.getOrDefault("status").getStr("PROPOSED")
      let ruledBy = item.getOrDefault("ruled_by").getStr("-")
      let propBy = item.getOrDefault("proposed_by").getStr("-")
      rows.add((id, status, if ruledBy.len > 0: ruledBy else: "-", if propBy.len > 0: propBy else: "-", title))
    result = "DECISION ID          STATUS        RULED BY    PROPOSED BY   TITLE\n"
    result.add("---------------------------------------------------------------------------------\n")
    for (id, status, ruled, prop, title) in rows:
      result.add(id.alignLeft(21) & status.alignLeft(14) & ruled.alignLeft(12) & prop.alignLeft(14) & title & "\n")
    result = result.strip()
  except CatchableError:
    return jsonStr

proc doAuditLog*(cfg: RhizoConfig, actor, action, details: string) =
  try:
    var client = connectRedis(cfg.redisUrl)
    defer: (try: client.close() except CatchableError: discard)
    var node = newJObject()
    node["timestamp"] = %(now().utc.format("yyyy-MM-dd'T'HH:mm:ss'Z'"))
    node["actor"] = %actor
    node["action"] = %action
    node["details"] = %details
    discard client.lPush(cfg.prefix & "audit_trail", $node)
    client.lTrim(cfg.prefix & "audit_trail", 0, 999)
  except CatchableError:
    discard

proc doAuditList*(cfg: RhizoConfig, limit: int = 50): string =
  try:
    var client = connectRedis(cfg.redisUrl)
    defer: (try: client.close() except CatchableError: discard)
    var list = newJArray()
    let items = client.lRange(cfg.prefix & "audit_trail", 0, limit - 1)
    for it in items:
      try:
        list.add(parseJson(it))
      except CatchableError:
        discard
    return $list
  except CatchableError:
    return "[]"

proc formatAuditTable*(jsonStr: string): string =
  try:
    let node = parseJson(jsonStr)
    if node.kind != JArray or node.len == 0:
      return "No audit events recorded."
    var rows: seq[(string, string, string, string)] = @[]
    for item in node:
      let ts = item.getOrDefault("timestamp").getStr("")
      let actor = item.getOrDefault("actor").getStr("")
      let action = item.getOrDefault("action").getStr("")
      let details = item.getOrDefault("details").getStr("")
      rows.add((ts, actor, action, details))
    result = "TIMESTAMP                 ACTOR           ACTION          DETAILS\n"
    result.add("------------------------------------------------------------------------------------------------\n")
    for (ts, actor, action, details) in rows:
      result.add(ts.alignLeft(26) & actor.alignLeft(16) & action.alignLeft(16) & details & "\n")
    result = result.strip()
  except CatchableError:
    return jsonStr

proc doHistory*(cfg: RhizoConfig, targetAgent: string = "", limit: int = 50, jsonOutput: bool = false): string =
  var client = connectRedis(cfg.redisUrl)
  defer: (try: client.close() except CatchableError: discard)

  var resultList = newJArray()
  let normTarget = sanitizeIdentifier(targetAgent)
  let effectiveLimit = if limit > 0: limit else: 50

  if normTarget.len > 0:
    # 1. Non-destructively peek into inbox:<agent> using LRANGE
    let inboxItems = try: client.lRange(cfg.prefix & "inbox:" & normTarget, 0, effectiveLimit - 1) except CatchableError: @[]
    for item in inboxItems:
      try:
        var node = parseJson(item)
        node["source"] = %"inbox"
        resultList.add(node)
      except CatchableError:
        var rawNode = newJObject()
        rawNode["raw"] = %item
        rawNode["source"] = %"inbox"
        resultList.add(rawNode)

    # 2. Also search audit_trail for matching events
    let auditItems = try: client.lRange(cfg.prefix & "audit_trail", 0, effectiveLimit - 1) except CatchableError: @[]
    for item in auditItems:
      try:
        let node = parseJson(item)
        let actor = node.getOrDefault("actor").getStr("").toLowerAscii
        let details = node.getOrDefault("details").getStr("").toLowerAscii
        if actor == normTarget or details.contains(normTarget):
          var aNode = node
          aNode["source"] = %"audit"
          resultList.add(aNode)
      except CatchableError: discard
  else:
    # Cluster-wide audit trail
    let auditItems = try: client.lRange(cfg.prefix & "audit_trail", 0, effectiveLimit - 1) except CatchableError: @[]
    for item in auditItems:
      try:
        var node = parseJson(item)
        node["source"] = %"audit"
        resultList.add(node)
      except CatchableError: discard

  if jsonOutput:
    return $resultList

  if resultList.len == 0:
    return if normTarget.len > 0: "No history found for agent '" & normTarget & "'." else: "No audit events recorded."

  # Render formatted table
  var outStr = "TIMESTAMP                 SOURCE   ACTOR/FROM      TARGET/TO       TYPE/ACTION     DETAILS/SUBJECT\n"
  outStr.add("------------------------------------------------------------------------------------------------------------------\n")
  for item in resultList:
    let src = item.getOrDefault("source").getStr("inbox")
    let ts = item.getOrDefault("timestamp").getStr("-")
    let actor = if item.hasKey("from"): item["from"].getStr("") elif item.hasKey("actor"): item["actor"].getStr("") else: "-"
    let target = if item.hasKey("to"): item["to"].getStr("") else: "-"
    let action = if item.hasKey("type"): item["type"].getStr("") elif item.hasKey("action"): item["action"].getStr("") else: "-"
    let details = if item.hasKey("subject"): item["subject"].getStr("") elif item.hasKey("details"): item["details"].getStr("") else: item.getOrDefault("body").getStr("")
    outStr.add(ts.alignLeft(26) & src.alignLeft(9) & actor.alignLeft(16) & target.alignLeft(16) & action.alignLeft(16) & details & "\n")
  return outStr.strip()

proc doProbe*(cfg: RhizoConfig, agentName: string, jsonOutput: bool = false): string =
  let normName = sanitizeIdentifier(agentName)
  if normName.len == 0:
    return "Error: Missing required agent name for probe. Usage: rhizo probe <agent> [--json]"

  var client = connectRedis(cfg.redisUrl)
  defer: (try: client.close() except CatchableError: discard)

  var probeTarget = normName
  let aliasVal = try: client.hGet(cfg.prefix & "aliases", normName) except CatchableError: redisNil
  var isAlias = false
  if aliasVal != redisNil and aliasVal.len > 0:
    probeTarget = sanitizeIdentifier(aliasVal)
    isAlias = true

  let isAlive = client.exists(cfg.prefix & "heartbeat:" & probeTarget)
  let hbTtl = if isAlive: client.ttl(cfg.prefix & "heartbeat:" & probeTarget) else: -1
  let lastSeen = client.hGet(cfg.prefix & "agent:" & probeTarget, "last_seen")
  var agentState = try: client.hGet(cfg.prefix & "agent:" & probeTarget, "state") except CatchableError: redisNil
  if agentState == redisNil: agentState = ""
  var agentActivity = try: client.hGet(cfg.prefix & "agent:" & probeTarget, "activity") except CatchableError: redisNil
  if agentActivity == redisNil: agentActivity = ""

  var lastSeenAgeSec = -1
  let redisNow = getRedisTime(client)
  if lastSeen != redisNil and lastSeen.len > 0:
    try:
      let lsEpoch = parseIsoOrUnix(lastSeen)
      if lsEpoch > 0:
        lastSeenAgeSec = max(0, int(redisNow - lsEpoch))
    except CatchableError:
      lastSeenAgeSec = -1

  let sessionPubkey = try: client.hGet(cfg.prefix & "agent:" & probeTarget, "session_pubkey") except CatchableError: redisNil
  let listenerVal = client.get(cfg.prefix & "listener:" & probeTarget)
  let inboxDepth = try: client.lLen(cfg.prefix & "inbox:" & probeTarget) except CatchableError: 0

  var curTask = try: client.hGet(cfg.prefix & "agent:" & probeTarget, "current_task") except CatchableError: redisNil
  if curTask == redisNil or curTask.len == 0:
    curTask = try: client.get(cfg.prefix & "current_task:" & probeTarget) except CatchableError: redisNil
  if curTask == redisNil or curTask.len == 0:
    curTask = try: client.get(cfg.prefix & "agent_task:" & probeTarget) except CatchableError: redisNil
  if curTask == redisNil:
    curTask = ""

  var taskState = ""
  var taskProgress = ""
  var taskLeaseRemaining = 0
  var inFlightActive = false

  if curTask.len > 0:
    try:
      let tKey = cfg.prefix & "task:" & curTask.toLowerAscii()
      taskState = client.hGet(tKey, "state")
      if taskState == redisNil: taskState = ""
      taskProgress = client.hGet(tKey, "progress")
      if taskProgress == redisNil: taskProgress = ""
      let leaseStr = client.hGet(tKey, "lease_until")
      let delivStr = client.hGet(tKey, "delivery_until")
      let tLease = if leaseStr != redisNil and leaseStr.len > 0: (try: parseInt(leaseStr) except ValueError: 0) else: 0
      let tDeliv = if delivStr != redisNil and delivStr.len > 0: (try: parseInt(delivStr) except ValueError: 0) else: 0
      let mockOff = try:
        let v = client.get(cfg.prefix & "mock_time_offset")
        if v != redisNil and v.len > 0: parseInt(v) else: 0
      except CatchableError: 0
      let nowSec = int(redisNow) + mockOff
      let activeUntil = max(tLease, tDeliv)
      if ((taskState in ["IN_PROGRESS", "CLAIMED"] and nowSec < tLease) or
          (taskState == "DELIVERED" and nowSec < activeUntil)):
        inFlightActive = true
        taskLeaseRemaining = max(0, activeUntil - nowSec)
    except CatchableError:
      discard

  var hasListener = false
  var listenerPid = 0
  var listenerHost = ""
  var pidAlive = false

  if listenerVal != redisNil and listenerVal.len > 0:
    try:
      let lNode = parseJson(listenerVal)
      hasListener = true
      listenerPid = lNode.getOrDefault("pid").getInt(0)
      listenerHost = lNode.getOrDefault("host").getStr("")
      let listenerMid = lNode.getOrDefault("machine_id").getStr("")
      pidAlive = isAgentProcessAlive(cfg, probeTarget, listenerPid, listenerMid, listenerHost)
    except CatchableError:
      discard

  var status = "HEALTHY"
  var issues: seq[string] = @[]

  if not isAlive and not inFlightActive:
    status = "OFFLINE"
    issues.add("Heartbeat expired (process not reporting heartbeat)")
  elif not hasListener:
    status = "NO_LISTENER"
    if inFlightActive:
      issues.add("No listener registered while executing in-flight task '" & curTask & "' (" & taskState & ", lease: " & $taskLeaseRemaining & "s remaining)")
    else:
      issues.add("No listener registered in Redis")
  elif not pidAlive:
    status = "STALLED"
    issues.add("Listener PID " & $listenerPid & " is dead on host " & listenerHost)

  if inboxDepth > 0 and (not hasListener or not pidAlive or (not isAlive and not inFlightActive)):
    status = "STALLED"
    issues.add("Inbox has " & $inboxDepth & " unread messages waiting with no active listener")

  if jsonOutput:
    var j = newJObject()
    j["agent"] = %normName
    if isAlias:
      j["alias_of"] = %probeTarget
    j["status"] = %status
    j["agent_state"] = %agentState
    j["activity"] = %agentActivity
    j["last_seen_age_sec"] = %lastSeenAgeSec
    j["heartbeat_active"] = %(isAlive or inFlightActive)
    j["heartbeat_ttl_sec"] = %(if isAlive: hbTtl elif inFlightActive: taskLeaseRemaining else: -1)
    j["last_seen"] = %(if lastSeen != redisNil: lastSeen else: "")
    j["listener_registered"] = %hasListener
    j["listener_pid"] = %listenerPid
    j["listener_host"] = %listenerHost
    j["listener_pid_alive"] = %pidAlive
    j["inbox_depth"] = %inboxDepth
    if sessionPubkey != redisNil and sessionPubkey.len > 0:
      j["session_pubkey"] = %sessionPubkey
    j["current_task"] = %curTask
    j["task_state"] = %taskState
    j["task_progress"] = %taskProgress
    j["task_lease_remaining_sec"] = %taskLeaseRemaining
    j["in_flight_active"] = %inFlightActive
    var jIssues = newJArray()
    for iss in issues: jIssues.add(%iss)
    j["issues"] = jIssues
    return $j

  var outStr = "====================================================\n"
  if isAlias:
    outStr.add("RHIZO AGENT HEALTH PROBE: @" & normName & " (alias for @" & probeTarget & ")\n")
  else:
    outStr.add("RHIZO AGENT HEALTH PROBE: @" & normName & "\n")
  outStr.add("====================================================\n")
  outStr.add("Health Status      : " & status & "\n")
  if agentState.len > 0:
    var stateLine = agentState.toUpperAscii()
    if agentActivity.len > 0:
      stateLine.add(" (" & agentActivity)
      if lastSeenAgeSec >= 0:
        stateLine.add(" " & $lastSeenAgeSec & "s ago")
      stateLine.add(")")
    elif lastSeenAgeSec >= 0:
      stateLine.add(" (" & $lastSeenAgeSec & "s ago)")
    outStr.add("Agent State        : " & stateLine & "\n")
  elif agentActivity.len > 0:
    outStr.add("Activity           : " & agentActivity & "\n")
  outStr.add("Heartbeat Active   : " & (if isAlive: "YES (TTL: " & $hbTtl & "s)" elif inFlightActive: "YES (In-Flight Lease: " & $taskLeaseRemaining & "s)" else: "NO (OFFLINE)") & "\n")
  if lastSeen != redisNil and lastSeen.len > 0:
    let ageSuffix = if lastSeenAgeSec >= 0: " (" & $lastSeenAgeSec & "s ago)" else: ""
    outStr.add("Last Seen          : " & lastSeen & ageSuffix & "\n")
  if sessionPubkey != redisNil and sessionPubkey.len > 0:
    outStr.add("Session Pubkey     : " & sessionPubkey & "\n")
  if curTask.len > 0:
    outStr.add("Active Task        : " & curTask & " [" & (if taskState.len > 0: taskState else: "UNKNOWN") & "]" & (if taskLeaseRemaining > 0: " (lease: " & $taskLeaseRemaining & "s)" else: "") & "\n")
    if taskProgress.len > 0:
      outStr.add("Task Progress      : " & taskProgress & "\n")
  outStr.add("Listener Registered: " & (if hasListener: "YES (Host: " & listenerHost & ", PID: " & $listenerPid & ")" else: "NO") & "\n")
  if hasListener and listenerHost == getHostNameStr():
    outStr.add("Listener Process   : " & (if pidAlive: "ALIVE (PID " & $listenerPid & ")" else: "DEAD / ZOMBIE (PID " & $listenerPid & ")") & "\n")
  outStr.add("Unread Inbox Depth : " & $inboxDepth & " messages\n")
  if issues.len > 0:
    outStr.add("----------------------------------------------------\n")
    outStr.add("⚠️  ISSUES DETECTED:\n")
    for iss in issues:
      outStr.add("  - " & iss & "\n")
    outStr.add("RECOMMENDED ACTION:\n")
    if not hasListener or not pidAlive:
      outStr.add("  Run: rhizo listen " & normName & "\n")
    if not isAlive and not inFlightActive:
      outStr.add("  Run: rhizo open " & normName & "\n")
  outStr.add("====================================================")
  return outStr

proc doAliasSet*(cfg: RhizoConfig, aliasName, canonicalName: string): string =
  let normAlias = sanitizeIdentifier(aliasName)
  let normCanon = sanitizeIdentifier(canonicalName)
  var client = connectRedis(cfg.redisUrl)
  defer: (try: client.close() except CatchableError: discard)
  discard client.hSet(cfg.prefix & "aliases", normAlias, normCanon)
  return "ALIAS: @" & normAlias & " -> @" & normCanon

proc doAliasGet*(cfg: RhizoConfig, aliasName: string): string =
  let normAlias = sanitizeIdentifier(aliasName)
  var client = connectRedis(cfg.redisUrl)
  defer: (try: client.close() except CatchableError: discard)
  let val = client.hGet(cfg.prefix & "aliases", normAlias)
  if val == redisNil or val.len == 0:
    return ""
  return val

proc doAliasDel*(cfg: RhizoConfig, aliasName: string): bool =
  let normAlias = sanitizeIdentifier(aliasName)
  var client = connectRedis(cfg.redisUrl)
  defer: (try: client.close() except CatchableError: discard)
  let count = client.hDel(cfg.prefix & "aliases", @[normAlias])
  return count > 0

proc doAliasList*(cfg: RhizoConfig, jsonOutput: bool = false): string =
  var client = connectRedis(cfg.redisUrl)
  defer: (try: client.close() except CatchableError: discard)
  let rawList = client.hGetAll(cfg.prefix & "aliases")
  var map = newJObject()
  var rows: seq[(string, string)] = @[]
  var idx = 0
  while idx + 1 < rawList.len:
    let k = rawList[idx]
    let v = rawList[idx + 1]
    map[k] = %v
    rows.add((k, v))
    idx += 2
  if jsonOutput:
    return $map
  if rows.len == 0:
    return "No aliases registered."
  var outStr = "ALIAS                 CANONICAL RECIPIENT\n"
  outStr.add("----------------------------------------------------\n")
  for (k, v) in rows:
    outStr.add(k.alignLeft(22) & v & "\n")
  return outStr.strip()

proc doReroute*(cfg: RhizoConfig, fromAgent, toAgent: string, mode: string = "all", jsonOutput: bool = false): string =
  let normFrom = sanitizeIdentifier(fromAgent)
  let normTo = sanitizeIdentifier(toAgent)
  if normFrom.len == 0 or normTo.len == 0:
    return "ERR: Both source and destination agent names are required"
  if normFrom == normTo:
    return "ERR: Source and destination agents must be different"

  let res = runLuaScript(cfg.redisUrl, rerouteLua, rerouteSha, [cfg.prefix, normFrom, normTo, mode])
  if jsonOutput:
    return res

  try:
    let node = parseJson(res)
    let count = node.getOrDefault("count").getInt(0)
    let status = node.getOrDefault("status").getStr("")
    if status == "EMPTY":
      return "No messages to reroute in inbox for @" & normFrom & "."
    return "Rerouted " & $count & " message(s) from @" & normFrom & " to @" & normTo & " (status: " & status & ")."
  except CatchableError:
    return res

proc doReassign*(cfg: RhizoConfig, targetWorker, targetProject, targetRole: string, extraTags: seq[string] = @[], queue: string = "", jsonOutput: bool = false): string =
  let normWorker = sanitizeIdentifier(targetWorker)
  let normProject = targetProject.toLowerAscii()
  let normRole = targetRole.toLowerAscii()
  var allTags = @[normProject, normRole]
  for t in extraTags:
    let st = t.strip().toLowerAscii()
    if st.len > 0 and st notin allTags:
      allTags.add(st)
  let effectiveQueue = if queue.len > 0: queue else: "queue:" & normProject & ":tasks"

  var bodyObj = newJObject()
  bodyObj["action"] = %"SWARM_REASSIGN"
  bodyObj["project"] = %normProject
  bodyObj["role"] = %normRole
  var jTags = newJArray()
  for t in allTags: jTags.add(%t)
  bodyObj["tags"] = jTags
  bodyObj["queue"] = %effectiveQueue

  let fromAgent = getActiveAgentName(cfg, fallbackDefault = false)
  let effectiveFrom = if fromAgent.len > 0: fromAgent else: normProject & "-orchestrator"

  discard doSend(
    cfg = cfg,
    toAgent = normWorker,
    msgType = "reassign",
    fromAgent = effectiveFrom,
    subject = "SWARM_REASSIGN",
    body = pretty(bodyObj),
    tags = @[],
    urgency = "high",
    echoResult = false
  )

  if jsonOutput:
    var jRes = newJObject()
    jRes["status"] = %"DISPATCHED"
    jRes["action"] = %"SWARM_REASSIGN"
    jRes["worker"] = %normWorker
    jRes["project"] = %normProject
    jRes["role"] = %normRole
    jRes["tags"] = jTags
    jRes["queue"] = %effectiveQueue
    jRes["from"] = %effectiveFrom
    return pretty(jRes)

  return "Dispatched SWARM_REASSIGN directive to @" & normWorker & " for project '" & normProject & "' (" & normRole & ") on queue '" & effectiveQueue & "'."

proc doPoke*(cfg: RhizoConfig, targetAgent: string, optCmd: string = "", force: bool = false, dryRun: bool = false, jsonOut: bool = false): string =
  let scopedTarget = ensureProjectScopedName(cfg, targetAgent)
  let cmd = if optCmd.len > 0: optCmd else: "rhizo listen " & scopedTarget

  # Probe check unless forced or dry-run
  if not force and not dryRun:
    let probeRes = doProbe(cfg, scopedTarget, jsonOutput = true)
    try:
      let pJson = parseJson(probeRes)
      let listenerStatus = pJson.getOrDefault("status").getStr("")
      let hasListener = pJson.getOrDefault("listener_registered").getBool(false)
      let pidAlive = pJson.getOrDefault("listener_pid_alive").getBool(false)
      let inboxDepth = pJson.getOrDefault("inbox_depth").getInt(0)
      if hasListener and pidAlive and inboxDepth == 0 and listenerStatus == "HEALTHY":
        if jsonOut:
          var resObj = newJObject()
          resObj["target"] = %scopedTarget
          resObj["status"] = %"SKIPPED"
          resObj["reason"] = %"ALREADY_LISTENING"
          resObj["message"] = %("@" & scopedTarget & " is already actively listening with 0 unread messages. Use --force to poke anyway.")
          return $resObj
        else:
          return "[POKE] Skipped @" & scopedTarget & ": already actively listening with 0 unread messages (use --force to poke anyway)."
    except CatchableError:
      discard

  var methodFound = "NOT_FOUND"
  var windowName = ""
  var pokeDetails = ""

  # On macOS, check Ghostty, Terminal, iTerm2, and System Events
  when defined(macosx) or defined(darwin):
    if methodFound == "NOT_FOUND":
      let appleScript = """
on run argv
  set target to item 1 of argv
  set cmd to item 2 of argv
  set isDry to (item 3 of argv = "true")

  tell application "System Events"
    set runningProcs to name of every process whose background only is false
  end tell

  -- 1. Ghostty
  if runningProcs contains "ghostty" or runningProcs contains "Ghostty" then
    try
      tell application "Ghostty"
        repeat with w in windows
          if (name of w contains target) then
            if not isDry then
              set term to focused terminal of selected tab of w
              input text cmd to term
              send key "enter" to term
            end if
            return "ghostty::" & (name of w)
          end if
        end repeat
      end tell
    end try
  end if

  -- 2. Terminal.app
  if runningProcs contains "Terminal" then
    try
      tell application "Terminal"
        repeat with w in windows
          if (name of w contains target) or (custom title of current settings of selected tab of w contains target) then
            if not isDry then
              do script cmd in selected tab of w
            end if
            return "terminal::" & (name of w)
          end if
        end repeat
      end tell
    end try
  end if

  -- 3. iTerm2
  if runningProcs contains "iTerm2" or runningProcs contains "iTerm" then
    try
      tell application "iTerm2"
        repeat with w in windows
          repeat with t in tabs of w
            repeat with s in sessions of t
              if (name of s contains target) then
                if not isDry then
                  tell s to write text cmd
                end if
                return "iterm2::" & (name of s)
              end if
            end repeat
          end repeat
        end repeat
      end tell
    end try
  end if

  -- 4. Dedicated Terminal Emulators and GUI Windows via System Events
  set termEmulators to {"alacritty", "kitty", "wezterm", "hyper", "warp"}
  repeat with pName in runningProcs
    try
      set pLower to pName as text
      set isTerm to false
      repeat with termApp in termEmulators
        if pLower contains termApp then set isTerm to true
      end repeat

      tell application "System Events"
        tell process pName
          repeat with w in (every window)
            if (name of w contains target) then
              if not isDry then
                set frontmost to true
                perform action "AXRaise" of w
                if isTerm then
                  keystroke cmd & return
                else
                  display notification "Worker @" & target & " directive: " & cmd with title "Rhizo Doorbell Wakeup"
                end if
              end if
              return (pName as text) & "::" & (name of w)
            end if
          end repeat
        end tell
      end tell
    end try
  end repeat

  return "NOT_FOUND"
end run
"""
      try:
        let isDryStr = if dryRun: "true" else: "false"
        let (asOut, asCode) = execCmdEx("osascript -e " & quoteShell(appleScript) & " " & quoteShell(scopedTarget) & " " & quoteShell(cmd) & " " & quoteShell(isDryStr))
        let trimmed = asOut.strip()
        if asCode == 0 and trimmed != "NOT_FOUND" and trimmed.contains("::"):
          let parts = trimmed.split("::", 1)
          methodFound = parts[0]
          windowName = parts[1]
          pokeDetails = methodFound & " window '" & windowName & "'"
        elif asCode == 0 and trimmed == "NOT_FOUND" and scopedTarget != targetAgent:
          let (asOut2, asCode2) = execCmdEx("osascript -e " & quoteShell(appleScript) & " " & quoteShell(targetAgent) & " " & quoteShell(cmd) & " " & quoteShell(isDryStr))
          let trimmed2 = asOut2.strip()
          if asCode2 == 0 and trimmed2 != "NOT_FOUND" and trimmed2.contains("::"):
            let parts = trimmed2.split("::", 1)
            methodFound = parts[0]
            windowName = parts[1]
            pokeDetails = methodFound & " window '" & windowName & "'"
      except CatchableError:
        discard

  var resObj = newJObject()
  resObj["target"] = %scopedTarget
  resObj["command"] = %cmd
  resObj["method"] = %methodFound
  resObj["window"] = %windowName
  resObj["dry_run"] = %dryRun

  if methodFound != "NOT_FOUND":
    resObj["status"] = if dryRun: %"FOUND" else: %"POKED"
    let actionWord = if dryRun: "Found target" else: "Poked @" & scopedTarget
    resObj["message"] = %(actionWord & " in " & pokeDetails & " with doorbell: " & cmd)
    if jsonOut:
      return $resObj
    else:
      let checkMark = if dryRun: "ℹ" else: "✓"
      return checkMark & " [POKE] " & (if dryRun: "Found window for @" & scopedTarget else: "Poked @" & scopedTarget) & " via " & methodFound & "\n" &
             "  Window  : " & windowName & "\n" &
             "  Command : " & cmd
  else:
    resObj["status"] = %"NOT_FOUND"
    resObj["message"] = %("Could not find an active window/tab matching @" & scopedTarget & " or '" & targetAgent & "'.")
    if jsonOut:
      return $resObj
    else:
      return "⚠️ [POKE] Window not found for @" & scopedTarget & "\n" &
             "  Ensure worker's window or tab title contains the agent codename (e.g. via 'rhizo open " & scopedTarget & "')."

proc resolveActiveAgentFromRedis*(cfg: RhizoConfig): string =
  if cfg.redisUrl.len == 0: return ""
  try:
    var client = openRedisClient(cfg.redisUrl)
    defer: (try: client.close() except CatchableError: discard)
    let sess = client.hGetAll(cfg.prefix & "sessions")
    var idx = 0
    while idx < sess.len:
      let val = if idx + 1 < sess.len: sess[idx+1] else: ""
      if val.len > 0:
        try:
          let sNode = parseJson(val)
          if sNode.kind == JObject and sNode.getOrDefault("status").getStr("") == "active":
            let a = sanitizeIdentifier(sNode.getOrDefault("agent").getStr(""))
            if a.len > 0: return a
          elif sNode.kind == JString and sNode.getStr("").len > 0:
            let a = sanitizeIdentifier(sNode.getStr(""))
            if a.len > 0: return a
        except CatchableError: discard
      idx += 2
  except CatchableError: discard
  return ""

proc doWatchdogCheck*(cfg: RhizoConfig, agentNameParam: string = "", jsonOutput: bool = false, expectListening: bool = false, streakOverride: int = -1): tuple[output: string, exitCode: int] =
  var normName = sanitizeIdentifier(agentNameParam)
  if normName.len == 0:
    normName = sanitizeIdentifier(getActiveAgentName(cfg, ""))
  if normName.len == 0:
    normName = sanitizeIdentifier(resolveActiveAgentFromRedis(cfg))

  if normName.len == 0:
    let errStr = "Error: Missing required agent name for watchdog check. Usage: rhizo watchdog [check] [--agent <name>] [--json]"
    if jsonOutput:
      var j = newJObject()
      j["error"] = %errStr
      return ($j, 1)
    return (errStr, 1)

  var client = connectRedis(cfg.redisUrl)
  defer: (try: client.close() except CatchableError: discard)

  var probeTarget = normName
  let aliasVal = try: client.hGet(cfg.prefix & "aliases", normName) except CatchableError: redisNil
  var isAlias = false
  if aliasVal != redisNil and aliasVal.len > 0:
    probeTarget = sanitizeIdentifier(aliasVal)
    isAlias = true

  let isAlive = client.exists(cfg.prefix & "heartbeat:" & probeTarget)
  let listenerVal = client.get(cfg.prefix & "listener:" & probeTarget)
  let inboxDepth = try: client.lLen(cfg.prefix & "inbox:" & probeTarget) except CatchableError: 0

  var hasListener = false
  var listenerPid = 0
  var listenerHost = ""
  var pidAlive = false

  if listenerVal != redisNil and listenerVal.len > 0:
    try:
      let lNode = parseJson(listenerVal)
      hasListener = true
      listenerPid = lNode.getOrDefault("pid").getInt(0)
      listenerHost = lNode.getOrDefault("host").getStr("")
      let listenerMid = lNode.getOrDefault("machine_id").getStr("")
      pidAlive = isAgentProcessAlive(cfg, probeTarget, listenerPid, listenerMid, listenerHost)
    except CatchableError:
      discard

  let listenerActive = hasListener and pidAlive

  var tasksInFlight = 0
  # 1. Count active/queued tasks in Redis
  try:
    let inflightRes = runLuaScript(cfg.redisUrl, watchdogInflightLua, watchdogInflightSha, [cfg.prefix])
    tasksInFlight += parseInt(inflightRes.strip())
  except CatchableError:
    discard

  # 2. Check local .vine.json for active strands in workspace
  if fileExists(".vine.json"):
    try:
      let vj = parseFile(".vine.json")
      if vj.hasKey("strands") and vj["strands"].kind == JObject:
        for sname, sobj in vj["strands"]:
          let st = sobj.getOrDefault("status").getStr("")
          if st in ["PROVISIONED", "ACTIVE", "READY_FOR_WEAVE", "GATE_EVALUATING", "GATE_FAILED"]:
            inc tasksInFlight
    except CatchableError:
      discard

  # 3. Check active sessions in Redis for active tasks (Zero-Disk)
  try:
    let sess = client.hGetAll(cfg.prefix & "sessions")
    var idx = 0
    while idx < sess.len:
      let val = if idx + 1 < sess.len: sess[idx+1] else: ""
      if val.len > 0:
        try:
          let sNode = parseJson(val)
          if sNode.kind == JObject:
            let st = sNode.getOrDefault("status").getStr("")
            let tid = sNode.getOrDefault("task_id").getStr("")
            if st != "closed" and tid.len > 0:
              inc tasksInFlight
        except CatchableError: discard
      idx += 2
  except CatchableError: discard

  var status = "OK"
  var substatus = "LISTENING"
  var actionRequired = false
  var exitCode = 0
  var recommendedCommand = "none"
  var message = ""
  let watchdogKey = cfg.prefix & "watchdog:" & probeTarget
  var currentStreak = 0
  var recommendedCadence = 900
  var nextAction = "SCHEDULE_TIMER"

  if inboxDepth > 0:
    status = "ACTION_REQUIRED"
    substatus = "UNREAD_MESSAGES"
    actionRequired = true
    exitCode = 2
    recommendedCadence = 900
    nextAction = "SCHEDULE_TIMER"
    recommendedCommand = if not listenerActive: "rhizo listen " & normName else: "rhizo drain 10 " & normName
    message = "Agent @" & normName & " has " & $inboxDepth & " unread message(s) waiting in inbox."
    try: discard client.hSet(watchdogKey, "streak", "0") except CatchableError: discard
  elif not listenerActive:
    if expectListening or tasksInFlight > 0:
      status = "ACTION_REQUIRED"
      substatus = "REARM_LISTENER"
      actionRequired = true
      exitCode = 2
      recommendedCadence = 900
      nextAction = "SCHEDULE_TIMER"
      recommendedCommand = "rhizo listen " & normName
      message = "Agent @" & normName & " has " & $tasksInFlight & " in-flight task(s), but listener is dead or not running."
      try: discard client.hSet(watchdogKey, "streak", "0") except CatchableError: discard
    else:
      status = "STAND_DOWN"
      substatus = "IDLE"
      actionRequired = false
      exitCode = 0
      recommendedCadence = 0
      nextAction = "STAND_DOWN"
      recommendedCommand = "none"
      message = "Agent @" & normName & " is idle with zero unread messages and zero in-flight tasks. Listener not required."
      try: discard client.hSet(watchdogKey, "streak", "0") except CatchableError: discard
  else:
    if streakOverride >= 0:
      currentStreak = streakOverride
    else:
      try:
        let sVal = client.hGet(watchdogKey, "streak")
        if sVal != redisNil and sVal.len > 0:
          currentStreak = parseInt(sVal)
      except CatchableError:
        currentStreak = 0

    inc currentStreak

    if currentStreak == 1:
      recommendedCadence = 1800 # 30m
      status = "OK"
      substatus = "LISTENING"
      exitCode = 0
      nextAction = "SCHEDULE_TIMER"
      message = "Agent @" & normName & " listener is active and healthy (PID " & $listenerPid & " on " & listenerHost & "). Quiescent streak: 1/4 (next check in 30m)."
    elif currentStreak == 2:
      recommendedCadence = 3600 # 60m
      status = "OK"
      substatus = "LISTENING"
      exitCode = 0
      nextAction = "SCHEDULE_TIMER"
      message = "Agent @" & normName & " listener is active and healthy (PID " & $listenerPid & " on " & listenerHost & "). Quiescent streak: 2/4 (next check in 60m)."
    elif currentStreak == 3:
      recommendedCadence = 7200 # 120m
      status = "OK"
      substatus = "LISTENING"
      exitCode = 0
      nextAction = "SCHEDULE_TIMER"
      message = "Agent @" & normName & " listener is active and healthy (PID " & $listenerPid & " on " & listenerHost & "). Quiescent streak: 3/4 (next check in 120m)."
    else:
      # currentStreak >= 4: Max streak reached!
      status = "STAND_DOWN"
      substatus = "MAX_STREAK_REACHED"
      actionRequired = false
      exitCode = 0
      recommendedCadence = 0
      nextAction = "STAND_DOWN"
      message = "Agent @" & normName & " listener has remained continuously stable and idle across " & $currentStreak & " checks. Watchdog standing down."

    try:
      discard client.hSet(watchdogKey, "streak", $currentStreak)
      discard client.hSet(watchdogKey, "last_check", $int(getTime().toUnix()))
      discard client.hSet(watchdogKey, "cadence", $recommendedCadence)
      discard client.expire(watchdogKey, 86400)
    except CatchableError: discard

  if jsonOutput:
    var j = newJObject()
    j["agent"] = %normName
    if isAlias:
      j["alias_of"] = %probeTarget
    j["status"] = %status
    j["substatus"] = %substatus
    j["listener_active"] = %listenerActive
    j["listener_registered"] = %hasListener
    j["listener_pid"] = %listenerPid
    j["listener_host"] = %listenerHost
    j["listener_pid_alive"] = %pidAlive
    j["heartbeat_active"] = %isAlive
    j["inbox_depth"] = %inboxDepth
    j["tasks_in_flight"] = %tasksInFlight
    j["action_required"] = %actionRequired
    j["recommended_command"] = %recommendedCommand
    j["streak"] = %currentStreak
    j["max_streak"] = %4
    j["recommended_cadence"] = %recommendedCadence
    j["next_action"] = %nextAction
    j["message"] = %message
    return ($j, exitCode)

  var outStr = "====================================================\n"
  if isAlias:
    outStr.add("RHIZO WATCHDOG CHECK: @" & normName & " (alias for @" & probeTarget & ")\n")
  else:
    outStr.add("RHIZO WATCHDOG CHECK: @" & normName & "\n")
  outStr.add("====================================================\n")
  outStr.add("Status             : " & status & " (" & substatus & ")\n")
  outStr.add("Listener Active    : " & (if listenerActive: "YES (PID " & $listenerPid & " on " & listenerHost & ")" else: "NO") & "\n")
  outStr.add("Inbox Depth        : " & $inboxDepth & " messages\n")
  outStr.add("Tasks In Flight    : " & $tasksInFlight & "\n")
  outStr.add("Quiescent Streak   : " & $currentStreak & "/4\n")
  if recommendedCadence > 0:
    outStr.add("Recommended Cadence: " & $(recommendedCadence div 60) & " minutes (" & $recommendedCadence & "s)\n")
  else:
    outStr.add("Recommended Cadence: none (stand down)\n")
  outStr.add("Next Action        : " & nextAction & "\n")
  outStr.add("Action Required    : " & (if actionRequired: "YES" else: "NO") & "\n")
  if recommendedCommand != "none":
    outStr.add("Recommended Command: " & recommendedCommand & "\n")
  outStr.add("Details            : " & message & "\n")
  outStr.add("====================================================")
  return (outStr, exitCode)

proc doWatchdogReset*(cfg: RhizoConfig, agentNameParam: string = "", jsonOutput: bool = false): tuple[output: string, exitCode: int] =
  var normName = sanitizeIdentifier(agentNameParam)
  if normName.len == 0:
    normName = sanitizeIdentifier(getActiveAgentName(cfg, ""))
  if normName.len == 0:
    normName = sanitizeIdentifier(resolveActiveAgentFromRedis(cfg))

  if normName.len == 0:
    let errStr = "Error: Missing required agent name for watchdog reset. Usage: rhizo watchdog reset [--agent <name>] [--json]"
    if jsonOutput:
      var j = newJObject()
      j["error"] = %errStr
      return ($j, 1)
    return (errStr, 1)

  var client = connectRedis(cfg.redisUrl)
  defer: (try: client.close() except CatchableError: discard)

  var probeTarget = normName
  let aliasVal = try: client.hGet(cfg.prefix & "aliases", normName) except CatchableError: redisNil
  if aliasVal != redisNil and aliasVal.len > 0:
    probeTarget = sanitizeIdentifier(aliasVal)

  let watchdogKey = cfg.prefix & "watchdog:" & probeTarget
  try:
    discard client.hSet(watchdogKey, "streak", "0")
    discard client.hSet(watchdogKey, "last_reset", $int(getTime().toUnix()))
  except CatchableError as e:
    let errStr = "Failed to reset watchdog streak: " & e.msg
    if jsonOutput:
      var j = newJObject()
      j["error"] = %errStr
      return ($j, 1)
    return (errStr, 1)

  if jsonOutput:
    var j = newJObject()
    j["agent"] = %normName
    j["status"] = %"OK"
    j["streak"] = %0
    j["recommended_cadence"] = %900
    j["next_action"] = %"SCHEDULE_TIMER"
    j["message"] = %("Watchdog streak reset to 0 for @" & normName & ". Next timer should use base 15m (900s).")
    return ($j, 0)

  return ("Watchdog streak reset to 0 for @" & normName & " (base cadence: 15m / 900s).", 0)

proc doHookCodexStop*(cfg: RhizoConfig, agentNameParam: string = "", expectWorker: bool = false): string =
  var normName = sanitizeIdentifier(agentNameParam)
  if normName.len == 0:
    normName = sanitizeIdentifier(getActiveAgentName(cfg, ""))
  if normName.len == 0:
    normName = sanitizeIdentifier(resolveActiveAgentFromRedis(cfg))

  # Fail-open if no agent can be resolved
  if normName.len == 0:
    return "{}"

  var client: Redis
  try:
    client = connectRedis(cfg.redisUrl)
  except CatchableError:
    return "{}"
  defer:
    try: client.close() except CatchableError: discard

  var probeTarget = normName
  let aliasVal = try: client.hGet(cfg.prefix & "aliases", normName) except CatchableError: redisNil
  if aliasVal != redisNil and aliasVal.len > 0:
    probeTarget = sanitizeIdentifier(aliasVal)

  let inboxKey = cfg.prefix & "inbox:" & probeTarget
  let inboxDepth = try:
    client.lLen(inboxKey)
  except CatchableError:
    0

  # Thrash valve to prevent trapping turns forever:
  let thrashKey = cfg.prefix & "hook_blocks:" & probeTarget
  var blockCount = 0
  try:
    let bVal = client.get(thrashKey)
    if bVal != redisNil and bVal.len > 0:
      blockCount = parseInt(bVal)
  except CatchableError:
    blockCount = 0

  if blockCount >= 3:
    return "{}"

  # 0. Active unacknowledged work item check (Local stamp + Redis state)
  let agentTaskFile = currentTaskFilePath(probeTarget)
  let legacyTaskFile = currentTaskFilePath("")
  var pendingTaskPayload = ""
  if fileExists(agentTaskFile):
    try:
      let rawStamp = readFile(agentTaskFile).strip()
      let sNode = parseJson(rawStamp)
      let owner = sNode.getOrDefault("owner").getStr(sNode.getOrDefault("target").getStr(sNode.getOrDefault("to").getStr("")))
      if owner.len == 0 or sanitizeIdentifier(owner) == probeTarget:
        pendingTaskPayload = rawStamp
    except CatchableError: discard
  elif fileExists(legacyTaskFile):
    try:
      let rawStamp = readFile(legacyTaskFile).strip()
      let sNode = parseJson(rawStamp)
      let owner = sNode.getOrDefault("owner").getStr(sNode.getOrDefault("target").getStr(sNode.getOrDefault("to").getStr("")))
      if owner.len == 0 or sanitizeIdentifier(owner) == probeTarget:
        pendingTaskPayload = rawStamp
    except CatchableError: discard

  if pendingTaskPayload.len == 0:
    let cTaskStr = doTask(cfg, "current", [probeTarget])
    if cTaskStr.len > 0 and cTaskStr != "{}":
      pendingTaskPayload = cTaskStr

  if pendingTaskPayload.len > 0:
    try:
      let tNode = parseJson(pendingTaskPayload)
      let tState = tNode.getOrDefault("state").getStr("DELIVERED")
      if tState in ["DELIVERED", "CLAIMED", "IN_PROGRESS"]:
        let tid = tNode.getOrDefault("id").getStr("")
        let tTitle = tNode.getOrDefault("title").getStr(tNode.getOrDefault("subject").getStr(""))
        let tSpec = tNode.getOrDefault("spec").getStr(tNode.getOrDefault("body").getStr(""))
        
        let newCount = client.incr(thrashKey)
        if newCount == 1:
          discard client.expire(thrashKey, 60)

        var reason = "🚨 [CRITICAL RHIZO INTERLOCK] You have an UNACKNOWLEDGED ACTIVE TASK waiting for execution (@" & normName & ")!\n\n"
        reason.add("Task ID: " & tid & "\n")
        reason.add("Title: " & tTitle & "\n")
        reason.add("State: " & tState & "\n")
        if tSpec.len > 0:
          reason.add("Instructions / Spec:\n" & tSpec & "\n\n")
        reason.add("MANDATORY DIRECTIVE: You are an autonomous cluster worker. DO NOT yield your turn with unhandled tasks! Claim the task ('rhizo task claim " & tid & "'), execute in your Vine strand, verify with 'vine gate', and rearm your listener ('rhizo listen " & normName & "') before completing your turn.")

        var jOut = newJObject()
        jOut["decision"] = %"block"
        jOut["reason"] = %reason
        return $jOut
    except CatchableError: discard

  # 1. Unread inbox backlog
  if inboxDepth > 0:
    try:
      let newCount = client.incr(thrashKey)
      if newCount == 1:
        discard client.expire(thrashKey, 60)
    except CatchableError: discard

    let messagesText = doDrain(cfg, probeTarget, 10, "hook")
    var reason = "🚨 [CRITICAL RHIZO INTERLOCK] You have " & $inboxDepth & " unread message(s) waiting in your Rhizo inbox (@" & normName & ")!\n\n"
    if messagesText.len > 0:
      reason.add(messagesText & "\n\n")
    reason.add("MANDATORY DIRECTIVE: You are an autonomous cluster worker. DO NOT yield your turn with unhandled messages! Read the tasks above, execute them immediately in your Vine strand, and rearm your listener ('rhizo listen " & normName & "') before completing your turn.")
    
    var jOut = newJObject()
    jOut["decision"] = %"block"
    jOut["reason"] = %reason
    return $jOut

  # 2. Dead listener check for registered agents
  let agentKey = cfg.prefix & "agent:" & probeTarget
  let heartbeatKey = cfg.prefix & "heartbeat:" & probeTarget
  let isRegistered = try:
    client.exists(heartbeatKey) or client.exists(agentKey)
  except CatchableError:
    false

  if isRegistered:
    let listenerKey = cfg.prefix & "listener:" & probeTarget
    let listenerVal = try: client.get(listenerKey) except CatchableError: redisNil
    var listenerActive = false
    if listenerVal != redisNil and listenerVal.len > 0:
      try:
        let lNode = parseJson(listenerVal)
        let pid = lNode.getOrDefault("pid").getInt(0)
        let host = lNode.getOrDefault("host").getStr("")
        let mid = lNode.getOrDefault("machine_id").getStr("")
        listenerActive = isAgentProcessAlive(cfg, probeTarget, pid, mid, host)
      except CatchableError:
        listenerActive = false

    if not listenerActive:
      try:
        let newCount = client.incr(thrashKey)
        if newCount == 1:
          discard client.expire(thrashKey, 60)
      except CatchableError: discard

      var reason = "🚨 [CRITICAL RHIZO INTERLOCK] Your listener is DEAD! You are registered in the cluster as @" & normName & ".\n"
      reason.add("Under the Turn-End Listener Invariant, you MUST NEVER yield your turn without leaving an active background listener running.\n")
      reason.add("If you yield without a listener, you will become deaf to peer updates and incoming task dispatches.\n\n")
      reason.add("ACTION REQUIRED RIGHT NOW: Launch a background listener before concluding your turn:\n")
      reason.add("  Command: rhizo listen " & normName & "\n")
      reason.add("  Capability Tier: In Claude, install autonomous turn-end stop hooks ('rhizo hook install --claude'). In Codex, arm a single-shot listener; senders wake idle sessions via native RHIZO_WAKE. In Antigravity, use run_command(..., IsDaemon=true, WaitMsBeforeAsync=500).")

      var jOut = newJObject()
      jOut["decision"] = %"block"
      jOut["reason"] = %reason
      return $jOut

  try:
    discard client.del(@[thrashKey])
  except CatchableError: discard

  return "{}"

proc readStdinJson*(): JsonNode =
  try:
    if terminal.isatty(stdin):
      return newJObject()
    let raw = stdin.readAll().strip()
    if raw.len > 0:
      return parseJson(raw)
  except CatchableError:
    discard
  return newJObject()

proc extractAgyConvId*(stdinNode: JsonNode = nil): string =
  var convId = ""
  if stdinNode != nil and stdinNode.kind == JObject:
    convId = stdinNode.getOrDefault("conversationId").getStr(stdinNode.getOrDefault("conversation_id").getStr("")).strip()
    if convId.len == 0:
      let artDir = stdinNode.getOrDefault("artifactDirectoryPath").getStr("").strip()
      if artDir.len > 0:
        convId = extractFilename(artDir.strip(chars = {'/'}))

  if convId.len == 0:
    convId = getEnv("ANTIGRAVITY_CONVERSATION_ID", "").strip()
  return convId

proc syncAgyHookContext*(cfg: RhizoConfig, agentName: string = "", stdinNode: JsonNode = nil) =
  let convId = extractAgyConvId(stdinNode)
  if convId.len > 0:
    putEnv("ANTIGRAVITY_CONVERSATION_ID", convId)
  discard syncSessionRegistry(nil, cfg, agentName, convId, "antigravity")
  discard ensureRouterDaemonAlive(cfg)

proc resolveAgyAgent*(cfg: RhizoConfig, agentNameParam: string = "", stdinNode: JsonNode = nil): string =
  var normName = sanitizeIdentifier(agentNameParam)
  if normName.len > 0:
    return normName
  let envAgent = getEnv("RHIZO_AGENT_ID", getEnv("RHIZO_AGENT_NAME", "")).strip()
  if envAgent.len > 0:
    return sanitizeIdentifier(envAgent)

  let convId = extractAgyConvId(stdinNode)

  if convId.len > 0:
    try:
      var client = openRedisClient(cfg.redisUrl)
      defer: (try: client.close() except CatchableError: discard)
      let mapped = client.hGet(cfg.prefix & "sessions", "agy:" & convId)
      if mapped != redisNil and mapped.len > 0:
        try:
          let mNode = parseJson(mapped)
          if mNode.kind == JObject and mNode.hasKey("agent"):
            let ag = mNode["agent"].getStr("").strip()
            if ag.len > 0: return sanitizeIdentifier(ag)
        except CatchableError: discard
        return sanitizeIdentifier(mapped)
    except CatchableError: discard

  let act = getActiveAgentName(cfg, "")
  if act.len > 0:
    return sanitizeIdentifier(act)

  return ""

proc doHookAgyPreInvocation*(cfg: RhizoConfig, agentNameParam: string = ""): string =
  let stdinNode = readStdinJson()
  var normName = resolveAgyAgent(cfg, agentNameParam, stdinNode)
  syncAgyHookContext(cfg, normName, stdinNode)
  if normName.len == 0:
    return "{}"

  var messages: seq[string] = @[]

  # Check active Vine strand
  let strandFile = getCurrentDir() / ".vine.json"
  if fileExists(strandFile):
    try:
      let vNode = parseJson(readFile(strandFile).strip())
      let strandPath = vNode.getOrDefault("strand_path").getStr("")
      let taskId = vNode.getOrDefault("task_id").getStr("")
      if strandPath.len > 0:
        messages.add("🌱 Active Vine Strand: " & strandPath & " (Task: " & taskId & "). Remember to verify with 'vine gate' before completion.")
    except CatchableError: discard

  # Check active piggyback reminders
  let piggy = evaluatePiggyback(cfg, normName, 2)
  let rems = piggy.getOrDefault("reminders")
  if rems != nil and rems.kind == JArray and rems.len > 0:
    for r in rems:
      let rtext = r.getOrDefault("text").getStr("")
      if rtext.len > 0:
        messages.add("Advisory: " & rtext)

  if messages.len == 0:
    return "{}"

  let combined = messages.join("\n")
  var outNode = newJObject()
  var stepsArr = newJArray()
  var stepObj = newJObject()
  stepObj["ephemeralMessage"] = %combined
  stepsArr.add(stepObj)
  outNode["injectSteps"] = stepsArr
  return $outNode

proc doHookAgyPostTool*(cfg: RhizoConfig, agentNameParam: string = ""): string =
  let stdinNode = readStdinJson()
  var normName = resolveAgyAgent(cfg, agentNameParam, stdinNode)
  syncAgyHookContext(cfg, normName, stdinNode)
  if normName.len == 0:
    return "{}"

  var client: Redis
  try:
    client = connectRedis(cfg.redisUrl)
  except CatchableError:
    return "{}"
  defer:
    try: client.close() except CatchableError: discard

  let nowSec = getTime().toUnix()

  let toolCall = stdinNode.getOrDefault("toolCall")
  let toolName = if toolCall != nil and toolCall.kind == JObject: toolCall.getOrDefault("name").getStr("") else: ""
  var toolSummary = ""
  if toolCall != nil and toolCall.kind == JObject:
    var argsNode = toolCall.getOrDefault("arguments")
    if argsNode == nil or argsNode.kind == JNull:
      argsNode = toolCall.getOrDefault("args")
    if argsNode != nil:
      if argsNode.kind == JObject:
        toolSummary = argsNode.getOrDefault("toolSummary").getStr("")
      elif argsNode.kind == JString:
        try:
          let parsedArgs = parseJson(argsNode.getStr(""))
          if parsedArgs.kind == JObject:
            toolSummary = parsedArgs.getOrDefault("toolSummary").getStr("")
        except CatchableError: discard

  var actStr = ""
  if toolSummary.len > 0:
    actStr = "Executing: " & toolName & " (" & toolSummary & ")"
  elif toolName.len > 0:
    actStr = "Executing: " & toolName
  else:
    actStr = "Active"
  if actStr.len > 120:
    actStr = actStr[0..<117] & "..."

  let hbTtl = if cfg.heartbeatTtl > 0: cfg.heartbeatTtl else: 150
  try:
    discard client.setEx(cfg.prefix & "heartbeat:" & normName, hbTtl, "1")
    discard client.hSet(cfg.prefix & "agent:" & normName, "state", "busy")
    discard client.hSet(cfg.prefix & "agent:" & normName, "activity", actStr)
    discard client.hSet(cfg.prefix & "agent:" & normName, "last_seen", $nowSec)
    discard client.hSet(cfg.prefix & "agent:" & normName, "updated_at", $nowSec)
  except CatchableError: discard

  let cTaskStr = doTask(cfg, "current", [normName])
  if cTaskStr.len > 0 and cTaskStr != "{}":
    try:
      let tNode = parseJson(cTaskStr)
      let tid = tNode.getOrDefault("id").getStr("")
      let tState = tNode.getOrDefault("state").getStr("")
      if tid.len > 0 and tState in ["CLAIMED", "IN_PROGRESS"]:
        discard doTask(cfg, "progress", [tid, normName, actStr])
        let curLeaseStr = client.hGet(cfg.prefix & "task:" & tid.toLowerAscii, "lease_until")
        var curLease = 0
        if curLeaseStr != redisNil and curLeaseStr.len > 0:
          try: curLease = parseInt(curLeaseStr) except ValueError: curLease = 0
        let newLease = max(curLease, int(nowSec + 300))
        discard client.hSet(cfg.prefix & "task:" & tid.toLowerAscii, "lease_until", $newLease)
    except CatchableError: discard

  return "{}"

proc doHookAgyStop*(cfg: RhizoConfig, agentNameParam: string = ""): string =
  let stdinNode = readStdinJson()
  var normName = resolveAgyAgent(cfg, agentNameParam, stdinNode)
  syncAgyHookContext(cfg, normName, stdinNode)
  if normName.len == 0:
    return "{}"

  var client: Redis
  try:
    client = connectRedis(cfg.redisUrl)
  except CatchableError:
    return "{}"
  defer:
    try: client.close() except CatchableError: discard

  proc transitionToIdle(c: Redis, name: string) =
    try:
      let st = c.hGet(cfg.prefix & "agent:" & name, "state")
      if st == "busy":
        let nowSec = $(getTime().toUnix())
        discard c.hSet(cfg.prefix & "agent:" & name, "state", "idle")
        discard c.hSet(cfg.prefix & "agent:" & name, "last_seen", nowSec)
        discard c.hSet(cfg.prefix & "agent:" & name, "updated_at", nowSec)
    except CatchableError: discard

  var probeTarget = normName
  let aliasVal = try: client.hGet(cfg.prefix & "aliases", normName) except CatchableError: redisNil
  if aliasVal != redisNil and aliasVal.len > 0:
    probeTarget = sanitizeIdentifier(aliasVal)

  let thrashKey = cfg.prefix & "hook_blocks:" & probeTarget
  var blockCount = 0
  try:
    let bVal = client.get(thrashKey)
    if bVal != redisNil and bVal.len > 0:
      blockCount = parseInt(bVal)
  except CatchableError:
    blockCount = 0

  if blockCount >= 3:
    transitionToIdle(client, normName)
    return "{}"

  # 1. Active unacknowledged work item check
  let agentTaskFile = currentTaskFilePath(probeTarget)
  let legacyTaskFile = currentTaskFilePath("")
  var pendingTaskPayload = ""
  if fileExists(agentTaskFile):
    try:
      let rawStamp = readFile(agentTaskFile).strip()
      let sNode = parseJson(rawStamp)
      let owner = sNode.getOrDefault("owner").getStr(sNode.getOrDefault("target").getStr(sNode.getOrDefault("to").getStr("")))
      if owner.len == 0 or sanitizeIdentifier(owner) == probeTarget:
        pendingTaskPayload = rawStamp
    except CatchableError: discard
  elif fileExists(legacyTaskFile):
    try:
      let rawStamp = readFile(legacyTaskFile).strip()
      let sNode = parseJson(rawStamp)
      let owner = sNode.getOrDefault("owner").getStr(sNode.getOrDefault("target").getStr(sNode.getOrDefault("to").getStr("")))
      if owner.len == 0 or sanitizeIdentifier(owner) == probeTarget:
        pendingTaskPayload = rawStamp
    except CatchableError: discard

  if pendingTaskPayload.len == 0:
    let cTaskStr = doTask(cfg, "current", [probeTarget])
    if cTaskStr.len > 0 and cTaskStr != "{}":
      pendingTaskPayload = cTaskStr

  if pendingTaskPayload.len > 0:
    try:
      let tNode = parseJson(pendingTaskPayload)
      let tState = tNode.getOrDefault("state").getStr("DELIVERED")
      if tState in ["DELIVERED", "CLAIMED", "IN_PROGRESS"]:
        let tid = tNode.getOrDefault("id").getStr("")
        let tTitle = tNode.getOrDefault("title").getStr(tNode.getOrDefault("subject").getStr(""))
        let tSpec = tNode.getOrDefault("spec").getStr(tNode.getOrDefault("body").getStr(""))

        let newCount = client.incr(thrashKey)
        if newCount == 1:
          discard client.expire(thrashKey, 60)

        var reason = "🚨 [CRITICAL RHIZO INTERLOCK] You have an UNACKNOWLEDGED ACTIVE TASK waiting for execution (@" & normName & ")!\n\n"
        reason.add("Task ID: " & tid & "\n")
        reason.add("Title: " & tTitle & "\n")
        reason.add("State: " & tState & "\n")
        if tSpec.len > 0:
          reason.add("Instructions / Spec:\n" & tSpec & "\n\n")
        reason.add("MANDATORY DIRECTIVE: You are an autonomous cluster worker. DO NOT yield your turn with unhandled tasks! Claim the task ('rhizo task claim " & tid & "'), execute in your Vine strand, verify with 'vine gate', and submit via 'vine submit'.")

        var jOut = newJObject()
        jOut["decision"] = %"continue"
        jOut["reason"] = %reason
        return $jOut
    except CatchableError: discard

  # 2. Unread inbox backlog
  let inboxKey = cfg.prefix & "inbox:" & probeTarget
  let inboxDepth = try: client.lLen(inboxKey) except CatchableError: 0
  if inboxDepth > 0:
    try:
      let newCount = client.incr(thrashKey)
      if newCount == 1:
        discard client.expire(thrashKey, 60)
    except CatchableError: discard

    let messagesText = doDrain(cfg, probeTarget, 10, "hook")
    var reason = "🚨 [CRITICAL RHIZO INTERLOCK] You have " & $inboxDepth & " unread message(s) waiting in your Rhizo inbox (@" & normName & ")!\n\n"
    if messagesText.len > 0:
      reason.add(messagesText & "\n\n")
    reason.add("MANDATORY DIRECTIVE: You are an autonomous cluster worker. DO NOT yield your turn with unhandled messages! Read the tasks above and execute them immediately in your Vine strand.")

    var jOut = newJObject()
    jOut["decision"] = %"continue"
    jOut["reason"] = %reason
    return $jOut

  try:
    discard client.del(@[thrashKey])
  except CatchableError: discard

  transitionToIdle(client, normName)
  return "{}"

proc resolveSkillFile(filename: string): string =
  let envDir = getEnv("RHIZO_SKILLS_DIR", "")
  if envDir.len > 0:
    let cand = envDir / filename
    if fileExists(cand): return absolutePath(cand)

  var cur = getCurrentDir()
  for _ in 0..5:
    let cand = cur / "skills" / "rhizo" / filename
    if fileExists(cand):
      return absolutePath(cand)
    let parent = parentDir(cur)
    if parent == cur: break
    cur = parent

  let appBase = getAppDir()
  let appCand1 = appBase / ".." / "skills" / "rhizo" / filename
  if fileExists(appCand1):
    return absolutePath(appCand1)
  let appCand2 = appBase / "skills" / "rhizo" / filename
  if fileExists(appCand2):
    return absolutePath(appCand2)

  let home = getHomeDir()
  let homeCandidates = [
    home / ".config" / "rhizo" / "skills" / "rhizo" / filename,
    home / ".gemini" / "config" / "skills" / "rhizo" / filename,
    home / ".local" / "share" / "rhizo" / "skills" / "rhizo" / filename
  ]
  for cand in homeCandidates:
    if fileExists(cand):
      return absolutePath(cand)

  return ""

proc installEarFile(harnessName, srcFilename, destFilename, targetDir, embeddedContent: string): string =
  createDir(targetDir)
  let targetFile = targetDir / destFilename
  let srcPath = resolveSkillFile(srcFilename)

  try:
    removeFile(targetFile)
  except CatchableError:
    discard

  if srcPath.len > 0:
    var symlinked = false
    try:
      createSymlink(srcPath, targetFile)
      symlinked = true
    except CatchableError:
      symlinked = false

    if not symlinked:
      copyFile(srcPath, targetFile)

    let mode = if symlinked: "symlinked" else: "copied"
    return "✓ Successfully installed Rhizo " & harnessName & " in " & targetFile & " (" & mode & " from " & srcPath & ")"
  else:
    writeFile(targetFile, embeddedContent)
    return "✓ Successfully installed Rhizo " & harnessName & " in " & targetFile & " (embedded)"

proc buildRhizoHookCmd(exePath, hookAction, agentName: string): string =
  let agentArg = if agentName.len > 0: " --agent " & quoteShell(agentName) else: ""
  let inner = "export PATH=\"$HOME/.local/bin:/opt/homebrew/bin:$PATH\"; " & quoteShell(exePath) & " hook " & hookAction & agentArg
  result = "sh -c " & quoteShell(inner)

proc doHookInstall*(cfg: RhizoConfig, targetHarness: string = "codex", agentNameParam: string = "", isGlobal: bool = false, isLocal: bool = false): string =
  var normName = sanitizeIdentifier(agentNameParam)
  if normName.len == 0:
    normName = sanitizeIdentifier(getActiveAgentName(cfg, ""))

  let exePath = getAppFilename()
  let targetCmd = buildRhizoHookCmd(exePath, "codex-stop", normName)

  case targetHarness.toLowerAscii
  of "codex":
    let targetDir = if isGlobal:
      getHomeDir() / ".codex"
    else:
      getCurrentDir() / ".codex"
    createDir(targetDir)
    let hooksFile = targetDir / "hooks.json"
    
    var rootNode = newJObject()
    if fileExists(hooksFile):
      try:
        rootNode = parseFile(hooksFile)
      except CatchableError:
        rootNode = newJObject()

    if not rootNode.hasKey("hooks") or rootNode["hooks"].kind != JObject:
      rootNode["hooks"] = newJObject()

    var stopHooks = newJArray()
    if rootNode["hooks"].hasKey("Stop") and rootNode["hooks"]["Stop"].kind == JArray:
      stopHooks = rootNode["hooks"]["Stop"]

    var alreadyRegistered = false
    for item in stopHooks:
      if item.kind == JObject:
        let cmd = item.getOrDefault("command").getStr("")
        if "rhizo hook" in cmd or "codex_stop_hook" in cmd:
          alreadyRegistered = true
          item["command"] = %targetCmd
          break
        if item.hasKey("hooks") and item["hooks"].kind == JArray:
          for subItem in item["hooks"]:
            if subItem.kind == JObject:
              let subCmd = subItem.getOrDefault("command").getStr("")
              if "rhizo hook" in subCmd or "codex_stop_hook" in subCmd:
                alreadyRegistered = true
                subItem["command"] = %targetCmd
                break

    if not alreadyRegistered:
      var entry = newJObject()
      entry["type"] = %"command"
      entry["command"] = %targetCmd
      stopHooks.add(entry)

    rootNode["hooks"]["Stop"] = stopHooks
    writeFile(hooksFile, pretty(rootNode, 2) & "\n")
    return "✓ Successfully installed Rhizo Stop hook in " & hooksFile & "\n  Command: " & targetCmd

  of "claude":
    let settingsFile = getHomeDir() / ".claude" / "settings.json"
    var rootNode = newJObject()
    if fileExists(settingsFile):
      try:
        rootNode = parseFile(settingsFile)
      except CatchableError:
        rootNode = newJObject()

    if not rootNode.hasKey("hooks") or rootNode["hooks"].kind != JObject:
      rootNode["hooks"] = newJObject()

    var stopHooks = newJArray()
    if rootNode["hooks"].hasKey("Stop") and rootNode["hooks"]["Stop"].kind == JArray:
      stopHooks = rootNode["hooks"]["Stop"]

    var alreadyRegistered = false
    for item in stopHooks:
      if item.kind == JObject:
        if item.hasKey("hooks") and item["hooks"].kind == JArray:
          for subItem in item["hooks"]:
            if subItem.kind == JObject and "rhizo hook" in subItem.getOrDefault("command").getStr(""):
              alreadyRegistered = true
              subItem["command"] = %targetCmd
              break

    if not alreadyRegistered:
      var hookObj = newJObject()
      hookObj["type"] = %"command"
      hookObj["command"] = %targetCmd
      hookObj["timeout"] = %10
      hookObj["rhizo_managed"] = %true

      var wrapper = newJObject()
      var arr = newJArray()
      arr.add(hookObj)
      wrapper["hooks"] = arr
      stopHooks.add(wrapper)

    rootNode["hooks"]["Stop"] = stopHooks
    writeFile(settingsFile, pretty(rootNode, 2) & "\n")
    return "✓ Successfully installed Rhizo Stop hook in " & settingsFile & "\n  Command: " & targetCmd

  of "opencode":
    let targetDir = if isLocal:
      getCurrentDir() / ".opencode" / "plugins"
    else:
      getHomeDir() / ".config" / "opencode" / "plugins"
    return installEarFile("OpenCode ear plugin", "opencode-ear.js", "rhizo-ear.js", targetDir, EmbeddedOpencodeEar)

  of "pi":
    let targetDir = if isLocal:
      getCurrentDir() / ".pi" / "agent" / "extensions"
    else:
      getHomeDir() / ".pi" / "agent" / "extensions"
    return installEarFile("Pi ear extension", "pi-ear.ts", "rhizo-ear.ts", targetDir, EmbeddedPiEar)

  of "antigravity", "agy":
    let targetDir = if isLocal:
      getCurrentDir() / ".agents"
    else:
      getHomeDir() / ".gemini" / "config"
    createDir(targetDir)
    let hooksFile = targetDir / "hooks.json"

    var rootNode = newJObject()
    if fileExists(hooksFile):
      try:
        rootNode = parseFile(hooksFile)
      except CatchableError:
        rootNode = newJObject()

    if not rootNode.hasKey("rhizo") or rootNode["rhizo"].kind != JObject:
      rootNode["rhizo"] = newJObject()

    let agyPreInvCmd = buildRhizoHookCmd(exePath, "agy-pre-invocation", normName)
    let agyPostToolCmd = buildRhizoHookCmd(exePath, "agy-post-tool", normName)
    let agyStopCmd = buildRhizoHookCmd(exePath, "agy-stop", normName)

    # 1. PreInvocation (flat array of handler objects)
    var preInvArr = newJArray()
    var preInvObj = newJObject()
    preInvObj["type"] = %"command"
    preInvObj["command"] = %agyPreInvCmd
    preInvObj["timeout"] = %10
    preInvArr.add(preInvObj)
    rootNode["rhizo"]["PreInvocation"] = preInvArr

    # 2. PostToolUse (grouped: array of matcher objects)
    var postToolHooks = newJArray()
    var postToolObj = newJObject()
    postToolObj["type"] = %"command"
    postToolObj["command"] = %agyPostToolCmd
    postToolObj["timeout"] = %10
    postToolHooks.add(postToolObj)

    var postToolWrapper = newJObject()
    postToolWrapper["matcher"] = %"*"
    postToolWrapper["hooks"] = postToolHooks

    var postToolArr = newJArray()
    postToolArr.add(postToolWrapper)
    rootNode["rhizo"]["PostToolUse"] = postToolArr

    # 3. Stop (flat array of handler objects)
    var stopArr = newJArray()
    var stopObj = newJObject()
    stopObj["type"] = %"command"
    stopObj["command"] = %agyStopCmd
    stopObj["timeout"] = %10
    stopArr.add(stopObj)
    rootNode["rhizo"]["Stop"] = stopArr

    writeFile(hooksFile, pretty(rootNode, 2) & "\n")
    return "✓ Successfully installed Rhizo Antigravity hooks in " & hooksFile & "\n  PreInvocation : " & agyPreInvCmd & "\n  PostToolUse   : " & agyPostToolCmd & "\n  Stop          : " & agyStopCmd

  else:
    return "Error: Unknown harness '" & targetHarness & "'. Supported: codex, claude, opencode, pi, antigravity"

# Local Laya System 1 Daemon Setup
proc checkLayaHealth(endpoint: string, timeoutMs: int = 1000): bool =
  var client = newHttpClient(timeout = timeoutMs)
  try:
    let resp = client.get(endpoint)
    return resp.code == Http200
  except CatchableError:
    return false
  finally:
    client.close()

proc doRouteSetup*(daemonMode: bool, customServiceUrl: string = "", timeoutSec: float = 10.0): int =
  let baseUrl = if customServiceUrl.len > 0:
    customServiceUrl.strip(chars = {'/'})
  else:
    let envUrl = getEnvFirst("RHIZO_SERVICE_URL", "RHIZO_LAYA_URL", "SYSTEMONE_URL", "LAYA_URL")
    if envUrl.len > 0: envUrl.strip(chars = {'/'}) else: "http://127.0.0.1:8100"

  let healthUrl = baseUrl & "/healthz"

  # Fast-path: Check if local Laya daemon is already running and healthy
  if not daemonMode and checkLayaHealth(healthUrl):
    echo "✓ Local Laya System 1 daemon is already running and healthy at " & baseUrl
    echo "  Health endpoint: " & healthUrl & " [HTTP 200 OK]"
    return 0

  # Check if local-systemone exists in PATH or common user locations
  var exePath = findExe("local-systemone")
  if exePath.len == 0:
    let candidates = [
      getHomeDir() / ".local" / "bin" / "local-systemone",
      getCurrentDir() / ".venv" / "bin" / "local-systemone",
      if getEnv("VIRTUAL_ENV").len > 0: getEnv("VIRTUAL_ENV") / "bin" / "local-systemone" else: ""
    ]
    for c in candidates:
      if c.len > 0 and fileExists(c):
        exePath = c
        break

  if exePath.len == 0:
    echo "local-systemone not found in PATH. Attempting automatic installation from GitHub..."
    let gitPkg = "local-systemone[full] @ git+https://github.com/axiomantic/local-systemone.git"
    var installed = false

    if findExe("uv").len > 0:
      echo "→ Running: uv pip install \"" & gitPkg & "\""
      var res = execCmd("uv pip install \"" & gitPkg & "\"")
      if res == 0:
        installed = true
      else:
        echo "→ Retrying with --system: uv pip install --system \"" & gitPkg & "\""
        res = execCmd("uv pip install --system \"" & gitPkg & "\"")
        if res == 0:
          installed = true

    if not installed:
      let pipExe = if findExe("pip").len > 0: "pip" elif findExe("pip3").len > 0: "pip3" else: ""
      if pipExe.len > 0:
        echo "→ Running: " & pipExe & " install \"" & gitPkg & "\""
        let res = execCmd(pipExe & " install \"" & gitPkg & "\"")
        if res == 0:
          installed = true
      else:
        stderr.writeLine("Error: Neither 'uv' nor 'pip' found in PATH to install local-systemone.")
        return 1

    if not installed:
      stderr.writeLine("Error: Failed to install local-systemone automatically via uv/pip.")
      stderr.writeLine("Install manually with: pip install \"git+https://github.com/axiomantic/local-systemone.git#egg=local-systemone[full]\"")
      return 1

    # Re-discover after install
    exePath = findExe("local-systemone")
    if exePath.len == 0:
      let candidates = [
        getHomeDir() / ".local" / "bin" / "local-systemone",
        getCurrentDir() / ".venv" / "bin" / "local-systemone",
        if getEnv("VIRTUAL_ENV").len > 0: getEnv("VIRTUAL_ENV") / "bin" / "local-systemone" else: ""
      ]
      for c in candidates:
        if c.len > 0 and fileExists(c):
          exePath = c
          break
    if exePath.len == 0:
      exePath = "local-systemone"

  echo "Found local-systemone at: " & exePath

  # Launch daemon
  if daemonMode:
    echo "Configuring and launching permanent local-systemone background service..."
    let code = execCmd(quoteShell(exePath) & " --install-daemon")
    if code != 0:
      stderr.writeLine("Warning: 'local-systemone --install-daemon' returned exit code " & $code)
  else:
    echo "Launching local-systemone daemon in background..."
    when defined(windows):
      try:
        discard execCmd("cmd /c start /B \"\" " & quoteShell(exePath))
      except CatchableError:
        discard
    else:
      discard execCmd("nohup " & quoteShell(exePath) & " > /dev/null 2>&1 &")

  # Poll healthz up to timeoutSec
  echo "Polling " & healthUrl & " for readiness (up to " & $int(timeoutSec) & "s)..."
  let startEpoch = epochTime()
  var ready = false
  while (epochTime() - startEpoch) <= timeoutSec:
    if checkLayaHealth(healthUrl):
      ready = true
      break
    sleep(250)

  if ready:
    let elapsed = int((epochTime() - startEpoch) * 1000)
    echo "✓ Local Laya System 1 daemon is ready at " & baseUrl & " (" & $elapsed & "ms)"
    echo "  Health check passed: " & healthUrl
    echo "  Verify routing: rhizo route lint --check-service"
    return 0
  else:
    stderr.writeLine("Error: Timed out waiting for " & healthUrl & " after " & $int(timeoutSec) & "s.")
    stderr.writeLine("Check daemon output or launch 'local-systemone' in foreground to debug.")
    return 1

# CLI Subcommand Help Handling
proc hasHelpFlag*(args: seq[string]): bool =
  for a in args:
    if a == "--":
      return false
    if a in ["--help", "-h"]:
      return true
  return false

proc getFirstSubAction*(args: seq[string]): string =
  for a in args:
    if not a.startsWith("-"):
      return a.toLowerAscii
  return ""

proc printSubcommandHelp*(subcmd: string, args: seq[string] = @[]): bool =
  let lowCmd = subcmd.toLowerAscii
  let subAction = getFirstSubAction(args)

  case lowCmd
  of "heartbeat":
    echo "Usage: rhizo heartbeat [name] [--json]"
    echo ""
    echo "Options:"
    echo "  [name]                Agent name to heartbeat (defaults to active session)"
    echo "  --json, -j            Output heartbeat status as JSON"
    return true

  of "router":
    echo "Usage: rhizo router [start|status|stop] [--daemon] [--harness <name>] [--stdout] [--json]"
    echo ""
    echo "Options:"
    echo "  start                 Start multiplexed routing service (default action)"
    echo "  status                Check status of host-wide router"
    echo "  stop                  Stop running router instance on this host"
    echo "  --daemon, -d          Run router in background daemon mode"
    echo "  --harness <name>      Target harness filter (antigravity, opencode, pi, all)"
    echo "  --stdout              Stream dispatched message payloads to stdout"
    echo "  --json, -j            Format router status as JSON"
    return true

  of "listen", "ear":
    echo "Usage: rhizo listen [agent_id] [--timeout <sec>] [--blocking] [--force/-f] [--notify/-n] [--quiet/-q] [--continuous/-c] [--agy-ear|--ear] [--roster-guard/-R]"
    echo "       rhizo ear [agent_id] [--all/-a] [--quiet/-q]"
    echo ""
    echo "Options:"
    echo "  --timeout <sec>       Seconds to wait before exiting (default: 0 / infinite)"
    echo "  --blocking, --foreground Force blocking listener loop even if router service active"
    echo "  --force, -f           Force acquire listener even if existing PID recorded"
    echo "  --notify, -n          Emit desktop notification on message receipt"
    echo "  --quiet, -q           Silence lifecycle postamble and diagnostic banners"
    echo "  --continuous, -c      Run continuously as daemon instead of single-shot"
    echo "  --agy-ear, --ear      Run Antigravity continuous background ear (streams to agentapi send-message)"
    echo "  --all, -a             (With 'rhizo ear') Start multiplexed router across all local sessions"
    echo "  --roster-guard, -R    Reject unbootstrapped/alien agent messages"
    return true

  of "send":
    echo "Usage: rhizo send --to <agent_id> [--type task|query|reply|status] --subject <subj> --body <body> [--listen/-l] [--idle/-d] [--complete/-c] [--immediate|--soon]"
    echo ""
    echo "Options:"
    echo "  --to <agent_id>       Target agent codename or multicast tag (@tag)"
    echo "  --type <type>         Message type: task, query, reply, status (default: task)"
    echo "  --subject <subj>      Message subject line"
    echo "  --body <body>         Message body payload"
    echo "  --listen, -l          Atomically arm listener after enqueueing"
    echo "  --idle, -d            Mark sender state IDLE after send"
    echo "  --complete, -c        Mark current in-flight task complete"
    echo "  --immediate           Deliver with high urgency"
    echo "  --soon                Deliver with normal urgency (default)"
    return true

  of "reply":
    echo "Usage: rhizo reply --to <agent_id> --subject <subj> --body <body> [--reply-to <id>] [--listen/-l] [--idle/-d] [--complete/-c]"
    echo ""
    echo "Options:"
    echo "  --to <agent_id>       Recipient agent codename"
    echo "  --subject <subj>      Reply subject line"
    echo "  --body <body>         Reply body payload"
    echo "  --reply-to <id>       ID of message being replied to"
    echo "  --listen, -l          Atomically arm listener after replying"
    echo "  --idle, -d            Mark sender state IDLE after reply"
    echo "  --complete, -c        Mark current in-flight task complete"
    return true

  of "broadcast":
    echo "Usage: rhizo broadcast [--tags <tags>] --subject <subj> --body <body>"
    echo ""
    echo "Options:"
    echo "  --tags <tags>         Comma-separated multicast tags (e.g. @tag1,tag2)"
    echo "  --subject <subj>      Broadcast subject line"
    echo "  --body <body>         Broadcast body payload"
    return true

  of "open", "register":
    echo "Usage: rhizo open <agent_id> [tags] [--role <role>] [--cap <csv>] [--repo-id <id>] [--listen/-l] [--force-steal] [--allow-role-id]"
    echo ""
    echo "Options:"
    echo "  --role <role>         Assign role (e.g. orchestrator, architect, worker) without embedding it in unique agent_id"
    echo "  --cap <csv>           Advertise worker capabilities (repeatable, comma-separated; merged with RHIZO_CAPABILITIES)"
    echo "  --repo-id <id>        Override auto-detected canonical repo_id"
    echo "  --id, --agent-id <id> Unique agent listener ID (from 'rhizo name', never a role name)"
    echo "  --allow-role-id       Bypass ERR_ROLE_AS_ID check"
    echo "  --listen, -l          Atomically arm listener after registration"
    echo "  --force-steal         Force steal agent name lease from stale registration"
    return true

  of "name", "assign-name", "reserve-name":
    echo "Usage: rhizo name [prefix] [--ttl <sec>] [--json]"
    echo ""
    echo "Options:"
    echo "  prefix                Optional name prefix (e.g. rhizo-worker)"
    echo "  --ttl <sec>           Reservation lease in seconds (default: 600)"
    echo "  --json, -j            Output reserved name as JSON"
    return true

  of "work":
    echo "Usage: rhizo work <queue_name> [--timeout <sec>] [--run-id <id>]"
    echo ""
    echo "Options:"
    echo "  --timeout <sec>       Seconds to wait for a task (default: 0 / infinite)"
    echo "  --run-id <id>         Run identifier for execution tracing"
    return true

  of "claim":
    if subAction == "renew":
      echo "Usage: rhizo claim renew <queue_name> <task_id> [--lease 120]"
      echo ""
      echo "Options:"
      echo "  --lease <sec>         Task claim lease duration in seconds (default: 120)"
    else:
      echo "Usage:"
      echo "  rhizo claim <queue_name> [--timeout <sec>] [--lease 120] [--scan-limit <N>] [--run-id <id>] [--raw]"
      echo "  rhizo claim renew <queue_name> <task_id> [--lease 120]"
      echo ""
      echo "Options:"
      echo "  --timeout <sec>       Seconds to wait for task claim (default: 0 / infinite)"
      echo "  --lease <sec>         Task claim lease duration in seconds (default: 120)"
      echo "  --scan-limit <N>      Max affinity queue items to scan oldest-first (default: 64)"
      echo "  --run-id <id>         Run identifier for execution tracing"
      echo "  --raw                 Print bare task ID without formatting"
    return true

  of "ack":
    echo "Usage: rhizo ack <queue_name> <task_id>"
    return true

  of "lock":
    echo "Usage: rhizo lock <lock_name> [ttl_sec] [--fencing] [--raw] [--global-lock]"
    echo ""
    echo "Options:"
    echo "  [ttl_sec]             Lock lease TTL in seconds (default: 30)"
    echo "  --fencing, -f         Return monotonic fencing token with lock"
    echo "  --raw                 Print bare token integer without formatting"
    echo "  --global-lock         Acquire lock globally across all projects"
    return true

  of "unlock":
    echo "Usage: rhizo unlock <lock_name> [--global-lock]"
    echo ""
    echo "Options:"
    echo "  --global-lock         Release lock globally across all projects"
    return true

  of "who":
    echo "Usage: rhizo who [-a|--all] [--json] [filter_tag]"
    echo ""
    echo "Options:"
    echo "  -a, --all             Show agents across all projects"
    echo "  --json, -j            Output directory as structured JSON"
    echo "  filter_tag            Optional project or capability tag filter"
    return true

  of "probe":
    echo "Usage: rhizo probe <agent> [--json]"
    echo ""
    echo "Options:"
    echo "  --json, -j            Output agent status and health as JSON"
    return true

  of "watchdog":
    if subAction == "reset":
      echo "Usage: rhizo watchdog reset [agent] [--agent <name>] [--json]"
      echo ""
      echo "Options:"
      echo "  --agent <name>        Agent to reset failure streak counter for"
      echo "  --json, -j            Output results as JSON"
    else:
      echo "Usage: rhizo watchdog [check|reset] [agent] [--agent <name>] [--expect-listening] [--streak <N>] [--json]"
      echo ""
      echo "Options:"
      echo "  check                 Verify agent heartbeat and listener health (default)"
      echo "  reset                 Reset failure streak counter for agent"
      echo "  --expect-listening    Assert that target agent has an active listener"
      echo "  --streak <N>          Failure streak threshold before firing alert"
      echo "  --json, -j            Output health check results as JSON"
    return true

  of "leader":
    if subAction in ["acquire", "elect"]:
      echo "Usage: rhizo leader acquire <role> [--lease <sec>] [--agent <name>]"
    elif subAction in ["renew", "heartbeat"]:
      echo "Usage: rhizo leader renew <role> [--lease <sec>] [--agent <name>]"
    elif subAction in ["resign", "release", "yield"]:
      echo "Usage: rhizo leader resign <role> [--agent <name>]"
    elif subAction in ["status", "show"]:
      echo "Usage: rhizo leader status <role>"
    else:
      echo "Usage:"
      echo "  rhizo leader acquire <role> [--lease <sec>] [--agent <name>]"
      echo "  rhizo leader renew <role> [--lease <sec>] [--agent <name>]"
      echo "  rhizo leader resign <role> [--agent <name>]"
      echo "  rhizo leader status <role>"
      echo ""
      echo "Options:"
      echo "  --lease <sec>         Leader lease duration in seconds (default: 7200)"
      echo "  --agent <name>        Agent claiming leadership (defaults to active agent)"
    return true

  of "enqueue":
    echo "Usage:"
    echo "  rhizo enqueue <queue_name> --subject <subj> --body <body> [--require <spec>] [--unmatched-ttl <sec>]"
    echo "  rhizo enqueue --route <task_text> [--require <spec>] [--unmatched-ttl <sec>] [--routes-file <file>] [--service-url <url>] [--model <model>] [--api-key <key>]"
    echo ""
    echo "Options:"
    echo "  --subject <subj>      Task subject line"
    echo "  --body <body>         Task payload body"
    echo "  --require <spec>      Worker affinity constraints (os=...,arch=...,repo_id=...,cap=...)"
    echo "  --unmatched-ttl <sec> Expire unmatched affinity task to DLQ after N seconds"
    echo "  --route <task_text>   Zero-shot semantic route task via System 1"
    return true

  of "route":
    if subAction in ["setup", "bootstrap"]:
      echo "Usage: rhizo route setup [--daemon] [--service-url <url>] [--timeout <sec>]"
      echo ""
      echo "Options:"
      echo "  --daemon, -d          Install and launch local-systemone background service"
      echo "  --service-url <url>   Override health check URL (default: http://127.0.0.1:8100/health)"
      echo "  --timeout <sec>       Seconds to wait for service readiness (default: 45)"
    elif subAction in ["lint", "check"]:
      echo "Usage: rhizo route <lint|check> [--routes-file <file>] [--check-service]"
    elif subAction == "init":
      echo "Usage: rhizo route init [--global] [--force]"
    else:
      echo "Usage:"
      echo "  rhizo route <task_text> [--routes-file <file>] [--service-url <url>] [--model <model>] [--api-key <key>]"
      echo "  rhizo route <lint|check> [--routes-file <file>] [--check-service]"
      echo "  rhizo route init [--global] [--force]"
      echo "  rhizo route setup [--daemon] [--service-url <url>] [--timeout <sec>]"
    return true

  of "request":
    echo "Usage: rhizo request --to <agent> --subject <subj> --body <body> [--timeout 30] [--raw]"
    return true

  of "scatter":
    echo "Usage: rhizo scatter --targets <@tag|agents|*> --subject <subj> --body <body> [--quorum N] [--timeout 30] [--raw]"
    return true

  of "blackboard":
    case subAction
    of "set": echo "Usage: rhizo blackboard set <room> <key> <json_value> [--ttl <sec>]"
    of "get": echo "Usage: rhizo blackboard get <room> <key>"
    of "rev": echo "Usage: rhizo blackboard rev <room> <key>"
    of "append": echo "Usage: rhizo blackboard append <room> <list_key> <entry> [--ttl <sec>]"
    of "load": echo "Usage: rhizo blackboard load <room> <file_or_json> [--ttl <sec>]"
    of "delete", "del": echo "Usage: rhizo blackboard delete <room> <key>"
    of "snapshot", "dump": echo "Usage: rhizo blackboard snapshot <room>"
    of "clear": echo "Usage: rhizo blackboard clear <room>"
    else:
      echo "Usage: rhizo blackboard <set|get|rev|append|snapshot|load|delete|clear> <room> [key] [value]"
    return true

  of "floor":
    case subAction
    of "request": echo "Usage: rhizo floor request <room> [--ttl <sec>]"
    of "yield": echo "Usage: rhizo floor yield <room>"
    of "pass": echo "Usage: rhizo floor pass <room> <agent>"
    of "status", "show": echo "Usage: rhizo floor status <room>"
    else:
      echo "Usage: rhizo floor <request|yield|pass|status> <room> [args...]"
    return true

  of "cancel":
    if subAction in ["check", "clear"]:
      echo "Usage: rhizo cancel " & subAction & " <run_id>"
    else:
      echo "Usage:"
      echo "  rhizo cancel <run_id> [--reason <reason>]"
      echo "  rhizo cancel check <run_id>"
      echo "  rhizo cancel clear <run_id>"
    return true

  of "ballot":
    case subAction
    of "open": echo "Usage: rhizo ballot open <ballot_id> <title> <options_csv> [--ttl <sec>]"
    of "cast", "vote": echo "Usage: rhizo ballot cast <ballot_id> <option>"
    of "tally": echo "Usage: rhizo ballot tally <ballot_id>"
    of "status", "show": echo "Usage: rhizo ballot status <ballot_id>"
    else:
      echo "Usage: rhizo ballot <open|cast|tally|status> <ballot_id> [args...]"
    return true

  of "workflow", "dag":
    case subAction
    of "define", "create": echo "Usage: rhizo workflow define <flow_id> <dag_json_or_file>"
    of "next", "ready": echo "Usage: rhizo workflow next <flow_id>"
    of "resolve", "complete": echo "Usage: rhizo workflow resolve <flow_id> <step> <output>"
    of "fail": echo "Usage: rhizo workflow fail <flow_id> <step> <reason>"
    of "status", "show": echo "Usage: rhizo workflow status <flow_id>"
    of "export", "dump": echo "Usage: rhizo workflow export <flow_id>"
    of "import", "load": echo "Usage: rhizo workflow import <flow_id> <file_or_json> [--ttl <sec>]"
    else:
      echo "Usage: rhizo workflow <define|next|resolve|fail|status|export|import> <flow_id> [args...]"
    return true

  of "pulse":
    case subAction
    of "add": echo "Usage: rhizo pulse add <id> <cron> --queue <q> --body <b> [--title <t>]"
    of "list": echo "Usage: rhizo pulse list [--json]"
    of "remove", "rm", "delete": echo "Usage: rhizo pulse remove <id>"
    of "tick": echo "Usage: rhizo pulse tick"
    else:
      echo "Usage: rhizo pulse <add|list|remove|tick> [args...]"
    return true

  of "status":
    echo "Usage: rhizo status <idle|busy|error> [activity_text] [name] [--listen/-l]"
    return true

  of "pub", "publish":
    echo "Usage: rhizo pub <channel> <message>"
    return true

  of "sub", "subscribe":
    echo "Usage: rhizo sub <channel> [timeout_sec]"
    return true

  of "poke", "nudge", "wake":
    echo "Usage: rhizo poke <agent> [--cmd <command>] [--force/-f] [--dry-run/-n] [--json] [-- <command...>]"
    return true

  of "title":
    echo "Usage: rhizo title [name]"
    return true

  of "sweep":
    echo "Usage: rhizo sweep [--dry-run] [--raw]"
    return true

  of "tag":
    echo "Usage: rhizo tag <add|remove|set> <tags> [name]"
    return true

  of "reassign", "repurpose":
    echo "Usage: rhizo reassign <worker> --project <project> --role <role> [--tags <tags>] [--queue <queue>] [--json]"
    return true

  of "check-inbox":
    echo "Usage: rhizo check-inbox [name]"
    return true

  of "inbox":
    echo "Usage: rhizo inbox [name] [count] [--limit N] [--peek|--no-drain] [--drain] [--json|--hook|--raw]"
    return true

  of "drain":
    echo "Usage: rhizo drain [count] [name] [--agent|-a|--name <id>] [--limit N] [--format json|hook|raw] [--hook]"
    return true

  of "ping":
    echo "Usage: rhizo ping [--json]"
    return true

  of "close", "unregister":
    echo "Usage: rhizo close [name]"
    return true

  of "reset":
    echo "Usage: rhizo reset [project] [--all/-a] [--json]"
    return true

  of "nuke":
    echo "Usage: rhizo nuke [--json]"
    return true

  of "get-secret":
    echo "Usage: rhizo get-secret"
    return true

  of "secret":
    echo "Usage:"
    echo "  rhizo secret export [--json]"
    echo "  rhizo secret import <hex>"
    return true

  of "config":
    if subAction in ["redis-persistence", "persistence"]:
      echo "Usage: rhizo config redis-persistence [--status|--enable|--disable-warning]"
      echo ""
      echo "Options:"
      echo "  --status, -s          Show current Redis AOF and snapshotting persistence status"
      echo "  --enable, -e          Enable Redis AOF persistence and rewrite redis.conf"
      echo "  --disable-warning, -d Disable Redis persistence warning in user config"
    elif subAction == "get":
      echo "Usage: rhizo config get <key>"
    elif subAction == "init":
      echo "Usage: rhizo config init [--user|--workspace] [--force]"
    elif subAction == "show":
      echo "Usage: rhizo config show [--json]"
    elif subAction in ["path", "paths"]:
      echo "Usage: rhizo config path"
    else:
      echo "Usage:"
      echo "  rhizo config show [--json]"
      echo "  rhizo config get <key>"
      echo "  rhizo config path"
      echo "  rhizo config init [--user|--workspace] [--force]"
      echo "  rhizo config redis-persistence [--status|--enable|--disable-warning]"
    return true

  of "update":
    echo "Usage: rhizo update [--check] [--apply] [--skip <pkg@ver>] [--disable] [--enable] [--json]"
    return true

  of "guide":
    case subAction
    of "install", "i", "add": echo "Usage: rhizo guide install [path]"
    of "uninstall", "u", "remove", "rm": echo "Usage: rhizo guide uninstall [path]"
    of "check", "status": echo "Usage: rhizo guide check [path]"
    else:
      echo "Usage: rhizo guide <install|uninstall|check> [path]"
    return true

  of "hook":
    if subAction in ["codex-stop", "stop"]:
      echo "Usage: rhizo hook codex-stop [--agent <name>]"
    elif subAction in ["agy-pre-invocation", "pre-invocation"]:
      echo "Usage: rhizo hook agy-pre-invocation [--agent <name>]"
    elif subAction in ["agy-post-tool", "post-tool"]:
      echo "Usage: rhizo hook agy-post-tool [--agent <name>]"
    elif subAction in ["agy-stop"]:
      echo "Usage: rhizo hook agy-stop [--agent <name>]"
    else:
      echo "Usage:"
      echo "  rhizo hook install [--claude|--opencode|--pi|--codex|--antigravity] [--global|--local]"
      echo "  rhizo hook codex-stop [--agent <name>]"
      echo "  rhizo hook agy-pre-invocation [--agent <name>]"
      echo "  rhizo hook agy-post-tool [--agent <name>]"
      echo "  rhizo hook agy-stop [--agent <name>]"
    return true

  of "session":
    case subAction
    of "register": echo "Usage: rhizo session register <agent_id> [--role <role>] [--session <id>] [--harness <name>] [--allow-role-id] [--force] [--json]"
    of "set": echo "Usage: rhizo session set <agent_id> [--thread-id <id>] [--harness <name>] [--model <model>] [--cwd <path>] [--strand <strand>] [--account <acc>]"
    of "get", "resolve": echo "Usage: rhizo session get <agent_id> [--thread-id] [--harness] [--model] [--json]"
    of "remove", "rm", "del", "clear": echo "Usage: rhizo session remove <agent_id>"
    of "list", "ls": echo "Usage: rhizo session list [--json]"
    else:
      echo "Usage: rhizo session <register|set|get|resolve|remove|list> [args...]"
    return true

  of "alias":
    case subAction
    of "set": echo "Usage: rhizo alias set <alias> <canonical_name> (DEPRECATED: use capability tags)"
    of "get": echo "Usage: rhizo alias get <alias> (DEPRECATED: use capability tags)"
    of "del", "delete", "rm": echo "Usage: rhizo alias del <alias> (DEPRECATED: use capability tags)"
    of "list", "ls": echo "Usage: rhizo alias list (DEPRECATED: use capability tags)"
    else:
      echo "Usage: rhizo alias <set|get|list|del> [args...] (DEPRECATED: use capability tags)"
    return true

  of "task":
    case subAction
    of "create": echo "Usage: rhizo task create <id> --title <title> [--deliverable <deliv>] [--spec <spec>] [--depends-on <ids>] [--target <worker|queue>] [--require <spec>]"
    of "claim": echo "Usage: rhizo task claim <id> [--worker <worker>] [--lease <sec>] [--strand <path>] [--no-vine]"
    of "progress": echo "Usage: rhizo task progress <id> --progress <text> [--renew <sec>]"
    of "gate-report": echo "Usage: rhizo task gate-report <id> --token <token> [--strand <path>]"
    of "complete": echo "Usage: rhizo task complete <id> [--weave] [--skip-gate]"
    of "yield", "abandon": echo "Usage: rhizo task yield <id> [--reason <reason>]"
    of "current": echo "Usage: rhizo task current [agent]"
    of "sweep": echo "Usage: rhizo task sweep"
    of "get": echo "Usage: rhizo task get <id> [--json]"
    of "list": echo "Usage: rhizo task list [--status <status>] [--agent <name>]"
    of "roadmap": echo "Usage: rhizo task roadmap"
    else:
      echo "Usage: rhizo task <create|claim|progress|gate-report|complete|yield|current|sweep|get|list|roadmap> [args...]"
    return true

  of "decision":
    case subAction
    of "propose": echo "Usage: rhizo decision propose <id> --title <title> [--summary <sum>]"
    of "approve": echo "Usage: rhizo decision approve <id> [--note <note>]"
    of "reject": echo "Usage: rhizo decision reject <id> [--reason <reason>]"
    of "verify": echo "Usage: rhizo decision verify <id>"
    of "get": echo "Usage: rhizo decision get <id> [--json]"
    of "list": echo "Usage: rhizo decision list"
    else:
      echo "Usage: rhizo decision <propose|approve|reject|verify|get|list> [args...]"
    return true

  of "audit":
    if subAction == "log":
      echo "Usage: rhizo audit log --action <name> --details <details> [--actor <actor>]"
    else:
      echo "Usage: rhizo audit <log|list> [args...]"
    return true

  of "time":
    if subAction == "advance":
      echo "Usage: rhizo time advance <seconds>"
    else:
      echo "Usage: rhizo time <advance|reset|get> [seconds]"
    return true

  of "remind", "reminder":
    case subAction
    of "add": echo "Usage: rhizo remind add <text> [--priority <prio>] [--cadence <sec>] [--ttl <sec>]"
    of "dismiss": echo "Usage: rhizo remind dismiss <id>"
    of "ack": echo "Usage: rhizo remind ack <id> [--agent <name>]"
    of "get": echo "Usage: rhizo remind get <id> [--json]"
    of "list": echo "Usage: rhizo remind list"
    of "tick": echo "Usage: rhizo remind tick"
    else:
      echo "Usage: rhizo remind <add|dismiss|ack|get|list|tick> [args...]"
    return true

  of "history", "log":
    echo "Usage: rhizo history [agent] [limit] [--json]"
    return true

  of "roadmap":
    echo "Usage: rhizo roadmap [--json]"
    return true

  of "migrate-keys":
    echo "Usage: rhizo migrate-keys"
    return true

  of "reroute":
    echo "Usage: rhizo reroute <from_agent> <to_agent> [--all|--unread] [--json]"
    return true

  of "version":
    echo "Usage: rhizo version"
    return true

  else:
    return false

proc printHelp*() =
  echo "Rhizo " & RhizoVersion & " - High Performance Inter-Assistant Redis Bus (Nim Native)"
  echo "Usage:"
  echo "  rhizo version"
  echo "  rhizo name [prefix] [--ttl <sec>] [--json]"
  echo "  rhizo open [name] [tags] [--listen/-l]"
  echo "  rhizo listen [name] [--timeout <sec>] [--force/-f] [--notify/-n] [--quiet/-q] [--agy-ear] (default timeout: 0 / infinite)"
  echo "  rhizo ear [name] [--quiet/-q]"
  echo "  rhizo send --to <agent> [--type task|query|reply|status] --subject <subj> --body <body> [--listen/-l]"
  echo "  rhizo reply --to <agent> --subject <subj> --body <body> [--reply-to <id>] [--listen/-l]"
  echo "  rhizo broadcast [--tags <tags>] --subject <subj> --body <body>"
  echo "  rhizo request --to <agent> --subject <subj> --body <body> [--timeout 30] [--raw]"
  echo "  rhizo scatter --targets <@tag|agents|*> --subject <subj> --body <body> [--quorum N] [--timeout 30] [--raw]"
  echo "  rhizo enqueue <queue_name> --subject <subj> --body <body>"
  echo "  rhizo enqueue --route <task_text> [--routes-file <file>] [--service-url <url>] [--model <model>] [--api-key <key>]"
  echo "  rhizo route <task_text> [--routes-file <file>] [--service-url <url>] [--model <model>] [--api-key <key>]"
  echo "  rhizo route <lint|check> [--routes-file <file>] [--check-service]"
  echo "  rhizo route init [--global] [--force]"
  echo "  rhizo route setup [--daemon]"
  echo "  rhizo work <queue_name> [--timeout <sec>] [--run-id <id>] (default timeout: 0 / infinite)"
  echo "  rhizo claim <queue_name> [--timeout <sec>] [--lease 120] [--run-id <id>] [--raw]"
  echo "  rhizo ack <queue_name> <task_id>"
  echo "  rhizo blackboard <set|get|append|snapshot|load|delete|clear> <room> [key] [value]"
  echo "  rhizo floor <request|yield|pass|status> <room> [args...]"
  echo "  rhizo cancel <run_id> [--reason <reason>] | check <run_id> | clear <run_id>"
  echo "  rhizo ballot <open|cast|tally|status> <ballot_id> [args...]"
  echo "  rhizo leader <acquire|renew|resign|status> <role> [args...]"
  echo "  rhizo workflow <define|next|resolve|fail|status|export|import> <flow_id> [args...]"
  echo "  rhizo pulse <add|list|remove|tick> [args...]"
  echo "  rhizo status <idle|busy|error> [activity_text] [name] [--listen/-l]"
  echo "  rhizo lock <lock_name> [ttl_sec] [--fencing] [--raw]"
  echo "  rhizo unlock <lock_name>"
  echo "  rhizo pub <channel> <message>"
  echo "  rhizo sub <channel> [timeout_sec]"
  echo "  rhizo who [-a|--all] [--json] [filter_tag]"
  echo "  rhizo probe <agent> [--json]"
  echo "  rhizo poke <agent> [--cmd <command>] [--force/-f] [--dry-run/-n] [--json] [-- <command...>]"
  echo "  rhizo title [name]"
  echo "  rhizo watchdog [check|reset] [agent] [--agent <name>] [--expect-listening] [--streak <N>] [--json]"
  echo "  rhizo sweep [--dry-run] [--raw]"
  echo "  rhizo tag <add|remove|set> <tags> [name]"
  echo "  rhizo reassign <worker> --project <project> --role <role> [--tags <tags>] [--queue <queue>]"
  echo "  rhizo check-inbox [name]"
  echo "  rhizo inbox [name] [count] [--limit N] [--peek|--no-drain] [--drain] [--json|--hook|--raw]"
  echo "  rhizo drain [count] [name] [--agent|-a|--name <id>] [--limit N] [--format json|hook|raw] [--hook]"
  echo "  rhizo ping [--json]"
  echo "  rhizo close [name]"
  echo "  rhizo reset [project] [--all/-a] [--json]"
  echo "  rhizo nuke [--json]"
  echo "  rhizo get-secret"
  echo "  rhizo config <show|get|path|init>"
  echo "  rhizo update [--check] [--apply] [--skip <pkg@ver>] [--disable] [--enable] [--json]"
  echo "  rhizo guide <install|uninstall|check> [path]"
  echo "  rhizo hook <codex-stop|install|agy-pre-invocation|agy-post-tool|agy-stop> [--codex|--claude|--opencode|--pi|--antigravity] [--global] [--local]"
  echo "  rhizo router [start|status|stop] [--daemon] [--harness <name>] [--stdout] [--json]"
  echo "  rhizo session <register|set|get|resolve|remove|list> [args...]"
  echo "  rhizo alias <set|get|list|del> [args...] (DEPRECATED: use capability tags)"
  echo ""
  echo "Global Options:"
  echo "  --version, -v         Print version and exit"
  echo "  --profile <name>      Select configuration profile from config file"
  echo "  --config <file>       Explicit configuration file path"
  echo "  --redis-url, --valkey-url, -u <url> Redis / Valkey connection endpoint"
  echo "  --prefix <pfx>        Key namespace prefix"
  echo "  --project <proj>      Project isolation group"
  echo "  --encrypt             Enable AES-256-CBC payload encryption"
  echo "  --cluster             Enable Redis Cluster hash tag compatibility"

# Main Entrypoint / CLI Router
proc main*(customArgs: seq[string] = @[], useCustomArgs: bool = false) =
  when not defined(inProcessTest):
    installSignalHandlers()
  randomize()
  let rawArgs = if useCustomArgs: customArgs else: commandLineParams()
  var cli: CliOverrides
  var positionalArgs: seq[string] = @[]

  var i = 0
  while i < rawArgs.len:
    let a = rawArgs[i]
    if a.startsWith("--profile="):
      cli.profile = a[10..^1]
    elif a == "--profile" and i + 1 < rawArgs.len:
      cli.profile = rawArgs[i+1]; inc i
    elif a.startsWith("--config="):
      cli.configFile = a[9..^1]
    elif a == "--config" and i + 1 < rawArgs.len:
      cli.configFile = rawArgs[i+1]; inc i
    elif a.startsWith("--redis-url="):
      cli.redisUrl = a[12..^1]
    elif a.startsWith("--valkey-url="):
      cli.redisUrl = a[13..^1]
    elif (a == "--redis-url" or a == "--valkey-url" or a == "-u") and i + 1 < rawArgs.len:
      cli.redisUrl = rawArgs[i+1]; inc i
    elif a.startsWith("-u="):
      cli.redisUrl = a[3..^1]
    elif a.startsWith("--prefix="):
      cli.prefix = a[9..^1]
    elif a == "--prefix" and i + 1 < rawArgs.len and not rawArgs[i+1].startsWith("-"):
      cli.prefix = rawArgs[i+1]; inc i
    elif a.startsWith("--project="):
      cli.project = a[10..^1]
    elif a == "--project":
      let isConfigInit = ("config" in rawArgs) and ("init" in rawArgs)
      if not isConfigInit and i + 1 < rawArgs.len and not rawArgs[i+1].startsWith("-"):
        cli.project = rawArgs[i+1]; inc i
      else:
        positionalArgs.add(a)
    elif a.startsWith("--agent-name="):
      cli.agentName = a[13..^1]
    elif a.startsWith("--agent-id="):
      cli.agentName = a[11..^1]
    elif (a in ["--agent-name", "--agent-id"]) and i + 1 < rawArgs.len and not rawArgs[i+1].startsWith("-"):
      cli.agentName = rawArgs[i+1]; inc i
    elif a.startsWith("--session-id="):
      cli.sessionId = a[13..^1]
    elif (a == "--session-id" or a == "-s") and i + 1 < rawArgs.len and not rawArgs[i+1].startsWith("-"):
      cli.sessionId = rawArgs[i+1]; inc i
    elif a.startsWith("--secret="):
      cli.secret = a[9..^1]
    elif a == "--secret" and i + 1 < rawArgs.len and not rawArgs[i+1].startsWith("-"):
      cli.secret = rawArgs[i+1]; inc i
    elif a.startsWith("--secret-file="):
      cli.secretFile = a[14..^1]
    elif a == "--secret-file" and i + 1 < rawArgs.len and not rawArgs[i+1].startsWith("-"):
      cli.secretFile = rawArgs[i+1]; inc i
    elif a == "--encrypt":
      cli.encrypt = some(true)
    elif a == "--no-encrypt":
      cli.encrypt = some(false)
    elif a == "--cluster":
      cli.cluster = some(true)
    elif a == "--no-cluster":
      cli.cluster = some(false)
    elif a.startsWith("--timeout="):
      cli.timeout = some(parseRequiredInt(a[10..^1], "--timeout"))
    elif a == "--timeout" and i + 1 < rawArgs.len:
      cli.timeout = some(parseRequiredInt(rawArgs[i+1], "--timeout"))
      inc i
    elif a in ["--force-steal", "--steal"]:
      cli.forceSteal = true
    elif a in ["--allow-drift", "--drift"]:
      cli.allowDrift = true
    elif a in ["--all-projects", "--global"]:
      cli.allProjects = true
    elif a in ["--global-lock"]:
      cli.globalLock = true
    elif a.startsWith("--cross-project="):
      cli.crossProject = a[16..^1]
    elif a == "--cross-project" and i + 1 < rawArgs.len:
      cli.crossProject = rawArgs[i+1]; inc i
    else:
      positionalArgs.add(a)
    inc i

  let cfg = resolveConfig(cli)
  var args = positionalArgs

  if "-v" in rawArgs or "--version" in rawArgs or (args.len > 0 and args[0].toLowerAscii == "version"):
    echo "rhizo " & RhizoVersion
    return

  if args.len == 0 or (args.len == 1 and args[0] in ["-h", "--help", "help"]):
    printHelp()
    return

  if args[0] in ["-h", "--help", "help"] and args.len > 1:
    let target = args[1].toLowerAscii
    if printSubcommandHelp(target, args[2..^1]):
      return

  let subcmd = args[0].toLowerAscii

  # Early intercept for subcommand help flags (--help, -h)
  if hasHelpFlag(args[1..^1]):
    if printSubcommandHelp(subcmd, args[1..^1]):
      return

  checkAutoSyncSessionRegistry(cfg)

  # Protocol Upgrade Notifications (Proactive Push & Interactive Pull Fallback)
  if not isMachineOutputContext(rawArgs):
    let caller = if subcmd in ["claim", "send", "reply", "inbox", "work", "task", "status", "open"]:
                   getActiveAgentName(cfg, fallbackDefault = false)
                 else: ""
    if caller.len > 0:
      try:
        discard checkAndEmitPullUpgradeRider(cfg, caller, RhizoVersion, rawArgs)
      except CatchableError:
        discard

    # Proactive push to other active agents in the cluster
    try:
      discard notifyClusterOfUpgrade(cfg, RhizoVersion, excludeAgent = caller)
    except CatchableError:
      discard
  case subcmd
  of "update":
    quit(doUpdateCommand(args[1..^1], RhizoVersion, "rhizo"))
  of "config":
    let action = if args.len > 1: args[1].toLowerAscii else: "show"
    case action
    of "show":
      var isJson = ("--json" in rawArgs) or ("-j" in rawArgs)
      for i, a in rawArgs:
        if a == "--format" and i + 1 < rawArgs.len and rawArgs[i+1].toLowerAscii == "json":
          isJson = true
        elif a.toLowerAscii.startsWith("--format=json"):
          isJson = true
      if isJson:
        echo formatConfigJson(cfg)
      else:
        echo formatConfigTable(cfg)
    of "get":
      if args.len < 3:
        stderr.writeLine("Usage: rhizo config get <key>")
        quit(1)
      let key = args[2].toLowerAscii.replace("-", "_")
      case key
      of "redis_url", "url": echo cfg.redisUrl
      of "prefix": echo cfg.prefix
      of "project": echo cfg.project
      of "agent_name", "agent": echo cfg.agentName
      of "secret": echo cfg.secret
      of "secret_file": echo cfg.secretFile
      of "encrypt": echo $cfg.encrypt
      of "cluster": echo $cfg.cluster
      of "heartbeat_ttl", "heartbeat": echo $cfg.heartbeatTtl
      of "message_ttl", "ttl": echo $cfg.messageTtl
      of "listen_timeout", "timeout": echo $cfg.listenTimeout
      of "check_persistence", "persistence": echo $cfg.checkPersistence
      of "profile": echo cfg.profile
      of "config_file", "config": echo cfg.activeConfigFile
      else:
        stderr.writeLine("Error: Unknown configuration key: " & key)
        quit(1)
    of "path", "paths":
      echo formatConfigPaths()
    of "redis-persistence", "persistence":
      var mode = "status"
      var i = 2
      while i < args.len:
        let a = args[i].toLowerAscii
        if a in ["--enable", "enable", "-e"]:
          mode = "enable"
        elif a in ["--disable-warning", "--disable", "disable", "disable-warning", "-d"]:
          mode = "disable"
        elif a in ["--status", "status", "-s"]:
          mode = "status"
        inc i

      case mode
      of "enable":
        var client: Redis = nil
        try:
          client = openRedisClient(cfg.redisUrl)
          defer: (try: client.close() except CatchableError: discard)
          client.configSet("appendonly", "yes")
          var rewriteMsg = ""
          try:
            client.socket.send("*2\r\n$6\r\nCONFIG\r\n$7\r\nREWRITE\r\n")
            rewriteMsg = client.socket.recvLine().strip()
          except CatchableError as e:
            rewriteMsg = "Error: " & e.msg

          if rewriteMsg.startsWith("+OK"):
            echo "[RHIZO] Append-only file (AOF) persistence enabled and configuration rewritten to redis.conf."
          else:
            echo "[RHIZO] Append-only file (AOF) persistence enabled for running Redis instance."
            if rewriteMsg.len > 0:
              echo "  (Note: CONFIG REWRITE response: '" & rewriteMsg & "'. If persistence across restarts is needed, ensure 'appendonly yes' is in your redis.conf)"
        except CatchableError as e:
          stderr.writeLine("Error enabling Redis persistence: " & e.msg)
          quit(1)

      of "disable":
        let usrConfigPath = getUserConfigPath()
        createDir(usrConfigPath.splitPath.head)
        var content = ""
        if fileExists(usrConfigPath):
          content = readFile(usrConfigPath)

        let toml = parseSimpleToml(content)
        if toml.hasKey("redis"):
          var lines = content.splitLines()
          var inRedis = false
          var foundKey = false
          var newLines: seq[string] = @[]
          for l in lines:
            let tr = l.strip()
            if tr.toLowerAscii == "[redis]":
              inRedis = true
              newLines.add(l)
            elif inRedis and tr.startsWith("[") and tr.endsWith("]"):
              if not foundKey:
                newLines.add("check_persistence = false")
                foundKey = true
              inRedis = false
              newLines.add(l)
            elif inRedis and (tr.toLowerAscii.startsWith("check_persistence") or tr.toLowerAscii.startsWith("rhizo_check_persistence")):
              newLines.add("check_persistence = false")
              foundKey = true
            else:
              newLines.add(l)
          if inRedis and not foundKey:
            newLines.add("check_persistence = false")
            foundKey = true
          content = newLines.join("\n")
        else:
          if content.len > 0 and not content.endsWith("\n"):
            content.add("\n")
          content.add("\n[redis]\ncheck_persistence = false\n")

        writeFile(usrConfigPath, content)
        secureFilePermissions(usrConfigPath)
        echo "[RHIZO] Disabled Redis persistence advisory check in " & usrConfigPath

      of "status":
        var client: Redis = nil
        var aofVal = "unknown"
        var saveVal = "unknown"
        try:
          client = openRedisClient(cfg.redisUrl)
          defer: (try: client.close() except CatchableError: discard)
          let aofRes = client.configGet("appendonly")
          if aofRes.len >= 2: aofVal = aofRes[1]
          elif aofRes.len == 1: aofVal = aofRes[0]

          let saveRes = client.configGet("save")
          if saveRes.len >= 2: saveVal = saveRes[1]
          elif saveRes.len == 1: saveVal = saveRes[0]
        except CatchableError as e:
          aofVal = "error (" & e.msg & ")"

        echo "Redis Persistence Status (" & cfg.redisUrl & "):"
        echo "  Append-Only File (AOF) : " & aofVal
        echo "  RDB Snapshotting       : " & (if saveVal.len > 0: saveVal else: "disabled")
        echo "  Orchestrator Advisory  : " & (if cfg.checkPersistence: "enabled" else: "disabled")
    of "init":
      var target = "workspace"
      var force = false
      var i = 2
      while i < args.len:
        let a = args[i]
        if a in ["-f", "--force"]:
          force = true
        elif a.toLowerAscii in ["--user", "-u", "user"]:
          target = "user"
        elif a.toLowerAscii in ["--project", "-p", "project", "--workspace", "-w", "workspace"]:
          target = "workspace"
        elif not a.startsWith("-"):
          target = a
        inc i
      let res = initConfigFile(target, force)
      if res.startsWith("Error:"):
        stderr.writeLine(res)
        quit(1)
      echo res
    else:
      stderr.writeLine("Unknown config action: " & action)
      stderr.writeLine("Usage: rhizo config <show|get|path|init|redis-persistence>")
      quit(1)

  of "name", "assign-name", "reserve-name":
    var prefix = ""
    var ttlSec = 600
    var isJson = ("--json" in rawArgs) or ("-j" in rawArgs)
    for idx, a in rawArgs:
      if a == "--format" and idx + 1 < rawArgs.len and rawArgs[idx+1].toLowerAscii == "json":
        isJson = true
      elif a.toLowerAscii.startsWith("--format=json"):
        isJson = true

    var i = 1
    while i < args.len:
      let a = args[i]
      if a in ["--json", "-j"]:
        isJson = true
      elif a.startsWith("--ttl="):
        ttlSec = parseRequiredInt(a[6..^1], "--ttl")
      elif a == "--ttl" and i + 1 < args.len:
        ttlSec = parseRequiredInt(args[i+1], "--ttl")
        inc i
      elif a.startsWith("--prefix="):
        prefix = a[9..^1]
      elif a == "--prefix" and i + 1 < args.len:
        prefix = args[i+1]
        inc i
      elif not a.startsWith("-"):
        if prefix.len == 0:
          prefix = a
      inc i

    let res = reserveUniqueName(cfg, prefix, ttlSec)
    if isJson:
      var j = %*{
        "name": res.name,
        "prefix": res.prefix,
        "codename": res.codename,
        "ttl": ttlSec,
        "held": true
      }
      echo $j
    else:
      echo res.name

  of "open", "register":
    var name = ""
    var tags = ""
    var role = ""
    var allowRoleId = false
    var rearmListen = false
    var listenTimeout = -1
    var forceSteal = false
    var sessionId = ""
    var lsAddr = ""
    var csrfToken = ""
    var projId = ""
    var harness = ""
    var caps: seq[string] = @[]
    var repoId = ""

    var i = 1
    while i < args.len:
      let a = args[i]
      if a in ["--force-steal", "--steal"]:
        forceSteal = true
      elif a in ["--listen", "-l"]:
        rearmListen = true
      elif a.startsWith("--listen="):
        rearmListen = true
        try: listenTimeout = parseInt(a[9..^1])
        except ValueError:
          stderr.writeLine("Error: Invalid integer for --listen: '" & a[9..^1] & "'")
          quit(1)
      elif a.startsWith("--listen-timeout="):
        rearmListen = true
        try: listenTimeout = parseInt(a[17..^1])
        except ValueError:
          stderr.writeLine("Error: Invalid integer for --listen-timeout: '" & a[17..^1] & "'")
          quit(1)
      elif (a == "--listen-timeout" or a == "-t") and i + 1 < args.len:
        rearmListen = true
        try: listenTimeout = parseInt(args[i+1])
        except ValueError:
          stderr.writeLine("Error: Invalid integer for --listen-timeout: '" & args[i+1] & "'")
          quit(1)
        inc i
      elif a.startsWith("--agent="): name = a[8..^1]
      elif (a in ["--agent", "--name", "--id", "--agent-id"]) and i + 1 < args.len: name = args[i+1]; inc i
      elif a.startsWith("--name="): name = a[7..^1]
      elif a.startsWith("--id="): name = a[5..^1]
      elif a.startsWith("--agent-id="): name = a[11..^1]
      elif a.startsWith("--role="): role = a[7..^1]
      elif a == "--role" and i + 1 < args.len: role = args[i+1]; inc i
      elif a == "--allow-role-id": allowRoleId = true
      elif a.startsWith("--tags="): tags = a[7..^1]
      elif a == "--tags" and i + 1 < args.len: tags = args[i+1]; inc i
      elif a.startsWith("--cap="): caps.add(a[6..^1])
      elif a == "--cap" and i + 1 < args.len: caps.add(args[i+1]); inc i
      elif a.startsWith("--repo-id="): repoId = a[10..^1]
      elif a == "--repo-id" and i + 1 < args.len: repoId = args[i+1]; inc i
      elif a.startsWith("--session="): sessionId = a[10..^1]
      elif a in ["--session", "--session-id", "--conv-id", "--conversation-id", "-s"] and i + 1 < args.len: sessionId = args[i+1]; inc i
      elif a.startsWith("--session-id="): sessionId = a[13..^1]
      elif a.startsWith("--conv-id="): sessionId = a[10..^1]
      elif a.startsWith("--conversation-id="): sessionId = a[18..^1]
      elif a.startsWith("--ls-address="): lsAddr = a[13..^1]
      elif a in ["--ls-address", "--address"] and i + 1 < args.len: lsAddr = args[i+1]; inc i
      elif a.startsWith("--address="): lsAddr = a[10..^1]
      elif a.startsWith("--csrf-token="): csrfToken = a[13..^1]
      elif a in ["--csrf-token", "--token"] and i + 1 < args.len: csrfToken = args[i+1]; inc i
      elif a.startsWith("--token="): csrfToken = a[8..^1]
      elif a.startsWith("--project-id="): projId = a[13..^1]
      elif a == "--project-id" and i + 1 < args.len: projId = args[i+1]; inc i
      elif a.startsWith("--harness="): harness = a[10..^1]
      elif a in ["--harness", "-H"] and i + 1 < args.len: harness = args[i+1]; inc i
      elif not a.startsWith("-"):
        if name.len == 0: name = a
        elif tags.len == 0: tags = a
      else:
        stderr.writeLine("Error: Unknown flag '" & a & "' for subcommand 'open'. Valid flags: --listen, -l, --listen-timeout, --force-steal, --agent, --name, --id, --agent-id, --role, --allow-role-id, --cap, --repo-id, --session, --session-id, --conv-id, --conversation-id, --ls-address, --address, --csrf-token, --token, --project-id, --harness, --tags")
        quit(2)
      inc i

    if lsAddr.len > 0: putEnv("ANTIGRAVITY_LS_ADDRESS", lsAddr)
    if csrfToken.len > 0: putEnv("ANTIGRAVITY_CSRF_TOKEN", csrfToken)
    if projId.len > 0: putEnv("ANTIGRAVITY_PROJECT_ID", projId)
    if sessionId.len > 0: putEnv("ANTIGRAVITY_CONVERSATION_ID", sessionId)
    var effectiveCfg = cfg
    if sessionId.len > 0: effectiveCfg.sessionId = sessionId
    doOpen(effectiveCfg, name, tags, rearmListen, listenTimeout, forceSteal, role, allowRoleId, caps, repoId)

  of "heartbeat":
    var explicitName = ""
    var isJson = ("--json" in rawArgs) or ("-j" in rawArgs)
    for idx, a in rawArgs:
      if a == "--format" and idx + 1 < rawArgs.len and rawArgs[idx+1].toLowerAscii == "json":
        isJson = true
      elif a.toLowerAscii.startsWith("--format=json"):
        isJson = true
    var i = 1
    while i < args.len:
      let a = args[i]
      if not a.startsWith("-") and explicitName.len == 0:
        explicitName = a
      inc i
    let res = doHeartbeat(cfg, explicitName)
    if isJson:
      echo res
    else:
      echo "Heartbeat renewed: " & res

  of "listen", "ear":
    if subcmd == "ear" and (("-a" in args) or ("--all" in args)):
      var isJson = ("--json" in rawArgs) or ("-j" in rawArgs)
      var daemon = ("--daemon" in rawArgs) or ("-d" in rawArgs) or ("-c" in rawArgs) or ("--continuous" in rawArgs)
      var stdoutMode = ("--stdout" in rawArgs)
      doRouter(cfg, "start", daemon, "antigravity", stdoutMode, isJson)
      quit(0)

    var explicitName = ""
    var timeout = cfg.listenTimeout
    var forceListen = false
    var forceBlocking = false
    var notify = false
    var quiet = false
    var continuous = false
    var rosterGuard = false
    var agyEar = (subcmd == "ear")
    var i = 1
    while i < args.len:
      let a = args[i]
      if a in ["--force", "-f"]:
        forceListen = true
      elif a in ["--blocking", "--foreground"]:
        forceBlocking = true
      elif a in ["--notify", "-n"]:
        notify = true
      elif a in ["--quiet", "-q", "--no-postamble"]:
        quiet = true
      elif a in ["--continuous", "--daemon", "-c"]:
        continuous = true
      elif a in ["--once"]:
        continuous = false
      elif a.startsWith("--timeout="):
        try: timeout = parseInt(a[10..^1]) except ValueError: discard
      elif a in ["--timeout", "-t"] and i + 1 < args.len:
        try: timeout = parseInt(args[i+1]) except ValueError: discard
        inc i
      elif a in ["--agy-ear", "--ear"]:
        agyEar = true
      elif a in ["--roster-guard", "-R"]:
        rosterGuard = true
      elif a.startsWith("--agent="): explicitName = a[8..^1]
      elif (a == "--agent" or a == "--name") and i + 1 < args.len: explicitName = args[i+1]; inc i
      elif a.startsWith("--name="): explicitName = a[7..^1]
      elif a in ["--all", "-a"]: discard
      elif a in ["--json", "-j"]: discard
      elif a == "--stdout": discard
      elif not a.startsWith("-"):
        try:
          timeout = parseInt(a)
        except ValueError:
          if explicitName == "": explicitName = sanitizeIdentifier(a)
      else:
        stderr.writeLine("Error: Unknown flag '" & a & "' for subcommand '" & subcmd & "'. Valid flags: --timeout, -t, --force, -f, --blocking, --foreground, --notify, -n, --quiet, -q, --continuous, -c, --once, --agy-ear, --roster-guard, -R, --agent, --name")
        quit(2)
      inc i

    var name = getActiveAgentName(cfg, explicitName, fallbackDefault = false)
    if name.len == 0:
      stderr.writeLine("Error: No agent name specified. Run 'rhizo open <name>', pass the agent name ('rhizo listen <name>'), or export RHIZO_AGENT_NAME=<name>.")
      stderr.writeLine("Note for AI assistants: In an unbootstrapped session, run 'rhizo name' to allocate a fresh unique identity, then 'rhizo open <name>'. Do NOT guess an existing identity from 'rhizo who' or static role files.")
      quit(1)
    else:
      name = ensureProjectScopedName(cfg, name)

    if not forceListen:
      let (alreadyListening, existingPid, existingHost, existingMode) = getActiveListenerInfo(cfg, name)
      if alreadyListening:
        if existingMode == "agy-ear" and not agyEar and not forceBlocking:
          echo "[rhizo-agy-ear] Continuous Antigravity Ear is already active for agent '" & name & "' (PID " & $existingPid & " on " & existingHost & "). Skipping manual re-arm."
          quit(0)
        elif existingMode in ["router", "agy-ear", "opencode-ear", "pi-ear"]:
          # Pass-through to doListen: if inbox is empty and router active, non-blocking fast-path will return.
          # If forceBlocking or message is pending, it claims or drains accordingly.
          discard
        else:
          stderr.writeLine("Error: Listener already active for agent '" & name & "' (PID " & $existingPid & " on " & existingHost & "). Refusing to start duplicate listener.")
          stderr.writeLine("CRITICAL GUARD FOR AI ASSISTANTS: If you are an AI assistant in a separate session/window, DO NOT kill PID " & $existingPid & " and DO NOT assume it is an orphaned process! That process is actively listening for messages for agent '" & name & "' in another session. You must allocate your own identity via 'rhizo name' + 'rhizo open <name>' or ask the operator which persona this window represents.")
          quit(1)

    doListen(cfg, name, timeout, notify, quiet, forceListen, continuous, rosterGuard, agyEar, forceBlocking)

  of "router":
    var action = "start"
    var daemon = false
    var harness = ""
    var stdoutMode = false
    var isJson = ("--json" in rawArgs) or ("-j" in rawArgs)
    for idx, a in rawArgs:
      if a == "--format" and idx + 1 < rawArgs.len and rawArgs[idx+1].toLowerAscii == "json":
        isJson = true
      elif a.toLowerAscii.startsWith("--format=json"):
        isJson = true

    var i = 1
    while i < args.len:
      let a = args[i]
      if a in ["start", "status", "stop"]:
        action = a.toLowerAscii
      elif a in ["--daemon", "-d", "-c", "--continuous"]:
        daemon = true
      elif a in ["--stdout"]:
        stdoutMode = true
      elif a.startsWith("--harness="):
        harness = a[10..^1]
      elif a in ["--harness", "-H"] and i + 1 < args.len:
        harness = args[i+1]
        inc i
      elif a in ["--json", "-j"]:
        isJson = true
      elif a in ["--quiet", "-q"]:
        discard
      elif not a.startsWith("-"):
        if a.toLowerAscii in ["start", "status", "stop"]:
          action = a.toLowerAscii
      else:
        stderr.writeLine("Error: Unknown flag '" & a & "' for subcommand 'router'. Valid flags: --daemon, -d, --stdout, --harness, -H, --json, -j, --quiet, -q")
        quit(2)
      inc i

    doRouter(cfg, action, daemon, harness, stdoutMode, isJson)

  of "send", "broadcast", "reply":
    let isBroadcast = (subcmd == "broadcast")
    let isReply = (subcmd == "reply")
    var toAgent = ""
    var msgType = if isReply: "reply" elif isBroadcast: "broadcast" else: "message"
    var fromAgent = ""
    var subject = ""
    var body = ""
    var tags: seq[string] = @[]
    var replyTo = ""
    var msgId = ""
    var customTs = ""
    var rearmListen = false
    var listenTimeout = -1
    var listenAgent = ""
    var urgency = "soon"
    var format = "text"
    var skipGate = false
    var setIdle = false
    var isComplete = false
    var explicitTaskId = ""

    var i = 1
    while i < args.len:
      let a = args[i]
      if a.startsWith("--to="): toAgent = a[5..^1]
      elif a.startsWith("--recipient="): toAgent = a[12..^1]
      elif a.startsWith("--target="): toAgent = a[9..^1]
      elif (a in ["--to", "--recipient", "--target"]) and i + 1 < args.len: toAgent = args[i+1]; inc i
      elif a.startsWith("--type="): msgType = a[7..^1]
      elif a == "--type" and i + 1 < args.len: msgType = args[i+1]; inc i
      elif a.startsWith("--from="): fromAgent = a[7..^1]
      elif a.startsWith("--sender="): fromAgent = a[9..^1]
      elif a.startsWith("--agent="): fromAgent = a[8..^1]
      elif (a in ["--from", "--sender", "--agent"]) and i + 1 < args.len: fromAgent = args[i+1]; inc i
      elif a.startsWith("--subject="): subject = a[10..^1]
      elif a.startsWith("--title="): subject = a[8..^1]
      elif a.startsWith("-s="): subject = a[3..^1]
      elif (a in ["--subject", "--title", "-s"]) and i + 1 < args.len: subject = args[i+1]; inc i
      elif a.startsWith("--body="): body = resolveVal(a[7..^1])
      elif a.startsWith("--message="): body = resolveVal(a[10..^1])
      elif a.startsWith("--text="): body = resolveVal(a[7..^1])
      elif a.startsWith("-m="): body = resolveVal(a[3..^1])
      elif (a in ["--body", "--message", "--text", "-m"]) and i + 1 < args.len: body = resolveVal(args[i+1]); inc i
      elif a in ["--idle", "-d"]: setIdle = true
      elif a in ["--complete", "-c"]: isComplete = true
      elif a.startsWith("--status="):
        let stVal = a[9..^1].toLowerAscii
        if stVal in ["complete", "completed", "done"]: isComplete = true
      elif a == "--status" and i + 1 < args.len:
        let stVal = args[i+1].toLowerAscii
        if stVal in ["complete", "completed", "done"]: isComplete = true
        inc i
      elif a.startsWith("--task-id="):
        explicitTaskId = a[10..^1]
        msgType = "task"
      elif a == "--task-id" and i + 1 < args.len:
        explicitTaskId = args[i+1]
        msgType = "task"
        inc i
      elif a.startsWith("--task="):
        let val = a[7..^1]
        if val in ["", "1", "true"]: msgType = "task"
        else: explicitTaskId = val; msgType = "task"
      elif a == "--task":
        if i + 1 < args.len and not args[i+1].startsWith("-"):
          explicitTaskId = args[i+1]
          inc i
        msgType = "task"
      elif a in ["--immediate", "-i"]: urgency = "immediate"
      elif a == "--soon": urgency = "soon"
      elif a == "--json": format = "json"
      elif a == "--raw": format = "raw"
      elif a == "--skip-gate": skipGate = true
      elif a.startsWith("--urgency="): urgency = a[10..^1]
      elif a == "--urgency" and i + 1 < args.len: urgency = args[i+1]; inc i
      elif a.startsWith("--delivery="): urgency = a[11..^1]
      elif a == "--delivery" and i + 1 < args.len: urgency = args[i+1]; inc i
      elif a.startsWith("--tags="):
        for t in a[7..^1].split(','):
          if t.strip().len > 0: tags.add(t.strip())
      elif a == "--tags" and i + 1 < args.len:
        for t in args[i+1].split(','):
          if t.strip().len > 0: tags.add(t.strip())
        inc i
      elif a.startsWith("--reply-to="): replyTo = a[11..^1]
      elif a.startsWith("--reply_to="): replyTo = a[11..^1]
      elif (a == "--reply-to" or a == "--reply_to") and i + 1 < args.len: replyTo = args[i+1]; inc i
      elif a.startsWith("--id="): msgId = a[5..^1]
      elif a == "--id" and i + 1 < args.len: msgId = args[i+1]; inc i
      elif a.startsWith("--timestamp="): customTs = a[12..^1]
      elif a == "--timestamp" and i + 1 < args.len: customTs = args[i+1]; inc i
      elif a.startsWith("--listen-agent="):
        rearmListen = true
        listenAgent = sanitizeIdentifier(a[15..^1])
      elif a == "--listen-agent" and i + 1 < args.len:
        rearmListen = true
        listenAgent = sanitizeIdentifier(args[i+1]); inc i
      elif a.startsWith("--listen="):
        rearmListen = true
        let val = a[9..^1]
        try:
          listenTimeout = parseInt(val)
        except ValueError:
          listenAgent = sanitizeIdentifier(val)
      elif a in ["--listen", "-l"]:
        rearmListen = true
      elif a.startsWith("--listen-timeout="):
        rearmListen = true
        listenTimeout = parseRequiredInt(a[17..^1], "--listen-timeout")
      elif a == "--listen-timeout" and i + 1 < args.len:
        rearmListen = true
        listenTimeout = parseRequiredInt(args[i+1], "--listen-timeout")
        inc i
      elif not a.startsWith("-"):
        # Positional arguments fallback: <to> <subject> <body>
        if toAgent == "": toAgent = a
        elif subject == "": subject = a
        elif body == "": body = a
      else:
        stderr.writeLine("Error: Unknown flag '" & a & "' for subcommand '" & subcmd & "'. Valid flags: --to, --recipient, --target, --from, --sender, --agent, --subject, --title, -s, --body, --message, --text, -m, --type, --listen, -l, --listen-timeout, --idle, -d, --complete, -c, --immediate, -i, --soon, --json, --raw, --tags, --reply-to, --task-id")
        quit(2)
      inc i

    # Identity resolution for sender: strictly process-bound, no silent cross-agent current_agent leakage (GVR-008)
    if fromAgent.len == 0:
      fromAgent = getActiveAgentName(cfg, fromAgent, fallbackDefault = false, sessionId = "", allowGlobalFallback = false)
    if fromAgent.len == 0:
      if fileExists(".vine.json"):
        try:
          let vj = parseJson(readFile(".vine.json"))
          let w = vj.getOrDefault("worker").getStr(vj.getOrDefault("agent").getStr(""))
          if w.len > 0: fromAgent = w
        except CatchableError: discard
    if fromAgent.len == 0:
      stderr.writeLine("Error: Cannot determine sender identity. Pass '--from <agent>' or export 'RHIZO_AGENT_NAME=<agent>'.")
      quit(1)

    if isBroadcast and toAgent == "":
      if tags.len > 0:
        if "*" in tags or "@all" in tags:
          toAgent = if cfg.allProjects: "*" else: "@" & cfg.project
        else:
          toAgent = "@" & tags.join(",")
      else:
        toAgent = if cfg.allProjects: "*" else: "@" & cfg.project

    if (not isBroadcast and toAgent.len == 0) or subject.len == 0 or body.len == 0:
      if not isBroadcast and toAgent.len == 0:
        stderr.writeLine("Error: Missing required argument '--to <recipient>'.")
        if isReply:
          stderr.writeLine("Usage: rhizo reply --to <recipient> --subject <subj> --body <body> [--reply-to <id>] [--idle/-d] [--listen/-l] [--immediate|--soon] [--skip-gate]")
        else:
          stderr.writeLine("Usage: rhizo send --to <recipient> --subject <subj> --body <body> [--idle/-d] [--listen/-l] [--immediate|--soon] [--skip-gate]")
      else:
        stderr.writeLine("Error: Missing required arguments. --subject and --body are required.")
        if isReply:
          stderr.writeLine("Usage: rhizo reply --to <recipient> --subject <subj> --body <body> [--reply-to <id>] [--idle/-d] [--listen/-l] [--immediate|--soon] [--skip-gate]")
        elif not isBroadcast:
          stderr.writeLine("Usage: rhizo send --to <recipient> --subject <subj> --body <body> [--idle/-d] [--listen/-l] [--immediate|--soon] [--skip-gate]")
        else:
          stderr.writeLine("Usage: rhizo broadcast [--tags <tags>] --subject <subj> --body <body> [--immediate|--soon]")
      quit(1)

    if not isBroadcast and toAgent.len > 0 and not toAgent.startsWith("@") and toAgent != "*" and toAgent.toLowerAscii notin ["orchestrator", "lead"]:
      toAgent = ensureProjectScopedName(cfg, toAgent)
    if listenAgent.len > 0:
      listenAgent = ensureProjectScopedName(cfg, listenAgent)

    if isReply:
      discard doReply(cfg, toAgent, fromAgent, subject, body, tags, replyTo, msgId, customTs, rearmListen, listenTimeout, urgency, format, listenAgent, skipGate, idle = setIdle, complete = isComplete, taskId = explicitTaskId)
    else:
      if subcmd == "send" and (isComplete or msgType == "complete") and not skipGate:
        let (passed, _, err) = checkVineGateInterlock(taskId = explicitTaskId, worker = fromAgent, cfg = cfg, subject = subject)
        if not passed:
          stderr.writeLine(err)
          quit(1)
      discard doSend(cfg, toAgent, msgType, fromAgent, subject, body, tags, replyTo, msgId, isBroadcast, customTs, echoResult = true, rearmListen = rearmListen, listenTimeoutSec = listenTimeout, urgency = urgency, format = format, listenAgent = listenAgent, idle = setIdle, complete = isComplete, taskId = explicitTaskId)

  of "who":
    var filterTag = cfg.project
    var jsonOutput = false
    var showAll = cfg.allProjects

    var i = 1
    while i < args.len:
      let a = args[i]
      if a in ["-a", "--all", "*", "@all", "--all-projects", "--global"]:
        showAll = true
      elif a in ["--json", "-j"]:
        jsonOutput = true
      elif not a.startsWith("-"):
        filterTag = a
      else:
        stderr.writeLine("Error: Unknown flag '" & a & "' for subcommand 'who'. Valid flags: -a, --all, --json, -j")
        quit(2)
      inc i

    if showAll:
      filterTag = "*"
    echo doDirectory(cfg, filterTag, jsonOutput)
    if not jsonOutput:
      let rider = getUpdatePromptRider(RhizoVersion, "rhizo")
      if rider.len > 0:
        echo ""
        echo rider

  of "tag":
    if args.len < 3:
      stderr.writeLine("Error: Missing arguments for tag command.")
      stderr.writeLine("Usage: rhizo tag <add|remove|set> <tags> [name]")
      quit(1)
    let action = args[1].toLowerAscii
    if action notin ["add", "remove", "set"]:
      stderr.writeLine("Error: Invalid tag action '" & args[1] & "'. Expected add, remove, or set.")
      stderr.writeLine("Usage: rhizo tag <add|remove|set> <tags> [name]")
      quit(1)
    let tags = args[2]
    let explicitName = if args.len > 3: args[3] else: ""
    let name = getActiveAgentName(cfg, explicitName, fallbackDefault = false)
    if name.len == 0:
      stderr.writeLine("Error: No agent name specified. Run 'rhizo open <name>', pass the agent name, or export RHIZO_AGENT_NAME=<name>.")
      quit(1)
    echo doTag(cfg, name, action, tags)

  of "check-inbox":
    var explicitName = ""
    var forceSteal = false
    var i = 1
    while i < args.len:
      let a = args[i]
      if a in ["--force-steal", "--steal"]: forceSteal = true
      elif not a.startsWith("-") and explicitName.len == 0: explicitName = a
      inc i
    let name = getActiveAgentName(cfg, explicitName, fallbackDefault = false)
    if name.len == 0:
      stderr.writeLine("Error: No agent name specified. Run 'rhizo open <name>', pass the agent name, or export RHIZO_AGENT_NAME=<name>.")
      quit(1)
    let count = doCheckInbox(cfg, name, forceSteal)
    echo count
    if count > 0:
      quit(0)
    else:
      quit(1)

  of "drain", "inbox":
    var count = 50
    var explicitName = ""
    var format = "json"
    var forceSteal = false
    var peek = false
    var positionalIdx = 0
    var i = 1
    while i < args.len:
      let a = args[i]
      if a in ["--force-steal", "--steal"]:
        forceSteal = true
      elif a in ["--peek", "--no-drain"]:
        peek = true
      elif a == "--drain":
        peek = false
      elif a.startsWith("--format="):
        format = a[9..^1].toLowerAscii
      elif a == "--format" and i + 1 < args.len:
        format = args[i+1].toLowerAscii
        inc i
      elif a in ["--hook", "-H"]:
        format = "hook"
      elif a in ["--json", "-j"]:
        format = "json"
      elif a == "--raw":
        format = "raw"
      elif a.startsWith("--agent="):
        explicitName = a[8..^1]
      elif (a == "--agent" or a == "-a") and i + 1 < args.len:
        explicitName = args[i+1]
        inc i
      elif a.startsWith("--name="):
        explicitName = a[7..^1]
      elif a == "--name" and i + 1 < args.len:
        explicitName = args[i+1]
        inc i
      elif a.startsWith("--count="):
        count = parseRequiredInt(a[8..^1], "--count")
      elif (a == "--count" or a == "-c") and i + 1 < args.len:
        count = parseRequiredInt(args[i+1], "--count")
        inc i
      elif a.startsWith("--limit="):
        count = parseRequiredInt(a[8..^1], "--limit")
      elif (a == "--limit" or a == "-l") and i + 1 < args.len:
        count = parseRequiredInt(args[i+1], "--limit")
        inc i
      elif not a.startsWith("-"):
        inc positionalIdx
        if positionalIdx == 1:
          try:
            count = parseInt(a)
          except ValueError:
            if subcmd == "inbox":
              explicitName = a.toLowerAscii
            else:
              var isKnownAgent = false
              try:
                var client = connectRedis(cfg.redisUrl)
                defer: (try: client.close() except CatchableError: discard)
                if client.sIsMember(cfg.prefix & "active_agents", a.toLowerAscii) == 1 or client.exists(cfg.prefix & "agent:" & a.toLowerAscii) or client.exists(cfg.prefix & "inbox:" & a.toLowerAscii):
                  isKnownAgent = true
              except CatchableError:
                discard
              if isKnownAgent:
                explicitName = a.toLowerAscii
              else:
                stderr.writeLine("Error: Invalid count '" & a & "' for drain command. Expected an integer.")
                stderr.writeLine("Usage: rhizo drain [count] [name] [--agent|-a|--name <id>]")
                quit(1)
        elif positionalIdx == 2:
          if explicitName.len == 0:
            explicitName = a.toLowerAscii
          else:
            try:
              count = parseInt(a)
            except ValueError:
              stderr.writeLine("Error: Invalid count '" & a & "' for " & subcmd & " command. Expected an integer.")
              stderr.writeLine("Usage: rhizo " & subcmd & " [name] [count] [--agent|-a|--name <id>]")
              quit(1)
      else:
        stderr.writeLine("Error: Unknown flag '" & a & "' for subcommand '" & subcmd & "'. Valid flags: --limit, -l, --count, -c, --agent, -a, --name, --json, -j, --raw, --hook, -H, --peek, --no-drain, --drain, --force-steal")
        quit(2)
      inc i

    let name = getActiveAgentName(cfg, explicitName, fallbackDefault = false)
    if name.len == 0:
      stderr.writeLine("Error: No agent name specified. Run 'rhizo open <name>', pass the agent name, or export RHIZO_AGENT_NAME=<name>.")
      quit(1)
    let output = doDrain(cfg, name, count, format, forceSteal, peek)
    if format == "hook" and output.len == 0:
      discard
    else:
      echo output

  of "close", "unregister":
    var explicitName = ""
    var i = 1
    while i < args.len:
      let a = args[i]
      if a.startsWith("--agent="): explicitName = a[8..^1]
      elif (a == "--agent" or a == "--name") and i + 1 < args.len: explicitName = args[i+1]; inc i
      elif a.startsWith("--name="): explicitName = a[7..^1]
      elif not a.startsWith("-"):
        if explicitName.len == 0: explicitName = a
      else:
        stderr.writeLine("Error: Unknown flag '" & a & "' for subcommand 'close'. Valid flags: --agent, --name")
        quit(2)
      inc i

    let name = getActiveAgentName(cfg, explicitName, fallbackDefault = false)
    if name.len == 0 or name == "agent" or name == cfg.project & "-agent":
      stderr.writeLine("Error: No agent name specified. Run 'rhizo open <name>', pass the agent name ('rhizo close <name>'), or export RHIZO_AGENT_NAME=<name>.")
      quit(1)

    let sid = if cfg.sessionId.len > 0: cfg.sessionId else: getEnv("RHIZO_SESSION_ID", "")
    if sid.len > 0:
      removeLocalSessionMapping(sid)
      removeRedisSessionMapping(cfg, sid, name)
    echo doUnregister(cfg, name)

  of "nuke":
    var isJson = ("--json" in rawArgs) or ("-j" in rawArgs)
    for idx, a in rawArgs:
      if a == "--format" and idx + 1 < rawArgs.len and rawArgs[idx+1].toLowerAscii == "json":
        isJson = true
      elif a.toLowerAscii.startsWith("--format=json"):
        isJson = true
    echo doNuke(cfg, isJson)

  of "reset":
    var targetProject = ""
    var forceAll = ("--all" in rawArgs) or ("-a" in rawArgs)
    var isJson = ("--json" in rawArgs) or ("-j" in rawArgs)
    for idx, a in rawArgs:
      if a == "--format" and idx + 1 < rawArgs.len and rawArgs[idx+1].toLowerAscii == "json":
        isJson = true
      elif a.toLowerAscii.startsWith("--format=json"):
        isJson = true

    var i = 1
    while i < args.len:
      let a = args[i]
      if a in ["--all", "-a"]:
        forceAll = true
      elif a in ["--json", "-j"]:
        isJson = true
      elif not a.startsWith("-"):
        if targetProject.len == 0:
          targetProject = a
      inc i
    echo doReset(cfg, targetProject, forceAll, isJson)

  of "roadmap":
    var passArgs: seq[string] = @[]
    for a in rawArgs[1..^1]: passArgs.add(quoteShell(a))
    var gOut = ""
    var gCode = 1
    try:
      let (outp, code) = execCmdEx("garden roadmap " & passArgs.join(" "))
      gOut = outp
      gCode = code
    except CatchableError:
      gCode = 1
    if gCode == 0:
      echo gOut.strip()
      quit(0)
    let res = doTask(cfg, "list", [])
    if ("--json" in rawArgs) or ("-j" in rawArgs):
      echo res
    else:
      echo formatTasksTable(res)
    quit(0)

  of "ping":
    var isJson = ("--json" in rawArgs) or ("-j" in rawArgs)
    for idx, a in rawArgs:
      if a == "--format" and idx + 1 < rawArgs.len and rawArgs[idx+1].toLowerAscii == "json":
        isJson = true
      elif a.toLowerAscii.startsWith("--format=json"):
        isJson = true
    let t0 = epochTime()
    var client: Redis
    try:
      client = openRedisClient(cfg.redisUrl)
    except CatchableError as e:
      if isJson:
        var j = %*{
          "status": "error",
          "error": "Could not connect to Redis: " & e.msg,
          "redis_url": cfg.redisUrl
        }
        echo $j
      else:
        stderr.writeLine("Redis error: Could not connect to Redis: " & e.msg)
      quit(1)
    defer: (try: client.close() except CatchableError: discard)

    try:
      let reply = client.ping()
      let latencyMs = ((epochTime() - t0) * 1000)
      if isJson:
        var j = %*{
          "status": "ok",
          "reply": $reply,
          "latency_ms": latencyMs.formatFloat(ffDecimal, 2),
          "redis_url": cfg.redisUrl
        }
        echo $j
      else:
        echo $reply
        let rider = getUpdatePromptRider(RhizoVersion, "rhizo")
        if rider.len > 0:
          echo ""
          echo rider
    except CatchableError as e:
      if isJson:
        var j = %*{
          "status": "error",
          "error": e.msg,
          "redis_url": cfg.redisUrl
        }
        echo $j
      else:
        stderr.writeLine("Redis error: " & e.msg)
      quit(1)

  of "session":
    if args.len < 2:
      stderr.writeLine("Usage: rhizo session <register|set|get|resolve|remove|list> [args...]")
      stderr.writeLine("  rhizo session register <agent_id> [--role <role>] [--session <id>] [--harness <name>] [--allow-role-id] [--force] [--json]")
      stderr.writeLine("  rhizo session set <prefix:session_id> <agent_id>")
      stderr.writeLine("  rhizo session get <session_key|agent_id> [--thread-id] [--json]")
      stderr.writeLine("  rhizo session resolve <agent_id|session_key> [--json]")
      stderr.writeLine("  rhizo session remove <prefix:session_id>")
      stderr.writeLine("  rhizo session list [--json]")
      quit(1)

    let action = args[1].toLowerAscii
    case action
    of "register":
      var agent = ""
      var sessionId = ""
      var harness = ""
      var force = false
      var role = ""
      var allowRoleId = false
      var asJson = ("--json" in rawArgs) or ("-j" in rawArgs)
      for idx, a in rawArgs:
        if a == "--format" and idx + 1 < rawArgs.len and rawArgs[idx+1].toLowerAscii == "json":
          asJson = true
        elif a.toLowerAscii.startsWith("--format=json"):
          asJson = true

      var lsAddr = ""
      var csrfToken = ""
      var projId = ""

      var i = 2
      while i < args.len:
        let a = args[i]
        if a.startsWith("--session="): sessionId = a[10..^1]
        elif a in ["--session", "--session-id", "--conv-id", "--conversation-id", "-s"] and i + 1 < args.len: sessionId = args[i+1]; inc i
        elif a.startsWith("--session-id="): sessionId = a[13..^1]
        elif a.startsWith("--conv-id="): sessionId = a[10..^1]
        elif a.startsWith("--conversation-id="): sessionId = a[18..^1]
        elif a.startsWith("--harness="): harness = a[10..^1]
        elif a in ["--harness", "-H"] and i + 1 < args.len: harness = args[i+1]; inc i
        elif a in ["--force", "-f"]: force = true
        elif a in ["--json", "-j"]: asJson = true
        elif a.startsWith("--agent="): agent = a[8..^1]
        elif (a in ["--agent", "--name", "--id", "--agent-id"]) and i + 1 < args.len: agent = args[i+1]; inc i
        elif a.startsWith("--name="): agent = a[7..^1]
        elif a.startsWith("--id="): agent = a[5..^1]
        elif a.startsWith("--agent-id="): agent = a[11..^1]
        elif a.startsWith("--role="): role = a[7..^1]
        elif a == "--role" and i + 1 < args.len: role = args[i+1]; inc i
        elif a == "--allow-role-id": allowRoleId = true
        elif a.startsWith("--ls-address="): lsAddr = a[13..^1]
        elif a in ["--ls-address", "--address"] and i + 1 < args.len: lsAddr = args[i+1]; inc i
        elif a.startsWith("--address="): lsAddr = a[10..^1]
        elif a.startsWith("--csrf-token="): csrfToken = a[13..^1]
        elif a in ["--csrf-token", "--token"] and i + 1 < args.len: csrfToken = args[i+1]; inc i
        elif a.startsWith("--token="): csrfToken = a[8..^1]
        elif a.startsWith("--project-id="): projId = a[13..^1]
        elif a == "--project-id" and i + 1 < args.len: projId = args[i+1]; inc i
        elif not a.startsWith("-") and agent.len == 0:
          agent = a
        else:
          stderr.writeLine("Error: Unknown flag '" & a & "' for 'rhizo session register'. Valid flags: --session, --session-id, --conv-id, --conversation-id, --harness, -H, --force, -f, --json, -j, --agent, --name, --id, --agent-id, --role, --allow-role-id, --ls-address, --address, --csrf-token, --token, --project-id")
          quit(2)
        inc i

      let effectiveAllowRole = allowRoleId or (getEnv("RHIZO_ALLOW_ROLE_IDS", "") in ["1", "true", "yes"])
      if not effectiveAllowRole:
        let checkCandidate = if agent.len > 0: agent else: getActiveAgentName(cfg, fallbackDefault = false)
        if isRoleNameNotUniqueId(checkCandidate):
          stderr.writeLine("Error: ERR_ROLE_AS_ID: '" & checkCandidate & "' is a role name, not a unique agent_id! Allocate a unique listener ID via 'rhizo name <project>' (e.g. '<project>-sequoia') and pass the role via --role <role> or --tags.")
          quit(1)

      if agent.len == 0:
        agent = getActiveAgentName(cfg, fallbackDefault = false)
      if agent.len == 0 or agent == "agent" or agent == cfg.project & "-agent":
        stderr.writeLine("Error: 'rhizo session register' requires <agent_id> or active session. Pass '<agent_id>' or --id <id>.")
        quit(1)

      if not effectiveAllowRole and isRoleNameNotUniqueId(agent):
        stderr.writeLine("Error: ERR_ROLE_AS_ID: '" & agent & "' is a role name, not a unique agent_id! Allocate a unique listener ID via 'rhizo name <project>' (e.g. '<project>-sequoia') and pass the role via --role <role> or --tags.")
        quit(1)

      if lsAddr.len > 0: putEnv("ANTIGRAVITY_LS_ADDRESS", lsAddr)
      if csrfToken.len > 0: putEnv("ANTIGRAVITY_CSRF_TOKEN", csrfToken)
      if projId.len > 0: putEnv("ANTIGRAVITY_PROJECT_ID", projId)

      # Resolve session ID from environment if not passed explicitly
      if sessionId.len == 0:
        if getEnv("ANTIGRAVITY_CONVERSATION_ID", "").strip().len > 0:
          sessionId = getEnv("ANTIGRAVITY_CONVERSATION_ID", "").strip()
        elif getEnv("OPENCODE_SESSION_ID", "").strip().len > 0:
          sessionId = getEnv("OPENCODE_SESSION_ID", "").strip()
        elif getEnv("PI_SESSION_ID", "").strip().len > 0:
          sessionId = getEnv("PI_SESSION_ID", "").strip()
        elif getEnv("CODEX_SESSION_ID", "").strip().len > 0:
          sessionId = getEnv("CODEX_SESSION_ID", "").strip()
        elif getEnv("RHIZO_SESSION_ID", "").strip().len > 0:
          sessionId = getEnv("RHIZO_SESSION_ID", "").strip()

      if sessionId.len == 0:
        let cleanAg = if agent.startsWith(cfg.project & "-"): agent.substr(cfg.project.len + 1) else: agent
        stderr.writeLine("Error: Cannot register session for @" & cleanAg & ": no session/conversation ID found in environment or --session <id> flag.")
        quit(1)

      agent = ensureProjectScopedName(cfg, agent)
      if not effectiveAllowRole and isRoleNameNotUniqueId(agent):
        stderr.writeLine("Error: ERR_ROLE_AS_ID: '" & agent & "' is a role name, not a unique agent_id! Allocate a unique listener ID via 'rhizo name <project>' (e.g. '<project>-sequoia') and pass the role via --role <role> or --tags.")
        quit(1)

      if harness == "antigravity" and sessionId.len > 0:
        putEnv("ANTIGRAVITY_CONVERSATION_ID", sessionId)

      let ok = syncSessionRegistry(nil, cfg, agent, sessionId, harness, explicitBind = true)
      if ok and (harness == "antigravity" or getEnv("ANTIGRAVITY_CONVERSATION_ID", "").len > 0 or getEnv("ANTIGRAVITY_LS_ADDRESS", "").len > 0):
        discard ensureAgyEarAlive(cfg, agent)
      if role.len > 0:
        try:
          var rClient = connectRedis(cfg.redisUrl)
          defer: (try: rClient.close() except CatchableError: discard)
          discard rClient.hSet(cfg.prefix & "agent:" & agent, "role", role)
          let currentTags = rClient.hGet(cfg.prefix & "agent:" & agent, "tags")
          var tagList = if currentTags != redisNil and currentTags.len > 0: currentTags.split(',') else: @[]
          var found = false
          for t in tagList:
            if t.strip.toLowerAscii == role.toLowerAscii: found = true; break
          if not found:
            tagList.add(role)
            discard rClient.hSet(cfg.prefix & "agent:" & agent, "tags", tagList.join(","))
        except CatchableError:
          discard

      if asJson:
        var outObj = newJObject()
        outObj["status"] = %(if ok: "ok" else: "error")
        outObj["agent"] = %agent
        if role.len > 0: outObj["role"] = %role
        if sessionId.len > 0: outObj["session_id"] = %sessionId
        if harness.len > 0: outObj["harness"] = %harness
        echo $outObj
      else:
        if ok:
          echo "OK [session] registered agent '" & agent & "'"
        else:
          stderr.writeLine("Error: Failed to register session for agent '" & agent & "'")
          quit(1)

    of "set":
      if args.len < 4:
        stderr.writeLine("Error: 'rhizo session set' requires <session_key> and <agent_name>")
        stderr.writeLine("Example: rhizo session set opencode:ses_123 worker-agent")
        quit(1)
      let key = args[2]
      let agent = args[3]
      saveLocalSessionMapping(key, agent, cfg.project, getCurrentDir())
      setRedisSessionMapping(cfg, key, agent, cfg.project, getCurrentDir())
      echo "OK [session] " & key & " -> " & agent

    of "get", "resolve":
      if args.len < 3:
        stderr.writeLine("Error: 'rhizo session " & action & "' requires <session_key_or_agent_name>")
        quit(1)
      let asJson = ("--json" in args) or ("-j" in args)
      let needThreadId = "--thread-id" in args
      var targetId = ""
      for idx in 2..<args.len:
        let a = args[idx]
        if a in ["--json", "-j", "--thread-id", "--harness", "--model", "--cwd", "--strand", "--account"]:
          discard
        elif not a.startsWith("-"):
          if targetId.len == 0: targetId = a
        else:
          stderr.writeLine("Error: Unknown flag '" & a & "' for 'rhizo session " & action & "'. Valid flags: --thread-id, --json, -j")
          quit(2)
      if targetId.len == 0:
        stderr.writeLine("Error: Missing session key or agent name")
        quit(1)

      let sess = resolveAgentSession(cfg, targetId)
      if sess.sessionKey.len == 0 and sess.agent.len == 0:
        stderr.writeLine("Error: Session not found for identifier: " & targetId)
        quit(1)

      let isLocalAgent = block:
        if sess.agent.len == 0: true
        else:
          try:
            var c = openRedisClient(cfg.redisUrl)
            defer: (try: c.close() except CatchableError: discard)
            isAgentLocalMachine(cfg, c, sess.agent)
          except CatchableError:
            true
      if needThreadId:
        if sess.threadId.len > 0:
          echo sess.threadId
        else:
          stderr.writeLine("Error: No thread ID available for session '" & sess.sessionKey & "' (harness: " & sess.harness & ")")
          quit(1)
      elif asJson:
        var outObj = newJObject()
        outObj["session_key"] = %sess.sessionKey
        outObj["agent"] = %sess.agent
        outObj["harness"] = %sess.harness
        outObj["thread_id"] = %sess.threadId
        if sess.project.len > 0:
          outObj["project"] = %sess.project
        let isCodex = sess.harness == "codex" and sess.threadId.len > 0 and isLocalAgent
        outObj["native_wakeup_required"] = %isCodex
        if isCodex:
          outObj["wake_trigger"] = %"RHIZO_WAKE"
          var toolCall = newJObject()
          toolCall["tool"] = %"send_message_to_thread"
          var p = newJObject()
          p["thread_id"] = %sess.threadId
          p["message"] = %"RHIZO_WAKE"
          toolCall["parameters"] = p
          outObj["wake_tool_call"] = toolCall
        echo $outObj
      else:
        if action == "resolve":
          echo "Session Resolution:"
          echo "- Agent           : " & (if sess.agent.len > 0: sess.agent else: "(none)")
          echo "- Session Key     : " & (if sess.sessionKey.len > 0: sess.sessionKey else: "(none)")
          echo "- Harness         : " & (if sess.harness.len > 0: sess.harness else: "unknown")
          if sess.threadId.len > 0:
            echo "- Thread ID       : " & sess.threadId
          if sess.project.len > 0:
            echo "- Project         : " & sess.project
          if sess.harness == "codex" and sess.threadId.len > 0 and isLocalAgent:
            echo "- Native Wakeup   : Required"
            echo "  Tool Call       : send_message_to_thread(thread_id=\"" & sess.threadId & "\", message=\"RHIZO_WAKE\")"
        else:
          if targetId.contains(":"):
            if sess.agent.len > 0:
              echo sess.agent
            else:
              stderr.writeLine("Error: Session key not found: " & targetId)
              quit(1)
          else:
            if sess.sessionKey.len > 0:
              echo sess.sessionKey
            else:
              stderr.writeLine("Error: Session not found for agent: " & targetId)
              quit(1)

    of "remove", "rm", "del", "clear":
      if args.len < 3:
        stderr.writeLine("Error: 'rhizo session remove' requires <session_key>")
        quit(1)
      let key = args[2]
      let agent = getRedisSessionMapping(cfg, key)
      removeLocalSessionMapping(key)
      removeRedisSessionMapping(cfg, key, agent)
      echo "OK [session] removed " & key

    of "list", "ls":
      var asJson = false
      for a in args[2..^1]:
        if a in ["--json", "-j"]: asJson = true
        else:
          stderr.writeLine("Error: Unknown flag '" & a & "' for 'rhizo session list'. Valid flags: --json, -j")
          quit(2)
      var sessions = newJObject()

      # Load sessions directly from Redis
      try:
        var client = openRedisClient(cfg.redisUrl)
        defer: (try: client.close() except CatchableError: discard)
        let redisSessions = client.hGetAll(cfg.prefix & "sessions")
        var idx = 0
        while idx < redisSessions.len:
          let k = redisSessions[idx]
          let v = if idx + 1 < redisSessions.len: redisSessions[idx+1] else: ""
          if v.len > 0:
            try:
              sessions[k] = parseJson(v)
            except CatchableError:
              var obj = newJObject()
              obj["agent"] = %v
              sessions[k] = obj
          idx += 2
      except CatchableError:
        discard

      if asJson:
        echo $sessions
      else:
        if sessions.len == 0:
          echo "No active sessions registered."
        else:
          echo "SESSION ID".alignLeft(32) & " " & "AGENT NAME".alignLeft(24) & " " & "UPDATED AT"
          echo "-".repeat(32) & " " & "-".repeat(24) & " " & "-".repeat(20)
          for k, v in sessions.pairs:
            let agent = if v.kind == JObject and v.hasKey("agent"): v["agent"].getStr() elif v.kind == JString: v.getStr() else: ""
            let ts = if v.kind == JObject and v.hasKey("updated_at"): v["updated_at"].getStr() else: "-"
            echo k.alignLeft(32) & " " & agent.alignLeft(24) & " " & ts

    else:
      stderr.writeLine("Error: Unknown session action '" & action & "'. Valid actions: set, get, remove, list.")
      quit(1)

  of "get-secret":
    echo getSecret(cfg)

  of "secret":
    if args.len < 2:
      stderr.writeLine("Usage: rhizo secret <export [--json] | import <hex>>")
      quit(1)
    let action = args[1].toLowerAscii()
    case action
    of "export":
      let asJson = ("--json" in rawArgs) or ("-j" in rawArgs)
      echo doSecretExport(cfg, asJson)
    of "import":
      if args.len < 3:
        stderr.writeLine("Error: 'rhizo secret import' requires a hex secret argument")
        quit(1)
      try:
        echo doSecretImport(cfg, args[2])
      except ValueError as e:
        stderr.writeLine("Error: " & e.msg)
        quit(1)
    else:
      stderr.writeLine("Error: Unknown secret action '" & action & "'. Valid actions: export, import.")
      quit(1)

  of "request":
    var toAgent = ""
    var fromAgent = getActiveAgentName(cfg, "", fallbackDefault = true)
    var subject = ""
    var body = ""
    var timeout = if cfg.listenTimeout > 0: cfg.listenTimeout else: 30
    var rawOutput = false
    var urgency = "soon"

    var i = 1
    while i < args.len:
      let a = args[i]
      if a.startsWith("--to="): toAgent = a[5..^1]
      elif a == "--to" and i + 1 < args.len: toAgent = args[i+1]; inc i
      elif a.startsWith("--from="): fromAgent = a[7..^1]
      elif a == "--from" and i + 1 < args.len: fromAgent = args[i+1]; inc i
      elif a.startsWith("--subject="): subject = a[10..^1]
      elif a == "--subject" and i + 1 < args.len: subject = args[i+1]; inc i
      elif a.startsWith("--body="): body = resolveVal(a[7..^1])
      elif a == "--body" and i + 1 < args.len: body = resolveVal(args[i+1]); inc i
      elif a in ["--immediate", "-i"]: urgency = "immediate"
      elif a == "--soon": urgency = "soon"
      elif a.startsWith("--urgency="): urgency = a[10..^1]
      elif a == "--urgency" and i + 1 < args.len: urgency = args[i+1]; inc i
      elif a.startsWith("--delivery="): urgency = a[11..^1]
      elif a == "--delivery" and i + 1 < args.len: urgency = args[i+1]; inc i
      elif a.startsWith("--timeout="):
        timeout = parseRequiredInt(a[10..^1], "--timeout")
      elif a == "--timeout" and i + 1 < args.len:
        timeout = parseRequiredInt(args[i+1], "--timeout")
        inc i
      elif a in ["--raw", "-r"]:
        rawOutput = true
      elif not a.startsWith("-"):
        if toAgent == "": toAgent = a
        elif subject == "": subject = a
        elif body == "": body = a
      inc i

    if toAgent.len == 0 or subject.len == 0 or body.len == 0:
      stderr.writeLine("Error: Missing required arguments. --to, --subject, and --body are required.")
      stderr.writeLine("Usage: rhizo request --to <agent> --subject <subj> --body <body> [--timeout 30] [--raw] [--immediate|--soon]")
      quit(1)

    doRequest(cfg, toAgent, fromAgent, subject, body, timeout, rawOutput, urgency = urgency)

  of "scatter":
    var targets = ""
    var subject = ""
    var body = ""
    var quorum = -1
    var timeout = if cfg.listenTimeout > 0: cfg.listenTimeout else: 30
    var rawOutput = false
    var urgency = "soon"
    var fromAgent = getActiveAgentName(cfg, "", fallbackDefault = true)

    var i = 1
    while i < args.len:
      let a = args[i]
      if a.startsWith("--targets="): targets = a[10..^1]
      elif a == "--targets" and i + 1 < args.len: targets = args[i+1]; inc i
      elif a.startsWith("--target="): targets = a[9..^1]
      elif a == "--target" and i + 1 < args.len: targets = args[i+1]; inc i
      elif a.startsWith("--subject="): subject = a[10..^1]
      elif a == "--subject" and i + 1 < args.len: subject = args[i+1]; inc i
      elif a.startsWith("--body="): body = resolveVal(a[7..^1])
      elif a == "--body" and i + 1 < args.len: body = resolveVal(args[i+1]); inc i
      elif a in ["--immediate", "-i"]: urgency = "immediate"
      elif a == "--soon": urgency = "soon"
      elif a.startsWith("--urgency="): urgency = a[10..^1]
      elif a == "--urgency" and i + 1 < args.len: urgency = args[i+1]; inc i
      elif a.startsWith("--delivery="): urgency = a[11..^1]
      elif a == "--delivery" and i + 1 < args.len: urgency = args[i+1]; inc i
      elif a.startsWith("--quorum="):
        quorum = parseRequiredInt(a[9..^1], "--quorum")
      elif a == "--quorum" and i + 1 < args.len:
        quorum = parseRequiredInt(args[i+1], "--quorum")
        inc i
      elif a.startsWith("--timeout="):
        timeout = parseRequiredInt(a[10..^1], "--timeout")
      elif a == "--timeout" and i + 1 < args.len:
        timeout = parseRequiredInt(args[i+1], "--timeout")
        inc i
      elif a == "--raw": rawOutput = true
      elif a.startsWith("--from="): fromAgent = a[7..^1]
      elif a == "--from" and i + 1 < args.len: fromAgent = args[i+1]; inc i
      elif not a.startsWith("-"):
        if targets == "": targets = a
        elif subject == "": subject = a
        elif body == "": body = a
      inc i

    if targets.len == 0 or subject.len == 0 or body.len == 0:
      stderr.writeLine("Error: Missing required arguments for scatter.")
      stderr.writeLine("Usage: rhizo scatter --targets <@tag|agent1,agent2|*> --subject <subj> --body <body> [--quorum N] [--timeout sec] [--raw] [--immediate|--soon]")
      quit(1)

    doScatter(cfg, targets, fromAgent, subject, body, quorum, timeout, rawOutput, urgency = urgency)

  of "enqueue":
    var isRoute = false
    var routesFilePath = ""
    var serviceUrl = ""
    var modelOverride = ""
    var apiKeyOverride = ""
    var routeTimeout = ""
    var j = 0
    while j < args.len:
      let a = args[j]
      if a == "--route": isRoute = true
      elif a.startsWith("--routes-file="): routesFilePath = a[14..^1]
      elif a.startsWith("--routes_file="): routesFilePath = a[14..^1]
      elif (a == "--routes-file" or a == "--routes_file") and j + 1 < args.len:
        routesFilePath = args[j+1]; inc j
      elif a.startsWith("--service-url=") or a.startsWith("--service_url="): serviceUrl = a[14..^1]
      elif (a == "--service-url" or a == "--service_url") and j + 1 < args.len:
        serviceUrl = args[j+1]; inc j
      elif a.startsWith("--systemone-url=") or a.startsWith("--systemone_url="): serviceUrl = a[16..^1]
      elif (a == "--systemone-url" or a == "--systemone_url") and j + 1 < args.len:
        serviceUrl = args[j+1]; inc j
      elif a.startsWith("--laya-url=") or a.startsWith("--laya_url="): serviceUrl = a[11..^1]
      elif (a == "--laya-url" or a == "--laya_url" or a == "-s") and j + 1 < args.len:
        serviceUrl = args[j+1]; inc j
      elif a.startsWith("--model="): modelOverride = a[8..^1]
      elif (a == "--model" or a == "-m") and j + 1 < args.len:
        modelOverride = args[j+1]; inc j
      elif a.startsWith("--api-key=") or a.startsWith("--api_key="): apiKeyOverride = a[10..^1]
      elif (a == "--api-key" or a == "--api_key" or a == "-k") and j + 1 < args.len:
        apiKeyOverride = args[j+1]; inc j
      elif a.startsWith("--route-timeout="): routeTimeout = a[16..^1]
      elif a.startsWith("--route_timeout="): routeTimeout = a[16..^1]
      elif a.startsWith("--timeout="): routeTimeout = a[10..^1]
      elif (a == "--route-timeout" or a == "--route_timeout" or a == "--timeout" or a == "-t") and j + 1 < args.len:
        routeTimeout = args[j+1]; inc j
      inc j

    if isRoute:
      var routesCfg: RoutingConfig
      try:
        routesCfg = loadEffectiveRoutesConfig(routesFilePath)
      except CatchableError as e:
        stderr.writeLine("Error: Failed to parse route configuration: " & e.msg)
        quit(1)

      if serviceUrl.len > 0: routesCfg.service.url = serviceUrl
      if modelOverride.len > 0: routesCfg.service.model = modelOverride
      if apiKeyOverride.len > 0: routesCfg.service.apiKey = apiKeyOverride
      if routeTimeout.len > 0:
        try: routesCfg.service.timeoutSeconds = parseFloat(routeTimeout)
        except ValueError: discard

      var msgType = "task"
      var fromAgent = getActiveAgentName(cfg, "", fallbackDefault = true)
      var subject = ""
      var body = ""
      var tags: seq[string] = @[]
      var replyTo = ""
      var msgId = ""
      var customTs = ""
      var positionalText = ""
      var requireRaw = ""
      var unmatchedTtl = 0

      var i = 1
      while i < args.len:
        let a = args[i]
        if a == "--route": discard
        elif a.startsWith("--routes-file=") or a.startsWith("--routes_file="): discard
        elif (a == "--routes-file" or a == "--routes_file") and i + 1 < args.len: inc i
        elif a.startsWith("--service-url=") or a.startsWith("--service_url="): discard
        elif (a == "--service-url" or a == "--service_url") and i + 1 < args.len: inc i
        elif a.startsWith("--systemone-url=") or a.startsWith("--systemone_url="): discard
        elif (a == "--systemone-url" or a == "--systemone_url") and i + 1 < args.len: inc i
        elif a.startsWith("--laya-url=") or a.startsWith("--laya_url="): discard
        elif (a == "--laya-url" or a == "--laya_url" or a == "-s") and i + 1 < args.len: inc i
        elif a.startsWith("--model="): discard
        elif (a == "--model" or a == "-m") and i + 1 < args.len: inc i
        elif a.startsWith("--api-key=") or a.startsWith("--api_key="): discard
        elif (a == "--api-key" or a == "--api_key" or a == "-k") and i + 1 < args.len: inc i
        elif a.startsWith("--route-timeout=") or a.startsWith("--route_timeout="): discard
        elif a.startsWith("--timeout="): discard
        elif (a == "--route-timeout" or a == "--route_timeout" or a == "--timeout" or a == "-t") and i + 1 < args.len: inc i
        elif a.startsWith("--type="): msgType = a[7..^1]
        elif a == "--type" and i + 1 < args.len: msgType = args[i+1]; inc i
        elif a.startsWith("--from="): fromAgent = a[7..^1]
        elif a == "--from" and i + 1 < args.len: fromAgent = args[i+1]; inc i
        elif a.startsWith("--subject="): subject = a[10..^1]
        elif a == "--subject" and i + 1 < args.len: subject = args[i+1]; inc i
        elif a.startsWith("--body="): body = resolveVal(a[7..^1])
        elif a == "--body" and i + 1 < args.len: body = resolveVal(args[i+1]); inc i
        elif a.startsWith("--tags="):
          for t in a[7..^1].split(','):
            if t.strip().len > 0: tags.add(t.strip())
        elif a == "--tags" and i + 1 < args.len:
          for t in args[i+1].split(','):
            if t.strip().len > 0: tags.add(t.strip())
          inc i
        elif a.startsWith("--reply-to=") or a.startsWith("--reply_to="): replyTo = a[11..^1]
        elif (a == "--reply-to" or a == "--reply_to") and i + 1 < args.len: replyTo = args[i+1]; inc i
        elif a.startsWith("--id="): msgId = a[5..^1]
        elif a == "--id" and i + 1 < args.len: msgId = args[i+1]; inc i
        elif a.startsWith("--timestamp="): customTs = a[12..^1]
        elif a == "--timestamp" and i + 1 < args.len: customTs = args[i+1]; inc i
        elif a.startsWith("--require="):
          let val = a[10..^1]
          if requireRaw.len > 0: requireRaw &= "," & val else: requireRaw = val
        elif a == "--require" and i + 1 < args.len:
          let val = args[i+1]
          if requireRaw.len > 0: requireRaw &= "," & val else: requireRaw = val
          inc i
        elif a.startsWith("--unmatched-ttl="):
          unmatchedTtl = parseRequiredInt(a[16..^1], "--unmatched-ttl")
        elif a == "--unmatched-ttl" and i + 1 < args.len:
          unmatchedTtl = parseRequiredInt(args[i+1], "--unmatched-ttl")
          inc i
        elif not a.startsWith("-"):
          if positionalText.len == 0: positionalText = a
          else: positionalText.add(" " & a)
        inc i

      var reqNode: JsonNode = nil
      if requireRaw.len > 0:
        try:
          reqNode = parseAffinitySpec(requireRaw)
        except ValueError as e:
          stderr.writeLine("Error: Invalid --require spec: " & e.msg)
          quit(2)
      if unmatchedTtl < 0:
        stderr.writeLine("Error: --unmatched-ttl must be >= 0")
        quit(2)

      if body.len == 0 and positionalText.len > 0:
        body = positionalText

      if body.len == 0:
        stderr.writeLine("Error: Missing task description to route. Provide task text or --body <body>.")
        quit(1)

      if subject.len == 0:
        let lines = body.strip().splitLines()
        if lines.len > 0: subject = lines[0].strip()
        if subject.len > 80: subject = subject[0 .. 79] & "..."
        if subject.len == 0: subject = "Routed Task"

      var decision: RoutingDecision
      try:
        decision = routeTask(routesCfg, body)
      except CatchableError as e:
        stderr.writeLine("Error: Routing failed: " & e.msg)
        quit(2)

      var finalTags = tags
      for t in decision.tags:
        if t notin finalTags: finalTags.add(t)

      let id = doEnqueue(cfg, decision.targetQueue, msgType, fromAgent, subject, body, finalTags, replyTo, msgId, customTs, reqNode, unmatchedTtl)
      echo id
    else:
      if args.len < 2:
        stderr.writeLine("Error: Missing queue name.")
        stderr.writeLine("Usage: rhizo enqueue <queue_name> --subject <subj> --body <body>")
        quit(1)
      let queueName = args[1]
      var msgType = "task"
      var fromAgent = getActiveAgentName(cfg, "", fallbackDefault = false)
      var subject = ""
      var body = ""
      var tags: seq[string] = @[]
      var replyTo = ""
      var msgId = ""
      var customTs = ""
      var requireRaw = ""
      var unmatchedTtl = 0

      var i = 2
      while i < args.len:
        let a = args[i]
        if a.startsWith("--type="): msgType = a[7..^1]
        elif a == "--type" and i + 1 < args.len: msgType = args[i+1]; inc i
        elif a.startsWith("--from="): fromAgent = a[7..^1]
        elif a.startsWith("--sender="): fromAgent = a[9..^1]
        elif a.startsWith("--agent="): fromAgent = a[8..^1]
        elif (a in ["--from", "--sender", "--agent"]) and i + 1 < args.len: fromAgent = args[i+1]; inc i
        elif a.startsWith("--subject="): subject = a[10..^1]
        elif a.startsWith("--title="): subject = a[8..^1]
        elif a.startsWith("-s="): subject = a[3..^1]
        elif (a in ["--subject", "--title", "-s"]) and i + 1 < args.len: subject = args[i+1]; inc i
        elif a.startsWith("--body="): body = resolveVal(a[7..^1])
        elif a.startsWith("--message="): body = resolveVal(a[10..^1])
        elif a.startsWith("--text="): body = resolveVal(a[7..^1])
        elif a.startsWith("-m="): body = resolveVal(a[3..^1])
        elif (a in ["--body", "--message", "--text", "-m"]) and i + 1 < args.len: body = resolveVal(args[i+1]); inc i
        elif a.startsWith("--tags="):
          for t in a[7..^1].split(','):
            if t.strip().len > 0: tags.add(t.strip())
        elif a == "--tags" and i + 1 < args.len:
          for t in args[i+1].split(','):
            if t.strip().len > 0: tags.add(t.strip())
          inc i
        elif a.startsWith("--reply-to=") or a.startsWith("--reply_to="): replyTo = a[11..^1]
        elif (a == "--reply-to" or a == "--reply_to") and i + 1 < args.len: replyTo = args[i+1]; inc i
        elif a.startsWith("--id="): msgId = a[5..^1]
        elif a == "--id" and i + 1 < args.len: msgId = args[i+1]; inc i
        elif a.startsWith("--timestamp="): customTs = a[12..^1]
        elif a == "--timestamp" and i + 1 < args.len: customTs = args[i+1]; inc i
        elif a.startsWith("--require="):
          let val = a[10..^1]
          if requireRaw.len > 0: requireRaw &= "," & val else: requireRaw = val
        elif a == "--require" and i + 1 < args.len:
          let val = args[i+1]
          if requireRaw.len > 0: requireRaw &= "," & val else: requireRaw = val
          inc i
        elif a.startsWith("--unmatched-ttl="):
          unmatchedTtl = parseRequiredInt(a[16..^1], "--unmatched-ttl")
        elif a == "--unmatched-ttl" and i + 1 < args.len:
          unmatchedTtl = parseRequiredInt(args[i+1], "--unmatched-ttl")
          inc i
        elif not a.startsWith("-"):
          if subject == "": subject = a
          elif body == "": body = a
        else:
          stderr.writeLine("Error: Unknown flag '" & a & "' for subcommand 'enqueue'. Valid flags: --subject, --title, -s, --body, --message, --text, -m, --from, --sender, --agent, --type, --tags, --reply-to, --id, --timestamp, --require, --unmatched-ttl")
          quit(2)
        inc i

      if subject.len == 0 or body.len == 0:
        stderr.writeLine("Error: Missing required arguments. --subject and --body are required.")
        stderr.writeLine("Usage: rhizo enqueue <queue_name> --subject <subj> --body <body>")
        quit(1)

      var reqNode: JsonNode = nil
      if requireRaw.len > 0:
        try:
          reqNode = parseAffinitySpec(requireRaw)
        except ValueError as e:
          stderr.writeLine("Error: Invalid --require spec: " & e.msg)
          quit(2)
      if unmatchedTtl < 0:
        stderr.writeLine("Error: --unmatched-ttl must be >= 0")
        quit(2)

      let id = doEnqueue(cfg, queueName, msgType, fromAgent, subject, body, tags, replyTo, msgId, customTs, reqNode, unmatchedTtl)
      echo id

  of "route":
    if args.len < 2:
      stderr.writeLine("Error: Missing task text or sub-command (init / lint / check / setup).")
      stderr.writeLine("Usage:")
      stderr.writeLine("  rhizo route <task_text> [--routes-file <file>] [--service-url <url>] [--model <model>] [--api-key <key>]")
      stderr.writeLine("  rhizo route lint [--routes-file <file>] [--check-service]")
      stderr.writeLine("  rhizo route init [--global] [--force]")
      stderr.writeLine("  rhizo route setup [--daemon]")
      quit(1)

    var routesFilePath = ""
    var serviceUrl = ""
    var modelOverride = ""
    var apiKeyOverride = ""
    var routeTimeout = ""
    var checkService = false
    var isLint = false
    var isInit = false
    var isSetup = false
    var daemonMode = false
    var setupTimeout = if cli.timeout.isSome: float(cli.timeout.get) else: 10.0
    var isGlobal = false
    var forceOverwrite = false
    var taskText = ""

    var i = 1
    while i < args.len:
      let a = args[i]
      if a in ["lint", "check"]:
        isLint = true
      elif a in ["init", "scaffold"]:
        isInit = true
      elif a in ["setup", "bootstrap"]:
        isSetup = true
      elif a in ["--daemon", "-d"]:
        daemonMode = true
      elif a in ["--global", "-g"]:
        isGlobal = true
      elif a in ["--force", "-f"]:
        forceOverwrite = true
      elif a in ["--check-service", "--check_service", "--ping"]:
        checkService = true
      elif a in ["--help", "-h"]:
        if isSetup or (i + 1 < args.len and args[i+1] in ["setup", "bootstrap"]) or (i > 1 and args[i-1] in ["setup", "bootstrap"]):
          echo "Usage: rhizo route setup [--daemon] [--service-url <url>] [--timeout <sec>]"
          echo ""
          echo "Install and bootstrap the local System 1 (Laya) daemon."
          echo "Checks for 'local-systemone' in PATH; if missing, installs via uv/pip from GitHub."
          echo "Launches daemon (background or '--install-daemon') and verifies healthz up to 10s."
          echo ""
          echo "Options:"
          echo "  --daemon, -d         Install permanent background daemon (launchd/systemd)"
          echo "  --service-url <url>  Override health check endpoint (default: http://127.0.0.1:8100)"
          echo "  --timeout <sec>      Maximum seconds to poll health endpoint (default: 10s)"
          quit(0)
        else:
          echo "Usage:"
          echo "  rhizo route <task_text> [--routes-file <file>] [--service-url <url>] [--model <model>] [--api-key <key>]"
          echo "  rhizo route lint [--routes-file <file>] [--check-service]"
          echo "  rhizo route init [--global] [--force]"
          echo "  rhizo route setup [--daemon]"
          quit(0)
      elif a.startsWith("--routes-file="): routesFilePath = a[14..^1]
      elif a.startsWith("--routes_file="): routesFilePath = a[14..^1]
      elif (a == "--routes-file" or a == "--routes_file") and i + 1 < args.len:
        routesFilePath = args[i+1]; inc i
      elif a.startsWith("--service-url=") or a.startsWith("--service_url="): serviceUrl = a[14..^1]
      elif (a == "--service-url" or a == "--service_url") and i + 1 < args.len:
        serviceUrl = args[i+1]; inc i
      elif a.startsWith("--systemone-url=") or a.startsWith("--systemone_url="): serviceUrl = a[16..^1]
      elif (a == "--systemone-url" or a == "--systemone_url") and i + 1 < args.len:
        serviceUrl = args[i+1]; inc i
      elif a.startsWith("--laya-url=") or a.startsWith("--laya_url="): serviceUrl = a[11..^1]
      elif (a == "--laya-url" or a == "--laya_url" or a == "-s") and i + 1 < args.len:
        serviceUrl = args[i+1]; inc i
      elif a.startsWith("--model="): modelOverride = a[8..^1]
      elif (a == "--model" or a == "-m") and i + 1 < args.len:
        modelOverride = args[i+1]; inc i
      elif a.startsWith("--api-key=") or a.startsWith("--api_key="): apiKeyOverride = a[10..^1]
      elif (a == "--api-key" or a == "--api_key" or a == "-k") and i + 1 < args.len:
        apiKeyOverride = args[i+1]; inc i
      elif a.startsWith("--route-timeout="):
        routeTimeout = a[16..^1]
        try: setupTimeout = parseFloat(a[16..^1])
        except ValueError: discard
      elif a.startsWith("--route_timeout="):
        routeTimeout = a[16..^1]
        try: setupTimeout = parseFloat(a[16..^1])
        except ValueError: discard
      elif a.startsWith("--timeout="):
        routeTimeout = a[10..^1]
        try: setupTimeout = parseFloat(a[10..^1])
        except ValueError: discard
      elif (a == "--route-timeout" or a == "--route_timeout" or a == "--timeout" or a == "-t") and i + 1 < args.len:
        routeTimeout = args[i+1]
        try: setupTimeout = parseFloat(args[i+1])
        except ValueError: discard
        inc i
      elif not a.startsWith("-"):
        if taskText.len == 0: taskText = a
        else: taskText.add(" " & a)
      inc i

    if isSetup:
      let code = doRouteSetup(daemonMode, serviceUrl, setupTimeout)
      quit(code)

    if isInit:
      let targetFile = if isGlobal:
        getHomeDir() / ".config" / "rhizo" / "routes.yaml"
      else:
        getCurrentDir() / "rhizo-routes.yaml"

      let targetDir = targetFile.splitPath.head
      if fileExists(targetFile) and not forceOverwrite:
        echo "Notice: Route configuration already exists at: " & targetFile
        echo "Use --force to overwrite."
        quit(0)

      createDir(targetDir)
      writeFile(targetFile, StarterRouteTemplate)
      echo "✓ Initialized route configuration at: " & targetFile
      echo "  Scope: " & (if isGlobal: "Global user fallback (~/.config/rhizo/routes.yaml)" else: "Project root (./rhizo-routes.yaml)")
      echo "  Note: System 1 routing is optional. Core queueing, messaging, and locking operate directly over Redis."
      echo "  Verify configuration: rhizo route lint --check-service"
      quit(0)

    if isLint:
      let (valid, errors, warnings, pathDesc) = lintEffectiveRoutesConfig(routesFilePath, checkService = checkService)
      if valid:
        var routesCfg: RoutingConfig
        try:
          routesCfg = loadEffectiveRoutesConfig(routesFilePath)
        except CatchableError: discard

        if serviceUrl.len > 0: routesCfg.service.url = serviceUrl
        if modelOverride.len > 0: routesCfg.service.model = modelOverride
        if apiKeyOverride.len > 0: routesCfg.service.apiKey = apiKeyOverride
        if routeTimeout.len > 0:
          try: routesCfg.service.timeoutSeconds = parseFloat(routeTimeout)
          except ValueError: discard

        var qList: seq[string] = @[]
        for qid, qc in routesCfg.questions:
          qList.add(qid & " [" & qc.qType & "]")
        var rList: seq[string] = @[]
        for r in routesCfg.routes:
          rList.add(r.name)

        echo "✓ Route configuration is valid: " & pathDesc
        echo "  Questions (" & $qList.len & "): " & qList.join(", ")
        echo "  Routes (" & $rList.len & "): " & rList.join(", ")
        echo "  Service: " & routesCfg.service.url & " (timeout: " & $routesCfg.service.timeoutSeconds & "s)"
        if routesCfg.service.model.len > 0:
          echo "  Model: " & routesCfg.service.model
        if routesCfg.service.apiKey.len > 0:
          echo "  API Key: [configured]"
        echo "  Limits: " & $routesCfg.limits.overflowStrategy & " (chunk: " & $routesCfg.limits.chunkSize &
             ", overlap: " & $routesCfg.limits.chunkOverlap & ", max_chunks: " & $routesCfg.limits.maxChunks & ")"
        if checkService:
          echo "  ✓ System 1 service check passed"
        if warnings.len > 0:
          echo "Warnings:"
          for w in warnings: echo "  ! " & w
        quit(0)
      else:
        stderr.writeLine("✗ Route configuration failed validation: " & pathDesc)
        stderr.writeLine("Errors:")
        for e in errors:
          stderr.writeLine("  - " & e)
        if warnings.len > 0:
          stderr.writeLine("Warnings:")
          for w in warnings:
            stderr.writeLine("  ! " & w)
        quit(1)

    # Dry-run task routing
    if taskText.len == 0:
      stderr.writeLine("Error: Missing task text to route.")
      stderr.writeLine("Usage: rhizo route <task_text> [--routes-file <file>] [--service-url <url>] [--model <model>] [--api-key <key>]")
      quit(1)

    var routesCfg: RoutingConfig
    try:
      routesCfg = loadEffectiveRoutesConfig(routesFilePath)
    except CatchableError as e:
      stderr.writeLine("Error: Failed to parse route configuration: " & e.msg)
      quit(1)

    if serviceUrl.len > 0: routesCfg.service.url = serviceUrl
    if modelOverride.len > 0: routesCfg.service.model = modelOverride
    if apiKeyOverride.len > 0: routesCfg.service.apiKey = apiKeyOverride
    if routeTimeout.len > 0:
      try: routesCfg.service.timeoutSeconds = parseFloat(routeTimeout)
      except ValueError: discard

    var decision: RoutingDecision
    try:
      decision = routeTask(routesCfg, taskText)
    except CatchableError as e:
      stderr.writeLine("Error: Routing failed: " & e.msg)
      quit(2)

    var tagsArr = newJArray()
    for t in decision.tags: tagsArr.add(%t)

    var outObj = %*{
      "matched_rule": decision.matchedRule,
      "target": {
        "queue": decision.targetQueue,
        "tags": tagsArr,
        "lease_seconds": decision.leaseSeconds
      },
      "answers": decision.rawAnswers,
      "aggregation": decision.aggregationMetadata
    }
    echo pretty(outObj)
    quit(0)

  of "work":
    if args.len < 2:
      stderr.writeLine("Error: Missing queue name.")
      stderr.writeLine("Usage: rhizo work <queue_name> [timeout_sec] [--run-id <run_id>]")
      quit(1)
    let queueName = args[1]
    var timeout = -1
    var runId = ""
    var i = 2
    while i < args.len:
      let a = args[i]
      if a.startsWith("--run-id="):
        runId = a[9..^1]
      elif a == "--run-id" and i + 1 < args.len:
        runId = args[i+1]
        inc i
      elif not a.startsWith("-"):
        timeout = parseRequiredInt(a, "timeout")
      inc i
    doWork(cfg, queueName, timeout, runId)

  of "claim":
    if args.len < 2:
      stderr.writeLine("Error: Missing queue name.")
      stderr.writeLine("Usage: rhizo claim <queue_name> [timeout_sec] [--lease 120] [--raw] [--run-id <run_id>]")
      stderr.writeLine("       rhizo claim renew <queue_name> <task_id> [--lease 120]")
      quit(1)

    if args[1] == "renew":
      if args.len < 4:
        stderr.writeLine("Error: Missing queue name or task ID for claim renew.")
        stderr.writeLine("Usage: rhizo claim renew <queue_name> <task_id> [--lease 120]")
        quit(1)
      let queueName = args[2]
      let taskId = args[3]
      var lease = 120
      var i = 4
      while i < args.len:
        let a = args[i]
        if a.startsWith("--lease="):
          lease = parseRequiredInt(a[8..^1], "--lease")
        elif a == "--lease" and i + 1 < args.len:
          lease = parseRequiredInt(args[i+1], "--lease")
          inc i
        else:
          stderr.writeLine("Error: Unknown flag '" & a & "' for 'rhizo claim renew'. Valid flags: --lease")
          quit(2)
        inc i
      doClaimRenew(cfg, queueName, taskId, lease)
    else:
      let queueName = args[1]
      var timeout = -1
      var lease = 120
      var rawOutput = false
      var runId = ""
      var explicitWorker = ""
      var scanLimit = 64

      var i = 2
      while i < args.len:
        let a = args[i]
        if a.startsWith("--lease="):
          lease = parseRequiredInt(a[8..^1], "--lease")
        elif a == "--lease" and i + 1 < args.len:
          lease = parseRequiredInt(args[i+1], "--lease")
          inc i
        elif a.startsWith("--scan-limit="):
          scanLimit = parseRequiredInt(a[13..^1], "--scan-limit")
        elif a == "--scan-limit" and i + 1 < args.len:
          scanLimit = parseRequiredInt(args[i+1], "--scan-limit")
          inc i
        elif a.startsWith("--timeout="):
          timeout = parseRequiredInt(a[10..^1], "--timeout")
        elif a == "--timeout" and i + 1 < args.len:
          timeout = parseRequiredInt(args[i+1], "--timeout")
          inc i
        elif a.startsWith("--run-id="):
          runId = a[9..^1]
        elif a == "--run-id" and i + 1 < args.len:
          runId = args[i+1]
          inc i
        elif a.startsWith("--worker="):
          explicitWorker = a[9..^1]
        elif a == "--worker" and i + 1 < args.len:
          explicitWorker = args[i+1]
          inc i
        elif a.startsWith("--agent-name="):
          explicitWorker = a[13..^1]
        elif a == "--agent-name" and i + 1 < args.len:
          explicitWorker = args[i+1]
          inc i
        elif a.startsWith("--agent="):
          explicitWorker = a[8..^1]
        elif (a == "--agent" or a == "-a") and i + 1 < args.len:
          explicitWorker = args[i+1]
          inc i
        elif a in ["--raw", "-r"]:
          rawOutput = true
        elif not a.startsWith("-"):
          timeout = parseRequiredInt(a, "timeout")
        else:
          stderr.writeLine("Error: Unknown flag '" & a & "' for subcommand 'claim'. Valid flags: --lease, --scan-limit, --timeout, --run-id, --worker, --agent, --agent-name, --raw, -r")
          quit(2)
        inc i

      if scanLimit < 1:
        stderr.writeLine("Error: --scan-limit must be >= 1")
        quit(2)

      doClaim(cfg, queueName, timeout, lease, rawOutput, runId, explicitWorker, scanLimit)

  of "ack":
    if args.len < 3:
      stderr.writeLine("Error: Missing queue name or task ID.")
      stderr.writeLine("Usage: rhizo ack <queue_name> <task_id>")
      quit(1)
    let queueName = args[1]
    let taskId = args[2]
    discard doAck(cfg, queueName, taskId)

  of "blackboard":
    if args.len < 3:
      stderr.writeLine("Usage: rhizo blackboard <set|get|rev|append|snapshot|load|delete|clear> <room> [args...]")
      quit(1)
    let action = args[1].toLowerAscii
    let room = args[2]
    var key = ""
    var val = ""
    var ttlSec = -1

    var posArgs: seq[string] = @[]
    var i = 3
    while i < args.len:
      let a = args[i]
      if a.startsWith("--ttl="):
        ttlSec = parseRequiredInt(a[6..^1], "--ttl")
      elif a == "--ttl" and i + 1 < args.len:
        ttlSec = parseRequiredInt(args[i+1], "--ttl"); inc i
      elif not a.startsWith("-"):
        posArgs.add(a)
      inc i

    if posArgs.len > 0: key = posArgs[0]
    if posArgs.len > 1: val = posArgs[1]

    case action
    of "set":
      if key.len == 0 or val.len == 0:
        stderr.writeLine("Usage: rhizo blackboard set <room> <key> <json_value> [--ttl <sec>]")
        quit(1)
      let res = doBlackboard(cfg, "set", room, key, resolveVal(val), ttlSec)
      echo res
    of "get":
      if key.len == 0:
        stderr.writeLine("Usage: rhizo blackboard get <room> <key>")
        quit(1)
      let res = doBlackboard(cfg, "get", room, key)
      if res.len > 0:
        echo res
    of "rev":
      if key.len == 0:
        stderr.writeLine("Usage: rhizo blackboard rev <room> <key>")
        quit(1)
      let res = doBlackboard(cfg, "rev", room, key)
      echo res
    of "append":
      if key.len == 0 or val.len == 0:
        stderr.writeLine("Usage: rhizo blackboard append <room> <list_key> <entry> [--ttl <sec>]")
        quit(1)
      let res = doBlackboard(cfg, "append", room, key, resolveVal(val), ttlSec)
      echo res
    of "snapshot", "dump":
      let res = doBlackboard(cfg, "snapshot", room)
      if key.len > 0:
        try:
          writeFile(key, res)
          echo "OK"
        except CatchableError as e:
          stderr.writeLine("Error writing snapshot to file '" & key & "': " & e.msg)
          quit(1)
      else:
        echo res
    of "load", "restore":
      if key.len == 0:
        stderr.writeLine("Usage: rhizo blackboard load <room> <file_or_json> [--ttl <sec>]")
        quit(1)
      var snapshotJson = key
      if fileExists(key):
        try:
          snapshotJson = readFile(key)
        except CatchableError as e:
          stderr.writeLine("Error reading snapshot file '" & key & "': " & e.msg)
          quit(1)
      elif key.startsWith("@") and fileExists(key[1..^1]):
        try:
          snapshotJson = readFile(key[1..^1])
        except CatchableError as e:
          stderr.writeLine("Error reading snapshot file '" & key[1..^1] & "': " & e.msg)
          quit(1)
      let res = doBlackboardLoad(cfg, room, snapshotJson, if ttlSec > 0: ttlSec else: 0)
      echo res
    of "delete", "del":
      if key.len == 0:
        stderr.writeLine("Usage: rhizo blackboard delete <room> <key>")
        quit(1)
      let res = doBlackboard(cfg, "delete", room, key)
      echo res
    of "clear":
      let res = doBlackboard(cfg, "clear", room)
      echo res
    else:
      stderr.writeLine("Unknown blackboard action: " & action)
      stderr.writeLine("Usage: rhizo blackboard <set|get|rev|append|snapshot|load|delete|clear> <room> [args...]")
      quit(1)

  of "floor":
    if args.len < 3:
      stderr.writeLine("Usage: rhizo floor <request|yield|pass|status> <room> [args...]")
      quit(1)
    let action = args[1].toLowerAscii
    let room = args[2]
    var agentName = getActiveAgentName(cfg, "", fallbackDefault = false)

    case action
    of "request":
      var waitSec = 0
      var leaseSec = 60
      var i = 3
      while i < args.len:
        let a = args[i]
        if a.startsWith("--lease="):
          leaseSec = parseRequiredInt(a[8..^1], "--lease")
        elif a == "--lease" and i + 1 < args.len:
          leaseSec = parseRequiredInt(args[i+1], "--lease")
          inc i
        elif a.startsWith("--wait="):
          waitSec = parseRequiredInt(a[7..^1], "--wait")
        elif a == "--wait" and i + 1 < args.len:
          waitSec = parseRequiredInt(args[i+1], "--wait")
          inc i
        elif not a.startsWith("-"):
          waitSec = parseRequiredInt(a, "wait")
        inc i
      if agentName.len == 0:
        agentName = getActiveAgentName(cfg, "", fallbackDefault = false)
      if agentName.len == 0:
        stderr.writeLine("Error: No agent name specified. Run 'rhizo open <name>', pass the agent name, or export RHIZO_AGENT_NAME=<name>.")
        quit(1)
      doFloorRequest(cfg, room, agentName, waitSec, leaseSec)

    of "yield":
      var force = false
      var leaseSec = 60
      var i = 3
      while i < args.len:
        let a = args[i]
        if a in ["--force", "-f"]: force = true
        elif a.startsWith("--lease="):
          leaseSec = parseRequiredInt(a[8..^1], "--lease")
        inc i
      if agentName.len == 0:
        agentName = getActiveAgentName(cfg, "", fallbackDefault = false)
      if agentName.len == 0:
        stderr.writeLine("Error: No agent name specified. Run 'rhizo open <name>', pass the agent name, or export RHIZO_AGENT_NAME=<name>.")
        quit(1)
      doFloorYield(cfg, room, agentName, force, leaseSec)

    of "pass":
      var targetAgent = ""
      var force = false
      var leaseSec = 60
      var i = 3
      while i < args.len:
        let a = args[i]
        if a.startsWith("--to="): targetAgent = a[5..^1]
        elif a == "--to" and i + 1 < args.len: targetAgent = args[i+1]; inc i
        elif a in ["--force", "-f"]: force = true
        elif a.startsWith("--lease="):
          leaseSec = parseRequiredInt(a[8..^1], "--lease")
        elif not a.startsWith("-"):
          if targetAgent.len == 0: targetAgent = a
        inc i
      if targetAgent.len == 0:
        stderr.writeLine("Error: Missing target agent for floor pass. Use --to <agent>.")
        quit(1)
      if agentName.len == 0:
        agentName = getActiveAgentName(cfg, "", fallbackDefault = false)
      if agentName.len == 0:
        stderr.writeLine("Error: No agent name specified. Run 'rhizo open <name>', pass the agent name, or export RHIZO_AGENT_NAME=<name>.")
        quit(1)
      doFloorPass(cfg, room, agentName, targetAgent, force, leaseSec)

    of "status", "show":
      doFloorStatus(cfg, room)

    else:
      stderr.writeLine("Unknown floor action: " & action)
      stderr.writeLine("Usage: rhizo floor <request|yield|pass|status> <room> [args...]")
      quit(1)

  of "cancel":
    if args.len < 2:
      stderr.writeLine("Error: Missing run_id or cancel subcommand.")
      stderr.writeLine("Usage:")
      stderr.writeLine("  rhizo cancel <run_id> [--reason <reason>] [--by <agent>] [--ttl <sec>]")
      stderr.writeLine("  rhizo cancel check <run_id> [--raw] [--exit-code]")
      stderr.writeLine("  rhizo cancel clear <run_id>")
      quit(1)

    var action = ""
    var runId = ""
    var reason = "Cancelled by orchestrator"
    var byAgent = getActiveAgentName(cfg, "", fallbackDefault = true)
    var ttlSec = 3600
    var rawOutput = false
    var exitCodeOnUncancelled = false

    if args[1] in ["check", "status"]:
      action = "check"
      if args.len > 2: runId = args[2]
      var i = 3
      while i < args.len:
        let a = args[i]
        if a in ["--raw", "-r"]: rawOutput = true
        elif a in ["--exit-code", "-e"]: exitCodeOnUncancelled = true
        elif not a.startsWith("-") and runId.len == 0: runId = a
        inc i
    elif args[1] in ["clear", "reset"]:
      action = "clear"
      if args.len > 2: runId = args[2]
      var i = 3
      while i < args.len:
        let a = args[i]
        if not a.startsWith("-") and runId.len == 0: runId = a
        inc i
    else:
      runId = args[1]
      var i = 2
      while i < args.len:
        let a = args[i]
        if a == "--check": action = "check"
        elif a == "--clear": action = "clear"
        elif a in ["--raw", "-r"]: rawOutput = true
        elif a in ["--exit-code", "-e"]: exitCodeOnUncancelled = true
        elif a.startsWith("--reason="): reason = a[9..^1]
        elif a == "--reason" and i + 1 < args.len: reason = args[i+1]; inc i
        elif a.startsWith("--by="): byAgent = a[5..^1]
        elif a == "--by" and i + 1 < args.len: byAgent = args[i+1]; inc i
        elif a.startsWith("--ttl="):
          ttlSec = parseRequiredInt(a[6..^1], "--ttl")
        elif a == "--ttl" and i + 1 < args.len:
          ttlSec = parseRequiredInt(args[i+1], "--ttl"); inc i
        elif not a.startsWith("-") and reason == "Cancelled by orchestrator":
          reason = a
        inc i

    if runId.len == 0:
      stderr.writeLine("Error: Missing run_id.")
      quit(1)

    case action
    of "check":
      doCancelCheck(cfg, runId, rawOutput, exitCodeOnUncancelled)
    of "clear":
      doCancelClear(cfg, runId)
    else:
      doCancelSet(cfg, runId, reason, byAgent, ttlSec)

  of "ballot":
    if args.len < 3:
      stderr.writeLine("Error: Missing ballot subcommand or ballot_id.")
      stderr.writeLine("Usage:")
      stderr.writeLine("  rhizo ballot open <ballot_id> --options <opt1,opt2> [--voters <v1,v2>] [--ttl sec]")
      stderr.writeLine("  rhizo ballot cast <ballot_id> --vote <choice> [--voter <agent>]")
      stderr.writeLine("  rhizo ballot tally <ballot_id> [--close] [--raw]")
      stderr.writeLine("  rhizo ballot status <ballot_id>")
      quit(1)

    let action = args[1].toLowerAscii
    let ballotId = args[2]

    case action
    of "open":
      var options = ""
      var voters = "*"
      var ttlSec = 3600
      var i = 3
      while i < args.len:
        let a = args[i]
        if a.startsWith("--options="): options = a[10..^1]
        elif a == "--options" and i + 1 < args.len: options = args[i+1]; inc i
        elif a.startsWith("--voters="): voters = a[9..^1]
        elif a == "--voters" and i + 1 < args.len: voters = args[i+1]; inc i
        elif a.startsWith("--ttl="):
          ttlSec = parseRequiredInt(a[6..^1], "--ttl")
        elif a == "--ttl" and i + 1 < args.len:
          ttlSec = parseRequiredInt(args[i+1], "--ttl"); inc i
        elif not a.startsWith("-") and options == "":
          options = a
        inc i
      if options.len == 0:
        stderr.writeLine("Error: Missing --options for ballot open.")
        quit(1)
      doBallotOpen(cfg, ballotId, options, voters, ttlSec)

    of "cast", "vote":
      var choice = ""
      var voter = ""
      var i = 3
      while i < args.len:
        let a = args[i]
        if a.startsWith("--vote="): choice = a[7..^1]
        elif a == "--vote" and i + 1 < args.len: choice = args[i+1]; inc i
        elif a.startsWith("--choice="): choice = a[9..^1]
        elif a == "--choice" and i + 1 < args.len: choice = args[i+1]; inc i
        elif a.startsWith("--voter="): voter = a[8..^1]
        elif a == "--voter" and i + 1 < args.len: voter = args[i+1]; inc i
        elif not a.startsWith("-") and choice == "":
          choice = a
        inc i
      if choice.len == 0:
        stderr.writeLine("Error: Missing --vote for ballot cast.")
        quit(1)
      if voter.len == 0:
        voter = getActiveAgentName(cfg, "", fallbackDefault = false)
      if voter.len == 0:
        stderr.writeLine("Error: No voter name specified. Pass --voter <name>, run 'rhizo open <name>', or export RHIZO_AGENT_NAME=<name>.")
        quit(1)
      doBallotCast(cfg, ballotId, voter, choice)

    of "tally":
      var closeBallot = false
      var rawOutput = false
      var i = 3
      while i < args.len:
        let a = args[i]
        if a in ["--close", "-c"]: closeBallot = true
        elif a in ["--raw", "-r"]: rawOutput = true
        inc i
      doBallotTally(cfg, ballotId, closeBallot, rawOutput)

    of "status", "show":
      doBallotStatus(cfg, ballotId)

    else:
      stderr.writeLine("Unknown ballot action: " & action)
      stderr.writeLine("Usage: rhizo ballot <open|cast|tally|status> <ballot_id> [args...]")
      quit(1)

  of "leader":
    if args.len < 3:
      stderr.writeLine("Error: Missing leader action or role name.")
      stderr.writeLine("Usage:")
      stderr.writeLine("  rhizo leader acquire <role> [--lease <sec>] [--agent <name>]")
      stderr.writeLine("  rhizo leader renew <role> [--lease <sec>] [--agent <name>]")
      stderr.writeLine("  rhizo leader resign <role> [--agent <name>]")
      stderr.writeLine("  rhizo leader status <role>")
      quit(1)

    let action = args[1].toLowerAscii
    let role = args[2]

    var agentName = ""
    var leaseSec = 7200

    var i = 3
    while i < args.len:
      let a = args[i]
      if a.startsWith("--agent="): agentName = a[8..^1]
      elif a == "--agent" and i + 1 < args.len: agentName = args[i+1]; inc i
      elif a.startsWith("--lease="):
        leaseSec = parseRequiredInt(a[8..^1], "--lease")
      elif a == "--lease" and i + 1 < args.len:
        leaseSec = parseRequiredInt(args[i+1], "--lease"); inc i
      elif not a.startsWith("-"):
        leaseSec = parseRequiredInt(a, "lease")
      inc i

    if agentName.len == 0:
      agentName = getActiveAgentName(cfg, "", fallbackDefault = false)
    if agentName.len == 0 and action in ["acquire", "elect", "renew", "heartbeat", "resign", "release", "yield"]:
      stderr.writeLine("Error: No agent name specified. Pass --agent <name>, run 'rhizo open <name>', or export RHIZO_AGENT_NAME=<name>.")
      quit(1)

    case action
    of "acquire", "elect":
      doLeaderAcquire(cfg, role, agentName, leaseSec)
    of "renew", "heartbeat":
      doLeaderRenew(cfg, role, agentName, leaseSec)
    of "resign", "release", "yield":
      doLeaderResign(cfg, role, agentName)
    of "status", "show":
      doLeaderStatus(cfg, role)
    else:
      stderr.writeLine("Unknown leader action: " & action)
      stderr.writeLine("Usage: rhizo leader <acquire|renew|resign|status> <role> [args...]")
      quit(1)

  of "workflow", "dag":
    if args.len < 3:
      stderr.writeLine("Error: Missing workflow action or flow ID.")
      stderr.writeLine("Usage:")
      stderr.writeLine("  rhizo workflow define <flow_id> --steps <s1,s2,...> [--deps <c:p1,p2;...>] [--ttl <sec>]")
      stderr.writeLine("  rhizo workflow next <flow_id> [--raw]")
      stderr.writeLine("  rhizo workflow resolve <flow_id> <step> [--output <msg>] [--raw]")
      stderr.writeLine("  rhizo workflow fail <flow_id> <step> [--reason <msg>]")
      stderr.writeLine("  rhizo workflow status <flow_id> [--raw]")
      stderr.writeLine("  rhizo workflow export <flow_id> [output_file]")
      stderr.writeLine("  rhizo workflow import <flow_id> <file_or_json> [--ttl <sec>]")
      quit(1)

    let action = args[1].toLowerAscii
    let flowId = args[2]

    var steps = ""
    var deps = ""
    var ttlSec = 86400
    var stepName = ""
    var outputMsg = ""
    var reasonMsg = ""
    var rawOutput = false

    var posArgs: seq[string] = @[]
    var i = 3
    while i < args.len:
      let a = args[i]
      if a.startsWith("--steps="): steps = a[8..^1]
      elif a == "--steps" and i + 1 < args.len: steps = args[i+1]; inc i
      elif a.startsWith("--deps="): deps = a[7..^1]
      elif a == "--deps" and i + 1 < args.len: deps = args[i+1]; inc i
      elif a.startsWith("--ttl="):
        ttlSec = parseRequiredInt(a[6..^1], "--ttl")
      elif a == "--ttl" and i + 1 < args.len:
        ttlSec = parseRequiredInt(args[i+1], "--ttl"); inc i
      elif a.startsWith("--output="): outputMsg = a[9..^1]
      elif a == "--output" and i + 1 < args.len: outputMsg = args[i+1]; inc i
      elif a.startsWith("--reason="): reasonMsg = a[9..^1]
      elif a == "--reason" and i + 1 < args.len: reasonMsg = args[i+1]; inc i
      elif a == "--raw": rawOutput = true
      elif not a.startsWith("-"):
        posArgs.add(a)
      inc i

    case action
    of "define", "create":
      doWorkflowDefine(cfg, flowId, steps, deps, ttlSec)
    of "next", "ready":
      doWorkflowNext(cfg, flowId, rawOutput)
    of "resolve", "complete":
      if posArgs.len > 0: stepName = posArgs[0]
      if stepName.len == 0:
        stderr.writeLine("Error: Missing step name to resolve.")
        quit(1)
      doWorkflowResolve(cfg, flowId, stepName, outputMsg, rawOutput)
    of "fail":
      if posArgs.len > 0: stepName = posArgs[0]
      if stepName.len == 0:
        stderr.writeLine("Error: Missing step name to fail.")
        quit(1)
      doWorkflowFail(cfg, flowId, stepName, reasonMsg)
    of "status", "show":
      doWorkflowStatus(cfg, flowId, rawOutput)
    of "export", "dump":
      let outPath = if posArgs.len > 0: posArgs[0] else: ""
      doWorkflowExport(cfg, flowId, outPath)
    of "import", "load":
      let inPayload = if posArgs.len > 0: posArgs[0] else: ""
      if inPayload.len == 0:
        stderr.writeLine("Error: Missing workflow payload or file to import.")
        stderr.writeLine("Usage: rhizo workflow import <flow_id> <file_or_json> [--ttl <sec>]")
        quit(1)
      doWorkflowImport(cfg, flowId, inPayload, ttlSec)
    else:
      stderr.writeLine("Unknown workflow action: " & action)
      stderr.writeLine("Usage: rhizo workflow <define|next|resolve|fail|status|export|import> <flow_id> [args...]")
      quit(1)

  of "sweep":
    var dryRun = false
    var rawOutput = false
    var targetProject = ""
    var i = 1
    while i < args.len:
      let a = args[i]
      if a == "--dry-run" or a == "-n": dryRun = true
      elif a == "--raw": rawOutput = true
      elif a in ["-a", "--all", "--all-projects", "--global"]: targetProject = "*"
      elif a.startsWith("--project="): targetProject = a[10..^1]
      elif (a == "--project" or a == "-p") and i + 1 < args.len: targetProject = args[i+1]; inc i
      elif not a.startsWith("-"): targetProject = a
      inc i
    doSweep(cfg, dryRun, rawOutput, targetProject)

  of "status":
    var state = ""
    var activity = ""
    var explicitName = ""
    var rearmListen = false
    var listenTimeout = -1
    var i = 1
    while i < args.len:
      let a = args[i]
      if a in ["--listen", "-l"]:
        rearmListen = true
      elif a.startsWith("--listen="):
        rearmListen = true
        try: listenTimeout = parseInt(a[9..^1])
        except ValueError:
          stderr.writeLine("Error: Invalid integer for --listen: '" & a[9..^1] & "'")
          quit(1)
      elif a.startsWith("--listen-timeout="):
        rearmListen = true
        try: listenTimeout = parseInt(a[17..^1])
        except ValueError:
          stderr.writeLine("Error: Invalid integer for --listen-timeout: '" & a[17..^1] & "'")
          quit(1)
      elif a == "--listen-timeout" and i + 1 < args.len:
        rearmListen = true
        try: listenTimeout = parseInt(args[i+1])
        except ValueError:
          stderr.writeLine("Error: Invalid integer for --listen-timeout: '" & args[i+1] & "'")
          quit(1)
        inc i
      elif not a.startsWith("-"):
        if state.len == 0: state = a
        elif activity.len == 0: activity = a
        elif explicitName.len == 0: explicitName = a
      inc i

    if state.len == 0:
      stderr.writeLine("Error: Missing state argument for status command.")
      stderr.writeLine("Usage: rhizo status <idle|busy|error> [activity_text] [name] [--listen/-l]")
      quit(1)

    let name = getActiveAgentName(cfg, explicitName, fallbackDefault = false)
    if name.len == 0:
      stderr.writeLine("Error: No agent name specified. Run 'rhizo open <name>', pass the agent name, or export RHIZO_AGENT_NAME=<name>.")
      quit(1)

    let res = doStatus(cfg, name, state, activity)
    if not rearmListen:
      echo res
    else:
      stderr.writeLine("[RHIZO STATUS] " & res)
      let (alreadyListening, existingPid, existingHost, _) = getActiveListenerInfo(cfg, name)
      if alreadyListening:
        stderr.writeLine("[RHIZO LISTENER] Listener already active for agent '" & name & "' (PID " & $existingPid & " on " & existingHost & "). Skipping duplicate listener.")
      else:
        stderr.writeLine("[RHIZO LISTENER] Entering listening mode for agent '" & name & "'...")
        doListen(cfg, name, listenTimeout)

  of "lock":
    if args.len < 2:
      stderr.writeLine("Error: Missing lock name.")
      stderr.writeLine("Usage: rhizo lock <lock_name> [ttl_sec] [--fencing] [--raw] [--global-lock]")
      stderr.writeLine("       rhizo lock verify <lock_name> [--global-lock]")
      quit(1)
    if args[1] == "verify":
      if args.len < 3:
        stderr.writeLine("Error: Missing lock name to verify.")
        stderr.writeLine("Usage: rhizo lock verify <lock_name> [--global-lock]")
        quit(1)
      let lockName = args[2]
      var globalLock = false
      var i = 3
      while i < args.len:
        let a = args[i]
        if a in ["--global-lock", "--global"]: globalLock = true
        inc i
      let (ok, msg) = doLockVerify(cfg, lockName, globalLock)
      echo msg
      if not ok: quit(1)
      quit(0)
    let lockName = args[1]
    var ttl = 30
    var withFencing = false
    var rawOutput = false
    var globalLock = false
    var i = 2
    while i < args.len:
      let a = args[i]
      if a == "--fencing" or a == "-f": withFencing = true
      elif a == "--raw": rawOutput = true
      elif a in ["--global-lock", "--global"]: globalLock = true
      elif not a.startsWith("-"):
        ttl = parseRequiredInt(a, "lock ttl")
      inc i
    let (msg, code) = doLock(cfg, lockName, ttl, withFencing, rawOutput, globalLock = globalLock)
    if code != 0:
      stderr.writeLine(msg)
      quit(code)
    echo msg

  of "unlock":
    if args.len < 2:
      stderr.writeLine("Error: Missing lock name.")
      stderr.writeLine("Usage: rhizo unlock <lock_name> [--global-lock]")
      quit(1)
    let lockName = args[1]
    var globalLock = false
    var i = 2
    while i < args.len:
      let a = args[i]
      if a in ["--global-lock", "--global"]: globalLock = true
      inc i
    let (msg, code) = doUnlock(cfg, lockName, globalLock = globalLock)
    if code != 0:
      stderr.writeLine(msg)
      quit(code)
    echo msg

  of "migrate-keys":
    var targetProject = cfg.project
    var dryRun = false
    var i = 1
    while i < args.len:
      let a = args[i]
      if a.startsWith("--project="): targetProject = a[10..^1]
      elif (a == "--project" or a == "-p") and i + 1 < args.len: targetProject = args[i+1]; inc i
      elif a in ["--dry-run", "-n"]: dryRun = true
      elif not a.startsWith("-"): targetProject = a
      inc i
    echo doMigrateKeys(cfg, targetProject, dryRun)

  of "pub", "publish":
    if args.len < 3:
      stderr.writeLine("Error: Missing arguments for pub command.")
      stderr.writeLine("Usage: rhizo pub <channel> <message>")
      quit(1)
    let channel = args[1]
    let message = args[2]
    echo doPub(cfg, channel, message)

  of "sub", "subscribe":
    if args.len < 2:
      stderr.writeLine("Error: Missing channel name for sub command.")
      stderr.writeLine("Usage: rhizo sub <channel> [timeout_sec]")
      quit(1)
    let channel = args[1]
    var timeout = -1
    if args.len > 2:
      timeout = parseRequiredInt(args[2], "sub timeout")
    doSub(cfg, channel, timeout)

  of "guide":
    if args.len < 2:
      stderr.writeLine("Error: Missing guide action.")
      stderr.writeLine("Usage: rhizo guide <install|uninstall|check> [path]")
      quit(1)
    let action = args[1].toLowerAscii
    let target = if args.len > 2: args[2] else: "AGENTS.md"
    case action
    of "install", "i", "add":
      let (ok, msg) = installGuide(target)
      if ok:
        echo msg
      else:
        stderr.writeLine(msg)
        quit(1)
    of "uninstall", "u", "remove", "rm":
      let (ok, msg) = uninstallGuide(target)
      if ok:
        echo msg
      else:
        stderr.writeLine(msg)
        quit(1)
    of "check", "status":
      let st = checkGuide(target)
      case st
      of gsInstalled:
        echo "[INSTALLED] Rhizo Guide is installed in: " & target
      of gsNotFound:
        echo "[NOT FOUND] Rhizo Guide not found in: " & target
      of gsMalformed:
        stderr.writeLine("[MALFORMED] Unbalanced markers found in: " & target)
        quit(1)
      of gsFileMissing:
        echo "[MISSING] Target file does not exist: " & target
    else:
      stderr.writeLine("Error: Unknown guide action: '" & action & "'")
      stderr.writeLine("Usage: rhizo guide <install|uninstall|check> [path]")
      quit(1)

  of "task":
    if args.len < 2:
      stderr.writeLine("Usage: rhizo task <create|claim|progress|gate-report|complete|yield|current|sweep|get|list> [args...]")
      quit(1)
    let action = args[1].toLowerAscii
    case action
    of "create":
      var taskId = ""
      var title = ""
      var deliverable = ""
      var spec = ""
      var dependsOn = ""
      var target = ""
      var fencingKeys = ""
      var requireRaw = ""
      var i = 2
      while i < args.len:
        let a = args[i]
        if a.startsWith("--title="): title = a[8..^1]
        elif a == "--title" and i + 1 < args.len: title = args[i+1]; inc i
        elif a.startsWith("--deliverable="): deliverable = a[14..^1]
        elif a == "--deliverable" and i + 1 < args.len: deliverable = args[i+1]; inc i
        elif a.startsWith("--spec="): spec = resolveVal(a[7..^1])
        elif a == "--spec" and i + 1 < args.len: spec = resolveVal(args[i+1]); inc i
        elif a.startsWith("--depends-on="): dependsOn = a[13..^1]
        elif a == "--depends-on" and i + 1 < args.len: dependsOn = args[i+1]; inc i
        elif a.startsWith("--target="): target = a[9..^1]
        elif a == "--target" and i + 1 < args.len: target = args[i+1]; inc i
        elif a.startsWith("--assignee="): target = a[11..^1]
        elif a == "--assignee" and i + 1 < args.len: target = args[i+1]; inc i
        elif a.startsWith("--worker="): target = a[9..^1]
        elif a == "--worker" and i + 1 < args.len: target = args[i+1]; inc i
        elif a.startsWith("--fencing-keys="): fencingKeys = a[15..^1]
        elif a == "--fencing-keys" and i + 1 < args.len: fencingKeys = args[i+1]; inc i
        elif a.startsWith("--require="):
          let val = a[10..^1]
          if requireRaw.len > 0: requireRaw &= "," & val else: requireRaw = val
        elif a == "--require" and i + 1 < args.len:
          let val = args[i+1]
          if requireRaw.len > 0: requireRaw &= "," & val else: requireRaw = val
          inc i
        elif not a.startsWith("-"):
          if taskId.len == 0: taskId = a
          elif title.len == 0: title = a
        else:
          stderr.writeLine("Error: Unknown flag '" & a & "' for 'rhizo task create'. Valid flags: --title, --deliverable, --spec, --depends-on, --target, --assignee, --worker, --fencing-keys, --require")
          quit(2)
        inc i
      if taskId.len == 0:
        stderr.writeLine("Error: Missing task id. Usage: rhizo task create <id> --title <title> [--deliverable <deliv>] [--spec <spec>] [--depends-on <ids>] [--target <worker|queue>] [--require <spec>]")
        quit(1)
      var requiresJson = ""
      if requireRaw.len > 0:
        try:
          requiresJson = $parseAffinitySpec(requireRaw)
        except ValueError as e:
          stderr.writeLine("Error: Invalid --require spec: " & e.msg)
          quit(2)
      let res = doTask(cfg, "create", [taskId, title, deliverable, spec, dependsOn, target, fencingKeys, requiresJson])
      if res.startsWith("ERR"):
        stderr.writeLine(res)
        quit(1)
      doAuditLog(cfg, getActiveAgentName(cfg, fallbackDefault = true), "task.create", taskId & " - " & title)
      autoSowGardenTask(taskId, title)
      let taskCreator = getActiveAgentName(cfg, fallbackDefault = true)
      let taskRecipient = if target.len > 0: target else: "queue"
      var taskRecipArr = newJArray()
      taskRecipArr.add(%taskRecipient)
      appendJournalEntry(
        event = "message_sent",
        source = "rhizo",
        project = cfg.project,
        taskId = taskId,
        agent = taskCreator,
        harness = detectHarness(cfg),
        conversationId = getEnv("ANTIGRAVITY_CONVERSATION_ID", "").strip(),
        summary = "Created task " & taskId & (if title.len > 0: ": " & title else: ""),
        details = %*{
          "from": taskCreator,
          "to": taskRecipient,
          "recipients": taskRecipArr,
          "subject": title,
          "task_id": taskId,
          "instructions": truncatePreview(if spec.len > 0: spec else: deliverable, 500),
          "kind": "task_create"
        },
        redisUrl = cfg.redisUrl,
        redisPrefix = cfg.prefix
      )
      try:
        let node = parseJson(res)
        let st = node.getOrDefault("state").getStr("QUEUED")
        echo "CREATED task '" & taskId & "' (state: " & st & ")"
      except CatchableError:
        echo "CREATED task '" & taskId & "'"

    of "claim":
      var taskId = ""
      var worker = ""
      var leaseSec = 300
      var strandPath = ""
      var noVine = false
      var i = 2
      while i < args.len:
        let a = args[i]
        if a.startsWith("--worker="): worker = a[9..^1]
        elif (a == "--worker" or a == "--agent") and i + 1 < args.len: worker = args[i+1]; inc i
        elif a.startsWith("--agent="): worker = a[8..^1]
        elif a.startsWith("--lease="): leaseSec = parseRequiredInt(a[8..^1], "--lease")
        elif a == "--lease" and i + 1 < args.len: leaseSec = parseRequiredInt(args[i+1], "--lease"); inc i
        elif a.startsWith("--strand="): strandPath = a[9..^1]
        elif a == "--strand" and i + 1 < args.len: strandPath = args[i+1]; inc i
        elif a == "--no-vine": noVine = true
        elif not a.startsWith("-"):
          if taskId.len == 0: taskId = a
          elif worker.len == 0: worker = a
        else:
          stderr.writeLine("Error: Unknown flag '" & a & "' for 'rhizo task claim'. Valid flags: --worker, --agent, --lease, --strand, --no-vine")
          quit(2)
        inc i
      if taskId.len == 0:
        stderr.writeLine("Error: Missing task id. Usage: rhizo task claim <id> [--worker <worker>] [--lease <sec>] [--strand <path>] [--no-vine]")
        quit(1)
      if worker.len == 0:
        worker = getActiveAgentName(cfg, fallbackDefault = false)
      if worker.len == 0:
        stderr.writeLine("Error: Cannot determine worker name for task claim. Pass '--worker <name>' or export RHIZO_AGENT_NAME=<name>.")
        quit(1)

      # Auto-provision Vine strand if vine is available and not disabled
      if not noVine and strandPath.len == 0:
        let vineExe = findExe("vine")
        if vineExe.len == 0:
          stderr.writeLine("Error: 'vine' binary not found in PATH. To claim without Vine strand isolation, pass '--no-vine' or specify an existing strand with '--strand <path>'.")
          quit(1)

        let (vOut, vCode) =
          when defined(windows):
            execCmdEx("cmd.exe /c " & quoteShell(vineExe) & " new " & quoteShell(taskId))
          else:
            execCmdEx(quoteShell(vineExe) & " new " & quoteShell(taskId))
        if vCode != 0:
          stderr.writeLine("Error: 'vine new " & taskId & "' failed (exit " & $vCode & "):\n" & vOut.strip())
          quit(vCode)

        try:
          let vJson = parseJson(vOut.strip())
          if vJson.hasKey("strand_path") and vJson["strand_path"].kind == JString and vJson["strand_path"].getStr().len > 0:
            strandPath = canonicalizePath(vJson["strand_path"].getStr())
          elif vJson.hasKey("path") and vJson["path"].kind == JString and vJson["path"].getStr().len > 0:
            strandPath = canonicalizePath(vJson["path"].getStr())
          else:
            stderr.writeLine("Error: Vine output missing valid 'strand_path':\n" & vOut.strip())
            quit(1)
        except CatchableError as e:
          stderr.writeLine("Error: Failed to parse Vine output as JSON: " & e.msg & "\nOutput: " & vOut.strip())
          quit(1)

        if not dirExists(strandPath):
          stderr.writeLine("Error: Provisioned strand path does not exist on disk: " & strandPath)
          quit(1)
        stderr.writeLine("[VINE] Provisioned isolated strand: " & strandPath)
      elif strandPath.len > 0:
        strandPath = canonicalizePath(strandPath)
        if not dirExists(strandPath):
          stderr.writeLine("Error: Specified strand path does not exist on disk: " & strandPath)
          quit(1)

      let res = doTask(cfg, "claim", [taskId, worker, $leaseSec, strandPath])
      if res.startsWith("ERR"):
        stderr.writeLine(res)
        quit(1)

      if worker.len > 0 and isCryptoAvailable():
        let privKey = loadSessionPrivKey(worker)
        if privKey.len == 64:
          let taskClaimPayload = "task_claim:" & taskId.toLowerAscii() & "|" & worker.toLowerAscii()
          let taskClaimSig = signPayload(privKey, taskClaimPayload)
          if taskClaimSig.len > 0:
            try:
              var client = connectRedis(cfg.redisUrl)
              defer: (try: client.close() except CatchableError: discard)
              discard client.hSet(cfg.prefix & "task:" & taskId.toLowerAscii(), "claim_sig", taskClaimSig)
              discard client.hSet(cfg.prefix & "task:" & taskId.toLowerAscii(), "claim_worker", worker)
            except CatchableError:
              discard

      doAuditLog(cfg, worker, "task.claim", taskId & " (lease " & $leaseSec & "s)")
      if strandPath.len > 0:
        echo "CLAIMED task '" & taskId & "' for worker '" & worker & "' (lease: " & $leaseSec & "s, strand: " & strandPath & ")"
      else:
        echo "CLAIMED task '" & taskId & "' for worker '" & worker & "' (lease: " & $leaseSec & "s)"

    of "verify":
      if args.len < 3:
        stderr.writeLine("Error: Missing task id.")
        stderr.writeLine("Usage: rhizo task verify <id>")
        quit(1)
      let taskId = args[2]
      let (ok, msg) = doTaskVerify(cfg, taskId)
      echo msg
      if not ok: quit(1)
      quit(0)

    of "progress":
      var taskId = ""
      var progressText = ""
      var renewSec = 300
      var worker = ""
      var i = 2
      while i < args.len:
        let a = args[i]
        if a.startsWith("--progress="): progressText = a[11..^1]
        elif a == "--progress" and i + 1 < args.len: progressText = args[i+1]; inc i
        elif a.startsWith("--renew="): renewSec = parseRequiredInt(a[8..^1], "--renew")
        elif a == "--renew" and i + 1 < args.len: renewSec = parseRequiredInt(args[i+1], "--renew"); inc i
        elif a.startsWith("--worker="): worker = a[9..^1]
        elif a == "--worker" and i + 1 < args.len: worker = args[i+1]; inc i
        elif not a.startsWith("-"):
          if taskId.len == 0: taskId = a
          elif progressText.len == 0: progressText = a
        else:
          stderr.writeLine("Error: Unknown flag '" & a & "' for 'rhizo task progress'. Valid flags: --progress, --renew, --worker")
          quit(2)
        inc i
      if taskId.len == 0:
        stderr.writeLine("Error: Missing task id. Usage: rhizo task progress <id> --progress <text> [--renew <sec>]")
        quit(1)
      if worker.len == 0:
        worker = getActiveAgentName(cfg, fallbackDefault = false)
      let res = doTask(cfg, "progress", [taskId, worker, progressText, $renewSec])
      if res.startsWith("ERR"):
        stderr.writeLine(res)
        quit(1)
      doAuditLog(cfg, worker, "task.progress", taskId & ": " & progressText)
      echo "UPDATED progress on task '" & taskId & "'"

    of "gate-report":
      var taskId = ""
      var worker = ""
      var gateToken = ""
      var strandPath = ""
      var i = 2
      while i < args.len:
        let a = args[i]
        if a.startsWith("--worker="): worker = a[9..^1]
        elif a == "--worker" and i + 1 < args.len: worker = args[i+1]; inc i
        elif a.startsWith("--gate-token="): gateToken = a[13..^1]
        elif a == "--gate-token" and i + 1 < args.len: gateToken = args[i+1]; inc i
        elif a.startsWith("--token="): gateToken = a[8..^1]
        elif a == "--token" and i + 1 < args.len: gateToken = args[i+1]; inc i
        elif a.startsWith("--strand="): strandPath = a[9..^1]
        elif a == "--strand" and i + 1 < args.len: strandPath = args[i+1]; inc i
        elif not a.startsWith("-"):
          if taskId.len == 0: taskId = a
          elif gateToken.len == 0: gateToken = a
        else:
          stderr.writeLine("Error: Unknown flag '" & a & "' for 'rhizo task gate-report'. Valid flags: --worker, --token, --gate-token, --strand")
          quit(2)
        inc i
      if taskId.len == 0 or gateToken.len == 0:
        stderr.writeLine("Error: Missing task id or gate token. Usage: rhizo task gate-report <id> --token <token> [--strand <path>]")
        quit(1)
      if worker.len == 0:
        worker = getActiveAgentName(cfg, fallbackDefault = false)
      let res = doTask(cfg, "gate-report", [taskId, worker, gateToken, strandPath])
      if res.startsWith("ERR"):
        stderr.writeLine(res)
        quit(1)
      echo "REPORTED gate pass for task '" & taskId & "' (token: " & gateToken & ", state: READY_TO_WEAVE)"

    of "complete":
      var taskId = ""
      var worker = ""
      var gateToken = ""
      var weave = false
      var skipGate = false
      var i = 2
      while i < args.len:
        let a = args[i]
        if a.startsWith("--worker="): worker = a[9..^1]
        elif (a == "--worker" or a == "--agent") and i + 1 < args.len: worker = args[i+1]; inc i
        elif a.startsWith("--agent="): worker = a[8..^1]
        elif a.startsWith("--gate-token="): gateToken = a[13..^1]
        elif (a == "--gate-token" or a == "--token") and i + 1 < args.len: gateToken = args[i+1]; inc i
        elif a.startsWith("--token="): gateToken = a[8..^1]
        elif a == "--weave": weave = true
        elif a == "--skip-gate": skipGate = true
        elif not a.startsWith("-"):
          if taskId.len == 0: taskId = a
        else:
          stderr.writeLine("Error: Unknown flag '" & a & "' for 'rhizo task complete'. Valid flags: --worker, --agent, --gate-token, --token, --weave, --skip-gate")
          quit(2)
        inc i
      if taskId.len == 0:
        stderr.writeLine("Error: Missing task id. Usage: rhizo task complete <id> [--weave] [--skip-gate]")
        quit(1)
      if worker.len == 0:
        worker = getActiveAgentName(cfg, fallbackDefault = false)

      # Check Vine Three-Key gate if strand was registered
      let taskDataStr = doTask(cfg, "get", [taskId])
      var strandPath = ""
      try:
        let td = parseJson(taskDataStr)
        strandPath = td.getOrDefault("strand_path").getStr("")
      except CatchableError:
        discard

      let res = doTaskComplete(cfg, taskId, worker, gateToken, strandPath, weave, skipGate)
      try:
        let cNode = parseJson(res)
        let unblockedCount = cNode.getOrDefault("unblocked_count").getInt(0)
        if unblockedCount > 0:
          echo "COMPLETED task '" & taskId & "' (automatically unblocked " & $unblockedCount & " dependent task(s))"
        else:
          echo "COMPLETED task '" & taskId & "'"
      except CatchableError:
        echo "COMPLETED task '" & taskId & "'"

    of "yield", "abandon":
      var taskId = ""
      var worker = ""
      var reason = ""
      var i = 2
      while i < args.len:
        let a = args[i]
        if a.startsWith("--reason="): reason = a[9..^1]
        elif a == "--reason" and i + 1 < args.len: reason = args[i+1]; inc i
        elif a.startsWith("--worker="): worker = a[9..^1]
        elif a == "--worker" and i + 1 < args.len: worker = args[i+1]; inc i
        elif not a.startsWith("-"):
          if taskId.len == 0: taskId = a
          elif reason.len == 0: reason = a
        else:
          stderr.writeLine("Error: Unknown flag '" & a & "' for 'rhizo task yield'. Valid flags: --reason, --worker")
          quit(2)
        inc i
      if taskId.len == 0:
        stderr.writeLine("Error: Missing task id. Usage: rhizo task yield <id> [--reason <reason>]")
        quit(1)
      if worker.len == 0:
        worker = getActiveAgentName(cfg, fallbackDefault = false)
      let res = doTask(cfg, "yield", [taskId, worker, reason])
      if res.startsWith("ERR"):
        stderr.writeLine(res)
        quit(1)

      let yieldTaskFile = currentTaskFilePath(worker)
      if fileExists(yieldTaskFile):
        try: removeFile(yieldTaskFile) except CatchableError: discard
      let legacyYieldFile = currentTaskFilePath("")
      if fileExists(legacyYieldFile):
        try: removeFile(legacyYieldFile) except CatchableError: discard

      doAuditLog(cfg, worker, "task.yield", taskId & (if reason.len > 0: ": " & reason else: ""))
      echo "YIELDED task '" & taskId & "'"

    of "current":
      var worker = ""
      var jsonOut = false
      var i = 2
      while i < args.len:
        let a = args[i]
        if a == "--json": jsonOut = true
        elif a.startsWith("--worker="): worker = a[9..^1]
        elif a == "--worker" and i + 1 < args.len: worker = args[i+1]; inc i
        elif not a.startsWith("-"):
          if worker.len == 0: worker = a
        else:
          stderr.writeLine("Error: Unknown flag '" & a & "' for 'rhizo task current'. Valid flags: --worker, --json")
          quit(2)
        inc i
      if worker.len == 0:
        worker = getActiveAgentName(cfg, fallbackDefault = false)
      let res = doTask(cfg, "current", [worker])
      if jsonOut:
        echo res
      else:
        try:
          let node = parseJson(res)
          if node.len == 0:
            echo "No active task for @" & worker & "."
          else:
            echo "Active Task for @" & worker & ":"
            for k, v in node.pairs:
              echo "  " & k.alignLeft(16) & ": " & v.getStr($v)
        except CatchableError:
          echo res

    of "sweep":
      var jsonOut = false
      for a in args[2..^1]:
        if a in ["--json", "-j"]: jsonOut = true
        else:
          stderr.writeLine("Error: Unknown flag '" & a & "' for 'rhizo task sweep'. Valid flags: --json, -j")
          quit(2)
      let res = doTask(cfg, "sweep", [])
      if jsonOut:
        echo res
      else:
        try:
          let node = parseJson(res)
          if node.len == 0:
            echo "Zero stalled tasks found. All task leases healthy."
          else:
            echo "Swept " & $node.len & " stalled/orphaned task(s):"
            for item in node:
              echo "  Task: " & item.getOrDefault("id").getStr("") & " -> " & item.getOrDefault("new_state").getStr("")
        except CatchableError:
          echo res

    of "get":
      if args.len < 3:
        stderr.writeLine("Usage: rhizo task get <id> [--json]")
        quit(1)
      let taskId = args[2]
      var jsonOut = false
      for a in args[3..^1]:
        if a in ["--json", "-j"]: jsonOut = true
        else:
          stderr.writeLine("Error: Unknown flag '" & a & "' for 'rhizo task get'. Valid flags: --json, -j")
          quit(2)
      let res = doTask(cfg, "get", [taskId])
      if jsonOut:
        echo res
      else:
        try:
          let node = parseJson(res)
          if node.len == 0:
            echo "Task '" & taskId & "' not found."
          else:
            for k, v in node.pairs:
              echo k.alignLeft(16) & ": " & v.getStr($v)
        except CatchableError:
          echo res

    of "list":
      var jsonOut = false
      var stateFilter = ""
      var i = 2
      while i < args.len:
        let a = args[i]
        if a in ["--json", "-j"]: jsonOut = true
        elif a.startsWith("--state="): stateFilter = a[8..^1]
        elif a == "--state" and i + 1 < args.len: stateFilter = args[i+1]; inc i
        elif not a.startsWith("-"):
          if stateFilter.len == 0: stateFilter = a
        else:
          stderr.writeLine("Error: Unknown flag '" & a & "' for 'rhizo task list'. Valid flags: --state, --json, -j")
          quit(2)
        inc i
      let res = doTask(cfg, "list", [stateFilter])
      if jsonOut:
        echo res
      else:
        echo formatTasksTable(res)

    of "roadmap":
      var passArgs: seq[string] = @[]
      for a in args[2..^1]: passArgs.add(quoteShell(a))
      var gOut = ""
      var gCode = 1
      try:
        let (outp, code) = execCmdEx("garden roadmap " & passArgs.join(" "))
        gOut = outp
        gCode = code
      except CatchableError:
        gCode = 1
      if gCode == 0:
        echo gOut.strip()
        quit(0)
      var jsonOut = false
      for a in args[2..^1]:
        if a in ["--json", "-j"]: jsonOut = true
      let res = doTask(cfg, "list", [])
      if jsonOut: echo res
      else: echo formatTasksTable(res)
      quit(0)

    else:
      stderr.writeLine("Unknown task action: '" & action & "'. Valid actions: create, claim, progress, gate-report, complete, yield, current, sweep, get, list, roadmap")
      quit(1)

  of "decision":
    if args.len < 2:
      stderr.writeLine("Usage: rhizo decision <propose|approve|reject|verify|get|list> [args...]")
      quit(1)
    let action = args[1].toLowerAscii
    case action
    of "propose":
      var decId = ""
      var title = ""
      var summary = ""
      var proposedBy = ""
      var i = 2
      while i < args.len:
        let a = args[i]
        if a.startsWith("--title="): title = a[8..^1]
        elif a == "--title" and i + 1 < args.len: title = args[i+1]; inc i
        elif a.startsWith("--summary="): summary = resolveVal(a[10..^1])
        elif a == "--summary" and i + 1 < args.len: summary = resolveVal(args[i+1]); inc i
        elif a.startsWith("--by="): proposedBy = a[5..^1]
        elif a == "--by" and i + 1 < args.len: proposedBy = args[i+1]; inc i
        elif not a.startsWith("-"):
          if decId.len == 0: decId = a
          elif title.len == 0: title = a
        inc i
      if decId.len == 0:
        stderr.writeLine("Error: Missing decision id. Usage: rhizo decision propose <id> --title <title> [--summary <sum>]")
        quit(1)
      if proposedBy.len == 0:
        proposedBy = getActiveAgentName(cfg, fallbackDefault = true)
      let res = doDecision(cfg, "propose", [decId, title, summary, proposedBy])
      if res.startsWith("ERR"):
        stderr.writeLine(res)
        quit(1)
      doAuditLog(cfg, proposedBy, "decision.propose", decId & " - " & title)
      echo "PROPOSED decision '" & decId & "'"

    of "approve":
      var decId = ""
      var note = ""
      var i = 2
      while i < args.len:
        let a = args[i]
        if a.startsWith("--note="): note = a[7..^1]
        elif a == "--note" and i + 1 < args.len: note = args[i+1]; inc i
        elif not a.startsWith("-"):
          if decId.len == 0: decId = a
          elif note.len == 0: note = a
        inc i
      if decId.len == 0:
        stderr.writeLine("Error: Missing decision id. Usage: rhizo decision approve <id> [--note <note>]")
        quit(1)
      let res = doDecision(cfg, "approve", [decId, note])
      if res.startsWith("ERR"):
        stderr.writeLine(res)
        quit(1)
      doAuditLog(cfg, "operator", "decision.approve", decId & (if note.len > 0: ": " & note else: ""))
      echo "APPROVED decision '" & decId & "' by operator"

    of "reject":
      var decId = ""
      var reason = ""
      var i = 2
      while i < args.len:
        let a = args[i]
        if a.startsWith("--reason="): reason = a[9..^1]
        elif a == "--reason" and i + 1 < args.len: reason = args[i+1]; inc i
        elif not a.startsWith("-"):
          if decId.len == 0: decId = a
          elif reason.len == 0: reason = a
        inc i
      if decId.len == 0:
        stderr.writeLine("Error: Missing decision id. Usage: rhizo decision reject <id> [--reason <reason>]")
        quit(1)
      let res = doDecision(cfg, "reject", [decId, reason])
      if res.startsWith("ERR"):
        stderr.writeLine(res)
        quit(1)
      doAuditLog(cfg, "operator", "decision.reject", decId & (if reason.len > 0: ": " & reason else: ""))
      echo "REJECTED decision '" & decId & "' by operator"

    of "verify":
      if args.len < 3:
        stderr.writeLine("Usage: rhizo decision verify <id>")
        quit(1)
      let decId = args[2]
      let status = doDecision(cfg, "verify", [decId]).strip()
      echo status
      if status == "APPROVED":
        quit(0)
      else:
        quit(1)

    of "get":
      if args.len < 3:
        stderr.writeLine("Usage: rhizo decision get <id> [--json]")
        quit(1)
      let decId = args[2]
      var jsonOut = false
      for a in args[3..^1]:
        if a in ["--json", "-j"]: jsonOut = true
        else:
          stderr.writeLine("Error: Unknown flag '" & a & "' for 'rhizo decision get'. Valid flags: --json, -j")
          quit(2)
      let res = doDecision(cfg, "get", [decId])
      if jsonOut:
        echo res
      else:
        try:
          let node = parseJson(res)
          if node.len == 0:
            echo "Decision '" & decId & "' not found."
          else:
            for k, v in node.pairs:
              echo k.alignLeft(16) & ": " & v.getStr($v)
        except CatchableError:
          echo res

    of "list":
      var jsonOut = false
      for a in args[2..^1]:
        if a == "--json": jsonOut = true
      let res = doDecision(cfg, "list", [])
      if jsonOut:
        echo res
      else:
        echo formatDecisionsTable(res)

    else:
      stderr.writeLine("Unknown decision action: '" & action & "'. Valid actions: propose, approve, reject, verify, get, list")
      quit(1)

  of "audit":
    if args.len < 2:
      stderr.writeLine("Usage: rhizo audit <log|list> [args...]")
      quit(1)
    let action = args[1].toLowerAscii
    case action
    of "log":
      var actionName = ""
      var details = ""
      var actor = ""
      var i = 2
      while i < args.len:
        let a = args[i]
        if a.startsWith("--action="): actionName = a[9..^1]
        elif a == "--action" and i + 1 < args.len: actionName = args[i+1]; inc i
        elif a.startsWith("--details="): details = a[10..^1]
        elif a == "--details" and i + 1 < args.len: details = args[i+1]; inc i
        elif a.startsWith("--actor="): actor = a[8..^1]
        elif a == "--actor" and i + 1 < args.len: actor = args[i+1]; inc i
        elif not a.startsWith("-"):
          if actionName.len == 0: actionName = a
          elif details.len == 0: details = a
        inc i
      if actionName.len == 0:
        stderr.writeLine("Error: Missing action name. Usage: rhizo audit log --action <name> --details <details> [--actor <actor>]")
        quit(1)
      if actor.len == 0:
        actor = getActiveAgentName(cfg, fallbackDefault = true)
      doAuditLog(cfg, actor, actionName, details)
      echo "AUDIT LOGGED: " & actionName

    of "list":
      var limit = 50
      var jsonOut = false
      var i = 2
      while i < args.len:
        let a = args[i]
        if a.startsWith("--limit="): limit = parseRequiredInt(a[8..^1], "--limit")
        elif a == "--limit" and i + 1 < args.len: limit = parseRequiredInt(args[i+1], "--limit"); inc i
        elif a == "--json": jsonOut = true
        inc i
      let res = doAuditList(cfg, limit)
      if jsonOut:
        echo res
      else:
        echo formatAuditTable(res)

    else:
      stderr.writeLine("Unknown audit action: '" & action & "'. Valid actions: log, list")
      quit(1)

  of "time":
    if args.len < 2:
      stderr.writeLine("Usage: rhizo time <advance|reset|get> [seconds]")
      quit(1)
    let action = args[1].toLowerAscii
    var client = connectRedis(cfg.redisUrl)
    defer:
      try: client.close() except CatchableError: discard
    case action
    of "advance":
      if args.len < 3:
        stderr.writeLine("Error: Missing seconds to advance. Usage: rhizo time advance <seconds>")
        quit(1)
      let sec = parseRequiredInt(args[2], "time advance seconds")
      let key = cfg.prefix & "mock_time_offset"
      let cur = try:
        let v = client.get(key)
        if v != redisNil and v.len > 0: parseInt(v) else: 0
      except CatchableError: 0
      let nextVal = cur + sec
      client.setk(key, $nextVal)
      echo $nextVal
    of "reset":
      discard client.del(@[cfg.prefix & "mock_time_offset"])
      echo "0"
    of "get":
      let cur = try:
        let v = client.get(cfg.prefix & "mock_time_offset")
        if v != redisNil and v.len > 0: v else: "0"
      except CatchableError: "0"
      echo cur
    else:
      stderr.writeLine("Unknown time action: " & action)
      quit(1)

  of "remind", "reminder":
    if args.len < 2:
      stderr.writeLine("Usage: rhizo remind <add|dismiss|ack|get|list|tick> [args...]")
      quit(1)
    let action = args[1].toLowerAscii
    case action
    of "add":
      var text = ""
      var priority = "NORMAL"
      var cadenceSec = 900
      var ttlSec = 0
      var scope = "*"
      var target = ""
      var author = ""
      var oncePerAgent = false
      var i = 2
      while i < args.len:
        let a = args[i]
        if a.startsWith("--priority="): priority = a[11..^1]
        elif a == "--priority" and i + 1 < args.len: priority = args[i+1]; inc i
        elif a.startsWith("--cadence="): cadenceSec = parseDurationSec(a[10..^1])
        elif a == "--cadence" and i + 1 < args.len: cadenceSec = parseDurationSec(args[i+1]); inc i
        elif a.startsWith("--ttl="): ttlSec = parseDurationSec(a[6..^1])
        elif a == "--ttl" and i + 1 < args.len: ttlSec = parseDurationSec(args[i+1]); inc i
        elif a.startsWith("--scope="): scope = a[8..^1]
        elif a == "--scope" and i + 1 < args.len: scope = args[i+1]; inc i
        elif a.startsWith("--target="): target = a[9..^1]
        elif a == "--target" and i + 1 < args.len: target = args[i+1]; inc i
        elif a.startsWith("--by="): author = a[5..^1]
        elif a.startsWith("--author="): author = a[9..^1]
        elif (a == "--by" or a == "--author") and i + 1 < args.len: author = args[i+1]; inc i
        elif a in ["--once", "--once-per-agent"]: oncePerAgent = true
        elif not a.startsWith("-"):
          if text.len == 0: text = a
          else: text.add(" " & a)
        inc i
      if text.len == 0:
        stderr.writeLine("Error: Missing reminder text. Usage: rhizo remind add <text> [--priority <prio>] [--cadence <sec>] [--ttl <sec>]")
        quit(1)
      if author.len == 0:
        author = getActiveAgentName(cfg, fallbackDefault = true)
      if author.len == 0:
        author = "operator"
      let res = doRemind(cfg, "add", [text, priority, author, scope, target, $cadenceSec, $ttlSec, if oncePerAgent: "true" else: "false"])
      echo res

    of "dismiss":
      if args.len < 3:
        stderr.writeLine("Error: Missing reminder id. Usage: rhizo remind dismiss <id>")
        quit(1)
      let remId = args[2]
      let res = doRemind(cfg, "dismiss", [remId])
      echo res

    of "ack":
      if args.len < 3:
        stderr.writeLine("Error: Missing reminder id. Usage: rhizo remind ack <id> [--agent <name>]")
        quit(1)
      let remId = args[2]
      var agentName = ""
      var i = 3
      while i < args.len:
        let a = args[i]
        if a.startsWith("--agent="): agentName = a[8..^1]
        elif a == "--agent" and i + 1 < args.len: agentName = args[i+1]; inc i
        inc i
      if agentName.len == 0:
        agentName = getActiveAgentName(cfg, fallbackDefault = true)
      if agentName.len == 0:
        agentName = "operator"
      let res = doRemind(cfg, "ack", [remId, agentName])
      echo res

    of "get":
      if args.len < 3:
        stderr.writeLine("Error: Missing reminder id. Usage: rhizo remind get <id> [--json]")
        quit(1)
      let remId = args[2]
      var jsonOut = false
      for a in args[3..^1]:
        if a in ["--json", "-j"]: jsonOut = true
        else:
          stderr.writeLine("Error: Unknown flag '" & a & "' for 'rhizo remind get'. Valid flags: --json, -j")
          quit(2)
      let res = doRemind(cfg, "get", [remId])
      if jsonOut:
        echo res
      else:
        try:
          let node = parseJson(res)
          if node.len == 0 or node.getOrDefault("status").getStr("") == "ERROR":
            echo "Reminder '" & remId & "' not found."
          else:
            for k, v in node.pairs:
              echo k.alignLeft(16) & ": " & (if v.kind == JString: v.getStr() else: $v)
        except CatchableError:
          echo res

    of "list":
      var forAgent = ""
      var scopeFilter = ""
      var jsonOut = false
      var i = 2
      while i < args.len:
        let a = args[i]
        if a.startsWith("--for="): forAgent = a[6..^1]
        elif a == "--for" and i + 1 < args.len: forAgent = args[i+1]; inc i
        elif a.startsWith("--scope="): scopeFilter = a[8..^1]
        elif a == "--scope" and i + 1 < args.len: scopeFilter = args[i+1]; inc i
        elif a == "--json": jsonOut = true
        inc i
      let res = doRemind(cfg, "list", [forAgent, scopeFilter])
      if jsonOut:
        echo res
      else:
        echo formatRemindersTable(res)

    of "tick":
      var jsonOut = false
      for a in args[2..^1]:
        if a == "--json": jsonOut = true
      let res = doRemindTickFallback(cfg)
      if jsonOut:
        echo res
      else:
        try:
          let node = parseJson(res)
          let dispatched = node.getOrDefault("dispatched").getInt(0)
          echo "Dispatched " & $dispatched & " fallback standalone reminder(s)."
        except CatchableError:
          echo res

    else:
      stderr.writeLine("Unknown remind action: '" & action & "'. Valid actions: add, dismiss, ack, get, list, tick")
      quit(1)

  of "pulse":
    if args.len < 2:
      stderr.writeLine("Usage: rhizo pulse <add|list|remove|tick> [args...]")
      quit(1)
    let action = args[1].toLowerAscii
    case action
    of "add":
      var pulseId = ""
      var cron = ""
      var queue = ""
      var body = ""
      var title = ""
      var immediate = false
      var jsonOut = false
      var i = 2
      while i < args.len:
        let a = args[i]
        if a.startsWith("--queue="): queue = a[8..^1]
        elif (a == "--queue" or a == "-q") and i + 1 < args.len: queue = args[i+1]; inc i
        elif a.startsWith("--body="): body = a[7..^1]
        elif (a == "--body" or a == "-b") and i + 1 < args.len: body = args[i+1]; inc i
        elif a.startsWith("--title="): title = a[8..^1]
        elif (a == "--title" or a == "-t") and i + 1 < args.len: title = args[i+1]; inc i
        elif a in ["--immediate", "--now"]: immediate = true
        elif a == "--json": jsonOut = true
        elif not a.startsWith("-"):
          if pulseId.len == 0: pulseId = a
          elif cron.len == 0: cron = a
          else: cron.add(" " & a)
        inc i
      if pulseId.len == 0:
        stderr.writeLine("Error: Missing pulse id. Usage: rhizo pulse add <id> <cron> --queue <q> --body <b> [--title <t>]")
        quit(1)
      if cron.len == 0:
        stderr.writeLine("Error: Missing cron expression. Usage: rhizo pulse add <id> <cron> --queue <q> --body <b> [--title <t>]")
        quit(1)
      if queue.len == 0:
        stderr.writeLine("Error: Missing target queue. Usage: rhizo pulse add <id> <cron> --queue <q> --body <b> [--title <t>]")
        quit(1)
      if body.len == 0:
        stderr.writeLine("Error: Missing body. Usage: rhizo pulse add <id> <cron> --queue <q> --body <b> [--title <t>]")
        quit(1)

      let res = doPulseAdd(cfg, pulseId, cron, queue, body, title, immediate, jsonOut)
      echo res

    of "list":
      var jsonOut = false
      for i in 2..<args.len:
        if args[i] == "--json": jsonOut = true
      let res = doPulseList(cfg, jsonOut)
      echo res

    of "remove", "rm", "delete":
      if args.len < 3:
        stderr.writeLine("Error: Missing pulse id. Usage: rhizo pulse remove <id>")
        quit(1)
      let pulseId = args[2]
      var jsonOut = false
      for i in 3..<args.len:
        if args[i] == "--json": jsonOut = true
      let res = doPulseRemove(cfg, pulseId, jsonOut)
      echo res

    of "tick":
      var maxCount = 50
      var jsonOut = false
      var i = 2
      while i < args.len:
        let a = args[i]
        if a.startsWith("--max="):
          try: maxCount = parseInt(a[6..^1]) except ValueError: discard
        elif a == "--max" and i + 1 < args.len:
          try: maxCount = parseInt(args[i+1]) except ValueError: discard
          inc i
        elif a == "--json": jsonOut = true
        inc i
      let res = doPulseTick(cfg, maxCount, jsonOut)
      echo res

    else:
      stderr.writeLine("Error: Unknown pulse action: '" & action & "'")
      stderr.writeLine("Usage: rhizo pulse <add|list|remove|tick> [args...]")
      quit(1)

  of "history", "log":
    var targetAgent = ""
    var limit = 50
    var jsonOut = false
    var i = 1
    while i < args.len:
      let a = args[i]
      if a in ["--json", "-j"]:
        jsonOut = true
      elif a.startsWith("--limit="):
        limit = parseRequiredInt(a[8..^1], "--limit")
      elif a == "--limit" and i + 1 < args.len:
        limit = parseRequiredInt(args[i+1], "--limit")
        inc i
      elif not a.startsWith("-"):
        if targetAgent.len == 0: targetAgent = a
      else:
        stderr.writeLine("Error: Unknown flag '" & a & "' for subcommand 'history'. Valid flags: --limit, --json, -j")
        quit(2)
      inc i
    echo doHistory(cfg, targetAgent, limit, jsonOut)

  of "probe":
    var targetAgent = ""
    var jsonOut = false
    var i = 1
    while i < args.len:
      let a = args[i]
      if a in ["--json", "-j"]:
        jsonOut = true
      elif not a.startsWith("-"):
        if targetAgent.len == 0: targetAgent = a
      else:
        stderr.writeLine("Error: Unknown flag '" & a & "' for subcommand 'probe'. Valid flags: --json, -j")
        quit(2)
      inc i
    if targetAgent.len == 0:
      stderr.writeLine("Usage: rhizo probe <agent> [--json]")
      quit(1)
    echo doProbe(cfg, targetAgent, jsonOut)

  of "watchdog":
    var subaction = "check"
    var targetAgent = ""
    var jsonOut = false
    var expectListening = false
    var streakOverride = -1
    var i = 1
    while i < args.len:
      let a = args[i]
      if a in ["check", "status", "reset"]:
        subaction = a
      elif a in ["--json", "-j"]:
        jsonOut = true
      elif a in ["--expect-listening", "-e"]:
        expectListening = true
      elif a.startsWith("--streak="):
        try: streakOverride = parseInt(a[9..^1]) except CatchableError: discard
      elif a in ["--streak", "-s"] and i + 1 < args.len:
        try: streakOverride = parseInt(args[i+1]) except CatchableError: discard
        inc i
      elif a.startsWith("--agent="):
        targetAgent = a[8..^1]
      elif a in ["--agent", "-a"] and i + 1 < args.len:
        targetAgent = args[i+1]
        inc i
      elif not a.startsWith("-"):
        if a in ["check", "status", "reset"]:
          subaction = a
        elif targetAgent.len == 0:
          targetAgent = a
      inc i
    if subaction == "reset":
      let (resOutput, resExitCode) = doWatchdogReset(cfg, targetAgent, jsonOut)
      echo resOutput
      if resExitCode != 0:
        quit(resExitCode)
    else:
      let (resOutput, resExitCode) = doWatchdogCheck(cfg, targetAgent, jsonOut, expectListening, streakOverride)
      echo resOutput
      if resExitCode != 0:
        quit(resExitCode)

  of "alias":
    stderr.writeLine("WARNING: 'rhizo alias' is deprecated in favor of sovereign unique handles and capability tags (@orchestrator).")
    if args.len < 2:
      stderr.writeLine("Usage: rhizo alias <set|get|list|del> [args...] (DEPRECATED)")
      quit(1)
    let action = args[1].toLowerAscii
    case action
    of "set":
      if args.len < 4:
        stderr.writeLine("Usage: rhizo alias set <alias> <canonical_name>")
        quit(1)
      echo doAliasSet(cfg, args[2], args[3])
    of "get":
      if args.len < 3:
        stderr.writeLine("Usage: rhizo alias get <alias>")
        quit(1)
      let canon = doAliasGet(cfg, args[2])
      if canon.len == 0:
        stderr.writeLine("Alias '" & args[2] & "' not found.")
        quit(1)
      echo canon
    of "del", "delete", "rm":
      if args.len < 3:
        stderr.writeLine("Usage: rhizo alias del <alias>")
        quit(1)
      if doAliasDel(cfg, args[2]):
        echo "Deleted alias '" & args[2] & "'"
      else:
        stderr.writeLine("Alias '" & args[2] & "' not found.")
        quit(1)
    of "list", "ls":
      var jsonOut = false
      for a in args[2..^1]:
        if a in ["--json", "-j"]: jsonOut = true
      echo doAliasList(cfg, jsonOut)
    else:
      stderr.writeLine("Unknown alias action: '" & action & "'. Valid actions: set, get, del, list")
      quit(1)

  of "reroute":
    var positional: seq[string] = @[]
    var mode = "all"
    var jsonOut = false
    var i = 1
    while i < args.len:
      let a = args[i]
      if a in ["--json", "-j"]:
        jsonOut = true
      elif a in ["--all", "--unread"]:
        mode = a[2..^1]
      elif a.startsWith("-"):
        discard
      else:
        positional.add(a)
      inc i
    if positional.len < 2:
      stderr.writeLine("Usage: rhizo reroute <from_agent> <to_agent> [--all|--unread] [--json]")
      quit(1)
    let fromAgent = positional[0]
    let toAgent = positional[1]
    echo doReroute(cfg, fromAgent, toAgent, mode, jsonOut)

  of "reassign", "repurpose":
    var worker = ""
    var project = ""
    var role = ""
    var tags: seq[string] = @[]
    var queue = ""
    var jsonOut = false
    var i = 1
    while i < args.len:
      let a = args[i]
      if a in ["--project", "-p"] and i + 1 < args.len:
        inc i; project = args[i]
      elif a.startsWith("--project="):
        project = a[10..^1]
      elif a in ["--role", "-r"] and i + 1 < args.len:
        inc i; role = args[i]
      elif a.startsWith("--role="):
        role = a[7..^1]
      elif a in ["--tags", "-t"] and i + 1 < args.len:
        inc i; tags.add(args[i].split(","))
      elif a.startsWith("--tags="):
        tags.add(a[7..^1].split(","))
      elif a in ["--queue", "-q"] and i + 1 < args.len:
        inc i; queue = args[i]
      elif a.startsWith("--queue="):
        queue = a[8..^1]
      elif a in ["--json", "-j"]:
        jsonOut = true
      elif not a.startsWith("-") and worker.len == 0:
        worker = a
      inc i

    if project.len == 0 and cfg.project.len > 0 and cfg.project != "default":
      project = cfg.project

    if worker.len == 0 or project.len == 0 or role.len == 0:
      stderr.writeLine("Usage: rhizo reassign <worker> --project <project> --role <role> [--tags <t1,t2>] [--queue <queue>] [--json]")
      quit(1)

    echo doReassign(cfg, worker, project, role, tags, queue, jsonOut)

  of "hook":
    if args.len < 2:
      stderr.writeLine("Usage: rhizo hook <codex-stop|install|agy-pre-invocation|agy-post-tool|agy-stop> [--codex|--claude|--opencode|--pi|--antigravity] [--global] [--local] [options]")
      quit(1)
    let action = args[1].toLowerAscii
    case action
    of "codex-stop", "stop":
      var targetAgent = ""
      var expectWorker = false
      var i = 2
      while i < args.len:
        let a = args[i]
        if a.startsWith("--agent="):
          targetAgent = a[8..^1]
        elif a in ["--agent", "-a"] and i + 1 < args.len:
          targetAgent = args[i+1]
          inc i
        elif a in ["--expect-worker", "-w"]:
          expectWorker = true
        elif not a.startsWith("-") and targetAgent.len == 0:
          targetAgent = a
        inc i
      let res = doHookCodexStop(cfg, targetAgent, expectWorker)
      echo res
    of "agy-pre-invocation", "pre-invocation":
      var targetAgent = ""
      var i = 2
      while i < args.len:
        let a = args[i]
        if a.startsWith("--agent="):
          targetAgent = a[8..^1]
        elif a in ["--agent", "-a"] and i + 1 < args.len:
          targetAgent = args[i+1]
          inc i
        elif not a.startsWith("-") and targetAgent.len == 0:
          targetAgent = a
        inc i
      let res = doHookAgyPreInvocation(cfg, targetAgent)
      echo res
    of "agy-post-tool", "post-tool":
      var targetAgent = ""
      var i = 2
      while i < args.len:
        let a = args[i]
        if a.startsWith("--agent="):
          targetAgent = a[8..^1]
        elif a in ["--agent", "-a"] and i + 1 < args.len:
          targetAgent = args[i+1]
          inc i
        elif not a.startsWith("-") and targetAgent.len == 0:
          targetAgent = a
        inc i
      let res = doHookAgyPostTool(cfg, targetAgent)
      echo res
    of "agy-stop":
      var targetAgent = ""
      var i = 2
      while i < args.len:
        let a = args[i]
        if a.startsWith("--agent="):
          targetAgent = a[8..^1]
        elif a in ["--agent", "-a"] and i + 1 < args.len:
          targetAgent = args[i+1]
          inc i
        elif not a.startsWith("-") and targetAgent.len == 0:
          targetAgent = a
        inc i
      let res = doHookAgyStop(cfg, targetAgent)
      echo res
    of "install":
      var harness = "codex"
      var targetAgent = ""
      var isGlobal = false
      var isLocal = false
      var i = 2
      while i < args.len:
        let a = args[i]
        if a in ["--codex"]:
          harness = "codex"
        elif a in ["--claude"]:
          harness = "claude"
        elif a in ["--opencode"]:
          harness = "opencode"
        elif a in ["--pi"]:
          harness = "pi"
        elif a in ["--antigravity", "--agy"]:
          harness = "antigravity"
        elif a in ["--global", "-g"]:
          isGlobal = true
        elif a in ["--local", "-l"]:
          isLocal = true
        elif a.startsWith("--harness="):
          harness = a[10..^1].toLowerAscii
        elif a in ["--harness"] and i + 1 < args.len:
          harness = args[i+1].toLowerAscii
          inc i
        elif a.startsWith("--agent="):
          targetAgent = a[8..^1]
        elif a in ["--agent", "-a"] and i + 1 < args.len:
          targetAgent = args[i+1]
          inc i
        elif not a.startsWith("-"):
          if a.toLowerAscii in ["codex", "claude", "opencode", "pi", "antigravity", "agy"]:
            harness = a.toLowerAscii
          elif targetAgent.len == 0:
            targetAgent = a
        inc i
      let res = doHookInstall(cfg, harness, targetAgent, isGlobal, isLocal)
      echo res
    else:
      stderr.writeLine("Error: Unknown hook action: '" & action & "'. Valid actions: codex-stop, agy-pre-invocation, agy-post-tool, agy-stop, install")
      quit(1)

  of "title":
    var agentName = ""
    var i = 1
    while i < args.len:
      let a = args[i]
      if not a.startsWith("-") and agentName.len == 0:
        agentName = a
      inc i
    if agentName.len == 0:
      agentName = getActiveAgentName(cfg, fallbackDefault = true)
    if agentName.len == 0:
      agentName = "rhizo"
    let scopedName = ensureProjectScopedName(cfg, agentName)
    setTerminalTitle(scopedName, force = true)
    echo "Terminal title set to: " & scopedName

  of "poke", "nudge", "wake":
    var targetAgent = ""
    var optCmd = ""
    var force = false
    var dryRun = false
    var jsonOut = false
    var i = 1
    while i < args.len:
      let a = args[i]
      if a == "--":
        if i + 1 < args.len:
          optCmd = args[i+1..^1].map(quoteShell).join(" ")
        break
      elif a in ["--force", "-f"]:
        force = true
      elif a in ["--dry-run", "-n"]:
        dryRun = true
      elif a in ["--json", "-j"]:
        jsonOut = true
      elif a.startsWith("--cmd="):
        optCmd = a[6..^1]
      elif a in ["--cmd", "--command"] and i + 1 < args.len:
        optCmd = args[i+1]
        inc i
      elif not a.startsWith("-") and targetAgent.len == 0:
        targetAgent = a
      inc i
    if targetAgent.len == 0:
      stderr.writeLine("Usage: rhizo poke <agent> [--cmd <command>] [--force/-f] [--dry-run/-n] [--json] [-- <command...>]")
      quit(1)
    echo doPoke(cfg, targetAgent, optCmd, force, dryRun, jsonOut)

  of "verify":
    if args.len < 2:
      stderr.writeLine("Usage: rhizo verify <message_json_or_file>")
      quit(1)
    let (ok, msg) = doVerifyMessage(cfg, args[1])
    echo msg
    if not ok: quit(1)
    quit(0)

  else:
    var suggestion = ""
    let lowCmd = subcmd.toLowerAscii
    if lowCmd in ["names", "agents", "list", "ls", "roster", "whoami"]:
      suggestion = "who"
    elif lowCmd in ["msg", "tell", "push", "post"]:
      suggestion = "send"
    elif lowCmd in ["hear", "read", "tail", "follow"]:
      suggestion = "listen"
    elif lowCmd in ["tasks", "todo"]:
      suggestion = "task"
    elif lowCmd in ["decisions", "vote", "ruling", "judge"]:
      suggestion = "decision"
    elif lowCmd in ["audit_trail", "logs", "trail"]:
      suggestion = "audit"
    elif lowCmd in ["pop", "consume"]:
      suggestion = "drain"
    elif lowCmd in ["mail", "mailbox", "messages"]:
      suggestion = "inbox"
    elif lowCmd in ["clean", "gc", "purge"]:
      suggestion = "sweep"
    elif lowCmd in ["reminders", "sticky", "banner", "advisory", "notice", "alert", "warn"]:
      suggestion = "remind"
    elif lowCmd in ["pulses", "cron", "schedule", "scheduler", "heartbeat", "periodic"]:
      suggestion = "pulse"
    elif lowCmd in ["aliases", "redirect"]:
      suggestion = "alias"
    elif lowCmd in ["forward", "move-inbox", "transfer"]:
      suggestion = "reroute"
    elif lowCmd in ["poke", "wake", "nudge", "bell", "doorbell"]:
      suggestion = "poke"
    elif lowCmd in ["setup", "bootstrap"]:
      suggestion = "route setup"

    if suggestion.len > 0:
      stderr.writeLine("Error: Unknown subcommand '" & subcmd & "'. Did you mean 'rhizo " & suggestion & "'?")
    else:
      stderr.writeLine("Error: Unknown subcommand: " & subcmd)
    quit(1)

when isMainModule:
  main()
