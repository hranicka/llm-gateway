/**
 * OpenCode v2.4.1 plugin for `network-gem12` native vision models (e.g. Qwen 4).
 *
 * `network-gem12/qwen-4-35b-a3b` supports vision natively via the `read` tool.
 * When a session runs a vision-capable `network-gem12` model (whether via a
 * `qwen-4-*` agent or built-in `build`/`plan`), this plugin:
 * - hides `vision` subagents from the `subagent` tool description,
 * - injects a native-vision directive into the session context if not already present,
 * - blocks delegating to vision subagents or another provider's vision-capable
 *   model (such as DeepSeek) unless the user explicitly asks for it.
 */

const GEM12_PROVIDERS = new Set(["network-gem12"]);
const GENERIC_PROVIDERS = new Set([
  "opencode",
  "opencode-go",
  "openrouter",
  "local",
  "default",
  "custom",
]);
const MODEL_FAMILY_RE =
  /\b(deepseek|claude|sonnet|opus|haiku|gemini|gpt|glm|kimi|grok|minimax|nemotron|mistral|llama|pixtral|llava)\b/gi;
const NEGATION_RE =
  /\b(?:don'?t|do\s+not|never|not|must\s+not|cannot|can'?t|avoid|without|stop|no|ban|block|forbid|instead\s+of|rather\s+than)\b/i;

const NATIVE_VISION_MARKER = "supports vision natively";

export function parseModelRef(ref) {
  if (typeof ref !== "string") return undefined;
  const trimmed = ref.trim();
  const slash = trimmed.indexOf("/");
  if (slash <= 0 || slash === trimmed.length - 1) return undefined;
  const providerID = trimmed.slice(0, slash);
  const rest = trimmed.slice(slash + 1);
  const hash = rest.indexOf("#");
  if (hash === -1) {
    return { providerID, modelID: rest, variant: undefined };
  }
  const modelID = rest.slice(0, hash);
  const variant = rest.slice(hash + 1) || undefined;
  if (!modelID) return undefined;
  return { providerID, modelID, variant };
}

async function findModelInfo(ctx, providerID, modelID) {
  if (!providerID || !modelID) return undefined;
  try {
    const models = await ctx.model?.list?.();
    if (!Array.isArray(models)) return undefined;
    return models.find(
      (m) => m?.providerID === providerID && (m.id === modelID || m.modelID === modelID),
    );
  } catch {
    return undefined;
  }
}

async function modelSupportsImageInput(ctx, providerID, modelID, fallback) {
  const info = await findModelInfo(ctx, providerID, modelID);
  const input = info?.capabilities?.input ?? info?.modalities?.input;
  if (Array.isArray(input)) {
    return input.includes("image");
  }
  return fallback;
}

function isGem12NativeVisionFallback(providerID, modelID) {
  return (
    GEM12_PROVIDERS.has(providerID) &&
    typeof modelID === "string" &&
    /qwen[-_]?4/i.test(modelID)
  );
}

async function isGem12NativeVision(ctx, providerID, modelID) {
  if (!GEM12_PROVIDERS.has(providerID)) return false;
  return modelSupportsImageInput(
    ctx,
    providerID,
    modelID,
    isGem12NativeVisionFallback(providerID, modelID),
  );
}

function isVisionAgent(agentID, agentInfo) {
  if (typeof agentID === "string" && /(?:^|[-_])vision(?:$|[-_])/i.test(agentID)) {
    return true;
  }
  if (typeof agentInfo?.name === "string" && /(?:^|[-_])vision(?:$|[-_])/i.test(agentInfo.name)) {
    return true;
  }
  if (
    typeof agentInfo?.description === "string" &&
    /\b(?:image\s+analysis|for\s+text-only\s+models|vision\s+subagent)\b/i.test(agentInfo.description)
  ) {
    return true;
  }
  return false;
}

function escapeRegExp(str) {
  return str.replace(/[.*+?^${}()|[\]\\]/g, "\\$&");
}

function extractUserTextsFromMessages(messages) {
  if (!Array.isArray(messages)) return [];
  const texts = [];
  for (const msg of messages) {
    if (!msg || msg.role !== "user") continue;
    if (typeof msg.content === "string") {
      if (msg.content.trim()) texts.push(msg.content);
      continue;
    }
    if (Array.isArray(msg.content)) {
      const parts = [];
      for (const part of msg.content) {
        if (part && part.type === "text" && typeof part.text === "string") {
          parts.push(part.text);
        }
      }
      const joined = parts.join("\n").trim();
      if (joined) texts.push(joined);
    }
  }
  return texts;
}

function buildExplicitRequestPatterns({ agentID, providerID, modelID, modelName }) {
  const patterns = [];
  const seen = new Set();

  const addLiteral = (token) => {
    if (typeof token !== "string") return;
    const clean = token.trim();
    if (clean.length < 3) return;
    const key = clean.toLowerCase();
    if (seen.has(key)) return;
    seen.add(key);
    patterns.push(new RegExp(`(?<![a-z0-9_.-])${escapeRegExp(clean)}(?![a-z0-9_.-])`, "gi"));
  };

  if (providerID && modelID) {
    addLiteral(`${providerID}/${modelID}`);
  }
  if (modelID && modelID.length >= 4) {
    addLiteral(modelID);
  }
  if (providerID && !GENERIC_PROVIDERS.has(providerID.toLowerCase())) {
    addLiteral(providerID);
  }

  for (const source of [modelID, modelName]) {
    if (typeof source !== "string") continue;
    for (const match of source.matchAll(MODEL_FAMILY_RE)) {
      addLiteral(match[1]);
    }
  }

  if (typeof agentID === "string" && agentID.length > 0) {
    const escapedAgent = escapeRegExp(agentID);
    if (/(?:^|[-_])vision(?:$|[-_])/i.test(agentID)) {
      patterns.push(new RegExp(`@${escapedAgent}(?![a-z0-9_.-])`, "gi"));
      patterns.push(new RegExp(`\\b${escapedAgent}\\s+(?:sub)?agent\\b`, "gi"));
      patterns.push(
        new RegExp(
          `\\b(?:use|call|run|invoke|delegate\\s+to|ask)\\s+(?:the\\s+)?${escapedAgent}\\b`,
          "gi",
        ),
      );
    } else if (!["explore", "general", "build", "plan"].includes(agentID.toLowerCase())) {
      addLiteral(agentID);
    }
  }

  return patterns;
}

function isNegatedAt(text, index) {
  const windowStart = Math.max(0, index - 60);
  const before = text.slice(windowStart, index);
  const clauseBreak = Math.max(
    before.lastIndexOf("."),
    before.lastIndexOf(";"),
    before.lastIndexOf("!"),
    before.lastIndexOf("?"),
    before.lastIndexOf("\n"),
  );
  const clause = clauseBreak === -1 ? before : before.slice(clauseBreak + 1);
  return NEGATION_RE.test(clause);
}

export function userExplicitlyRequested(state, target) {
  if (!state) return false;
  const messages = state.messages;
  const latestText =
    Array.isArray(messages) && messages.length > 0 ? messages[messages.length - 1] : "";

  if (target.agentID && state.explicitAgents?.has(target.agentID)) {
    const agentRe = new RegExp(`@${escapeRegExp(target.agentID)}(?![a-z0-9_.-])`, "gi");
    let latestIdx = -1;
    let m;
    while ((m = agentRe.exec(latestText)) !== null) {
      latestIdx = m.index;
    }
    if (latestIdx === -1 || !isNegatedAt(latestText, latestIdx)) {
      return true;
    }
    return false;
  }

  if (!Array.isArray(messages) || messages.length === 0) return false;

  const patterns = buildExplicitRequestPatterns(target);
  if (patterns.length === 0) return false;

  for (let i = messages.length - 1; i >= 0; i--) {
    const text = messages[i];
    if (typeof text !== "string" || !text) continue;

    let latestIndex = -1;
    for (const re of patterns) {
      re.lastIndex = 0;
      let match;
      while ((match = re.exec(text)) !== null) {
        if (match.index > latestIndex) {
          latestIndex = match.index;
        }
      }
    }

    if (latestIndex !== -1) {
      return !isNegatedAt(text, latestIndex);
    }
  }

  return false;
}

export function stripSubagentsFromDescription(description, blockedIDs) {
  if (typeof description !== "string" || !blockedIDs || blockedIDs.size === 0) {
    return description;
  }
  const marker = "\n\nAvailable subagents:\n";
  const idx = description.indexOf(marker);
  if (idx === -1) return description;

  const prefix = description.slice(0, idx);
  const body = description.slice(idx + marker.length);
  const lines = body.split("\n");
  const kept = [];
  let skipping = false;

  for (const line of lines) {
    const bullet = line.match(/^- ([^:\s]+):/);
    if (bullet) {
      skipping = blockedIDs.has(bullet[1]);
      if (!skipping) kept.push(line);
    } else if (!skipping) {
      kept.push(line);
    }
  }

  if (kept.length === 0) {
    return prefix;
  }
  return `${prefix}${marker}${kept.join("\n")}`;
}

async function resolveSubagentTarget(ctx, event, parentSession) {
  const input = event.input && typeof event.input === "object" ? event.input : {};
  const agentID =
    typeof input.agent === "string" && input.agent.length > 0 ? input.agent : undefined;

  let existing;
  if (typeof input.sessionID === "string" && input.sessionID.length > 0) {
    try {
      existing = await ctx.session.get({ sessionID: input.sessionID });
    } catch {
      existing = undefined;
    }
  }

  let targetAgent;
  if (agentID) {
    try {
      const agents = await ctx.agent.list();
      if (Array.isArray(agents)) {
        targetAgent = agents.find((a) => a.id === agentID);
      }
    } catch {
      targetAgent = undefined;
    }
  }

  if (typeof input.model === "string" && input.model.includes("/")) {
    const parsed = parseModelRef(input.model);
    if (parsed) {
      return {
        agentID,
        targetAgent,
        providerID: parsed.providerID,
        modelID: parsed.modelID,
      };
    }
  }

  if (targetAgent?.model?.providerID && (!existing || existing.agent !== agentID)) {
    return {
      agentID,
      targetAgent,
      providerID: targetAgent.model.providerID,
      modelID: targetAgent.model.id,
    };
  }

  if (existing?.model?.providerID) {
    return {
      agentID,
      targetAgent,
      providerID: existing.model.providerID,
      modelID: existing.model.id,
    };
  }

  if (parentSession?.model?.providerID) {
    return {
      agentID,
      targetAgent,
      providerID: parentSession.model.providerID,
      modelID: parentSession.model.id,
    };
  }

  return {
    agentID,
    targetAgent,
    providerID: undefined,
    modelID: undefined,
  };
}

function formatModelRef(providerID, modelID) {
  if (providerID && modelID) return `${providerID}/${modelID}`;
  return providerID || modelID || "unknown";
}

export default {
  id: "gem12-native-vision",

  async setup(ctx) {
    /** @type {Map<string, { messages: string[], explicitAgents: Set<string> }>} */
    const sessionUserTurns = new Map();
    const ac = new AbortController();

    const getOrCreateState = (sessionID) => {
      let state = sessionUserTurns.get(sessionID);
      if (!state) {
        state = { messages: [], explicitAgents: new Set() };
        sessionUserTurns.set(sessionID, state);
      }
      return state;
    };

    const promptReg = await ctx.session?.hook?.("prompt", async (event) => {
      if (!event?.sessionID) return;
      const state = getOrCreateState(event.sessionID);
      const text = event.prompt?.text;
      if (typeof text === "string" && text.trim()) {
        state.messages.push(text);
      }
      state.explicitAgents.clear();
      if (Array.isArray(event.prompt?.agents)) {
        for (const a of event.prompt.agents) {
          const id = typeof a === "string" ? a : a?.id ?? a?.name;
          if (typeof id === "string" && id.length > 0) {
            state.explicitAgents.add(id);
          }
        }
      }
    });

    const handleContextHook = async (event, captureMessages) => {
      if (!event) return;

      if (captureMessages && event.sessionID && Array.isArray(event.messages)) {
        const extracted = extractUserTextsFromMessages(event.messages);
        if (extracted.length > 0) {
          const state = getOrCreateState(event.sessionID);
          state.messages = extracted;
        }
      }

      const activeProviderID = event.model?.providerID;
      const activeModelID = event.model?.id;
      if (!(await isGem12NativeVision(ctx, activeProviderID, activeModelID))) return;

      if (event.tools?.subagent && typeof event.tools.subagent.description === "string") {
        const blockedAgentIDs = new Set();
        try {
          const agents = await ctx.agent?.list?.();
          if (Array.isArray(agents)) {
            for (const agent of agents) {
              if (!agent || agent.mode === "primary" || agent.hidden) continue;
              if (isVisionAgent(agent.id, agent)) {
                blockedAgentIDs.add(agent.id);
              }
            }
          }
        } catch {
          // Skip stripping if agent listing fails.
        }

        if (blockedAgentIDs.size > 0) {
          event.tools.subagent.description = stripSubagentsFromDescription(
            event.tools.subagent.description,
            blockedAgentIDs,
          );
        }
      }

      if (Array.isArray(event.system) && event.system.length > 0) {
        const alreadyPresent = event.system.some(
          (entry) => typeof entry?.text === "string" && entry.text.includes(NATIVE_VISION_MARKER),
        );
        if (!alreadyPresent && typeof event.system[0]?.text === "string") {
          const ref = formatModelRef(activeProviderID, activeModelID);
          const note =
            `Native vision: Your current model (${ref}) ${NATIVE_VISION_MARKER}. ` +
            "Inspect images, screenshots, and diagrams directly with the `read` tool. " +
            "Do NOT invoke the `vision` subagent or any other vision model (such as DeepSeek) " +
            "unless the user explicitly asks you to use that specific model.";
          event.system[0] = {
            ...event.system[0],
            text: `${event.system[0].text}\n\n${note}`,
          };
        }
      }
    };

    const contextReg = await ctx.session?.hook?.("context", (ev) => handleContextHook(ev, true));
    const compactionReg = await ctx.session?.hook?.("compaction", (ev) =>
      handleContextHook(ev, false),
    );
    const generateReg = await ctx.session?.hook?.("generate", (ev) => handleContextHook(ev, false));

    const permReg = await ctx.permission?.hook?.("evaluate", async (event) => {
      if (!event || event.action !== "subagent" || event.effect === "deny") return;
      if (!Array.isArray(event.resources) || event.resources.length === 0) return;

      let parent;
      try {
        parent = await ctx.session.get({ sessionID: event.sessionID });
      } catch {
        parent = undefined;
      }
      const parentProviderID = parent?.model?.providerID;
      const parentModelID = parent?.model?.id;
      if (!(await isGem12NativeVision(ctx, parentProviderID, parentModelID))) return;

      let agents;
      try {
        agents = await ctx.agent.list();
      } catch {
        agents = [];
      }

      for (const resource of event.resources) {
        const targetAgent = Array.isArray(agents)
          ? agents.find((a) => a.id === resource)
          : undefined;
        const targetProviderID = targetAgent?.model?.providerID;
        const targetModelID = targetAgent?.model?.id;
        const isOtherProvider = Boolean(targetProviderID && targetProviderID !== parentProviderID);
        const visionTarget =
          (isVisionAgent(resource, targetAgent) && targetProviderID !== parentProviderID) ||
          (isOtherProvider &&
            (await modelSupportsImageInput(ctx, targetProviderID, targetModelID, true)));

        if (!visionTarget) continue;

        const info = await findModelInfo(ctx, targetProviderID, targetModelID);
        const explicit = userExplicitlyRequested(sessionUserTurns.get(event.sessionID), {
          agentID: resource,
          providerID: targetProviderID,
          modelID: targetModelID,
          modelName: info?.name,
        });
        if (!explicit) {
          event.effect = "deny";
          event.message =
            `Blocked: ${formatModelRef(parentProviderID, parentModelID)} supports vision natively ` +
            `and must not delegate to "${resource}" (${formatModelRef(targetProviderID, targetModelID)}) ` +
            "unless the user explicitly asks for that model. Inspect images directly with the read tool.";
          return;
        }
      }
    });

    const beforeReg = await ctx.tool.hook("execute.before", async (event) => {
      if (!event || event.tool !== "subagent") return;

      let parent;
      try {
        parent = await ctx.session.get({ sessionID: event.sessionID });
      } catch {
        parent = undefined;
      }
      const parentProviderID = parent?.model?.providerID;
      const parentModelID = parent?.model?.id;
      if (!(await isGem12NativeVision(ctx, parentProviderID, parentModelID))) return;

      const target = await resolveSubagentTarget(ctx, event, parent);
      const isOtherProvider = Boolean(target.providerID && target.providerID !== parentProviderID);
      const targetIsVisionAgent =
        isVisionAgent(target.agentID, target.targetAgent) && target.providerID !== parentProviderID;
      const targetIsOtherVisionModel =
        isOtherProvider &&
        (await modelSupportsImageInput(ctx, target.providerID, target.modelID, true));

      if (!targetIsVisionAgent && !targetIsOtherVisionModel) return;

      const info = await findModelInfo(ctx, target.providerID, target.modelID);
      const explicit = userExplicitlyRequested(sessionUserTurns.get(event.sessionID), {
        agentID: target.agentID,
        providerID: target.providerID,
        modelID: target.modelID,
        modelName: info?.name,
      });
      if (!explicit) {
        const targetLabel = target.agentID
          ? `agent "${target.agentID}" (${formatModelRef(target.providerID, target.modelID)})`
          : formatModelRef(target.providerID, target.modelID);
        throw new Error(
          `Blocked: ${formatModelRef(parentProviderID, parentModelID)} supports vision natively ` +
            `and must not use another vision model (${targetLabel}) unless the user explicitly asks for it. ` +
            "Inspect images directly with the read tool instead.",
        );
      }
    });

    if (ctx.event?.subscribe) {
      (async () => {
        try {
          for await (const ev of ctx.event.subscribe({ signal: ac.signal })) {
            if (ac.signal.aborted) break;
            if (ev?.type === "session.deleted") {
              const sid = ev.properties?.info?.id ?? ev.properties?.sessionID;
              if (typeof sid === "string") sessionUserTurns.delete(sid);
            }
          }
        } catch {
          // Subscription closed or aborted during shutdown/cleanup.
        }
      })();
    }

    return async () => {
      ac.abort();
      sessionUserTurns.clear();
      await promptReg?.dispose?.();
      await contextReg?.dispose?.();
      await compactionReg?.dispose?.();
      await generateReg?.dispose?.();
      await permReg?.dispose?.();
      await beforeReg?.dispose?.();
    };
  },
};
