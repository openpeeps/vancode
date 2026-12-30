switch("path", "$projectDir/../src")

# Tests dynload the backend shared library through ffi/client (the
# vancodeLibPath strdefine). Prefer a checkout build in dist/; on an
# unbuilt checkout (CI `nimble test` compiles tests against the
# checkout sources before any local library build) fall back to the
# copy built by the nimble after-install hook in the installed
# package directory, newest first.
import os

when defined(windows):
  const vcLibName = "libvancode.dll"
elif defined(macosx):
  const vcLibName = "libvancode.dylib"
else:
  const vcLibName = "libvancode.so"

proc newestIn(container, prefix, suffix: string): string =
  ## Newest `container/<prefix>*/suffix` (regular file), or "".
  result = ""
  when defined(windows):
    if dirExists(container):
      for kind, path in walkDir(container):
        let fn = path.extractFilename()
        if kind == pcDir and fn.len >= prefix.len and
            fn[0 ..< prefix.len] == prefix:
          let cand = path / suffix
          if fileExists(cand):
            result = cand
            break
  else:
    # NimScript has no file-mtime procs; ask the shell instead.
    let pat = container & "/" & prefix & "*/" & suffix
    var listing = staticExec("ls -t " & pat & " 2>/dev/null | head -n 1")
    while listing.len > 0 and listing[^1] in {'\n', '\r', ' '}:
      listing.setLen(listing.len - 1)
    if listing.len > 0 and fileExists(listing):
      result = listing

let vcHome = getEnv("HOME", getEnv("USERPROFILE"))
let vcCheckoutDist =
  currentSourcePath().parentDir.parentDir / "dist" / vcLibName
var vcLibPath = ""
if fileExists(vcCheckoutDist):
  vcLibPath = vcCheckoutDist
elif vcHome.len > 0:
  vcLibPath = newestIn(vcHome / ".nimble/pkgs2", "vancode-",
    "dist" / vcLibName)
  if vcLibPath.len == 0:
    vcLibPath = newestIn(vcHome / ".clue/packages/vancode", "",
      "dist" / vcLibName)
  if vcLibPath.len == 0:
    let cand = vcHome / ".clue/packages/vancode/dist" / vcLibName
    if fileExists(cand):
      vcLibPath = cand
if vcLibPath.len > 0:
  switch("define", "vancodeLibPath:" & vcLibPath)
