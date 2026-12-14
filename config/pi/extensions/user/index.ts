import type { ExtensionAPI } from "@earendil-works/pi-coding-agent";
import autoName from "./auto-name";
import { registerClearCommand } from "./clear";
import { registerExitCommand } from "./exit";
import footer from "./footer";
import modelUsage from "./model-usage";
import piDocumentation from "./pi-documentation";
import { registerPromptStash } from "./prompt-stash";
import { registerSlashCommandGuard } from "./slash-command-guard";
import tangent from "./tangent";
import turnTiming from "./turn-timing";
import workingIndicator from "./working-indicator";

export default function user(pi: ExtensionAPI) {
  autoName(pi);
  registerClearCommand(pi);
  registerExitCommand(pi);
  registerSlashCommandGuard(pi);
  footer(pi);
  modelUsage(pi);
  piDocumentation(pi);
  registerPromptStash(pi);
  tangent(pi);
  workingIndicator(pi);
  turnTiming(pi);
}
