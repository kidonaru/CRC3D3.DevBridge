// ゲーム内で評価する C# テンプレート。戻り値は `|` 区切りの行指向テキスト（TS 側でパースする）。
// ゲーム側で JSON を手組みしないのは、Mono.CSharp 経由で評価する式の依存を最小に保つため。
// ロジックをここに置くことでゲームを再起動せずに改修できる。
// GameMain.Instance 経由は採らない。CharacterManager / MessageDialogManager は static プロパティで、インスタンス経由だと CS0176 になる。
// ゲームのバージョン更新で名前がずれた場合は eval_csharp で探索して修正する。

/** list_characters がゲーム側の未準備（マネージャー未生成）を表す行。 */
export const NOT_READY_LINE = "notReady";

// 名前は自由文字列なので最後の列に置く（TS 側は先頭 4 列だけを区切る）。改行は行区切りと衝突するため空白にする。
export const LIST_CHARACTERS_CS = `
var _sb = new System.Text.StringBuilder();
var _mgr = GameMain.CharacterManager;
var _list = _mgr == null ? null : _mgr.allCharaList;
if (_list == null) {
    _sb.Append("${NOT_READY_LINE}\\n");
} else {
    for (int _i = 0; _i < _list.Count; _i++) {
        var _m = _list[_i];
        if (_m == null) continue;
        var _st = _m.status;
        var _name = _st == null ? "" : ((_st.lastName ?? "") + " " + (_st.firstName ?? "")).Trim();
        _name = _name.Replace("\\r", " ").Replace("\\n", " ");
        _sb.Append(_i).Append("|")
           .Append(_m.boMAN ? "man" : "maid").Append("|")
           .Append(_m.Visible ? "visible" : "hidden").Append("|")
           .Append(_m.IsBusy ? "busy" : "idle").Append("|")
           .Append(_name).Append("\\n");
    }
}
_sb.ToString()
`.trim();

export const SCENE_INFO_CS = `
var _sb = new System.Text.StringBuilder();
var _scene = UnityEngine.SceneManagement.SceneManager.GetActiveScene();
_sb.Append("scene|").Append(_scene.name).Append("\\n");
var _dlg = GameMain.MessageDialogManager;
_sb.Append("uiBlock|").Append(_dlg == null ? "-" : (_dlg.IsUIBlock ? "true" : "false")).Append("\\n");
var _roots = _scene.GetRootGameObjects();
_sb.Append("rootCount|").Append(_roots.Length).Append("\\n");
foreach (var _go in _roots) _sb.Append("root|").Append(_go.name).Append("|").Append(_go.activeSelf ? "active" : "inactive").Append("\\n");
_sb.ToString()
`.trim();
