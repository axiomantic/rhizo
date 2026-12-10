# rhizo/tests/config.nims
for candidate in [
  thisDir() & "/../../tripwire/src",
  thisDir() & "/../../../../tripwire/src",
  getEnv("HOME", "") & "/Development/tripwire/src"
]:
  if candidate.len > 0 and dirExists(candidate):
    switch("path", candidate)
    break
switch("path", "../src")
switch("path", "plugins")
switch("import", "tripwire/auto")
switch("import", "redis_tripwire")
switch("define", "tripwireActive")
switch("define", "inProcessTest")
switch("define", "TripwireCapThreshold:500")
switch("warning", "UnusedImport:off")
