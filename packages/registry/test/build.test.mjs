import {test} from "node:test";
import assert from "node:assert/strict";
import {spawnSync} from "node:child_process";
import {cpSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync} from "node:fs";
import {tmpdir} from "node:os";
import {dirname, join} from "node:path";
import {fileURLToPath} from "node:url";

const PACKAGE = join(dirname(fileURLToPath(import.meta.url)), "..");
const REPO = join(PACKAGE, "..", "..");

/**
 * Lays out a throwaway repository around the real generator, the real Chains.sol and two real hook sources, with a
 * committed registry already in place, so the test exercises exactly what `npm run build` does on a fresh clone.
 */
function makeWorkspace() {
  const root = mkdtempSync(join(tmpdir(), "hookforge-registry-"));
  mkdirSync(join(root, "packages", "registry", "scripts"), {recursive: true});
  mkdirSync(join(root, "contracts", "src", "hooks"), {recursive: true});
  mkdirSync(join(root, "contracts", "src", "libraries"), {recursive: true});

  cpSync(join(PACKAGE, "scripts", "build.mjs"), join(root, "packages", "registry", "scripts", "build.mjs"));
  cpSync(join(REPO, "contracts", "src", "libraries", "Chains.sol"), join(root, "contracts", "src", "libraries", "Chains.sol"));
  for (const hook of ["AntiSnipeRampHook", "CircuitBreakerHook"]) {
    cpSync(join(REPO, "contracts", "src", "hooks", `${hook}.sol`), join(root, "contracts", "src", "hooks", `${hook}.sol`));
  }

  const committed = `${JSON.stringify({count: 2, hooks: [{slug: "anti-snipe-ramp"}, {slug: "circuit-breaker"}]})}\n`;
  writeFileSync(join(root, "packages", "registry", "index.json"), committed);
  writeFileSync(join(root, "packages", "registry", "chains.json"), `${JSON.stringify({chains: [{slug: "committed"}]})}\n`);
  return {root, committed};
}

const generate = (root) =>
  spawnSync("node", [join(root, "packages", "registry", "scripts", "build.mjs")], {encoding: "utf8"});

test("a fresh clone with no forge artifacts keeps the committed registry instead of emptying it", () => {
  const {root, committed} = makeWorkspace();
  try {
    const run = generate(root);
    assert.equal(run.status, 0, run.stderr);
    assert.equal(readFileSync(join(root, "packages", "registry", "index.json"), "utf8"), committed);
    assert.match(run.stdout + run.stderr, /forge build/);
  } finally {
    rmSync(root, {recursive: true, force: true});
  }
});

test("a partially built contracts/out refuses to publish a truncated registry", () => {
  const {root, committed} = makeWorkspace();
  try {
    const out = join(root, "contracts", "out", "AntiSnipeRampHook.sol");
    mkdirSync(out, {recursive: true});
    writeFileSync(join(out, "AntiSnipeRampHook.json"), JSON.stringify({abi: [], devdoc: {}, userdoc: {}}));

    const run = generate(root);
    assert.notEqual(run.status, 0, "a half-built registry must fail the build");
    assert.match(run.stderr, /CircuitBreakerHook/);
    assert.equal(readFileSync(join(root, "packages", "registry", "index.json"), "utf8"), committed);
  } finally {
    rmSync(root, {recursive: true, force: true});
  }
});
