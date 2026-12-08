// Static game art routes (no token needed: images are loaded by <img>/CSS, which can't send headers):
//   GET /art/tree/<version>/<file>  ->  web/.cache/art/<version>/<file>   (made by web/bin/build-art)
//   GET /art/pob/<file>.png          ->  src/Assets/<file>.png            (PoB's own UI art)
// Path traversal (CWE-22): the raw (still percent-encoded) pathname must match a strict allowlist, so '%2e%2e',
// '/', '\' and NUL can't get through; the resolved path must stay under its root, and so must its realpath
// (no symlink escape). The art is Grinding Gear Games' and is only served locally, never redistributed.
'use strict';

const fs = require('node:fs');
const path = require('node:path');

const TREE_RE = /^\/art\/tree\/(\d{1,3}_\d{1,3})\/([A-Za-z0-9][A-Za-z0-9_.-]{0,150})$/;
const POB_RE = /^\/art\/pob\/([A-Za-z0-9][A-Za-z0-9_-]{0,80}\.png)$/;
const TREE_FILE_RE = /^[A-Za-z0-9][A-Za-z0-9_.-]*\.(webp|png)$/;

// Converted tree art is requested with ?v=<manifest stamp>, so a URL's content never changes; the manifest and
// PoB's assets are revalidated instead.
const IMMUTABLE = 'public, max-age=31536000, immutable';
const REVALIDATE = 'no-cache';

// Pure: maps a request pathname to { root, rel, type, cache } or null. roots = { tree, pob } (absolute dirs).
// rel is relative to root and is at most '<version>/<file>'.
function artTarget(pathname, roots) {
  if (typeof pathname !== 'string' || pathname.length > 300) return null;
  let m = TREE_RE.exec(pathname);
  if (m) {
    const [, version, name] = m;
    if (name.includes('..')) return null;
    const rel = `${version}/${name}`;
    if (name === 'manifest.json') return { root: roots.tree, rel, type: 'application/json', cache: REVALIDATE };
    const ext = TREE_FILE_RE.exec(name);
    if (!ext) return null;
    return { root: roots.tree, rel, type: ext[1] === 'webp' ? 'image/webp' : 'image/png', cache: IMMUTABLE };
  }
  m = POB_RE.exec(pathname);
  if (m) return { root: roots.pob, rel: m[1], type: 'image/png', cache: REVALIDATE };
  return null;
}

// Resolves target to a regular file inside its root, following symlinks only if they stay inside. Returns the
// real path or null (missing cache, escape, not a file).
async function resolveArtFile(target) {
  const root = path.resolve(target.root);
  const file = path.resolve(root, target.rel);
  if (!file.startsWith(root + path.sep)) return null;
  try {
    const [realRoot, realFile] = await Promise.all([fs.promises.realpath(target.root), fs.promises.realpath(file)]);
    if (!realFile.startsWith(realRoot + path.sep)) return null;
    const st = await fs.promises.stat(realFile);
    return st.isFile() ? realFile : null;
  } catch {
    return null;
  }
}

module.exports = { artTarget, resolveArtFile };
