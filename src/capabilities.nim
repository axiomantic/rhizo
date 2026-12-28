# src/capabilities.nim
# Host OS/architecture detection, worker capability normalization, and affinity requirement parsing.

import std/[algorithm, json, os, sets, strutils]

proc normalizeOs*(raw: string): string =
  let low = raw.strip().toLowerAscii()
  case low
  of "macosx", "macos", "darwin":
    "darwin"
  of "linux":
    "linux"
  of "windows", "win32", "win64":
    "windows"
  else:
    low

proc normalizeArch*(raw: string): string =
  let low = raw.strip().toLowerAscii()
  case low
  of "amd64", "x86_64", "x64":
    "x86_64"
  of "arm64", "aarch64":
    "arm64"
  of "i386", "i686", "x86":
    "x86"
  else:
    low

proc detectOs*(): string =
  let envOs = getEnv("RHIZO_OS", "").strip()
  if envOs.len > 0:
    return normalizeOs(envOs)
  return normalizeOs(hostOS)

proc detectArch*(): string =
  let envArch = getEnv("RHIZO_ARCH", "").strip()
  if envArch.len > 0:
    return normalizeArch(envArch)
  return normalizeArch(hostCPU)

proc addCaps(target: var HashSet[string], raw: string) =
  for part in raw.split(','):
    let trimmed = part.strip().toLowerAscii()
    if trimmed.len > 0:
      target.incl(trimmed)

proc resolveCapabilities*(flagCaps: seq[string]): seq[string] =
  var seen = initHashSet[string]()
  addCaps(seen, getEnv("RHIZO_CAPABILITIES", ""))
  for item in flagCaps:
    addCaps(seen, item)
  result = @[]
  for cap in seen:
    result.add(cap)
  result.sort()

proc parseAffinitySpec*(raw: string): JsonNode =
  let trimmedRaw = raw.strip()
  if trimmedRaw.len == 0:
    raise newException(ValueError, "Affinity requirement spec cannot be empty")

  var res = newJObject()
  var caps = initHashSet[string]()

  for entry in trimmedRaw.split(','):
    let token = entry.strip()
    if token.len == 0:
      raise newException(ValueError, "Empty entry in affinity requirement spec: '" & raw & "'")
    let eqIdx = token.find('=')
    if eqIdx <= 0 or eqIdx == token.high:
      raise newException(ValueError, "Malformed affinity requirement '" & token & "' (expected key=value)")
    let key = token[0 ..< eqIdx].strip().toLowerAscii()
    let val = token[eqIdx + 1 .. ^1].strip().toLowerAscii()
    if key.len == 0 or val.len == 0:
      raise newException(ValueError, "Malformed affinity requirement '" & token & "' (empty key or value)")

    case key
    of "os":
      let normOs = normalizeOs(val)
      if res.hasKey("os") and res["os"].getStr() != normOs:
        raise newException(ValueError, "Conflicting duplicate 'os' requirement: '" & res["os"].getStr() & "' vs '" & normOs & "'")
      res["os"] = %normOs
    of "arch":
      let normArch = normalizeArch(val)
      if res.hasKey("arch") and res["arch"].getStr() != normArch:
        raise newException(ValueError, "Conflicting duplicate 'arch' requirement: '" & res["arch"].getStr() & "' vs '" & normArch & "'")
      res["arch"] = %normArch
    of "repo_id":
      if res.hasKey("repo_id") and res["repo_id"].getStr() != val:
        raise newException(ValueError, "Conflicting duplicate 'repo_id' requirement: '" & res["repo_id"].getStr() & "' vs '" & val & "'")
      res["repo_id"] = %val
    of "cap":
      caps.incl(val)
    else:
      raise newException(ValueError, "Unknown affinity requirement key '" & key & "' (valid keys: os, arch, repo_id, cap)")

  if caps.len > 0:
    var capList: seq[string] = @[]
    for c in caps:
      capList.add(c)
    capList.sort()
    var capArr = newJArray()
    for c in capList:
      capArr.add(%c)
    res["capabilities"] = capArr

  if res.len == 0:
    raise newException(ValueError, "Affinity requirement spec produced no constraints")
  return res
