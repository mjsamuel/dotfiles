import type { ExtensionAPI, Theme } from "@earendil-works/pi-coding-agent";
import { truncateToWidth, visibleWidth } from "@earendil-works/pi-tui";
import { mkdirSync, readFileSync, renameSync, statSync, unlinkSync, writeFileSync } from "node:fs";
import { homedir } from "node:os";
import { dirname, join } from "node:path";

const stashPath = join(
  process.env.XDG_STATE_HOME ?? join(homedir(), ".local", "state"),
  "pi",
  "prompt-stash",
);

function isNotFound(error: unknown): boolean {
  return (error as NodeJS.ErrnoException).code === "ENOENT";
}

function saveStash(prompt: string): void {
  mkdirSync(dirname(stashPath), { recursive: true, mode: 0o700 });
  const temporaryPath = `${stashPath}.${process.pid}.${Date.now()}`;
  writeFileSync(temporaryPath, prompt, { mode: 0o600 });
  renameSync(temporaryPath, stashPath);
}

function consumeStash(): string | undefined {
  let prompt: string;
  try {
    prompt = readFileSync(stashPath, "utf8");
  } catch (error) {
    if (isNotFound(error)) return undefined;
    throw error;
  }

  try {
    unlinkSync(stashPath);
  } catch (error) {
    if (isNotFound(error)) return undefined;
    throw error;
  }
  return prompt;
}

// The editor renders on every keystroke, so only re-read the stash when the
// file changes. Stat (rather than in-memory state) keeps other Pi instances'
// stashes visible, since the stash file is shared.
let cachedKey: string | undefined;
let cachedPreview: string | undefined;

function stashPreview(): string | undefined {
  try {
    const stats = statSync(stashPath);
    const key = `${stats.ino}:${stats.mtimeMs}:${stats.size}`;
    if (key !== cachedKey) {
      cachedKey = key;
      cachedPreview = readFileSync(stashPath, "utf8").replace(/\s+/g, " ").trim();
    }
    return cachedPreview;
  } catch {
    // Missing (or unreadable) stash: show nothing rather than break rendering.
    cachedKey = undefined;
    return undefined;
  }
}

/** Editor top border showing the stashed prompt, or undefined if there is none. */
export function renderStashBorder(
  width: number,
  theme: Theme,
  border: (text: string) => string,
  hiddenLineCount = 0,
): string | undefined {
  const preview = stashPreview();
  if (!preview) return undefined;

  const scroll = hiddenLineCount > 0 ? ` ↑ ${hiddenLineCount} more ` : "";
  const prefix = " stash: ";
  // Leading "─", trailing " ", and a few "─" so the border stays visible.
  const available = width - 1 - visibleWidth(prefix) - 1 - 3 - visibleWidth(scroll);
  if (available < 1) return undefined;

  const label = border(theme.italic(`${prefix}${truncateToWidth(preview, available, "…")} `));
  const fill = width - 1 - visibleWidth(label) - visibleWidth(scroll);
  return border("─") + label + border("─".repeat(fill) + scroll);
}

export function registerPromptStash(pi: ExtensionAPI) {
  pi.registerShortcut("ctrl+shift+s", {
    description: "Stash or restore the current prompt",
    // Pi redraws after key handling; finish editor updates before that redraw.
    handler: (ctx) => {
      const currentPrompt = ctx.ui.getEditorText();

      try {
        if (currentPrompt.length === 0) {
          const stashedPrompt = consumeStash();
          if (stashedPrompt !== undefined) ctx.ui.setEditorText(stashedPrompt);
          return;
        }

        saveStash(currentPrompt);
        ctx.ui.setEditorText("");
      } catch (error) {
        const message = error instanceof Error ? error.message : String(error);
        ctx.ui.notify(`Could not update prompt stash: ${message}`, "error");
      }
    },
  });
}
