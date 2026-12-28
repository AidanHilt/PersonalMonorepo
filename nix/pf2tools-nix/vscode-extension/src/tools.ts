// Finds the packaged programs. The Nix package writes nix-paths.json beside
// the compiled extension, holding the store paths of the pf2monster package
// it was built against; a configured path wins, then the packaged one, then
// a lookup on PATH.

import { accessSync, constants, readFileSync, statSync } from "node:fs";
import * as path from "node:path";

export interface PackagedPaths {
  readonly renderer?: string;
  readonly editor?: string;
}

const PATHS_FILE = "nix-paths.json";

export function readPackagedPaths(extensionPath: string): PackagedPaths {
  let parsed: unknown;
  try {
    parsed = JSON.parse(readFileSync(path.join(extensionPath, PATHS_FILE), "utf8"));
  } catch {
    return {};
  }
  if (typeof parsed !== "object" || parsed === null) {
    return {};
  }
  const record = parsed as { renderer?: unknown; editor?: unknown };
  return {
    renderer: typeof record.renderer === "string" ? record.renderer : undefined,
    editor: typeof record.editor === "string" ? record.editor : undefined,
  };
}

// The first candidate naming an executable file, or a bare program name found
// on PATH. Undefined when none does.
export function resolveExecutable(...candidates: string[]): string | undefined {
  for (const candidate of candidates) {
    if (candidate === "") {
      continue;
    }
    if (candidate.includes("/")) {
      if (isExecutable(candidate)) {
        return candidate;
      }
      continue;
    }
    const searchPath = process.env["PATH"] ?? "";
    for (const directory of searchPath.split(path.delimiter)) {
      if (directory === "") {
        continue;
      }
      const full = path.join(directory, candidate);
      if (isExecutable(full)) {
        return full;
      }
    }
  }
  return undefined;
}

function isExecutable(file: string): boolean {
  try {
    if (!statSync(file).isFile()) {
      return false;
    }
    accessSync(file, constants.X_OK);
    return true;
  } catch {
    return false;
  }
}
