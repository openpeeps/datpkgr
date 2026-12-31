# datpkgr - operations (extracted from clue/commands/manager.nim)
#
# (c) 2026 George Lemon | MIT License
# App-agnostic package operations. No kapsis dependency.
# Language specifics via cfg.manifestParser / manifestFinder / manifestFileName
# and Manifest.extra. Install-time parallelism via ./pool (pkg/threading/channels).

import std/[sequtils, options, tables, sets, strformat, strutils,
          times, os, osproc, terminal, strtabs]

import pkg/semver
import pkg/openparser/json
import pkg/flysystem
import pkg/threading/channels

import ./types
import ./config
import ./pool
import ./store
import ./git
import ./versions
import ./install
import ./resolver

# ----------------------------------------------------------------------
# helpers (from manager.nim)
# ----------------------------------------------------------------------

proc depName*(d: PkgDependency): string =
  if d.name.len > 0: d.name
  elif d.url.len > 0: pkgNameFromUrl(d.url)
  else: ""

proc depName*(cfg: DatpkgrConfig, d: PkgDependency): string =
  ## Registry-aware dependency name. A URL-only dependency (no `name`) is
  ## looked up in the registry first, so a repository whose basename differs
  ## from its package (`supranim/tasks` → `supranim_tasks`) resolves to the
  ## real name. Falls back to the repository basename for private or
  ## unpublished URLs; callers then refine via `canonicalNameForUrl` which
  ## reads the cloned manifest (the ultimate authority).
  if d.name.len > 0: d.name
  elif d.url.len > 0:
    let reg =
      try: cfg.pkgNameForUrl(d.url)
      except CatchableError: ""
    if reg.len > 0: reg else: pkgNameFromUrl(d.url)
  else: ""

proc canonicalNameForUrl*(cfg: DatpkgrConfig, guessed, url: string): string =
  ## The real package name a repository URL provides.
  ##
  ## Resolution order: registry → cloned manifest → basename guess.
  ## The manifest is authoritative: a private or newly-published repo absent
  ## from the registry still yields its true name once cloned, and a stale
  ## registry entry is corrected by what is actually on disk.
  ## When the canonical name differs, the `_cache/<guessed>` checkout is moved
  ## to `_cache/<canonical>` (when the latter is absent) so later phases
  ## (`discoverVersions`, `getDeps`, install) find it under one identity.
  if url.len == 0 or guessed.len == 0:
    return guessed
  let reg =
    try: cfg.pkgNameForUrl(url)
    except CatchableError: ""
  if reg.len > 0 and reg != guessed:
    let src = cfg.pkgsCachePath() / guessed
    let dst = cfg.pkgsCachePath() / reg
    var hasSrc = false
    var hasDst = false
    try: hasSrc = cfg.driver.exists(relativePath(src, cfg.rootPath))
    except: hasSrc = dirExists(src)
    try: hasDst = cfg.driver.exists(relativePath(dst, cfg.rootPath))
    except: hasDst = dirExists(dst)
    if hasSrc and not hasDst:
      try: cfg.driver.moveDir(relativePath(src, cfg.rootPath), relativePath(dst, cfg.rootPath))
      except:
        try: moveDir(src, dst) except: discard
    return reg
  if reg.len > 0:
    return reg
  let dest = cfg.pkgsCachePath() / guessed
  var existsDest = false
  try: existsDest = cfg.driver.exists(relativePath(dest, cfg.rootPath))
  except: existsDest = dirExists(dest)
  if not existsDest:
    if not cfg.clonePackage(url, dest, nonInteractive = true):
      return guessed
  let mf = cfg.findManifestInDir(dest)
  if mf.len == 0:
    return guessed
  var canon = ""
  try:
    let content =
      try: cfg.driver.read(relativePath(mf, cfg.rootPath))
      except: readFile(mf)
    let m = cfg.parseManifest(content, mf)
    if m.name.len > 0:
      canon = m.name
  except CatchableError:
    discard
  if canon.len == 0:
    canon = mf.extractFilename.changeFileExt("")
    if canon == "manifest":
      canon = ""
  if canon.len == 0 or canon == guessed:
    return guessed
  let dst = cfg.pkgsCachePath() / canon
  var hasDst = false
  try: hasDst = cfg.driver.exists(relativePath(dst, cfg.rootPath))
  except: hasDst = dirExists(dst)
  if not hasDst:
    try: cfg.driver.moveDir(relativePath(dest, cfg.rootPath), relativePath(dst, cfg.rootPath))
    except:
      try: moveDir(dest, dst) except: discard
  canon

proc urlDepName*(cfg: DatpkgrConfig, d: PkgDependency): string =
  ## Full URL → name resolution: registry/basename guess refined by the
  ## cloned manifest. Use for every URL-only dependency before it enters
  ## `pkgRefs`, the registry, or the resolver.
  if d.name.len > 0:
    return d.name
  if d.url.len == 0:
    return ""
  cfg.canonicalNameForUrl(cfg.depName(d), d.url)

proc parseFeatureFlags*(s: string): seq[string] =
  for f in s.split(','):
    let ff = f.strip()
    if ff.len > 0:
      result.add(ff)

proc isGitUrl*(s: string): bool =
  s.startsWith("https://") or s.startsWith("http://") or
  s.startsWith("git@") or s.startsWith("git+") or
  s.startsWith("ssh://")

proc pluralize*(n: int, singular: string): string =
  singular & (if n == 1: "" else: "s")

proc destHasSubmodules*(cacheDir: string): bool {.gcsafe.} =
  ## True when `cacheDir` is a checkout carrying git submodules.
  fileExists(cacheDir / ".gitmodules")

proc notifySubmodules*(cfg: DatpkgrConfig, name, cacheDir: string) =
  ## Fire `onSubmodules` when `cacheDir` carries submodules and the feature
  ## is enabled; falls back to an indented log line when no callback is wired.
  ## Main-thread only (touches cfg callbacks).
  if not cfg.allowSubmodules:
    return
  if not destHasSubmodules(cacheDir):
    return
  if cfg.callbacks.onSubmodules != nil:
    cfg.callbacks.onSubmodules(name, cacheDir)
  else:
    cfg.logInfo("    Installing with submodules")

proc isRecordRoot*(name, curName: string, depsOnly: bool,
    depsOnlyDirect: openArray[string]): bool =
  ## Record-time root decision. Normally only the requested package is a root;
  ## with `depsOnly` the root itself is skipped and its direct deps become
  ## roots instead, so the installed closure survives pruning (same as local
  ## installs, which record every direct dep as its own root).
  if name == curName:
    return not depsOnly
  if depsOnly and name in depsOnlyDirect:
    return true
  false

type
  ClosureRoot* = object
    ## One direct dependency of a root package that this kit does not own (a
    ## local project whose manifest lives in the working tree, say). Passing
    ## these to `installPackage` installs the whole closure in a *single*
    ## resolution pass instead of one pass per direct dep — the whole point,
    ## since each pass redoes discovery, resolution, record writes and pruning.
    name*: string
    constraint*: VersionConstraint
    features*: seq[string]
    url*: string
    refStr*: string

proc fetchEventText(name: string, count: int, cached: bool): string =
  if cached:
    result = name & " (cached)"
  elif count == 0:
    result = "fetched " & name & " using HEAD"
  else:
    result = "fetched " & name & " (" & $count & " " & pluralize(count, "version") & ")"

# ----------------------------------------------------------------------
# install helpers
# ----------------------------------------------------------------------

type
  InstallJob = object
    idx: int
    name: string
    cacheDir: string
    verDir: string
    refStr: string
    verStr: string
    refresh: bool
    allowSubmodules: bool
    label: string
    manifestPath: string
    srcDir: string
    installDirs: seq[string]
    installFiles: seq[string]
    installExt: seq[string]
    skipDirs: seq[string]
    skipFiles: seq[string]

proc manifestForJob(job: InstallJob): Manifest =
  var extra = newJObject()
  extra["srcDir"] = newJString(job.srcDir)
  var arrDirs = newJArray()
  for s in job.installDirs: arrDirs.add(newJString(s))
  extra["installDirs"] = arrDirs
  var arrFiles = newJArray()
  for s in job.installFiles: arrFiles.add(newJString(s))
  extra["installFiles"] = arrFiles
  var arrExt = newJArray()
  for s in job.installExt: arrExt.add(newJString(s))
  extra["installExt"] = arrExt
  var arrSkipDirs = newJArray()
  for s in job.skipDirs: arrSkipDirs.add(newJString(s))
  extra["skipDirs"] = arrSkipDirs
  var arrSkipFiles = newJArray()
  for s in job.skipFiles: arrSkipFiles.add(newJString(s))
  extra["skipFiles"] = arrSkipFiles
  result = Manifest(path: job.manifestPath, extra: extra)

proc checkoutJob(job: InstallJob): bool =
  ## Pin the job's cache clone to its ref/version. Returns false only when a
  ## ref checkout fails (version checkouts fall back to HEAD, as before).
  ## installResolvedPkg calls this again inside the worker so the pool copy
  ## stays self-contained; the repeat checkout is idempotent. The install
  ## path also calls it on the main thread before a before-install hook so
  ## the hook sees the exact tree being installed.
  if job.refStr.len > 0:
    return checkoutRefRaw(job.cacheDir, job.refStr, job.refresh, job.allowSubmodules)
  elif job.verStr == "HEAD":
    # Tagless repo: pin the working copy to the default branch HEAD so a
    # stale tag checkout from a previous run can never leak in.
    discard checkoutHeadRaw(job.cacheDir, job.refresh, job.allowSubmodules)
  elif job.verStr != "0.0.0":
    let tag = tagForVersion(job.cacheDir, job.verStr)
    if tag.len > 0:
      discard checkoutTagRaw(job.cacheDir, tag, job.allowSubmodules)
    else:
      # No tag matches (tagless repo seen via manifest version): HEAD.
      discard checkoutHeadRaw(job.cacheDir, job.refresh, job.allowSubmodules)
  true

proc installResolvedPkg(job: InstallJob): bool {.gcsafe.} =
  if not checkoutJob(job):
    return false
  try:
    let m = manifestForJob(job)
    installCleanCopy(job.cacheDir, job.verDir, m)
    return true
  except CatchableError:
    return false

proc installWorker*(job: InstallJob,
    progress: Sender[ProgressEvent]): bool {.gcsafe.} =
  ## Pool worker: announces the start through the progress channel (replayed
  ## on the caller's thread post-join, resolved from the caller's own jobs
  ## via `idx` per the pool.nim contract), then checks out and copies.
  ## Finish lines are printed in bulk by the caller under a `Resolved
  ## packages:` header (deterministic order). Worker-safe: raw
  ## filesystem/git only — no `cfg`, no DB, no callbacks.
  try:
    discard progress.trySend(ProgressEvent(kind: pkInstallStart, idx: job.idx))
    installResolvedPkg(job)
  except:
    false

proc manifestCanonicalName(cfg: DatpkgrConfig, manifestPath: string): string =
  try:
    let content =
      if manifestPath.startsWith(cfg.rootPath & DirSep):
        try: cfg.driver.read(relativePath(manifestPath, cfg.rootPath))
        except: readFile(manifestPath)
      else: readFile(manifestPath)
    let m = cfg.parseManifest(content, manifestPath)
    if m.name.len > 0:
      return m.name
  except CatchableError:
    discard
  result = manifestPath.extractFilename.changeFileExt("")
  if result == "manifest":
    result = ""

# ----------------------------------------------------------------------
# core install
# ----------------------------------------------------------------------

proc resolveRootMeta*(cfg: DatpkgrConfig, name, sourceFilter: string): Option[PkgRef] =
  ## Root metadata lookup: the requested source (or the default source) first,
  ## then any known source. The fallback covers packages that live in no
  ## configured registry source — e.g. `direct` rows recorded for locally- or
  ## URL-installed packages — so dependents resolve without `--source`.
  ## Develop-mode checkouts still win outright inside `fetchPkgMeta`.
  let effectiveSource = if sourceFilter.len > 0: sourceFilter else: cfg.defaultSourceName
  let direct = cfg.fetchPkgMeta(name, effectiveSource)
  if direct.isSome:
    return direct
  if effectiveSource.len > 0:
    let fallback = cfg.fetchPkgMeta(name)
    if fallback.isSome:
      cfg.logInfo("Package '" & name & "' resolved from another source " &
        "(requested '" & effectiveSource & "')")
      return fallback
  none(PkgRef)

proc ensureDirectPackageRecord*(cfg: DatpkgrConfig, name, url, description,
    license: string, meth = "git") =
  ## Record `name` in the `packages` table as source `direct` when no row
  ## exists yet, so dependents can resolve locally- or URL-installed packages
  ## that live in no configured registry source. No-op when a row exists.
  try:
    cfg.withDatpkgrDB do:
      let tbl = cfg.stores.db.getTable("packages").get()
      if tbl.where("name", newTextValue(name)).toSeq().len > 0:
        return
      discard cfg.stores.db.insertRow("packages", row({
        "name": newTextValue(name),
        "url": newTextValue(url),
        "method": newTextValue(meth),
        "tags": newJsonValue(newJArray()),
        "description": newTextValue(description),
        "license": newTextValue(license),
        "web": newTextValue(""),
        "source": newTextValue("direct")
      }))
      cfg.stores.db.checkpoint()
  except: discard

var installDepth {.threadvar.}: int

proc installPackage*(cfg: DatpkgrConfig, pkgName: string, pkgRef: string = "",
    refresh = false, features: seq[string] = @[], verbose = true, url = "",
    doBuild = false, buildRelease = true, buildDebug = false,
    constraint: VersionConstraint = VersionConstraint(kind: vcAny, version: newVersion(0, 0, 0)),
    backend = "c", sourceFilter: string = "",
    buildHook: proc(pkgName: string, preferRef: string, backend: string): bool = nil,
    suppressSummary = false, depsOnly = false, showTree = true,
    directRoots: seq[ClosureRoot] = @[],
    beforeInstallHook: proc(pkgName: string, srcDir: string): bool = nil,
    afterInstallHook: proc(pkgName: string, installDir: string): bool = nil,
    hasInstallHook: proc(pkgName: string, dir: string, before: bool): bool = nil): bool =
  ## Generic install via cfg. Returns true on success.
  ## `buildHook` is opt-in (builder stays in clue).
  ## `beforeInstallHook`/`afterInstallHook` are opt-in nimble-style install
  ## hooks (the nimscript runner stays in clue): before runs on the main
  ## thread in the checked-out cache clone, a false result aborts the whole
  ## install; after runs in the installed version dir, a false result fails
  ## the install after recording (the files already landed). Both fire per
  ## package actually copied by this pass: skipped for already-installed
  ## version dirs, develop checkouts, and a `--depsOnly` root.
  ## `hasInstallHook` is an optional cheap presence probe so hookless
  ## packages never pay the sequential pre-hook checkout; when nil, a
  ## non-nil hook callback is always invoked.
  ## When `depsOnly` is true the requested package itself is skipped (no
  ## files, no record, no build) and only its dependency closure is installed;
  ## the root's direct deps are recorded as roots so pruning keeps them.
  ## When `directRoots` is non-empty the whole closure of those dependencies is
  ## resolved and installed in one pass. `pkgName` is then only a label: it is
  ## never resolved against the registry, cloned, installed or recorded.
  let isOuter = installDepth == 0
  inc installDepth
  defer: dec installDepth
  let closureMode = directRoots.len > 0

  # NOTE: deliberately NOT wrapped in `withDatpkgrDB`. DB access happens in
  # short per-operation scopes (fetch/cache/record helpers self-scope), so
  # the cross-process lock is released during clones, discovery waves and
  # file copies — a second process can use the databases meanwhile. Wrapping
  # the whole install would hold the lock for the entire run (old behavior).
  block:
    let showProgress = verbose # isatty check left to caller via verbose / callbacks
    proc progress(msg: string) =
      if showProgress: cfg.logInfo(msg)
    proc warn(msg: string) =
      cfg.logWarn(msg)
    proc fail(msg: string) =
      cfg.logError(msg)

    var headerEmitted = false
    proc ensureHeader() =
      if not headerEmitted and not suppressSummary and isOuter:
        cfg.logInfo("Installing packages...")
        try: flushFile(stdout) except: discard
        headerEmitted = true

    var rootMeta: PkgRef
    var curName = pkgName
    if closureMode:
      # Label-only root: nothing to resolve or clone, `directRoots` seed the
      # resolution instead.
      rootMeta = PkgRef(name: curName, url: "", refStr: "")
      ensureHeader()
    elif url.len > 0:
      rootMeta = PkgRef(name: curName, url: url, refStr: "")
    else:
      let rootMetaOpt = cfg.resolveRootMeta(curName, sourceFilter)
      if rootMetaOpt.isNone:
        fail("Package not found in registry: " & curName &
          (if sourceFilter.len > 0: " (source: " & sourceFilter & ")" else: ""))
        return false
      rootMeta = rootMetaOpt.get()

    # Header goes here: the package is known to exist (unknown names already
    # returned above), and no clone/progress line has printed yet — so it
    # always leads the output instead of landing mid-stream.
    var rootDest = cfg.pkgsCachePath() / curName
    if not closureMode:
      ensureHeader()

      if rootMeta.url.len == 0 and cfg.isDevelopAvailable(curName):
        rootDest = cfg.developPath() / curName
        progress("using develop " & curName)
      else:
        var rootExists = false
        try: rootExists = cfg.driver.exists(relativePath(rootDest, cfg.rootPath))
        except: rootExists = dirExists(rootDest)
        if not rootExists:
          # Clone-start line fires inside the git layer (single emit point).
          if not cfg.clonePackage(rootMeta.url, rootDest):
            fail("Failed to fetch " & curName)
            return false
        else:
          progress("Using cached " & curName)
          if refresh:
            discard cfg.clonePackage(rootMeta.url, rootDest, refresh = true)

    if url.len > 0 and not closureMode:
      # Opt-in strictness (see `requiredManifestFile`): the clone just
      # landed in `_cache`, so require the manifest file and validate it
      # through the toolchain parser. Unset keeps the legacy lenient
      # behavior for toolchains without a fixed manifest name.
      if cfg.requiredManifestFile.isSome:
        let reqName = cfg.requiredManifestFile.get()
        let reqPath = rootDest / reqName
        var hasReq = false
        try: hasReq = cfg.driver.exists(relativePath(reqPath, cfg.rootPath))
        except: hasReq = fileExists(reqPath)
        if not hasReq:
          try: cfg.driver.deleteDir(relativePath(rootDest, cfg.rootPath), force = true)
          except:
            try: removeDir(rootDest) except: discard
          fail("Cloned " & rootMeta.url & " but found no " & reqName &
            " — not a package")
          return false
        try:
          let content =
            try: cfg.driver.read(relativePath(reqPath, cfg.rootPath))
            except: readFile(reqPath)
          discard cfg.parseManifest(content, reqPath)
        except CatchableError as e:
          try: cfg.driver.deleteDir(relativePath(rootDest, cfg.rootPath), force = true)
          except:
            try: removeDir(rootDest) except: discard
          fail("Invalid " & reqName & " in " & rootMeta.url & ": " & e.msg)
          return false
      let nf = cfg.findManifestInDir(rootDest)
      if nf.len > 0:
        let canonical = manifestCanonicalName(cfg, nf)
        if canonical.len > 0 and canonical != curName:
          let canonicalDest = cfg.pkgsCachePath() / canonical
          if canonicalDest != rootDest:
            var hasCanonical = false
            try: hasCanonical = cfg.driver.exists(relativePath(canonicalDest, cfg.rootPath))
            except: hasCanonical = dirExists(canonicalDest)
            if hasCanonical:
              try: cfg.driver.deleteDir(relativePath(rootDest, cfg.rootPath), force = true)
              except:
                try: removeDir(rootDest) except: discard
            else:
              try: cfg.driver.moveDir(relativePath(rootDest, cfg.rootPath), relativePath(canonicalDest, cfg.rootPath))
              except:
                try: moveDir(rootDest, canonicalDest) except: discard
            rootDest = canonicalDest
          let derivedInstBase = cfg.pkgsPath() / pkgName
          let canonicalInstBase = cfg.pkgsPath() / canonical
          var hasDerived = false
          var hasCanInst = false
          try: hasDerived = cfg.driver.exists(relativePath(derivedInstBase, cfg.rootPath))
          except: hasDerived = dirExists(derivedInstBase)
          try: hasCanInst = cfg.driver.exists(relativePath(canonicalInstBase, cfg.rootPath))
          except: hasCanInst = dirExists(canonicalInstBase)
          if hasDerived and not hasCanInst:
            try: cfg.driver.moveDir(relativePath(derivedInstBase, cfg.rootPath), relativePath(canonicalInstBase, cfg.rootPath))
            except:
              try: moveDir(derivedInstBase, canonicalInstBase) except: discard
          curName = canonical
          rootMeta.name = canonical
          var desc = ""
          var lic = ""
          if nf.len > 0:
            try:
              let content =
                try: cfg.driver.read(relativePath(nf, cfg.rootPath))
                except: readFile(nf)
              let m = cfg.parseManifest(content, nf)
              desc = m.description
              lic = m.license
            except: discard
          cfg.ensureDirectPackageRecord(curName, rootMeta.url, desc, lic)

    var rootConstraint = constraint
    if pkgRef.len > 0:
      try:
        rootConstraint = VersionConstraint(kind: vcExact, version: parseVersion(pkgRef))
      except CatchableError:
        rootMeta.refStr = pkgRef
        progress(curName & "@" & pkgRef)

    var registry: PackageRegistry
    var registered = initHashSet[string]()
    var tagless = initHashSet[string]()
    var pkgRefs = initTable[string, PkgRef]()
    var rootNames: seq[string] = @[curName]
    var resolveRoots: seq[Dependency] =
      @[Dependency(name: curName, constraint: rootConstraint, features: features)]
    if closureMode:
      # `curName` is a label here, never a resolution root. Seed from the
      # caller's direct deps instead and treat them as the record roots.
      # URL-only deps are canonicalized first: a repository basename need not
      # equal its package (`supranim/tasks` → `supranim_tasks`), and the
      # manifest is authoritative when the registry is stale or the repo is
      # private. Without this the closure resolves under the guessed name
      # while the install lands under the real one.
      rootNames = @[]
      resolveRoots = @[]
      for r in directRoots:
        if r.name.len == 0 and r.url.len == 0:
          continue
        var canonName = r.name
        if r.url.len > 0:
          let guessed =
            if r.name.len > 0: r.name
            else: pkgNameFromUrl(r.url)
          canonName = cfg.canonicalNameForUrl(guessed, r.url)
          if canonName.len == 0:
            canonName = guessed
        if canonName.len == 0:
          continue
        var meta = PkgRef(name: canonName, url: r.url, refStr: r.refStr)
        if meta.url.len == 0 and not cfg.isDevelopAvailable(canonName):
          let m = cfg.fetchPkgMeta(canonName, sourceFilter)
          if m.isSome:
            meta = m.get()
        if meta.url.len == 0 and not cfg.isDevelopAvailable(canonName):
          warn("Unknown package in registry, skipping: " & canonName)
          continue
        if not pkgRefs.hasKey(canonName):
          pkgRefs[canonName] = meta
        rootNames.add(canonName)
        resolveRoots.add(Dependency(name: canonName, constraint: r.constraint,
          features: r.features))
    pkgRefs[curName] = rootMeta

    proc registerVersions(name: string, versions: seq[DiscoveredVersion]) =
      if versions.len == 0:
        # No semver tags — resolves to HEAD. Tracked so labels, install
        # dirs and records always render `#HEAD`, never the manifest version.
        # Only when proven: the cache clone must exist and hold zero semver
        # tags. A transient discovery miss (package absent from one batch
        # result) must not rebrand a tagged package as HEAD.
        if not cfg.hasLocalSemverTags(name):
          tagless.incl(name)
        registry.addPackage(UnresolvedPackage(name: name,
          version: cfg.headVersion(name), dependencies: @[]))
      else:
        for v in versions:
          registry.addPackage(UnresolvedPackage(name: name,
            version: v.version, dependencies: @[]))
      registered.incl(name)

    if not closureMode:
      registerVersions(curName, cfg.discoverVersions(curName, rootMeta.url, refresh))
      cfg.logDebug("root: " & curName & " (" & rootMeta.url & "), " &
        pluralize(registry[curName].len, "version") & " indexed")

    var seen = initHashSet[string]()
    for n in rootNames:
      seen.incl(n)
    var expandQueue = rootNames
    var firstCheck = true
    while expandQueue.len > 0:
      var nextNames = initHashSet[string]()
      for name in expandQueue:
        let meta = pkgRefs.getOrDefault(name, PkgRef())
        let isDevMeta = meta.url.len == 0 and cfg.isDevelopAvailable(name)
        if meta.url.len == 0 and not isDevMeta: continue
        let versions =
          if isDevMeta: cfg.discoverVersions(name, "", refresh)
          else: cfg.cachedVersions(name)
        if isDevMeta and name notin registered:
          # Develop checkouts never reach `discoverVersionsBatch` (it answers
          # them straight from the live manifest), so register them here or the
          # resolver reports them as unknown.
          registerVersions(name, versions)
        let ver = if versions.len > 0: $versions[0].version else: "0.0.0"
        let depsUrl = if isDevMeta: "" else: meta.url
        for d in cfg.getDeps(name, ver, @[], refresh, depsUrl):
          let dn =
            if d.url.len > 0: cfg.urlDepName(d)
            else: cfg.depName(d)
          if dn.len == 0:
            if d.url.len > 0:
              warn("cannot derive package name from URL: " & d.url & " - skipping")
            continue
          if dn in seen: continue
          var dmeta = pkgRefs.getOrDefault(dn, PkgRef())
          if dmeta.url.len == 0:
            if d.url.len > 0:
              dmeta = PkgRef(name: dn, url: d.url, refStr: "")
            else:
              let m = cfg.fetchPkgMeta(dn)
              if m.isSome: dmeta = m.get()
              elif cfg.isDevelopAvailable(dn):
                dmeta = PkgRef(name: dn, url: "", refStr: "")
            pkgRefs[dn] = dmeta
          if dmeta.url.len == 0 and not cfg.isDevelopAvailable(dn):
            warn("Unknown package in registry, skipping: " & dn)
            continue
          if d.branch.len > 0 or d.tag.len > 0:
            var m = dmeta
            m.refStr = if d.branch.len > 0: d.branch else: d.tag
            pkgRefs[dn] = m
            if not registry.hasKey(dn):
              registry.addPackage(UnresolvedPackage(name: dn,
                version: newVersion(0, 0, 0), dependencies: @[]))
            seen.incl(dn)
          else:
            nextNames.incl(dn)
      if nextNames.len == 0:
        break
      var toDiscover: seq[PkgRef]
      for name in nextNames:
        if name in registered: continue
        toDiscover.add(pkgRefs.getOrDefault(name, PkgRef()))
      if toDiscover.len > 0:
        cfg.logDebug("Phase A: fetching " & $toDiscover.len & " package(s)")
        if firstCheck:
          progress("checking " & curName & " deps (" & $toDiscover.len & " " & pluralize(toDiscover.len, "package") & ")")
          firstCheck = false
        proc onFetch(name: string, count: int, cached: bool) =
          if showProgress:
            # use callbacks.onFetch if provided, else log
            if cfg.callbacks.onFetch != nil:
              cfg.callbacks.onFetch(name, count, cached)
            else:
              cfg.logInfo("  " & fetchEventText(name, count, cached))
        let discovered = cfg.discoverVersionsBatch(toDiscover, refresh, onFetch)
        for name, versions in discovered:
          registerVersions(name, versions)
        for m in toDiscover:
          if m.name notin discovered:
            registerVersions(m.name, @[])
      seen.incl(nextNames)
      expandQueue = @[]
      for name in nextNames:
        if name in registered:
          expandQueue.add(name)
    cfg.logDebug("Phase A done: " & $registered.len & " package(s) indexed")

    cfg.logDebug("Phase B: resolving " & curName)
    var activeFeatOf = initTable[string, seq[string]]()
    proc provider(name: string, version: Version, feats: seq[string]): seq[Dependency] =
      activeFeatOf[name] = feats
      let isDevProvider = cfg.isDevelopAvailable(name)
      let providerUrl = if isDevProvider: "" else: pkgRefs.getOrDefault(name).url
      let deps = cfg.getDeps(name, $version, feats, refresh, providerUrl)
      result = @[]
      for d in deps:
        let dn =
          if d.url.len > 0: cfg.urlDepName(d)
          else: cfg.depName(d)
        if dn.len == 0:
          if d.url.len > 0:
            warn("cannot derive package name from URL: " & d.url & " - skipping")
          continue
        var meta = pkgRefs.getOrDefault(dn, PkgRef())
        if meta.url.len == 0:
          if d.url.len > 0:
            meta = PkgRef(name: dn, url: d.url, refStr: "")
            pkgRefs[dn] = meta
          else:
            let m = cfg.fetchPkgMeta(dn)
            if m.isSome:
              meta = m.get()
              pkgRefs[dn] = meta
            elif cfg.isDevelopAvailable(dn):
              meta = PkgRef(name: dn, url: "", refStr: "")
              pkgRefs[dn] = meta
        if meta.url.len == 0 and not cfg.isDevelopAvailable(dn):
          warn("Unknown package in registry, skipping: " & dn)
          continue
        if cfg.isDevelopAvailable(dn):
          # ensure registry has at least the develop version
          if not registry.hasKey(dn):
            let devVers = cfg.discoverVersions(dn, "", refresh)
            for v in devVers:
              registry.addPackage(UnresolvedPackage(name: dn, version: v.version, dependencies: @[]))
            registered.incl(dn)
          result.add(Dependency(name: dn, constraint: d.constraint, features: d.features))
          continue
        if d.branch.len > 0 or d.tag.len > 0:
          var m = meta
          m.refStr = if d.branch.len > 0: d.branch else: d.tag
          pkgRefs[dn] = m
          if not registry.hasKey(dn):
            registry.addPackage(UnresolvedPackage(name: dn,
              version: newVersion(0, 0, 0), dependencies: @[]))
          result.add(Dependency(name: dn,
            constraint: VersionConstraint(kind: vcExact, version: newVersion(0, 0, 0)),
            features: d.features))
        else:
          result.add(Dependency(name: dn, constraint: d.constraint, features: d.features))

    let roots = resolveRoots

    var resolution: Resolution
    try:
      while true:
        try:
          resolution = resolveDetailed(registry, roots, provider, maxProbes = 1000)
          break
        except PackageNotFoundError as e:
          var toDiscover: seq[PkgRef]
          for name in e.pending:
            if name in registered: continue
            let meta = pkgRefs.getOrDefault(name, PkgRef())
            if meta.url.len == 0: continue
            toDiscover.add(meta)
          if toDiscover.len == 0:
            fail("Could not resolve unknown package(s): " & e.pending.join(", "))
            return false
          progress("checking " & curName & " deps (" & $toDiscover.len & " " & pluralize(toDiscover.len, "package") & ")")
          proc onFetch2(name: string, count: int, cached: bool) =
            if showProgress:
              if cfg.callbacks.onFetch != nil:
                cfg.callbacks.onFetch(name, count, cached)
              else:
                cfg.logInfo("  " & fetchEventText(name, count, cached))
          let discovered = cfg.discoverVersionsBatch(toDiscover, refresh, onFetch2)
          for name, versions in discovered:
            registerVersions(name, versions)
          for m in toDiscover:
            if m.name notin discovered:
              registerVersions(m.name, @[])
    except CircularDependencyError as e:
      fail("Circular dependency: " & e.msg); return false
    except VersionConflictError as e:
      fail("Version conflict: " & e.msg); return false
    except ResolverError as e:
      fail("Resolution failed: " & e.msg); return false

    var name2ver: Table[string, string]
    var verStrs: Table[string, string]
    for rp in resolution.packages:
      let meta = pkgRefs.getOrDefault(rp.name, PkgRef())
      name2ver[rp.name] = $rp.version
      if meta.refStr.len > 0:
        verStrs[rp.name] = meta.refStr
      elif rp.name in tagless:
        # Tagless repo (no git tags): always HEAD, never manifest version.
        verStrs[rp.name] = "HEAD"
      else:
        verStrs[rp.name] = $rp.version
    cfg.logDebug("resolved " & $resolution.packages.len & " package(s)")
    var depsOnlyDirect: seq[string] = @[]
    if closureMode:
      # The caller's direct deps are the record roots, so the closure survives
      # the prune sweep at the end of this pass.
      depsOnlyDirect = rootNames
    elif depsOnly:
      # The loops below run in install (leaf-first) order, so the root's own
      # iteration may come last — resolve its direct deps up front. They
      # become roots so the installed closure survives pruning.
      let rootVer = name2ver.getOrDefault(curName)
      if rootVer.len > 0:
        for d in cfg.getDeps(curName, rootVer, activeFeatOf.getOrDefault(curName),
            url = pkgRefs.getOrDefault(curName).url):
          let dn =
            if d.url.len > 0: cfg.urlDepName(d)
            else: cfg.depName(d)
          if dn.len > 0 and dn notin depsOnlyDirect:
            depsOnlyDirect.add(dn)
    if verbose and showTree:
      cfg.logInfo("Dependency tree")
      proc renderDepTree(name: string, leading: string, isLast: bool, isRoot: bool,
          path: var HashSet[string]) =
        let refStr = pkgRefs.getOrDefault(name).refStr
        var label = name
        if refStr.len > 0:
          label.add(" @" & refStr)
        elif name in tagless:
          label.add(" @HEAD")
        else:
          let ver = name2ver.getOrDefault(name)
          if ver.len > 0 and ver != "0.0.0":
            label.add(" v" & ver)
        let feats = activeFeatOf.getOrDefault(name)
        if feats.len > 0:
          label.add(" (features: " & feats.join(", ") & ")")
        var line = leading
        if not isRoot:
          line.add(if isLast: "└─ " else: "├─ ")
        cfg.logInfo(line & label)
        if name in path:
          return
        path.incl(name)
        let deps = resolution.depsOf.getOrDefault(name)
        for i, dep in deps:
          let childIsLast = i == deps.high
          let childLeading =
            if isRoot: "  "
            else: leading & (if isLast: "   " else: "│  ")
          if dep.name in name2ver:
            renderDepTree(dep.name, childLeading, childIsLast, false, path)
          else:
            cfg.logInfo(childLeading & (if childIsLast: "└─ " else: "├─ ") &
              dep.name & " " & $dep.constraint)
        path.excl(name)
      var path = initHashSet[string]()
      if closureMode:
        # The root package is a label only and is not part of the resolution,
        # so each direct dep becomes its own top-level entry.
        for r in directRoots:
          if r.name in name2ver:
            renderDepTree(r.name, "  ", false, true, path)
      else:
        renderDepTree(curName, "  ", false, true, path)

    for sv in resolution.softViolations:
      var msg = sv.name & " resolved to " & $sv.chosen &
        " ignoring constraint " & $sv.constraint
      if sv.fromPkg.len > 0:
        msg.add(" from " & sv.fromPkg)
      warn(msg)

    proc formatLabel(name, verStr: string): string =
      if verStr.len == 0 or verStr == "0.0.0":
        return name & "#HEAD"
      if verStr == name:
        return name & "#HEAD"
      try:
        discard parseVersion(verStr)
        return name & "@" & verStr
      except CatchableError:
        # Branch/tag pin (e.g. `testbr`, `main`): show the ref, not HEAD.
        # `HEAD` itself normalizes to `#HEAD`.
        if verStr.toLowerAscii == "head":
          return name & "#HEAD"
        return name & "#" & verStr
    var installedCount = 0
    var installedLabels: seq[string]
    var jobs: seq[InstallJob]
    for rp in resolution.packages:
      if depsOnly and rp.name == curName:
        # --depsOnly: the requested package itself is never installed (no
        # files, no label, no record) — only its dependency closure.
        continue
      let meta = pkgRefs.getOrDefault(rp.name, PkgRef())
      let verStr = verStrs.getOrDefault(rp.name,
        if meta.refStr.len > 0: meta.refStr else: $rp.version)
      if cfg.isDevelopAvailable(rp.name):
        let lbl = formatLabel(rp.name, verStr)
        installedCount.inc
        installedLabels.add(lbl)
        # Finish lines print in bulk after the join under `Resolved
        # packages:` — only the header is ensured here.
        ensureHeader()
        continue
      cfg.logDebug("install: " & rp.name & "@" & verStr)
      let cacheDir = cfg.pkgsCachePath() / rp.name
      var hasCache = false
      try: hasCache = cfg.driver.exists(relativePath(cacheDir, cfg.rootPath))
      except: hasCache = dirExists(cacheDir)
      if not hasCache:
        var url = meta.url
        if url.len == 0:
          let m = cfg.fetchPkgMeta(rp.name)
          if m.isSome:
            url = m.get().url
        if url.len == 0:
          warn("No URL for " & rp.name & ", skipping")
          continue
        # Clone-start line fires inside the git layer (single emit point).
        if not cfg.clonePackage(url, cacheDir):
          continue
      let verDir = cfg.pkgsPath() / rp.name / verStr
      let label =
        if meta.refStr.len > 0: " @" & verStr
        else: " v" & verStr
      var hasVer = false
      try: hasVer = cfg.driver.exists(relativePath(verDir, cfg.rootPath))
      except: hasVer = dirExists(verDir)
      if hasVer:
        let lbl = formatLabel(rp.name, verStr)
        installedCount.inc
        installedLabels.add(lbl)
        ensureHeader()
        cfg.notifySubmodules(rp.name, cacheDir)
        continue
      # build Manifest for installCleanCopy via cfg
      let manifestPath = cfg.findManifestInDir(cacheDir)
      var manifest: Manifest
      var gotManifest = false
      if manifestPath.len > 0:
        var hasMan = false
        try: hasMan = cfg.driver.exists(relativePath(manifestPath, cfg.rootPath))
        except: hasMan = fileExists(manifestPath)
        if hasMan:
          try:
            let content =
              try: cfg.driver.read(relativePath(manifestPath, cfg.rootPath))
              except: readFile(manifestPath)
            manifest = cfg.parseManifest(content, manifestPath)
            gotManifest = true
          except: discard
      if not gotManifest:
        for candName in cfg.manifestNameCandidates(rp.name):
          if gotManifest: break
          let fallback = cacheDir / candName
          var hasFall = false
          try: hasFall = cfg.driver.exists(relativePath(fallback, cfg.rootPath))
          except: hasFall = fileExists(fallback)
          if hasFall:
            try:
              let content =
                try: cfg.driver.read(relativePath(fallback, cfg.rootPath))
                except: readFile(fallback)
              manifest = cfg.parseManifest(content, fallback)
              gotManifest = true
            except: discard
      if not gotManifest:
        manifest = Manifest(path: manifestPath, extra: newJObject())
      proc getStrSeq(node: JsonNode, key: string): seq[string] =
        if node != nil and node.kind == JObject and node.hasKey(key):
          for v in node[key]:
            result.add(v.getStr)
      let ex = manifest.extra
      let srcDirVal = if ex != nil and ex.hasKey("srcDir"): ex["srcDir"].getStr else: ""
      let job = InstallJob(idx: jobs.len, name: rp.name, cacheDir: cacheDir, verDir: verDir,
        refStr: meta.refStr, verStr: verStr, refresh: refresh,
        allowSubmodules: cfg.allowSubmodules, label: label,
        manifestPath: manifest.path, srcDir: srcDirVal,
        installDirs: getStrSeq(ex, "installDirs"),
        installFiles: getStrSeq(ex, "installFiles"),
        installExt: getStrSeq(ex, "installExt"),
        skipDirs: getStrSeq(ex, "skipDirs"),
        skipFiles: getStrSeq(ex, "skipFiles"))
      if beforeInstallHook != nil and
          (hasInstallHook == nil or hasInstallHook(job.name, job.cacheDir, true)):
        # Pin the exact ref first (the probe above read the cache as-is), so
        # the hook sees the tree being installed, modifiers included: files
        # the hook generates in srcDir are picked up by the copy worker.
        # A false result aborts the pass before any copy happens.
        discard checkoutJob(job)
        if not beforeInstallHook(job.name, job.cacheDir):
          fail("before install hook failed for " & job.name & "; install aborted")
          return false
      jobs.add(job)
    var hookFailed = false
    var copiedJobs: seq[InstallJob]
    var copiedResults: seq[bool]
    if jobs.len > 0:
      ensureHeader()
      var jobLabels = newSeq[string](jobs.len)
      for i, j in jobs:
        jobLabels[i] = formatLabel(j.name, j.verStr)
      # Finish lines print in bulk after the join under `Resolved
      # packages:` — start events are replayed here post-join.
      let (results, progSeq) = runPool(jobs, installWorker)
      copiedJobs = jobs
      copiedResults = results
      if cfg.callbacks.onInstallStart != nil:
        # Replay start events post-join, resolving labels from our own jobs
        # (worker → main payloads are index-only by pool.nim contract).
        for ev in progSeq:
          if ev.kind == pkInstallStart and ev.idx >= 0 and ev.idx < jobLabels.len:
            cfg.callbacks.onInstallStart(jobLabels[ev.idx])
            try: flushFile(stdout) except: discard
      for i, ok in results:
        if ok:
          installedCount.inc
          installedLabels.add(jobLabels[i])
          if jobs[i].allowSubmodules and destHasSubmodules(jobs[i].cacheDir):
            cfg.notifySubmodules(jobs[i].name, jobs[i].cacheDir)
        else:
          warn("Failed to install " & jobs[i].name & " v" & jobs[i].verStr)

    for rp in resolution.packages:
      if depsOnly and rp.name == curName:
        # --depsOnly: no record for the requested package itself (its direct
        # deps were resolved up front and become roots instead).
        continue
      let meta = pkgRefs.getOrDefault(rp.name, PkgRef())
      let verStr = verStrs.getOrDefault(rp.name,
        if meta.refStr.len > 0: meta.refStr else: $rp.version)
      let feats = activeFeatOf.getOrDefault(rp.name)
      var deps: seq[types.DepEntry]
      for d in cfg.getDeps(rp.name, $rp.version, feats, url = pkgRefs.getOrDefault(rp.name).url):
        let dn =
          if d.url.len > 0: cfg.urlDepName(d)
          else: cfg.depName(d)
        if d.branch.len > 0:
          deps.add((dn, d.branch))
        elif verStrs.hasKey(dn) and verStrs[dn].len > 0:
          deps.add((dn, verStrs[dn]))
        elif name2ver.hasKey(dn) and name2ver[dn].len > 0:
          deps.add((dn, name2ver[dn]))
        else:
          # fallback: use getDeps version as-is if unknown (should be rare)
          deps.add((dn, ""))
      var isRoot = isRecordRoot(rp.name, curName, depsOnly or closureMode,
        depsOnlyDirect)
      if rp.name in tagless and verStr == "HEAD":
        # Tagless packages have no real versions: any non-HEAD row for this
        # name is stale manifest-version junk from before the HEAD
        # normalization — replace it instead of coexisting with it (mixed
        # rows confuse "latest" readers with duplicate dirs/paths).
        # Develop records are never tagless, but keep them regardless.
        for rec in cfg.installedRecords(rp.name):
          if rec.version != "HEAD" and not cfg.isDevInstall(rec):
            isRoot = isRoot or rec.root
            cfg.unrecordInstall(rp.name, rec.version)
      # for develop-available packages, record deps as well to keep prune graph consistent
      # (installPath still points to registry copy; develop link stays via isDevInstall)
      cfg.recordInstall(rp.name, verStr, deps, root = isRoot,
        features = feats, installPath = cfg.pkgsPath() / rp.name / verStr)

    if afterInstallHook != nil:
      # Sequential on the main thread (hooks share process-global env and
      # display state). Runs after the record loop above: a failing
      # after-hook fails the install overall (see the gate before
      # buildHook) but the remaining after-hooks still run and what
      # landed stays recorded. Recording first also means hooks that
      # resolve the installed closure through the DB (clue's nimscript
      # getPathsClause) see this pass's packages, e.g. dynasm for
      # vancode's installAfter on a fresh machine.
      for i, ok in copiedResults:
        if not ok:
          continue
        let job = copiedJobs[i]
        if hasInstallHook != nil and
            not hasInstallHook(job.name, job.verDir, false):
          continue
        if not afterInstallHook(job.name, job.verDir):
          hookFailed = true
          warn("after install hook failed for " & job.name)

    # dedup labels globally (in case same pkg appears via multiple paths)
    var seenLbl = initHashSet[string]()
    var deduped: seq[string]
    for lbl in installedLabels:
      if lbl notin seenLbl:
        seenLbl.incl(lbl)
        deduped.add(lbl)
    installedLabels = deduped
    installedCount = installedLabels.len
    if not suppressSummary and isOuter:
      if installedCount > 0:
        cfg.logInfo("Resolved packages:")
        for lbl in installedLabels:
          cfg.callbacks.log(lvlInfo, "  " & lbl)
        try: flushFile(stdout) except: discard
        cfg.logSuccess("Installed " & $installedCount & " " & pluralize(installedCount, "package"))
      elif depsOnly and not closureMode:
        cfg.logInfo(curName & " has no dependencies to install")

    cfg.pruneOrphans(verbose)

    if hookFailed:
      return false
    if doBuild and buildHook != nil and not depsOnly and not closureMode:
      if not buildHook(curName, rootMeta.refStr, backend):
        return false
    return true

# ----------------------------------------------------------------------
# update / develop / prune / fetch / uninstall
# ----------------------------------------------------------------------

var updateCloneSeen {.threadvar.}: HashSet[string]
var updateCloneOrig {.threadvar.}: proc(name, url: string) {.gcsafe.}

proc updateCloneDedup(name, url: string) {.gcsafe.} =
  ## Deduped clone-start relay for bulk updates. Sequential per-root installs
  ## share transitive deps, so the same `name|url` would otherwise log once
  ## per root. All emits happen on the main thread (workers use the `*Raw`
  ## git variants and report index-only progress), so a thread-local seen set
  ## is sufficient.
  let key = name & "|" & url
  if key in updateCloneSeen:
    return
  updateCloneSeen.incl(key)
  if updateCloneOrig != nil:
    updateCloneOrig(name, url)

proc installedVerForUpdate(cfg: DatpkgrConfig, name: string): string =
  ## Newest installed version for `name`, "" when nothing is installed.
  ## Prefers on-disk semver rows (the reusable bits), falling back to any
  ## recorded row so HEAD/ref installs still diff instead of reinstalling
  ## blindly.
  let inst = cfg.installedVersionsForReuse(name)
  if inst.len > 0:
    return $inst[0].version
  var best: Version
  var haveBest = false
  var fallback = ""
  for rec in cfg.installedRecords(name):
    if rec.version.len == 0:
      continue
    if fallback.len == 0:
      fallback = rec.version
    try:
      let v = parseVersion(rec.version)
      if not haveBest or v > best:
        best = v
        haveBest = true
    except CatchableError:
      discard
  if haveBest: $best else: fallback

proc latestVerForUpdate(versions: seq[DiscoveredVersion]): string =
  if versions.len == 0: "HEAD" else: $versions[0].version

proc isOutdatedUpdate*(installed, latest: string): bool =
  ## True when `latest` is newer than `installed`. Empty `installed` means
  ## not installed (needs install). Identical strings are up-to-date;
  ## non-semver rows (HEAD/ref) only refresh when the string moved.
  if installed.len == 0:
    return true
  if installed == latest:
    return false
  try:
    return cmp(parseVersion(latest), parseVersion(installed)) > 0
  except CatchableError:
    return true

type UpdateItem* = tuple[name, oldVer, newVer: string]
  ## One package moved by an update: name plus installed version before
  ## and after. Callers (e.g. `clue update` inside a project) use this to
  ## rewrite version constraints in the project manifest.

proc updatePackageDetailed*(cfg: DatpkgrConfig, name: string,
    verbose = false): tuple[ok: bool, updated: seq[UpdateItem]] =
  ## Single-package update that also reports what moved. Empty `updated`
  ## means nothing changed (up to date, develop skip) or the install below
  ## failed (`ok` is then false).
  let recs = cfg.installedRecords(name)
  if recs.len > 0 and recs.all(proc(r: InstalledRecord): bool = cfg.isDevInstall(r)):
    cfg.logInfo("Skipping develop-mode package " & name & " (editable source, not registry-managed)")
    return (true, @[])
  let installed = cfg.installedVerForUpdate(name)
  let metaOpt = cfg.fetchPkgMeta(name)
  if metaOpt.isNone:
    # Unknown to the registry: let install report the error consistently.
    # Treat a successful install as an update from the previous version.
    let ok = cfg.installPackage(name, "", refresh = true, verbose = verbose)
    if ok and installed.len > 0:
      let nowVer = cfg.installedVerForUpdate(name)
      if nowVer.len > 0 and nowVer != installed:
        return (true, @[(name, installed, nowVer)])
    return (ok, @[])
  var discovered: seq[DiscoveredVersion]
  try:
    discovered = cfg.discoverVersions(metaOpt.get().name, metaOpt.get().url,
      refresh = true)
  except CatchableError:
    discovered = @[]
  let latest = latestVerForUpdate(discovered)
  if installed.len > 0 and not isOutdatedUpdate(installed, latest):
    cfg.logInfo("Already up to date: " & name & "@" & installed)
    return (true, @[])
  if installed.len > 0 and installed != latest:
    cfg.logInfo("Updating " & name & " " & installed & " -> " & latest)
  let ok = cfg.installPackage(name, "", refresh = true, verbose = verbose)
  if ok:
    if installed.len > 0 and installed != latest:
      return (true, @[(name, installed, latest)])
    if installed.len == 0:
      let nowVer = cfg.installedVerForUpdate(name)
      if nowVer.len > 0:
        return (true, @[(name, installed, nowVer)])
  (ok, @[])

proc updatePackage*(cfg: DatpkgrConfig, name: string, verbose = false): bool =
  cfg.updatePackageDetailed(name, verbose).ok

proc updateScopeNames*(cfg: DatpkgrConfig, directs: seq[string]): seq[string] =
  ## Recorded transitive closure of `directs` (`directs` included) for
  ## project-scoped updates. Falls back to `directs` when nothing is recorded
  ## yet (a never-installed project resolves its tree on install).
  let scope = cfg.collectInstalledDepNames(directs)
  if scope.len == 0: directs else: scope

proc updatePackagesDetailed*(cfg: DatpkgrConfig, names: seq[string],
    verbose = false): tuple[ok: bool, updated: seq[UpdateItem]] =
  ## Check-then-update over an explicit package list in a single process.
  ##
  ## The version check (`discoverVersionsBatch` with `refresh = true`) is the
  ## multithreaded phase: clones/fetches run on the install-time pool while
  ## DB writes stay sequential on this thread. Entries already at their latest
  ## version are skipped silently, so up-to-date packages print nothing.
  ## Only outdated entries are installed (sequentially, the store is not
  ## thread-safe), with one header and one summary for the whole run and
  ## deduped clone-start lines for shared transitive deps.
  ## Returns the packages that were actually reinstalled with their
  ## before/after versions.
  if names.len == 0:
    cfg.logInfo("No packages to update")
    return (true, @[])
  if names.len == 1:
    return cfg.updatePackageDetailed(names[0], verbose)
  var metas: seq[PkgRef]
  var seenMeta = initHashSet[string]()
  for name in names:
    if name in seenMeta:
      continue
    seenMeta.incl(name)
    if cfg.isDevelopAvailable(name):
      continue # silent in bulk; the single-package path still reports it
    let m = cfg.fetchPkgMeta(name)
    if m.isNone:
      cfg.logWarn("Unknown package in registry, skipping: " & name)
      continue
    metas.add(m.get())
  if metas.len == 0:
    cfg.logInfo("All packages up to date")
    return (true, @[])
  # The check is the multithreaded phase: clones/fetches run on the pool
  # while this thread streams completions into a single-line `done/total`
  # counter. Per-package clone lines stay off during the check so the one
  # line is the whole story; non-interactive hosts (nil progress callback)
  # get one static line instead.
  let savedCheckClone = cfg.callbacks.onCloneStart
  cfg.callbacks.onCloneStart = nil
  if cfg.callbacks.onCheckProgress == nil:
    cfg.logInfo("Checking " & $metas.len & " " & pluralize(metas.len, "package") & " for updates...")
  var discovered: Table[string, seq[DiscoveredVersion]]
  var checked = 0
  let checkTotal = metas.len
  proc onChecked(name: string, vers: int, cached: bool) =
    inc checked
    if cfg.callbacks.onCheckProgress != nil:
      cfg.callbacks.onCheckProgress(checked, checkTotal, name)
  try:
    discovered = cfg.discoverVersionsBatch(metas, refresh = true, onDone = onChecked)
  except CatchableError as e:
    cfg.logError("Failed to check for updates: " & e.msg)
    return (false, @[])
  finally:
    cfg.callbacks.onCloneStart = savedCheckClone
  var outdated: seq[UpdateItem]
  for m in metas:
    let installed = cfg.installedVerForUpdate(m.name)
    let vers = discovered.getOrDefault(m.name, @[])
    let latest = latestVerForUpdate(vers)
    if installed.len > 0 and not isOutdatedUpdate(installed, latest):
      continue # up-to-date: silent
    if installed.len == 0 and vers.len == 0:
      continue # nothing known; avoid reinstall-loop noise
    outdated.add((m.name, installed, latest))
  if outdated.len == 0:
    cfg.logInfo("All packages up to date")
    return (true, @[])
  cfg.logInfo("Updating " & $outdated.len & " " & pluralize(outdated.len, "package") & "...")
  let savedClone = cfg.callbacks.onCloneStart
  let savedInstallStart = cfg.callbacks.onInstallStart
  updateCloneSeen = initHashSet[string]()
  updateCloneOrig = savedClone
  cfg.callbacks.onCloneStart = updateCloneDedup
  cfg.callbacks.onInstallStart = nil
  var failures: seq[string]
  var updated: seq[UpdateItem]
  try:
    for item in outdated:
      if item.oldVer.len > 0:
        cfg.logInfo("  " & item.name & " " & item.oldVer & " -> " & item.newVer)
      else:
        cfg.logInfo("  " & item.name & " -> " & item.newVer)
      let ok = cfg.installPackage(item.name, "", refresh = true,
        verbose = verbose, suppressSummary = true, showTree = false)
      if ok:
        updated.add(item)
      else:
        failures.add(item.name)
  finally:
    cfg.callbacks.onCloneStart = savedClone
    cfg.callbacks.onInstallStart = savedInstallStart
    updateCloneOrig = nil
  if failures.len > 0:
    cfg.logError("Failed to update: " & failures.join(", "))
    return (false, updated)
  cfg.logSuccess("Updated " & $updated.len & " " & pluralize(updated.len, "package"))
  return (true, updated)

proc updatePackages*(cfg: DatpkgrConfig, names: seq[string],
    verbose = false): bool =
  cfg.updatePackagesDetailed(names, verbose).ok

proc updateAllPackages*(cfg: DatpkgrConfig, verbose = false, exePath = ""): bool =
  ## Global update: check-then-update over all installed roots.
  discard exePath # legacy subprocess fan-out removed; updates run in-process
  let roots = cfg.installedRoots()
  if roots.len == 0:
    cfg.logInfo("No installed packages to update")
    return true
  result = cfg.updatePackages(roots, verbose)

proc developPackage*(cfg: DatpkgrConfig, dir: string, verbose = true): bool =
  # Absolute from the start: the develop link lives under the home, so a
  # relative `dir` would be stored literally and resolve against the wrong
  # directory (a self-pointing link for ".").
  let absDir = absolutePath(dir)
  let manifestPath = cfg.findManifestForDir(absDir)
  if manifestPath.len == 0:
    cfg.logError("No manifest file found in " & absDir)
    return false
  var manifest: Manifest
  try:
    let content = readFile(manifestPath)
    manifest = cfg.parseManifest(content, manifestPath)
  except CatchableError as e:
    cfg.logError("Failed to parse manifest: " & e.msg)
    return false
  let pkgName = if manifest.name.len > 0: manifest.name else: manifestPath.extractFilename.changeFileExt("")
  let version = if manifest.version.len > 0: manifest.version else: "0.0.0"
  let linkPath = cfg.developPath() / pkgName
  try: cfg.driver.makeDir("develop")
  except:
    discard existsOrCreateDir(cfg.developPath())
  cfg.safeRemoveSymlink(linkPath)
  # createSymlink target `absDir` is outside driver root, so raw std/os is required
  # (driver.createSymlink validates target inside root via resolvePath).
  # On Windows without symlink privilege this falls back to a junction.
  if not cfg.createDevelopLink(absDir, linkPath):
    cfg.logError("Could not link " & linkPath & " (symlink needs admin/Developer Mode and junction fallback failed)")
    return false
  var deps: seq[types.DepEntry]
  for d in manifest.dependencies:
    if d.isToolchain: continue
    deps.add((cfg.depName(d), ""))
  for _, fdeps in manifest.features:
    for d in fdeps:
      if d.isToolchain: continue
      let dn = cfg.depName(d)
      if dn.len > 0 and deps.anyIt(it.name == dn) == false:
        discard
  cfg.recordInstall(pkgName, version, deps, root = true,
    features = @[], installPath = linkPath)
  cfg.logInfo("Develop-mode: " & pkgName & "@" & version & " (editable, library discovery from " & absDir & ")")
  true

proc prunePackages*(cfg: DatpkgrConfig, verbose = true) =
  cfg.pruneOrphans(verbose)

proc fetchRegistry*(cfg: DatpkgrConfig): bool =
  cfg.refreshRegistry()

proc installedHasPackage*(cfg: DatpkgrConfig, pkgName: string): bool =
  let pkgBase = cfg.pkgsPath() / pkgName
  var hasInstalled = false
  let relBase = relativePath(pkgBase, cfg.rootPath)
  try:
    if cfg.driver.exists(relBase):
      for meta in cfg.driver.list(relBase):
        if meta.isDir:
          hasInstalled = true
          break
  except:
    if dirExists(pkgBase):
      for entry in walkDir(pkgBase):
        if entry.kind == pcDir:
          hasInstalled = true
          break
  if not hasInstalled:
    hasInstalled = cfg.resolveInstalledPath(pkgName, "").len > 0
  if hasInstalled: return true
  cfg.withDatpkgrDB do:
    let tblOpt = cfg.stores.db.getTable("packages")
    if tblOpt.isSome:
      let tbl = tblOpt.get()
      if tbl.where("name", newTextValue(pkgName)).toSeq().len > 0:
        return true
  false

proc uninstallPackage*(cfg: DatpkgrConfig, pkgName: string, pkgVersion: string = "",
    confirm: proc(msg: string): bool = nil, verbose = true): bool =
  ## Returns true if removed. `confirm` is injected UI (kapsis promptConfirm in clue).
  proc doConfirm(msg: string): bool =
    if confirm != nil: confirm(msg) else: true
  if pkgVersion.len > 0:
    var rec: InstalledRecord
    var found = false
    for r in cfg.installedRecords(pkgName):
      if r.version == pkgVersion:
        rec = r
        found = true
        break
    if not found:
      cfg.logError("Version not installed: " & pkgName & "@" & pkgVersion)
      return false
    if cfg.isDevInstall(rec):
      if doConfirm("Remove develop-mode install " & pkgName & "@" & pkgVersion & " (files kept)?"):
        cfg.unrecordInstall(pkgName, pkgVersion)
        cfg.safeRemoveSymlink(cfg.developPath() / pkgName)
        cfg.logInfo("Removed " & pkgName & "@" & pkgVersion & " (editable install, files untouched)")
      else:
        cfg.logInfo("Removal cancelled.")
        return false
    else:
      let verDir = cfg.pkgsPath() / pkgName / pkgVersion
      var hasVer = false
      try: hasVer = cfg.driver.exists(relativePath(verDir, cfg.rootPath))
      except: hasVer = dirExists(verDir)
      if hasVer:
        if doConfirm("Remove " & pkgName & "@" & pkgVersion & "?"):
          cfg.safeRemoveDir(verDir)
          cfg.unrecordInstall(pkgName, pkgVersion)
          cfg.logInfo("Removed " & pkgName & "@" & pkgVersion)
        else:
          cfg.logInfo("Removal cancelled.")
          return false
      else:
        cfg.logError("Version not installed: " & pkgName & "@" & pkgVersion)
        return false
  else:
    let recs = cfg.installedRecords(pkgName)
    var hasDirs = false
    let relPkg = relativePath(cfg.pkgsPath() / pkgName, cfg.rootPath)
    try:
      if cfg.driver.exists(relPkg):
        for meta in cfg.driver.list(relPkg):
          if meta.isDir:
            hasDirs = true
            break
    except:
      if dirExists(cfg.pkgsPath() / pkgName):
        for e in walkDir(cfg.pkgsPath() / pkgName):
          if e.kind == pcDir:
            hasDirs = true
            break
    if recs.len == 0 and not hasDirs:
      cfg.logError("Package not found: " & pkgName)
      return false
    if doConfirm("Remove all versions of " & pkgName & "?"):
      cfg.safeRemoveDir(cfg.pkgsPath() / pkgName)
      cfg.unrecordInstall(pkgName, "")
      cfg.safeRemoveSymlink(cfg.developPath() / pkgName)
      cfg.logInfo("All versions of " & pkgName & " removed")
    else:
      cfg.logInfo("Uninstallation cancelled.")
      return false
  cfg.pruneOrphans(verbose)
  true

proc versionsFor*(cfg: DatpkgrConfig, pkgName: string, refresh = false): seq[DiscoveredVersion] =
  let metaOpt = cfg.fetchPkgMeta(pkgName)
  if metaOpt.isNone:
    cfg.logError("Package not found in registry: " & pkgName)
    return @[]
  let meta = metaOpt.get()
  cfg.discoverVersions(pkgName, meta.url, refresh)
