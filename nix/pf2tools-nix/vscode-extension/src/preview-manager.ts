// Owns the statblock previews: which sources are tracked, where each one's
// PDF lives, when it is rendered, and which tab shows it.

import { promises as fs } from "node:fs";
import * as path from "node:path";

import * as vscode from "vscode";

import { MAX_SOURCE_LENGTH, detectStatblock, isStatblockSource } from "./detect";
import { RenderScheduler } from "./lifecycle";
import type { RenderJob, RenderOutcome } from "./lifecycle";
import {
  PREVIEW_META_FILE,
  formatPreviewMeta,
  isOwnedPreview,
  previewFiles,
  readPreviewMeta,
} from "./preview-paths";
import type { PreviewFiles } from "./preview-paths";
import { launchEditor, renderStatblock } from "./render";
import { readPackagedPaths, resolveExecutable } from "./tools";
import type { PackagedPaths } from "./tools";

const CONFIG_SECTION = "pf2monsterPreview";
const OWNED_PREVIEW_KEY = "pf2monsterPreview.ownedPreview";
const STATBLOCK_SOURCE_KEY = "pf2monsterPreview.statblockSource";

const VIEWER_MISSING =
  "Showing a statblock PDF needs the PDF Preview Next extension, whose editor id is pdf-preview-next.preview. Install it, or point pf2monsterPreview.pdfViewType at an installed PDF viewer.";
const RENDERER_MISSING =
  "Can't find pf2monster-render: install the pf2monster package, or set pf2monsterPreview.rendererPath.";
const EDITOR_MISSING =
  "Can't find pf2monster: install the pf2monster package, or set pf2monsterPreview.editorPath.";

interface TrackedSource {
  readonly uri: vscode.Uri;
  readonly files: PreviewFiles;
  suppressed: boolean;
  presenting: boolean;
  watcher: vscode.FileSystemWatcher | undefined;
  lastWarnings: string;
}

export class PreviewManager implements vscode.Disposable {
  private readonly output: vscode.OutputChannel;
  private readonly packagedPaths: PackagedPaths;
  private readonly previewsRoot: string;
  private readonly scheduler: RenderScheduler;
  private readonly status: vscode.StatusBarItem;
  private readonly sources = new Map<string, TrackedSource>();
  private readonly previewSources = new Map<string, string>();
  private readonly reported = new Set<string>();
  private contextTimer: ReturnType<typeof setTimeout> | undefined;
  private disposed = false;

  constructor(context: vscode.ExtensionContext, output: vscode.OutputChannel) {
    this.output = output;
    this.packagedPaths = readPackagedPaths(context.extensionPath);
    this.previewsRoot = path.join((context.storageUri ?? context.globalStorageUri).fsPath, "previews");
    this.status = vscode.window.createStatusBarItem(vscode.StatusBarAlignment.Right, 90);
    this.status.name = "pf2monster statblock preview";
    this.scheduler = new RenderScheduler({
      render: (job) => this.renderOne(job),
      commit: (job, outcome) => this.commitRender(job, outcome),
      onError: (error) => this.reportMessage(`rendering failed: ${describe(error)}`),
      debounceMs: this.configuration().get<number>("debounceMs", 250),
    });
  }

  async start(): Promise<void> {
    if (this.packagedPaths.renderer === undefined && this.packagedPaths.editor === undefined) {
      this.output.appendLine("no nix-paths.json beside the extension; falling back to PATH");
    }
    await this.refreshContextKeys();
    const editor = vscode.window.activeTextEditor;
    if (editor !== undefined) {
      await this.considerDocument(editor.document);
    }
  }

  // A JSON file became the active editor: show its statblock instead, unless
  // it is no statblock or the user asked for the JSON.
  async considerDocument(document: vscode.TextDocument): Promise<void> {
    if (!this.configuration().get<boolean>("enabled", true) || !vscode.workspace.isTrusted) {
      return;
    }
    const uri = document.uri;
    if (uri.scheme !== "file" || !uri.path.toLowerCase().endsWith(".json")) {
      return;
    }
    if (isOwnedPreview(this.previewsRoot, uri.fsPath)) {
      return;
    }
    const tracked = this.sources.get(uri.fsPath);
    if (tracked !== undefined && (tracked.suppressed || tracked.presenting)) {
      return;
    }
    const text = document.getText();
    if (text.length > MAX_SOURCE_LENGTH || detectStatblock(text) === null) {
      return;
    }
    const entry = await this.track(uri);
    if (entry !== undefined) {
      await this.showPreview(entry, "open");
    }
  }

  // Editing the active statblock can end its recognition, and with it the
  // editor-title menu, so that is re-checked once the edits settle.
  considerEdit(document: vscode.TextDocument): void {
    const active = vscode.window.activeTextEditor;
    if (active === undefined || active.document.uri.toString() !== document.uri.toString()) {
      return;
    }
    if (this.contextTimer !== undefined) {
      clearTimeout(this.contextTimer);
    }
    this.contextTimer = setTimeout(() => {
      this.contextTimer = undefined;
      void this.refreshContextKeys();
    }, this.configuration().get<number>("debounceMs", 250));
  }

  async considerSave(document: vscode.TextDocument): Promise<void> {
    const entry = this.sources.get(document.uri.fsPath);
    if (entry === undefined || entry.suppressed) {
      return;
    }
    this.scheduler.request(entry.uri.fsPath, "save");
  }

  async commandOpenJson(): Promise<void> {
    const tab = vscode.window.tabGroups.activeTabGroup.activeTab;
    const uri = tab === undefined ? undefined : tabUri(tab);
    const sourcePath = uri === undefined ? undefined : await this.sourceForPreview(uri.fsPath);
    if (sourcePath === undefined) {
      void vscode.window.showWarningMessage("Open a pf2monster statblock preview first.");
      return;
    }
    const entry = await this.track(vscode.Uri.file(sourcePath));
    if (entry === undefined) {
      return;
    }
    entry.suppressed = true;
    const viewColumn = vscode.window.tabGroups.activeTabGroup.viewColumn;
    const document = await vscode.workspace.openTextDocument(entry.uri);
    await vscode.window.showTextDocument(document, { viewColumn, preview: false });
    if (uri !== undefined) {
      await this.closeTabsOf(uri, true);
    }
    await this.refreshContextKeys();
  }

  async commandEditInPf2monster(): Promise<void> {
    const sourcePath = await this.activeSourcePath();
    if (sourcePath === undefined) {
      void vscode.window.showWarningMessage("Open a pf2monster statblock preview or JSON file first.");
      return;
    }
    const editor = this.resolveEditor();
    if (editor === undefined) {
      this.reportMessage(EDITOR_MISSING);
      return;
    }
    try {
      await launchEditor(editor, sourcePath);
    } catch (error) {
      this.reportMessage(`can't start ${editor}: ${describe(error)}`);
    }
  }

  async commandShowPreview(): Promise<void> {
    const document = vscode.window.activeTextEditor?.document;
    if (document === undefined || document.uri.scheme !== "file") {
      void vscode.window.showWarningMessage("Open a pf2monster creature or hazard JSON file first.");
      return;
    }
    if (detectStatblock(document.getText()) === null) {
      void vscode.window.showWarningMessage(
        `${path.basename(document.uri.fsPath)} is not a pf2monster creature or hazard file.`,
      );
      return;
    }
    const entry = await this.track(document.uri);
    if (entry !== undefined) {
      await this.showPreview(entry, "explicit");
    }
  }

  async commandRenderPreview(): Promise<void> {
    const sourcePath = await this.activeSourcePath();
    if (sourcePath === undefined) {
      void vscode.window.showWarningMessage("Open a pf2monster statblock preview or JSON file first.");
      return;
    }
    const entry = await this.track(vscode.Uri.file(sourcePath));
    if (entry === undefined) {
      return;
    }
    this.scheduler.request(entry.uri.fsPath, "explicit");
    await this.scheduler.whenIdle();
    if (await fileExists(entry.files.pdf)) {
      void vscode.window.setStatusBarMessage("pf2monster statblock preview refreshed.", 4000);
    }
  }

  // The editor-title submenu follows the active tab, which no `when` clause
  // can test on its own.
  async refreshContextKeys(): Promise<void> {
    if (this.disposed) {
      return;
    }
    const tab = vscode.window.tabGroups.activeTabGroup.activeTab;
    const uri = tab === undefined ? undefined : tabUri(tab);
    const owned = uri !== undefined && isOwnedPreview(this.previewsRoot, uri.fsPath);
    const statblock = uri !== undefined && this.isStatblockTab(uri);
    await vscode.commands.executeCommand("setContext", OWNED_PREVIEW_KEY, owned);
    await vscode.commands.executeCommand("setContext", STATBLOCK_SOURCE_KEY, statblock);
  }

  private isStatblockTab(uri: vscode.Uri): boolean {
    return isStatblockSource({
      scheme: uri.scheme,
      fsPath: uri.fsPath,
      enabled: this.configuration().get<boolean>("enabled", true),
      trusted: vscode.workspace.isTrusted,
      text: () => documentText(uri),
    });
  }

  dispose(): void {
    if (this.disposed) {
      return;
    }
    this.disposed = true;
    this.scheduler.dispose();
    this.status.dispose();
    if (this.contextTimer !== undefined) {
      clearTimeout(this.contextTimer);
      this.contextTimer = undefined;
    }
    for (const entry of this.sources.values()) {
      entry.watcher?.dispose();
    }
    this.sources.clear();
    this.previewSources.clear();
  }

  private configuration(): vscode.WorkspaceConfiguration {
    return vscode.workspace.getConfiguration(CONFIG_SECTION);
  }

  private viewType(): string {
    const configured = this.configuration().get<string>("pdfViewType", "").trim();
    return configured === "" ? "pdf-preview-next.preview" : configured;
  }

  private async track(uri: vscode.Uri): Promise<TrackedSource | undefined> {
    const existing = this.sources.get(uri.fsPath);
    if (existing !== undefined) {
      return existing;
    }
    const files = previewFiles(this.previewsRoot, uri.fsPath);
    try {
      await fs.mkdir(files.directory, { recursive: true });
      await fs.writeFile(files.meta, formatPreviewMeta(uri.fsPath), "utf8");
    } catch (error) {
      this.reportMessage(`can't prepare ${files.directory}: ${describe(error)}`);
      return undefined;
    }
    const entry: TrackedSource = {
      uri,
      files,
      suppressed: false,
      presenting: false,
      watcher: undefined,
      lastWarnings: "",
    };
    const watcher = vscode.workspace.createFileSystemWatcher(
      new vscode.RelativePattern(vscode.Uri.file(path.dirname(uri.fsPath)), path.basename(uri.fsPath)),
    );
    const onDisk = (): void => {
      void this.onDiskChange(entry);
    };
    watcher.onDidChange(onDisk);
    watcher.onDidCreate(onDisk);
    entry.watcher = watcher;
    this.sources.set(uri.fsPath, entry);
    this.previewSources.set(files.pdf, uri.fsPath);
    this.output.appendLine(`tracking ${uri.fsPath}`);
    return entry;
  }

  // pf2monster saving the file, or anything else outside the editor.
  private async onDiskChange(entry: TrackedSource): Promise<void> {
    if (entry.suppressed) {
      return;
    }
    for (const document of vscode.workspace.textDocuments) {
      if (document.uri.fsPath === entry.uri.fsPath && document.isDirty) {
        return;
      }
    }
    this.scheduler.request(entry.uri.fsPath, "disk");
  }

  private async showPreview(entry: TrackedSource, reason: string): Promise<void> {
    if (entry.presenting) {
      return;
    }
    entry.presenting = true;
    try {
      entry.suppressed = false;
      this.scheduler.request(entry.uri.fsPath, reason);
      await this.scheduler.whenIdle();
      await this.openPreview(entry);
    } finally {
      entry.presenting = false;
      await this.refreshContextKeys();
    }
  }

  private async openPreview(entry: TrackedSource): Promise<void> {
    // A failed first render leaves no PDF; the failure is reported already.
    if (!(await fileExists(entry.files.pdf))) {
      return;
    }
    const viewType = this.viewType();
    if (!viewerAvailable(viewType)) {
      this.reportMessage(VIEWER_MISSING);
      return;
    }
    const viewColumn = vscode.window.tabGroups.activeTabGroup.viewColumn;
    try {
      await vscode.commands.executeCommand("vscode.openWith", vscode.Uri.file(entry.files.pdf), viewType, {
        viewColumn,
        preview: false,
      });
    } catch (error) {
      this.reportMessage(`${VIEWER_MISSING} (${describe(error)})`);
      return;
    }
    await this.closeTabsOf(entry.uri, true);
  }

  private async closeTabsOf(uri: vscode.Uri, preserveFocus: boolean): Promise<void> {
    if (isDirty(uri)) {
      return;
    }
    const tabs = collectTabs(uri);
    if (tabs.length === 0) {
      return;
    }
    try {
      await vscode.window.tabGroups.close(tabs, preserveFocus);
    } catch (error) {
      this.output.appendLine(`can't close the JSON tab of ${uri.fsPath}: ${describe(error)}`);
    }
  }

  private async renderOne(job: RenderJob): Promise<RenderOutcome> {
    const entry = this.sources.get(job.sourceKey);
    if (entry === undefined) {
      return { ok: false, message: "the file is no longer tracked" };
    }
    const renderer = this.resolveRenderer();
    if (renderer === undefined) {
      return { ok: false, message: RENDERER_MISSING };
    }
    this.status.text = "$(sync~spin) pf2monster";
    this.status.tooltip = `Rendering ${path.basename(entry.uri.fsPath)}`;
    this.status.show();
    try {
      return await renderStatblock({
        rendererPath: renderer,
        sourcePath: entry.uri.fsPath,
        outputPath: entry.files.pdf,
        timeoutMs: this.configuration().get<number>("renderTimeoutMs", 60000),
        env: renderEnvironment(),
      });
    } finally {
      this.status.hide();
    }
  }

  private async commitRender(job: RenderJob, outcome: RenderOutcome): Promise<void> {
    const entry = this.sources.get(job.sourceKey);
    if (entry === undefined) {
      return;
    }
    this.reportWarnings(entry, outcome.warnings ?? []);
    if (!outcome.ok) {
      // The previous PDF stays as it is.
      this.reportMessage(outcome.message ?? "rendering the statblock failed");
      return;
    }
    this.output.appendLine(`rendered ${entry.files.pdf}`);
    try {
      await fs.writeFile(entry.files.meta, formatPreviewMeta(entry.uri.fsPath), "utf8");
    } catch (error) {
      this.output.appendLine(`can't write ${entry.files.meta}: ${describe(error)}`);
    }
  }

  private reportWarnings(entry: TrackedSource, warnings: readonly string[]): void {
    for (const warning of warnings) {
      this.output.appendLine(`warning in ${entry.uri.fsPath}: ${warning}`);
    }
    if (warnings.length === 0) {
      return;
    }
    const key = warnings.join("\n");
    if (entry.lastWarnings === key) {
      return;
    }
    entry.lastWarnings = key;
    const rest = warnings.length > 1 ? ` (+${warnings.length - 1} more, see the pf2monster preview output)` : "";
    void vscode.window.showWarningMessage(`pf2monster homebrew: ${warnings[0]}${rest}`);
  }

  private reportMessage(message: string): void {
    this.output.appendLine(message);
    if (this.reported.has(message)) {
      return;
    }
    this.reported.add(message);
    void vscode.window.showErrorMessage(message);
  }

  private resolveRenderer(): string | undefined {
    const configured = this.configuration().get<string>("rendererPath", "").trim();
    return resolveExecutable(configured, this.packagedPaths.renderer ?? "", "pf2monster-render");
  }

  private resolveEditor(): string | undefined {
    const configured = this.configuration().get<string>("editorPath", "").trim();
    return resolveExecutable(configured, this.packagedPaths.editor ?? "", "pf2monster");
  }

  // The source behind the active tab, whether it shows the PDF or the JSON.
  private async activeSourcePath(): Promise<string | undefined> {
    const tab = vscode.window.tabGroups.activeTabGroup.activeTab;
    const uri = tab === undefined ? undefined : tabUri(tab);
    if (uri === undefined) {
      return undefined;
    }
    const previewSource = await this.sourceForPreview(uri.fsPath);
    if (previewSource !== undefined) {
      return previewSource;
    }
    const tracked = this.sources.get(uri.fsPath);
    if (tracked !== undefined) {
      return tracked.uri.fsPath;
    }
    if (uri.scheme !== "file") {
      return undefined;
    }
    const document = await vscode.workspace.openTextDocument(uri);
    return detectStatblock(document.getText()) === null ? undefined : uri.fsPath;
  }

  private async sourceForPreview(pdfPath: string): Promise<string | undefined> {
    const known = this.previewSources.get(pdfPath);
    if (known !== undefined) {
      return known;
    }
    if (!isOwnedPreview(this.previewsRoot, pdfPath)) {
      return undefined;
    }
    try {
      const meta = readPreviewMeta(
        await fs.readFile(path.join(path.dirname(pdfPath), PREVIEW_META_FILE), "utf8"),
      );
      if (meta === null) {
        return undefined;
      }
      this.previewSources.set(pdfPath, meta.source);
      return meta.source;
    } catch {
      return undefined;
    }
  }
}

// The text of a tab's file, when the editor holds it as a document.
function documentText(uri: vscode.Uri): string | undefined {
  const document = vscode.workspace.textDocuments.find(
    (candidate) => candidate.uri.toString() === uri.toString(),
  );
  return document?.getText();
}

function tabUri(tab: vscode.Tab): vscode.Uri | undefined {
  const input: unknown = tab.input;
  if (input instanceof vscode.TabInputText) {
    return input.uri;
  }
  if (input instanceof vscode.TabInputTextDiff) {
    return input.modified;
  }
  if (input instanceof vscode.TabInputCustom) {
    return input.uri;
  }
  return undefined;
}

function collectTabs(target: vscode.Uri): vscode.Tab[] {
  const tabs: vscode.Tab[] = [];
  const wanted = target.toString();
  for (const group of vscode.window.tabGroups.all) {
    for (const tab of group.tabs) {
      const uri = tabUri(tab);
      if (uri !== undefined && uri.toString() === wanted) {
        tabs.push(tab);
      }
    }
  }
  return tabs;
}

function isDirty(uri: vscode.Uri): boolean {
  return vscode.workspace.textDocuments.some(
    (document) => document.uri.toString() === uri.toString() && document.isDirty,
  );
}

// Whether an installed extension contributes the editor, so a missing viewer
// reads as one clear message instead of a failed open.
function viewerAvailable(viewType: string): boolean {
  for (const extension of vscode.extensions.all) {
    const contributes: unknown = extension.packageJSON?.contributes;
    if (typeof contributes !== "object" || contributes === null) {
      continue;
    }
    const customEditors = (contributes as { customEditors?: unknown }).customEditors;
    if (!Array.isArray(customEditors)) {
      continue;
    }
    for (const editor of customEditors) {
      if ((editor as { viewType?: unknown }).viewType === viewType) {
        return true;
      }
    }
  }
  return false;
}

function renderEnvironment(): NodeJS.ProcessEnv {
  const env: NodeJS.ProcessEnv = { ...process.env };
  if (
    process.platform === "linux" &&
    env["DISPLAY"] === undefined &&
    env["WAYLAND_DISPLAY"] === undefined
  ) {
    // pf2monster-render is windowless but still starts a Qt platform plugin.
    env["QT_QPA_PLATFORM"] = "offscreen";
  }
  return env;
}

async function fileExists(file: string): Promise<boolean> {
  try {
    const stats = await fs.stat(file);
    return stats.isFile();
  } catch {
    return false;
  }
}

function describe(error: unknown): string {
  if (error instanceof Error) {
    return error.message;
  }
  return String(error);
}
