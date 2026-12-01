------------------------- MODULE ProfilerPatchLifecycle -------------------------
(***************************************************************************)
(* /profile が当てる Harmony パッチの付け外しのモデル。                    *)
(* 対象コード（plugin/src）:                                               *)
(*   Profile/MethodProfiler.cs   Add / Tick / ReadAndAutoRemove / Remove / *)
(*                               Clear / UnpatchOnly / ReleaseMethod /     *)
(*                               MarkPatchError                            *)
(*   Profile/ProfileRegistry.cs  Create / Tick / MarkError / Remove / Clear*)
(*   Runtime/MainThreadPump.cs   reset（IsReset）/ OnDestroy               *)
(*   Http/BridgeServer.cs        /profile 系ルート（pump job として実行）   *)
(*                                                                         *)
(* 原子性の前提: pump job と onBeforeRender の Tick はどちらも Unity の    *)
(* メインスレッドで 1 つずつ走るので、各アクションを 1 ステップとして扱う。 *)
(* パッチ内（ProfilePrefix / ProfileFinalizer）の MarkError も             *)
(* メインスレッドから呼ばれる場合だけを扱う（ワーカースレッドは対象外）。   *)
(***************************************************************************)
EXTENDS Naturals, FiniteSets

CONSTANTS
    Methods,         \* パッチ対象になりうる MethodBase
    Groups,          \* 1 回の Add が解決するオーバーロード群（Methods の部分集合）
    MaxIds,          \* 探索の上限: 発行する profile id の数
    MaxProfiles,     \* ProfileRegistry.MaxProfiles（探索用に小さくする）
    None,            \* _states に無いことを表すモデル値
    UnpatchCanFail,  \* Harmony.Unpatch が例外を投げうるか（TryUnpatch が false を返す）
    PatchCanFail,    \* Harmony.Patch が例外を投げうるか（Add の巻き戻し経路）
    Mutant           \* "none" 以外は検査が失敗することを確かめるための壊した版

Ids == 1..MaxIds

VARIABLES
    physical,     \* Harmony が実際に当てているパッチ（ゲーム側の事実）
    states,       \* MethodProfiler._states: Methods -> Ids \cup {None}
    patched,      \* MethodProfiler._patched の値（キーは patchedDom）
    patchedDom,   \* MethodProfiler._patched のキー集合
    leaked,       \* MethodProfiler._leaked
    reg,          \* ProfileRegistry._entries のキー集合
    done,         \* ProfileEntry.Done
    pending,      \* ProfileRegistry._pendingDone
    nextId,       \* ProfileRegistry._nextId
    destroyed,    \* MainThreadPump.OnDestroy 済み
    lastOp,       \* 検査用: 直前のアクション名
    lastReleased  \* 検査用: 直前のアクションで ReleaseMethod を呼んだメソッド

vars == <<physical, states, patched, patchedDom, leaked, reg, done, pending,
          nextId, destroyed, lastOp, lastReleased>>

TypeOK ==
    /\ physical \subseteq Methods
    /\ states \in [Methods -> Ids \cup {None}]
    /\ patched \in [Ids -> SUBSET Methods]
    /\ patchedDom \subseteq Ids
    /\ leaked \subseteq Methods
    /\ reg \subseteq Ids
    /\ done \in [Ids -> BOOLEAN]
    /\ pending \subseteq Ids
    /\ nextId \in 1..(MaxIds + 1)
    /\ destroyed \in BOOLEAN

\* ReleaseMethod を集合 S に呼んだ結果。ok[m] は TryUnpatch(m) の戻り値
Outcomes(S) ==
    IF UnpatchCanFail THEN [S -> BOOLEAN] ELSE {[m \in S |-> TRUE]}

RelPhys(ph, S, ok) == ph \ {m \in S : ok[m]}

RelStates(st, S, ok) ==
    [m \in Methods |->
        IF m \in S /\ (ok[m] \/ Mutant = "release_drops_state_on_failure")
        THEN None ELSE st[m]]

RelLeaked(lk, S, ok) == (lk \ {m \in S : ok[m]}) \cup {m \in S : ~ok[m]}

PatchedMethods(ids) == UNION {patched[i] : i \in ids \cap patchedDom}

Init ==
    /\ physical = {}
    /\ states = [m \in Methods |-> None]
    /\ patched = [i \in Ids |-> {}]
    /\ patchedDom = {}
    /\ leaked = {}
    /\ reg = {}
    /\ done = [i \in Ids |-> FALSE]
    /\ pending = {}
    /\ nextId = 1
    /\ destroyed = FALSE
    /\ lastOp = "init"
    /\ lastReleased = {}

(* MethodProfiler.Add。拒否（二重パッチ・同時数上限）は状態を変えないので省く。 *)
(* Harmony.Patch は例外を投げたとき何も当てていない、と仮定する。             *)
Add(G) ==
    /\ ~destroyed
    /\ nextId <= MaxIds
    /\ (\A m \in G : states[m] = None) \/ Mutant = "add_skips_double_patch_check"
    /\ Cardinality(reg) < MaxProfiles
    /\ LET id == nextId IN
       /\ nextId' = nextId + 1
       /\ lastOp' = "add"
       /\ \/ \* 全オーバーロードに当たった
             /\ physical' = physical \cup G
             /\ states' = [m \in Methods |-> IF m \in G THEN id ELSE states[m]]
             /\ patched' = [patched EXCEPT ![id] = G]
             /\ patchedDom' = patchedDom \cup {id}
             /\ reg' = reg \cup {id}
             /\ done' = [done EXCEPT ![id] = FALSE]
             /\ lastReleased' = {}
             /\ UNCHANGED <<leaked, pending, destroyed>>
          \/ \* D まで当てたあと、次の 1 件で Harmony.Patch が例外を投げた
             /\ PatchCanFail
             /\ \E D \in SUBSET G :
                  /\ D # G
                  /\ LET ph == physical \cup D
                         st == [m \in Methods |-> IF m \in D THEN id ELSE states[m]]
                     IN IF Mutant = "add_skips_rollback"
                        THEN /\ physical' = ph
                             /\ states' = st
                             /\ leaked' = leaked
                             /\ lastReleased' = {}
                        ELSE \E ok \in Outcomes(D) :
                             /\ physical' = RelPhys(ph, D, ok)
                             /\ states' = RelStates(st, D, ok)
                             /\ leaked' = RelLeaked(leaked, D, ok)
                             /\ lastReleased' = D
             /\ UNCHANGED <<patched, patchedDom, reg, done, pending, destroyed>>

(* MethodProfiler.Tick ← ProfileRegistry.Tick。E は frames 消化か行上限で    *)
(* このフレームに Done になった profile。                                    *)
Tick ==
    /\ ~destroyed
    /\ \E E \in SUBSET {i \in reg : ~done[i]} :
         LET newly == IF Mutant \in {"tick_ignores_pending_done", "tick_keeps_pending"}
                      THEN E ELSE pending \cup E
             S == PatchedMethods(newly)
         IN \E ok \in Outcomes(S) :
              /\ done' = [i \in Ids |-> IF i \in E THEN TRUE ELSE done[i]]
              /\ pending' = IF Mutant = "tick_keeps_pending" THEN pending ELSE {}
              /\ physical' = RelPhys(physical, S, ok)
              /\ states' = RelStates(states, S, ok)
              /\ leaked' = RelLeaked(leaked, S, ok)
              /\ patchedDom' = patchedDom \ newly
              /\ lastOp' = "tick"
              /\ lastReleased' = S
              /\ UNCHANGED <<patched, reg, nextId, destroyed>>

(* ProfilePrefix / ProfileFinalizer 内の例外 → MarkPatchError →             *)
(* ProfileRegistry.MarkError。パッチが当たっていて実行されたときだけ起きる。 *)
MarkError(m) ==
    /\ m \in physical
    /\ states[m] # None
    /\ LET id == states[m] IN
       /\ id \in reg
       /\ ~done[id]
       /\ done' = [done EXCEPT ![id] = TRUE]
       /\ pending' = pending \cup {id}
    /\ lastOp' = "mark_error"
    /\ lastReleased' = {}
    /\ UNCHANGED <<physical, states, patched, patchedDom, leaked, reg, nextId, destroyed>>

(* UnpatchOnly(id) のあと ProfileRegistry.Remove(id) *)
UnpatchAndForget(id, op) ==
    LET S == PatchedMethods({id}) IN
    \E ok \in Outcomes(S) :
       /\ physical' = RelPhys(physical, S, ok)
       /\ states' = RelStates(states, S, ok)
       /\ leaked' = RelLeaked(leaked, S, ok)
       /\ patchedDom' = patchedDom \ {id}
       /\ reg' = reg \ {id}
       /\ pending' = IF Mutant = "registry_remove_keeps_pending"
                     THEN pending ELSE pending \ {id}
       /\ lastOp' = op
       /\ lastReleased' = S
       /\ UNCHANGED <<patched, done, nextId, destroyed>>

\* GET /profile/{id} → MethodProfiler.ReadAndAutoRemove（Done のときだけ消す）
Read(id) == ~destroyed /\ id \in reg /\ done[id] /\ UnpatchAndForget(id, "read")

\* DELETE /profile/{id} → MethodProfiler.Remove
Remove(id) == ~destroyed /\ UnpatchAndForget(id, "remove")

(* MethodProfiler.Clear の終了時状態を表す。各メソッドの解除成否は 1 回にまとめる。 *)
ClearAll(op) ==
    LET S == PatchedMethods(Ids)
             \cup (IF Mutant = "clear_skips_leaked_retry" THEN {} ELSE leaked)
    IN \E ok \in Outcomes(S) :
         /\ physical' = RelPhys(physical, S, ok)
         /\ states' = RelStates(states, S, ok)
         /\ leaked' = RelLeaked(leaked, S, ok)
         /\ patchedDom' = {}
         /\ reg' = {}
         /\ pending' = {}
         /\ lastOp' = op
         /\ lastReleased' = S

\* POST /reset → MainThreadPump.Update の IsReset 分岐
Reset == ~destroyed /\ ClearAll("reset") /\ UNCHANGED <<patched, done, nextId, destroyed>>

\* MainThreadPump.OnDestroy（以後 pump job も Tick も走らない）
Destroy ==
    /\ ~destroyed
    /\ destroyed' = TRUE
    /\ IF Mutant = "destroy_skips_clear"
       THEN /\ lastOp' = "destroy"
            /\ lastReleased' = {}
            /\ UNCHANGED <<physical, states, patched, patchedDom, leaked, reg, done, pending, nextId>>
       ELSE /\ ClearAll("destroy")
            /\ UNCHANGED <<patched, done, nextId>>

Next ==
    \/ \E G \in Groups : Add(G)
    \/ Tick
    \/ \E m \in Methods : MarkError(m)
    \/ \E id \in Ids : Read(id) \/ Remove(id)
    \/ Reset
    \/ Destroy

Spec == Init /\ [][Next]_vars

-----------------------------------------------------------------------------
(* 検査する性質 *)

\* 当たっているパッチは必ず _states にある（二重パッチ検知が効き、解除を再試行できる）
PatchIsTracked == \A m \in physical : states[m] # None

\* 当たっているパッチには必ず解除の経路がある（いずれかの profile が持つか、_leaked にある）
PatchHasReleasePath ==
    \A m \in physical : m \in leaked \/ \E i \in patchedDom : m \in patched[i]

\* パッチ所有者は登録中かつ未完了、または次の Tick で解除を試みる pending に属する
OwnerIsLive ==
    \A i \in patchedDom : i \in reg /\ (~done[i] \/ i \in pending)

\* 1 つのメソッドを 2 つの profile が同時に持たない
NoSharedMethod ==
    \A i, j \in patchedDom : i # j => patched[i] \cap patched[j] = {}

\* _states の profile id はそのメソッドを持つ profile を指す（計測値の取り違えが無い）
StateMatchesOwner ==
    \A m \in Methods :
        (states[m] # None /\ m \notin leaked) =>
            (states[m] \in patchedDom /\ m \in patched[states[m]])

\* _pendingDone は登録中の profile だけを指す
PendingInReg == pending \subseteq reg

\* 破棄後に残りうるパッチは、解除に失敗して _leaked にあるものだけ
DestroyLeavesOnlyLeaked == destroyed => (physical \subseteq leaked /\ patchedDom = {})

\* Unpatch が失敗しない世界では、何も漏れず、破棄後にパッチは 1 つも残らない
NothingLeaksWithoutFailure == leaked = {} /\ (destroyed => physical = {})

\* Tick の前に Done だった登録中の profile は、Tick の後にパッチを持たない
\* （解除に失敗したメソッドは _leaked へ移る）
TickReleasesDone ==
    [][lastOp' = "tick" => \A i \in reg : done[i] => i \notin patchedDom']_vars

\* reset と破棄は、それまでに漏れていたパッチの解除を必ず再試行する
ClearRetriesLeaked ==
    [][lastOp' \in {"reset", "destroy"} => leaked \subseteq lastReleased']_vars

=============================================================================
