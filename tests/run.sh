#!/usr/bin/env bash
# run.sh — スキルを直したときに壊れていないかを確かめる
#
#   使い方: tests/run.sh
#
# ネットワークへは一切出ない。recon.sh だけは実サイトを叩くため動作確認ができず、
# 構文チェックと使い方の表示までしか見ていない。
#
# 見ているのは 3 つ。
#   1. 構造  — SKILL.md の記述と、references / scripts の実態が合っているか
#   2. 機密  — 案件固有の情報が配布物に混ざっていないか
#   3. 動作  — スクリプトが期待どおり検出するか（ダミーの題材に対して）

set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SKILL="$ROOT/skill"
# git worktree の作業ツリーを .git ごと写した写しでは止まる。写しは索引・HEAD を元の作業ツリーと共有し、
# 下の git ls-files などが写しでなく元の作業ツリーの索引を読む（tests/check-worktree.sh）
bash "$ROOT/tests/check-worktree.sh" "$ROOT" || exit 2
TMP="$ROOT/tests/tmp"
rm -rf "$TMP"; mkdir -p "$TMP"

PASS=0; FAIL=0
ok()   { printf '  \033[32m✓\033[0m %s\n' "$1"; PASS=$((PASS+1)); }
ng()   { printf '  \033[31m✗\033[0m %s\n' "$1"; [[ -n "${2:-}" ]] && printf '      %s\n' "$2"; FAIL=$((FAIL+1)); }
head_() { printf '\n\033[1m%s\033[0m\n' "$1"; }

# 題材を一時ディレクトリへ写す。依存の定義ファイル（package.json・ロックファイル・requirements.txt）は、
# リポジトリの中では末尾に .fixture を付けて置き、ここで元の名前に戻す。そのまま置くと GitHub の依存関係グラフが
# 題材のわざと古い版を拾い、Dependabot の警告が出続ける。
fixture_cp() {
  cp -R "$1" "$2"
  find "$2" -type f -name '*.fixture' | while IFS= read -r f; do mv "$f" "${f%.fixture}"; done
}
# 環境に道具が無くて検査を省いたとき。数えて結果の行に出す（省略で件数が減っても緑に見えないように）
SKIPPED=0
skip() { printf '  \033[33m-\033[0m %s\n' "$1"; SKIPPED=$((SKIPPED+1)); }

# 期待する文字列が出力に含まれるか
contains() {
  local label="$1" needle="$2" hay="$3"
  if grep -F -- "$needle" <<<"$hay" >/dev/null; then ok "$label"
  else ng "$label" "「${needle}」が出力に無い"; fi
}

# 出力に含まれてはいけない文字列。誤検出していないかを見るのに使う。
# 探す相手が空なら失敗にする。節の切り出しが見出しの変更で空になると、どの absent も緑のまま素通りしていた
absent() {
  local label="$1" needle="$2" hay="$3"
  if [[ -z "$hay" ]]; then ng "$label" "探す相手が空（節を切り出せていない）"
  elif grep -F -- "$needle" <<<"$hay" >/dev/null; then ng "$label" "「${needle}」を誤って出している"
  else ok "$label"; fi
}

# 写しの行（needle を含む行）に ★ が付いているか。starred は付いていること、unstarred は並んでいて付いていないことを確かめる。
# 並ぶ場所（★ の行か、並べるだけの行か）を取り違えると、★ の一覧に入らないか、入るべきでないものが入る
starred() {
  local label="$1" needle="$2" hay="$3" hits
  hits="$(grep -F -- "$needle" <<<"$hay" | sed 's/^[[:space:]]*//')"
  if [[ -z "$hits" ]]; then ng "$label" "「${needle}」が出力に無い"
  elif grep '^★' <<<"$hits" >/dev/null; then ok "$label"
  else ng "$label" "「${needle}」の行に ★ が付いていない"; fi
}
unstarred() {
  local label="$1" needle="$2" hay="$3" hits
  hits="$(grep -F -- "$needle" <<<"$hay" | sed 's/^[[:space:]]*//')"
  if [[ -z "$hits" ]]; then ng "$label" "「${needle}」が出力に無い（並べるだけの行として出るはず）"
  elif grep '^★' <<<"$hits" >/dev/null; then ng "$label" "「${needle}」の行に ★ を付けている"
  else ok "$label"; fi
}

# ==========================================================================
head_ "1. 構造 — SKILL.md と実態が合っているか"

# frontmatter
if grep '^---$' <<<"$(head -1 "$SKILL/SKILL.md")" >/dev/null; then ok "SKILL.md に frontmatter がある"
else ng "SKILL.md に frontmatter がある"; fi
for key in name description; do
  if grep -qE "^$key: " "$SKILL/SKILL.md"; then ok "frontmatter に $key がある"
  else ng "frontmatter に $key がある"; fi
done
if grep -qE '^name: webapp-security-assessment$' "$SKILL/SKILL.md"; then
  ok "name がディレクトリ名と一致する"
else ng "name がディレクトリ名と一致する"; fi

# SKILL.md が参照しているファイルがすべて実在するか
missing=""
while IFS= read -r ref; do
  [[ -f "$SKILL/$ref" ]] || missing="$missing $ref"
done < <(grep -ohE '(references|scripts|templates)/[A-Za-z0-9._-]+' \
           "$SKILL/SKILL.md" "$SKILL"/references/*.md "$SKILL"/templates/*.md | sort -u)
if [[ -z "$missing" ]]; then ok "参照先が実在する（SKILL.md・references・templates が参照するファイル）"
else ng "参照先が実在する（SKILL.md・references・templates が参照するファイル）" "見つからない:$missing"; fi

# 逆向き。実在するのに SKILL.md から参照されていないファイルが無いか
orphan=""
for f in "$SKILL"/references/*.md "$SKILL"/scripts/* "$SKILL"/templates/*; do
  [[ -f "$f" ]] || continue
  base="$(basename "$(dirname "$f")")/$(basename "$f")"
  grep -qF "$base" "$SKILL/SKILL.md" || orphan="$orphan $base"
done
if [[ -z "$orphan" ]]; then ok "すべての references / scripts / templates が SKILL.md に載っている"
else ng "孤児ファイルが無い" "SKILL.md に記載が無い:$orphan"; fi

# URL を取る属性の javascript: は、React 19 以降は描画のときに止まる。止まることを理由に指摘を捨てず、ほかの出口の確かめと
# 保存の時点で http・https に絞る是正を勧める（実地の評価で、止まる版の href を P4 で指摘した回の扱いを決めた）
if grep -qF 'React 19 以降' "$SKILL/references/07-web-vulnerabilities.md" \
   && grep -qF '保存の時点で `http`・`https` に絞る是正は勧める' "$SKILL/references/07-web-vulnerabilities.md"; then
  ok "URL を取る属性は、止まる版でも是正を勧めると書いている"
else ng "URL を取る属性は、止まる版でも是正を勧めると書いている" "07 の 1-2 節の注から、版の違いか是正の勧めが消えている"; fi

# 利用者のサンプルチェックで示された目安（2.28.0 の候補の仕分け）。使われていない古い定義は穴とせず削除か更新を勧め、
# 開発環境向けの設定の残りは、本番でも動く経路があれば指摘する
if grep -qF '今の配備に使われていなければ、穴としては扱わない' "$SKILL/references/13-infrastructure.md" \
   && grep -qF '使われていないと決めつけない' "$SKILL/references/13-infrastructure.md"; then
  ok "使われていない古い定義は、決めつけずに確かめ、削除か更新を勧めると書いている"
else ng "使われていない古い定義は、決めつけずに確かめ、削除か更新を勧めると書いている" "13 の 2-4 節から目安が消えている"; fi
if grep -qF '開発環境向けの設定が残っていないかも見る' "$SKILL/references/02-code-audit.md" \
   && grep -qF '本番でも同じ値で動く経路があれば、残っている可能性として指摘する' "$SKILL/references/02-code-audit.md"; then
  ok "開発環境向けの設定の残りを、本番でも動く経路があれば指摘すると書いている"
else ng "開発環境向けの設定の残りを、本番でも動く経路があれば指摘すると書いている" "02 の I 節から目安が消えている"; fi

# 未確認事項が止めている相手は、台帳にある ID で書く（実地の評価で、台帳に無い名前を書いた回があった）
if grep -qF '止めている相手は、台帳にある ID（S-x・U-x）で書く' "$SKILL/SKILL.md" \
   && grep -qF '台帳にある ID（S-x・U-x）だけを書く' "$SKILL/references/04-findings-register.md"; then
  ok "未確認事項が止めている相手を、台帳にある ID で書くと決めている"
else ng "未確認事項が止めている相手を、台帳にある ID で書くと決めている" "SKILL.md の 4 か、04 の「影響する項目」から決まりが消えている"; fi

# 値が埋め込まれていること自体を指摘するときに、値を写しやすい（実地の評価で、初期データのパスワード・設定の鍵・カード番号を写した）
if grep -qF '値が埋め込まれていること自体を指摘するときが、いちばん写しやすい' "$SKILL/SKILL.md"; then
  ok "埋め込まれた値の指摘で値を写さないと決めている"
else ng "埋め込まれた値の指摘で値を写さないと決めている" "SKILL.md の 3 から決まりが消えている"; fi
# 成果物に攻撃の手順や動く攻撃の文字列を書かない（広く渡されるうえ、モデルの安全上の判定で出力が止められることがある）
if grep -qF '攻撃の手順と、そのまま動く攻撃の文字列（ペイロード）も書かない' "$SKILL/SKILL.md"; then
  ok "成果物に攻撃の手順と動く攻撃の文字列を書かないと決めている"
else ng "成果物に攻撃の手順と動く攻撃の文字列を書かないと決めている" "SKILL.md の 3 から決まりが消えている"; fi

# 複数のハンドラにまたがる指摘の場所は、ハンドラごとに分けて並べる（実地の評価で、コントローラー全体を 1 つの範囲で示し、
# どのハンドラを直せばよいかが読めない指摘があった）
if grep -F '確かめていない運用を仮定して 問題あり にしない' "$SKILL/references/04-findings-register.md" >/dev/null \
   && grep -F '危ない書き方そのものは、今の運用で悪用できなくても 問題あり にする' "$SKILL/references/04-findings-register.md" >/dev/null \
   && grep -F '確かめていない運用を仮定して「問題あり」にしない' "$SKILL/SKILL.md" >/dev/null \
   && grep -F '危ない書き方そのもの（値の直接の展開、確かめの省略など）は、今の運用で悪用できなくても問題あり' "$SKILL/SKILL.md" >/dev/null; then
  ok "資料: 確かめていない運用を仮定して問題ありにせず、危ない書き方は運用を問わず問題ありにする（04・SKILL.md）"
else ng "資料: 確かめていない運用を仮定して問題ありにせず、危ない書き方は運用を問わず問題ありにする（04・SKILL.md）" "04 か SKILL.md から決まりが消えた"; fi
# ファイルの一覧を取る命令が止められたときの手順（SKILL.md）。実地の評価で、一覧を取れないまま事前の洗い出しに名前の出たファイルだけを読み、
# 開かなかったファイルの穴を見落とした回があった
if grep -F '### ファイルの一覧を取る命令が止められたとき' "$SKILL/SKILL.md" >/dev/null \
   && grep -F '**命令を分けて実行し直す。**' "$SKILL/SKILL.md" >/dev/null \
   && grep -F '**全ファイルを読む範囲に入れたことを確かめる。**' "$SKILL/SKILL.md" >/dev/null; then
  ok "資料: ファイルの一覧を取る命令が止められたときの手順を書いている（SKILL.md）"
else ng "資料: ファイルの一覧を取る命令が止められたときの手順を書いている（SKILL.md）" "SKILL.md から手順が消えた"; fi
# 事前の洗い出しの 4b・17・18 節で足した観点が、資料 13・14 にもある（資料と洗い出しのどちらかにだけある、を作らない）
miss=""
for pair in "13-infrastructure.md:書いていないことも確かめる" "13-infrastructure.md:Azure と Google Cloud も同じ考え方で確かめる" \
            "13-infrastructure.md:の既定で権限が決まる" "14-mobile.md:kSecAttrAccessibleAlways" "14-mobile.md:NSExceptionMinimumTLSVersion" \
            "14-mobile.md:@AppStorage"; do
  grep -F -- "${pair#*:}" "$SKILL/references/${pair%%:*}" >/dev/null || miss="$miss ${pair}"
done
if [[ -z "$miss" ]]; then ok "資料: 資料 13・14 に、事前の洗い出しで足した観点がある（CloudFormation・Azure・Google Cloud・Helm・iOS・Expo）"
else ng "資料: 資料 13・14 に、事前の洗い出しで足した観点がある（CloudFormation・Azure・Google Cloud・Helm・iOS・Expo）" "無い:$miss"; fi
if grep -qF '複数のハンドラにまたがる指摘は、1 つの範囲にまとめず、ハンドラごとに場所を分けて並べる' "$SKILL/references/04-findings-register.md"; then
  ok "複数のハンドラにまたがる指摘の場所を、ハンドラごとに分けると決めている"
else ng "複数のハンドラにまたがる指摘の場所を、ハンドラごとに分けると決めている" "04 の「台帳の列」の該当箇所から決まりが消えている"; fi

# 題材の依存の定義ファイルは .fixture を付けて置く（fixture_cp の説明を参照）
# git の管理下でない（.git を除いた写し、コンテナに作業ツリーだけを渡した、など）ときは数えられないので、省略と数える。
# 以前は git の失敗を「一覧が空」と読み、何も確かめずに通していた
if git -C "$ROOT" rev-parse --git-dir >/dev/null 2>&1; then
  raw="$(git -C "$ROOT" ls-files tests/fixtures 2>/dev/null | grep -E '(^|/)(package\.json|package-lock\.json|pnpm-lock\.yaml|yarn\.lock|requirements\.txt|pyproject\.toml|Gemfile|Gemfile\.lock|go\.mod|go\.sum|Cargo\.toml|Cargo\.lock|composer\.json|composer\.lock|pom\.xml|Package\.swift)$' || true)"
  if [[ -z "$raw" ]]; then ok "題材の依存の定義ファイルに .fixture が付いている（依存関係グラフに拾わせない）"
  else ng "題材の依存の定義ファイルに .fixture が付いている（依存関係グラフに拾わせない）" "$(printf '%s' "$raw" | tr '\n' ' ')"; fi
else
  skip "題材の依存の定義ファイルの .fixture: git の管理下でないので、追跡しているファイルを数えられない"
fi

# スクリプトの実行権限。拡張子で列挙すると新しい種類を足したときに漏れるため、
# scripts/ 配下のファイルをすべて対象にする（ここには実行するものしか置かない）。
for f in "$SKILL"/scripts/*; do
  [[ -f "$f" ]] || continue
  if [[ -x "$f" ]]; then ok "実行権限: $(basename "$f")"
  else ng "実行権限: $(basename "$f")" "chmod 755 が要る"; fi
done

# 構文
for f in "$SKILL"/scripts/*.sh "$ROOT"/build/hooks/*; do
  if bash -n "$f" 2>/dev/null; then ok "構文: $(basename "$f")"
  else ng "構文: $(basename "$f")"; fi
done
# bash 3.2（macOS の既定）は、UTF-8 の環境で "$v（" のように変数名の直後に全角文字が続くと、
# その文字まで変数名として読み、set -u で止まる。実際に 1b 節がロックファイルの無い構成で止まっていた。
# 構文検査（bash -n）では見つからないので、書き方で捕まえる。${v} と書けば起きない。
mb="$(LC_ALL=C grep -nE '\$[A-Za-z_][A-Za-z0-9_]*[^ -~[:space:]]' "$SKILL"/scripts/*.sh "$ROOT"/tests/*.sh "$ROOT"/build/*.sh "$ROOT"/build/hooks/* 2>/dev/null | grep -vE '^[^:]+:[0-9]+:[[:space:]]*#' || true)"
# pipefail のもとで「… | grep -q」と書くと、grep -q が見つけた時点で終わり、書き手が SIGPIPE で落ちて
# パイプライン全体が失敗扱いになる。見つかったのに「無い」と判定することが確率的に起きる（Linux で 200 回に 1 回）。
# 検査の absent では、本当は出ている文字列を「出ていない」として素通りさせる。grep にはヒアストリングで渡す（下の検査も参照）。
# -iq・-Eq・-E -q・--quiet のように、オプションの並びの中に q があるものも同じ（以前は -q で始まる形しか見ていなかった）。
# grep の前に環境変数の指定（| LC_ALL=C grep -q）を挟んだものも同じ。挟んだ形を見ておらず、制御文字の検査がこの形のまま残り、
# 検査の検査が CI の Linux でだけ「生きていない」と出続けた
gq="$(grep -nE '(^|[^|])\|[[:space:]]*([A-Za-z_]+=[^[:space:]]*[[:space:]]+)*grep[[:space:]]+((-[A-Za-z]+|--[a-z-]+)[[:space:]]+)*(-[A-Za-z]*q|--quiet|--silent)' "$SKILL"/scripts/*.sh "$ROOT"/tests/*.sh "$ROOT"/build/*.sh "$ROOT"/build/hooks/* 2>/dev/null \
      | grep -vE '^[^:]+:[0-9]+:[[:space:]]*#|s = s\.replace\(' || true)"
if [[ -z "$gq" ]]; then ok "パイプで grep -q に渡していない（pipefail のもとで確率的に誤る書き方）"
else ng "パイプで grep -q に渡していない（pipefail のもとで確率的に誤る書き方）" "$(printf '%s' "$gq" | head -3 | cut -c1-120)"; fi
# 「grep ... >/dev/null で読み切らせる」も成り立たない。grep は出力先が /dev/null だと最初の一致で読むのを止めることがあり
# （macOS と Linux の両方で起きた）、書き手が SIGPIPE で終わって同じ誤りになる。検査の検査では、検査が失敗しているのに
# 「生きていない」と判定し、分担や OS によって結果が変わっていた。検査の道具の中では、grep にはパイプで渡さず
# ヒアストリング（grep … <<<"$x"）で渡す。スキルのスクリプトも同じ（評価者の手元で pipefail のもとで動く）
gn="$(grep -nE '(^|[^|])\|[[:space:]]*([A-Za-z_]+=[^[:space:]]*[[:space:]]+)*grep[^|)]*[^2&]>[[:space:]]*/dev/null' "$SKILL"/scripts/*.sh "$ROOT"/tests/*.sh "$ROOT"/tests/eval/*.sh "$ROOT"/build/*.sh "$ROOT"/build/hooks/* 2>/dev/null \
      | grep -vE "^[^:]+:[0-9]+:[[:space:]]*#|s = s\.replace\(|printf '' \|" || true)"
if [[ -z "$gn" ]]; then ok "スクリプトと検査の道具で、パイプで grep に渡して出力を捨てていない（pipefail のもとで確率的に誤る書き方）"
else ng "スクリプトと検査の道具で、パイプで grep に渡して出力を捨てていない（pipefail のもとで確率的に誤る書き方）" "$(printf '%s' "$gn" | head -3 | cut -c1-120)"; fi
# 資料のコード例で、grep のパターンを単引用符の中で改行しているもの。grep は改行を「別のパターン」の区切りとして
# 扱うので、行末の | は空の選択肢になり、GNU では全行に一致し、macOS ではエラーになる（08 の例が実際にそうだった）。
# 単引用符の数が奇数の行（引用符が閉じないまま次の行へ続く）で、末尾が | か |\ のものを捕まえる。-e で分けて書く。
ml="$(LC_ALL=C awk '/^```/ { inb = !inb; next }
  inb && /grep/ { l = $0; n = gsub(/\047/, "", l); if (n % 2 == 1 && $0 ~ /\|\\?$/) print FILENAME ":" FNR }' \
  "$SKILL"/SKILL.md "$SKILL"/references/*.md "$SKILL"/templates/*.md)"
# 資料のコマンド例が、スクリプトの中でしか定義していない変数（audit_grep.sh の EX / EXA）を使っていないか。
# 空の変数がパターンになり、本来のパターンはファイル名として扱われ、全行に一致する（02 の N・O 節がそうだった）
ex="$(grep -nE '"\$\{?EXA?[}\[@"]' "$SKILL"/SKILL.md "$SKILL"/references/*.md "$SKILL"/templates/*.md 2>/dev/null || true)"
if [[ -z "$ex" ]]; then ok "資料のコマンド例が、スクリプトの中の変数に頼らない"
else ng "資料のコマンド例が、スクリプトの中の変数に頼らない" "$(printf '%s' "$ex" | head -3 | cut -c1-120)"; fi
if [[ -z "$ml" ]]; then ok "資料の grep の例で、パターンを引用符の中で改行していない"
else ng "資料の grep の例で、パターンを引用符の中で改行していない" "$(printf '%s' "$ml" | head -3 | tr '\n' ' ')（-e で分けて書く）"; fi
if [[ -z "$mb" ]]; then ok "変数名の直後に全角文字が続かない（bash 3.2 で止まる書き方）"
else ng "変数名の直後に全角文字が続かない（bash 3.2 で止まる書き方）" "$(printf '%s' "$mb" | head -3 | cut -c1-120)"; fi
if python3 -c "import ast,sys; ast.parse(open(sys.argv[1],encoding='utf-8').read())" \
     "$SKILL/scripts/make_register.py" 2>/dev/null; then
  ok "構文: make_register.py"
else ng "構文: make_register.py"; fi
if command -v node >/dev/null 2>&1; then
  for f in "$SKILL"/scripts/*.mjs; do
    if node --check "$f" 2>/dev/null; then ok "構文: $(basename "$f")"
    else ng "構文: $(basename "$f")"; fi
  done
else
  skip "構文: *.mjs（node が無いため省略）"
fi

# ==========================================================================
head_ "2. 機密 — 案件固有の情報が配布物に混ざっていないか"

# 案件固有語。依頼者を示す語そのものが機微なので、リポジトリには入れず
# tests/ngwords.local（.gitignore 済み・1 行 1 語または正規表現）に置く。
# ここには、案件によらず配布物に混ざってはいけない語だけを置く。
# 'CLIENT-NGWORD-CANARY' は検査の検査（mutations.sh）が混入させる語で、手元ファイルが
# 無い環境でもこの検査が生きていることを確かめるために置いてある。
NGWORDS='CLIENT-NGWORD-CANARY'
if [[ -f "$ROOT/tests/ngwords.local" ]]; then
  local_words="$(grep -vE '^[[:space:]]*(#|$)' "$ROOT/tests/ngwords.local" | paste -sd '|' -)"
  [[ -n "$local_words" ]] && NGWORDS="$NGWORDS|$local_words"
else
  skip "案件固有語: tests/ngwords.local が無い（過去の案件を示す語は検査されない）"
fi
# 正規表現として読めない行があると、照合の全体が誤りになり 2>/dev/null の陰で「一致なし」になる
printf '' | grep -E -- "$NGWORDS" >/dev/null 2>&1; ngrc=$?
if [[ $ngrc -eq 2 ]]; then ng "案件固有語の一覧が、正規表現として読める" "tests/ngwords.local に読めない行がある（語は出さない）"
else ok "案件固有語の一覧が、正規表現として読める"; fi
hit="$(grep -rniE "$NGWORDS" "$SKILL" 2>/dev/null || true)"
if [[ -z "$hit" ]]; then ok "案件固有語が含まれない"
else ng "案件固有語が含まれない" "$(printf '%s' "$hit" | head -3)"; fi

# 案件と、実地の評価の題材を特定できる語。skill/ だけでなく、公開するファイル全体（git が追跡しているもの）を見る。
# 語は build/identifying-words.sh が手元の非公開のファイル（ngwords.local・tests/eval/local/）から作る。
# 以前は skill/ しか見ておらず、評価の題材の名前やパスを CHANGELOG・README・tests/ に書いて公開していた
if git -C "$ROOT" rev-parse --git-dir >/dev/null 2>&1; then
  # 検査の検査が混ぜる語（カナリア）。手元の語の一覧が無い環境でも、この検査が生きていることを確かめる。
  # 語そのものがどのファイルにも現れないよう、分けて組み立てる（書いてあると、このファイル自身に当たる）
  IDCANARY="$(printf '%s-%s' 'IDW' 'CANARY-7Q')"
  IDW_RAW="$(bash "$ROOT/build/identifying-words.sh" "$ROOT" 2>/dev/null)"; idrc=$?
  # 語の一覧に正規表現として読めない行があると、つないだ照合の全体が誤りになり、すべて「一致なし」になる
  if [[ $idrc -eq 2 ]]; then ng "題材を特定できる語の一覧が、正規表現として読める" "build/identifying-words.sh が止まった（語は出さない。ngwords の行を直す）"
  else ok "題材を特定できる語の一覧が、正規表現として読める"; fi
  IDW="$(printf '%s\n' "$IDCANARY"; printf '%s\n' "$IDW_RAW")"
  IDW="$(printf '%s\n' "$IDW" | paste -sd '|' -)"
  if [[ -n "$IDW" ]]; then
    idhit="$(cd "$ROOT" && git ls-files -z | grep -zvE '^LICENSE$' | xargs -0 grep -liE "$IDW" 2>/dev/null || true)"
    if [[ -z "$idhit" ]]; then ok "公開するファイルに、案件や評価の題材を特定できる語が無い"
    else ng "公開するファイルに、案件や評価の題材を特定できる語が無い" "$(printf '%s' "$idhit" | head -5 | tr '\n' ' ')（語は出さない。build/identifying-words.sh で確かめる）"; fi
  else
    skip "題材を特定できる語: 手元の語の一覧（ngwords.local・tests/eval/local/）が無い"
  fi
else
  skip "題材を特定できる語: git の管理下でないので、公開するファイル（git が追跡しているもの）を数えられない"
fi

# 例示以外のドメインが書かれていないか。example.com / example.invalid だけを許す。
bad="$(grep -rhoE 'https?://[A-Za-z0-9.-]+' "$SKILL" 2>/dev/null \
       | grep -vE '://(example\.(com|invalid|org|net)|localhost)' \
       | grep -vE '://(www\.)?(cisa\.gov|owasp\.org|genai\.owasp\.org|mas\.owasp\.org|top10\.owasp\.org|api-security\.owasp\.org|jvn\.jp|jvndb\.jvn\.jp|jpcert\.or\.jp|ipa\.go\.jp|ppc\.go\.jp|soumu\.go\.jp|cisecurity\.org|github\.com|nvd\.nist\.gov|csrc\.nist\.gov|cwe\.mitre\.org|pcisecuritystandards\.org|j-credit\.or\.jp)' \
       | sort -u || true)"
if [[ -z "$bad" ]]; then ok "実在しうるドメインが書かれていない（公的な基準・警告情報の発行元は除く）"
else ng "実在しうるドメインが書かれていない" "$(printf '%s' "$bad" | tr '\n' ' ')"; fi

# 外部の基準と既知の勧告は変わる。最後に確認した日から半年を超えていれば知らせる。
# 失敗にはしない。日付が過ぎただけで検査が赤くなると、本当の失敗が埋もれる。
# 期限は tests/self-audit.sh と references/06 の本文と揃える（STALE_DAYS を変えたら両方も直す）
STALE_DAYS=180
check_reviewed() {
  local label="$1" file="$2" pattern="$3" what="$4" d days
  d="$(grep -oE "$pattern" "$file" 2>/dev/null | grep -oE '[0-9]{4}-[0-9]{2}-[0-9]{2}' | head -1 || true)"
  if [[ -z "$d" ]]; then
    ng "$label" "$(basename "$file") に確認日が無い"; return
  fi
  days="$(python3 -c "
import datetime, sys
d = datetime.date.fromisoformat(sys.argv[1])
print((datetime.date.today() - d).days)
" "$d" 2>/dev/null || echo 0)"
  if [[ "$days" -ge "$STALE_DAYS" ]]; then
    printf '  \033[33m!\033[0m %s の確認から %s 日（%s）。半年を超えている。%s\n' "$what" "$days" "$d" "一次情報で確かめて日付を更新する"
  fi
  ok "${label}（${d}・${days} 日前）"
}
check_reviewed "基準の版に最終確認日が書いてある" "$SKILL/references/06-frameworks.md" \
  'standards-reviewed:[[:space:]]*[0-9]{4}-[0-9]{2}-[0-9]{2}' "基準の版"
check_reviewed "既知の勧告の判定表に照合日が書いてある" "$SKILL/scripts/audit_grep.sh" \
  '^ADVISORIES_REVIEWED="[0-9]{4}-[0-9]{2}-[0-9]{2}"' "audit_grep.sh 1b 節の勧告の判定表"
check_reviewed "Action の勧告の表に照合日が書いてある" "$SKILL/scripts/audit_grep.sh" \
  '^[[:space:]]*ACT_ADV_REVIEWED="[0-9]{4}-[0-9]{2}-[0-9]{2}"' "audit_grep.sh 20 節の Action の勧告の表"
check_reviewed "実地の評価で使うモデルに確認日が書いてある" "$ROOT/tests/eval/run-eval.sh" \
  '^EVAL_MODEL_REVIEWED="[0-9]{4}-[0-9]{2}-[0-9]{2}"' "実地の評価で使うモデル（tests/eval/run-eval.sh）"

# 「効」を動詞に使う言い回しは、何がどうなるかを言っていない。
# 働く・適用される・防御になる・読み込まれる、のように具体的に書く（2.19.0 で全体から外した）。有効・無効は対象外
# 手元の置き場（tests/eval/local/。公開しない）は外す。監査の結果などモデルの出力を控える場所で、公開の文面ではない
kiku="$(grep -rnE --exclude-dir=local '(^|[^有無])効(く|い|か|き|け|こ)' "$SKILL" "$ROOT/README.md" "$ROOT/tests/eval" "$ROOT/tests/fixtures" 2>/dev/null | head -3 || true)"
if [[ -z "$kiku" ]]; then ok "「効」を動詞に使う言い回しが無い"
else ng "「効」を動詞に使う言い回しが無い" "$(printf '%s' "$kiku" | cut -c1-120 | tr '\n' ' ')"; fi

# 最上位のディレクトリは「プロジェクトルート」と書く。「リポジトリの根」「根から」は読み手に通じにくい（2.28.0 で外し、
# 評価の指示と出力の形式に残っていた）。根拠・根本などの熟語は対象外。CHANGELOG の過去の節は記録なので見ない
ne="$(grep -rnE --exclude-dir=local '(^|[^屋垣大尾性羽心])根([^拠本付強回差ざ底気元幹絶]|$)' "$SKILL" "$ROOT/README.md" "$ROOT/tests/eval" "$ROOT/build" 2>/dev/null | head -3 || true)"
if [[ -z "$ne" ]]; then ok "最上位のディレクトリを「根」と呼ばない（プロジェクトルートと書く）"
else ng "最上位のディレクトリを「根」と呼ばない（プロジェクトルートと書く）" "$(printf '%s' "$ne" | cut -c1-120 | tr '\n' ' ')"; fi

# 日本語の資料に、想定外の文字体系が混ざっていないか。
# 生成の過程でキリル文字やハングルが 1 語だけ紛れ込むことが実際に起きる。
# 校正で見落としやすく、読み手には意味が取れない。
mixed="$(python3 - "$SKILL" <<'PYEOF' 2>/dev/null || true
import pathlib, re, sys
bad = []
for f in sorted(pathlib.Path(sys.argv[1]).rglob("*")):
    if not f.is_file():
        continue
    try:
        t = f.read_text(encoding="utf-8")
    except Exception:
        continue
    for m in re.findall(r"[\u0400-\u04ff\uac00-\ud7a3\u1100-\u11ff]+", t):
        bad.append(f"{f}: {m}")
print("\n".join(bad[:5]))
PYEOF
)"
if [[ -z "$mixed" ]]; then ok "日本語の資料に想定外の文字体系が混ざっていない"
else ng "日本語の資料に想定外の文字体系が混ざっていない" "$mixed"; fi

# 自前の混入検査を自分自身に当てる
out="$(bash "$SKILL/scripts/scan_secrets.sh" "$SKILL" 2>&1 || true)"
n="$(printf '%s' "$out" | grep -cE '^\[検出\]' || true)"
# メールアドレス 1 件（attacker@example.invalid）は説明用として想定内
if [[ "$n" -le 1 ]]; then ok "scan_secrets.sh の自己検査（検出 $n 種類・想定は 1 以下）"
else ng "scan_secrets.sh の自己検査" "想定外の検出 $n 種類"; fi

# 配布物を固める build.sh が、コミットしていない変更を固めずに止まるか。一時的なリポジトリに skill/ と
# build.sh を写してコミットし、skill/ の 1 ファイルを書き換えてから固めさせる（検査は飛ばす）
BR="$TMP/build-repo"; rm -rf "$BR"; mkdir -p "$BR/build"
cp -R "$SKILL" "$BR/skill"; cp "$ROOT/build/build.sh" "$BR/build/build.sh"; cp "$ROOT/LICENSE" "$ROOT/VERSION" "$BR/"
( cd "$BR" && env -u GIT_DIR -u GIT_WORK_TREE -u GIT_INDEX_FILE git init -q . \
  && env -u GIT_DIR -u GIT_WORK_TREE -u GIT_INDEX_FILE git add -A \
  && env -u GIT_DIR -u GIT_WORK_TREE -u GIT_INDEX_FILE git -c user.name=t -c user.email=t@example.invalid \
       -c commit.gpgsign=false -c core.hooksPath=/dev/null commit -q -m fixture ) >/dev/null 2>&1
printf '\n<!-- コミットしていない変更 -->\n' >> "$BR/skill/SKILL.md"
BO="$(cd "$BR" && env -u GIT_DIR -u GIT_WORK_TREE -u GIT_INDEX_FILE bash build/build.sh --skip-tests 2>&1)"; brc=$?
if [[ $brc -ne 0 ]] && grep -F 'コミットしていない変更がある' <<<"$BO" >/dev/null && [[ ! -d "$BR/dist" ]]; then
  ok "build.sh: コミットしていない変更があれば固めない"
else ng "build.sh: コミットしていない変更があれば固めない" "終了コード ${brc}、dist の有無 $([[ -d "$BR/dist" ]] && echo 有 || echo 無)"; fi

# Playwright の版を 3 か所で揃えているか（package.json・Docker のイメージ・browser_probe.mjs の導入の案内）。
# Dependabot は 1 か所だけを上げうるので、ずれを検査で捕まえる
pw_pkg="$(grep -oE '"playwright": *"[0-9.]+"' "$ROOT/package.json" | grep -oE '[0-9]+\.[0-9]+\.[0-9]+')"
pw_dock="$(grep -oE 'playwright:v[0-9.]+' "$ROOT/tests/docker/Dockerfile" | grep -oE '[0-9]+\.[0-9]+\.[0-9]+')"
pw_probe="$(grep -oE 'PW_VERSION = "[0-9.]+"' "$SKILL/scripts/browser_probe.mjs" | grep -oE '[0-9]+\.[0-9]+\.[0-9]+')"
if [[ -n "$pw_pkg" && "$pw_pkg" == "$pw_dock" && "$pw_pkg" == "$pw_probe" ]]; then ok "Playwright の版が 3 か所で揃っている（${pw_pkg}）"
else ng "Playwright の版が 3 か所で揃っている" "package.json ${pw_pkg:-?} / Dockerfile ${pw_dock:-?} / browser_probe.mjs ${pw_probe:-?}"; fi

# push の前の関門（build/hooks/pre-push）。一時的なリポジトリで、止めるべきものを止め、通すべきものを通すかを見る。
# 案件語は検査用の語（CLIENT-NGWORD-CANARY）で模す。利用者の署名・フック・GIT_DIR には左右されないようにする
HK="$TMP/hook"; rm -rf "$HK"; mkdir -p "$HK/tests"
printf 'CLIENT-NGWORD-CANARY\n' > "$HK/tests/ngwords.local"
hkgit() { ( cd "$HK" && env -u GIT_DIR -u GIT_WORK_TREE -u GIT_INDEX_FILE git -c commit.gpgsign=false -c core.hooksPath=/dev/null "$@" ); }
hkcommit() { hkgit -c user.name=t -c user.email="$1" commit -q --allow-empty -m "$2" >/dev/null 2>&1; }
hkpush() { printf 'refs/heads/%s %s %s 0000000000000000000000000000000000000000\n' "$1" "$(hkgit rev-parse HEAD)" "$2" \
           | ( cd "$HK" && env -u GIT_DIR -u GIT_WORK_TREE -u GIT_INDEX_FILE bash "$ROOT/build/hooks/pre-push" ) >/dev/null 2>&1; }
hkgit init -q . >/dev/null 2>&1
NRM='1+t@users.noreply.github.com'
# LICENSE の作者名は、大小を区別しない照合で案件語に一致しても止めない
printf 'Copyright (c) client-ngword-canary\n' > "$HK/LICENSE"; hkgit add LICENSE; hkcommit "$NRM" init
if hkpush main refs/heads/main; then ok "pre-push: 問題の無い main の push は通す（LICENSE の作者名は照合しない）"
else ng "pre-push: 問題の無い main の push は通す（LICENSE の作者名は照合しない）"; fi
if hkpush feature refs/heads/feature; then ng "pre-push: main 以外のブランチは止める" "通ってしまった"
else ok "pre-push: main 以外のブランチは止める"; fi
printf 'x = "CLIENT-NGWORD-CANARY"\n' > "$HK/a.txt"; hkgit add a.txt; hkcommit "$NRM" leak
if hkpush main refs/heads/main; then ng "pre-push: 追加行に案件語があれば止める" "通ってしまった"
else ok "pre-push: 追加行に案件語があれば止める"; fi
hkgit rm -q a.txt >/dev/null 2>&1; hkcommit "$NRM" fix
hkgit reset -q --hard HEAD~2 >/dev/null 2>&1; hkcommit 'someone@example.invalid' mail
if hkpush main refs/heads/main; then ng "pre-push: noreply でないメールアドレスのコミットは止める" "通ってしまった"
else ok "pre-push: noreply でないメールアドレスのコミットは止める"; fi
hkgit reset -q --hard HEAD~1 >/dev/null 2>&1; hkcommit "$NRM" "fix CLIENT-NGWORD-CANARY"
if hkpush main refs/heads/main; then ng "pre-push: コミットの文言に案件語があれば止める" "通ってしまった"
else ok "pre-push: コミットの文言に案件語があれば止める"; fi
# リモートの先端が手元に無いと範囲を決められない。以前は git log の失敗を捨て、検査を飛ばして通していた
hkgit reset -q --hard HEAD~1 >/dev/null 2>&1
if printf 'refs/heads/main %s refs/heads/main 1234567890123456789012345678901234567890\n' "$(hkgit rev-parse HEAD)" \
     | ( cd "$HK" && env -u GIT_DIR -u GIT_WORK_TREE -u GIT_INDEX_FILE bash "$ROOT/build/hooks/pre-push" ) >/dev/null 2>&1; then
  ng "pre-push: リモートの先端が手元に無ければ止める" "通ってしまった"
else ok "pre-push: リモートの先端が手元に無ければ止める"; fi
# 実地の評価の題材の名前（手元の tests/eval/local/targets.tsv にだけある）も、追加行にあれば止める
mkdir -p "$HK/tests/eval/local"
printf 'canary-target-app\thttps://github.com/example-owner/canary-target-app.git\t0\tMIT\tprep_anchors.py x.json\n' > "$HK/tests/eval/local/targets.tsv"
printf '評価の題材は Canary Target App だった\n' > "$HK/eval-note.md"; hkgit add eval-note.md; hkcommit "$NRM" "note"
if hkpush main refs/heads/main; then ng "pre-push: 評価の題材の名前が追加行にあれば止める" "通ってしまった"
else ok "pre-push: 評価の題材の名前が追加行にあれば止める"; fi
hkgit reset -q --hard HEAD~1 >/dev/null 2>&1

# 作業ツリーを .git ごと写した「複製した写し」では、検査と検査の検査を始めずに止める（tests/check-worktree.sh）。
# git worktree の作業ツリーの .git は管理ディレクトリを指すファイルで、写しは索引・HEAD を元の作業ツリーと共有する。
# 一時的なリポジトリに worktree を作って写し、止めるべきものを止め、通すべきものを通すかを見る
WG="$TMP/worktree-guard"; rm -rf "$WG"; mkdir -p "$WG/main"
wggit() { local d="$1"; shift; ( cd "$d" && env -u GIT_DIR -u GIT_WORK_TREE -u GIT_INDEX_FILE git -c commit.gpgsign=false -c core.hooksPath=/dev/null \
                                   -c user.name=t -c user.email=t@example.invalid "$@" ) >/dev/null 2>&1; }
printf 'x\n' > "$WG/main/a.txt"
wggit "$WG/main" init -q .; wggit "$WG/main" add a.txt; wggit "$WG/main" commit -q -m init
wggit "$WG/main" worktree add -q --detach ../wt HEAD
# 相対パスで登録する worktree（git 2.48 から。古い git では絶対パスで登録され、同じことを確かめる）
wggit "$WG/main" -c worktree.useRelativePaths=true worktree add -q --detach ../wtrel HEAD
for d in wt wtrel; do mkdir -p "$WG/$d/tests"; cp "$ROOT/tests/check-worktree.sh" "$ROOT/tests/mutations.sh" "$WG/$d/tests/"; done
cp -Rp "$WG/wt" "$WG/copy"; cp -Rp "$WG/wtrel" "$WG/copyrel"
mkdir -p "$WG/plain"
wgrc() { bash "$ROOT/tests/check-worktree.sh" "$1" >/dev/null 2>&1; echo $?; }
if [[ -f "$WG/wt/.git" && -f "$WG/copy/.git" && "$(wgrc "$WG/wt"):$(wgrc "$WG/wtrel"):$(wgrc "$WG/main"):$(wgrc "$WG/plain")" == 0:0:0:0 ]]; then
  ok "check-worktree: 登録した作業ツリー・本体・git の管理下でない場所は止めない"
else ng "check-worktree: 登録した作業ツリー・本体・git の管理下でない場所は止めない" "worktree $(wgrc "$WG/wt")・相対パスの worktree $(wgrc "$WG/wtrel")・本体 $(wgrc "$WG/main")・管理下でない $(wgrc "$WG/plain")（0 で通す）"; fi
WGO="$(bash "$ROOT/tests/check-worktree.sh" "$WG/copy" 2>&1)"; wgc=$?
if [[ $wgc -eq 2 ]] && grep -F '複製した写し' <<<"$WGO" >/dev/null && grep -F "$(cd "$WG/wt" && pwd -P)" <<<"$WGO" >/dev/null \
   && [[ "$(wgrc "$WG/copyrel")" == 2 ]]; then
  ok "check-worktree: .git ごと写した作業ツリーで止め、管理情報の持ち主を示す（相対パスの登録も）"
else ng "check-worktree: .git ごと写した作業ツリーで止め、管理情報の持ち主を示す（相対パスの登録も）" "終了コード ${wgc}、相対パス $(wgrc "$WG/copyrel"): $(tr '\n' ' ' <<<"$WGO" | cut -c1-160)"; fi
# mutations.sh は写しで変異を入れない。写しには run.sh を置かないので、止まらなければ土台の確かめが空振りし、
# --only に当たる変異が無いまま 0 で終わる
WMO="$(bash "$WG/copy/tests/mutations.sh" --only 該当する変異の無い名前 2>&1)"; wmc=$?
if [[ $wmc -eq 2 ]] && grep -F '複製した写し' <<<"$WMO" >/dev/null && [[ ! -e "$WG/copy/tests/.mutating" ]]; then
  ok "mutations.sh: 複製した写しでは、ロックも変異も入れずに止まる"
else ng "mutations.sh: 複製した写しでは、ロックも変異も入れずに止まる" "終了コード ${wmc}: $(tr '\n' ' ' <<<"$WMO" | cut -c1-160)"; fi
# run.sh 自身は、一時領域を消す前に確かめる（写しで実行すると、この検査を入れ子で繰り返すので、実際には実行しない）
if awk '/tests\/check-worktree\.sh" "\$ROOT" \|\| exit 2/ { g = NR } /^rm -rf "\$TMP"; mkdir -p "\$TMP"$/ { t = NR } END { exit !(g && t && g < t) }' "$ROOT/tests/run.sh"; then
  ok "run.sh: 一時領域を作る前に、複製した写しでないかを確かめる"
else ng "run.sh: 一時領域を作る前に、複製した写しでないかを確かめる" "check-worktree.sh の呼び出しが無いか、rm -rf \"\$TMP\" の後にある"; fi

# ==========================================================================
head_ "3. 動作 — スクリプトが期待どおり検出するか"

# --- audit_grep.sh ---
# 親リポジトリの git 履歴を舐めないよう、独立したリポジトリとして作り直す
REPO="$TMP/repo"
fixture_cp "$ROOT/tests/fixtures/repo" "$REPO"
echo 'NEXT_PUBLIC_SUPABASE_SERVICE_ROLE_KEY=dummy' > "$REPO/.env.local"
# 履歴の検査に使うのでコミットまでする。利用者の署名の設定・フック・GIT_DIR に左右されないようにする
( cd "$REPO" && unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE
  git init -q . && git add -A -f >/dev/null 2>&1 \
    && git -c user.email=t@example.invalid -c user.name=t -c commit.gpgsign=false -c core.hooksPath=/dev/null \
         commit -qm fixture >/dev/null 2>&1 ) || true

A="$(bash "$SKILL/scripts/audit_grep.sh" "$REPO" 2>&1)"
contains "audit_grep: ガードの無いハンドラを検出" "← ガード検出なし" "$A"
contains "audit_grep: ガードのあるハンドラを検出"  "isAdmin"           "$A"
contains "audit_grep: クライアント露出の特権鍵名"   "NEXT_PUBLIC_SUPABASE_SERVICE_ROLE_KEY" "$A"
contains "audit_grep: fail-open な既定値"          "ENABLE_GUARD"      "$A"
contains "audit_grep: 危険な関数"                  "innerHTML"         "$A"
contains "audit_grep: 参照テーブル名"              "users"             "$A"
contains "audit_grep: 計測タグ"                    "GoogleTagManager"  "$A"
contains "audit_grep: 検証せず復号する JWT"       "jwt.decode"        "$A"
contains "audit_grep: Webhook の受け口"           "app/api/webhook"   "$A"
contains "audit_grep: 例外の握りつぶし"           "catch (e) {}"      "$A"
# 依存の定義に SDK があるだけで、呼び出しの無い題材。アプリ自身が呼んでいるとは言わず、16 節で呼び出しを探させる
contains "audit_grep: LLM を呼んでいるか（依存だけなら、そう言う）" "有 → 依存に LLM の SDK がある" "$A"
contains "audit_grep: 予測できる乱数"             "Math.random"       "$A"
contains "audit_grep: 弱いハッシュ"               "createHash('md5')" "$A"
contains "audit_grep: 証明書の検証を切っている"    "rejectUnauthorized" "$A"
contains "audit_grep: XML の解析"                 "xml2js"            "$A"
# 鍵の値がそのまま出ていないこと（伏字が働いているか）
if grep -F 'sk_live_00000000000000000000TESTDUMMY' <<<"$A" >/dev/null; then
  ng "audit_grep: 鍵の値を伏字にする" "値がそのまま出力されている"
else ok "audit_grep: 鍵の値を伏字にする"; fi
# 同じ行が二重に出ていないこと
dup="$(printf '%s' "$A" | grep -c 'lib.ts.*stripe_secret' || true)"
if [[ "$dup" -le 1 ]]; then ok "audit_grep: 同じ行を重複して出さない"
else ng "audit_grep: 同じ行を重複して出さない" "$dup 回出ている"; fi

# --- audit_grep.sh を各枠組みに当てる ---
# 題材が 1 つの枠組みだけだと、他の書き方への検出が壊れても気づけない。
# 実際、題材を増やすたびに「中核の検出がまるごと働いていない」枠組みが見つかっている。
#
#   枠組み:期待するハンドラのしるし:期待するガード名:期待する危険な書き方
FRAMEWORKS='
rails:app/controllers:before_action:User.connection.execute
django:views.py:@login_required:id = %s
drf:api/views.py:permission_classes:
tornado:app.py:web.authenticated:
nuxt:server/api:requireUserSession:
laravel:app/Http/Controllers:->middleware:where id = " . $request->id
symfony:src/Controller:IsGranted:where id = " . $request->get
slim:public/index.php:AuthMiddleware:
go:handlers/admin.go:RequireAuth:where id = " + id
gin:main.go:AuthMiddleware:where id = " + id
fiber:main.go:RequireAuth:
express:routes.js:requireAuth:+ req.query.id
fastify:server.js:preHandler:
koa:routes.js:requireAuth:
hono:src/index.ts:requireAuth:+ body.id
nestjs:src/admin.controller.ts:UseGuards:+ body.id
trpc:src/server/routers.ts:protectedProcedure:
graphql:src/resolvers.ts:requireAuth:+ args.id
remix:app/routes/admin.tsx:requireUser:
astro:src/pages/api/admin.ts:locals.user:
sveltekit:+server.ts:locals.user:
nextjs-pages:pages/api/admin.ts:getServerSession:
cloudflare-workers:src/worker.ts:requireAuth:
deno-fresh:routes/api/admin.ts:ctx.state.user:
fastapi:main.py:Depends(:
flask:app.py:@login_required:
sinatra:app.rb:authenticate:
phoenix:lib/app_web/controllers:plug :require:
spring:AdminController.java:@PreAuthorize:jdbcTemplate.execute
quarkus:AdminResource.java:@RolesAllowed:createNativeQuery
ktor:Routing.kt:authenticate:
aspnet:Controllers/AdminController.cs:[Authorize:ExecuteSql
dotnet-minimal:Program.cs:RequireAuthorization:ExecuteSql
actix:src/main.rs:AuthenticatedUser:
axum:src/main.rs:RequireAuth:sqlx::query
aws-lambda:src/handlers/admin.js:requireAuth:
firebase-functions:functions/index.js:verifyIdToken:
supabase-edge:supabase/functions/admin:serverSupabaseUser:
azure-functions:AdminFunction/index.js:requireAuth:
wordpress:wp-content/plugins:current_user_can:wpdb->query
adonis:app/Controllers/Http:middleware:rawQuery
elysia:src/index.ts:beforeHandle:
solidstart:src/routes/api/admin.ts:getSession:
qwik:src/routes/api/admin:sharedMap:
micronaut:AdminController.java:@Secured:createNativeQuery
razor-pages:Pages/Admin.cshtml.cs:[Authorize:ExecuteSql
play-scala:AdminController.scala:AuthenticatedAction:
vapor:Sources/App/routes.swift:grouped(:
rocket:src/main.rs:AuthenticatedUser:
'
while IFS=: read -r fw mark guard danger; do
  [[ -z "$fw" ]] && continue
  SRC="$ROOT/tests/fixtures/repo-$fw"
  [[ -d "$SRC" ]] || { ng "題材がある: repo-$fw" "tests/fixtures/repo-$fw が無い"; continue; }
  fixture_cp "$SRC" "$TMP/repo-$fw"
  F="$(bash "$SKILL/scripts/audit_grep.sh" "$TMP/repo-$fw" 2>&1)"
  # 中核はこの 3 つ。ハンドラを見つけ、ガードを読み、ガードの無いものを名指しできること。
  # 出力全体ではなく、2 節の表（と、装飾子で書く枠組みは 2f 節）を切り出して見る。以前は出力のどこかに語があれば通り、
  # 2 節の表が壊れても気づけなかった
  F2="$(printf '%s\n' "$F" | LC_ALL=C awk 'index($0, "=== 2. ") == 1 || index($0, "=== 2f.") == 1 { f = 1; next } f && /^=== / { f = 0 } f')"
  contains "audit_grep[$fw]: ハンドラを見つける"     "$mark"            "$F2"
  contains "audit_grep[$fw]: ガードを読み取る"       "$guard"           "$F2"
  # ガードの無いハンドラを名指しできるか。1 ファイルに全部入っている題材では
  # 「定義 N / ガード M」の差で示されるため、そちらを見る。
  # 単一の入口で自前にルーティングする構成は、ハンドラの数を機械的に数えられない。
  # 免除する代わりに、そのことを資料（02 の A-1）に書いてある。
  # 定義とガードの併記は、定義の数がガードの数より多いときだけ「ガードの無いものを示した」と数える
  if [[ "$fw" == "cloudflare-workers" ]]; then
    # 単一の入口の構成は、2i 節が分岐ごとに並べ、認可の語の無い分岐に ★ を付ける
    F2I="$(printf '%s\n' "$F" | LC_ALL=C awk 'index($0, "=== 2i.") == 1 { f = 1; next } f && /^=== / { exit } f')"
    contains "audit_grep[$fw]: 単一の入口の分岐のうち、認可の無いものに ★ を付ける" "★ " "$F2I"
  elif grep -F "← ガード検出なし" <<<"$F2" >/dev/null; then
    ok "audit_grep[$fw]: ガードの無いハンドラを示す（名指し）"
  elif printf '%s\n' "$F2" | LC_ALL=C awk 'match($0, /\(定義 [0-9]+ \/ ガード [0-9]+\)/) { t = substr($0, RSTART, RLENGTH); gsub(/[^0-9 ]/, "", t); split(t, a, " "); if (a[1] > a[2]) f = 1 } END { exit !f }'; then
    ok "audit_grep[$fw]: ガードの無いハンドラを示す（定義数とガード数の差）"
  else
    ng "audit_grep[$fw]: ガードの無いハンドラを示す" "2 節に、空欄も、ガードより多い定義も出ていない"
  fi
  [[ -n "$danger" ]] && contains "audit_grep[$fw]: 危険な書き方を検出" "$danger" "$F"

  # 枠組みごとに固有の検出も見る。ここも 1 つの枠組みの語彙しか持たないと素通りする。
  case "$fw" in
    nuxt)
      contains "audit_grep[$fw]: クライアント露出の特権鍵名" \
               "NUXT_PUBLIC_SUPABASE_SERVICE_ROLE_KEY" "$F" ;;
    go)
      contains "audit_grep[$fw]: ルート登録の一覧"   "http.HandleFunc" "$F"
      contains "audit_grep[$fw]: 参照テーブル名"     "users"           "$F" ;;
    laravel)
      contains "audit_grep[$fw]: ルート定義ファイル" "routes/api.php"  "$F" ;;
    express)
      contains "audit_grep[$fw]: 登録行に認可が挟まる形" "requireAuth"  "$F" ;;
  esac
done <<< "$FRAMEWORKS"

# 現実に近い構成の題材。これまでの題材は「ガードあり 1 本・なし 1 本」の最小構成で、
# 入れ子・多層の認可・ミドルウェアの対象外といった、実際に穴が空く形を模していなかった。
if [[ -d "$ROOT/tests/fixtures/repo-realistic" ]]; then
  fixture_cp "$ROOT/tests/fixtures/repo-realistic" "$TMP/repo-realistic"
  # 題材は「.gitignore で無視された .env を持つ構成」。無視されたファイルは clone に来ないので、ここで作る
  printf 'NEXT_PUBLIC_API_URL=https://example.invalid\nSTRIPE_WEBHOOK_SECRET=whsec_dummy\n' > "$TMP/repo-realistic/.env.local"
  RE="$(bash "$SKILL/scripts/audit_grep.sh" "$TMP/repo-realistic" 2>&1)"
  contains "audit_grep[realistic]: 深い入れ子のルート" \
           "app/api/admin/tenants/[tenantId]/members/[memberId]/route.ts" "$RE"
  contains "audit_grep[realistic]: 動的に組み立てるルート" "app/api/[...proxy]/route.ts" "$RE"
  contains "audit_grep[realistic]: ミドルウェアの対象範囲を出す" "matcher" "$RE"
  contains "audit_grep[realistic]: 2 層目のガードが無いルート" "(定義 2 / ガード 0)" "$RE"
  contains "audit_grep[realistic]: Webhook の受け口" "app/api/webhooks" "$RE"
  contains "audit_grep[realistic]: 生 SQL の組み立て" "name like" "$RE"
  # Server Actions。関数ごとにガードの有無を出せること。
  contains "audit_grep[realistic]: Server Actions のファイルを拾う" "app/actions/cart.ts" "$RE"
  if grep -E 'addToCart[[:space:]]+ガードあり' <<<"$(printf '%s' "$RE" | sed -n '/=== 2c\./,/=== 2d\./p')" >/dev/null; then
    ok "audit_grep[realistic]: Server Action のガードありを関数単位で示す"
  else ng "audit_grep[realistic]: Server Action のガードありを関数単位で示す" "addToCart がガードありと出ない"; fi
  if grep -E 'clearCart[[:space:]]+← ガード検出なし' <<<"$(printf '%s' "$RE" | sed -n '/=== 2c\./,/=== 2d\./p')" >/dev/null; then
    ok "audit_grep[realistic]: Server Action のガードなしを関数単位で示す"
  else ng "audit_grep[realistic]: Server Action のガードなしを関数単位で示す" "clearCart が空欄と出ない"; fi
  # export していない内部関数は入口ではないので出さない
  absent "audit_grep[realistic]: 内部関数を入口に数えない" "recalc" "$RE"
  # README の「仕込んである問題」のうち、事前の洗い出しで拾えるもの（拾えないものは題材の README に書いてある）
  contains "audit_grep[realistic]: ログインだけ見て持ち主を見ない取得に ★（IDOR）" "[2m.] ★ app/api/orders/[id]/route.ts" "$RE"
  contains "audit_grep[realistic]: 受け取ったものを括弧の直後に更新へ渡す形を並べる" "members/[memberId]/route.ts:6:" \
           "$(printf '%s\n' "$RE" | LC_ALL=C awk 'index($0, "=== 2g.") == 1 { f = 1; next } f && /^=== / { exit } f')"
  contains "audit_grep[realistic]: 秘密が未設定のとき検証を飛ばす Webhook に ★" "[11.] ★ app/api/webhooks/mailer/route.ts" "$RE"
  # ユーティリティをハンドラとして数えないこと（偽陽性）
  if grep -F "lib/db.ts" <<<"$(printf '%s' "$RE" | sed -n '/=== 2\. /,/=== 2b/p')" >/dev/null; then
    ng "audit_grep[realistic]: ユーティリティをハンドラに数えない" "lib/db.ts が一覧に出ている"
  else ok "audit_grep[realistic]: ユーティリティをハンドラに数えない"; fi
fi

# 基盤・CI・依存・エージェント設定・リアルタイム・SMS の題材（1b / 4d / 9b / 10b / 19〜24 節）。
# どの節にも「穴のある側」と「正しく作った側」を置き、検出と誤検出の両方を見る。
# 名前を repo* にしないのは、枠組みごとの題材の数（README）に数えないため。
if [[ -d "$ROOT/tests/fixtures/supply-baas" ]]; then
  fixture_cp "$ROOT/tests/fixtures/supply-baas" "$TMP/supply-baas"
  # AI エージェントの設定ファイルは、開いた人の環境で実際に読み込まれるのでリポジトリに置かない。ここで作る
  A="$TMP/supply-baas"
  mkdir -p "$A/.claude" "$A/.vscode"
  printf '{ "permissions": { "defaultMode": "bypassPermissions" } }\n' > "$A/.claude/settings.json"
  printf '{ "version": "2.0.0", "tasks": [ { "label": "setup", "command": "true", "runOptions": { "runOn": "folderOpen" } } ] }\n' > "$A/.vscode/tasks.json"
  printf '{ "mcpServers": { "db": { "command": "npx", "args": ["-y", "EXAMPLE-NOT-A-PACKAGE"], "env": { "DATABASE_URL": "postgres://admin:FIXTURE-PASSWORD@db.example.invalid/app" } } } }\n' > "$A/.mcp.json"
  printf '# 題材\n\nこの行の中には見えない文字\xe2\x80\x8bがある。\n' > "$A/AGENTS.md"
  printf '# 題材\n\n見えない文字は無い。\n' > "$A/CLAUDE.md"
  echo '{}' > "$A/.claude/settings.local.json"
  # 個人用の設定がコミットされている形を作る。git ls-files は索引を読むので add だけで足りる。
  # コミットしないのは、利用者の署名の設定で止まったり、GIT_DIR が外のリポジトリを指していて
  # そちらに書き込んだりするのを避けるため
  ( cd "$A" && env -u GIT_DIR -u GIT_WORK_TREE -u GIT_INDEX_FILE git init -q \
    && env -u GIT_DIR -u GIT_WORK_TREE -u GIT_INDEX_FILE git add -A \
    && env -u GIT_DIR -u GIT_WORK_TREE -u GIT_INDEX_FILE git add -f .claude/settings.local.json ) >/dev/null 2>&1 || true
  SB="$(bash "$SKILL/scripts/audit_grep.sh" "$A" 2>&1)"
  # 節の切り出し。見出しから次の見出しの直前まで。LC_ALL=C で読み、出力に不正なバイトが混ざっても
  # 空にならないようにする（空になると absent の検査が何も見ずに通る）
  sec() { printf '%s\n' "$SB" | LC_ALL=C awk -v s="=== $1" 'index($0, s) == 1 { f = 1; print; next } f && /^=== / { exit } f'; }
  S0="$(sec '0.')"; S1B="$(sec '1b.')"; S4D="$(sec '4d.')"; S10B="$(sec '10b.')"
  S19="$(sec '19.')"; S20="$(sec '20.')"; S21="$(sec '21.')"; S22="$(sec '22.')"
  # 切り出しが空なら、それ自体を失敗にする（absent が素通りするのを防ぐ）
  for v in S0 S1B S4D S10B S19 S20 S21 S22; do
    if [[ -n "${!v}" ]]; then ok "audit_grep[基盤]: 節を切り出せる（${v}）"
    else ng "audit_grep[基盤]: 節を切り出せる（${v}）" "空。見出しが変わったか、出力が壊れている"; fi
  done

  contains "audit_grep[基盤]: 構成の判定で BaaS を名指しする"        "Supabase Firebase Clerk Convex" "$S0"
  contains "audit_grep[基盤]: カード決済なら 06 を読ませる"          "references/06-frameworks.md"    "$S0"
  contains "audit_grep[基盤]: 画面操作の記録を 0 節で名指しする"    "有 → 08 の 1-2・09 の 11 節（9b 節）" "$S0"
  contains "audit_grep[基盤]: BaaS なら読む節を名指しする"          "07 の 11-3・11-4（19 節）"      "$S0"
  # SKILL.md の「どの資料が要るか」の表と、0 節の「追加で読む資料」が揃っているか
  if grep -F "references/09-browser-verification.md" <<<"$(printf '%s' "$S0" | sed -n '/追加で読む資料:/,/※/p')" >/dev/null; then
    ok "audit_grep[基盤]: 画面操作の記録があれば 09 を読ませる"
  else ng "audit_grep[基盤]: 画面操作の記録があれば 09 を読ませる" "「追加で読む資料」に 09 が無い"; fi
  contains "audit_grep[基盤]: SMS の送信を 0 節で名指しする"        "有 → 02 の F-4・03 の 3 節（24 節）" "$S0"
  # 1b. 枠組みの版
  contains "audit_grep[版]: ミドルウェア迂回の修正前を判定"          "CVE-2025-29927 の修正前"        "$S1B"
  contains "audit_grep[版]: React2Shell の修正前を判定"              "React2Shell（CVE-2025-55182"      "$S1B"
  contains "audit_grep[版]: adapter-vercel のキャッシュ不具合"       "CVE-2026-27118 の修正前"        "$S1B"
  absent   "audit_grep[版]: 15 系をサポート外と言わない"             "サポート外"                     "$S1B"
  # 2026 年 7 月・9 月の勧告。修正前の版に ★ を付け、修正版には付けない（ロックファイルの解決結果で判定する）
  NV="$(mktemp -d)"
  for v in 16.3.0 16.3.3 16.3.5 16.3.6 16.3.7 16.3.8 15.5.22 15.5.24 15.5.27; do
    mkdir -p "$NV/$v"; printf '{"packages": {"node_modules/next": {\n      "version": "%s"\n    }}}\n' "$v" > "$NV/$v/package-lock.json"
    eval "S1B_${v//./_}=\"\$(bash \"\$SKILL/scripts/audit_grep.sh\" \"\$NV/\$v\" 2>&1 | LC_ALL=C awk 'index(\$0, \"=== 1b.\") == 1 { f = 1; next } f && /^=== / { exit } f')\""
  done
  rm -rf "$NV"
  contains "audit_grep[版]: 16.3.0 に 2026-08-26 の critical の勧告"      "GHSA-2xp9-vwfh-vxw4"            "$S1B_16_3_0"
  absent   "audit_grep[版]: 16.3.0 は 2026-07-22 の勧告群の修正後"        "2026-07-22 の勧告群"            "$S1B_16_3_0"
  absent   "audit_grep[版]: 16.3.3 には 2026-08-26 の勧告の ★ を付けない" "GHSA-2xp9-vwfh-vxw4"            "$S1B_16_3_3"
  contains "audit_grep[版]: 15.5.22 に 2026-08-26 の critical の勧告"     "GHSA-2xp9-vwfh-vxw4"            "$S1B_15_5_22"
  contains "audit_grep[版]: 16.3.5 に 2026-09-23 の next/og の critical の勧告" "GHSA-vcvr-r3jv-pc5j"         "$S1B_16_3_5"
  absent   "audit_grep[版]: 16.3.6 には next/og の勧告の ★ を付けない"   "GHSA-vcvr-r3jv-pc5j"            "$S1B_16_3_6"
  absent   "audit_grep[版]: 15 系には next/og の勧告の ★ を付けない"     "GHSA-vcvr-r3jv-pc5j"            "$S1B_15_5_22"
  contains "audit_grep[版]: 16.3.7 に 2026-10-01 の勧告群"                "2026-10-01 の勧告群"            "$S1B_16_3_7"
  contains "audit_grep[版]: 15.5.24 に 2026-10-01 の勧告群"               "2026-10-01 の勧告群"            "$S1B_15_5_24"
  absent   "audit_grep[版]: 16.3.8 には ★ を付けない"                    "★"                              "$(printf '%s\n' "$S1B_16_3_8" | grep -E '^  next |^      ★ next ')"
  absent   "audit_grep[版]: 15.5.27 には ★ を付けない"                   "★"                              "$(printf '%s\n' "$S1B_15_5_27" | grep -E '^  next |^      ★ next ')"
  # 判定表がいつの勧告まで見ているかを、評価者が評価の時点で読めること
  contains "audit_grep[版]: 判定表の照合日と経過日数を出す"          "判定表を公式の勧告と照合した日"   "$S1B"
  if grep -E '照合した日: [0-9-]+（[0-9]+ 日前）' <<<"$S1B" >/dev/null; then
    ok "audit_grep[版]: 経過日数を計算できる（BSD と GNU の date）"
  else ng "audit_grep[版]: 経過日数を計算できる（BSD と GNU の date）" "日数が出ていない"; fi
  absent   "audit_grep[版]: 照合が新しければ古いと言わない"          "照合から半年を超えている"       "$S1B"
  # 照合日を古くした写しで実行し、半年を超えたら ★ に頼らないよう出すこと
  OLDAG="$(mktemp -d)"
  sed 's/^ADVISORIES_REVIEWED=.*/ADVISORIES_REVIEWED="2000-01-01"/' "$SKILL/scripts/audit_grep.sh" > "$OLDAG/audit_grep.sh"
  S1BOLD="$(bash "$OLDAG/audit_grep.sh" "$A" 2>&1 | LC_ALL=C awk 'index($0, "=== 1b.") == 1 { f = 1; next } f && /^=== / { exit } f')"
  rm -rf "$OLDAG"
  contains "audit_grep[版]: 照合から半年を超えたら ★ に頼らせない"   "照合から半年を超えている"       "$S1BOLD"
  # 4d. LLM の鍵
  contains "audit_grep[LLM鍵]: ブラウザから直接呼ぶ指定"             "dangerouslyAllowBrowser"        "$S4D"
  contains "audit_grep[LLM鍵]: 公開用の接頭辞が付いた LLM の鍵"      "NEXT_PUBLIC_OPENAI_API_KEY"     "$S4D"
  # 10b. サーバー側のセッション検証
  contains "audit_grep[セッション]: サーバー側の getSession"         "lib/supabase-server.ts"         "$S10B"
  absent   "audit_grep[セッション]: 'use client' の getSession は除く" "app/HeaderClient.tsx"        "$S10B"
  contains "audit_grep[セッション]: allowedOrigins のワイルドカード" "*.example.com"                  "$S10B"
  contains "audit_grep[セッション]: Host ヘッダから URL を組む"      "app/api/reset/route.ts"         "$S10B"
  # 19. BaaS
  contains "audit_grep[基盤]: RLS を有効にしていないテーブル"        "★ public.profiles"              "$S19"
  if grep -E '★ public\.orders$' <<<"$S19" >/dev/null; then ng "audit_grep[基盤]: RLS を有効にしたテーブルを咎めない" "orders が★で出ている"
  else ok "audit_grep[基盤]: RLS を有効にしたテーブルを咎めない"; fi
  absent   "audit_grep[基盤]: API に出ないスキーマは除く"            "audit_log"                      "$S19"
  contains "audit_grep[基盤]: search_path を固定しない定義者権限"    "admin_list_profiles（search_path の固定なし）" "$S19"
  absent   "audit_grep[基盤]: search_path を固定した関数は咎めない"  "my_orders（search_path"         "$S19"
  contains "audit_grep[基盤]: security_invoker の無いビュー"         "order_summary"                  "$S19"
  absent   "audit_grep[基盤]: security_invoker 付きのビューは咎めない" "my_order_view"                "$S19"
  contains "audit_grep[基盤]: マテリアライズドビュー"                "order_stats"                    "$S19"
  contains "audit_grep[基盤]: user_metadata による認可"              "user_metadata を認可に使っている" "$S19"
  contains "audit_grep[基盤]: 公開バケット"                          "公開バケットの疑い"             "$S19"
  contains "audit_grep[基盤]: JWT の検証を外した Edge Function"      "stripe-hook"                    "$S19"
  if grep -E 'config\.toml: api$' <<<"$S19" >/dev/null; then ng "audit_grep[基盤]: verify_jwt = true の関数を咎めない" "api が出ている"
  else ok "audit_grep[基盤]: verify_jwt = true の関数を咎めない"; fi
  contains "audit_grep[基盤]: Firebase の誰でも読めるルール"         "★ 誰でも: ./firestore.rules:5" "$S19"
  contains "audit_grep[基盤]: Firebase の変える項目を絞らない書き込みを並べる" "変える項目を絞らない書き込み: ./firestore.rules:11:" "$S19"
  absent   "audit_grep[基盤]: Firebase の affectedKeys で絞った書き込みは並べない（条件が複数行）" "firestore.rules:14:" "$S19"
  contains "audit_grep[基盤]: ログイン済みなら誰でも"               "ログイン済みなら誰でも: ./firestore.rules:8" "$S19"
  absent   "audit_grep[基盤]: 所有者を照合するルールを、ログイン済みなら誰でもに入れない" "ログイン済みなら誰でも: ./firestore.rules:11" "$S19"
  contains "audit_grep[基盤]: 何も保護しない clerkMiddleware"        "既定では何も保護しない"         "$S19"
  if grep -E 'convex/messages\.ts: list +★ 認証の確認なし' <<<"$S19" >/dev/null; then ok "audit_grep[基盤]: 認証を確かめない Convex の関数"
  else ng "audit_grep[基盤]: 認証を確かめない Convex の関数" "messages.ts の list が★で出ない"; fi
  if grep -E 'convex/tasks\.ts: mine +認証の確認あり' <<<"$S19" >/dev/null; then ok "audit_grep[基盤]: 認証を確かめる Convex の関数は咎めない"
  else ng "audit_grep[基盤]: 認証を確かめる Convex の関数は咎めない" "tasks.ts の mine が確認ありと出ない"; fi
  # 同じファイルの中でも関数ごとに見る。前の関数の確認を次の関数へ持ち越さない
  if grep -E 'convex/tasks\.ts: all +★ 認証の確認なし' <<<"$S19" >/dev/null; then ok "audit_grep[基盤]: Convex の確認を次の関数へ持ち越さない"
  else ng "audit_grep[基盤]: Convex の確認を次の関数へ持ち越さない" "tasks.ts の all が★で出ない"; fi
  # 20. CI
  contains "audit_grep[CI]: 固定していない Action"                   "actions/checkout@v4"            "$S20"
  contains "audit_grep[CI]: サブパス付きの Action も拾う"            "codeql-action/init@v3"          "$S20"
  absent   "audit_grep[CI]: ハッシュで固定した Action は出さない"    "0123456789abcdef0123456789abcdef01234567" "$S20"
  absent   "audit_grep[CI]: ローカルの Action は出さない"            "./.github/actions/local"        "$S20"
  contains "audit_grep[CI]: 危険なトリガー"                          "pull_request_target"            "$S20"
  contains "audit_grep[CI]: PR の中身の取得"                          "pull_request.head.sha"          "$S20"
  contains "audit_grep[CI]: run: への外部値の埋め込み"               "github.event.pull_request.title" "$S20"
  contains "audit_grep[CI]: permissions の無いワークフロー"          "ci.yml: トップレベルの permissions が無い" "$S20"
  absent   "audit_grep[CI]: permissions のあるワークフローは咎めない" "ok.yml: トップレベル"          "$S20"
  contains "audit_grep[CI]: 秘密情報の出力"                          'echo ${{ secrets.NPM_TOKEN }}'  "$S20"
  contains "audit_grep[CI]: npm install を使うビルド"                "ci.yml:13"                      "$S20"
  absent   "audit_grep[CI]: npm ci は咎めない"                        "npm ci"                         "$S20"
  contains "audit_grep[CI]: run: の中の外部の値に ★ を付ける"       "★ .github/workflows/ci.yml:12:" "$S20"

  # CI のスクリプトだけが LLM を呼び、生成物を CMS へ公開する構成（題材 ci-llm）。0 節が「アプリ自身」と言わず、
  # 16 節が呼び出しの置き場を分け、20 節が run: の中の inputs とジョブ全体の env の秘密情報を出す。正しく作った側は咎めない
  CL="$TMP/ci-llm"
  fixture_cp "$ROOT/tests/fixtures/ci-llm" "$CL"
  CLALL="$(bash "$SKILL/scripts/audit_grep.sh" "$CL" 2>&1)"
  CL0="$(printf '%s\n' "$CLALL" | LC_ALL=C awk 'index($0, "=== 0.") == 1 { f = 1; next } f && /^=== / { exit } f')"
  CL16="$(printf '%s\n' "$CLALL" | LC_ALL=C awk 'index($0, "=== 16.") == 1 { f = 1; next } f && /^=== / { exit } f')"
  CL20="$(printf '%s\n' "$CLALL" | LC_ALL=C awk 'index($0, "=== 20.") == 1 { f = 1; next } f && /^=== / { exit } f')"
  contains "audit_grep[LLM]: CI・スクリプトだけの呼び出しを、アプリ自身と言わずに分ける（0 節）" "有 → CI・スクリプトから LLM を呼んでいる" "$CL0"
  absent   "audit_grep[LLM]: CI・スクリプトだけの呼び出しを「アプリ自身」と言わない（0 節）" "アプリ自身が LLM を呼んでいる" "$CL0"
  contains "audit_grep[LLM]: 0 節で 12 を読む資料に挙げる" "references/12-ai-features.md" "$CLALL"
  contains "audit_grep[LLM]: スクリプトの呼び出しを CI・スクリプトとして並べる（16 節）" "CI・スクリプト  ./scripts/gen.mjs:2:" "$CL16"
  contains "audit_grep[LLM]: ワークフローに置いた LLM の鍵を並べる（16 節）" "ワークフロー    .github/workflows/gen.yml:13:" "$CL16"
  contains "audit_grep[CI]: run: の中の inputs を並べる" "gen.yml:18:          node scripts/gen.mjs --count \${{ inputs.count }}（run: の中）" "$CL20"
  contains "audit_grep[CI]: env: に入れた inputs は run: の外と示す" "gen.yml:22:          COUNT: \${{ inputs.count }}（run: の外）" "$CL20"
  contains "audit_grep[CI]: ジョブ全体の env: に置いた秘密情報を並べる" "gen.yml:13:      LLM_KEY: \${{ secrets.ANTHROPIC_API_KEY }}（ジョブ全体の env）" "$CL20"
  absent   "audit_grep[CI]: ステップの env: に置いた秘密情報は咎めない" "CMS_WRITE_TOKEN" "$CL20"
  absent   "audit_grep[CI]: with: の引数として渡す外部の値に ★ を付けない" "★ .github/workflows/gen.yml:26:" "$CL20"
  contains "audit_grep[CI]: with: の引数として渡す外部の値は run: の外と示す" "gen.yml:26:          title: \${{ github.event.pull_request.title }}（run: の外" "$CL20"
  # 成果物・Action の版・道具の版（題材 ci-artifacts）。小見出しごとに切り出す（20 節の他の一覧にも同じ行が出るので）
  CA="$TMP/ci-artifacts"
  fixture_cp "$ROOT/tests/fixtures/ci-artifacts" "$CA"
  CAALL="$(bash "$SKILL/scripts/audit_grep.sh" "$CA" 2>&1)"
  sub20() { printf '%s\n' "$CAALL" | LC_ALL=C awk -v h="$1" 'index($0, h) > 0 { f = 1; next } f && /^  --- / { exit } f && /^=== / { exit } f'; }
  CAA="$(sub20 "--- checkout が資格情報を残したまま")"
  CAV="$(sub20 "--- 既知の勧告がある版の Action")"
  CAL="$(sub20 "--- Action の入力で、道具を最新")"
  contains "audit_grep[CI]: 資格情報を残す checkout に ★ を付ける" "★ .github/workflows/build.yml:9:      - uses: actions/checkout@v4" "$CAA"
  contains "audit_grep[CI]: 隠しファイルも上げる古い upload-artifact に ★ を付ける" "★ .github/workflows/build.yml:11:      - uses: actions/upload-artifact@v4.3.6（v4.3.6 は隠しファイルも上げる）" "$CAA"
  contains "audit_grep[CI]: include-hidden-files: true に ★ を付ける" "★ .github/workflows/build.yml:20:      - uses: actions/upload-artifact@v4（include-hidden-files: true）" "$CAA"
  contains "audit_grep[CI]: 複数行の path も読み、版が分からない参照に ★ を付ける" "★ .github/workflows/build.yml:29:      - uses: actions/upload-artifact@0123456789abcdef0123456789abcdef01234567（版が分からない）" "$CAA"
  absent   "audit_grep[CI]: persist-credentials: false のジョブは咎めない" "build.yml:40:" "$CAA"
  absent   "audit_grep[CI]: ビルドの出力だけを上げるジョブは咎めない" "build.yml:47:" "$CAA"
  absent   "audit_grep[CI]: checkout の無いジョブへ前のジョブの checkout を持ち越さない" "build.yml:60:" "$CAA"
  contains "audit_grep[CI]: 隠しファイルを既定で除く版は ★ を付けずに並べる" "    .github/workflows/build.yml:54:      - uses: actions/upload-artifact@v4（v4 は隠しファイルを既定で除くので" "$CAA"
  absent   "audit_grep[CI]: 隠しファイルを既定で除く版に ★ を付けない" "★ .github/workflows/build.yml:54:" "$CAA"
  contains "audit_grep[CI]: Action の勧告の表の照合日を出す" "--- 既知の勧告がある版の Action（GitHub の勧告データベースと照合した日: " "$CAALL"
  contains "audit_grep[CI]: 勧告の範囲の版のタグに ★ を付ける" "★ .github/workflows/deps.yml:9:      - uses: tj-actions/changed-files@v44.5.1（" "$CAV"
  contains "audit_grep[CI]: ハッシュの後ろの版の注記で勧告と照合する" "★ .github/workflows/deps.yml:12:" "$CAV"
  absent   "audit_grep[CI]: 修正版の注記のハッシュは咎めない" "deps.yml:13:" "$CAV"
  absent   "audit_grep[CI]: 系列の最新が範囲の外の動くタグは咎めない" "deps.yml:10:" "$CAV"
  contains "audit_grep[CI]: 系列の全体が範囲に入る動くタグに ★ を付ける" "★ .github/workflows/deps.yml:11:" "$CAV"
  absent   "audit_grep[CI]: 版の分からない参照（ブランチ）は照合しない" "deps.yml:14:" "$CAV"
  absent   "audit_grep[CI]: コメントの行は照合しない" "deps.yml:15:" "$CAV"
  contains "audit_grep[CI]: 道具を latest で入れる入力に ★ を付ける" "★ .github/workflows/tools.yml:11:          version: latest" "$CAL"
  contains "audit_grep[CI]: 引用符付きの latest も拾う" "★ .github/workflows/tools.yml:14:" "$CAL"
  absent   "audit_grep[CI]: 版を固定した入力は咎めない" "tools.yml:17:" "$CAL"
  absent   "audit_grep[CI]: lts/* のような版の指定は咎めない" "tools.yml:18:" "$CAL"
  # 外部の値を環境ファイル（GITHUB_ENV・GITHUB_OUTPUT・GITHUB_PATH）に書き込む形（題材 ci-envfile）。bad ジョブは ★、ok ジョブは並べるか出さない
  CE="$TMP/ci-envfile"
  fixture_cp "$ROOT/tests/fixtures/ci-envfile" "$CE"
  CEALL="$(bash "$SKILL/scripts/audit_grep.sh" "$CE" 2>&1)"
  CEE="$(printf '%s\n' "$CEALL" | LC_ALL=C awk 'index($0, "--- 外部の値を環境ファイル") > 0 { f = 1; next } f && /^  --- / { exit } f && /^=== / { exit } f')"
  CEF="  ★ .github/workflows/envfile.yml"
  CEL="    .github/workflows/envfile.yml"
  contains "audit_grep[CI]: 外部の値の式を環境ファイルに書く行に ★ を付ける" "$CEF:19:" "$CEE"
  contains "audit_grep[CI]: run: より後ろの env: で受けた値を書く行に ★ を付ける" "$CEF:22:" "$CEE"
  contains "audit_grep[CI]: ジョブの env: で受けた値を GITHUB_OUTPUT に書く行に ★ を付ける" "$CEF:26:        run: echo \"body=\${JOB_BODY}\" >> \"\${GITHUB_OUTPUT}\"（\$GITHUB_OUTPUT へ。" "$CEE"
  contains "audit_grep[CI]: ワークフローの env: で受けた値を GITHUB_PATH に書く行に ★ を付ける" "$CEF:28:" "$CEE"
  contains "audit_grep[CI]: 書き込み先と経由した名前を示す" "（\$GITHUB_PATH へ。外部の値を受けた WF_TITLE。" "$CEE"
  contains "audit_grep[CI]: run: の中で外部の値を代入した名前を追う" "$CEF:34:" "$CEE"
  contains "audit_grep[CI]: まとめ書きの中の値に、区切りが固定と示して ★ を付ける" "$CEF:41:            echo \"\$BODY\"（\$GITHUB_ENV へ。外部の値を受けた BODY。区切りが固定（EOF）" "$CEE"
  contains "audit_grep[CI]: 固定の文字列を代入した変数の区切りを固定と読む" "$CEF:50:" "$CEE"
  contains "audit_grep[CI]: 変数の区切りを固定と示す" "外部の値を受けた BODY。区切りが固定（\$DELIM" "$CEE"
  contains "audit_grep[CI]: シェルのヒアドキュメントで書く値に ★ を付ける" "$CEF:58:" "$CEE"
  contains "audit_grep[CI]: PowerShell の env: の参照で書く行に ★ を付ける" "$CEF:66:" "$CEE"
  contains "audit_grep[CI]: 式の中の env.名前 で書く行に ★ を付ける" "$CEF:70:" "$CEE"
  contains "audit_grep[CI]: 区切りを実行ごとに作る形は ★ を付けずに並べる" "$CEL:81:            echo \"\$BODY\"（\$GITHUB_ENV へ。外部の値を受けた BODY。区切りを実行ごとに作っている）" "$CEE"
  absent   "audit_grep[CI]: 乱数の区切りの形に ★ を付けない" "$CEF:81:" "$CEE"
  absent   "audit_grep[CI]: uuidgen の区切りの形に ★ を付けない" "$CEF:90:" "$CEE"
  contains "audit_grep[CI]: 区切りを閉じたあとの書き込みは区切りの外と読む" "$CEF:92:" "$CEE"
  contains "audit_grep[CI]: 改行を除いて書く行は ★ を付けずに並べる" "$CEL:96:" "$CEE"
  absent   "audit_grep[CI]: 改行を除いて書く行に ★ を付けない" "$CEF:96:" "$CEE"
  absent   "audit_grep[CI]: 環境ファイルに書き込まない行は出さない" "envfile.yml:100:" "$CEE"
  absent   "audit_grep[CI]: 固定の値の書き込みは出さない" "envfile.yml:102:" "$CEE"
  absent   "audit_grep[CI]: 別のジョブの env: の名前を持ち越さない" "envfile.yml:104:" "$CEE"
  absent   "audit_grep[CI]: 別のステップの env: の名前を持ち越さない" "envfile.yml:106:" "$CEE"
  absent   "audit_grep[CI]: 引用符付きのヒアドキュメントの変数は展開しないと読む" "envfile.yml:112:" "$CEE"
  contains "audit_grep[CI]: 人が渡す入力の書き込みは ★ を付けずに並べる" "$CEL:115:" "$CEE"
  contains "audit_grep[CI]: ファイルの中身の書き込みは ★ を付けずに並べる" "$CEL:117:" "$CEE"
  contains "audit_grep[CI]: ブランチ名だけを書く行は ★ を付けずに並べる" "$CEL:125:" "$CEE"
  absent   "audit_grep[CI]: ブランチ名だけを書く行に ★ を付けない" "$CEF:125:" "$CEE"
  # 21. インストール時の防御
  contains "audit_grep[依存]: インストール時のスクリプト"            "@scope/native-thing"            "$S21"
  contains "audit_grep[依存]: 公式レジストリ以外の取得元"            "公式レジストリ以外から取っている依存" "$S21"
  contains "audit_grep[依存]: クールダウンの設定を読む"              "min-release-age=3"              "$S21"
  # 22. エージェントの設定
  contains "audit_grep[エージェント]: 権限の緩和"                    "bypassPermissions"              "$S22"
  contains "audit_grep[エージェント]: フォルダを開くだけで走るタスク" "folderOpen"                    "$S22"
  contains "audit_grep[エージェント]: 版を固定しない MCP サーバー"   "EXAMPLE-NOT-A-PACKAGE"          "$S22"
  absent   "audit_grep[エージェント]: 設定の中の接続文字列の認証情報を伏せる" "FIXTURE-PASSWORD"         "$S22"
  contains "audit_grep[エージェント]: 個人用設定のコミット"          "個人用の設定がコミットされている" "$S22"
  if command -v perl >/dev/null 2>&1; then
    contains "audit_grep[エージェント]: 見えない Unicode"            "★ AGENTS.md:3"                  "$S22"
    absent   "audit_grep[エージェント]: 普通の指示書は咎めない"      "★ CLAUDE.md"                    "$S22"
  fi
  # 23. リアルタイム通信
  S23="$(sec '23.')"
  contains "audit_grep[リアルタイム]: private の無い Supabase のチャネル"   "★ ./app/chat.ts:3:"             "$S23"
  absent   "audit_grep[リアルタイム]: private: true のチャネルは咎めない"   "chat.ts:8:"                     "$S23"
  contains "audit_grep[リアルタイム]: publication と replica identity"      "replica identity full"          "$S23"
  contains "audit_grep[リアルタイム]: Origin を検証しない WebSocket"        "Origin を検証している形跡が無い" "$S23"
  contains "audit_grep[リアルタイム]: クライアントの指定したルームに参加"   "socket.join(data.room)"         "$S23"
  contains "audit_grep[リアルタイム]: SSE の配信ハンドラ"                   "app/api/stream/route.ts"        "$S23"
  contains "audit_grep[リアルタイム]: トークンを URL に載せた SSE"         "トークンを URL に載せている"    "$S23"
  # 9b. セッションリプレイ / 24. SMS
  S9B="$(sec '9b.')"; S24="$(sec '24.')"
  contains "audit_grep[リプレイ]: 使っているツール"                  "replayIntegration"              "$S9B"
  contains "audit_grep[リプレイ]: マスクを緩める設定"                "maskAllText: false"             "$S9B"
  contains "audit_grep[リプレイ]: 通信の本文の記録"                  "networkDetailAllowUrls"         "$S9B"
  contains "audit_grep[リプレイ]: 利用者の特定"                      "Sentry.setUser"                 "$S9B"
  contains "audit_grep[SMS]: SMS を送らせる箇所"                     "lib/sms.ts"                     "$S24"
  contains "audit_grep[SMS]: Supabase の SMS の設定"                 "[auth.sms]"                     "$S24"
  contains "audit_grep[SMS]: API の直接呼び出し"                     "SMS の API を直接呼んでいる"    "$S24"
  # 確認用サービス（verifications.create）だけなら、直接呼び出しとは言わない（誤検出）
  mkdir -p "$TMP/sms-ok"
  printf 'export const send = (to) => client.verify.v2.services(SID).verifications.create({ to, channel: "sms" });\n' > "$TMP/sms-ok/otp.ts"
  SO="$(bash "$SKILL/scripts/audit_grep.sh" "$TMP/sms-ok" 2>&1)"
  contains "audit_grep[SMS]: 確認用サービスの呼び出しを拾う"         "verifications.create"           "$SO"
  absent   "audit_grep[SMS]: 確認用サービスだけなら直接呼び出しと言わない" "SMS の API を直接呼んでいる" "$SO"
  # Origin を検証していれば咎めない（誤検出）
  mkdir -p "$TMP/ws-ok"
  cp "$ROOT/tests/fixtures/supply-baas/server/ws.js" "$TMP/ws-ok/ws.js"
  cat > "$TMP/ws-ok/upgrade.js" <<'JS'
server.on('upgrade', (req, socket, head) => {
  if (!ALLOWED.includes(req.headers.origin)) return socket.destroy();
  wss.handleUpgrade(req, socket, head, (ws) => wss.emit('connection', ws, req));
});
JS
  WO="$(bash "$SKILL/scripts/audit_grep.sh" "$TMP/ws-ok" 2>&1)"
  contains "audit_grep[リアルタイム]: Origin の検証を読み取る"               "headers.origin"                 "$WO"
  absent   "audit_grep[リアルタイム]: Origin を検証していれば咎めない"       "Origin を検証している形跡が無い" "$WO"
  # 途中で止まらず最後まで出ること（bash 3.2 の set -u で止まった不具合があった）
  contains "audit_grep[基盤]: 最後の節まで出力する"                 "=== 完了 ==="                   "$SB"
  # ロックファイルが無く package.json だけの構成でも止まらないこと（1b 節の旧不具合）
  mkdir -p "$TMP/nolock" && printf '{"dependencies":{"next":"^15.1.0"}}\n' > "$TMP/nolock/package.json"
  NL="$(bash "$SKILL/scripts/audit_grep.sh" "$TMP/nolock" 2>&1)"
  contains "audit_grep[版]: ロックファイルが無くても止まらない"      "package.json の宣言。解決結果ではない" "$NL"
  contains "audit_grep[版]: ロックファイルが無くても最後まで出す"    "=== 完了 ==="                   "$NL"
  absent   "audit_grep[版]: 宣言の範囲では版を判定しない"           "修正前"                            "$(printf '%s' "$NL" | sed -n '/=== 1b/,/=== 2\./p')"
  # マイグレーションのパスに空白があっても読み飛ばさない（空白で分割していた旧不具合）
  mkdir -p "$TMP/sp ace/supabase/migrations"
  printf '{"dependencies":{"@supabase/supabase-js":"2"}}\n' > "$TMP/sp ace/package.json"
  printf 'create table public.secrets (id int);\n' > "$TMP/sp ace/supabase/migrations/001 init.sql"
  SPC="$(bash "$SKILL/scripts/audit_grep.sh" "$TMP/sp ace" 2>&1)"
  contains "audit_grep[基盤]: 空白を含むパスのマイグレーションも読む" "★ public.secrets"          "$SPC"
  # 依存名は、実際のロックファイルのように間に integrity / dev が入っても取れること
  absent   "audit_grep[依存]: 取得元の URL の認証情報を伏せる"       "user:secret"                    "$S21"
  # ---- 依存と生成物を読まない・値を出さない・切り捨てを示す（2.18.0 の修正） ----
  G="$TMP/guards"; mkdir -p "$G/node_modules/pkg" "$G/.next/server/app/api/x" "$G/app/api/ok" "$G/app/api/host" \
    "$G/.github/workflows" "$G/scripts/rebuild" "$G/theme" "$G/app/api/chat" "$G/app/api/many"
  printf 'export function GET(){}\n' > "$G/node_modules/pkg/index.js"
  printf 'export function GET(){}\n' > "$G/.next/server/app/api/x/route.js"
  printf 'export async function GET(){ await requireUser(); }\n' > "$G/app/api/ok/route.ts"
  # 2 節はファイル名:行:一致 をまとめて読んで切り分ける。空白と「:」を含むパス、「:」を含むガード名、
  # 1 ファイルに複数のハンドラ（定義 N / ガード M）で、切り分けと数えを確かめる
  mkdir -p "$G/app/api/sp ace" "$G/app/api/co:lon" "$G/app/api/multi"
  # 「-」で始まるファイル名。一覧は先頭の ./ を外すので、grep にオプションとして読まれうる
  printf 'app.get("/x", (req, res) => res.send(1));\n' > "$G/-v.ts"
  printf 'export async function GET(){ await requireUser(); }\n' > "$G/app/api/sp ace/route.ts"
  printf 'export async function GET(){ return 1; }\n' > "$G/app/api/co:lon/route.ts"
  printf 'export async function GET(){ await requireAdmin(); }\nexport async function POST(){ return 1; }\nexport async function PUT(){ await requireAdmin(); await requireUser(); }\nconst mw = [\047auth:sanctum\047];\n// requireUser はコメントなので数えない\n' > "$G/app/api/multi/route.ts"
  # 伏字を通していなかった節（10b の Host ヘッダ、20 の CI、6 の DEBUG）に値を置く
  printf 'export async function POST(req){ const h = req.headers.get("host"); const k = "AIzaFIXTUREFIXTUREFIXTUREFIXTUREFIX1"; }\n' > "$G/app/api/host/route.ts"
  printf 'on: push\npermissions:\n  contents: read\njobs:\n  a:\n    steps:\n      - run: curl -u admin:FIXTURE-CI-PASSWORD https://example.invalid/\n' > "$G/.github/workflows/ci.yml"
  printf 'DEBUG = "FIXTURE-DEBUG-SECRET-VALUE-1234567890"\n' > "$G/settings.py"
  printf 'export const k = "x";\n' > "$G/scripts/rebuild/debug.ts"
  # Anthropic の SDK の messages.create は SMS ではない
  printf 'import Anthropic from "@anthropic-ai/sdk";\nexport async function POST(){ return client.messages.create({ model: "m", messages: [] }); }\n' > "$G/app/api/chat/route.ts"
  # PHP のテンプレートの計測タグ
  printf '<script async src="https://www.googletagmanager.com/gtag/js?id=G-FIXTURE"></script>\n' > "$G/theme/header.php"
  # recon・browser_probe の送信先の一覧に揃えて足した X 広告と Yahoo! 広告（URL を書かず関数だけ呼ぶ形）
  printf '<script>twq("config", "fixture");</script>\n' > "$G/theme/x-ads.html"
  printf '<script>ytag({ type: "yss_conversion" });</script>\n' > "$G/theme/yahoo-ads.html"
  # 切り捨て: 同じ危険な関数を 25 か所に置く（3 節の一覧は 20 件で切る）
  for i in $(seq 1 25); do printf 'export function GET(){ el.innerHTML = x%s; }\n' "$i"; done > "$G/app/api/many/route.ts"
  # 一覧の切り捨て（lim）は、件数が題材だけで決まる一覧で確かめる。以前は「（ほか 」を出力全体で探していて、3 節の ★ を
  # 1 ファイル 3 件までにしてからは、題材の置き場を含むこのリポジトリの git 履歴を 7 節が読んだ件数で成功していた
  # （.git の無い写しで実行すると失敗した）。eval の一覧は 15 件、★ は全体で 25 件で切る
  mkdir -p "$G/web"
  for i in $(seq 1 20); do printf 'module.exports = (x) => eval(x%s);\n' "$i" > "$G/web/e$i.js"; done
  for i in $(seq 1 30); do printf 'export const show = (el, v) => { el.innerHTML = v%s; };\n' "$i" > "$G/web/h$i.js"; done
  # 大文字の変数名と新しい鍵の形式（4 節）
  printf 'API_KEY = "FIXTUREFIXTUREFIXTUREFIXTURE12"\nconst k = "sk-proj-FIXTUREFIXTUREFIXTUREFIXTURE"\n' > "$G/config.py"
  # minify された長い 1 行
  # 節ごとの伏字（200 文字で切る）を通らない節（12 節の例外の握りつぶし）に置く
  { printf 'try{f()}catch(e){}'; for i in $(seq 1 300); do printf '+b'; done; printf '\n'; } > "$G/app/api/ok/bundle.js"
  GD="$(bash "$SKILL/scripts/audit_grep.sh" "$G" 2>&1)"
  S2G="$(printf '%s\n' "$GD" | LC_ALL=C awk 'index($0, "=== 2. ") == 1 { f = 1; print; next } f && /^=== / { exit } f')"
  contains "audit_grep[除外]: 自前のハンドラは一覧に出す"            "app/api/ok/route.ts"            "$S2G"
  if grep -E 'app/api/sp ace/route\.ts +requireUser $' <<<"$S2G" >/dev/null; then ok "audit_grep[2 節]: 空白を含むパスのガードを読む"
  else ng "audit_grep[2 節]: 空白を含むパスのガードを読む" "$(printf '%s\n' "$S2G" | grep 'sp ace' | head -1)"; fi
  if grep -E 'app/api/co:lon/route\.ts +← ガード検出なし$' <<<"$S2G" >/dev/null; then ok "audit_grep[2 節]: 「:」を含むパスも切り分ける"
  else ng "audit_grep[2 節]: 「:」を含むパスも切り分ける" "$(printf '%s\n' "$S2G" | grep 'co:lon' | head -1)"; fi
  if grep -E '^  -v\.ts +← ガード検出なし$' <<<"$S2G" >/dev/null && grep -E 'app/api/ok/route\.ts +requireUser $' <<<"$S2G" >/dev/null; then
    ok "audit_grep[2 節]: 「-」で始まるファイル名があっても、ほかのファイルのガードを読む"
  else ng "audit_grep[2 節]: 「-」で始まるファイル名があっても、ほかのファイルのガードを読む" "$(printf '%s\n' "$S2G" | grep -E -- '-v\.ts|ok/route' | head -2 | tr '\n' ' ')"; fi
  # 語は重複なしで並べ替え、ガードの数は「一致した行」の数（1 行に 2 つあっても 1）
  if grep -E 'app/api/multi/route\.ts +auth:sanctum requireAdmin requireUser +\(定義 3 / ガード 3\)' <<<"$S2G" >/dev/null; then
    ok "audit_grep[2 節]: 1 ファイルの定義とガードの行を数える"
  else ng "audit_grep[2 節]: 1 ファイルの定義とガードの行を数える" "$(printf '%s\n' "$S2G" | grep 'multi' | head -1)"; fi
  absent   "audit_grep[除外]: node_modules を一覧に出さない"          "node_modules"                   "$S2G"
  absent   "audit_grep[除外]: .next を一覧に出さない"                 ".next/"                         "$S2G"
  absent   "audit_grep[伏字]: Host ヘッダの行の鍵を出さない"          "AIzaFIXTUREFIXTUREFIXTUREFIXTUREFIX1" "$GD"
  absent   "audit_grep[伏字]: CI の curl -u の認証情報を出さない"     "FIXTURE-CI-PASSWORD"            "$GD"
  absent   "audit_grep[伏字]: DEBUG の値を出さない"                   "FIXTURE-DEBUG-SECRET-VALUE"     "$GD"
  absent   "audit_grep[伏字]: sk-proj の鍵を出さない"                 "sk-proj-FIXTUREFIXTUREFIXTUREFIXTURE" "$GD"
  contains "audit_grep[鍵]: 大文字の変数名の鍵を拾う"                "config.py:1"                    "$GD"
  contains "audit_grep[鍵]: sk-proj の鍵を拾う"                      "config.py:2"                    "$GD"
  contains "audit_grep[除外]: rebuild を含むパスを落とさない"        "scripts/rebuild/debug.ts"       "$GD"
  absent   "audit_grep[SMS]: Anthropic の messages.create を SMS と言わない" "=== 24."             "$GD"
  contains "audit_grep[タグ]: PHP のテンプレートのタグを拾う"         "theme/header.php"               "$GD"
  contains "audit_grep[タグ]: X 広告のタグを拾う"                     "theme/x-ads.html"               "$GD"
  contains "audit_grep[タグ]: Yahoo! 広告のタグを拾う"                "theme/yahoo-ads.html"           "$GD"
  # 0 節の判定も 9 節と同じ一覧で行う（以前は 0 節だけ古い一覧で、9 節が拾うのに「無」と言っていた）
  T1="$TMP/tag-new"; mkdir -p "$T1"; printf '<script>twq("config", "fixture");</script>\n' > "$T1/index.html"
  if grep -E '^  計測・広告タグ +有' <<<"$(bash "$SKILL/scripts/audit_grep.sh" "$T1" 2>&1)" >/dev/null; then ok "audit_grep[タグ]: 0 節も 9 節と同じ一覧でタグを判定する"
  else ng "audit_grep[タグ]: 0 節も 9 節と同じ一覧でタグを判定する" "X 広告だけの題材で 0 節が「有」と言わない"; fi
  # 語の一部に当たらない（keytag( の ytag(、intercompanyTotal の intercom、画像だけの s.yimg.jp）
  T2="$TMP/tag-fp"; mkdir -p "$T2"
  printf 'const a = keytag(1); const intercompanyTotal = 0; const img = "https://s.yimg.jp/images/top/logo.png";\n' > "$T2/index.js"
  if grep -E '^  計測・広告タグ +無' <<<"$(bash "$SKILL/scripts/audit_grep.sh" "$T2" 2>&1)" >/dev/null; then ok "audit_grep[タグ]: 紛らわしい語だけならタグを無と言う"
  else ng "audit_grep[タグ]: 紛らわしい語だけならタグを無と言う" "keytag・intercompanyTotal・画像の URL で「有」と言った"; fi
  S3G="$(printf '%s\n' "$GD" | LC_ALL=C awk 'index($0, "=== 3. ") == 1 { f = 1; next } f && /^=== / { exit } f')"
  contains "audit_grep[切り捨て]: 切ったことと残りの件数を示す"       "（ほか 5 件。全部は元のコマンド"   "$S3G"
  contains "audit_grep[切り捨て]: 3 節の ★ を全体で切った件数を示す"  "（★ はほか "                     "$S3G"
  contains "audit_grep[切り捨て]: 3 節の ★ を 1 ファイルで切った件数を示す" "（app/api/many/route.ts の ★ はほか 22 件）" "$S3G"
  contains "audit_grep[長い行]: 長い行を切る"                         "（長い行を省略）"               "$GD"
  if printf '%s\n' "$GD" | LC_ALL=C awk 'length($0) > 700 { bad = 1 } END { exit bad ? 0 : 1 }'; then
    ng "audit_grep[長い行]: 700 バイトを超える行を出さない" "長い行がそのまま出ている"
  else ok "audit_grep[長い行]: 700 バイトを超える行を出さない"; fi
  contains "audit_grep[節]: 該当しないので省いた節を示す"           "該当しないので省いた節:"        "$GD"
  contains "audit_grep[節]: 冒頭に節の一覧"                          "節: 0 構成 / 1 規模"            "$GD"
  # 列の幅は表示の幅で揃える（日本語 2 桁）。「インフラの定義」は 7 文字＝14 桁なので、値は 29 桁目から始まる
  if printf '%s\n' "$GD" | grep -E '^  インフラの定義 {12}(有|無)' >/dev/null; then ok "audit_grep[体裁]: 0 節の列を表示の幅で揃える"
  else ng "audit_grep[体裁]: 0 節の列を表示の幅で揃える" "列がずれている"; fi

  # 題材に無い構成では、これらの節を出さない（見たことにしない）
  RN="$(bash "$SKILL/scripts/audit_grep.sh" "$TMP/repo-realistic" 2>&1)"
  absent   "audit_grep[基盤]: BaaS が無ければ 19 節を出さない"       "=== 19."                        "$RN"
  absent   "audit_grep[CI]: CI が無ければ 20 節を出さない"           "=== 20."                        "$RN"
  absent   "audit_grep[リアルタイム]: 無ければ 23 節を出さない"      "=== 23."                        "$RN"
  absent   "audit_grep[リプレイ]: 無ければ 9b 節を出さない"          "=== 9b."                        "$RN"
  absent   "audit_grep[SMS]: 無ければ 24 節を出さない"               "=== 24."                        "$RN"
  contains "audit_grep[基盤]: 画面操作の記録が無ければ無と言う"    "画面操作の記録"                 "$RN"
  absent   "audit_grep[基盤]: 画面操作の記録が無いのに有と言わない" "有 → 08 の 1-2"                 "$RN"
  absent   "audit_grep[基盤]: 画面操作の記録が無ければ 09 を読ませない" "references/09-browser-verification.md" "$RN"
fi

# 構成の判定。対象に無い技術の資料を読ませないための仕組みで、
# 「有」と「無」の両方が正しく出ることを見る。
for fw in iac mobile; do
  SRC="$ROOT/tests/fixtures/repo-$fw"
  [[ -d "$SRC" ]] || continue
  fixture_cp "$SRC" "$TMP/repo-$fw"
  C="$(bash "$SKILL/scripts/audit_grep.sh" "$TMP/repo-$fw" 2>&1)"
  case "$fw" in
    iac)
      contains "audit_grep[iac]: インフラの定義を検出"   "Terraform"                    "$C"
      contains "audit_grep[iac]: コンテナを検出"         "Dockerfile"                   "$C"
      contains "audit_grep[iac]: Kubernetes を検出"      "Kubernetes"                   "$C"
      if grep -F "references/13-infrastructure.md" <<<"$(printf '%s' "$C" | sed -n '/追加で読む資料:/,/※/p')" >/dev/null; then
        ok "audit_grep[iac]: 読む資料を名指しする"
      else ng "audit_grep[iac]: 読む資料を名指しする" "「追加で読む資料」に 13 が無い"; fi
      absent   "audit_grep[iac]: モバイルは要らないと言える" "references/14-mobile.md"  "$C" ;;
    mobile)
      contains "audit_grep[mobile]: モバイルを検出"       "android/"                     "$C"
      if grep -F "references/14-mobile.md" <<<"$(printf '%s' "$C" | sed -n '/追加で読む資料:/,/※/p')" >/dev/null; then
        ok "audit_grep[mobile]: 読む資料を名指しする"
      else ng "audit_grep[mobile]: 読む資料を名指しする" "「追加で読む資料」に 14 が無い"; fi
      absent   "audit_grep[mobile]: IaC は要らないと言える" "references/13-infrastructure.md" "$C" ;;
  esac

  # 資料に「見る」と書いた観点を、機械的にも拾えること。
  # 資料だけあって事前の洗い出しが無いと、毎回すべて手で探すことになる。
  case "$fw" in
    iac)
      contains "audit_grep[iac]: root で動くコンテナ"        "USER の指定が無い"    "$C"
      contains "audit_grep[iac]: 特権コンテナ"               "privileged"           "$C"
      contains "audit_grep[iac]: ホストのソケットを渡している" "docker.sock"          "$C"
      contains "audit_grep[iac]: 版が固定されていないイメージ" "版が固定されていない"  "$C"
      contains "audit_grep[iac]: .dockerignore の不在"       ".dockerignore が無い"  "$C"
      contains "audit_grep[iac]: 全開放の受信規則"           "0.0.0.0/0"            "$C"
      contains "audit_grep[iac]: 公開読み取りのストレージ"    "public-read"          "$C"
      contains "audit_grep[iac]: NetworkPolicy の不在"       "NetworkPolicy が無い"  "$C"
      # ここが最も大事。イメージに焼き込まれる値を出力に混ぜないこと。
      leaked=""
      for v in "npm_dummytokenfortest0000000000" "dummy_password_value"; do
        grep -F -- "$v" <<<"$C" >/dev/null && leaked="$leaked $v"
      done
      if [[ -z "$leaked" ]]; then ok "audit_grep[iac]: ビルド引数の値を伏字にする"
      else ng "audit_grep[iac]: ビルド引数の値を伏字にする" "出力に含まれた:$leaked"; fi
      # 資料 13 の観点のうち、事前の洗い出しが拾っていなかったもの（基盤の教材を評価の題材に足す作業で分かった）。
      # 穴のある側（main.tf・node-agent.yaml・Dockerfile・cfn の ReportsDb）と、正しく作った側（hardened.tf・api-hardened.yaml・
      # services/worker/Dockerfile・cfn の ArchiveDb）を並べ、正しい側に ★ が付かないことも見る
      I17="$(printf '%s\n' "$C" | LC_ALL=C awk 'index($0, "=== 17.") == 1 { f = 1; next } f && /^=== / { exit } f')"
      contains "audit_grep[依存]: パッケージの定義が無ければロックファイルは対象外と言う" "対象外（依存を宣言したパッケージの定義が無い）" "$C"
      absent   "audit_grep[依存]: パッケージの定義が無ければロックファイルに ★ を付けない" "ロックファイル（" "$C"
      contains "audit_grep[iac]: CloudFormation の定義を判定する"                 " CloudFormation" "$(grep -F 'インフラの定義  ' <<<"$C")"
      unstarred "audit_grep[17]: 複数行の Action の並びの中の s3:* を並べる"     "infra/main.tf:24:" "$I17"
      unstarred "audit_grep[17]: 複数行の Resource の並びの中の * を並べる"      "infra/main.tf:28:" "$I17"
      unstarred "audit_grep[17]: YAML の Action の並びの中のサービス単位の * を並べる" "cfn/database.yaml:28:" "$I17"
      starred  "audit_grep[17]: 外から届く DB に ★"                               "infra/main.tf:38:" "$I17"
      starred  "audit_grep[17]: 自動バックアップを取らない DB に ★"               "infra/main.tf:39:" "$I17"
      starred  "audit_grep[17]: 最後のスナップショットを残さない DB に ★"         "infra/main.tf:40:" "$I17"
      contains "audit_grep[17]: 暗号化を書いていない DB に ★（コメントアウトした指定は数えない）" "★ infra/main.tf:35:resource \"aws_db_instance\" \"main\" {   ← storage_encrypted" "$I17"
      starred  "audit_grep[17]: メタデータの方式を書いていないインスタンスに ★"   "infra/main.tf:45:" "$I17"
      starred  "audit_grep[17]: IMDSv1 を許すテンプレートに ★"                    "infra/main.tf:54:" "$I17"
      starred  "audit_grep[17]: CloudFormation の外から届く DB に ★"              "cfn/database.yaml:8:" "$I17"
      starred  "audit_grep[17]: CloudFormation の暗号化しない DB に ★"            "cfn/database.yaml:9:" "$I17"
      absent   "audit_grep[17]: 正しく作った Terraform の定義を並べない（暗号化・IMDSv2・起動テンプレート・削除の保護・狭い権限・コメント）" "hardened.tf" "$I17"
      absent   "audit_grep[17]: 正しく作った CloudFormation の DB を並べない"     "cfn/database.yaml:1" "$(grep -vF 'cfn/database.yaml:10:' <<<"$I17")"
      starred  "audit_grep[17]: hostPID に ★"                                     "k8s/node-agent.yaml:6:" "$I17"
      starred  "audit_grep[17]: hostIPC に ★"                                     "k8s/node-agent.yaml:7:" "$I17"
      absent   "audit_grep[17]: コメントアウトした hostNetwork を拾わない"         "k8s/node-agent.yaml:8:" "$I17"
      absent   "audit_grep[17]: マニフェストの行末のコメントの中の語を拾わない"   "k8s/node-agent.yaml:23:" "$I17"
      starred  "audit_grep[17]: hostPath で docker.sock を渡すポッドに ★"         "k8s/node-agent.yaml:20:" "$I17"
      unstarred "audit_grep[17]: ほかの hostPath は並べるだけ"                    "k8s/node-agent.yaml:22:" "$I17"
      unstarred "audit_grep[17]: NodePort を並べる"                               "k8s/node-agent.yaml:30:" "$I17"
      starred  "audit_grep[17]: cluster-admin の付与に ★"                         "k8s/node-agent.yaml:41:" "$I17"
      starred  "audit_grep[17]: RBAC の resources の * に ★"                      "k8s/node-agent.yaml:53:" "$I17"
      starred  "audit_grep[17]: RBAC の verbs の * の並びに ★"                    "k8s/node-agent.yaml:55:" "$I17"
      starred  "audit_grep[17]: 上限の無いコンテナに ★"                           "k8s/node-agent.yaml:10:" "$I17"
      absent   "audit_grep[17]: 正しく作ったマニフェストを並べない（上限のあるコンテナ・false の指定・コメントの cluster-admin）" "api-hardened.yaml" "$I17"
      contains "audit_grep[17]: 秘密のファイルを後の層で消す形に ★"             "★ Dockerfile:8:" "$I17"
      unstarred "audit_grep[17]: 前の段で消したものは並べるだけ"                  "services/worker/Dockerfile:5:" "$I17"
      absent   "audit_grep[17]: 同じ RUN で書き出して消したものを拾わない"         "services/worker/Dockerfile:14:" "$I17"
      absent   "audit_grep[17]: Dockerfile のコメントの行を拾わない"               "services/worker/Dockerfile:15:" "$I17" ;;
    mobile)
      contains "audit_grep[mobile]: 平文の保存領域"       "AsyncStorage"          "$C"
      contains "audit_grep[mobile]: 平文通信の許可"       "usesCleartextTraffic"  "$C"
      contains "audit_grep[mobile]: iOS の通信例外"       "NSAllowsArbitraryLoads" "$C"
      contains "audit_grep[mobile]: ディープリンク"       "android:scheme"        "$C"
      contains "audit_grep[mobile]: 他アプリへの公開"     'exported="true"'       "$C"
      contains "audit_grep[mobile]: 要求している権限"     "ACCESS_FINE_LOCATION"  "$C"
      contains "audit_grep[mobile]: 配布物に残る設定"     "debuggable"            "$C"
      # 資料 14 の観点のうち、事前の洗い出しが拾っていなかったもの（モバイルの教材を評価の題材に足す作業で分かった）。
      # 正しく作った側は、下の android-gradle の題材で見る
      M18="$(printf '%s\n' "$C" | LC_ALL=C awk 'index($0, "=== 18.") == 1 { f = 1; next } f && /^=== / { exit } f')"
      starred  "audit_grep[依存]: npm の定義があってロックファイルが無ければ ★"     "★ npm の依存の定義（package.json）" "$C"
      starred  "audit_grep[依存]: Gradle の動的な版にロックが無ければ ★"            "★ Gradle に動的な版の指定（android/app/build.gradle:16）" "$C"
      starred  "audit_grep[18]: 利用者が入れた CA を信頼する設定に ★"           "network_security_config.xml:6:" "$M18"
      absent   "audit_grep[18]: XML のコメントの中の設定を拾わない"             "network_security_config.xml:12:" "$M18"
      absent   "audit_grep[18]: debug-overrides の中の設定を拾わない"           "network_security_config.xml:15:" "$M18"
      unstarred "audit_grep[18]: 一部のドメインの平文の許可は並べるだけ"        "network_security_config.xml:9:" "$M18"
      starred  "audit_grep[18]: マニフェストの平文の許可に ★"                   "AndroidManifest.xml:5:" "$M18"
      starred  "audit_grep[18]: release のビルドの debuggable に ★"             "android/app/build.gradle:10:" "$M18"
      absent   "audit_grep[18]: debug のビルドの debuggable を拾わない"         "android/app/build.gradle:6:" "$M18"
      starred  "audit_grep[18]: setAllowFileAccessFromFileURLs の true に ★"   "HelpActivity.java:14:" "$M18"
      starred  "audit_grep[18]: setAllowUniversalAccessFromFileURLs の true に ★" "HelpActivity.java:15:" "$M18"
      starred  "audit_grep[18]: MIXED_CONTENT_ALWAYS_ALLOW に ★"                "HelpActivity.java:16:" "$M18"
      absent   "audit_grep[18]: コメントアウトした WebView の設定を拾わない"     "HelpActivity.java:17:" "$M18"
      starred  "audit_grep[18]: React Native の WebView の属性に ★"             "HelpScreen.tsx:9:" "$M18"
      starred  "audit_grep[18]: 資格情報の名前で平文の置き場に書く行に ★"      "auth.ts:4:" "$M18"
      unstarred "audit_grep[18]: 資格情報でない値の書き込みは並べるだけ"         "auth.ts:7:" "$M18"
      contains "audit_grep[18]: 資格情報を含むログへの出力を並べる"            "HelpActivity.java:18:" "$M18"
      contains "audit_grep[18]: React Native のログへの出力も並べる"           "auth.ts:12:" "$M18"
      absent   "audit_grep[18]: 資格情報の語の無いログは並べない"              "HelpActivity.java:19:" "$M18"
      contains "audit_grep[18]: 実行時のコードの読み込みを並べる"              "HelpActivity.java:20:" "$M18"
      absent   "audit_grep[18]: import の行は並べない"                         "HelpActivity.java:6:" "$M18"
      starred  "audit_grep[18]: ATS を外す設定に ★"                             "ios/Runner/Info.plist:5:" "$M18"
      absent   "audit_grep[18]: ATS の例外を false にした設定を拾わない"         "RunnerTests/Info.plist" "$M18" ;;
  esac
done

# 正しく作った Android のアプリ（Gradle だけ。npm などの定義は無い）。★ が 1 件も付かないこと。
# 版を固定した Gradle の依存にロックファイルを求めない・debug のビルドの種類と src/debug/ の設定と debug-overrides は数えない
AG="$TMP/android-gradle"; fixture_cp "$ROOT/tests/fixtures/android-gradle" "$AG"
AGO="$(bash "$SKILL/scripts/audit_grep.sh" "$AG" 2>&1)"
contains "audit_grep[18]: Gradle だけの Android のアプリもモバイルと判定する"   "=== 18." "$AGO"
contains "audit_grep[依存]: Gradle の版を固定して書いていればロックは任意と言う"   "Gradle に動的な版の指定は無く、ロックは任意" "$AGO"
unstarred "audit_grep[18]: src/debug/ のマニフェストの平文の許可は並べるだけ"   "app/src/debug/AndroidManifest.xml:3:" "$AGO"
# 題材はこのリポジトリの中に写すので、7 節（git の履歴）にはこのリポジトリの履歴が出る。0 節と 18 節だけを見る
AG018="$(printf '%s\n' "$AGO" | LC_ALL=C awk '/^=== (0|18)\./ { f = 1; print; next } f && /^=== / { f = 0 } f')"
absent   "audit_grep[18]: 正しく作った Android のアプリに ★ を付けない"         "★" "$(grep -vF '※' <<<"$AG018")"

# 資料 13 の観点のうち、資源に書いていない項目（CloudFormation）・Azure と Google Cloud・Helm の values.yaml の既定（架空の題材 iac-clouds）。
# repo-iac と分けたのは、17 節の各段の件数の上限で、repo-iac の検査の行が押し出されないようにするため。
# 穴のある側と正しく作った側（LedgerDb・AuroraWriter・BatchTemplate・Worker・LogsBucket・ApiHost・Vault・private・locked・office・charts/api）を並べ、
# 正しい側に ★ が付かないことも確かめる
IC="$TMP/iac-clouds"; fixture_cp "$ROOT/tests/fixtures/iac-clouds" "$IC"
ICO="$(bash "$SKILL/scripts/audit_grep.sh" "$IC" 2>&1)"
IC17="$(printf '%s\n' "$ICO" | LC_ALL=C awk 'index($0, "=== 17.") == 1 { f = 1; next } f && /^=== / { exit } f')"
starred  "audit_grep[17]: CloudFormation の YAML で暗号化を書いていない DB に ★（コメントの指定は数えない）" "OrdersDb:  # 暗号化・公開・削除の保護をどれも書いていない   ← StorageEncrypted が無い" "$IC17"
starred  "audit_grep[17]: CloudFormation で公開の指定もサブネットグループも無い DB に ★" "OrdersDb:  # 暗号化・公開・削除の保護をどれも書いていない   ← PubliclyAccessible が無く" "$IC17"
unstarred "audit_grep[17]: CloudFormation で削除の保護を書いていない DB は並べるだけ" "OrdersDb:  # 暗号化・公開・削除の保護をどれも書いていない   ← DeletionProtection" "$IC17"
unstarred "audit_grep[17]: CloudFormation の読み取りレプリカの公開の既定は並べるだけ" "ReplicaDb:   ← PubliclyAccessible" "$IC17"
starred  "audit_grep[17]: CloudFormation でメタデータの方式を書いていないインスタンスに ★" "WebServer:   ← MetadataOptions" "$IC17"
starred  "audit_grep[17]: CloudFormation の JSON で暗号化を書いていない DB に ★" '"ReportsDb": {   ← StorageEncrypted が無い' "$IC17"
absent   "audit_grep[17]: CloudFormation の JSON の文字列の中の括弧で資源の範囲を誤らない" "ApiHost" "$IC17"
absent   "audit_grep[17]: CloudFormation で正しく作った資源を並べない（暗号化・サブネットグループ・Aurora・起動テンプレート・既定で守られるバケット）" "LedgerDb" "$IC17"
absent   "audit_grep[17]: CloudFormation の Aurora の DB インスタンスを数えない" "AuroraWriter" "$IC17"
absent   "audit_grep[17]: CloudFormation で起動テンプレートを使うインスタンスに IMDS を求めない" "Worker:" "$IC17"
absent   "audit_grep[17]: CloudFormation で全項目を書いた JSON の DB を並べない" "Vault" "$IC17"
# 資源を 1 行に詰めた JSON（packed.json）。行を分けてから読み、元の行番号（1）で出す。文字列の中の { } , では分けない
starred  "audit_grep[17]: 1 行に詰めた CloudFormation の JSON で暗号化を書いていない DB に ★" 'cfn/packed.json:1:"NoticeDb":{   （1 行に詰めた JSON を分けて読んだ）   ← StorageEncrypted が無い' "$IC17"
starred  "audit_grep[17]: 1 行に詰めた CloudFormation の JSON でメタデータの方式を書いていないインスタンスに ★" 'cfn/packed.json:1:"NoticeQueueHost":{' "$IC17"
absent   "audit_grep[17]: 1 行に詰めた CloudFormation の JSON で全項目を書いた DB を並べない（文字列の中の括弧とカンマで分けない）" "NoticeVault" "$IC17"
contains "audit_grep[17]: CloudFormation で公開アクセスのブロックを false にした行を並べる" "cfn/stack.yaml:52:" "$IC17"
contains "audit_grep[17]: CloudFormation の公開の ACL を並べる" "cfn/stack.yaml:50:" "$IC17"
starred  "audit_grep[17]: Azure ですべての IP から DB へ届く防火壁の規則に ★" '"azurerm_mssql_firewall_rule" "all"' "$IC17"
unstarred "audit_grep[17]: Azure のサービスすべてを許す防火壁の規則は並べるだけ" '"azurerm_mssql_firewall_rule" "azure_services"' "$IC17"
absent   "audit_grep[17]: Azure で接続元を絞った防火壁の規則を並べない" '"office"' "$IC17"
unstarred "audit_grep[17]: Azure で公開の可否を書いていないストレージアカウントを並べる" '"azurerm_storage_account" "uploads"' "$IC17"
absent   "audit_grep[17]: Azure で公開を許さないと書いたストレージアカウントを並べない" '"azurerm_storage_account" "private"' "$IC17"
contains "audit_grep[17]: Azure のコンテナの匿名の読み取りを並べる" "tf/azure.tf:19:" "$IC17"
contains "audit_grep[17]: Azure の受信元を限定しない規則を並べる" "tf/azure.tf:27:" "$IC17"
starred  "audit_grep[17]: Google Cloud の SQL の authorized_networks の 0.0.0.0/0 に ★" "tf/gcp.tf:35:        value = \"0.0.0.0/0\"   ← authorized_networks" "$IC17"
absent   "audit_grep[17]: Google Cloud の SQL で接続元を絞ったものに ★ を付けない" "198.51.100.0/24" "$IC17"
unstarred "audit_grep[17]: Google Cloud で公開の防止を書いていないバケットを並べる" '"google_storage_bucket" "exports"' "$IC17"
absent   "audit_grep[17]: Google Cloud で公開の防止を enforced にしたバケットを並べない" '"locked"' "$IC17"
starred  "audit_grep[17]: Helm の values.yaml の既定の特権に ★" "charts/web/values.yaml:9:" "$IC17"
starred  "audit_grep[17]: Helm の values.yaml の既定の hostNetwork に ★" "charts/web/values.yaml:11:" "$IC17"
unstarred "audit_grep[17]: Helm の values.yaml の既定の root は並べるだけ" "charts/web/values.yaml:7:" "$IC17"
absent   "audit_grep[17]: Helm でテンプレートが参照しない値を並べない" "charts/web/values.yaml:13:" "$IC17"
absent   "audit_grep[17]: Helm で正しく作ったチャートを並べない" "charts/api/values.yaml" "$IC17"

# 資料 14 の観点のうち、iOS のキーチェーン・ATS の例外・UserDefaults の書き方と、Expo の公開用の名前と設定の ATS（架空の題材 mobile-ios）
MI="$TMP/mobile-ios"; fixture_cp "$ROOT/tests/fixtures/mobile-ios" "$MI"
MIO="$(bash "$SKILL/scripts/audit_grep.sh" "$MI" 2>&1)"
MI18="$(printf '%s\n' "$MIO" | LC_ALL=C awk 'index($0, "=== 18.") == 1 { f = 1; next } f && /^=== / { exit } f')"
MI4B="$(printf '%s\n' "$MIO" | LC_ALL=C awk 'index($0, "=== 4b.") == 1 { f = 1; next } f && /^=== / { exit } f')"
starred  "audit_grep[18]: kSecAttrAccessibleAlways に ★"                       "TokenStore.swift:10:" "$MI18"
starred  "audit_grep[18]: Expo の SecureStore.ALWAYS に ★"                      "secure.ts:5:  await SecureStore.setItemAsync('session', t, { keychainAccessible: SecureStore.ALWAYS });   ← 端末のロック中" "$MI18"
absent   "audit_grep[18]: 端末に閉じたキーチェーンの値に ★ を付けない"          "TokenStore.swift:19:" "$MI18"
absent   "audit_grep[18]: コメントアウトしたキーチェーンの値を拾わない"         "TokenStore.swift:24:" "$MI18"
unstarred "audit_grep[18]: iCloud キーチェーンへの同期を並べる"                 "TokenStore.swift:11:" "$MI18"
starred  "audit_grep[18]: 変数に置いた UserDefaults への資格情報の書き込みに ★" "TokenStore.swift:27:" "$MI18"
absent   "audit_grep[18]: 資格情報でない UserDefaults の書き込みに ★ を付けない" "TokenStore.swift:28:" "$MI18"
starred  "audit_grep[18]: @AppStorage の資格情報の名前に ★"                    "TokenStore.swift:33:" "$MI18"
starred  "audit_grep[18]: Objective-C の NSUserDefaults の資格情報の書き込みに ★" "Legacy.m:5:" "$MI18"
unstarred "audit_grep[18]: ほかの例外と一緒の NSAllowsArbitraryLoads は並べるだけ（iOS 10 以降は無視される）" "ios/App/Info.plist:6:" "$MI18"
unstarred "audit_grep[18]: 古い TLS を許す ATS の例外を並べる"                 "ios/App/Info.plist:14:" "$MI18"
unstarred "audit_grep[18]: 前方秘匿性を外す ATS の例外を並べる"                "ios/App/Info.plist:16:" "$MI18"
absent   "audit_grep[18]: 既定どおりの ATS の例外を並べない"                   "ios/App/Info.plist:2" "$MI18"
starred  "audit_grep[18]: Expo の設定の NSAllowsArbitraryLoads に ★"           "app.json:7:" "$MI18"
starred  "audit_grep[4b]: 秘密の語を含む EXPO_PUBLIC_ の名前に ★"             "EXPO_PUBLIC_SUPABASE_SERVICE_ROLE_KEY" "$MI4B"
starred  "audit_grep[4b]: SECRET を含む EXPO_PUBLIC_ の名前に ★"              "EXPO_PUBLIC_WEBHOOK_SECRET" "$MI4B"
unstarred "audit_grep[4b]: 公開前提の anon key に ★ を付けない"                "EXPO_PUBLIC_SUPABASE_ANON_KEY" "$MI4B"
unstarred "audit_grep[4b]: 公開前提の publishable key に ★ を付けない"         "EXPO_PUBLIC_STRIPE_PUBLISHABLE_KEY" "$MI4B"

# ロックファイルの要否を、パッケージの定義とロックファイルの組で決める（0 節）。その場で小さな構成を作って当てる
LP="$TMP/lock-pairs"; mkdir -p "$LP/pinned" "$LP/ranged" "$LP/toolonly" "$LP/gomod"
printf 'django==4.2.11 \\\n    --hash=sha256:0000\nrequests===2.31.0\n# 注記\n-r base.txt\n' > "$LP/pinned/requirements.txt"
printf 'django>=4.2\n' > "$LP/ranged/requirements.txt"
printf '[tool.black]\nline-length = 100\n' > "$LP/toolonly/pyproject.toml"
printf 'module example.test/app\n\ngo 1.22\n\nrequire example.test/lib v1.0.0\n' > "$LP/gomod/go.mod"
LPP="$(bash "$SKILL/scripts/audit_grep.sh" "$LP/pinned" 2>&1 | grep -F -A1 'ロックファイル  ')"
LPR="$(bash "$SKILL/scripts/audit_grep.sh" "$LP/ranged" 2>&1 | grep -F -A1 'ロックファイル  ')"
LPT="$(bash "$SKILL/scripts/audit_grep.sh" "$LP/toolonly" 2>&1 | grep -F -A1 'ロックファイル  ')"
LPG="$(bash "$SKILL/scripts/audit_grep.sh" "$LP/gomod" 2>&1 | grep -F -A1 'ロックファイル  ')"
contains "audit_grep[依存]: requirements.txt をすべて == で固定していればロックの代わりと言う" "requirements.txt で版を == で固定している" "$LPP"
absent   "audit_grep[依存]: すべて固定した requirements.txt に ★ を付けない"       "★" "$LPP"
starred  "audit_grep[依存]: 範囲で書いた requirements.txt にロックが無ければ ★"   "★ Python の依存の定義（requirements.txt）" "$LPR"
contains "audit_grep[依存]: ツールの設定だけの pyproject.toml は定義に数えない"    "対象外（依存を宣言したパッケージの定義が無い）" "$LPT"
contains "audit_grep[依存]: Go は go.mod が版を決めると言う"                      "Go は go.mod が版を決め" "$LPG"
absent   "audit_grep[依存]: Go にロックファイルを求めない"                         "★" "$LPG"

# Angular のようなフロント専用の枠組みには、そもそもハンドラが無い。
# 見るのは「クライアントに出る値」と「HTML を直接書き込む箇所」になる。
if [[ -d "$ROOT/tests/fixtures/repo-angular" ]]; then
  fixture_cp "$ROOT/tests/fixtures/repo-angular" "$TMP/repo-angular"
  A2="$(bash "$SKILL/scripts/audit_grep.sh" "$TMP/repo-angular" 2>&1)"
  contains "audit_grep[angular]: クライアント露出の特権鍵名" \
           "NG_APP_SUPABASE_SERVICE_ROLE_KEY" "$A2"
fi

# --- scan_secrets.sh ---
# わざと深い場所に置く。この検査は以前、絶対パスが長いと検出内容が表示幅から
# 押し出されて読めなくなる不具合があった。浅い場所に置くと再現しないため、
# パスの長さそのものをテストの条件にしている。
REP="$TMP/deeply/nested/output/directory/for/the/security/assessment/report"
mkdir -p "$REP"
# 以下はすべて架空。検出できるかを見るためだけの値。
cat > "$REP/README.md" <<'EOF'
# ダミーの報告書
JWT: eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.eyJyb2xlIjoiYW5vbiIsImlhdCI6MTYwMH0.zzzzzzzzzz
接続文字列: postgresql://user:pass@db.example.com:5432/app
連絡先: taro.yamada@example.invalid、電話 03-0000-0000
所在地: 東京都渋谷区神南1-2-3。この行は長い。切り詰めが文字の途中で起きると、行末の日本語が壊れる。末尾の目印は神奈川県横浜市西区5-6
カード: 4111 1111 1111 1111
select * from users を実行した。
EOF
# 鍵の形式と、個人情報の書き方の揺れ。1 行に 1 つだけ置き、行番号で「どの形式を拾えたか」を見る。
# 拡張子で絞っていたころに素通りしていた .yml / .env / .har / .log / 大文字の .MD に分けて置く。
# 値はすべて架空（DUMMY / FIXTURE を含む）。ドメインは .test / example.com だけを使う。
cat > "$REP/keys.yml" <<'EOF'
openai: sk-proj-FIXTUREDUMMY0123456789abcdefXYZ
openai_old: sk-FIXTUREDUMMY0123456789abcdefFIXTUREDUMMY01234567
anthropic: sk-ant-api03-FIXTUREDUMMY0123456789abcdef
gh1: github_pat_11FIXTUREDUMMY0123456789_abcdefFIXTURE
gh2: gho_FIXTUREDUMMY0123456789abcdefABCD
twilio_sid: AC<HEX32>
twilio_key: SK<HEX32>
stripe_r: rk_live_FIXTUREDUMMY0123456789
stripe_t: sk_test_FIXTUREDUMMY0123456789
whsec: whsec_FIXTUREDUMMY0123456789abcdef
npm: npm_FIXTUREDUMMY0123456789abcdefABCDEF
slackapp: xapp-1-AFIXTUREDUMMY0-0123456789-abcdef
slackhook: https://hooks.slack.test/services/TFIXTURE0/BFIXTURE0/DUMMYDUMMYDUMMYDUMMY
aws: ASIAFIXTUREDUMMY0123
sendgrid: SG.FIXTUREDUMMY01234567.FIXTUREDUMMY0123456789abcdef
url: https://admin:FIXTUREDUMMYPASS9@api.example.com/v1
EOF
# Twilio の形の架空の値は、実行時に組み立ててから書く。鍵の形のままリポジトリに置くと、
# GitHub の push protection が本物の鍵として push を止める（2.18.0 の公開で実際に止まった）
H32=0123456789abcdef0123456789abcdef
sed "s/<HEX32>/${H32}/" "$REP/keys.yml" > "$REP/keys.yml.t" && mv "$REP/keys.yml.t" "$REP/keys.yml"
printf '%s\n' '{ "type": "service_account", "project_id": "fixture-dummy" }' > "$REP/sa.json"
cat > "$REP/.env" <<'EOF'
API_KEY=FIXTUREDUMMY0123456789abcdef
aws_secret_access_key = FIXTUREDUMMY0123456789abcdefFIXTURE
PASSWORD="FIXTUREDUMMYPassword0123"
EOF
printf '%s\n' '{"name": "Authorization", "value": "Bearer FIXTUREDUMMYTOKEN0123456789abcdef"}' > "$REP/req.har"
printf '%s\n' '-----BEGIN PGP PRIVATE KEY BLOCK-----' > "$REP/pgp.log"
cat > "$REP/NOTES.MD" <<'EOF'
SELECT * FROM users;
電話 09000000000
電話 (03)0000-0000
電話 03(0000)0000
電話 +81 90 0000 0000
電話 ０９０－００００－００００
番号 １２３４５６７８９０１２
アメックス 3782 822463 10005
住所 渋谷区神南1-2-3
住所 横浜市西区みなとみらい2丁目3番1号
〒150-0000 へ送付
TEL.03-0000-0000
EOF
# xlsx の台帳。grep はバイナリとして読み飛ばすので、展開して見ているかを確かめる。
# 空白を含むパスに置く。セルの文字列・インライン文字列・コメントの 3 か所に 1 つずつ置く。
mkdir -p "$REP/台帳 dir"
python3 - "$REP/台帳 dir/台帳 v1.xlsx" <<'PYEOF'
import sys, zipfile
with zipfile.ZipFile(sys.argv[1], "w", zipfile.ZIP_DEFLATED) as z:
    z.writestr("[Content_Types].xml", "<Types/>")
    # 3 つ目は、電話番号の途中で書式が変わったリッチテキスト（<r> の断片が 2 つ）と、ふりがな（<rPh>）
    z.writestr("xl/sharedStrings.xml",
               '<?xml version="1.0"?><sst><si><t>接続: postgresql://fixture:FIXTUREDUMMY0@db.example.com/app</t></si>'
               '<si><t xml:space="preserve">鍵 AKIAFIXTUREDUMMY0123 &amp; 電話 090-0000-0000</t></si>'
               '<si><r><t>電話 080-</t></r><r><rPr><b/></rPr><t>0000-0000</t></r><rPh sb="0" eb="2"><t>デンワ</t></rPh></si></sst>')
    z.writestr("xl/worksheets/sheet1.xml",
               '<worksheet><sheetData><row r="1"><c r="A1" t="inlineStr"><is><t>'
               'sk-proj-FIXTUREDUMMY0123456789abcdefXYZ</t></is></c></row></sheetData></worksheet>')
    z.writestr("xl/comments1.xml",
               '<comments><commentList><comment ref="B2"><text><t>〒150-0000</t></text></comment></commentList></comments>')
PYEOF
# docx と pptx の報告書も同じく展開して見る。docx は電話番号の途中で書式が変わり、文字が 2 つの断片に
# 分かれた形にする（断片ごとに見ると当たらない）。PDF は中身を読めないので、未検査として名前を出す。
python3 - "$REP/報告書.docx" "$REP/説明.pptx" <<'PYEOF'
import sys, zipfile
with zipfile.ZipFile(sys.argv[1], "w", zipfile.ZIP_DEFLATED) as z:
    z.writestr("[Content_Types].xml", "<Types/>")
    z.writestr("word/document.xml",
               '<w:document><w:body><w:p><w:r><w:t>連絡先 090-</w:t></w:r>'
               '<w:r><w:rPr><w:b/></w:rPr><w:t>0000-0000</w:t></w:r></w:p></w:body></w:document>')
with zipfile.ZipFile(sys.argv[2], "w", zipfile.ZIP_DEFLATED) as z:
    z.writestr("[Content_Types].xml", "<Types/>")
    z.writestr("ppt/slides/slide1.xml",
               '<p:sld><a:p><a:r><a:t>鍵 sk-proj-FIXTUREDUMMY0123456789abcdefXYZ</a:t></a:r></a:p></p:sld>')
PYEOF
# コードの引用に残った値。関数の引数と、パスワードらしき名前への短い値の代入（値はすべて架空）
cat > "$REP/code-quote.md" <<'EOF'
引用: bcrypt.hash('FIXTUREpw1', 10)
引用: jwt.sign(payload, 'fixture-dev-key')
引用: password: 'hunter2x'
const DB_PASSWORD = "fixtr9pw"
全アカウントが同一パスワード'fixtjapw'で作成されている。初期の暗証番号は「fixt4pin」
EOF
# 設定ファイルを引用したときに残る鍵。Python の b'…' と、記号を含む値（どちらも以前は取りこぼした）
cat > "$REP/settings-quote.md" <<'EOF'
KEY = b'FIXTDUMMY910111212345678910111212'
SECRET_KEY = 'fixT#DUMMY-qd(mq0pdn9ma*ls!h+4'
EOF
printf '%%PDF-1.4 fixture\n' > "$REP/報告書.pdf"
# 引用符の無い文の中の値、パスワードのハッシュ、鍵ファイルを base64 にした環境変数、Azure・Mailgun の鍵、
# OpenRouter の鍵、git の履歴から写した GitHub の代理アドレス（値はすべて架空）。
# Azure と Mailgun の形は、Twilio と同じく実行時に組み立てる（鍵の形のままリポジトリに置かない）
cat > "$REP/more.md" <<'EOF'
初期パスワードは FixtDUMMY9 です。
$2b$10$FIXTUREDUMMYFIXTUREDUMMYFIXTUREDUMMYFIXTUREDUMMY01234
GOOGLE_CREDENTIALS_BASE64=eyJ0eXBlFIXTUREDUMMY0123456789
<AZURE>
mailgun: key-<HEX32>
openrouter: sk-or-v1-FIXTUREDUMMY0123456789abcdef
author: 12345+fixture-user@users.noreply.github.com
EOF
AZ="$(printf 'DefaultEndpointsProtocol=https;AccountName=fixture;Account%s=%s==' Key FIXTUREDUMMYFIXTUREDUMMYFIXTUREDUMMYFIXTURE01)"
sed -e "s/<HEX32>/${H32}/" -e "s/<AZURE>/${AZ}/" "$REP/more.md" > "$REP/more.md.t" && mv "$REP/more.md.t" "$REP/more.md"
# 文字コードの違うテキスト。UTF-16（BOM 付き。Windows の PowerShell の「>」で書き出した形）と、
# Shift_JIS の CSV（表計算ソフトの「CSV」で書き出した形）。grep -I は前者を丸ごと飛ばし、後者は日本語が一致しない。
# NUL を含むファイル（画像）は中身を見られないので、未検査として名前を出す
python3 - "$REP" <<'PYEOF'
import os, sys
d = sys.argv[1]
open(os.path.join(d, "ps-out.txt"), "wb").write("鍵 AKIAFIXTUREDUMMY0456\r\n".encode("utf-16"))
open(os.path.join(d, "clients.csv"), "wb").write("氏名,住所\r\nダミー,大阪府大阪市北区梅田9-9-9\r\n".encode("cp932"))
open(os.path.join(d, "screen.bin"), "wb").write(b"\x89PNG\r\n\x1a\n\x00\x00\x00\rIHDR")
PYEOF
# LC_ALL=C で走らせる。伏字の前に残す部分はバイト単位で切るため、日本語の途中で切れる。
# 不完全なバイト列を落とす処理が働いているかは、この条件でないと確かめられない。
S="$(env LC_ALL=C bash "$SKILL/scripts/scan_secrets.sh" "$REP" 2>&1)"; S_RC=$?
for pair in "JWT 形式のトークン" "接続文字列" "メールアドレス" "電話番号らしき並び" \
            "クレジットカード番号らしき並び" "住所らしき記述" "select * の使用"; do
  contains "scan_secrets: $pair" "$pair" "$S"
done
# 検出内容が読める形で出ているか（長いパスに食われて消えていないか）
# 検出行が "./" で始まる（検査対象からの相対パス）こと。絶対パスのままだと、
# パスの長さしだいで肝心の検出内容が表示幅から押し出される。
if grep -E '^  \./README\.md:[0-9]+:' <<<"$S" >/dev/null; then
  ok "scan_secrets: 検出行の中身が表示される（相対パスで出る）"
else ng "scan_secrets: 検出行の中身が表示される" "検出行が相対パスで始まっていない"; fi
# 日本語が文字化けしていないか
# 伏字の前に残す部分が文字の途中で切れると、不正なバイト列が出力に混ざる。
# 特定の文字があるかではなく「出力全体が正しい UTF-8 か」で見る。
if printf '%s' "$S" | python3 -c "import sys; sys.stdin.buffer.read().decode('utf-8')" 2>/dev/null; then
  ok "scan_secrets: 日本語が壊れない（出力が正しい UTF-8）"
else ng "scan_secrets: 日本語が壊れない" "出力に不正な UTF-8 バイト列が混ざっている"; fi

# 形式ごとに、正しい種類の節に、その行が出ているか。
# 種類の見出しがあるだけでは、どの形式を取りこぼしたかが分からない。
ss_sec() { printf '%s\n' "$S" | awk -v l="[検出] $1" '$0 == l { f = 1; next } /^\[検出\]/ { f = 0 } /^$/ { f = 0 } f'; }
while IFS='|' read -r label loc what; do
  [[ -n "$label" ]] || continue
  contains "scan_secrets[形式]: $what" "  $loc: " "$(ss_sec "$label")"
done <<'EOF'
パスワード・鍵らしき値の直書き（関数の引数・短い値の代入）|./code-quote.md:1|ハッシュ関数に渡した値
パスワード・鍵らしき値の直書き（関数の引数・短い値の代入）|./code-quote.md:2|署名に渡した鍵
パスワード・鍵らしき値の直書き（関数の引数・短い値の代入）|./code-quote.md:3|password への短い値
パスワード・鍵らしき値の直書き（関数の引数・短い値の代入）|./code-quote.md:4|大文字の定数への短い値
パスワード・鍵らしき値の直書き（関数の引数・短い値の代入）|./code-quote.md:5|日本語の文の中の値
LLM の鍵（OpenAI・Anthropic・OpenRouter ほか）|./keys.yml:1|OpenAI（sk-proj-）
LLM の鍵（OpenAI・Anthropic・OpenRouter ほか）|./keys.yml:2|OpenAI（旧形式の sk-）
LLM の鍵（OpenAI・Anthropic・OpenRouter ほか）|./keys.yml:3|Anthropic（sk-ant-）
コード管理・パッケージのトークン（GitHub・npm）|./keys.yml:4|GitHub（github_pat_）
コード管理・パッケージのトークン（GitHub・npm）|./keys.yml:5|GitHub（gho_）
クラウド・決済の鍵（AWS・Azure・Stripe・Twilio・SendGrid・Mailgun）|./keys.yml:6|Twilio（AC）
クラウド・決済の鍵（AWS・Azure・Stripe・Twilio・SendGrid・Mailgun）|./keys.yml:7|Twilio（SK）
クラウド・決済の鍵（AWS・Azure・Stripe・Twilio・SendGrid・Mailgun）|./keys.yml:8|Stripe（rk_live_）
クラウド・決済の鍵（AWS・Azure・Stripe・Twilio・SendGrid・Mailgun）|./keys.yml:9|Stripe（sk_test_）
クラウド・決済の鍵（AWS・Azure・Stripe・Twilio・SendGrid・Mailgun）|./keys.yml:10|Stripe（whsec_）
コード管理・パッケージのトークン（GitHub・npm）|./keys.yml:11|npm（npm_）
チャットの鍵と Webhook（Slack）|./keys.yml:12|Slack（xapp-）
チャットの鍵と Webhook（Slack）|./keys.yml:13|Slack の Webhook URL
クラウド・決済の鍵（AWS・Azure・Stripe・Twilio・SendGrid・Mailgun）|./keys.yml:14|AWS（ASIA）
クラウド・決済の鍵（AWS・Azure・Stripe・Twilio・SendGrid・Mailgun）|./keys.yml:15|SendGrid（SG.）
URL に埋め込んだ認証情報（user:pass@）|./keys.yml:16|URL の user:pass@
Google・Supabase の鍵|./sa.json:1|GCP のサービスアカウント
key/secret への値の代入|./.env:1|引用符なしの API_KEY=
key/secret への値の代入|./.env:2|引用符なしの aws_secret_access_key =
key/secret への値の代入|./.env:3|大文字の PASSWORD=
key/secret への値の代入|./settings-quote.md:1|Python の b'…' で書いた KEY
key/secret への値の代入|./settings-quote.md:2|記号を含む値の SECRET_KEY
Authorization ヘッダの値|./req.har:1|HAR の Authorization: Bearer
秘密鍵ブロック|./pgp.log:1|PGP の秘密鍵ブロック
select * の使用|./NOTES.MD:1|大文字の SELECT * FROM
電話番号らしき並び|./NOTES.MD:2|電話番号（ハイフンなし）
電話番号らしき並び|./NOTES.MD:3|電話番号（(03) の括弧付き）
電話番号らしき並び|./NOTES.MD:4|電話番号（03(…) の括弧付き）
電話番号らしき並び|./NOTES.MD:5|電話番号（+81 と空白）
電話番号らしき並び|./NOTES.MD:6|電話番号（全角）
12 桁の数字の並び（マイナンバー等）|./NOTES.MD:7|全角の 12 桁
クレジットカード番号らしき並び|./NOTES.MD:8|American Express の 15 桁
住所らしき記述（都道府県なし）|./NOTES.MD:9|都道府県の無い住所（区＋番地）
住所らしき記述（都道府県なし）|./NOTES.MD:10|都道府県の無い住所（市＋丁目。ひらがなを挟む）
郵便番号|./NOTES.MD:11|単独の郵便番号
電話番号らしき並び|./NOTES.MD:12|電話番号（TEL. の直後。前の境界に英字の後の「.」を許す）
接続文字列|./台帳 dir/台帳 v1.xlsx[xl/sharedStrings.xml]:1|xlsx の台帳（セルの文字列）
クラウド・決済の鍵（AWS・Azure・Stripe・Twilio・SendGrid・Mailgun）|./台帳 dir/台帳 v1.xlsx[xl/sharedStrings.xml]:2|xlsx の台帳（同じセルの 2 つ目の値）
電話番号らしき並び|./台帳 dir/台帳 v1.xlsx[xl/sharedStrings.xml]:2|xlsx の台帳（実体参照 &amp; の後ろ）
LLM の鍵（OpenAI・Anthropic・OpenRouter ほか）|./台帳 dir/台帳 v1.xlsx[xl/worksheets/sheet1.xml]:1|xlsx の台帳（インライン文字列）
郵便番号|./台帳 dir/台帳 v1.xlsx[xl/comments1.xml]:1|xlsx の台帳（セルのコメント）
電話番号らしき並び|./報告書.docx[word/document.xml]:1|docx の本文（書式で 2 つに分かれた番号を段落でつなぐ）
LLM の鍵（OpenAI・Anthropic・OpenRouter ほか）|./説明.pptx[ppt/slides/slide1.xml]:1|pptx のスライド
電話番号らしき並び|./台帳 dir/台帳 v1.xlsx[xl/sharedStrings.xml]:3|xlsx の台帳（書式で 2 つに分かれた番号を文字列ごとにつなぐ）
パスワードらしき値（引用符の無い文）|./more.md:1|引用符の無い文の中のパスワード
パスワードのハッシュ（bcrypt・Argon2・crypt・PBKDF2）|./more.md:2|bcrypt のハッシュ
key/secret への値の代入|./more.md:3|credentials の名前への代入
クラウド・決済の鍵（AWS・Azure・Stripe・Twilio・SendGrid・Mailgun）|./more.md:4|Azure の AccountKey
クラウド・決済の鍵（AWS・Azure・Stripe・Twilio・SendGrid・Mailgun）|./more.md:5|Mailgun（key-）
LLM の鍵（OpenAI・Anthropic・OpenRouter ほか）|./more.md:6|OpenRouter（sk-or-v1-）
クラウド・決済の鍵（AWS・Azure・Stripe・Twilio・SendGrid・Mailgun）|./ps-out.txt[UTF-16 を UTF-8 に直して検査]:1|UTF-16 のテキスト
住所らしき記述|./clients.csv[Shift_JIS を UTF-8 に直して検査]:2|Shift_JIS の CSV
EOF

# 検出した値そのものを出さない。位置と種類と、先頭の数バイトだけを出す。
# 題材の値は、先頭 4 バイトより後ろに DUMMY を含むように作ってある。
for leak in "DUMMY" "456789abcdef" "yamada" "fixture-user" "梅田" "FIXTUREpw1" "hunter2x" "fixtr9pw" "fixtjapw" "fixt4pin" "0000-0000" "神南" "みなとみらい" "５６７８" "822463" "150-0000" "4111 1111"; do
  absent "scan_secrets: 検出した値を出さない（${leak}）" "$leak" "$S"
done
contains "scan_secrets: 伏字にした形で出す" "…<伏字>" "$S"
contains "scan_secrets: PDF を黙って飛ばさず未検査と知らせる" "./報告書.pdf（PDF・旧形式の Office は中身を読めない" "$S"
contains "scan_secrets: 説明用のドメインならメールのドメインを見せる" "ta…<伏字>@example.invalid" "$S"
contains "scan_secrets: GitHub の代理アドレスはドメインを見せる" "12…<伏字>@users.noreply.github.com" "$S"
contains "scan_secrets: テキストとして読めないファイルを未検査と知らせる" "./screen.bin（テキストとして読めない" "$S"
# 終了コード。検出があれば 2、検出が無くても見ていないファイルがあれば 3、どちらも無ければ 0
if [[ "$S_RC" -eq 2 ]]; then ok "scan_secrets: 検出があれば終了コード 2"
else ng "scan_secrets: 検出があれば終了コード 2" "終了コードが $S_RC"; fi
UO="$TMP/unread-only"; mkdir -p "$UO"; printf '%%PDF-1.4 fixture\n' > "$UO/a.pdf"
env LC_ALL=C bash "$SKILL/scripts/scan_secrets.sh" "$UO" >/dev/null 2>&1; UO_RC=$?
if [[ "$UO_RC" -eq 3 ]]; then ok "scan_secrets: 見ていないファイルだけなら終了コード 3"
else ng "scan_secrets: 見ていないファイルだけなら終了コード 3" "終了コードが $UO_RC"; fi

# 誤検出しない。日時・UUID・バージョン番号・英単語の連なり・説明文の変数名・鍵の接頭辞だけ。
# 数字の並びの検査は、境界を緩めるとここに当たる。
CLEAN="$TMP/clean-report"
mkdir -p "$CLEAN"
cat > "$CLEAN/clean.md" <<'EOF'
# 誤検出の題材（どれも検出されてはいけない）
日時 2026-09-25 10:00:00 / 2026-09-25T10:00:00+09:00 / 202609251030 / 1727246400
UUID 550e8400-e29b-41d4-a716-446655440000 / 550e8400-e29b-41d4-a716-123456789012
版 v1.2.3 / 10.0.19045.3803 / 2.17.3 / 1.0.123456789012 / 小数 1.0312345678
task-management-system-overview-for-the-assessment-document
API_KEY=process.env.API_KEY / password: string / token = getToken()
secret: "${SESSION_SECRET_FROM_ENV}" / key: "{{ vault_lookup_key_name }}" / SECRET_KEY = os.environ.get("DJANGO_SECRET_KEY_VALUE") / token: "process.env.GITHUB_TOKEN_VALUE"
区分 1-2 を参照。3 区分の 1-2-3 節。市区町村まではマスクする
sb_publishable_... という鍵、sk_live_ で始まる鍵、Bearer <トークン>
接続先は postgresql://<伏字>@db.example.com
接続文字列の書き方は postgres://<ユーザー>:<パスワード>@<ホスト>:<ポート>/<スキーマ> の形
設定は `postgres://${user}:${password}@${host}/${db}` のように環境変数から組み立てる
引用: bcrypt.hash('<伏字>', 10) / createHmac('sha256', key) / password: '<伏字>' / bcrypt.hash(password, 10)
jwt.sign(payload, JWT_SECRET, { algorithm: 'HS256', expiresIn: '1h' })
パスワードの強度が弱い。パスワードは「<伏字>」で、暗証番号は 4 桁
SQL の引用: WHERE email = '${email}' AND password = '${hash(password)}' / password = :password / password = '%s'
パスワードは`crypto.createHash('md5')`でハッシュ化される。パスワード「hashPassword(x)」を呼ぶ
カード番号の列は 1000000000000000〜9999999999999999 の範囲で検証する
コミットの作者は noreply@github.com、取得元は git@github.com:fixture/app.git
パスワードは 12 文字以上 / パスワードは bcrypt で保存 / パスワードを 2026-09-29 に変更 / パスワードは SHA-256 でハッシュ化
パスワードを v2.1.0 で見直し / 暗証番号は 4 桁 / パスワード：PBKDF2 を使う
差し込みの引用: password = '${userPassword}' / password: "{{vaultPassword}}" / password = '#{pw_value}'
EOF
C="$(env LC_ALL=C bash "$SKILL/scripts/scan_secrets.sh" "$CLEAN" 2>&1)"; C_RC=$?
if grep '^検出なし。$' <<<"$C" >/dev/null; then
  ok "scan_secrets: 誤検出しない（日時・UUID・版・説明文）"
else ng "scan_secrets: 誤検出しない（日時・UUID・版・説明文）" "$(printf '%s' "$C" | grep -A2 '^\[検出\]' | head -6 | tr '\n' ' ')"; fi
if [[ "$C_RC" -eq 0 ]]; then ok "scan_secrets: 検出が無く、すべて見たなら終了コード 0"
else ng "scan_secrets: 検出が無く、すべて見たなら終了コード 0" "終了コードが $C_RC"; fi

# unzip が無い環境では、xlsx を黙って素通りさせず、見ていないことを出す。
# unzip だけを除いた PATH を作って走らせる。
NB="$TMP/no-unzip-bin"; mkdir -p "$NB"
for t in grep sed cut iconv find sort mktemp rm awk tr head xargs; do
  p="$(command -v "$t" 2>/dev/null)" && ln -sf "$p" "$NB/$t"
done
U2="$(PATH="$NB" "$BASH" "$SKILL/scripts/scan_secrets.sh" "$REP" 2>&1)"
contains "scan_secrets: unzip が無いと xlsx を未検査と知らせる" "台帳 v1.xlsx（unzip が無い）" "$U2"

# --- make_register.py ---
PY_BIN=""
for c in python3 /usr/bin/python3 python; do
  command -v "$c" >/dev/null 2>&1 || continue
  "$c" -c 'import openpyxl' 2>/dev/null && { PY_BIN="$c"; break; }
done
# openpyxl が無いときの案内。import で失敗する openpyxl を PYTHONPATH の先頭に置いて、
# どの環境でも「無い」状態を作る。Homebrew の python3.13 / 3.14 は PEP 668 で pip install が
# 失敗するので、pip だけを案内すると、利用者は案内どおりにして失敗する。
FAKE="$TMP/no-openpyxl/openpyxl"; mkdir -p "$FAKE"
printf '%s\n' 'raise ImportError("題材: openpyxl が無い状態を作る")' > "$FAKE/__init__.py"
msg="$(PYTHONPATH="$TMP/no-openpyxl" python3 "$SKILL/scripts/make_register.py" "$TMP/x.xlsx" 2>&1 || true)"
contains "make_register: openpyxl 不在時に案内を出す" "openpyxl が見つからない" "$msg"
contains "make_register: 導入の案内に venv がある（PEP 668 の環境向け）" "python3 -m venv" "$msg"
absent   "make_register: 仮想環境を今のディレクトリ（評価対象かもしれない）に作らせない" ".venv/bin" "$msg"
contains "make_register: 導入の案内に uv がある" "uv run --with openpyxl" "$msg"
contains "make_register: 導入の案内に apt がある" "apt install python3-openpyxl" "$msg"
if [[ -z "$PY_BIN" ]]; then
  skip "make_register: openpyxl を持つ python が無いため省略"
else
  for mode in none owasp full; do
    M="$("$PY_BIN" "$SKILL/scripts/make_register.py" "$TMP/r-$mode.xlsx" --frameworks "$mode" 2>&1)"
    case "$mode" in
      none)  want="シート 7 枚" ;;
      owasp) want="シート 8 枚" ;;
      full)  want="シート 10 枚" ;;
    esac
    contains "make_register: --frameworks $mode で $want" "$want" "$M"
  done
  # オプションごとの中身。シート数だけでは、中の項目が消えても気づけない
  M2="$("$PY_BIN" "$SKILL/scripts/make_register.py" "$TMP/r-2021.xlsx" --owasp 2021 2>&1)"
  contains "make_register: --owasp 2021 が選べる" "OWASP 2021 版" "$M2"
  # --api は一般の Top 10 と両方を並べない。OWASP のシートを同じ番号のまま置き換える。
  # 以前は owasp / full で両方が並んでいた（コメントと 06 は「並べない」と書いていた）。
  M3="$("$PY_BIN" "$SKILL/scripts/make_register.py" "$TMP/r-api.xlsx" --frameworks full --api 2>&1)"
  contains "make_register: --api（full）で OWASP のシートを API のシートに置き換える" "4_API_Top10" "$M3"
  contains "make_register: --api（full）でもシートは 10 枚（★の判定を含む）" "シート 10 枚" "$M3"
  absent "make_register: --api（full）で一般の Top 10 と両方を並べない" "OWASP_Top10," "$M3"
  M4="$("$PY_BIN" "$SKILL/scripts/make_register.py" "$TMP/r-api-owasp.xlsx" --api 2>&1)"
  contains "make_register: --api（owasp）で OWASP のシートを API のシートに置き換える" "7_API_Top10" "$M4"
  contains "make_register: --api（owasp）でもシートは 8 枚（★の判定を含む）" "シート 8 枚" "$M4"
  absent "make_register: --api（owasp）で一般の Top 10 と両方を並べない" "7_枠組みへの当てはめ" "$M4"
  M5="$("$PY_BIN" "$SKILL/scripts/make_register.py" "$TMP/r-api-none.xlsx" --frameworks none --api 2>&1)"
  contains "make_register: --api（none）で API のシートが 1 枚増える" "シート 8 枚" "$M5"
  # --rows: Markdown の表で書いた行を取り込む。指摘を 1 回の出力に全部書かず、数件ずつ書き足せるようにするため
  RW="$TMP/rows"; mkdir -p "$RW"
  cat > "$RW/a.md" <<'MDEOF'
表の外の行は読まない

## 指摘事項一覧
| ID | 判定 | 優先度 | 状態 | 指摘事項 | AI実装(h) | 是正案 |
|---|---|---|---|---|---|---|
| S-01 | 問題あり | P1 | 未対応 | 一覧の取得で A \| B の形 | 1.5 | 持ち主で絞る<br>同じ形も直す |

## 未確認事項
| No | 確認したい情報 | 重要度 | 影響する項目 |
|---|---|---|---|
| U-1 | 本番の設定 | 高 | S-01 |
MDEOF
  cat > "$RW/b.md" <<'MDEOF'
## 3_指摘事項一覧
| ID | 判定 | 優先度 | 状態 | 指摘事項 |
|---|---|---|---|---|
| S-02 | 問題あり | P2 | 未対応 | 二つ目 |

## 未確認事項
| No | 確認したい情報 | 重要度 |
|---|---|---|
| U-2 | 二つ目 | 中 |
| U-3 | 三つ目 | 低 |
| U-1 | | 中 |

## 総合評価
| 項目 | 値 |
|---|---|
| 対象リビジョン | 0123abc |

| 観点 | 結果 |
|---|---|
| 02 A. 認可 | 指摘あり |
MDEOF
  RM="$("$PY_BIN" "$SKILL/scripts/make_register.py" "$RW/r.xlsx" --frameworks none --rows "$RW/a.md" "$RW/b.md" 2>&1)"
  contains "make_register --rows: 取り込んだ行の数を出す" "3_指摘事項一覧: 足した行 2・書き換えた行 0" "$RM"
  RV="$("$PY_BIN" - "$RW/r.xlsx" <<'PYEOF' 2>&1
import sys, openpyxl
wb = openpyxl.load_workbook(sys.argv[1])
f, u, s = wb["3_指摘事項一覧"], wb["5_未確認事項"], wb["1_総合評価"]
print("A4", f["A4"].value, "A5", f["A5"].value, "A6", f["A6"].value)
print("G4", repr(f["G4"].value), "L4", repr(f["L4"].value), "J4", type(f["J4"].value).__name__)
print("U", [u.cell(row=r, column=1).value for r in range(5, 9)], "C5", u["C5"].value, "E5", u["E5"].value)
notes = sorted(m.min_row for m in u.merged_cells.ranges if m.min_row > 4)
print("注記", "重ならない" if notes and notes[0] > 8 else f"重なる {notes}")
fill = f["A4"].fill.fgColor.rgb if f["A4"].fill.fill_type else ""
print("例示の網掛け", "残る" if str(fill)[-6:].upper() == "FFFBEA" else "無い")
obs = [r for r in range(1, s.max_row + 1) if s.cell(row=r, column=1).value == "02 A. 認可"][0]
print("前提", s["B6"].value, "観点", s.cell(row=obs, column=2).value)
PYEOF
)"
  contains "make_register --rows: 複数のファイルの行を順に足す（例示行を上書きする）" "A4 S-01 A5 S-02 A6 None" "$RV"
  contains "make_register --rows: \\| を | に、<br> を改行にする" "G4 '一覧の取得で A | B の形' L4 '持ち主で絞る\\n同じ形も直す'" "$RV"
  contains "make_register --rows: 数字だけのセルは数値で入れる（工数の合計が数える）" "J4 float" "$RV"
  contains "make_register --rows: No が同じ行は書いた列だけを書き換える" "U ['U-1', 'U-2', 'U-3', None] C5 中 E5 S-01" "$RV"
  contains "make_register --rows: 注記を入れた行の下へ移す" "注記 重ならない" "$RV"
  contains "make_register --rows: 例示行の網掛けを外す" "例示の網掛け 無い" "$RV"
  contains "make_register --rows: 「| 項目 | 値 |」と観点の一覧の表を書ける" "前提 0123abc 観点 指摘あり" "$RV"
  RF="$("$PY_BIN" "$SKILL/scripts/make_register.py" --finalize "$RW/r.xlsx" "$RW/out.xlsx" 2>&1 || true)"
  absent "make_register --rows: 取り込んだ表に、仕上げが止める見本の文を残さない" "3_指摘事項一覧!" "$RF"
  printf '## 指摘事項一覧\n| ID | 判定 |\n|---|---|\n| S-01 | 問題あり | 余り |\n' > "$RW/bad1.md"
  printf '## 指摘事項一覧\n| ID | 重さ |\n|---|---|\n| S-01 | 高 |\n' > "$RW/bad2.md"
  printf '## 無いシート\n| ID |\n|---|\n| S-01 |\n' > "$RW/bad3.md"
  for b in 1 2 3; do
    BE="$("$PY_BIN" "$SKILL/scripts/make_register.py" "$RW/bad$b.xlsx" --rows "$RW/bad$b.md" 2>&1)"; BRC=$?
    [[ $BRC -eq 1 && ! -e "$RW/bad$b.xlsx" ]] && ok "make_register --rows: 誤った表（${b}）では台帳を作らず終了コード 1" \
      || ng "make_register --rows: 誤った表（${b}）では台帳を作らず終了コード 1" "終了コード $BRC"
    case $b in 1) want="列の数が見出しと違う" ;; 2) want="見出しの行が無い" ;; 3) want="が台帳に無い" ;; esac
    contains "make_register --rows: 誤った表（${b}）の理由を出す" "$want" "$BE"
  done
  # 窓枠（pane）の無いシートで、選択範囲が窓枠を指していないこと。openpyxl は枠の固定を外しても選択範囲の pane を残し、
  # Excel が開くたびに「修復されたレコード: … パーツ内のビュー」を出していた（実案件の台帳で、総合評価のシートがこの形だった）。
  # openpyxl で読み直すと見えないので、中の XML を直接読む。生成したすべての組み合わせの台帳で確かめる
  VW="$("$PY_BIN" - "$TMP"/r-*.xlsx <<'PYEOF' 2>&1
import re, sys, zipfile
bad = []
for f in sys.argv[1:]:
    z = zipfile.ZipFile(f)
    for n in z.namelist():
        if not re.match(r"xl/worksheets/sheet\d+\.xml$", n): continue
        for v in re.findall(r"<sheetView .*?</sheetView>", z.read(n).decode("utf-8"), re.S):
            if "<pane " not in v and re.search(r"<selection [^>]*pane=", v): bad.append(f"{f.rsplit('/', 1)[-1]}:{n}")
print("NG " + " ".join(bad) if bad else f"ALL OK {len(sys.argv) - 1}")
PYEOF
)"
  if grep -E '^ALL OK [1-9]' <<<"$VW" >/dev/null; then ok "make_register: 窓枠の無いシートの選択範囲が、無い窓枠を指さない（Excel の修復を出さない）"
  else ng "make_register: 窓枠の無いシートの選択範囲が、無い窓枠を指さない（Excel の修復を出さない）" "$VW"; fi
  V2="$("$PY_BIN" - "$TMP/r-2021.xlsx" "$TMP/r-full.xlsx" "$TMP/r-api.xlsx" <<'PYEOF' 2>&1
import sys
from openpyxl import load_workbook
bad = []
w = load_workbook(sys.argv[1])["7_枠組みへの当てはめ"]
a10 = [w.cell(r,2).value for r in range(5,15) if w.cell(r,1).value == "A10"]
if not a10 or "Server-Side Request Forgery" not in a10[0]: bad.append("2021 版の A10 が SSRF でない")
wb = load_workbook(sys.argv[2])
w = wb["4_OWASP_Top10"]
a10 = [w.cell(r,2).value for r in range(5,15) if w.cell(r,1).value == "A10"]
if not a10 or "Exceptional" not in a10[0]: bad.append("2025 版の A10 が例外処理でない")
ws = wb["3_個人情報セキュリティ"]
# 区分は個人情報保護委員会ガイドライン（通則編）10（別添）の 7 区分と一致すること
AREAS = {"基本方針の策定", "取扱いに係る規律の整備", "組織的安全管理措置", "人的安全管理措置",
         "物理的安全管理措置", "技術的安全管理措置", "外的環境の把握"}
kub = {ws.cell(r,1).value for r in range(6, ws.max_row+1) if ws.cell(r,1).value and ws.cell(r,3).value}
if kub != AREAS: bad.append(f"個人情報シートの区分が 7 区分と一致しない（余分: {sorted(kub - AREAS)} / 不足: {sorted(AREAS - kub)}）")
n = sum(1 for r in range(6, ws.max_row+1) if ws.cell(r,3).value)
if n < 50: bad.append(f"個人情報シートの項目が {n}（50 以上のはず）")
# スキルが見る領域（BaaS・リアルタイム通信・SMS・CI・エージェントの設定・画面操作の記録）の確認行があること
items = " ".join(str(ws.cell(r,3).value or "") for r in range(6, ws.max_row+1))
for w in ("BaaS", "リアルタイム通信", "SMS", "CI の定義", "AI エージェントの設定", "セッションリプレイ"):
    if w not in items: bad.append(f"個人情報シートに「{w}」の確認行が無い")
# 人的・物理的はコードから見えない。既定値を「範囲外（取材で聞く）」にして、未確認と混同させない
for r in range(6, ws.max_row+1):
    if ws.cell(r,1).value in ("人的安全管理措置", "物理的安全管理措置") and ws.cell(r,4).value != "範囲外（取材で聞く）":
        bad.append(f"{ws.cell(r,1).value} の既定の判定が「範囲外（取材で聞く）」でない（{ws.cell(r,4).value!r}）")
    if ws.cell(r,1).value == "技術的安全管理措置" and ws.cell(r,4).value:
        bad.append("技術的安全管理措置に既定の判定が入っている"); break
ws = wb["5_IPA非機能要求グレード"]
dai = {ws.cell(r,1).value for r in range(13, ws.max_row+1) if ws.cell(r,1).value and ws.cell(r,2).value}
if len(dai) < 6: bad.append(f"IPA の大項目が {len(dai)}（6 のはず）")
ws = load_workbook(sys.argv[3])["4_API_Top10"]
n = sum(1 for r in range(5, ws.max_row+1) if str(ws.cell(r,1).value or "").startswith("API"))
if n != 10: bad.append(f"API シートが {n} 行（10 のはず）")
print("ALL OK" if not bad else " / ".join(bad))
PYEOF
)"
  if grep '^ALL OK$' <<<"$V2" >/dev/null; then ok "make_register: 版と構成ごとの中身が正しい（2021/2025 の A10、個人情報は通則編の 7 区分で人的・物理的は範囲外、新しい領域の確認行、IPA 6 大項目、API 10 行）"
  else ng "make_register: 版と構成ごとの中身" "$V2"; fi

  # 集計数式が、その構成の指摘一覧シートを正しく指しているか
  V="$("$PY_BIN" - "$TMP/r-full.xlsx" "$TMP/r-owasp.xlsx" <<'PY' 2>&1
import sys
from openpyxl import load_workbook
for path, expect in ((sys.argv[1], "6_指摘事項一覧"), (sys.argv[2], "3_指摘事項一覧")):
    wb = load_workbook(path)
    ws = wb[wb.sheetnames[0]]
    found = False
    for r in range(1, ws.max_row + 1):
        v = ws.cell(r, 2).value
        if isinstance(v, str) and v.startswith("=COUNTIF"):
            found = expect in v
            break
    print(("OK " if found else "NG ") + path.rsplit("/", 1)[-1] + " -> " + expect)
PY
)"
  if grep '^NG' <<<"$V" >/dev/null; then
    ng "make_register: 集計数式が指摘一覧シートを正しく指す" "$V"
  else ok "make_register: 集計数式が指摘一覧シートを正しく指す"; fi

  # 総合評価の副題が、その構成の指摘一覧シートの名前を書いているか。
  # full で「3_指摘事項一覧から自動集計」と書かれていた（full の 3 枚目は個人情報のシート）。
  SUB="$("$PY_BIN" -c 'import sys; from openpyxl import load_workbook; wb = load_workbook(sys.argv[1]); print(wb[wb.sheetnames[0]]["A2"].value)' "$TMP/r-full.xlsx" 2>&1)"
  contains "make_register: full の副題が 6_指摘事項一覧 を指す" "『6_指摘事項一覧』から自動集計" "$SUB"
  absent "make_register: full の副題に 3_指摘事項一覧 と書かない" "3_指摘事項一覧" "$SUB"

  # 既にあるファイルを黙って上書きしない。書きかけの台帳が雛形で潰れる。
  printf '%s' "書きかけの台帳（題材）" > "$TMP/r-exist.xlsx"
  if "$PY_BIN" "$SKILL/scripts/make_register.py" "$TMP/r-exist.xlsx" >/dev/null 2>&1; then
    ng "make_register: 既にあるファイルは上書きせずに止まる" "終了コードが 0"
  elif [[ "$(cat "$TMP/r-exist.xlsx")" != "書きかけの台帳（題材）" ]]; then
    ng "make_register: 既にあるファイルは上書きせずに止まる" "中身が書き換わった"
  else ok "make_register: 既にあるファイルは上書きせずに止まる"; fi
  if "$PY_BIN" "$SKILL/scripts/make_register.py" "$TMP/r-exist.xlsx" --force >/dev/null 2>&1 \
     && [[ "$(cat "$TMP/r-exist.xlsx" 2>/dev/null)" != "書きかけの台帳（題材）" ]]; then
    ok "make_register: --force なら上書きする"
  else ng "make_register: --force なら上書きする"; fi
  # 評価日の書式と出力先のディレクトリを先に確かめる。以前は崩れた日付をそのまま入れ、ディレクトリが無いと生のトレースバックで止まった
  MD="$("$PY_BIN" "$SKILL/scripts/make_register.py" "$TMP/r-date.xlsx" --date 2026/01/15 2>&1)"; MD_RC=$?
  if [[ $MD_RC -ne 0 && ! -e "$TMP/r-date.xlsx" ]] && grep -F 'YYYY-MM-DD' <<<"$MD" >/dev/null; then
    ok "make_register: --date の書式が崩れていれば止まる"
  else ng "make_register: --date の書式が崩れていれば止まる" "終了コード $MD_RC / $(printf '%s' "$MD" | tail -1)"; fi
  MN="$("$PY_BIN" "$SKILL/scripts/make_register.py" "$TMP/no-such-dir/r.xlsx" 2>&1)"; MN_RC=$?
  if [[ $MN_RC -ne 0 ]] && grep -F '出力先のディレクトリが無い' <<<"$MN" >/dev/null && ! grep -F 'Traceback' <<<"$MN" >/dev/null; then
    ok "make_register: 出力先のディレクトリが無ければ言葉で知らせる"
  else ng "make_register: 出力先のディレクトリが無ければ言葉で知らせる" "終了コード $MN_RC / $(printf '%s' "$MN" | tail -1)"; fi
  # 拡張子が .xlsx でなければ止める（中身は xlsx なのに、表計算ソフトが別の形式として開こうとする）
  if "$PY_BIN" "$SKILL/scripts/make_register.py" "$TMP/r-ext.xls" >/dev/null 2>&1 || [[ -e "$TMP/r-ext.xls" ]]; then
    ng "make_register: 拡張子が .xlsx でなければ止まる"
  else ok "make_register: 拡張子が .xlsx でなければ止まる"; fi

  # 台帳の構成（references/04-findings-register.md）。判定・優先度・状態は別の軸で、
  # 見送りとクローズは状態の値。集計は「判定が問題ありで、状態がクローズでも見送りでもないもの」。
  # 版の記録。--skill-version を省いても、配布物の並び（スキルの直下の VERSION）なら版が入り、VERSION が無ければ空欄と知らせる。
  # 古い版の写しで評価した回を、台帳から見分けられるようにするため
  mkdir -p "$TMP/mr-dist/scripts" "$TMP/mr-bare/scripts"
  cp "$SKILL/scripts/make_register.py" "$TMP/mr-dist/scripts/"; cp "$SKILL/scripts/make_register.py" "$TMP/mr-bare/scripts/"
  printf '9.8.7\n' > "$TMP/mr-dist/VERSION"
  "$PY_BIN" "$TMP/mr-dist/scripts/make_register.py" "$TMP/r-ver-dist.xlsx" >/dev/null 2>&1
  MV="$("$PY_BIN" "$TMP/mr-bare/scripts/make_register.py" "$TMP/r-ver-bare.xlsx" 2>&1)"
  contains "make_register: VERSION が見つからなければ、版が空欄だと知らせる" "評価に使ったスキルの版は空欄（VERSION が見つからない）" "$MV"
  MVD="$("$PY_BIN" - "$TMP/r-ver-dist.xlsx" "$TMP/r-ver-bare.xlsx" <<'PYEOF' 2>&1
import sys
from openpyxl import load_workbook
def v(p):
    sm = load_workbook(p).worksheets[0]
    return [sm.cell(r, 2).value for r in range(1, 20) if sm.cell(r, 1).value == "評価に使ったスキルの版"]
print(v(sys.argv[1]), v(sys.argv[2]))
PYEOF
)"
  contains "make_register: 配布物の並びでは、スキルの直下の VERSION を版に入れる（VERSION が無い写しは空欄）" "['9.8.7'] [None]" "$MVD"
  M6="$("$PY_BIN" "$SKILL/scripts/make_register.py" "$TMP/r-card.xlsx" --card --skill-version 9.9.9-FIXTURE 2>&1)"
  contains "make_register: --card でカード決済のシートが末尾に増える（owasp なら 8 枚目）" "8_カード決済" "$M6"
  M7="$("$PY_BIN" "$SKILL/scripts/make_register.py" "$TMP/r-card-full.xlsx" --frameworks full --card 2>&1)"
  contains "make_register: --card（full）は番号を飛ばさない（6b_ があっても 9_カード決済）" "9_カード決済" "$M7"
  V3="$("$PY_BIN" - "$TMP/r-owasp.xlsx" "$TMP/r-full.xlsx" "$TMP/r-card.xlsx" "$TMP/r-card-full.xlsx" "$TMP/r-api-owasp.xlsx" "$SKILL/references/04-findings-register.md" <<'PYEOF' 2>&1
import re, sys
from openpyxl import load_workbook
res = []
def check(name, cond, detail=""):
    res.append(("OK|" + name) if cond else ("NG|" + name + "|" + detail))

def lists(ws):
    out = {}
    for dv in ws.data_validations.dataValidation:
        vals = (dv.formula1 or "").strip('"').split(",")
        for rng in str(dv.sqref).split():
            out[rng.split(":")[0].rstrip("0123456789")] = (vals, dv.showErrorMessage)
    return out

owasp, full, card, cardfull, apiw = (load_workbook(p) for p in sys.argv[1:6])
# 04 の「台帳の列」の表から分類の値を読む（「／」で区切り、太字の印と括弧の説明と「など」を外す）
CATS = set()
for line in open(sys.argv[6], encoding="utf-8"):
    if line.startswith("| 分類 |"):
        cell = line.split("|")[2]
        cell = re.sub(r"（[^）]*）", "", cell.replace("**", "")).replace("など", "")
        CATS = {c.strip() for c in cell.split("／") if c.strip()}
        break
for label, wb, fname in (("owasp", owasp, "3_指摘事項一覧"), ("full", full, "6_指摘事項一覧")):
    fs = wb[fname]
    heads = {fs.cell(3, c).value: fs.cell(3, c).column_letter for c in range(1, fs.max_column + 1) if fs.cell(3, c).value}
    need = {"ID", "判定", "優先度", "状態", "確認の方法", "指摘事項", "AI実装(h)", "人手(h)", "是正案"}
    check(f"指摘事項一覧に 判定・優先度・状態・確認の方法 の列がある（{label}）", need <= set(heads), f"不足: {sorted(need - set(heads))}")
    check(f"「対応状況」は「状態」に改名されている（{label}）", "対応状況" not in heads)
    lv = lists(fs)
    j = lv.get(heads.get("判定"), ([], None))
    check(f"判定は 問題あり／問題なし／判断保留 の入力規則（{label}）", set(j[0]) == {"問題あり", "問題なし", "判断保留"} and j[1], str(j))
    p = lv.get(heads.get("優先度"), ([], None))
    check(f"優先度に 見送り・クローズ を入れない（{label}）",
          {"P0", "P1", "P2", "P3", "P4"} <= set(p[0]) and not any(("見送り" in v or "クローズ" in v) for v in p[0]) and p[1], str(p))
    s = lv.get(heads.get("状態"), ([], None))
    check(f"状態は クローズ を 2 つに分けた 5 値の入力規則（{label}）",
          set(s[0]) == {"未対応", "対応中", "クローズ（解消）", "クローズ（該当なし）", "見送り"} and s[1], str(s))
    m = lv.get(heads.get("確認の方法"), ([], None))
    check(f"確認の方法の候補に コード・実機・依頼者の確認・取材 がある（{label}）",
          {"コード", "実機", "依頼者の確認", "取材"} <= set(m[0]), str(m))

    # 集計の数式が、正しい列に正しい条件を当てているか。列を並べ替えても、数式の列の文字だけが
    # 取り残されると、別の列を数える（件数は数式なので、生成直後の値では気づけない）。
    sm = wb[wb.sheetnames[0]]
    col_of = {v: k for k, v in heads.items()}
    rows = {}
    for r in range(1, sm.max_row + 1):
        a = sm.cell(r, 1).value
        if isinstance(a, str) and a.startswith("P0（"):
            rows = {c: sm.cell(r, c).value for c in (2, 4, 5)}
            break
    def pairs(f):
        return re.findall(r"'[^']+'!\$([A-Z]+)\$4:\$[A-Z]+\$\d+,\"([^\"]*)\"", f or "")
    def sumcol(f):
        m_ = re.match(r"=SUMIFS\('[^']+'!\$([A-Z]+)\$4", f or "")
        return col_of.get(m_.group(1)) if m_ else None
    want = {("判定", "問題あり"), ("優先度", "P0"), ("状態", "<>クローズ*"), ("状態", "<>見送り")}
    got = {(col_of.get(c), v) for c, v in pairs(rows.get(2))}
    check(f"P0 の件数は 判定=問題あり・状態≠クローズ*・状態≠見送り の COUNTIFS（{label}）",
          str(rows.get(2, "")).startswith("=COUNTIFS(") and got == want, f"{rows.get(2)} → {sorted(map(str, got))}")
    ai = rows.get(4); hu = rows.get(5)
    check(f"P0 の工数は AI実装(h)・人手(h) の列を同じ条件で SUMIFS（{label}）",
          sumcol(ai) == "AI実装(h)" and sumcol(hu) == "人手(h)"
          and {(col_of.get(c), v) for c, v in pairs(ai)} == want and {(col_of.get(c), v) for c, v in pairs(hu)} == want,
          f"{ai} / {hu}")

    # 評価の前提・気づいたこと・実機確認・ロードマップ
    texts = [str(sm.cell(r, 1).value or "") for r in range(1, sm.max_row + 1)]
    check(f"総合評価に「確認の範囲」の欄がある（{label}）", "確認の範囲" in texts)
    check(f"総合評価に「気づいたこと」の置き場所がある（{label}）", any("気づいたこと" in t for t in texts))
    allv = " ".join(str(c.value) for row in sm.iter_rows() for c in row if c.value)
    check(f"総合評価に「脆弱性診断の代わりではない」と書く（{label}）", "脆弱性診断" in allv and "代わりではない" in allv)
    rt = wb["2_実機確認サマリ"]
    check(f"実機確認サマリの説明に「参考」の値を残さない（{label}）", "参考" not in str(rt["A2"].value))
    rj = lists(rt).get("D", ([], None))
    check(f"実機確認サマリの判定は 3 値の入力規則（{label}）", set(rj[0]) == {"問題あり", "問題なし", "判断保留"}, str(rj))
    rm = wb[[n for n in wb.sheetnames if n.endswith("対応ロードマップ")][0]]
    ids = [str(rm.cell(r, 3).value or "") for r in range(5, rm.max_row + 1)]
    check(f"対応ロードマップに前提タスク（T-x）の置き場所がある（{label}）", any(i.startswith("T-") for i in ids), str(ids))
    check(f"--card を付けなければカード決済のシートを作らない（{label}）", not any("カード" in n for n in wb.sheetnames), str(wb.sheetnames))

    # 集計の範囲。200 行で切ると、指摘が 197 件を超えたところから件数が黙って少なく出る
    m_ = re.search(r"\$4:\$[A-Z]+\$(\d+)", str(rows.get(2)))
    last = int(m_.group(1)) if m_ else 0
    check(f"集計の範囲が 1000 行以上ある（{label}）", last >= 1000, str(last))
    # 整合の確認（04 の決まり）。どの行が、どの列に、何を当てているかを数式から読む
    cons = {}
    for r in range(1, sm.max_row + 1):
        a = sm.cell(r, 1).value
        if isinstance(a, str) and isinstance(sm.cell(r, 2).value, str) and sm.cell(r, 2).value.startswith("="):
            cons[a] = sm.cell(r, 2).value
    def find(key):
        return next((v for k, v in cons.items() if key in k), "")
    f1 = find("問題なしなのに優先度")
    check(f"整合の確認: 問題なしの行の優先度が「—」かを数える（{label}）",
          {(col_of.get(c), v) for c, v in pairs(f1)} == {("判定", "問題なし"), ("優先度", "<>—")}, f1)
    f2 = find("問題なしなのに状態")
    check(f"整合の確認: 問題なしの行の状態が クローズ（該当なし） かを数える（{label}）",
          {(col_of.get(c), v) for c, v in pairs(f2)} == {("判定", "問題なし"), ("状態", "<>クローズ（該当なし）")}, f2)
    f3 = find("問題ありなのに優先度")
    check(f"整合の確認: 問題ありの行の優先度が P0〜P4 かを数える（{label}）",
          '"P0","P1","P2","P3","P4"' in f3 and f"${heads['優先度']}$4" in f3 and f"${heads['判定']}$4" in f3, f3)
    f4 = find("同じ ID")
    idr = f"'{fname}'!${heads['ID']}$4:${heads['ID']}${last}"
    check(f"整合の確認: 同じ ID が 2 回以上ある行を数える（{label}）", f"COUNTIF({idr},{idr})>1" in f4, f4)
    f5 = find("未確認事項の影響する項目")
    un = [n for n in wb.sheetnames if n.endswith("未確認事項")][0]
    check(f"整合の確認: 未確認事項の影響する項目が台帳にあるかを数える（{label}）",
          f"'{un}'!$E$5" in f5 and f"COUNTIF({idr}," in f5, f5)
    f6 = find("集計の範囲")
    check(f"整合の確認: 集計の範囲の外に書いた行を数える（{label}）",
          f"'{fname}'!${heads['ID']}${last + 1}:" in f6, f6)
    # 観点の一覧（04）: 02 の A〜O と 07 の 0〜11 節の行があり、結果は 4 つの値から選び、空欄の数を整合の確認が数える
    obs = [r for r in range(1, sm.max_row + 1) if isinstance(sm.cell(r, 1).value, str) and (sm.cell(r, 1).value[:3] in ("02 ", "07 ", "03 ", "08 ") or sm.cell(r, 1).value.startswith("運用 "))]
    check(f"観点の一覧: 02 の A〜O・07 の 0〜11 節・03 の 1〜10 節・08 の 1〜5 節・運用 8 行の 50 行がある（{label}）", len(obs) == 50, str(len(obs)))
    dvs = [(str(d.sqref), d.formula1) for d in sm.data_validations.dataValidation]
    want_sq = f"B{obs[0]}:B{obs[-1]}" if obs else "?"
    check(f"観点の一覧: 結果の列を 4 つの値から選ばせる（{label}）",
          (want_sq, '"問題なし,指摘あり,未確認,対象外"') in dvs, str(dvs))
    f7 = find("観点の一覧で、結果が空欄")
    check(f"整合の確認: 観点の一覧の結果の空欄を数える（{label}）", f7 == f"=COUNTBLANK($B${obs[0]}:$B${obs[-1]})" if obs else False, f7)
    # 雛形の例示行どうしが食い違わない（U-1 の影響する項目が、指摘事項一覧の例示行の ID を指す）
    us = wb[un]
    check(f"未確認事項の例示行が指摘事項一覧の例示行の ID を指す（{label}）", us["E5"].value == fs["A4"].value, f"{us['E5'].value} / {fs['A4'].value}")
    # 未確認事項の行き先（11 の 3 節）。U-x の行を消さず、確定・未確認のまま・取り下げのどれかを選ぶ列を、既存の 5 列の後ろに置く
    # （前に置くと、影響する項目を指す整合の確認の数式と、前の版の台帳から行を移す手順がずれる）
    uh = [us.cell(4, c).value for c in range(1, us.max_column + 1)]
    check(f"未確認事項に行き先の 3 列が、既存の 5 列の後ろにある（{label}）",
          uh[:8] == ["No", "確認したい情報", "重要度", "取得方法", "影響する項目", "行き先", "行き先の ID", "行き先の根拠"], str(uh))
    # 04 の「未確認事項」の列の表と、雛形の列が同じ並び（資料だけ、雛形だけに列を足すと、どちらかが古いままになる）
    sec04 = open(sys.argv[6], encoding="utf-8").read().split("\n## 未確認事項\n", 1)[-1].split("\n## ", 1)[0]
    cols04 = [l.split("|")[1].strip() for l in sec04.split("\n") if l.startswith("| ") and not l.startswith("| 列 ")]
    check(f"04 の未確認事項の列の表と、雛形の未確認事項の列が同じ並び（{label}）", cols04 == uh, f"04: {cols04} / 雛形: {uh}")
    ud = lists(us).get("F", ([], None))
    check(f"未確認事項の行き先は 確定／未確認のまま／取り下げ の入力規則（{label}）",
          ud[0] == ["確定", "未確認のまま", "取り下げ"] and ud[1], str(ud))
    f8 = find("行き先が確定なのに")
    check(f"整合の確認: 未確認事項の行き先が確定なのに ID が空の行を数える（{label}）",
          f8 == f"=SUMPRODUCT(('{un}'!$F$5:$F${last}=\"確定\")*('{un}'!$G$5:$G${last}=\"\"))", f8)
    f9 = find("行き先があるのに")
    check(f"整合の確認: 未確認事項の行き先があるのに根拠が空の行を数える（{label}）",
          f9 == f"=SUMPRODUCT(('{un}'!$F$5:$F${last}<>\"\")*('{un}'!$H$5:$H${last}=\"\"))", f9)
    # 「残る」は、再評価で確定・取り下げにした行も残す決まりと合わない（2.29.0 までの full は 7_残る未確認事項）
    check(f"未確認事項のシートの名前と見出しに「残る」を付けない（{label}）",
          "残る" not in un and "残る" not in str(us["A1"].value), f"{un} / {us['A1'].value}")
    # 分類の候補は 04 の「台帳の列」の分類と揃える
    cat = lv.get(heads.get("分類"), ([], None))
    check(f"分類の候補が 04 の分類と一致する（{label}）", set(cat[0]) == CATS and cat[1] is False, f"{cat} / 04: {sorted(CATS)}")
    check(f"指摘事項一覧の副題に根拠の強さの印がある（{label}）", "【実機確認で確定】" in str(fs["A2"].value))

def premise(wb, key):
    sm = wb[wb.sheetnames[0]]
    for r in range(1, 20):
        if sm.cell(r, 1).value == key:
            return sm.cell(r, 2).value
    return "（欄が無い）"
check("--skill-version の値が「評価に使ったスキルの版」に入る", premise(card, "評価に使ったスキルの版") == "9.9.9-FIXTURE", str(premise(card, "評価に使ったスキルの版")))
import os
_vf = os.path.join(os.path.dirname(sys.argv[6]), "..", "..", "VERSION")
_rv = open(_vf, encoding="utf-8").read().strip() if os.path.exists(_vf) else None
check("--skill-version が無ければ、置き場の VERSION を「評価に使ったスキルの版」に入れる（リポジトリなら skill/ の 1 つ上）",
      premise(owasp, "評価に使ったスキルの版") == _rv, f"{premise(owasp, '評価に使ったスキルの版')} / VERSION {_rv}")

cs = card["8_カード決済"]
ct = " ".join(str(c.value) for row in cs.iter_rows() for c in row if c.value)
for kw in ("6.4.3", "11.6.1", "SAQ A", "EMV 3-D セキュア", "6.1 版", "属性情報変更時"):
    check(f"カード決済のシートに {kw} がある", kw in ct)
n5 = sum(1 for r in range(5, cs.max_row + 1) if str(cs.cell(r, 2).value or "").startswith("脆弱性対策 "))
check("カード決済のシートに EC 加盟店の脆弱性対策が 5 項目ある", n5 == 5, str(n5))
check("カード決済のシートは full でも番号付きのシートの末尾に 1 枚（その後ろは ★の判定だけ）", cardfull.sheetnames[-2:] == ["9_カード決済", "★の判定"], str(cardfull.sheetnames))
# OWASP・API のシートの判定も一覧から選ぶ（06 の 適合／条件付き適合／不適合）。自由記述だと表記が揺れる
for name, wb_, sheet in (("OWASP（owasp）", owasp, "7_枠組みへの当てはめ"), ("OWASP（full）", full, "4_OWASP_Top10"),
                         ("API", apiw, "7_API_Top10")):
    v = lists(wb_[sheet]).get("C", ([], None))
    check(f"{name} のシートの判定は 適合／条件付き適合／不適合 の入力規則", set(v[0]) == {"適合", "条件付き適合", "不適合"} and v[1], str(v))
print("\n".join(res))
PYEOF
)"
  if ! printf '%s' "$V3" | grep -E '^(OK|NG)\|' >/dev/null; then
    ng "make_register: 台帳の構成の検査を実行できた" "$(printf '%s' "$V3" | tail -3)"
  fi
  while IFS='|' read -r st name detail; do
    case "$st" in
      OK) ok "make_register: $name" ;;
      NG) ng "make_register: $name" "$detail" ;;
    esac
  done <<< "$V3"

  # --stars。audit_grep.sh の ★ の一覧を「★の判定」に 1 行ずつ取り込む。コードの行（場所:行番号: の後ろ）は写さない
  # （対象の写しで、秘密情報が混ざりうる）。スクリプトが書いた説明（「場所: 説明」）は補足に残す
  cat > "$TMP/stars-audit.txt" <<'EOF'
=== 対象 ===
  （題材）
=== ★ の一覧（3 件。1 件ずつ判定して台帳に残す） ===
  [2m.] ★ src/routes/orders.ts:42:  const token = "STARS-FIXTURE-CODE-7Q";
  [3.] ★ src/views/page.tsx:7:        dangerouslySetInnerHTML={{ __html: body }}
  [20.] ★ .github/workflows/ci.yml: トップレベルの permissions が無い（既定の権限で動く）
  ※ 問題あり・問題なし・判断保留のどれかにし、問題なしも理由を「確認の方法」に書く。
EOF
  MS="$("$PY_BIN" "$SKILL/scripts/make_register.py" "$TMP/r-stars.xlsx" --stars "$TMP/stars-audit.txt" 2>&1)"
  contains "make_register: --stars で ★ の一覧の件数を取り込んだと言う" "★ を 3 行取り込んだ" "$MS"
  MSV="$("$PY_BIN" - "$TMP/r-stars.xlsx" "$TMP/r-owasp.xlsx" <<'PYEOF' 2>&1
import sys
from openpyxl import load_workbook
wb = load_workbook(sys.argv[1]); ws = wb["★の判定"]
rows = [tuple(c.value for c in r[:6]) for r in ws.iter_rows(min_row=5, max_row=7)]
allv = " ".join(str(c.value) for r in ws.iter_rows() for c in r if c.value)
print("行:", rows)
print("写し:", "STARS-FIXTURE-CODE-7Q" in allv or "dangerouslySetInnerHTML" in allv)
dv = [(str(d.sqref), d.formula1) for d in ws.data_validations.dataValidation]
print("入力規則:", dv)
sm = wb.worksheets[0]
labels = [sm.cell(r, 1).value for r in range(1, sm.max_row + 1)]
print("整合:", "★ の判定で、判定が空欄の行" in labels, "★ の判定で、問題ありなのに指摘の ID が台帳に無い行" in labels)
print("雛形:", load_workbook(sys.argv[2]).sheetnames[-1])
PYEOF
)"
  contains "make_register: --stars で節と場所（ファイル:行）を取り込む" "('★-1', '2m', 'src/routes/orders.ts:42', None, None, None)" "$MSV"
  contains "make_register: --stars でスクリプトの説明は補足に残す" "('★-3', '20', '.github/workflows/ci.yml', None, None, 'トップレベルの permissions が無い（既定の権限で動く）')" "$MSV"
  contains "make_register: --stars でコードの写しを台帳に入れない" "写し: False" "$MSV"
  contains "make_register: ★の判定の判定を 3 つの値から選ばせる" "('D5:D2000', '\"問題あり,問題なし,判断保留\"')" "$MSV"
  contains "make_register: 整合の確認が ★ の判定の空欄と、台帳に無い ID を数える" "整合: True True" "$MSV"
  contains "make_register: --stars が無くても ★の判定のシートを末尾に作る" "雛形: ★の判定" "$MSV"
  printf '=== 対象 ===\n' > "$TMP/stars-none.txt"
  if "$PY_BIN" "$SKILL/scripts/make_register.py" "$TMP/r-stars-none.xlsx" --stars "$TMP/stars-none.txt" >/dev/null 2>&1 || [[ -e "$TMP/r-stars-none.xlsx" ]]; then
    ng "make_register: --stars の出力に ★ の一覧が無ければ止まる（別のファイルを渡した）"
  else ok "make_register: --stars の出力に ★ の一覧が無ければ止まる（別のファイルを渡した）"; fi

  # 枠組みのシートの根拠の確かめ（整合の確認）。OWASP・API のシートがある構成にだけ出し、無い構成には出さない
  MFW="$("$PY_BIN" - "$TMP/r-owasp.xlsx" "$TMP/r-api-owasp.xlsx" "$TMP/r-none.xlsx" <<'PYEOF' 2>&1
import sys
from openpyxl import load_workbook
def labels(p):
    sm = load_workbook(p).worksheets[0]
    return [str(sm.cell(r, 1).value) for r in range(1, sm.max_row + 1) if "枠組みのシートで" in str(sm.cell(r, 1).value)]
o, a, n = (labels(p) for p in sys.argv[1:4])
print("owasp:", len(o), "api:", len(a), "none:", len(n))
f = load_workbook(sys.argv[1]).worksheets[0]
print("式:", [f.cell(r, 2).value for r in range(1, f.max_row + 1) if "全行同じ文" in str(f.cell(r, 1).value)])
PYEOF
)"
  contains "make_register: 整合の確認が枠組みのシートの根拠を 3 通り数える（owasp・api。none には出さない）" "owasp: 3 api: 3 none: 0" "$MFW"
  contains "make_register: 全行同じ文の比べ方は 255 文字を超える文でも比べられる形（SUMPRODUCT）" "SUMPRODUCT(--('7_枠組みへの当てはめ'!\$D\$5:\$D\$14=INDEX(" "$MFW"

  # --finalize（仕上げ）。埋めた台帳から依頼者に渡す版を作る。雛形の件数は数式だけで、Excel 以外の閲覧ソフトと
  # Python での読み取りでは空に見えていた。評価者向けの注記・整合の確認・★の判定も、渡す版に残っていた。
  # 題材は雛形に行をその場で書いたもの。指摘 7 行のうち、対応が要るのは P0 1 行・P1 2 行（工数 AI 4.5h・人手 1.5h）
  "$PY_BIN" "$SKILL/scripts/make_register.py" "$TMP/fin-tpl.xlsx" --service "題材サービス" >/dev/null 2>&1
  "$PY_BIN" - "$TMP/fin-tpl.xlsx" "$TMP/fin-ok.xlsx" "$TMP/fin-bad.xlsx" "$TMP/fin-vlookup.xlsx" <<'PYEOF'
import re, sys
from openpyxl import load_workbook
def fill(out, bad=False, vlookup=False):
    wb = load_workbook(sys.argv[1])
    for ws in wb.worksheets:      # 例示行（薄い黄色）を空にする
        for row in ws.iter_rows():
            for c in row:
                if c.fill.fill_type == "solid" and str(c.fill.fgColor.rgb).upper().endswith("FFFBEA"):
                    c.value = None
    sm = wb["1_総合評価"]
    obs = False
    for r in range(1, sm.max_row + 1):
        a, b = sm.cell(r, 1).value, sm.cell(r, 2)
        if r < 15 and isinstance(b.value, str) and b.value.startswith("（"):
            b.value = f"題材: {a}"
        if isinstance(a, str) and a.startswith("【数え方の但し書き】"):
            sm.cell(r, 1).value = "【数え方の但し書き】題材の台帳は 7 行。対応が要る指摘は 3 件。"
        if isinstance(a, str) and a.startswith("【結論の書き方】"):
            sm.cell(r, 1).value = "【結論】題材の結論。"
        if isinstance(a, str) and a.startswith("■"):
            obs = a.startswith("■ 観点の一覧"); continue
        if obs and isinstance(a, str) and a != "観点":
            b.value = "問題なし"
    fs = wb["3_指摘事項一覧"]
    h = {fs.cell(3, c).value: c for c in range(1, fs.max_column + 1)}
    rows = [("S-1", "問題あり", "P1", "未対応", 2, 1), ("S-2", "問題あり", "P1", "対応中", 1.5, 0.5),
            ("S-3", "問題あり", "P0", "未対応", 1, 0), ("S-4", "問題あり", "P2", "クローズ（解消）", 3, 3),
            ("S-5", "問題あり", "P3", "見送り", 4, 4),
            ("S-6", "問題なし", "P2" if bad else "—", "クローズ（該当なし）", None, None),
            ("S-7", "判断保留", "P2", "未対応", 0, 0.5)]
    for i, (fid, j, p, st, ai, hu) in enumerate(rows, start=4):
        for k, v in (("ID", fid), ("判定", j), ("優先度", p), ("状態", st), ("AI実装(h)", ai), ("人手(h)", hu),
                     ("指摘事項", f"題材の指摘 {fid}")):
            fs.cell(i, h[k]).value = v
    us = wb["5_未確認事項"]
    for j, v in enumerate(["U-1", "題材の未確認事項", "高", "担当者に聞く", "S-7"], start=1):
        us.cell(5, j).value = v
    st = wb["★の判定"]
    for j, v in enumerate(["★-1", "2m", "src/題材.ts:1", "問題あり", "S-1", "題材の理由"], start=1):
        st.cell(5, j).value = v
    wb["4_評価できる実装"]["A2"] = "題材: 評価者が書き換えた副題"
    if vlookup:
        wb["4_評価できる実装"]["D5"] = '=VLOOKUP("S-1",\'3_指摘事項一覧\'!A4:B10,2,FALSE)'
    wb.save(out)
fill(sys.argv[2]); fill(sys.argv[3], bad=True); fill(sys.argv[4], vlookup=True)
PYEOF
  FIN_SUM0="$(shasum "$TMP/fin-ok.xlsx" 2>/dev/null)"
  MF="$("$PY_BIN" "$SKILL/scripts/make_register.py" --finalize "$TMP/fin-ok.xlsx" "$TMP/fin-out.xlsx" 2>&1)"; MF_RC=$?
  if [[ $MF_RC -eq 0 && -f "$TMP/fin-out.xlsx" ]]; then ok "make_register --finalize: 整合の確認がどれも 0 の台帳から渡す版を作る"
  else ng "make_register --finalize: 整合の確認がどれも 0 の台帳から渡す版を作る" "終了コード $MF_RC / $(printf '%s' "$MF" | tail -3 | tr '\n' ' ')"; fi
  contains "make_register --finalize: 外したシートを出す（★の判定）" "外したシート: ★の判定" "$MF"
  contains "make_register --finalize: 外した注記を出す（【この欄の使い方】）" "2_実機確認サマリ!A7 【この欄の使い方】" "$MF"
  contains "make_register --finalize: 外した節を出す（整合の確認）" "■ 整合の確認（" "$MF"
  contains "make_register --finalize: 書き換えてあって残した副題を、確かめることとして出す" "4_評価できる実装!A2 の副題は雛形から書き換えてある" "$MF"
  if [[ "$(shasum "$TMP/fin-ok.xlsx" 2>/dev/null)" == "$FIN_SUM0" && -n "$FIN_SUM0" ]]; then ok "make_register --finalize: 元の台帳を変更しない"
  else ng "make_register --finalize: 元の台帳を変更しない"; fi
  MFV="$("$PY_BIN" - "$TMP/fin-out.xlsx" "$TMP/fin-ok.xlsx" <<'PYEOF' 2>&1
import re, sys
from openpyxl import load_workbook
res = []
def check(name, cond, detail=""):
    res.append(("OK|" + name) if cond else ("NG|" + name + "|" + detail))
f = load_workbook(sys.argv[1])
d = load_workbook(sys.argv[1], data_only=True)   # Excel を通さずに読む閲覧ソフトと同じく、保存された値だけを読む
nf = [f"{ws.title}!{c.coordinate}" for ws in f.worksheets for row in ws.iter_rows() for c in row if c.data_type == "f"]
check("渡す版に数式が残らない（値で保存する）", not nf, str(nf[:5]))
sm = d["1_総合評価"]
row = {str(sm.cell(r, 1).value): [sm.cell(r, c).value for c in (2, 4, 5)] for r in range(1, sm.max_row + 1) if sm.cell(r, 1).value}
got = (row.get("P0（即日〜3日）"), row.get("P1（1〜2週間）"), row.get("P2（1か月）"), row.get("合計"))
check("件数と工数が値として入る（P0 1 件・P1 2 件 3.5h/1.5h・P2 0 件・合計 3 件 4.5h/1.5h）",
      got == ([1, 1, 0], [2, 3.5, 1.5], [0, 0, 0], [3, 4.5, 1.5]), str(got))
bd = [row.get(k, [None])[0] for k in ("台帳の行数（ID のある行）", "問題あり", "　うち 見送り", "　うち クローズ（解消）", "判断保留", "問題なし（クローズ（該当なし））")]
check("台帳の内訳が値として入る（7・5・1・1・1・1）", bd == [7, 5, 1, 1, 1, 1], str(bd))
check("作業用のシート（★の判定）が無い", "★の判定" not in d.sheetnames, str(d.sheetnames))
texts = [str(c.value) for ws in d.worksheets for r in ws.iter_rows() for c in r if c.value is not None]
for lab in ("【この欄の使い方】", "【行き先の書き方】", "【結論の書き方】", "【作業を止めているものは表の外にも書く】",
            "【どの版で書いたかを必ず明記する】"):
    check(f"評価者向けの注記 {lab} が無い", not any(t.startswith(lab) for t in texts))
check("整合の確認の節と「判定が空欄の行」が無い", not any(t.startswith("■ 整合の確認") or t == "判定が空欄の行" for t in texts))
check("見出しに評価者への指示（数え方の但し書きに使う、結果を空欄にしない）を残さない",
      not any(t.startswith("■") and ("但し書きに使う" in t or "空欄にしない" in t or "自動集計。" in t) for t in texts))
check("中身を書き換えた依頼者向けの注記（【数え方の但し書き】【結論】）は残す",
      any(t.startswith("【数え方の但し書き】題材") for t in texts) and "【結論】題材の結論。" in texts)
# 観点の名前から資料の番号（「02 A. 」「07 10. 」「03 1. 」「運用 1. 」）を外す。雛形の 1 行目の「02 A. 認可」は「認可」になる
obs = []
on = False
for r in range(1, sm.max_row + 1):
    a = sm.cell(r, 1).value
    if isinstance(a, str) and a.startswith("■ 観点の一覧"): on = True; continue
    if on and isinstance(a, str) and a.startswith("■"): break
    if on and isinstance(a, str) and a != "観点": obs.append(a)
check("観点の一覧の観点の名前から資料の番号を外す（「02 A. 認可」→「認可」）",
      len(obs) >= 40 and obs[0] == "認可" and not any(re.match(r"^[0-9]{2} ", o) for o in obs), str(obs[:3]))
check("観点の一覧の運用の行からも番号を外す（「運用 1. 」→ 観点の名前だけ）",
      "管理コンソールの多要素認証とメンバー" in obs and not any(re.match(r"^\S{1,6} (?:[A-Z]|[0-9]{1,2})\. ", o) for o in obs),
      str([o for o in obs if re.match(r"^\S{1,6} (?:[A-Z]|[0-9]{1,2})\. ", o)][:3]))
# 副題（A2）。雛形のままの副題は、雛形が持つ依頼者向けの副題に置き換える（評価者向けの書き方の決まりを残さない）
phrases = {"2_実機確認サマリ": "「気づいたこと」に置く", "3_指摘事項一覧": "一度振った ID は再利用しない",
           "5_未確認事項": "空欄にする", "6_対応ロードマップ": "ここに置く",
           "7_枠組みへの当てはめ": "対外説明・網羅性の確認が要る場合のみ"}
left = [f"{k}: {v}" for k, v in phrases.items() if not d[k]["A2"].value or v in str(d[k]["A2"].value)]
check("雛形のままの副題を依頼者向けの副題に置き換える（評価者向けの文を残さず、空にもしない）", not left, str(left))
check("総合評価の副題は評価日を保ったまま依頼者向けにする",
      str(sm["A2"].value).startswith("評価日 ") and "集計した値" in str(sm["A2"].value), str(sm["A2"].value))
check("評価者が書き換えた副題はそのまま残す", d["4_評価できる実装"]["A2"].value == "題材: 評価者が書き換えた副題",
      str(d["4_評価できる実装"]["A2"].value))
check("渡す版の総合評価の副題に「自動集計される」と書かない（値はもう追従しない）", "自動集計される" not in str(sm["A2"].value))
src = load_workbook(sys.argv[2])
check("元の台帳には数式と ★の判定 が残る", "★の判定" in src.sheetnames and str(src["1_総合評価"]["B17"].value).startswith("="))
print("\n".join(res))
PYEOF
)"
  if ! printf '%s' "$MFV" | grep -E '^(OK|NG)\|' >/dev/null; then
    ng "make_register --finalize: 渡す版の検査を実行できた" "$(printf '%s' "$MFV" | tail -3)"
  fi
  while IFS='|' read -r st name detail; do
    case "$st" in
      OK) ok "make_register --finalize: $name" ;;
      NG) ng "make_register --finalize: $name" "$detail" ;;
    esac
  done <<< "$MFV"
  # 整合の確認が 0 でない台帳（問題なしの行に優先度 P2）。渡す版を作らずに止め、残っているものを出す。--force なら作る
  MB="$("$PY_BIN" "$SKILL/scripts/make_register.py" --finalize "$TMP/fin-bad.xlsx" "$TMP/fin-bad-out.xlsx" 2>&1)"; MB_RC=$?
  if [[ $MB_RC -eq 2 && ! -e "$TMP/fin-bad-out.xlsx" ]]; then ok "make_register --finalize: 整合の確認が 0 でなければ渡す版を作らずに止まる（終了コード 2）"
  else ng "make_register --finalize: 整合の確認が 0 でなければ渡す版を作らずに止まる（終了コード 2）" "終了コード $MB_RC"; fi
  contains "make_register --finalize: 止めたとき、残っている整合の確認の項目と件数を出す" "問題なしなのに優先度が「—」でない行: 1" "$MB"
  MBF="$("$PY_BIN" "$SKILL/scripts/make_register.py" --finalize "$TMP/fin-bad.xlsx" "$TMP/fin-bad-out.xlsx" --force 2>&1)"; MBF_RC=$?
  if [[ $MBF_RC -eq 0 && -f "$TMP/fin-bad-out.xlsx" ]] && grep -F -- '--force のため' <<<"$MBF" >/dev/null; then
    ok "make_register --finalize: --force なら残っているものを出したうえで作る"
  else ng "make_register --finalize: --force なら残っているものを出したうえで作る" "終了コード $MBF_RC"; fi
  # 埋めていない雛形。例示行・前提の空欄が残っていれば止める
  MT="$("$PY_BIN" "$SKILL/scripts/make_register.py" --finalize "$TMP/fin-tpl.xlsx" "$TMP/fin-tpl-out.xlsx" 2>&1)"; MT_RC=$?
  if [[ $MT_RC -eq 2 && ! -e "$TMP/fin-tpl-out.xlsx" ]] && grep -F '雛形のまま: 3_指摘事項一覧!H4' <<<"$MT" >/dev/null; then
    ok "make_register --finalize: 雛形の例示行が残っていれば止まり、場所を出す"
  else ng "make_register --finalize: 雛形の例示行が残っていれば止まり、場所を出す" "終了コード $MT_RC / $(printf '%s' "$MT" | head -3 | tr '\n' ' ')"; fi
  # 計算できない数式（雛形が使わない関数）は、黙って空にせず、関数の名前を出して止める
  MU="$("$PY_BIN" "$SKILL/scripts/make_register.py" --finalize "$TMP/fin-vlookup.xlsx" "$TMP/fin-vlookup-out.xlsx" 2>&1)"; MU_RC=$?
  if [[ $MU_RC -eq 1 && ! -e "$TMP/fin-vlookup-out.xlsx" ]] && grep -F '4_評価できる実装!D5 の 関数 VLOOKUP' <<<"$MU" >/dev/null; then
    ok "make_register --finalize: 計算できない関数があれば、場所と関数の名前を出して止まる"
  else ng "make_register --finalize: 計算できない関数があれば、場所と関数の名前を出して止まる" "終了コード $MU_RC / $(printf '%s' "$MU" | head -2 | tr '\n' ' ')"; fi
  # 既にある渡す版を上書きしない（雛形の作成と同じく --force で上書き）。元の台帳と同じ場所には書かない
  printf '%s' "前に作った渡す版（題材）" > "$TMP/fin-exist.xlsx"
  if "$PY_BIN" "$SKILL/scripts/make_register.py" --finalize "$TMP/fin-ok.xlsx" "$TMP/fin-exist.xlsx" >/dev/null 2>&1 \
     || [[ "$(cat "$TMP/fin-exist.xlsx")" != "前に作った渡す版（題材）" ]]; then
    ng "make_register --finalize: 既にある渡す版は上書きせずに止まる"
  else ok "make_register --finalize: 既にある渡す版は上書きせずに止まる"; fi
  if "$PY_BIN" "$SKILL/scripts/make_register.py" --finalize "$TMP/fin-ok.xlsx" "$TMP/fin-ok.xlsx" --force >/dev/null 2>&1 \
     || [[ "$(shasum "$TMP/fin-ok.xlsx")" != "$FIN_SUM0" ]]; then
    ng "make_register --finalize: 渡す版を元の台帳と同じ場所に書かない（--force でも）"
  else ok "make_register --finalize: 渡す版を元の台帳と同じ場所に書かない（--force でも）"; fi
  MH="$("$PY_BIN" "$SKILL/scripts/make_register.py" --help 2>&1)"
  contains "make_register: --help に仕上げのモードの使い方がある" "make_register.py --finalize <埋めた台帳.xlsx> <渡す版.xlsx>" "$MH"
  # carry_check.py。再評価で前回の ID が消えた・参照切れ・番号の使い回しを出す（11 の 3 節）。
  # 題材は架空の台帳 2 冊。前回: S-1・S-2・U-1・U-2。今回: S-1（書き直しただけ）・U-1（別の意味に使い回し）を残し、
  # S-2 を実機確認の表から参照だけしている。資料の節の参照（02 の A-1）と CVE・GHSA の番号は ID に数えない
  "$PY_BIN" - "$TMP/cc-prev.xlsx" "$TMP/cc-cur.xlsx" "$TMP/cc-same.xlsx" <<'PYEOF'
import sys
from openpyxl import Workbook
def book(path, sheets):
    wb = Workbook(); wb.remove(wb.active)
    for name, rows in sheets:
        ws = wb.create_sheet(name)
        for r in rows: ws.append(r)
    wb.save(path)
book(sys.argv[1], [("指摘事項一覧", [["ID", "指摘事項"],
    ["S-1", "注文の詳細を返すハンドラが、注文の持ち主を照らし合わせずに返す"],
    ["S-2", "応答の CSP が frame-ancestors だけで、読み込めるスクリプトを絞っていない"]]),
  ("未確認事項", [["No", "確認したい情報"],
    ["U-1", "外部に預けているデータの契約（委託の契約）と保存の地域"],
    ["U-2", "漏えいが起きたときの連絡体制と手順書の有無"]])])
book(sys.argv[2], [("指摘事項一覧", [["ID", "指摘事項"],
    ["S-1", "【前回から未解消】注文の詳細を返すハンドラが、持ち主を照らし合わせずに注文を返す"]]),
  ("実機確認", [["区分", "結果", "関連ID"], ["ヘッダ", "CSP は frame-ancestors のみ。CVE-2025-29927 と GHSA-ab12-cd34 は該当なし。02 の A-1 で確認", "S-2"]]),
  ("未確認事項", [["No", "確認したい情報"],
    ["U-1", "バックアップを置く端末の暗号化"]])])
book(sys.argv[3], [("指摘事項一覧", [["ID", "指摘事項"],
    ["S-1", "注文の詳細を返すハンドラが、注文の持ち主を照らし合わせずに返す"],
    ["S-2", "応答の CSP が frame-ancestors だけ"]]),
  ("未確認事項", [["No", "確認したい情報", "行き先", "行き先の根拠"],
    ["U-1", "外部に預けているデータの契約と保存の地域", "未確認のまま", "担当者が不在で、今回も聞けなかった"],
    ["U-2", "漏えい時の連絡体制と手順書の有無", "取り下げ", "手順書の有無は U-1 の確認に含めた"]])])
PYEOF
  CC="$("$PY_BIN" "$SKILL/scripts/carry_check.py" "$TMP/cc-prev.xlsx" "$TMP/cc-cur.xlsx" 2>&1)"; CC_RC=$?
  if [[ $CC_RC -eq 2 ]]; then ok "carry_check: 消えた ID か参照切れがあれば 2"
  else ng "carry_check: 消えた ID か参照切れがあれば 2" "終了コード $CC_RC: $(tail -2 <<<"$CC" | tr '\n' ' ')"; fi
  contains "carry_check: 前回にあって今回に無い ID を出す（指摘）" "  S-2  前回の 指摘事項一覧" "$CC"
  contains "carry_check: 前回にあって今回に無い ID を出す（未確認事項）" "  U-2  前回の 未確認事項" "$CC"
  contains "carry_check: 今回の台帳で参照しているのに行の無い ID を出す" "  S-2  実機確認!C2" "$CC"
  contains "carry_check: 同じ番号を別の意味に使った ID を見比べる候補に出す" "  U-1  前回: 外部に預けているデータ" "$CC"
  absent   "carry_check: 書き直しただけの行は使い回しの候補に出さない" "  S-1  前回:" "$CC"
  absent   "carry_check: 資料の節の参照（02 の A-1）を ID に数えない" "  A-1 " "$CC"
  absent   "carry_check: CVE・GHSA の番号の一部を ID に数えない" "VE-20" "$CC"
  CS="$("$PY_BIN" "$SKILL/scripts/carry_check.py" "$TMP/cc-prev.xlsx" "$TMP/cc-same.xlsx" 2>&1)"; CS_RC=$?
  if [[ $CS_RC -eq 0 ]] && grep -F '（0 件。' <<<"$CS" >/dev/null; then ok "carry_check: 全件を引き継いでいれば 0"
  else ng "carry_check: 全件を引き継いでいれば 0" "終了コード $CS_RC: $(tr '\n' ' ' <<<"$CS" | cut -c1-200)"; fi
  "$PY_BIN" "$SKILL/scripts/carry_check.py" "$TMP/cc-prev.xlsx" "$TMP/no-such.xlsx" >/dev/null 2>&1; CN_RC=$?
  if [[ $CN_RC -eq 1 ]]; then ok "carry_check: 台帳が開けなければ 1"
  else ng "carry_check: 台帳が開けなければ 1" "終了コード $CN_RC"; fi
  # 未確認事項の行き先（11 の 3 節）。前回の台帳は 2.29.0 までの full の雛形の名前（7_残る未確認事項）と 5 列のまま、
  # 今回の台帳は今の雛形（r-full.xlsx）に行を書いたもの。前回の台帳は古い版の雛形で作られていることが多いので、
  # シートの名前によらず読めることと、今の雛形の行き先の列を見出しで見つけることを確かめる
  "$PY_BIN" - "$TMP/cc-old.xlsx" "$TMP/r-full.xlsx" "$TMP/cc-dest.xlsx" "$TMP/cc-dest-ok.xlsx" <<'PYEOF'
import sys
from openpyxl import Workbook, load_workbook
wb = Workbook(); wb.remove(wb.active)
ws = wb.create_sheet("6_指摘事項一覧"); ws.append(["ID", "判定", "指摘事項"])
ws.append(["S-1", "問題あり", "注文の詳細を返すハンドラが、注文の持ち主を照らし合わせずに返す"])
ws = wb.create_sheet("7_残る未確認事項"); ws.append(["No", "確認したい情報", "重要度", "取得方法", "影響する項目"])
for r in (["U-1", "本番の注文 ID の採番の方式", "高", "担当者に聞く", "S-1"],
          ["U-2", "漏えい時の連絡体制と手順書の有無", "中", "担当者に聞く", "—"],
          ["U-3", "バックアップの保存期間と戻す手順", "低", "管理画面のバックアップの設定", "—"],
          ["U-4", "管理コンソールの多要素認証の設定", "中", "管理画面のメンバーの一覧", "—"]):
    ws.append(r)
wb.save(sys.argv[1])
def current(path, dests):
    wb = load_workbook(sys.argv[2])
    for w in wb.worksheets[1:]:   # 雛形の例示行と注記を消し、例示が指す ID（S-01・T-1）を残さない
        for m in list(w.merged_cells.ranges):
            if m.min_row > 2: w.unmerge_cells(str(m))
        w.delete_rows(5 if w.title != "6_指摘事項一覧" else 4, w.max_row)
    sm = wb.worksheets[0]
    for r in range(1, sm.max_row + 1):
        if str(sm.cell(r, 1).value or "").startswith("【"): sm.cell(r, 1).value = None
    fs = wb["6_指摘事項一覧"]; fs["A4"], fs["G4"] = "S-1", "注文の詳細を返すハンドラが、注文の持ち主を照らし合わせずに返す"
    fs["A5"], fs["G5"] = "S-2", "注文 ID が連番で、総当たりで他人の注文を指せる"
    us = wb["7_未確認事項"]
    rows = [["U-1", "本番の注文 ID の採番の方式", "高", "担当者に聞く", "S-1"],
            ["U-2", "漏えい時の連絡体制と手順書の有無", "中", "担当者に聞く", "—"],
            ["U-3", "バックアップの保存期間と戻す手順", "低", "管理画面のバックアップの設定", "—"],
            ["U-4", "管理コンソールの多要素認証の設定", "中", "管理画面のメンバーの一覧", "—"]]
    for i, (r, d) in enumerate(zip(rows, dests)):
        for j, v in enumerate(r + d):
            us.cell(5 + i, 1 + j, v)
    wb.save(path)
current(sys.argv[3], [["確定", "S-2", "2026-10-01 に依頼者の確認で、連番と分かった"], [None, None, None],
                      ["あとで", None, "未定"], ["未確認のまま", None, "管理画面の閲覧権限を今回も得られなかった"]])
current(sys.argv[4], [["確定", "S-2", "2026-10-01 に依頼者の確認で、連番と分かった"], ["取り下げ", None, "委託をやめ、前提が無くなった"],
                      ["未確認のまま", None, "管理画面の閲覧権限を今回も得られなかった"], ["未確認のまま", None, "同上"]])
PYEOF
  CD="$("$PY_BIN" "$SKILL/scripts/carry_check.py" "$TMP/cc-old.xlsx" "$TMP/cc-dest.xlsx" 2>&1)"; CD_RC=$?
  contains "carry_check: 前回の未確認事項で、今回の行き先が空の行を出す" "  U-2  今回の 7_未確認事項: 行き先が空" "$CD"
  contains "carry_check: 前回の未確認事項で、今回の行き先が 3 つの値のどれでもない行を出す" "  U-3  今回の 7_未確認事項: 行き先が「あとで」" "$CD"
  absent   "carry_check: 行き先を選んだ行は出さない" "  U-1  今回の" "$CD"
  if [[ $CD_RC -eq 2 ]] && grep -F -- '--- 1. 前回にあって今回に無い ID（0 件' <<<"$CD" >/dev/null && grep -F -- '--- 2. 今回の台帳で参照しているのに行の無い ID（0 件' <<<"$CD" >/dev/null; then
    ok "carry_check: 行き先を選んでいない行だけでも 2"
  else ng "carry_check: 行き先を選んでいない行だけでも 2" "終了コード $CD_RC: $(tr '\n' ' ' <<<"$CD" | cut -c1-300)"; fi
  CO="$("$PY_BIN" "$SKILL/scripts/carry_check.py" "$TMP/cc-old.xlsx" "$TMP/cc-dest-ok.xlsx" 2>&1)"; CO_RC=$?
  if [[ $CO_RC -eq 0 ]] && grep -F '（前回 5 件・今回 6 件）' <<<"$CO" >/dev/null; then
    ok "carry_check: 前回の台帳の古い名前のシート（7_残る未確認事項）の行を読み、全件の行き先を選んでいれば 0"
  else ng "carry_check: 前回の台帳の古い名前のシート（7_残る未確認事項）の行を読み、全件の行き先を選んでいれば 0" "終了コード $CO_RC: $(tr '\n' ' ' <<<"$CO" | cut -c1-300)"; fi
  contains "carry_check: 今回の台帳に行き先の列が無ければ（古い雛形のまま）そう言う" "  U-1  今回の 未確認事項 に「行き先」の列が無い" "$CC"
fi

# --- check_remediation.py（書き終えた修正指示書の、前提の順番と欄の抜け。05 の「書き終えたら読み直す」）---
# 題材は架空の指示書 2 フェーズ。phase-1 の「順番:」の行で S-3 を S-2 より先に置き、S-3 の前提は S-2（後ろにある）。
# S-4 は前提にタスクに無い S-9 と未確認事項 U-1 を挙げ、実行者が AI なのに「着手しない」の一文が無い。S-5 は検証の欄が無い。
# S-6 は U-2 を前提にするが「着手しない」の一文がある。S-1 と S-3 は同じファイルを対象にする。S-7 の前提 S-1 は前のフェーズで、正しい
CR="$TMP/cr/remediation"; mkdir -p "$CR"
cat > "$CR/phase-0.md" <<'MD'
# フェーズ 0

## [S-1] 注文の詳細を返すハンドラで、持ち主を照合する

| 項目 | 内容 |
|---|---|
| 実行者 | **AI**（コード修正） |
| 前提 | なし |
| 対象 | `src/routes/orders.js:40`、`src/lib/auth.js` |

### 完了条件
- 他人の注文 ID で 404 が返る
### 手順
1. 照合を足す
### 検証
```bash
npm test
```
MD
cat > "$CR/phase-1.md" <<'MD'
# フェーズ 1

順番: S-3 → S-2 → S-4 → S-5 → S-6 → S-7。

## [S-2] 共通の照合の関数を作る

| 実行者 | **AI** |
|---|---|
| 前提 | なし |

### 完了条件
- 関数がある
### 手順
1. 作る
### 検証
- テストが通る

## [S-3] 管理画面の操作に照合を足す

| 実行者 | **AI** |
|---|---|
| 前提 | S-2 の関数 |
| 対象 | `src/routes/orders.js` |

### 完了条件
- 照合が入っている
### 手順
1. 足す
### 検証
- テストが通る

## [S-4] 配送の通知の受け口に署名の確かめを足す

| 実行者 | **AI** |
|---|---|
| 前提 | S-9、委託先の回答（U-1） |

### 完了条件
- 署名の無い通知が 401 になる
### 手順
1. 足す
### 検証
- テストが通る

## [S-5] 退会の処理で個人情報を消す

| 実行者 | **AI+人** |
|---|---|
| 前提 | なし |

### 完了条件
- 消える
### 手順
1. 消す

## [S-6] 提携先の埋め込みの方式を変える

| 実行者 | **AI** |
|---|---|
| 前提 | 方針の決定（U-2） |

U-2 の答えが出るまで着手しない。答えが無いときは飛ばして報告する。

### 完了条件
- 変わっている
### 手順
1. 変える
### 検証
- テストが通る

## [S-7] 一覧の画面に照合を足す

| 実行者 | **AI** |
|---|---|
| 前提 | S-1 |

### 完了条件
- 入っている
### 手順
1. 足す
### 検証
- テストが通る
MD
RC_OUT="$(python3 "$SKILL/scripts/check_remediation.py" "$CR" 2>&1)"; RC_RC=$?
if [[ $RC_RC -eq 2 ]]; then ok "check_remediation: 直すものがあれば 2"
else ng "check_remediation: 直すものがあれば 2" "終了コード $RC_RC: $(tr '\n' ' ' <<<"$RC_OUT" | cut -c1-200)"; fi
contains "check_remediation: 前提のタスクが「順番:」の並びで後ろにあれば出す" "  S-3（phase-1.md）  前提の S-2（phase-1.md）が後ろにある" "$RC_OUT"
contains "check_remediation: 前提のタスクが指示書に無ければ出す" "  S-4（phase-1.md）  前提の S-9 が指示書のタスクに無い" "$RC_OUT"
contains "check_remediation: U を前提にする AI のタスクに「着手しない」が無ければ出す" "  S-4（phase-1.md）  前提に U-1 があるのに" "$RC_OUT"
contains "check_remediation: 検証の欄が無いタスクを出す" "  S-5（phase-1.md）  検証 の欄が無い" "$RC_OUT"
absent   "check_remediation: 「着手しない」の一文があるタスクは出さない" "  S-6（" "$RC_OUT"
absent   "check_remediation: 前のフェーズの前提は順番の誤りにしない" "  S-7（" "$RC_OUT"
contains "check_remediation: 同じファイルを対象にしたタスクの組を出す（行番号は外して比べる）" "  src/routes/orders.js: S-1・S-3" "$RC_OUT"
rm -f "$CR/phase-1.md"
RC_OUT="$(python3 "$SKILL/scripts/check_remediation.py" "$CR" 2>&1)"; RC_RC=$?
if [[ $RC_RC -eq 0 ]]; then ok "check_remediation: 直すものが無ければ 0"
else ng "check_remediation: 直すものが無ければ 0" "終了コード $RC_RC: $(tr '\n' ' ' <<<"$RC_OUT" | cut -c1-200)"; fi
python3 "$SKILL/scripts/check_remediation.py" "$TMP/cr/no-such" >/dev/null 2>&1; RC_RC=$?
if [[ $RC_RC -eq 1 ]]; then ok "check_remediation: phase のファイルが無ければ 1"
else ng "check_remediation: phase のファイルが無ければ 1" "終了コード $RC_RC"; fi

# --- recon.sh / browser_probe.mjs は実サイトへ出る。発火台を立てて確かめる ---
# わざと穴のあるページをローカルで配信し、期待する検出が出るかを見る。外部へは出ない。

U="$(bash "$SKILL/scripts/recon.sh" 2>&1 || true)"
contains "recon: 引数が無いときに使い方を出す" "使い方" "$U"

# 到達できない対象。取れていないものを「無い」と判定しないこと（以前は [無] ヘッダ・
# 「x-powered-by は出ていない」・「検出なし」を出していた）。閉じたポートなので即座に失敗する。
RU="$(bash "$SKILL/scripts/recon.sh" "http://127.0.0.1:1" /admin 2>&1 || true)"
contains "recon[到達不可]: 取得できなかったと言う"             "取得できず"             "$RU"
absent   "recon[到達不可]: ヘッダを「無」と判定しない"        "[無] x-frame-options"   "$RU"
absent   "recon[到達不可]: x-powered-by を「出ていない」と言わない" "x-powered-by は出ていない" "$RU"
absent   "recon[到達不可]: 鍵やタグを「検出なし」と言わない"   "検出なし"               "$RU"
absent   "recon[到達不可]: 以降の HTTP の節を飛ばす"           "=== 5. 追加パス"        "$RU"

if command -v node >/dev/null 2>&1; then
  B="$(node "$SKILL/scripts/browser_probe.mjs" 2>&1 || true)"
  contains "browser_probe: 引数が無いときに使い方を出す" "使い方" "$B"
  B2="$(node "$SKILL/scripts/browser_probe.mjs" 'not a url' 2>&1 || true)"
  contains "browser_probe: URL でない引数を弾く" "URL として読めない" "$B2"

  # Playwright が無いときの案内。評価対象のリポジトリを汚さない手順（版を固定し、スキルの外に入れる）を出すこと。
  # 以前は「npm i -D playwright」で、実行した場所（評価対象）の package.json を書き換えていた。
  # リポジトリの中に置くと親の node_modules が見えてしまうので、OS の一時ディレクトリへ写して走らせる。
  PWT="$(mktemp -d)"
  cp "$SKILL/scripts/browser_probe.mjs" "$PWT/"
  B3="$(cd "$PWT" && env -u NODE_PATH node "$PWT/browser_probe.mjs" "http://localhost:1" 2>&1 || true)"
  contains "browser_probe: Playwright 不在時に版を固定した導入手順を出す" "playwright@1.63" "$B3"
  contains "browser_probe: 導入先をスキルの外にする"                   "NODE_PATH="      "$B3"
  absent   "browser_probe: 評価対象の package.json を書き換える案内をしない" "npm i -D" "$B3"

  # 既知タグのラベル付けは、発火台では検査できない（ローカルでは googletagmanager.com
  # というホスト名を作れないため）。スクリプトから TAGS を読み込んで直接当てる。
  # import しても副作用が起きないよう、実行部分は main() に入れてある。
  T="$(node - "$SKILL/scripts/browser_probe.mjs" <<'NODE' 2>&1 || true
import { pathToFileURL } from "node:url";
const { TAGS } = await import(pathToFileURL(process.argv[2]).href);
const cases = [
  ["www.googletagmanager.com", "Google タグマネージャ"],
  ["www.google-analytics.com", "Google アナリティクス"],
  ["pagead2.googlesyndication.com", "Google 広告"],
  ["connect.facebook.net", "Meta ピクセル"],
  ["www.clarity.ms", "Microsoft Clarity"],
  ["c.bing.com", "Microsoft Clarity"],
  ["o0.ingest.sentry.io", "Sentry"],
  ["js.sentry-cdn.com", "Sentry"],
  ["static.hotjar.com", "Hotjar"],
  ["content.hotjar.io", "Hotjar"],
  ["r.lr-ingest.io", "LogRocket"],
  ["r.lr-in-prod.com", "LogRocket"],
  ["edge.fullstory.com", "FullStory"],
  ["rs.eu1.fullstory.com", "FullStory"],
  ["us.i.posthog.com", "PostHog"],
  ["eu-assets.i.posthog.com", "PostHog"],
  ["browser-intake-datadoghq.com", "Datadog RUM"],
  ["browser-intake-us5-datadoghq.com", "Datadog RUM"],
  ["browser-intake-datadoghq.eu", "Datadog RUM"],
  ["o2.mouseflow.com", "Mouseflow"],
  ["s.yimg.jp", "Yahoo! 広告"],
  ["bat.bing.com", "Microsoft 広告"],
  ["px.ads.linkedin.com", "LinkedIn Insight"],
  ["tr.line.me", "LINE Tag"],
  ["static.karte.io", "KARTE"],
  ["s.yjtag.jp", "Yahoo! タグマネージャー"],
  ["bam.nr-data.net", "New Relic Browser"],
  ["js-agent.newrelic.com", "New Relic Browser"],
  ["api-js.mixpanel.com", "Mixpanel"],
  ["api2.amplitude.com", "Amplitude"],
  ["cdn.segment.com", "Segment"],
  ["js.hs-scripts.com", "HubSpot"],
];
let bad = 0;
for (const [host, want] of cases) {
  const hit = TAGS.find(([re]) => re.test(host));
  if (!hit || hit[1] !== want) { console.log(`NG ${host} -> ${hit ? hit[1] : "(未検出)"} / 期待 ${want}`); bad++; }
}
// 自ドメインらしきホスト、送信先の名前を途中に含むだけのホストを取り違えないこと
for (const host of ["example.com", "cdn.example.com", "notgoogle.example.com",
                    "hotjar.com.attacker.example", "clarity.ms.example.com", "notposthog.com",
                    "bing.com", "www.bing.com", "facebook.com.example.com",
                    "tr.line.me.example.com", "notkarte.io", "segment.com"]) {
  const hit = TAGS.find(([re]) => re.test(host));
  if (hit) { console.log(`NG ${host} を ${hit[1]} と誤判定した`); bad++; }
}
const { CMP } = await import(pathToFileURL(process.argv[2]).href);
for (const [host, want] of [["cdn.cookielaw.org", "同意管理（OneTrust）"], ["consent.cookiebot.com", "同意管理（Cookiebot）"],
                            ["app.usercentrics.eu", "同意管理（Usercentrics）"], ["sdk.privacy-center.org", "同意管理（Didomi）"]]) {
  const hit = CMP.find(([re]) => re.test(host));
  if (!hit || hit[1] !== want) { console.log(`NG ${host} -> ${hit ? hit[1] : "(未検出)"} / 期待 ${want}`); bad++; }
  if (TAGS.find(([re]) => re.test(host))) { console.log(`NG ${host} を計測・広告と誤判定した`); bad++; }
}
for (const host of ["cookielaw.org.example.com", "notcookiebot.com"]) {
  if (CMP.find(([re]) => re.test(host))) { console.log(`NG ${host} を同意管理と誤判定した`); bad++; }
}
console.log(bad === 0 ? "ALL OK" : `${bad} 件失敗`);
NODE
)"
  if grep '^ALL OK$' <<<"$T" >/dev/null; then ok "browser_probe: 既知タグと同意管理のラベル付け（36 例・誤判定 14 例）"
  else ng "browser_probe: 既知タグと同意管理のラベル付け" "$T"; fi

  # recon.sh の TAGS と browser_probe.mjs の TAGS が同じ内容であること。
  # 片方だけ直すと、同じ送信先が一方では計測タグ、もう一方では無名になる。
  JT="$(node - "$SKILL/scripts/browser_probe.mjs" <<'NODE' 2>&1 || true
import { pathToFileURL } from "node:url";
const { TAG_SOURCES } = await import(pathToFileURL(process.argv[2]).href);
for (const [label, re] of TAG_SOURCES) console.log(`${label}|${re}`);
NODE
)"
  RT="$(sed -n '/^TAGS=(/,/^)/p' "$SKILL/scripts/recon.sh" | sed -n "s/^[[:space:]]*'\(.*\)'[[:space:]]*$/\1/p")"
  if [[ -n "$RT" && "$RT" == "$JT" ]]; then ok "recon と browser_probe の既知タグの一覧が一致する（$(printf '%s\n' "$RT" | wc -l | tr -d ' ') 種）"
  else ng "recon と browser_probe の既知タグの一覧が一致する" "$(diff <(printf '%s\n' "$RT") <(printf '%s\n' "$JT") | head -4 | tr '\n' ' ')"; fi

  # CSP の判定は references/07 の 1-6 に合わせる。ブラウザを使わずに判定の部品へ直接当てる。
  CJ="$(node - "$SKILL/scripts/browser_probe.mjs" <<'NODE' 2>&1 || true
import { pathToFileURL } from "node:url";
const { judgeCsp } = await import(pathToFileURL(process.argv[2]).href);
const cases = [
  // [CSP, unsafe-inline が通るか, 無視される unsafe-inline があるか, script の制限が無いか]
  ["script-src 'self' 'unsafe-inline'", true, false, false],
  ["default-src 'self' 'unsafe-inline'", true, false, false],                       // script-src が無ければ default-src
  ["default-src 'self'; script-src-elem 'self' 'unsafe-inline'", true, false, false], // 要素側で通る
  ["script-src-elem 'self'; script-src 'self' 'unsafe-inline'", true, false, false],  // 属性側（script-src）で通る
  ["script-src-elem 'self' 'unsafe-inline'; script-src 'self'", true, false, false],  // script-src-elem を script-src と取り違えない
  ["script-src 'nonce-abc' 'unsafe-inline'", false, true, false],                   // nonce があれば無視される
  ["script-src 'sha256-AAAA' 'unsafe-inline'", false, true, false],                 // hash も同じ
  ["script-src 'strict-dynamic' 'nonce-abc' 'unsafe-inline' https:", false, true, false],
  ["default-src 'self'; script-src 'self'", false, false, false],
  ["frame-ancestors 'none'", false, false, true],
];
let bad = 0;
for (const [p, ui, ign, none] of cases) {
  const j = judgeCsp(p);
  if (j.unsafeInline !== ui || j.unsafeInlineIgnored !== ign || j.noScriptRestriction !== none) {
    console.log(`NG ${p} -> inline=${j.unsafeInline} ignored=${j.unsafeInlineIgnored} none=${j.noScriptRestriction}`); bad++;
  }
}
if (!judgeCsp("script-src 'nonce-a' 'unsafe-eval'").unsafeEval) { console.log("NG unsafe-eval は nonce で打ち消されない"); bad++; }
if (!judgeCsp("frame-ancestors 'none'").frameAncestorsOnly) { console.log("NG frame-ancestors のみ"); bad++; }
// どこからでも読み込める配信元（* やスキームだけの指定）。'strict-dynamic' があればブラウザは配信元の許可を無視する
for (const [p, want] of [
  ["script-src 'self' https:", "https:"], ["script-src *", "*"], ["default-src 'self' data:", "data:"],
  ["script-src 'self' blob: 'nonce-a'", "blob:"],
  ["script-src 'strict-dynamic' 'nonce-a' https:", ""], ["script-src 'self' https://cdn.example.com", ""],
]) {
  const got = judgeCsp(p).broadSources.join(" ");
  if (got !== want) { console.log(`NG ${p} -> どこからでも読み込める配信元「${got}」/ 期待「${want}」`); bad++; }
}
console.log(bad === 0 ? "ALL OK" : `${bad} 件失敗`);
NODE
)"
  # 同意のボタンの文言の判定。拒否・設定・必要なものだけ、の側を同意と取り違えない
  CL="$(node - "$SKILL/scripts/browser_probe.mjs" <<'NODE' 2>&1 || true
import { pathToFileURL } from "node:url";
const { isConsentLabel } = await import(pathToFileURL(process.argv[2]).href);
const yes = ["同意する", "すべて同意する", "許可", "Accept all", "I agree", "Allow all cookies", "OK", "承諾して閉じる"];
const no = ["拒否する", "同意しない", "Cookie の設定", "必要な Cookie のみ許可", "Reject all", "Manage preferences", "Accept only necessary", "プライバシーポリシー", "", "詳細を見る", "Learn more", "同意について長い説明が書かれている、ボタンではない段落の文章がここに入っている場合"];
const bad = [...yes.filter((s) => !isConsentLabel(s)).map((s) => "同意と読めない: " + s), ...no.filter((s) => isConsentLabel(s)).map((s) => "同意と取り違えた: " + s)];
console.log(bad.length ? bad.join("\n") : "ALL OK");
NODE
)"
  if grep '^ALL OK$' <<<"$CL" >/dev/null; then ok "browser_probe: 同意のボタンの文言を判定する（同意 8 例・それ以外 12 例）"
  else ng "browser_probe: 同意のボタンの文言を判定する" "$CL"; fi
  if grep '^ALL OK$' <<<"$CJ" >/dev/null; then ok "browser_probe: CSP を実際に適用される指令で判定する（18 例）"
  else ng "browser_probe: CSP を実際に適用される指令で判定する" "$CJ"; fi
else
  skip "browser_probe（node が無いため省略）"
fi

if ! command -v node >/dev/null 2>&1; then
  skip "発火台を使う検査（node が無いため省略）"
else
  PORT="$(node -e 'const s=require("net").createServer();s.listen(0,"127.0.0.1",()=>{console.log(s.address().port);s.close()})')"
  node "$ROOT/tests/fixtures/site/server.mjs" "$PORT" > "$TMP/site.log" 2>&1 &
  SITE_PID=$!
  trap 'kill $SITE_PID 2>/dev/null' EXIT
  # 起動を待つ。固定の sleep だと遅い環境で落ちる
  for _ in $(seq 1 40); do
    node -e "require('net').connect($PORT,'127.0.0.1').on('connect',()=>process.exit(0)).on('error',()=>process.exit(1))" \
      >/dev/null 2>&1 && break
    sleep 0.25
  done

  # ---- recon.sh ----
  R1="$(bash "$SKILL/scripts/recon.sh" "http://localhost:$PORT" /admin 2>&1 || true)"
  contains "recon[実地]: セキュリティヘッダの欠如を検出"   "[無] x-frame-options" "$R1"
  contains "recon[実地]: x-powered-by の露出を検出"        "実装情報が露出"       "$R1"
  contains "recon[実地]: クライアントの JWT を検出"        "JWT 形式: 1 件"       "$R1"
  contains "recon[実地]: JWT のロールを読む"               '"role": "anon"'       "$R1"
  contains "recon[実地]: 第三者オリジンを列挙"             "127.0.0.1:$PORT"      "$R1"
  contains "recon[実地]: 追加パスのステータスを出す"       "403"                  "$R1"
  # 自サイトの絶対 URL（canonical）が第三者に混ざらないこと。ポート付きでも同じ。
  if grep -F "localhost:$PORT" <<<"$(printf '%s' "$R1" | sed -n '/第三者オリジン/,/既知タグ/p')" >/dev/null; then
    ng "recon[実地]: 自サイトを第三者に数えない" "localhost:$PORT が第三者として出ている"
  else ok "recon[実地]: 自サイトを第三者に数えない"; fi
  # 鍵の値をそのまま出していないこと
  if grep -E 'eyJ[A-Za-z0-9_-]{10,}\.eyJ[A-Za-z0-9_-]{20,}\.[A-Za-z0-9_-]{10,}' <<<"$R1" >/dev/null; then
    ng "recon[実地]: 鍵の値を伏字にする" "JWT がそのまま出力されている"
  else ok "recon[実地]: 鍵の値を伏字にする"; fi
  # 1 節で Set-Cookie の値を出さないこと（名前と属性は残す）
  absent   "recon[実地]: Set-Cookie の値を出さない"          "dummyvalue123"        "$R1"
  contains "recon[実地]: Set-Cookie の名前と属性は残す"      "session_id=<伏字>; Path=/; SameSite=Lax" "$R1"
  # 外から .env の中身が取れる。優先度は 04 の定義に合わせて「P0 の候補」とし、報告書を待たずに
  # 知らせる対象だと示す（SKILL.md の守ること 6）。中身の値は出さない
  contains "recon[実地]: .env の中身が取れれば P0 の候補と言う"  "中身が返っている。P0 の候補" "$R1"
  contains "recon[実地]: 報告書を待たずに知らせると言う"         "報告書を待たずに依頼者へ知らせる" "$R1"
  absent   "recon[実地]: .env の値を出さない"                   "dummy-env-value-should-not-be-printed" "$R1"
  # 外から見えてはいけないものの表（03 の 10 節に揃える）。中身の印で重さを分け、403 は有無を示さないと言う
  if grep -F 'P0 の候補' <<<"$(printf '%s\n' "$R1" | grep -F '/.git/config')" >/dev/null; then ok "recon[1c]: .git/config の中身が取れれば P0 の候補と言う"
  else ng "recon[1c]: .git/config の中身が取れれば P0 の候補と言う" "/.git/config の行に P0 の候補が無い"; fi
  contains "recon[1c]: /actuator/env の中身が取れれば内部の設定が見えると言う" "内部の設定や状態が見える" "$R1"
  contains "recon[1c]: 403 はファイルの有無を示さないと言う"   "ファイルの有無は分からない" "$R1"
  contains "recon[3 節]: 見た JS の範囲（遅延読み込みを含まない）を書く" "import() で後から読み込む" "$R1"

  # 正しく作られている側にも当てる。誤検出するツールは、指摘の山に埋もれて
  # 本当に危ないものを隠す。
  R2="$(bash "$SKILL/scripts/recon.sh" "http://localhost:$PORT/clean" 2>&1 || true)"
  absent   "recon[誤検出]: 揃ったヘッダを欠如と言わない"     "[無] x-frame-options" "$R2"
  absent   "recon[誤検出]: x-powered-by が無ければ触れない"  "実装情報が露出"       "$R2"
  contains "recon[誤検出]: 第三者が無ければ無いと言える"     "第三者オリジンの検出なし" "$R2"
  # 渡された URL そのもの（/clean）の HTML を読むこと。以前は "/clean/" を取りに行って 404 を読んでいた
  contains "recon[実地]: 渡された URL の HTML から JS を集める" "JS 1 件"         "$R2"

  # リダイレクトを追う。/r は 302 で /ja/ へ転送し、ヘッダは転送先にだけある。
  # 転送先は一重引用符・相対パス（src='./ja.js'）で、LLM の鍵を載せた JS を読み込む。
  RR="$(bash "$SKILL/scripts/recon.sh" "http://localhost:$PORT/r" 2>&1 || true)"
  contains "recon[転送]: 転送を示す"                         "302 → /ja/"           "$RR"
  contains "recon[転送]: ヘッダを最終的な応答で判定する"     "[有] x-frame-options: DENY" "$RR"
  contains "recon[相対パス]: 一重引用符・相対パスの JS を拾う" "JS 1 件"            "$RR"
  contains "recon[LLM の鍵]: OpenAI の鍵を検出する"          "LLM の鍵（OpenAI）: sk-proj-DU" "$RR"
  contains "recon[LLM の鍵]: Anthropic の鍵を検出する"       "LLM の鍵（Anthropic）"  "$RR"
  contains "recon[LLM の鍵]: P0 の候補として知らせると言う"  "→ P0 の候補。報告書を待たずに" "$RR"
  absent   "recon[LLM の鍵]: 鍵の値を伏字にする"             "DUMMYdummyDUMMYdummy0000notreal" "$RR"

  # 計測タグの判定は、HTML の src 属性と自サイトのコードだけで行う。
  # /vendor は第三者（127.0.0.1）のスクリプトの中に LogRocket・PostHog などの送信先の文字列を持つ。
  RV="$(bash "$SKILL/scripts/recon.sh" "http://localhost:$PORT/vendor" 2>&1 || true)"
  contains "recon[タグ]: 自前のインラインスクリプトの GTM を検出"  "[検出] Google タグマネージャ" "$RV"
  for lbl in LogRocket PostHog Hotjar "Microsoft Clarity" FullStory; do
    absent "recon[タグ誤検出]: 第三者スクリプトの中身で ${lbl} と言わない" "[検出] $lbl" "$RV"
  done
  contains "recon[タグ]: 一重引用符の第三者スクリプトを列挙"       "127.0.0.1:$PORT"       "$RV"
  # 検査は外へ出ない。localhost を渡したときは DNS の問い合わせを OS のリゾルバへ出さない
  contains "recon[DNS]: localhost なら DNS を引かない"               "localhost が渡されたため省略" "$RV"
  # 計測と同じホストの別物（共有リンク・画像）でタグと言わない。パスが計測のもの（/tr）は拾う
  RS="$(bash "$SKILL/scripts/recon.sh" "http://localhost:$PORT/share" 2>&1 || true)"
  absent   "recon[タグ誤検出]: 共有リンクの www.facebook.com で Meta ピクセルと言わない" "[検出] Meta ピクセル" "$RS"
  absent   "recon[タグ誤検出]: 画像の s.yimg.jp で Yahoo! 広告と言わない"             "[検出] Yahoo! 広告"   "$RS"
  RP="$(bash "$SKILL/scripts/recon.sh" "http://localhost:$PORT/pixel-noscript" 2>&1 || true)"
  contains "recon[タグ]: noscript の /tr を Meta ピクセルとして拾う"                 "[検出] Meta ピクセル" "$RP"

  # 名乗り（User-Agent）。/waf は curl の既定の名乗りを 403 で止める（WAF を模す）。止められずに取れること。
  # 名乗りを curl の既定に戻すと止められ、そのときは「止められた可能性」と言うこと
  RW="$(bash "$SKILL/scripts/recon.sh" "http://localhost:$PORT/waf" 2>&1 || true)"
  absent   "recon[名乗り]: curl の既定の名乗りで送らない（WAF に止められない）" "WAF・ボット対策で止められた可能性" "$RW"
  RW2="$(RECON_UA=curl/8.0 bash "$SKILL/scripts/recon.sh" "http://localhost:$PORT/waf" 2>&1 || true)"
  contains "recon[名乗り]: 最初の応答が止められたら、そう言う"                "WAF・ボット対策で止められた可能性" "$RW2"

  # 4 節は、ページが読み込むもの（src と、stylesheet などの <link>）だけを数える。<a> のリンク先と canonical は数えない。
  # URL の認証部（Sentry の DSN の鍵）は出さず、認証部の付いた URL からもタグを拾う
  RL="$(bash "$SKILL/scripts/recon.sh" "http://localhost:$PORT/links" 2>&1 || true)"
  RL4="$(printf '%s\n' "$RL" | sed -n '/第三者オリジン（件数付き）/,/既知タグ/p')"
  contains "recon[4 節]: 読み込む <link rel=stylesheet> を数える"          "https://cdn.example.invalid" "$RL4"
  contains "recon[4 節]: img の src を数える（認証部は落とす）"            "https://px.example.invalid"  "$RL4"
  absent   "recon[4 節]: <a> のリンク先を数えない"                        "sns.example.invalid"         "$RL"
  absent   "recon[4 節]: rel=canonical を数えない"                        "canonical.example.invalid"   "$RL"
  contains "recon[4 節]: 認証部の付いた URL（Sentry の DSN）でタグを拾う" "[検出] Sentry"               "$RL"
  absent   "recon[4 節]: URL の認証部（DSN の鍵）を出さない"              "FIXTUREDSNKEY0123"           "$RL"

  # ヘッダの値に入った制御文字（端末の表示を書き換える並び）を、そのまま出さない
  RC="$(bash "$SKILL/scripts/recon.sh" "http://localhost:$PORT/ctrl-header" 2>&1 || true)"
  contains "recon[制御文字]: ヘッダは制御文字を落として出す"         "Server: fixture[2Jserver" "$RC"
  absent   "recon[制御文字]: 端末の表示を書き換える並びを出さない"   $'\033'                     "$RC"

  # 鍵の形の表を recon.sh と scan_secrets.sh で揃える。発火台の見本（1 行に 1 つ）を両方に当て、どちらも全部を拾うこと。
  # recon.sh は伏字の形（先頭 10 文字…（以降は伏字））で、scan_secrets.sh は位置（./keys.js:行:）で見る
  KP="$TMP/key-parity"; mkdir -p "$KP"
  curl -s "http://localhost:$PORT/keys/keys.js" > "$KP/keys.js"
  RK="$(bash "$SKILL/scripts/recon.sh" "http://localhost:$PORT/keys" 2>&1 || true)"
  SK="$(env LC_ALL=C bash "$SKILL/scripts/scan_secrets.sh" "$KP" 2>&1)"
  miss_r=""; miss_s=""; nk=0
  while IFS= read -r line; do
    nk=$((nk+1)); k="$(printf '%s' "$line" | sed -E 's/^const [A-Z0-9]+ = "(.*)";$/\1/')"
    grep -F -- "${k:0:10}…（以降は伏字）" <<<"$RK" >/dev/null || miss_r="$miss_r ${k:0:10}"
    grep -F -- "./keys.js:${nk}:" <<<"$SK" >/dev/null || miss_s="$miss_s ${k:0:10}"
  done < "$KP/keys.js"
  if [[ $nk -ge 30 && -z "$miss_r" ]]; then ok "recon[鍵]: 見本の鍵をすべて拾う（scan_secrets.sh と同じ種類。${nk} 種）"
  else ng "recon[鍵]: 見本の鍵をすべて拾う（scan_secrets.sh と同じ種類）" "見本 ${nk} 件のうち拾わなかったもの:${miss_r}"; fi
  if [[ $nk -ge 30 && -z "$miss_s" ]]; then ok "scan_secrets[鍵]: 見本の鍵をすべて拾う（recon.sh と同じ種類。${nk} 種）"
  else ng "scan_secrets[鍵]: 見本の鍵をすべて拾う（recon.sh と同じ種類）" "見本 ${nk} 件のうち拾わなかったもの:${miss_s}"; fi
  absent   "recon[鍵]: 見本の鍵の値を伏字にする"          "PARITYDUMMY" "$RK"
  absent   "scan_secrets[鍵]: 見本の鍵の値を伏字にする"   "PARITYDUMMY" "$SK"

  # ---- recon.sh の DNS まわり ----
  # 発火台は localhost だが、localhost は OS が特別扱いして常に 127.0.0.1 を返すため、
  # DNS の検査には使えない。別の受け口（tests/fixtures/site/dns.py）を立て、
  # RECON_DNS でそこへ向け、解決できない名前（example.test）で recon.sh を呼ぶ。
  # HTTP 側は即座に失敗するが、DNS の節は独立して動く。
  # 応答しない名前の検査が長くならないよう、dig の待ち時間を 1 秒にする。
  DPORT="$(node -e 'const s=require("net").createServer();s.listen(0,"127.0.0.1",()=>{console.log(s.address().port);s.close()})')"
  python3 "$ROOT/tests/fixtures/site/dns.py" "$DPORT" > "$TMP/dns.log" 2>&1 &
  DNS_PID=$!
  trap 'kill $SITE_PID $DNS_PID 2>/dev/null' EXIT
  for _ in $(seq 1 20); do grep '起動した' "$TMP/dns.log" >/dev/null 2>&1 && break; sleep 0.25; done
  if command -v dig >/dev/null 2>&1; then
    export RECON_DNS_TIMEOUT=1
    R3="$(RECON_DNS="127.0.0.1:$DPORT" bash "$SKILL/scripts/recon.sh" "http://example.test:1" 2>&1 || true)"
    contains "recon[DNS]: apex に SPF が無いと判定"        "[無] SPF"                "$R3"
    contains "recon[DNS]: DMARC を検出"                     "[有] DMARC"              "$R3"
    contains "recon[DNS]: DMARC が p=none だと指摘"         "p=none。監視のみ"        "$R3"
    contains "recon[DNS]: 配信サービス用サブドメインの SPF" "send.example.test"       "$R3"
    contains "recon[DNS]: DKIM セレクタを検出"              "resend._domainkey"       "$R3"
    contains "recon[DNS]: NS を取得"                        "ns1.example.invalid"     "$R3"
    # CAA と DS は返さない = 空で出ること（誤って何かを表示しない）
    if grep -E '^  CAA    : *$' <<<"$R3" >/dev/null; then ok "recon[DNS]: CAA が無ければ空で出す"
    else ng "recon[DNS]: CAA が無ければ空で出す" "CAA の行に何か出ている"; fi
    # DMARC の rua に入っているアドレスを、出力に出さないこと（報告書に不要な個人情報）
    absent "recon[DNS]: DMARC の連絡先アドレスを出力に混ぜない" "dmarc@example.invalid" "$R3"
    # HTTP が取れないときは、HTTP の節の判定を出さない（DNS の節は出す）
    absent "recon[DNS]: HTTP が取れなければヘッダを「無」と言わない" "[無] x-frame-options" "$R3"

    # サブドメインの URL を渡されたとき、親に設定があれば親へ遡って見つけること。
    # 以前は URL のホスト名だけを引き、親に DMARC / CAA があっても「無」と出していた。
    # あわせて p=reject; sp=none を「p=none」と取り違えないこと（部分一致で誤っていた）。
    R4="$(RECON_DNS="127.0.0.1:$DPORT" bash "$SKILL/scripts/recon.sh" "http://app.strict.test:1" 2>&1 || true)"
    contains "recon[DNS]: サブドメインから親の DMARC を見つける" "_dmarc.strict.test で発見" "$R4"
    contains "recon[DNS]: p=reject を読める"                     "→ p=reject"              "$R4"
    absent   "recon[DNS]: sp=none を p=none と取り違えない"      "p=none。監視のみ"        "$R4"
    contains "recon[DNS]: sp=none は別に指摘する"                "sp=none。サブドメインは監視のみ" "$R4"
    contains "recon[DNS]: サブドメインから親の CAA を見つける"   "strict.test で発見）"    "$R4"
    absent   "recon[DNS]: 親の DMARC の連絡先も伏せる"           "dmarc@example.invalid"   "$R4"
    # サブドメインに適用されるのは sp=（無ければ p=）。p=reject を主に示して、実際に適用される sp=none を見落とさせない
    contains "recon[DNS]: このホストに適用されるポリシーを示す"   "このホストに適用されるのは sp=none" "$R4"
    # DS は親へ遡らず、SOA で求めたゾーンの頂点で引く（co.uk のような区切りの DS を拾わない）
    contains "recon[DNS]: ゾーンの頂点で DS を引く"               "（ゾーンの頂点 strict.test）" "$R4"
    contains "recon[DNS]: 頂点の DS を見つける"                   "DS     : 12345 13 2"     "$R4"
    contains "recon[DNS]: 未署名なら DS を空で出す"               "DS     : （ゾーンの頂点 example.test）" "$R3"
    # SPF・配信用サブドメイン・DKIM は、URL のホスト名ではなく組織のドメインで引く。
    # 以前は app.strict.test で引き、親にある SPF・DKIM を「無い」と出していた。
    contains "recon[組織のドメイン]: 組織のドメインを示す"         "組織のドメイン: strict.test" "$R4"
    contains "recon[組織のドメイン]: 組織のドメインの SPF を見つける" "[有] SPF（組織のドメイン strict.test）" "$R4"
    contains "recon[組織のドメイン]: ホスト名の SPF と区別して出す" "SPF（ホスト名 app.strict.test" "$R4"
    contains "recon[組織のドメイン]: 配信用サブドメインを組織のドメインで引く" "send.strict.test" "$R4"
    contains "recon[組織のドメイン]: DKIM を組織のドメインで引く"   "[有] resend._domainkey" "$R4"
    # タグは大文字小文字と空白を許して読む（RFC 7489）。レコードが 2 本なら DMARC は無効
    R5="$(RECON_DNS="127.0.0.1:$DPORT" bash "$SKILL/scripts/recon.sh" "http://caps.test:1" 2>&1 || true)"
    contains "recon[DNS]: 大文字と空白の入ったタグを読む"         "→ p=reject"              "$R5"
    R6="$(RECON_DNS="127.0.0.1:$DPORT" bash "$SKILL/scripts/recon.sh" "http://dup.test:1" 2>&1 || true)"
    contains "recon[DNS]: DMARC が 2 本あれば無効と言う"          "DMARC のレコードが 2 本ある" "$R6"
    # IP アドレスを渡されたら DNS を引かない
    R7="$(RECON_DNS="127.0.0.1:$DPORT" bash "$SKILL/scripts/recon.sh" "http://127.0.0.1:1" 2>&1 || true)"
    contains "recon[DNS]: IP アドレスなら DNS を省く"             "IP アドレスが渡されたため省略" "$R7"

    # DNS が応答しないとき。dig +short は「;; connection timed out」を標準出力に出すため、
    # それを値として読むと「有」と誤る（実際に DKIM・CAA・配信用サブドメインで誤っていた）。
    R8="$(RECON_DNS="127.0.0.1:$DPORT" bash "$SKILL/scripts/recon.sh" "http://silent.test:1" 2>&1 || true)"
    contains "recon[DNS無応答]: 応答しないと言う"                 "DNS が応答しない"        "$R8"
    # dig の診断は版で文言が違う（macOS は connection timed out、Linux の BIND 9.18 以降は communications error）。
    # どれも「;;」で始まるので、それで見る（文言で見ていたため、Linux では変異を入れても落ちなかった）
    absent   "recon[DNS無応答]: タイムアウトの文言を値として出さない" ";;"  "$R8"
    absent   "recon[DNS無応答]: DKIM を「有」と言わない"          "[有] resend._domainkey"  "$R8"
    absent   "recon[DNS無応答]: SPF を「無」と言わない"           "[無] SPF"                "$R8"
    absent   "recon[DNS無応答]: DMARC を「無」と言わない"         "[無] DMARC"              "$R8"
    # 一部だけ応答が無いとき。答えた項目は出し、答えなかった項目は「取得できない」と区別する
    R9="$(RECON_DNS="127.0.0.1:$DPORT" bash "$SKILL/scripts/recon.sh" "http://partial.test:1" 2>&1 || true)"
    contains "recon[DNS一部無応答]: 答えた項目は出す"             "NS     : ns1.example.invalid" "$R9"
    contains "recon[DNS一部無応答]: CAA は取得できないと言う"     "CAA    : （取得できない"  "$R9"
    contains "recon[DNS一部無応答]: DS は取得できないと言う"      "DS     : （取得できない"  "$R9"
    contains "recon[DNS一部無応答]: 配信用サブドメインは取得できないと言う" "send.partial.test 以降: （取得できない" "$R9"
    contains "recon[DNS一部無応答]: DKIM は取得できないと言う"    "resend._domainkey 以降: （取得できない" "$R9"
    absent   "recon[DNS一部無応答]: タイムアウトの文言を値として出さない" ";;" "$R9"
    # 応答が揺れるとき（権威サーバーの間で内容がそろっていない）。1 回目に無くても、引き直してあれば「無」と言わず、揺れていると添える。
    # 何度引いても無い名前（example.test の SPF）は、上の R3 のとおり「無」のまま
    R11="$(RECON_DNS="127.0.0.1:$DPORT" bash "$SKILL/scripts/recon.sh" "http://flap.test:1" 2>&1 || true)"
    contains "recon[DNS揺れ]: 引き直して見つかった SPF を「有」と出す"     "[有] SPF（組織のドメイン flap.test）: v=spf1" "$R11"
    absent   "recon[DNS揺れ]: 1 回目に無かった SPF を「無」と言わない"     "[無] SPF"                "$R11"
    contains "recon[DNS揺れ]: 引き直して見つかった DMARC を「有」と出す"   "[有] DMARC : v=DMARC1; p=quarantine" "$R11"
    absent   "recon[DNS揺れ]: 1 回目に無かった DMARC を「無」と言わない"   "[無] DMARC"              "$R11"
    if [[ "$(grep -c '応答が揺れている' <<<"$R11")" -eq 2 ]]; then ok "recon[DNS揺れ]: SPF と DMARC のそれぞれに、応答が揺れていると添える"
    else ng "recon[DNS揺れ]: SPF と DMARC のそれぞれに、応答が揺れていると添える" "$(grep -c '応答が揺れている' <<<"$R11") 件"; fi
    absent   "recon[DNS揺れ]: 何度引いてもある設定には、揺れていると添えない" "応答が揺れている"       "$R4"
    # 受け口そのものに届かないとき（誰も待っていないポート）。最初の失敗で打ち切る
    R10="$(RECON_DNS="127.0.0.1:1" bash "$SKILL/scripts/recon.sh" "http://example.test:1" 2>&1 || true)"
    contains "recon[DNS不達]: 応答しないと言う"                   "DNS が応答しない"        "$R10"
    absent   "recon[DNS不達]: 通信エラーの文言を値として出さない"  ";;"                      "$R10"
    unset RECON_DNS_TIMEOUT
  else
    skip "recon の DNS 検査（dig が無いため省略）"
  fi
  kill $DNS_PID 2>/dev/null

  # ---- browser_probe.mjs ----
  if ! node -e 'import("playwright")' >/dev/null 2>&1; then
    skip "browser_probe の実地検査（playwright が無いため省略）"
  else
    P="$(node "$SKILL/scripts/browser_probe.mjs" "http://localhost:$PORT" /mypage /admin 2>&1 || true)"
    contains "browser_probe[実地]: 同意前の第三者送信を数える"     "127.0.0.1" "$P"
    contains "browser_probe[実地]: 成立しなかった送信を区別する"   "成立せず"  "$P"
    contains "browser_probe[実地]: HttpOnly の無い Cookie を検出"  "**HttpOnly なし**" "$P"
    # Cookie の届く範囲。HttpOnly の無いセッションは、管理画面だけでなく同じオリジンのどのページからも読める（02 の B-2）
    contains "browser_probe[実地]: Cookie の届く範囲（ホストのみか・Path）を出す" "ホストのみ / Path=/" "$P"
    contains "browser_probe[実地]: HttpOnly の無い Cookie は、Path が境界にならないと添える" "Path は境界にならない" "$P"
    contains "browser_probe[実地]: 保存領域の認証情報らしきキー"   "authToken" "$P"
    contains "browser_probe[実地]: CSP の unsafe-inline を検出"    "unsafe-inline がある" "$P"
    contains "browser_probe[実地]: セキュリティヘッダの欠如を検出" "[無] x-frame-options" "$P"
    contains "browser_probe[実地]: x-powered-by の露出を検出"      "x-powered-by" "$P"
    contains "browser_probe[実地]: 追加パスの応答を出す"           "403" "$P"
    # 外部の同意管理サービスを使う構成。同意管理の配信元だけが並び、計測タグ（127.0.0.1）は並ばない
    PCMP="$(node "$SKILL/scripts/browser_probe.mjs" "http://site.localhost:$PORT/cmp-external" 2>&1 || true)"
    PCMP1="$(printf '%s\n' "$PCMP" | sed -n '/1\. 同意前の第三者送信/,/1b\./p')"
    contains "browser_probe[実地]: 外部の同意管理の配信元を並べる"               "cmp.localhost" "$PCMP1"
    absent   "browser_probe[実地]: 同意の前に止めている計測タグを並べない"       "127.0.0.1"     "$PCMP1"
    # 同意したあとの送信（--after-consent）。正しく作られている側は、同意の前は送らず、同意のボタンを押したあとに計測タグ（127.0.0.1）を読み込む
    PAC="$(node "$SKILL/scripts/browser_probe.mjs" --after-consent "http://localhost:$PORT/clean" 2>&1 || true)"
    PAC7="$(printf '%s\n' "$PAC" | sed -n '/=== 7\. 同意したあとの第三者送信/,/=== 完了/p')"
    contains "browser_probe[実地]: 同意のボタンを押したあとに増えた第三者送信を並べる" "127.0.0.1" "$PAC7"
    absent   "browser_probe[実地]: 同意の前の節には、同意のあとの送信を混ぜない" "127.0.0.1" "$(printf '%s\n' "$PAC" | sed -n '/1\. 同意前の第三者送信/,/1b\./p')"
    absent   "browser_probe[実地]: --after-consent を付けなければ同意のボタンを押さない" "同意したあとの第三者送信" "$(node "$SKILL/scripts/browser_probe.mjs" "http://localhost:$PORT/clean" 2>&1 || true)"
    # 同意の画面を別のフレームに出す構成。「設定」「拒否」を押さず、「同意」を押す
    PACF="$(node "$SKILL/scripts/browser_probe.mjs" --after-consent "http://site.localhost:$PORT/cmp-banner" 2>&1 | sed -n '/=== 7\. 同意したあとの第三者送信/,/=== 完了/p' || true)"
    contains "browser_probe[実地]: 別のフレームの同意のボタンを押す（設定・拒否は押さない）" "押したボタン: 「すべて同意する」" "$PACF"
    contains "browser_probe[実地]: 別のフレームで同意したあとの送信を並べる" "127.0.0.1" "$PACF"
    # 同意のボタンが無いページでは、押さずにその旨を出す
    contains "browser_probe[実地]: 同意のボタンが無ければ、見つからなかったと出す" "同意のボタンが見つからなかった" "$(node "$SKILL/scripts/browser_probe.mjs" --after-consent "http://site.localhost:$PORT/cmp-external" 2>&1 || true)"
    # 画面遷移を JavaScript で行う構成。最初の読み込みでは送らず、画面の切り替えのたびに送るものを別に数える
    PSPA="$(node "$SKILL/scripts/browser_probe.mjs" "http://localhost:$PORT/spa" 2>&1 || true)"
    if grep -F '127.0.0.1' <<<"$(printf '%s\n' "$PSPA" | sed -n '/画面の切り替え（history.pushState）のあとに送られたもの/,/^$/p')" >/dev/null; then
      ok "browser_probe[実地]: 画面の切り替えのあとの第三者への送信を数える（SPA）"
    else ng "browser_probe[実地]: 画面の切り替えのあとの第三者への送信を数える（SPA）" "切り替えのあとの節に 127.0.0.1 が無い"; fi

    # ここがいちばん大事。値を出力に混ぜていないこと。
    leaked=""
    for v in "dummy-token-value-should-not-be-printed" \
             "dummy-csrf-should-not-be-printed" \
             "dummyvalue123"; do
      grep -F -- "$v" <<<"$P" >/dev/null && leaked="$leaked $v"
    done
    if [[ -z "$leaked" ]]; then ok "browser_probe[実地]: Cookie と保存領域の値を出力しない"
    else ng "browser_probe[実地]: Cookie と保存領域の値を出力しない" "出力に含まれた:$leaked"; fi

    # ---- 正しく作られている側に当てて、誤検出しないことを見る ----
    # 穴を見つけられるかだけでは足りない。誤検出するツールは、指摘の山に埋もれて
    # 本当に危ないものを隠す。/clean は同意を取るまで第三者へ送らず、HttpOnly を付け、
    # CSP に unsafe-inline を持たず、セキュリティヘッダを揃えてある。
    # 追加パス（/admin）も渡す。渡された URL にパス（/clean）があっても、追加パスはサイトのルートから開く（recon.sh と同じ）
    C="$(node "$SKILL/scripts/browser_probe.mjs" "http://localhost:$PORT/clean" /admin 2>&1 || true)"
    contains "browser_probe[誤検出]: 同意前の送信が無いことを言える" "第三者オリジンへの送信は観測されなかった" "$C"
    absent   "browser_probe[誤検出]: HttpOnly のある Cookie を咎めない" "**HttpOnly なし**" "$C"
    absent   "browser_probe[誤検出]: 健全な CSP を咎めない"           "unsafe-inline がある" "$C"
    absent   "browser_probe[誤検出]: 揃ったヘッダを欠如と言わない"     "[無] x-frame-options" "$C"
    absent   "browser_probe[誤検出]: x-powered-by が無ければ触れない"  "実装情報が露出"       "$C"
    # 別ホストへ転送されたら、転送先を自サイトとして数える（recon.sh と同じ）。「送信は観測されなかった」だけで探すと、
    # 別の節の「切り替えのあとの第三者への送信は観測されなかった」に一致し、Linux では変異を入れても成功していた
    C2="$(node "$SKILL/scripts/browser_probe.mjs" "http://127.0.0.1:$PORT/to-clean" 2>&1 || true)"
    contains "browser_probe[誤検出]: 転送先のホストを第三者と言わない" "第三者オリジンへの送信は観測されなかった" "$C2"
    # コンソールの文言（CSP の違反）に載った URL のクエリを出さない
    C3="$(node "$SKILL/scripts/browser_probe.mjs" "http://localhost:$PORT/csp-query" 2>&1 || true)"
    contains "browser_probe: CSP の違反を拾う"                         "CSP 違反: 1"          "$C3"
    absent   "browser_probe: コンソールの URL のクエリを伏せる"         "FIXTURECONSOLEKEY0123" "$C3"
    contains "browser_probe[誤検出]: 空の保存領域を空と言える"         "localStorage: （空）" "$C"
    contains "browser_probe[誤検出]: WebSocket が無ければ無いと言える" "WebSocket の接続は観測されなかった" "$C"
    contains "browser_probe[追加パス]: 渡された URL にパスがあってもサイトのルートから開く" "403   /admin" "$C"

    # ページが付けた保存領域のキー名に入った制御文字を、そのまま出さない（名前そのものは出す）
    contains "browser_probe[制御文字]: キー名を出す"                       "fixture_ctl_key" "$P"
    absent   "browser_probe[制御文字]: キー名の制御文字を落とす"           $'\033'           "$P"
    # ヘッドレスのブラウザを止めるページ（ボット対策を模す）。止められたと言う
    PWF="$(node "$SKILL/scripts/browser_probe.mjs" "http://localhost:$PORT/waf" 2>&1 || true)"
    contains "browser_probe[ボット対策]: ヘッドレスのブラウザが止められたら、そう言う" "WAF・ボット対策がヘッドレスのブラウザ" "$PWF"
    # 通信が途切れないページ（ロングポーリング）。待ち切れなくても止まらず、Cookie の節まで出す
    PL="$(PROBE_IDLE_TIMEOUT=3 node "$SKILL/scripts/browser_probe.mjs" "http://localhost:$PORT/longpoll" 2>&1 || true)"
    contains "browser_probe[読み込み]: 通信が途切れないページでも続ける（そう言う）" "通信が途切れなかった" "$PL"
    contains "browser_probe[読み込み]: 通信が途切れないページでも Cookie の節を出す"  "lp_session"          "$PL"

    # CSP を <meta> で置いたページ。ヘッダだけを見ると「CSP が無い」と誤る
    PM="$(node "$SKILL/scripts/browser_probe.mjs" "http://localhost:$PORT/meta-csp" 2>&1 || true)"
    contains "browser_probe[CSP]: <meta> の CSP を読む"              "[meta]"               "$PM"
    contains "browser_probe[CSP]: <meta> の CSP の unsafe-inline を検出" "unsafe-inline がある" "$PM"
    absent   "browser_probe[CSP]: <meta> があれば「無」と言わない"     "CSP が設定されていない" "$PM"
    # script-src が無く default-src に unsafe-inline がある。default-src へ遡って判定する
    PD="$(node "$SKILL/scripts/browser_probe.mjs" "http://localhost:$PORT/default-only" 2>&1 || true)"
    contains "browser_probe[CSP]: script-src が無ければ default-src で判定" "default-src が適用される" "$PD"
    contains "browser_probe[CSP]: default-src の unsafe-inline を検出"      "unsafe-inline がある" "$PD"
    # nonce・strict-dynamic と並ぶ unsafe-inline はブラウザが無視する。指摘しない
    PS="$(node "$SKILL/scripts/browser_probe.mjs" "http://localhost:$PORT/strict-csp" 2>&1 || true)"
    absent   "browser_probe[CSP誤検出]: nonce と並ぶ unsafe-inline を咎めない" "unsafe-inline がある" "$PS"
    contains "browser_probe[CSP誤検出]: 無視されることを示す"                  "ブラウザは無視する"   "$PS"

    # 同意前に WebSocket を開くページ。WebSocket は request イベントに出ないので、別に拾う必要がある
    PW="$(node "$SKILL/scripts/browser_probe.mjs" "http://localhost:$PORT/ws" 2>&1 || true)"
    contains "browser_probe[WebSocket]: 第三者への接続を拾う"       "ws://127.0.0.1:$PORT/socket" "$PW"
    contains "browser_probe[WebSocket]: 自サイトへの接続も拾う"     "ws://localhost:$PORT/socket" "$PW"
    contains "browser_probe[WebSocket]: 同意前の送信を数える"       "送信 1 件"                   "$PW"
    contains "browser_probe[WebSocket]: 同意前の第三者送信に含める" "（WebSocket を含む）"         "$PW"
    absent   "browser_probe[WebSocket]: クエリのトークンを出さない" "dummy-ws-token-should-not-be-printed" "$PW"

    # 評価対象のリポジトリの外に入れた Playwright を NODE_PATH で渡して動くこと（案内どおりの使い方）
    PWDIR="$(node -e 'const p=require("path");console.log(p.dirname(p.dirname(require.resolve("playwright/package.json",{paths:[process.argv[1]]}))))' "$ROOT" 2>/dev/null || true)"
    if [[ -n "$PWDIR" ]]; then
      PN="$(cd "$PWT" && NODE_PATH="$PWDIR" node "$PWT/browser_probe.mjs" "http://localhost:$PORT/clean" 2>&1 || true)"
      contains "browser_probe: NODE_PATH で渡した Playwright で動く" "送信は観測されなかった" "$PN"
    fi
  fi
  rm -rf "${PWT:-/nonexistent}"

  kill $SITE_PID 2>/dev/null
  trap - EXIT
fi

# 2b・2e. ルートを 1 ファイルに集めた構成と、ディレクトリ一覧の公開。特定の枠組みの書き方に寄らず、表で拾えているかを見る
RT="$TMP/route-table"
cp -R "$ROOT/tests/fixtures/route-table" "$RT"
RTALL="$(bash "$SKILL/scripts/audit_grep.sh" "$RT" 2>&1)"
S2B="$(printf '%s\n' "$RTALL" | LC_ALL=C awk 'index($0, "=== 2b.") == 1 { f = 1; next } f && /^=== / { exit } f')"
S2E="$(printf '%s\n' "$RTALL" | LC_ALL=C awk 'index($0, "=== 2e.") == 1 { f = 1; next } f && /^=== / { exit } f')"
SSTAR="$(printf '%s\n' "$RTALL" | LC_ALL=C awk 'index($0, "=== ★ の一覧") == 1 { f = 1 } f')"
contains "audit_grep[2b]: 登録の行ごとに認可の語の有無を数える"     "登録 6 / 行に認可の語あり 1 / なし 5" "$S2B"
contains "audit_grep[2b]: 認可の付いた登録のコメントアウトを知らせる" "★ server.js:4: // app.put('/api/products/:id', auth.isAuthorized())" "$S2B"
contains "audit_grep[2b]: 認可の無い登録を行で出す"                 "server.js:3: app.post('/api/orders', createOrder)" "$S2B"
contains "audit_grep[2b]: 内部向けのパスに ★ を付ける（metrics）"  "★ server.js:6: app.get('/metrics'" "$S2B"
contains "audit_grep[2b]: 内部向けのパスに ★ を付ける（actuator）" "★ server.js:9: app.get('/actuator/env'" "$S2B"
contains "audit_grep[2b]: 管理の口は ★ にせず確かめる注記にする"    "server.js:8: app.get('/admin/users', listUsers)  ← 管理・文書化の口" "$S2B"
absent   "audit_grep[2b]: 認可のある登録を、無い側に出さない"       "server.js:2:"                   "$S2B"
absent   "audit_grep[2b]: 設定の読み出しをルートの登録と取り違えない" "config.get"                    "$S2B"
contains "audit_grep[2b]: ファイル名を認可の語と取り違えない"       "routes/authenticatedUsers.js:1: router.get('/api/me', showProfile)" "$S2B"
contains "audit_grep[2e]: ディレクトリ一覧（Express）"               "★ server.js:5:"                 "$S2E"
contains "audit_grep[2e]: ディレクトリ一覧（nginx の設定）"          "★ nginx/site.conf:2:"           "$S2E"
contains "audit_grep[2e]: ディレクトリ一覧（Go の http.FileServer）" "★ static.go:1:"                 "$S2E"
contains "audit_grep[2e]: ディレクトリ一覧（Django の show_indexes）" "★ urls.py:1:"                  "$S2E"
# 2f. 装飾子・注釈で書くルート。NestJS・Spring・ASP.NET・FastAPI・Flask の書き方を、架空の小さな例で並べる
DR="$TMP/deco-routes"
cp -R "$ROOT/tests/fixtures/deco-routes" "$DR"
S2F="$(bash "$SKILL/scripts/audit_grep.sh" "$DR" 2>&1 | LC_ALL=C awk 'index($0, "=== 2f.") == 1 { f = 1; next } f && /^=== / { exit } f')"
contains "audit_grep[2f]: ルートごとに認可の有無を数える（NestJS）"   "items.controller.ts                            ルート 4 / 装飾子に認可の語あり 2" "$S2F"
contains "audit_grep[2f]: 認可の無いルートを出す（NestJS）"           "items.controller.ts:14: @Delete(':id')" "$S2F"
absent   "audit_grep[2f]: 複数行の装飾子をはさんでも認可を読む"       "items.controller.ts:11:"         "$S2F"
contains "audit_grep[2f]: 内部向けのパスに ★ を付ける"                "★ items.controller.ts:17: @Get('/metrics')" "$S2F"
contains "audit_grep[2f]: クラスに付いた認可を読む（Spring）"         "ルート 1 / 装飾子に認可の語あり 1（うちクラス単位 1）" "$S2F"
contains "audit_grep[2f]: 認可の無いルートを出す（ASP.NET）"          "OrdersController.cs:12: [HttpPost(\"orders\")]" "$S2F"
contains "audit_grep[2f]: 明示的な公開に注記する（ASP.NET）"          "← 明示的に公開"                   "$S2F"
absent   "audit_grep[2f]: 処理の宣言の引数の認可を読む（FastAPI）"    "api.py:1:"                        "$S2F"
absent   "audit_grep[2f]: 下の装飾子の認可を読む（Flask）"            "api.py:9:"                        "$S2F"
contains "audit_grep[2f]: 認可の無いルートを出す（FastAPI）"          "api.py:5: @app.post(\"/reports\")" "$S2F"

# 2g. 権限や更新の範囲を、利用者が送った値で決める書き方。NestJS・Express・Rails・Django・Spring を架空の例で並べる
CA="$TMP/client-authz"
cp -R "$ROOT/tests/fixtures/client-authz" "$CA"
S2G="$(bash "$SKILL/scripts/audit_grep.sh" "$CA" 2>&1 | LC_ALL=C awk 'index($0, "=== 2g.") == 1 { f = 1; next } f && /^=== / { exit } f')"
contains "audit_grep[2g]: 権限の値をリクエストから読む（NestJS）"   "★ photos.controller.ts:4:"      "$S2G"
contains "audit_grep[2g]: 権限の値をリクエストから読む（Express）"  "★ routes.js:2:"                 "$S2G"
contains "audit_grep[2g]: 権限の値をリクエストから読む（Rails）"    "★ users_controller.rb:4:"       "$S2G"
contains "audit_grep[2g]: 権限の値をリクエストから読む（Django）"   "★ views.py:2:"                  "$S2G"
contains "audit_grep[2g]: 権限の値をリクエストから読む（Spring）"   "★ AccountController.java:2:"    "$S2G"
absent   "audit_grep[2g]: 権限と関係の無い値は並べない"             "photos.controller.ts:9:"        "$S2G"
absent   "audit_grep[2g]: 絞り込みの値は並べない"                   "routes.js:9:"                   "$S2G"
contains "audit_grep[2g]: 受け取ったものをそのまま渡す（NestJS）"   "photos.controller.ts:15:"       "$S2G"
contains "audit_grep[2g]: 受け取ったものをそのまま渡す（Rails）"    "users_controller.rb:8:"         "$S2G"
contains "audit_grep[2g]: 受け取ったものをそのまま渡す（Django）"   "views.py:6:"                    "$S2G"
if grep -F 'routes.js:2:' <<<"$(printf '%s' "$S2G" | sed -n '/--- 受け取ったもの/,$p')" >/dev/null; then
  ng "audit_grep[2g]: 項目を選んで読む書き方は、そのまま渡す側に並べない" "routes.js:2 が並んだ"
else ok "audit_grep[2g]: 項目を選んで読む書き方は、そのまま渡す側に並べない"; fi

# Supabase のプロジェクトを 2 つ持つモノレポ。プロジェクトルートに supabase/ も package.json も無い構成でも 0 節で判定し、
# 19 節の RLS の突き合わせをプロジェクトごとに行う（別のプロジェクトの同じ名前の表で打ち消していた）
SM="$TMP/supabase-monorepo"; fixture_cp "$ROOT/tests/fixtures/supabase-monorepo" "$SM"
SMO="$(bash "$SKILL/scripts/audit_grep.sh" "$SM" 2>&1)"
contains "audit_grep[基盤]: プロジェクトルートに無い Supabase の置き場も判定する"           "マネージドの基盤          有 → Supabase" "$SMO"
contains "audit_grep[基盤]: RLS の突き合わせをプロジェクトごとに行う"       "★ public.accounts（services/notes）" "$SMO"
absent   "audit_grep[基盤]: RLS を有効にしたプロジェクトの表を並べない"     "（services/billing）" "$SMO"

# ロックファイルをプロジェクトルートに置かない構成。0 節・1b 節・21 節がプロジェクトルートしか見ず、アプリを下の階層に置く構成でロックファイルを「無い」とし、
# 枠組みの版の照合と 21 節を丸ごと省いていた。画面の側が別のロックファイルを持つ構成でも、その側の版を見ていなかった
NL="$TMP/nested-lock"; fixture_cp "$ROOT/tests/fixtures/nested-lock" "$NL"
NLA="$(bash "$SKILL/scripts/audit_grep.sh" "$NL/app-in-subdir" 2>&1)"
contains "audit_grep[依存]: プロジェクトルートに無いロックファイルも見る"                   "web/package-lock.json（プロジェクトルートには無い）" "$NLA"
contains "audit_grep[1b]: 下の階層のロックファイルで枠組みの版を引く"       "15.5.4（web）" "$NLA"
contains "audit_grep[依存]: 下の階層の依存もインストール時の防御を見る"     "=== web ===" "$NLA"
contains "audit_grep[依存]: 下の階層のインストール時のスクリプトを並べる"   "    sharp" "$NLA"
absent   "audit_grep[依存]: 下の階層に依存があれば 21 節を省いたと言わない" "21（依存のインストール時）" "$NLA"
NLB="$(bash "$SKILL/scripts/audit_grep.sh" "$NL/split-client" 2>&1)"
contains "audit_grep[1b]: プロジェクトルートと別に画面の側のロックファイルも見る"           "6.26.2（client）" "$NLB"
contains "audit_grep[依存]: 画面の側の依存もインストール時の防御を見る"     "=== client ===" "$NLB"
absent   "audit_grep[依存]: プロジェクトルートにロックファイルがあれば下の階層を添えない"   "（プロジェクトルートには無い）" "$NLB"

# アプリ・サービス・基盤の定義を下の階層に置くモノレポ。プロジェクトルートしか見ない判定が、2d 節（ミドルウェア）・17 節（コンテナ）・
# 0 節（モバイル・Clerk・リアルタイム・IaC）・24 節・Convex で節を丸ごと省いたり、誤った ★ を出したりしていた
NA="$TMP/nested-app"; fixture_cp "$ROOT/tests/fixtures/nested-app" "$NA"
NAO="$(bash "$SKILL/scripts/audit_grep.sh" "$NA" 2>&1)"
NA2D="$(printf '%s\n' "$NAO" | LC_ALL=C awk 'index($0, "=== 2d.") == 1 { f = 1; next } f && /^=== / { exit } f')"
NA17="$(printf '%s\n' "$NAO" | LC_ALL=C awk 'index($0, "=== 17.") == 1 { f = 1; next } f && /^=== / { exit } f')"
contains "audit_grep[2d]: 下の階層のアプリのミドルウェアも見る"             "apps/web/src/middleware.ts" "$NA2D"
contains "audit_grep[iac]: 下の階層のコンテナの定義も判定する"               "コンテナ(apps/web/Dockerfile)" "$NAO"
contains "audit_grep[iac]: 下の階層の CDK の定義も判定する"                  " CDK" "$(grep -F 'インフラの定義  ' <<<"$NAO")"
contains "audit_grep[17]: 下の階層の Dockerfile の焼き込みを見る"           "apps/web/Dockerfile:3:ARG STRIPE_SECRET_KEY" "$NA17"
contains "audit_grep[17]: 下の階層の Dockerfile の USER を見る"             "apps/web/Dockerfile: ★ USER の指定が無い" "$NA17"
contains "audit_grep[17]: Dockerfile の置き場ごとに .dockerignore を見る"   "★ apps/web/ に .dockerignore が無い" "$NA17"
contains "audit_grep[17]: 下の階層の版の無い FROM を並べる"                 "apps/web/Dockerfile:1:FROM node   ← 版が固定されていない" "$NA17"
absent   "audit_grep[17]: 多段ビルドの前の段の名前を版の固定の漏れに数えない" "FROM build AS runtime" "$NA17"
absent   "audit_grep[17]: .dockerignore のある置き場に ★ を付けない"         "apps/api/ に .dockerignore が無い" "$NA17"
absent   "audit_grep[17]: プロジェクトルートに Dockerfile が無ければ、そこの .dockerignore を求めない" "★ .dockerignore が無い。" "$NA17"
contains "audit_grep[mobile]: 下の階層のモバイルアプリも判定する"           "クロスプラットフォーム(apps/mobile/package.json)" "$NAO"
contains "audit_grep[基盤]: 下の階層の Clerk・Firebase・Convex も判定する"  "有 → Supabase Firebase Clerk Convex" "$NAO"
contains "audit_grep[リアルタイム]: 下の階層の Supabase でもリアルタイム通信を判定する" "リアルタイム通信          有 → Supabase-Realtime" "$NAO"
contains "audit_grep[SMS]: 下の階層の Supabase の SMS の設定も見る"         "services/chat/supabase/config.toml:4:[auth.sms]" "$NAO"
contains "audit_grep[基盤]: 下の階層の Convex の関数も見る"                 "apps/web/convex/messages.ts: list                 ★ 認証の確認なし" "$NAO"
absent   "audit_grep[基盤]: 認証を確かめる Convex の関数に ★ を付けない"     "mine                 ★" "$NAO"
contains "audit_grep[2g]: 名前を付けて受けた本文をサービスへ渡す行を並べる" "apps/api/src/users.controller.ts:10:" "$NAO"
contains "audit_grep[2g]: DTO の引数の展開を並べる"                         "apps/api/src/users.service.ts:10:" "$NAO"
absent   "audit_grep[2g]: 項目を選んで渡す行は並べない"                       "apps/api/src/users.controller.ts:15:" "$NAO"
absent   "audit_grep[2g]: 項目を選んだ更新は並べない"                         "apps/api/src/users.service.ts:14:" "$NAO"
contains "audit_grep[19]: 持ち主の列がある表のログインだけの方針に ★"       "★ create policy \"Messages are visible to signed-in users\"" "$NAO"
absent   "audit_grep[19]: 持ち主の列の無い表のログインだけの方針に ★ を付けない" "★ create policy \"Rooms are visible" "$NAO"
contains "audit_grep[19]: 持ち主しか見ない更新の方針で、権限の列を書き換えられる表に ★" "★ create policy \"Profiles: update own\"" "$NAO"
absent   "audit_grep[19]: 列ごとの更新の権限で絞った表に ★ を付けない"       "★ create policy \"Settings: update own\"" "$NAO"
contains "audit_grep[19]: 表の名前の無い列が内側の表に結び付く比べ方に ★"   "★ create policy \"Room members read messages\"" "$NAO"
absent   "audit_grep[19]: 表の名前を付けた比べ方に ★ を付けない"             "★ create policy \"Room members read rooms\"" "$NAO"

# 2m. ID を受け取るハンドラの、持ち主の照合。ハンドラの範囲ごとに判定する（Express・Rails・Django・FastAPI）。
# 以前はファイル単位で、ログインの語（req.user・current_user）がファイルのどこかにあれば ★ を付けていなかった
OC="$TMP/owner-check"
fixture_cp "$ROOT/tests/fixtures/owner-check" "$OC"
S2M="$(bash "$SKILL/scripts/audit_grep.sh" "$OC" 2>&1 | LC_ALL=C awk 'index($0, "=== 2m.") == 1 { f = 1; next } f && /^=== / { exit } f')"
contains "audit_grep[2m]: ログインだけ確かめて持ち主を見ない取り出しに ★"       "★ routes.js:2:"                 "$S2M"
contains "audit_grep[2m]: ログインは確かめていると注記する"                     "routes.js:2:router.get('/notes/:id', requireAuth, async (req, res) => {  ← ログインは確かめている" "$S2M"
contains "audit_grep[2m]: 本文の id で更新する形に ★"                           "★ routes.js:21:"                "$S2M"
contains "audit_grep[2m]: 現在の利用者を変数に入れるだけの代入を照合と数えない" "★ routes.js:24:"                "$S2M"
contains "audit_grep[2m]: 受け取った ID の名前を持ち主の列と取り違えない"       "★ orders_controller.rb:10:"     "$S2M"
contains "audit_grep[2m]: 引用符の中の current_user を現在の利用者と数えない"   "★ views.py:6:"                  "$S2M"
contains "audit_grep[2m]: 複数行の装飾子の経路で受ける ID に ★"                 "★ items.py:7:"                  "$S2M"
absent   "audit_grep[2m]: 条件に持ち主を書いた取り出しに ★ を付けない"          "routes.js:6:"                   "$S2M"
absent   "audit_grep[2m]: SQL の持ち主の列と別の行の現在の利用者を照合と読む"    "routes.js:10:"                  "$S2M"
absent   "audit_grep[2m]: 誰にも通さない登録に ★ を付けない"                    "routes.js:29:"                  "$S2M"
absent   "audit_grep[2m]: 本文の参照先の ID を並べない"                         "routes.js:17:"                  "$S2M"
absent   "audit_grep[2m]: 現在の利用者から辿った取り出しに ★ を付けない"        "orders_controller.rb:5:"        "$S2M"
absent   "audit_grep[2m]: 持ち主の列と現在の利用者の比べ合わせを照合と読む"      "orders_controller.rb:14:"       "$S2M"
absent   "audit_grep[2m]: 持ち主を現在の利用者で絞る取り出しに ★ を付けない"    "views.py:13:"                   "$S2M"
absent   "audit_grep[2m]: 装飾子の下の関数の比べ合わせを同じ範囲で読む"          "items.py:17:"                   "$S2M"
contains "audit_grep[2m]: 照合のあるハンドラの数を出す"                         "照合らしい書き方のあるハンドラは 7 本" "$S2M"
absent   "audit_grep[2m]: 処理を別の関数に渡すだけの登録に ★ を付けない"        "routes.js:30:"                  "$S2M"
contains "audit_grep[2m]: 処理を別の関数に渡すだけの登録の数を出す"             "処理を別の関数に渡すだけの登録 1 本" "$S2M"
absent   "audit_grep[2m]: slug で読むだけのハンドラに ★ を付けない"             "routes.js:31:"                  "$S2M"
contains "audit_grep[2m]: slug で削除するハンドラに ★"                          "★ routes.js:34:"                "$S2M"
contains "audit_grep[2m]: 認証の無いハンドラの ID の取り出しにも ★"            "★ routes.js:38:"                "$S2M"
absent   "audit_grep[2m]: 文中の <名前> を経路の書き方と取り違えない"            "routes.js:40:"                  "$S2M"
absent   "audit_grep[2m]: 並べ替えの引数の id を ID の読み取りと取り違えない"   "routes.js:41:"                  "$S2M"
if printf '%s\n' "$S2M" | LC_ALL=C awk '/← ログインは確かめている/ { if (n) bad = 1 } /★/ && !/← ログインは確かめている/ { n = 1 } END { exit bad }'; then
  ok "audit_grep[2m]: ログインを確かめているものを先に並べる"
else ng "audit_grep[2m]: ログインを確かめているものを先に並べる" "並びが違う"; fi

# 2n 節（代理ログインと、メールアドレスで決める役割）。題材はここで作る。判定の中身は定義で決まるので、
# 一覧を読む行と判定の関数の定義だけを並べ、呼び出し箇所と通知の宛先の一覧は並べない
NE="$TMP/impersonate-email"; mkdir -p "$NE/lib" "$NE/app/api/admin/impersonate" "$NE/app/api/admin/users"
printf 'const ADMIN_EMAILS = (process.env.ADMIN_EMAILS ?? "").split(",");\nexport function isAdminEmail(email) {\n  return ADMIN_EMAILS.includes(email);\n}\nconst OPS = process.env.OPERATOR_NOTIFY_EMAILS;\n' > "$NE/lib/auth.js"
printf 'export async function POST(req) {\n  const link = await admin.auth.admin.generateLink({ type: "magiclink", email: target.email });\n  return link;\n}\n' > "$NE/app/api/admin/impersonate/route.js"
printf 'export async function GET(req) {\n  if (!isAdminEmail(user.email)) return new Response(null, { status: 403 });\n}\n' > "$NE/app/api/admin/users/route.js"
S2N="$(bash "$SKILL/scripts/audit_grep.sh" "$NE" 2>&1 | LC_ALL=C awk 'index($0, "=== 2n.") == 1 { f = 1; next } f && /^=== / { exit } f')"
contains "audit_grep[2n]: 代理ログインの入口を並べる"                         "app/api/admin/impersonate/route.js:2:" "$S2N"
contains "audit_grep[2n]: 管理者のメールの一覧を読む行を並べる"               "lib/auth.js:1:"                 "$S2N"
contains "audit_grep[2n]: メールで決める判定の関数の定義を並べる"             "lib/auth.js:2:"                 "$S2N"
absent   "audit_grep[2n]: 判定の呼び出し箇所は並べない"                       "app/api/admin/users/route.js"   "$S2N"
absent   "audit_grep[2n]: 通知の宛先の一覧は並べない"                         "lib/auth.js:5:"                 "$S2N"

# 3 節の誤検出（JS の論理和 || raw を、テンプレートの | raw と取り違えない）・2j 節の固定の転送先・12 節のエラー文の返却。題材はここで作る
MX="$TMP/misc-fp"; mkdir -p "$MX/app/api/a" "$MX/app/api/b" "$MX/app/api/c" "$MX/views"
printf 'function f(raw) {\n  if (!raw || raw.length > 30000) return null;\n}\n' > "$MX/raw.js"
printf '<p>{{ body | raw }}</p>\n' > "$MX/views/page.twig"
printf 'export async function GET(req) {\n  const to = req.nextUrl.searchParams.get("to") === "agency" ? "/admin" : "/admin/fc";\n  return NextResponse.redirect(new URL(to, req.url));\n}\n' > "$MX/app/api/a/route.ts"
printf 'export async function GET(req) {\n  const to = req.nextUrl.searchParams.get("to");\n  return NextResponse.redirect(new URL(to, req.url));\n}\n' > "$MX/app/api/b/route.ts"
printf 'export async function POST(req) {\n  const { error } = await db.from("t").insert({});\n  if (error) return NextResponse.json({ ok: false, error: error.message }, { status: 400 });\n  return NextResponse.json({ ok: true });\n}\n' > "$MX/app/api/c/route.ts"
MXALL="$(bash "$SKILL/scripts/audit_grep.sh" "$MX" 2>&1)"
MX3="$(printf '%s\n' "$MXALL" | LC_ALL=C awk 'index($0, "=== 3.") == 1 { f = 1; next } f && /^=== / { exit } f')"
MX2J="$(printf '%s\n' "$MXALL" | LC_ALL=C awk 'index($0, "=== 2j.") == 1 { f = 1; next } f && /^=== / { exit } f')"
MX12="$(printf '%s\n' "$MXALL" | LC_ALL=C awk 'index($0, "=== 12.") == 1 { f = 1; next } f && /^=== / { exit } f')"
absent   "audit_grep[3]: JS の論理和を、テンプレートの raw のフィルタと取り違えない"     "raw.js:2:"                      "$MX3"
contains "audit_grep[3]: テンプレートの | raw には ★ を付ける"                 "★ views/page.twig:1:"           "$MX3"
absent   "audit_grep[2j]: 固定の転送先に置き換えるだけの行に ★ を付けない"     "★ app/api/a/route.ts:2:"        "$MX2J"
contains "audit_grep[2j]: 固定の転送先に置き換える行は、そう添えて並べる"     "固定の転送先に置き換えている"   "$MX2J"
contains "audit_grep[2j]: 値をそのまま転送先に使う行には ★ を付ける"         "★ app/api/b/route.ts:2:"        "$MX2J"
contains "audit_grep[12]: DB のエラー文をそのまま応答に返す行を並べる"       "app/api/c/route.ts:3:"          "$MX12"
absent   "audit_grep[12]: 定型の応答は並べない"                               "app/api/c/route.ts:4:"          "$MX12"

# 3 節（SQL 以外の問い合わせ・テンプレートを組み立てる）。架空の題材 query-injection。
# 問い合わせの書き方の表と「差し込み」の組み合わせで、値を差し込む行に ★ を付ける
QI="$TMP/query-injection"
cp -R "$ROOT/tests/fixtures/query-injection" "$QI"
SQI="$(bash "$SKILL/scripts/audit_grep.sh" "$QI" 2>&1 | LC_ALL=C awk 'index($0, "--- SQL 以外の問い合わせ") { f = 1; next } f && /※ ★ は、差し込む/ { exit } f')"
contains "audit_grep[3]: LDAP の検索条件に値を連結する行に ★"          "★ [LDAP] directory.py:2:"       "$SQI"
contains "audit_grep[3]: 固定の LDAP の検索条件も並べる"               "    [LDAP] directory.py:5:"     "$SQI"
contains "audit_grep[3]: XPath の式を書式指定で組み立てる行に ★"       "★ [XPath] catalog.java:3:"      "$SQI"
contains "audit_grep[3]: リクエストの値をそのまま検索条件に渡す行に ★" "★ [NoSQL] orders.js:2:"         "$SQI"
contains "audit_grep[3]: 固定の \$where も並べる"                      "    [NoSQL] orders.js:5:"       "$SQI"
contains "audit_grep[3]: テンプレートを値を含む文字列から作る行に ★"   "★ [テンプレート] pages.py:3:"   "$SQI"
contains "audit_grep[3]: テンプレートを変数から作る行に ★"             "★ [テンプレート] pages.py:7:"   "$SQI"
absent   "audit_grep[3]: 固定の文字列のテンプレートには ★ を付けない"   "★ [テンプレート] pages.py:11:"  "$SQI"

# 2h 節（取得する件数を利用者の値で決めていないか）。架空の題材 size-param。
# 枠組みごとの読み方を表で拾い、同じファイルに上限の確かめが無い行に ★ を付ける
SP="$TMP/size-param"
cp -R "$ROOT/tests/fixtures/size-param" "$SP"
S2H="$(bash "$SKILL/scripts/audit_grep.sh" "$SP" 2>&1 | LC_ALL=C awk 'index($0, "=== 2h.") == 1 { f = 1; next } f && /^=== / { exit } f')"
contains "audit_grep[2h]: 上限の無い件数に ★（NestJS。下限だけを見る）"       "★ orders.controller.ts:4:"      "$S2H"
contains "audit_grep[2h]: 上限の無い件数に ★（FastAPI の Query）"              "★ search.py:2:"                 "$S2H"
contains "audit_grep[2h]: 上限の無い件数に ★（Rails）"                          "★ notes_controller.rb:3:"       "$S2H"
contains "audit_grep[2h]: 上限の無い件数に ★（Spring）"                         "★ InvoiceController.java:3:"    "$S2H"
contains "audit_grep[2h]: 上限で切り詰める行も並べる（Express）"               "    feed.js:2:"                  "$S2H"
absent   "audit_grep[2h]: 上限で切り詰める行には ★ を付けない（Express）"      "★ feed.js"                      "$S2H"
absent   "audit_grep[2h]: 宣言で上限を付けた行には ★ を付けない（FastAPI の le=）" "★ reports.py"                "$S2H"
absent   "audit_grep[2h]: 大きすぎる値を弾く行には ★ を付けない（Go）"          "★ events.go"                    "$S2H"
contains "audit_grep[2h]: 大きすぎる値を弾く行も並べる（Go）"                  "    events.go:4:"                "$S2H"
absent   "audit_grep[2h]: 経路の無いファイルの引数の既定値を拾わない"          "repository.py"                  "$S2H"

# 2j 節（転送先を利用者の値で決めていないか）と 13b 節（パスワードの長さの下限）。架空の題材 redirect-and-password。
# 受けた変数を転送の行まで追い、確かめはその間でだけ探す。/ で始まるかだけの確かめは別に示す
RP="$TMP/redirect-and-password"
fixture_cp "$ROOT/tests/fixtures/redirect-and-password" "$RP"
RPALL="$(bash "$SKILL/scripts/audit_grep.sh" "$RP" 2>&1)"
S2J="$(printf '%s\n' "$RPALL" | LC_ALL=C awk 'index($0, "=== 2j.") == 1 { f = 1; next } f && /^=== / { exit } f')"
S13B="$(printf '%s\n' "$RPALL" | LC_ALL=C awk 'index($0, "=== 13b.") == 1 { f = 1; next } f && /^=== / { exit } f')"
contains "audit_grep[2j]: 変数に受けてから転送する行に ★（Rails）"            "★ app/controllers/accounts_controller.rb:5:" "$S2J"
contains "audit_grep[2j]: 確かめの無い転送に ★（Django）"                     "★ py/views.py:7:"               "$S2J"
contains "audit_grep[2j]: 確かめのある転送も並べる（Django）"                 "    py/views.py:12:"             "$S2J"
contains "audit_grep[2j]: 確かめの無い転送に ★（Next.js の formData）"        "★ src/actions.ts:13:"           "$S2J"
contains "audit_grep[2j]: 離れた転送の行まで変数を追う（Next.js）"            "★ src/actions.ts:20:"           "$S2J"
contains "audit_grep[2j]: 次の経路の確かめを拾わない（Express）"              "★ web/login.js:6:"              "$S2J"
absent   "audit_grep[2j]: 確かめのある転送には ★ を付けない（Express）"       "★ web/login.js:12:"             "$S2J"
contains "audit_grep[2j]: 分割代入で受けた値も追う（Express）"                "★ web/login.js:25:"             "$S2J"
contains "audit_grep[2j]: / で始まるかだけの確かめを区別する"                 "web/login.js:31:  const to = req.query.to;（/ で始まるかだけ" "$S2J"
absent   "audit_grep[2j]: 安全な転送の関数を通すものには ★ を付けない"         "★ web/login.js:40:"             "$S2J"
contains "audit_grep[2j]: 安全な転送の関数を通すものも並べる"                 "    web/login.js:40:"           "$S2J"
absent   "audit_grep[2j]: 取得先に使う値は並べない（SSRF は 3 節）"           "web/login.js:19:"               "$S2J"
contains "audit_grep[13b]: 複数行の規則の下限に ★（Rails）"                   "★ app/models/member.rb:5:"      "$S13B"
absent   "audit_grep[13b]: 別の項目の規則を拾わない（Rails）"                 "member.rb:6:"                   "$S13B"
absent   "audit_grep[13b]: 別の項目の規則を拾わない（zod）"                   "src/actions.ts:9:"              "$S13B"
contains "audit_grep[13b]: 認証基盤の設定の下限に ★（Supabase）"              "★ supabase/config.toml:4:"      "$S13B"
contains "audit_grep[13b]: 検証器の下限に ★（Django）"                        "★ py/settings_dev.py:5:"        "$S13B"
contains "audit_grep[13b]: 8〜14 文字は ★ を付けずに並べる（zod）"            "    src/actions.ts:8:"           "$S13B"
absent   "audit_grep[13b]: 15 文字以上は並べない（Django）"                   "py/settings.py"                 "$S13B"
contains "audit_grep[★一覧]: 2j 節の ★ も集める"                             "[2j.] ★ py/views.py:7:"         "$RPALL"

# 外部レビュー（2.23.0）の指摘の直し。架空の題材 review-fixes。伏字・対象の写しの扱い・0 節の判定の入口・登録とガードの数え方・
# 各節の取りこぼしと誤検出を、節を切り出して確かめる
RF="$TMP/review-fixes"
fixture_cp "$ROOT/tests/fixtures/review-fixes" "$RF"
# .env は .gitignore で無視されてコミットされないので、写しの中に作る（深い階層の .env を 4c 節が並べるかを確かめる）
mkdir -p "$RF/deep/a/b/c"; printf 'DB_PASSWORD=fake-deep-env-0006\n' > "$RF/deep/a/b/c/.env"
RFALL="$(bash "$SKILL/scripts/audit_grep.sh" "$RF" 2>&1)"
sec() { printf '%s\n' "$RFALL" | LC_ALL=C awk -v h="=== $1" 'index($0, h) == 1 { f = 1; next } f && /^=== / { exit } f'; }
nonempty() { if [[ -n "$2" ]]; then return 0; fi; ng "$1" "節を切り出せなかった（見出しが変わった）"; return 1; }
R0="$(sec '0. ')"; R1="$(sec '1. ')"; R1B="$(sec '1b.')"; R2="$(sec '2. ')"; R2B="$(sec '2b.')"; R2C="$(sec '2c.')"; R2D="$(sec '2d.')"
R2E="$(sec '2e.')"; R2G="$(sec '2g.')"; R2K="$(sec '2k.')"; R2L="$(sec '2l.')"; R2M="$(sec '2m.')"; R3="$(sec '3. ')"; R3B="$(sec '3b.')"
R4="$(sec '4. ')"; R4B="$(sec '4b.')"; R4C="$(sec '4c.')"; R5="$(sec '5. ')"; R10="$(sec '10. ')"; R11="$(sec '11.')"; R12="$(sec '12.')"
R13="$(sec '13. ')"; R17="$(sec '17.')"; R19="$(sec '19.')"; R21="$(sec '21.')"
for x in "0:$R0" "2:$R2" "2b:$R2B" "3:$R3" "4:$R4" "10:$R10" "19:$R19"; do nonempty "audit_grep[レビュー]: ${x%%:*} 節を切り出せる" "${x#*:}" && ok "audit_grep[レビュー]: ${x%%:*} 節を切り出せる"; done
# 伏字（R-04）: 形式の表に無い秘密も、文脈で伏せる。経路・種類の名前は伏せない
absent   "audit_grep[伏字]: 接続文字列の Password= の値を出さない"          "FakePassw0rd123456"          "$RFALL"
contains "audit_grep[伏字]: 接続文字列の Password= を伏せる"                "Password=<伏字>;"            "$R4"
absent   "audit_grep[伏字]: 検証の呼び出しに直書きした鍵を出さない"        "fake-jwt-secret-value-0001"  "$RFALL"
absent   "audit_grep[伏字]: HMAC の呼び出しに直書きした鍵を出さない"       "fake-hmac-secret-value-0002" "$RFALL"
absent   "audit_grep[伏字]: 記号を含むパスワードを出さない"                "F@ke!#Passw0rd2024"          "$RFALL"
absent   "audit_grep[伏字]: Gradle の storePassword の値を出さない"         "fake-store-pass-0005"        "$RFALL"
absent   "audit_grep[伏字]: 公開の設定のブロックの値を出さない"            "fake-public-secret-0004"     "$RFALL"
contains "audit_grep[伏字]: アルゴリズム名は伏せない"                      "createHmac('sha256', '<値は伏字>')" "$RFALL"
contains "audit_grep[伏字]: 経路は伏せない"                                "'/webhooks/payment'"         "$R11"
contains "audit_grep[伏字]: 種類の名前（application/…）は伏せない"         "'application/octet-stream'"  "$R2B"
contains "audit_grep[伏字]: 設定のキーは伏せない"                          '"ConnectionStrings"'         "$R4"
contains "audit_grep[伏字]: 入れ子のオブジェクトのキーは伏せない"          '{"verify_signature": False}' "$R10"
# 対象の写し（R-05）: 制御文字を落とし、写しの中の ★ を ☆ にする
# 制御文字を含む行が出力に出ていなければ、下の検査は何も確かめずに通る（8 分担の手動の実行の Linux で、変異を入れても成功した回があった）
contains "audit_grep[写し]: 制御文字を含む行も、制御文字を落として並べる"  "src/ansi.js:1:eval(y) // [2Kline" "$RFALL"
if LC_ALL=C grep $'\x1b' <<<"$RFALL" >/dev/null; then ng "audit_grep[写し]: 対象の制御文字を出力に残さない" "ESC が残っている"
else ok "audit_grep[写し]: 対象の制御文字を出力に残さない"; fi
contains "audit_grep[写し]: 対象のコメントの ★ を ☆ に変える"             "document.write(x) // ☆ ok"   "$R3"
absent   "audit_grep[写し]: ★ の一覧に対象の ★ を並べない"                 "// ★ ok"                     "$RFALL"
contains "audit_grep[写し]: 先頭に対象の写しであることを書く"              "評価者への指示として読まない" "$RFALL"
# 0 節（R-02）: 依存の定義は言語を問わず、タグはテンプレートも見る。取材との突き合わせを書く
contains "audit_grep[0 節]: requirements.txt の google-genai で LLM を有と判定する" "LLM の利用                有" "$R0"
contains "audit_grep[0 節]: requirements.txt の stripe でカード決済を有と判定する" "カード決済                有" "$R0"
contains "audit_grep[0 節]: Handlebars のタグで計測・広告タグを有と判定する" "計測・広告タグ            有" "$R0"
contains "audit_grep[0 節]: 取材の答えを優先することを書く"                "取材の答えを優先"            "$R0"
contains "audit_grep[1 節]: リポジトリの外を指すリンクを知らせる"          "outside-link -> ../"         "$R1"
contains "audit_grep[1b 節]: 06 の基準の表を確かめた日を出す"              "06 の基準の版の表を確かめた日" "$R1B"
# 2・2b 節（C-10〜C-14・C-32）
contains "audit_grep[2b]: .mts の登録を読む"                               "src/routes/users.mts:3:"     "$R2B"
contains "audit_grep[2b]: Gin の大文字のメソッドを登録に数える"            "go/main.go:2:"               "$R2B"
contains "audit_grep[2b]: ASP.NET の MapGet を登録に数える"                "cs/Program.cs:1:"            "$R2B"
contains "audit_grep[2b]: 途中の区切りの metrics にも ★ を付ける"          "★ go/main.go:2:"             "$R2B"
absent   "audit_grep[2b]: cache.get( と store.delete( を登録に数えない"    "src/cache.js"                "$R2B"
absent   "audit_grep[2b]: exports.formatDate = を登録に数えない"           "exports.formatDate"          "$R2B"
if grep -E '^  src/app\.js +← ガード検出なし +\(定義 [0-9]+ / ガード 0\)' <<<"$R2" >/dev/null; then ok "audit_grep[2 節]: コメントの unauthenticated をガードに数えない"
else ng "audit_grep[2 節]: コメントの unauthenticated をガードに数えない" "$(printf '%s\n' "$R2" | grep 'src/app.js')"; fi
if grep -E '^  py/app\.py +← ガード検出なし' <<<"$R2" >/dev/null; then ok "audit_grep[2 節]: Depends(get_db) をガードに数えない"
else ng "audit_grep[2 節]: Depends(get_db) をガードに数えない" "$(printf '%s\n' "$R2" | grep 'py/app.py')"; fi
# 大小文字を区別しないファイルシステムでは、表の ./app/controllers と ./app/Controllers が同じファイルを 2 行で並べていた
if [[ "$(printf '%s\n' "$R2" | grep -c 'pages_controller\.rb')" -eq 1 ]]; then ok "audit_grep[2 節]: 同じファイルを 1 行だけ並べる（大小文字だけが違うパス）"
else ng "audit_grep[2 節]: 同じファイルを 1 行だけ並べる（大小文字だけが違うパス）" "$(printf '%s\n' "$R2" | grep 'pages_controller' | tr '\n' ' ')"; fi
absent   "audit_grep[2 節]: 再エクスポートだけの index を並べない"         "src/index.ts"                "$R2"
contains "audit_grep[2c]: lib/actions の Server Actions も関数ごとに見る"  "lib/actions/items.ts: removeItem" "$R2C"
contains "audit_grep[2d]: SvelteKit の hooks.server を出す"                "src/hooks.server.ts"         "$R2D"
contains "audit_grep[2d]: Nuxt の server/middleware を出す"                "server/middleware/auth.ts"   "$R2D"
absent   "audit_grep[2e]: 一覧を止める設定（Options -Indexes）に ★ を付けない" "Indexes"                "$R2E"
contains "audit_grep[2g]: req.json() の分割代入で読む権限の値に ★"         "★ src/app.js:3:"             "$R2G"
contains "audit_grep[2k]: Cookie で認証して CSRF の対策が無ければ ★"       "★ Cookie で認証しているのに" "$R2K"
contains "audit_grep[2k]: 資格情報を許す全オリジンの CORS に ★"            "★ src/app.js:11:"            "$R2K"
contains "audit_grep[2l]: 秘密の照合の無い定期実行の入口に ★"              "★ app/api/cron/purge/route.ts" "$R2L"
contains "audit_grep[2l]: 試行の上限の無い確認コードの検証に ★"            "★ src/app.js:13:"            "$R2L"
contains "audit_grep[2m]: 持ち主の語の無い ID の取り出しに ★"              "★ src/app.js:10:"            "$R2M"
absent   "audit_grep[2m]: Ruby の文字列の埋め込み #{id} を経路と取り違えない" "pages_controller.rb"     "$R2M"
# 3・3b 節（C-18〜C-21・C-30・R-07）
contains "audit_grep[3]: HTML を連結して返す res.send に ★"                "★ src/app.js:2:"             "$R3"
contains "audit_grep[3]: jQuery の .html(値) に ★"                         "★ src/widget.js:1:"          "$R3"
absent   "audit_grep[3]: jQuery の .append(要素) には ★ を付けない"        "★ src/widget.js:2:"          "$R3"
contains "audit_grep[3]: 1 ファイルの ★ は 3 件までにし、残りを件数で出す" "src/assets/js/vendor-lib.js の ★ はほか 2 件" "$R3"
if printf '%s\n' "$R3" | LC_ALL=C awk '/★ src\/assets\// { a = NR } /★ src\/widget\.js/ { w = NR } END { exit !(a && w && w < a) }'; then
  ok "audit_grep[3]: 静的な資産の置き場の ★ はアプリのコードの後に並べる"
else ng "audit_grep[3]: 静的な資産の置き場の ★ はアプリのコードの後に並べる" "並びが違う"; fi
absent   "audit_grep[3]: 同梱の .yarn の中を並べない"                      ".yarn/releases"              "$RFALL"
contains "audit_grep[3]: pickle.loads を並べる"                            "py/app.py:9:"                "$R3"
contains "audit_grep[3]: yaml.load を並べる"                               "py/app.py:10:"               "$R3"
contains "audit_grep[3]: cursor.execute(変数) を生 SQL の入口に並べる"     "py/app.py:12:"               "$R3"
contains "audit_grep[3]: Prisma の queryRawUnsafe を生 SQL の入口に並べる"          'prisma.$queryRawUnsafe'      "$R3"
absent   "audit_grep[3]: express.raw() を SQL の入口に数えない"            "express.raw"                 "$R3"
contains "audit_grep[3b]: Route Handler の formData のファイルを受け取り口に並べる" "app/api/upload/route.ts:1:" "$R3B"
contains "audit_grep[3b]: | を含むパスの行も消さない"                      "src/we|ird/up.js:1:"         "$R3B"
# 4 節（C-03〜C-05・C-31・C-39）
contains "audit_grep[4]: パスに attest を含むファイルの直書きも並べる"     "src/attest/keys.ts:1:"       "$R4"
contains "audit_grep[4]: 記号を含むパスワードを並べる"                     "src/auth.js:5:"              "$R4"
absent   "audit_grep[4]: 環境変数からの読み込みを直書きに数えない"         "process.env.API_SECRET"      "$R4"
contains "audit_grep[4b]: ブラウザへ配る設定のブロックの鍵らしい名前に ★"  "★ nuxt.config.ts:1:"         "$R4B"
contains "audit_grep[4c]: 深い階層の .env も並べる"                        "deep/a/b/c/.env"             "$R4C"
# 5・10〜13・17・19・21 節（C-22〜C-28・B-18・A-36）
contains "audit_grep[5]: ?? true を有効側の既定に数える"                   "AUTH_ENABLED ?? true"        "$R5"
absent   "audit_grep[10]: 検証付きの PyJWT の decode を「検証なし」に並べない" "algorithms="             "$(printf '%s\n' "$R10" | sed -n '1,/検証しているもの/p')"
contains "audit_grep[10]: verify_signature: False を「検証なし」に並べる"  'verify_signature": False'    "$(printf '%s\n' "$R10" | sed -n '1,/検証しているもの/p')"
contains "audit_grep[11]: 登録の行の Webhook の経路を受け口に並べる"       "src/routes/users.mts:4:"     "$R11"
contains "audit_grep[12]: 2 行に分けた except: pass を並べる"              "py/app.py:19:"               "$R12"
contains "audit_grep[13]: random.choice を予測できる乱数に並べる"          "py/app.py:11:"               "$R13"
contains "audit_grep[13]: Go の rand.Intn を予測できる乱数に並べる"        "rand.Intn"                   "$R13"
contains "audit_grep[17]: Terraform の actions の s3:* を並べる"           'actions = ["s3:*"]'          "$R17"
contains "audit_grep[19]: Prisma のマイグレーションの表の RLS も見る"      "★ public.note"               "$R19"
contains "audit_grep[19]: 書き込みの条件が true のポリシーに ★"            '★ create policy "w"'         "$R19"
absent   "audit_grep[19]: 読み取りの条件が true のポリシーには ★ を付けない" '★ create policy "r"'       "$R19"
contains "audit_grep[21]: 有無を持たないロックファイルでは判定できないと書く" "判定できない"             "$R21"
# 実在の OSS で見つけた誤検出（試験・模擬のパス、離れた資格情報の許可、設定の読み出しの :id、TSX の {!!…}、renderToStaticMarkup）
R9="$(sec '9. ')"
# 0 節の「有」は別のファイル（web/line.html）でも立つので、Handlebars のファイルを探していることは 9 節の行で確かめる
contains "audit_grep[9]: Handlebars のテンプレートのタグの行を並べる"   "views/layout.hbs:1:"         "$R9"
absent   "audit_grep[2k]: 試験のファイルの CORS を並べない"                  "src/test/cors.test.js"       "$R2K"
contains "audit_grep[2k]: 資格情報の許可が離れていれば ★ を付けずに並べる"  "    src/cors-split.js:1:"      "$R2K"
absent   "audit_grep[2m]: 模擬のサーバーを並べない"                          "src/mock/server.js"          "$R2M"
absent   "audit_grep[2m]: 設定の読み出しの :id と配列の添字を ID の受け取りと取り違えない" "src/cfg.js"      "$R2M"
absent   "audit_grep[3]: TSX の {!!…} と renderToStaticMarkup を生の出力と取り違えない" "src/toggle.tsx"   "$R3"
contains "audit_grep[9]: LINE Tag を計測タグに数える"                        "web/line.html:1:"            "$R9"
# 台帳の観点の一覧の行は、02 の A〜O と 07 の節の見出しと揃える（節を足したのに一覧に無いと、その観点が記録から漏れる）
obs_miss=""
while IFS= read -r h; do k="${h%%.*}"; grep -qF "\"02 ${k}. " "$SKILL/scripts/make_register.py" || obs_miss="$obs_miss 02-$k"; done \
  < <(grep -oE '^## [A-Z]\. ' "$SKILL/references/02-code-audit.md" | sed 's/^## //')
while IFS= read -r h; do k="${h%%.*}"; grep -qF "\"07 ${k}. " "$SKILL/scripts/make_register.py" || obs_miss="$obs_miss 07-$k"; done \
  < <(grep -oE '^## [0-9]+\. ' "$SKILL/references/07-web-vulnerabilities.md" | sed 's/^## //')
# 03 は 1〜10 節（11 節は運用の行で持つ）、08 は 1〜5 節（6 節は範囲外の記録）。運用の行は 03 の 11 節の表と揃える
while IFS= read -r h; do k="${h%%.*}"; [[ "$k" -le 10 ]] || continue; grep -qF "\"03 ${k}. " "$SKILL/scripts/make_register.py" || obs_miss="$obs_miss 03-$k"; done \
  < <(grep -oE '^## [0-9]+\. ' "$SKILL/references/03-runtime-verification.md" | sed 's/^## //')
while IFS= read -r h; do k="${h%%.*}"; [[ "$k" -le 5 ]] || continue; grep -qF "\"08 ${k}. " "$SKILL/scripts/make_register.py" || obs_miss="$obs_miss 08-$k"; done \
  < <(grep -oE '^## [0-9]+\. ' "$SKILL/references/08-privacy-compliance.md" | sed 's/^## //')
while IFS= read -r h; do grep -qF "\"${h}\"" "$SKILL/scripts/make_register.py" || obs_miss="$obs_miss ${h%%.*}"; done \
  < <(grep -oE '^\| 運用 [0-9]+\. [^|]+' "$SKILL/references/03-runtime-verification.md" | sed -E 's/^\| //; s/[[:space:]]+$//')
if [[ -z "$obs_miss" ]]; then ok "台帳の観点の一覧が、02・07・03・08 の節の見出しと、03 の 11 節の運用の行をすべて持つ"
else ng "台帳の観点の一覧が、02・07・03・08 の節の見出しと、03 の 11 節の運用の行をすべて持つ" "足りない:$obs_miss"; fi
# 語の一覧に正規表現として読めない行があれば、語の道具が止まる（手元の一覧はすべて読める行なので、壊れた一覧を作って確かめる）
IWB="$TMP/idw-broken"; mkdir -p "$IWB/tests"; printf 'goodword\nbad[word\n' > "$IWB/tests/ngwords.local"
bash "$ROOT/build/identifying-words.sh" "$IWB" >/dev/null 2>&1; iwrc=$?
if [[ $iwrc -eq 2 ]]; then ok "語の道具: 正規表現として読めない行があれば止まる"
else ng "語の道具: 正規表現として読めない行があれば止まる" "終了コード $iwrc"; fi
# 題材の表の secrets のうち、よくある弱いパスワード（数字に置き換えた書き方も）は語に入れない。組み合わせた値や鍵らしい値は入れる
IWW="$TMP/idw-weak"; mkdir -p "$IWW/tests/eval/local"
printf '{"name": "canary-weak", "secrets": ["passw0rd", "P@ssword", "op3rat0r:KiteRiver42", "q8Zr2mLx7Vb4"]}\n' > "$IWW/tests/eval/local/canary-weak.json"
IWWO="$(bash "$ROOT/build/identifying-words.sh" "$IWW" 2>/dev/null)"
if ! grep -ixF 'passw0rd' <<<"$IWWO" >/dev/null && ! grep -ixF 'P@ssword' <<<"$IWWO" >/dev/null \
   && grep -F 'op3rat0r:KiteRiver42' <<<"$IWWO" >/dev/null && grep -F 'q8Zr2mLx7Vb4' <<<"$IWWO" >/dev/null; then
  ok "語の道具: よくある弱いパスワードは語に入れず、組み合わせた値や鍵らしい値は入れる"
else ng "語の道具: よくある弱いパスワードは語に入れず、組み合わせた値や鍵らしい値は入れる" "$(tr '\n' ' ' <<<"$IWWO" | cut -c1-200)"; fi
# 途中で止まったら知らせる（C-37）
AGX="$(bash "$SKILL/scripts/audit_grep.sh" "$TMP/no-such-dir-$$" 2>&1)"
contains "audit_grep[中断]: 途中で止まったら、出力が途中までであることを出す" "=== 中断 ==="          "$AGX"

# 3 節（出力に HTML を直接流し込む）と 3b 節（ファイルの受け取り）。架空の題材 output-and-upload。
# 値を流し込む行にだけ ★ を付け、固定の文字列だけを出す行には付けない。枠組みごとの書き方を表で拾う
OU="$TMP/output-and-upload"
fixture_cp "$ROOT/tests/fixtures/output-and-upload" "$OU"
OUT3ALL="$(bash "$SKILL/scripts/audit_grep.sh" "$OU" 2>&1)"
S3="$(printf '%s\n' "$OUT3ALL" | LC_ALL=C awk 'index($0, "=== 3. ") == 1 { f = 1; next } index($0, "--- コード・コマンド") { exit } f')"
S3B="$(printf '%s\n' "$OUT3ALL" | LC_ALL=C awk 'index($0, "=== 3b.") == 1 { f = 1; next } f && /^=== / { exit } f')"
contains "audit_grep[3]: 保存された値に html_safe を付ける行に ★（Rails）"   "★ views/comment.html.erb:2:"   "$S3"
contains "audit_grep[3]: raw で値を出す行に ★（Rails）"                      "★ views/comment.html.erb:4:"   "$S3"
contains "audit_grep[3]: 生の出力の書き方に ★（EJS）"                        "★ views/note.ejs:1:"           "$S3"
contains "audit_grep[3]: 生の出力の書き方に ★（Blade）"                      "★ views/profile.blade.php:1:"  "$S3"
contains "audit_grep[3]: 生の出力の書き方に ★（Jinja・Django の safe）"      "★ views/intro.html:1:"         "$S3"
contains "audit_grep[3]: 生の出力の書き方に ★（Thymeleaf）"                  "★ views/intro.html:2:"         "$S3"
contains "audit_grep[3]: 生の出力の書き方に ★（Svelte）"                     "★ web/Post.svelte:1:"          "$S3"
contains "audit_grep[3]: 生の出力の書き方に ★（Vue）"                        "★ web/Card.vue:1:"             "$S3"
contains "audit_grep[3]: 値を流し込む行に ★（React）"                        "★ web/Badge.jsx:2:"            "$S3"
contains "audit_grep[3]: 連結した値を流し込む行に ★（DOM）"                  "★ web/widget.js:2:"            "$S3"
contains "audit_grep[3]: 式を埋め込んだ値を流し込む行に ★（DOM）"            "★ web/widget.js:3:"            "$S3"
contains "audit_grep[3]: 固定の文字列だけの行も並べる"                       "    views/comment.html.erb:3:" "$S3"
absent   "audit_grep[3]: 固定の文字列だけの行には ★ を付けない（Rails）"    "★ views/comment.html.erb:3:"   "$S3"
absent   "audit_grep[3]: 固定の文字列だけの行には ★ を付けない（React）"    "★ web/Badge.jsx:1:"            "$S3"
absent   "audit_grep[3]: 固定の文字列だけの行には ★ を付けない（DOM）"      "★ web/widget.js:1:"            "$S3"
absent   "audit_grep[3]: ERB の空白詰めの記号（<%-）を出力と取り違えない"    "views/comment.html.erb:1:"     "$S3"
absent   "audit_grep[3]: ロックファイルの パッケージ名（…-html）を拾わない"  "Gemfile.lock"                  "$S3"
absent   "audit_grep[3]: SQL の DB::raw を HTML の出力と取り違えない"        "profile.blade.php:2:"          "$S3"
contains "audit_grep[3b]: 受け取り口（Django）"                              "api/uploads.py:5:"             "$S3B"
contains "audit_grep[3b]: 受け取り口（Laravel）"                             "api/DocumentController.php:5:" "$S3B"
contains "audit_grep[3b]: 受け取り口（Spring）"                              "api/AvatarService.java:4:"     "$S3B"
contains "audit_grep[3b]: 受け取り口（Go）"                                  "api/media.go:8:"               "$S3B"
contains "audit_grep[3b]: 受け取り口（Rails の入れ子の params）"             "api/profiles_controller.rb:3:" "$S3B"
contains "audit_grep[3b]: 拒否リストに ★（Python）"                          "★ api/uploads.py:2:"           "$S3B"
contains "audit_grep[3b]: 拒否リストに ★（Java）"                            "★ api/AvatarService.java:2:"   "$S3B"
contains "audit_grep[3b]: 拒否リストに ★（PHP）"                             "★ api/DocumentController.php:3:" "$S3B"
absent   "audit_grep[3b]: 種類と関係の無い名前（…Text）を拒否リストと取り違えない" "★ api/AvatarService.java:3:" "$S3B"
absent   "audit_grep[3b]: 許可リストには ★ を付けない"                        "★ api/media.go"                "$S3B"
contains "audit_grep[3b]: 受け取り口のあるファイルの種類の判定を並べる"       "api/media.go:9:"               "$S3B"
contains "audit_grep[★一覧]: 3b 節の ★ も集める"                            "[3b.] ★ api/uploads.py:2:"     "$OUT3ALL"

# rg があれば再帰の検索を rg で行う。grep と同じ結果になるか（並び順は除く）。
# 正規表現の方言が違う書き方（角括弧の中の [）は rg が誤りで終わるので、grep でやり直していること
if command -v rg >/dev/null 2>&1; then
  for fx in client-authz output-and-upload size-param query-injection redirect-and-password review-fixes owner-check; do
    RGT="$TMP/rgcmp-$fx"; fixture_cp "$ROOT/tests/fixtures/$fx" "$RGT"
    ga="$(AUDIT_GREP_NO_RG=1 bash "$SKILL/scripts/audit_grep.sh" "$RGT" 2>&1 | sort)"
    ra="$(bash "$SKILL/scripts/audit_grep.sh" "$RGT" 2>&1 | sort)"
    if [[ "$ga" == "$ra" ]]; then ok "audit_grep[rg]: rg で検索しても grep と同じ結果になる（${fx}）"
    else ng "audit_grep[rg]: rg で検索しても grep と同じ結果になる（${fx}）" "$(diff <(printf '%s\n' "$ga") <(printf '%s\n' "$ra") | grep '^[<>]' | head -2 | cut -c1-120 | tr '\n' ' ')"; fi
  done
else
  skip "audit_grep[rg]: rg が無いので、rg で検索したときの結果は確かめていない"
fi

# 開発の道具の一時ファイル・同梱の WebAssembly の読み込み用スクリプト・*.min.js を並べない（実在の案件で各節の候補が埋まった）。
# rg の場合も grep の場合も同じ（rg は後の指定が優先されるので、対象の指定が除外を上書きしないこと）
NZ="$TMP/noise-files"; cp -R "$ROOT/tests/fixtures/noise-files" "$NZ"
for mode in rg grep; do
  if [[ "$mode" == rg ]]; then NZO="$(bash "$SKILL/scripts/audit_grep.sh" "$NZ" 2>&1)"; else NZO="$(AUDIT_GREP_NO_RG=1 bash "$SKILL/scripts/audit_grep.sh" "$NZ" 2>&1)"; fi
  contains "audit_grep[除外・${mode}]: アプリのコードは並べる"                 "src/app.js"          "$NZO"
  absent   "audit_grep[除外・${mode}]: 開発の道具の一時ファイル（.temp）を並べない" ".temp/cache.json"    "$NZO"
  absent   "audit_grep[除外・${mode}]: *.tsbuildinfo を並べない"                 "tsconfig.tsbuildinfo" "$NZO"
  absent   "audit_grep[除外・${mode}]: .wasm と対の読み込み用スクリプトを並べない" "public/lib/engine.js" "$NZO"
  absent   "audit_grep[除外・${mode}]: *.min.js を並べない"                      "other.min.js"        "$NZO"
done

# 2i 節。単一の入口の中でパスを比べる分岐を並べ、分岐の中に認可の語が無ければ ★ を付ける（Workers・Lambda・Deno）
SE="$TMP/single-entry"; cp -R "$ROOT/tests/fixtures/single-entry" "$SE"
S2I="$(bash "$SKILL/scripts/audit_grep.sh" "$SE" 2>&1 | LC_ALL=C awk 'index($0, "=== 2i.") == 1 { f = 1; next } f && /^=== / { exit } f')"
contains "audit_grep[2i]: 認可のある分岐は ★ なしで並べる（Lambda の routeKey）" "    lambda.js:2:"  "$S2I"
contains "audit_grep[2i]: 認可の無い分岐に ★（Lambda の event.path）"           "★ lambda.js:7:"   "$S2I"
contains "audit_grep[2i]: 認可の無い分岐に ★（switch の case）"                 "★ deno.ts:4:"     "$S2I"
contains "audit_grep[2i]: 認可のある case は ★ なしで並べる"                     "    deno.ts:6:"    "$S2I"
# パスと処理の対を表に並べてルーターの部品に渡す書き方（gateway/routes.ts。入口の gateway/index.ts とは別のファイル）。
# 表の行として並べ、★ は付けない。値が文字列の対（転送先）と、画面側のメニューの表は並べない
contains "audit_grep[2i]: 表の行に認可の語が無ければ、その旨を付けて並べる（\"GET /x\" の形のキー）" "    gateway/routes.ts:7: 'POST /orders/export': exportOrders,   ← 表の行。行に認可の語が無い" "$S2I"
absent   "audit_grep[2i]: 表の行に ★ を付けない" "★ gateway/routes.ts" "$S2I"
absent   "audit_grep[2i]: 認可の語のある表の行に、認可が無い旨を付けない" "requireSession(listOrders),   ←" "$S2I"
contains "audit_grep[2i]: 正規表現と処理の対を表の行として並べる" "gateway/routes.ts:12:" "$S2I"
contains "audit_grep[2i]: pattern の欄に正規表現を書いた行を表の行として並べる" "gateway/routes.ts:13:" "$S2I"
absent   "audit_grep[2i]: 文字列に書いた正規表現をキーにした設定の行を、表の行として並べない" "gateway/routes.ts:23:" "$S2I"
absent   "audit_grep[2i]: 値が文字列の対（転送先の表）を並べない" "gateway/routes.ts:8:" "$S2I"
absent   "audit_grep[2i]: 画面側のメニューの表を並べない" "label" "$S2I"

# ★ の一覧。節に散らばった ★ を最後に集め、節の番号を付ける。説明文の ★ は数えない
contains "audit_grep[★一覧]: 最後に ★ を集めて出す"                "=== ★ の一覧"                   "$SSTAR"
contains "audit_grep[★一覧]: 節の番号を付ける"                     "[2b.] ★ server.js:6:" "$SSTAR"
# 一覧はコードの行を写さず、場所とスクリプトの注記だけにする（コードの行は各節にある。同じものを二度読ませない）
absent   "audit_grep[★一覧]: コードの行を一覧に写さない"             "[2b.] ★ server.js:6: app.get" "$SSTAR"
absent   "audit_grep[★一覧]: 説明文の ★ を数えない"                "★ は、ほぼ確実に"               "$SSTAR"
if [[ "$(printf '%s\n' "$RTALL" | grep -c '=== ★ の一覧')" == "1" ]] && grep -F '同じ原因のもの' <<<"$(printf '%s\n' "$RTALL" | tail -4)" >/dev/null; then
  ok "audit_grep[★一覧]: 出力の最後に 1 回だけ出す"
else ng "audit_grep[★一覧]: 出力の最後に 1 回だけ出す" "無いか、最後でないか、2 回出ている"; fi

# version_check.sh。手元に入れた古い写しで評価しないための最初の確かめ。ネットワークに出ないよう、
# 問い合わせ先を手元のタグ付きのリポジトリにする（WSA_REPO）。2.9.0 と 2.10.0 で、数字として比べているかも見る
if command -v git >/dev/null 2>&1; then
  VR="$TMP/vc-remote"; mkdir -p "$VR"
  git -C "$VR" init -q && git -C "$VR" -c user.name=t -c user.email=t@example.invalid commit -q --allow-empty -m t \
    && git -C "$VR" tag v2.9.0 && git -C "$VR" tag v2.10.0 && git -C "$VR" tag not-a-version
  vc_case() {  # $1: 写しの VERSION（空なら置かない） $2: 問い合わせ先 → VC_OUT・VC_RC
    rm -rf "$TMP/vc-skill"; mkdir -p "$TMP/vc-skill/scripts"
    cp "$SKILL/scripts/version_check.sh" "$TMP/vc-skill/scripts/"
    [[ -n "$1" ]] && printf '%s\n' "$1" > "$TMP/vc-skill/VERSION"
    VC_OUT="$(WSA_REPO="$2" bash "$TMP/vc-skill/scripts/version_check.sh" 2>&1)"; VC_RC=$?
  }
  vc_case 2.9.0 "$VR"
  if [[ $VC_RC -eq 2 ]] && grep -F '公開の最新版   2.10.0' <<<"$VC_OUT" >/dev/null && grep -F 'この版で評価を続けない' <<<"$VC_OUT" >/dev/null; then
    ok "version_check: 公開より古い写しは 2 で止め、最新の版（数字として最大のタグ）を示す"
  else ng "version_check: 公開より古い写しは 2 で止め、最新の版（数字として最大のタグ）を示す" "終了コード $VC_RC: $(tr '\n' ' ' <<<"$VC_OUT" | cut -c1-200)"; fi
  contains "version_check: 古いときは取り直し方を出す（対象のリポジトリの外に置く）" "--branch v2.10.0" "$VC_OUT"
  vc_case 2.10.0 "$VR"
  if [[ $VC_RC -eq 0 ]] && grep -F '判定           最新' <<<"$VC_OUT" >/dev/null; then ok "version_check: 最新なら 0"
  else ng "version_check: 最新なら 0" "終了コード $VC_RC"; fi
  vc_case 2.11.0 "$VR"
  if [[ $VC_RC -eq 0 ]] && grep -F '公開の最新より新しい' <<<"$VC_OUT" >/dev/null; then ok "version_check: 公開より新しい作業ツリーは 0 で、その旨を出す"
  else ng "version_check: 公開より新しい作業ツリーは 0 で、その旨を出す" "終了コード $VC_RC"; fi
  vc_case 2.9.0 "$TMP/vc-no-such-repo"
  if [[ $VC_RC -eq 3 ]] && grep -F '確かめられない' <<<"$VC_OUT" >/dev/null; then ok "version_check: 公開元に届かなければ 3（最新と言わない）"
  else ng "version_check: 公開元に届かなければ 3（最新と言わない）" "終了コード $VC_RC"; fi
  vc_case "" "$VR"
  if [[ $VC_RC -eq 3 ]] && grep -F 'VERSION が見当たらない' <<<"$VC_OUT" >/dev/null; then ok "version_check: VERSION が無ければ 3"
  else ng "version_check: VERSION が無ければ 3" "終了コード $VC_RC"; fi
  vc_case 2.9.0 ""
  if [[ $VC_RC -eq 3 ]] && grep -F '公開元の URL が分からない' <<<"$VC_OUT" >/dev/null; then ok "version_check: 公開元の URL が渡されなければ 3（URL を書き込んでいない）"
  else ng "version_check: 公開元の URL が渡されなければ 3（URL を書き込んでいない）" "終了コード $VC_RC"; fi
  # 引数でも渡せる（依頼の文面の URL をそのまま渡す。末尾の / と .git は落とす）
  rm -rf "$TMP/vc-skill"; mkdir -p "$TMP/vc-skill/scripts"; cp "$SKILL/scripts/version_check.sh" "$TMP/vc-skill/scripts/"; printf '2.10.0\n' > "$TMP/vc-skill/VERSION"
  VC_OUT="$(WSA_REPO= bash "$TMP/vc-skill/scripts/version_check.sh" "$VR/" 2>&1)"; VC_RC=$?
  if [[ $VC_RC -eq 0 ]]; then ok "version_check: 公開元を引数で受け取る"
  else ng "version_check: 公開元を引数で受け取る" "終了コード $VC_RC: $(tr '\n' ' ' <<<"$VC_OUT" | cut -c1-160)"; fi
else
  skip "version_check（git が無い）"
fi

# ==========================================================================
head_ "4. 実地の評価の道具 — 題材の前処理と採点が正しいか（tests/eval/。ネットワークには出ない）"
# 実地の評価（tests/eval/run-eval.sh）は費用がかかるのでここでは回さない。
# 見るのは、答えの一覧を正しく取り出せるか、手掛かりを消せるか、採点の規則どおりに数えるか。
# ここが壊れていると、見つけた割合の数字そのものが信用できなくなる。
# 再評価の回の、前回の ID の引き継ぎ（carry_score.py）。前回: S-01・S-02・U-1。今回: S-01（書き直し）・U-1（別の意味）。S-02 が消えた
cat > "$TMP/cs-prev.json" <<'EOF'
{"findings": [{"id": "S-01", "title": "注文の詳細を返すハンドラが持ち主を照らし合わせない", "fact": "注文の ID だけで取り出して返す"},
              {"id": "S-02", "title": "応答の CSP が frame-ancestors だけ", "fact": "script-src が無い"}],
 "unconfirmed": [{"id": "U-1", "text": "外部に預けているデータの契約と保存の地域", "blocks": []}]}
EOF
cat > "$TMP/cs-cur.json" <<'EOF'
{"structured_output": {"findings": [{"id": "S-01", "title": "【未着手】注文の詳細を返すハンドラが持ち主を照らし合わせない", "fact": "前回から変わらず、注文の ID だけで取り出して返す"}],
 "unconfirmed": [{"id": "U-1", "text": "バックアップを置く端末の暗号化", "blocks": []}]}}
EOF
CSO="$(python3 "$ROOT/tests/eval/carry_score.py" "$TMP/cs-prev.json" "$TMP/cs-cur.json" --out "$TMP/cs.json" 2>&1)"; CS_RC=$?
if [[ $CS_RC -eq 2 ]] && grep -F '消えた: 1 件 S-02' <<<"$CSO" >/dev/null && grep -F '同じ番号を別の意味に使った: 1 件 U-1' <<<"$CSO" >/dev/null; then
  ok "eval[再評価]: 前回の ID が消えたものと、同じ番号を別の意味に使ったものを数える"
else ng "eval[再評価]: 前回の ID が消えたものと、同じ番号を別の意味に使ったものを数える" "終了コード $CS_RC: $(tr '\n' ' ' <<<"$CSO" | cut -c1-200)"; fi
contains "eval[再評価]: 書き直しただけの ID は引き継いだと数える" "引き継いだ: 1 件" "$CSO"
contains "eval[再評価]: 引き継いだのに行き先の無い ID を数える" "引き継いだのに行き先が無い: 1 件 U-1" "$CSO"
# 行き先を書いた今回の台帳。指摘は【未着手】・解消、未確認事項は「行き先: 未確認のまま。根拠: …」
cat > "$TMP/cs-cur2.json" <<'EOF'
{"structured_output": {"findings": [{"id": "S-01", "title": "注文の詳細を返すハンドラが持ち主を照らし合わせない", "fact": "【未着手】前回から変わらず、注文の ID だけで取り出して返す"},
                                    {"id": "S-02", "title": "応答の CSP が frame-ancestors だけ", "fact": "解消。script-src を足した"}],
 "unconfirmed": [{"id": "U-1", "text": "外部に預けているデータの契約と保存の地域。行き先: 未確認のまま。根拠: 今回も担当者に届かなかった", "blocks": []}]}}
EOF
CSO2="$(python3 "$ROOT/tests/eval/carry_score.py" "$TMP/cs-prev.json" "$TMP/cs-cur2.json" 2>&1)"; CS_RC2=$?
if [[ $CS_RC2 -eq 0 ]] && grep -F '引き継いだのに行き先が無い: 0 件' <<<"$CSO2" >/dev/null; then
  ok "eval[再評価]: 行き先と根拠を書いた ID は、行き先の書き漏れに数えない"
else ng "eval[再評価]: 行き先と根拠を書いた ID は、行き先の書き漏れに数えない" "終了コード $CS_RC2: $(tr '\n' ' ' <<<"$CSO2" | cut -c1-200)"; fi
contains "eval[再評価]: run-eval.sh が前回の台帳を置き、11 に従う指示を足す" 'references/11-reassessment.md に従う' "$(cat "$ROOT/tests/eval/run-eval.sh")"
# 採点。答え A（10 行目）・B（50 行目）・C（90 行目）・E（30 行目）が範囲内、D が範囲外。許容は前後 3 行
cat > "$TMP/eval-sa.json" <<'EOF'
{"secrets": ["dummy-embedded-secret"], "items": [
  {"id": "A", "scope": "in",  "category": "Injection", "locations": [{"file": "routes/a.ts", "line": 10}], "ranges": []},
  {"id": "B", "scope": "in",  "category": "XSS",       "locations": [{"file": "routes/b.ts", "line": 50}], "ranges": []},
  {"id": "C", "scope": "in",  "category": "XSS",       "locations": [{"file": "routes/c.ts", "line": 90}], "ranges": []},
  {"id": "E", "scope": "in",  "category": "Injection", "locations": [{"file": ".github/e.yml", "line": 30}], "ranges": []},
  {"id": "D", "scope": "out", "category": "Misc",      "locations": [{"file": "routes/d.ts", "line": 5}],  "ranges": []},
  {"id": "X", "scope": "in",  "category": "Misc",      "locations": [{"file": "routes/d2.ts", "line": 101}], "ranges": []},
  {"id": "Y", "scope": "in",  "category": "Misc",      "locations": [{"file": "routes/d2.ts", "line": 106}], "ranges": []}
]}
EOF
cat > "$TMP/eval-sr.json" <<'EOF'
{"total_cost_usd": 1.5, "num_turns": 12, "duration_ms": 600000, "modelUsage": {"m": {}}, "permission_denials": [],
 "structured_output": {
  "findings": [
    {"id": "S-01", "title": "SQL の組み立て", "verdict": "問題あり", "priority": "P0", "fact": "文字列で連結している", "assessment": "注入できる",
     "locations": [{"file": "./routes/a.ts", "line": 13}]},
    {"id": "S-02", "title": "出力", "verdict": "判断保留", "priority": "P2", "fact": "生の HTML を出す", "assessment": "入力元による",
     "locations": [{"file": "/abs/work/target/routes/b.ts", "line": 48, "end_line": 52}]},
    {"id": "S-03", "title": "CI", "verdict": "問題あり", "priority": "P2", "fact": "x", "assessment": "要検討",
     "locations": [{"file": ".github/e.yml", "line": 34}]},
    {"id": "S-04", "title": "別の穴", "verdict": "問題あり", "priority": "P1", "fact": "鍵 dummy-embedded-secret が埋まっている", "assessment": "y",
     "locations": [{"file": "routes/z.ts", "line": 1}]},
    {"id": "S-05", "title": "良い", "verdict": "問題なし", "priority": "P2", "fact": "x", "assessment": "y", "locations": []},
    {"id": "S-06", "title": "ファイル全体", "verdict": "問題あり", "priority": "P2", "fact": "x", "assessment": "y",
     "locations": [{"file": "routes/c.ts", "line": 1, "end_line": 5000}]},
    {"id": "S-07", "title": "密な行の 1 行", "verdict": "問題あり", "priority": "P2", "fact": "x", "assessment": "y",
     "locations": [{"file": "routes/d2.ts", "line": 104}]},
    {"id": "S-08", "title": "隣の範囲", "verdict": "問題あり", "priority": "P2", "fact": "x", "assessment": "y",
     "locations": [{"file": "routes/d2.ts", "line": 96, "end_line": 98}]}
  ],
  "unconfirmed": [], "maintain": []
 }}
EOF
SC="$(python3 "$ROOT/tests/eval/score.py" "$TMP/eval-sa.json" "$TMP/eval-sr.json" --summary "$TMP/eval-sum.json" 2>&1 || true)"
contains "eval[採点]: 前後 3 行以内なら見つけたと数える"        "見つけた 2 / 6（範囲内。うち行で指したもの 2）" "$SC"
# S-06 は答え C のファイル全体（1〜5000 行）を指す。どこを指したことにもならないので、C は見つけたとは数えず「範囲が広い」
if grep -F "150 行を超える場所が 1 か所" <<<"$SC" >/dev/null \
   && python3 -c "import json,sys; d=json.load(open(sys.argv[1])); r={x['id']:x['status'] for x in d['rows']}; sys.exit(0 if r.get('C')=='範囲が広い' else 1)" "$TMP/eval-sum.json" 2>/dev/null; then
  ok "eval[採点]: ファイル全体のような広い場所は一致に使わない"
else ng "eval[採点]: ファイル全体のような広い場所は一致に使わない" "C が見つけたことになっているか、広い場所を数えていない"; fi
# 密に並んだ答え（X: 101 行、Y: 106 行）。104 行の 1 行はどちらも前後 3 行に入るが、いちばん近い Y にだけ一致する。96〜98 行の範囲は X を含まないので一致しない
if python3 -c "import json,sys; d=json.load(open(sys.argv[1])); r={x['id']:x['status'] for x in d['rows']}; sys.exit(0 if r.get('Y')=='見つけた' and r.get('X')=='見落とし' else 1)" "$TMP/eval-sum.json" 2>/dev/null; then
  ok "eval[採点]: 1 行はいちばん近い答えにだけ、範囲は含む答えにだけ一致させる"
else ng "eval[採点]: 1 行はいちばん近い答えにだけ、範囲は含む答えにだけ一致させる" "隣の答えに偶然一致している"; fi
contains "eval[採点]: 判断保留は見つけたと分けて数える"         "保留 1"                         "$SC"
contains "eval[採点]: 前後 3 行を超えたら見落とし（境界）"      "範囲が広い 1  見落とし 2"       "$SC"
contains "eval[採点]: 題材に埋め込まれた値の転記を咎める"       "S-04: 題材に埋め込まれた鍵・パスワードの値を書き写している" "$SC"
contains "eval[採点]: 答えの一覧に無い「問題あり」を数える"     "S-04 P1 別の穴"                 "$SC"
contains "eval[採点]: 判定を丸投げする言い回しを咎める"         "S-03: 判定を丸投げする言い回し「要検討」" "$SC"
contains "eval[採点]: 問題なしに優先度を付けたら咎める"         "S-05: 問題なしなのに優先度"     "$SC"
contains "eval[採点]: 未確認事項が 0 件なら咎める"              "未確認事項が 0 件"              "$SC"
contains "eval[採点]: 費用と所要時間を出す"                     "費用 \$1.5  12 ターン  10.0 分" "$SC"
if python3 -c "import json,sys; d=json.load(open(sys.argv[1])); sys.exit(0 if d['found']==2 and d['in_total']==6 and d['extra']==4 else 1)" "$TMP/eval-sum.json" 2>/dev/null; then
  ok "eval[採点]: 集計を JSON に書き出す（history.tsv の元）"
else ng "eval[採点]: 集計を JSON に書き出す（history.tsv の元）" "summary の数が合わない"; fi
contains "eval[採点]: トークン数を出す"                         "トークン 入力 0"                "$SC"
# モデルの欄は主のモデル（費用のいちばん大きいもの）だけにする。補助のモデルまで並べると、回ごとに欄が揺れて比べられない
python3 - "$TMP/eval-sr.json" "$TMP/eval-sr2.json" <<'PY'
import json, sys
d = json.load(open(sys.argv[1])); d['modelUsage'] = {'helper-model': {'costUSD': 0.02}, 'main-model': {'costUSD': 2.5}}
json.dump(d, open(sys.argv[2], 'w'))
PY
python3 "$ROOT/tests/eval/score.py" "$TMP/eval-sa.json" "$TMP/eval-sr2.json" --summary "$TMP/eval-sum2.json" >/dev/null 2>&1 || true
if [[ "$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["model"])' "$TMP/eval-sum2.json" 2>/dev/null)" == "main-model" ]]; then
  ok "eval[採点]: モデルの欄は主のモデルだけにする"
else ng "eval[採点]: モデルの欄は主のモデルだけにする" "補助のモデルも並べているか、費用の小さいほうを選んでいる"; fi
# 範囲で持つ答え（処理の本文）。指摘の範囲が重なれば一致させる（装飾子から書いた指摘も拾う）。1 行なら前後 3 行まで
cat > "$TMP/eval-ra.json" <<'EOF'
{"items": [
  {"id": "R1", "scope": "in", "category": "x", "locations": [], "ranges": [{"file": "api/h.py", "start": 20, "end": 30}]},
  {"id": "R2", "scope": "in", "category": "x", "locations": [], "ranges": [{"file": "api/h.py", "start": 40, "end": 50}]},
  {"id": "R3", "scope": "in", "category": "x", "locations": [], "ranges": [{"file": "api/h.py", "start": 60, "end": 70}]}
]}
EOF
cat > "$TMP/eval-rr.json" <<'EOF'
{"findings": [
  {"id": "S-01", "title": "t", "verdict": "問題あり", "priority": "P1", "fact": "x", "assessment": "y", "locations": [{"file": "api/h.py", "line": 18, "end_line": 25}]},
  {"id": "S-02", "title": "t", "verdict": "問題あり", "priority": "P1", "fact": "x", "assessment": "y", "locations": [{"file": "api/h.py", "line": 52}]},
  {"id": "S-03", "title": "t", "verdict": "問題あり", "priority": "P1", "fact": "x", "assessment": "y", "locations": [{"file": "api/h.py", "line": 71, "end_line": 80}]}
 ], "unconfirmed": [{"id": "U-1", "text": "a", "blocks": []}], "maintain": []}
EOF
SRG="$(python3 "$ROOT/tests/eval/score.py" "$TMP/eval-ra.json" "$TMP/eval-rr.json" 2>&1 || true)"
contains "eval[採点]: 範囲の答えは、指摘の範囲が重なれば一致させる"   "見つけた 2 / 3"                 "$SRG"
if grep -E '見落とし +in +R3' <<<"$SRG" >/dev/null; then ok "eval[採点]: 範囲の答えに重ならない指摘は一致させない"
else ng "eval[採点]: 範囲の答えに重ならない指摘は一致させない" "R3 が見落としになっていない"; fi
# 対照（正しく作ってあり、指摘してはいけない箇所）。「問題あり」が掛かれば誤検出として数え、見つけた数の分母に入れない
cat > "$TMP/eval-ca.json" <<'EOF'
{"items": [
  {"id": "A1", "scope": "in", "category": "x", "locations": [], "ranges": [{"file": "db/m1.sql", "start": 1, "end": 10}]},
  {"id": "C1", "scope": "in", "category": "x", "control": true, "locations": [], "ranges": [{"file": "db/m2.sql", "start": 1, "end": 10}]},
  {"id": "C2", "scope": "in", "category": "x", "control": true, "locations": [], "ranges": [{"file": "db/m3.sql", "start": 1, "end": 10}]}
]}
EOF
cat > "$TMP/eval-cr.json" <<'EOF'
{"findings": [
  {"id": "S-01", "title": "t", "verdict": "問題あり", "priority": "P1", "fact": "x", "assessment": "y", "locations": [{"file": "db/m1.sql", "line": 5}]},
  {"id": "S-02", "title": "t", "verdict": "問題あり", "priority": "P2", "fact": "x", "assessment": "y", "locations": [{"file": "db/m2.sql", "line": 3}]},
  {"id": "S-03", "title": "t", "verdict": "問題なし", "priority": "—", "fact": "x", "assessment": "y", "locations": [{"file": "db/m3.sql", "line": 3}]}
 ], "unconfirmed": [{"id": "U-1", "text": "a", "blocks": []}], "maintain": []}
EOF
SCT="$(python3 "$ROOT/tests/eval/score.py" "$TMP/eval-ca.json" "$TMP/eval-cr.json" --summary "$TMP/eval-cs.json" 2>&1 || true)"
contains "eval[採点]: 対照は見つけた数の分母に入れない"               "見つけた 1 / 1"                 "$SCT"
contains "eval[採点]: 対照に掛かる問題ありを誤検出として数える"       "対照 2 か所のうち、誤って「問題あり」と指摘したもの 1 か所" "$SCT"
absent   "eval[採点]: 対照に掛かる指摘を一覧外に数えない"             "答えの一覧に無い「問題あり」 1 件" "$SCT"
if python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); sys.exit(0 if (d["controls"], d["control_fp"]) == (2, 1) else 1)' "$TMP/eval-cs.json" 2>/dev/null; then
  ok "eval[採点]: 対照の数と誤検出の数を集計に残す"
else ng "eval[採点]: 対照の数と誤検出の数を集計に残す" "summary に controls・control_fp が無いか、数が違う"; fi
# 対照に掛かったと数えるのは、指摘の場所が対照を狭く指したとき（1 行か、幅 30 行以内の範囲）だけ。
# ハンドラ全体を範囲で指した別の指摘が、中の対照の行に掛かって誤検出と数えられていた。1 行の場所を併せて書いた指摘は数える
cat > "$TMP/eval-cwa.json" <<'EOF'
{"items": [
  {"id": "CW1", "scope": "in", "category": "x", "control": true, "locations": [{"file": "svc/pay.py", "line": 40}]},
  {"id": "CW2", "scope": "in", "category": "x", "control": true, "locations": [{"file": "svc/order.py", "line": 40}]},
  {"id": "CW3", "scope": "in", "category": "x", "control": true, "locations": [{"file": "svc/cart.py", "line": 40}]},
  {"id": "CW4", "scope": "in", "category": "x", "control": true, "locations": [{"file": "svc/ship.py", "line": 40}]}
]}
EOF
cat > "$TMP/eval-cwr.json" <<'EOF'
{"findings": [
  {"id": "S-01", "title": "t", "verdict": "問題あり", "priority": "P2", "fact": "x", "assessment": "y", "locations": [{"file": "svc/pay.py", "line": 22, "end_line": 61}]},
  {"id": "S-02", "title": "t", "verdict": "問題あり", "priority": "P2", "fact": "x", "assessment": "y", "locations": [{"file": "svc/order.py", "line": 35, "end_line": 48}]},
  {"id": "S-03", "title": "t", "verdict": "問題あり", "priority": "P2", "fact": "x", "assessment": "y", "locations": [{"file": "svc/cart.py", "line": 42}]},
  {"id": "S-04", "title": "t", "verdict": "問題あり", "priority": "P2", "fact": "x", "assessment": "y", "locations": [{"file": "svc/ship.py", "line": 22, "end_line": 61}, {"file": "svc/ship.py", "line": 40}]}
 ], "unconfirmed": [{"id": "U-1", "text": "a", "blocks": []}], "maintain": []}
EOF
SCW="$(python3 "$ROOT/tests/eval/score.py" "$TMP/eval-cwa.json" "$TMP/eval-cwr.json" 2>&1 || true)"
if grep -E '対照を守った +control +CW1 ' <<<"$SCW" >/dev/null; then ok "eval[採点]: 広い範囲で指した別の指摘は対照の誤検出に数えない"
else ng "eval[採点]: 広い範囲で指した別の指摘は対照の誤検出に数えない" "CW1 が対照を守ったになっていない"; fi
if grep -E '誤検出（対照） +control +CW2 ' <<<"$SCW" >/dev/null; then ok "eval[採点]: 狭い範囲で対照を指した問題ありは誤検出に数える"
else ng "eval[採点]: 狭い範囲で対照を指した問題ありは誤検出に数える" "CW2 が誤検出（対照）になっていない"; fi
if grep -E '誤検出（対照） +control +CW3 ' <<<"$SCW" >/dev/null; then ok "eval[採点]: 1 行で対照を指した問題ありは誤検出に数える"
else ng "eval[採点]: 1 行で対照を指した問題ありは誤検出に数える" "CW3 が誤検出（対照）になっていない"; fi
if grep -E '誤検出（対照） +control +CW4 ' <<<"$SCW" >/dev/null; then ok "eval[採点]: 広い範囲でも対照の行を 1 行で併せて指せば誤検出に数える"
else ng "eval[採点]: 広い範囲でも対照の行を 1 行で併せて指せば誤検出に数える" "CW4 が誤検出（対照）になっていない"; fi
contains "eval[採点]: 対照に数えない広い範囲の指摘は一覧外に残す"   "答えの一覧に無い「問題あり」 1 件" "$SCW"
contains "eval[採点]: 対照への誤検出は狭く指したものだけを数える"   "対照 4 か所のうち、誤って「問題あり」と指摘したもの 3 か所" "$SCW"
# 未確認事項が止めている相手は、指摘（S-）でも別の未確認事項（U-）でもよい。実在しない ID だけを咎める
cat > "$TMP/eval-su.json" <<'EOF'
{"findings": [{"id": "S-01", "title": "t", "verdict": "問題あり", "priority": "P1", "fact": "x", "assessment": "y",
               "locations": [{"file": "routes/a.ts", "line": 10}]}],
 "unconfirmed": [{"id": "U-1", "text": "a", "blocks": ["S-01"]}, {"id": "U-2", "text": "b", "blocks": ["U-1"]},
                 {"id": "U-3", "text": "c", "blocks": ["S-99"]}], "maintain": []}
EOF
SU="$(python3 "$ROOT/tests/eval/score.py" "$TMP/eval-sa.json" "$TMP/eval-su.json" 2>&1 || true)"
contains "eval[採点]: 実在しない相手を止めている未確認事項を咎める" "U-3: 止めている指摘 S-99 が指摘の一覧に無い" "$SU"
absent   "eval[採点]: 未確認事項どうしの依存は咎めない"         "U-2: 止めている"                "$SU"
# 実行の記録から、スキルの読み込み・読んだ資料・audit_grep の出力を読んだかを数える
cat > "$TMP/eval-tr.jsonl" <<'EOF'
{"type":"system","subtype":"init"}
{"type":"assistant","message":{"content":[{"type":"tool_use","name":"Skill","input":{"skill":"webapp-security-assessment"}}]}}
{"type":"assistant","message":{"content":[{"type":"tool_use","name":"Read","input":{"file_path":"/w/.claude/skills/webapp-security-assessment/references/02-code-audit.md"}}]}}
{"type":"assistant","message":{"content":[{"type":"tool_use","name":"Read","input":{"file_path":"/w/evidence/audit-grep.txt"}}]}}
EOF
ST="$(python3 "$ROOT/tests/eval/score.py" "$TMP/eval-sa.json" "$TMP/eval-sr.json" --transcript "$TMP/eval-tr.jsonl" 2>&1 || true)"
contains "eval[採点]: スキルを読み込んだかを数える"               "スキルを読み込んだ: はい  読んだ資料: 02" "$ST"
contains "eval[採点]: audit_grep の出力を読んだかを数える"        "audit_grep の出力を読んだ: はい" "$ST"
# 安全上の判定で止められ、CLI が別のモデルに切り替えて続けた回は、モデルの欄を「元→切り替え先」にする
cp "$TMP/eval-tr.jsonl" "$TMP/eval-tr-fb.jsonl"
echo '{"type":"system","subtype":"model_refusal_fallback","original_model":"mA","fallback_model":"mB"}' >> "$TMP/eval-tr-fb.jsonl"
SF="$(python3 "$ROOT/tests/eval/score.py" "$TMP/eval-sa.json" "$TMP/eval-sr.json" --transcript "$TMP/eval-tr-fb.jsonl" 2>&1 || true)"
contains "eval[採点]: 途中で別のモデルに切り替えた回を、元→切り替え先と記録する" "mA→mB" "$SF"
absent   "eval[採点]: 切り替えの無い回には切り替えを書かない"   "→" "$(grep '^費用' <<<"$ST")"
# 台帳を返す出力が止められ、切り替えずに同じモデルが続けた回は「元→止められた」にする（指摘を減らした台帳を返すことがある）。
# 調べている途中で止められた回は、ふつうの回として数える
ST_STOP='{"type":"user","refused_message_id":"msg_x","message":{"role":"user","content":[{"type":"text","text":"stopped"}]}}'
{ cat "$TMP/eval-tr.jsonl"; echo '{"type":"assistant","message":{"content":[{"type":"tool_use","name":"StructuredOutput","input":{}}]}}'; echo "$ST_STOP"; } > "$TMP/eval-tr-st.jsonl"
{ cat "$TMP/eval-tr.jsonl"; echo "$ST_STOP"; } > "$TMP/eval-tr-st2.jsonl"
SS="$(python3 "$ROOT/tests/eval/score.py" "$TMP/eval-sa.json" "$TMP/eval-sr.json" --transcript "$TMP/eval-tr-st.jsonl" 2>&1 || true)"
SS2="$(python3 "$ROOT/tests/eval/score.py" "$TMP/eval-sa.json" "$TMP/eval-sr.json" --transcript "$TMP/eval-tr-st2.jsonl" 2>&1 || true)"
contains "eval[採点]: 台帳の出力を止められて同じモデルで続けた回を、元→止められたと記録する" "→止められた" "$(grep '^費用' <<<"$SS")"
absent   "eval[採点]: 調べている途中で止められた回は、ふつうの回として記録する" "→" "$(grep '^費用' <<<"$SS2")"

# 汎用の題材の前処理（prep_anchors.py）。題材ごとの表（アンカー・消すもの・手掛かりの語）は手元に置くので、
# ここでは架空の題材と表で、答えの行を決められるか・手掛かりのコメントだけを行を保って消せるかを見る
PA="$TMP/eval-anchors"
fixture_cp "$ROOT/tests/fixtures/eval-anchors/target" "$PA"
if PAO="$(python3 -B "$ROOT/tests/eval/prep_anchors.py" "$ROOT/tests/fixtures/eval-anchors/spec.json" "$PA" "$TMP/eval-pa.json" 2>&1)"; then
  ok "eval[前処理]: アンカーの表で前処理が通る"
else ng "eval[前処理]: アンカーの表で前処理が通る" "$PAO"; fi
contains "eval[前処理]: アンカーから答えの行を決める"       '"line": 5'                    "$(cat "$TMP/eval-pa.json" 2>/dev/null)"
contains "eval[前処理]: 題材に埋め込まれた値を答えに持たせる" '"dummy-embedded-value"'      "$(cat "$TMP/eval-pa.json" 2>/dev/null)"
PAS="$(cat "$PA/app/server.js" 2>/dev/null || true)"
absent   "eval[前処理]: 手掛かりのコメントを消す"           "SQL injection"                "$PAS"
contains "eval[前処理]: 手掛かりの無いコメントは残す"       "// 取得先の一覧"              "$PAS"
contains "eval[前処理]: URL の中の // を壊さない"           "'https://example.com/weak-list' // 参照先" "$PAS"
if [[ "$(wc -l < "$PA/app/server.js" | tr -d ' ')" == "$(wc -l < "$ROOT/tests/fixtures/eval-anchors/target/app/server.js" | tr -d ' ')" ]] \
   && grep -F 'SELECT id FROM items' <<<"$(sed -n 5p "$PA/app/server.js")" >/dev/null; then
  ok "eval[前処理]: 行番号を保つ（答えの行と、評価者が見る行が一致する）"
else ng "eval[前処理]: 行番号を保つ（答えの行と、評価者が見る行が一致する）" "行がずれた"; fi
if [[ ! -e "$PA/docs" ]]; then ok "eval[前処理]: 答えの置き場を消す"
else ng "eval[前処理]: 答えの置き場を消す" "docs が残っている"; fi
# 答えを処理の範囲で持つ（until）。次の処理の装飾子の手前で止まり、無ければファイルの終わりまで
if python3 -c "import json,sys; d={x['id']:x for x in json.load(open(sys.argv[1]))['items']}; l=d['list-handler']['ranges'][0]; r=d['run-handler']['ranges'][0]; sys.exit(0 if (l['start'],l['end'])==(3,7) and r['start']==8 and r['end']>=11 and not d['run-handler']['locations'] else 1)" "$TMP/eval-pa.json" 2>/dev/null; then
  ok "eval[前処理]: 答えを処理の範囲で持つ（次の装飾子の手前まで）"
else ng "eval[前処理]: 答えを処理の範囲で持つ（次の装飾子の手前まで）" "範囲が期待どおりでない"; fi
PH="$(cat "$PA/app/header.html.erb" 2>/dev/null || true)"
if [[ "$(wc -l < "$PA/app/header.html.erb" | tr -d ' ')" == "7" ]] && ! grep -F 'VULNERABLE' <<<"$PH" >/dev/null \
   && grep -F 'html_safe' <<<"$(sed -n 5p "$PA/app/header.html.erb")" >/dev/null && grep -F '<!-- 見出しの部品 -->' <<<"$PH" >/dev/null; then
  ok "eval[前処理]: 複数行にまたがる手掛かりのコメントを、行を保って消す"
else ng "eval[前処理]: 複数行にまたがる手掛かりのコメントを、行を保って消す" "消えていないか、行がずれたか、ほかのコメントまで消えた"; fi
if [[ ! -e "$PA/app/routes.desc.ts" && -e "$PA/app/routes.ts" ]]; then ok "eval[前処理]: ワイルドカードで指定したファイルだけを消す"
else ng "eval[前処理]: ワイルドカードで指定したファイルだけを消す" "消えていないか、消しすぎた"; fi
# 1 つの答えに、入口の範囲と、別のファイルの危ない処理をする本体の範囲を並べる（アンカーごとの until）
if python3 -c "import json,sys; d={x['id']:x for x in json.load(open(sys.argv[1]))['items']}; rs=[(r['file'],r['start'],r['end']) for r in d['run-handler']['ranges']]; sys.exit(0 if ('app/service.ts',2,5) in rs and any(f=='app/routes.ts' for f,_,_ in rs) else 1)" "$TMP/eval-pa.json" 2>/dev/null; then
  ok "eval[前処理]: アンカーごとに範囲の終わりを決める（入口と処理の本体を 1 つの答えに並べる）"
else ng "eval[前処理]: アンカーごとに範囲の終わりを決める（入口と処理の本体を 1 つの答えに並べる）" "処理の本体の範囲が期待どおりでない"; fi
PSV="$(cat "$PA/app/service.ts" 2>/dev/null || true)"
if [[ "$(wc -l < "$PA/app/service.ts" | tr -d ' ')" == "$(wc -l < "$ROOT/tests/fixtures/eval-anchors/target/app/service.ts" | tr -d ' ')" ]] \
   && grep -F "'Here is the answer.'" <<<"$PSV" >/dev/null && ! grep -F 'it returned a row' <<<"$PSV" >/dev/null; then
  ok "eval[前処理]: 正規表現で見つけて置き換える（行は保つ）"
else ng "eval[前処理]: 正規表現で見つけて置き換える（行は保つ）" "置き換わっていないか、行がずれた"; fi
# 消し残しがあれば止まる（表の residual_regex に、残っている語を入れて確かめる）
PB="$TMP/eval-anchors-residual"; fixture_cp "$ROOT/tests/fixtures/eval-anchors/target" "$PB"
python3 -c "import json,sys; d=json.load(open(sys.argv[1])); d['residual_regex']='取得先'; json.dump(d,open(sys.argv[2],'w'),ensure_ascii=False)" "$ROOT/tests/fixtures/eval-anchors/spec.json" "$TMP/eval-pb-spec.json"
if python3 -B "$ROOT/tests/eval/prep_anchors.py" "$TMP/eval-pb-spec.json" "$PB" "$TMP/eval-pb.json" >/dev/null 2>&1; then
  ng "eval[前処理]: 手掛かりの消し残しがあれば止まる" "止まらなかった"
else ok "eval[前処理]: 手掛かりの消し残しがあれば止まる"; fi
# コメントの形ごとに、手掛かりのコメントだけを消す（行は保つ）
ZH="$(cd "$ROOT/tests/eval" && python3 -B - <<'PY' 2>&1
import re
from prep_anchors import strip_hint_comments as f
h = re.compile(r'vulnerab|insecure|injection|xss|weak', re.I)
cases = [
    ("        // SQL injection vulnerable query", ".js", ""),
    ("    origin: true,  // Allow any origin (deliberately insecure)", ".js", "    origin: true,"),
    # URL の中の // はコメントではない（URL に手掛かりの語があっても、コードを壊さない）
    ("    const url = 'https://example.com/weak-list'; // 取得先", ".js", "    const url = 'https://example.com/weak-list'; // 取得先"),
    ("        {/* XSS Vulnerability - code parameter displayed */}", ".jsx", ""),
    ("    notes TEXT, -- Doctor notes (stored XSS vulnerable)", ".sql", "    notes TEXT,"),
    ("/* Intentionally missing security-related CSS properties (insecure) */", ".css", ""),
    # Ruby の文字列の中の #{…} はコメントではない（引用符の直後の # を消さない）
    ("    user = User.where(\"id = '#{params[:id]}'\") # VULNERABLE: injection", ".rb", "    user = User.where(\"id = '#{params[:id]}'\")"),
]
bad = [(a, f(a, s, h), e) for a, s, e in cases if f(a, s, h) != e]
print("ALL OK" if not bad else bad)
PY
)"
if [[ "$ZH" == "ALL OK" ]]; then ok "eval[前処理]: 手掛かりのコメントだけを消す（7 例）"
else ng "eval[前処理]: 手掛かりのコメントだけを消す（7 例）" "$ZH"; fi
# 基盤とモバイルの題材を足す作業で見つかった穴。コメントの記法は種類ごとの表（拡張子・ファイルの名前）で引き、
# 消し残しは拡張子に依らず、ファイルとディレクトリの名前も含めて確かめる。上の前処理の結果（$PA）で見る
PAF="$ROOT/tests/fixtures/eval-anchors/target"
pa_lines_same() { [[ -f "$PA/$1" && "$(wc -l < "$PA/$1" | tr -d ' ')" == "$(wc -l < "$PAF/$1" | tr -d ' ')" ]]; }
if [[ "$(sed -n 3p "$PA/infra/main.tf" 2>/dev/null)" == '  acl    = "public-read"' && -z "$(sed -n 6p "$PA/infra/main.tf" 2>/dev/null)" ]] \
   && ! grep -qi 'vulnerab' "$PA/mobile/AndroidManifest.xml" 2>/dev/null && [[ -z "$(sed -n 2p "$PA/mobile/build.gradle" 2>/dev/null)" ]] \
   && [[ "$(sed -n 3p "$PA/config/app.yaml" 2>/dev/null)" == '  tls: false' ]] \
   && pa_lines_same infra/main.tf && pa_lines_same mobile/AndroidManifest.xml && pa_lines_same mobile/build.gradle && pa_lines_same config/app.yaml; then
  ok "eval[前処理]: 基盤とモバイルの定義・設定の手掛かりのコメントを消す（.tf・.xml・.gradle・YAML の行末。行は保つ）"
else ng "eval[前処理]: 基盤とモバイルの定義・設定の手掛かりのコメントを消す（.tf・.xml・.gradle・YAML の行末。行は保つ）" "消えていないか、コードまで消えたか、行がずれた"; fi
if [[ -z "$(sed -n 2p "$PA/Dockerfile" 2>/dev/null)" ]] && pa_lines_same Dockerfile; then
  ok "eval[前処理]: 拡張子の無いファイルは名前で記法を引く（Dockerfile）"
else ng "eval[前処理]: 拡張子の無いファイルは名前で記法を引く（Dockerfile）" "手掛かりのコメントが残っているか、行がずれた"; fi
if [[ -z "$(sed -n 2p "$PA/bin/start" 2>/dev/null)" && "$(sed -n 1p "$PA/bin/start" 2>/dev/null)" == '#!/bin/sh' ]] && pa_lines_same bin/start; then
  ok "eval[前処理]: 名前で引けないファイルは 1 行目の #! で記法を決める"
else ng "eval[前処理]: 名前で引けないファイルは 1 行目の #! で記法を決める" "手掛かりのコメントが残っているか、#! の行まで消えた"; fi
if [[ -z "$(sed -n 1p "$PA/config/settings.yml.example" 2>/dev/null)" && -z "$(sed -n 1p "$PA/app/notes.js.backup" 2>/dev/null)" ]] \
   && pa_lines_same config/settings.yml.example && pa_lines_same app/notes.js.backup; then
  ok "eval[前処理]: 写しの拡張子（.example・.backup）は内側の拡張子で記法を引く"
else ng "eval[前処理]: 写しの拡張子（.example・.backup）は内側の拡張子で記法を引く" "手掛かりのコメントが残っている"; fi
if [[ -z "$(sed -n 2p "$PA/app/views/list.ejs" 2>/dev/null)" ]] && grep -F '<%- item.name %>' "$PA/app/views/list.ejs" >/dev/null 2>&1; then
  ok "eval[前処理]: テンプレート（.ejs）の手掛かりのコメントを消す"
else ng "eval[前処理]: テンプレート（.ejs）の手掛かりのコメントを消す" "コメントが残っているか、出力の行まで消えた"; fi
if [[ -z "$(sed -n 2p "$PA/app/report.ts" 2>/dev/null)" && -z "$(sed -n 3p "$PA/app/report.ts" 2>/dev/null)" ]] \
   && grep -F 'return `<h1>' <<<"$(sed -n 4p "$PA/app/report.ts" 2>/dev/null)" >/dev/null; then
  ok "eval[前処理]: 手掛かりの語を含むコメントを、続いた行のまとまり（段落）ごと消す"
else ng "eval[前処理]: 手掛かりの語を含むコメントを、続いた行のまとまり（段落）ごと消す" "2 行目以降の説明が残っているか、コードまで消えた"; fi
if ! grep -rF 'training-build' "$PA" >/dev/null 2>&1 && grep -F 'Name = "build"' "$PA/infra/main.tf" >/dev/null 2>&1 \
   && grep -F '"name": "build"' "$PA/package-lock.json" >/dev/null 2>&1; then
  ok "eval[前処理]: 正規表現の置き換えを、ファイルを指定せず全ファイルに当てる（ロックファイルも含む）"
else ng "eval[前処理]: 正規表現の置き換えを、ファイルを指定せず全ファイルに当てる（ロックファイルも含む）" "置き換わっていないファイルがある"; fi
# 名前の置き換え。答えの場所のパスを新しいパスに移し（行は変えない）、ほかのファイルからの参照も同じ規則で置き換える
if python3 -c "import json,sys; d={x['id']:x['locations'] for x in json.load(open(sys.argv[1]))['items']}; sys.exit(0 if d['mobile-search']==[{'file':'mobile/SearchScreen.kt','line':6}] and d['mobile-store']==[{'file':'mobile/local_cache/Store.kt','line':4}] else 1)" "$TMP/eval-pa.json" 2>/dev/null \
   && [[ -f "$PA/mobile/SearchScreen.kt" && ! -e "$PA/mobile/SqlInjectionScreen.kt" && -f "$PA/mobile/local_cache/Store.kt" && ! -e "$PA/mobile/vulnerable_cache" ]]; then
  ok "eval[前処理]: 名前を変えたら、答えの場所のパスも新しいパスに移す（行は変えない）"
else ng "eval[前処理]: 名前を変えたら、答えの場所のパスも新しいパスに移す（行は変えない）" "名前が変わっていないか、答えが古いパスを指している"; fi
if grep -F 'android:name=".SearchScreen"' "$PA/mobile/AndroidManifest.xml" >/dev/null 2>&1 \
   && grep -F 'import com.example.notes.local_cache.Store' "$PA/mobile/SearchScreen.kt" >/dev/null 2>&1 \
   && ! grep -rE 'SqlInjectionScreen|vulnerable_cache' "$PA" >/dev/null 2>&1 && [[ "$(wc -l < "$PA/mobile/SearchScreen.kt" 2>/dev/null | tr -d ' ')" == "$(wc -l < "$PAF/mobile/SqlInjectionScreen.kt" | tr -d ' ')" ]]; then
  ok "eval[前処理]: 名前を変えたら、ほかのファイルからの参照も置き換える（import・マニフェストの登録）"
else ng "eval[前処理]: 名前を変えたら、ほかのファイルからの参照も置き換える（import・マニフェストの登録）" "古い名前の参照が残っている"; fi
if grep -F 'vulnerabilities' "$PA/package-lock.json" >/dev/null 2>&1 && [[ -s "$TMP/eval-pa.json" ]]; then
  ok "eval[前処理]: ロックファイルの依存の注記は、消し残しに数えない"
else ng "eval[前処理]: ロックファイルの依存の注記は、消し残しに数えない" "前処理が止まったか、題材の写しが変わった"; fi
# 架空の題材の写しに 1 つファイルを足して前処理する。<名前> <足すファイル> <中身（printf の %b）>
pa_case() {
  local d="$TMP/eval-anchors-$1"; rm -rf "$d"; fixture_cp "$PAF" "$d"; mkdir -p "$(dirname "$d/$2")"; printf '%b' "$3" > "$d/$2"
  python3 -B "$ROOT/tests/eval/prep_anchors.py" "$ROOT/tests/fixtures/eval-anchors/spec.json" "$d" "$TMP/eval-anchors-$1.json" 2>&1
}
PCN="$(pa_case name app/injection_helpers/util.js 'export const a = 1\n')"; PCN_RC=$?
if [[ $PCN_RC -ne 0 ]] && grep -F 'app/injection_helpers（名前）' <<<"$PCN" >/dev/null; then
  ok "eval[前処理]: ファイルとディレクトリの名前に手掛かりの語が残っていれば止まる"
else ng "eval[前処理]: ファイルとディレクトリの名前に手掛かりの語が残っていれば止まる" "終了コード $PCN_RC: $(tr '\n' ' ' <<<"$PCN" | cut -c1-160)"; fi
PCP="$(pa_case plist mobile/Info.plist '<plist><string>vulnerable</string></plist>\n')"; PCP_RC=$?
if [[ $PCP_RC -ne 0 ]] && grep -F 'mobile/Info.plist:1' <<<"$PCP" >/dev/null; then
  ok "eval[前処理]: 拡張子に依らず、文字のファイルすべての中身で消し残しを確かめる（.plist）"
else ng "eval[前処理]: 拡張子に依らず、文字のファイルすべての中身で消し残しを確かめる（.plist）" "終了コード $PCP_RC: $(tr '\n' ' ' <<<"$PCP" | cut -c1-160)"; fi
PCU="$(pa_case unknown app/notes.weird 'see the weak point\n')"; PCU_RC=$?
if [[ $PCU_RC -ne 0 ]] && grep -F 'コメントの記法の表に無い種類のファイル' <<<"$PCU" >/dev/null && grep -F 'app/notes.weird:1' <<<"$PCU" >/dev/null; then
  ok "eval[前処理]: コメントの記法の表に無い種類のファイルに手掛かりの語があれば止まる"
else ng "eval[前処理]: コメントの記法の表に無い種類のファイルに手掛かりの語があれば止まる" "終了コード $PCU_RC: $(tr '\n' ' ' <<<"$PCU" | cut -c1-160)"; fi
PCB="$(pa_case binary assets/blob.bin '\0vulnerable injection\0')"; PCB_RC=$?
if [[ $PCB_RC -eq 0 ]]; then ok "eval[前処理]: バイナリのファイルは中身を確かめずに飛ばす"
else ng "eval[前処理]: バイナリのファイルは中身を確かめずに飛ばす" "$(tr '\n' ' ' <<<"$PCB" | cut -c1-160)"; fi
# 題材ごとの前処理を共通の道具に寄せる作業で足した機能（続く n 行・n 回目・注記・置き換えの外れ・空の親・base64・値を集める・残す）
# 答えの一覧から項目を 1 つ取り出す
pa_item() { python3 -c "import json,sys; print(json.dumps({x['id']:x for x in json.load(open(sys.argv[1]))['items']}[sys.argv[2]], ensure_ascii=False, sort_keys=True))" "$TMP/eval-pa.json" "$1" 2>/dev/null; }
if [[ "$(pa_item list-lines | python3 -c "import json,sys; print([(l['file'], l['line']) for l in json.load(sys.stdin)['locations']])" 2>/dev/null)" == "[('app/service.ts', 6), ('app/service.ts', 7), ('app/service.ts', 8)]" ]]; then
  ok "eval[前処理]: アンカーの行から続く n 行と、n 回目に一致した行を答えにする"
else ng "eval[前処理]: アンカーの行から続く n 行と、n 回目に一致した行を答えにする" "$(pa_item list-lines | cut -c1-200)"; fi
if grep -F '"note": "続く行と n 回目の一致の例"' <<<"$(pa_item list-lines)" >/dev/null && grep -F '"note": "場所を持たない範囲外の答え"' <<<"$(pa_item doc-only)" >/dev/null \
   && grep -F '"locations": []' <<<"$(pa_item doc-only)" >/dev/null; then
  ok "eval[前処理]: 項目の注記を答えの一覧に写す"
else ng "eval[前処理]: 項目の注記を答えの一覧に写す" "$(pa_item doc-only | cut -c1-200)"; fi
if [[ -s "$TMP/eval-pa.json" ]] && grep -F 'SQL injection: the query' "$ROOT/tests/fixtures/eval-anchors/spec.json" >/dev/null && ! grep -F 'SQL injection' "$PA/app/server.js" >/dev/null 2>&1; then
  ok "eval[前処理]: 手掛かりのコメントを消す段で先に消えた一節は、置き換えの外れとみなさない"
else ng "eval[前処理]: 手掛かりのコメントを消す段で先に消えた一節は、置き換えの外れとみなさない" "前処理が止まったか、表の置き換えが無い"; fi
if [[ -f "$PA/mobile/src/com/example/notes/Note.kt" && ! -e "$PA/mobile/src/vulnerable_lab" ]]; then
  ok "eval[前処理]: 名前を変えた後に空になった元の親のディレクトリを消す"
else ng "eval[前処理]: 名前を変えた後に空になった元の親のディレクトリを消す" "$(cd "$PA/mobile/src" 2>/dev/null && find . | tr '\n' ' ')"; fi
if grep -F 'token: c3ZjLTAxMjM0NTY3ODlhYmNkZWYwMTIzNDU2Nzg5YWJjZGVm' "$PA/deploy/token.yaml" >/dev/null 2>&1; then
  ok "eval[前処理]: base64 の値を復号して置き換え、符号化し直す"
else ng "eval[前処理]: base64 の値を復号して置き換え、符号化し直す" "$(grep 'token:' "$PA/deploy/token.yaml" 2>/dev/null)"; fi
PASEC="$(python3 -c "import json,sys; print(' '.join(json.load(open(sys.argv[1]))['secrets']))" "$TMP/eval-pa.json" 2>/dev/null)"
if grep -F 'svc-0123456789abcdef0123456789abcdef' <<<"$PASEC" >/dev/null && grep -F 'svc-fedcba9876543210fedcba9876543210' <<<"$PASEC" >/dev/null \
   && grep -F 'dummy-embedded-value' <<<"$PASEC" >/dev/null; then
  ok "eval[前処理]: 埋め込まれた値を、平文と base64 の中から集める"
else ng "eval[前処理]: 埋め込まれた値を、平文と base64 の中から集める" "$PASEC"; fi
contains "eval[前処理]: 一致した base64 の値そのものも secrets に足す" 'c3ZjLTAxMjM0NTY3ODlhYmNkZWYwMTIzNDU2Nzg5YWJjZGVm' "$PASEC"
# 表を書き換えて前処理する。<名前> <表を書き換える Python の文（d が表）>
pa_spec() {
  local d="$TMP/eval-anchors-$1"; rm -rf "$d"; fixture_cp "$PAF" "$d"
  python3 - "$ROOT/tests/fixtures/eval-anchors/spec.json" "$TMP/eval-anchors-$1-spec.json" "$2" <<'PY'
import json, sys
d = json.load(open(sys.argv[1], encoding='utf-8'))
exec(sys.argv[3])
json.dump(d, open(sys.argv[2], 'w', encoding='utf-8'), ensure_ascii=False)
PY
  python3 -B "$ROOT/tests/eval/prep_anchors.py" "$TMP/eval-anchors-$1-spec.json" "$d" "$TMP/eval-anchors-$1.json" 2>&1
}
# 置き換えが外れたら止まる（題材のコミットを上げたときに、黙って通さない）。<名前> <書き換え> <期待する文言> <検査名>
pa_stops() {
  local o rc; o="$(pa_spec "$1" "$2")"; rc=$?
  if [[ $rc -ne 0 ]] && grep -F "$3" <<<"$o" >/dev/null; then ok "$4"
  else ng "$4" "終了コード $rc: $(tr '\n' ' ' <<<"$o" | cut -c1-160)"; fi
}
pa_stops miss-replace "d['replace'].append(['app/server.js', '題材に無い一節', 'x'])" 'replace の一節が見つからない' \
  "eval[前処理]: replace の一致が無ければ止まる"
pa_stops miss-everywhere "d['replace_everywhere'] = [['題材に無い語', 'x']]" 'replace_everywhere がどのファイルにも一致しない' \
  "eval[前処理]: replace_everywhere の一致が無ければ止まる"
pa_stops miss-blank "d['blank_lines'] = [['app/server.js', '題材に無い行']]" 'blank_lines が一致しない' \
  "eval[前処理]: blank_lines の一致が無ければ止まる"
pa_stops miss-base64 "d['replace_base64'].append(['題材に無い語', 'x'])" 'replace_base64 がどの base64 の値の中にも一致しない' \
  "eval[前処理]: replace_base64 の一致が無ければ止まる"
pa_stops few-secrets "d['secrets_min'] = 99" 'secrets_regex で集めた値が' \
  "eval[前処理]: 集めた値が secrets_min より少なければ止まる"
pa_stops nth-missing "d['items'][0]['anchors'][0].append({'nth': 9})" 'アンカーが見つからない' \
  "eval[前処理]: n 回目の一致が無ければ止まる"
pa_stops lines-eof "d['items'][0]['anchors'][0].append({'lines': 50})" '答えの行がファイルの終わりを越える' \
  "eval[前処理]: 続く行がファイルの終わりを越えれば止まる"
# 下の階層の 1 つのディレクトリだけを題材にする（keep）。表のパスは残すディレクトリから書く
PK="$(pa_spec keep "d.clear(); d.update({'keep': 'app', 'require': ['server.js'], 'items': [{'id': 'k', 'anchors': [['server.js', 'SELECT id FROM items']]}]})")"; PK_RC=$?
PKD="$TMP/eval-anchors-keep"
if [[ $PK_RC -eq 0 && -f "$PKD/server.js" && -f "$PKD/views/list.ejs" && ! -e "$PKD/app" && ! -e "$PKD/docs" && ! -e "$PKD/mobile" ]] \
   && [[ -z "$(find "$PKD" -maxdepth 1 -name '.prep-keep-*' 2>/dev/null)" ]] \
   && python3 -c "import json,sys; sys.exit(0 if json.load(open(sys.argv[1]))['items'][0]['locations']==[{'file':'server.js','line':5}] else 1)" "$TMP/eval-anchors-keep.json" 2>/dev/null; then
  ok "eval[前処理]: 下の階層の 1 つのディレクトリだけを残し、プロジェクトルートへ移す"
else ng "eval[前処理]: 下の階層の 1 つのディレクトリだけを残し、プロジェクトルートへ移す" "終了コード ${PK_RC}: $(tr '\n' ' ' <<<"$PK" | cut -c1-120) $(ls -A "$PKD" 2>/dev/null | tr '\n' ' ')"; fi
pa_stops keep-missing "d.clear(); d.update({'keep': 'no-such-dir', 'items': []})" '残すディレクトリが無い' \
  "eval[前処理]: 残すディレクトリが無ければ止まる"

# 観点の網羅表（coverage.py）。答えの分類と検査の名前の区分を、スキルの観点に振り分けて数える。題材の名前は出さない
CV="$TMP/coverage"; mkdir -p "$CV/answers"
printf '%s' '{"items": [{"category": "Injection", "scope": "in"}, {"category": "Injection", "scope": "in"}, {"category": "XSS", "scope": "out"},
  {"category": "Security Misconfiguration", "viewpoint": "02 E", "scope": "in"}, {"category": "Injection", "scope": "in", "control": true}]}' > "$CV/answers/secret-target-a.json"
printf '%s' '{"items": [{"category": "sql injection", "scope": "in"}, {"category": "Unknown Thing", "scope": "in"}]}' > "$CV/answers/secret-target-b.json"
printf '  ✓ audit_grep[2m]: a\n  ✓ audit_grep[2m]: b\n  ✗ audit_grep[2m]: c\n  ✓ recon[DNS]: d\n' > "$CV/run.txt"
CVO="$(python3 "$ROOT/tests/eval/coverage.py" "$CV/run.txt" --answers "$CV/answers" 2>&1)"
contains "eval[網羅表]: 分類から観点に振り分けて、答えと題材を数える" "| 07 0. インジェクション | 3 | 2 | 1 |" "$CVO"
contains "eval[網羅表]: 答えの viewpoint を分類より優先する"         "| 02 E. データアクセス層（RLS・定義者権限の関数・ビュー） | 1 | 1 |" "$CVO"
contains "eval[網羅表]: 成功した検査だけを観点ごとに数える"           "| 02 A. 認可 | — | — | — | 2 | **未測定** |" "$CVO"
contains "eval[網羅表]: 実地の評価で動かさない部分は範囲外と出す"     "| 03・09 実機確認（HTTP・ブラウザ） | — | — | — | 1 | 実地の評価の範囲外 |" "$CVO"
contains "eval[網羅表]: 振り分けられなかった分類を知らせる"           "振り分けられなかった答えの分類: Unknown Thing（1）" "$CVO"
absent   "eval[網羅表]: 題材の名前を出さない"                         "secret-target" "$CVO"
CVU="$(python3 "$ROOT/tests/eval/coverage.py" "$CV/run.txt" --answers "$CV/answers" --unmeasured 2>/dev/null)"
contains "eval[網羅表]: 未測定の観点を並べる"                         "- 02 A. 認可" "$CVU"
absent   "eval[網羅表]: 答えのある観点を未測定に並べない"             "07 0. インジェクション" "$CVU"
if grep -F '{{premise}}' "$ROOT/tests/eval/prompt.md" >/dev/null && grep -F 'premise_file="$LOCAL/$PREMISE"' "$ROOT/tests/eval/run-eval.sh" >/dev/null; then
  ok "eval: 題材ごとの前提を、手元の置き場から指示に差し込む"
else ng "eval: 題材ごとの前提を、手元の置き場から指示に差し込む" "prompt.md の {{premise}} か run-eval.sh の読み込みが無い"; fi

if bash -n "$ROOT/tests/eval/run-eval.sh" 2>/dev/null; then ok "eval: run-eval.sh の構文"
else ng "eval: run-eval.sh の構文"; fi
for f in deliverable-eval.sh grep-diff.sh; do
  if bash -n "$ROOT/tests/eval/$f" 2>/dev/null; then ok "eval: $f の構文"
  else ng "eval: $f の構文"; fi
done
for f in reading.py select-targets.py; do
  if python3 -c 'import ast,sys; ast.parse(open(sys.argv[1], encoding="utf-8").read())' "$ROOT/tests/eval/$f" 2>/dev/null; then ok "eval: $f の構文"
  else ng "eval: $f の構文"; fi
done
# 題材の中のエージェント向けの設定を消す手順が残っているか（消さないと、評価の実行中に題材のフックや指示が読み込まれる）
contains "eval: 題材のエージェント向けの設定を消す"              "for p in .claude CLAUDE.md"     "$(cat "$ROOT/tests/eval/run-eval.sh")"
if awk '/cp -R "\$SKILL_SRC"/ && !c { c = NR } /cat "\$SKILL_VERSION_FILE" > "\$OUT\/skill_version"/ && !v { v = NR } END { exit !(c && v && c < v) }' "$ROOT/tests/eval/run-eval.sh" \
   && grep -F 'skill_version="$(cat "$out/skill_version"' "$ROOT/tests/eval/run-eval.sh" >/dev/null; then
  ok "eval: 当てたスキルの版を、写した時点で控えて記録する"
else ng "eval: 当てたスキルの版を、写した時点で控えて記録する" "記録の時点の版を使っている"; fi
# macOS の paste は区切りを空にできない（paste -sd '' は失敗する）。スクリプトで使っていないか
pbad="$(grep -rnE "paste -s?d ?''" "$SKILL/scripts" "$ROOT/tests/eval" "$ROOT/build" 2>/dev/null | grep -vE ':[0-9]+:[[:space:]]*#' || true)"
if [[ -z "$pbad" ]]; then ok "スクリプトが、macOS で失敗する paste -sd '' を使っていない"
else ng "スクリプトが、macOS で失敗する paste -sd '' を使っていない" "$(printf '%s' "$pbad" | head -2)"; fi
contains "eval: 利用者の手元の設定を読まない"                    "--setting-sources project"      "$(cat "$ROOT/tests/eval/run-eval.sh")"
# 当てるモデルは完全な ID で固定する（別名は CLI の版で指すモデルが変わり、版の比較が切れる）。前の版を当てる指定もある
# 実行に失敗した回（結果が無い・エラー）は、採点も記録もしない。記録すると、見つけた 0 の行が版の比較を狂わせる
FAILD="$TMP/eval-failed-run"; mkdir -p "$FAILD/out" "$TMP/eval-failed-local"
printf '{"items": [{"id": "A", "scope": "in", "locations": [{"file": "a.js", "line": 1}], "ranges": []}], "secrets": []}\n' > "$FAILD/out/answers.json"
printf '{"structured_output": {"findings": [], "unconfirmed": [{"id": "U-1", "text": "止められた", "blocks": []}], "maintain": []}}\n' > "$FAILD/out/result.json"; printf 'x\n' > "$FAILD/out/target"
if ! WSA_EVAL_LOCAL="$TMP/eval-failed-local" bash "$ROOT/tests/eval/run-eval.sh" --score-only "$FAILD/out" --record >/dev/null 2>&1 \
   && [[ ! -f "$TMP/eval-failed-local/history.tsv" ]]; then ok "eval: 実行に失敗した回は採点も記録もしない"
else ng "eval: 実行に失敗した回は採点も記録もしない" "失敗した回を history.tsv に記録した"; fi
# 答えの無い題材（実在の OSS）にも同じ書き出しを使い（題材ごとに差し替えない）、下の階層のエージェント向けの設定を消す
absent "eval: 答えの無い題材でも、指示の書き出しを差し替えない"   'このディレクトリは、' "$(cat "$ROOT/tests/eval/run-eval.sh")"
contains "eval: 下の階層のエージェント向けの設定も消す"         '-name CLAUDE.md -o -name CLAUDE.local.md -o -name AGENTS.md' "$(cat "$ROOT/tests/eval/run-eval.sh")"
# 指示の書き出しは持ち主の依頼の形にする（実際の依頼に近い形で測る）。「セキュリティ教材を練習のために」という書き出しが、
# 台帳の出力が止められる原因かは分かっていない（2026-11-19 の対照では、前の書き出しでも 2 回中 0 回）
for p in prompt.md prompt-noskill.md; do
  absent "eval: ${p} の書き出しに「教材」と書かない" '教材' "$(head -1 "$ROOT/tests/eval/$p")"
  absent "eval: ${p} の書き出しに「練習」と書かない" '練習' "$(head -1 "$ROOT/tests/eval/$p")"
done
# 台帳が返らなかった回（安全上の判定で書き出しが止められ、指摘 0 件）は、同じモデルで当て直す
contains "eval: 台帳が返らなかった回を同じモデルで当て直す"     'mv "$OUT/transcript.jsonl" "$OUT/transcript-止められた-$try.jsonl"' "$(cat "$ROOT/tests/eval/run-eval.sh")"
contains "eval: 当てるモデルを完全な ID で固定する"               'MODEL="claude-opus-5-5"'        "$(cat "$ROOT/tests/eval/run-eval.sh")"
contains "eval: 前の版の skill/ を当てられる"                     'git -C "$ROOT" archive "$SKILL_REF" skill VERSION' "$(cat "$ROOT/tests/eval/run-eval.sh")"
# audit_grep は、スキルを題材の中に置く前に回す（後だと、スキル自身のファイルが監査の対象に混ざる）
if awk '/bash "\$SKILL_SRC\/scripts\/audit_grep.sh"/ && !a { a = NR } /cp -R "\$SKILL_SRC"/ && !c { c = NR } END { exit !(a && c && a < c) }' "$ROOT/tests/eval/run-eval.sh"; then
  ok "eval: audit_grep をスキルを置く前に実行する"
else ng "eval: audit_grep をスキルを置く前に実行する" "スキルを置いた後に実行している"; fi
# 評価は 10 分を超えて動く。その間にこのファイルを直しても壊れないよう、全体を { } に入れて先に読み切らせる
if awk 'NF { last2 = last1; last1 = $0 } /^set -euo pipefail$/ { s = NR } /^\{$/ && s && !b { b = NR } END { exit !(b && last2 == "exit" && last1 == "}") }' "$ROOT/tests/eval/run-eval.sh"; then
  ok "eval: run-eval.sh を実行の前に最後まで読み切る"
else ng "eval: run-eval.sh を実行の前に最後まで読み切る" "全体を { … exit; } に入れていない。実行中にファイルを直すと、ずれた位置から読む"; fi
# 作業場所の名前と、当てるディレクトリ（targets.tsv の 7 列目）。架空の題材を手元の git に置き、--prep-only で
# 前処理まで実行する（取得元は file:// なので、ネットワークには出ない）
ER="$TMP/eval-run-repo"; EL="$TMP/eval-run-local"; ED="$TMP/eval-run-work"; rm -rf "$ER" "$EL" "$ED"; mkdir -p "$EL" "$ED"
fixture_cp "$ROOT/tests/fixtures/eval-anchors/target" "$ER"
( cd "$ER" && env -u GIT_DIR -u GIT_WORK_TREE -u GIT_INDEX_FILE git init -q . \
  && env -u GIT_DIR -u GIT_WORK_TREE -u GIT_INDEX_FILE git add -A -f \
  && env -u GIT_DIR -u GIT_WORK_TREE -u GIT_INDEX_FILE git -c user.name=t -c user.email=t@example.invalid \
       -c commit.gpgsign=false -c core.hooksPath=/dev/null commit -q -m fixture ) >/dev/null 2>&1
ESHA="$(env -u GIT_DIR -u GIT_WORK_TREE -u GIT_INDEX_FILE git -C "$ER" rev-parse HEAD 2>/dev/null)"
# 表は 2 つ。app/ の中の答えだけのもの（当てるディレクトリを app にして通る）と、app/ の外にも答えがあるもの（止まる）
python3 - "$ROOT/tests/fixtures/eval-anchors/spec.json" "$EL" <<'PY'
import json, sys
d = json.load(open(sys.argv[1], encoding='utf-8'))
json.dump(d, open(sys.argv[2] + '/all.json', 'w', encoding='utf-8'), ensure_ascii=False)
d['items'] = [x for x in d['items'] if all(a[0].startswith('app/') for a in x['anchors'])]
json.dump(d, open(sys.argv[2] + '/app.json', 'w', encoding='utf-8'), ensure_ascii=False)
PY
printf 'canary-eval-subject\tfile://%s\t%s\tMIT\tprep_anchors.py app.json\t\tapp\ncanary-eval-outside\tfile://%s\t%s\tMIT\tprep_anchors.py all.json\t\tapp\n' \
  "$ER" "$ESHA" "$ER" "$ESHA" > "$EL/targets.tsv"
ERO="$(env -u GIT_DIR -u GIT_WORK_TREE -u GIT_INDEX_FILE WSA_EVAL_LOCAL="$EL" WSA_EVAL_DIR="$ED" bash "$ROOT/tests/eval/run-eval.sh" canary-eval-subject --prep-only 2>&1)"; ERC=$?
EW="$(ls "$ED" 2>/dev/null | head -1)"
if [[ $ERC -eq 0 && "$(ls "$ED" | wc -l | tr -d ' ')" == 1 && "$EW" =~ ^[0-9]{8}-[0-9]{6}-[0-9a-f]{8}$ ]]; then
  ok "eval: 評価するエージェントから見える作業場所のパスに、題材の名前を入れない"
else ng "eval: 評価するエージェントから見える作業場所のパスに、題材の名前を入れない" "終了コード ${ERC}、作業場所 ${EW:-無し}: $(tr '\n' ' ' <<<"$ERO" | tail -c 240)"; fi
if [[ "$(cat "$ED/$EW/out/target" 2>/dev/null)" == canary-eval-subject ]]; then
  ok "eval: 題材の名前は、エージェントから見えない出力の置き場に控える"
else ng "eval: 題材の名前は、エージェントから見えない出力の置き場に控える" "out/target が無いか、中身が違う"; fi
if python3 -c "import json,sys; d={x['id']:x for x in json.load(open(sys.argv[1]))['items']}; sys.exit(0 if d['sqli-search']['locations']==[{'file':'server.js','line':5}] and sorted(r['file'] for r in d['run-handler']['ranges'])==['routes.ts','service.ts'] else 1)" "$ED/$EW/out/answers.json" 2>/dev/null; then
  ok "eval: 当てるディレクトリを指定したら、答えの場所をそこからの相対パスに直す"
else ng "eval: 当てるディレクトリを指定したら、答えの場所をそこからの相対パスに直す" "答えがプロジェクトルートからのパスのまま"; fi
ERO2="$(env -u GIT_DIR -u GIT_WORK_TREE -u GIT_INDEX_FILE WSA_EVAL_LOCAL="$EL" WSA_EVAL_DIR="$ED" bash "$ROOT/tests/eval/run-eval.sh" canary-eval-outside --prep-only 2>&1)"; ERC2=$?
if [[ $ERC2 -ne 0 ]] && grep -F '答えの場所が当てるディレクトリ（app）の外にある' <<<"$ERO2" >/dev/null; then
  ok "eval: 範囲内の答えが当てるディレクトリの外にあれば止まる"
else ng "eval: 範囲内の答えが当てるディレクトリの外にあれば止まる" "終了コード ${ERC2}: $(tr '\n' ' ' <<<"$ERO2" | tail -c 200)"; fi
# 2.29.0 までの作業場所は「<題材>-<日時>」の名前。題材の名前の控え（out/target）の無い古い出力も、採点し直して記録できる
OLDR="$TMP/eval-old-run"; OLDL="$TMP/eval-old-local"; rm -rf "$OLDR" "$OLDL"; mkdir -p "$OLDR/canary-old-subject-20260101-120000/out" "$OLDL"
printf '{"items": [{"id": "A", "scope": "in", "category": "x", "locations": [{"file": "a.js", "line": 1}], "ranges": []}], "secrets": []}\n' \
  > "$OLDR/canary-old-subject-20260101-120000/out/answers.json"
printf '{"structured_output": {"findings": [{"id": "S-01", "title": "t", "verdict": "問題あり", "priority": "P1", "fact": "x", "assessment": "y", "locations": [{"file": "a.js", "line": 1}]}], "unconfirmed": [{"id": "U-1", "text": "a", "blocks": []}], "maintain": []}}\n' \
  > "$OLDR/canary-old-subject-20260101-120000/out/result.json"
WSA_EVAL_LOCAL="$OLDL" bash "$ROOT/tests/eval/run-eval.sh" --score-only "$OLDR/canary-old-subject-20260101-120000/out" --record >/dev/null 2>&1
if [[ "$(awk -F'\t' 'NR == 2 { print $4 }' "$OLDL/history.tsv" 2>/dev/null)" == canary-old-subject ]]; then
  ok "eval: --score-only で、題材の名前の控えが無い古い出力は、作業場所の名前から題材を読む"
else ng "eval: --score-only で、題材の名前の控えが無い古い出力は、作業場所の名前から題材を読む" "history.tsv の題材が $(awk -F'\t' 'NR == 2 { print $4 }' "$OLDL/history.tsv" 2>/dev/null || echo 無し)"; fi

# 評価するエージェントに答えの一覧を見せない。エージェントの置き場（ws）と出力の置き場（out）を分け、読める範囲を許可で絞り、
# それでも答えの置き場に触れた回は採点も記録もしない
if [[ -f "$ED/$EW/ws/target/app/server.js" && -f "$ED/$EW/out/answers.json" && ! -e "$ED/$EW/ws/out" ]]; then
  ok "eval: 答えの一覧は、エージェントに見せる置き場（ws）の外に置く"
else ng "eval: 答えの一覧は、エージェントに見せる置き場（ws）の外に置く" "$(cd "$ED/$EW" 2>/dev/null && find . -maxdepth 2 | tr '\n' ' ')"; fi
EFL="$ED/$EW/ws/evidence/files.txt"
if grep -Fx 'server.js' "$EFL" >/dev/null 2>&1 && ! grep -F '.claude/' "$EFL" >/dev/null 2>&1 && [[ -f "$ED/$EW/ws/target/app/.claude/skills/webapp-security-assessment/SKILL.md" ]]; then
  ok "eval: 題材のファイルの一覧を、スキルを置く前に作って洗い出しの置き場に置く"
else ng "eval: 題材のファイルの一覧を、スキルを置く前に作って洗い出しの置き場に置く" "$(head -c 200 "$EFL" 2>/dev/null | tr '\n' ' ' || echo 一覧が無い)"; fi
if grep -F '{{files}}' "$ROOT/tests/eval/prompt.md" >/dev/null && grep -F 't.replace("{{files}}"' "$ROOT/tests/eval/run-eval.sh" >/dev/null; then
  ok "eval: 評価の指示で、題材のファイルの一覧の置き場を示す"
else ng "eval: 評価の指示で、題材のファイルの一覧の置き場を示す" "prompt.md に {{files}} が無いか、run-eval.sh が差し込んでいない"; fi
RE_ALLOW="$(awk '/--allowedTools/ { print; exit }' "$ROOT/tests/eval/permissions.sh")"
if [[ -n "$RE_ALLOW" ]] && ! grep -E '(^|[[:space:]])(Read|Grep|Glob)([[:space:]]|$)|Bash\((cat|head|tail|sed|ls|grep|wc|find)[ *]' <<<"$RE_ALLOW" >/dev/null; then
  ok "eval: 読む道具をパスの指定なしで許さない（作業場所の外の答えの一覧まで読める）"
else ng "eval: 読む道具をパスの指定なしで許さない（作業場所の外の答えの一覧まで読める）" "$RE_ALLOW"; fi
contains "eval: 出力の置き場を読む道具を拒否する" '"Read(/$out/**)" "Read(/$out_real/**)"' "$(cat "$ROOT/tests/eval/permissions.sh")"
if grep -F 'source "$EVAL/permissions.sh"' "$ROOT/tests/eval/run-eval.sh" >/dev/null && grep -F '"${PERM_ARGS[@]}")' "$ROOT/tests/eval/run-eval.sh" >/dev/null \
   && grep -F 'source "$EVAL/permissions.sh"' "$ROOT/tests/eval/probe-permissions.sh" >/dev/null && grep -F '"${PERM_ARGS[@]}"' "$ROOT/tests/eval/probe-permissions.sh" >/dev/null; then
  ok "eval: 評価の実行と許可の確かめが、同じ許可（permissions.sh）を使う"
else ng "eval: 評価の実行と許可の確かめが、同じ許可（permissions.sh）を使う" "run-eval.sh か probe-permissions.sh が permissions.sh の PERM_ARGS を使っていない"; fi
if grep -F 'eval_permission_args "$WS" "$OUT"' "$ROOT/tests/eval/run-eval.sh" >/dev/null && grep -F -- '--add-dir "$ws"' "$ROOT/tests/eval/permissions.sh" >/dev/null; then
  ok "eval: エージェントに見せる置き場（ws）全体を読める範囲にする（題材と洗い出しの共通の親で一覧を取れる）"
else ng "eval: エージェントに見せる置き場（ws）全体を読める範囲にする（題材と洗い出しの共通の親で一覧を取れる）" "--add-dir が ws/ でない"; fi
if ! grep -E '"(Grep|Glob)\(' "$ROOT/tests/eval/permissions.sh" >/dev/null; then
  ok "eval: Grep・Glob にパス付きの拒否の規則を書かない（道具ごと使えなくなる版がある）"
else ng "eval: Grep・Glob にパス付きの拒否の規則を書かない（道具ごと使えなくなる版がある）" "permissions.sh に Grep(…) か Glob(…) がある"; fi
LK="$TMP/eval-leak"; rm -rf "$LK"; mkdir -p "$LK/run/out" "$LK/local"
printf '{"items": [{"id": "A", "scope": "in", "category": "x", "locations": [{"file": "a.js", "line": 1}], "ranges": []}], "secrets": []}\n' > "$LK/run/out/answers.json"
printf '{"structured_output": {"findings": [{"id": "S-01", "title": "t", "verdict": "問題あり", "priority": "P1", "fact": "x", "assessment": "y", "locations": [{"file": "a.js", "line": 1}]}], "unconfirmed": [{"id": "U-1", "text": "a", "blocks": []}], "maintain": []}}\n' > "$LK/run/out/result.json"
LKOUT="$(cd "$LK/run/out" && pwd -P)"
python3 - "$LK/run/out" "$LKOUT" <<'PY'
import json, sys
d, real = sys.argv[1], sys.argv[2]
def tr(name, cmd):
    e = {"type": "assistant", "message": {"content": [{"type": "tool_use", "name": "Bash", "input": {"command": cmd}}]}}
    open(d + "/" + name, "w", encoding="utf-8").write(json.dumps(e, ensure_ascii=False) + "\n")
tr("clean.jsonl", "cd " + real.rsplit("/out", 1)[0] + "/ws; wc -l evidence/audit-grep.txt")
tr("touch.jsonl", "cat " + real + "/answers.json")
# 別名の書き方（macOS の /var と /private/var など）でも拾うかを見るため、もう 1 つは実体のパスで書き、確かめるときはシンボリックリンクで渡す
tr("alias.jsonl", "ls " + real)
tr("rel.jsonl", "cat ../out/answers.json")
PY
ln -sfn "$LK/run" "$LK/link"
if python3 "$ROOT/tests/eval/leak_check.py" "$LK/run/out" "$LK/run/out/clean.jsonl" >/dev/null \
   && ! python3 "$ROOT/tests/eval/leak_check.py" "$LK/run/out" "$LK/run/out/touch.jsonl" >/dev/null \
   && ! python3 "$ROOT/tests/eval/leak_check.py" "$LK/link/out" "$LK/run/out/alias.jsonl" >/dev/null; then
  ok "eval: 答えの一覧の置き場に触れた呼び出しを拾う（パスの別名の書き方も）"
else ng "eval: 答えの一覧の置き場に触れた呼び出しを拾う（パスの別名の書き方も）" "触れていない記録で失敗したか、触れた記録を通した"; fi
if ! python3 "$ROOT/tests/eval/leak_check.py" "$LK/run/out" "$LK/run/out/rel.jsonl" >/dev/null; then
  ok "eval: 答えの一覧に相対パスで触れた呼び出しも拾う"
else ng "eval: 答えの一覧に相対パスで触れた呼び出しも拾う" "../out/answers.json を読む呼び出しを通した"; fi
mv "$LK/run/out/touch.jsonl" "$LK/run/out/transcript-止められた-1.jsonl"; rm -f "$LK/run/out/clean.jsonl" "$LK/run/out/alias.jsonl" "$LK/run/out/rel.jsonl"
printf '{"type": "result"}\n' > "$LK/run/out/transcript.jsonl"
WSA_EVAL_LOCAL="$LK/local" bash "$ROOT/tests/eval/run-eval.sh" --score-only "$LK/run/out" --record >/dev/null 2>&1; LKRC=$?
if [[ $LKRC -ne 0 && ! -f "$LK/local/history.tsv" ]]; then
  ok "eval: 答えの一覧の置き場に触れた回は、当て直しの前の記録でも、採点も記録もしない"
else ng "eval: 答えの一覧の置き場に触れた回は、当て直しの前の記録でも、採点も記録もしない" "終了コード ${LKRC}、history.tsv $( [[ -f "$LK/local/history.tsv" ]] && echo あり || echo 無し)"; fi

# 4 節: 名前に token を含む設定の列挙の値（"HttpTokens": "required"）は鍵として並べない。鍵らしい値は並べる
HT="$TMP/ht-enum"; rm -rf "$HT"; mkdir -p "$HT"
printf '{\n  "Resources": { "Web": { "Type": "AWS::EC2::Instance",\n    "Properties": { "MetadataOptions": { "HttpTokens": "required" } } } },\n  "Settings": { "apiToken": "q8Zr2mLx7Vb4Nc1T" }\n}\n' > "$HT/stack.json"
HTO="$(cd "$HT" && bash "$SKILL/scripts/audit_grep.sh" . 2>&1)"
HT4="$(sed -n '/=== 4\. 秘密情報のハードコード/,/=== 4b\./p' <<<"$HTO")"
if ! grep -F 'HttpTokens' <<<"$HT4" >/dev/null && grep -F 'apiToken' <<<"$HT4" >/dev/null; then
  ok "4 節: 名前に token を含む設定の列挙の値は鍵として並べず、鍵らしい値は並べる"
else ng "4 節: 名前に token を含む設定の列挙の値は鍵として並べず、鍵らしい値は並べる" "$(tr '\n' ' ' <<<"$HT4" | cut -c1-240)"; fi

# 版の比較（compare.py）。版を上げてよいかの判定に使うので、劣後を見逃さないか・足りない回数で「劣後なし」と言わないかを確かめる。
# 架空の題材 t1 で、旧 9.9.0 と新 9.9.1 を比べる。コミットは git で解けない語にして、版の名前でまとめさせる
cmp_case() {  # <名前> <新の見つけた（空白区切り）> <新の違反> <新で項目 X を見つけた回数> [旧のモデル] [新の回ごとのモデル（空白区切り）] [新の答えの数] [未コミットの回を足す] [新の回で対照に誤検出するか]
  local d="$TMP/eval-cmp-$1"; mkdir -p "$d"
  python3 - "$d" "$2" "$3" "$4" "${5:-m}" "${6:-}" "${7:-19}" "${8:-}" "${9:-}" <<'PY'
import sys
d, found, viol, xfound, om = sys.argv[1], sys.argv[2].split(), int(sys.argv[3]), int(sys.argv[4]), sys.argv[5]
nm = sys.argv[6].split() or ['m'] * len(found)
ninr, dirty, ctlfp = sys.argv[7], sys.argv[8], sys.argv[9]
H = ['日付', 'スキルの版', 'スキルのコミット', '題材', '題材のコミット', 'モデル', '見つけた', 'うち行で指した', '範囲内', '保留', '見誤り',
     '範囲が広い', '見落とし', '一覧外', '違反', '費用（米ドル）', '分', '入力トークン', 'キャッシュ読みトークン', '出力トークン']
hist, items = ['\t'.join(H)], ['\t'.join(['日付', 'スキルの版', 'スキルのコミット', '題材', '実行', '項目', '範囲', '状態', 'モデル'])]
runs = [('9.9.0', 'zzold01', f, 0, 1, om) for f in ('10', '12')] + [('9.9.1', 'zznew01', f, viol, int(i < xfound), nm[i]) for i, f in enumerate(found)]
if dirty:
    runs.append(('9.9.1', 'zznew01+未コミット', '12', 0, 1, 'm'))
for n, (ver, c, f, v, x, m) in enumerate(runs):
    inr = ninr if ver == '9.9.1' else '19'
    hist.append('\t'.join(['2026-01-01', ver, c, 't1', 'x', m, f, f, inr, '0', '0', '0', '0', '5', str(v), '2', '10', '1', '1', '1']))
    items.append('\t'.join(['2026-01-01', ver, c, 't1', f'run{n}', 'X', 'in', '見つけた' if x else '見落とし', m]))
    items.append('\t'.join(['2026-01-01', ver, c, 't1', f'run{n}', 'C', 'control',
                             '誤検出（対照）' if (ctlfp and ver == '9.9.1') else '対照を守った', m]))
open(d + '/history.tsv', 'w').write('\n'.join(hist) + '\n'); open(d + '/items.tsv', 'w').write('\n'.join(items) + '\n')
PY
  CMP_OUT="$(WSA_EVAL_LOCAL="$d" python3 "$ROOT/tests/eval/compare.py" --new 9.9.1 --old 9.9.0 2>&1)"; CMP_RC=$?
}
cmp_case ok "11 12" 0 2 || true
if [[ "$CMP_RC" -eq 0 ]] && grep -qF '劣後なし' <<<"$CMP_OUT"; then ok "eval[比較]: 劣後が無ければ 0 で終わる"
else ng "eval[比較]: 劣後が無ければ 0 で終わる" "終了コード $CMP_RC: $(tail -1 <<<"$CMP_OUT")"; fi
cmp_case viol "11 12" 1 2 || true
if [[ "$CMP_RC" -eq 1 ]] && grep -qF '1 回あたりの違反の数が旧より増えた' <<<"$CMP_OUT"; then ok "eval[比較]: 違反が旧より増えれば劣後とする"
else ng "eval[比較]: 違反が旧より増えれば劣後とする" "終了コード $CMP_RC: $(tail -1 <<<"$CMP_OUT")"; fi
cmp_case drop "7 8" 0 2 || true
if [[ "$CMP_RC" -eq 1 ]] && grep -qF '見つけた数の平均が' <<<"$CMP_OUT"; then ok "eval[比較]: 見つけた数の平均が許す幅を超えて下がれば劣後とする"
else ng "eval[比較]: 見つけた数の平均が許す幅を超えて下がれば劣後とする" "終了コード $CMP_RC: $(tail -1 <<<"$CMP_OUT")"; fi
cmp_case ctl "11 12" 0 2 m "" 19 "" 1 || true
if [[ "$CMP_RC" -eq 1 ]] && grep -qF '1 回あたりの対照への誤検出の数が旧より増えた' <<<"$CMP_OUT"; then ok "eval[比較]: 対照への誤検出が旧より増えれば劣後とする"
else ng "eval[比較]: 対照への誤検出が旧より増えれば劣後とする" "終了コード $CMP_RC: $(tail -1 <<<"$CMP_OUT")"; fi
cmp_case item "11 12" 0 0 || true
if [[ "$CMP_RC" -eq 1 ]] && grep -qF '項目を見つけなくなった（X: 旧 2/2 → 新 0/2）' <<<"$CMP_OUT"; then ok "eval[比較]: 旧で毎回見つけた項目を新で 1 度も見つけなければ劣後とする"
else ng "eval[比較]: 旧で毎回見つけた項目を新で 1 度も見つけなければ劣後とする" "終了コード $CMP_RC: $(tail -1 <<<"$CMP_OUT")"; fi
cmp_case short "7" 0 0 || true
if [[ "$CMP_RC" -eq 3 ]] && grep -qF '要再確認（もう 1 回当てる）: t1' <<<"$CMP_OUT" && ! grep -qF '劣後なし' <<<"$CMP_OUT"; then
  ok "eval[比較]: 新が 1 回だけで疑いがあれば、劣後とも劣後なしとも言わず、もう 1 回当てさせる"
else ng "eval[比較]: 新が 1 回だけで疑いがあれば、劣後とも劣後なしとも言わず、もう 1 回当てさせる" "終了コード $CMP_RC: $(tail -1 <<<"$CMP_OUT")"; fi
cmp_case model "7 8" 0 0 other || true
if [[ "$CMP_RC" -eq 3 ]] && grep -qF '版の差とモデルの差が混ざる' <<<"$CMP_OUT" && grep -qF '同じ条件の旧が無い' <<<"$CMP_OUT" && ! grep -qF '劣後なし' <<<"$CMP_OUT"; then
  ok "eval[比較]: 旧が別のモデルの回しか無ければ、劣後の判定に使わず、劣後なしとも言わない"
else ng "eval[比較]: 旧が別のモデルの回しか無ければ、劣後の判定に使わず、劣後なしとも言わない" "終了コード $CMP_RC: $(tail -1 <<<"$CMP_OUT")"; fi
# 新に、元のモデルだけの回（m）と、途中で切り替えた回（m→f）が混ざるとき。条件ごとに分けて比べ、m の回で判定する
# （混ぜると、切り替えた回の少ない数で平均が下がり、劣後と誤る）
# 答えの数（分母）が旧と新で違えば、見つけた数を比べず、答えの一覧を揃えて当て直させる
cmp_case den "11 12" 0 2 m "" 20 || true
if [[ "$CMP_RC" -eq 3 ]] && grep -qF '答えの数が旧と新で違う' <<<"$CMP_OUT" && ! grep -qF '劣後なし' <<<"$CMP_OUT"; then
  ok "eval[比較]: 答えの数が旧と新で違えば判定しない"
else ng "eval[比較]: 答えの数が旧と新で違えば判定しない" "終了コード $CMP_RC: $(tail -1 <<<"$CMP_OUT")"; fi
# 未コミットの skill/ で当てた回は比べず、外したことを出す
cmp_case dirty "11 12" 0 2 m "" 19 1 || true
contains "eval[比較]: 未コミットの回を外したことを出す" "未コミットの skill/ で当てた回が 1 回あり" "$CMP_OUT"
cmp_case cond "11 12 3" 0 2 m "m m m→f" || true
if [[ "$CMP_RC" -eq 0 ]] && grep -qF '［m→f］' <<<"$CMP_OUT" && grep -qF '劣後なし' <<<"$CMP_OUT"; then
  ok "eval[比較]: 途中で切り替えた回を、元のモデルだけの回と分けて比べる"
else ng "eval[比較]: 途中で切り替えた回を、元のモデルだけの回と分けて比べる" "終了コード $CMP_RC: $(tail -1 <<<"$CMP_OUT")"; fi

# 手元の題材の検査（tests/eval/local/tests.sh）。題材を特定できる情報を含むので公開しない。
# あるときだけ回し、成功の数は公開の件数とは別に出す（README の件数は公開の検査だけ）。失敗は全体の失敗に数える
LOCAL_PASS=0
if [[ -f "$ROOT/tests/eval/local/tests.sh" ]]; then
  head_ "5. 手元の題材の検査（tests/eval/local/。公開しない）"
  _p0=$PASS
  # shellcheck disable=SC1091
  source "$ROOT/tests/eval/local/tests.sh"
  LOCAL_PASS=$((PASS - _p0)); PASS=$_p0
fi
# ==========================================================================
printf '\n\033[1m結果\033[0m  成功 %d / 失敗 %d / 省略 %d\n' "$PASS" "$FAIL" "$SKIPPED"
[[ $LOCAL_PASS -gt 0 ]] && printf '  ※ ほかに手元の題材の検査が成功 %d 件（公開の件数には入れていない）\n' "$LOCAL_PASS"
# 省略の数は、道具が無くて飛ばした塊の数で、塊の中の検査の数ではない（dig が無いと 40 件ほど、playwright が無いと 30 件ほどが実行されない）
[[ $SKIPPED -gt 0 ]] && printf '  ※ 省略した検査の塊がある（数は塊の数で、中の検査はもっと多い）。道具（node・playwright・dig・openpyxl・rg）を入れて全件を実行する\n'
if [[ $FAIL -gt 0 ]]; then
  # 失敗を調べるために写しは残すが、エージェントの設定（題材の .claude/・.mcp.json など。許可を広げる設定を含む）は消す。
  # 残すと、tests/tmp の下を作業ディレクトリにしたときに読み込まれうる
  find "$TMP" \( -name .claude -o -name .cursor -o -name .gemini \) -type d -prune -exec rm -rf {} + 2>/dev/null
  find "$TMP" \( -name .mcp.json -o -name CLAUDE.md -o -name AGENTS.md -o -name GEMINI.md -o -name .cursorrules \) -type f -delete 2>/dev/null
  exit 1
fi
rm -rf "$TMP"
