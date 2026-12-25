import test from "node:test";
import assert from "node:assert/strict";
import { spawn } from "node:child_process";
import { mkdtemp, chmod, rm, stat, symlink, mkdir, realpath } from "node:fs/promises";
import net from "node:net";
import os from "node:os";
import path from "node:path";
import extension from "./extension.js";

const cli = new URL("./shh-pi-bridge", import.meta.url);
const tempRoot = await realpath(os.tmpdir());
const pause = (ms = 200) => new Promise((resolve) => setTimeout(resolve, ms));
function run(args, env) {
  return new Promise((resolve) => {
    const child = spawn(process.execPath, [cli.pathname, ...args], { env });
    let stdout = "";
    child.stdout.on("data", (part) => stdout += part);
    child.on("close", (code) => resolve({ code, stdout: stdout.trim() }));
  });
}

async function createExtension(t, runtimeRoot = undefined, autoLink = true) {
  const runtime = await mkdtemp(path.join(tempRoot, "shh-pi-test-"));
  await chmod(runtime, 0o700);
  const root = runtimeRoot === undefined ? runtime : runtimeRoot;
  const priorRuntime = process.env.XDG_RUNTIME_DIR;
  const priorHome = process.env.HOME;
  if (root === null) process.env.HOME = runtime;
  if (root === null) delete process.env.XDG_RUNTIME_DIR;
  else process.env.XDG_RUNTIME_DIR = root;
  const env = { ...process.env };
  if (root !== null) env.XDG_RUNTIME_DIR = root;
  else delete env.XDG_RUNTIME_DIR;
  const commands = {};
  const tools = {};
  const events = {};
  const notifications = [];
  let activeTools = [];
  const pi = {
    registerCommand: (name, spec) => commands[name] = spec,
    registerTool: (spec) => tools[spec.name] = spec,
    on: (name, handler) => events[name] = handler,
    getActiveTools: () => activeTools,
    setActiveTools: (names) => activeTools = names,
  };
  extension(pi);
  const sessionManager = { getSessionFile: () => undefined };
  events.session_start({}, { sessionManager });
  if (autoLink) {
    await commands["shh-link"].handler("", { sessionManager, ui: { notify: (message) => notifications.push(message) } });
  }
  t.after(async () => {
    events.session_shutdown();
    if (priorRuntime === undefined) delete process.env.XDG_RUNTIME_DIR;
    else process.env.XDG_RUNTIME_DIR = priorRuntime;
    if (priorHome === undefined) delete process.env.HOME;
    else process.env.HOME = priorHome;
    await rm(runtime, { recursive: true, force: true });
  });
  return { env, tools, events, commands, notifications, sessionManager, activeTools: () => activeTools, instance: notifications[0]?.split(" ")[0], runtime };
}

test("single-choice bridge validates requests and the first answer wins", async (t) => {
  const { env, tools, instance, runtime } = await createExtension(t);
  let terminalChoice;
  const terminal = new Promise((resolve) => terminalChoice = resolve);
  const executing = tools.shh_ask.execute("call", { question: "Choose", options: ["A", "B"] }, new AbortController().signal, () => {}, { ui: { select: () => terminal } });
  await pause();
  const directory = path.join(runtime, "shh-pi");
  const socket = path.join(directory, `${instance}.sock`);
  assert.equal((await stat(directory)).mode & 0o777, 0o700);
  assert.equal((await stat(socket)).mode & 0o777, 0o600);
  const status = await run(["status", instance], env);
  assert.equal(status.code, 0);
  const body = JSON.parse(status.stdout);
  assert.equal(body.v, 1);
  assert.equal(body.request.question, "Choose");
  const wrongRequest = await run(["answer", instance, "x".repeat(16), "0"], env);
  assert.equal(JSON.parse(wrongRequest.stdout).result, "stale");
  const invalidIndex = await run(["answer", instance, body.request.id, "3"], env);
  assert.equal(JSON.parse(invalidIndex.stdout).result, "invalid");
  const answer = await run(["answer", instance, body.request.id, "1"], env);
  assert.deepEqual(JSON.parse(answer.stdout), { v: 1, result: "accepted" });
  terminalChoice("1. A");
  const result = await executing;
  assert.equal(result.details.selectedIndex, 1);
  assert.equal((await run(["answer", instance, body.request.id, "0"], env)).code, 0);
  assert.equal(JSON.parse((await run(["answer", instance, body.request.id, "0"], env)).stdout).result, "stale");
});

test("persistent sessions deactivate the tool and refuse linking", async (t) => {
  const { events, commands, notifications, activeTools, tools } = await createExtension(t, undefined, false);
  assert.equal(tools.shh_ask.defaultActive, false);
  activeTools().push("shh_ask", "other");
  const sessionManager = { getSessionFile: () => "/sessions/persistent.jsonl" };
  events.session_start({}, { sessionManager });
  assert.deepEqual(activeTools(), ["other"]);
  await assert.rejects(() => tools.shh_ask.execute(
    "call", { question: "Secret", options: ["A", "B"] }, undefined, () => {},
    { sessionManager, ui: { select: async () => "1. A" } },
  ), /in-memory.*--no-session/);
  await commands["shh-link"].handler("", {
    sessionManager, ui: { notify: (message) => notifications.push(message) },
  });
  assert.match(notifications[0], /--no-session/);
});

test("question selector keeps the question out of its first-line title", async (t) => {
  const { tools } = await createExtension(t);
  let title;
  await tools.shh_ask.execute(
    "call", { question: "Private question", options: ["A", "B"] }, undefined, () => {},
    { ui: { select: async (value, labels) => { title = value; return labels[0]; } } },
  );
  assert.equal(title, "Shh question\nPrivate question");
});

test("tool call works when Pi omits the abort signal", async (t) => {
  const { tools } = await createExtension(t);
  const result = await tools.shh_ask.execute(
    "call", { question: "Choose", options: ["A", "B"] }, undefined, () => {},
    { ui: { select: async (_question, options) => options[0] } },
  );
  assert.equal(result.details.selectedIndex, 0);
});

test("parallel tool calls reserve only one pending question", async (t) => {
  const { tools } = await createExtension(t);
  assert.equal(tools.shh_ask.executionMode, "sequential");
  let terminalChoice;
  const terminal = new Promise((resolve) => terminalChoice = resolve);
  const first = tools.shh_ask.execute(
    "first", { question: "First", options: ["A", "B"] },
    new AbortController().signal, () => {}, { ui: { select: () => terminal } },
  );
  await assert.rejects(() => tools.shh_ask.execute(
    "second", { question: "Second", options: ["C", "D"] },
    new AbortController().signal, () => {}, { ui: { select: async () => "1. C" } },
  ), /unavailable/);
  terminalChoice("2. B");
  assert.equal((await first).details.selectedIndex, 1);
});

test("shutdown during bridge startup closes the listener", async (t) => {
  const { commands, events, notifications, runtime } = await createExtension(t, null, false);
  const linking = commands["shh-link"].handler(
    "", { ui: { notify: (message) => notifications.push(message) } },
  );
  events.session_shutdown();
  await linking;
  const instance = notifications[0].split(" ")[0];
  await assert.rejects(() => stat(path.join(runtime, ".local", "state", "shh-pi", `${instance}.sock`)));
});

test("terminal selection wins exactly once against a pending phone request", async (t) => {
  const { env, tools, instance } = await createExtension(t);
  let terminalChoice;
  const terminal = new Promise((resolve) => terminalChoice = resolve);
  const running = tools.shh_ask.execute("call", { question: "Choose", options: ["A", "B"] }, new AbortController().signal, () => {}, { ui: { select: () => terminal } });
  await pause();
  const request = JSON.parse((await run(["status", instance], env)).stdout).request;
  terminalChoice("2. B");
  const result = await running;
  assert.equal(result.details.selectedIndex, 1);
  const latePhoneAnswer = await run(["answer", instance, request.id, "0"], env);
  assert.equal(JSON.parse(latePhoneAnswer.stdout).result, "stale");
});

test("duplicate option labels preserve the selected terminal index", async (t) => {
  const { tools } = await createExtension(t);
  let labels;
  const result = await tools.shh_ask.execute(
    "call",
    { question: "Choose", options: ["Same", "Same"] },
    new AbortController().signal,
    () => {},
    { ui: { select: async (_question, choices) => { labels = choices; return choices[1]; } } },
  );
  assert.deepEqual(labels, ["1. Same", "2. Same"]);
  assert.equal(result.details.selectedIndex, 1);
});

test("failed bridge startup can retry after fixing the runtime directory", async (t) => {
  const { commands, notifications, runtime } = await createExtension(t, undefined, false);
  await chmod(runtime, 0o777);
  const link = () => commands["shh-link"].handler(
    "", { ui: { notify: (message) => notifications.push(message) } },
  );
  await link();
  assert.match(notifications[0], /bridge unavailable/);
  const expectedInstance = notifications[0].split(" ")[0];
  await chmod(runtime, 0o700);
  await link();
  assert.equal(notifications[1], expectedInstance);
  assert.equal(
    (await stat(path.join(runtime, "shh-pi", `${expectedInstance}.sock`))).mode & 0o777,
    0o600,
  );
});

test("question text is stripped of terminal controls while preserving OSC hyperlink labels", async (t) => {
  const { tools } = await createExtension(t);
  let receivedQuestion;
  let receivedOptions;
  const result = await tools.shh_ask.execute(
    "call",
    { question: "\u001b[31mChoose\u001b[0m \u001b]8;;https://example.test\u001b\\linked label\u001b]8;;\u001b\\\u001b]0;hidden title\u0007", options: ["\u001b[2JFirst", "Second\u0007"] },
    new AbortController().signal,
    () => {},
    { ui: { select: async (question, options) => {
      receivedQuestion = question;
      receivedOptions = options;
      return options[0];
    } } },
  );
  assert.equal(receivedQuestion, "Shh question\nChoose linked label");
  assert.deepEqual(receivedOptions, ["1. First", "2. Second"]);
  assert.equal(result.content[0].text, "First");
});

test("unsafe runtime roots do not prevent terminal selection", async (t) => {
  const runtime = await mkdtemp(path.join(tempRoot, "shh-pi-root-"));
  await chmod(runtime, 0o700);
  t.after(() => rm(runtime, { recursive: true, force: true }));
  const link = path.join(runtime, "linked-runtime");
  await symlink(runtime, link);
  const { tools, instance } = await createExtension(t, link);
  let selectedLabels;
  const result = await tools.shh_ask.execute(
    "call",
    { question: "Terminal fallback", options: ["Continue", "Cancel"] },
    new AbortController().signal,
    () => {},
    { ui: { select: async (_question, labels) => { selectedLabels = labels; return labels[0]; } } },
  );
  assert.equal(result.details.selectedIndex, 0);
  assert.deepEqual(selectedLabels, ["1. Continue", "2. Cancel"]);
  assert.equal((await run(["status", instance], { ...process.env, XDG_RUNTIME_DIR: link })).code, 1);
  try {
    const foreignRoot = await stat("/var/root");
    if (foreignRoot.uid !== process.getuid()) {
      assert.equal(
        (await run(["status", instance], { ...process.env, XDG_RUNTIME_DIR: "/var/root" })).code,
        1,
      );
    }
  } catch (error) {
    if (error.code !== "ENOENT") throw error;
  }
});

test("runtime roots reject intermediate symlinks", async (t) => {
  const parent = await mkdtemp(path.join(tempRoot, "shh-pi-parent-"));
  await chmod(parent, 0o700);
  const target = path.join(parent, "real");
  await mkdir(target, { mode: 0o700 });
  const runtime = path.join(target, "runtime");
  await mkdir(runtime, { mode: 0o700 });
  const alias = path.join(parent, "alias");
  await symlink(target, alias);
  const { tools, notifications, instance } = await createExtension(t, path.join(alias, "runtime"));
  const result = await tools.shh_ask.execute(
    "call", { question: "Fallback", options: ["Continue", "Stop"] },
    new AbortController().signal, () => {},
    { ui: { select: async (_question, labels) => labels[0] } },
  );
  assert.equal(result.details.selectedIndex, 0);
  assert.match(notifications[0], /bridge unavailable/);
  await assert.rejects(() => stat(path.join(runtime, "shh-pi")));
  await assert.rejects(() => stat(path.join(runtime, "shh-pi", `${instance}.sock`)));
  await rm(parent, { recursive: true, force: true });
});

test("runtime roots reject symlinks hidden by dot-dot segments", async (t) => {
  const parent = await mkdtemp(path.join(tempRoot, "p-"));
  t.after(() => rm(parent, { recursive: true, force: true }));
  await chmod(parent, 0o700);
  const safeRuntime = path.join(parent, "r");
  await mkdir(safeRuntime, { mode: 0o700 });
  const sockDir = path.join(safeRuntime, "shh-pi");
  await mkdir(sockDir, { mode: 0o700 });
  const instance = "cccccccccccccccc";
  const socketPathname = path.join(sockDir, `${instance}.sock`);
  const server = net.createServer((socket) => {
    socket.once("data", () => {
      socket.end(JSON.stringify({ v: 1, instance, request: null }) + "\n");
    });
  });
  t.after(() => new Promise((resolve) => {
    server.closeAllConnections?.();
    server.close(() => resolve());
  }));
  await new Promise((resolve) => server.listen(socketPathname, resolve));
  await chmod(socketPathname, 0o600);

  const direct = await run(["status", instance], {
    ...process.env,
    XDG_RUNTIME_DIR: safeRuntime,
  });
  assert.equal(direct.code, 0);
  assert.equal(JSON.parse(direct.stdout).request, null);

  const sibling = path.join(parent, "s");
  await mkdir(sibling, { mode: 0o700 });
  const alias = path.join(parent, "a");
  await symlink(sibling, alias);

  const disguised = `${alias}${path.sep}..${path.sep}r`;
  const { code, stdout } = await run(["status", instance], {
    ...process.env,
    XDG_RUNTIME_DIR: disguised,
  });
  assert.equal(code, 1);
  assert.equal(stdout, "");
});

test("unsafe fallback parents are rejected before creating state directories", async (t) => {
  const { commands, notifications, runtime } = await createExtension(t, null, false);
  const local = path.join(runtime, ".local");
  await mkdir(local, { mode: 0o700 });
  await chmod(local, 0o777);
  await commands["shh-link"].handler(
    "", { ui: { notify: (message) => notifications.push(message) } },
  );
  assert.match(notifications[0], /bridge unavailable/);
  await assert.rejects(() => stat(path.join(local, "state")));
});

test("CLI decodes a multibyte character split across socket reads", async (t) => {
  const runtime = await mkdtemp(path.join(tempRoot, "shh-pi-utf8-"));
  await chmod(runtime, 0o700);
  const directory = path.join(runtime, "shh-pi");
  await mkdir(directory, { mode: 0o700 });
  const instance = "i".repeat(16);
  const pathname = path.join(directory, `${instance}.sock`);
  const server = net.createServer((socket) => {
    socket.on("data", () => {
      const response = Buffer.from(JSON.stringify({
        v: 1,
        instance,
        request: { id: "r".repeat(16), question: "café", options: ["A", "B"] },
      }) + "\n");
      const split = response.indexOf(Buffer.from("é")) + 1;
      socket.write(response.subarray(0, split));
      setTimeout(() => socket.end(response.subarray(split)), 10);
    });
  });
  await new Promise((resolve) => server.listen(pathname, resolve));
  await chmod(pathname, 0o600);
  t.after(async () => {
    server.close();
    await rm(runtime, { recursive: true, force: true });
  });
  const response = await run(["status", instance], { ...process.env, XDG_RUNTIME_DIR: runtime });
  assert.equal(response.code, 0);
  assert.equal(JSON.parse(response.stdout).request.question, "café");
});

test("invalid identifiers, indices, and oversized inputs are rejected", async (t) => {
  const { env, tools, instance } = await createExtension(t);
  assert.equal((await run(["status", "bad;id"], env)).code, 1);
  assert.equal((await run(["status", `${instance}\n`], env)).code, 1);
  assert.equal((await run(["status", `${instance}\r\n`], env)).code, 1);
  assert.equal((await run(["answer", instance, `${"x".repeat(16)}\n`, "1"], env)).code, 1);
  assert.equal((await run(["answer", instance, "x".repeat(16), "1;id"], env)).code, 1);
  await assert.rejects(() => tools.shh_ask.execute("call", { question: "q".repeat(1_001), options: ["A", "B"] }, new AbortController().signal, () => {}, { ui: { select: async () => "A" } }));
  await assert.rejects(() => tools.shh_ask.execute("call", { question: "Q", options: ["A", "B".repeat(201)] }, new AbortController().signal, () => {}, { ui: { select: async () => "A" } }));
});

test("session shutdown cancels and removes its pending request", async (t) => {
  const { tools, instance, events, runtime } = await createExtension(t);
  let terminalChoice;
  const terminal = new Promise((resolve) => terminalChoice = resolve);
  const running = tools.shh_ask.execute("call", { question: "Choose", options: ["A", "B"] }, new AbortController().signal, () => {}, { ui: { select: () => terminal } });
  await pause();
  events.session_shutdown();
  const result = await running;
  assert.equal(result.details.selectedIndex, undefined);
  await assert.rejects(() => stat(path.join(runtime, "shh-pi", `${instance}.sock`)));
  terminalChoice(undefined);
});

test("abort cancels the pending request", async (t) => {
  const { env, tools, instance } = await createExtension(t);
  const controller = new AbortController();
  const running = tools.shh_ask.execute("call", { question: "Choose", options: ["A", "B"] }, controller.signal, () => {}, { ui: { select: () => new Promise(() => {}) } });
  await pause();
  const before = JSON.parse((await run(["status", instance], env)).stdout);
  controller.abort();
  await running;
  const after = JSON.parse((await run(["status", instance], env)).stdout);
  assert.notEqual(before.request, null);
  assert.equal(after.request, null);
});
