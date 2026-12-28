// Wires the statblock preview into the editor: an activated JSON file, an
// edit, a save, an on-disk change, and the commands the menus contribute.

import * as vscode from "vscode";

import { PreviewManager } from "./preview-manager";

let manager: PreviewManager | undefined;

export function activate(context: vscode.ExtensionContext): void {
  const output = vscode.window.createOutputChannel("pf2monster preview");
  const previews = new PreviewManager(context, output);
  manager = previews;

  context.subscriptions.push(
    output,
    previews,
    vscode.commands.registerCommand("pf2monsterPreview.openJson", () => previews.commandOpenJson()),
    vscode.commands.registerCommand("pf2monsterPreview.editInPf2monster", () =>
      previews.commandEditInPf2monster(),
    ),
    vscode.commands.registerCommand("pf2monsterPreview.showPreview", () =>
      previews.commandShowPreview(),
    ),
    vscode.commands.registerCommand("pf2monsterPreview.renderPreview", () =>
      previews.commandRenderPreview(),
    ),
    vscode.window.onDidChangeActiveTextEditor((editor) => {
      if (editor !== undefined) {
        void previews.considerDocument(editor.document);
      }
      void previews.refreshContextKeys();
    }),
    vscode.workspace.onDidChangeTextDocument((event) => {
      previews.considerEdit(event.document);
    }),
    vscode.workspace.onDidSaveTextDocument((document) => {
      void previews.considerSave(document);
    }),
    vscode.window.tabGroups.onDidChangeTabs(() => {
      void previews.refreshContextKeys();
    }),
    vscode.window.tabGroups.onDidChangeTabGroups(() => {
      void previews.refreshContextKeys();
    }),
  );

  void previews.start();
}

export function deactivate(): void {
  manager?.dispose();
  manager = undefined;
}
