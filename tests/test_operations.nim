import std/[os, tempfiles, unittest, options, json, osproc, strutils]
import datpkgr/config
import datpkgr/operations
import datpkgr/install
import datpkgr/store
import datpkgr/types
import helpers

var submodCalls {.threadvar.}: seq[string]
var capturedLog {.threadvar.}: seq[string]

proc recordSubmod(name, dest: string) {.gcsafe.} =
  submodCalls.add(name & "|" & dest)

proc recordLog(level: LogLevel, msg: string) {.gcsafe.} =
  capturedLog.add(msg)

var hookSeen {.threadvar.}: seq[string]
var hookCfg {.threadvar.}: DatpkgrConfig

proc recordAfterHook(name, installDir: string): bool =
  hookSeen.add(name & "|" & $hookCfg.installedRecords(name).len &
    "|" & $hookCfg.allInstalledPaths().len & "|" & installDir)
  true

suite "operations — pkgNameFromUrl":
  test "github https url":
    check pkgNameFromUrl("https://github.com/openpeeps/spry") == "spry"
    check pkgNameFromUrl("https://github.com/openpeeps/spry.git") == "spry"

  test "scp-like ssh url":
    check pkgNameFromUrl("git@github.com:openpeeps/spry.git") == "spry"

  test "git+ and ssh:// urls":
    check pkgNameFromUrl("git+https://github.com/openpeeps/spry.git") == "spry"
    check pkgNameFromUrl("ssh://git@github.com/openpeeps/spry.git") == "spry"

  test "ref and query suffixes are stripped":
    check pkgNameFromUrl("https://github.com/openpeeps/spry#master") == "spry"
    check pkgNameFromUrl("https://github.com/openpeeps/spry?ref=main") == "spry"

  test "url with a path deeper than owner/repo takes the last segment":
    check pkgNameFromUrl("https://github.com/openpeeps/awesome/spry") == "spry"

suite "operations — parseFeatureFlags":
  test "splits comma-separated flags and strips whitespace":
    check parseFeatureFlags("ssl,jwt") == @["ssl", "jwt"]
    check parseFeatureFlags("ssl, jwt, async") == @["ssl", "jwt", "async"]

  test "empty input yields no flags":
    check parseFeatureFlags("") == newSeq[string]()
    check parseFeatureFlags(",") == newSeq[string]()

suite "operations — isGitUrl":
  test "recognises git urls":
    check isGitUrl("https://github.com/openpeeps/spry")
    check isGitUrl("http://github.com/openpeeps/spry")
    check isGitUrl("git@github.com:openpeeps/spry.git")
    check isGitUrl("git+https://github.com/openpeeps/spry")
    check isGitUrl("ssh://git@github.com/openpeeps/spry.git")

  test "rejects plain package names":
    check not isGitUrl("spry")
    check not isGitUrl("spry@1.2.0")
    check not isGitUrl("/usr/local/spry")

suite "operations — pluralize":
  test "singular for 1, plural otherwise":
    check pluralize(1, "version") == "version"
    check pluralize(0, "version") == "versions"
    check pluralize(2, "version") == "versions"
    check pluralize(10, "package") == "packages"

suite "operations — depName":
  test "uses name when present, else url basename":
    check depName(PkgDependency(name: "spry", url: "")) == "spry"
    check depName(PkgDependency(name: "", url: "https://github.com/openpeeps/spry.git")) == "spry"
    check depName(PkgDependency(name: "", url: "")) == ""

suite "operations — isRecordRoot":
  test "normal install records only the requested package as root":
    check isRecordRoot("tim", "tim", false, @[]) == true
    check isRecordRoot("datpkgr", "tim", false, @[]) == false

  test "depsOnly skips the root and marks its direct deps as roots":
    check isRecordRoot("tim", "tim", true, @["datpkgr"]) == false
    check isRecordRoot("datpkgr", "tim", true, @["datpkgr"]) == true
    check isRecordRoot("malebolgia", "tim", true, @["datpkgr"]) == false

  test "depsOnly with no direct deps records nothing as root":
    check isRecordRoot("tim", "tim", true, @[]) == false

suite "operations — notifySubmodules":
  test "destHasSubmodules reflects .gitmodules presence":
    let dir = createTempDir("datpkgr_sub_", "")
    defer: removeDir(dir)
    check not destHasSubmodules(dir)
    writeFile(dir / ".gitmodules", "[submodule \"vendor/child\"]\n")
    check destHasSubmodules(dir)

  test "fires onSubmodules when enabled and .gitmodules present":
    let cfg = tempCfg()
    defer: cleanupCfg(cfg)
    cfg.allowSubmodules = true
    cfg.callbacks.onSubmodules = recordSubmod
    let dir = createTempDir("datpkgr_sub_", "")
    defer: removeDir(dir)
    writeFile(dir / ".gitmodules", "[submodule \"vendor/child\"]\n")
    submodCalls = @[]
    cfg.notifySubmodules("zlib", dir)
    check submodCalls == @["zlib|" & dir]

  test "silent when disabled or without .gitmodules":
    let cfg = tempCfg()
    defer: cleanupCfg(cfg)
    cfg.allowSubmodules = true
    cfg.callbacks.onSubmodules = recordSubmod
    let bare = createTempDir("datpkgr_sub_", "")
    defer: removeDir(bare)
    submodCalls = @[]
    cfg.notifySubmodules("zlib", bare)
    check submodCalls.len == 0
    let withSub = createTempDir("datpkgr_sub_", "")
    defer: removeDir(withSub)
    writeFile(withSub / ".gitmodules", "[submodule \"vendor/child\"]\n")
    cfg.allowSubmodules = false
    cfg.notifySubmodules("zlib", withSub)
    check submodCalls.len == 0

  test "falls back to indented log line without callback":
    let cfg = tempCfg()
    defer: cleanupCfg(cfg)
    cfg.allowSubmodules = true
    cfg.callbacks.onSubmodules = nil
    cfg.callbacks.log = recordLog
    let dir = createTempDir("datpkgr_sub_", "")
    defer: removeDir(dir)
    writeFile(dir / ".gitmodules", "[submodule \"vendor/child\"]\n")
    capturedLog = @[]
    cfg.notifySubmodules("zlib", dir)
    check capturedLog == @["    Installing with submodules"]

suite "operations — ensureDirectPackageRecord":
  test "inserts a direct row once":
    let cfg = tempCfg()
    defer: cleanupCfg(cfg)
    cfg.initDatpkgr()
    cfg.ensureDirectPackageRecord("localpkg", "", "a local package", "MIT", "local")
    let m = cfg.fetchPkgMeta("localpkg", "direct")
    check m.isSome
    check m.get().url == ""
    # second call with different details must not duplicate
    cfg.ensureDirectPackageRecord("localpkg", "https://example.com/other", "changed", "MIT")
    check cfg.fetchAllPkgMetas("localpkg").len == 1
    # visible under its own source only, not the default one
    check cfg.fetchPkgMeta("localpkg", "nim-lang").isNone

suite "operations — resolveRootMeta":
  test "falls back to another source when the requested one misses":
    let cfg = tempCfg()
    defer: cleanupCfg(cfg)
    cfg.defaultSourceName = "nim-lang"
    cfg.defaultRegistryUrl = "https://example.com/a.json"
    cfg.initDatpkgr()
    let data = %*[{"name": "directonly", "url": "https://github.com/org/directonly", "method": "git",
      "tags": [], "description": "d", "license": "MIT", "web": "https://example.com"}]
    discard cfg.seedPackagesTable(data, "direct")
    let m = cfg.resolveRootMeta("directonly", "")
    check m.isSome
    check m.get().url == "https://github.com/org/directonly"
    let m2 = cfg.resolveRootMeta("directonly", "nim-lang")
    check m2.isSome
    check cfg.resolveRootMeta("missing", "").isNone

  test "prefers the requested source on a direct hit":
    let cfg = tempCfg()
    defer: cleanupCfg(cfg)
    cfg.defaultSourceName = "nim-lang"
    cfg.defaultRegistryUrl = "https://example.com/a.json"
    cfg.initDatpkgr()
    let data = %*[{"name": "pkg", "url": "https://github.com/org/pkg", "method": "git",
      "tags": [], "description": "d", "license": "MIT", "web": "https://example.com"}]
    discard cfg.seedPackagesTable(data, "nim-lang")
    discard cfg.seedPackagesTable(data, "direct")
    cfg.saveSources(@[Source(name: "nim-lang", url: "https://example.com/a.json"),
                      Source(name: "direct", url: "https://example.com/b.json")])
    let m = cfg.resolveRootMeta("pkg", "")
    check m.isSome
    check m.get().url == "https://github.com/org/pkg"

suite "operations — installPackage develop root":
  test "develop checkout installs with no registry row and no network":
    let cfg = tempCfg()
    defer: cleanupCfg(cfg)
    cfg.manifestParser = fakeParser
    cfg.initDatpkgr()
    let srcDir = createTempDir("datpkgr_devsrc_", "")
    defer:
      cfg.safeRemoveSymlink(cfg.developPath() / "devpkg")
      removeDir(srcDir)
    writeFile(srcDir / "manifest.json", "version = \"1.2.3\"\n")
    check cfg.createDevelopLink(srcDir, cfg.developPath() / "devpkg")
    check cfg.fetchPkgMeta("devpkg", "nim-lang").isSome
    check cfg.installPackage("devpkg", verbose = false, suppressSummary = true)
    check cfg.installedRecords("devpkg").len == 1

suite "operations — update helpers":
  test "isOutdatedUpdate compares semver, empty means missing":
    check isOutdatedUpdate("", "1.0.0")
    check not isOutdatedUpdate("1.0.0", "1.0.0")
    check isOutdatedUpdate("1.0.0", "1.1.0")
    check not isOutdatedUpdate("2.0.0", "1.9.9")

  test "isOutdatedUpdate treats identical non-semver as current":
    check not isOutdatedUpdate("HEAD", "HEAD")
    check isOutdatedUpdate("HEAD", "1.0.0")
    check isOutdatedUpdate("main", "0.2.0")

  test "updatePackages with no names is a no-op success":
    let cfg = tempCfg()
    defer: cleanupCfg(cfg)
    cfg.initDatpkgr()
    check cfg.updatePackages(@[], verbose = false)

proc strictParser(content: string, path: string): Manifest =
  ## Test parser that rejects manifests without a version line.
  if "version =" notin content:
    raise newException(CatchableError, path & ": missing version")
  fakeParser(content, path)

proc gitFixture(dir, args: string) =
  let (_, code) = execCmdEx("git -C " & quoteShell(dir) & " " & args)
  check code == 0

proc makeGitRepo(base, name: string; manifest = ""): string =
  ## Local git fixture at `base/name`, optionally carrying manifest.json.
  result = base / name
  createDir(result)
  if manifest.len > 0:
    writeFile(result / "manifest.json", manifest)
  else:
    writeFile(result / "readme.txt", "not a package\n")
  discard execCmdEx("git init -q " & quoteShell(result))
  gitFixture(result, "config user.email t@t.t")
  gitFixture(result, "config user.name t")
  gitFixture(result, "add -A")
  gitFixture(result, "commit -qm init")

suite "operations — requiredManifestFile":
  test "unset (default) keeps legacy behavior and installs anything":
    let cfg = tempCfg()
    defer: cleanupCfg(cfg)
    check cfg.requiredManifestFile.isNone
    cfg.manifestParser = fakeParser
    cfg.initDatpkgr()
    let base = createTempDir("datpkgr_req_", "")
    defer: removeDir(base)
    let repo = makeGitRepo(base, "pkgplain")
    check cfg.installPackage("pkgplain", url = repo, verbose = false,
      suppressSummary = true)
    check cfg.installedRecords("pkgplain").len == 1

  test "strict rejects a clone without the required file":
    let cfg = tempCfg()
    defer: cleanupCfg(cfg)
    cfg.manifestParser = fakeParser
    cfg.requiredManifestFile = some("manifest.json")
    cfg.initDatpkgr()
    let base = createTempDir("datpkgr_req_", "")
    defer: removeDir(base)
    let repo = makeGitRepo(base, "nopkg")
    check not cfg.installPackage("nopkg", url = repo, verbose = false,
      suppressSummary = true)
    check cfg.installedRecords("nopkg").len == 0
    check not dirExists(cfg.pkgsCachePath() / "nopkg")

  test "strict installs a clone carrying a valid manifest":
    let cfg = tempCfg()
    defer: cleanupCfg(cfg)
    cfg.manifestParser = fakeParser
    cfg.requiredManifestFile = some("manifest.json")
    cfg.initDatpkgr()
    let base = createTempDir("datpkgr_req_", "")
    defer: removeDir(base)
    let repo = makeGitRepo(base, "manifest", "version = \"1.2.3\"\n")
    check cfg.installPackage("manifest", url = repo, verbose = false,
      suppressSummary = true)
    check cfg.installedRecords("manifest").len == 1

  test "strict rejects an unparseable manifest":
    let cfg = tempCfg()
    defer: cleanupCfg(cfg)
    cfg.manifestParser = strictParser
    cfg.requiredManifestFile = some("manifest.json")
    cfg.initDatpkgr()
    let base = createTempDir("datpkgr_req_", "")
    defer: removeDir(base)
    let repo = makeGitRepo(base, "badpkg", "name = \"badpkg\"\n")
    check not cfg.installPackage("badpkg", url = repo, verbose = false,
      suppressSummary = true)
    check cfg.installedRecords("badpkg").len == 0

suite "operations — install hooks":
  test "afterInstallHook runs after the install record lands":
    # Regression: the hook block sat above the record loop, so on a fresh
    # machine an installAfter body resolving deps through the installed DB
    # (clue's nimscript getPaths) saw none of this pass's packages and
    # failed with `cannot open file` for a just-copied dependency.
    let cfg = tempCfg()
    defer: cleanupCfg(cfg)
    cfg.manifestParser = fakeParser
    cfg.initDatpkgr()
    hookCfg = cfg
    let base = createTempDir("datpkgr_hook_", "")
    defer: removeDir(base)
    # Readme-only repo (no manifest file): the requested name is the
    # package name, as in the requiredManifestFile suite above.
    let repo = makeGitRepo(base, "hookpkg")
    hookSeen = @[]
    check cfg.installPackage("hookpkg", url = repo, verbose = false,
      suppressSummary = true, afterInstallHook = recordAfterHook)
    checkpoint hookSeen.join(", ")
    check hookSeen.len == 1
    check hookSeen[0].startsWith("hookpkg|1|1|")
    check dirExists(hookSeen[0].split("|")[3])
    check cfg.installedRecords("hookpkg").len == 1

suite "operations — developPackage":
  test "a relative dir links the absolute checkout, not itself":
    let cfg = tempCfg()
    defer: cleanupCfg(cfg)
    cfg.initDatpkgr()
    let base = createTempDir("datpkgr_devrel_", "")
    defer: removeDir(base)
    let fixture = base / "relpkg"
    createDir(fixture)
    writeFile(fixture / "manifest.json", "version = \"1.2.3\"\n")
    let rel = relativePath(fixture, getCurrentDir())
    check not isAbsolute(rel)
    check cfg.developPackage(rel, verbose = false)
    let link = cfg.developPath() / "manifest"
    # A literal relative target (the old bug: ".") self-points at the
    # develop dir, so the manifest would not resolve through the link.
    check symlinkExists(link)
    check fileExists(link / "manifest.json")
    cfg.safeRemoveSymlink(link)
