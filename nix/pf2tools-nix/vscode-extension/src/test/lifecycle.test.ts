import assert from "node:assert/strict";
import { test } from "node:test";

import { RenderScheduler } from "../lifecycle";
import type { RenderJob, RenderOutcome, RenderSchedulerOptions } from "../lifecycle";

// Timers the test fires by hand, so a debounce window is observable.
class ManualTimers {
  private entries: Array<{ id: number; callback: () => void }> = [];
  private nextId = 1;

  readonly set = (callback: () => void): unknown => {
    const id = this.nextId;
    this.nextId += 1;
    this.entries.push({ id, callback });
    return id;
  };

  readonly clear = (handle: unknown): void => {
    this.entries = this.entries.filter((entry) => entry.id !== handle);
  };

  get scheduled(): number {
    return this.entries.length;
  }

  fire(): void {
    const entries = this.entries;
    this.entries = [];
    for (const entry of entries) {
      entry.callback();
    }
  }
}

class Deferred {
  readonly promise: Promise<RenderOutcome>;
  private settle: ((outcome: RenderOutcome) => void) | undefined;

  constructor() {
    this.promise = new Promise<RenderOutcome>((resolve) => {
      this.settle = resolve;
    });
  }

  resolve(outcome: RenderOutcome): void {
    (this.settle as (outcome: RenderOutcome) => void)(outcome);
  }
}

function flush(): Promise<void> {
  return new Promise<void>((resolve) => {
    setImmediate(resolve);
  });
}

function scheduler(
  overrides: Partial<RenderSchedulerOptions> & Pick<RenderSchedulerOptions, "render">,
  timers: ManualTimers,
): RenderScheduler {
  return new RenderScheduler({
    commit: () => {},
    setTimer: timers.set,
    clearTimer: timers.clear,
    debounceMs: 10,
    ...overrides,
  });
}

test("a burst of requests renders once, with the newest sequence", async () => {
  const timers = new ManualTimers();
  const rendered: RenderJob[] = [];
  const subject = scheduler(
    {
      render: (job) => {
        rendered.push(job);
        return Promise.resolve({ ok: true });
      },
    },
    timers,
  );

  subject.request("a", "save");
  subject.request("a", "save");
  subject.request("a", "save");
  assert.equal(rendered.length, 0);
  assert.equal(timers.scheduled, 1);

  timers.fire();
  await subject.whenIdle();

  assert.equal(rendered.length, 1);
  assert.equal(rendered[0]?.seq, 3);
});

test("two sources render one after the other", async () => {
  const timers = new ManualTimers();
  const order: string[] = [];
  let active = 0;
  let maximum = 0;
  const subject = scheduler(
    {
      render: async (job) => {
        active += 1;
        maximum = Math.max(maximum, active);
        order.push(job.sourceKey);
        await flush();
        active -= 1;
        return { ok: true };
      },
    },
    timers,
  );

  subject.request("a");
  subject.request("b");
  timers.fire();
  await subject.whenIdle();

  assert.deepEqual(order, ["a", "b"]);
  assert.equal(maximum, 1);
});

test("a result that a newer request superseded is not committed", async () => {
  const timers = new ManualTimers();
  const deferreds: Deferred[] = [];
  const committed: number[] = [];
  const subject = new RenderScheduler({
    render: () => {
      const deferred = new Deferred();
      deferreds.push(deferred);
      return deferred.promise;
    },
    commit: (job) => {
      committed.push(job.seq);
    },
    setTimer: timers.set,
    clearTimer: timers.clear,
    debounceMs: 10,
  });

  subject.request("a");
  timers.fire();
  await flush();
  assert.equal(deferreds.length, 1);

  // The file changes again while the first render is still running.
  subject.request("a");
  timers.fire();
  await flush();

  deferreds[0]?.resolve({ ok: true });
  await flush();
  assert.deepEqual(committed, []);
  assert.equal(deferreds.length, 2);

  deferreds[1]?.resolve({ ok: true });
  await flush();
  assert.deepEqual(committed, [2]);
});

test("a failure is committed as a failure so it can be reported", async () => {
  const timers = new ManualTimers();
  const outcomes: RenderOutcome[] = [];
  let failures = 0;
  const subject = new RenderScheduler({
    render: () => {
      failures += 1;
      return Promise.resolve(
        failures === 1 ? { ok: false, message: "exit 1" } : { ok: true },
      );
    },
    commit: (_job, outcome) => {
      outcomes.push(outcome);
    },
    setTimer: timers.set,
    clearTimer: timers.clear,
    debounceMs: 10,
  });

  subject.request("a");
  timers.fire();
  await subject.whenIdle();
  assert.equal(outcomes.length, 1);
  assert.equal(outcomes[0]?.ok, false);
  assert.equal(outcomes[0]?.message, "exit 1");

  // The source keeps rendering after a failure.
  subject.request("a");
  timers.fire();
  await subject.whenIdle();
  assert.equal(outcomes.length, 2);
  assert.equal(outcomes[1]?.ok, true);
});

test("a thrown render error becomes a reported failure", async () => {
  const timers = new ManualTimers();
  const errors: unknown[] = [];
  const outcomes: RenderOutcome[] = [];
  const subject = new RenderScheduler({
    render: () => Promise.reject(new Error("spawn failed")),
    commit: (_job, outcome) => {
      outcomes.push(outcome);
    },
    onError: (error) => {
      errors.push(error);
    },
    setTimer: timers.set,
    clearTimer: timers.clear,
    debounceMs: 10,
  });

  subject.request("a");
  timers.fire();
  await subject.whenIdle();

  assert.equal(errors.length, 1);
  assert.equal(outcomes[0]?.ok, false);
  assert.equal(outcomes[0]?.message, "spawn failed");
});

test("cancelling a source drops its pending and running work", async () => {
  const timers = new ManualTimers();
  const deferreds: Deferred[] = [];
  const committed: number[] = [];
  const subject = new RenderScheduler({
    render: () => {
      const deferred = new Deferred();
      deferreds.push(deferred);
      return deferred.promise;
    },
    commit: (job) => {
      committed.push(job.seq);
    },
    setTimer: timers.set,
    clearTimer: timers.clear,
    debounceMs: 10,
  });

  subject.request("a");
  subject.cancel("a");
  timers.fire();
  await flush();
  assert.equal(deferreds.length, 0);

  subject.request("a");
  timers.fire();
  await flush();
  subject.cancel("a");
  deferreds[0]?.resolve({ ok: true });
  await flush();
  assert.deepEqual(committed, []);
});

test("disposing stops timers and in-flight commits", async () => {
  const timers = new ManualTimers();
  const deferreds: Deferred[] = [];
  const committed: number[] = [];
  const subject = new RenderScheduler({
    render: () => {
      const deferred = new Deferred();
      deferreds.push(deferred);
      return deferred.promise;
    },
    commit: (job) => {
      committed.push(job.seq);
    },
    setTimer: timers.set,
    clearTimer: timers.clear,
    debounceMs: 10,
  });

  subject.request("a");
  timers.fire();
  await flush();
  subject.dispose();
  deferreds[0]?.resolve({ ok: true });
  await flush();
  await subject.whenIdle();

  assert.deepEqual(committed, []);
  assert.equal(timers.scheduled, 0);
});
