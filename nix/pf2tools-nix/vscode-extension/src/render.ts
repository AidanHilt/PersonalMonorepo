// Runs pf2monster-render for one file and pf2monster itself. Both are
// spawned as programs with an argument vector: never through a shell, so a
// path holding spaces or shell syntax stays one argument.

import { spawn } from "node:child_process";
import { promises as fs } from "node:fs";
import * as path from "node:path";

import type { RenderOutcome } from "./lifecycle";

const WARNING_PREFIX = "homebrew: ";
const DETAIL_LIMIT = 4000;

export interface RenderRequest {
  readonly rendererPath: string;
  readonly sourcePath: string;
  readonly outputPath: string;
  readonly timeoutMs: number;
  readonly env: NodeJS.ProcessEnv;
}

export async function renderStatblock(request: RenderRequest): Promise<RenderOutcome> {
  const temporary = temporaryPath(request.outputPath);
  try {
    await fs.mkdir(path.dirname(request.outputPath), { recursive: true });
  } catch (error) {
    return { ok: false, message: `can't create ${path.dirname(request.outputPath)}: ${describe(error)}` };
  }
  const result = await runRenderer(request, temporary);
  if (!result.ok) {
    await removeQuietly(temporary);
    return result;
  }
  try {
    // The viewer keeps the same path, so it reloads this file's replacement
    // rather than a new one; a failed render above leaves the previous PDF.
    await fs.rename(temporary, request.outputPath);
  } catch (error) {
    await removeQuietly(temporary);
    return { ok: false, message: `can't replace ${request.outputPath}: ${describe(error)}` };
  }
  return { ok: true, warnings: result.warnings };
}

export function launchEditor(editorPath: string, sourcePath: string): Promise<void> {
  return new Promise<void>((resolve, reject) => {
    const child = spawn(editorPath, [sourcePath], { detached: true, stdio: "ignore" });
    child.once("error", reject);
    child.once("spawn", () => {
      child.unref();
      resolve();
    });
  });
}

function runRenderer(request: RenderRequest, temporary: string): Promise<RenderOutcome> {
  return new Promise<RenderOutcome>((resolve) => {
    const child = spawn(request.rendererPath, [request.sourcePath, temporary], {
      stdio: ["ignore", "pipe", "pipe"],
      env: request.env,
    });

    const warnings = new Set<string>();
    const details: string[] = [];
    let timedOut = false;
    let settled = false;

    const timer = setTimeout(() => {
      timedOut = true;
      child.kill();
    }, request.timeoutMs);

    const settle = (outcome: RenderOutcome): void => {
      if (settled) {
        return;
      }
      settled = true;
      clearTimeout(timer);
      resolve(outcome);
    };

    child.stderr?.setEncoding("utf8");
    child.stderr?.on("data", (chunk: string) => {
      for (const line of chunk.split("\n")) {
        const trimmed = line.trim();
        if (trimmed === "") {
          continue;
        }
        if (trimmed.startsWith(WARNING_PREFIX)) {
          warnings.add(trimmed.slice(WARNING_PREFIX.length));
        } else {
          details.push(trimmed);
        }
      }
    });

    child.once("error", (error) => {
      settle({ ok: false, message: `can't run ${request.rendererPath}: ${describe(error)}` });
    });

    child.once("close", (code, signal) => {
      const reported = [...warnings];
      if (timedOut) {
        settle({
          ok: false,
          message: `${request.rendererPath} took longer than ${request.timeoutMs} ms`,
          warnings: reported,
        });
        return;
      }
      if (code === 0) {
        settle({ ok: true, warnings: reported });
        return;
      }
      const status = code === null ? `signal ${signal ?? "unknown"}` : `exit ${code}`;
      const detail = details.join("\n").slice(0, DETAIL_LIMIT);
      settle({
        ok: false,
        message: detail === "" ? `${request.rendererPath} failed (${status})` : `${request.rendererPath} failed (${status}): ${detail}`,
        warnings: reported,
      });
    });
  });
}

function temporaryPath(outputPath: string): string {
  const name = `${path.basename(outputPath)}.${process.pid}.${Date.now()}.tmp.pdf`;
  return path.join(path.dirname(outputPath), `.${name}`);
}

async function removeQuietly(file: string): Promise<void> {
  try {
    await fs.rm(file, { force: true });
  } catch {
    // A leftover temporary file is not worth failing the render over.
  }
}

function describe(error: unknown): string {
  if (error instanceof Error) {
    return error.message;
  }
  return String(error);
}
