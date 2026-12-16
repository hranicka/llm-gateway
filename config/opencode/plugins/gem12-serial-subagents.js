/**
 * OpenCode v2.4.1 plugin that serializes `subagent` tool calls targeting
 * single-slot local providers (`network-gem12`).
 *
 * When a model emits multiple parallel `subagent` tool calls (or calls a
 * subagent targeting `network-gem12`), this plugin gates execution with a
 * per-parent-session FIFO lock and waits for each spawned child session to
 * finish (`ctx.session.wait`) before allowing the next queued `subagent` call
 * to proceed. Other providers (e.g. cloud models) remain fully parallel.
 */

const SERIAL_PROVIDERS = new Set(["network-gem12"]);

/**
 * Resolve whether a `subagent` tool invocation targets a single-slot serial provider,
 * mirroring OpenCode's `subagent` tool model resolution order:
 * explicit `input.model` > target agent `model` (on create or agent switch) >
 * existing child session `model` > parent session `model`.
 */
async function targetsSerialProvider(ctx, event) {
  const input = event.input && typeof event.input === "object" ? event.input : {};

  if (typeof input.model === "string" && input.model.includes("/")) {
    const providerID = input.model.split("/", 1)[0];
    return SERIAL_PROVIDERS.has(providerID);
  }

  let existing;
  if (typeof input.sessionID === "string" && input.sessionID.length > 0) {
    try {
      existing = await ctx.session.get({ sessionID: input.sessionID });
    } catch {
      existing = undefined;
    }
  }

  if (typeof input.agent === "string" && input.agent.length > 0) {
    if (!existing || existing.agent !== input.agent) {
      try {
        const res = await ctx.agent.list();
        const agents = Array.isArray(res) ? res : Array.isArray(res?.data) ? res.data : [];
        const target = agents.find((a) => a.id === input.agent);
        if (target?.model?.providerID) {
          return SERIAL_PROVIDERS.has(target.model.providerID);
        }
      } catch {
        // Fall through to session lookup if agent listing fails.
      }
    }
  }

  if (existing?.model?.providerID) {
    return SERIAL_PROVIDERS.has(existing.model.providerID);
  }

  try {
    const parent = await ctx.session.get({ sessionID: event.sessionID });
    return Boolean(parent?.model?.providerID && SERIAL_PROVIDERS.has(parent.model.providerID));
  } catch {
    return false;
  }
}

export default {
  id: "gem12-serial-subagents",

  async setup(ctx) {
    /** @type {Map<string, Promise<void>>} */
    const queues = new Map();
    /** @type {Map<string, { sessionID: string, release: () => void, waitingChild: boolean }>} */
    const held = new Map();
    const ac = new AbortController();

    const releaseCall = (callID) => {
      const entry = held.get(callID);
      if (!entry) return;
      held.delete(callID);
      entry.release();
    };

    const releaseSession = (sessionID, includeWaitingChild) => {
      for (const [callID, entry] of held.entries()) {
        if (entry.sessionID !== sessionID) continue;
        if (!includeWaitingChild && entry.waitingChild) continue;
        held.delete(callID);
        entry.release();
      }
    };

    const beforeReg = await ctx.tool.hook("execute.before", async (event) => {
      if (event.tool !== "subagent") return;
      if (!(await targetsSerialProvider(ctx, event))) return;

      const sessionID = event.sessionID;
      const prev = queues.get(sessionID) ?? Promise.resolve();

      let resolveGate;
      const gate = new Promise((resolve) => {
        resolveGate = resolve;
      });
      const tail = prev.then(() => gate);
      queues.set(sessionID, tail);

      let released = false;
      const release = () => {
        if (released) return;
        released = true;
        resolveGate();
        if (queues.get(sessionID) === tail) {
          queues.delete(sessionID);
        }
      };

      held.set(event.id, { sessionID, release, waitingChild: false });

      try {
        await prev;
      } catch (err) {
        releaseCall(event.id);
        throw err;
      }
    });

    const afterReg = await ctx.tool.hook("execute.after", async (event) => {
      const entry = held.get(event.id);
      if (!entry) return;

      try {
        if (event.status === "completed") {
          const childID = event.result?.metadata?.sessionID ?? event.result?.output?.sessionID;
          if (typeof childID === "string" && childID.length > 0) {
            entry.waitingChild = true;
            await ctx.session.wait({ sessionID: childID }).catch(() => {});
          }
        }
      } finally {
        releaseCall(event.id);
      }
    });

    // Safety net: release locks if a parent session is deleted or becomes idle while blocked.
    if (ctx.event?.subscribe) {
      (async () => {
        try {
          for await (const ev of ctx.event.subscribe({ signal: ac.signal })) {
            if (ac.signal.aborted) break;
            if (!ev || typeof ev !== "object") continue;

            if (ev.type === "session.deleted") {
              const sid = ev.properties?.info?.id ?? ev.properties?.sessionID;
              if (typeof sid === "string") releaseSession(sid, true);
            } else if (
              ev.type === "session.idle" ||
              (ev.type === "session.status" && ev.properties?.status?.type === "idle")
            ) {
              const sid = ev.properties?.sessionID;
              if (typeof sid === "string") releaseSession(sid, false);
            }
          }
        } catch {
          // Subscription closed or aborted during shutdown/cleanup.
        }
      })();
    }

    return async () => {
      ac.abort();
      for (const callID of Array.from(held.keys())) {
        releaseCall(callID);
      }
      await beforeReg?.dispose?.();
      await afterReg?.dispose?.();
    };
  },
};
