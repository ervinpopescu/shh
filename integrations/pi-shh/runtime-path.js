import fs from "node:fs";
import os from "node:os";
import path from "node:path";

function checkDirectory(directory, { privateMode = false, owner = process.getuid() } = {}) {
  const stat = fs.lstatSync(directory);
  if (stat.isSymbolicLink() || !stat.isDirectory() || stat.uid !== owner) {
    throw new Error("Unsafe Shh Pi runtime directory");
  }
  if (privateMode && (stat.mode & 0o777) !== 0o700) {
    throw new Error("Unsafe Shh Pi runtime directory permissions");
  }
}

function assertNoDotSegments(directory, label) {
  if (!path.isAbsolute(directory)) {
    throw new Error(`${label} must be absolute`);
  }
  const segments = directory.split(path.sep);
  if (segments.some((segment) => segment === "." || segment === "..")) {
    throw new Error("Unsafe relative segment in Shh Pi runtime path");
  }
}

function checkAncestors(directory) {
  assertNoDotSegments(directory, "Shh Pi runtime path");
  const absolute = path.resolve(directory);
  const parts = absolute.split(path.sep).filter(Boolean);
  let current = path.parse(absolute).root;
  for (const part of parts) {
    current = path.join(current, part);
    const stat = fs.lstatSync(current);
    if (stat.isSymbolicLink()) {
      throw new Error("Unsafe symlink in Shh Pi runtime path");
    }
    if (!stat.isDirectory() || (stat.uid !== 0 && stat.uid !== process.getuid())) {
      throw new Error("Unsafe owner in Shh Pi runtime path");
    }
    const writableByOthers = (stat.mode & 0o022) !== 0;
    const protectedStickyRoot = stat.uid === 0 && (stat.mode & 0o1000) !== 0;
    if (writableByOthers && !protectedStickyRoot) {
      throw new Error("Unsafe permissions in Shh Pi runtime path");
    }
  }
}

function makeDirectory(directory) {
  try {
    fs.mkdirSync(directory, { mode: 0o700 });
  } catch (error) {
    if (error.code !== "EEXIST") throw error;
  }
}

function ensureFallbackDirectory(directory, parent) {
  checkAncestors(parent);
  makeDirectory(directory);
  checkDirectory(directory);
  checkAncestors(directory);
}

function runtimeRoot() {
  if (process.env.XDG_RUNTIME_DIR) {
    const root = process.env.XDG_RUNTIME_DIR;
    assertNoDotSegments(root, "XDG_RUNTIME_DIR");
    checkAncestors(root);
    checkDirectory(root, { privateMode: true });
    return fs.realpathSync(root);
  }

  const home = os.homedir();
  assertNoDotSegments(home, "HOME");
  checkAncestors(home);
  checkDirectory(home);
  const local = path.join(home, ".local");
  ensureFallbackDirectory(local, home);
  const state = path.join(local, "state");
  ensureFallbackDirectory(state, local);
  return fs.realpathSync(state);
}

export function socketDirectory({ create = false } = {}) {
  const directory = path.join(runtimeRoot(), "shh-pi");
  if (create) {
    checkAncestors(path.dirname(directory));
    makeDirectory(directory);
  }
  checkAncestors(directory);
  checkDirectory(directory, { privateMode: true });
  return fs.realpathSync(directory);
}

export function socketPath(instance, { createDirectory = false } = {}) {
  return path.join(socketDirectory({ create: createDirectory }), `${instance}.sock`);
}

export function verifySocket(pathname) {
  checkAncestors(path.dirname(pathname));
  const stat = fs.lstatSync(pathname);
  if (
    stat.isSymbolicLink() || !stat.isSocket() || stat.uid !== process.getuid()
    || (stat.mode & 0o777) !== 0o600
  ) {
    throw new Error("Unsafe Shh Pi socket");
  }
}
