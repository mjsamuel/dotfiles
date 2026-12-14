import assert from "node:assert/strict";
import { setImmediate } from "node:timers/promises";
import { test } from "node:test";
import type { UserMessage } from "@earendil-works/pi-ai";
import type { ExtensionAPI, ExtensionCommandContext, SessionEntry } from "@earendil-works/pi-coding-agent";
import tangent from "../extensions/user/tangent.ts";

function setup() {
  const handlers = new Map<string, Function>();
  const labels = new Map<string, string>();
  const sent: string[] = [];
  const notifications: string[] = [];
  const branch: SessionEntry[] = [];
  let idle = true;
  let available = true;
  let resolve!: (value: unknown) => void;
  let signal: AbortSignal | undefined;
  let command!: (args: string, ctx: ExtensionCommandContext) => Promise<void>;
  tangent({
    on: (event: string, handler: Function) => handlers.set(event, handler),
    registerCommand: (name: string, options: { handler: typeof command }) => {
      assert.equal(name, "tangent");
      command = options.handler;
    },
    sendUserMessage: (prompt: string) => sent.push(prompt),
    setLabel: (id: string, label: string) => labels.set(id, label),
  } as unknown as ExtensionAPI);
  const ctx = {
    isIdle: () => idle,
    ui: { notify: (message: string) => notifications.push(message) },
    sessionManager: {
      getSessionId: () => "session",
      getBranch: () => branch,
      getLabel: (id: string) => labels.get(id),
    },
    modelRegistry: {
      getAvailable: () => available ? [{ provider: "anthropic", id: "claude-haiku-4-5", name: "Claude Haiku 4.5" }] : [],
      streamSimple: (_model: unknown, _context: unknown, options: { signal: AbortSignal }) => {
        signal = options.signal;
        return { result: () => new Promise((done) => { resolve = done; }) };
      },
    },
  } as unknown as ExtensionCommandContext;
  const emit = (event: string, data = {}) => handlers.get(event)!(data, ctx);
  return {
    labels, sent, notifications, emit,
    get signal() { return signal; },
    busy: () => { idle = false; },
    noModel: () => { available = false; },
    command: (args: string) => command(args, ctx),
    persistUser: (id: string, text: string) => {
      const message: UserMessage = { role: "user", content: [{ type: "text", text }], timestamp: 0 };
      emit("message_end", { message });
      branch.push({ type: "message", id, parentId: branch.at(-1)?.id ?? null, timestamp: "", message });
    },
    finishTitle: async (text: string) => {
      resolve({ content: [{ type: "text", text }], stopReason: "stop" });
      await setImmediate();
    },
  };
}

const prompt = "Why do we cache the search results?";

test("sends the message immediately and labels its exact persisted tree entry", async () => {
  const state = setup();
  state.persistUser("earlier", prompt);
  await state.command(`  ${prompt}  `);
  assert.deepEqual(state.sent, [prompt]);
  assert.equal(state.signal, undefined);
  state.persistUser("tangent", prompt);
  state.emit("message_start");
  assert.equal(state.labels.get("tangent"), `tangent: ${prompt}`);
  await state.finishTitle("Tangent: Search Result Caching");
  assert.deepEqual([...state.labels], [["tangent", "tangent: Search Result Caching"]]);
});

test("keeps a fallback label when no naming model is available or no assistant starts", async () => {
  const state = setup();
  state.noModel();
  await state.command(prompt);
  state.persistUser("tangent", prompt);
  state.emit("agent_settled");
  await setImmediate();
  assert.equal(state.labels.get("tangent"), `tangent: ${prompt}`);
});

test("does not overwrite a manually edited label", async () => {
  const state = setup();
  await state.command(prompt);
  state.persistUser("tangent", prompt);
  state.emit("message_start");
  state.labels.set("tangent", "Manual");
  await state.finishTitle("Search Result Caching");
  assert.equal(state.labels.get("tangent"), "Manual");
});

test("cancels naming on session shutdown", async () => {
  const state = setup();
  await state.command(prompt);
  state.persistUser("tangent", prompt);
  state.emit("message_start");
  state.emit("session_shutdown");
  assert.equal(state.signal?.aborted, true);
  await state.finishTitle("Search Result Caching");
  assert.equal(state.labels.get("tangent"), `tangent: ${prompt}`);
});

test("rejects empty or busy submissions without sending a message", async () => {
  const state = setup();
  await state.command(" ");
  state.busy();
  await state.command(prompt);
  assert.deepEqual(state.sent, []);
  assert.match(state.notifications[0], /Usage/);
  assert.match(state.notifications[1], /Wait/);
});
