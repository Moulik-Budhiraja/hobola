import "server-only";

import { randomUUID } from "node:crypto";

// Tool calls from AI apps for things that live only on someone's Mac, such
// as speakers and transcripts. The Mac keeps a long poll open to
// /api/mac/agent/next; a call waits here until the Mac takes it and posts
// the result. Everything is in memory in the one server process, on
// globalThis so a dev reload doesn't make a second copy.

export type RelayResult = { text: string; isError: boolean };

/** What the Mac is handed. */
export type RelayRequest = {
  id: string;
  tool: string;
  arguments: Record<string, unknown>;
  app: string;
};

type Pending = RelayRequest & {
  deviceId: string;
  resolve: (result: RelayResult) => void;
  timer: ReturnType<typeof setTimeout>;
  /** Whether a poll has it now. */
  delivered: boolean;
};

type Waiter = {
  deliver: (request: Pending) => boolean;
};

type State = {
  pending: Map<string, Pending>;
  queues: Map<string, Pending[]>;
  waiters: Map<string, Waiter[]>;
  /** Polls open now, by device. */
  polling: Map<string, number>;
  /** When each device's last poll ended. */
  lastPoll: Map<string, number>;
};

const state: State = ((globalThis as { hobolaRelay?: State }).hobolaRelay ??= {
  pending: new Map<string, Pending>(),
  queues: new Map<string, Pending[]>(),
  waiters: new Map<string, Waiter[]>(),
  polling: new Map<string, number>(),
  lastPoll: new Map<string, number>(),
});

export const pollSeconds = 25;
export const callSeconds = 60;
// The Mac polls again as soon as a poll ends, and within 10 seconds after
// a network error, so a Mac quiet for longer than this has gone.
const onlineGraceMs = 15_000;

export const lateMessage =
  "Your Mac didn't answer in time. If this was a change, it may still happen: check before trying again.";

/** Whether a Mac is polling now, or was moments ago. */
export function isOnline(deviceId: string): boolean {
  if ((state.polling.get(deviceId) ?? 0) > 0) return true;
  const last = state.lastPoll.get(deviceId);
  return last !== undefined && Date.now() - last < onlineGraceMs;
}

/** When a Mac last polled, if it has since the server started. */
export function lastSeen(deviceId: string): number | null {
  if ((state.polling.get(deviceId) ?? 0) > 0) return Date.now();
  return state.lastPoll.get(deviceId) ?? null;
}

function enqueue(request: Pending, front = false) {
  // A poll that's waiting takes it straight away.
  const waiters = state.waiters.get(request.deviceId) ?? [];
  while (waiters.length > 0) {
    const waiter = waiters.shift()!;
    if (waiter.deliver(request)) return;
  }
  const queue = state.queues.get(request.deviceId) ?? [];
  if (front) queue.unshift(request);
  else queue.push(request);
  state.queues.set(request.deviceId, queue);
}

function dequeue(request: Pending) {
  const queue = state.queues.get(request.deviceId);
  if (!queue) return;
  const index = queue.indexOf(request);
  if (index !== -1) queue.splice(index, 1);
}

/** Sends a tool call to a Mac and waits for its answer, at most a minute. */
export function callMac(
  deviceId: string,
  call: { tool: string; arguments: Record<string, unknown>; app: string },
): Promise<RelayResult> {
  return new Promise((resolve) => {
    const id = randomUUID();
    const request: Pending = {
      id,
      ...call,
      deviceId,
      delivered: false,
      resolve: (result) => {
        clearTimeout(request.timer);
        state.pending.delete(id);
        dequeue(request);
        resolve(result);
      },
      timer: setTimeout(
        () => request.resolve({ text: lateMessage, isError: true }),
        callSeconds * 1000,
      ),
    };
    state.pending.set(id, request);
    enqueue(request);
  });
}

/**
 * A Mac's long poll: the next call for it, or null after 25 seconds. A call
 * is only handed to a poll whose connection is still open; if the response
 * then fails to reach the Mac, the call goes back in the queue.
 */
export function nextFor(
  deviceId: string,
  signal: AbortSignal,
  waitMs = pollSeconds * 1000,
): Promise<RelayRequest | null> {
  state.polling.set(deviceId, (state.polling.get(deviceId) ?? 0) + 1);
  const finish = () => {
    state.polling.set(
      deviceId,
      Math.max(0, (state.polling.get(deviceId) ?? 1) - 1),
    );
    state.lastPoll.set(deviceId, Date.now());
  };
  return new Promise((resolve) => {
    let done = false;
    const waiters = state.waiters.get(deviceId) ?? [];
    state.waiters.set(deviceId, waiters);
    const end = (request: Pending | null) => {
      done = true;
      clearTimeout(timer);
      signal.removeEventListener("abort", aborted);
      const index = waiters.indexOf(waiter);
      if (index !== -1) waiters.splice(index, 1);
      finish();
      if (request) {
        request.delivered = true;
        // Next aborts the request's signal if the response never finished
        // writing, so the call is put back for the next poll.
        signal.addEventListener(
          "abort",
          () => {
            if (state.pending.get(request.id) === request) {
              request.delivered = false;
              enqueue(request, true);
            }
          },
          { once: true },
        );
        resolve({
          id: request.id,
          tool: request.tool,
          arguments: request.arguments,
          app: request.app,
        });
      } else {
        resolve(null);
      }
    };
    const waiter: Waiter = {
      deliver: (request) => {
        if (done || signal.aborted) return false;
        end(request);
        return true;
      },
    };
    const aborted = () => {
      if (!done) end(null);
    };
    const timer = setTimeout(() => end(null), waitMs);
    if (signal.aborted) return end(null);
    signal.addEventListener("abort", aborted);
    const queue = state.queues.get(deviceId) ?? [];
    const queued = queue.shift();
    if (queued) return end(queued);
    waiters.push(waiter);
  });
}

/** The Mac's answer to a call it was handed. False when there's no such call for it. */
export function resolveCall(deviceId: string, id: string, result: RelayResult) {
  const request = state.pending.get(id);
  if (request?.deviceId !== deviceId) return false;
  request.resolve(result);
  return true;
}
