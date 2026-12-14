import std/[algorithm, os, strutils]

# Package
version = "0.2.41"
author = "Axiomantic"
description =
  "High Performance Inter-Assistant Redis Bus & Multi-Agent Coordination Mesh"
license = "MIT"
srcDir = "src"
bin = @["rhizo"]
binDir = "bin"

# Dependencies
requires "nim >= 2.0.0"
requires "yaml >= 2.1.0"
requires "https://github.com/elijahr/redis.git#feat/timeouts-and-reconnect"
requires "typestates >= 0.13.0"

# Bounded test runner
#
# std/unittest has no per-test timeout, so every suite runs under a wall-clock
# bound enforced here. Compilation is unbounded; execution is wrapped in GNU
# `timeout --kill-after=10 <secs>` with stdin redirected from the null device so
# a suite can never block on a TTY read. Without GNU `timeout`/`gtimeout` (stock
# macOS, Windows) it falls back to scripts/bounded_run.nim, a portable Nim
# runner with the same semantics; `RHIZO_FORCE_PORTABLE_TIMEOUT=1` forces
# that fallback. Override the budget with
# `RHIZO_TEST_TIMEOUT=<secs>`; `=0` disables the bound for
# local debugging only.

const
  DefaultSuiteTimeoutSec = 300
  TimeoutEnvVar = "RHIZO_TEST_TIMEOUT"
  ForcePortableEnvVar = "RHIZO_FORCE_PORTABLE_TIMEOUT"

proc suiteTimeoutSec(default: int): int =
  if not existsEnv(TimeoutEnvVar):
    return default
  let raw = getEnv(TimeoutEnvVar).strip()
  try:
    result = parseInt(raw)
  except ValueError:
    quit("ERROR: " & TimeoutEnvVar & "='" & raw & "' is not an integer", 1)
  if result < 0:
    quit("ERROR: " & TimeoutEnvVar & " must be >= 0 (got " & raw & ")", 1)

proc gnuTimeoutExe(): string =
  ## Resolve a GNU-compatible `timeout` (empty when absent or when the portable
  ## runner is forced). Windows' `timeout.exe` fails the `--version` probe.
  if getEnv(ForcePortableEnvVar) == "1":
    return ""
  for candidate in ["gtimeout", "timeout"]:
    let exe = findExe(candidate)
    if exe.len > 0 and gorgeEx(quoteShell(exe) & " --version").exitCode == 0:
      return exe

var portableRunnerBuilt = false

proc portableRunner(): string =
  ## Compile scripts/bounded_run.nim once per nimble invocation (nim's own
  ## cache keeps repeat builds cheap): the fallback bound for hosts without GNU
  ## `timeout` (stock macOS, Windows).
  let
    src = thisDir() / "scripts" / "bounded_run.nim"
    dir = thisDir() / "nimcache" / "tools"
  result = dir / "bounded_run" & ExeExt
  if not portableRunnerBuilt:
    mkDir dir
    # Build under a unique name, then rename into place: concurrent nimble runs
    # (e.g. `just test` + `just test-fast`) never see a half-written binary.
    # NimScript has no pid/clock: take a per-process token from the shell
    # (`$$` is the pid of that shell; cmd.exe's %RANDOM% on Windows).
    when defined(windows):
      const tokenCmd = "echo %RANDOM%%RANDOM%%RANDOM%"
    else:
      const tokenCmd = "echo $$"
    let
      token = gorgeEx(tokenCmd).output.strip()
      tmp = dir / ("bounded_run_" & token & ExeExt)
    try:
      let (output, code) =
        gorgeEx("nim c --hints:off -o:" & quoteShell(tmp) & " " & quoteShell(src))
      if code != 0:
        quit(
          "ERROR: cannot build the portable bounded runner " & src &
            "; refusing to run test suites unbounded (install GNU coreutils, or set " &
            TimeoutEnvVar & "=0 to opt out for local debugging)\n" & output,
          1,
        )
      try:
        mvFile(tmp, result)
      except OSError:
        # Windows cannot replace a running binary; the existing one is equivalent.
        if not fileExists(result):
          quit("ERROR: cannot install the portable bounded runner at " & result, 1)
    finally:
      if fileExists(tmp):
        rmFile(tmp)
    portableRunnerBuilt = true

proc pruneTestBinaries() =
  ## Remove compiled test binaries without an extension left in tests/.
  for file in listFiles("tests"):
    let (_, _, ext) = splitFile(file)
    if ext.len == 0 and file.fileExists:
      try:
        rmFile(file)
      except OSError:
        discard

proc runSuite(
    file: string,
    timeoutSec = DefaultSuiteTimeoutSec,
    extraCompileFlags = "",
    removeSourceAfterCompile = false,
) =
  ## Compile `file`, then execute it under a wall-clock bound. The compiled
  ## binary is removed afterwards whether the suite passes, fails, or times out.
  ## With `removeSourceAfterCompile` the generated source is deleted as soon as
  ## it is compiled, so it cannot outlive a killed or timed-out run.
  let
    secs = suiteTimeoutSec(timeoutSec)
    gnu =
      if secs == 0:
        ""
      else:
        gnuTimeoutExe()
    portable =
      if secs == 0 or gnu.len > 0:
        ""
      else:
        portableRunner()
    bin = thisDir() / "nimcache" / "bin" / splitFile(file).name & ExeExt
  when defined(windows):
    const devNull = "NUL"
  else:
    const devNull = "/dev/null"
  try:
    var compileCmd = "nim c --hints:off"
    if extraCompileFlags.len > 0:
      compileCmd.add " " & extraCompileFlags
    compileCmd.add " -o:" & quoteShell(bin) & " " & quoteShell(file)
    exec compileCmd
    if removeSourceAfterCompile and fileExists(file):
      rmFile(file)
    # No early `return` in this try: on Nim >= 2.4 a `return` inside try/finally
    # trips the NimScript VM assertion `savedPC < 0` (vm.nim), so branch instead.
    if secs == 0:
      echo "WARNING: " & TimeoutEnvVar & "=0; running " & file & " unbounded"
      exec quoteShell(bin) & " < " & devNull
    elif portable.len > 0:
      # No shell constructs: the helper nulls stdin, enforces the bound and
      # prints the TIMEOUT report itself.
      exec quoteShell(portable) & " " & $secs & " " & quoteShell(file) & " " &
        quoteShell(bin)
    else:
      let bounded =
        quoteShell(gnu) & " --kill-after=10 " & $secs & " " & quoteShell(bin) & " < " &
        devNull
      when defined(windows):
        exec bounded
      else:
        # The report is assembled by printf so the literal marker never appears in
        # the command text that nimscript echoes on any non-zero exit.
        exec bounded & " || { rc=$?; if [ $rc -eq 124 ] || [ $rc -eq 137 ]; then " &
          "printf '%sOUT: %s exceeded %ss\\n' TIME " & quoteShell(file) & " " & $secs &
          " >&2; fi; exit $rc; }"
  finally:
    if fileExists(bin):
      rmFile(bin)

proc collectTestFiles(dir: string, excludeIntegration = false): seq[string] =
  if not dirExists(dir):
    return
  for file in listFiles(dir):
    let (_, name, ext) = splitFile(file)
    if ext == ".nim" and name.startsWith("t") and name != "test_helpers":
      if not excludeIntegration or not name.endsWith("_integration"):
        result.add file
  sort(result)

proc testSuites(): seq[string] =
  ## Nim convention: test modules are `tests/t*.nim` (e.g. `test_foo.nim`, `tfoo.nim`)
  ## and optional pure unit suites under `tests/unit/t*.nim`.
  result = collectTestFiles("tests")
  result.add collectTestFiles("tests/unit")
  sort(result)

proc unitTestSuites(): seq[string] =
  ## Collect pure unit test suites: `tests/unit/t*.nim` if present and non-empty,
  ## otherwise `tests/t*.nim` excluding `*_integration.nim`.
  result = collectTestFiles("tests/unit")
  if result.len == 0:
    result = collectTestFiles("tests", excludeIntegration = true)

proc runBundledSuites(
    files: seq[string], bundleName = "megatest", timeoutSec = DefaultSuiteTimeoutSec
) =
  ## Bundle unit test suites into a temporary driver and run under `runSuite`.
  if files.len == 0:
    quit("ERROR: no unit test suites found in tests/ or tests/unit/", 1)
  let cacheDir = thisDir() / "nimcache"
  mkDir(cacheDir)
  let driver = cacheDir / bundleName & ".nim"
  var body = ""
  for file in files:
    var modPath = file.changeFileExt("").replace('\\', '/')
    if modPath.startsWith("tests/"):
      modPath = modPath["tests/".len .. ^1]
    body.add "import \"" & modPath & "\"\n"
  let
    testsDir = thisDir() / "tests"
    srcDir = thisDir() / "src"
  var extraFlags = "--path:" & quoteShell(testsDir) & " --path:" & quoteShell(srcDir)
  writeFile(driver, body)
  try:
    runSuite(driver, timeoutSec, extraFlags, removeSourceAfterCompile = true)
  finally:
    if fileExists(driver):
      rmFile(driver)

# Tasks

task test, "Run test suite (each suite bounded by a wall-clock timeout)":
  try:
    for file in testSuites():
      runSuite(file)
  finally:
    pruneTestBinaries()

task testFast, "Bundle pure unit test suites into one binary (bounded timeout)":
  try:
    runBundledSuites(unitTestSuites())
  finally:
    pruneTestBinaries()

after build:
  when defined(macosx) or defined(darwin):
    echo "[BUILD] Ad-hoc codesigning binary on macOS to prevent AMFI SIGKILL..."
    exec "codesign -s - -f bin/rhizo"
