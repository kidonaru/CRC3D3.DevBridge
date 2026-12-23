---
name: verify-profiler-patches
description: /profile が当てる Harmony パッチの付け外しを TLA+ でモデル検査する。plugin/src/Profile/MethodProfiler.cs・ProfileRegistry.cs、MainThreadPump の reset・OnDestroy、BridgeServer の /profile ルートを変えたとき、または「プロファイラのパッチが残らないか確かめて」と言われたときに使う。
---

# プロファイラのパッチ付け外しを検証する

## 何を守っているか

`/profile` は DevBridge で唯一、ゲームのメソッドを Harmony で書き換える機能です。パッチが外れずに残ると、計測を止めたあともゲームの全呼び出しに計測コードが挟まり続けます。さらに、二重パッチの検知もすり抜けます。

検査では、次の性質が **どの順番で操作が来ても** 成り立つことを確かめます。操作は、`/profile` の追加・読み出し・削除、`/reset`、毎フレームの Tick、パッチ内の例外、プラグインの破棄です。Harmony の `Patch` と `Unpatch` が失敗する場合も含みます。

| 性質 | 平たく言うと |
|---|---|
| `PatchIsTracked` | 当たっているパッチは必ず `_states` にある。二重パッチを断れ、解除も再試行できる |
| `PatchHasReleasePath` | 当たっているパッチは、どれかの profile（`_patched`）か `_leaked` に必ず載っている |
| `OwnerIsLive` | パッチを持つ profile は、登録中で未完了か、次の Tick で解除を試みる `_pendingDone` にある |
| `TickReleasesDone` | Done になった profile は、次の Tick で解除を試みて所有情報（`_patched`）から外れる。解除に失敗した分は `_leaked` に残る |
| `NoSharedMethod` | 1 つのメソッドを 2 つの profile が同時に持たない |
| `StateMatchesOwner` | `_states` の profile id は、そのメソッドを持つ profile を指す。計測値が別の profile に混ざらない |
| `PendingInReg` | `_pendingDone` は登録中の profile だけを指す |
| `DestroyLeavesOnlyLeaked` | 破棄後に残りうるパッチは、`Unpatch` が失敗して `_leaked` にあるものだけ |
| `ClearRetriesLeaked` | `/reset` と破棄は、それまでに漏れたパッチの解除を必ず再試行する |
| `NothingLeaksWithoutFailure` | `Unpatch` が失敗しなければ何も漏れず、破棄後にパッチは 1 つも残らない（`nofail.cfg`） |

## いつ使うか

次のファイルの変更が、パッチの付け外し・`_states`・`_patched`・`_leaked`・`_pendingDone`・Done の遷移に触れるときです。

- `plugin/src/Profile/MethodProfiler.cs`（`Add` / `Tick` / `ReadAndAutoRemove` / `Remove` / `Clear` / `UnpatchOnly` / `ReleaseMethod` / `MarkPatchError`）
- `plugin/src/Profile/ProfileRegistry.cs`（`Create` / `Tick` / `MarkError` / `Remove` / `Clear`）
- `plugin/src/Runtime/MainThreadPump.cs`（`IsReset` の分岐、`OnDestroy`、`OnBeforeRenderTick`）
- `plugin/src/Http/BridgeServer.cs` の `/profile` ルート

計測値の計算（ms・alloc・EventType 集計）や `ProfileTargetSpec` の構文解析だけの変更なら、この検査は不要です。そちらは xUnit のテストが受け持ちます。

## 実行する

リポジトリ直下で実行します。

```bash
npm run verify:tla           # 本検査。両方の cfg が PASS なら合格
npm run verify:tla:mutants   # 壊した版 8 つが、それぞれ狙いの性質で CAUGHT になること
```

- Java 11 以上が要ります。`JAVA_HOME`、`PATH` 上の `java`、Android Studio 同梱の JBR の順に探します。
- 初回は `tla2tools.jar` v1.7.4 を `verification/.tools/` へ取得し、SHA-256 を照合します。
- 本検査は数十秒以内で終わります。モデル: `verification/profiler/ProfilerPatchLifecycle.tla`。

## 結果の読み方

- 違反が出たら、TLC が出す反例（状態の列）を初期状態から順に読み、次の「見分け方」で C# の変数と照合します。
- pstack プラグインが入っていれば、`/pstack:statechart` で反例を最短の手順として平たい言葉で読めます。通ったときは状態遷移図も描けます。エージェントからはスキルとして呼べないので、ユーザーに実行を勧めるか、pstack の `skills/statechart/SKILL.md` を読んで従います。入っていなくても検査と判定はできます。
- 反例の各ステップは、spec のアクション名（`Add`・`Tick`・`MarkError`・`Read`・`Remove`・`Reset`・`Destroy`）で表されます。どのコードに当たるかは spec 冒頭と各アクションのコメントにあります。

**本物のバグかモデルのずれかの見分け方**

1. 反例の手順を、コード上の呼び出し順に置き直します。各ステップで C# の変数（`_states`・`_patched`・`_leaked`・`_pendingDone`・`Done`）が、モデルの変数と同じ値になるかを追います。
2. コードでも同じ状態に行き着くなら、それは本物のバグです。手順をコードの言葉で書いてユーザーに報告します。性質やモデルを緩めて通してはいけません。プロダクトコードは、ユーザーが求めたときだけ直します。
3. コードではその手順が起こりえないなら、モデルの誤りです。例: モデルが 1 ステップで扱う処理が、コードでは別スレッドから割り込める。モデルをコードに合わせて直し、直した理由をこのスキルの「前提と範囲外」に書き足します。

## 意図してコードを変えたとき

1. 変えた振る舞いを、spec の該当アクションに反映します。変数の対応は spec の `VARIABLES` のコメントにあります。
2. 新しい失敗経路や状態を足したら、それを壊す Mutant を spec に足します。あわせて `scripts/verify-tla.mjs` の `mutants` に、期待する性質と一緒に登録します。
3. `npm run verify:tla` と `npm run verify:tla:mutants` が両方通ることを確かめます。
4. spec がコードを正しく写していることを確かめてから、下の「同期コミット」を更新します。

## 前提と範囲外

検証済みと言えるのは、次の前提と上限の中だけです。

- **上限**: メソッド 3 つ、オーバーロード群 3 通り（`{m1}`・`{m2,m3}`・`{m1,m2}`）、profile id 4 つ、同時 profile 数 2。
- **原子性**: pump job と Tick は Unity のメインスレッドで 1 つずつ走る、と仮定しています。そのため各アクションを 1 ステップとして扱います。
- **パッチ内の例外**: `MarkError` はメインスレッドで呼ばれる場合だけを扱います。ワーカースレッドから対象メソッドが呼ばれると、`ProfileRegistry` の `List` や `Dictionary` を lock なしで同時に触ります。この競合は **範囲外** です。
- **Harmony の仮定**: `Harmony.Patch` は例外を投げたとき何も当てていない、と仮定しています。`Unpatch` は、成功すればそのメソッドの自分のパッチがすべて外れ、失敗すれば何も外れない、と扱います。
- **範囲外のもの**:
  - 計測値の正しさ
  - `_nextId` の int オーバーフロー
  - `/watch`（`WatchRegistry`。パッチを当てないため）
  - `Clear` の中で `_patched` の解除に失敗したメソッドを、直後の `_leaked` 再試行でもう一度試す点。モデルでは、1 回の Clear で 1 回だけ成否を選ぶ形にまとめています。到達しうる状態は同じです

## 対象コードと同期コミット

| 検査 | 写しているコード |
|---|---|
| `Add` | `MethodProfiler.Add`、`ProfileRegistry.Create` |
| `Tick` | `MethodProfiler.Tick`、`ProfileRegistry.Tick`、`MainThreadPump.OnBeforeRenderTick` |
| `MarkError` | `MethodProfiler.ProfilePrefix` / `ProfileFinalizer` / `MarkPatchError`、`ProfileRegistry.MarkError` |
| `Read` | `MethodProfiler.ReadAndAutoRemove`、`BridgeServer` の `GET /profile/{id}` |
| `Remove` | `MethodProfiler.Remove`、`ProfileRegistry.Remove`、`BridgeServer` の `DELETE /profile/{id}` |
| `Reset` | `MainThreadPump.Update` の `IsReset` 分岐、`MethodProfiler.Clear` |
| `Destroy` | `MainThreadPump.OnDestroy`、`MethodProfiler.Clear` |
| 解除の成否 | `MethodProfiler.UnpatchOnly` / `ReleaseMethod` / `TryUnpatch` |

**同期コミット: `3e0fde4604faf9bb3550844eda576d60c3f7ea2c`**

このコミット時点で、spec が上記のコードを写していることを確かめました。上のファイルがこのコミット以降に変わっているかは、次のコマンドで確かめます。

```bash
git diff 3e0fde4604faf9bb3550844eda576d60c3f7ea2c -- plugin/src/Profile plugin/src/Runtime/MainThreadPump.cs plugin/src/Http/BridgeServer.cs
```

差分があれば、spec と突き合わせてください。spec が新しいコードも正しく写していると確かめたときに限り、同期コミットを進めます。検査が通っただけでは進めないでください。
