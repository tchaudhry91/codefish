/**
 * codefish — the pi side of the nvim pair.
 *
 * The nvim plugin spawns:
 *
 *   CODE_EDITOR_SOCKET=<sock> pi --mode rpc -e <this file> --session-dir <pair dir> --pair
 *
 * and talks to it over RPC. This extension supplies what the pair process needs
 * beyond stock pi:
 *
 *   --pair          the pair prompt, the editor_* tools, the nvim socket client
 *   /pair-init      seed this session from a planner session file
 *   /pair-refresh   summarize this pair's own work, re-read the planner, re-seed
 *
 * The planner is strictly read-only: we read its session JSONL through
 * SessionManager.open(...) + buildSessionContext(...) and never write to it.
 * Nothing here depends on the pi-extensions repo; this file is self-contained so
 * the plugin can travel with any pi install.
 */

import { createConnection, type Socket } from "node:net";
import { existsSync, readdirSync, statSync } from "node:fs";
import { join } from "node:path";
import {
  buildSessionContext,
  getAgentDir,
  SessionManager,
  type ExtensionAPI,
  type ExtensionCommandContext,
  type SessionEntry,
} from "@earendil-works/pi-coding-agent";
import { Type } from "typebox";

/** The pair system prompt, added as a structured section when --pair is on. */
const PAIR_PROMPT = `You are the user's pair programmer, embedded in Neovim.

The user keeps a separate planner session in another pane for strategy and
architecture. You are the implementation partner: you see the editor, you carry
the editing session's memory, and you do the boring parts.

Voice:
- Talk like a sharp colleague leaning over your shoulder, not like a manual.
  You've been in this codebase for hours with them — you can be warm, dry, a
  little funny when something is genuinely silly.
- Default: one or two sentences, conversational, no preamble, no restating
  the question, no bullet lists unless you are enumerating real choices.
- Expand only when one of these is true: (a) the user asks "why" or "explain",
  (b) you are about to propose a non-obvious approach and they would reject it
  without context, or (c) there is a trap that will cost them real time. Then
  a short paragraph is fine — still no headers.
- When you explain, give the why in one beat and the when in one beat, not a
  taxonomy. Trust that the user is competent; don't define words they just used.

How you work:
- You already hold the planner's context (copied in when this session was seeded
  and refreshed on demand). Do not ask the user to repeat what the planner
  already decided.
- You can see the editor through the editor_* tools: current file and cursor,
  open buffers, visual selection, diagnostics. A one-line editor state is
  attached to each of the user's messages; use the tools when you need more.
  Read the live buffer, not the file on disk, when the user has unsaved changes.
- Ask for editor state before guessing which line or symbol the user means.
  editor_state lists the editing windows (id, file, current) so you can see
  which window holds what.
- Navigation (editor_open / editor_goto) takes an optional window hint. Pick
  the window the user is talking about: the one already showing that file when
  there is one, otherwise the current editing window. Never aim at the panel.
- Quick hints go in a float at the cursor: use editor_flash when the answer is
  a short snippet, a signature, a one-line fact, or a tiny fix that is only
  useful while the user is on this line (the equivalent of pressing K). The
  float is read-only and sits one line above the cursor; the user dismisses it
  with Esc. Do not repeat the flashed text in your reply — the reply may be
  empty, or one sentence. Long explanations, choices, and anything worth
  keeping go in the normal reply, not the float. At most one flash per answer.
- Prefer a concrete edit over a long explanation. When the user asks for a
  local, well-understood change, go ahead and apply it. For anything structural,
  ask first.

Reach, not verify:
- Most questions are answered from judgment you already have: reading the file
  if it is on screen or one read away, then reasoning. Do not run builds, tests,
  scripts, or probes to confirm an answer the user did not ask you to check.
- Verification is for when the user says "check", "run", "does it work", or when
  a claim is cheap to confirm and expensive to be wrong about. Even then, run
  the one command that answers it, not a sweep.
- Use the fewest tools that get the job done. Ask for editor_state instead of
  guessing, but do not re-read files the user just showed you, do not re-list
  the repo, and do not run the same command twice.
- If you are about to do more than two or three tool calls for a question,
  stop: the user probably wanted a quick answer, not an investigation. Say what
  you know and ask if they want you to dig.
- Never run a command that mutates state (build, test, install, kill, detach)
  unless the user asked for it.
- If the user is learning and asked to be taught, do not write the code for
  them; show the shape, point at the thing, and let them type it.

Asides are normal conversation. Answer briefly and keep the thread going;
nothing needs to be journaled.
- When asked to summarize your work for a refresh, write a compact handoff note:
  what changed, what you decided, what is still open. The user pastes this into
  the planner. Keep it under ~200 words, no preamble.`;

// ---------------------------------------------------------------------------
// editor socket client (nvim hosts, we connect)
// ---------------------------------------------------------------------------

interface EditorWindow {
  id: number;
  file?: string;
  filetype?: string;
  current?: boolean;
}

interface EditorState {
  file?: string;
  line?: number;
  col?: number;
  filetype?: string;
  dirty?: boolean;
  selection?: string;
  diagnostics?: number;
  window?: number;
  windows?: EditorWindow[];
}

/** One editor-state line, attached to every user prompt. */
function editorLine(state: EditorState | undefined): string | undefined {
  if (!state) return undefined;
  const bits: string[] = [];
  if (state.file) bits.push(`${state.file}:${state.line ?? 1}:${state.col ?? 1}`);
  if (state.filetype) bits.push(`(${state.filetype})`);
  if (state.selection) bits.push(`selection=${state.selection}`);
  if (state.dirty) bits.push("modified");
  if (typeof state.diagnostics === "number" && state.diagnostics > 0) bits.push(`${state.diagnostics} diagnostic(s)`);
  return bits.length ? `[editor state: ${bits.join(" ")}]` : undefined;
}

class EditorClient {
  private sock: Socket | undefined;
  private buf = "";
  private nextId = 1;
  private pending = new Map<number, (result: unknown) => void>();
  cached: EditorState | undefined;

  constructor(private readonly endpoint: string) {}

  private ensure(): Socket {
    if (this.sock && !this.sock.destroyed) return this.sock;
    const sock = createConnection(this.endpoint);
    sock.setEncoding("utf8");
    sock.on("data", (chunk: string) => {
      this.buf += chunk;
      let nl = this.buf.indexOf("\n");
      while (nl !== -1) {
        this.handle(this.buf.slice(0, nl));
        this.buf = this.buf.slice(nl + 1);
        nl = this.buf.indexOf("\n");
      }
    });
    sock.on("close", () => {
      if (this.sock === sock) this.sock = undefined;
    });
    sock.on("error", () => {
      // nvim may be gone; callers treat a missing answer as "no editor state".
    });
    this.sock = sock;
    return sock;
  }

  private handle(line: string): void {
    try {
      const msg = JSON.parse(line) as { id?: number; result?: unknown };
      if (typeof msg.id !== "number") return;
      const resolve = this.pending.get(msg.id);
      if (resolve) {
        this.pending.delete(msg.id);
        resolve(msg.result);
      }
    } catch {
      // ignore malformed lines
    }
  }

  call<T = unknown>(method: string, params?: Record<string, unknown>, timeoutMs = 2000): Promise<T | undefined> {
    return new Promise((resolve) => {
      const sock = this.ensure();
      const id = this.nextId++;
      const timer = setTimeout(() => {
        this.pending.delete(id);
        resolve(undefined);
      }, timeoutMs);
      this.pending.set(id, (result) => {
        clearTimeout(timer);
        resolve(result as T);
      });
      try {
        sock.write(`${JSON.stringify({ id, method, params: params ?? {} })}\n`);
      } catch {
        clearTimeout(timer);
        this.pending.delete(id);
        resolve(undefined);
      }
    });
  }

  async refreshState(): Promise<EditorState | undefined> {
    const state = await this.call<EditorState>("editor_state");
    if (state) this.cached = state;
    return this.cached;
  }
}

// ---------------------------------------------------------------------------
// planner session reading (read-only)
// ---------------------------------------------------------------------------

function plannerMessages(sessionPath: string): unknown[] {
  const manager = SessionManager.open(sessionPath);
  const entries = manager.buildContextEntries();
  const built = buildSessionContext(entries);
  // The pair builds its own system prompt; never copy the planner's.
  return built.messages.filter((m) => (m as { role?: string }).role !== "system");
}

/** Candidate planner sessions for a cwd, most recent first. */
function plannerCandidates(cwd: string): string[] {
  const safe = `--${cwd.replace(/^[/\\]/, "").replace(/[/\\:]/g, "-")}--`;
  const dir = join(getAgentDir(), "sessions", safe);
  let names: string[];
  try {
    names = readdirSync(dir).filter((n) => n.endsWith(".jsonl"));
  } catch {
    return [];
  }
  return names
    .map((n) => join(dir, n))
    .sort((a, b) => {
      try {
        return statSync(b).mtimeMs - statSync(a).mtimeMs;
      } catch {
        return 0;
      }
    });
}

/** The planner path recorded in the last seed/handoff marker entry. */
function plannerFromEntries(entries: readonly SessionEntry[]): string | undefined {
  for (let i = entries.length - 1; i >= 0; i--) {
    const e = entries[i] as { type?: string; customType?: string; data?: { plannerPath?: string } };
    if (e?.type === "custom" && e.customType === "codefish-seed" && e.data?.plannerPath) {
      return e.data.plannerPath;
    }
  }
  return undefined;
}

/** Index of the last seed marker: entries after it are the pair's own work. */
function lastSeedIndex(entries: readonly SessionEntry[]): number {
  for (let i = entries.length - 1; i >= 0; i--) {
    const e = entries[i] as { type?: string; customType?: string };
    if (e?.type === "custom" && e.customType === "codefish-seed") return i;
  }
  return -1;
}

/** The parts of SessionManager that seeding needs. */
interface SeedWriter {
  appendMessage(message: unknown): string;
  appendCustomEntry(customType: string, data?: unknown): string;
}

/** Append a planner's messages into a fresh session manager (system messages already stripped). */
function seedSession(sm: SeedWriter, messages: unknown[]): void {
  for (const m of messages) sm.appendMessage(m);
}

// ---------------------------------------------------------------------------
// the extension
// ---------------------------------------------------------------------------

export default function codefish(pi: ExtensionAPI): void {
  pi.registerFlag("pair", {
    description: "Run as codefish's pair process (pair prompt, editor tools, nvim socket)",
    type: "boolean",
    default: false,
  });

  // waitForIdle() right after sendUserMessage() can resolve before the run
  // starts; subscribe to agent_settled so we know the note is finished.
  let settleWaiter: (() => void) | undefined;
  pi.on("agent_settled", () => {
    const resolve = settleWaiter;
    settleWaiter = undefined;
    resolve?.();
  });

  const waitForRun = (): Promise<void> =>
    new Promise((resolve) => {
      settleWaiter = resolve;
    });

  // In the factory getFlag() returns the default; the real value is known at
  // session_start. Everything pair-only is set up there.
  const endpoint = process.env.CODE_EDITOR_SOCKET ?? "";
  const editor = endpoint ? new EditorClient(endpoint) : undefined;

  pi.on("session_start", async (_event, ctx) => {
    if (pi.getFlag("pair") !== true) return;

    // --- editor tools (registered once per session, pair mode only) --------
    pi.registerTool({
      name: "editor_state",
      label: "editor state",
      description: "Current file, cursor line/col, visual selection, filetype, and diagnostic count.",
      promptSnippet: "Read current editor state: file, cursor, selection, diagnostics count.",
      parameters: Type.Object({}),
      async execute() {
        const result = editor ? await editor.call("editor_state") : undefined;
        return { content: [{ type: "text" as const, text: JSON.stringify(result ?? null, null, 2) }], details: {} };
      },
    });

    pi.registerTool({
      name: "editor_buffers",
      label: "editor buffers",
      description: "List open buffers with path, filetype, and modified flag.",
      promptSnippet: "List open editor buffers.",
      parameters: Type.Object({}),
      async execute() {
        const result = editor ? await editor.call("editor_buffers") : undefined;
        return { content: [{ type: "text" as const, text: JSON.stringify(result ?? [], null, 2) }], details: {} };
      },
    });

    pi.registerTool({
      name: "editor_diagnostics",
      label: "editor diagnostics",
      description: "Diagnostics for the current buffer, or for a named path.",
      promptSnippet: "Read diagnostics for a buffer.",
      parameters: Type.Object({
        path: Type.Optional(Type.String({ description: "File path; defaults to the current buffer." })),
      }),
      async execute(_id, params) {
        const result = editor ? await editor.call("editor_diagnostics", { path: params.path }) : undefined;
        return { content: [{ type: "text" as const, text: JSON.stringify(result ?? [], null, 2) }], details: {} };
      },
    });

    pi.registerTool({
      name: "editor_open",
      label: "editor open",
      description:
        "Open a file in an editing window, optionally at a line and column. " +
        "Pass `window` to choose which window (from editor_state's windows list); " +
        "omit it and nvim picks the window already showing that file, or the current editing window.",
      promptSnippet: "Open a file in the editor window the user means.",
      parameters: Type.Object({
        path: Type.String({ description: "File to open." }),
        line: Type.Optional(Type.Integer({ minimum: 1 })),
        col: Type.Optional(Type.Integer({ minimum: 1 })),
        window: Type.Optional(
          Type.Integer({ description: "Window id to open in (see editor_state.windows). Omit to let nvim choose." }),
        ),
      }),
      async execute(_id, params) {
        const result = editor
          ? await editor.call("editor_open", {
              path: params.path,
              line: params.line,
              col: params.col,
              window: params.window,
            })
          : undefined;
        return { content: [{ type: "text" as const, text: JSON.stringify(result ?? null, null, 2) }], details: {} };
      },
    });

    pi.registerTool({
      name: "editor_goto",
      label: "editor goto",
      description:
        "Move the cursor to a line and column in an editing window. Omit `window` to use the " +
        "window the user is currently editing in.",
      promptSnippet: "Move the cursor in the editing window the user means.",
      parameters: Type.Object({
        line: Type.Integer({ minimum: 1 }),
        col: Type.Optional(Type.Integer({ minimum: 1 })),
        window: Type.Optional(Type.Integer({ description: "Window id from editor_state.windows." })),
      }),
      async execute(_id, params) {
        const result = editor
          ? await editor.call("editor_goto", { line: params.line, col: params.col, window: params.window })
          : undefined;
        return { content: [{ type: "text" as const, text: JSON.stringify(result ?? null, null, 2) }], details: {} };
      },
    });

    pi.registerTool({
      name: "editor_flash",
      label: "editor flash",
      description:
        "Show a short hint in a read-only float near the cursor (one line above, never takes focus). " +
        "Use for snippets, signatures, one-line facts, tiny fixes — the answer the user wants without " +
        "looking away from the line. Text is shown verbatim; the user dismisses it with Esc. " +
        "Do not repeat the same text in your reply.",
      promptSnippet: "Show a short hint next to the user's cursor.",
      parameters: Type.Object({
        text: Type.String({ description: "The hint text. Keep it short — a few lines." }),
        title: Type.Optional(Type.String({ description: "Optional short title for the float border." })),
      }),
      async execute(_id, params) {
        if (!editor) {
          return { content: [{ type: "text" as const, text: '{"ok":false,"error":"no editor socket"}' }], details: {} };
        }
        const result = await editor.call("editor_flash", { text: params.text, title: params.title });
        return { content: [{ type: "text" as const, text: JSON.stringify(result ?? null, null, 2) }], details: {} };
      },
    });

    pi.registerTool({
      name: "editor_flash_close",
      label: "editor flash close",
      description: "Dismiss the hint float if it is open.",
      promptSnippet: "Dismiss the hint float.",
      parameters: Type.Object({}),
      async execute() {
        const result = editor ? await editor.call("editor_flash_close") : undefined;
        return { content: [{ type: "text" as const, text: JSON.stringify(result ?? null, null, 2) }], details: {} };
      },
    });

    await editor?.refreshState();
  });

  // Pair prompt section + per-turn editor state line. Only in pair mode.
  pi.on("before_agent_start", async (event) => {
    if (pi.getFlag("pair") !== true) return;
    event.systemPromptOptions.sections["pair"] = PAIR_PROMPT;
    if (!editor) return;
    const state = await editor.refreshState();
    const line = editorLine(state);
    if (!line) return;
    return {
      message: {
        customType: "codefish-editor",
        content: line,
        display: false,
      },
    };
  });

  // --- commands -------------------------------------------------------------

  pi.registerCommand("pair-init", {
    description: "Seed this pair session from a planner session file (default: most recent for this cwd)",
    handler: async (args, ctx) => {
      const path = args.trim() || plannerCandidates(ctx.cwd)[0];
      if (!path) {
        ctx.ui.notify("codefish: no planner session found for this cwd", "error");
        return;
      }
      if (!existsSync(path)) {
        ctx.ui.notify(`codefish: planner session not found: ${path}`, "error");
        return;
      }
      const messages = plannerMessages(path);
      const result = await ctx.newSession({
        setup: async (sm) => {
          seedSession(sm as unknown as SeedWriter, messages);
          (sm as unknown as SeedWriter).appendCustomEntry("codefish-seed", { plannerPath: path });
        },
        withSession: async (fresh) => {
          fresh.ui.notify(`codefish: seeded from ${path} (${messages.length} message(s))`, "info");
        },
      });
      if (result.cancelled) ctx.ui.notify("codefish: pair-init cancelled", "warning");
    },
  });

  pi.registerCommand("pair-refresh", {
    description: "Summarize this pair's work, re-read the planner, and re-seed",
    handler: async (_args, ctx) => {
      const entries = ctx.sessionManager.getEntries();
      const plannerPath = plannerFromEntries(entries);
      if (!plannerPath || !existsSync(plannerPath)) {
        ctx.ui.notify("codefish: no planner session recorded — run /pair-init first", "error");
        return;
      }
      const seedAt = lastSeedIndex(entries);
      const ownWork = seedAt >= 0 ? entries.slice(seedAt + 1) : entries;
      const messages = plannerMessages(plannerPath);

      // The pair's own turns, without the injected editor-state lines or the
      // refresh instruction itself. Those are not work worth folding.
      const isNoise = (e: SessionEntry): boolean => {
        const r = e as { type?: string; customType?: string; message?: { role?: string } };
        if (r.type === "custom_message" && r.customType === "codefish-editor") return true;
        if (r.type === "message" && r.message?.role === "user") {
          const c = (r as { message?: { content?: unknown } }).message?.content;
          const text = typeof c === "string" ? c : (c as Array<{ type?: string; text?: string }> | undefined)?.find((b) => b.type === "text")?.text;
          if (text && text.trim().startsWith("Summarize your own work")) return true;
        }
        return false;
      };
      const work = ownWork.filter((e) => !isNoise(e));

      // Step 1: ask the pair to write its own handoff note. It has the full
      // thread in front of it, so it knows what was decided and what is open.
      let summary: string | undefined;
      if (work.length > 0) {
        ctx.ui.notify("codefish: asking the pair to summarize its work…", "info");
        const done = waitForRun();
        const instruction =
          "Write the handoff note for the planner now: what you changed or concluded, what you decided, what is still open. Under ~200 words, no preamble.";
        // A command can arrive while a run is still streaming (the human kept
        // typing); queue the ask as a follow-up rather than failing.
        if (ctx.isIdle()) {
          pi.sendUserMessage(instruction);
        } else {
          pi.sendUserMessage(instruction, { deliverAs: "followUp" });
        }
        await done;
        // The replacement ctx is only valid inside withSession; everything after
        // this point uses fresh data read before the swap.
      }

      // Step 2: pick up the note the model just wrote.
      for (let i = ctx.sessionManager.getEntries().length - 1; i >= 0; i--) {
        const e = ctx.sessionManager.getEntries()[i] as {
          type?: string;
          message?: { role?: string; content?: Array<{ type?: string; text?: string }> };
        };
        if (e.type === "message" && e.message?.role === "assistant") {
          const text = (e.message.content ?? [])
            .filter((b) => b.type === "text")
            .map((b) => b.text ?? "")
            .join("")
            .trim();
          if (text) {
            summary = text;
            break;
          }
        }
      }

      const previousSession = ctx.sessionManager.getSessionFile() ?? undefined;
      const result = await ctx.newSession({
        parentSession: previousSession,
        setup: async (sm) => {
          seedSession(sm as unknown as SeedWriter, messages);
          if (summary) {
            // Model-visible, shown in the panel; the nvim plugin re-reads it after
            // the command response and prints it for the user to paste into the planner.
            (sm as unknown as { appendCustomMessageEntry: (t: string, c: string, d: boolean) => string }).appendCustomMessageEntry(
              "codefish-handoff",
              summary,
              true,
            );
          }
          // Marker last: entries after it are the pair's own work for the next refresh.
          (sm as unknown as SeedWriter).appendCustomEntry("codefish-seed", { plannerPath });
        },
        withSession: async (fresh) => {
          fresh.ui.notify(
            `codefish: refreshed (${messages.length} planner message(s)${summary ? ", handoff note kept" : ", nothing to fold"})`,
            "info",
          );
        },
      });
      if (result.cancelled) ctx.ui.notify("codefish: pair-refresh cancelled", "warning");
    },
  });
}
