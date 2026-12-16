# datpkgr - An app/language agnostic package manager kit
#
# (c) 2026 George Lemon | MIT License
#          Made by Humans from OpenPeeps
#          https://github.com/openpeeps/datpkgr

import std/[os, osproc, strutils, tables, sets, sequtils,
      algorithm, times, json, options, monotimes, strtabs]

import pkg/semver
import pkg/flysystem
import pkg/threading/channels

import ./config
import ./pool
import ./store
import ./resolver
import ./types
import ./git
import ./install

type
  DiscoveredVersion* = object
    version*: Version
    tag*: string

  DepEntry* = tuple[name: string, version: string]

const MaxConcurrentGit* = 8

proc findLocalTags(dest: string): seq[string] {.gcsafe.} =
  ## List local git tags by reading the ref store directly (`.git/packed-refs`
  ## plus loose `refs/tags/`) — no `git` subprocess, so it's fast even across
  ## many packages.
  var seen = initHashSet[string]()
  let gitDir = dest / ".git"
  let packedRefs = gitDir / "packed-refs"
  if fileExists(packedRefs):
    for line in readFile(packedRefs).splitLines():
      let trimmed = line.strip()
      if trimmed.len == 0 or trimmed.startsWith("#"): continue
      let parts = trimmed.splitWhitespace()
      if parts.len >= 2 and parts[1].startsWith("refs/tags/"):
        var tag = parts[1]["refs/tags/".len .. ^1]
        if tag.endsWith("^{}"):
          continue # peeled annotated-tag ref — the plain tag ref is enough
        if tag notin seen:
          seen.incl(tag)
          result.add(tag)
  let refsDir = gitDir / "refs" / "tags"
  if dirExists(refsDir):
    for f in walkDirRec(refsDir):
      let tag = relativePath(f, refsDir)
      if tag.len > 0 and tag notin seen:
        seen.incl(tag)
        result.add(tag)

proc findLocalTags*(cfg: DatpkgrConfig, dest: string): seq[string] =
  ## Driver-aware overload: uses flysystem when inside root, else raw.
  let inside = dest.startsWith(cfg.rootPath & DirSep) or dest == cfg.rootPath
  if inside:
    var seen = initHashSet[string]()
    let gitDir = dest / ".git"
    let packedRefs = gitDir / "packed-refs"
    let relPacked = relativePath(packedRefs, cfg.rootPath)
    var packedContent = ""
    var hasPacked = false
    try:
      if cfg.driver.exists(relPacked):
        packedContent = cfg.driver.read(relPacked)
        hasPacked = true
    except: discard
    if hasPacked:
      for line in packedContent.splitLines():
        let trimmed = line.strip()
        if trimmed.len == 0 or trimmed.startsWith("#"): continue
        let parts = trimmed.splitWhitespace()
        if parts.len >= 2 and parts[1].startsWith("refs/tags/"):
          var tag = parts[1]["refs/tags/".len .. ^1]
          if tag.endsWith("^{}"): continue
          if tag notin seen:
            seen.incl(tag)
            result.add(tag)
    let refsDir = gitDir / "refs" / "tags"
    let relRefsDir = relativePath(refsDir, cfg.rootPath)
    try:
      if cfg.driver.exists(relRefsDir):
        for meta in cfg.driver.list(relRefsDir, recursive = true):
          if meta.isDir: continue
          let tag = relativePath(cfg.rootPath / meta.path, refsDir)
          if tag.len > 0 and tag notin seen:
            seen.incl(tag)
            result.add(tag)
    except: discard
    return result
  else:
    return findLocalTags(dest)

proc listRemoteTags(cfg: DatpkgrConfig, url: string): seq[string] =  ## List all tag refs on a git remote without cloning (SSH first, HTTPS
  ## fallback). Prompts are disabled so a dead URL fails fast, never blocks.
  var output: string
  var exitCode: int
  (output, exitCode) = cfg.gitExec("git ls-remote --tags " & toGitSshUrl(url),
    env = gitEnv(nonInteractive = true))
  if exitCode != 0:
    (output, exitCode) = cfg.gitExec("git ls-remote --tags " & url,
      env = gitEnv(nonInteractive = true))
  if exitCode != 0: return @[]
  var seen: seq[string]
  var set = initHashSet[string]()
  const prefix = "refs/tags/"
  for line in output.splitLines():
    let parts = line.splitWhitespace()
    if parts.len < 2: continue
    let refName = parts[1]
    if refName.endsWith("^{}"): continue   # skip peeled annotated-tag refs
    if refName.startsWith(prefix):
      let tag = refName[prefix.len .. ^1]
      if tag notin set:
        set.incl(tag)
        seen.add(tag)
  seen

proc parseTag(tag: string): tuple[ok: bool, ver: Version] =
  let verStr = if tag.startsWith("v"): tag[1 .. ^1] else: tag
  try:
    (true, parseVersion(verStr))
  except CatchableError:
    (false, newVersion(0, 0, 0))

proc tagForVersion*(dest: string, version: string): string =
  ## Find the exact git tag whose semver equals `version`.
  try:
    let want = parseVersion(version)
    for tag in findLocalTags(dest):
      let (ok, ver) = parseTag(tag)
      if ok and ver == want:
        return tag
  except CatchableError:
    discard
  let tags = findLocalTags(dest)
  if ("v" & version) in tags: return "v" & version
  if version in tags: return version
  ""

proc tagForVersion*(cfg: DatpkgrConfig, dest: string, version: string): string =
  ## Driver-aware overload.
  try:
    let want = parseVersion(version)
    for tag in findLocalTags(cfg, dest):
      let (ok, ver) = parseTag(tag)
      if ok and ver == want:
        return tag
  except CatchableError:
    discard
  let tags = findLocalTags(cfg, dest)
  if ("v" & version) in tags: return "v" & version
  if version in tags: return version
  ""

proc hasLocalSemverTags*(cfg: DatpkgrConfig, name: string): bool =
  ## True when the package's cache clone exists and holds at least one semver
  ## tag. Used to tell a genuinely tagless repo (HEAD install) apart from a
  ## transient discovery miss — the latter must never baptize a tagged package
  ## as HEAD.
  let dest = cfg.pkgsCachePath() / name
  var existsDest = false
  try: existsDest = cfg.driver.exists(relativePath(dest, cfg.rootPath))
  except: existsDest = dirExists(dest)
  if not existsDest: return false
  for tag in findLocalTags(cfg, dest):
    let (ok, _) = parseTag(tag)
    if ok: return true
  false

proc isCruftName(name: string, m: Manifest): bool =
  ## Generic cruft heuristic. `Manifest.extra` may contain `skipDirs`/`skipFiles`.
  let lower = name.toLowerAscii
  result = lower in [".git", ".github", ".gitignore", ".gitattributes",
                     "tests", "examples", "example", "docs", "nimcache"]
  if result: return
  if m.extra != nil and m.extra.kind == JObject:
    if m.extra.hasKey("skipDirs"):
      for v in m.extra["skipDirs"]:
        if lower == v.getStr.toLowerAscii: return true
    if m.extra.hasKey("skipFiles"):
      for v in m.extra["skipFiles"]:
        if lower == v.getStr.toLowerAscii: return true

proc installCleanCopy*(cacheDir, verDir: string, m: Manifest) =
  ## Generic clean copy using `Manifest`. `extra` may contain `srcDir`,
  ## `installDirs`, `installFiles`, `installExt`. Falls back to flat copy
  ## when unspecified, matching the former Nim-agnostic behavior.
  createDir(verDir)
  proc copyEntry(e: string) =
    let name = e.extractFilename
    if isCruftName(name, m): return
    if dirExists(e):
      copyDir(e, verDir / name)
    else:
      copyFile(e, verDir / name)
  var srcDirVal = ""
  var installDirs: seq[string]
  var installFiles: seq[string]
  var installExt: seq[string]
  if m.extra != nil and m.extra.kind == JObject:
    if m.extra.hasKey("srcDir"): srcDirVal = m.extra["srcDir"].getStr
    if m.extra.hasKey("installDirs"):
      for v in m.extra["installDirs"]: installDirs.add(v.getStr)
    if m.extra.hasKey("installFiles"):
      for v in m.extra["installFiles"]: installFiles.add(v.getStr)
    if m.extra.hasKey("installExt"):
      for v in m.extra["installExt"]: installExt.add(v.getStr)
  if srcDirVal.len > 0 and dirExists(cacheDir / srcDirVal):
    for e in walkDir(cacheDir / srcDirVal):
      copyEntry(e.path)
  else:
    for e in walkDir(cacheDir):
      copyEntry(e.path)
  if m.path.len > 0:
    let mf = cacheDir / m.path.extractFilename
    if fileExists(mf):
      copyFile(mf, verDir / m.path.extractFilename)
  for d in installDirs:
    if dirExists(cacheDir / d):
      copyDir(cacheDir / d, verDir / d)
  for f in installFiles:
    if fileExists(cacheDir / f):
      copyFile(cacheDir / f, verDir / f)
  if installExt.len > 0:
    let srcDir = if srcDirVal.len > 0: cacheDir / srcDirVal else: cacheDir
    var found: seq[string]
    for f in walkDirRec(srcDir):
      if f.extractFilename.splitFile.ext in installExt and f notin found:
        found.add(f)
    for f in found:
      let rel = relativePath(f, srcDir)
      let target = verDir / rel
      if not dirExists(target.parentDir()):
        createDir(target.parentDir())
      copyFile(f, target)

proc installCleanCopy*(cfg: DatpkgrConfig, cacheDir, verDir: string, m: Manifest) =
  ## Flysystem-aware wrapper: ensures verDir via driver, then delegates to raw copy.
  let relVerDir = relativePath(verDir, cfg.rootPath)
  try: cfg.driver.makeDir(relVerDir)
  except: createDir(verDir)
  installCleanCopy(cacheDir, verDir, m)

#
# Versions cache (DB)
#

proc cacheVersions(cfg: DatpkgrConfig, name: string, versions: seq[DiscoveredVersion]) =
  cfg.withDatpkgrDB do:
    let tbl = cfg.stores.versionsDB.getTable("versions").get()
    for (pk, row) in tbl.where("name", newTextValue(name)).toSeq():
      discard cfg.stores.versionsDB.deleteRow("versions", pk)
    let nowStr = now().format("yyyy-MM-dd'T'HH:mm:sszzz")
    for v in versions:
      discard cfg.stores.versionsDB.insertRow("versions", row({
        "name": newTextValue(name),
        "version": newTextValue($v.version),
        "tag": newTextValue(v.tag),
        "discovered_at": newTextValue(nowStr)
      }))
    cfg.stores.versionsDB.checkpoint()

proc cachedVersions*(cfg: DatpkgrConfig, name: string): seq[DiscoveredVersion] =
  ## Read the version list for `name` from the versions DB, newest first. The
  ## DB is authoritative once populated — no git or network is touched here, so
  ## repeat installs/builds stay fully offline.
  cfg.withDatpkgrDB do:
    let rows = cfg.stores.versionsDB.getTable("versions").get().where("name", newTextValue(name)).toSeq()
    if rows.len > 0:
      var all: seq[DiscoveredVersion]
      for (pk, row) in rows:
        try:
          all.add(DiscoveredVersion(version: parseVersion(row["version"].strVal),
                                    tag: row["tag"].strVal))
        except CatchableError:
          discard
      if all.len > 0:
        all.sort(proc(a, b: DiscoveredVersion): int = cmp(b.version, a.version))
        return all
  @[]

proc discoverFromTags(name: string, tags: seq[string]): seq[DiscoveredVersion] =
  ## Parse, sort and dedupe a tag list into semver versions (newest first).
  ## Dedupes e.g. "1.2.3" and "v1.2.3" pointing at the same version.
  var all: seq[DiscoveredVersion]
  for tag in tags:
    let (ok, ver) = parseTag(tag)
    if ok:
      all.add(DiscoveredVersion(version: ver, tag: tag))
  all.sort(proc(a, b: DiscoveredVersion): int = cmp(b.version, a.version))
  var seen: seq[Version]
  for v in all:
    if v.version notin seen:
      seen.add(v.version)
      result.add(v)

proc discoverVersions*(cfg: DatpkgrConfig, name, url: string, refresh = false,
    cloneOnMiss = true): seq[DiscoveredVersion] =
  ## Discover all semver versions for a package, newest first.
  ## Serves from the DB cache unless `refresh` is set. On a cache miss the
  ## package is cloned into `_cache` (first time only) and versions are read
  ## from its local git tags — no network afterwards; with `refresh` an existing
  ## clone is fetched (`git fetch --tags`) so new remote tags are picked up.
  ## With `cloneOnMiss = false` (the `clue versions` query) it lists the remote
  ## without cloning.
  if not refresh:
    let cached = cfg.cachedVersions(name)
    if cached.len > 0:
      return cached
  if cfg.isDevelopAvailable(name):
    let devPath = cfg.developPath() / name
    var realDev = devPath
    try: realDev = expandSymlink(devPath)
    except: discard
    var mf = cfg.findManifestInDir(realDev)
    if mf.len == 0:
      mf = cfg.findManifestForDir(realDev)
    if mf.len == 0:
      mf = cfg.findManifestInDir(devPath)
    if mf.len > 0:
      try:
        let content = readFile(mf)
        let m = cfg.parseManifest(content, mf)
        let verStr = if m.version.len > 0: m.version else: "0.0.0"
        let ver = parseVersion(verStr)
        result = @[DiscoveredVersion(version: ver, tag: "")]
        cfg.cacheVersions(name, result)
        return result
      except: discard
    # fallback: single 0.0.0 for develop without manifest version
    result = @[DiscoveredVersion(version: newVersion(0, 0, 0), tag: "")]
    cfg.cacheVersions(name, result)
    return result
  let dest = cfg.pkgsCachePath() / name
  let relDest = relativePath(dest, cfg.rootPath)
  var existsDest = false
  try: existsDest = cfg.driver.exists(relDest)
  except: existsDest = dirExists(dest)
  if existsDest:
    if refresh:
      discard cfg.refreshRemoteTags(dest, url, nonInteractive = true)
  elif cloneOnMiss:
    if not cfg.clonePackage(url, dest, refresh, nonInteractive = true):
      return @[]
    try: existsDest = cfg.driver.exists(relDest)
    except: existsDest = dirExists(dest)
  let tags =
    if existsDest: findLocalTags(cfg, dest)
    else: cfg.listRemoteTags(url)
  result = discoverFromTags(name, tags)
  cfg.cacheVersions(name, result)

type
  TagFetchJob* = tuple[idx: int, name: string, url: string, dest: string,
    refresh: bool, allowSubmodules: bool]
  TagFetchRes* = tuple[idx: int, ok: bool]

proc fetchTagsJob*(job: TagFetchJob,
    progress: Sender[ProgressEvent]): TagFetchRes {.gcsafe.} =
  ## Pool worker for `discoverVersionsBatch`: ensures the package is present
  ## in `_cache` — cloning on a miss, fetching new tags on an existing clone
  ## when `refresh` is set — then lists its local git tags. Non-interactive
  ## so dead URLs fail fast. Worker-safe: no `cfg`, no DB, no callbacks.
  ## Threading: only `idx`/bools cross back to main (see pool.nim contract);
  ## progress carries the job index and the caller resolves display strings
  ## from its own jobs; tag lists are re-read on the caller via
  ## `findLocalTags`, never shipped across threads.
  ## Emits exactly one start event: `pkFetchStart` for the fast local path,
  ## `pkCloneStart` whenever network work (clone/fetch) may run.
  try:
    if not job.refresh and dirExists(job.dest):
      discard progress.trySend(ProgressEvent(kind: pkFetchStart, idx: job.idx))
    else:
      discard progress.trySend(ProgressEvent(kind: pkCloneStart, idx: job.idx))
    if not dirExists(job.dest):
      if not cloneRepoRaw(job.url, job.dest, nonInteractive = true,
          allowSubmodules = job.allowSubmodules):
        return (job.idx, false)
    elif job.refresh:
      discard refreshRemoteTagsRaw(job.dest, job.url, nonInteractive = true,
        allowSubmodules = job.allowSubmodules)
    (job.idx, true)
  except:
    (job.idx, false)

proc installedVersionsForReuse*(cfg: DatpkgrConfig, name: string): seq[DiscoveredVersion] =
  ## Installed-on-disk versions for `name`, newest first: records from the
  ## installed manifest whose version parses AND whose install dir
  ## (`pkgsPath()/name/version`) exists. A db entry for an existing dir means
  ## cached — the bits are reused as-is, so discovery must not hit the
  ## network for it. Records without a dir (e.g. develop-mode rows pointing
  ## at a source tree) and non-semver rows (e.g. `HEAD`) are skipped so
  ## resolution can never pin an uninstallable version.
  for rec in cfg.installedRecords(name):
    if rec.version.len == 0:
      continue
    let verDir = cfg.pkgsPath() / name / rec.version
    var hasDir = false
    try: hasDir = cfg.driver.exists(relativePath(verDir, cfg.rootPath))
    except: hasDir = dirExists(verDir)
    if not hasDir:
      continue
    try:
      let ver = parseVersion(rec.version)
      var tag = ""
      let dest = cfg.pkgsCachePath() / name
      var hasClone = false
      try: hasClone = cfg.driver.exists(relativePath(dest, cfg.rootPath))
      except: hasClone = dirExists(dest)
      if hasClone:
        tag = tagForVersion(cfg, dest, rec.version)
      if tag.len == 0:
        tag = rec.version
      result.add(DiscoveredVersion(version: ver, tag: tag))
    except CatchableError:
      discard
  result.sort(proc(a, b: DiscoveredVersion): int = cmp(b.version, a.version))

proc isTaglessCached*(cfg: DatpkgrConfig, name: string): bool =
  ## True when `name` is already installed under the `HEAD` version and its
  ## cache clone is on disk. That pair *is* the discovery answer for a tagless
  ## repo: no semver tags to find, nothing to fetch. Reporting this instead of
  ## re-deriving it keeps the versions DB honest too — an empty version list
  ## cannot be cached (there would be no row to store), so without this check
  ## every install re-walks the ref store and rewrites an empty cache entry.
  ## Only consulted when `refresh` is false, so newly pushed tags are still
  ## picked up by an explicit refresh.
  if cfg.isDevelopAvailable(name):
    return false
  let dest = cfg.pkgsCachePath() / name
  var hasClone = false
  try: hasClone = cfg.driver.exists(relativePath(dest, cfg.rootPath))
  except: hasClone = dirExists(dest)
  if not hasClone:
    return false
  for rec in cfg.installedRecords(name):
    if rec.version == "HEAD":
      return true
  false

proc discoverVersionsBatch*(cfg: DatpkgrConfig, pkgs: openArray[PkgRef], refresh = false,
    onDone: proc(name: string, versions: int, cached: bool) = nil):
    Table[string, seq[DiscoveredVersion]] =
  ## Discover versions for many packages at once. The clone-and-list steps run
  ## on the install-time pool (`./pool`); completions stream back live via
  ## `runPoolStreaming` and each package's tags are read and cached
  ## sequentially on the caller's thread since the store isn't thread-safe.
  ## `onDone` fires on the caller's thread as each package finishes (for
  ## progress), with `cached` true when it was served locally — installed on
  ## disk or from the local DB (no network).
  ## With `refresh` existing clones are fetched (`git fetch --tags`) so new
  ## remote tags are picked up for every package. Progress events are replayed
  ## post-join, in channel order (nondeterministic across packages).
  var toFetch: seq[PkgRef]
  for pkg in pkgs:
    if pkg.name.len == 0 or result.hasKey(pkg.name):
      continue
    if cfg.isDevelopAvailable(pkg.name):
      let vers = cfg.discoverVersions(pkg.name, pkg.url, refresh)
      result[pkg.name] = vers
      if onDone != nil:
        onDone(pkg.name, vers.len, true)
      continue
    if not refresh:
      let inst = cfg.installedVersionsForReuse(pkg.name)
      if inst.len > 0:
        result[pkg.name] = inst
        if onDone != nil:
          onDone(pkg.name, inst.len, true)
        continue
      let cached = cfg.cachedVersions(pkg.name)
      if cached.len > 0:
        result[pkg.name] = cached
        if onDone != nil:
          onDone(pkg.name, cached.len, true)
        continue
      # Tagless repo, already installed and cloned: the answer is "no versions"
      # and proving it costs nothing. Answering here keeps it off the pool.
      if cfg.isTaglessCached(pkg.name):
        result[pkg.name] = @[]
        if onDone != nil:
          onDone(pkg.name, 0, true)
        continue
    toFetch.add(pkg)
  if toFetch.len > 0:
    var jobs: seq[TagFetchJob]
    var seenJobs = initHashSet[string]()
    # Clones already on disk are served locally with no network (clone is
    # skipped and no fetch runs unless `refresh`) — report those as cached
    # so progress shows `(cached)` instead of `fetched ... using HEAD`.
    # Tagless (HEAD) packages reach here only when they are *not* already
    # proven local (`isTaglessCached`), since empty version lists cannot be
    # stored in the DB/installed caches.
    var preExisted = initHashSet[string]()
    for pkg in toFetch:
      if pkg.name in seenJobs:
        continue
      seenJobs.incl(pkg.name)
      let dest = cfg.pkgsCachePath() / pkg.name
      var hasDest = false
      try: hasDest = cfg.driver.exists(relativePath(dest, cfg.rootPath))
      except: hasDest = dirExists(dest)
      if hasDest:
        preExisted.incl(pkg.name)
      jobs.add((jobs.len, pkg.name, pkg.url, dest, refresh,
        cfg.allowSubmodules))
    # (`fetched` is a plain local because `result` itself cannot be captured
    # by a closure; merged into `result` after the drain.)
    var fetched = initTable[string, seq[DiscoveredVersion]]()
    proc onEachFetch(idx: int, res: TagFetchRes) =
      if idx < 0 or idx >= jobs.len:
        return
      let j = jobs[idx]
      # Re-list tags here on the caller: the worker ensured the clone/fetch
      # above, and shipping the tag list across threads would violate the
      # pool contract (SIGSEGV). A failed clone yields an empty tag list,
      # exactly like the old `(name, @[])` failure value.
      let tags =
        if not res.ok: @[]
        else:
          try: findLocalTags(j.dest)
          except: @[]
      let versions = discoverFromTags(j.name, tags)
      cfg.debugLog("discover " & j.name & ": " & $versions.len & " version(s), " & $tags.len & " tag(s)")
      cfg.cacheVersions(j.name, versions)
      fetched[j.name] = versions
      if onDone != nil:
        onDone(j.name, versions.len, not refresh and j.name in preExisted)
    # Streaming drain: `onEachFetch` runs on this thread as each worker
    # finishes, so `onDone` fires live (a `done/total checked` counter stays
    # interactive) instead of in one burst after the slowest job. Tag reads
    # and cache writes stay sequential on this thread since the store isn't
    # thread-safe.
    let (_, progSeq) = runPoolStreaming(jobs, fetchTagsJob, onEachFetch)
    for name, versions in fetched:
      result[name] = versions
    # Replay progress on this thread, resolving display strings from our own
    # jobs (worker → main payloads are index-only by pool.nim contract).
    # Start events stay post-join, in channel order (nondeterministic across
    # packages).
    for ev in progSeq:
      if ev.idx < 0 or ev.idx >= jobs.len:
        continue
      let j = jobs[ev.idx]
      case ev.kind
      of pkFetchStart:
        if cfg.callbacks.onFetchStart != nil:
          cfg.callbacks.onFetchStart(j.name)
      of pkCloneStart:
        if cfg.callbacks.onCloneStart != nil:
          cfg.callbacks.onCloneStart(j.name, j.url)
      of pkInstallStart:
        discard

proc headVersion*(cfg: DatpkgrConfig, name: string): Version =
  ## Version to register for a package with no semver tags: the version
  ## declared in its manifest (checked out at the default branch),
  ## or 0.0.0 when unknown. Uses the pluggable manifest entry.
  # develop prioritized
  if cfg.isDevelopAvailable(name):
    let devPath = cfg.developPath() / name
    var realDev = devPath
    try: realDev = expandSymlink(devPath)
    except: discard
    var mf = cfg.findManifestInDir(realDev)
    if mf.len == 0:
      mf = cfg.findManifestForDir(realDev)
    if mf.len == 0:
      mf = cfg.findManifestInDir(devPath)
    if mf.len > 0:
      try:
        let content = readFile(mf)
        let m = cfg.parseManifest(content, mf)
        if m.version.len > 0:
          return parseVersion(m.version)
      except: discard
  let dest = cfg.pkgsCachePath() / name
  var existsDest = false
  try: existsDest = cfg.driver.exists(relativePath(dest, cfg.rootPath))
  except: existsDest = dirExists(dest)
  if not existsDest:
    let meta = cfg.fetchPkgMeta(name)
    if meta.isNone:
      return newVersion(0, 0, 0)
    if meta.get().url.len == 0:
      # develop already handled above, but fallback
      return newVersion(0, 0, 0)
    if not cfg.clonePackage(meta.get().url, dest):
      return newVersion(0, 0, 0)
  let manifestPath = cfg.findManifestInDir(dest)
  if manifestPath.len > 0:
    var hasMan = false
    try: hasMan = cfg.driver.exists(relativePath(manifestPath, cfg.rootPath))
    except: hasMan = fileExists(manifestPath)
    if hasMan:
      try:
        let content =
          try: cfg.driver.read(relativePath(manifestPath, cfg.rootPath))
          except: readFile(manifestPath)
        let m = cfg.parseManifest(content, manifestPath)
        if m.version.len > 0:
          return parseVersion(m.version)
      except CatchableError:
        discard
  for manifestName in cfg.manifestNameCandidates(name):
    let fallbackPath = dest / manifestName
    var hasFall = false
    try: hasFall = cfg.driver.exists(relativePath(fallbackPath, cfg.rootPath))
    except: hasFall = fileExists(fallbackPath)
    if hasFall:
      try:
        let content =
          try: cfg.driver.read(relativePath(fallbackPath, cfg.rootPath))
          except: readFile(fallbackPath)
        let m = cfg.parseManifest(content, fallbackPath)
        if m.version.len > 0:
          return parseVersion(m.version)
      except CatchableError:
        discard
  newVersion(0, 0, 0)

const
  depsCacheVersion = 7
  ## Bumped when the manifest parsers change what a `requires` entry
  ## resolves to (v7: forge shorthands like `gh:user/repo` expand to https
  ## URLs at parse time). Older rows re-parse instead of serving stale
  ## names into the resolver.

type
  CachedDeps = object
    hard: seq[PkgDependency]
    features: Table[string, seq[PkgDependency]]
    dev: seq[PkgDependency]

proc depsToJsonArr(deps: seq[PkgDependency]): JsonNode =
  result = newJArray()
  for d in deps:
    var node = %*{"name": d.name, "url": d.url, "branch": d.branch,
                  "constraint": $d.constraint,
                  "isToolchain": d.isToolchain}
    if d.features.len > 0:
      node["features"] = %d.features
    result.add(node)

proc jsonToDepsArr(n: JsonNode): seq[PkgDependency] =
  for d in n:
    var features: seq[string]
    if d.hasKey("features"):
      for f in d["features"]:
        features.add(f.getStr)
    let isToolchainVal = if d.hasKey("isToolchain"): d["isToolchain"].getBool
                         elif d.hasKey("isNim"): d["isNim"].getBool else: false
    result.add(PkgDependency(
      name: d["name"].getStr,
      url: d["url"].getStr,
      branch: d["branch"].getStr,
      constraint: parseConstraint(d["constraint"].getStr),
      features: features,
      isToolchain: isToolchainVal
    ))

proc readCachedDeps(cfg: DatpkgrConfig, name, version: string): Option[CachedDeps] =
  cfg.withDatpkgrDB do:
    let rows = cfg.stores.versionsDB.getTable("deps").get().where("name", newTextValue(name)).toSeq()
    for (pk, row) in rows:
      if row["version"].strVal == version:
        try:
          let n = parseJson(row["deps"].jsonVal)
          if n.kind != JObject:
            # legacy cache format: a flat array of deps (no feature blocks)
            return some(CachedDeps(hard: jsonToDepsArr(n)))
          if not n.hasKey("v") or n["v"].getInt != depsCacheVersion:
            # cache written by an older clue — re-parse
            return none(CachedDeps)
          var res = CachedDeps(hard: jsonToDepsArr(n["hard"]))
          if n.hasKey("features"):
            for fname, fnode in n["features"]:
              res.features[fname] = jsonToDepsArr(fnode)
          if n.hasKey("dev"):
            res.dev = jsonToDepsArr(n["dev"])
          return some(res)
        except CatchableError:
          return none(CachedDeps)
  none(CachedDeps)

proc cacheDeps(cfg: DatpkgrConfig, name, version: string, deps: CachedDeps) =
  cfg.withDatpkgrDB do:
    let tbl = cfg.stores.versionsDB.getTable("deps").get()
    for (pk, row) in tbl.where("name", newTextValue(name)).toSeq():
      if row["version"].strVal == version:
        discard cfg.stores.versionsDB.deleteRow("deps", pk)
        break
    var featsNode = newJObject()
    for fname, fdeps in deps.features:
      featsNode[fname] = depsToJsonArr(fdeps)
    let depsNode = %*{"v": depsCacheVersion,
                      "hard": depsToJsonArr(deps.hard),
                      "features": featsNode,
                      "dev": depsToJsonArr(deps.dev)}
    discard cfg.stores.versionsDB.insertRow("deps", row({
      "name": newTextValue(name),
      "version": newTextValue(version),
      "deps": newJSONValue(depsNode),
      "cached_at": newTextValue(now().format("yyyy-MM-dd'T'HH:mm:sszzz"))
    }))
    cfg.stores.versionsDB.checkpoint()

proc defaultBranch(cfg: DatpkgrConfig, dest: string): string =
  ## The default branch name of a cached clone (origin/HEAD, fallback master).
  let (defOut, _) = cfg.gitExec("git -C " & dest &
    " symbolic-ref --quiet refs/remotes/origin/HEAD")
  var b = defOut.strip()
  if b.startsWith("refs/remotes/origin/"):
    b = b["refs/remotes/origin/".len .. ^1]
  if b.len == 0:
    b = "master"
  b

proc listManifestFilesViaGit(cfg: DatpkgrConfig, dest, refStr: string): seq[string] =
  ## List top-level files present in a git ref (via `git ls-tree`), filtered
  ## to plausible manifest filenames. Used when the expected manifest name
  ## (derived from a guessed package name) does not exist — e.g. a repository
  ## whose basename differs from its manifest (`supranim/tasks` ships
  ## `supranim_tasks.nimble`). Only top-level entries are considered since
  ## manifests live at the package root.
  try:
    let (output, code) = cfg.gitExec("git -C " & dest & " ls-tree --name-only " & refStr)
    if code != 0:
      return @[]
    # Plausible manifest suffixes: the configured extension plus the YAML
    # alternate, so generic toolchains benefit too.
    var suffixes = initHashSet[string]()
    for cand in cfg.manifestNameCandidates("*"):
      let starPos = cand.find('*')
      if starPos >= 0:
        let suffix = cand[starPos+1 .. ^1]
        if suffix.len > 0:
          suffixes.incl(suffix.toLowerAscii)
      else:
        let dotPos = cand.rfind('.')
        if dotPos >= 0:
          suffixes.incl(cand[dotPos .. ^1].toLowerAscii)
    for line in output.splitLines():
      let f = line.strip()
      if f.len == 0 or '/' in f:
        continue
      let lower = f.toLowerAscii
      for sfx in suffixes:
        if lower.endsWith(sfx):
          result.add(f)
          break
  except CatchableError:
    discard

proc readManifestContent*(cfg: DatpkgrConfig, dest, name, version: string): string =
  ## Read a package version's manifest file via `git show` — no working-tree
  ## checkout. Uses `cfg.manifestNameForPkg` so the entry file is pluggable,
  ## falling back to the YAML spelling alternate (`.yml` <-> `.yaml`) so
  ## repos using either extension resolve.
  ## When the expected name misses (a URL dependency guessed from the repo
  ## basename while the manifest carries the real package name), the ref's
  ## file list is inspected for any sibling manifest and each candidate is
  ## tried, so dependency lists are never silently dropped.
  var manifestNames = @[cfg.manifestNameForPkg(name)]
  let alt = alternateManifestName(manifestNames[0])
  if alt.len > 0 and alt != manifestNames[0]:
    manifestNames.add(alt)
  let tag =
    if version == "0.0.0": ""
    else:
      let inside = dest.startsWith(cfg.rootPath & DirSep) or dest == cfg.rootPath
      if inside:
        try: tagForVersion(cfg, dest, version)
        except: tagForVersion(dest, version)
      else: tagForVersion(dest, version)
  let refStr =
    if version == "0.0.0" or tag.len == 0:
      "origin/" & cfg.defaultBranch(dest)
    else:
      tag
  for manifestName in manifestNames:
    let (output, exitCode) =
      if version == "0.0.0" or tag.len == 0:
        # No semver tag (tagless repo, or a headVersion fallback like 0.1.0
        # with zero tags) — read the manifest at HEAD so deps are not dropped.
        cfg.gitExec("git -C " & dest & " show " & refStr & ":" &
          manifestName)
      else:
        cfg.gitExec("git -C " & dest & " show " & tag & ":" & manifestName)
    if exitCode == 0:
      return output
  # Expected name missed — the repo basename and the manifest name diverge
  # (e.g. `tasks` vs `supranim_tasks.nimble`). Discover the real manifest
  # via the ref's file list and try each candidate.
  for cand in cfg.listManifestFilesViaGit(dest, refStr):
    if cand in manifestNames:
      continue
    let (output, exitCode) = cfg.gitExec("git -C " & dest & " show " & refStr & ":" & cand)
    if exitCode == 0 and output.strip().len > 0:
      return output
  ""

proc readManifestContentGeneric*(cfg: DatpkgrConfig, dest, name, version: string): string =
  cfg.readManifestContent(dest, name, version)

proc parseManifestDeps(cfg: DatpkgrConfig, m: Manifest): CachedDeps =
  ## Split a parsed manifest into hard deps, per-feature deps and dev deps,
  ## dropping the toolchain itself.
  for dep in m.dependencies:
    if not cfg.toolchainDep(dep):
      result.hard.add(dep)
  for fname, fdeps in m.features:
    var farr: seq[PkgDependency]
    for dep in fdeps:
      if not cfg.toolchainDep(dep):
        farr.add(dep)
    result.features[fname] = farr
  for dep in m.devDependencies:
    if not cfg.toolchainDep(dep):
      result.dev.add(dep)

proc applyFeatures(cfg: DatpkgrConfig, deps: CachedDeps,
    features: seq[string]): seq[PkgDependency] =
  result = deps.hard
  for f in features:
    if deps.features.hasKey(f):
      for dep in deps.features[f]:
        result.add(dep)

proc getDeps*(cfg: DatpkgrConfig, name, version: string, features: seq[string] = @[],
    refresh = false, url = ""): seq[PkgDependency] =
  ## Lazily fetch the dependency list for a specific package version,
  ## including the requires of any activated `features`. Serves from the
  ## DB cache, cloning + parsing on first demand. `url` overrides the registry
  ## lookup when the package is only known by its repository URL.
  ## The manifest is read via `cfg.readManifestContent` and parsed via
  ## `cfg.manifestParser`, so the entry file is fully pluggable.
  cfg.debugLog("deps: " & name & "@" & version & (if url.len > 0: " <- " & url else: ""))
  result = @[]

  # A develop checkout is the authority for its own deps, so its manifest is
  # read live on every call. This has to come before the deps cache and the
  # `_cache` clone: that clone is an older commit and the deps cache is keyed
  # by (name, version), so both go stale the moment the user edits their
  # nimble file. A stale list does not fail loudly — the new `requires` are
  # simply absent, the closure is built without them, and the build dies later
  # on a module it cannot find.
  if cfg.isDevelopAvailable(name):
    let live = cfg.readDevelopManifest(name)
    if live.isNone:
      cfg.logWarn("No readable manifest in the develop checkout for " & name)
      return @[]
    return cfg.applyFeatures(cfg.parseManifestDeps(live.get), features)

  var cached: Option[CachedDeps]
  if not refresh:
    cached = cfg.readCachedDeps(name, version)
    if cached.isSome:
      for f in features:
        if not cached.get.features.hasKey(f):
          cached = none(CachedDeps)
          break

  var deps: CachedDeps
  if cached.isSome:
    deps = cached.get
  else:
    let dest = cfg.pkgsCachePath() / name
    var existsDest = false
    try: existsDest = cfg.driver.exists(relativePath(dest, cfg.rootPath))
    except: existsDest = dirExists(dest)
    if not existsDest:
      var pkgUrl = url
      if pkgUrl.len == 0:
        let meta = cfg.fetchPkgMeta(name)
        if meta.isSome:
          pkgUrl = meta.get().url
      if pkgUrl.len == 0:
        cfg.logWarn("Unknown package in registry: " & name)
        return @[]
      if not cfg.clonePackage(pkgUrl, dest, refresh):
        return @[]

    if version == "0.0.0" and refresh:
      discard cfg.gitExec("git -C " & dest & " fetch origin --quiet", env = gitEnv(nonInteractive = false))

    let manifestContent = cfg.readManifestContent(dest, name, version)
    if manifestContent.len > 0:
      deps = cfg.parseManifestDeps(
        cfg.parseManifest(manifestContent, cfg.manifestNameForPkg(name)))
      cfg.cacheDeps(name, version, deps)

  result = cfg.applyFeatures(deps, features)

#
# Installed manifest + pruning
#
