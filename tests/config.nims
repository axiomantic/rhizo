# rhizo/tests/config.nims
import std/[os, strutils]

let repoRoot = parentDir(thisDir())

for candidate in [
  thisDir() & "/../../tripwire/src",
  thisDir() & "/../../../../tripwire/src",
  getEnv("HOME", "") & "/Development/tripwire/src",
]:
  if candidate.len > 0 and dirExists(candidate):
    switch("path", candidate)
    break
switch("path", repoRoot / "src")
switch("path", "plugins")
switch("import", "tripwire/auto")
switch("import", "redis_tripwire")
switch("define", "tripwireActive")
switch("define", "inProcessTest")
switch("define", "TripwireCapThreshold:500")
switch("warning", "UnusedImport:off")

# Project-scoped test cache & binary isolation (prevents ~/.cache/nim and tests/ pollution)
let testCacheRoot = getEnv("NIMCACHE", repoRoot / "nimcache") / "tests"
switch("nimcache", testCacheRoot / projectName())
switch("outdir", repoRoot / "nimcache" / "bin")
