import crypto from "node:crypto";
import fs from "node:fs";
import net from "node:net";
import { socketPath, verifySocket } from "./runtime-path.js";

const MAX_MESSAGE = 16_384;
const MAX_QUESTION = 1_000;
const MAX_OPTION = 200;

function plainText(value) {
  return value
    .replace(/\x1B(?:\[[0-?]*[ -/]*[@-~]|\][\s\S]*?(?:\x07|\x1B\\)|[PX^_][^\x1B]*\x1B\\)/g, "")
    .replace(/[\u0000-\u001f\u007f-\u009f]/g, "");
}

function isValidID(value) {
  return typeof value === "string" && value.length >= 16 && value.length <= 64
    && [...value].every((character) => {
      const code = character.charCodeAt(0);
      return (code >= 65 && code <= 90) || (code >= 97 && code <= 122)
        || (code >= 48 && code <= 57) || code === 95 || code === 45;
    });
}

async function listen(pathname, onMessage, onError) {
  try {
    verifySocket(pathname);
    fs.unlinkSync(pathname);
  } catch (error) {
    if (error.code !== "ENOENT") throw error;
  }

  const server = net.createServer((socket) => {
    const chunks = [];
    let byteCount = 0;
    socket.setTimeout(2_000, () => socket.destroy());
    socket.on("error", () => {});
    socket.on("data", (chunk) => {
      byteCount += chunk.length;
      if (byteCount > MAX_MESSAGE) return socket.destroy();
      chunks.push(chunk);
      const buffer = Buffer.concat(chunks, byteCount);
      const newline = buffer.indexOf(10);
      if (newline < 0) return;
      try {
        const message = JSON.parse(buffer.subarray(0, newline).toString("utf8"));
        socket.end(`${JSON.stringify(onMessage(message))}\n`);
      } catch {
        socket.end('{"v":1,"result":"invalid"}\n');
      }
    });
  });

  await new Promise((resolve, reject) => {
    const fail = (error) => reject(error);
    server.once("error", fail);
    server.listen(pathname, () => {
      server.removeListener("error", fail);
      try {
        fs.chmodSync(pathname, 0o600);
      } catch (error) {
        server.close();
        try { fs.unlinkSync(pathname); } catch {}
        reject(error);
        return;
      }
      server.on("error", onError);
      resolve();
    });
  });
  return server;
}

export default function (pi) {
  const instance = crypto.randomBytes(18).toString("base64url");
  let pending = null;
  let reservation = null;
  let bridge = null;
  let bridgeStart = null;
  let lifecycleGeneration = 0;
  let closed = false;

  function finish(id, result) {
    if (!pending || pending.id !== id) return false;
    const item = pending;
    pending = null;
    clearTimeout(item.timer);
    item.uiController.abort();
    item.resolve(result);
    return true;
  }

  async function startBridge() {
    if (closed) return false;
    if (bridge) return true;
    if (bridgeStart) return bridgeStart;
    const generation = lifecycleGeneration;
    bridgeStart = Promise.resolve().then(async () => {
      try {
        const pathname = socketPath(instance, { createDirectory: true });
        const server = await listen(pathname, (message) => {
          if (closed || message?.v !== 1 || message?.instance !== instance) {
            return { v: 1, result: "invalid" };
          }
          if (message.op === "status") {
            return {
              v: 1,
              instance,
              request: pending
                ? { id: pending.id, question: pending.question, options: pending.options }
                : null,
            };
          }
          if (
            message.op !== "answer" || !isValidID(message.request)
            || !Number.isInteger(message.index)
          ) return { v: 1, result: "invalid" };
          if (!pending || pending.id !== message.request) return { v: 1, result: "stale" };
          if (message.index < 0 || message.index >= pending.options.length) {
            return { v: 1, result: "invalid" };
          }
          finish(message.request, { index: message.index, source: "phone" });
          return { v: 1, result: "accepted" };
        }, () => {
          bridge = null;
        });
        if (closed || generation !== lifecycleGeneration) {
          server.close();
          try { fs.unlinkSync(pathname); } catch {}
          return false;
        }
        bridge = { server, pathname };
        return true;
      } catch {
        bridge = null;
        return false;
      } finally {
        bridgeStart = null;
      }
    });
    return bridgeStart;
  }

  function stopBridge() {
    closed = true;
    lifecycleGeneration += 1;
    if (pending) finish(pending.id, { cancelled: true });
    if (reservation) reservation.cancelled = true;
    if (bridge) {
      bridge.server.close();
      try { fs.unlinkSync(bridge.pathname); } catch {}
      bridge = null;
    }
  }

  pi.on("session_start", (_event, ctx) => {
    lifecycleGeneration += 1;
    closed = false;
    const activeTools = pi.getActiveTools();
    const tools = activeTools.filter((name) => name !== "shh_ask");
    if (ctx.sessionManager?.getSessionFile() === undefined) tools.push("shh_ask");
    pi.setActiveTools(tools);
  });
  pi.on("session_shutdown", stopBridge);
  pi.registerCommand("shh-link", {
    description: "Show this Pi instance's Shh link ID",
    handler: async (_args, ctx) => {
      if (ctx.sessionManager?.getSessionFile() !== undefined) {
        ctx.ui.notify("Shh Pi questions require an in-memory session. Restart Pi with --no-session.", "warning");
        return;
      }
      const available = await startBridge();
      ctx.ui.notify(
        available ? instance : `${instance} (Shh bridge unavailable; terminal questions still work)`,
        available ? "info" : "warning",
      );
    },
  });
  pi.registerTool({
    name: "shh_ask",
    label: "Ask in Shh",
    description: "Ask the user a single-choice question in Pi and linked Shh clients.",
    parameters: {
      type: "object",
      properties: {
        question: { type: "string", maxLength: MAX_QUESTION },
        options: {
          type: "array",
          items: { type: "string", maxLength: MAX_OPTION },
          minItems: 2,
          maxItems: 4,
        },
      },
      required: ["question", "options"],
      additionalProperties: false,
    },
    defaultActive: false,
    executionMode: "sequential",
    async execute(_callID, params, signal, _onUpdate, ctx) {
      if (ctx.sessionManager?.getSessionFile() !== undefined) {
        throw new Error("Shh questions require an in-memory Pi session; restart with --no-session");
      }
      if (closed || signal?.aborted || pending || reservation) {
        throw new Error("Shh question unavailable");
      }
      if (
        typeof params.question !== "string" || params.question.length > MAX_QUESTION
        || !params.question.trim() || !Array.isArray(params.options)
        || params.options.length < 2 || params.options.length > 4
        || params.options.some((option) => typeof option !== "string" || !option || option.length > MAX_OPTION)
      ) throw new Error("Invalid question");
      const question = plainText(params.question);
      const options = params.options.map(plainText);
      if (!question.trim() || options.some((option) => !option.trim())) {
        throw new Error("Invalid question");
      }
      const slot = { cancelled: false };
      reservation = slot;
      const generation = lifecycleGeneration;
      try {
        await startBridge();
        if (closed || generation !== lifecycleGeneration || signal?.aborted || slot.cancelled) {
          return { content: [{ type: "text", text: "Question cancelled." }], details: {} };
        }
        const id = crypto.randomBytes(18).toString("base64url");
        reservation = null;
        const uiController = new AbortController();
        const answer = new Promise((resolve) => {
          const timer = setTimeout(() => finish(id, { cancelled: true }), 5 * 60_000);
          pending = { id, question, options, resolve, timer, uiController };
        });
        const abort = () => finish(id, { cancelled: true });
        signal?.addEventListener("abort", abort, { once: true });
        try {
        const labels = options.map((option, index) => `${index + 1}. ${option}`);
        const terminal = ctx.ui.select(`Shh question\n${question}`, labels, { signal: uiController.signal }).then((value) => {
          const index = labels.indexOf(value);
          const choice = value === undefined
            ? { cancelled: true }
            : { index, source: "terminal" };
          if (pending?.id === id && index >= 0) finish(id, choice);
          return choice;
        });
        const selected = await Promise.race([answer, terminal]);
        if (selected.cancelled || selected.index === undefined || selected.index < 0) {
          return { content: [{ type: "text", text: "Question cancelled or expired." }], details: {} };
        }
        finish(id, { cancelled: true });
        return {
          content: [{ type: "text", text: options[selected.index] }],
          details: { selectedIndex: selected.index },
        };
        } finally {
          signal?.removeEventListener("abort", abort);
          if (pending?.id === id) finish(id, { cancelled: true });
        }
      } finally {
        if (reservation === slot) reservation = null;
      }
    },
  });
}
