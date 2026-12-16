# datpkgr - install-time thread pool on pkg/threading/channels
#
# (c) 2026 George Lemon | MIT License
#          Made by Humans from OpenPeeps
#          https://github.com/openpeeps/datpkgr
#
# Bounded worker pool used only by the install path (version discovery,
# file install, multi-root updates). Workers are plain `{.gcsafe.}` procs.

import pkg/threading/channels
import std/isolation
from std/osproc import countProcessors

type
  ProgressKind* = enum
    pkFetchStart
    pkCloneStart
    pkInstallStart

  ProgressEvent* = object
    ## Progress marker, worker → main. Plain data only (see contract above):
    ## the caller resolves display strings from its own jobs via `idx`.
    kind*: ProgressKind
    idx*: int

proc poolSizeFor*(nJobs: int): int =
  ## Worker count: `min(cpuCount, jobs)`, at least 1 when work exists.
  ## Git-heavy jobs are additionally throttled by the git semaphore.
  if nJobs <= 1:
    return nJobs
  var cpus = 1
  try:
    cpus = max(1, countProcessors())
  except:
    cpus = 1
  max(1, min(nJobs, cpus))

proc runPoolStreaming*[J, R](jobs: seq[J],
    worker: proc(job: J, progress: Sender[ProgressEvent]): R {.gcsafe.},
    onResult: proc(idx: int, res: R)):
    tuple[results: seq[R], progress: seq[ProgressEvent]] =
  ## Like `runPool`, but `onResult` fires on the calling thread as each result
  ## arrives rather than in one burst once every worker has been joined, so a
  ## long run reports progress instead of going quiet. Everything else is
  ## identical — in particular `onResult` is still single-threaded and may
  ## touch the display, results still come back in input order, and progress
  ## events are still drained on this thread.
  ## Callbacks fire in *completion* order, so index anything display-related
  ## through the `idx` against your own `jobs`.
  result.results = @[]
  result.progress = @[]
  if jobs.len == 0:
    return
  type
    PJ = tuple[idx: int, job: J]
    PR = tuple[idx: int, res: R]
  let nWorkers = poolSizeFor(jobs.len)
  let (jobSend, jobRecv) = newChan[PJ](jobs.len + nWorkers + 1)
  let (resSend, resRecv) = newChan[PR](jobs.len + 1)
  let (progSend, progRecv) = newChan[ProgressEvent](jobs.len * 2 + nWorkers + 1)
  type Args = tuple[jobRecv: Receiver[PJ], resSend: Sender[PR],
                    progSend: Sender[ProgressEvent],
                    worker: proc(job: J,
                      progress: Sender[ProgressEvent]): R {.gcsafe.}]
  proc loop(args: Args) {.thread.} =
    while true:
      # NB: threading-0.3.0 `recv(): T` / `recv(dst)` are broken upstream
      # (`const tmp` has no address); `recvIso` blocks identically and works.
      var isoPj = args.jobRecv.recvIso()
      let pj = isoPj.extract()
      if pj.idx < 0:
        break
      let r = args.worker(pj.job, args.progSend)
      discard args.resSend.send(isolate((idx: pj.idx, res: r)))
  for i, j in jobs:
    discard jobSend.send(isolate((idx: i, job: j)))
  var threads = newSeq[Thread[Args]](nWorkers)
  let args: Args = (jobRecv, resSend, progSend, worker)
  for t in threads.mitems:
    createThread(t, loop, args)
  # Stop pills: one per worker, queued behind all real jobs.
  for _ in 0 ..< nWorkers:
    discard jobSend.send(isolate((idx: -1, job: jobs[0])))
  # Drain while the workers are still running: every job produces exactly one
  # result, so receiving `jobs.len` of them means each worker has already sent
  # and only has to pick up its stop pill. Joining first would sit here until
  # the slowest job finished and `onResult` would fire in one burst at the end.
  result.results = newSeq[R](jobs.len)
  var ev: ProgressEvent
  for _ in 0 ..< jobs.len:
    var isoPr = resRecv.recvIso()
    let pr = isoPr.extract()
    result.results[pr.idx] = pr.res
    onResult(pr.idx, pr.res)
    while progRecv.tryRecv(ev):
      result.progress.add(ev)
      ev = ProgressEvent()
  for t in threads.mitems:
    joinThread(t)

proc runPool*[J, R](jobs: seq[J],
    worker: proc(job: J, progress: Sender[ProgressEvent]): R {.gcsafe.}):
    tuple[results: seq[R], progress: seq[ProgressEvent]] =
  ## Runs `worker` over `jobs` on a bounded std-thread pool and joins.
  ## Results come back in input order; progress events come back in channel
  ## (FIFO send) order for the caller to replay on its own thread, resolving
  ## display strings from its own `jobs` via `ProgressEvent.idx`.
  ## Workers must be total (never raise): every fallible operation maps to
  ## a failure value of `R`, since a dead worker would stall the drain.
  ## `R` must be plain data (ints/bools) — see the threading contract above.
  runPoolStreaming(jobs, worker, proc (idx: int, res: R) = discard)
