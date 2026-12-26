import assert from "node:assert/strict";
import { basename } from "node:path";
import { test } from "node:test";

import {
  PREVIEW_META_FILE,
  formatPreviewMeta,
  isOwnedPreview,
  previewDirectoryName,
  previewFiles,
  readPreviewMeta,
} from "../preview-paths";

const root = "/cache/previews";
const guard = "/work/bestiary/test-guard.json";

test("a source keeps the same preview path", () => {
  assert.deepEqual(previewFiles(root, guard), previewFiles(root, guard));
  assert.match(previewDirectoryName(guard), /^[0-9a-f]{16}-test-guard$/);
  assert.equal(previewFiles(root, guard).pdf, `${root}/${previewDirectoryName(guard)}/test-guard.pdf`);
  assert.equal(basename(previewFiles(root, guard).meta), PREVIEW_META_FILE);
});

test("the same file name in another directory keeps its own preview", () => {
  assert.notEqual(
    previewFiles(root, "/work/bestiary/test-guard.json").directory,
    previewFiles(root, "/work/homebrew/test-guard.json").directory,
  );
});

test("characters a path cannot carry are replaced", () => {
  const files = previewFiles(root, "/w/creature: 'big' one.json");
  assert.match(basename(files.directory), /^[0-9a-f]{16}-creature-+big-+one$/);
});

test("a source name that leaves nothing readable still names its preview", () => {
  const files = previewFiles(root, "/w/??.json");
  assert.match(basename(files.pdf), /^statblock\.pdf$/);
});

test("the source record round-trips the source path", () => {
  assert.deepEqual(readPreviewMeta(formatPreviewMeta(guard)), { source: guard });
});

test("a source record that is not one is read as absent", () => {
  assert.equal(readPreviewMeta("not json"), null);
  assert.equal(readPreviewMeta("{}"), null);
  assert.equal(readPreviewMeta('{"source": ""}'), null);
  assert.equal(readPreviewMeta("[1]"), null);
  assert.equal(readPreviewMeta("null"), null);
});

test("only the PDFs written under the previews root belong to a preview", () => {
  assert.equal(isOwnedPreview(root, `${root}/0123456789abcdef-test-guard/test-guard.pdf`), true);
  assert.equal(isOwnedPreview(root, "/work/bestiary/test-guard.pdf"), false);
  assert.equal(isOwnedPreview(root, `${root}/0123456789abcdef-test-guard/test-guard.json`), false);
});
