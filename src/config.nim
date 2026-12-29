# src/config.nim
# Tiered configuration engine for Rhizo.
# Handles cascading resolution across CLI flags, env vars, workspace TOML,
# user config, system config, defaults, and named profiles.

import std/[os, osproc, strutils, tables, json, options, uri, sets, net, nativesockets, algorithm, sysrand]

when defined(inProcessTest):
  type CliExitError* = object of Defect
    exitCode*: int
  proc testQuit*(code: int = 0) {.noreturn.} =
    var e = newException(CliExitError, "CLI exit " & $code)
    e.exitCode = code
    raise e
  template quit(code: int = 0) = testQuit(code)

when defined(macosx) or defined(macos) or defined(bsd):
  proc sysctlbyname(name: cstring, oldp: pointer, oldlenp: ptr csize_t, newp: pointer, newlen: csize_t): cint {.importc: "sysctlbyname", header: "<sys/sysctl.h>".}

proc getHostNameStr*(): string =
  let rh = getEnv("RHIZO_HOSTNAME", "").strip()
  if rh.len > 0: return rh
  try:
    let h = getHostName()
    if h.len > 0: return h
  except CatchableError:
    discard
  let e = getEnv("HOSTNAME", "").strip()
  if e.len > 0: return e
  return "localhost"

proc generateUuidV4(): string =
  var bytes: array[16, byte]
  if not urandom(bytes):
    raise newException(OSError, "Failed to read random bytes for machine_id")
  bytes[6] = (bytes[6] and 0x0f'u8) or 0x40'u8
  bytes[8] = (bytes[8] and 0x3f'u8) or 0x80'u8
  var hex = newStringOfCap(32)
  for b in bytes:
    hex.add(toHex(b.int, 2).toLowerAscii)
  return hex[0..7] & "-" & hex[8..11] & "-" & hex[12..15] & "-" & hex[16..19] & "-" & hex[20..31]

proc readOrPersistMachineId(path: string): string =
  if path.len == 0:
    return ""
  try:
    if fileExists(path):
      let existing = readFile(path).strip()
      if existing.len > 0 and existing.toLowerAscii != "localhost":
        return existing
  except CatchableError:
    discard
  try:
    let parent = path.splitPath.head
    if parent.len > 0:
      createDir(parent)
    let generated = generateUuidV4()
    writeFile(path, generated & "\n")
    when not defined(windows):
      try: setFilePermissions(path, {fpUserRead, fpUserWrite})
      except CatchableError: discard
    return generated
  except CatchableError:
    return ""

proc resolveFallbackMachineId*(preferredPath: string = "", fallbackPath: string = ""): string =
  let primary = if preferredPath.len > 0: preferredPath
                else: getEnv("XDG_CONFIG_HOME", getHomeDir() / ".config") / "rhizo" / "machine_id"
  result = readOrPersistMachineId(primary)
  if result.len > 0:
    return
  let secondary = if fallbackPath.len > 0: fallbackPath
                  else: getTempDir() / "rhizo_machine_id"
  result = readOrPersistMachineId(secondary)
  if result.len > 0:
    return
  return generateUuidV4()

proc getMachineId*(): string =
  let envMid = getEnv("RHIZO_MACHINE_ID", "").strip()
  if envMid.len > 0: return envMid

  # macOS / BSD kernel UUID via C sysctlbyname (zero-subprocess, FFI native)
  when defined(macosx) or defined(macos) or defined(bsd):
    var buf = newString(64)
    var size: csize_t = 64
    if sysctlbyname("kern.uuid", addr buf[0], addr size, nil, 0) == 0:
      if size > 1:
        let uid = buf[0 ..< int(size - 1)].strip()
        if uid.len > 0: return uid

  # Linux machine-id
  for p in ["/etc/machine-id", "/var/lib/dbus/machine-id"]:
    if fileExists(p):
      try:
        let id = readFile(p).strip()
        if id.len > 0: return id
      except CatchableError:
        discard

  return resolveFallbackMachineId()

# Universal Redis / Valkey URL parser
proc parseRedisUrl*(rawUrl: string): tuple[host: string, port: int, username: string, password: string, db: int, tls: bool] =
  result.host = "127.0.0.1"
  result.port = 6379
  result.username = ""
  result.password = ""
  result.db = 0
  result.tls = false

  if rawUrl.len == 0:
    return

  var s = rawUrl.strip()
  if s.startsWith("rediss://"):
    result.tls = true
    s = "http://" & s[9..^1]
  elif s.startsWith("valkeys://"):
    result.tls = true
    s = "http://" & s[10..^1]
  elif s.startsWith("redis://"):
    s = "http://" & s[8..^1]
  elif s.startsWith("valkey://"):
    s = "http://" & s[9..^1]
  elif "://" in s:
    let scheme = s.split("://", 1)[0]
    raise newException(ValueError, "Invalid Redis/Valkey URL scheme '" & scheme & "'. Must be redis://, rediss://, valkey://, or valkeys://")
  else:
    s = "http://" & s

  let u = parseUri(s)
  if u.hostname.len > 0:
    result.host = u.hostname
  if u.port.len > 0:
    try:
      result.port = parseInt(u.port)
    except ValueError:
      raise newException(ValueError, "Invalid port in Redis/Valkey URL: '" & u.port & "'")
  if u.username.len > 0:
    result.username = u.username
  if u.password.len > 0:
    result.password = u.password
  if u.path.len > 1:
    try:
      result.db = parseInt(u.path[1..^1])
    except ValueError:
      raise newException(ValueError, "Invalid database index in Redis/Valkey URL: '" & u.path[1..^1] & "'")

proc normalizeRepoUrl*(raw: string): string =
  ## Normalizes Git remote URLs (SSH SCP-style, ssh://, https://, http://, git://)
  ## to lowercase host[:non-default-port]/path with scheme, userinfo, default ports
  ## (:22 for ssh, :443 for https, :80 for http), trailing '/', and '.git' stripped.
  var s = raw.strip()
  if s.len == 0:
    return ""

  var scheme = ""
  if "://" in s:
    let parts = s.split("://", 1)
    scheme = parts[0].toLowerAscii()
    if scheme == "file":
      return ""
  else:
    # Handle SCP-style SSH URL: [user@]host:org/repo.git
    let colonIdx = s.find(':')
    let slashIdx = s.find('/')
    if colonIdx > 0 and (slashIdx < 0 or colonIdx < slashIdx):
      var hostPart = s[0 ..< colonIdx]
      let pathPart = s[colonIdx + 1 .. ^1]
      if hostPart.len == 1 and hostPart[0] in {'A'..'Z', 'a'..'z'}:
        return ""
      let atIdx = hostPart.rfind('@')
      if atIdx >= 0:
        hostPart = hostPart[atIdx + 1 .. ^1]
      s = "ssh://" & hostPart & "/" & pathPart.strip(chars = {'/'})
      scheme = "ssh"
    else:
      return ""

  var u: Uri
  try:
    u = parseUri(s)
  except CatchableError:
    return ""

  var host = u.hostname.toLowerAscii().strip()
  if host.len == 0:
    return ""

  let port = u.port.strip()
  let isDefaultPort = (scheme in ["ssh", "git+ssh"] and port == "22") or
                      (scheme == "https" and port == "443") or
                      (scheme == "http" and port == "80") or
                      (scheme == "git" and port == "9418")
  if port.len > 0 and not isDefaultPort:
    host.add(":" & port)

  var path = u.path.toLowerAscii().strip(chars = {'/'})
  while path.endsWith(".git"):
    path = path[0 ..< path.len - 4].strip(chars = {'/'})
  if path.len == 0:
    return ""

  return host & "/" & path

proc repoSlugFromId*(repoId: string): string =
  let cleaned = repoId.strip().strip(chars = {'/'})
  if cleaned.len == 0:
    return ""
  var parts = cleaned.split('/')
  while parts.len > 0 and parts[^1].len == 0:
    parts.setLen(parts.len - 1)
  if parts.len == 0:
    return ""
  result = parts[^1].toLowerAscii()
  if result.endsWith(".git"):
    result = result[0 ..< result.len - 4]

type
  SettingSource* = enum
    srcDefault,
    srcSystemFile,
    srcUserFile,
    srcWorkspaceFile,
    srcWorkspaceLocalFile,
    srcCustomFile,
    srcEnv,
    srcCli

  ProvenanceEntry* = object
    key*: string
    value*: string
    source*: SettingSource
    detail*: string

  RhizoConfig* = object
    redisUrl*: string
    prefix*: string
    project*: string
    agentName*: string
    sessionId*: string
    secret*: string
    secretFile*: string
    encrypt*: bool
    cluster*: bool
    heartbeatTtl*: int
    messageTtl*: int
    listenTimeout*: int
    profile*: string
    activeConfigFile*: string
    provenance*: Table[string, ProvenanceEntry]
    forceSteal*: bool
    allowDrift*: bool
    allProjects*: bool
    globalLock*: bool
    crossProject*: string
    checkPersistence*: bool

proc sourceLabel*(s: SettingSource): string =
  case s
  of srcDefault: "default"
  of srcSystemFile: "system config"
  of srcUserFile: "user config"
  of srcWorkspaceFile: "workspace config"
  of srcWorkspaceLocalFile: "local workspace config"
  of srcCustomFile: "custom file"
  of srcEnv: "environment"
  of srcCli: "cli flag"

# Strip surrounding single or double quotes and unescape
proc unquote*(s: string): string =
  let t = s.strip()
  if (t.startsWith("\"") and t.endsWith("\"")) or (t.startsWith("'") and t.endsWith("'")):
    if t.len >= 2:
      let inner = t[1 .. ^2]
      if t.startsWith("'"):
        return inner
      # Double-quoted string: parse escape sequences character-by-character
      var res = ""
      var i = 0
      while i < inner.len:
        if inner[i] == '\\' and i + 1 < inner.len:
          case inner[i+1]
          of 'n': res.add('\n'); i += 2
          of 'r': res.add('\r'); i += 2
          of 't': res.add('\t'); i += 2
          of '"': res.add('"'); i += 2
          of '\\': res.add('\\'); i += 2
          else:
            res.add(inner[i+1])
            i += 2
        else:
          res.add(inner[i])
          inc i
      return res
  return t

# Expand tilde in path
proc expandPathSafe*(p: string): string =
  if p.startsWith("~" & $DirSep) or p.startsWith("~/") or p == "~":
    let home = getHomeDir()
    let rest = p[1..^1].strip(chars = {'/', '\\', DirSep})
    if rest.len == 0:
      return normalizedPath(home)
    return normalizedPath(home / rest)
  return p

# Standard configuration paths
proc getSystemConfigPath*(): string =
  when defined(windows):
    return getEnv("ProgramData", r"C:\ProgramData") / "rhizo" / "config.toml"
  elif defined(macosx):
    return "/Library/Application Support/rhizo/config.toml"
  else:
    return "/etc/rhizo/config.toml"

proc getUserConfigPath*(): string =
  when defined(windows):
    return getEnv("APPDATA", getHomeDir() / "AppData" / "Roaming") / "rhizo" / "config.toml"
  elif defined(macosx):
    let rApp = getHomeDir() / "Library" / "Application Support" / "rhizo" / "config.toml"
    if fileExists(rApp): return rApp
    return getEnv("XDG_CONFIG_HOME", getHomeDir() / ".config") / "rhizo" / "config.toml"
  else:
    return getEnv("XDG_CONFIG_HOME", getHomeDir() / ".config") / "rhizo" / "config.toml"

# Find the workspace or project directory containing configs or git root
proc findWorkspaceDir*(startDir: string = getCurrentDir()): string =
  var cur = startDir
  while true:
    for candidate in [".rhizo.local.toml", "rhizo.local.toml", ".rhizo.toml", "rhizo.toml",
                      ".rhizo.local.json", "rhizo.local.json", ".rhizo.json",
                      ".env.local", ".env", "rhizo-routes.yaml", "rhizo-routes.local.yaml",
                      "AGENTS.md"]:
      let p = cur / candidate
      if fileExists(p):
        return cur
    if dirExists(cur / ".git") or fileExists(cur / ".git"):
      return cur
    let parent = cur.parentDir()
    if parent == cur or parent.len == 0:
      break
    cur = parent
  return startDir

proc findGitOrWorkspaceRoot*(startDir: string = getCurrentDir()): string =
  var cur = startDir
  while true:
    if dirExists(cur / ".git") or fileExists(cur / ".git"):
      return cur
    for candidate in [".rhizo.local.toml", "rhizo.local.toml", ".rhizo.toml", "rhizo.toml",
                      "garden.toml", "vine.toml", "AGENTS.md"]:
      let p = cur / candidate
      if fileExists(p):
        return cur
    let parent = cur.parentDir()
    if parent == cur or parent.len == 0:
      break
    cur = parent
  return ""

# Walk up from current directory to find workspace configuration or git root
proc findWorkspaceConfigPath*(startDir: string = getCurrentDir()): string =
  var cur = startDir
  while true:
    for candidate in [".rhizo.toml", "rhizo.toml",
                      ".rhizo.json", ".rhizo.local.toml", "rhizo.local.toml",
                      ".rhizo.local.json", "rhizo.local.json",
                      ".env", "AGENTS.md"]:
      let p = cur / candidate
      if fileExists(p):
        return p
    # Check if .git directory exists here; stop walking up past git root
    if dirExists(cur / ".git") or fileExists(cur / ".git"):
      break
    let parent = cur.parentDir()
    if parent == cur or parent.len == 0:
      break
    cur = parent
  return ""

# Find uncommitted local workspace configuration file if present
proc findWorkspaceLocalConfigPath*(wsConfigPath: string = "", startDir: string = getCurrentDir()): string =
  let dir = if wsConfigPath.len > 0: wsConfigPath.splitPath.head else: findWorkspaceDir(startDir)
  for candidate in [".rhizo.local.toml", "rhizo.local.toml",
                    ".rhizo.local.json", "rhizo.local.json"]:
    let p = dir / candidate
    if fileExists(p):
      return p
  return ""

# Lightweight TOML parser supporting sections, key-value strings, ints, bools
type TomlTable = Table[string, Table[string, string]]

proc parseSimpleToml*(content: string): TomlTable =
  result = initTable[string, Table[string, string]]()
  result[""] = initTable[string, string]()
  var curSection = ""

  for rawLine in content.splitLines():
    var line = rawLine.strip()
    if line.len == 0 or line.startsWith("#") or line.startsWith(";"):
      continue

    # Remove inline comments if not inside quotes
    var quoteChar = '\0'
    var escaped = false
    var cleanLine = ""
    for c in line:
      if escaped:
        escaped = false
      elif c == '\\' and quoteChar == '"':
        escaped = true
      elif quoteChar == '\0' and (c == '"' or c == '\''):
        quoteChar = c
      elif c == quoteChar:
        quoteChar = '\0'
      elif c == '#' and quoteChar == '\0':
        break
      cleanLine.add(c)
    cleanLine = cleanLine.strip()
    if cleanLine.len == 0: continue

    # Section header: [section] or [profiles.name]
    if cleanLine.startsWith("[") and cleanLine.endsWith("]"):
      curSection = cleanLine[1 .. ^2].strip().toLowerAscii
      if not result.hasKey(curSection):
        result[curSection] = initTable[string, string]()
      continue

    # Key = Value
    let eqIdx = cleanLine.find('=')
    if eqIdx > 0:
      let key = cleanLine[0 ..< eqIdx].strip().toLowerAscii
      let val = cleanLine[eqIdx + 1 .. ^1].strip().unquote()
      if not result.hasKey(curSection):
        result[curSection] = initTable[string, string]()
      result[curSection][key] = val

proc parseSimpleEnv*(content: string): Table[string, string] =
  result = initTable[string, string]()
  for rawLine in content.splitLines():
    var s = rawLine.strip()
    if s.len == 0 or s.startsWith("#") or s.startsWith(";"): continue
    if s.startsWith("export "):
      s = s[7..^1].strip()
    let eqIdx = s.find('=')
    if eqIdx > 0:
      let k = s[0 ..< eqIdx].strip()
      var v = s[eqIdx + 1 .. ^1].strip()
      if (v.startsWith("\"") and v.endsWith("\"")) or (v.startsWith("'") and v.endsWith("'")):
        v = unquote(v)
      else:
        let hashIdx = v.find('#')
        if hashIdx >= 0:
          v = v[0 ..< hashIdx].strip()
        v = unquote(v)
      result[k] = v

var gInitialEnvKeys: HashSet[string] = initHashSet[string]()
var gDotEnvLoaded* = false

proc initInitialEnvKeys*() =
  if gInitialEnvKeys.len == 0:
    for pair in envPairs():
      gInitialEnvKeys.incl(pair.key)

proc loadDotEnvFile*(path: string) =
  if not fileExists(path): return
  initInitialEnvKeys()
  try:
    let content = readFile(path)
    let dict = parseSimpleEnv(content)
    for k, v in dict:
      if k notin gInitialEnvKeys:
        putEnv(k, v)
  except CatchableError:
    discard

proc loadDotEnv*(startDir: string = getCurrentDir()) =
  when defined(inProcessTest):
    gInitialEnvKeys.clear()
  let wsDir = findWorkspaceDir(startDir)
  # Precedence cascade: .env -> .rhizo.env -> .env.local -> .rhizo.env.local
  # Later files override earlier files for variables not locked by initial system environment.
  for cand in [".env", ".rhizo.env", ".env.local", ".rhizo.env.local"]:
    let p = wsDir / cand
    if fileExists(p):
      loadDotEnvFile(p)
  gDotEnvLoaded = true

proc parseAgentsMd*(content: string): Table[string, string] =
  result = initTable[string, string]()
  for line in content.splitLines():
    let low = line.toLowerAscii.strip()
    for prefix in ["rhizo_redis_url", "rhizo_redis_prefix", "rhizo_project", "rhizo_agent_name"]:
      if low.startsWith(prefix & ":") or low.startsWith(prefix & "="):
        let parts = line.split({':', '='}, maxsplit = 1)
        if parts.len >= 2:
          result[prefix] = parts[1].strip().unquote()

# Populate config from a dictionary with provenance
proc applyDict(
  cfg: var RhizoConfig,
  dict: Table[string, string],
  source: SettingSource,
  detail: string
) =
  for k, v in dict:
    let lowKey = k.toLowerAscii.replace("-", "_")
    case lowKey
    of "redis_url", "redisurl", "rhizo_redis_url", "valkey_url", "valkeyurl":
      if v.len > 0:
        cfg.redisUrl = v
        cfg.provenance["redis_url"] = ProvenanceEntry(key: "redis_url", value: v, source: source, detail: detail)
    of "prefix", "redis_prefix", "rhizo_redis_prefix":
      if v.len > 0:
        cfg.prefix = v
        cfg.provenance["prefix"] = ProvenanceEntry(key: "prefix", value: v, source: source, detail: detail)
    of "project", "rhizo_project":
      if v.len > 0:
        cfg.project = v
        cfg.provenance["project"] = ProvenanceEntry(key: "project", value: v, source: source, detail: detail)
    of "agent_name", "agentname", "rhizo_agent_name":
      if v.len > 0:
        cfg.agentName = v
        cfg.provenance["agent_name"] = ProvenanceEntry(key: "agent_name", value: v, source: source, detail: detail)
    of "session_id", "sessionid", "rhizo_session_id":
      if v.len > 0:
        cfg.sessionId = v
        cfg.provenance["session_id"] = ProvenanceEntry(key: "session_id", value: v, source: source, detail: detail)
    of "secret", "rhizo_secret":
      if v.len > 0:
        cfg.secret = v
        cfg.provenance["secret"] = ProvenanceEntry(key: "secret", value: "[REDACTED]", source: source, detail: detail)
    of "secret_file", "secretfile", "rhizo_secret_file":
      if v.len > 0:
        cfg.secretFile = expandPathSafe(v)
        cfg.provenance["secret_file"] = ProvenanceEntry(key: "secret_file", value: cfg.secretFile, source: source, detail: detail)
    of "encrypt", "rhizo_encrypt":
      let b = v.toLowerAscii in ["1", "true", "yes", "on"]
      cfg.encrypt = b
      cfg.provenance["encrypt"] = ProvenanceEntry(key: "encrypt", value: $b, source: source, detail: detail)
    of "cluster", "rhizo_cluster", "rhizo_redis_cluster":
      let b = v.toLowerAscii in ["1", "true", "yes", "on"]
      cfg.cluster = b
      cfg.provenance["cluster"] = ProvenanceEntry(key: "cluster", value: $b, source: source, detail: detail)
    of "heartbeat_ttl", "heartbeat":
      try:
        let n = parseInt(v)
        cfg.heartbeatTtl = n
        cfg.provenance["heartbeat_ttl"] = ProvenanceEntry(key: "heartbeat_ttl", value: $n, source: source, detail: detail)
      except ValueError: discard
    of "message_ttl", "ttl":
      try:
        let n = parseInt(v)
        cfg.messageTtl = n
        cfg.provenance["message_ttl"] = ProvenanceEntry(key: "message_ttl", value: $n, source: source, detail: detail)
      except ValueError: discard
    of "listen_timeout", "timeout":
      try:
        let n = parseInt(v)
        cfg.listenTimeout = n
        cfg.provenance["listen_timeout"] = ProvenanceEntry(key: "listen_timeout", value: $n, source: source, detail: detail)
      except ValueError: discard
    of "check_persistence", "rhizo_check_persistence":
      let b = v.toLowerAscii in ["1", "true", "yes", "on"]
      cfg.checkPersistence = b
      cfg.provenance["check_persistence"] = ProvenanceEntry(key: "check_persistence", value: $b, source: source, detail: detail)
    else:
      discard

# Load file into config with profile support
proc loadConfigFile(
  cfg: var RhizoConfig,
  path: string,
  source: SettingSource,
  targetProfile: string = ""
) =
  if not fileExists(path): return
  cfg.activeConfigFile = path

  let ext = path.splitFile.ext.toLowerAscii
  if ext in [".toml"]:
    let toml = parseSimpleToml(readFile(path))
    # Apply root section
    if toml.hasKey(""):
      applyDict(cfg, toml[""], source, path)
    # Apply [default] section if present
    if toml.hasKey("default"):
      applyDict(cfg, toml["default"], source, path & " [default]")
    # Apply [project] section if present
    if toml.hasKey("project"):
      applyDict(cfg, toml["project"], source, path & " [project]")
    # Apply [redis] section if present
    if toml.hasKey("redis"):
      applyDict(cfg, toml["redis"], source, path & " [redis]")
    # Apply requested profile if specified
    if targetProfile.len > 0:
      let profKey1 = "profiles." & targetProfile.toLowerAscii
      let profKey2 = targetProfile.toLowerAscii
      if toml.hasKey(profKey1):
        applyDict(cfg, toml[profKey1], source, path & " [" & profKey1 & "]")
      elif toml.hasKey(profKey2):
        applyDict(cfg, toml[profKey2], source, path & " [" & profKey2 & "]")
  elif ext in [".json"]:
    try:
      let j = parseJson(readFile(path))
      var dict = initTable[string, string]()
      for k, v in j.pairs:
        if v.kind == JString: dict[k] = v.getStr()
        elif v.kind in [JInt, JBool]: dict[k] = $v
      applyDict(cfg, dict, source, path)

      if targetProfile.len > 0 and j.hasKey("profiles") and j["profiles"].hasKey(targetProfile):
        var profDict = initTable[string, string]()
        for k, v in j["profiles"][targetProfile].pairs:
          if v.kind == JString: profDict[k] = v.getStr()
          elif v.kind in [JInt, JBool]: profDict[k] = $v
        applyDict(cfg, profDict, source, path & " [profiles." & targetProfile & "]")
    except CatchableError:
      discard
  elif path.endsWith(".env"):
    let envDict = parseSimpleEnv(readFile(path))
    applyDict(cfg, envDict, source, path)
  elif path.endsWith("AGENTS.md"):
    let agentsDict = parseAgentsMd(readFile(path))
    applyDict(cfg, agentsDict, source, path)

# The Full Cascading Resolution Protocol
type CliOverrides* = object
  redisUrl*: string
  prefix*: string
  project*: string
  agentName*: string
  sessionId*: string
  secret*: string
  secretFile*: string
  encrypt*: Option[bool]
  cluster*: Option[bool]
  timeout*: Option[int]
  profile*: string
  configFile*: string
  forceSteal*: bool
  allowDrift*: bool
  allProjects*: bool
  globalLock*: bool
  crossProject*: string

proc getEnvFirst*(keys: varargs[string]): string =
  for k in keys:
    let val = getEnv(k, "")
    if val.len > 0:
      return val
  return ""

proc detectCurrentSessionId*(): string =
  let opencode = getEnv("OPENCODE_SESSION_ID", "")
  if opencode.len > 0: return "opencode:" & opencode
  let codex = getEnv("CODEX_SESSION_ID", "")
  if codex.len > 0: return "codex:" & codex
  let pi = getEnv("PI_SESSION_ID", "")
  if pi.len > 0: return "pi:" & pi
  let claude = getEnvFirst("CLAUDE_CONVERSATION_ID", "CLAUDE_SESSION_ID")
  if claude.len > 0: return "claude:" & claude
  let agy = getEnv("ANTIGRAVITY_CONVERSATION_ID", "")
  if agy.len > 0: return "agy:" & agy
  let custom = getEnv("RHIZO_SESSION_ID", "")
  if custom.len > 0: return custom
  return ""

proc readCommittedTomlField(repoDir, field: string): string =
  for cand in [".rhizo.toml", "rhizo.toml"]:
    let p = repoDir / cand
    if fileExists(p):
      try:
        let toml = parseSimpleToml(readFile(p))
        for sec in ["", "project", "default"]:
          if toml.hasKey(sec) and toml[sec].hasKey(field):
            let v = toml[sec][field].strip()
            if v.len > 0:
              return v
      except CatchableError:
        discard
  return ""

proc getGitOriginUrl(repoDir: string): string =
  ## Reads `[remote "origin"] url = ...` directly from `.git/config`
  ## (handling worktree `.git` pointer files and `commondir`) with zero subprocess cost.
  let dotGit = repoDir / ".git"
  var gitDir = ""
  if dirExists(dotGit):
    gitDir = dotGit
  elif fileExists(dotGit):
    try:
      for line in readFile(dotGit).splitLines():
        let s = line.strip()
        if s.startsWith("gitdir:"):
          let raw = s[7..^1].strip()
          gitDir = if isAbsolute(raw): raw else: normalizedPath(repoDir / raw)
          break
    except CatchableError:
      return ""
  if gitDir.len == 0:
    return ""

  var cfgCandidates: seq[string] = @[gitDir / "config"]
  let commonDirFile = gitDir / "commondir"
  if fileExists(commonDirFile):
    try:
      let raw = readFile(commonDirFile).strip()
      if raw.len > 0:
        let commonDir = if isAbsolute(raw): raw else: normalizedPath(gitDir / raw)
        cfgCandidates.add(commonDir / "config")
    except CatchableError:
      discard

  for cfgPath in cfgCandidates:
    if not fileExists(cfgPath):
      continue
    try:
      var inOrigin = false
      for rawLine in readFile(cfgPath).splitLines():
        let s = rawLine.strip()
        if s.len == 0 or s.startsWith("#") or s.startsWith(";"):
          continue
        if s.startsWith("[") and s.endsWith("]"):
          let sec = s[1 .. ^2].strip()
          inOrigin = (sec.toLowerAscii() == "remote \"origin\"")
          continue
        if inOrigin:
          let eqIdx = s.find('=')
          if eqIdx > 0 and s[0 ..< eqIdx].strip().toLowerAscii() == "url":
            let v = s[eqIdx + 1 .. ^1].strip()
            if v.len > 0:
              return v
    except CatchableError:
      discard
  return ""

proc resolveRepoId*(repoDir: string): string =
  ## Resolves canonical repo identity in priority order:
  ## 1. explicit `repo_id` in committed `.rhizo.toml`
  ## 2. normalized `git remote get-url origin`
  ## 3. first sorted root commit SHA (`git rev-list --max-parents=0 HEAD`)
  if repoDir.len == 0 or not dirExists(repoDir):
    return ""

  let explicitId = readCommittedTomlField(repoDir, "repo_id")
  if explicitId.len > 0:
    return explicitId.toLowerAscii()

  let originUrl = getGitOriginUrl(repoDir)
  if originUrl.len > 0:
    let norm = normalizeRepoUrl(originUrl)
    if norm.len > 0:
      return norm

  try:
    let (outp, code) = execCmdEx("git -C " & quoteShell(repoDir) & " rev-list --max-parents=0 HEAD")
    if code == 0:
      var roots: seq[string] = @[]
      for line in outp.splitLines():
        let trimmed = line.strip().toLowerAscii()
        if trimmed.len > 0:
          roots.add(trimmed)
      if roots.len > 0:
        roots.sort()
        return roots[0]
  except CatchableError:
    discard
  return ""

proc resolveFullConfig*(cli: CliOverrides = CliOverrides()): RhizoConfig =
  # Step 0: Pre-load .env and .env.local into process environment
  loadDotEnv()

  # Step 1: Initialize with default values (canonical project identity)
  # Priority: committed .rhizo.toml project -> normalized origin repo slug -> folder basename
  let repoRoot = findGitOrWorkspaceRoot(getCurrentDir())
  let tomlProject = if repoRoot.len > 0: readCommittedTomlField(repoRoot, "project") else: ""
  let remoteSlug = if repoRoot.len > 0 and tomlProject.len == 0:
                     repoSlugFromId(normalizeRepoUrl(getGitOriginUrl(repoRoot)))
                   else:
                     ""
  let folderName = if repoRoot.len > 0 and repoRoot.splitPath.tail notin ["", "/", "Development"]:
                     repoRoot.splitPath.tail
                   else:
                     ""
  let canonicalProject = if tomlProject.len > 0: tomlProject
                         elif remoteSlug.len > 0: remoteSlug
                         else: folderName
  let defProject = if canonicalProject.len > 0:
                     canonicalProject
                   else:
                     getCurrentDir().splitPath.tail

  # Operational Invariant: PWD vs Environment Variable Drift Guard
  # Enforced whenever execution occurs inside an active git repository / workspace
  let envProject = getEnvFirst("RHIZO_PROJECT", "A2A_PROJECT")
  let allowDrift = cli.allowDrift or (getEnv("RHIZO_ALLOW_DRIFT", "") in ["1", "true", "yes"])
  if not allowDrift and repoRoot.len > 0:
    if canonicalProject.len > 0 and canonicalProject.toLowerAscii notin ["default", "development", ""]:
      if envProject.len > 0 and envProject.toLowerAscii != canonicalProject.toLowerAscii:
        stderr.writeLine("Error: Environment variable RHIZO_PROJECT='" & envProject & "' does not match active repository project '" & canonicalProject & "' (at " & repoRoot & ").")
        stderr.writeLine("Aborting to prevent cross-project state corruption. Unset RHIZO_PROJECT, use --project, or pass --allow-drift.")
        quit(1)
  result = RhizoConfig(
    redisUrl: "redis://127.0.0.1:6379",
    prefix: "rhizo:",
    project: defProject,
    agentName: "",
    sessionId: "",
    secret: "",
    secretFile: "",
    encrypt: false,
    cluster: false,
    heartbeatTtl: 150,
    messageTtl: 604800,
    listenTimeout: 0,
    checkPersistence: true,
    profile: "default",
    provenance: initTable[string, ProvenanceEntry]()
  )

  # Record initial defaults in provenance
  result.provenance["redis_url"] = ProvenanceEntry(key: "redis_url", value: result.redisUrl, source: srcDefault, detail: "builtin default")
  result.provenance["prefix"] = ProvenanceEntry(key: "prefix", value: result.prefix, source: srcDefault, detail: "builtin default")
  result.provenance["project"] = ProvenanceEntry(key: "project", value: result.project, source: srcDefault, detail: "current directory basename")
  result.provenance["agent_name"] = ProvenanceEntry(key: "agent_name", value: "", source: srcDefault, detail: "none")
  result.provenance["session_id"] = ProvenanceEntry(key: "session_id", value: "", source: srcDefault, detail: "builtin default")
  result.provenance["encrypt"] = ProvenanceEntry(key: "encrypt", value: "false", source: srcDefault, detail: "builtin default")
  result.provenance["cluster"] = ProvenanceEntry(key: "cluster", value: "false", source: srcDefault, detail: "builtin default")
  result.provenance["heartbeat_ttl"] = ProvenanceEntry(key: "heartbeat_ttl", value: $result.heartbeatTtl, source: srcDefault, detail: "150s default")
  result.provenance["message_ttl"] = ProvenanceEntry(key: "message_ttl", value: $result.messageTtl, source: srcDefault, detail: "7 days default")
  result.provenance["listen_timeout"] = ProvenanceEntry(key: "listen_timeout", value: $result.listenTimeout, source: srcDefault, detail: "0s (infinite blocking default)")
  result.provenance["check_persistence"] = ProvenanceEntry(key: "check_persistence", value: "true", source: srcDefault, detail: "orchestrator advisory check enabled by default")

  # Resolve profile selector
  var targetProfile = cli.profile
  if targetProfile.len == 0:
    targetProfile = getEnv("RHIZO_PROFILE", "")
  if targetProfile.len > 0:
    result.profile = targetProfile

  # Step 2: Global / System Configuration
  let sysPath = getSystemConfigPath()
  if fileExists(sysPath):
    loadConfigFile(result, sysPath, srcSystemFile, targetProfile)

  # Step 3: Per-User Configuration
  let userPath = getUserConfigPath()
  if fileExists(userPath):
    loadConfigFile(result, userPath, srcUserFile, targetProfile)

  # Step 4: Workspace / Project Configuration
  let wsPath = findWorkspaceConfigPath()
  if wsPath.len > 0 and fileExists(wsPath):
    loadConfigFile(result, wsPath, srcWorkspaceFile, targetProfile)

  # Step 4b: Workspace Local Configuration Override (.rhizo.local.toml, etc.)
  let wsLocalPath = findWorkspaceLocalConfigPath(wsPath)
  if wsLocalPath.len > 0 and fileExists(wsLocalPath) and wsLocalPath != wsPath:
    loadConfigFile(result, wsLocalPath, srcWorkspaceLocalFile, targetProfile)

  # Step 5: Custom Config File Override (if provided via CLI or RHIZO_CONFIG)
  var customPath = cli.configFile
  if customPath.len == 0:
    customPath = getEnv("RHIZO_CONFIG")
  if customPath.len > 0:
    customPath = expandPathSafe(customPath)
    if fileExists(customPath):
      loadConfigFile(result, customPath, srcCustomFile, targetProfile)
    else:
      stderr.writeLine("Warning: Specified configuration file does not exist: " & customPath)

  # Step 6: Process Environment Variables
  let envRedisUrl = getEnvFirst("RHIZO_REDIS_URL", "RHIZO_VALKEY_URL", "A2A_REDIS_URL", "VALKEY_URL", "REDIS_URL")
  if envRedisUrl.len > 0:
    result.redisUrl = envRedisUrl
    result.provenance["redis_url"] = ProvenanceEntry(key: "redis_url", value: envRedisUrl, source: srcEnv, detail: "RHIZO_REDIS_URL / VALKEY_URL / REDIS_URL")

  let envPrefix = getEnvFirst("RHIZO_REDIS_PREFIX", "RHIZO_PREFIX", "A2A_REDIS_PREFIX")
  if envPrefix.len > 0:
    result.prefix = envPrefix
    result.provenance["prefix"] = ProvenanceEntry(key: "prefix", value: envPrefix, source: srcEnv, detail: "RHIZO_REDIS_PREFIX / RHIZO_PREFIX")

  if envProject.len > 0:
    result.project = envProject
    result.provenance["project"] = ProvenanceEntry(key: "project", value: envProject, source: srcEnv, detail: "RHIZO_PROJECT")

  let envAgent = getEnvFirst("RHIZO_AGENT_NAME", "MY_NAME")
  if envAgent.len > 0:
    result.agentName = envAgent
    result.provenance["agent_name"] = ProvenanceEntry(key: "agent_name", value: envAgent, source: srcEnv, detail: "RHIZO_AGENT_NAME")

  let envSessionId = getEnv("RHIZO_SESSION_ID")
  if envSessionId.len > 0:
    result.sessionId = envSessionId
    result.provenance["session_id"] = ProvenanceEntry(key: "session_id", value: envSessionId, source: srcEnv, detail: "RHIZO_SESSION_ID")

  let envSecret = getEnv("RHIZO_SECRET")
  if envSecret.len > 0:
    result.secret = envSecret
    result.provenance["secret"] = ProvenanceEntry(key: "secret", value: "[REDACTED]", source: srcEnv, detail: "RHIZO_SECRET")

  let envSecretFile = getEnv("RHIZO_SECRET_FILE")
  if envSecretFile.len > 0:
    result.secretFile = expandPathSafe(envSecretFile)
    result.provenance["secret_file"] = ProvenanceEntry(key: "secret_file", value: result.secretFile, source: srcEnv, detail: "RHIZO_SECRET_FILE")

  let envEnc = getEnv("RHIZO_ENCRYPT")
  if envEnc.len > 0:
    let b = envEnc in ["1", "true", "TRUE", "yes"]
    result.encrypt = b
    result.provenance["encrypt"] = ProvenanceEntry(key: "encrypt", value: $b, source: srcEnv, detail: "RHIZO_ENCRYPT=" & envEnc)

  let envCluster = getEnv("RHIZO_CLUSTER")
  if envCluster.len > 0:
    let b = envCluster in ["1", "true", "TRUE", "yes"]
    result.cluster = b
    result.provenance["cluster"] = ProvenanceEntry(key: "cluster", value: $b, source: srcEnv, detail: "RHIZO_CLUSTER=" & envCluster)

  let envCheckPersist = getEnv("RHIZO_CHECK_PERSISTENCE")
  if envCheckPersist.len > 0:
    let b = envCheckPersist.toLowerAscii in ["1", "true", "TRUE", "yes"]
    result.checkPersistence = b
    result.provenance["check_persistence"] = ProvenanceEntry(key: "check_persistence", value: $b, source: srcEnv, detail: "RHIZO_CHECK_PERSISTENCE=" & envCheckPersist)

  # Step 7: Explicit CLI Arguments
  if cli.redisUrl.len > 0:
    result.redisUrl = cli.redisUrl
    result.provenance["redis_url"] = ProvenanceEntry(key: "redis_url", value: cli.redisUrl, source: srcCli, detail: "--redis-url")

  if cli.prefix.len > 0:
    result.prefix = cli.prefix
    result.provenance["prefix"] = ProvenanceEntry(key: "prefix", value: cli.prefix, source: srcCli, detail: "--prefix")

  if cli.project.len > 0:
    result.project = cli.project
    result.provenance["project"] = ProvenanceEntry(key: "project", value: cli.project, source: srcCli, detail: "--project")

  if cli.agentName.len > 0:
    result.agentName = cli.agentName
    result.provenance["agent_name"] = ProvenanceEntry(key: "agent_name", value: cli.agentName, source: srcCli, detail: "--agent-name")

  if cli.sessionId.len > 0:
    result.sessionId = cli.sessionId
    result.provenance["session_id"] = ProvenanceEntry(key: "session_id", value: cli.sessionId, source: srcCli, detail: "--session-id")

  if cli.secret.len > 0:
    result.secret = cli.secret
    result.provenance["secret"] = ProvenanceEntry(key: "secret", value: "[REDACTED]", source: srcCli, detail: "--secret")

  if cli.secretFile.len > 0:
    result.secretFile = expandPathSafe(cli.secretFile)
    result.provenance["secret_file"] = ProvenanceEntry(key: "secret_file", value: result.secretFile, source: srcCli, detail: "--secret-file")

  if cli.encrypt.isSome:
    let b = cli.encrypt.get()
    result.encrypt = b
    result.provenance["encrypt"] = ProvenanceEntry(key: "encrypt", value: $b, source: srcCli, detail: "--encrypt")

  if cli.cluster.isSome:
    let b = cli.cluster.get()
    result.cluster = b
    result.provenance["cluster"] = ProvenanceEntry(key: "cluster", value: $b, source: srcCli, detail: "--cluster")

  if cli.timeout.isSome:
    let t = cli.timeout.get()
    result.listenTimeout = t
    result.provenance["listen_timeout"] = ProvenanceEntry(key: "listen_timeout", value: $t, source: srcCli, detail: "--timeout")

  # Redis Cluster Hash Tag Enforcement
  if result.cluster and not (result.prefix.contains('{') and result.prefix.contains('}')):
    let base = if result.prefix.endsWith(":"): result.prefix[0 .. ^2] else: result.prefix
    result.prefix = "{" & base & ":" & result.project & "}:"
    result.provenance["prefix"] = ProvenanceEntry(key: "prefix", value: result.prefix, source: srcDefault, detail: "Cluster hash tag auto-applied")

  # Auto-detect Session ID if unpopulated
  if result.sessionId.len == 0:
    let autoSid = detectCurrentSessionId()
    if autoSid.len > 0:
      result.sessionId = autoSid
      result.provenance["session_id"] = ProvenanceEntry(key: "session_id", value: autoSid, source: srcEnv, detail: "auto-detected harness session")

  result.forceSteal = cli.forceSteal or (getEnv("RHIZO_FORCE_STEAL", "") in ["1", "true", "yes"])
  result.allowDrift = allowDrift
  result.allProjects = cli.allProjects or (getEnv("RHIZO_ALL_PROJECTS", "") in ["1", "true", "yes"])
  result.globalLock = cli.globalLock or (getEnv("RHIZO_GLOBAL_LOCK", "") in ["1", "true", "yes"])
  result.crossProject = if cli.crossProject.len > 0: cli.crossProject else: getEnv("RHIZO_CROSS_PROJECT", "")

# Starter TOML template
const starterTomlContent* = """# Rhizo Configuration File (.rhizo.toml)
# Tiered inter-assistant communication bus over Redis

# Redis connection endpoint
redis_url = "redis://127.0.0.1:6379"

# Key namespace prefix
prefix = "rhizo:"

# Project isolation group
# project = "my-project"

# Cryptographic payload encryption (AES-256-CBC)
encrypt = false

# Redis Cluster support (automatically applies {prefix:project} hash tags)
cluster = false

# Heartbeat TTL in seconds for agent registration
heartbeat_ttl = 150

# Maximum message lifetime in seconds (default 7 days)
message_ttl = 604800

# Default listen timeout in seconds (0 = block indefinitely until message arrives)
listen_timeout = 0

# Optional path to shared secret file (kept out of version control)
# secret_file = "~/.config/rhizo/secret"

# [profiles.staging]
# redis_url = "rediss://staging.internal:6380"
# prefix = "stg:rhizo:"
# encrypt = true

# [profiles.prod]
# redis_url = "rediss://cluster.internal:6379"
# cluster = true
# encrypt = true
"""

proc formatConfigTable*(cfg: RhizoConfig): string =
  var lines: seq[string] = @[]
  lines.add("SETTING              VALUE                         SOURCE             DETAIL")
  lines.add("------------------------------------------------------------------------------------------------------------------------")
  
  let orderedKeys = [
    "redis_url", "prefix", "project", "agent_name", "secret", "secret_file",
    "encrypt", "cluster", "heartbeat_ttl", "message_ttl", "listen_timeout", "check_persistence"
  ]
  for k in orderedKeys:
    if cfg.provenance.hasKey(k):
      let entry = cfg.provenance[k]
      let valStr = if entry.value.len > 28: entry.value[0..24] & "..." else: entry.value
      lines.add(entry.key.alignLeft(21) & valStr.alignLeft(30) & sourceLabel(entry.source).alignLeft(19) & entry.detail)
  
  if cfg.activeConfigFile.len > 0:
    lines.add("active_config".alignLeft(21) & cfg.activeConfigFile.alignLeft(30) & "file".alignLeft(19) & "loaded")
  lines.add("active_profile".alignLeft(21) & cfg.profile.alignLeft(30) & "profile".alignLeft(19) & "-")
  return lines.join("\n")

proc formatConfigJson*(cfg: RhizoConfig): string =
  var root = newJObject()
  for k, v in cfg.provenance:
    var entryObj = newJObject()
    entryObj["value"] = %v.value
    entryObj["source"] = %sourceLabel(v.source)
    entryObj["detail"] = %v.detail
    root[k] = entryObj
  root["active_profile"] = %cfg.profile
  if cfg.activeConfigFile.len > 0:
    root["active_config"] = %cfg.activeConfigFile
  return pretty(root)

proc formatConfigPaths*(): string =
  var lines: seq[string] = @[]
  let sys = getSystemConfigPath()
  let sysStatus = if fileExists(sys): "[FOUND]" else: "[NOT FOUND]"
  lines.add("System config    : " & sys & " " & sysStatus)

  let usr = getUserConfigPath()
  let usrStatus = if fileExists(usr): "[FOUND]" else: "[NOT FOUND]"
  lines.add("User config      : " & usr & " " & usrStatus)

  let ws = findWorkspaceConfigPath()
  let wsStatus = if ws.len > 0 and fileExists(ws): "[FOUND: " & ws & "]" else: "[NOT FOUND in current tree]"
  lines.add("Workspace config : " & wsStatus)
  return lines.join("\n")

proc secureFilePermissions*(path: string) =
  when not defined(windows):
    try:
      setFilePermissions(path, {fpUserRead, fpUserWrite})
    except CatchableError:
      discard

proc initConfigFile*(target: string = "workspace", force: bool = false): string =
  let norm = target.toLowerAscii.strip(chars = {'-', ' '})
  let path = if norm in ["user", "global", "home", "u"]:
    getUserConfigPath()
  else:
    getCurrentDir() / ".rhizo.toml"

  if fileExists(path) and not force:
    return "Error: Config file already exists at " & path & " (use --force to overwrite)"
  
  createDir(path.splitPath.head)
  writeFile(path, starterTomlContent)
  secureFilePermissions(path)
  return "Initialized Rhizo configuration at: " & path
