// Where a source file's preview PDF and its source record live. A path's
// digest names the directory, so the same source keeps the same preview
// across sessions, tab restores and extension updates.

import { createHash } from "node:crypto";
import { basename, join, sep } from "node:path";

const READABLE_LIMIT = 40;

// Beside every preview PDF: the source path, so a restored preview tab still
// knows the file it came from.
export const PREVIEW_META_FILE = "source.json";

export interface PreviewFiles {
  readonly directory: string;
  readonly pdf: string;
  readonly meta: string;
}

export interface PreviewMeta {
  readonly source: string;
}

export function previewDirectoryName(sourcePath: string): string {
  const digest = createHash("sha256").update(sourcePath).digest("hex").slice(0, 16);
  return `${digest}-${readableName(sourcePath)}`;
}

export function previewFiles(previewsRoot: string, sourcePath: string): PreviewFiles {
  const directory = join(previewsRoot, previewDirectoryName(sourcePath));
  return {
    directory,
    pdf: join(directory, `${readableName(sourcePath)}.pdf`),
    meta: join(directory, PREVIEW_META_FILE),
  };
}

// A preview PDF this extension wrote, as opposed to any other PDF.
export function isOwnedPreview(previewsRoot: string, fsPath: string): boolean {
  return fsPath.startsWith(previewsRoot + sep) && fsPath.toLowerCase().endsWith(".pdf");
}

export function formatPreviewMeta(sourcePath: string): string {
  const meta: PreviewMeta = { source: sourcePath };
  return `${JSON.stringify(meta, null, 2)}\n`;
}

export function readPreviewMeta(text: string): PreviewMeta | null {
  let parsed: unknown;
  try {
    parsed = JSON.parse(text);
  } catch {
    return null;
  }
  if (typeof parsed !== "object" || parsed === null || Array.isArray(parsed)) {
    return null;
  }
  const source = (parsed as { source?: unknown }).source;
  if (typeof source !== "string" || source === "") {
    return null;
  }
  return { source };
}

function readableName(sourcePath: string): string {
  const stem = basename(sourcePath).replace(/\.json$/i, "");
  const slug = stem.replace(/[^A-Za-z0-9._-]+/g, "-").replace(/^[-.]+|[-.]+$/g, "");
  return slug === "" ? "statblock" : slug.slice(0, READABLE_LIMIT);
}
