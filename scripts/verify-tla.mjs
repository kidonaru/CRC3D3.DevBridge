// verification/ 配下の TLA+ モデルを TLC で検査する。
//   node scripts/verify-tla.mjs            本検査（すべての cfg が通ること）
//   node scripts/verify-tla.mjs --mutants  壊した版が狙いどおりの性質で落ちること
import { spawnSync } from "node:child_process";
import { createHash } from "node:crypto";
import { existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join, resolve } from "node:path";
import { fileURLToPath } from "node:url";

const root = resolve(dirname(fileURLToPath(import.meta.url)), "..");
const modelDir = join(root, "verification", "profiler");
const specFile = "ProfilerPatchLifecycle.tla";

const TLA_VERSION = "1.7.4";
const TLA_SHA256 = "936a262061c914694dfd669a543be24573c45d5aa0ff20a8b96b23d01e050e88";
const jarPath = join(root, "verification", ".tools", `tla2tools-${TLA_VERSION}.jar`);

const configs = ["ProfilerPatchLifecycle.cfg", "ProfilerPatchLifecycle.nofail.cfg"];

// 壊した版の名前は spec の Mutant 分岐と一致させる。expect はその版で破れてよい性質。
// 同じステップで複数の性質が破れるときは、TLC がどれを先に報告するかが決まらないため複数を許す
const mutants = [
  { name: "release_drops_state_on_failure", expect: ["PatchIsTracked"] },
  { name: "tick_ignores_pending_done", expect: ["OwnerIsLive", "TickReleasesDone"] },
  { name: "tick_keeps_pending", expect: ["TickReleasesDone"] },
  { name: "add_skips_double_patch_check", expect: ["NoSharedMethod"] },
  { name: "add_skips_rollback", expect: ["PatchHasReleasePath"] },
  { name: "clear_skips_leaked_retry", expect: ["ClearRetriesLeaked"] },
  { name: "registry_remove_keeps_pending", expect: ["PendingInReg"] },
  { name: "destroy_skips_clear", expect: ["DestroyLeavesOnlyLeaked"] },
];

const MIN_JAVA_MAJOR = 11;

function findJava() {
  const candidates = [];
  if (process.env.JAVA_HOME) candidates.push(join(process.env.JAVA_HOME, "bin", "java"));
  candidates.push("java");
  // Android Studio 同梱の JBR。Java を別途入れていない環境でも動かすため
  candidates.push("C:\\Program Files\\Android\\Android Studio\\jbr\\bin\\java.exe");
  const tooOld = [];
  for (const c of candidates) {
    const r = spawnSync(c, ["-version"], { encoding: "utf8" });
    if (r.status !== 0) continue;
    const major = javaMajor((r.stdout ?? "") + (r.stderr ?? ""));
    if (major !== null && major >= MIN_JAVA_MAJOR) return c;
    tooOld.push(`${c}（${major ?? "版を読めない"}）`);
  }
  const found = tooOld.length > 0 ? `。見つかった Java: ${tooOld.join(", ")}` : "";
  throw new Error(`Java ${MIN_JAVA_MAJOR} 以上が見つかりません。JAVA_HOME を設定するか java を PATH に入れてください${found}`);
}

/** `java -version` の出力からメジャー版を返す。"1.8.0_x" は 8、"21.0.1" は 21。読めなければ null。 */
function javaMajor(versionOutput) {
  const m = versionOutput.match(/version "(\d+)(?:\.(\d+))?/);
  if (!m) return null;
  const first = Number(m[1]);
  return first === 1 && m[2] ? Number(m[2]) : first;
}

function sha256(file) {
  return createHash("sha256").update(readFileSync(file)).digest("hex");
}

async function ensureJar() {
  if (existsSync(jarPath) && sha256(jarPath) === TLA_SHA256) return;
  mkdirSync(dirname(jarPath), { recursive: true });
  const url = `https://github.com/tlaplus/tlaplus/releases/download/v${TLA_VERSION}/tla2tools.jar`;
  console.log(`tla2tools.jar を取得します: ${url}`);
  const res = await fetch(url);
  if (!res.ok) throw new Error(`tla2tools.jar の取得に失敗しました: HTTP ${res.status}`);
  writeFileSync(jarPath, Buffer.from(await res.arrayBuffer()));
  const actual = sha256(jarPath);
  if (actual !== TLA_SHA256) {
    rmSync(jarPath);
    throw new Error(`tla2tools.jar のハッシュが一致しません（期待 ${TLA_SHA256}、実際 ${actual}）`);
  }
}

function runTlc(java, cfgPath) {
  const metaDir = mkdtempSync(join(tmpdir(), "tlc-"));
  try {
    const r = spawnSync(
      java,
      ["-XX:+UseParallelGC", "-cp", jarPath, "tlc2.TLC",
       "-workers", "auto", "-deadlock", "-cleanup", "-metadir", metaDir,
       "-config", cfgPath, specFile],
      { cwd: modelDir, encoding: "utf8", maxBuffer: 64 * 1024 * 1024 },
    );
    const out = (r.stdout ?? "") + (r.stderr ?? "");
    const violated = out.match(/(?:Invariant|Action property|Temporal properties?) (\w+) (?:is|was) violated/);
    // 最初の一致は採らない。途中経過の Progress 行の数を拾ってしまう
    const states = [...out.matchAll(/(\d[\d,]*) distinct states found/g)].at(-1);
    return {
      ok: r.status === 0 && /No error has been found/.test(out),
      violated: violated?.[1] ?? null,
      states: states?.[1] ?? "?",
      out,
    };
  } finally {
    rmSync(metaDir, { recursive: true, force: true });
  }
}

async function main() {
  const java = findJava();
  await ensureJar();
  const mutantMode = process.argv.includes("--mutants");
  let failed = false;

  if (!mutantMode) {
    for (const cfg of configs) {
      const r = runTlc(java, cfg);
      if (r.ok) {
        console.log(`PASS ${cfg}（${r.states} 状態）`);
      } else {
        failed = true;
        console.log(`FAIL ${cfg}: ${r.violated ?? "TLC がエラーで終了"}\n${r.out}`);
      }
    }
  } else {
    const base = readFileSync(join(modelDir, configs[0]), "utf8");
    const tmp = mkdtempSync(join(tmpdir(), "tlc-mutant-"));
    try {
      for (const m of mutants) {
        const cfgPath = join(tmp, `${m.name}.cfg`);
        writeFileSync(cfgPath, base.replace(/Mutant = "none"/, `Mutant = "${m.name}"`));
        const r = runTlc(java, cfgPath);
        if (m.expect.includes(r.violated)) {
          console.log(`CAUGHT ${m.name} → ${r.violated}`);
        } else {
          failed = true;
          console.log(`MISSED ${m.name}: 期待 ${m.expect.join(" / ")}、実際 ${r.ok ? "通過" : (r.violated ?? "TLC がエラーで終了")}`);
          if (!r.ok && !r.violated) console.log(r.out);
        }
      }
    } finally {
      rmSync(tmp, { recursive: true, force: true });
    }
  }
  process.exit(failed ? 1 : 0);
}

main().catch((e) => {
  console.error(e.message);
  process.exit(2);
});
