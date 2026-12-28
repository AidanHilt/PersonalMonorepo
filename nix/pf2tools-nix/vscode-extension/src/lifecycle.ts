// Debouncing, serialization and staleness for statblock renders, apart from
// the editor so it can be driven by tests. One render runs at a time; a
// request made while its source is rendering marks the result stale, and
// only the newest sequence number reaches `commit`.

export interface RenderJob {
  readonly sourceKey: string;
  readonly seq: number;
  readonly reason: string;
}

export interface RenderOutcome {
  readonly ok: boolean;
  readonly message?: string;
  readonly warnings?: readonly string[];
}

export interface RenderSchedulerOptions {
  readonly render: (job: RenderJob) => Promise<RenderOutcome>;
  readonly commit: (job: RenderJob, outcome: RenderOutcome) => void | Promise<void>;
  readonly debounceMs?: number;
  readonly setTimer?: (callback: () => void, delayMs: number) => unknown;
  readonly clearTimer?: (handle: unknown) => void;
  readonly onError?: (error: unknown) => void;
}

interface SourceState {
  seq: number;
  pending: RenderJob | undefined;
  timer: unknown;
  hasTimer: boolean;
}

export class RenderScheduler {
  private readonly render: (job: RenderJob) => Promise<RenderOutcome>;
  private readonly commit: (job: RenderJob, outcome: RenderOutcome) => void | Promise<void>;
  private readonly debounceMs: number;
  private readonly setTimer: (callback: () => void, delayMs: number) => unknown;
  private readonly clearTimer: (handle: unknown) => void;
  private readonly onError: (error: unknown) => void;

  private readonly sources = new Map<string, SourceState>();
  private running: RenderJob | undefined;
  private disposed = false;
  private idleWaiters: Array<() => void> = [];

  constructor(options: RenderSchedulerOptions) {
    this.render = options.render;
    this.commit = options.commit;
    this.debounceMs = options.debounceMs ?? 250;
    this.setTimer = options.setTimer ?? ((callback, delayMs) => setTimeout(callback, delayMs));
    this.clearTimer =
      options.clearTimer ?? ((handle) => clearTimeout(handle as ReturnType<typeof setTimeout>));
    this.onError = options.onError ?? (() => {});
  }

  // A new request for a source supersedes its pending one and its running one.
  request(sourceKey: string, reason = "change"): void {
    if (this.disposed) {
      return;
    }
    let state = this.sources.get(sourceKey);
    if (state === undefined) {
      state = { seq: 0, pending: undefined, timer: undefined, hasTimer: false };
      this.sources.set(sourceKey, state);
    }
    state.seq += 1;
    state.pending = { sourceKey, seq: state.seq, reason };
    if (state.hasTimer) {
      this.clearTimer(state.timer);
    }
    state.timer = this.setTimer(() => {
      state.hasTimer = false;
      state.timer = undefined;
      this.pump();
    }, this.debounceMs);
    state.hasTimer = true;
  }

  // Drops a source's pending work and discards the result of a render already
  // under way for it.
  cancel(sourceKey: string): void {
    const state = this.sources.get(sourceKey);
    if (state === undefined) {
      return;
    }
    if (state.hasTimer) {
      this.clearTimer(state.timer);
    }
    this.sources.delete(sourceKey);
  }

  whenIdle(): Promise<void> {
    if (this.isIdle()) {
      return Promise.resolve();
    }
    return new Promise<void>((resolve) => {
      this.idleWaiters.push(resolve);
    });
  }

  dispose(): void {
    if (this.disposed) {
      return;
    }
    this.disposed = true;
    for (const state of this.sources.values()) {
      if (state.hasTimer) {
        this.clearTimer(state.timer);
      }
    }
    this.sources.clear();
    this.settleIdle();
  }

  private pump(): void {
    if (this.disposed) {
      this.settleIdle();
      return;
    }
    if (this.running !== undefined) {
      return;
    }
    const next = this.nextRunnable();
    if (next === undefined) {
      this.settleIdle();
      return;
    }
    const job = next.pending as RenderJob;
    next.pending = undefined;
    this.running = job;
    void this.run(job);
  }

  private async run(job: RenderJob): Promise<void> {
    let outcome: RenderOutcome;
    try {
      outcome = await this.render(job);
    } catch (error) {
      this.onError(error);
      outcome = { ok: false, message: error instanceof Error ? error.message : String(error) };
    }
    this.running = undefined;
    const state = this.sources.get(job.sourceKey);
    if (!this.disposed && state !== undefined && state.seq === job.seq) {
      try {
        await this.commit(job, outcome);
      } catch (error) {
        this.onError(error);
      }
    }
    this.pump();
  }

  // The first source whose debounce has elapsed, skipping the one rendering.
  private nextRunnable(): SourceState | undefined {
    for (const [sourceKey, state] of this.sources) {
      if (state.pending === undefined || state.hasTimer) {
        continue;
      }
      if (this.running !== undefined && this.running.sourceKey === sourceKey) {
        continue;
      }
      return state;
    }
    return undefined;
  }

  private isIdle(): boolean {
    if (this.running !== undefined) {
      return false;
    }
    for (const state of this.sources.values()) {
      if (state.pending !== undefined || state.hasTimer) {
        return false;
      }
    }
    return true;
  }

  private settleIdle(): void {
    if (!this.isIdle() || this.idleWaiters.length === 0) {
      return;
    }
    const waiters = this.idleWaiters;
    this.idleWaiters = [];
    for (const waiter of waiters) {
      waiter();
    }
  }
}
